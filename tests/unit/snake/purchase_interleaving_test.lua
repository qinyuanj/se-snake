local Host = require("server.gate.api").Host
local Protocol = require("common.arena_messages.api").Protocol
local UiKit = require("client.arena_panels.api")
local FakeHost = require("tests.support.fake_host")
local FakeUI = require("tests.support.fake_ui_factory")
local Helpers = require("tests.support.host_test_helpers")
local Kernel = require("common.arena_rules.api")
local GoodsCatalog = require("tests.support.server_gate_harness").GoodsCatalog
local PersistenceHelpers = require("tests.support.persistence_helpers")

local Channel, Message = Protocol.CHANNELS, Protocol.MESSAGE_TYPES
local Upgrade, Mode, Reason = Protocol.UPGRADES, Protocol.REVIVE_MODES, Protocol.REJECTION_REASONS
local goods_raw_id = GoodsCatalog.get_raw_id
local DevConfig = Kernel.DevConfig
local ACCOUNT = "purchase-interleaving"
local SNAPSHOT_STEP_S = 0.2
local TIMEOUT_S = 15.01
local WRITE_ATTEMPTS = 4

describe("购买交错时序", function()
  local fake, store, commodity, seq

  before_each(function()
    math.randomseed(114, 88)
    fake = FakeHost.new()
    fake:install()
    store, commodity, seq = fake:account_store(), fake.commodity_service, 0
    store.data[ACCOUNT] = Helpers.make_account_record(0, 0, nil, 6, 0)
    PersistenceHelpers.mount_with_gm()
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

  -- 经公开 GM 通道快速重进复活等待；仅保留最短快照推进，避免跨 8 秒首档倒计时自动复活。
  local function ensure_waiting(player)
    local snap = snapshot(player)
    if snap and snap.local_player and snap.local_player.revive then return end
    local gm_channel = DevConfig.GM_CHANNEL
    PersistenceHelpers.with_gm_enabled(function()
      fake:advance_time(SNAPSHOT_STEP_S)
      seq = seq + 1
      local gm = fake:remote(gm_channel)
      gm.OnServerEvent:Fire(player, assert(Protocol.encode(Protocol.new_message(
        Protocol.MESSAGE_TYPES.GM_COMMAND, seq, {
          request_id = "interleaving-quick-kill-" .. tostring(seq),
          action = "quick.kill",
        }
      ))))
      for _ = 1, 30 do
        fake:advance_time(SNAPSHOT_STEP_S)
        snap = snapshot(player)
        if snap and snap.local_player and snap.local_player.revive then return end
      end
    end)
    snap = snapshot(player)
    assert(snap and snap.local_player and snap.local_player.revive ~= nil, "未等到复活等待快照")
  end

  local function waiting(player)
    ensure_waiting(player)
    return assert(snapshot(player))
  end

  local function enter(player, color_index)
    send(player, Message.ENTER_ROOM, "enter", {})
    send(player, Message.SELECT_COLOR, "color", { color_index = color_index })
    waiting(player)
  end

  local function join()
    local player = fake:make_player(ACCOUNT)
    fake:add_player(player)
    enter(player, 1)
    return player
  end

  local function buy(player, id, product)
    send(player, Message.PURCHASE_REQUEST, id, { product = product })
  end

  local function pay(player, raw_id)
    commodity:complete_purchase(raw_id, 1, player)
  end

  local function orders(expected)
    local record = assert(store.data[ACCOUNT])
    assert.are.same(expected, record.processed_request_order)
    return record
  end

  local function receipt_at(channel, index)
    local outbound = assert(fake:outbound(channel)[index])
    return assert(Protocol.decode_payload(outbound.payload)), outbound.player
  end

  local function review(stage, request_id, detail)
    local count = 0
    for _, entry in ipairs(Host.get_account_errors().purchase) do
      if entry.account_id == ACCOUNT and entry.stage == stage and entry.request_id == request_id then
        assert.are.equal(detail, entry.error)
        count = count + 1
      end
    end
    assert.are.equal(1, count, request_id)
  end

  local function purchase_wire(serial, id, product)
    return assert(Protocol.encode(assert(Protocol.new_message(Message.PURCHASE_REQUEST, serial, {
      request_id = id, product = product,
    }))))
  end

  it("已裁超时请求原样重放不再开窗或入账", function()
    local player = join()
    seq = seq + 1
    local original = purchase_wire(seq, "A", Upgrade.SIZE)
    local command = fake:remote(Channel.COMMAND).OnServerEvent
    command:Fire(player, original)
    assert.are.equal(1, #commodity.prompt_calls)
    fake:advance_time(TIMEOUT_S)
    local timeout = receipt_at(Channel.SHOP, 1)
    assert.are.equal("A", timeout.request_id)
    assert.are.equal(Reason.PURCHASE_TIMEOUT, timeout.reason)

    ensure_waiting(player)
    buy(player, "B", Upgrade.SIZE)
    review("superseded_purchase", "A", "ambiguous_completion")
    pay(player, goods_raw_id(Upgrade.SIZE))
    assert.are.equal(2, #commodity.prompt_calls)
    assert.are.equal(2, #fake:outbound(Channel.SHOP))
    assert.are.equal(1, orders({ "B" }).permanent_levels.SIZE)

    command:Fire(player, original)
    command:Fire(player, original)
    pay(player, goods_raw_id(Upgrade.SIZE))
    assert.are.equal(2, #commodity.prompt_calls)
    assert.are.equal(2, #fake:outbound(Channel.SHOP))
    assert.are.equal(1, orders({ "B" }).permanent_levels.SIZE)

    fake:remove_player(player)
    player = join()
    command:Fire(player, original)
    assert.are.equal(2, #commodity.prompt_calls)

    local other = fake:make_player("other-buyer")
    store.data["other-buyer"] = Helpers.make_account_record(0, 0, nil, 6, 0)
    fake:add_player(other)
    enter(other, 2)
    command:Fire(other, original)
    assert.are.equal(3, #commodity.prompt_calls)
    assert.are.equal(other, commodity.prompt_calls[3].player)

    ensure_waiting(player)
    buy(player, "C", Upgrade.SIZE)
    command:Fire(player, original)
    assert.are.equal(4, #commodity.prompt_calls)
    assert.are.equal(2, #fake:outbound(Channel.SHOP))
    pay(player, goods_raw_id(Upgrade.SIZE))
    assert.are.equal(2, orders({ "B", "C" }).permanent_levels.SIZE)
  end)

  for _, loaded in ipairs({ false, true }) do
    it("购买预检无回执时恢复后可原样重试，档案已加载=" .. tostring(loaded), function()
      if not loaded then store.get_failures = 20 end
      local player = fake:make_player(ACCOUNT)
      fake:add_player(player)
      assert.are.equal(loaded and "loaded" or "load_failed", Host.get_account_status(ACCOUNT))
      local command = fake:remote(Channel.COMMAND).OnServerEvent
      local original = purchase_wire(3, "same-id", Upgrade.SIZE)
      command:Fire(player, original)
      assert.are.equal(0, #commodity.prompt_calls)
      assert.are.equal(0, #fake:outbound(Channel.SHOP))
      if not loaded then
        store.get_failures = 0
        assert.is_true(Host.load_account(player))
      end
      enter(player, 1)
      command:Fire(player, original)
      assert.are.equal(1, #commodity.prompt_calls)
      pay(player, goods_raw_id(Upgrade.SIZE))
      assert.are.equal(1, orders({ "same-id" }).permanent_levels.SIZE)
      assert.are.equal(1, #fake:outbound(Channel.SHOP))
    end)
  end

  it("已发停售回执的 ID 换商品也不重开或重发回执", function()
    local player = join()
    commodity.goods[goods_raw_id(Upgrade.SPEED)].IsForSale = false
    buy(player, "catalog", Upgrade.SPEED)
    local unavailable = receipt_at(Channel.SHOP, 1)
    assert.are.equal("catalog", unavailable.request_id)
    assert.are.equal(Reason.NOT_FOR_SALE, unavailable.reason)
    assert.is_false(unavailable.ok)
    commodity.goods[goods_raw_id(Upgrade.SPEED)].IsForSale = true
    buy(player, "catalog", Upgrade.SPEED)
    buy(player, "catalog", Upgrade.MAGNET)
    assert.are.equal(0, #commodity.prompt_calls)
    assert.are.equal(1, #fake:outbound(Channel.SHOP))
    buy(player, "new-id", Upgrade.MAGNET)
    pay(player, goods_raw_id(Upgrade.MAGNET))
    assert.are.equal(1, orders({ "new-id" }).permanent_levels.MAGNET)
  end)

  it("大量停售预检失败后已裁超时和开窗失败请求仍不能重开", function()
    local player = join()
    seq = seq + 1
    local command = fake:remote(Channel.COMMAND).OnServerEvent
    local first = purchase_wire(seq, "A", Upgrade.SIZE)
    command:Fire(player, first)
    fake:advance_time(TIMEOUT_S)
    local timeout = receipt_at(Channel.SHOP, 1)
    assert.are.equal("A", timeout.request_id)
    assert.are.equal(Reason.PURCHASE_TIMEOUT, timeout.reason)
    seq = seq + 1
    ensure_waiting(player)
    local paid = purchase_wire(seq, "B", Upgrade.SIZE)
    command:Fire(player, paid)
    pay(player, goods_raw_id(Upgrade.SIZE))
    review("superseded_purchase", "A", "ambiguous_completion")
    ensure_waiting(player)
    buy(player, "late", Upgrade.MAGNET)
    fake:advance_time(TIMEOUT_S)

    ensure_waiting(player)
    commodity.prompt_error = "not_for_sale"
    buy(player, "prompt-failed", Upgrade.SPEED)
    commodity.prompt_error = nil
    local failed = receipt_at(Channel.SHOP, 4)
    assert.are.equal("prompt-failed", failed.request_id)
    assert.is_false(failed.ok)
    assert.are.equal(4, #commodity.prompt_calls)

    local other_id = "other-buyer"
    store.data[other_id] = Helpers.make_account_record(0, 0, nil, 6, 0)
    local other = fake:make_player(other_id)
    fake:add_player(other)
    enter(other, 2)
    command:Fire(other, first)
    assert.are.equal(other, assert(commodity.prompt_calls[5]).player)
    pay(other, goods_raw_id(Upgrade.SIZE))

    commodity.goods[goods_raw_id(Upgrade.SPEED)].IsForSale = false
    local limit = Protocol.LIMITS.MAX_TRACKED_REQUESTS
    for index = 1, limit do
      buy(player, "unlisted-" .. index, Upgrade.SPEED)
    end
    commodity.goods[goods_raw_id(Upgrade.SPEED)].IsForSale = true
    assert.are.equal(5, #commodity.prompt_calls)
    local receipts = limit + 5
    assert.are.equal(receipts, #fake:outbound(Channel.SHOP))
    local last_unlisted = receipt_at(Channel.SHOP, receipts)
    assert.are.equal("unlisted-" .. limit, last_unlisted.request_id)
    assert.are.equal(Reason.NOT_FOR_SALE, last_unlisted.reason)

    command:Fire(other, first)
    pay(other, goods_raw_id(Upgrade.SIZE))
    assert.are.same({ "A" }, store.data[other_id].processed_request_order)
    assert.are.equal(1, store.data[other_id].permanent_levels.SIZE)
    command:Fire(player, paid)
    pay(player, goods_raw_id(Upgrade.SIZE))
    pay(player, goods_raw_id(Upgrade.MAGNET))
    pay(player, goods_raw_id(Upgrade.MAGNET))
    assert.are.equal(1, orders({ "B", "late" }).permanent_levels.MAGNET)

    command:Fire(player, first)
    pay(player, goods_raw_id(Upgrade.SIZE))
    assert.are.equal(5, #commodity.prompt_calls)
    assert.are.equal(1, orders({ "B", "late" }).permanent_levels.SIZE)

    buy(player, "prompt-failed", Upgrade.MAGNET)
    pay(player, goods_raw_id(Upgrade.MAGNET))
    assert.are.equal(5, #commodity.prompt_calls)
    assert.are.equal(receipts + 1, #fake:outbound(Channel.SHOP))
    assert.are.equal(1, orders({ "B", "late" }).permanent_levels.MAGNET)
  end)

  it("旧 Player 完成重放不得认领同商品新单", function()
    local old = join()
    buy(old, "old", Upgrade.SIZE)
    pay(old, goods_raw_id(Upgrade.SIZE))
    fake:remove_player(old)
    local current = join()
    buy(current, "new", Upgrade.SIZE)
    pay(old, goods_raw_id(Upgrade.SIZE))
    assert.are.equal(1, orders({ "old" }).permanent_levels.SIZE)
    assert.are.equal(1, #fake:outbound(Channel.SHOP))
    pay(current, goods_raw_id(Upgrade.SIZE))
    pay(current, goods_raw_id(Upgrade.SIZE))
    assert.are.equal(2, orders({ "old", "new" }).permanent_levels.SIZE)
    local receipt, recipient = receipt_at(Channel.SHOP, 2)
    assert.are.equal("new", receipt.request_id)
    assert.are.equal(current, recipient)
    assert.are.equal(2, #fake:outbound(Channel.SHOP))
  end)

  for _, old_first in ipairs({ true, false }) do
    it("重进两次同商品付款各入账一次，旧单先到=" .. tostring(old_first), function()
      local old = join()
      buy(old, "old", Upgrade.SIZE)
      fake:advance_time(TIMEOUT_S)
      fake:remove_player(old)
      local current = join()
      buy(current, "new", Upgrade.SIZE)
      local first, second = old, current
      local first_id, second_id = "old", "new"
      if not old_first then
        first, second = second, first
        first_id, second_id = second_id, first_id
      end
      pay(first, goods_raw_id(Upgrade.SIZE))
      pay(first, goods_raw_id(Upgrade.SIZE))
      assert.are.equal(1, orders({ first_id }).permanent_levels.SIZE)
      pay(second, goods_raw_id(Upgrade.SIZE))
      pay(second, goods_raw_id(Upgrade.SIZE))
      assert.are.equal(2, orders({ first_id, second_id }).permanent_levels.SIZE)
      for index, id in ipairs({ first_id, second_id }) do
        local receipt, recipient = receipt_at(Channel.SHOP, index + 1)
        assert.is_true(receipt.ok)
        assert.are.equal(id, receipt.request_id)
        assert.are.equal(current, recipient)
      end
      assert.are.equal(3, #fake:outbound(Channel.SHOP))
    end)
  end

  it("裁剪每笔同 Player 超时旧单仅记一条复核", function()
    local player = join()
    buy(player, "first", Upgrade.SIZE)
    fake:advance_time(TIMEOUT_S)
    commodity.on_prompt = function() coroutine.yield() end
    ensure_waiting(player)
    local second = coroutine.create(buy)
    assert.is_true(coroutine.resume(second, player, "second", Upgrade.SIZE))
    fake:advance_time(TIMEOUT_S)
    ensure_waiting(player)
    local third = coroutine.create(buy)
    assert.is_true(coroutine.resume(third, player, "third", Upgrade.SIZE))
    assert.are.equal("suspended", coroutine.status(second))
    assert.are.equal("suspended", coroutine.status(third))
    assert.is_true(coroutine.resume(third))
    assert.is_true(coroutine.resume(second))
    pay(player, goods_raw_id(Upgrade.SIZE))
    pay(player, goods_raw_id(Upgrade.SIZE))
    assert.are.equal(1, orders({ "third" }).permanent_levels.SIZE)
    review("superseded_purchase", "first", "ambiguous_completion")
    review("superseded_purchase", "second", "ambiguous_completion")
  end)

  local function enter_retry(player, id, product, raw_id)
    buy(player, id, product)
    store.update_failures = WRITE_ATTEMPTS
    pay(player, raw_id)
    assert.are.equal(0, store.update_failures)
  end

  it("裁剪历史后重试仍预留跨商品请求 ID，重复完成不重复入队", function()
    local player = join()
    enter_retry(player, "retry-key", Upgrade.SIZE, goods_raw_id(Upgrade.SIZE))
    pay(player, goods_raw_id(Upgrade.SIZE))
    buy(player, "next-size", Upgrade.SIZE)
    pay(player, goods_raw_id(Upgrade.SIZE))
    buy(player, "retry-key", Upgrade.SPEED)
    assert.are.equal(2, #commodity.prompt_calls)
    assert.is_true(Host.retry_pending_purchase(ACCOUNT))
    local record = orders({ "next-size", "retry-key" })
    assert.are.equal(2, record.permanent_levels.SIZE)
    assert.are.equal(0, record.permanent_levels.SPEED)
    assert.are.equal(Upgrade.SIZE, record.processed_requests["retry-key"].product)
    assert.are.same({ false, "no_pending_purchase" }, { Host.retry_pending_purchase(ACCOUNT) })
  end)

  it("持久化同键不同商品进入冲突复核并保留原存档", function()
    local player = join()
    enter_retry(player, "collision", Upgrade.SIZE, goods_raw_id(Upgrade.SIZE))
    local record = store.data[ACCOUNT]
    record.permanent_levels.SPEED = 1
    record.processed_request_order = { "collision" }
    record.processed_requests = {
      collision = {
        account_id = ACCOUNT, request_id = "collision", entity_id = snapshot(player).local_player.entity_id,
        product = Upgrade.SPEED, level = 1, max_level = 30, ok = true,
        cost = 5, currency = Protocol.CURRENCIES.GOLD_BEANS, balance = 0,
      },
    }
    assert.are.same({ false, Reason.CONFLICT }, { Host.retry_pending_purchase(ACCOUNT) })
    assert.are.equal(0, orders({ "collision" }).permanent_levels.SIZE)
    assert.are.equal(Upgrade.SPEED, store.data[ACCOUNT].processed_requests.collision.product)
    review("persist_rejected", "collision", "request_id_collision")
    local receipt = receipt_at(Channel.SHOP, 1)
    assert.is_false(receipt.ok)
    assert.are.equal(Upgrade.SIZE, receipt.product)
    assert.are.equal(Reason.CONFLICT, receipt.reason)
  end)

  it("离场后重试可补入账且旧 Player 可回收", function()
    local weak
    do
      local player = join()
      enter_retry(player, "size-retry", Upgrade.SIZE, goods_raw_id(Upgrade.SIZE))
      enter_retry(player, "speed-retry", Upgrade.SPEED, goods_raw_id(Upgrade.SPEED))
      local shop = fake:remote(Channel.SHOP)
      local transmit = shop.FireClient
      shop.FireClient = function() error("回执发送失败", 0) end
      buy(player, "paid-magnet", Upgrade.MAGNET)
      pay(player, goods_raw_id(Upgrade.MAGNET))
      review("send_receipt", "paid-magnet", "回执发送失败")
      weak = setmetatable({ player }, { __mode = "v" })
      fake:remove_player(player)
      shop.FireClient = transmit
    end
    for _, messages in pairs(fake.sent) do
      for index = #messages, 1, -1 do messages[index] = nil end
    end
    for index = #commodity.prompt_calls, 1, -1 do commodity.prompt_calls[index] = nil end
    collectgarbage("collect")
    assert.is_nil(weak[1], "待补写订单不能持有离场 Player")
    assert.is_true(Host.retry_pending_purchase(ACCOUNT))
    local current = join()
    assert.is_true(Host.retry_pending_purchase(ACCOUNT))
    local record = orders({ "paid-magnet", "size-retry", "speed-retry" })
    assert.are.equal(1, record.permanent_levels.SIZE)
    assert.are.equal(1, record.permanent_levels.SPEED)
    local receipt, recipient = receipt_at(Channel.SHOP, 1)
    assert.is_true(receipt.ok)
    assert.are.equal("speed-retry", receipt.request_id)
    assert.are.equal(current, recipient)
    assert.are.equal(1, #fake:outbound(Channel.SHOP))
  end)

  local function panel_for(player, channel)
    local ui = FakeUI.new()
    local panel = UiKit.RevivePanel.new(ui)
    panel:Init()
    panel:Update(assert(snapshot(player)))
    local applied = {}
    if channel ~= nil then
      fake:remote(channel).OnClientEvent:Connect(function(payload)
        applied[#applied + 1] = panel:apply_receipt(assert(Protocol.decode_payload(payload)))
      end)
    end
    return panel, ui.nodes, applied
  end

  local function assert_size_success(panel, player, request_id, index)
    local receipt, recipient = receipt_at(Channel.SHOP, index)
    assert.are.equal(player, recipient)
    assert.are.equal(request_id, receipt.request_id)
    assert.are.equal(Upgrade.SIZE, receipt.product)
    assert.is_true(receipt.ok)
    assert.are.equal(1, receipt.level)
    assert.is_true(panel:apply_receipt(receipt))
    assert.is_false(panel:view().shop_by_id[Upgrade.SIZE].pending)
    assert.are.equal("购买成功", panel:view().feedback_text)
  end

  it("离场后旧预检恢复不抢占重进同 ID 的成功回执", function()
    local old = join()
    local wire = purchase_wire(3, "retry", Upgrade.SIZE)
    local command = fake:remote(Channel.COMMAND).OnServerEvent
    local get_goods_info = commodity.GetGoodsInfo
    commodity.GetGoodsInfo = function(service, raw_id)
      coroutine.yield()
      return get_goods_info(service, raw_id)
    end
    local precheck = coroutine.create(function() command:Fire(old, wire) end)
    assert(coroutine.resume(precheck))
    assert.are.equal("suspended", coroutine.status(precheck))
    assert.are.equal(0, #commodity.prompt_calls)
    assert.are.equal(0, #fake:outbound(Channel.SHOP))
    commodity.GetGoodsInfo = get_goods_info

    fake:remove_player(old)
    local current = join()
    local panel = panel_for(current)
    assert.is_true(panel:begin_purchase(Upgrade.SIZE, "retry"))
    command:Fire(current, wire)
    assert.are.equal(1, #commodity.prompt_calls)
    assert.are.equal(current, commodity.prompt_calls[1].player)
    assert(coroutine.resume(precheck))
    assert.are.equal("dead", coroutine.status(precheck))
    assert.are.equal(0, #fake:outbound(Channel.SHOP))
    assert.is_true(panel:view().shop_by_id[Upgrade.SIZE].pending)

    pay(current, goods_raw_id(Upgrade.SIZE))
    command:Fire(current, wire)
    pay(current, goods_raw_id(Upgrade.SIZE))
    fake:advance_time(TIMEOUT_S)
    assert.are.equal(1, #commodity.prompt_calls)
    assert.are.equal(1, orders({ "retry" }).permanent_levels.SIZE)
    assert.are.equal(1, #fake:outbound(Channel.SHOP))
    assert_size_success(panel, current, "retry", 1)
  end)

  it("离场后旧开窗恢复抛错不发回执且保留已开窗 ID 去重", function()
    local old = join()
    local wire = purchase_wire(3, "old-prompt", Upgrade.SIZE)
    local command = fake:remote(Channel.COMMAND).OnServerEvent
    commodity.on_prompt = function(player)
      if player == old then
        coroutine.yield()
        error("旧玩家开窗失败", 0)
      end
    end
    local prompt = coroutine.create(function() command:Fire(old, wire) end)
    assert(coroutine.resume(prompt))
    assert.are.equal("suspended", coroutine.status(prompt))
    assert.are.equal(1, #commodity.prompt_calls)

    fake:remove_player(old)
    local current = join()
    command:Fire(current, wire)
    assert.are.equal(1, #commodity.prompt_calls)
    local panel = panel_for(current)
    assert.is_true(panel:begin_purchase(Upgrade.SIZE, "new-prompt"))
    buy(current, "new-prompt", Upgrade.SIZE)
    assert.are.equal(2, #commodity.prompt_calls)
    assert.are.equal(current, commodity.prompt_calls[2].player)

    assert(coroutine.resume(prompt))
    assert.are.equal("dead", coroutine.status(prompt))
    assert.are.equal(0, #fake:outbound(Channel.SHOP))
    assert.is_true(panel:view().shop_by_id[Upgrade.SIZE].pending)
    pay(current, goods_raw_id(Upgrade.SIZE))
    command:Fire(current, wire)
    fake:advance_time(TIMEOUT_S)
    assert.are.equal(2, #commodity.prompt_calls)
    assert.are.equal(1, orders({ "new-prompt" }).permanent_levels.SIZE)
    assert.are.equal(1, #fake:outbound(Channel.SHOP))
    assert_size_success(panel, current, "new-prompt", 1)
  end)

  it("离场后旧停售发送恢复不吞重进同 ID 的待补发成功回执", function()
    local old = join()
    local wire = purchase_wire(3, "unsent", Upgrade.SIZE)
    local command = fake:remote(Channel.COMMAND).OnServerEvent
    local shop = fake:remote(Channel.SHOP)
    local transmit = shop.FireClient
    commodity.goods[goods_raw_id(Upgrade.SIZE)].IsForSale = false
    shop.FireClient = function(self, recipient, payload)
      if recipient == old then
        coroutine.yield()
        return transmit(self, recipient, payload)
      end
      error("新玩家回执首发失败", 0)
    end
    local sending = coroutine.create(function() command:Fire(old, wire) end)
    assert(coroutine.resume(sending))
    assert.are.equal("suspended", coroutine.status(sending))
    assert.are.equal(0, #commodity.prompt_calls)
    command:Fire(old, wire)
    assert.are.equal(0, #fake:outbound(Channel.SHOP))

    fake:remove_player(old)
    commodity.goods[goods_raw_id(Upgrade.SIZE)].IsForSale = true
    local current = join()
    local panel = panel_for(current)
    assert.is_true(panel:begin_purchase(Upgrade.SIZE, "unsent"))
    command:Fire(current, wire)
    assert.are.equal(1, #commodity.prompt_calls)
    assert.are.equal(current, commodity.prompt_calls[1].player)
    pay(current, goods_raw_id(Upgrade.SIZE))
    assert.are.equal(1, orders({ "unsent" }).permanent_levels.SIZE)
    review("send_receipt", "unsent", "新玩家回执首发失败")
    assert.are.equal(0, #fake:outbound(Channel.SHOP))
    assert.is_true(panel:view().shop_by_id[Upgrade.SIZE].pending)

    shop.FireClient = transmit
    assert(coroutine.resume(sending))
    assert.are.equal("dead", coroutine.status(sending))
    for _ = 1, 20 do fake:advance_time(1) end
    assert.are.equal(2, #fake:outbound(Channel.SHOP))
    local failed, recipient = receipt_at(Channel.SHOP, 1)
    assert.are.equal(old, recipient)
    assert.are.equal("unsent", failed.request_id)
    assert.is_false(failed.ok)
    assert.are.equal(Reason.NOT_FOR_SALE, failed.reason)
    assert_size_success(panel, current, "unsent", 2)
  end)

  it("旧世代复活补发保留下一次复活等待与挂起", function()
    local player = join()
    local panel, _, applied = panel_for(player, Channel.REVIVE)
    local revive = fake:remote(Channel.REVIVE)
    local transmit = revive.FireClient
    local attempts = 0
    revive.FireClient = function(self, recipient, payload)
      local receipt = assert(Protocol.decode_payload(payload))
      if receipt.request_id == "old-revive" then
        attempts = attempts + 1
        if attempts < 4 then error("延后复活回执") end
      end
      transmit(self, recipient, payload)
    end
    assert.is_true(panel:begin_revive(Mode.KEEP_REVIVE, "old-revive"))
    send(player, Message.CHOOSE_REVIVE, "old-revive", { mode = Mode.KEEP_REVIVE })
    pay(player, goods_raw_id(Mode.KEEP_REVIVE))
    fake:advance_time(SNAPSHOT_STEP_S)
    local live = assert(snapshot(player))
    assert.is_nil(live.local_player.revive)
    panel:Update(live)
    local next_waiting = waiting(player)
    assert.are.equal(live.local_player.entity_id, next_waiting.local_player.entity_id)
    panel:Update(next_waiting)
    local began = panel:begin_revive(Mode.PARADISE_COIN, "new-revive")
    if began then send(player, Message.CHOOSE_REVIVE, "new-revive", { mode = Mode.PARADISE_COIN }) end
    local remaining = next_waiting.local_player.revive.remaining_ticks
    assert.is_true(remaining > 0)
    for _ = 1, 8 do fake:advance_time(1) end
    assert.are.same({ true }, applied)
    assert.is_true(panel:view().visible)
    assert.are.equal(remaining, panel:view().remaining_ticks)
    assert.is_true(began)
    assert.is_true(panel:view().modes_by_id[Mode.PARADISE_COIN].pending)
  end)

  it("超时后付费复活失败终态替换超时反馈且只消费一次", function()
    local player = join()
    local panel, nodes, applied = panel_for(player, Channel.REVIVE)
    assert.is_true(panel:begin_revive(Mode.KEEP_REVIVE, "unlisted"))
    send(player, Message.CHOOSE_REVIVE, "unlisted", { mode = Mode.KEEP_REVIVE })
    fake:advance_time(TIMEOUT_S)
    assert.are.equal("复活失败: 付款已超时", nodes.revive_feedback_text.Text)
    commodity.goods[goods_raw_id(Mode.KEEP_REVIVE)].IsForSale = false
    pay(player, goods_raw_id(Mode.KEEP_REVIVE))
    review("post_charge_invalid", "unlisted", Reason.NOT_FOR_SALE)
    assert.are.same({ true, true }, applied)
    assert.are.equal("复活失败: 商品未在售", nodes.revive_feedback_text.Text)
    assert.is_true(nodes.revive_mode_keep_revive_button.TouchEnabled)
    assert.is_false(panel:apply_receipt(receipt_at(Channel.REVIVE, 2)))
  end)

  it("旧购买失败终态保留更新请求的反馈", function()
    local player = join()
    local panel, nodes, applied = panel_for(player, Channel.SHOP)
    assert.is_true(panel:begin_purchase(Upgrade.SIZE, "old-size"))
    buy(player, "old-size", Upgrade.SIZE)
    fake:advance_time(TIMEOUT_S)
    ensure_waiting(player)
    commodity.goods[goods_raw_id(Upgrade.SPEED)].IsForSale = false
    assert.is_true(panel:begin_purchase(Upgrade.SPEED, "new-speed"))
    buy(player, "new-speed", Upgrade.SPEED)
    commodity.goods[goods_raw_id(Upgrade.SIZE)] = nil
    pay(player, goods_raw_id(Upgrade.SIZE))
    local receipt = receipt_at(Channel.SHOP, 3)
    assert.are.equal(Reason.NOT_FOUND, receipt.reason)
    assert.are.same({ true, true, true }, applied)
    assert.are.equal("购买失败: 商品未在售", nodes.revive_feedback_text.Text)
    assert.is_true(nodes.revive_shop_SIZE_button.TouchEnabled)
    assert.is_false(panel:apply_receipt(receipt))
  end)

  it("满级减时卡压缩倒计时归零后由服务端自动免费复活关闭面板", function()
    local product = Upgrade.REVIVE_TIME_CARD
    store.data[ACCOUNT].permanent_levels[product] = 11
    local player = join()
    local panel, nodes, applied = panel_for(player, Channel.SHOP)
    local before = assert(snapshot(player)).local_player.revive.remaining_ticks
    assert.is_true(before > 0)
    assert.is_true(panel:begin_purchase(product, "last-card"))
    buy(player, "last-card", product)
    assert.is_nil(nodes.revive_mode_free_button)
    pay(player, goods_raw_id(Upgrade.REVIVE_TIME_CARD))
    assert.are.same({ true }, applied)
    local receipt = receipt_at(Channel.SHOP, 1)
    assert.is_true(receipt.ok)
    assert.are.equal(12, receipt.level)
    assert.are.equal("12/12", nodes.revive_shop_REVIVE_TIME_CARD_level.Text)
    assert.is_false(nodes.revive_shop_REVIVE_TIME_CARD_button.TouchEnabled)
    assert.is_true(panel:view().visible)

    -- 推进越过保底 1 秒倒计时，服务端自动免费复活并随快照关闭复活面板。
    fake:advance_time(2)
    local snap = assert(snapshot(player))
    assert.is_nil(snap.local_player.revive)
    panel:Update(snap)
    assert.is_false(panel:view().visible)
    assert.is_false(nodes.revive_countdown_value.Visible)
  end)

  it("前序落盘让出跨截止窗口时不误判新单超时且守住互斥槽", function()
    local player = join()
    buy(player, "late-1", Upgrade.SIZE)
    assert.are.equal(1, #commodity.prompt_calls)
    fake:advance_time(TIMEOUT_S)
    ensure_waiting(player)
    local timeout = receipt_at(Channel.SHOP, 1)
    assert.are.equal("late-1", timeout.request_id)
    assert.are.equal(Reason.PURCHASE_TIMEOUT, timeout.reason)

    local update_async = store.UpdateAsync
    local yielded = false
    store.UpdateAsync = function(self, key, transform_fn)
      if not yielded then
        yielded = true
        coroutine.yield()
      end
      return update_async(self, key, transform_fn)
    end

    local late_pay = coroutine.create(function()
      pay(player, goods_raw_id(Upgrade.SIZE))
    end)
    assert(coroutine.resume(late_pay))
    assert.are.equal("suspended", coroutine.status(late_pay))

    buy(player, "active-2", Upgrade.SPEED)
    assert.are.equal(2, #commodity.prompt_calls)
    pay(player, goods_raw_id(Upgrade.SPEED))
    fake:advance_time(TIMEOUT_S)
    assert.are.equal(1, #fake:outbound(Channel.SHOP))

    buy(player, "third-3", Upgrade.MAGNET)
    assert.are.equal(2, #commodity.prompt_calls)
    local conflict = receipt_at(Channel.SHOP, 2)
    assert.are.equal("third-3", conflict.request_id)
    assert.is_false(conflict.ok)
    assert.are.equal(Reason.CONFLICT, conflict.reason)

    assert(coroutine.resume(late_pay))
    assert.are.equal("dead", coroutine.status(late_pay))

    local record = orders({ "late-1", "active-2" })
    assert.are.equal(1, record.permanent_levels[Upgrade.SIZE])
    assert.are.equal(1, record.permanent_levels[Upgrade.SPEED])
    assert.are.equal(4, #fake:outbound(Channel.SHOP))
    local first_ok = receipt_at(Channel.SHOP, 3)
    assert.are.equal("late-1", first_ok.request_id)
    assert.is_true(first_ok.ok)
    assert.are.equal(1, first_ok.level)
    local second_ok = receipt_at(Channel.SHOP, 4)
    assert.are.equal("active-2", second_ok.request_id)
    assert.is_true(second_ok.ok)
    assert.are.equal(1, second_ok.level)
  end)

  it("前序落盘让出期间付款先于开窗失败不发失败回执吞掉成功回执", function()
    local player = join()
    buy(player, "late-1", Upgrade.SIZE)
    fake:advance_time(TIMEOUT_S)
    ensure_waiting(player)
    assert.are.equal(1, #fake:outbound(Channel.SHOP))

    local update_async = store.UpdateAsync
    local yielded = false
    store.UpdateAsync = function(self, key, transform_fn)
      if not yielded then
        yielded = true
        coroutine.yield()
      end
      return update_async(self, key, transform_fn)
    end

    local late_pay = coroutine.create(function()
      pay(player, goods_raw_id(Upgrade.SIZE))
    end)
    assert(coroutine.resume(late_pay))
    assert.are.equal("suspended", coroutine.status(late_pay))

    commodity.on_prompt = function()
      coroutine.yield()
      error("面板返回异常", 0)
    end
    local prompting = coroutine.create(function()
      buy(player, "active-2", Upgrade.SPEED)
    end)
    assert(coroutine.resume(prompting))
    assert.are.equal("suspended", coroutine.status(prompting))

    pay(player, goods_raw_id(Upgrade.SPEED))
    assert(coroutine.resume(prompting))
    assert.are.equal("dead", coroutine.status(prompting))
    assert.are.equal(1, #fake:outbound(Channel.SHOP))

    assert(coroutine.resume(late_pay))
    assert.are.equal("dead", coroutine.status(late_pay))

    local record = orders({ "late-1", "active-2" })
    assert.are.equal(1, record.permanent_levels[Upgrade.SIZE])
    assert.are.equal(1, record.permanent_levels[Upgrade.SPEED])
    assert.are.equal(3, #fake:outbound(Channel.SHOP))
    local first_ok = receipt_at(Channel.SHOP, 2)
    assert.are.equal("late-1", first_ok.request_id)
    assert.is_true(first_ok.ok)
    local second_ok = receipt_at(Channel.SHOP, 3)
    assert.are.equal("active-2", second_ok.request_id)
    assert.is_true(second_ok.ok)
  end)

  it("同一次阵亡发起的付费复活付款正常生效并更新活跃实体", function()
    local player = join()
    local first_waiting = assert(snapshot(player))
    assert.is_not_nil(first_waiting.local_player.revive)
    local first_entity_id = first_waiting.local_player.entity_id
    assert.are.equal(0, first_waiting.local_player.session_revive_count)

    send(player, Message.CHOOSE_REVIVE, "same-death-keep", { mode = Mode.KEEP_REVIVE })
    assert.are.equal(1, #commodity.prompt_calls)
    pay(player, goods_raw_id(Mode.KEEP_REVIVE))

    assert.are.equal(1, #fake:outbound(Channel.REVIVE))
    local receipt, recipient = receipt_at(Channel.REVIVE, 1)
    assert.are.equal(player, recipient)
    assert.are.equal("same-death-keep", receipt.request_id)
    assert.is_true(receipt.ok)
    assert.are.equal(Mode.KEEP_REVIVE, receipt.mode)
    assert.are_not.equal(first_entity_id, receipt.entity_id)
    assert.are.same({}, Host.get_account_errors().purchase)

    fake:advance_time(SNAPSHOT_STEP_S)
    local live = assert(snapshot(player))
    assert.is_nil(live.local_player.revive)
    assert.are.equal(receipt.entity_id, live.local_player.entity_id)
    assert.are.equal(1, live.local_player.session_revive_count)
  end)

  it("旧付款在玩家复活并再次阵亡后到达时识别世代不匹配并保留第二次复活等待", function()
    local player = join()
    local first_waiting = assert(snapshot(player))
    assert.is_not_nil(first_waiting.local_player.revive)
    local first_entity_id = first_waiting.local_player.entity_id
    local first_total = first_waiting.local_player.revive.total_ticks

    -- 第一次阵亡发起付费复活但不立即完成付款。
    send(player, Message.CHOOSE_REVIVE, "stale-death-keep", { mode = Mode.KEEP_REVIVE })
    assert.are.equal(1, #commodity.prompt_calls)

    -- 推进至免费复活倒计时归零自动复活，获得新世代蛇体（仍在 15 秒宽限期内）。
    for _ = 1, 50 do
      fake:advance_time(SNAPSHOT_STEP_S)
      local current = snapshot(player)
      if current ~= nil and current.local_player ~= nil and current.local_player.revive == nil then
        break
      end
    end
    local live = assert(snapshot(player))
    assert.is_nil(live.local_player.revive)
    assert.are.equal(1, live.local_player.session_revive_count)
    local second_entity_id = live.local_player.entity_id
    assert.are_not.equal(first_entity_id, second_entity_id)

    -- 再次阵亡进入第二次 ReviveWaiting，旧蛇实体已切换为第二世代。
    local second_waiting = waiting(player)
    assert.is_not_nil(second_waiting.local_player.revive)
    assert.are.equal(second_entity_id, second_waiting.local_player.entity_id)
    assert.are.equal(1, second_waiting.local_player.session_revive_count)
    local second_total = second_waiting.local_player.revive.total_ticks
    assert.is_true(second_total > first_total)
    assert.is_true(second_waiting.local_player.revive.remaining_ticks > 0)

    -- 第一次阵亡的旧付款迟到完成：宿主必须识别死亡世代不匹配并进入人工复核。
    pay(player, goods_raw_id(Mode.KEEP_REVIVE))
    review("post_charge_invalid", "stale-death-keep", Reason.INVALID_STATE)
    assert.are.equal(1, #fake:outbound(Channel.REVIVE))
    local stale_receipt = receipt_at(Channel.REVIVE, 1)
    assert.are.equal("stale-death-keep", stale_receipt.request_id)
    assert.is_false(stale_receipt.ok)
    assert.are.equal(Reason.INVALID_STATE, stale_receipt.reason)

    -- 第二次 ReviveWaiting 不受影响，仍保持等待态且后续可正常完成新付费复活。
    fake:advance_time(SNAPSHOT_STEP_S)
    local after_stale = assert(snapshot(player))
    assert.is_not_nil(after_stale.local_player.revive)
    assert.are.equal(second_entity_id, after_stale.local_player.entity_id)
    assert.are.equal(1, after_stale.local_player.session_revive_count)
    assert.are.equal(second_total, after_stale.local_player.revive.total_ticks)
    assert.is_true(after_stale.local_player.revive.remaining_ticks > 0)

    send(player, Message.CHOOSE_REVIVE, "second-death-paradise", { mode = Mode.PARADISE_COIN })
    assert.are.equal(2, #commodity.prompt_calls)
    pay(player, goods_raw_id(Mode.PARADISE_COIN))
    assert.are.equal(2, #fake:outbound(Channel.REVIVE))
    local second_receipt = receipt_at(Channel.REVIVE, 2)
    assert.are.equal("second-death-paradise", second_receipt.request_id)
    assert.is_true(second_receipt.ok)
    assert.are_not.equal(second_entity_id, second_receipt.entity_id)

    fake:advance_time(SNAPSHOT_STEP_S)
    local revived_again = assert(snapshot(player))
    assert.is_nil(revived_again.local_player.revive)
    assert.are.equal(second_receipt.entity_id, revived_again.local_player.entity_id)
    assert.are.equal(2, revived_again.local_player.session_revive_count)
  end)
end)
