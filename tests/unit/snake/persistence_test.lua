local Protocol = require("common.arena_messages.api").Protocol
local Core = require("server.arena.api")
local Host = require("server.gate.api").Host
local H = require("tests.support.arena_test_helpers")
local FakeHost = require("tests.support.fake_host")
local FakeServices = require("tests.support.fake_services")
local HH = require("tests.support.host_test_helpers")
local ServerApp = require("tests.support.server_gate_harness")

local KILLS, REVIVES = Protocol.LEADERBOARD_BOARDS.KILLS, Protocol.LEADERBOARD_BOARDS.REVIVES
local SCHEMA_V, raw_id = ServerApp.Persistence.SCHEMA_VERSION, ServerApp.GoodsCatalog.get_raw_id
local eq, same, fields, ok_t = assert.are.equal, assert.are.same, H.assert_fields, assert.is_true

local function bind(fn, target)
  return function(...)
    local ok, res = pcall(fn, target, ...)
    if not ok then return false, nil, tostring(res) end
    return true, res, nil
  end
end

local function visit_sorted(store, page_size, max_pages, visit)
  local pages = store:GetSortedAsync(false, page_size)
  for n = 1, max_pages do
    local page = pages:GetCurrentPage()
    for i = 1, #page do
      if visit(page[i].Key, page[i].Value) then return true end
    end
    if pages.IsFinished then return true end
    if n < max_pages then assert(pages:AdvanceToNextPageAsync()) end
  end
  return false
end

local function new_env(max_retries, preload)
  local ds = FakeServices.DataStoreService.new()
  local acc = ds:GetDataStore("snake_accounts", "global")
  local kills = ds:GetOrderedDataStore("snake_kills", "global")
  local revives = ds:GetOrderedDataStore("snake_revives", "global")
  local ports = {
    account_store = { get_async = bind(acc.GetAsync, acc), update_async = bind(acc.UpdateAsync, acc) },
    kills_store = { set_async = bind(kills.SetAsync, kills), list_async = bind(visit_sorted, kills) },
    revives_store = { set_async = bind(revives.SetAsync, revives), list_async = bind(visit_sorted, revives) },
    max_retries = max_retries,
  }
  local p = ServerApp.Persistence.new(ports)
  if preload ~= nil then ok_t(p:load_account(preload)) end
  return p, acc, kills, revives, ports
end

local function assert_board(p, board, ver, entries, limit)
  local ok, snap, err = p:read_leaderboard(board, limit)
  ok_t(ok, tostring(err))
  fields(snap, { board = board, data_version = ver })
  if entries ~= nil then same(entries, snap.entries) end
  return snap
end

local function run_deltas(p, list)
  for _, d in ipairs(list) do
    local ok, tot = p:record_leaderboard_delta(d[1], d[2], d[3], d[4])
    ok_t(ok)
    if d[5] ~= nil then eq(d[5], tot) end
  end
end

local function assert_load_fail(p, acc, key, exp_err, exp_gold)
  local ok, rec, err = p:load_account(key)
  assert.is_nil(rec)
  same({ false, exp_err, "load_failed" }, { ok, err, p:get_status(key) })
  if exp_gold ~= nil then eq(exp_gold, acc.data[key].gold_beans) end
end

local function assert_upd_blocked(p, key)
  local ok, _, err = p:update_account(key, function(cur)
    cur.gold_beans = 0
    return cur
  end)
  same({ false, "account_not_loaded" }, { ok, err })
end

local function chk_k(p, acc, kills, v, ver, entries)
  same({ v, v }, { acc.data["acc-1"].lifetime_kill_count, kills.data["acc-1"] })
  assert_board(p, KILLS, ver, entries)
end

describe("server.gate Persistence 持久化端口与重试", function()
  it("账号加载默认记录、读失败阻断写回、高版本与损坏拒载及旧档兼容迁移", function()
    local p, acc = new_env(2)
    local ok, rec, err = p:load_account("acc-new")
    ok_t(ok, tostring(err))
    fields(rec, {
      schema_version = 2, gold_beans = 0, paradise_coins = 0, lifetime_kill_count = 0, lifetime_revive_count = 0,
    })
    eq("loaded", p:get_status("acc-new"))
    assert.is_nil(acc.data["acc-new"])

    local lv = { SNAKE_BODY = 3, SPEED = 2, SIZE = 1, MAGNET = 4, REVIVE_TIME_CARD = 2 }
    acc.data["acc-fail"], acc.get_failures = {
      schema_version = SCHEMA_V, gold_beans = 88, paradise_coins = 200,
      lifetime_kill_count = 12, lifetime_revive_count = 7, permanent_levels = lv,
    }, 3
    local l_ok, l_rec, l_err = p:load_account("acc-fail")
    assert.is_nil(l_rec)
    same({ false, "string", "load_failed", 3 }, { l_ok, type(l_err), p:get_status("acc-fail"), #p:get_errors() })
    assert_upd_blocked(p, "acc-fail")
    same({ 88, 0 }, { acc.data["acc-fail"].gold_beans, HH.count_store_calls(acc, "UpdateAsync") })
    local r_ok, r_rec = p:load_account("acc-fail")
    local ctx, sim = p:get_account_context("acc-fail"), Core.Simulation.new()
    same({ true, "loaded", 88, 3 }, {
      r_ok, p:get_status("acc-fail"), r_rec.gold_beans, r_rec.permanent_levels.SNAKE_BODY,
    })
    fields(ctx, { gold_beans = 88, paradise_coins = 200, lifetime_revive_count = 7, permanent_levels = lv })
    local inj_ok, inj_err = sim:set_account_context("acc-fail", ctx)
    ok_t(inj_ok, tostring(inj_err))
    fields(sim:validate_purchase("acc-fail", Protocol.UPGRADES.SNAKE_BODY), { balance = 0, level = 3 })

    local p2, acc2 = new_env(1)
    acc2.data["acc-future"], acc2.data["acc-corrupt"] = { schema_version = 3, gold_beans = 999 }, "not-a-table"
    assert_load_fail(p2, acc2, "acc-future", "unsupported_schema_version", 999)
    assert_upd_blocked(p2, "acc-future")
    assert_load_fail(p2, acc2, "acc-corrupt", "corrupted_record")
    same({ 999, "not-a-table" }, { acc2.data["acc-future"].gold_beans, acc2.data["acc-corrupt"] })

    acc2.data["acc-legacy"] = {
      gold_beans = 42, lifetime_kill_count = 5,
      permanent_levels = { SPEED = 3, LEGACY_UNKNOWN = 7, DEPRECATED_TAG = "old" },
    }
    local leg_ok, leg_rec = p2:load_account("acc-legacy")
    local exp_lvl = { SNAKE_BODY = 0, SPEED = 3, SIZE = 0, MAGNET = 0, REVIVE_TIME_CARD = 0 }
    ok_t(leg_ok)
    fields(leg_rec, { schema_version = 2, gold_beans = 42, lifetime_kill_count = 5, permanent_levels = exp_lvl })
    fields(leg_rec.permanent_levels, { LEGACY_UNKNOWN = H.NIL, DEPRECATED_TAG = H.NIL })
    local lctx = p2:get_account_context("acc-legacy")
    fields(lctx, { gold_beans = 42, paradise_coins = 0, lifetime_revive_count = 0, permanent_levels = exp_lvl })
    local i2_ok, i2_err = Core.Simulation.new():set_account_context("acc-legacy", lctx)
    ok_t(i2_ok, tostring(i2_err))
    for _, c in ipairs({
      { "acc-bad-body-max", { SNAKE_BODY = 100 } }, { "acc-bad-card-max", { REVIVE_TIME_CARD = 13 } },
      { "acc-bad-negative", { SPEED = -1 } }, { "acc-bad-float", { SIZE = 1.5 } },
      { "acc-bad-string", { MAGNET = "2" } },
    }) do
      acc2.data[c[1]] = { schema_version = SCHEMA_V, gold_beans = 10, permanent_levels = c[2] }
      assert_load_fail(p2, acc2, c[1], "invalid_field:permanent_levels", 10)
    end
  end)

  it("update_account 有限重试、冲突重入、副本隔离与损坏记录中止更新", function()
    local p, acc = new_env(nil, "acc-1")
    local calls = 0

    local function add10(rec)
      calls, rec.gold_beans = calls + 1, rec.gold_beans + 10
      return rec
    end

    acc.update_failures = 2
    local ok, upd = p:update_account("acc-1", add10)
    same({ true, 1, 10, 10, 2 }, {
      ok, calls, upd.gold_beans, acc.data["acc-1"].gold_beans, acc.data["acc-1"].schema_version,
    })
    calls, acc.conflict_retries = 0, 2
    local c_ok, c_upd = p:update_account("acc-1", add10)
    same({ true, 3, 20, 20 }, { c_ok, calls, c_upd.gold_beans, acc.data["acc-1"].gold_beans })
    c_upd.gold_beans = 999
    eq(20, p:get_account_context("acc-1").gold_beans)

    local p2, acc2 = new_env(1, "acc-race")
    acc2.data["acc-race"] = { schema_version = SCHEMA_V + 5, gold_beans = 555 }
    local called = false
    local r_ok, _, r_err, aborted = p2:update_account("acc-race", function(rec)
      called, rec.gold_beans = true, 1
      return rec
    end)
    same({ false, "unsupported_schema_version", false, true }, { r_ok, r_err, called, aborted })
    fields(acc2.data["acc-race"], { gold_beans = 555, schema_version = SCHEMA_V + 5 })
  end)

  it("榜单增量真源、投影失败、冲突拒绝、排序版本、脏键过滤与四场景幂等", function()
    local p, acc, kills, revives = new_env(1, "acc-1")
    run_deltas(p, { { KILLS, "acc-1", 2, nil, 2 } })
    same({ 2, 2 }, { acc.data["acc-1"].lifetime_kill_count, kills.data["acc-1"] })
    revives.set_failures = 2
    local r_ok, r_tot, r_err = p:record_leaderboard_delta(REVIVES, "acc-1", 1)
    local set_errs = 0
    for _, e in ipairs(p:get_errors()) do
      if e.op == "ordered_set_async" then set_errs = set_errs + 1 end
    end
    assert.is_nil(revives.data["acc-1"])
    same({ false, 1, "string", 2, 1 }, {
      r_ok, r_tot, type(r_err), set_errs, acc.data["acc-1"].lifetime_revive_count,
    })
    local sync_ok = p:set_leaderboard_value(REVIVES, "acc-1", 1)
    same({ true, 1 }, { sync_ok, revives.data["acc-1"] })

    local pc, ac, kc = new_env(1, "acc-1")
    run_deltas(pc, { { KILLS, "acc-1", 1, "ld:conflict:1", 1 } })
    local ok2, t2, err2 = pc:record_leaderboard_delta(KILLS, "acc-1", 2, "ld:conflict:1")
    local ok3, _, err3 = pc:record_leaderboard_delta(KILLS, "", 1, "ld:invalid")
    local idle = pc:retry_pending_leaderboards()
    same({ false, 1, "delta_id_conflict", false, "invalid_account_id", true }, { ok2, t2, err2, ok3, err3, idle })
    chk_k(pc, ac, kc, 1, 1)

    local ps, _, ks, _, ports = new_env(1, "acc-1")
    ks.reverse_ties, ks.max_page_size = true, 2
    ok_t(ps:load_account("acc-2"))
    run_deltas(ps, {
      { KILLS, "acc-1", 1, "ld:kills:500:1" }, { KILLS, "acc-1", 1, "ld:kills:500:1" },
      { KILLS, "acc-2", 2, "ld:kills:501:1" },
    })
    ks.data["acc-z"], ks.data["acc-b"], ks.data["acc-a"], ks.data["acc-top"] = 5, 5, 5, 9
    assert_board(ps, KILLS, 2, {
      { rank = 1, account_id = "acc-top", value = 9 }, { rank = 2, account_id = "acc-a", value = 5 },
      { rank = 3, account_id = "acc-b", value = 5 }, { rank = 4, account_id = "acc-z", value = 5 },
    }, 4)
    local snap = assert_board(ServerApp.Persistence.new(ports), KILLS, 2, nil, 10)
    eq(6, #snap.entries)
    fields(snap.entries[5], { account_id = "acc-2", value = 2 })
    fields(snap.entries[6], { account_id = "acc-1", value = 1 })

    local pd, _, kd = new_env(1)
    kd.data["aV4hRPE8g+TBOOTX"], kd.data["has space"], kd.data["bad/slash"] = 99, 88, 77
    kd.data["_b64_YVY0aFJQRThnK1RCT09UWA"], kd.data["acc-clean"] = 10, 5
    local dsnap = assert_board(pd, KILLS, 0, {
      { rank = 1, account_id = "_b64_YVY0aFJQRThnK1RCT09UWA", value = 10 },
      { rank = 2, account_id = "acc-clean", value = 5 },
    }, 10)
    local lb_m = assert(Protocol.new_message(Protocol.MESSAGE_TYPES.LEADERBOARD, 1, dsnap))
    assert.is_string(assert(Protocol.encode(lb_m)))

    local tp, ta, tk = new_env(1, "acc-1")
    ta.update_failures_after_write = 1
    run_deltas(tp, { { KILLS, "acc-1", 1, "ld:write-timeout:1", 1 }, { KILLS, "acc-1", 1, "ld:write-timeout:1", 1 } })
    ok_t(#tp:get_errors() >= 1)
    chk_k(tp, ta, tk, 1, 1)

    local ip, ia, ik = new_env(1, "acc-1")
    local did, one = "ld:run1:kills:10:acc-1:1", { { rank = 1, account_id = "acc-1", value = 1 } }
    ik.set_failures = 10
    local f_ok, f_tot, f_err = ip:record_leaderboard_delta(KILLS, "acc-1", 1, did)
    assert.is_nil(ik.data["acc-1"])
    same({ false, 1, "string", 1 }, { f_ok, f_tot, type(f_err), ia.data["acc-1"].lifetime_kill_count })
    assert_board(ip, KILLS, 0, {})
    ik.set_failures = 0
    ia.on_call = function(op, key)
      if op == "UpdateAsync" and key ~= "acc-1" then ia.update_failures = 1 end
    end
    local p_ok, p_err = ip:retry_pending_leaderboards()
    same({ false, "string" }, { p_ok, type(p_err) })
    chk_k(ip, ia, ik, 1, 0, one)
    ia.on_call = nil
    ok_t(ip:retry_pending_leaderboards())
    assert_board(ip, KILLS, 1, one)
    ok_t(ip:retry_pending_leaderboards())
    run_deltas(ip, { { KILLS, "acc-1", 1, did, 1 } })
    chk_k(ip, ia, ik, 1, 1)

    local vp, va, vk = new_env(1, "acc-1")
    local u_calls = 0
    va.on_call = function(op)
      if op == "UpdateAsync" then
        u_calls = u_calls + 1
        if u_calls == 2 then va.update_failures_after_write = 1 end
      end
    end
    run_deltas(vp, { { KILLS, "acc-1", 1, "ld:meta:1", 1 } })
    va.on_call = nil
    ok_t(u_calls >= 2 and #vp:get_errors() >= 1)
    chk_k(vp, va, vk, 1, 1)

    local mp, ma, mk, mr = new_env(1, "acc-1")
    local id1, id2 = "ld:run1:kills:42:acc-1:1", "ld:run1:kills:42:acc-1:2"
    run_deltas(mp, {
      { KILLS, "acc-1", 1, id1, 1 }, { KILLS, "acc-1", 1, id2, 2 },
      { KILLS, "acc-1", 1, id1, 2 }, { KILLS, "acc-1", 1, id2, 2 },
      { REVIVES, "acc-1", 1, "ld:run1:revives:42:acc-1:1" }, { REVIVES, "acc-1", 1, "ld:run1:revives:42:acc-1:2" },
    })
    chk_k(mp, ma, mk, 2, 2)
    same({ 2, 2 }, { ma.data["acc-1"].lifetime_revive_count, mr.data["acc-1"] })
    assert_board(mp, REVIVES, 2, { { rank = 1, account_id = "acc-1", value = 2 } })
  end)

  it("经 Host 门面读取旧档并保持 v3 复活商城条目顺序与购买落盘", function()
    local fake = FakeHost.new()
    fake:install()
    local ok, err = pcall(function()
      local acc = fake:account_store()
      acc.data["acc-host-legacy"] = {
        gold_beans = 50, lifetime_kill_count = 2,
        permanent_levels = { SPEED = 3, REVIVE_TIME_CARD = 12, LEGACY_UNKNOWN = 9, OLD_META = "v0" },
      }
      HH.mount_with_gm()
      local p = fake:make_player("acc-host-legacy")
      HH.spawn_board_player(fake, p)
      eq("loaded", Host.get_account_status("acc-host-legacy"))
      HH.wait_until_revive_waiting(fake, p)
      local snap, raw = HH.latest_snapshot_any(fake, p)
      assert.is_not_nil(raw)
      local exp_shop, seg, prev = {}, assert(raw.payload.wire:match('"shop":%b{}')), 0
      for _, sp in ipairs({
        { "SNAKE_BODY", 0, 99, 5, false }, { "SPEED", 3, 30, 15, false }, { "SIZE", 0, 30, 10, false },
        { "MAGNET", 0, 30, 20, false }, { "REVIVE_TIME_CARD", 12, 12, 5, true },
      }) do
        exp_shop[sp[1]] = { level = sp[2], max_level = sp[3], price_gold_beans = sp[4], at_max_level = sp[5] }
        local pos = assert(seg:find('"' .. sp[1] .. '":', 1, true), "缺少商城条目: " .. sp[1])
        ok_t(pos > prev, "v3 复活商城条目顺序漂移: " .. sp[1])
        prev = pos
      end
      fields(assert(assert(snap).local_player), {
        upgrades = { SNAKE_BODY = 0, SPEED = 3, SIZE = 0, MAGNET = 0, REVIVE_TIME_CARD = 12 }, shop = exp_shop,
      })
      eq(Protocol.VERSION, raw.payload.version)
      HH.send_command_as(fake, p, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 3, {
        request_id = "legacy-buy-size-1", product = Protocol.UPGRADES.SIZE,
      }))
      fake.commodity_service:complete_purchase(raw_id(Protocol.UPGRADES.SIZE), 1, p)
      same(
        { SNAKE_BODY = 0, SPEED = 3, SIZE = 1, MAGNET = 0, REVIVE_TIME_CARD = 12 },
        acc.data["acc-host-legacy"].permanent_levels
      )
    end)
    Host.dispose()
    fake:uninstall()
    ok_t(ok, tostring(err))
  end)
end)
