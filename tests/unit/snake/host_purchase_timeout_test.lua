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
local raw_id = GoodsCatalog.get_raw_id
local BODY_P = Config.PERMANENT_UPGRADES.SNAKE_BODY.PRICE_GOLD_BEANS
local CARD_P = Config.PERMANENT_UPGRADES.REVIVE_TIME_CARD.PRICE_GOLD_BEANS
local COIN_P, KEEP_P = Config.REVIVE.PARADISE_COIN_REVIVE_PRICE, Config.REVIVE.KEEP_REVIVE_PRICE_GOLD_BEANS
local eq, same, fields, ok_t = assert.are.equal, assert.are.same, H.assert_fields, assert.is_true
local has_err, adv_s, wait_w = HH.has_purchase_error, HH.advance_snapshots, HH.wait_until_revive_waiting

local PAID_CASES = {
  { mode = MD.PARADISE_COIN, field = "paradise_coins", beans = 0, coins = COIN_P, bal = COIN_P, tag = "p1-coin" },
  { mode = MD.KEEP_REVIVE, field = "gold_beans", beans = KEEP_P, coins = 0, bal = KEEP_P, tag = "p1-keep" },
}

describe("server.gate Host 购买超时补发与持久化异常恢复", function()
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

  local function buy(p, seq, id, prod, via_local)
    local msg = Protocol.new_message(MT.PURCHASE_REQUEST, seq, { request_id = id, product = prod })
    if via_local then
      HH.send_command(fake, msg)
    else
      HH.send_command_as(fake, p, msg)
    end
  end

  local function pay(p, prod, n)
    for _ = 1, n or 1 do com:complete_purchase(raw_id(prod), 1, p) end
  end

  local function lp(p)
    return assert(HH.latest_snapshot_any(fake, p)).local_player
  end

  local function p_evs()
    local out = {}
    for _, m in ipairs(HH.collect_channel(fake, CH.EVENT)) do
      for _, ev in ipairs(m.events or {}) do
        if ev.event_type == Protocol.EVENT_TYPES.PURCHASE_RESULT then out[#out + 1] = ev end
      end
    end
    return out
  end

  local function stage_timeout(prod, gold, rid, opts)
    local coins = 0
    if opts ~= nil and opts.coins ~= nil then coins = opts.coins end
    local p = HH.mount_and_spawn(fake, {
      { account_id = "acc-1", gold_beans = gold, paradise_coins = coins, color_index = 2 },
    }, { gm = true })[1]
    eq("loaded", Host.get_account_status("acc-1"))
    wait_w(fake, p)
    buy(p, 3, rid, prod)
    same({ 1, 0 }, { #com.prompt_calls, #HH.collect_channel(fake, CH.SHOP) })
    store.update_failures, store.update_failures_after_write = 3, 1
    pay(p, prod)
    local r = store.data["acc-1"]
    same({ 0, gold, 1 }, { #HH.collect_channel(fake, CH.SHOP), r.gold_beans, r.permanent_levels[prod] })
    assert.is_not_nil(r.processed_requests[rid])
    if opts ~= nil and opts.reload then
      ok_t(Host.load_account(p))
      adv_s(fake, opts.adv or 1)
    end
    return p
  end

  it("加载失败阻止写回并保留重试，持久化无结果与回执抛错均记账本并幂等补发", function()
    store.data["acc-1"], store.get_failures = HH.make_account_record(BODY_P * 2, 100), 10
    HH.mount_with_gm()
    local p = { UserId = "acc-1" }
    fake:set_player(p)
    assert.is_false(Host.load_account(p))
    same({ "load_failed", true }, { Host.get_account_status("acc-1"), #Host.get_account_errors().persistence >= 1 })
    store.get_failures = 0
    ok_t(Host.load_account(p))
    eq("loaded", Host.get_account_status("acc-1"))
    HH.send_command(fake, H.enter_message(1, "retry-enter-1"))
    HH.send_command(fake, H.select_color_message(2, "retry-color-1", 3))
    wait_w(fake, p)
    buy(p, 3, "retry-buy-1", UP.SNAKE_BODY, true)
    store.update_failures = 10
    pay(p, UP.SNAKE_BODY)
    same({ 0, 0, true, true }, {
      #HH.collect_channel(fake, CH.SHOP), store.data["acc-1"].permanent_levels.SNAKE_BODY,
      #Host.get_account_errors().purchase >= 1, has_err("persist", "retry-buy-1"),
    })
    buy(p, 4, "retry-buy-speed", UP.SPEED, true)
    same({ 2, 0 }, { #com.prompt_calls, #HH.collect_channel(fake, CH.SHOP) })
    store.update_failures = 0
    ok_t(Host.retry_pending_purchase("acc-1"))
    local r1 = HH.collect_channel(fake, CH.SHOP)
    eq(1, #r1)
    fields(r1[1], { ok = true, request_id = "retry-buy-1" })
    pay(p, UP.SPEED)
    local r2 = HH.collect_channel(fake, CH.SHOP)
    same({ 2, true, BODY_P * 2 }, { #r2, r2[2].ok, store.data["acc-1"].gold_beans })
    fields(store.data["acc-1"].permanent_levels, { SPEED = 1, SNAKE_BODY = 1 })

    reset()
    local _, p2 = HH.spawn_waiting_player(fake, 0, 0)
    local shop = fake:remote(CH.SHOP)
    buy(p2, 3, "missing-persist-outcome", UP.SIZE)
    eq(raw_id(UP.SIZE), com.prompt_calls[1].raw_goods_id)
    local upd, fire = store.UpdateAsync, shop.FireClient
    store.UpdateAsync = function()
      return nil
    end

    shop.FireClient = function()
      shop.FireClient = fire
      error("review send fault")
    end
    pay(p2, UP.SIZE)
    store.UpdateAsync = upd

    local errs = Host.get_account_errors().purchase
    same({ 2, "send_receipt", 0 }, { #errs, errs[2].stage, #fake:outbound(CH.SHOP) })
    fields(errs[1], { stage = "persist", request_id = "missing-persist-outcome", error = "missing_persist_outcome" })
    assert.matches("review send fault", errs[2].error, 1, true)
    pay(p2, UP.SIZE, 2)
    local res, r = HH.collect_channel(fake, CH.SHOP), store.data["acc-1"]
    same({ 1, 0, 0 }, { #res, r.permanent_levels.SIZE, #(r.processed_request_order or {}) })
    fields(res[1], { request_id = "missing-persist-outcome", product = UP.SIZE, reason = RS.INVALID_STATE, ok = false })

    reset()
    local _, p3 = HH.spawn_waiting_player(fake, 0, 0)
    local shop3 = fake:remote(CH.SHOP)
    local fire3 = shop3.FireClient
    buy(p3, 3, "receipt-fault", UP.SNAKE_BODY)
    eq(1, #com.prompt_calls)
    shop3.FireClient = function()
      error("receipt send fault")
    end
    local ok, err = pcall(pay, p3, UP.SNAKE_BODY)
    shop3.FireClient = fire3
    ok_t(ok, tostring(err))

    local errs3 = Host.get_account_errors().purchase
    same({ 1, 0, 1 }, { store.data["acc-1"].permanent_levels.SNAKE_BODY, #fake:outbound(CH.SHOP), #errs3 })
    fields(errs3[1], {
      stage = "send_receipt", account_id = "acc-1", request_id = "receipt-fault", product = UP.SNAKE_BODY,
    })
    assert.matches("receipt send fault", errs3[1].error, 1, true)
    buy(p3, 4, "after-receipt-fault", UP.SPEED)
    same({ 2, raw_id(UP.SPEED) }, { #com.prompt_calls, com.prompt_calls[2].raw_goods_id })
    pay(p3, UP.SPEED)
    pay(p3, UP.SNAKE_BODY, 2)
    local r3, rc3 = store.data["acc-1"], HH.collect_channel(fake, CH.SHOP)
    fields(r3.permanent_levels, { SPEED = 1, SNAKE_BODY = 1 })
    same({ { "receipt-fault", "after-receipt-fault" }, 2 }, { r3.processed_request_order, #rc3 })
    for i, rid in ipairs({ "after-receipt-fault", "receipt-fault" }) do
      fields(rc3[i], { request_id = rid, ok = true })
    end
  end)

  it("101个账号超时首发全部失败后完整补发一次", function()
    HH.mount_with_gm()
    local ps, reqs = {}, {}
    for i = 1, 101 do
      local acc = ("timeout-%03d"):format(i)
      local p = fake:make_player(acc)
      ps[i], reqs[acc] = p, p
      store.data[acc] = HH.make_account_record(0, 0, { SPEED = Config.PERMANENT_UPGRADES.SPEED.MAX_LEVELS }, 2, 0)
      HH.spawn_board_player(fake, p)
    end
    wait_w(fake, ps)
    local shop, snap_r = fake:remote(CH.SHOP), fake:remote(CH.SNAPSHOT)
    local fire, snap_fire, attempts = shop.FireClient, snap_r.FireClient, {}
    shop.FireClient = function(_, p, payload)
      local r = assert(Protocol.decode_payload(payload))
      ok_t(reqs[r.account_id] == p and r.reason == RS.PURCHASE_TIMEOUT)
      attempts[r.account_id] = (attempts[r.account_id] or 0) + 1
      error("all timeout sends failed")
    end
    for i, p in ipairs(ps) do buy(p, 3, ("timeout-%03d"):format(i), UP.SIZE) end
    eq(101, #com.prompt_calls)
    snap_r.FireClient = function()
    end
    fake:advance_time(15.05)
    eq(0, #fake:outbound(CH.SHOP))
    for _, p in ipairs(ps) do eq(1, attempts[p.UserId]) end
    shop.FireClient, snap_r.FireClient = fire, snap_fire
    fake:advance_time(1.1)

    local results, got = fake:outbound(CH.SHOP), {}
    eq(101, #results)
    for _, out in ipairs(results) do
      local r = assert(Protocol.decode_payload(out.payload))
      ok_t(reqs[r.account_id] == out.player and got[r.account_id] == nil)
      fields(r, { request_id = r.account_id, reason = RS.PURCHASE_TIMEOUT, ok = false })
      got[r.account_id] = true
    end
    for _, p in ipairs(ps) do ok_t(got[p.UserId]) end
  end)

  it("R6持久化：乐园币与保级付费复活写前失败重载补写，及五类落盘超时 retry 幂等补完", function()
    for _, c in ipairs(PAID_CASES) do
      reset()
      local p = HH.mount_and_spawn(fake, {
        { account_id = "acc-1", gold_beans = c.beans, paradise_coins = c.coins, color_index = 1 },
      }, { gm = true })[1]
      local revives, exp_lp = fake:ordered_store("snake_revives"), { [c.field] = c.bal, lifetime_revive_count = 1 }
      wait_w(fake, p)
      store.update_failures = 4
      HH.complete_paid_revive(fake, p, c.mode, 3, c.tag .. "-revive-1")
      adv_s(fake, 1)
      local res = HH.collect_channel(fake, CH.REVIVE, function(m)
        return m.type == MT.REVIVE_RESULT
      end)
      same({ 1, true }, { #res, res[1].ok })
      fields(store.data["acc-1"], { gold_beans = c.beans, paradise_coins = c.coins })
      fields(lp(p), exp_lp)
      store.update_failures = 0
      ok_t(Host.load_account(p))
      adv_s(fake, 1)
      fields(lp(p), exp_lp)
      local rok, rerr = Host.retry_pending_leaderboards()
      ok_t(rok, tostring(rerr))
      adv_s(fake, 1)
      fields(store.data["acc-1"], exp_lp)
      fields(lp(p), exp_lp)
      eq(1, revives.data["acc-1"])
      wait_w(fake, p)
      eq(3, #lp(p).revive.available_modes)
      HH.choose_revive(fake, p, c.mode, 4, c.tag .. "-revive-2")
      adv_s(fake, 1)
      fields(store.data["acc-1"], exp_lp)
      eq(1, revives.data["acc-1"])
    end

    for _, c in ipairs({
      {
        prod = UP.SNAKE_BODY, gold = BODY_P * 2, rid = "host-timeout-positive-1",
        opts = { coins = COIN_P }, pre = 0, evs = 1, r2 = true,
      },
      { prod = UP.SNAKE_BODY, gold = BODY_P, rid = "p2-load-retry-exact", opts = { reload = true }, pre = 1, evs = 0 },
      {
        prod = UP.SNAKE_BODY, gold = BODY_P * 2, rid = "p2-load-retry-double",
        opts = { reload = true }, pre = 1, evs = 0,
      },
      { prod = UP.SNAKE_BODY, gold = BODY_P * 2, rid = "p2-timeout-purchase-event", pre = 0, evs = 1, chk_ev = true },
      {
        prod = UP.REVIVE_TIME_CARD, gold = CARD_P * 2, rid = "p2-time-card-load-retry",
        opts = { reload = true, adv = 3 }, pre = 1, evs = 0, card = true,
      },
    }) do
      reset()
      local p = stage_timeout(c.prod, c.gold, c.rid, c.opts)
      if c.pre == 0 then adv_s(fake, 1) end
      assert.is_not_nil(lp(p).revive)
      same({ c.gold, c.pre, 0, 0 }, {
        lp(p).gold_beans, lp(p).upgrades[c.prod], #HH.collect_channel(fake, CH.SHOP), #p_evs(),
      })
      if c.card then
        eq(Formulas.reviveWaitTicks(0, 1), lp(p).revive.total_ticks)
        ok_t(lp(p).revive.remaining_ticks > 0)
      end
      local ok, status = Host.retry_pending_purchase("acc-1")
      local receipts, r = HH.collect_channel(fake, CH.SHOP), store.data["acc-1"]
      same({ true, "completed", 1, 1, c.gold, 1 }, {
        ok, status, #receipts, #com.prompt_calls, r.gold_beans, r.permanent_levels[c.prod],
      })
      assert.is_not_nil(r.processed_requests[c.rid])
      local exp_r = { ok = true, request_id = c.rid, level = 1, product = c.prod, balance = 0 }
      if c.card then
        exp_r.revive_remaining_ticks = lp(p).revive.remaining_ticks
      else
        exp_r.cost = BODY_P
      end
      fields(receipts[1], exp_r)
      adv_s(fake, 1)
      local evs = p_evs()
      same({ c.gold, 1, c.evs, false, false }, {
        lp(p).gold_beans, lp(p).upgrades[c.prod], #evs, has_err("apply_core", c.rid), has_err("apply_rollback", c.rid),
      })
      if c.chk_ev then
        fields(evs[1], { request_id = c.rid, ok = true, level = 1, product = UP.SNAKE_BODY })
        adv_s(fake, 1)
        eq(1, #p_evs(), "后续帧不得重发同一 request_id 的 PURCHASE_RESULT")
      end
      if c.r2 then
        local ok2, err2 = Host.retry_pending_purchase("acc-1")
        local n = 0
        for _, id in ipairs(r.processed_request_order) do
          if id == c.rid then n = n + 1 end
        end
        same({ false, "no_pending_purchase", 1, 1, 1, c.gold }, {
          ok2, err2, #HH.collect_channel(fake, CH.SHOP), n, r.permanent_levels.SNAKE_BODY, r.gold_beans,
        })
      end
    end
  end)
end)
