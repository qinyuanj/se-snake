local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Host = require("server.gate.api").Host
local UiKit = require("client.arena_panels.api")
local H = require("tests.support.arena_test_helpers")
local FakeHost = require("tests.support.fake_host")
local FakeUiFactory = require("tests.support.fake_ui_factory")
local HH = require("tests.support.host_test_helpers")
local GoodsCatalog = require("tests.support.server_gate_harness").GoodsCatalog

local Config, DevConfig = Kernel.Config, Kernel.DevConfig
local CH, MT = Protocol.CHANNELS, Protocol.MESSAGE_TYPES
local UP, MD, RS = Protocol.UPGRADES, Protocol.REVIVE_MODES, Protocol.REJECTION_REASONS
local raw_id, STEP_S = GoodsCatalog.get_raw_id, 1 / Config.TICK_RATE
local PCI, SR = "post_charge_invalid", "send_receipt"
local eq, same, fields, ok_t = assert.are.equal, assert.are.same, H.assert_fields, assert.is_true

describe("server.gate Host 购买回执面板恢复与迟到入账幂等", function()
  local fake, store, com, orig_gm

  local function cleanup()
    if fake == nil then return end
    Host.dispose()
    DevConfig.GM_ENABLED = orig_gm
    fake:uninstall()
    fake = nil
  end

  local function reset()
    cleanup()
    orig_gm = DevConfig.GM_ENABLED
    fake = FakeHost.new()
    fake:install()
    store, com = fake:account_store(), fake.commodity_service
  end

  before_each(reset)

  after_each(cleanup)

  local function lp(p)
    return HH.latest_snapshot_any(fake, p).local_player
  end

  local function track_panel(p, ...)
    local factory = FakeUiFactory.new()
    local panel = UiKit.RevivePanel.new(factory)
    panel:Init()
    panel:Update(HH.latest_snapshot_any(fake, p))
    local lists = {}
    for i = 1, select("#", ...) do
      local ch, list = select(i, ...), {}
      lists[i] = list
      fake:remote(ch).OnClientEvent:Connect(function(payload)
        local r = assert(Protocol.decode_payload(payload))
        list[#list + 1] = r
        panel:apply_receipt(r)
      end)
    end
    return panel, factory.nodes, table.unpack(lists)
  end

  local function fail_send(ch, err_msg, once)
    local remote = fake:remote(ch)
    local orig = remote.FireClient
    remote.FireClient = function()
      if once then remote.FireClient = orig end
      error(err_msg)
    end

    return function() remote.FireClient = orig end
  end

  local function run(p, steps, panel, nodes)
    for _, s in ipairs(steps) do
      local op = s[1]
      if op == "b" or op == "t" then
        local m = Protocol.new_message(MT.PURCHASE_REQUEST, s[2], { request_id = s[3], product = s[4] })
        HH.send_command_as(fake, p, m)
        if op == "t" then
          fake:advance_time(s[5] or 15.05)
          HH.wait_until_revive_waiting(fake, p)
        end
      elseif op == "p" then
        for _ = 1, s[3] or 1 do com:complete_purchase(raw_id(s[2]), 1, s[4] or p) end
      elseif op == "v" then
        HH.choose_revive(fake, p, s[2], s[3], s[4])
      elseif op == "a" then
        fake:advance_time(s[2])
      elseif op == "w" then
        HH.wait_until_revive_waiting(fake, s[2] or p)
      elseif op == "s" then
        HH.advance_snapshots(fake, s[2] or 1)
      elseif op == "sa" then
        com.goods[raw_id(s[2])].IsForSale = s[3]
      elseif op == "c" then
        if s[2] ~= nil then eq(s[2], #com.prompt_calls) end
        if s[3] ~= nil then eq(s[3], #fake:outbound(CH.SHOP)) end
        if s[4] ~= nil then fields(store.data["acc-1"].permanent_levels, s[4]) end
        if s[5] ~= nil then same(s[5], store.data["acc-1"].processed_request_order) end
      elseif op == "r" then
        fields(assert(HH.collect_channel(fake, s[2])[s[3]]), s[4])
      elseif op == "pe" then
        eq(s[4] ~= false, HH.has_purchase_error(s[2], s[3]))
      elseif op == "rg" then
        eq(raw_id(s[3]), com.prompt_calls[s[2]].raw_goods_id)
      elseif op == "bp" then
        ok_t(panel:begin_purchase(s[2], s[3]))
      elseif op == "br" then
        ok_t(panel:begin_revive(s[2], s[3]))
      elseif op == "bt" then
        eq(s[3], nodes[s[2]].TouchEnabled)
      elseif op == "fb" then
        eq(s[2], nodes.revive_feedback_text.Text)
      elseif op == "rt" then
        local ok, st = Host.retry_pending_purchase("acc-1")
        same({ s[2], s[3] }, { ok, st })
      end
    end
  end

  it("持久化异步边界：写后超时已复活同步等级，付费复活写回前离场保持余额与榜单跳过", function()
    local price = Config.PERMANENT_UPGRADES.SNAKE_BODY.PRICE_GOLD_BEANS
    local bal, rid, coin_p = price * 2, "host-timeout-apply-fail-1", Config.REVIVE.PARADISE_COIN_REVIVE_PRICE
    local p = HH.mount_and_spawn(fake, {
      { account_id = "acc-1", gold_beans = bal, paradise_coins = coin_p, color_index = 2 },
    }, { gm = true })[1]
    eq("loaded", Host.get_account_status("acc-1"))
    run(p, { { "w" }, { "b", 3, rid, UP.SNAKE_BODY }, { "c", 1, 0 } })
    store.update_failures, store.update_failures_after_write = 3, 1
    run(p, { { "p", UP.SNAKE_BODY }, { "c", 1, 0, { SNAKE_BODY = 1 } } })
    eq(bal, store.data["acc-1"].gold_beans)
    assert.is_not_nil(store.data["acc-1"].processed_requests[rid])
    run(p, { { "a", lp(p).revive.remaining_ticks * STEP_S }, { "s" } })
    assert.is_nil(lp(p).revive)
    run(p, {
      { "rt", true, "completed" }, { "c", 1, 1, { SNAKE_BODY = 1 }, { rid } },
      { "r", CH.SHOP, 1, { ok = true, request_id = rid, cost = price, balance = 0, level = 1 } }, { "s" },
      { "rt", false, "no_pending_purchase" }, { "pe", "persist", rid }, { "pe", "apply_core", rid, false },
      { "b", 5, rid, UP.SNAKE_BODY }, { "c", 1, 1 }, { "b", 6, "host-alive-purchase", UP.SPEED }, { "c", 1, 2 },
      { "r", CH.SHOP, 2, { ok = false, reason = RS.INVALID_STATE } },
    })
    local r = store.data["acc-1"]
    same({ bal, true, bal, 1 }, {
      r.gold_beans, r.processed_requests[rid].ok, lp(p).gold_beans, lp(p).upgrades.SNAKE_BODY,
    })

    reset()
    local tasks, keep_p = HH.install_deferred_task_queue(fake), Config.REVIVE.KEEP_REVIVE_PRICE_GOLD_BEANS
    local p2 = HH.mount_and_spawn(fake, {
      { account_id = "acc-1", paradise_coins = coin_p, color_index = 1 },
      { account_id = "acc-2", gold_beans = keep_p, color_index = 2 },
    }, { gm = true })
    local revives = fake:ordered_store("snake_revives")
    HH.wait_until_revive_waiting(fake, p2)
    HH.complete_paid_revive(fake, p2[1], MD.PARADISE_COIN, 3, "p3-revive-1")
    HH.complete_paid_revive(fake, p2[2], MD.KEEP_REVIVE, 3, "p3-revive-2")
    tasks.pause()
    fake:advance_time(STEP_S)
    local rr = HH.collect_channel(fake, CH.REVIVE, function(m) return m.type == MT.REVIVE_RESULT end)
    same({ 2, true, true, 1 }, { #rr, rr[1].ok, rr[2].ok, tasks.pending_count() })
    fake:remove_player(p2[1])
    p2[2].LoseClient:Fire()
    eq(1, tasks.flush())
    tasks.resume()
    fields(store.data["acc-1"], { paradise_coins = coin_p, lifetime_revive_count = 0 })
    fields(store.data["acc-2"], { gold_beans = keep_p, lifetime_revive_count = 0 })
    assert.is_nil(revives.data["acc-1"])
    assert.is_nil(revives.data["acc-2"])
    ok_t(Host.retry_pending_leaderboards())
    assert.is_nil(revives.data["acc-1"])
    fields(store.data["acc-1"], { paradise_coins = coin_p, lifetime_revive_count = 0 })
    eq(keep_p, store.data["acc-2"].gold_beans)
  end)

  it("商品目录缺失停售错价与付款后停售均拦截发货并恢复面板按钮", function()
    com.goods[raw_id(UP.SNAKE_BODY)] = nil
    com.goods[raw_id(MD.KEEP_REVIVE)].IsForSale = false
    local _, p = HH.spawn_waiting_player(fake, 0, 0)
    ok_t(lp(p).shop.SNAKE_BODY.unavailable)
    same({ MD.FREE, MD.PARADISE_COIN }, lp(p).revive.available_modes)
    com.goods[raw_id(MD.PARADISE_COIN)].Price = { [fake.enums.CurrencyType.GOLD] = 100 }
    run(p, {
      { "b", 3, "missing-goods", UP.SNAKE_BODY }, { "v", MD.KEEP_REVIVE, 4, "off-sale" },
      { "v", MD.PARADISE_COIN, 5, "wrong-currency" }, { "c", 0, 1, { SNAKE_BODY = 0 } },
      { "r", CH.SHOP, 1, { ok = false, reason = RS.NOT_FOUND } },
      { "r", CH.REVIVE, 1, { ok = false, reason = RS.NOT_FOR_SALE } },
      { "r", CH.REVIVE, 2, { ok = false, reason = RS.CONFLICT } },
    })
    same({ 2, 2 }, { #HH.collect_channel(fake, CH.REVIVE), store.data["acc-1"].lifetime_revive_count })
    local missing = false
    for _, e in ipairs(Host.get_account_errors().purchase) do
      if e.stage == "get_goods_info" and e.error:find(raw_id(UP.SNAKE_BODY), 1, true) then missing = true end
    end
    ok_t(missing)

    reset()
    local _, p2 = HH.spawn_waiting_player(fake, 0, 0)
    run(p2, {
      { "b", 3, "platform-delisted", UP.SNAKE_BODY }, { "c", 1 }, { "sa", UP.SNAKE_BODY, false },
      { "p", UP.SNAKE_BODY }, { "b", 4, "after-review", UP.SPEED }, { "c", 2, nil, { SNAKE_BODY = 0 } },
      { "pe", PCI, "platform-delisted" },
    })

    reset()
    local _, p3 = HH.spawn_waiting_player(fake, 0, 0)
    local panel, nodes, receipts = track_panel(p3, CH.REVIVE)
    run(p3, {
      { "br", MD.KEEP_REVIVE, "delisted-paid-revive" }, { "bt", "revive_mode_keep_revive_button", false },
      { "bt", "revive_mode_paradise_coin_button", false }, { "v", MD.KEEP_REVIVE, 3, "delisted-paid-revive" },
      { "sa", MD.KEEP_REVIVE, false }, { "p", MD.KEEP_REVIVE, 2 }, { "s" },
      { "pe", PCI, "delisted-paid-revive" }, { "rg", 1, MD.KEEP_REVIVE },
      { "r", CH.REVIVE, 1, {
        type = MT.REVIVE_RESULT, request_id = "delisted-paid-revive",
        mode = MD.KEEP_REVIVE, reason = RS.NOT_FOR_SALE, ok = false,
      } },
      { "bt", "revive_mode_keep_revive_button", true }, { "bt", "revive_mode_paradise_coin_button", true },
      { "b", 4, "after-revive-review", UP.SPEED }, { "p", UP.SPEED },
      { "c", 2, nil, { SPEED = 1 } }, { "rg", 2, UP.SPEED },
    }, panel, nodes)
    same({ 1, 2 }, { #receipts, store.data["acc-1"].lifetime_revive_count })
    fields(panel:view().modes_by_id[MD.KEEP_REVIVE], { pending = false, enabled = true })
    assert.is_not_nil(lp(p3).revive)
  end)

  it("预检抛错与面板让出后抛错均释放槽位并恢复按钮和旧商品历史", function()
    local _, p = HH.spawn_waiting_player(fake, 0, 0)
    local panel, nodes, receipts = track_panel(p, CH.SHOP)
    local get_info = com.GetGoodsInfo
    com.GetGoodsInfo = function()
      return setmetatable({}, { __index = function() error("precheck goods fault") end })
    end
    run(p, { { "bp", UP.SIZE, "precheck-fault" }, { "bt", "revive_shop_SIZE_button", false } }, panel, nodes)
    local ok, err = pcall(run, p, { { "b", 3, "precheck-fault", UP.SIZE } })
    com.GetGoodsInfo = get_info
    ok_t(ok, tostring(err))

    local errs = Host.get_account_errors().purchase
    same({ 0, 1, 1 }, { #com.prompt_calls, #receipts, #errs })
    fields(receipts[1], { request_id = "precheck-fault", product = UP.SIZE, ok = false })
    fields(errs[1], {
      stage = "precheck_purchase", account_id = "acc-1", request_id = "precheck-fault", product = UP.SIZE,
    })
    assert.matches("precheck goods fault", errs[1].error, 1, true)
    run(p, {
      { "bt", "revive_shop_SIZE_button", true }, { "b", 4, "immediately-after-precheck", UP.SPEED },
      { "p", UP.SPEED }, { "a", 15.05 }, { "w" }, { "b", 5, "later-after-precheck", UP.SIZE }, { "p", UP.SIZE },
      { "c", 2, nil, nil, { "immediately-after-precheck", "later-after-precheck" } },
      { "rg", 1, UP.SPEED }, { "rg", 2, UP.SIZE },
    }, panel, nodes)

    reset()
    local _, p2 = HH.spawn_waiting_player(fake, 0, 0)
    run(p2, { { "t", 3, "original-size", UP.SIZE } })
    com.on_prompt = function()
      com.on_prompt = nil
      coroutine.yield()
      error("resumed prompt fault")
    end
    local co = coroutine.create(run)
    local ok1, err1 = coroutine.resume(co, p2, { { "b", 4, "failed-size", UP.SIZE } })
    ok_t(ok1, tostring(err1))
    same({ "suspended", 2 }, { coroutine.status(co), #com.prompt_calls })
    run(p2, { { "a", 15.05 }, { "w" }, { "b", 5, "active-speed", UP.SPEED }, { "c", 3 } })
    local ok2, err2 = coroutine.resume(co)
    ok_t(ok2, tostring(err2))
    eq("dead", coroutine.status(co))
    run(p2, {
      { "pe", "prompt_purchase", "failed-size" }, { "c", 3, 2 }, { "r", CH.SHOP, 2, { request_id = "failed-size" } },
      { "b", 6, "blocked-by-speed", UP.MAGNET }, { "p", UP.SIZE }, { "p", UP.SPEED },
      { "r", CH.SHOP, 3, { reason = RS.CONFLICT } }, { "c", 3, nil, nil, { "original-size", "active-speed" } },
    })
  end)

  it("超时宽限期与超时回执恢复按钮原地再买，超时和复核回执首发抛错后退避补发", function()
    local _, p = HH.spawn_waiting_player(fake, 0, 0)
    run(p, { { "b", 3, "timeout-body", UP.SNAKE_BODY }, { "c", 1 } })
    run(p, {
      { "a", com.prompt_calls[1].show_time + 4 }, { "b", 4, "within-grace", UP.SPEED }, { "c", 1, 1 },
      { "r", CH.SHOP, 1, { reason = RS.CONFLICT } }, { "a", 1.1 }, { "w" },
      { "b", 5, "after-timeout", UP.SPEED }, { "c", 2 }, { "rg", 2, UP.SPEED },
    })

    reset()
    local _, p2 = HH.spawn_waiting_player(fake, 0, 0)
    local panel, nodes, sr, rr = track_panel(p2, CH.SHOP, CH.REVIVE)
    local sb, kb = "revive_shop_SNAKE_BODY_button", "revive_mode_keep_revive_button"
    local rid_b, rid_k = "body-timeout", "keep-timeout"
    run(p2, {
      { "bp", UP.SNAKE_BODY, rid_b }, { "b", 3, rid_b, UP.SNAKE_BODY },
      { "c", 1 }, { "bt", sb, false }, { "a", 15.05 }, { "w" }, { "bt", sb, true },
      { "fb", "购买失败: 付款已超时" },
      { "r", CH.SHOP, 1, { request_id = rid_b, product = UP.SNAKE_BODY, ok = false, reason = RS.PURCHASE_TIMEOUT } },
      { "br", MD.KEEP_REVIVE, rid_k }, { "v", MD.KEEP_REVIVE, 4, rid_k }, { "c", 2 },
      { "bt", kb, false }, { "rg", 2, MD.KEEP_REVIVE }, { "p", UP.SNAKE_BODY, 2 },
      { "c", 2, 2, { SNAKE_BODY = 1 }, { rid_b } },
      { "r", CH.SHOP, 2, { request_id = rid_b, ok = true } },
      { "fb", "购买成功" }, { "a", 15.05 }, { "w" }, { "bt", kb, true }, { "fb", "复活失败: 付款已超时" },
      { "r", CH.REVIVE, 1, { request_id = rid_k, mode = MD.KEEP_REVIVE, ok = false, reason = RS.PURCHASE_TIMEOUT } },
      { "br", MD.PARADISE_COIN, "coin-after-timeout" }, { "v", MD.PARADISE_COIN, 5, "coin-after-timeout" },
      { "p", MD.PARADISE_COIN }, { "c", 3 }, { "rg", 3, MD.PARADISE_COIN },
      { "r", CH.REVIVE, 2, { request_id = "coin-after-timeout", ok = true } },
    }, panel, nodes)
    same({ 2, 1, 2, false }, { #sr, panel:view().shop_by_id[UP.SNAKE_BODY].level, #rr, panel:view().visible })

    reset()
    local _, p3 = HH.spawn_waiting_player(fake, 0, 0)
    local pn3, nd3, rc3 = track_panel(p3, CH.SHOP)
    local rid_t = "timeout-send-fault"
    run(p3, { { "bp", UP.SIZE, rid_t }, { "b", 3, rid_t, UP.SIZE }, { "rg", 1, UP.SIZE } }, pn3, nd3)
    fail_send(CH.SHOP, "timeout send fault", true)
    run(p3, { { "a", 15.05 }, { "bt", "revive_shop_SIZE_button", false } }, pn3, nd3)

    local errs = Host.get_account_errors().purchase
    same({ 0, 1 }, { #rc3, #errs })
    fields(errs[1], { stage = SR, request_id = rid_t })
    assert.matches("timeout send fault", errs[1].error, 1, true)
    run(p3, {
      { "a", 0.5 }, { "c", 1, 0 }, { "a", 1 }, { "c", 1, 1 }, { "bt", "revive_shop_SIZE_button", true },
      { "r", CH.SHOP, 1, { request_id = rid_t, product = UP.SIZE, reason = RS.PURCHASE_TIMEOUT, ok = false } },
      { "a", 5 }, { "c", 1, 1 }, { "p", UP.SIZE, 2 }, { "c", 1, 2, { SIZE = 1 } },
      { "r", CH.SHOP, 2, { request_id = rid_t, ok = true } },
    }, pn3, nd3)
    same({ true, 1 }, { pn3:view().shop_by_id[UP.SIZE].enabled, pn3:view().shop_by_id[UP.SIZE].level })

    reset()
    local _, p4 = HH.spawn_waiting_player(fake, 0, 0)
    local pn4, nd4, rc4 = track_panel(p4, CH.REVIVE)
    local remote, rid, attempts = fake:remote(CH.REVIVE), "single-review-notification", 0
    local fire = remote.FireClient
    run(p4, {
      { "br", MD.KEEP_REVIVE, rid }, { "v", MD.KEEP_REVIVE, 3, rid }, { "sa", MD.KEEP_REVIVE, false }, { "c", 1 },
    }, pn4, nd4)
    remote.FireClient = function()
      attempts = attempts + 1
      error("manual review send fault")
    end
    run(p4, {
      { "p", MD.KEEP_REVIVE }, { "pe", PCI, rid }, { "pe", SR, rid },
      { "bt", "revive_mode_keep_revive_button", false },
    }, pn4, nd4)

    local errs4 = Host.get_account_errors().purchase
    same({ 1, 0, true }, { attempts, #rc4, pn4:view().modes_by_id[MD.KEEP_REVIVE].pending })
    run(p4, { { "a", 1.1 }, { "a", 1 } })
    eq(2, attempts)
    run(p4, { { "a", 1.1 } })
    same({ 3, errs4 }, { attempts, Host.get_account_errors().purchase })
    remote.FireClient = fire
    for _ = 1, 5 do
      if #rc4 > 0 then break end
      fake:advance_time(1)
      pn4:Update(HH.latest_snapshot_any(fake, p4))
    end
    same({ 1, false, 2 }, {
      #rc4, pn4:view().modes_by_id[MD.KEEP_REVIVE].pending, store.data["acc-1"].lifetime_revive_count,
    })
    run(p4, {
      { "bt", "revive_mode_keep_revive_button", true }, { "bt", "revive_mode_paradise_coin_button", true },
      { "r", CH.REVIVE, 1, { request_id = rid, reason = RS.NOT_FOR_SALE, ok = false } }, { "p", MD.KEEP_REVIVE },
    }, pn4, nd4)
    eq(1, #rc4)
  end)

  it("离场发件箱清理、同商品待发去重、重入交错、零余额重进与迟到完成幂等", function()
    local _, p = HH.spawn_waiting_player(fake, 0, 0)
    local restore = fail_send(CH.SHOP, "offline outbox fault")
    run(p, {
      { "t", 3, "offline-timeout", UP.SIZE }, { "b", 4, "offline-terminal", UP.SPEED }, { "p", UP.SPEED },
      { "c", 2, 0, { SPEED = 1 } }, { "pe", SR, "offline-timeout" }, { "pe", SR, "offline-terminal" },
    })

    local errs = Host.get_account_errors().purchase
    fake:remove_player(p)
    restore()
    for i = 1, 2 do
      local re = fake:add_player(fake:make_player("acc-1"))
      fake:advance_time(10)
      same({ errs, 0 }, { Host.get_account_errors().purchase, #fake:outbound(CH.SHOP) })
      if i == 1 then
        fake:remove_player(re)
        fake:advance_time(10)
      end
    end
    run(p, { { "p", UP.SIZE, 2 }, { "c", 2, 1, { SIZE = 1 }, { "offline-terminal", "offline-timeout" } } })

    reset()
    local _, p2 = HH.spawn_waiting_player(fake, 0, 0)
    local restore2 = fail_send(CH.SHOP, "outbox unavailable")
    run(p2, {
      { "t", 3, "old-size", UP.SIZE }, { "t", 4, "new-size", UP.SIZE }, { "b", 5, "old-body", UP.SNAKE_BODY },
      { "a", 15.05 }, { "p", UP.SNAKE_BODY }, { "w" }, { "b", 6, "new-body", UP.SNAKE_BODY },
      { "p", UP.SNAKE_BODY }, { "c", 4, 0 },
    })
    restore2()
    run(p2, { { "a", 5.1 }, { "a", 5.1 }, { "c", 4, 3, nil, { "old-body", "new-body" } } })

    local by_id = {}
    for _, r in ipairs(HH.collect_channel(fake, CH.SHOP)) do
      assert.is_nil(by_id[r.request_id])
      by_id[r.request_id] = r
    end
    fields(by_id["new-size"], { ok = false, reason = RS.PURCHASE_TIMEOUT })
    fields(by_id["old-body"], { ok = true, level = 1 })
    fields(by_id["new-body"], { ok = true, level = 2 })
    run(p2, { { "p", UP.SNAKE_BODY }, { "c", 4, 3 } })

    reset()
    local _, p3 = HH.spawn_waiting_player(fake, 0, 0)
    run(p3, {
      { "t", 3, "expired-body", UP.SNAKE_BODY }, { "t", 4, "new-body", UP.SNAKE_BODY },
      { "b", 5, "new-speed", UP.SPEED },
    })
    local upd = store.UpdateAsync
    store.UpdateAsync = function(s, k, tf)
      store.UpdateAsync = upd
      run(p3, { { "p", UP.SPEED }, { "p", UP.SNAKE_BODY } })
      return upd(s, k, tf)
    end
    run(p3, {
      { "p", UP.SNAKE_BODY }, { "c", 3, nil, { SNAKE_BODY = 1, SPEED = 1 }, { "new-body", "new-speed" } },
      { "pe", "superseded_purchase", "expired-body" }, { "w" },
      { "b", 6, "current-body", UP.SNAKE_BODY }, { "p", UP.SNAKE_BODY }, { "c", 4, nil, { SNAKE_BODY = 2 } },
    })
    ok_t(store.data["acc-1"].processed_requests["current-body"].ok)

    reset()
    local _, p4 = HH.spawn_waiting_player(fake, 0, 0)
    run(p4, {
      { "b", 3, "platform-upgrade", UP.SNAKE_BODY }, { "c", 1, 0, { SNAKE_BODY = 0 } }, { "rg", 1, UP.SNAKE_BODY },
    })
    eq(5, com:GetGoodsInfo(com.prompt_calls[1].raw_goods_id).Price[fake.enums.CurrencyType.GOLD])
    local upd4, u_calls = store.UpdateAsync, 0
    store.UpdateAsync = function(s, k, tf)
      u_calls = u_calls + 1
      if u_calls == 1 then com:complete_purchase(raw_id(UP.SNAKE_BODY), 1, p4) end
      return upd4(s, k, tf)
    end
    run(p4, { { "p", UP.SNAKE_BODY, 2 }, { "c", 1, nil, { SNAKE_BODY = 1 } } })
    same({ 1, 0 }, { u_calls, store.data["acc-1"].gold_beans })
    fake:remove_player(p4)
    local re = fake:add_player(fake:make_player("acc-1"))
    HH.enter_and_select(fake, re, 1, 3)
    HH.advance_snapshots(fake, 1)
    eq(1, lp(re).upgrades.SNAKE_BODY)

    reset()
    local _, p5 = HH.spawn_waiting_player(fake, 0, 0)
    run(p5, { { "b", 3, "late-duplicate", UP.SNAKE_BODY } })
    run(p5, {
      { "a", com.prompt_calls[1].show_time + 6 }, { "p", UP.SNAKE_BODY }, { "c", 1, 2 },
      { "r", CH.SHOP, 2, { request_id = "late-duplicate", ok = true } },
    })

    local writes = HH.count_store_calls(store, "UpdateAsync", "acc-1")
    ok_t(writes > 0)
    run(p5, { { "p", UP.SNAKE_BODY }, { "c", 1, 2, { SNAKE_BODY = 1 }, { "late-duplicate" } } })
    eq(writes, HH.count_store_calls(store, "UpdateAsync", "acc-1"))
  end)
end)
