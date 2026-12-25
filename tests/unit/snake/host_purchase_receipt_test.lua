local FakeHost = require("tests.support.fake_host")
local HostTestHelpers = require("tests.support.host_test_helpers")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local ServerApp = require("server.gate.api")
local UiKit = require("client.arena_panels.api")
local FakeUiFactory = require("tests.support.fake_ui_factory")
local PersistenceHelpers = require("tests.support.persistence_helpers")
local GoodsCatalog = require("tests.support.server_gate_harness").GoodsCatalog

local Config = Kernel.Config
local goods_raw_id = GoodsCatalog.get_raw_id
local DevConfig = Kernel.DevConfig
local FIXED_STEP_S = 1 / Config.TICK_RATE
local SNAPSHOT_STEP_S = FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS
local make_account_record = HostTestHelpers.make_account_record
local send_command_as = HostTestHelpers.send_command_as
local count_store_calls = PersistenceHelpers.count_store_calls
local latest_snapshot_for = PersistenceHelpers.latest_snapshot_for
local has_purchase_error = PersistenceHelpers.has_purchase_error
local wait_until_revive_waiting = PersistenceHelpers.wait_until_revive_waiting
local mount_with_gm = PersistenceHelpers.mount_with_gm
local install_deferred_task_queue = PersistenceHelpers.install_deferred_task_queue

describe("server.gate Host 购买回执面板恢复与迟到入账幂等", function()
  local fake
  local original_gm_enabled

  before_each(function()
    original_gm_enabled = DevConfig.GM_ENABLED
    fake = FakeHost.new()
    fake:install()
  end)

  after_each(function()
    ServerApp.Host.dispose()
    DevConfig.GM_ENABLED = original_gm_enabled
    fake:uninstall()
  end)

  local function track_purchase_panel(player, channel)
    local factory = FakeUiFactory.new()
    local panel = UiKit.RevivePanel.new(factory)
    panel:Init()
    panel:Update(latest_snapshot_for(fake, player))
    local receipts = {}
    fake:remote(channel).OnClientEvent:Connect(function(payload)
      local receipt = assert(Protocol.decode_payload(payload))
      receipts[#receipts + 1] = receipt
      panel:apply_receipt(receipt)
    end)
    return panel, factory.nodes, receipts
  end

  it("经 Host 永久强化写入后超时重试，玩家已复活仍同步已提交等级", function()
    local body_price = Config.PERMANENT_UPGRADES.SNAKE_BODY.PRICE_GOLD_BEANS
    local initial_balance = body_price * 2
    local account_store = fake:account_store()
    account_store.data["acc-1"] = make_account_record(
      initial_balance,
      Config.REVIVE.PARADISE_COIN_REVIVE_PRICE,
      nil,
      0,
      0
    )

    local receipts = {}
    fake:remote(Protocol.CHANNELS.SHOP).OnClientEvent:Connect(function(wire)
      receipts[#receipts + 1] = assert(Protocol.decode(wire))
    end)

    mount_with_gm()
    local player = fake:make_player("acc-1")
    fake:set_player(player)
    fake:add_player(player)
    assert.are.equal("loaded", ServerApp.Host.get_account_status("acc-1"))

    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "host-to-enter-1",
    }))
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
      request_id = "host-to-color-1",
      color_index = 2,
    }))
    wait_until_revive_waiting(fake, player)

    local request_id = "host-timeout-apply-fail-1"
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 3, {
      request_id = request_id,
      product = Protocol.UPGRADES.SNAKE_BODY,
    }))
    assert.are.equal(1, #fake.commodity_service.prompt_calls)
    assert.are.equal(0, #receipts)

    -- Host 默认 max_retries = 3（共 4 次尝试），前 3 次前置失败，第 4 次落盘后超时进入 PERSIST_FAILED。
    account_store.update_failures = 3
    account_store.update_failures_after_write = 1
    fake.commodity_service:complete_purchase(goods_raw_id(Protocol.UPGRADES.SNAKE_BODY), 1, player)
    assert.are.equal(0, #receipts)
    assert.are.equal(initial_balance, account_store.data["acc-1"].gold_beans)
    assert.are.equal(1, account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    assert.is_not_nil(account_store.data["acc-1"].processed_requests[request_id])

    local waiting = latest_snapshot_for(fake, player).local_player.revive
    fake:advance_time(waiting.remaining_ticks * FIXED_STEP_S)
    fake:advance_time(SNAPSHOT_STEP_S)
    assert.are.equal(0, #latest_snapshot_for(fake, player).revive_waiting)
    assert.is_nil(latest_snapshot_for(fake, player).local_player.revive)

    local retry_ok, retry_reason = ServerApp.Host.retry_pending_purchase("acc-1")
    assert.is_true(retry_ok)
    assert.are.equal("completed", retry_reason)
    assert.are.equal(1, #fake.commodity_service.prompt_calls)
    assert.are.equal(1, #receipts)
    assert.is_true(receipts[1].ok)
    assert.are.equal(request_id, receipts[1].request_id)
    assert.are.equal(body_price, receipts[1].cost)
    assert.are.equal(0, receipts[1].balance)
    assert.are.equal(1, receipts[1].level)
    assert.are.equal(initial_balance, account_store.data["acc-1"].gold_beans)
    assert.are.equal(1, account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    assert.is_true(account_store.data["acc-1"].processed_requests[request_id].ok)
    assert.are.same({ request_id }, account_store.data["acc-1"].processed_request_order)

    fake:advance_time(SNAPSHOT_STEP_S)
    local synced_player = latest_snapshot_for(fake, player).local_player
    assert.are.equal(initial_balance, synced_player.gold_beans)
    assert.are.equal(1, synced_player.upgrades.SNAKE_BODY)
    assert.is_true(has_purchase_error("persist", request_id))
    assert.is_false(has_purchase_error("apply_core", request_id))

    local second_retry_ok, second_retry_err = ServerApp.Host.retry_pending_purchase("acc-1")
    assert.is_false(second_retry_ok)
    assert.are.equal("no_pending_purchase", second_retry_err)

    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 5, {
      request_id = request_id,
      product = Protocol.UPGRADES.SNAKE_BODY,
    }))
    assert.are.equal(1, #fake.commodity_service.prompt_calls)
    assert.are.equal(1, #receipts)

    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 6, {
      request_id = "host-alive-purchase",
      product = Protocol.UPGRADES.SPEED,
    }))
    assert.are.equal(1, #fake.commodity_service.prompt_calls)
    assert.are.equal(2, #receipts)
    assert.is_false(receipts[2].ok)
    assert.are.equal(Protocol.REJECTION_REASONS.INVALID_STATE, receipts[2].reason)
  end)

  it("平台商品缺失停售错价拒绝且记录原因", function()
    local commodity = fake.commodity_service
    commodity.goods[goods_raw_id(Protocol.UPGRADES.SNAKE_BODY)] = nil
    commodity.goods[goods_raw_id(Protocol.REVIVE_MODES.KEEP_REVIVE)].IsForSale = false
    local account_store, player = PersistenceHelpers.spawn_waiting_player(fake, 0, 0)
    local snap = latest_snapshot_for(fake, player).local_player
    assert.is_true(snap.shop.SNAKE_BODY.unavailable)
    assert.are.same({ Protocol.REVIVE_MODES.FREE, Protocol.REVIVE_MODES.PARADISE_COIN }, snap.revive.available_modes)
    local receipts = {}
    for _, channel in ipairs({ Protocol.CHANNELS.SHOP, Protocol.CHANNELS.REVIVE }) do
      fake:remote(channel).OnClientEvent:Connect(function(envelope)
        receipts[#receipts + 1] = assert(Protocol.decode_payload(envelope))
      end)
    end
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 3, {
      request_id = "missing-goods", product = Protocol.UPGRADES.SNAKE_BODY,
    }))
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 4, {
      request_id = "off-sale", mode = Protocol.REVIVE_MODES.KEEP_REVIVE,
    }))
    commodity.goods[goods_raw_id(Protocol.REVIVE_MODES.PARADISE_COIN)].Price = { [fake.enums.CurrencyType.GOLD] = 100 }
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 5, {
      request_id = "wrong-currency", mode = Protocol.REVIVE_MODES.PARADISE_COIN,
    }))
    assert.are.equal(0, #commodity.prompt_calls)
    assert.are.equal(3, #receipts)
    assert.are.equal(Protocol.REJECTION_REASONS.NOT_FOUND, receipts[1].reason)
    assert.are.equal(Protocol.REJECTION_REASONS.NOT_FOR_SALE, receipts[2].reason)
    assert.are.equal(Protocol.REJECTION_REASONS.CONFLICT, receipts[3].reason)
    assert.is_false(receipts[1].ok)
    assert.is_false(receipts[2].ok)
    assert.is_false(receipts[3].ok)
    assert.are.equal(0, account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    assert.are.equal(2, account_store.data["acc-1"].lifetime_revive_count)
    local errors = ServerApp.Host.get_account_errors().purchase
    local missing = false
    for _, entry in ipairs(errors) do
      if entry.stage == "get_goods_info" and entry.error:find(goods_raw_id(Protocol.UPGRADES.SNAKE_BODY), 1, true) then
        missing = true
      end
    end
    assert.is_true(missing)
  end)

  it("平台付款后商品停售信息阻止永久强化发货", function()
    local account_store, player = PersistenceHelpers.spawn_waiting_player(fake, 0, 0)
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 3, {
      request_id = "platform-delisted", product = Protocol.UPGRADES.SNAKE_BODY,
    }))
    assert.are.equal(1, #fake.commodity_service.prompt_calls)
    fake.commodity_service.goods[goods_raw_id(Protocol.UPGRADES.SNAKE_BODY)].IsForSale = false
    fake.commodity_service:complete_purchase(goods_raw_id(Protocol.UPGRADES.SNAKE_BODY), 1, player)
    assert.are.equal(0, account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    assert.is_true(has_purchase_error("post_charge_invalid", "platform-delisted"))
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 4, {
      request_id = "after-review", product = Protocol.UPGRADES.SPEED,
    }))
    assert.are.equal(2, #fake.commodity_service.prompt_calls)
  end)

  it("预检异常释放购买槽并恢复商城按钮", function()
    local account_store, player = PersistenceHelpers.spawn_waiting_player(fake, 0, 0)
    local panel, nodes, receipts = track_purchase_panel(player, Protocol.CHANNELS.SHOP)
    local commodity = fake.commodity_service
    local get_goods_info = commodity.GetGoodsInfo
    commodity.GetGoodsInfo = function()
      return setmetatable({}, { __index = function() error("precheck goods fault") end })
    end
    local size = Protocol.UPGRADES.SIZE
    assert.is_true(panel:begin_purchase(size, "precheck-fault"))
    assert.is_false(nodes.revive_shop_SIZE_button.TouchEnabled)
    local ok, err = pcall(send_command_as, fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 3, {
      request_id = "precheck-fault", product = size,
    }))
    commodity.GetGoodsInfo = get_goods_info
    assert.is_true(ok, tostring(err))
    assert.are.equal(0, #commodity.prompt_calls)
    assert.are.equal(1, #receipts)
    assert.are.equal("precheck-fault", receipts[1].request_id)
    assert.are.equal(size, receipts[1].product)
    assert.is_false(receipts[1].ok)
    assert.is_true(nodes.revive_shop_SIZE_button.TouchEnabled)
    local errors = ServerApp.Host.get_account_errors().purchase
    assert.are.equal(1, #errors)
    assert.are.equal("precheck_purchase", errors[1].stage)
    assert.are.equal("acc-1", errors[1].account_id)
    assert.are.equal("precheck-fault", errors[1].request_id)
    assert.are.equal(size, errors[1].product)
    assert.matches("precheck goods fault", errors[1].error, 1, true)

    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 4, {
      request_id = "immediately-after-precheck", product = Protocol.UPGRADES.SPEED,
    }))
    assert.are.equal(1, #commodity.prompt_calls)
    assert.are.equal(goods_raw_id(Protocol.UPGRADES.SPEED), commodity.prompt_calls[1].raw_goods_id)
    commodity:complete_purchase(goods_raw_id(Protocol.UPGRADES.SPEED), 1, player)
    fake:advance_time(15.05)
    wait_until_revive_waiting(fake, player)
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 5, {
      request_id = "later-after-precheck", product = size,
    }))
    assert.are.equal(goods_raw_id(Protocol.UPGRADES.SIZE), commodity.prompt_calls[2].raw_goods_id)
    commodity:complete_purchase(goods_raw_id(Protocol.UPGRADES.SIZE), 1, player)
    assert.are.same({ "immediately-after-precheck", "later-after-precheck" },
      account_store.data["acc-1"].processed_request_order)
  end)

  it("面板让出后抛错只恢复旧商品历史并保留新待支付槽", function()
    local account_store, player = PersistenceHelpers.spawn_waiting_player(fake, 0, 0)
    local commodity = fake.commodity_service
    local function buy(seq, id, product)
      send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, seq, {
        request_id = id, product = product,
      }))
    end
    local size = Protocol.UPGRADES.SIZE
    buy(3, "original-size", size)
    fake:advance_time(15.05)
    commodity.on_prompt = function()
      commodity.on_prompt = nil
      coroutine.yield()
      error("resumed prompt fault")
    end
    wait_until_revive_waiting(fake, player)
    local prompt = coroutine.create(buy)
    assert(coroutine.resume(prompt, 4, "failed-size", size))
    assert.are.equal("suspended", coroutine.status(prompt))
    assert.are.equal(2, #commodity.prompt_calls)
    fake:advance_time(15.05)
    wait_until_revive_waiting(fake, player)
    buy(5, "active-speed", Protocol.UPGRADES.SPEED)
    assert.are.equal(3, #commodity.prompt_calls)
    assert(coroutine.resume(prompt))
    assert.are.equal("dead", coroutine.status(prompt))
    assert.is_true(has_purchase_error("prompt_purchase", "failed-size"))
    local results = fake:outbound(Protocol.CHANNELS.SHOP)
    assert.are.equal(2, #results)
    assert.are.equal("failed-size", assert(Protocol.decode_payload(results[2].payload)).request_id)

    buy(6, "blocked-by-speed", Protocol.UPGRADES.MAGNET)
    assert.are.equal(3, #commodity.prompt_calls)
    assert.are.equal(Protocol.REJECTION_REASONS.CONFLICT, assert(Protocol.decode_payload(results[3].payload)).reason)
    commodity:complete_purchase(goods_raw_id(Protocol.UPGRADES.SIZE), 1, player)
    commodity:complete_purchase(goods_raw_id(Protocol.UPGRADES.SPEED), 1, player)
    assert.are.same({ "original-size", "active-speed" }, account_store.data["acc-1"].processed_request_order)
  end)

  it("待支付超时释放槽位并保留正常宽限期", function()
    local _, player = PersistenceHelpers.spawn_waiting_player(fake, 0, 0)
    local function buy(seq, id, product)
      send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, seq, {
        request_id = id, product = product,
      }))
    end
    buy(3, "timeout-body", Protocol.UPGRADES.SNAKE_BODY)
    local calls = fake.commodity_service.prompt_calls
    assert.are.equal(1, #calls)
    fake:advance_time(calls[1].show_time + 4)
    buy(4, "within-grace", Protocol.UPGRADES.SPEED)
    assert.are.equal(1, #calls)
    local results = fake:outbound(Protocol.CHANNELS.SHOP)
    assert.are.equal(Protocol.REJECTION_REASONS.CONFLICT, assert(Protocol.decode_payload(results[#results].payload)).reason)
    fake:advance_time(1.1)
    wait_until_revive_waiting(fake, player)
    buy(5, "after-timeout", Protocol.UPGRADES.SPEED)
    assert.are.equal(2, #calls)
    assert.are.equal(goods_raw_id(Protocol.UPGRADES.SPEED), calls[2].raw_goods_id)
  end)

  it("付款超时回执恢复商城和付费复活按钮并允许原地再买", function()
    local account_store, player = PersistenceHelpers.spawn_waiting_player(fake, 0, 0)
    local factory = FakeUiFactory.new()
    local panel = UiKit.RevivePanel.new(factory)
    panel:Init()
    panel:Update(latest_snapshot_for(fake, player))
    local body = Protocol.UPGRADES.SNAKE_BODY
    local keep = Protocol.REVIVE_MODES.KEEP_REVIVE
    local coin = Protocol.REVIVE_MODES.PARADISE_COIN
    local shop_button = factory.nodes.revive_shop_SNAKE_BODY_button
    local keep_button = factory.nodes.revive_mode_keep_revive_button
    local feedback = factory.nodes.revive_feedback_text
    local shop_results, revive_results = {}, {}
    local function connect_receipts(channel, receipts)
      fake:remote(channel).OnClientEvent:Connect(function(payload)
        local receipt = assert(Protocol.decode_payload(payload))
        receipts[#receipts + 1] = receipt
        panel:apply_receipt(receipt)
      end)
    end
    connect_receipts(Protocol.CHANNELS.SHOP, shop_results)
    connect_receipts(Protocol.CHANNELS.REVIVE, revive_results)

    assert.is_true(panel:begin_purchase(body, "body-timeout"))
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 3, {
      request_id = "body-timeout", product = body,
    }))
    local commodity = fake.commodity_service
    assert.are.equal(1, #commodity.prompt_calls)
    assert.is_false(shop_button.TouchEnabled)
    fake:advance_time(15.05)
    assert.is_true(shop_button.TouchEnabled)
    assert.are.equal("购买失败: 付款已超时", feedback.Text)
    assert.are.equal(1, #shop_results)
    assert.are.equal("body-timeout", shop_results[1].request_id)
    assert.are.equal(body, shop_results[1].product)
    assert.is_false(shop_results[1].ok)
    assert.are.equal("purchase_timeout", shop_results[1].reason)

    wait_until_revive_waiting(fake, player)
    assert.is_true(panel:begin_revive(keep, "keep-timeout"))
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 4, {
      request_id = "keep-timeout", mode = keep,
    }))
    assert.are.equal(2, #commodity.prompt_calls)
    assert.are.equal(goods_raw_id(Protocol.REVIVE_MODES.KEEP_REVIVE), commodity.prompt_calls[2].raw_goods_id)
    assert.is_false(keep_button.TouchEnabled)

    commodity:complete_purchase(goods_raw_id(Protocol.UPGRADES.SNAKE_BODY), 1, player)
    commodity:complete_purchase(goods_raw_id(Protocol.UPGRADES.SNAKE_BODY), 1, player)
    assert.are.equal(2, #shop_results)
    assert.are.equal("body-timeout", shop_results[2].request_id)
    assert.is_true(shop_results[2].ok)
    assert.are.equal(1, panel:view().shop_by_id[body].level)
    assert.are.equal("购买成功", feedback.Text)
    assert.are.equal(1, account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    assert.are.same({ "body-timeout" }, account_store.data["acc-1"].processed_request_order)

    fake:advance_time(15.05)
    assert.is_true(keep_button.TouchEnabled)
    assert.are.equal("复活失败: 付款已超时", feedback.Text)
    assert.are.equal(1, #revive_results)
    assert.are.equal("keep-timeout", revive_results[1].request_id)
    assert.are.equal(keep, revive_results[1].mode)
    assert.is_false(revive_results[1].ok)
    assert.are.equal("purchase_timeout", revive_results[1].reason)

    wait_until_revive_waiting(fake, player)
    assert.is_true(panel:begin_revive(coin, "coin-after-timeout"))
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 5, {
      request_id = "coin-after-timeout", mode = coin,
    }))
    assert.are.equal(3, #commodity.prompt_calls)
    assert.are.equal(goods_raw_id(Protocol.REVIVE_MODES.PARADISE_COIN), commodity.prompt_calls[3].raw_goods_id)
    commodity:complete_purchase(goods_raw_id(Protocol.REVIVE_MODES.PARADISE_COIN), 1, player)
    assert.are.equal("coin-after-timeout", revive_results[2].request_id)
    assert.is_true(revive_results[2].ok)
    assert.is_false(panel:view().visible)
  end)

  it("超时回执首次发送抛错后补发一次并恢复商城按钮", function()
    local account_store, player = PersistenceHelpers.spawn_waiting_player(fake, 0, 0)
    local panel, nodes, receipts = track_purchase_panel(player, Protocol.CHANNELS.SHOP)
    local commodity = fake.commodity_service
    local shop = fake:remote(Protocol.CHANNELS.SHOP)
    local fire_client = shop.FireClient
    local size = Protocol.UPGRADES.SIZE
    assert.is_true(panel:begin_purchase(size, "timeout-send-fault"))
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 3, {
      request_id = "timeout-send-fault", product = size,
    }))
    assert.are.equal(goods_raw_id(Protocol.UPGRADES.SIZE), commodity.prompt_calls[1].raw_goods_id)
    shop.FireClient = function()
      shop.FireClient = fire_client
      error("timeout send fault")
    end
    fake:advance_time(15.05)
    assert.are.equal(0, #receipts)
    assert.is_false(nodes.revive_shop_SIZE_button.TouchEnabled)
    local errors = ServerApp.Host.get_account_errors().purchase
    assert.are.equal(1, #errors)
    assert.are.equal("send_receipt", errors[1].stage)
    assert.are.equal("timeout-send-fault", errors[1].request_id)
    assert.matches("timeout send fault", errors[1].error, 1, true)
    fake:advance_time(0.5)
    assert.are.equal(0, #receipts)
    fake:advance_time(1)
    assert.are.equal(1, #receipts)
    assert.are.equal("timeout-send-fault", receipts[1].request_id)
    assert.are.equal(size, receipts[1].product)
    assert.are.equal(Protocol.REJECTION_REASONS.PURCHASE_TIMEOUT, receipts[1].reason)
    assert.is_false(receipts[1].ok)
    assert.is_true(panel:view().shop_by_id[size].enabled)
    assert.is_true(nodes.revive_shop_SIZE_button.TouchEnabled)
    fake:advance_time(5)
    assert.are.equal(1, #receipts)
    commodity:complete_purchase(goods_raw_id(Protocol.UPGRADES.SIZE), 1, player)
    commodity:complete_purchase(goods_raw_id(Protocol.UPGRADES.SIZE), 1, player)
    assert.are.equal(2, #receipts)
    assert.are.equal("timeout-send-fault", receipts[2].request_id)
    assert.is_true(receipts[2].ok)
    assert.are.equal(1, account_store.data["acc-1"].permanent_levels.SIZE)
    assert.are.equal(1, panel:view().shop_by_id[size].level)
  end)

  it("人工复核回执单次平台通知首发失败后心跳恢复复活按钮", function()
    local account_store, player = PersistenceHelpers.spawn_waiting_player(fake, 0, 0)
    local panel, nodes, receipts = track_purchase_panel(player, Protocol.CHANNELS.REVIVE)
    local commodity = fake.commodity_service
    local remote = fake:remote(Protocol.CHANNELS.REVIVE)
    local fire_client = remote.FireClient
    local keep = Protocol.REVIVE_MODES.KEEP_REVIVE
    local request_id = "single-review-notification"
    assert.is_true(panel:begin_revive(keep, request_id))
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 3, {
      request_id = request_id, mode = keep,
    }))
    assert.are.equal(1, #commodity.prompt_calls)
    commodity.goods[goods_raw_id(Protocol.REVIVE_MODES.KEEP_REVIVE)].IsForSale = false
    local attempts = 0
    remote.FireClient = function()
      attempts = attempts + 1
      error("manual review send fault")
    end
    commodity:complete_purchase(goods_raw_id(Protocol.REVIVE_MODES.KEEP_REVIVE), 1, player)
    assert.are.equal(1, attempts)
    assert.are.equal(0, #receipts)
    assert.is_true(panel:view().modes_by_id[keep].pending)
    assert.is_false(nodes.revive_mode_keep_revive_button.TouchEnabled)
    local errors = ServerApp.Host.get_account_errors().purchase
    assert.is_true(has_purchase_error("post_charge_invalid", request_id))
    assert.is_true(has_purchase_error("send_receipt", request_id))
    fake:advance_time(1.1)
    fake:advance_time(1)
    assert.are.equal(2, attempts)
    fake:advance_time(1.1)
    assert.are.equal(3, attempts)
    assert.are.same(errors, ServerApp.Host.get_account_errors().purchase)

    remote.FireClient = fire_client
    -- 退避重试约在 7.2 秒内补发；收到回执即止，避免跨 8 秒首档倒计时自动复活。
    for _ = 1, 5 do
      if #receipts > 0 then break end
      fake:advance_time(1)
      panel:Update(latest_snapshot_for(fake, player))
    end
    assert.are.equal(1, #receipts)
    assert.are.equal(request_id, receipts[1].request_id)
    assert.are.equal(Protocol.REJECTION_REASONS.NOT_FOR_SALE, receipts[1].reason)
    assert.is_false(receipts[1].ok)
    assert.is_false(panel:view().modes_by_id[keep].pending)
    assert.is_true(nodes.revive_mode_keep_revive_button.TouchEnabled)
    assert.is_true(nodes.revive_mode_paradise_coin_button.TouchEnabled)
    assert.are.equal(2, account_store.data["acc-1"].lifetime_revive_count)
    commodity:complete_purchase(goods_raw_id(Protocol.REVIVE_MODES.KEEP_REVIVE), 1, player)
    assert.are.equal(1, #receipts)
  end)

  it("玩家离场清理超时和终态待发回执且保留迟到入账", function()
    local account_store, player = PersistenceHelpers.spawn_waiting_player(fake, 0, 0)
    local commodity = fake.commodity_service
    local shop = fake:remote(Protocol.CHANNELS.SHOP)
    local fire_client = shop.FireClient
    local function buy(seq, id, product)
      send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, seq, {
        request_id = id, product = product,
      }))
    end
    shop.FireClient = function() error("offline outbox fault") end
    buy(3, "offline-timeout", Protocol.UPGRADES.SIZE)
    fake:advance_time(15.05)
    wait_until_revive_waiting(fake, player)
    buy(4, "offline-terminal", Protocol.UPGRADES.SPEED)
    commodity:complete_purchase(goods_raw_id(Protocol.UPGRADES.SPEED), 1, player)
    assert.is_true(has_purchase_error("send_receipt", "offline-timeout"))
    assert.is_true(has_purchase_error("send_receipt", "offline-terminal"))
    assert.are.equal(1, account_store.data["acc-1"].permanent_levels.SPEED)
    local errors = ServerApp.Host.get_account_errors().purchase
    fake:remove_player(player)
    shop.FireClient = fire_client
    local rejoined = fake:make_player("acc-1")
    fake:add_player(rejoined)
    fake:advance_time(10)
    assert.are.same(errors, ServerApp.Host.get_account_errors().purchase)
    assert.are.equal(0, #fake:outbound(Protocol.CHANNELS.SHOP))
    fake:remove_player(rejoined)
    fake:advance_time(10)
    assert.are.same(errors, ServerApp.Host.get_account_errors().purchase)
    rejoined = fake:make_player("acc-1")
    fake:add_player(rejoined)
    fake:advance_time(10)
    assert.are.equal(0, #fake:outbound(Protocol.CHANNELS.SHOP))
    commodity:complete_purchase(goods_raw_id(Protocol.UPGRADES.SIZE), 1, player)
    commodity:complete_purchase(goods_raw_id(Protocol.UPGRADES.SIZE), 1, player)
    assert.are.equal(1, account_store.data["acc-1"].permanent_levels.SIZE)
    assert.are.same({ "offline-terminal", "offline-timeout" }, account_store.data["acc-1"].processed_request_order)
    assert.are.equal(1, #fake:outbound(Protocol.CHANNELS.SHOP))
  end)

  it("同商品超时待发只保留最新通知而终态按请求补发", function()
    local account_store, player = PersistenceHelpers.spawn_waiting_player(fake, 0, 0)
    local commodity = fake.commodity_service
    local shop = fake:remote(Protocol.CHANNELS.SHOP)
    local fire_client = shop.FireClient
    local function buy(seq, id, product)
      send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, seq, {
        request_id = id, product = product,
      }))
    end
    shop.FireClient = function() error("outbox unavailable") end
    buy(3, "old-size", Protocol.UPGRADES.SIZE)
    fake:advance_time(15.05)
    wait_until_revive_waiting(fake, player)
    buy(4, "new-size", Protocol.UPGRADES.SIZE)
    fake:advance_time(15.05)
    wait_until_revive_waiting(fake, player)
    buy(5, "old-body", Protocol.UPGRADES.SNAKE_BODY)
    fake:advance_time(15.05)
    commodity:complete_purchase(goods_raw_id(Protocol.UPGRADES.SNAKE_BODY), 1, player)
    wait_until_revive_waiting(fake, player)
    buy(6, "new-body", Protocol.UPGRADES.SNAKE_BODY)
    commodity:complete_purchase(goods_raw_id(Protocol.UPGRADES.SNAKE_BODY), 1, player)
    assert.are.equal(0, #fake:outbound(Protocol.CHANNELS.SHOP))
    shop.FireClient = fire_client
    fake:advance_time(5.1)
    fake:advance_time(5.1)
    local results = fake:outbound(Protocol.CHANNELS.SHOP)
    assert.are.equal(3, #results)
    local by_id = {}
    for _, result in ipairs(results) do
      local receipt = assert(Protocol.decode_payload(result.payload))
      assert.is_nil(by_id[receipt.request_id])
      by_id[receipt.request_id] = receipt
    end
    assert.is_false(by_id["new-size"].ok)
    assert.are.equal(Protocol.REJECTION_REASONS.PURCHASE_TIMEOUT, by_id["new-size"].reason)
    assert.is_true(by_id["old-body"].ok)
    assert.is_true(by_id["new-body"].ok)
    assert.are.equal(1, by_id["old-body"].level)
    assert.are.equal(2, by_id["new-body"].level)
    assert.are.same({ "old-body", "new-body" }, account_store.data["acc-1"].processed_request_order)
    commodity:complete_purchase(goods_raw_id(Protocol.UPGRADES.SNAKE_BODY), 1, player)
    assert.are.equal(3, #fake:outbound(Protocol.CHANNELS.SHOP))
  end)

  it("付费复活付款后停售发失败终态回执并恢复复活按钮", function()
    local account_store, player = PersistenceHelpers.spawn_waiting_player(fake, 0, 0)
    local panel, nodes, receipts = track_purchase_panel(player, Protocol.CHANNELS.REVIVE)
    local commodity = fake.commodity_service
    local keep = Protocol.REVIVE_MODES.KEEP_REVIVE
    assert.is_true(panel:begin_revive(keep, "delisted-paid-revive"))
    assert.is_false(nodes.revive_mode_keep_revive_button.TouchEnabled)
    assert.is_false(nodes.revive_mode_paradise_coin_button.TouchEnabled)
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 3, {
      request_id = "delisted-paid-revive", mode = keep,
    }))
    assert.are.equal(goods_raw_id(Protocol.REVIVE_MODES.KEEP_REVIVE), commodity.prompt_calls[1].raw_goods_id)
    commodity.goods[goods_raw_id(Protocol.REVIVE_MODES.KEEP_REVIVE)].IsForSale = false
    commodity:complete_purchase(goods_raw_id(Protocol.REVIVE_MODES.KEEP_REVIVE), 1, player)
    commodity:complete_purchase(goods_raw_id(Protocol.REVIVE_MODES.KEEP_REVIVE), 1, player)
    assert.is_true(has_purchase_error("post_charge_invalid", "delisted-paid-revive"))
    assert.are.equal(1, #receipts)
    assert.are.equal(Protocol.MESSAGE_TYPES.REVIVE_RESULT, receipts[1].type)
    assert.are.equal("delisted-paid-revive", receipts[1].request_id)
    assert.are.equal(keep, receipts[1].mode)
    assert.are.equal(Protocol.REJECTION_REASONS.NOT_FOR_SALE, receipts[1].reason)
    assert.is_false(receipts[1].ok)
    assert.is_false(panel:view().modes_by_id[keep].pending)
    assert.is_true(panel:view().modes_by_id[keep].enabled)
    assert.is_true(nodes.revive_mode_keep_revive_button.TouchEnabled)
    assert.is_true(nodes.revive_mode_paradise_coin_button.TouchEnabled)
    fake:advance_time(SNAPSHOT_STEP_S)
    assert.is_not_nil(latest_snapshot_for(fake, player).local_player.revive)
    assert.are.equal(2, account_store.data["acc-1"].lifetime_revive_count)

    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 4, {
      request_id = "after-revive-review", product = Protocol.UPGRADES.SPEED,
    }))
    assert.are.equal(goods_raw_id(Protocol.UPGRADES.SPEED), commodity.prompt_calls[2].raw_goods_id)
    commodity:complete_purchase(goods_raw_id(Protocol.UPGRADES.SPEED), 1, player)
    assert.are.equal(1, account_store.data["acc-1"].permanent_levels.SPEED)
  end)

  it("同商品重新下单优先完成当前请求且回调交错不丢单", function()
    local account_store, player = PersistenceHelpers.spawn_waiting_player(fake, 0, 0)
    local commodity = fake.commodity_service
    local function buy(seq, id, product)
      send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, seq, {
        request_id = id, product = product,
      }))
    end
    buy(3, "expired-body", Protocol.UPGRADES.SNAKE_BODY)
    fake:advance_time(commodity.prompt_calls[1].show_time + 6)
    wait_until_revive_waiting(fake, player)
    buy(4, "new-body", Protocol.UPGRADES.SNAKE_BODY)
    fake:advance_time(commodity.prompt_calls[2].show_time + 6)
    wait_until_revive_waiting(fake, player)
    buy(5, "new-speed", Protocol.UPGRADES.SPEED)
    local update_async = account_store.UpdateAsync
    account_store.UpdateAsync = function(store, key, transform)
      account_store.UpdateAsync = update_async
      commodity:complete_purchase(goods_raw_id(Protocol.UPGRADES.SPEED), 1, player)
      commodity:complete_purchase(goods_raw_id(Protocol.UPGRADES.SNAKE_BODY), 1, player)
      return update_async(store, key, transform)
    end
    commodity:complete_purchase(goods_raw_id(Protocol.UPGRADES.SNAKE_BODY), 1, player)
    local record = account_store.data["acc-1"]
    assert.are.equal(1, record.permanent_levels.SNAKE_BODY)
    assert.are.equal(1, record.permanent_levels.SPEED)
    assert.are.same({ "new-body", "new-speed" }, record.processed_request_order)
    assert.is_true(has_purchase_error("superseded_purchase", "expired-body"))
    wait_until_revive_waiting(fake, player)
    buy(6, "current-body", Protocol.UPGRADES.SNAKE_BODY)
    assert.are.equal(4, #commodity.prompt_calls)
    commodity:complete_purchase(goods_raw_id(Protocol.UPGRADES.SNAKE_BODY), 1, player)
    assert.are.equal(2, account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    assert.is_true(account_store.data["acc-1"].processed_requests["current-body"].ok)
  end)

  it("R6持久化：付费复活后异步写回前离场保持历史余额与榜单跳过契约", function()
    local tasks = install_deferred_task_queue(fake)
    local account_store = fake:account_store()
    local revives_store = fake:ordered_store("snake_revives")
    account_store.data["acc-1"] = make_account_record(
      0, Config.REVIVE.PARADISE_COIN_REVIVE_PRICE, nil, 0, 0
    )
    account_store.data["acc-2"] = make_account_record(
      Config.REVIVE.KEEP_REVIVE_PRICE_GOLD_BEANS, 0, nil, 0, 0
    )
    local revive_results = {}
    fake:remote(Protocol.CHANNELS.REVIVE).OnClientEvent:Connect(function(envelope)
      local msg = assert(Protocol.decode_payload(envelope))
      if msg.type == Protocol.MESSAGE_TYPES.REVIVE_RESULT then
        revive_results[#revive_results + 1] = msg
      end
    end)

    mount_with_gm()
    local player_1 = fake:make_player("acc-1")
    local player_2 = fake:make_player("acc-2")
    fake:add_player(player_1)
    fake:add_player(player_2)
    send_command_as(fake, player_1, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "p3-enter-1",
    }))
    send_command_as(fake, player_1, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
      request_id = "p3-color-1", color_index = 1,
    }))
    send_command_as(fake, player_2, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "p3-enter-2",
    }))
    send_command_as(fake, player_2, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
      request_id = "p3-color-2", color_index = 2,
    }))
    wait_until_revive_waiting(fake, { player_1, player_2 })

    send_command_as(fake, player_1, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 3, {
      request_id = "p3-revive-1", mode = Protocol.REVIVE_MODES.PARADISE_COIN,
    }))
    fake.commodity_service:complete_purchase(goods_raw_id(Protocol.REVIVE_MODES.PARADISE_COIN), 1, player_1)
    send_command_as(fake, player_2, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 3, {
      request_id = "p3-revive-2", mode = Protocol.REVIVE_MODES.KEEP_REVIVE,
    }))
    fake.commodity_service:complete_purchase(goods_raw_id(Protocol.REVIVE_MODES.KEEP_REVIVE), 1, player_2)
    tasks.pause()
    fake:advance_time(FIXED_STEP_S)
    assert.are.equal(2, #revive_results)
    assert.is_true(revive_results[1].ok)
    assert.is_true(revive_results[2].ok)
    assert.are.equal(1, tasks.pending_count())

    fake:remove_player(player_1)
    player_2.LoseClient:Fire()
    assert.are.equal(1, tasks.flush())
    tasks.resume()

    assert.are.equal(Config.REVIVE.PARADISE_COIN_REVIVE_PRICE, account_store.data["acc-1"].paradise_coins)
    assert.are.equal(Config.REVIVE.KEEP_REVIVE_PRICE_GOLD_BEANS, account_store.data["acc-2"].gold_beans)
    assert.are.equal(0, account_store.data["acc-1"].lifetime_revive_count,
      "离场玩家的榜单累计计数仍按既有契约跳过写回")
    assert.are.equal(0, account_store.data["acc-2"].lifetime_revive_count)
    assert.is_nil(revives_store.data["acc-1"])
    assert.is_nil(revives_store.data["acc-2"])

    assert.is_true(ServerApp.Host.retry_pending_leaderboards())
    assert.are.equal(Config.REVIVE.PARADISE_COIN_REVIVE_PRICE, account_store.data["acc-1"].paradise_coins)
    assert.are.equal(Config.REVIVE.KEEP_REVIVE_PRICE_GOLD_BEANS, account_store.data["acc-2"].gold_beans)
    assert.are.equal(0, account_store.data["acc-1"].lifetime_revive_count)
    assert.is_nil(revives_store.data["acc-1"])
  end)

  it("平台零余额购买永久强化且跨重进保留", function()
    local account_store, player = PersistenceHelpers.spawn_waiting_player(fake, 0, 0)
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 3, {
      request_id = "platform-upgrade", product = Protocol.UPGRADES.SNAKE_BODY,
    }))
    local calls = fake.commodity_service.prompt_calls
    assert.are.equal(1, #calls)
    assert.are.equal(goods_raw_id(Protocol.UPGRADES.SNAKE_BODY), calls[1].raw_goods_id)
    local info = fake.commodity_service:GetGoodsInfo(calls[1].raw_goods_id)
    assert.are.equal(5, info.Price[fake.enums.CurrencyType.GOLD])
    assert.are.equal(0, account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    local update_async = account_store.UpdateAsync
    local update_calls = 0
    account_store.UpdateAsync = function(store, key, transform)
      update_calls = update_calls + 1
      if update_calls == 1 then
        fake.commodity_service:complete_purchase(goods_raw_id(Protocol.UPGRADES.SNAKE_BODY), 1, player)
      end
      return update_async(store, key, transform)
    end
    fake.commodity_service:complete_purchase(goods_raw_id(Protocol.UPGRADES.SNAKE_BODY), 1, player)
    fake.commodity_service:complete_purchase(goods_raw_id(Protocol.UPGRADES.SNAKE_BODY), 1, player)
    assert.are.equal(1, update_calls)
    assert.are.equal(1, account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    assert.are.equal(0, account_store.data["acc-1"].gold_beans)
    fake:remove_player(player)
    local rejoined = fake:make_player("acc-1")
    fake:add_player(rejoined)
    send_command_as(fake, rejoined, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "platform-reenter",
    }))
    send_command_as(fake, rejoined, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
      request_id = "platform-recolor", color_index = 3,
    }))
    fake:advance_time(SNAPSHOT_STEP_S)
    assert.are.equal(1, latest_snapshot_for(fake, rejoined).local_player.upgrades.SNAKE_BODY)
  end)
  it("迟到完成幂等去重同一请求只入账一次", function()
    local account_store, player = PersistenceHelpers.spawn_waiting_player(fake, 0, 0)
    local commodity = fake.commodity_service
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 3, {
      request_id = "late-duplicate", product = Protocol.UPGRADES.SNAKE_BODY,
    }))
    fake:advance_time(commodity.prompt_calls[1].show_time + 6)
    commodity:complete_purchase(goods_raw_id(Protocol.UPGRADES.SNAKE_BODY), 1, player)
    local results = fake:outbound(Protocol.CHANNELS.SHOP)
    assert.are.equal(2, #results)
    local receipt = assert(Protocol.decode_payload(results[2].payload))
    assert.are.equal("late-duplicate", receipt.request_id)
    assert.is_true(receipt.ok)
    local writes = count_store_calls(account_store, "UpdateAsync", "acc-1")
    assert.is_true(writes > 0)
    commodity:complete_purchase(goods_raw_id(Protocol.UPGRADES.SNAKE_BODY), 1, player)
    assert.are.equal(2, #fake:outbound(Protocol.CHANNELS.SHOP))
    assert.are.equal(writes, count_store_calls(account_store, "UpdateAsync", "acc-1"))
    assert.are.equal(1, account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    assert.are.same({ "late-duplicate" }, account_store.data["acc-1"].processed_request_order)
  end)
end)
