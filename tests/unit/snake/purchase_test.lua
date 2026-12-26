local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Host = require("server.gate.api").Host
local H = require("tests.support.arena_test_helpers")
local FakeHost = require("tests.support.fake_host")
local HH = require("tests.support.host_test_helpers")
local GoodsCatalog = require("tests.support.server_gate_harness").GoodsCatalog

local Config, CH, MT = Kernel.Config, Protocol.CHANNELS, Protocol.MESSAGE_TYPES
local UP, MD, RS = Protocol.UPGRADES, Protocol.REVIVE_MODES, Protocol.REJECTION_REASONS
local STEP_S, BODY_P = 1 / Config.TICK_RATE, Config.PERMANENT_UPGRADES.SNAKE_BODY.PRICE_GOLD_BEANS
local ACC, raw_id = "purchase-unit", GoodsCatalog.get_raw_id
local eq, same, fields, ok_t = assert.are.equal, assert.are.same, H.assert_fields, assert.is_true

describe("ReviveShop 购买编排公开门面契约", function()
  local fake, store, com, seq

  local function cleanup()
    if fake == nil then return end
    Host.dispose()
    fake:uninstall()
    fake = nil
  end

  local function reset()
    cleanup()
    fake = FakeHost.new()
    fake:install()
    store, com, seq = fake:account_store(), fake.commodity_service, 0
    HH.mount_with_gm()
  end

  before_each(reset)

  after_each(cleanup)

  local function join(balance, alive)
    store.data[ACC] = HH.make_account_record(balance or 0, 0)
    local p = fake:make_player(ACC)
    HH.spawn_board_player(fake, p)
    eq("loaded", Host.get_account_status(ACC))
    if alive then HH.advance_snapshots(fake, 1) end
    if not alive then HH.wait_until_revive_waiting(fake, p) end
    return p
  end

  local function run(p, steps)
    for _, s in ipairs(steps) do
      local op = s[1]
      if op == "b" then
        seq = seq + 1
        local m = assert(Protocol.new_message(MT.PURCHASE_REQUEST, seq, { request_id = s[2], product = s[3] }))
        HH.send_command_as(fake, s[4] or p, m)
      elseif op == "p" then
        com:complete_purchase(raw_id(s[2]), s[3] or 1, s[4] or p)
      elseif op == "c" then
        local r, list = store.data[ACC], HH.collect_channel(fake, CH.SHOP)
        same({ s[2], s[3] }, { #com.prompt_calls, #list })
        if s[4] ~= nil then fields(r.permanent_levels, s[4]) end
        if s[5] ~= nil then eq(s[5], r.gold_beans) end
      elseif op == "r" then
        fields(assert(HH.collect_channel(fake, CH.SHOP)[s[2]]), s[3])
      elseif op == "rt" then
        local ok, st = Host.retry_pending_purchase(ACC)
        same({ s[2], s[3] }, { ok, st })
      end
    end
  end

  it("严格按 校验→扣费→持久化→应用核心与同步→回执 顺序执行且幂等", function()
    local p, trace, shop, raw_b = join(BODY_P * 2), {}, fake:remote(CH.SHOP), raw_id(UP.SNAKE_BODY)
    local hooks = {
      { com, "GetGoodsInfo", "get_goods_info", 1, raw_b },
      { com, "ShowGoodsPurchasePanel", "charge", 2, raw_b },
      { store, "UpdateAsync", "persist", 1, ACC },
    }
    for _, sp in ipairs(hooks) do
      sp[6] = sp[1][sp[2]]
      sp[1][sp[2]] = function(self, ...)
        if select(sp[4], ...) == sp[5] and trace[#trace] ~= sp[3] then trace[#trace + 1] = sp[3] end
        return sp[6](self, ...)
      end
    end
    local orig_fire = shop.FireClient
    shop.FireClient = function(self, t, payload)
      local r = assert(Protocol.decode_payload(payload))
      if r.product == UP.SNAKE_BODY and r.ok then
        eq(1, store.data[ACC].permanent_levels.SNAKE_BODY, "回执发送前必须已落盘")
        if trace[#trace] ~= "receipt" then trace[#trace + 1] = "receipt" end
      end
      return orig_fire(self, t, payload)
    end
    run(p, { { "b", "req-order-1", UP.SNAKE_BODY }, { "c", 1, 0, { SNAKE_BODY = 0 } } })
    same({ "get_goods_info", "charge" }, trace)
    run(p, { { "p", UP.SNAKE_BODY } })
    for _, sp in ipairs(hooks) do sp[1][sp[2]] = sp[6] end
    shop.FireClient = orig_fire
    same({ "get_goods_info", "charge", "get_goods_info", "persist", "receipt" }, trace)
    HH.advance_snapshots(fake, 1)
    run(p, {
      { "c", 1, 1, { SNAKE_BODY = 1 }, BODY_P * 2 },
      { "r", 1, { ok = true, request_id = "req-order-1", level = 1, balance = 0, cost = BODY_P } },
      { "p", UP.SNAKE_BODY }, { "b", "req-order-1", UP.SNAKE_BODY }, { "c", 1, 1 },
      { "rt", false, "no_pending_purchase" },
    })
    eq(1, HH.latest_snapshot_any(fake, p).local_player.upgrades.SNAKE_BODY)
  end)

  it("校验失败、面板异常与非法数量完成均不发货不落盘并保持槽位可用", function()
    local p = join(BODY_P * 2, true)
    run(p, {
      { "b", "alive-buy", UP.SNAKE_BODY }, { "c", 0, 1, { SNAKE_BODY = 0 } },
      { "r", 1, { ok = false, reason = RS.INVALID_STATE } },
    })
    HH.wait_until_revive_waiting(fake, p)
    com.goods[raw_id(UP.SPEED)].IsForSale = false
    run(p, { { "b", "not-for-sale", UP.SPEED } })
    com.goods[raw_id(UP.SPEED)].IsForSale = true
    com.goods[raw_id(UP.SNAKE_BODY)].Price = { [fake.enums.CurrencyType.GOLD] = BODY_P + 99 }
    run(p, { { "b", "price-mismatch", UP.SNAKE_BODY } })
    com.goods[raw_id(UP.SNAKE_BODY)].Price = { [fake.enums.CurrencyType.GOLD] = BODY_P }
    run(p, {
      { "c", 0, 3, { SPEED = 0, SNAKE_BODY = 0 } }, { "r", 2, { reason = RS.NOT_FOR_SALE } },
      { "r", 3, { reason = RS.CONFLICT } }, { "b", "after-validation-fail", UP.SNAKE_BODY }, { "c", 1, 3 },
    })

    reset()
    local p2 = join(BODY_P * 2)
    com.prompt_error = "panel_unavailable"
    run(p2, {
      { "b", "charge-fail", UP.SNAKE_BODY }, { "c", 1, 1, { SNAKE_BODY = 0 }, BODY_P * 2 },
      { "r", 1, { ok = false, reason = RS.INVALID_STATE } },
    })
    ok_t(HH.has_purchase_error("prompt_purchase", "charge-fail"))
    com.prompt_error = nil
    run(p2, { { "b", "after-charge-fail", UP.SNAKE_BODY }, { "c", 2, 1 } })

    reset()
    local p3 = join(BODY_P)
    run(p3, {
      { "b", "goods-num", UP.SNAKE_BODY }, { "p", UP.SNAKE_BODY, 0 },
      { "p", UP.SNAKE_BODY, 2 }, { "p", UP.SNAKE_BODY, 1.5 }, { "c", 1, 0, { SNAKE_BODY = 0 } },
    })
    assert.is_nil(store.data[ACC].processed_requests)
    run(p3, { { "p", UP.SNAKE_BODY, 1 }, { "c", 1, 1, { SNAKE_BODY = 1 } }, { "r", 1, { ok = true } } })
  end)

  it("零余额购买、已复活付后复核、持久化异常重试与离场重进补入账", function()
    for _, c in ipairs({ { id = "body-after-revive", free = true }, { id = "zero-balance", free = false } }) do
      reset()
      local p = join(0)
      run(p, { { "b", c.id, UP.SNAKE_BODY } })
      if c.free then
        fake:advance_time(HH.latest_snapshot_any(fake, p).local_player.revive.remaining_ticks * STEP_S)
        seq = seq + 1
        HH.choose_revive(fake, p, MD.FREE, seq, "free-before-pay")
        HH.advance_snapshots(fake, 1)
        assert.is_nil(HH.latest_snapshot_any(fake, p).local_player.revive)
      end
      run(p, {
        { "p", UP.SNAKE_BODY }, { "c", 1, 1, { SNAKE_BODY = 1 }, 0 },
        { "r", 1, { ok = true, level = 1, balance = 0, cost = BODY_P } },
        { "rt", false, "no_pending_purchase" },
      })
      HH.advance_snapshots(fake, 1)
      local lp = HH.latest_snapshot_any(fake, p).local_player
      same({ 0, 1 }, { lp.gold_beans, lp.upgrades.SNAKE_BODY })
    end

    reset()
    local p2 = join(BODY_P * 2)
    run(p2, { { "b", "persist-retry", UP.SNAKE_BODY } })
    store.update_failures = 20
    run(p2, { { "p", UP.SNAKE_BODY }, { "c", 1, 0, { SNAKE_BODY = 0 } } })
    ok_t(HH.has_purchase_error("persist", "persist-retry"))
    store.update_failures = 0
    run(p2, {
      { "rt", true, "completed" }, { "c", 1, 1, { SNAKE_BODY = 1 } },
      { "r", 1, { ok = true, request_id = "persist-retry" } },
      { "b", "persist-retry", UP.SNAKE_BODY }, { "c", 1, 1 }, { "rt", false, "no_pending_purchase" },
    })
    same({ "persist-retry" }, store.data[ACC].processed_request_order)

    reset()
    local old = join(0)
    run(old, { { "b", "before-leave", UP.SNAKE_BODY }, { "c", 1, 0 } })
    fake:remove_player(old)
    local cur = fake:add_player(fake:make_player(ACC))
    ok_t(Host.load_account(cur))
    HH.enter_and_select(fake, cur, 10, 3)
    HH.wait_until_revive_waiting(fake, cur)
    run(cur, {
      { "b", "after-rejoin", UP.SPEED }, { "c", 2, 0 }, { "p", UP.SNAKE_BODY, 1, old }, { "p", UP.SPEED },
      { "c", 2, 2, { SNAKE_BODY = 1, SPEED = 1 } }, { "r", 1, { ok = true } }, { "r", 2, { ok = true } },
    })
    same({ "before-leave", "after-rejoin" }, store.data[ACC].processed_request_order)
  end)
end)
