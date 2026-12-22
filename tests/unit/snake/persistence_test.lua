local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local ServerApp = require("tests.support.server_gate_harness")
local Core = require("server.arena.api")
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

local function collect_sorted_entries(store, ascending, page_size)
  local pages = store:GetSortedAsync(ascending, page_size)
  local entries = {}
  while pages ~= nil do
    local page = pages:GetCurrentPage()
    for index = 1, #page do
      local item = page[index]
      entries[#entries + 1] = {
        account_id = item.Key,
        value = item.Value,
      }
    end
    if pages.IsFinished then
      break
    end
    local advanced = pages:AdvanceToNextPageAsync()
    if not advanced then
      break
    end
  end
  return entries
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
    list_async = function(ascending, page_size)
      local ok, entries_or_err = pcall(collect_sorted_entries, store, ascending, page_size)
      if not ok then
        return false, nil, tostring(entries_or_err)
      end
      return true, entries_or_err, nil
    end,
  }
end

describe("server.gate Persistence 持久化端口与重试", function()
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

  it("同一 delta_id 重复写入保持幂等，账号真源与榜单投影不重复累加", function()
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
    local first_ok, first_total = persistence:record_leaderboard_delta(
      Protocol.LEADERBOARD_BOARDS.KILLS,
      "acc-1",
      1,
      "ld:kills:100:1"
    )
    assert.is_true(first_ok)
    assert.are.equal(1, first_total)

    local second_ok, second_total = persistence:record_leaderboard_delta(
      Protocol.LEADERBOARD_BOARDS.KILLS,
      "acc-1",
      1,
      "ld:kills:100:1"
    )
    assert.is_true(second_ok)
    assert.are.equal(1, second_total)
    assert.are.equal(1, account_store.data["acc-1"].lifetime_kill_count)
    assert.are.equal(1, kills_store.data["acc-1"])
  end)

  it("榜单投影失败后保留待重试记录，修复存储后可幂等补写", function()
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
    kills_store.set_failures = 10
    local ok, total, err = persistence:record_leaderboard_delta(
      Protocol.LEADERBOARD_BOARDS.KILLS,
      "acc-1",
      1,
      "ld:kills:300:1"
    )
    assert.is_false(ok)
    assert.are.equal(1, total)
    assert.is_string(err)
    assert.are.equal(1, account_store.data["acc-1"].lifetime_kill_count)
    assert.is_nil(kills_store.data["acc-1"])

    kills_store.set_failures = 0
    local retry_ok, retry_err = persistence:retry_pending_leaderboards()
    assert.is_true(retry_ok, tostring(retry_err))
    assert.are.equal(1, account_store.data["acc-1"].lifetime_kill_count)
    assert.are.equal(1, kills_store.data["acc-1"])
  end)

  it("UpdateAsync 写入成功但响应失败后重试同一 delta_id 不重复累加", function()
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
    account_store.update_failures_after_write = 1
    local ok, total = persistence:record_leaderboard_delta(
      Protocol.LEADERBOARD_BOARDS.KILLS,
      "acc-1",
      1,
      "ld:kills:400:1"
    )
    assert.is_true(ok)
    assert.are.equal(1, total)
    assert.are.equal(1, account_store.data["acc-1"].lifetime_kill_count)
    assert.are.equal(1, kills_store.data["acc-1"])
    assert.is_true(#persistence:get_errors() >= 1)
  end)

  it("同一 delta_id 携带不同增量时按冲突拒绝且不污染真源、投影与版本", function()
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
    local first_ok, first_total = persistence:record_leaderboard_delta(
      Protocol.LEADERBOARD_BOARDS.KILLS,
      "acc-1",
      1,
      "ld:conflict:1"
    )
    assert.is_true(first_ok)
    assert.are.equal(1, first_total)

    local conflict_ok, conflict_total, conflict_err = persistence:record_leaderboard_delta(
      Protocol.LEADERBOARD_BOARDS.KILLS,
      "acc-1",
      2,
      "ld:conflict:1"
    )
    assert.is_false(conflict_ok)
    assert.are.equal(1, conflict_total)
    assert.are.equal("delta_id_conflict", conflict_err)
    assert.are.equal(1, account_store.data["acc-1"].lifetime_kill_count)
    assert.are.equal(1, kills_store.data["acc-1"])

    local snapshot_ok, snapshot, snapshot_err = persistence:read_leaderboard(
      Protocol.LEADERBOARD_BOARDS.KILLS
    )
    assert.is_true(snapshot_ok, tostring(snapshot_err))
    assert.are.equal(1, snapshot.data_version)

    local invalid_ok, _, invalid_err = persistence:record_leaderboard_delta(
      Protocol.LEADERBOARD_BOARDS.KILLS,
      "",
      1,
      "ld:invalid"
    )
    assert.is_false(invalid_ok)
    assert.are.equal("invalid_account_id", invalid_err)
    local no_pending_ok = persistence:retry_pending_leaderboards()
    assert.is_true(no_pending_ok)
  end)

  it("数据版本更新写入成功但响应失败后重试只推进一次", function()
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
    local update_calls = 0
    account_store.on_call = function(op)
      if op == "UpdateAsync" then
        update_calls = update_calls + 1
        if update_calls == 2 then
          account_store.update_failures_after_write = 1
        end
      end
    end

    local ok, total = persistence:record_leaderboard_delta(
      Protocol.LEADERBOARD_BOARDS.KILLS,
      "acc-1",
      1,
      "ld:meta:1"
    )
    assert.is_true(ok)
    assert.are.equal(1, total)
    assert.are.equal(1, account_store.data["acc-1"].lifetime_kill_count)
    assert.are.equal(1, kills_store.data["acc-1"])
    assert.is_true(#persistence:get_errors() >= 1)
    assert.is_true(update_calls >= 2)

    account_store.on_call = nil
    local snapshot_ok, snapshot, snapshot_err = persistence:read_leaderboard(
      Protocol.LEADERBOARD_BOARDS.KILLS
    )
    assert.is_true(snapshot_ok, tostring(snapshot_err))
    assert.are.equal(1, snapshot.data_version)
  end)

  it("集群榜单按数值降序与 account_id 升序确定性排序并携带持久化数据版本", function()
    local ds = FakeServices.DataStoreService.new()
    local account_store = ds:GetDataStore("snake_accounts", "global")
    local kills_store = ds:GetOrderedDataStore("snake_kills", "global")
    local revives_store = ds:GetOrderedDataStore("snake_revives", "global")
    kills_store.reverse_ties = true
    kills_store.max_page_size = 2

    local account_port = make_account_port(account_store)
    local kills_port = make_ordered_port(kills_store)
    local revives_port = make_ordered_port(revives_store)
    local persistence = ServerApp.Persistence.new({
      account_store = account_port,
      kills_store = kills_port,
      revives_store = revives_port,
      max_retries = 1,
    })

    assert.is_true(persistence:load_account("acc-1"))
    assert.is_true(persistence:record_leaderboard_delta(
      Protocol.LEADERBOARD_BOARDS.KILLS,
      "acc-1",
      1,
      "ld:kills:500:1"
    ))
    assert.is_true(persistence:record_leaderboard_delta(
      Protocol.LEADERBOARD_BOARDS.KILLS,
      "acc-1",
      1,
      "ld:kills:500:1"
    ))
    assert.is_true(persistence:load_account("acc-2"))
    assert.is_true(persistence:record_leaderboard_delta(
      Protocol.LEADERBOARD_BOARDS.KILLS,
      "acc-2",
      2,
      "ld:kills:501:1"
    ))
    kills_store.data["acc-z"] = 5
    kills_store.data["acc-b"] = 5
    kills_store.data["acc-a"] = 5
    kills_store.data["acc-top"] = 9

    local ok, snapshot, err = persistence:read_leaderboard(
      Protocol.LEADERBOARD_BOARDS.KILLS,
      4
    )
    assert.is_true(ok, tostring(err))
    assert.are.equal(Protocol.LEADERBOARD_BOARDS.KILLS, snapshot.board)
    assert.are.equal(2, snapshot.data_version)
    assert.are.same({
      { rank = 1, account_id = "acc-top", value = 9 },
      { rank = 2, account_id = "acc-a", value = 5 },
      { rank = 3, account_id = "acc-b", value = 5 },
      { rank = 4, account_id = "acc-z", value = 5 },
    }, snapshot.entries)

    local reloaded = ServerApp.Persistence.new({
      account_store = account_port,
      kills_store = kills_port,
      revives_store = revives_port,
      max_retries = 1,
    })
    local reload_ok, reloaded_snapshot, reload_err = reloaded:read_leaderboard(
      Protocol.LEADERBOARD_BOARDS.KILLS,
      10
    )
    assert.is_true(reload_ok, tostring(reload_err))
    assert.are.equal(2, reloaded_snapshot.data_version)
    assert.are.equal(6, #reloaded_snapshot.entries)
    assert.are.equal("acc-2", reloaded_snapshot.entries[5].account_id)
    assert.are.equal(2, reloaded_snapshot.entries[5].value)
    assert.are.equal("acc-1", reloaded_snapshot.entries[6].account_id)
    assert.are.equal(1, reloaded_snapshot.entries[6].value)
  end)

  it("榜单部分写入后重试：投影失败与版本更新失败补写时同一增量 ID 只计一次且数据版本不重复推进", function()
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
    local delta_id = "ld:run1:kills:10:acc-1:1"

    kills_store.set_failures = 10
    local first_ok, first_total, first_err = persistence:record_leaderboard_delta(
      Protocol.LEADERBOARD_BOARDS.KILLS,
      "acc-1",
      1,
      delta_id
    )
    assert.is_false(first_ok)
    assert.are.equal(1, first_total)
    assert.is_string(first_err)
    assert.are.equal(1, account_store.data["acc-1"].lifetime_kill_count)
    assert.is_nil(kills_store.data["acc-1"])
    local snap_after_proj_fail_ok, snap_after_proj_fail = persistence:read_leaderboard(
      Protocol.LEADERBOARD_BOARDS.KILLS
    )
    assert.is_true(snap_after_proj_fail_ok)
    assert.are.equal(0, snap_after_proj_fail.data_version)
    assert.are.same({}, snap_after_proj_fail.entries)

    kills_store.set_failures = 0
    local fail_meta_writes = true
    account_store.on_call = function(op, key)
      if fail_meta_writes and op == "UpdateAsync" and key ~= "acc-1" then
        account_store.update_failures = 1
      end
    end
    local retry_partial_ok, retry_partial_err = persistence:retry_pending_leaderboards()
    assert.is_false(retry_partial_ok)
    assert.is_string(retry_partial_err)
    assert.are.equal(1, account_store.data["acc-1"].lifetime_kill_count)
    assert.are.equal(1, kills_store.data["acc-1"])
    local snap_after_meta_fail_ok, snap_after_meta_fail = persistence:read_leaderboard(
      Protocol.LEADERBOARD_BOARDS.KILLS
    )
    assert.is_true(snap_after_meta_fail_ok)
    assert.are.equal(0, snap_after_meta_fail.data_version)
    assert.are.same({
      { rank = 1, account_id = "acc-1", value = 1 },
    }, snap_after_meta_fail.entries)

    fail_meta_writes = false
    account_store.on_call = nil
    local retry_ok, retry_err = persistence:retry_pending_leaderboards()
    assert.is_true(retry_ok, tostring(retry_err))
    assert.are.equal(1, account_store.data["acc-1"].lifetime_kill_count)
    assert.are.equal(1, kills_store.data["acc-1"])
    local snap_recovered_ok, snap_recovered = persistence:read_leaderboard(
      Protocol.LEADERBOARD_BOARDS.KILLS
    )
    assert.is_true(snap_recovered_ok)
    assert.are.equal(1, snap_recovered.data_version)
    assert.are.same({
      { rank = 1, account_id = "acc-1", value = 1 },
    }, snap_recovered.entries)

    assert.is_true(persistence:retry_pending_leaderboards())
    local replay_ok, replay_total = persistence:record_leaderboard_delta(
      Protocol.LEADERBOARD_BOARDS.KILLS,
      "acc-1",
      1,
      delta_id
    )
    assert.is_true(replay_ok)
    assert.are.equal(1, replay_total)
    assert.are.equal(1, account_store.data["acc-1"].lifetime_kill_count)
    assert.are.equal(1, kills_store.data["acc-1"])
    local snap_final_ok, snap_final = persistence:read_leaderboard(
      Protocol.LEADERBOARD_BOARDS.KILLS
    )
    assert.is_true(snap_final_ok)
    assert.are.equal(1, snap_final.data_version)
  end)

  it("同账号同榜同拍两条不同增量 ID 均被计入并分别推进数据版本", function()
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
    local first_kill_id = "ld:run1:kills:42:acc-1:1"
    local second_kill_id = "ld:run1:kills:42:acc-1:2"

    local ok1, total1, err1 = persistence:record_leaderboard_delta(
      Protocol.LEADERBOARD_BOARDS.KILLS,
      "acc-1",
      1,
      first_kill_id
    )
    assert.is_true(ok1, tostring(err1))
    assert.are.equal(1, total1)

    local ok2, total2, err2 = persistence:record_leaderboard_delta(
      Protocol.LEADERBOARD_BOARDS.KILLS,
      "acc-1",
      1,
      second_kill_id
    )
    assert.is_true(ok2, tostring(err2))
    assert.are.equal(2, total2)
    assert.are.equal(2, account_store.data["acc-1"].lifetime_kill_count)
    assert.are.equal(2, kills_store.data["acc-1"])

    local kills_snap_ok, kills_snap = persistence:read_leaderboard(
      Protocol.LEADERBOARD_BOARDS.KILLS
    )
    assert.is_true(kills_snap_ok)
    assert.are.equal(2, kills_snap.data_version)
    assert.are.same({
      { rank = 1, account_id = "acc-1", value = 2 },
    }, kills_snap.entries)

    local replay1_ok, replay1_total = persistence:record_leaderboard_delta(
      Protocol.LEADERBOARD_BOARDS.KILLS,
      "acc-1",
      1,
      first_kill_id
    )
    local replay2_ok, replay2_total = persistence:record_leaderboard_delta(
      Protocol.LEADERBOARD_BOARDS.KILLS,
      "acc-1",
      1,
      second_kill_id
    )
    assert.is_true(replay1_ok)
    assert.is_true(replay2_ok)
    assert.are.equal(2, replay1_total)
    assert.are.equal(2, replay2_total)
    assert.are.equal(2, account_store.data["acc-1"].lifetime_kill_count)
    assert.are.equal(2, kills_store.data["acc-1"])
    local kills_after_replay_ok, kills_after_replay = persistence:read_leaderboard(
      Protocol.LEADERBOARD_BOARDS.KILLS
    )
    assert.is_true(kills_after_replay_ok)
    assert.are.equal(2, kills_after_replay.data_version)

    assert.is_true(persistence:record_leaderboard_delta(
      Protocol.LEADERBOARD_BOARDS.REVIVES,
      "acc-1",
      1,
      "ld:run1:revives:42:acc-1:1"
    ))
    assert.is_true(persistence:record_leaderboard_delta(
      Protocol.LEADERBOARD_BOARDS.REVIVES,
      "acc-1",
      1,
      "ld:run1:revives:42:acc-1:2"
    ))
    assert.are.equal(2, account_store.data["acc-1"].lifetime_revive_count)
    assert.are.equal(2, revives_store.data["acc-1"])
    assert.are.equal(2, account_store.data["acc-1"].lifetime_kill_count)
    local revives_snap_ok, revives_snap = persistence:read_leaderboard(
      Protocol.LEADERBOARD_BOARDS.REVIVES
    )
    assert.is_true(revives_snap_ok)
    assert.are.equal(2, revives_snap.data_version)
    assert.are.same({
      { rank = 1, account_id = "acc-1", value = 2 },
    }, revives_snap.entries)
  end)
end)
