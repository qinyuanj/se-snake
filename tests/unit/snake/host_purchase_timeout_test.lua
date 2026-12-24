local FakeHost = require("tests.support.fake_host")
local HostTestHelpers = require("tests.support.host_test_helpers")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local ServerApp = require("server.gate.api")
local PersistenceHelpers = require("tests.support.persistence_helpers")

local Config = Kernel.Config
local Formulas = Kernel.Formulas
local DevConfig = Kernel.DevConfig
local FIXED_STEP_S = 1 / Config.TICK_RATE
local SNAPSHOT_STEP_S = FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS
local make_account_record = HostTestHelpers.make_account_record
local send_command = PersistenceHelpers.send_command
local send_command_as = PersistenceHelpers.send_command_as
local spawn_board_player = PersistenceHelpers.spawn_board_player
local latest_snapshot_for = PersistenceHelpers.latest_snapshot_for
local has_purchase_error = PersistenceHelpers.has_purchase_error
local wait_until_revive_waiting = PersistenceHelpers.wait_until_revive_waiting

describe("server.gate Host 购买超时补发与持久化异常恢复", function()
  local fake
  local close_tasks
  local original_gm_enabled

  before_each(function()
    close_tasks = nil
    original_gm_enabled = DevConfig.GM_ENABLED
    DevConfig.GM_ENABLED = true
    fake = FakeHost.new()
    fake:install()
  end)

  after_each(function()
    ServerApp.Host.dispose()
    DevConfig.GM_ENABLED = original_gm_enabled
    if close_tasks ~= nil then
      close_tasks()
    end
    fake:uninstall()
  end)

  local function spawn_waiting_player(gold_beans, paradise_coins)
    local account_store = fake:account_store()
    account_store.data["acc-1"] = make_account_record(gold_beans, paradise_coins, nil, 2, 0)
    assert.is_true(ServerApp.Host.mount())
    local player = fake:make_player("acc-1")
    fake:set_player(player)
    fake:add_player(player)
    assert.are.equal("loaded", ServerApp.Host.get_account_status("acc-1"))

    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "paid-rev-enter",
    }))
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
      request_id = "paid-rev-color",
      color_index = 3,
    }))
    wait_until_revive_waiting(fake, player)
    return account_store, player
  end

  local function run_paid_revive_reload_retry_case(mode, field, tag)
    local init_beans = field == "gold_beans" and Config.REVIVE.KEEP_REVIVE_PRICE_GOLD_BEANS or 0
    local init_coins = field == "paradise_coins" and Config.REVIVE.PARADISE_COIN_REVIVE_PRICE or 0
    local account_store = fake:account_store()
    local revives_store = fake:ordered_store("snake_revives")
    account_store.data["acc-1"] = make_account_record(init_beans, init_coins, nil, 0, 0)

    local revive_results = {}
    fake:remote(Protocol.CHANNELS.REVIVE).OnClientEvent:Connect(function(envelope)
      local msg = assert(Protocol.decode_payload(envelope))
      if msg.type == Protocol.MESSAGE_TYPES.REVIVE_RESULT then
        revive_results[#revive_results + 1] = msg
      end
    end)

    assert.is_true(ServerApp.Host.mount())
    local player = fake:make_player("acc-1")
    fake:set_player(player)
    fake:add_player(player)
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = tag .. "-enter",
    }))
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
      request_id = tag .. "-color",
      color_index = 1,
    }))
    wait_until_revive_waiting(fake, player)

    account_store.update_failures = 4
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 3, {
      request_id = tag .. "-revive-1",
      mode = mode,
    }))
    fake.commodity_service:complete_purchase(mode == Protocol.REVIVE_MODES.KEEP_REVIVE and "ayx0WlBQdmOAyYWG" or "ayx0W1BQdmOAyYWH", 1, player)
    fake:advance_time(SNAPSHOT_STEP_S)
    assert.are.equal(1, #revive_results)
    assert.is_true(revive_results[1].ok)
    assert.are.equal(init_beans, account_store.data["acc-1"].gold_beans)
    assert.are.equal(init_coins, account_store.data["acc-1"].paradise_coins)
    local snap1 = assert(latest_snapshot_for(fake, player))
    assert.are.equal(account_store.data["acc-1"][field], snap1.local_player[field])
    assert.are.equal(1, snap1.local_player.lifetime_revive_count)

    account_store.update_failures = 0
    assert.is_true(ServerApp.Host.load_account(player))
    fake:advance_time(SNAPSHOT_STEP_S)
    local snap_loaded = assert(latest_snapshot_for(fake, player))
    assert.are.equal(account_store.data["acc-1"][field], snap_loaded.local_player[field])
    assert.are.equal(1, snap_loaded.local_player.lifetime_revive_count,
      "load_account 重载时不得回退核心已生效但待补写的累计复活次数")

    local retry_ok, retry_err = ServerApp.Host.retry_pending_leaderboards()
    assert.is_true(retry_ok, tostring(retry_err))
    fake:advance_time(SNAPSHOT_STEP_S)
    assert.are.equal(field == "gold_beans" and init_beans or init_coins, account_store.data["acc-1"][field])
    assert.are.equal(1, account_store.data["acc-1"].lifetime_revive_count)
    assert.are.equal(1, revives_store.data["acc-1"])
    local snap_retry = assert(latest_snapshot_for(fake, player))
    assert.are.equal(account_store.data["acc-1"][field], snap_retry.local_player[field])
    assert.are.equal(1, snap_retry.local_player.lifetime_revive_count)

    wait_until_revive_waiting(fake, player)
    local snap_wait2 = assert(latest_snapshot_for(fake, player))
    local modes = snap_wait2.local_player.revive.available_modes
    assert.are.equal(3, #modes)
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 4, {
      request_id = tag .. "-revive-2",
      mode = mode,
    }))
    fake:advance_time(SNAPSHOT_STEP_S)
    assert.are.equal(field == "gold_beans" and init_beans or init_coins, account_store.data["acc-1"][field])
    assert.are.equal(1, account_store.data["acc-1"].lifetime_revive_count,
      "未收到新的付款回调不得再次复活")
    assert.are.equal(1, revives_store.data["acc-1"])
  end

  it("加载失败阻止写回并保留重试入口，持久化失败经 retry_pending_purchase 补完", function()
    local body_price = Config.PERMANENT_UPGRADES.SNAKE_BODY.PRICE_GOLD_BEANS
    local account_store = fake:account_store()
    account_store.data["acc-1"] = make_account_record(body_price * 2, 100, {
      SNAKE_BODY = 0,
      SPEED = 0,
      SIZE = 0,
      MAGNET = 0,
      REVIVE_TIME_CARD = 0,
    }, 0, 0)
    account_store.get_failures = 10

    local receipts = {}
    fake:remote(Protocol.CHANNELS.SHOP).OnClientEvent:Connect(function(wire)
      receipts[#receipts + 1] = assert(Protocol.decode(wire))
    end)

    assert.is_true(ServerApp.Host.mount())
    local player = { UserId = "acc-1" }
    fake:set_player(player)

    local load_ok = ServerApp.Host.load_account(player)
    assert.is_false(load_ok)
    assert.are.equal("load_failed", ServerApp.Host.get_account_status("acc-1"))
    assert.is_true(#ServerApp.Host.get_account_errors().persistence >= 1)

    account_store.get_failures = 0
    assert.is_true(ServerApp.Host.load_account(player))
    assert.are.equal("loaded", ServerApp.Host.get_account_status("acc-1"))

    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "retry-enter-1",
    }))
    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
      request_id = "retry-color-1",
      color_index = 3,
    }))
    wait_until_revive_waiting(fake, player)

    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 3, {
      request_id = "retry-buy-1",
      product = Protocol.UPGRADES.SNAKE_BODY,
    }))
    account_store.update_failures = 10
    fake.commodity_service:complete_purchase("ayx0SFBQdmOAyYV8", 1, player)
    assert.are.equal(0, #receipts)
    assert.are.equal(0, account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    assert.is_true(#ServerApp.Host.get_account_errors().purchase >= 1)
    assert.is_true(has_purchase_error("persist", "retry-buy-1"))

    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 4, {
      request_id = "retry-buy-speed",
      product = Protocol.UPGRADES.SPEED,
    }))
    assert.are.equal(2, #fake.commodity_service.prompt_calls)
    assert.are.equal(0, #receipts)

    account_store.update_failures = 0
    assert.is_true(ServerApp.Host.retry_pending_purchase("acc-1"))
    assert.are.equal(1, #receipts)
    assert.is_true(receipts[1].ok)
    assert.are.equal("retry-buy-1", receipts[1].request_id)
    fake.commodity_service:complete_purchase("ayx0SVBQdmOAyYV9", 1, player)
    assert.are.equal(2, #receipts)
    assert.is_true(receipts[2].ok)
    assert.are.equal(1, account_store.data["acc-1"].permanent_levels.SPEED)
    assert.are.equal(1, account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    assert.are.equal(body_price * 2, account_store.data["acc-1"].gold_beans)
  end)

  it("购买落盘后超时且玩家仍具复活资格时，retry_pending_purchase 幂等补完只扣一次并发唯一成功回执", function()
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

    assert.is_true(ServerApp.Host.mount())
    local player = fake:make_player("acc-1")
    fake:set_player(player)
    fake:add_player(player)
    assert.are.equal("loaded", ServerApp.Host.get_account_status("acc-1"))

    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "host-positive-enter-1",
    }))
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
      request_id = "host-positive-color-1",
      color_index = 2,
    }))
    wait_until_revive_waiting(fake, player)

    local request_id = "host-timeout-positive-1"
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 3, {
      request_id = request_id,
      product = Protocol.UPGRADES.SNAKE_BODY,
    }))
    assert.are.equal(1, #fake.commodity_service.prompt_calls)
    assert.are.equal(0, #receipts)

    -- Host 默认共 4 次尝试：前 3 次写前失败，第 4 次落盘后超时，玩家全程未复活。
    account_store.update_failures = 3
    account_store.update_failures_after_write = 1
    fake.commodity_service:complete_purchase("ayx0SFBQdmOAyYV8", 1, player)
    assert.are.equal(initial_balance, account_store.data["acc-1"].gold_beans)
    assert.are.equal(1, account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    assert.is_not_nil(account_store.data["acc-1"].processed_requests[request_id])
    assert.are.equal(0, #receipts)

    fake:advance_time(SNAPSHOT_STEP_S)
    local failed_snap = assert(latest_snapshot_for(fake, player))
    assert.is_not_nil(failed_snap.local_player)
    assert.is_not_nil(failed_snap.local_player.revive)
    assert.are.equal(1, #failed_snap.revive_waiting)
    assert.are.equal(initial_balance, failed_snap.local_player.gold_beans)
    assert.are.equal(0, failed_snap.local_player.upgrades.SNAKE_BODY)
    assert.are.equal(1, #fake.commodity_service.prompt_calls)

    local retry_ok, retry_status = ServerApp.Host.retry_pending_purchase("acc-1")
    assert.is_true(retry_ok)
    assert.are.equal("completed", retry_status)
    assert.are.equal(initial_balance, account_store.data["acc-1"].gold_beans)
    assert.are.equal(1, account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    assert.are.equal(1, #fake.commodity_service.prompt_calls)
    assert.are.equal(1, #receipts)
    assert.is_true(receipts[1].ok)
    assert.are.equal(request_id, receipts[1].request_id)
    assert.are.equal(1, receipts[1].level)
    assert.are.equal(body_price, receipts[1].cost)
    assert.are.equal(0, receipts[1].balance)

    fake:advance_time(SNAPSHOT_STEP_S)
    local completed_snap = assert(latest_snapshot_for(fake, player))
    assert.are.equal(initial_balance, completed_snap.local_player.gold_beans)
    assert.are.equal(1, completed_snap.local_player.upgrades.SNAKE_BODY)
    assert.is_not_nil(completed_snap.local_player.revive)
    assert.are.equal(1, #completed_snap.revive_waiting)

    -- 补完一次后 pending 已清除，不可再次补完或重复回执。
    local again_ok, again_err = ServerApp.Host.retry_pending_purchase("acc-1")
    assert.is_false(again_ok)
    assert.are.equal("no_pending_purchase", again_err)
    assert.are.equal(1, #receipts)
    assert.are.equal(1, account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    assert.are.equal(initial_balance, account_store.data["acc-1"].gold_beans)
    local order_count = 0
    for i = 1, #account_store.data["acc-1"].processed_request_order do
      if account_store.data["acc-1"].processed_request_order[i] == request_id then
        order_count = order_count + 1
      end
    end
    assert.are.equal(1, order_count)
  end)

  it("101个账号超时首发全部失败后完整补发一次", function()
    assert.is_true(ServerApp.Host.mount())
    local players, requests = {}, {}
    local account_store = fake:account_store()
    for index = 1, 101 do
      local account_id = ("timeout-%03d"):format(index)
      local player = fake:make_player(account_id)
      players[index] = player
      requests[account_id] = player
      account_store.data[account_id] = make_account_record(0, 0, nil, 2, 0)
      account_store.data[account_id].permanent_levels.SPEED = Config.PERMANENT_UPGRADES.SPEED.MAX_LEVELS
      spawn_board_player(fake, player)
    end
    wait_until_revive_waiting(fake, players)
    local shop = fake:remote(Protocol.CHANNELS.SHOP)
    local fire_client = shop.FireClient
    local attempts = {}
    shop.FireClient = function(_, player, payload)
      local receipt = assert(Protocol.decode_payload(payload))
      assert.are.equal(requests[receipt.account_id], player)
      assert.are.equal(Protocol.REJECTION_REASONS.PURCHASE_TIMEOUT, receipt.reason)
      attempts[receipt.account_id] = (attempts[receipt.account_id] or 0) + 1
      error("all timeout sends failed")
    end
    for index, player in ipairs(players) do
      send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 3, {
        request_id = ("timeout-%03d"):format(index), product = Protocol.UPGRADES.SIZE,
      }))
    end
    assert.are.equal(101, #fake.commodity_service.prompt_calls)
    local snapshot_remote = fake:remote(Protocol.CHANNELS.SNAPSHOT)
    local original_snapshot_fire = snapshot_remote.FireClient
    snapshot_remote.FireClient = function() end
    fake:advance_time(15.05)
    assert.are.equal(0, #fake:outbound(Protocol.CHANNELS.SHOP))
    for account_id in pairs(requests) do
      assert.are.equal(1, attempts[account_id])
    end
    shop.FireClient = fire_client
    fake:advance_time(1.1)
    snapshot_remote.FireClient = original_snapshot_fire
    local results = fake:outbound(Protocol.CHANNELS.SHOP)
    assert.are.equal(101, #results)
    local received = {}
    for _, outbound in ipairs(results) do
      local receipt = assert(Protocol.decode_payload(outbound.payload))
      assert.are.equal(requests[receipt.account_id], outbound.player)
      assert.are.equal(receipt.account_id, receipt.request_id)
      assert.are.equal(Protocol.REJECTION_REASONS.PURCHASE_TIMEOUT, receipt.reason)
      assert.is_false(receipt.ok)
      assert.is_nil(received[receipt.account_id])
      received[receipt.account_id] = true
    end
    for account_id in pairs(requests) do
      assert.is_true(received[account_id])
    end
  end)

  it("持久化无结果的复核错误留在账本并补发合法失败回执", function()
    local account_store, player = spawn_waiting_player(0, 0)
    local commodity = fake.commodity_service
    local shop = fake:remote(Protocol.CHANNELS.SHOP)
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 3, {
      request_id = "missing-persist-outcome", product = Protocol.UPGRADES.SIZE,
    }))
    assert.are.equal("ayx0SlBQdmOAyYV+", commodity.prompt_calls[1].raw_goods_id)
    local update_async = account_store.UpdateAsync
    account_store.UpdateAsync = function()
      return nil
    end
    local fire_client = shop.FireClient
    shop.FireClient = function()
      shop.FireClient = fire_client
      error("review send fault")
    end
    commodity:complete_purchase("ayx0SlBQdmOAyYV+", 1, player)
    account_store.UpdateAsync = update_async
    local errors = ServerApp.Host.get_account_errors().purchase
    assert.are.equal(2, #errors)
    assert.are.equal("persist", errors[1].stage)
    assert.are.equal("missing-persist-outcome", errors[1].request_id)
    assert.are.equal("missing_persist_outcome", errors[1].error)
    assert.are.equal("send_receipt", errors[2].stage)
    assert.matches("review send fault", errors[2].error, 1, true)
    assert.are.equal(0, #fake:outbound(Protocol.CHANNELS.SHOP))

    commodity:complete_purchase("ayx0SlBQdmOAyYV+", 1, player)
    commodity:complete_purchase("ayx0SlBQdmOAyYV+", 1, player)
    local results = fake:outbound(Protocol.CHANNELS.SHOP)
    assert.are.equal(1, #results)
    local receipt = assert(Protocol.decode_payload(results[1].payload))
    assert.are.equal("missing-persist-outcome", receipt.request_id)
    assert.are.equal(Protocol.UPGRADES.SIZE, receipt.product)
    assert.are.equal(Protocol.REJECTION_REASONS.INVALID_STATE, receipt.reason)
    assert.is_false(receipt.ok)
    assert.are.equal(0, account_store.data["acc-1"].permanent_levels.SIZE)
    assert.are.equal(0, #(account_store.data["acc-1"].processed_request_order or {}))
  end)

  it("回执发送抛错后释放购买槽且完成重放可补发一次", function()
    local account_store, player = spawn_waiting_player(0, 0)
    local commodity = fake.commodity_service
    local shop = fake:remote(Protocol.CHANNELS.SHOP)
    local fire_client = shop.FireClient
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 3, {
      request_id = "receipt-fault", product = Protocol.UPGRADES.SNAKE_BODY,
    }))
    assert.are.equal(1, #commodity.prompt_calls)
    shop.FireClient = function()
      error("receipt send fault")
    end
    local ok, err = pcall(commodity.complete_purchase, commodity, "ayx0SFBQdmOAyYV8", 1, player)
    shop.FireClient = fire_client
    assert.is_true(ok, tostring(err))
    assert.are.equal(1, account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    assert.are.equal(0, #fake:outbound(Protocol.CHANNELS.SHOP))

    local errors = ServerApp.Host.get_account_errors().purchase
    assert.are.equal(1, #errors)
    assert.are.equal("send_receipt", errors[1].stage)
    assert.are.equal("acc-1", errors[1].account_id)
    assert.are.equal("receipt-fault", errors[1].request_id)
    assert.are.equal(Protocol.UPGRADES.SNAKE_BODY, errors[1].product)
    assert.matches("receipt send fault", errors[1].error, 1, true)

    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 4, {
      request_id = "after-receipt-fault", product = Protocol.UPGRADES.SPEED,
    }))
    assert.are.equal(2, #commodity.prompt_calls)
    assert.are.equal("ayx0SVBQdmOAyYV9", commodity.prompt_calls[2].raw_goods_id)
    commodity:complete_purchase("ayx0SVBQdmOAyYV9", 1, player)
    commodity:complete_purchase("ayx0SFBQdmOAyYV8", 1, player)
    commodity:complete_purchase("ayx0SFBQdmOAyYV8", 1, player)
    local record = account_store.data["acc-1"]
    assert.are.equal(1, record.permanent_levels.SPEED)
    assert.are.equal(1, record.permanent_levels.SNAKE_BODY)
    assert.are.same({ "receipt-fault", "after-receipt-fault" }, record.processed_request_order)
    local receipts = fake:outbound(Protocol.CHANNELS.SHOP)
    assert.are.equal(2, #receipts)
    for index, request_id in ipairs({ "after-receipt-fault", "receipt-fault" }) do
      local receipt = assert(Protocol.decode_payload(receipts[index].payload))
      assert.are.equal(request_id, receipt.request_id)
      assert.is_true(receipt.ok)
    end
  end)

  it("R6持久化：乐园币复活写前失败后重载与补写保持计数", function()
    run_paid_revive_reload_retry_case(
      Protocol.REVIVE_MODES.PARADISE_COIN,
      "paradise_coins",
      "p1-coin"
    )
  end)

  it("R6持久化：保级复活写前失败后重载与补写保持计数", function()
    run_paid_revive_reload_retry_case(
      Protocol.REVIVE_MODES.KEEP_REVIVE,
      "gold_beans",
      "p1-keep"
    )
  end)

  it("R6持久化：购买落盘超时后重载已同步核心再 retry 不误回滚合法购买且只发成功回执", function()
    local body_price = Config.PERMANENT_UPGRADES.SNAKE_BODY.PRICE_GOLD_BEANS
    local account_store = fake:account_store()
    account_store.data["acc-1"] = make_account_record(body_price, 0, nil, 0, 0)
    local receipts = {}
    fake:remote(Protocol.CHANNELS.SHOP).OnClientEvent:Connect(function(wire)
      receipts[#receipts + 1] = assert(Protocol.decode(wire))
    end)

    assert.is_true(ServerApp.Host.mount())
    local player = fake:make_player("acc-1")
    fake:set_player(player)
    fake:add_player(player)
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "p2-enter",
    }))
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
      request_id = "p2-color",
      color_index = 2,
    }))
    wait_until_revive_waiting(fake, player)

    local request_id = "p2-load-retry-exact"
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 3, {
      request_id = request_id,
      product = Protocol.UPGRADES.SNAKE_BODY,
    }))
    account_store.update_failures = 3
    account_store.update_failures_after_write = 1
    fake.commodity_service:complete_purchase("ayx0SFBQdmOAyYV8", 1, player)
    assert.are.equal(0, #receipts)
    assert.are.equal(body_price, account_store.data["acc-1"].gold_beans)
    assert.are.equal(1, account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    assert.is_not_nil(account_store.data["acc-1"].processed_requests[request_id])

    assert.is_true(ServerApp.Host.load_account(player))
    fake:advance_time(SNAPSHOT_STEP_S)
    local snap_loaded = assert(latest_snapshot_for(fake, player))
    assert.are.equal(body_price, snap_loaded.local_player.gold_beans)
    assert.are.equal(1, snap_loaded.local_player.upgrades.SNAKE_BODY)

    local retry_ok, retry_status = ServerApp.Host.retry_pending_purchase("acc-1")
    assert.is_true(retry_ok, tostring(retry_status))
    assert.are.equal("completed", retry_status)
    assert.are.equal(body_price, account_store.data["acc-1"].gold_beans, "已落盘合法购买不得被误回滚")
    assert.are.equal(1, account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    assert.is_not_nil(account_store.data["acc-1"].processed_requests[request_id])
    assert.are.equal(1, #receipts)
    assert.is_true(receipts[1].ok)
    assert.are.equal(1, receipts[1].level)
    assert.are.equal(0, receipts[1].balance)
    assert.are.equal(body_price, receipts[1].cost)
    assert.are.equal(request_id, receipts[1].request_id)
    fake:advance_time(SNAPSHOT_STEP_S)
    local snap_after = assert(latest_snapshot_for(fake, player))
    assert.are.equal(body_price, snap_after.local_player.gold_beans)
    assert.are.equal(1, snap_after.local_player.upgrades.SNAKE_BODY)
    assert.is_false(has_purchase_error("apply_core", request_id))
    assert.is_false(has_purchase_error("apply_rollback", request_id))
  end)

  it("R6持久化：购买落盘超时重载后 retry 在核心已有该等级时不重复 apply 广播错误等级事件", function()
    local body_price = Config.PERMANENT_UPGRADES.SNAKE_BODY.PRICE_GOLD_BEANS
    local account_store = fake:account_store()
    account_store.data["acc-1"] = make_account_record(body_price * 2, 0, nil, 0, 0)
    local receipts = {}
    local purchase_events = {}
    fake:remote(Protocol.CHANNELS.SHOP).OnClientEvent:Connect(function(wire)
      receipts[#receipts + 1] = assert(Protocol.decode(wire))
    end)
    fake:remote(Protocol.CHANNELS.EVENT).OnClientEvent:Connect(function(envelope)
      local msg = assert(Protocol.decode_payload(envelope))
      if msg.type == Protocol.MESSAGE_TYPES.EVENT and type(msg.events) == "table" then
        for i = 1, #msg.events do
          if msg.events[i].event_type == Protocol.EVENT_TYPES.PURCHASE_RESULT then
            purchase_events[#purchase_events + 1] = msg.events[i]
          end
        end
      end
    end)

    assert.is_true(ServerApp.Host.mount())
    local player = fake:make_player("acc-1")
    fake:set_player(player)
    fake:add_player(player)
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "p2d-enter",
    }))
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
      request_id = "p2d-color",
      color_index = 2,
    }))
    wait_until_revive_waiting(fake, player)

    local request_id = "p2-load-retry-double"
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 3, {
      request_id = request_id,
      product = Protocol.UPGRADES.SNAKE_BODY,
    }))
    account_store.update_failures = 3
    account_store.update_failures_after_write = 1
    fake.commodity_service:complete_purchase("ayx0SFBQdmOAyYV8", 1, player)
    assert.is_true(ServerApp.Host.load_account(player))
    fake:advance_time(SNAPSHOT_STEP_S)

    local retry_ok, retry_status = ServerApp.Host.retry_pending_purchase("acc-1")
    assert.is_true(retry_ok, tostring(retry_status))
    assert.are.equal("completed", retry_status)
    fake:advance_time(SNAPSHOT_STEP_S)
    assert.are.equal(1, account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    assert.are.equal(body_price * 2, account_store.data["acc-1"].gold_beans)
    local snap_after = assert(latest_snapshot_for(fake, player))
    assert.are.equal(1, snap_after.local_player.upgrades.SNAKE_BODY)
    assert.are.equal(body_price * 2, snap_after.local_player.gold_beans)
    assert.are.equal(0, #purchase_events,
      "核心已通过 load_account 同步本次等级时不得再 apply_purchase 广播 level=2 的重复购买事件")
    assert.are.equal(1, #receipts)
    assert.is_true(receipts[1].ok)
    assert.are.equal(1, receipts[1].level)
  end)

  it("R6持久化：购买超时未同步核心时 retry 补发一次对应等级 PURCHASE_RESULT 事件", function()
    local body_price = Config.PERMANENT_UPGRADES.SNAKE_BODY.PRICE_GOLD_BEANS
    local account_store = fake:account_store()
    account_store.data["acc-1"] = make_account_record(body_price * 2, 0, nil, 0, 0)
    local receipts = {}
    local purchase_events = {}
    fake:remote(Protocol.CHANNELS.SHOP).OnClientEvent:Connect(function(wire)
      receipts[#receipts + 1] = assert(Protocol.decode(wire))
    end)
    fake:remote(Protocol.CHANNELS.EVENT).OnClientEvent:Connect(function(envelope)
      local msg = assert(Protocol.decode_payload(envelope))
      if msg.type == Protocol.MESSAGE_TYPES.EVENT and type(msg.events) == "table" then
        for i = 1, #msg.events do
          if msg.events[i].event_type == Protocol.EVENT_TYPES.PURCHASE_RESULT then
            purchase_events[#purchase_events + 1] = msg.events[i]
          end
        end
      end
    end)

    assert.is_true(ServerApp.Host.mount())
    local player = fake:make_player("acc-1")
    fake:set_player(player)
    fake:add_player(player)
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "p2-event-enter",
    }))
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
      request_id = "p2-event-color",
      color_index = 2,
    }))
    wait_until_revive_waiting(fake, player)

    local request_id = "p2-timeout-purchase-event"
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 3, {
      request_id = request_id,
      product = Protocol.UPGRADES.SNAKE_BODY,
    }))
    account_store.update_failures = 3
    account_store.update_failures_after_write = 1
    fake.commodity_service:complete_purchase("ayx0SFBQdmOAyYV8", 1, player)
    fake:advance_time(SNAPSHOT_STEP_S)
    assert.are.equal(0, #receipts)
    assert.are.equal(0, #purchase_events, "首次落盘超时未发货前不得产生 PURCHASE_RESULT 事件")

    local retry_ok, retry_status = ServerApp.Host.retry_pending_purchase("acc-1")
    assert.is_true(retry_ok, tostring(retry_status))
    assert.are.equal("completed", retry_status)
    fake:advance_time(SNAPSHOT_STEP_S)
    assert.are.equal(1, #receipts)
    assert.is_true(receipts[1].ok)
    assert.are.equal(1, #purchase_events, "未同步核心的已提交购买经 retry 发货须补发恰好一次 PURCHASE_RESULT")
    assert.are.equal(request_id, purchase_events[1].request_id)
    assert.is_true(purchase_events[1].ok)
    assert.are.equal(1, purchase_events[1].level)
    assert.are.equal(Protocol.UPGRADES.SNAKE_BODY, purchase_events[1].product)
    local snap_after = assert(latest_snapshot_for(fake, player))
    assert.are.equal(1, snap_after.local_player.upgrades.SNAKE_BODY)
    assert.are.equal(body_price * 2, snap_after.local_player.gold_beans)

    fake:advance_time(SNAPSHOT_STEP_S)
    assert.are.equal(1, #purchase_events, "后续帧不得重发同一 request_id 的 PURCHASE_RESULT")
  end)

  it("减时卡落盘超时经 load_account 同步后 retry 的核心倒计时与成功回执一致", function()
    local card_price = Config.PERMANENT_UPGRADES.REVIVE_TIME_CARD.PRICE_GOLD_BEANS
    local account_store = fake:account_store()
    account_store.data["acc-1"] = make_account_record(card_price * 2, 0, nil, 0, 0)
    local receipts = {}
    fake:remote(Protocol.CHANNELS.SHOP).OnClientEvent:Connect(function(wire)
      receipts[#receipts + 1] = assert(Protocol.decode(wire))
    end)

    assert.is_true(ServerApp.Host.mount())
    local player = fake:make_player("acc-1")
    fake:set_player(player)
    fake:add_player(player)
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "tc-enter",
    }))
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
      request_id = "tc-color",
      color_index = 2,
    }))
    wait_until_revive_waiting(fake, player)

    local request_id = "p2-time-card-load-retry"
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 3, {
      request_id = request_id,
      product = Protocol.UPGRADES.REVIVE_TIME_CARD,
    }))
    account_store.update_failures = 3
    account_store.update_failures_after_write = 1
    fake.commodity_service:complete_purchase("ayx0TFBQdmOAyYWA", 1, player)
    assert.are.equal(0, #receipts)
    assert.are.equal(1, account_store.data["acc-1"].permanent_levels.REVIVE_TIME_CARD)

    assert.is_true(ServerApp.Host.load_account(player))
    fake:advance_time(SNAPSHOT_STEP_S * 3)
    local snap_loaded = assert(latest_snapshot_for(fake, player))
    local expected_total = Formulas.reviveWaitTicks(0, 1)
    assert.are.equal(1, snap_loaded.local_player.upgrades.REVIVE_TIME_CARD)
    assert.are.equal(expected_total, snap_loaded.local_player.revive.total_ticks,
      "load_account 同步减时卡等级后，核心当前复活总时长必须同步按新公式重算")
    assert.are.equal(expected_total, snap_loaded.revive_waiting[1].total_ticks)
    assert.is_true(snap_loaded.local_player.revive.remaining_ticks > 0)

    local retry_ok, retry_status = ServerApp.Host.retry_pending_purchase("acc-1")
    assert.is_true(retry_ok, tostring(retry_status))
    assert.are.equal("completed", retry_status)
    assert.are.equal(1, #receipts)
    assert.is_true(receipts[1].ok)
    assert.are.equal(Protocol.UPGRADES.REVIVE_TIME_CARD, receipts[1].product)
    assert.are.equal(snap_loaded.local_player.revive.remaining_ticks, receipts[1].revive_remaining_ticks,
      "already_in_core 补发回执的剩余秒数必须取自核心当前剩余，不能拿旧 quote 硬减 150 拍")
  end)

end)
