local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Host = require("server.gate.api").Host
local H = require("tests.support.arena_test_helpers")
local FakeHost = require("tests.support.fake_host")
local HH = require("tests.support.host_test_helpers")
local GoodsCatalog = require("tests.support.server_gate_harness").GoodsCatalog

local Config, Formulas, DevConfig = Kernel.Config, Kernel.Formulas, Kernel.DevConfig
local CH, MT = Protocol.CHANNELS, Protocol.MESSAGE_TYPES
local UP, MD, RS = Protocol.UPGRADES, Protocol.REVIVE_MODES, Protocol.REJECTION_REASONS
local KILLS, REVIVES = Protocol.LEADERBOARD_BOARDS.KILLS, Protocol.LEADERBOARD_BOARDS.REVIVES
local META, STEP_S = "__snake_leaderboard_meta__", 1 / Config.TICK_RATE
local SNAP_S, COIN_P = STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS, Config.REVIVE.PARADISE_COIN_REVIVE_PRICE
local raw_id = GoodsCatalog.get_raw_id
local eq, same, fields, ok_t = assert.are.equal, assert.are.same, H.assert_fields, assert.is_true
local cnt, wait_w, adv_s = HH.count_store_calls, HH.wait_until_revive_waiting, HH.advance_snapshots
local has_err, st_of = HH.has_purchase_error, Host.get_account_status
local errs_of, retry_lb = Host.get_account_errors, Host.retry_pending_leaderboards

describe("server.gate Host 榜单档案持久化与写队列幂等归属", function()
  local fake, acc_s, kills_s, rev_s, com, close_tasks, orig_gm

  local function cleanup()
    if fake == nil then return end
    Host.dispose()
    DevConfig.GM_ENABLED = orig_gm
    if close_tasks ~= nil then close_tasks() end
    fake:uninstall()
    fake, close_tasks = nil, nil
  end

  local function reset()
    cleanup()
    orig_gm = DevConfig.GM_ENABLED
    fake = FakeHost.new()
    fake:install()
    acc_s, kills_s = fake:account_store(), fake:ordered_store("snake_kills")
    rev_s, com = fake:ordered_store("snake_revives"), fake.commodity_service
  end

  before_each(reset)

  after_each(cleanup)

  local function y_tasks()
    local resume
    resume, close_tasks = HH.install_yielding_task(fake)
    return resume
  end

  local function y_once(st, op, key)
    st.on_call = function(cur_op, cur_key)
      if cur_op == op and (key == nil or cur_key == key) then
        st.on_call = nil
        coroutine.yield()
      end
    end
  end

  local function y_after(st, method, pred)
    local orig = st[method]
    st[method] = function(s, k, a)
      local res = orig(s, k, a)
      if pred(k) then
        s[method] = orig
        coroutine.yield()
      end
      return res
    end
  end

  local function lp(p)
    return assert(HH.latest_snapshot_any(fake, p)).local_player
  end

  local function last_dec(ch)
    local out = fake:outbound(ch)
    return assert(Protocol.decode_payload(out[#out].payload)), out[#out]
  end

  local function obs_ch(ch, full)
    return HH.observe_signal(fake:remote(ch).OnClientEvent, {
      transform = function(wire)
        if full then return assert(Protocol.decode(wire)) end
        return assert(Protocol.decode_payload(wire))
      end,
    })
  end

  local function prep_rev(ids)
    local specs = {}
    for i, id in ipairs(ids) do specs[i] = { account_id = id, paradise_coins = COIN_P, color_index = 1 } end
    local ps = HH.mount_and_spawn(fake, specs, { gm = true })
    wait_w(fake, ps)
    return ps
  end

  local function spawn_w(g, c)
    local _, p = HH.spawn_waiting_player(fake, g or 0, c or 0)
    return p
  end

  local function chk_ref(board, ver, entries)
    local ok, msg, err = Host.refresh_leaderboard(board)
    ok_t(ok, tostring(err))
    fields(msg, { data_version = ver, entries = entries })
    return msg
  end

  local function find_e(entries, acc)
    for _, e in ipairs(entries) do
      if e.account_id == acc then return e end
    end
    return nil
  end

  local function run(p, steps)
    for _, s in ipairs(steps) do
      local op = s[1]
      if op == "a" then
        fake:advance_time(s[2] or STEP_S)
      elseif op == "s" then
        adv_s(fake, s[2] or 1)
      elseif op == "w" then
        wait_w(fake, s[2] or p)
      elseif op == "sp" then
        HH.spawn_board_player(fake, s[2] or p)
      elseif op == "rm" then
        fake:remove_player(s[2] or p)
      elseif op == "ld" then
        ok_t(Host.load_account(s[2] or p))
      elseif op == "st" then
        eq(s[3], st_of(s[2]))
      elseif op == "rl" then
        ok_t(retry_lb())
      elseif op == "rc" then
        HH.complete_paid_revive(fake, s[2] or p, MD.PARADISE_COIN, 3, s[3] or "keeper-paid-revive")
      elseif op == "b" or op == "sh" then
        local m = Protocol.new_message(MT.PURCHASE_REQUEST, s[2], { request_id = s[3], product = s[4] })
        local who = p
        if op == "b" and s[5] ~= nil then who = s[5] end
        HH.send_command_as(fake, who, m)
        if op == "sh" then
          fake:advance_time(com.prompt_calls[s[5]].show_time + 6)
          wait_w(fake, p)
        end
      elseif op == "p" then
        for _ = 1, s[3] or 1 do com:complete_purchase(raw_id(s[2]), 1, s[4] or p) end
      elseif op == "v" then
        HH.choose_revive(fake, s[5] or p, s[2], s[3], s[4])
      elseif op == "f" then
        fake:advance_time(lp(p).revive.remaining_ticks * STEP_S)
        adv_s(fake, 1)
        assert.is_nil(lp(p).revive)
      elseif op == "c" then
        if s[2] ~= nil then eq(s[2], #com.prompt_calls) end
        if s[3] ~= nil then eq(s[3], #fake:outbound(CH.SHOP)) end
        if s[4] ~= nil then fields(acc_s.data["acc-1"].permanent_levels, s[4]) end
        if s[5] ~= nil then same(s[5], acc_s.data["acc-1"].processed_request_order) end
      elseif op == "l" then
        fields(last_dec(s[2]), s[3])
      elseif op == "e" then
        eq(s[4] ~= false, has_err(s[2], s[3]))
      elseif op == "rv" then
        if s[3] ~= nil then eq(s[3], acc_s.data[s[2]].lifetime_revive_count) end
        if s[4] == H.NIL then
          assert.is_nil(rev_s.data[s[2]])
        elseif s[4] ~= nil then
          eq(s[4], rev_s.data[s[2]])
        end
      elseif op == "lp" then
        fields(assert(lp(s[3] or p)), s[2])
      elseif op == "rec" then
        fields(acc_s.data[s[3] or "acc-1"], s[2])
      end
    end
  end

  it("读档失败重试耗尽后门控重载同步余额等级，且三类生命周期均丢弃迟到旧读档", function()
    local lv = { SNAKE_BODY = 2, SPEED = 1, SIZE = 1, MAGNET = 1, REVIVE_TIME_CARD = 1 }
    acc_s.data["acc-1"], acc_s.get_failures = HH.make_account_record(73, 29, lv, 8, 0), 4
    local resume = y_tasks()
    y_once(acc_s, "GetAsync", "acc-1")
    HH.mount_with_gm()
    local p = fake:add_player(fake:make_player("acc-1"))
    eq("loading", st_of("acc-1"))
    HH.send_command_as(fake, p, H.enter_message(90, "while-loading"))
    adv_s(fake, 1)
    assert.is_nil(lp(p))
    resume()

    local errs = errs_of().persistence
    same({ "load_failed", 4, 4 }, { st_of("acc-1"), #errs, cnt(acc_s, "GetAsync", "acc-1") })
    for i, f in ipairs(errs) do
      fields(f, { op = "get_async", account_id = "acc-1", key = "acc-1", attempt = i, max_attempts = 4 })
      assert.is_truthy(f.error:find("simulated_get_error", 1, true))
    end
    errs[1].op = "changed"
    eq("get_async", errs_of().persistence[1].op)
    run(p, {
      { "sp" }, { "s" }, { "st", "acc-1", "loaded" },
      { "lp", { gold_beans = 73, paradise_coins = 29, lifetime_revive_count = 8, upgrades = lv } }, { "w" },
    })
    local w = lp(p).revive
    same({ 5, 0, Formulas.reviveWaitTicks(0, 1), true }, {
      cnt(acc_s, "GetAsync", "acc-1"), cnt(acc_s, "UpdateAsync", "acc-1"),
      w.total_ticks, w.total_ticks < Formulas.reviveWaitTicks(0, 0),
    })

    for _, lc in ipairs({ "离场重进", "销毁重挂", "同一纪元再重载" }) do
      reset()
      local res = y_tasks()
      acc_s.data["acc-1"] = HH.make_account_record(7)
      y_after(acc_s, "GetAsync", function(k) return k == "acc-1" end)
      ok_t(Host.mount())
      local pl = fake:add_player(fake:make_player("acc-1"))
      eq("loading", st_of("acc-1"))
      acc_s.data["acc-1"] = HH.make_account_record(41, 0, { SNAKE_BODY = 2 })
      if lc == "离场重进" then
        fake:remove_player(pl)
        pl = fake:add_player(fake:make_player("acc-1"))
      elseif lc == "销毁重挂" then
        ok_t(Host.dispose())
        ok_t(Host.mount())
      else
        ok_t(Host.load_account(pl))
      end
      eq("loaded", st_of("acc-1"))
      res()
      same({ "loaded", 2, 0, {} }, {
        st_of("acc-1"), cnt(acc_s, "GetAsync", "acc-1"), cnt(acc_s, "UpdateAsync", "acc-1"), errs_of().persistence,
      })
      run(pl, { { "sp" }, { "s" }, { "lp", { gold_beans = 41 } } })
      eq(2, lp(pl).upgrades.SNAKE_BODY)
    end
  end)

  it("购买闭环幂等、真人复活写库及集群复活榜同分排序与版本校验", function()
    local price, receipts = Config.PERMANENT_UPGRADES.SNAKE_BODY.PRICE_GOLD_BEANS, obs_ch(CH.SHOP, true)
    acc_s.data["acc-1"] = HH.make_account_record(price * 2, 100, { SNAKE_BODY = 1 }, 3, 4)
    HH.mount_with_gm()
    local p = { UserId = "acc-1" }
    fake:set_player(p)
    run(p, { { "ld" }, { "st", "acc-1", "loaded" } })
    HH.send_command(fake, H.enter_message(1, "host-enter-1"))
    HH.send_command(fake, H.select_color_message(2, "host-color-1", 2))
    adv_s(fake, 1)

    local function sbuy(seq, id)
      local m = Protocol.new_message(MT.PURCHASE_REQUEST, seq, { request_id = id, product = UP.SNAKE_BODY })
      HH.send_command(fake, m)
    end

    sbuy(3, "host-buy-alive")
    same({ 0, 1 }, { #com.prompt_calls, #receipts })
    fields(receipts[1], { ok = false, reason = RS.INVALID_STATE })
    wait_w(fake, p)
    assert.is_not_nil(last_dec(CH.SNAPSHOT).local_player.revive)
    sbuy(4, "host-buy-1")
    same({ 1, raw_id(UP.SNAKE_BODY), 1 }, { #com.prompt_calls, com.prompt_calls[1].raw_goods_id, #receipts })
    sbuy(45, "host-buy-1")
    com:complete_purchase("wrong-goods-id", 1, p)
    run(p, { { "c", 1, nil, { SNAKE_BODY = 1 } }, { "e", "unexpected_completion" }, { "p", UP.SNAKE_BODY } })
    eq(2, #receipts)
    fields(receipts[2], { type = MT.PURCHASE_RESULT, channel = CH.SHOP, ok = true, level = 2, balance = 0 })
    run(p, { { "p", UP.SNAKE_BODY } })
    sbuy(5, "host-buy-1")
    same({ 1, 2, 2, price * 2 }, {
      #com.prompt_calls, #receipts, acc_s.data["acc-1"].permanent_levels.SNAKE_BODY, acc_s.data["acc-1"].gold_beans,
    })

    reset()
    local p2 = spawn_w(0, COIN_P)
    run(p2, { { "rc", p2, "rev-paradise-1" }, { "a" }, { "rv", "acc-1", 3, 3 } })

    reset()
    local msgs = obs_ch(CH.LEADERBOARD, true)
    rev_s.reverse_ties, rev_s.max_page_size = true, 2
    local p3 = spawn_w(0, COIN_P)
    run(p3, { { "rc", p3, "lb-revive-1" }, { "a" }, { "rv", "acc-1", 3, 3 } })
    rev_s.data["acc-m"], rev_s.data["acc-z"], rev_s.data["acc-a"] = 5, 3, 3
    local before = #msgs
    ok_t(before > 0)
    local msg = chk_ref(REVIVES, 1, {
      { rank = 1, account_id = "acc-m", value = 5 }, { rank = 2, account_id = "acc-1", value = 3 },
      { rank = 3, account_id = "acc-a", value = 3 }, { rank = 4, account_id = "acc-z", value = 3 },
    })
    same({ before + 1, msg }, { #msgs, msgs[#msgs] })
    fields(msg, { type = MT.LEADERBOARD, channel = CH.LEADERBOARD, board = REVIVES })
    local keys = {}
    for k in pairs(rev_s.data) do keys[#keys + 1] = k end
    table.sort(keys)
    local bad_ok, _, bad_err = Host.refresh_leaderboard("contribution")
    same({ { "acc-1", "acc-a", "acc-m", "acc-z" }, false, "unknown_leaderboard" }, { keys, bad_ok, bad_err })
  end)

  it("榜单跨页同分停页、64 页硬上限拦截，及百人出生共享在途缓存与昵称免读库", function()
    local limit, exp = 100, {}
    kills_s.reverse_ties = true
    for i = 1, 2000 do kills_s.data[("acc-%04d"):format(i)] = 3000 - i end
    ok_t(Host.mount())
    for r = 1, limit do exp[r] = { rank = r, account_id = ("acc-%04d"):format(r), value = 3000 - r } end
    local ok, msg, err = Host.refresh_leaderboard(KILLS, limit)
    ok_t(ok, err)
    same({ exp, math.ceil(limit / kills_s.calls[1].value.page_size) + 1 }, {
      msg.entries, cnt(kills_s, "GetCurrentPage"),
    })
    for i = 99, 225 do kills_s.data[("acc-%04d"):format(i)] = 2901 end
    exp[100].value = 2901
    local b0 = cnt(kills_s, "GetCurrentPage")
    local t_ok, tied, t_err = Host.refresh_leaderboard(KILLS, limit)
    ok_t(t_ok, t_err)
    same({ exp, 3 }, { tied.entries, cnt(kills_s, "GetCurrentPage") - b0 })

    reset()
    kills_s.reverse_ties = true
    for i = 1, 2000 do kills_s.data[("acc-%05d"):format(i)] = 7 end
    ok_t(Host.mount())
    local ok2, m2, err2 = Host.refresh_leaderboard(KILLS, 2)
    ok_t(ok2, err2)
    same({
      { { rank = 1, account_id = "acc-00001", value = 7 }, { rank = 2, account_id = "acc-00002", value = 7 } }, 20,
    }, { m2.entries, cnt(kills_s, "GetCurrentPage") })
    for i = 2001, 7000 do kills_s.data[("acc-%05d"):format(i)] = 7 end
    local b1 = cnt(kills_s, "GetCurrentPage")
    local rej, unavail, cap_err = Host.refresh_leaderboard(KILLS, 2)
    assert.is_nil(unavail)
    same({ false, "ordered_page_limit_exceeded", 64, 2, 1 }, {
      rej, cap_err, cnt(kills_s, "GetCurrentPage") - b1, cnt(kills_s, "GetSortedAsync"), #fake:outbound(CH.LEADERBOARD),
    })

    reset()
    kills_s.data["board-001"], rev_s.data["offline"] = 9, 4
    ok_t(Host.mount())
    local resume, ps = y_tasks(), {}
    y_once(kills_s, "GetCurrentPage")
    for i = 1, 100 do
      local p = fake:make_player(("board-%03d"):format(i))
      ps[i] = p
      if i == 1 then p.Name = "初\n始" end
      HH.spawn_board_player(fake, p)
      if i % 10 == 0 then fake:advance_time(STEP_S) end
    end
    eq(1, cnt(kills_s, "GetSortedAsync"))
    resume()
    ok_t(10 * STEP_S < Host.LEADERBOARD.CACHE_TTL_S)

    local by_p = HH.player_leaderboards(fake)
    local k_seq, r_seq = by_p[ps[1]][KILLS].seq, by_p[ps[1]][REVIVES].seq
    local exp_k = { { rank = 1, account_id = "board-001", value = 9, display_name = "初始" } }
    local exp_r = { { rank = 1, account_id = "offline", value = 4 } }
    for _, p in ipairs(ps) do
      local b = assert(by_p[p])
      same({ k_seq, r_seq, exp_k, exp_r }, { b[KILLS].seq, b[REVIVES].seq, b[KILLS].entries, b[REVIVES].entries })
    end
    same({ 200, 1, 1, 2 }, {
      #fake:outbound(CH.LEADERBOARD), cnt(kills_s, "GetSortedAsync"),
      cnt(rev_s, "GetSortedAsync"), cnt(acc_s, "GetAsync", META),
    })
    ps[1].Name = "新\t昵称"
    local newcomer, later = fake:make_player("board-newcomer"), fake:make_player("board-later")
    run(ps[1], { { "rm", ps[100] }, { "sp", newcomer }, { "a" } })
    local ren = HH.player_leaderboards(fake)[newcomer][KILLS]
    same({ "新昵称", true, 1, 2 }, {
      ren.entries[1].display_name, ren.seq > k_seq, cnt(kills_s, "GetSortedAsync"), cnt(acc_s, "GetAsync", META),
    })
    kills_s.data["board-001"] = 10
    run(ps[1], {
      { "rm", ps[1] }, { "rm", ps[99] }, { "a", Host.LEADERBOARD.CACHE_TTL_S + STEP_S }, { "sp", later }, { "a" },
    })
    same({ { { rank = 1, account_id = "board-001", value = 10 } }, 2 }, {
      HH.player_leaderboards(fake)[later][KILLS].entries, cnt(kills_s, "GetSortedAsync"),
    })
  end)

  it("榜单投影失败幂等补写，补写按键排序遇首错停下且离线成功项广播复用原 ID", function()
    rev_s.set_failures = 10
    local p0 = spawn_w(0, COIN_P)
    acc_s.data["acc-1"].lifetime_revive_count = 0
    run(p0, { { "ld" }, { "rc", p0, "retry-lb-revive-1" }, { "a" }, { "rv", "acc-1", 1, H.NIL } })
    ok_t(#errs_of().persistence >= 4)
    rev_s.set_failures = 0
    run(p0, { { "rl" }, { "rv", "acc-1", 1, 1 } })
    chk_ref(REVIVES, 1, { { rank = 1, account_id = "acc-1", value = 1 } })

    reset()
    local ps, ids = prep_rev({ "acc-c", "acc-b", "acc-a" }), {}
    for _, p in ipairs(ps) do HH.complete_paid_revive(fake, p, MD.PARADISE_COIN, 3, "retry-ordered-revive") end
    rev_s.set_failures = 12
    fake:advance_time(STEP_S)
    for _, p in ipairs(ps) do
      local id, r = p.UserId, acc_s.data[p.UserId]
      assert.is_nil(rev_s.data[id])
      same({ 1, 1 }, { r.lifetime_revive_count, #r.processed_leaderboard_delta_order })
      ids[id] = r.processed_leaderboard_delta_order[1]
      assert.is_truthy(ids[id]:match("^ld:%d+:revives:%d+:" .. id:gsub("%-", "%%-") .. ":1$"))
    end

    local errs = errs_of().persistence
    eq(12, #errs)
    for i, f in ipairs(errs) do
      fields(f, { op = "ordered_set_async", key = f.account_id, attempt = (i - 1) % 4 + 1, max_attempts = 4 })
      assert.is_truthy(f.error:find("simulated_set_error", 1, true))
    end
    fake:remove_player(ps[3])
    local calls = {}
    acc_s.on_call = function(op, key)
      if op == "UpdateAsync" and key ~= META then
        calls[#calls + 1] = key
        if key == "acc-b" then error("update-retry-failure") end
      end
    end
    local ok, err = retry_lb()
    same({ false, true, { "acc-a", "acc-b", "acc-b", "acc-b", "acc-b" }, 1 }, {
      ok, err:find("update-retry-failure", 1, true) ~= nil, calls, rev_s.data["acc-a"],
    })
    assert.is_nil(rev_s.data["acc-b"])
    assert.is_nil(rev_s.data["acc-c"])

    local bcs, ue = HH.leaderboard_broadcasts(fake, REVIVES), errs_of().persistence[16]
    eq(1, #bcs)
    fields(bcs[1], { data_version = 1, entries = { { rank = 1, account_id = "acc-a", value = 1 } } })
    fields(ue, { op = "update_async", account_id = "acc-b", key = "acc-b", attempt = 4, max_attempts = 4 })
    assert.is_truthy(ue.error:find("update-retry-failure", 1, true))
    local before = assert(HH.latest_snapshot_any(fake, ps[1])).tick
    acc_s.on_call = nil
    ok_t(retry_lb())
    local rc = cnt(acc_s, "UpdateAsync")
    ok_t(retry_lb())
    eq(rc, cnt(acc_s, "UpdateAsync"))
    fake:advance_time(Host.LEADERBOARD.REFRESH_COOLDOWN_S + SNAP_S)
    ok_t(assert(HH.latest_snapshot_any(fake, ps[1])).tick > before)
    for _, p in ipairs(ps) do
      local id = p.UserId
      same({ 1, 1, { ids[id] } }, {
        acc_s.data[id].lifetime_revive_count, rev_s.data[id], acc_s.data[id].processed_leaderboard_delta_order,
      })
    end
    bcs = HH.leaderboard_broadcasts(fake, REVIVES)
    same({ 2, 3, 3 }, { #bcs, bcs[2].data_version, #bcs[2].entries })
  end)

  it("源写让出交错：另一账号重载、transform 前离场、同纪元重载迟到及已提交后顶号", function()
    local ps, resume = prep_rev({ "acc-1", "acc-2" }), y_tasks()
    acc_s.on_call = function(op, key)
      if op == "UpdateAsync" and key == "acc-1" then
        coroutine.yield("write")
      elseif op == "GetAsync" and key == "acc-2" then
        coroutine.yield("read")
      end
    end
    run(ps[1], { { "rc", ps[1] }, { "a" } })
    eq(1, cnt(acc_s, "UpdateAsync", "acc-1"))
    run(ps[2], { { "rc", ps[2] }, { "a" }, { "ld", ps[2] }, { "st", "acc-2", "loading" } })
    resume("write")
    run(ps[1], { { "rv", "acc-1", nil, 1 }, { "rv", "acc-2", 0 } })
    eq(0, cnt(acc_s, "UpdateAsync", "acc-2"))
    resume("read")
    run(ps[2], { { "rl" }, { "st", "acc-2", "loaded" }, { "rv", "acc-2", 1, 1 } })
    same({ 2, 1, 1 }, {
      cnt(acc_s, "GetAsync", "acc-2"), cnt(acc_s, "UpdateAsync", "acc-2"),
      #acc_s.data["acc-2"].processed_leaderboard_delta_order,
    })

    reset()
    local ps2, res2 = prep_rev({ "acc-1" }), y_tasks()
    y_once(acc_s, "UpdateAsync", "acc-1")
    run(ps2[1], { { "rc", ps2[1] }, { "a" } })
    eq(1, cnt(acc_s, "UpdateAsync", "acc-1"))
    fake:remove_player(ps2[1])
    res2()
    run(ps2[1], { { "ld", fake:add_player(fake:make_player("acc-1")) }, { "rl" }, { "rv", "acc-1", 0, H.NIL } })
    same({ 1, 0 }, { cnt(acc_s, "UpdateAsync", "acc-1"), cnt(acc_s, "UpdateAsync", META) })

    reset()
    local ps3, res3 = prep_rev({ "acc-1" }), y_tasks()
    y_after(acc_s, "UpdateAsync", function(k) return k == "acc-1" end)
    run(ps3[1], { { "rc", ps3[1] }, { "a" }, { "rv", "acc-1", 1 } })
    acc_s.data["acc-1"].gold_beans, acc_s.data["acc-1"].permanent_levels.SNAKE_BODY = 47, 2
    ok_t(Host.load_account(ps3[1]))
    eq(2, cnt(acc_s, "GetAsync", "acc-1"))
    res3()
    local rep3 = fake:make_player("acc-1")
    run(rep3, {
      { "rv", "acc-1", nil, 1 }, { "rm", ps3[1] }, { "sp" }, { "s" },
      { "lp", { gold_beans = 47, lifetime_revive_count = 1 } },
    })
    same({ 2, 2 }, { cnt(acc_s, "GetAsync", "acc-1"), lp(rep3).upgrades.SNAKE_BODY })

    reset()
    local ps4, res4, sid = prep_rev({ "acc-1", "acc-2" }), y_tasks(), nil
    run(ps4[1], { { "rc", ps4[1], "stale-write-revive" }, { "rc", ps4[2], "stale-write-revive" } })
    y_after(acc_s, "UpdateAsync", function(k)
      if k ~= META then
        sid = k
        return true
      end
      return false
    end)
    fake:advance_time(STEP_S)
    assert.is_not_nil(sid)
    local oid = "acc-1"
    if sid == "acc-1" then oid = "acc-2" end
    local rep4 = fake:add_player(fake:make_player(sid))
    acc_s.data[sid].gold_beans = 47
    run(rep4, { { "rv", sid, 1 }, { "rv", oid, 0 }, { "ld" }, { "st", sid, "loaded" } })
    res4()

    local bcs = HH.leaderboard_broadcasts(fake, REVIVES)
    eq(1, #bcs)
    fields(bcs[1], { data_version = 1, entries = { { rank = 1, account_id = oid, value = 1 } } })
    run(rep4, {
      { "rv", sid, nil, H.NIL }, { "rv", oid, nil, 1 }, { "sp" }, { "s" },
      { "lp", { gold_beans = 47, lifetime_revive_count = 1 } }, { "rl" }, { "rv", sid, 1, 1 },
    })
    chk_ref(REVIVES, 2)
    eq(1, #acc_s.data[sid].processed_leaderboard_delta_order)
  end)

  it("宿主 Task 调度隔离：Spawn 失败恢复、快照重入延后派发、接入读档入 Task 与空拍零调度", function()
    local ps, spawn = prep_rev({ "acc-1" }), fake.task_service.Spawn
    run(ps[1], { { "rc", ps[1] } })
    fake.task_service.Spawn = function() error("simulated_spawn_failure") end
    fake:advance_time(STEP_S)

    local errs = errs_of().persistence
    same({ 0, 1 }, { cnt(acc_s, "UpdateAsync", "acc-1"), #errs })
    local f = errs[1]
    fields(f, {
      op = "leaderboard_spawn", account_id = "acc-1", error = "host_task_failed", attempt = 1, max_attempts = 1,
    })
    assert.is_truthy(f.key:match("^ld:%d+:revives:%d+:acc%-1:1$"))
    fake.task_service.Spawn = spawn
    run(ps[1], { { "rl" }, { "rl" }, { "rv", "acc-1", 1, 1 } })
    same({ 1, { f.key } }, {
      cnt(acc_s, "UpdateAsync", "acc-1"), acc_s.data["acc-1"].processed_leaderboard_delta_order,
    })

    reset()
    local ps2, snaps = prep_rev({ "acc-1" }), fake:remote(CH.SNAPSHOT)
    run(ps2[1], { { "rc", ps2[1] } })
    local send, obs, depth, max_d, sp2 = snaps.FireClient, nil, 0, 0, fake.task_service.Spawn
    fake.task_service.Spawn = function(s, work)
      depth, max_d = depth + 1, math.max(max_d, depth + 1)
      local res = sp2(s, work)
      depth = depth - 1
      return res
    end

    snaps.FireClient = function(s, p, payload)
      snaps.FireClient = send
      send(s, p, payload)
      local l, r = Host.load_account(p), retry_lb()
      obs = { l, r, cnt(acc_s, "GetAsync", "acc-1"), cnt(acc_s, "UpdateAsync", "acc-1") }
    end
    adv_s(fake, 1)
    same({ { true, true, 1, 0 }, 2, 1, 1, 1 }, {
      obs, cnt(acc_s, "GetAsync", "acc-1"), cnt(acc_s, "UpdateAsync", "acc-1"), rev_s.data["acc-1"], max_d,
    })

    reset()
    local reads, p1, p2 = {}, fake:make_player("acc-1"), fake:make_player("acc-2")
    acc_s.data["acc-2"] = HH.make_account_record(71, 12, { SNAKE_BODY = 2 }, 4)
    acc_s.on_call = function(op, key)
      if op == "GetAsync" and key ~= META then reads[#reads + 1] = { key, fake.task_service.depth > 0 } end
    end
    local conn_fn = p1.LoseClient.Connect
    p1.LoseClient.Connect = function(s, cb)
      local c = conn_fn(s, cb)
      HH.enter_and_select(fake, p2, 1, 3)
      return c
    end
    ok_t(Host.mount())
    run(p1, {
      { "sp" }, { "s" }, { "st", "acc-2", "loaded" },
      { "lp", { gold_beans = 71, paradise_coins = 12, lifetime_revive_count = 4 }, p2 },
    })
    local snap = assert(HH.latest_snapshot_any(fake, p2))
    same({ 2, { ["acc-1"] = true, ["acc-2"] = true }, 3, 2 }, {
      #reads, { [reads[1][1]] = reads[1][2], [reads[2][1]] = reads[2][2] },
      assert(HH.find_snake_by_account(snap, "acc-2")).color_index, snap.local_player.upgrades.SNAKE_BODY,
    })

    reset()
    local tasks = HH.install_deferred_task_queue(fake)
    ok_t(Host.mount())
    run(fake:make_player("acc-1"), { { "sp" }, { "s" } })
    tasks.pause()
    fake:advance_time(STEP_S)
    eq(0, tasks.pending_count())
    tasks.resume()
  end)

  it("同账号同榜同拍两条不同增量 ID 经 Host 均被计入人屠榜与账号真源", function()
    local ps = HH.mount_and_spawn(fake, { "acc-killer", "acc-victim-1", "acc-victim-2" }, { gm = true, advance = 1 })
    HH.with_gm_enabled(function()
      local gm, seqs, gseq = assert(fake.remote_events[DevConfig.GM_CHANNEL]), { 2, 2, 2 }, 0
      local fire_r = Config.SKILLS.FireRing.RADIUS_M

      local function send_gm(i, act, f)
        gseq = gseq + 1
        gm.OnServerEvent:Fire(ps[i], assert(Protocol.encode(H.gm_message(gseq, "dk-gm-" .. gseq, act, f))))
      end

      local function steer(i, s, tx, ty)
        local dx, dy = tx - s.x_m, ty - s.y_m
        local len = math.sqrt(dx * dx + dy * dy)
        if len <= 1e-6 then return end
        seqs[i] = seqs[i] + 1
        HH.send_command_as(fake, ps[i], H.direction_message(seqs[i], dx / len, dy / len))
      end

      for i = 1, 3 do send_gm(i, "immortal.on", { value = 30 }) end
      send_gm(2, "attr.speed.delta", { value = 4 })
      send_gm(3, "attr.speed.delta", { value = 4 })
      for _ = 1, 120 do
        adv_s(fake, 1)
        local sk = assert(HH.latest_snapshot_any(fake, ps[1]))
        local ks = assert(HH.find_snake_by_account(sk, "acc-killer"))
        local v1 = assert(HH.find_snake_by_account(assert(HH.latest_snapshot_any(fake, ps[2])), "acc-victim-1"))
        local v2 = assert(HH.find_snake_by_account(assert(HH.latest_snapshot_any(fake, ps[3])), "acc-victim-2"))
        local orb = math.atan(ks.y_m, ks.x_m) + 0.8
        steer(1, ks, math.cos(orb) * 20, math.sin(orb) * 20)
        steer(2, v1, ks.x_m, ks.y_m)
        steer(3, v2, ks.x_m, ks.y_m)
        local ready = ks.buffs.protection_ticks == 0 and v1.buffs.protection_ticks == 0
          and v2.buffs.protection_ticks == 0 and H.distance_between(ks, v1) < fire_r - 0.8
          and H.distance_between(ks, v2) < fire_r - 0.8
        if ready then
          for _, o in ipairs(sk.snakes) do
            local aid = o.account_id
            local actor = aid == "acc-killer" or aid == "acc-victim-1" or aid == "acc-victim-2"
            local safe = (o.buffs.protection_ticks or 0) > 0 or (o.buffs.golden_bell_ticks or 0) > 0
            if not actor and not safe and H.distance_between(ks, o) < fire_r + 2 then
              ready = false
              break
            end
          end
        end
        if ready then
          send_gm(1, "skill.grant", { skill = Protocol.SKILLS.FIRE_RING })
          send_gm(2, "immortal.off")
          send_gm(3, "immortal.off")
          seqs[1] = seqs[1] + 1
          HH.send_command_as(fake, ps[1], H.cast_skill_message(seqs[1], "dk-cast", Protocol.SKILLS.FIRE_RING))
          fake:advance_time(STEP_S)
          break
        end
      end
    end)

    adv_s(fake, 3)
    local by_tick, dk_tick, distinct = {}, nil, 0
    for _, pkt in ipairs(HH.collect_channel(fake, CH.EVENT)) do
      for _, ev in ipairs(pkt.events) do
        if ev.event_type == Protocol.EVENT_TYPES.LEADERBOARD_DELTA and ev.board == KILLS
          and ev.account_id == "acc-killer"
        then
          by_tick[ev.tick] = (by_tick[ev.tick] or 0) + 1
          if by_tick[ev.tick] == 2 then dk_tick = ev.tick end
        end
      end
    end
    for _ in pairs(acc_s.data["acc-killer"].processed_leaderboard_deltas) do distinct = distinct + 1 end
    assert.is_not_nil(dk_tick)
    same({ 2, 2, 2, 2 }, {
      by_tick[dk_tick], acc_s.data["acc-killer"].lifetime_kill_count, kills_s.data["acc-killer"], distinct,
    })
    chk_ref(KILLS, 2, { { rank = 1, account_id = "acc-killer", value = 2 } })
  end)

  it("异步榜单任务按会话有效性、离场顶号纪元及离线延迟指令精准筛除旧写回", function()
    local tasks = HH.install_deferred_task_queue(fake)
    local p = HH.mount_and_spawn(fake, {
      { account_id = "acc-1", paradise_coins = COIN_P * 2, color_index = 1 },
    }, { gm = true })[1]
    run(p, { { "st", "acc-1", "loaded" }, { "w" }, { "rc", p, "async-sess-revive-1" } })
    tasks.pause()
    run(p, { { "a" }, { "rv", "acc-1", 0, H.NIL } })
    eq(1, tasks.pending_count())
    tasks.resume()
    ok_t(Host.dispose())
    HH.mount_with_gm()
    local before = #acc_s.calls
    same({ "loaded", 1, before }, { st_of("acc-1"), tasks.flush(), #acc_s.calls })
    run(p, { { "rv", "acc-1", 0, H.NIL } })
    tasks.resume()
    rev_s.set_failures = 10
    HH.enter_and_select(fake, p, 1, 2)
    run(p, { { "w" }, { "rc", p, "async-retry-revive-1" }, { "a" }, { "rv", "acc-1", 1, H.NIL } })
    rev_s.set_failures = 0
    tasks.pause()
    ok_t(retry_lb())
    eq(1, tasks.pending_count())
    ok_t(Host.dispose())
    eq(1, tasks.flush())
    assert.is_nil(rev_s.data["acc-1"])

    for _, target in ipairs({ "离场", "顶号" }) do
      reset()
      local t2, p2 = HH.install_deferred_task_queue(fake), prep_rev({ "acc-1", "acc-2" })
      run(p2[1], {
        { "st", "acc-1", "loaded" }, { "st", "acc-2", "loaded" },
        { "rc", p2[1], "online-revive-1" }, { "rc", p2[2], "online-revive-2" },
      })
      t2.pause()
      run(p2[1], { { "a" }, { "rv", "acc-1", 0 }, { "rv", "acc-2", 0 } })
      eq(1, t2.pending_count())
      if target == "离场" then
        fake:remove_player(p2[1])
      else
        eq(1, fake:add_player(fake:make_player("acc-1")).LoseClient:listener_count())
      end
      same({ 0, 1 }, { p2[1].LoseClient:listener_count(), t2.flush() })
      t2.resume()
      run(p2[1], { { "st", "acc-2", "loaded" }, { "rv", "acc-1", 0, H.NIL }, { "rv", "acc-2", 1, 1 } })
      chk_ref(REVIVES, 1, { { rank = 1, account_id = "acc-2", value = 1 } })
    end

    reset()
    local t3, p3 = HH.install_deferred_task_queue(fake), prep_rev({ "acc-1" })
    run(p3[1], { { "rc", p3[1], "offline-command-revive-1" } })
    t3.pause()
    HH.send_command_as(fake, p3[1], H.direction_message(4, 1, 0))
    fake:advance_time(STEP_S)
    eq(2, t3.pending_count())
    fake:remove_player(p3[1])
    eq(2, t3.flush())
    run(p3[1], { { "rv", "acc-1", 0, H.NIL } })
  end)

  it("选色确认推送已有榜单、空闲榜首次落库立即广播与二十次复活冷却合批单飞", function()
    rev_s.data["acc-offline"], kills_s.data["acc-offline"] = 12, 4
    ok_t(Host.mount())
    local p0, m0 = fake:add_player(fake:make_player("acc-1")), obs_ch(CH.LEADERBOARD)
    HH.send_command_as(fake, p0, H.enter_message(1, "auto-lb-enter-1"))
    fake:advance_time(STEP_S)
    eq(0, #m0)
    HH.send_command_as(fake, p0, H.enter_message(2, "auto-lb-enter-repeat"))
    adv_s(fake, 1)
    eq(0, #m0)
    HH.send_command_as(fake, p0, H.select_color_message(3, "auto-lb-color-valid", 3))
    adv_s(fake, 1)
    local latest = {}
    for _, m in ipairs(m0) do
      assert.is_string(assert(Protocol.encode(m)))
      latest[m.board] = m
    end
    same({ { rank = 1, account_id = "acc-offline", value = 12 } }, assert(latest.revives).entries)
    same({ { rank = 1, account_id = "acc-offline", value = 4 } }, assert(latest.kills).entries)

    reset()
    rev_s.data["acc-other"] = 5
    local tasks, p1 = HH.install_deferred_task_queue(fake), prep_rev({ "acc-1" })
    local m1 = obs_ch(CH.LEADERBOARD)
    run(p1[1], { { "rc", p1[1], "auto-delta-revive" } })
    tasks.pause()
    fake:advance_time(STEP_S)
    eq(0, #m1)
    tasks.resume()
    tasks.flush()
    same({ 1, 1 }, { #m1, acc_s.data["acc-1"].lifetime_revive_count })
    assert.is_string(assert(Protocol.encode(m1[1])))
    fields(m1[1], {
      board = REVIVES, data_version = 1,
      entries = { { rank = 1, account_id = "acc-other", value = 5 }, { rank = 2, account_id = "acc-1", value = 1 } },
    })

    reset()
    local ids = {}
    for i = 1, 21 do ids[i] = ("reviver-%02d"):format(i) end
    local ps = prep_rev(ids)
    ok_t(Host.refresh_leaderboard(KILLS))
    local r0, mt0 = cnt(rev_s, "GetSortedAsync"), cnt(acc_s, "GetAsync", META)
    run(ps[1], { { "rc", ps[1], "board-revive-1" }, { "a" } })
    local first = HH.leaderboard_broadcasts(fake, REVIVES)
    eq(1, #first)
    fields(first[1], { data_version = 1, entries = { { rank = 1, account_id = "reviver-01", value = 1 } } })
    for i = 2, 20 do
      HH.complete_paid_revive(fake, ps[i], MD.PARADISE_COIN, 3, "board-revive-" .. i)
      if i % 2 == 1 or i == 20 then fake:advance_time(STEP_S) end
    end
    same({ 1, 1 }, { #HH.leaderboard_broadcasts(fake, REVIVES), cnt(rev_s, "GetSortedAsync") - r0 })
    for i = 1, 20 do eq(1, rev_s.data[ps[i].UserId]) end
    local newcomer = fake:make_player("revive-newcomer")
    run(newcomer, { { "sp" }, { "a" } })
    local on_spawn = HH.player_leaderboards(fake)[newcomer][REVIVES]
    fields(on_spawn, { data_version = 1, entries = first[1].entries })
    local resume, cd = y_tasks(), Host.LEADERBOARD.REFRESH_COOLDOWN_S
    y_once(rev_s, "GetCurrentPage")
    run(ps[21], { { "a", cd }, { "rc", ps[21], "board-revive-21" }, { "a", cd } })
    same({ 1, 1, 2 }, {
      rev_s.data[ps[21].UserId], #HH.leaderboard_broadcasts(fake, REVIVES), cnt(rev_s, "GetSortedAsync") - r0,
    })
    resume()
    close_tasks()
    close_tasks = nil

    local batches, exp = HH.leaderboard_broadcasts(fake, REVIVES), {}
    for r = 1, 20 do exp[r] = { rank = r, account_id = ps[r].UserId, value = 1 } end
    same({ 2, 20, true, 2, exp }, {
      #batches, batches[2].data_version, batches[2].data_version > on_spawn.data_version,
      cnt(acc_s, "GetAsync", META) - mt0, batches[2].entries,
    })
    fake:advance_time(cd + STEP_S)

    local after = HH.leaderboard_broadcasts(fake, REVIVES)
    exp[21] = { rank = 21, account_id = ps[21].UserId, value = 1 }
    same({ 3, 21, 3, exp }, {
      #after, after[3].data_version, cnt(rev_s, "GetSortedAsync") - r0, after[3].entries,
    })
    rev_s.data["external"] = 9
    local fok, fmsg, ferr = Host.refresh_leaderboard(REVIVES)
    ok_t(fok, ferr)
    same({ 21, 4, 4, { rank = 1, account_id = "external", value = 9 } }, {
      fmsg.data_version, #HH.leaderboard_broadcasts(fake, REVIVES), cnt(rev_s, "GetSortedAsync") - r0, fmsg.entries[1],
    })
  end)

  it("排队迟到完成按根会话归属结算（离线/顶号/重挂），及平台零余额两种付费复活", function()
    for _, target in ipairs({ "离线", "顶号", "重挂" }) do
      reset()
      local p, tasks = spawn_w(), HH.install_deferred_task_queue(fake)
      run(p, { { "b", 3, "queued-platform", UP.SNAKE_BODY }, { "c", 1 } })
      tasks.pause()
      run(p, { { "p", UP.SNAKE_BODY, 2 } })
      eq(2, tasks.pending_count())
      tasks.resume()
      local rep, exp = nil, 1
      if target == "离线" then
        fake:remove_player(p)
      elseif target == "顶号" then
        rep = fake:add_player(fake:make_player("acc-1"))
      else
        exp = 0
        ok_t(Host.dispose())
        ok_t(Host.mount())
      end
      local writes = cnt(acc_s, "UpdateAsync", "acc-1")
      eq(2, tasks.flush())
      local r, res = acc_s.data["acc-1"], fake:outbound(CH.SHOP)
      same({ writes + exp, exp }, { cnt(acc_s, "UpdateAsync", "acc-1"), r.permanent_levels.SNAKE_BODY })
      if exp == 1 then same({ "queued-platform" }, r.processed_request_order) end
      if rep ~= nil then
        same({ 1, rep }, { #res, res[1].player })
        fields(assert(Protocol.decode_payload(res[1].payload)), { request_id = "queued-platform", ok = true })
      else
        eq(0, #res)
      end
    end

    for _, spec in ipairs({
      { mode = MD.KEEP_REVIVE, raw_id = raw_id(MD.KEEP_REVIVE), cur = "GOLD", price = 5 },
      { mode = MD.PARADISE_COIN, raw_id = raw_id(MD.PARADISE_COIN), cur = "GALLERY", price = 100 },
    }) do
      reset()
      local p, receipts = spawn_w(), obs_ch(CH.REVIVE)
      eq(spec.price, com:GetGoodsInfo(spec.raw_id).Price[fake.enums.CurrencyType[spec.cur]])
      run(p, { { "v", spec.mode, 3, "platform-revive" }, { "s" } })
      assert.is_not_nil(lp(p).revive)
      same({ 1, spec.raw_id, 0, 2 }, {
        #com.prompt_calls, com.prompt_calls[1].raw_goods_id, #receipts, acc_s.data["acc-1"].lifetime_revive_count,
      })
      run(p, {
        { "p", spec.mode, 2 }, { "s" }, { "lp", { revive = H.NIL } },
        { "rec", { lifetime_revive_count = 3, gold_beans = 0, paradise_coins = 0 } },
        { "rl" }, { "rv", "acc-1", 3, 3 }, { "w" }, { "p", spec.mode }, { "s" },
      })
      eq(1, #receipts)
      fields(receipts[1], { ok = true, request_id = "platform-revive", mode = spec.mode })
      assert.is_not_nil(lp(p).revive)
    end
  end)

  it("连续失败面板原单迟到、快照重入超时钟、队列抛错复核及平台预检拦截", function()
    local p = spawn_w()
    run(p, { { "b", 3, "original-size", UP.SIZE }, { "a", 15.05 }, { "w" } })
    com.on_prompt = function()
      coroutine.yield()
      error("failed prompt")
    end

    local function co_step(co, exp, seq, id)
      local c = co or coroutine.create(run)
      local ok, err = coroutine.resume(c, p, { { "b", seq, id, UP.SIZE } })
      ok_t(ok, tostring(err))
      eq(exp, coroutine.status(c))
      return c
    end

    local pa = co_step(nil, "suspended", 4, "failed-a")
    run(p, { { "a", 15.05 }, { "w" } })
    local pb = co_step(nil, "suspended", 5, "failed-b")
    run(p, { { "c", 3 }, { "a", 15.05 } })
    co_step(pa, "dead")
    co_step(pb, "dead")
    com.on_prompt = nil
    run(p, {
      { "e", "prompt_purchase", "failed-a" }, { "e", "prompt_purchase", "failed-b" }, { "p", UP.SIZE },
      { "c", 3, 4, { SIZE = 1 }, { "original-size" } }, { "l", CH.SHOP, { request_id = "original-size", ok = true } },
    })
    local writes = cnt(acc_s, "UpdateAsync", "acc-1")
    run(p, {
      { "p", UP.SIZE }, { "c", 3, 4 }, { "e", "unexpected_completion", nil, false }, { "w" },
      { "b", 6, "after-failed-chain", UP.SIZE }, { "c", 4 }, { "p", UP.SIZE },
      { "c", 4, nil, { SIZE = 2 }, { "original-size", "after-failed-chain" } },
    })
    eq(writes + 1, cnt(acc_s, "UpdateAsync", "acc-1"))

    reset()
    local p2, snaps = spawn_w(), fake:remote(CH.SNAPSHOT)
    run(p2, { { "b", 3, "reentrant-timeout", UP.SNAKE_BODY }, { "c", 1 } })
    run(p2, { { "a", com.prompt_calls[1].show_time + 5 - 0.15 }, { "c", 1, 0 } })
    local send = snaps.FireClient
    snaps.FireClient = function(s, t, payload)
      snaps.FireClient = send
      send(s, t, payload)
      fake.heartbeat:Fire(SNAP_S)
    end
    adv_s(fake, 1)
    local r2, entry2 = last_dec(CH.SHOP)
    same({ 1, p2 }, { #fake:outbound(CH.SHOP), entry2.player })
    fields(r2, { request_id = "reentrant-timeout", reason = RS.PURCHASE_TIMEOUT, ok = false })
    run(p2, {
      { "w" }, { "b", 4, "reentrant-next", UP.SPEED }, { "c", 2 },
      { "p", UP.SPEED }, { "c", 2, 2 }, { "l", CH.SHOP, { request_id = "reentrant-next", ok = true } },
    })
    eq(raw_id(UP.SPEED), com.prompt_calls[2].raw_goods_id)

    reset()
    local p3 = spawn_w()
    run(p3, {
      { "b", 3, "body-before-queue-fault", UP.SNAKE_BODY }, { "a", 15.05 }, { "w" },
      { "b", 4, "queued-fault", UP.SPEED }, { "c", 2 },
    })
    local upd, get_info = acc_s.UpdateAsync, com.GetGoodsInfo
    acc_s.UpdateAsync = function(s, k, tf)
      acc_s.UpdateAsync = upd
      com:complete_purchase(raw_id(UP.SPEED), 1, p3)
      return upd(s, k, tf)
    end

    com.GetGoodsInfo = function(s, rid)
      if rid == raw_id(UP.SPEED) then
        return setmetatable({}, { __index = function() error("queued goods fault") end })
      end
      return get_info(s, rid)
    end
    local ok3, err3 = pcall(run, p3, { { "p", UP.SNAKE_BODY } })
    com.GetGoodsInfo = get_info
    ok_t(ok3, tostring(err3))

    local errs3 = errs_of().purchase
    eq(1, #errs3)
    fields(errs3[1], {
      stage = "process_purchase", request_id = "queued-fault", account_id = "acc-1", product = UP.SPEED,
    })
    assert.matches("queued goods fault", errs3[1].error, 1, true)
    run(p3, {
      { "c", 2, nil, { SPEED = 0 }, { "body-before-queue-fault" } }, { "p", UP.SPEED }, { "c", 2, nil, { SPEED = 0 } },
      { "w" }, { "b", 5, "after-queue-fault", UP.SIZE }, { "c", 3 }, { "p", UP.SIZE },
      { "c", 3, nil, { SIZE = 1 }, { "body-before-queue-fault", "after-queue-fault" } },
    })

    reset()
    local p4 = spawn_w()
    acc_s.data["acc-1"].permanent_levels.SNAKE_BODY = 99
    run(p4, {
      { "ld" }, { "b", 3, "platform-max-level", UP.SNAKE_BODY }, { "l", CH.SHOP, { reason = RS.MAX_LEVEL } }, { "f" },
      { "v", MD.KEEP_REVIVE, 5, "platform-alive" },
      { "l", CH.REVIVE, { request_id = "platform-alive", reason = RS.INVALID_STATE } }, { "c", 0 },
    })
  end)

  it("迟到完成交错、离场重进补单，R2 付费复活持久化及 R4 榜单昵称 UTF-8 清洗", function()
    local p1 = spawn_w()
    run(p1, {
      { "v", MD.KEEP_REVIVE, 3, "late-revive" }, { "f" }, { "w" }, { "p", MD.KEEP_REVIVE }, { "s" },
      { "rv", "acc-1", 3 }, { "e", "post_charge_invalid", "late-revive" },
      { "b", 5, "after-late-revive", UP.SPEED }, { "c", 2 },
    })
    assert.is_not_nil(lp(p1).revive)

    reset()
    local p2 = spawn_w()
    run(p2, {
      { "sh", 3, "keep-body", UP.SNAKE_BODY, 1 }, { "sh", 4, "keep-card", UP.REVIVE_TIME_CARD, 2 },
      { "v", MD.KEEP_REVIVE, 5, "keep-first" }, { "c", 3 }, { "p", MD.KEEP_REVIVE },
      { "p", UP.SNAKE_BODY, 2 }, { "p", UP.REVIVE_TIME_CARD, 2 }, { "s" },
      { "c", 3, nil, { SNAKE_BODY = 1, REVIVE_TIME_CARD = 0 } }, { "lp", { revive = H.NIL } }, { "rv", "acc-1", 5 },
    })

    local reviews = 0
    for _, e in ipairs(errs_of().purchase) do
      if e.request_id == "keep-card" and e.stage == "post_charge_invalid" then
        reviews = reviews + 1
        fields(e, { account_id = "acc-1", raw_goods_id = raw_id(UP.REVIVE_TIME_CARD), error = RS.INVALID_STATE })
      end
    end
    eq(1, reviews)
    run(p2, { { "w" }, { "b", 6, "after-card-review", UP.MAGNET }, { "c", 4 } })

    reset()
    run(spawn_w(), {
      { "sh", 3, "late-body", UP.SNAKE_BODY, 1 }, { "b", 4, "active-speed", UP.SPEED }, { "p", UP.SNAKE_BODY },
      { "c", 2, nil, { SNAKE_BODY = 1 } }, { "l", CH.SHOP, { request_id = "late-body", ok = true } },
      { "p", UP.SPEED }, { "c", 2, nil, { SPEED = 1 } },
    })
    ok_t(acc_s.data["acc-1"].processed_requests["late-body"].ok)

    reset()
    local p4 = spawn_w()
    run(p4, {
      { "b", 3, "body-after-free", UP.SNAKE_BODY }, { "f" }, { "p", UP.SNAKE_BODY, 2 },
      { "s" }, { "c", 1, nil, { SNAKE_BODY = 1 } },
    })
    same({ 1, true }, { lp(p4).upgrades.SNAKE_BODY, acc_s.data["acc-1"].processed_requests["body-after-free"].ok })

    reset()
    local p5 = spawn_w()
    run(p5, { { "b", 3, "before-leave", UP.SNAKE_BODY }, { "c", 1 }, { "rm" } })
    local re = fake:add_player(fake:make_player("acc-1"))
    fake:set_player(re)
    HH.enter_and_select(fake, re, 1, 3)
    run(re, {
      { "w" }, { "b", 3, "after-rejoin", UP.SPEED }, { "c", 2 },
      { "p", UP.SNAKE_BODY, 1, p5 }, { "p", UP.SPEED }, { "c", 2, nil, { SNAKE_BODY = 1, SPEED = 1 } },
    })
    local res5 = fake:outbound(CH.SHOP)
    same({ re, true }, { res5[#res5 - 1].player, assert(Protocol.decode_payload(res5[#res5 - 1].payload)).ok })

    reset()
    local coins = COIN_P + 40
    local p6 = spawn_w(7, coins)
    run(p6, {
      { "rc", p6, "paradise-persist-1" }, { "a" },
      { "rec", { paradise_coins = coins, gold_beans = 7, lifetime_revive_count = 3 } }, { "rv", "acc-1", 3, 3 },
      { "s" }, { "lp", { paradise_coins = coins, revive = H.NIL } }, { "ld" }, { "s" },
      { "lp", { paradise_coins = coins, lifetime_revive_count = 3 } },
    })

    reset()
    local beans = Config.REVIVE.KEEP_REVIVE_PRICE_GOLD_BEANS * 4
    local p7 = spawn_w(beans, 100)
    acc_s.update_failures, acc_s.update_failures_after_write = 3, 1
    HH.complete_paid_revive(fake, p7, MD.KEEP_REVIVE, 3, "keep-persist-timeout-1")
    run(p7, {
      { "a" }, { "rec", { gold_beans = beans, lifetime_revive_count = 3 } }, { "rl" },
      { "rec", { gold_beans = beans, lifetime_revive_count = 3 } }, { "rv", "acc-1", 3, 3 },
    })

    reset()
    local p8 = { UserId = "uid-p1", Name = "一只小飘飘," }
    fake:set_player(p8)
    ok_t(Host.mount())
    run(p8, { { "ld" }, { "ld", { UserId = "uid-p2" } } })
    local t1, t2 = Kernel.AccountToken.encode("uid-p1"), Kernel.AccountToken.encode("uid-p2")
    rev_s.data[t1], rev_s.data[t2], rev_s.data["acc-offline"] = 7, 5, 3

    local ok8, msg8, err8 = Host.refresh_leaderboard(REVIVES)
    ok_t(ok8, tostring(err8))
    local e1, e2 = find_e(assert(msg8).entries, t1), find_e(msg8.entries, t2)
    eq("一只小飘飘,", assert(e1).display_name)
    assert.is_nil(e2.display_name)
    assert.is_nil(find_e(msg8.entries, "acc-offline").display_name)
    eq("一只小飘飘,", find_e(last_dec(CH.LEADERBOARD).entries, t1).display_name)
    for _, c in ipairs({
      { raw = string.rep("飘", 30), exp = string.rep("飘", 21), max_b = 64 },
      { raw = "小\n飘\t蛋", exp = "小飘蛋" },
      { raw = "\n\t  ", exp = nil },
    }) do
      p8.Name = c.raw
      local rok, rmsg = Host.refresh_leaderboard(REVIVES)
      ok_t(rok)
      local got = find_e(rmsg.entries, t1).display_name
      eq(c.exp, got)
      if c.max_b ~= nil then ok_t(#got <= c.max_b) end
    end
  end)
end)
