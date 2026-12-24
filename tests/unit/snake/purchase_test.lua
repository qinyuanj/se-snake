local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Host = require("server.gate.api").Host
local FakeHost = require("tests.support.fake_host")
local Helpers = require("tests.support.host_test_helpers")
local GoodsCatalog = require("tests.support.server_gate_harness").GoodsCatalog

local Config = Kernel.Config
local Channel, Message = Protocol.CHANNELS, Protocol.MESSAGE_TYPES
local Upgrade, Mode, Reason = Protocol.UPGRADES, Protocol.REVIVE_MODES, Protocol.REJECTION_REASONS
local FIXED_STEP_S = 1 / Config.TICK_RATE
local SNAPSHOT_STEP_S = FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS
local ACCOUNT = "purchase-unit"
local RAW_BODY = GoodsCatalog.get_raw_id(Upgrade.SNAKE_BODY)
local RAW_SPEED = GoodsCatalog.get_raw_id(Upgrade.SPEED)

local function collapse_trace(trace)
  local ordered = {}
  for _, event in ipairs(trace) do
    if ordered[#ordered] ~= event then
      ordered[#ordered + 1] = event
    end
  end
  return ordered
end

describe("ReviveShop 购买编排公开门面契约", function()
  local fake, store, commodity, seq

  before_each(function()
    math.randomseed(67, 88)
    fake = FakeHost.new()
    fake:install()
    store, commodity, seq = fake:account_store(), fake.commodity_service, 0
    assert.is_true(Host.mount())
  end)

  after_each(function()
    Host.dispose()
    fake:uninstall()
  end)

  local function send(player, kind, id, fields)
    seq = seq + 1
    fields.request_id = id
    Helpers.send_command_as(fake, player, assert(Protocol.new_message(kind, seq, fields)))
  end

  local function snapshot(player)
    return Helpers.latest_snapshot_for(fake, player, { include_broadcast = true })
  end

  local function waiting(player)
    for _ = 1, 500 do
      fake:advance_time(SNAPSHOT_STEP_S)
      local snap = snapshot(player)
      if snap and snap.local_player and snap.local_player.revive then
        return snap
      end
    end
    error("未等到复活等待快照")
  end

  local function join(balance, account_id)
    local account = account_id or ACCOUNT
    store.data[account] = Helpers.make_account_record(balance or 0, 0, nil, 0, 0)
    local player = fake:make_player(account)
    fake:add_player(player)
    assert.are.equal("loaded", Host.get_account_status(account))
    send(player, Message.ENTER_ROOM, account .. "-enter", {})
    send(player, Message.SELECT_COLOR, account .. "-color", { color_index = 1 })
    waiting(player)
    return player
  end

  local function buy(player, id, product)
    send(player, Message.PURCHASE_REQUEST, id, { product = product })
  end

  local function pay(player, raw_id, goods_num)
    commodity:complete_purchase(raw_id, goods_num or 1, player)
  end

  local function receipts(channel)
    local list = {}
    for _, outbound in ipairs(fake:outbound(channel or Channel.SHOP)) do
      list[#list + 1] = assert(Protocol.decode_payload(outbound.payload))
    end
    return list
  end

  local function has_error(stage, request_id)
    for _, entry in ipairs(Host.get_account_errors().purchase) do
      if entry.stage == stage and entry.request_id == request_id then
        return true
      end
    end
    return false
  end

  it("严格按 校验→扣费→持久化→应用核心与同步→回执 顺序执行且幂等", function()
    local body_price = Config.PERMANENT_UPGRADES.SNAKE_BODY.PRICE_GOLD_BEANS
    local player = join(body_price * 2)
    local trace = {}
    local commodity_get = commodity.GetGoodsInfo
    commodity.GetGoodsInfo = function(self, raw_id)
      if raw_id == RAW_BODY then trace[#trace + 1] = "get_goods_info" end
      return commodity_get(self, raw_id)
    end
    local show_panel = commodity.ShowGoodsPurchasePanel
    commodity.ShowGoodsPurchasePanel = function(self, target, raw_id, show_time)
      if raw_id == RAW_BODY then trace[#trace + 1] = "charge" end
      return show_panel(self, target, raw_id, show_time)
    end
    local update_async = store.UpdateAsync
    store.UpdateAsync = function(self, key, transform)
      if key == ACCOUNT then trace[#trace + 1] = "persist" end
      return update_async(self, key, transform)
    end
    local shop = fake:remote(Channel.SHOP)
    local fire_client = shop.FireClient
    shop.FireClient = function(self, target, payload)
      local receipt = assert(Protocol.decode_payload(payload))
      if receipt.product == Upgrade.SNAKE_BODY and receipt.ok then
        trace[#trace + 1] = "receipt"
        assert.are.equal(1, store.data[ACCOUNT].permanent_levels.SNAKE_BODY, "回执发送前必须已落盘")
      end
      return fire_client(self, target, payload)
    end

    buy(player, "req-order-1", Upgrade.SNAKE_BODY)
    assert.are.equal(1, #commodity.prompt_calls)
    assert.are.same({ "get_goods_info", "charge" }, collapse_trace(trace))
    assert.are.equal(0, #receipts())
    assert.are.equal(0, store.data[ACCOUNT].permanent_levels.SNAKE_BODY)

    pay(player, RAW_BODY)
    commodity.GetGoodsInfo = commodity_get
    commodity.ShowGoodsPurchasePanel = show_panel
    store.UpdateAsync = update_async
    shop.FireClient = fire_client
    local list = receipts()
    assert.are.equal(1, #list)
    assert.is_true(list[1].ok)
    assert.are.equal("req-order-1", list[1].request_id)
    assert.are.equal(1, list[1].level)
    assert.are.equal(0, list[1].balance)
    assert.are.equal(body_price, list[1].cost)
    assert.are.same(
      { "get_goods_info", "charge", "get_goods_info", "persist", "receipt" },
      collapse_trace(trace)
    )
    fake:advance_time(SNAPSHOT_STEP_S)
    assert.are.equal(1, store.data[ACCOUNT].permanent_levels.SNAKE_BODY)
    assert.are.equal(body_price * 2, store.data[ACCOUNT].gold_beans)
    assert.are.equal(1, snapshot(player).local_player.upgrades.SNAKE_BODY)

    pay(player, RAW_BODY)
    buy(player, "req-order-1", Upgrade.SNAKE_BODY)
    assert.are.equal(1, #commodity.prompt_calls)
    assert.are.equal(1, #receipts())
    assert.are.same({ false, "no_pending_purchase" }, { Host.retry_pending_purchase(ACCOUNT) })
  end)

  it("校验失败不弹面板、不发货、不持久化并释放购买槽", function()
    local body_price = Config.PERMANENT_UPGRADES.SNAKE_BODY.PRICE_GOLD_BEANS
    store.data[ACCOUNT] = Helpers.make_account_record(body_price * 2, 0, nil, 0, 0)
    local player = fake:make_player(ACCOUNT)
    fake:add_player(player)
    send(player, Message.ENTER_ROOM, "alive-enter", {})
    send(player, Message.SELECT_COLOR, "alive-color", { color_index = 2 })
    fake:advance_time(SNAPSHOT_STEP_S)
    buy(player, "alive-buy", Upgrade.SNAKE_BODY)
    assert.are.equal(0, #commodity.prompt_calls)
    local list = receipts()
    assert.are.equal(1, #list)
    assert.is_false(list[1].ok)
    assert.are.equal(Reason.INVALID_STATE, list[1].reason)
    assert.are.equal(0, store.data[ACCOUNT].permanent_levels.SNAKE_BODY)

    waiting(player)
    commodity.goods[RAW_SPEED].IsForSale = false
    buy(player, "not-for-sale", Upgrade.SPEED)
    list = receipts()
    assert.are.equal(2, #list)
    assert.are.equal(Reason.NOT_FOR_SALE, list[2].reason)
    commodity.goods[RAW_SPEED].IsForSale = true
    commodity.goods[RAW_BODY].Price = { [fake.enums.CurrencyType.GOLD] = body_price + 99 }
    buy(player, "price-mismatch", Upgrade.SNAKE_BODY)
    list = receipts()
    assert.are.equal(3, #list)
    assert.are.equal(Reason.CONFLICT, list[3].reason)
    commodity.goods[RAW_BODY].Price = { [fake.enums.CurrencyType.GOLD] = body_price }
    assert.are.equal(0, #commodity.prompt_calls)
    assert.are.equal(0, store.data[ACCOUNT].permanent_levels.SPEED)
    assert.are.equal(0, store.data[ACCOUNT].permanent_levels.SNAKE_BODY)

    buy(player, "after-validation-fail", Upgrade.SNAKE_BODY)
    assert.are.equal(1, #commodity.prompt_calls)
  end)

  it("扣费面板异常不发货不持久化，发规范失败回执并清理待决槽", function()
    local body_price = Config.PERMANENT_UPGRADES.SNAKE_BODY.PRICE_GOLD_BEANS
    local player = join(body_price * 2)
    commodity.prompt_error = "panel_unavailable"
    buy(player, "charge-fail", Upgrade.SNAKE_BODY)
    assert.are.equal(1, #commodity.prompt_calls)
    local list = receipts()
    assert.are.equal(1, #list)
    assert.is_false(list[1].ok)
    assert.are.equal(Reason.INVALID_STATE, list[1].reason)
    assert.is_true(has_error("prompt_purchase", "charge-fail"))
    assert.are.equal(0, store.data[ACCOUNT].permanent_levels.SNAKE_BODY)
    assert.are.equal(body_price * 2, store.data[ACCOUNT].gold_beans)

    commodity.prompt_error = nil
    buy(player, "after-charge-fail", Upgrade.SNAKE_BODY)
    assert.are.equal(2, #commodity.prompt_calls)
    assert.are.equal(1, #receipts())
  end)

  it("异常商品数量完成通知不持久化不发货，合法数量仍可完成原购买", function()
    local body_price = Config.PERMANENT_UPGRADES.SNAKE_BODY.PRICE_GOLD_BEANS
    local player = join(body_price)
    buy(player, "goods-num", Upgrade.SNAKE_BODY)
    for _, num in ipairs({ 0, 2, 1.5 }) do
      pay(player, RAW_BODY, num)
    end
    assert.are.equal(0, #receipts())
    assert.are.equal(0, store.data[ACCOUNT].permanent_levels.SNAKE_BODY)
    assert.is_nil(store.data[ACCOUNT].processed_requests)

    pay(player, RAW_BODY, 1)
    local list = receipts()
    assert.are.equal(1, #list)
    assert.is_true(list[1].ok)
    assert.are.equal(1, store.data[ACCOUNT].permanent_levels.SNAKE_BODY)
  end)

  it("永久强化付后复核允许已复活账号同步等级", function()
    local player = join(0)
    buy(player, "body-after-revive", Upgrade.SNAKE_BODY)
    local snap = assert(snapshot(player))
    local remaining_s = snap.local_player.revive.remaining_ticks * FIXED_STEP_S
    fake:advance_time(remaining_s)
    send(player, Message.CHOOSE_REVIVE, "free-before-pay", { mode = Mode.FREE })
    fake:advance_time(SNAPSHOT_STEP_S)
    assert.is_nil(snapshot(player).local_player.revive)

    pay(player, RAW_BODY)
    local list = receipts()
    assert.are.equal(1, #list)
    assert.is_true(list[1].ok)
    assert.are.equal(1, store.data[ACCOUNT].permanent_levels.SNAKE_BODY)
    fake:advance_time(SNAPSHOT_STEP_S)
    assert.are.equal(1, snapshot(player).local_player.upgrades.SNAKE_BODY)
    assert.are.same({ false, "no_pending_purchase" }, { Host.retry_pending_purchase(ACCOUNT) })
  end)

  it("持久化写回异常被隔离并保留补写账本，运维 retry_pending_purchase 幂等补完", function()
    local body_price = Config.PERMANENT_UPGRADES.SNAKE_BODY.PRICE_GOLD_BEANS
    local player = join(body_price * 2)
    buy(player, "persist-retry", Upgrade.SNAKE_BODY)
    store.update_failures = 20
    pay(player, RAW_BODY)
    assert.are.equal(0, #receipts())
    assert.are.equal(0, store.data[ACCOUNT].permanent_levels.SNAKE_BODY)
    assert.is_true(has_error("persist", "persist-retry"))

    store.update_failures = 0
    local retry_ok, retry_status = Host.retry_pending_purchase(ACCOUNT)
    assert.is_true(retry_ok)
    assert.are.equal("completed", retry_status)
    local list = receipts()
    assert.are.equal(1, #list)
    assert.is_true(list[1].ok)
    assert.are.equal("persist-retry", list[1].request_id)
    assert.are.equal(1, store.data[ACCOUNT].permanent_levels.SNAKE_BODY)
    assert.are.same({ "persist-retry" }, store.data[ACCOUNT].processed_request_order)
    assert.are.same({ false, "no_pending_purchase" }, { Host.retry_pending_purchase(ACCOUNT) })

    buy(player, "persist-retry", Upgrade.SNAKE_BODY)
    assert.are.equal(1, #commodity.prompt_calls)
    assert.are.equal(1, #receipts())
  end)

  it("新账号历史余额为零时落盘后先应用战场再同步上下文仍成功发货", function()
    local body_price = Config.PERMANENT_UPGRADES.SNAKE_BODY.PRICE_GOLD_BEANS
    local player = join(0)
    buy(player, "zero-balance", Upgrade.SNAKE_BODY)
    pay(player, RAW_BODY)
    local list = receipts()
    assert.are.equal(1, #list)
    assert.is_true(list[1].ok)
    assert.are.equal(1, list[1].level)
    assert.are.equal(0, list[1].balance)
    assert.are.equal(body_price, list[1].cost)
    assert.are.equal(1, store.data[ACCOUNT].permanent_levels.SNAKE_BODY)
    assert.are.equal(0, store.data[ACCOUNT].gold_beans)
    fake:advance_time(SNAPSHOT_STEP_S)
    local after = assert(snapshot(player))
    assert.are.equal(0, after.local_player.gold_beans)
    assert.are.equal(1, after.local_player.upgrades.SNAKE_BODY)
  end)

  it("离场经玩家子 Epoch 解绑会话后重进不被旧槽阻塞且旧完成按商品幂等补入账", function()
    local old = join(0)
    buy(old, "before-leave", Upgrade.SNAKE_BODY)
    assert.are.equal(1, #commodity.prompt_calls)
    fake:remove_player(old)

    local current = fake:make_player(ACCOUNT)
    fake:add_player(current)
    assert.is_true(Host.load_account(current))
    send(current, Message.ENTER_ROOM, "rejoin-enter", {})
    send(current, Message.SELECT_COLOR, "rejoin-color", { color_index = 3 })
    waiting(current)
    buy(current, "after-rejoin", Upgrade.SPEED)
    assert.are.equal(2, #commodity.prompt_calls)

    pay(old, RAW_BODY)
    pay(current, RAW_SPEED)
    assert.are.equal(1, store.data[ACCOUNT].permanent_levels.SNAKE_BODY)
    assert.are.equal(1, store.data[ACCOUNT].permanent_levels.SPEED)
    assert.are.same({ "before-leave", "after-rejoin" }, store.data[ACCOUNT].processed_request_order)
    local list = receipts()
    assert.are.equal(2, #list)
    assert.is_true(list[1].ok and list[2].ok)
  end)
end)
