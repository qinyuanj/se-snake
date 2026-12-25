local Protocol = require("common.arena_messages.api").Protocol
local ServerApp = require("tests.support.server_gate_harness")
local Core = require("server.arena.api")
local Host = require("server.gate.api").Host
local FakeHost = require("tests.support.fake_host")
local FakeServices = require("tests.support.fake_services")
local HostTestHelpers = require("tests.support.host_test_helpers")
local PersistenceHelpers = require("tests.support.persistence_helpers")

local goods_raw_id = ServerApp.GoodsCatalog.get_raw_id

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

local function visit_sorted_entries(store, page_size, max_pages, visit)
  local pages = store:GetSortedAsync(false, page_size)
  for page_number = 1, max_pages do
    local page = pages:GetCurrentPage()
    for index = 1, #page do
      local item = page[index]
      if visit(item.Key, item.Value) then
        return true
      end
    end
    if pages.IsFinished then
      return true
    end
    if page_number < max_pages then
      assert(pages:AdvanceToNextPageAsync())
    end
  end
  return false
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
    list_async = function(page_size, max_pages, visit)
      local ok, complete_or_err = pcall(visit_sorted_entries, store, page_size, max_pages, visit)
      if not ok then
        return false, nil, tostring(complete_or_err)
      end
      return true, complete_or_err, nil
    end,
  }
end

local function new_persistence_env(max_retries)
  local ds = FakeServices.DataStoreService.new()
  local account_store = ds:GetDataStore("snake_accounts", "global")
  local kills_store = ds:GetOrderedDataStore("snake_kills", "global")
  local revives_store = ds:GetOrderedDataStore("snake_revives", "global")
  local persistence = ServerApp.Persistence.new({
    account_store = make_account_port(account_store),
    kills_store = make_ordered_port(kills_store),
    revives_store = make_ordered_port(revives_store),
    max_retries = max_retries or 1,
  })
  return {
    account_store = account_store,
    kills_store = kills_store,
    revives_store = revives_store,
    persistence = persistence,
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
    assert.are.equal(2, record.schema_version)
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
    local quote = sim:validate_purchase("acc-fail", Protocol.UPGRADES.SNAKE_BODY)
    assert.are.equal(0, quote.balance)
    assert.are.equal(3, quote.level)
  end)

  it("高版本与损坏记录拒载并阻止覆盖，无版本号旧记录兼容迁移至当前 schema", function()
    local ds = FakeServices.DataStoreService.new()
    local account_store = ds:GetDataStore("snake_accounts", "global")
    local persistence = ServerApp.Persistence.new({
      account_store = make_account_port(account_store),
      max_retries = 1,
    })

    account_store.data["acc-future"] = {
      schema_version = 3,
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
      permanent_levels = {
        SPEED = 3,
        LEGACY_UNKNOWN = 7,
        DEPRECATED_TAG = "old",
      },
    }
    local legacy_ok, legacy_record = persistence:load_account("acc-legacy")
    assert.is_true(legacy_ok)
    assert.are.equal(2, legacy_record.schema_version)
    assert.are.equal(42, legacy_record.gold_beans)
    assert.are.equal(5, legacy_record.lifetime_kill_count)
    assert.are.same({
      SNAKE_BODY = 0,
      SPEED = 3,
      SIZE = 0,
      MAGNET = 0,
      REVIVE_TIME_CARD = 0,
    }, legacy_record.permanent_levels)
    assert.is_nil(legacy_record.permanent_levels.LEGACY_UNKNOWN)
    assert.is_nil(legacy_record.permanent_levels.DEPRECATED_TAG)

    local legacy_ctx = persistence:get_account_context("acc-legacy")
    assert.are.same({
      gold_beans = 42,
      paradise_coins = 0,
      lifetime_revive_count = 0,
      permanent_levels = {
        SNAKE_BODY = 0,
        SPEED = 3,
        SIZE = 0,
        MAGNET = 0,
        REVIVE_TIME_CARD = 0,
      },
    }, legacy_ctx)
    local sim = Core.Simulation.new()
    local inject_ok, inject_err = sim:set_account_context("acc-legacy", legacy_ctx)
    assert.is_true(inject_ok, tostring(inject_err))

    local invalid_level_cases = {
      { key = "acc-bad-body-max", levels = { SNAKE_BODY = 100 } },
      { key = "acc-bad-card-max", levels = { REVIVE_TIME_CARD = 13 } },
      { key = "acc-bad-negative", levels = { SPEED = -1 } },
      { key = "acc-bad-float", levels = { SIZE = 1.5 } },
      { key = "acc-bad-string", levels = { MAGNET = "2" } },
    }
    for _, case in ipairs(invalid_level_cases) do
      account_store.data[case.key] = {
        schema_version = ServerApp.Persistence.SCHEMA_VERSION,
        gold_beans = 10,
        permanent_levels = case.levels,
      }
      local bad_ok, bad_record, bad_err = persistence:load_account(case.key)
      assert.is_false(bad_ok, case.key)
      assert.is_nil(bad_record)
      assert.are.equal("invalid_field:permanent_levels", bad_err)
      assert.are.equal("load_failed", persistence:get_status(case.key))
      assert.are.equal(10, account_store.data[case.key].gold_beans)
    end
  end)

  it("update_account 默认有限重试与冲突重入只提交一次增量且不泄露可变副本", function()
    local ds = FakeServices.DataStoreService.new()
    local account_store = ds:GetDataStore("snake_accounts", "global")
    local persistence = ServerApp.Persistence.new({
      account_store = make_account_port(account_store),
    })

    assert.is_true(persistence:load_account("acc-1"))
    account_store.update_failures = 2
    local transform_calls = 0
    local ok, updated = persistence:update_account("acc-1", function(record)
      transform_calls = transform_calls + 1
      record.gold_beans = record.gold_beans + 10
      return record
    end)
    assert.is_true(ok)
    assert.are.equal(1, transform_calls)
    assert.are.equal(10, updated.gold_beans)
    assert.are.equal(10, account_store.data["acc-1"].gold_beans)
    assert.are.equal(2, account_store.data["acc-1"].schema_version)

    transform_calls = 0
    account_store.conflict_retries = 2
    local conflict_ok, conflict_updated = persistence:update_account("acc-1", function(record)
      transform_calls = transform_calls + 1
      record.gold_beans = record.gold_beans + 10
      return record
    end)
    assert.is_true(conflict_ok)
    assert.are.equal(3, transform_calls)
    assert.are.equal(20, conflict_updated.gold_beans)
    assert.are.equal(20, account_store.data["acc-1"].gold_beans)

    conflict_updated.gold_beans = 999
    assert.are.equal(20, persistence:get_account_context("acc-1").gold_beans)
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
    local transform_called = false
    local ok, _, err, aborted = persistence:update_account("acc-race", function(record)
      transform_called = true
      record.gold_beans = 1
      return record
    end)
    assert.is_false(ok)
    assert.are.equal("unsupported_schema_version", err)
    assert.is_false(transform_called)
    assert.are.equal(555, account_store.data["acc-race"].gold_beans)
    assert.are.equal(ServerApp.Persistence.SCHEMA_VERSION + 5, account_store.data["acc-race"].schema_version)
    assert.is_true(aborted)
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
    local set_errors = 0
    for _, entry in ipairs(persistence:get_errors()) do
      if entry.op == "ordered_set_async" then
        set_errors = set_errors + 1
      end
    end
    assert.are.equal(2, set_errors)

    local sync_ok = persistence:set_leaderboard_value(
      Protocol.LEADERBOARD_BOARDS.REVIVES,
      "acc-1",
      1
    )
    assert.is_true(sync_ok)
    assert.are.equal(1, revives_store.data["acc-1"])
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

  it("榜单增量在落盘响应超时、投影与版本失败恢复及多 ID 重放时只计一次且不重复推进版本", function()
    -- 场景一：UpdateAsync 已落盘但响应超时，内部重试与同 delta_id 重放均不累加。
    local timeout_env = new_persistence_env(1)
    local timeout_p = timeout_env.persistence
    local timeout_account = timeout_env.account_store
    local timeout_kills = timeout_env.kills_store
    assert.is_true(timeout_p:load_account("acc-1"))
    timeout_account.update_failures_after_write = 1
    local timeout_ok, timeout_total = timeout_p:record_leaderboard_delta(
      Protocol.LEADERBOARD_BOARDS.KILLS,
      "acc-1",
      1,
      "ld:write-timeout:1"
    )
    assert.is_true(timeout_ok)
    assert.are.equal(1, timeout_total)
    assert.is_true(#timeout_p:get_errors() >= 1)
    local replay_timeout_ok, replay_timeout_total = timeout_p:record_leaderboard_delta(
      Protocol.LEADERBOARD_BOARDS.KILLS,
      "acc-1",
      1,
      "ld:write-timeout:1"
    )
    assert.is_true(replay_timeout_ok)
    assert.are.equal(1, replay_timeout_total)
    assert.are.equal(1, timeout_account.data["acc-1"].lifetime_kill_count)
    assert.are.equal(1, timeout_kills.data["acc-1"])
    local timeout_snap_ok, timeout_snap = timeout_p:read_leaderboard(
      Protocol.LEADERBOARD_BOARDS.KILLS
    )
    assert.is_true(timeout_snap_ok)
    assert.are.equal(1, timeout_snap.data_version)

    -- 场景二：投影失败保留待补写，修复投影后版本写入失败，再次补写与重放均保持单次计数。
    local env = new_persistence_env(1)
    local persistence = env.persistence
    local account_store = env.account_store
    local kills_store = env.kills_store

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

    -- 场景三：数据版本 UpdateAsync 落盘后响应失败，内部重试只推进一次版本。
    local version_env = new_persistence_env(1)
    local version_p = version_env.persistence
    local version_account = version_env.account_store
    assert.is_true(version_p:load_account("acc-1"))
    local update_calls = 0
    version_account.on_call = function(op)
      if op == "UpdateAsync" then
        update_calls = update_calls + 1
        if update_calls == 2 then
          version_account.update_failures_after_write = 1
        end
      end
    end
    local version_ok, version_total = version_p:record_leaderboard_delta(
      Protocol.LEADERBOARD_BOARDS.KILLS,
      "acc-1",
      1,
      "ld:meta:1"
    )
    assert.is_true(version_ok)
    assert.are.equal(1, version_total)
    version_account.on_call = nil
    assert.is_true(update_calls >= 2)
    assert.is_true(#version_p:get_errors() >= 1)
    assert.are.equal(1, version_account.data["acc-1"].lifetime_kill_count)
    assert.are.equal(1, version_env.kills_store.data["acc-1"])
    local version_snap_ok, version_snap = version_p:read_leaderboard(
      Protocol.LEADERBOARD_BOARDS.KILLS
    )
    assert.is_true(version_snap_ok)
    assert.are.equal(1, version_snap.data_version)

    -- 场景四：不同增量 ID 分别计数并分别推进版本，重放不重复累加且跨榜计数隔离。
    local multi_env = new_persistence_env(1)
    local multi_p = multi_env.persistence
    local first_kill_id = "ld:run1:kills:42:acc-1:1"
    local second_kill_id = "ld:run1:kills:42:acc-1:2"
    assert.is_true(multi_p:load_account("acc-1"))
    local multi_first_ok, multi_first_total = multi_p:record_leaderboard_delta(
      Protocol.LEADERBOARD_BOARDS.KILLS, "acc-1", 1, first_kill_id
    )
    local multi_second_ok, multi_second_total = multi_p:record_leaderboard_delta(
      Protocol.LEADERBOARD_BOARDS.KILLS, "acc-1", 1, second_kill_id
    )
    assert.is_true(multi_first_ok)
    assert.is_true(multi_second_ok)
    assert.are.equal(1, multi_first_total)
    assert.are.equal(2, multi_second_total)

    local ok1, total1 = multi_p:record_leaderboard_delta(
      Protocol.LEADERBOARD_BOARDS.KILLS,
      "acc-1",
      1,
      first_kill_id
    )
    local ok2, total2 = multi_p:record_leaderboard_delta(
      Protocol.LEADERBOARD_BOARDS.KILLS,
      "acc-1",
      1,
      second_kill_id
    )
    assert.is_true(ok1)
    assert.is_true(ok2)
    assert.are.equal(2, total1)
    assert.are.equal(2, total2)
    assert.are.equal(2, multi_env.account_store.data["acc-1"].lifetime_kill_count)
    assert.are.equal(2, multi_env.kills_store.data["acc-1"])

    local kills_snap_ok, kills_snap = multi_p:read_leaderboard(
      Protocol.LEADERBOARD_BOARDS.KILLS
    )
    assert.is_true(kills_snap_ok)
    assert.are.equal(2, kills_snap.data_version)

    assert.is_true(multi_p:record_leaderboard_delta(
      Protocol.LEADERBOARD_BOARDS.REVIVES,
      "acc-1",
      1,
      "ld:run1:revives:42:acc-1:1"
    ))
    assert.is_true(multi_p:record_leaderboard_delta(
      Protocol.LEADERBOARD_BOARDS.REVIVES,
      "acc-1",
      1,
      "ld:run1:revives:42:acc-1:2"
    ))
    assert.are.equal(2, multi_env.account_store.data["acc-1"].lifetime_revive_count)
    assert.are.equal(2, multi_env.revives_store.data["acc-1"])
    assert.are.equal(2, multi_env.account_store.data["acc-1"].lifetime_kill_count)
    local revives_snap_ok, revives_snap = multi_p:read_leaderboard(
      Protocol.LEADERBOARD_BOARDS.REVIVES
    )
    assert.is_true(revives_snap_ok)
    assert.are.equal(2, revives_snap.data_version)
    assert.are.same({
      { rank = 1, account_id = "acc-1", value = 2 },
    }, revives_snap.entries)
    local kills_after_revive_ok, kills_after_revive = multi_p:read_leaderboard(
      Protocol.LEADERBOARD_BOARDS.KILLS
    )
    assert.is_true(kills_after_revive_ok)
    assert.are.equal(2, kills_after_revive.data_version)
  end)

  it("read_leaderboard 跳过不符合协议 token 字符集的历史脏键且快照可直接编码", function()
    local ds = FakeServices.DataStoreService.new()
    local account_store = ds:GetDataStore("snake_accounts", "global")
    local kills_store = ds:GetOrderedDataStore("snake_kills", "global")
    local revives_store = ds:GetOrderedDataStore("snake_revives", "global")
    kills_store.data["aV4hRPE8g+TBOOTX"] = 99
    kills_store.data["has space"] = 88
    kills_store.data["bad/slash"] = 77
    kills_store.data["_b64_YVY0aFJQRThnK1RCT09UWA"] = 10
    kills_store.data["acc-clean"] = 5

    local persistence = ServerApp.Persistence.new({
      account_store = make_account_port(account_store),
      kills_store = make_ordered_port(kills_store),
      revives_store = make_ordered_port(revives_store),
      max_retries = 1,
    })
    local ok, snapshot, err = persistence:read_leaderboard(Protocol.LEADERBOARD_BOARDS.KILLS, 10)
    assert.is_true(ok, tostring(err))
    assert.are.same({
      { rank = 1, account_id = "_b64_YVY0aFJQRThnK1RCT09UWA", value = 10 },
      { rank = 2, account_id = "acc-clean", value = 5 },
    }, snapshot.entries)
    local message = assert(Protocol.new_message(Protocol.MESSAGE_TYPES.LEADERBOARD, 1, snapshot))
    assert.is_string(assert(Protocol.encode(message)))
  end)

  it("经 Host 门面读取含缺失项与未知永久强化键的旧档并保持 v3 复活商城条目顺序与购买落盘", function()
    local fake = FakeHost.new()
    fake:install()
    local ok, err = pcall(function()
      local account_store = fake:account_store()
      account_store.data["acc-host-legacy"] = {
        gold_beans = 50,
        lifetime_kill_count = 2,
        permanent_levels = {
          SPEED = 3,
          REVIVE_TIME_CARD = 12,
          LEGACY_UNKNOWN = 9,
          OLD_META = "v0",
        },
      }
      PersistenceHelpers.mount_with_gm()
      local player = fake:make_player("acc-host-legacy")
      PersistenceHelpers.spawn_board_player(fake, player)
      assert.are.equal("loaded", Host.get_account_status("acc-host-legacy"))

      PersistenceHelpers.wait_until_revive_waiting(fake, player)
      local snapshot, raw_entry = HostTestHelpers.latest_snapshot_for(fake, player, { include_broadcast = true })
      assert.is_not_nil(snapshot)
      assert.is_not_nil(raw_entry)

      local lp = snapshot.local_player
      assert.is_not_nil(lp)
      assert.are.same({
        SNAKE_BODY = 0,
        SPEED = 3,
        SIZE = 0,
        MAGNET = 0,
        REVIVE_TIME_CARD = 12,
      }, lp.upgrades)
      assert.are.same({
        SNAKE_BODY = { level = 0, max_level = 99, price_gold_beans = 5, at_max_level = false },
        SPEED = { level = 3, max_level = 30, price_gold_beans = 15, at_max_level = false },
        SIZE = { level = 0, max_level = 30, price_gold_beans = 10, at_max_level = false },
        MAGNET = { level = 0, max_level = 30, price_gold_beans = 20, at_max_level = false },
        REVIVE_TIME_CARD = { level = 12, max_level = 12, price_gold_beans = 5, at_max_level = true },
      }, lp.shop)

      assert.are.equal(Protocol.VERSION, raw_entry.payload.version)
      local shop_segment = assert(raw_entry.payload.wire:match('"shop":%b{}'))
      local expected_order = { "SNAKE_BODY", "SPEED", "SIZE", "MAGNET", "REVIVE_TIME_CARD" }
      local prev_pos = 0
      for _, key in ipairs(expected_order) do
        local pos = assert(shop_segment:find('"' .. key .. '":', 1, true), "缺少商城条目: " .. key)
        assert.is_true(pos > prev_pos, "v3 复活商城条目顺序漂移: " .. key)
        prev_pos = pos
      end

      HostTestHelpers.send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 3, {
        request_id = "legacy-buy-size-1",
        product = Protocol.UPGRADES.SIZE,
      }))
      fake.commodity_service:complete_purchase(goods_raw_id(Protocol.UPGRADES.SIZE), 1, player)

      assert.are.same({
        SNAKE_BODY = 0,
        SPEED = 3,
        SIZE = 1,
        MAGNET = 0,
        REVIVE_TIME_CARD = 12,
      }, account_store.data["acc-host-legacy"].permanent_levels)
    end)
    Host.dispose()
    fake:uninstall()
    assert.is_true(ok, tostring(err))
  end)
end)
