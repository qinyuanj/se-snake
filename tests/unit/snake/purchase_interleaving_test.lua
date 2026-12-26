local Protocol = require("common.arena_messages.api").Protocol
local Host = require("server.gate.api").Host
local UiKit = require("client.arena_panels.api")
local H = require("tests.support.arena_test_helpers")
local FakeHost = require("tests.support.fake_host")
local FakeUI = require("tests.support.fake_ui_factory")
local HH = require("tests.support.host_test_helpers")
local GoodsCatalog = require("tests.support.server_gate_harness").GoodsCatalog

local CH, MT = Protocol.CHANNELS, Protocol.MESSAGE_TYPES
local UP, MD, RS = Protocol.UPGRADES, Protocol.REVIVE_MODES, Protocol.REJECTION_REASONS
local raw_id, ACC, SNAP_S, TO_S, WRITES = GoodsCatalog.get_raw_id, "purchase-interleaving", 0.2, 15.01, 4
local SUP, AMB, PCI, SR = "superseded_purchase", "ambiguous_completion", "post_charge_invalid", "send_receipt"
local eq, same, fields, ok_t = assert.are.equal, assert.are.same, H.assert_fields, assert.is_true

describe("购买交错时序", function()
  local fake, store, com, seq

  local function cleanup()
    if fake == nil then return end
    Host.dispose()
    fake:uninstall()
    fake = nil
  end

  local function reset()
    cleanup()
    math.randomseed(114, 88)
    fake = FakeHost.new()
    fake:install()
    store, com, seq = fake:account_store(), fake.commodity_service, 0
    store.data[ACC] = HH.make_account_record(0, 0, nil, 6, 0)
    HH.mount_with_gm()
  end

  before_each(reset)

  after_each(cleanup)

  local function send(p, kind, id, f)
    seq = seq + 1
    f.request_id = id
    HH.send_command_as(fake, p, assert(Protocol.new_message(kind, seq, f)))
  end

  local function enter(p, color)
    send(p, MT.ENTER_ROOM, "enter", {})
    send(p, MT.SELECT_COLOR, "color", { color_index = color or 1 })
    HH.wait_until_revive_waiting(fake, p)
  end

  local function join(id, color)
    local aid = id or ACC
    if id ~= nil then store.data[aid] = HH.make_account_record(0, 0, nil, 6, 0) end
    local p = fake:add_player(fake:make_player(aid))
    enter(p, color)
    return p
  end

  local function wire_buy(serial, id, prod)
    local msg = assert(Protocol.new_message(MT.PURCHASE_REQUEST, serial, { request_id = id, product = prod }))
    return assert(Protocol.encode(msg))
  end

  local function co_op(co, fn, ...)
    local c = co or coroutine.create(fn)
    local ok, err = coroutine.resume(c, ...)
    ok_t(ok, tostring(err))
    local want = "suspended"
    if co ~= nil then want = "dead" end
    eq(want, coroutine.status(c))
    return c
  end

  local function panel_for(p, ch)
    local ui = FakeUI.new()
    local panel = UiKit.RevivePanel.new(ui)
    panel:Init()
    panel:Update(assert(HH.latest_snapshot_any(fake, p)))
    local applied = {}
    if ch ~= nil then
      fake:remote(ch).OnClientEvent:Connect(function(payload)
        applied[#applied + 1] = panel:apply_receipt(assert(Protocol.decode_payload(payload)))
      end)
    end
    return panel, ui.nodes, applied
  end

  local function assert_r(ch, idx, f, who)
    local out = assert(fake:outbound(ch)[idx])
    local r = assert(Protocol.decode_payload(out.payload))
    if who ~= nil then eq(who, out.player) end
    if f ~= nil then fields(r, f) end
    return r
  end

  local function run(p, steps, panel)
    local cmd = fake:remote(CH.COMMAND).OnServerEvent
    for _, s in ipairs(steps) do
      local op = s[1]
      if op == "b" then
        send(s[4] or p, MT.PURCHASE_REQUEST, s[2], { product = s[3] })
      elseif op == "p" then
        for _ = 1, s[3] or 1 do com:complete_purchase(raw_id(s[2]), 1, s[4] or p) end
      elseif op == "a" then
        fake:advance_time(s[2])
      elseif op == "w" then
        HH.wait_until_revive_waiting(fake, s[2] or p)
      elseif op == "t" then
        send(p, MT.PURCHASE_REQUEST, s[2], { product = s[3] })
        fake:advance_time(TO_S)
        HH.wait_until_revive_waiting(fake, p)
      elseif op == "f" then
        for _ = 1, s[3] or 1 do cmd:Fire(s[4] or p, s[2]) end
      elseif op == "v" then
        send(p, MT.CHOOSE_REVIVE, s[2], { mode = s[3] })
      elseif op == "ri" then
        send(p, MT.PURCHASE_REQUEST, s[2], { product = s[3] })
        store.update_failures = WRITES
        com:complete_purchase(raw_id(s[3]), 1, p)
        eq(0, store.update_failures)
      elseif op == "c" then
        if s[2] ~= nil then eq(s[2], #com.prompt_calls) end
        if s[3] ~= nil then eq(s[3], #fake:outbound(CH.SHOP)) end
        local rec = assert(store.data[ACC])
        if s[4] ~= nil then same(s[4], rec.processed_request_order) end
        if s[5] ~= nil then fields(rec.permanent_levels, s[5]) end
      elseif op == "r" then
        assert_r(s[2], s[3], s[4], s[5])
      elseif op == "er" then
        local n = 0
        for _, e in ipairs(Host.get_account_errors().purchase) do
          if e.account_id == ACC and e.stage == s[2] and e.request_id == s[3] then
            eq(s[4], e.error)
            n = n + 1
          end
        end
        eq(1, n, s[3])
      elseif op == "sa" then
        com.goods[raw_id(s[2])].IsForSale = s[3]
      elseif op == "dl" then
        com.goods[raw_id(s[2])] = nil
      elseif op == "pe" then
        com.prompt_error = s[2]
      elseif op == "rm" then
        fake:remove_player(s[2] or p)
      elseif op == "rt" then
        local ok, err = Host.retry_pending_purchase(ACC)
        eq(s[2], ok)
        if s[3] ~= nil then eq(s[3], err) end
      elseif op == "lp" then
        fields(HH.latest_snapshot_any(fake, s[3] or p).local_player, s[2])
      elseif op == "bp" then
        ok_t(panel:begin_purchase(s[2], s[3]))
      elseif op == "br" then
        ok_t(panel:begin_revive(s[2], s[3]))
      end
    end
  end

  local function stage_A_B(p)
    seq = seq + 1
    local first = wire_buy(seq, "A", UP.SIZE)
    seq = seq + 1
    local paid = wire_buy(seq, "B", UP.SIZE)
    run(p, {
      { "f", first }, { "c", 1 }, { "a", TO_S },
      { "r", CH.SHOP, 1, { request_id = "A", reason = RS.PURCHASE_TIMEOUT } },
      { "w" }, { "f", paid }, { "er", SUP, "A", AMB }, { "p", UP.SIZE },
    })
    return first, paid
  end

  it("已裁超时重放、停售 ID 换商品及大量停售预检失败后追踪去重均不重开", function()
    local p = join()
    local orig = stage_A_B(p)
    run(p, {
      { "c", 2, 2, { "B" }, { SIZE = 1 } }, { "f", orig, 2 }, { "p", UP.SIZE },
      { "c", 2, 2, { "B" }, { SIZE = 1 } }, { "rm" },
    })
    p = join()
    local other = join("other-buyer", 2)
    run(p, {
      { "f", orig }, { "c", 2 }, { "f", orig, 1, other }, { "w" }, { "b", "C", UP.SIZE },
      { "f", orig }, { "c", 4, 2 }, { "p", UP.SIZE }, { "c", nil, nil, { "B", "C" }, { SIZE = 2 } },
    })
    eq(other, com.prompt_calls[3].player)

    reset()
    run(join(), {
      { "sa", UP.SPEED, false }, { "b", "catalog", UP.SPEED },
      { "r", CH.SHOP, 1, { request_id = "catalog", reason = RS.NOT_FOR_SALE, ok = false } },
      { "sa", UP.SPEED, true }, { "b", "catalog", UP.SPEED }, { "b", "catalog", UP.MAGNET },
      { "c", 0, 1 }, { "b", "new-id", UP.MAGNET }, { "p", UP.MAGNET },
      { "c", nil, nil, { "new-id" }, { MAGNET = 1 } },
    })

    reset()
    local p3 = join()
    local first, paid = stage_A_B(p3)
    local o3, limit = join("other-buyer", 2), Protocol.LIMITS.MAX_TRACKED_REQUESTS
    run(p3, {
      { "w" }, { "t", "late", UP.MAGNET }, { "pe", "not_for_sale" }, { "b", "prompt-failed", UP.SPEED },
      { "pe", nil }, { "r", CH.SHOP, 4, { request_id = "prompt-failed", ok = false } }, { "c", 4 },
      { "f", first, 1, o3 }, { "p", UP.SIZE, 1, o3 }, { "sa", UP.SPEED, false },
    })
    eq(o3, assert(com.prompt_calls[5]).player)
    for i = 1, limit do send(p3, MT.PURCHASE_REQUEST, "unlisted-" .. i, { product = UP.SPEED }) end
    local rc = limit + 5
    run(p3, {
      { "sa", UP.SPEED, true }, { "c", 5, rc },
      { "r", CH.SHOP, rc, { request_id = "unlisted-" .. limit, reason = RS.NOT_FOR_SALE } },
      { "f", first, 1, o3 }, { "p", UP.SIZE, 1, o3 }, { "f", paid }, { "p", UP.SIZE }, { "p", UP.MAGNET, 2 },
      { "f", first }, { "p", UP.SIZE }, { "c", 5, nil, { "B", "late" }, { SIZE = 1, MAGNET = 1 } },
      { "b", "prompt-failed", UP.MAGNET }, { "p", UP.MAGNET }, { "c", 5, rc + 1, { "B", "late" }, { MAGNET = 1 } },
    })
    local ob = store.data["other-buyer"]
    same({ { "A" }, 1 }, { ob.processed_request_order, ob.permanent_levels.SIZE })
  end)

  it("预检无回执恢复原样重试（档案已/未加载），及跨重进旧新 Player 归属与入账", function()
    for _, loaded in ipairs({ false, true }) do
      reset()
      local exp = "loaded"
      if not loaded then store.get_failures, exp = 20, "load_failed" end
      local p, orig = fake:add_player(fake:make_player(ACC)), wire_buy(3, "same-id", UP.SIZE)
      eq(exp, Host.get_account_status(ACC))
      run(p, { { "f", orig }, { "c", 0, 0 } })
      if not loaded then
        store.get_failures = 0
        ok_t(Host.load_account(p))
      end
      enter(p, 1)
      run(p, { { "f", orig }, { "c", 1 }, { "p", UP.SIZE }, { "c", nil, 1, { "same-id" }, { SIZE = 1 } } })
    end

    reset()
    local old0 = join()
    run(old0, { { "b", "old", UP.SIZE }, { "p", UP.SIZE }, { "rm" } })
    local cur0 = join()
    run(cur0, {
      { "b", "new", UP.SIZE }, { "p", UP.SIZE, 1, old0 }, { "c", nil, 1, { "old" }, { SIZE = 1 } },
      { "p", UP.SIZE, 2 }, { "r", CH.SHOP, 2, { request_id = "new" }, cur0 },
      { "c", nil, 2, { "old", "new" }, { SIZE = 2 } },
    })

    for _, old_first in ipairs({ true, false }) do
      reset()
      local old = join()
      run(old, { { "b", "old", UP.SIZE }, { "a", TO_S }, { "rm" } })
      local cur = join()
      local p1, p2, id1, id2 = old, cur, "old", "new"
      if not old_first then p1, p2, id1, id2 = p2, p1, id2, id1 end
      run(cur, {
        { "b", "new", UP.SIZE }, { "p", UP.SIZE, 2, p1 }, { "c", nil, nil, { id1 }, { SIZE = 1 } },
        { "p", UP.SIZE, 2, p2 }, { "c", nil, 3, { id1, id2 }, { SIZE = 2 } },
        { "r", CH.SHOP, 2, { ok = true, request_id = id1 }, cur },
        { "r", CH.SHOP, 3, { ok = true, request_id = id2 }, cur },
      })
    end
  end)

  it("裁剪超时旧单复核、重试预留跨商品 ID、同键冲突复核与离场重试 GC 回收", function()
    local p = join()
    run(p, { { "t", "first", UP.SIZE } })
    com.on_prompt = function() coroutine.yield() end
    local s2 = co_op(nil, send, p, MT.PURCHASE_REQUEST, "second", { product = UP.SIZE })
    run(p, { { "a", TO_S }, { "w" } })
    local s3 = co_op(nil, send, p, MT.PURCHASE_REQUEST, "third", { product = UP.SIZE })
    co_op(s3)
    co_op(s2)
    run(p, {
      { "p", UP.SIZE, 2 }, { "c", nil, nil, { "third" }, { SIZE = 1 } },
      { "er", SUP, "first", AMB }, { "er", SUP, "second", AMB },
    })

    reset()
    run(join(), {
      { "ri", "retry-key", UP.SIZE }, { "p", UP.SIZE }, { "b", "next-size", UP.SIZE }, { "p", UP.SIZE },
      { "b", "retry-key", UP.SPEED }, { "c", 2 }, { "rt", true },
      { "c", nil, nil, { "next-size", "retry-key" }, { SIZE = 2, SPEED = 0 } },
      { "rt", false, "no_pending_purchase" },
    })
    eq(UP.SIZE, store.data[ACC].processed_requests["retry-key"].product)

    reset()
    local p3 = join()
    run(p3, { { "ri", "collision", UP.SIZE } })
    local r3, eid3 = store.data[ACC], HH.latest_snapshot_any(fake, p3).local_player.entity_id
    r3.permanent_levels.SPEED, r3.processed_request_order = 1, { "collision" }
    r3.processed_requests = {
      collision = {
        account_id = ACC, request_id = "collision", entity_id = eid3, product = UP.SPEED,
        level = 1, max_level = 30, ok = true, cost = 5, currency = Protocol.CURRENCIES.GOLD_BEANS, balance = 0,
      },
    }
    run(p3, {
      { "rt", false, RS.CONFLICT }, { "c", nil, nil, { "collision" }, { SIZE = 0 } },
      { "er", "persist_rejected", "collision", "request_id_collision" },
      { "r", CH.SHOP, 1, { ok = false, product = UP.SIZE, reason = RS.CONFLICT } },
    })
    eq(UP.SPEED, r3.processed_requests.collision.product)

    reset()

    local weak
    do
      local p4, shop = join(), fake:remote(CH.SHOP)
      run(p4, { { "ri", "size-retry", UP.SIZE }, { "ri", "speed-retry", UP.SPEED } })
      local tx = shop.FireClient
      shop.FireClient = function() error("回执发送失败", 0) end
      run(p4, {
        { "b", "paid-magnet", UP.MAGNET }, { "p", UP.MAGNET },
        { "er", SR, "paid-magnet", "回执发送失败" }, { "rm" },
      })
      weak = setmetatable({ p4 }, { __mode = "v" })
      shop.FireClient = tx
    end
    for _, msgs in pairs(fake.sent) do
      for i = #msgs, 1, -1 do msgs[i] = nil end
    end
    for i = #com.prompt_calls, 1, -1 do com.prompt_calls[i] = nil end
    collectgarbage("collect")
    assert.is_nil(weak[1], "待补写订单不能持有离场 Player")
    ok_t(Host.retry_pending_purchase(ACC))

    local cur = join()
    run(cur, {
      { "rt", true }, { "c", nil, 1, { "paid-magnet", "size-retry", "speed-retry" }, { SIZE = 1, SPEED = 1 } },
      { "r", CH.SHOP, 1, { ok = true, request_id = "speed-retry" }, cur },
    })
  end)

  it("离场后旧预检、旧开窗抛错与旧停售发送恢复均不干扰重进会话", function()
    for _, c in ipairs({
      { old_id = "retry", new_id = "retry", p0 = 0, p1 = 1, k = "pre" },
      { old_id = "old-prompt", new_id = "new-prompt", p0 = 1, p1 = 2, k = "prm" },
      { old_id = "unsent", new_id = "unsent", p0 = 0, p1 = 1, k = "snd" },
    }) do
      reset()
      local old, cmd, shop = join(), fake:remote(CH.COMMAND).OnServerEvent, fake:remote(CH.SHOP)
      local w, orig_info, orig_tx = wire_buy(3, c.old_id, UP.SIZE), com.GetGoodsInfo, shop.FireClient
      if c.k == "pre" then
        com.GetGoodsInfo = function(s, rid)
          coroutine.yield()
          return orig_info(s, rid)
        end
      elseif c.k == "prm" then
        com.on_prompt = function(p)
          if p == old then
            coroutine.yield()
            error("旧玩家开窗失败", 0)
          end
        end
      else
        com.goods[raw_id(UP.SIZE)].IsForSale = false
        shop.FireClient = function(s, recp, payload)
          if recp == old then
            coroutine.yield()
            return orig_tx(s, recp, payload)
          end
          error("新玩家回执首发失败", 0)
        end
      end
      local co = co_op(nil, cmd.Fire, cmd, old, w)
      if c.k == "snd" then cmd:Fire(old, w) end
      run(old, { { "c", c.p0, 0 }, { "rm" }, { "sa", UP.SIZE, true } })
      if c.k == "pre" then com.GetGoodsInfo = orig_info end

      local cur = join()
      local panel = panel_for(cur)
      if c.k == "prm" then run(cur, { { "f", w }, { "c", 1 } }) end
      ok_t(panel:begin_purchase(UP.SIZE, c.new_id))
      if c.k == "prm" then
        run(cur, { { "b", c.new_id, UP.SIZE } })
      else
        cmd:Fire(cur, w)
      end
      same({ c.p1, cur }, { #com.prompt_calls, com.prompt_calls[c.p1].player })
      local idx = 1
      if c.k == "snd" then
        idx = 2
        run(cur, {
          { "p", UP.SIZE }, { "c", nil, 0, { c.new_id }, { SIZE = 1 } },
          { "er", SR, c.new_id, "新玩家回执首发失败" },
        })
        ok_t(panel:view().shop_by_id[UP.SIZE].pending)
        shop.FireClient = orig_tx
        co_op(co)
        for _ = 1, 20 do fake:advance_time(1) end
        run(cur, {
          { "c", nil, 2 },
          { "r", CH.SHOP, 1, { request_id = c.old_id, ok = false, reason = RS.NOT_FOR_SALE }, old },
        })
      else
        co_op(co)
        same({ 0, true }, { #fake:outbound(CH.SHOP), panel:view().shop_by_id[UP.SIZE].pending })
        run(cur, { { "p", UP.SIZE }, { "f", w } })
        if c.k == "pre" then run(cur, { { "p", UP.SIZE } }) end
        run(cur, { { "a", TO_S }, { "c", c.p1, 1, { c.new_id }, { SIZE = 1 } } })
      end

      local r = assert_r(CH.SHOP, idx, { request_id = c.new_id, product = UP.SIZE, ok = true, level = 1 }, cur)
      ok_t(panel:apply_receipt(r))
      same({ false, "购买成功" }, { panel:view().shop_by_id[UP.SIZE].pending, panel:view().feedback_text })
    end
  end)

  it("面板回执与反馈交错：旧世代复活补发、超时后终态替换、旧失败保留新反馈与满级减时卡自动复活", function()
    local p, rev = join(), fake:remote(CH.REVIVE)
    local panel, _, applied = panel_for(p, CH.REVIVE)
    local tx, n = rev.FireClient, 0
    rev.FireClient = function(s, recp, payload)
      if assert(Protocol.decode_payload(payload)).request_id == "old-revive" then
        n = n + 1
        if n < 4 then error("延后复活回执") end
      end
      tx(s, recp, payload)
    end
    run(p, {
      { "br", MD.KEEP_REVIVE, "old-revive" }, { "v", "old-revive", MD.KEEP_REVIVE },
      { "p", MD.KEEP_REVIVE }, { "a", SNAP_S }, { "lp", { revive = H.NIL } },
    }, panel)

    local live = assert(HH.latest_snapshot_any(fake, p))
    panel:Update(live)
    run(p, { { "w" } })
    local nw = assert(HH.latest_snapshot_any(fake, p))
    eq(live.local_player.entity_id, nw.local_player.entity_id)
    panel:Update(nw)
    local began, rem = panel:begin_revive(MD.PARADISE_COIN, "new-revive"), nw.local_player.revive.remaining_ticks
    if began then send(p, MT.CHOOSE_REVIVE, "new-revive", { mode = MD.PARADISE_COIN }) end
    ok_t(rem > 0)
    for _ = 1, 8 do fake:advance_time(1) end
    fields(panel:view(), { visible = true, remaining_ticks = rem })
    same({ { true }, true, true }, { applied, began, panel:view().modes_by_id[MD.PARADISE_COIN].pending })

    reset()
    local p2 = join()
    local pn2, nd2, ap2 = panel_for(p2, CH.REVIVE)
    run(p2, { { "br", MD.KEEP_REVIVE, "unlisted" }, { "v", "unlisted", MD.KEEP_REVIVE }, { "a", TO_S } }, pn2)
    eq("复活失败: 付款已超时", nd2.revive_feedback_text.Text)
    run(p2, { { "sa", MD.KEEP_REVIVE, false }, { "p", MD.KEEP_REVIVE }, { "er", PCI, "unlisted", RS.NOT_FOR_SALE } })
    same({ { true, true }, "复活失败: 商品未在售", true }, {
      ap2, nd2.revive_feedback_text.Text, nd2.revive_mode_keep_revive_button.TouchEnabled,
    })
    assert.is_false(pn2:apply_receipt(assert_r(CH.REVIVE, 2)))

    reset()
    local p3 = join()
    local pn3, nd3, ap3 = panel_for(p3, CH.SHOP)
    run(p3, {
      { "bp", UP.SIZE, "old-size" }, { "t", "old-size", UP.SIZE }, { "sa", UP.SPEED, false },
      { "bp", UP.SPEED, "new-speed" }, { "b", "new-speed", UP.SPEED }, { "dl", UP.SIZE }, { "p", UP.SIZE },
    }, pn3)
    local r3 = assert_r(CH.SHOP, 3, { reason = RS.NOT_FOUND })
    same({ { true, true, true }, "购买失败: 商品未在售", true }, {
      ap3, nd3.revive_feedback_text.Text, nd3.revive_shop_SIZE_button.TouchEnabled,
    })
    assert.is_false(pn3:apply_receipt(r3))

    reset()
    local prod, k = UP.REVIVE_TIME_CARD, "revive_shop_REVIVE_TIME_CARD_"
    store.data[ACC].permanent_levels[prod] = 11
    local p4 = join()
    local pn4, nd4, ap4 = panel_for(p4, CH.SHOP)
    ok_t(HH.latest_snapshot_any(fake, p4).local_player.revive.remaining_ticks > 0)
    run(p4, { { "bp", prod, "last-card" }, { "b", "last-card", prod } }, pn4)
    assert.is_nil(nd4.revive_mode_free_button)
    run(p4, { { "p", prod }, { "r", CH.SHOP, 1, { ok = true, level = 12 } } })
    same({ { true }, "12/12", false, true }, {
      ap4, nd4[k .. "level"].Text, nd4[k .. "button"].TouchEnabled, pn4:view().visible,
    })
    run(p4, { { "a", 2 }, { "lp", { revive = H.NIL } } })
    pn4:Update(assert(HH.latest_snapshot_any(fake, p4)))
    same({ false, false }, { pn4:view().visible, nd4.revive_countdown_value.Visible })
  end)

  it("前序落盘让出跨窗口互斥与先付款保护，及同次阵亡与跨世代付费复活边界", function()
    for _, c in ipairs({ { conflict = true, shop_n = 4, idx1 = 3 }, { conflict = false, shop_n = 3, idx1 = 2 } }) do
      reset()
      local p, orig, done = join(), store.UpdateAsync, false
      run(p, { { "t", "late-1", UP.SIZE }, { "c", 1, 1 } })
      store.UpdateAsync = function(s, k, tf)
        if not done then
          done = true
          coroutine.yield()
        end
        return orig(s, k, tf)
      end
      local late_pay = co_op(nil, com.complete_purchase, com, raw_id(UP.SIZE), 1, p)
      if c.conflict then
        run(p, {
          { "r", CH.SHOP, 1, { request_id = "late-1", reason = RS.PURCHASE_TIMEOUT } },
          { "b", "active-2", UP.SPEED }, { "c", 2 }, { "p", UP.SPEED }, { "a", TO_S }, { "c", nil, 1 },
          { "b", "third-3", UP.MAGNET }, { "c", 2 },
          { "r", CH.SHOP, 2, { request_id = "third-3", ok = false, reason = RS.CONFLICT } },
        })
      else
        com.on_prompt = function()
          coroutine.yield()
          error("面板返回异常", 0)
        end
        local pr = co_op(nil, send, p, MT.PURCHASE_REQUEST, "active-2", { product = UP.SPEED })
        run(p, { { "p", UP.SPEED } })
        co_op(pr)
        run(p, { { "c", nil, 1 } })
      end
      co_op(late_pay)
      run(p, {
        { "c", nil, c.shop_n, { "late-1", "active-2" }, { SIZE = 1, SPEED = 1 } },
        { "r", CH.SHOP, c.idx1, { request_id = "late-1", ok = true, level = 1 } },
        { "r", CH.SHOP, c.idx1 + 1, { request_id = "active-2", ok = true, level = 1 } },
      })
    end

    reset()
    local p1 = join()
    local lp0 = HH.latest_snapshot_any(fake, p1).local_player
    same({ true, 0 }, { lp0.revive ~= nil, lp0.session_revive_count })
    run(p1, { { "v", "same-death-keep", MD.KEEP_REVIVE }, { "c", 1 }, { "p", MD.KEEP_REVIVE } })
    eq(1, #fake:outbound(CH.REVIVE))

    local r = assert_r(CH.REVIVE, 1, { request_id = "same-death-keep", ok = true, mode = MD.KEEP_REVIVE }, p1)
    same({ true, {} }, { lp0.entity_id ~= r.entity_id, Host.get_account_errors().purchase })
    run(p1, { { "a", SNAP_S }, { "lp", { revive = H.NIL, entity_id = r.entity_id, session_revive_count = 1 } } })

    reset()
    local p2 = join()
    local lp1 = HH.latest_snapshot_any(fake, p2).local_player
    local eid1, tot1 = lp1.entity_id, assert(lp1.revive).total_ticks
    run(p2, { { "v", "stale-death-keep", MD.KEEP_REVIVE }, { "c", 1 } })
    for _ = 1, 50 do
      fake:advance_time(SNAP_S)
      local c = HH.latest_snapshot_any(fake, p2)
      if c ~= nil and c.local_player ~= nil and c.local_player.revive == nil then break end
    end

    local live = HH.latest_snapshot_any(fake, p2).local_player
    local eid2 = live.entity_id
    fields(live, { revive = H.NIL, session_revive_count = 1 })
    assert.are_not.equal(eid1, eid2)
    run(p2, { { "w" }, { "lp", { entity_id = eid2, session_revive_count = 1 } } })
    local lp2 = assert(HH.latest_snapshot_any(fake, p2)).local_player
    local tot2 = assert(lp2.revive).total_ticks
    ok_t(tot2 > tot1 and lp2.revive.remaining_ticks > 0)
    run(p2, {
      { "p", MD.KEEP_REVIVE }, { "er", PCI, "stale-death-keep", RS.INVALID_STATE },
      { "r", CH.REVIVE, 1, { request_id = "stale-death-keep", ok = false, reason = RS.INVALID_STATE } },
      { "a", SNAP_S }, { "lp", { entity_id = eid2, session_revive_count = 1 } },
    })

    local rv3 = assert(HH.latest_snapshot_any(fake, p2).local_player.revive)
    same({ 1, tot2, true }, { #fake:outbound(CH.REVIVE), rv3.total_ticks, rv3.remaining_ticks > 0 })
    run(p2, { { "v", "second-death-paradise", MD.PARADISE_COIN }, { "c", 2 }, { "p", MD.PARADISE_COIN } })

    local r2 = assert_r(CH.REVIVE, 2, { request_id = "second-death-paradise", ok = true })
    same({ 2, true }, { #fake:outbound(CH.REVIVE), eid2 ~= r2.entity_id })
    run(p2, { { "a", SNAP_S }, { "lp", { revive = H.NIL, entity_id = r2.entity_id, session_revive_count = 2 } } })
  end)
end)
