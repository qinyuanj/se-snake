local Kernel = require("common.kernel.api")
local Protocol = require("common.protocol.api").Protocol
local ServerApp = require("server.app.api")
local Core = require("server.core.api")
local FakeServices = require("tests.support.fake_services")

local Config = Kernel.Config

local function make_account_port(store)
  return {
    get_async = function(key)
      local ok, value = pcall(store.GetAsync, store, key)
      if not ok then
        return false, nil, tostring(value)
      end
      return true, value, nil
    end,
    update_async = function(key, transform_fn)
      local ok, value = pcall(store.UpdateAsync, store, key, transform_fn)
      if not ok then
        return false, nil, tostring(value)
      end
      return true, value, nil
    end,
  }
end

local function make_ordered_port(store)
  return {
    set_async = function(key, value)
      local ok, version_or_err = pcall(store.SetAsync, store, key, value)
      if not ok then
        return false, nil, tostring(version_or_err)
      end
      return true, version_or_err, nil
    end,
  }
end

describe("server.app Persistence 持久化端口与重试", function()
  it("缺失账号返回带 schema 版本号的默认记录且不空写回，读取失败重试后阻断写回", function()
    local ds = FakeServices.DataStoreService.new()
    local account_store = ds:GetDataStore("snake_accounts", "global")
    local kills_store = ds:GetOrderedDataStore("snake_kills", "global")
    local revives_store = ds:GetOrderedDataStore("snake_revives", "global")

    local persistence = ServerApp.Persistence.new({
      account_store = make_account_port(account_store),
      kills_store = make_ordered_port(kills_store),
      revives_store = make_ordered_port(revives_store),
      max_retries = 2,
    })

    local ok, record, err = persistence:load_account("acc-new")
    assert.is_true(ok, tostring(err))
    assert.are.equal(ServerApp.Persistence.SCHEMA_VERSION, record.schema_version)
    assert.are.equal(0, record.gold_beans)
    assert.are.equal(0, record.paradise_coins)
    assert.are.equal(0, record.lifetime_kill_count)
    assert.are.equal(0, record.lifetime_revive_count)
    assert.are.equal("loaded", persistence:get_status("acc-new"))
    assert.is_nil(account_store.data["acc-new"])

    local existing = {
      schema_version = ServerApp.Persistence.SCHEMA_VERSION,
      gold_beans = 88,
      paradise_coins = 200,
      lifetime_kill_count = 12,
      lifetime_revive_count = 7,
      permanent_levels = {
        SNAKE_BODY = 3,
        SPEED = 2,
        SIZE = 1,
        MAGNET = 4,
        REVIVE_TIME_CARD = 2,
      },
    }
    account_store.data["acc-fail"] = existing
    account_store.get_failures = 3

    local load_ok, loaded_record, load_err = persistence:load_account("acc-fail")
    assert.is_false(load_ok)
    assert.is_nil(loaded_record)
    assert.is_string(load_err)
    assert.are.equal("load_failed", persistence:get_status("acc-fail"))
    assert.are.equal(3, #persistence:get_errors())
    assert.are.equal(88, account_store.data["acc-fail"].gold_beans)

    local update_ok, _, update_err = persistence:update_account("acc-fail", function(current)
      current.gold_beans = 0
      return current
    end)
    assert.is_false(update_ok)
    assert.are.equal("account_not_loaded", update_err)
    assert.are.equal(88, account_store.data["acc-fail"].gold_beans)
    assert.are.equal(0, (function()
      local updates = 0
      for _, call in ipairs(account_store.calls) do
        if call.op == "UpdateAsync" then
          updates = updates + 1
        end
      end
      return updates
    end)())

    local retry_ok, retry_record = persistence:load_account("acc-fail")
    assert.is_true(retry_ok)
    assert.are.equal("loaded", persistence:get_status("acc-fail"))
    assert.are.equal(88, retry_record.gold_beans)
    assert.are.equal(3, retry_record.permanent_levels.SNAKE_BODY)
    local ctx = persistence:get_account_context("acc-fail")
    assert.are.same({
      gold_beans = 88,
      paradise_coins = 200,
      lifetime_revive_count = 7,
      permanent_levels = {
        SNAKE_BODY = 3,
        SPEED = 2,
        SIZE = 1,
        MAGNET = 4,
        REVIVE_TIME_CARD = 2,
      },
    }, ctx)

    local sim = Core.Simulation.new()
    local inject_ok, inject_err = sim:set_account_context("acc-fail", ctx)
    assert.is_true(inject_ok, tostring(inject_err))
    assert.are.equal(Protocol.UPGRADES.SNAKE_BODY, "SNAKE_BODY")
    assert.are.equal(20, Config.PERMANENT_UPGRADES.SNAKE_BODY.MAX_LEVELS)
  end)

  it("高版本与损坏记录拒载并阻止覆盖，无版本号旧记录兼容迁移至当前 schema", function()
    local ds = FakeServices.DataStoreService.new()
    local account_store = ds:GetDataStore("snake_accounts", "global")
    local persistence = ServerApp.Persistence.new({
      account_store = make_account_port(account_store),
      max_retries = 1,
    })

    account_store.data["acc-future"] = {
      schema_version = ServerApp.Persistence.SCHEMA_VERSION + 1,
      gold_beans = 999,
    }
    local ok, record, err = persistence:load_account("acc-future")
    assert.is_false(ok)
    assert.is_nil(record)
    assert.are.equal("unsupported_schema_version", err)
    assert.are.equal("load_failed", persistence:get_status("acc-future"))
    assert.are.equal(999, account_store.data["acc-future"].gold_beans)

    local save_ok, _, save_err = persistence:update_account("acc-future", function(cur)
      cur.gold_beans = 0
      return cur
    end)
    assert.is_false(save_ok)
    assert.are.equal("account_not_loaded", save_err)
    assert.are.equal(999, account_store.data["acc-future"].gold_beans)

    account_store.data["acc-corrupt"] = "not-a-table"
    local corrupt_ok, _, corrupt_err = persistence:load_account("acc-corrupt")
    assert.is_false(corrupt_ok)
    assert.are.equal("corrupted_record", corrupt_err)
    assert.are.equal("not-a-table", account_store.data["acc-corrupt"])

    account_store.data["acc-legacy"] = {
      gold_beans = 42,
      lifetime_kill_count = 5,
      permanent_levels = { SPEED = 3 },
    }
    local legacy_ok, legacy_record = persistence:load_account("acc-legacy")
    assert.is_true(legacy_ok)
    assert.are.equal(ServerApp.Persistence.SCHEMA_VERSION, legacy_record.schema_version)
    assert.are.equal(42, legacy_record.gold_beans)
    assert.are.equal(5, legacy_record.lifetime_kill_count)
    assert.are.equal(3, legacy_record.permanent_levels.SPEED)
    assert.are.equal(0, legacy_record.permanent_levels.SNAKE_BODY)
  end)

  it("update_account 支持有限退避重试与冲突重入，返回副本不泄露可变缓存", function()
    local ds = FakeServices.DataStoreService.new()
    local account_store = ds:GetDataStore("snake_accounts", "global")
    local backoffs = {}
    local persistence = ServerApp.Persistence.new({
      account_store = make_account_port(account_store),
      max_retries = 2,
      backoff = function(attempt)
        backoffs[#backoffs + 1] = attempt
      end,
    })

    assert.is_true(persistence:load_account("acc-1"))
    account_store.update_failures = 2
    account_store.conflict_retries = 2
    local transform_calls = 0
    local ok, updated = persistence:update_account("acc-1", function(record)
      transform_calls = transform_calls + 1
      record.gold_beans = record.gold_beans + 10
      return record
    end)
    assert.is_true(ok)
    assert.are.same({ 1, 2 }, backoffs)
    assert.are.equal(3, transform_calls)
    assert.are.equal(10, updated.gold_beans)
    assert.are.equal(10, account_store.data["acc-1"].gold_beans)
    assert.are.equal(ServerApp.Persistence.SCHEMA_VERSION, account_store.data["acc-1"].schema_version)

    updated.gold_beans = 999
    assert.are.equal(10, persistence:get_account("acc-1").gold_beans)
  end)

  it("update_account 若在存储层遇到损坏记录则放弃更新且不覆盖原值", function()
    local ds = FakeServices.DataStoreService.new()
    local account_store = ds:GetDataStore("snake_accounts", "global")
    local persistence = ServerApp.Persistence.new({
      account_store = make_account_port(account_store),
      max_retries = 1,
    })

    assert.is_true(persistence:load_account("acc-race"))
    account_store.data["acc-race"] = {
      schema_version = ServerApp.Persistence.SCHEMA_VERSION + 5,
      gold_beans = 555,
    }
    local ok, _, err, aborted = persistence:update_account("acc-race", function(record)
      record.gold_beans = 1
      return record
    end)
    assert.is_false(ok)
    assert.is_true(aborted)
    assert.are.equal("unsupported_schema_version", err)
    assert.are.equal(555, account_store.data["acc-race"].gold_beans)
  end)

  it("榜单增量以账号 DataStore 为真源并写入 OrderedDataStore，投影失败时诚实报错", function()
    local ds = FakeServices.DataStoreService.new()
    local account_store = ds:GetDataStore("snake_accounts", "global")
    local kills_store = ds:GetOrderedDataStore("snake_kills", "global")
    local revives_store = ds:GetOrderedDataStore("snake_revives", "global")

    local persistence = ServerApp.Persistence.new({
      account_store = make_account_port(account_store),
      kills_store = make_ordered_port(kills_store),
      revives_store = make_ordered_port(revives_store),
      max_retries = 1,
    })

    assert.is_true(persistence:load_account("acc-1"))
    local kill_ok, total_kills = persistence:record_leaderboard_delta(
      Protocol.LEADERBOARD_BOARDS.KILLS,
      "acc-1",
      2
    )
    assert.is_true(kill_ok)
    assert.are.equal(2, total_kills)
    assert.are.equal(2, account_store.data["acc-1"].lifetime_kill_count)
    assert.are.equal(2, kills_store.data["acc-1"])

    revives_store.set_failures = 2
    local revive_ok, total_revives, revive_err = persistence:record_leaderboard_delta(
      Protocol.LEADERBOARD_BOARDS.REVIVES,
      "acc-1",
      1
    )
    assert.is_false(revive_ok)
    assert.are.equal(1, total_revives)
    assert.is_string(revive_err)
    assert.are.equal(1, account_store.data["acc-1"].lifetime_revive_count)
    assert.is_nil(revives_store.data["acc-1"])
    assert.is_true(#persistence:get_errors() >= 2)

    local sync_ok = persistence:set_leaderboard_value(
      Protocol.LEADERBOARD_BOARDS.REVIVES,
      "acc-1",
      total_revives
    )
    assert.is_true(sync_ok)
    assert.are.equal(1, revives_store.data["acc-1"])
  end)
end)
