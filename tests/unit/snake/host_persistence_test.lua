local FakeHost = require("tests.support.fake_host")
local HostTestHelpers = require("tests.support.host_test_helpers")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local ServerApp = require("server.gate.api")
local GateHarness = require("tests.support.server_gate_harness")

local Config = Kernel.Config
local FIXED_STEP_S = 1 / Config.TICK_RATE
local SNAPSHOT_STEP_S = FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS
local WALL_COLLISION_MARGIN_S = 10

local make_account_record = HostTestHelpers.make_account_record
local find_snake_by_account = HostTestHelpers.find_snake_by_account

local function send_command(fake, message)
  local wire = assert(Protocol.encode(message))
  fake:remote(Protocol.CHANNELS.COMMAND):FireServer(wire)
end

local function send_command_as(fake, player, message)
  HostTestHelpers.send_command_as(fake, player, message)
end

local function latest_snapshot_for(fake, player)
  return HostTestHelpers.latest_snapshot_for(fake, player, { include_broadcast = true })
end

local function has_purchase_error(stage, request_id)
  for _, entry in ipairs(ServerApp.Host.get_account_errors().purchase) do
    if entry.stage == stage and (request_id == nil or entry.request_id == request_id) then
      return true
    end
  end
  return false
end

local function wait_until_revive_waiting(fake, players)
  local targets = type(players) == "table" and players[1] ~= nil and players or { players }
  local max_wait_ticks = math.ceil(
    (Config.ARENA.WIDTH_M / Config.MOVEMENT.BASE_SPEED_MPS + WALL_COLLISION_MARGIN_S) * Config.TICK_RATE
  )
  local max_wait_rounds = math.ceil(max_wait_ticks / Protocol.SNAPSHOT.INTERVAL_TICKS)
  for _ = 1, max_wait_rounds do
    fake:advance_time(SNAPSHOT_STEP_S)
    local all_waiting = true
    for player_index = 1, #targets do
      local snap = latest_snapshot_for(fake, targets[player_index])
      if snap == nil or snap.local_player == nil or snap.local_player.revive == nil then
        all_waiting = false
        break
      end
    end
    if all_waiting then
      break
    end
  end
  for player_index = 1, #targets do
    local snap = latest_snapshot_for(fake, targets[player_index])
    assert.is_not_nil(snap)
    assert.is_not_nil(snap.local_player)
    assert.is_not_nil(snap.local_player.revive)
    assert.are.equal(#targets, #snap.revive_waiting)
  end
end

local function steer_towards(fake, player, seq, from_x, from_y, target_x, target_y)
  local dx = target_x - from_x
  local dy = target_y - from_y
  local dist = math.sqrt(dx * dx + dy * dy)
  if dist <= 1e-6 then
    return seq
  end
  send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.DIRECTION_INPUT, seq, {
    direction_x = dx / dist,
    direction_y = dy / dist,
  }))
  return seq + 1
end

local function install_deferred_task_queue(fake)
  local base_spawn = fake.task_service.Spawn
  local deferred = false
  local queue = {}
  fake.task_service.Spawn = function(service, fn)
    if not deferred then
      return base_spawn(service, fn)
    end
    queue[#queue + 1] = fn
    return true
  end
  return {
    pause = function()
      deferred = true
    end,
    resume = function()
      deferred = false
    end,
    pending_count = function()
      return #queue
    end,
    flush = function()
      local prev = deferred
      deferred = false
      local executed = 0
      while #queue > 0 do
        local fn = table.remove(queue, 1)
        base_spawn(fake.task_service, fn)
        executed = executed + 1
      end
      deferred = prev
      return executed
    end,
  }
end

describe("server.gate Host 持久化与商业化集成", function()
  local fake

  before_each(function()
    fake = FakeHost.new()
    fake:install()
  end)

  after_each(function()
    ServerApp.Host.dispose()
    fake:uninstall()
  end)

  it("经 FakeHost 完整打通 校验→面板扣费→持久化成功→回执 与 request_id 幂等", function()
    local body_price = Config.PERMANENT_UPGRADES.SNAKE_BODY.PRICE_GOLD_BEANS
    local account_store = fake:account_store()
    account_store.data["acc-1"] = make_account_record(body_price * 2, 100, {
      SNAKE_BODY = 1,
      SPEED = 0,
      SIZE = 0,
      MAGNET = 0,
      REVIVE_TIME_CARD = 0,
    }, 3, 4)

    local receipts = {}
    fake:remote(Protocol.CHANNELS.SHOP).OnClientEvent:Connect(function(wire)
      receipts[#receipts + 1] = assert(Protocol.decode(wire))
    end)

    assert.is_true(ServerApp.Host.mount())
    local player = { UserId = "acc-1" }
    fake:set_player(player)
    assert.is_true(ServerApp.Host.load_account(player))
    assert.are.equal("loaded", ServerApp.Host.get_account_status("acc-1"))

    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "host-enter-1",
    }))
    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
      request_id = "host-color-1",
      color_index = 2,
    }))
    fake:advance_time(SNAPSHOT_STEP_S)

    -- 玩家先存活时购买，必须校验失败且不唤起平台面板。
    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 3, {
      request_id = "host-buy-alive",
      product = Protocol.UPGRADES.SNAKE_BODY,
    }))
    assert.are.equal(0, #fake.commodity_service.prompt_calls)
    assert.are.equal(1, #receipts)
    assert.is_false(receipts[1].ok)
    assert.are.equal(Protocol.REJECTION_REASONS.INVALID_STATE, receipts[1].reason)

    -- 推进直至撞墙阵亡进入复活等待态（含 3 秒出生保护）。
    local max_wait_ticks = math.ceil((Config.ARENA.WIDTH_M / Config.MOVEMENT.BASE_SPEED_MPS + 10) * Config.TICK_RATE)
    local max_wait_rounds = math.ceil(max_wait_ticks / Protocol.SNAPSHOT.INTERVAL_TICKS)
    for _ = 1, max_wait_rounds do
      fake:advance_time(SNAPSHOT_STEP_S)
      local out = fake:outbound(Protocol.CHANNELS.SNAPSHOT)
      local snap = assert(Protocol.decode(out[#out].payload))
      if #snap.revive_waiting == 1 then
        break
      end
    end
    local snapshots = fake:outbound(Protocol.CHANNELS.SNAPSHOT)
    local dead_snap = assert(Protocol.decode(snapshots[#snapshots].payload))
    assert.are.equal(1, #dead_snap.revive_waiting)

    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 4, {
      request_id = "host-buy-1",
      product = Protocol.UPGRADES.SNAKE_BODY,
    }))
    assert.are.equal(1, #fake.commodity_service.prompt_calls)
    assert.are.equal("snake_body", fake.commodity_service.prompt_calls[1].raw_goods_id)
    assert.are.equal(1, #receipts)

    -- 待支付期间相同 request_id 重发不重复弹面板或回执。
    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 45, {
      request_id = "host-buy-1",
      product = Protocol.UPGRADES.SNAKE_BODY,
    }))
    assert.are.equal(1, #fake.commodity_service.prompt_calls)
    assert.are.equal(1, #receipts)

    -- 串单商品完成通知按 goods_mismatch 拒绝，不发货也不破坏原待支付订单。
    fake.commodity_service:complete_purchase("wrong-goods-id", 1, player)
    assert.are.equal(1, #receipts)
    assert.are.equal(1, account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    assert.is_true(has_purchase_error("goods_mismatch", "host-buy-1"))

    fake.commodity_service:complete_purchase("snake_body", 1, player)
    assert.are.equal(2, #receipts)
    assert.are.equal(Protocol.MESSAGE_TYPES.PURCHASE_RESULT, receipts[2].type)
    assert.are.equal(Protocol.CHANNELS.SHOP, receipts[2].channel)
    assert.is_true(receipts[2].ok)
    assert.are.equal(2, receipts[2].level)
    assert.are.equal(body_price, receipts[2].balance)
    assert.are.equal(2, account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    assert.are.equal(body_price, account_store.data["acc-1"].gold_beans)

    -- 完成后的陈旧完成事件被忽略，不重复发货或回执。
    fake.commodity_service:complete_purchase("snake_body", 1, player)
    assert.are.equal(2, #receipts)
    assert.are.equal(2, account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    assert.are.equal(body_price, account_store.data["acc-1"].gold_beans)
    assert.is_true(has_purchase_error("unexpected_completion"))

    -- 重复 request_id 幂等，不重复弹面板、不重复扣费、不重复回执。
    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 5, {
      request_id = "host-buy-1",
      product = Protocol.UPGRADES.SNAKE_BODY,
    }))
    assert.are.equal(1, #fake.commodity_service.prompt_calls)
    assert.are.equal(2, #receipts)
  end)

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
    local max_wait_ticks = math.ceil((Config.ARENA.WIDTH_M / Config.MOVEMENT.BASE_SPEED_MPS + 10) * Config.TICK_RATE)
    local max_wait_rounds = math.ceil(max_wait_ticks / Protocol.SNAPSHOT.INTERVAL_TICKS)
    for _ = 1, max_wait_rounds do
      fake:advance_time(SNAPSHOT_STEP_S)
      local out = fake:outbound(Protocol.CHANNELS.SNAPSHOT)
      local snap = assert(Protocol.decode(out[#out].payload))
      if #snap.revive_waiting == 1 then
        break
      end
    end

    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 3, {
      request_id = "retry-buy-1",
      product = Protocol.UPGRADES.SNAKE_BODY,
    }))
    account_store.update_failures = 10
    fake.commodity_service:complete_purchase("snake_body", 1, player)
    assert.are.equal(0, #receipts)
    assert.are.equal(0, account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    assert.is_true(#ServerApp.Host.get_account_errors().purchase >= 1)
    assert.is_true(has_purchase_error("persist", "retry-buy-1"))

    -- 持久化失败未决期间其他商品请求被串行门控拦截并收到失败回执，不再次弹面板。
    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 4, {
      request_id = "retry-buy-conflict",
      product = Protocol.UPGRADES.SPEED,
    }))
    assert.are.equal(1, #fake.commodity_service.prompt_calls)
    assert.are.equal(1, #receipts)
    assert.is_false(receipts[1].ok)
    assert.are.equal(Protocol.REJECTION_REASONS.CONFLICT, receipts[1].reason)

    account_store.update_failures = 0
    assert.is_true(ServerApp.Host.retry_pending_purchase("acc-1"))
    assert.are.equal(2, #receipts)
    assert.is_true(receipts[2].ok)
    assert.are.equal("retry-buy-1", receipts[2].request_id)
    assert.are.equal(1, account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    assert.are.equal(body_price, account_store.data["acc-1"].gold_beans)
  end)

  it("真人复活事件经宿主更新账号 DataStore 与 OrderedDataStore 复活榜", function()
    local account_store = fake:account_store()
    local revives_store = fake:ordered_store("snake_revives")
    account_store.data["acc-1"] = make_account_record(0, Config.REVIVE.PARADISE_COIN_REVIVE_PRICE, {
      SNAKE_BODY = 0,
      SPEED = 0,
      SIZE = 0,
      MAGNET = 0,
      REVIVE_TIME_CARD = 0,
    }, 2, 0)

    assert.is_true(ServerApp.Host.mount())
    local player = { UserId = "acc-1" }
    fake:set_player(player)
    assert.is_true(ServerApp.Host.load_account(player))

    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "rev-enter-1",
    }))
    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
      request_id = "rev-color-1",
      color_index = 1,
    }))
    local max_wait_ticks = math.ceil((Config.ARENA.WIDTH_M / Config.MOVEMENT.BASE_SPEED_MPS + 10) * Config.TICK_RATE)
    local max_wait_rounds = math.ceil(max_wait_ticks / Protocol.SNAPSHOT.INTERVAL_TICKS)
    for _ = 1, max_wait_rounds do
      fake:advance_time(SNAPSHOT_STEP_S)
      local out = fake:outbound(Protocol.CHANNELS.SNAPSHOT)
      local snap = assert(Protocol.decode(out[#out].payload))
      if #snap.revive_waiting == 1 then
        break
      end
    end

    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 3, {
      request_id = "rev-paradise-1",
      mode = Protocol.REVIVE_MODES.PARADISE_COIN,
    }))
    fake:advance_time(FIXED_STEP_S)

    assert.are.equal(3, account_store.data["acc-1"].lifetime_revive_count)
    assert.are.equal(3, revives_store.data["acc-1"])
  end)

  it("FakeHost 刷新集群复活榜按同分 account_id 升序确定性排序并携带数据版本", function()
    local account_store = fake:account_store()
    local revives_store = fake:ordered_store("snake_revives")
    account_store.data["acc-1"] = make_account_record(
      0,
      Config.REVIVE.PARADISE_COIN_REVIVE_PRICE,
      nil,
      2,
      0
    )
    revives_store.reverse_ties = true
    revives_store.max_page_size = 2

    local messages = {}
    fake:remote(Protocol.CHANNELS.LEADERBOARD).OnClientEvent:Connect(function(wire)
      messages[#messages + 1] = assert(Protocol.decode(wire))
    end)

    assert.is_true(ServerApp.Host.mount())
    local player = { UserId = "acc-1" }
    fake:set_player(player)
    assert.is_true(ServerApp.Host.load_account(player))

    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "lb-enter-1",
    }))
    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
      request_id = "lb-color-1",
      color_index = 1,
    }))
    local max_wait_ticks = math.ceil(
      (Config.ARENA.WIDTH_M / Config.MOVEMENT.BASE_SPEED_MPS + 10) * Config.TICK_RATE
    )
    local max_wait_rounds = math.ceil(max_wait_ticks / Protocol.SNAPSHOT.INTERVAL_TICKS)
    for _ = 1, max_wait_rounds do
      fake:advance_time(SNAPSHOT_STEP_S)
      local out = fake:outbound(Protocol.CHANNELS.SNAPSHOT)
      local snap = assert(Protocol.decode(out[#out].payload))
      if #snap.revive_waiting == 1 then
        break
      end
    end

    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 3, {
      request_id = "lb-revive-1",
      mode = Protocol.REVIVE_MODES.PARADISE_COIN,
    }))
    fake:advance_time(FIXED_STEP_S)
    assert.are.equal(3, account_store.data["acc-1"].lifetime_revive_count)
    assert.are.equal(3, revives_store.data["acc-1"])

    revives_store.data["acc-m"] = 5
    revives_store.data["acc-z"] = 3
    revives_store.data["acc-a"] = 3
    local refresh_ok, refresh_message, refresh_err = ServerApp.Host.refresh_leaderboard(
      Protocol.LEADERBOARD_BOARDS.REVIVES
    )
    assert.is_true(refresh_ok, tostring(refresh_err))
    assert.are.equal(1, #messages)
    assert.are.same(refresh_message, messages[1])
    assert.are.equal(Protocol.MESSAGE_TYPES.LEADERBOARD, messages[1].type)
    assert.are.equal(Protocol.CHANNELS.LEADERBOARD, messages[1].channel)
    assert.are.equal(Protocol.LEADERBOARD_BOARDS.REVIVES, messages[1].board)
    assert.are.equal(1, messages[1].data_version)
    assert.are.same({
      { rank = 1, account_id = "acc-m", value = 5 },
      { rank = 2, account_id = "acc-1", value = 3 },
      { rank = 3, account_id = "acc-a", value = 3 },
      { rank = 4, account_id = "acc-z", value = 3 },
    }, messages[1].entries)

    local keys = {}
    for key in pairs(revives_store.data) do
      keys[#keys + 1] = key
    end
    table.sort(keys)
    assert.are.same({ "acc-1", "acc-a", "acc-m", "acc-z" }, keys)

    local platform_ok, _, platform_err = ServerApp.Host.refresh_leaderboard("contribution")
    assert.is_false(platform_ok)
    assert.are.equal("unknown_leaderboard", platform_err)
  end)

  it("榜单投影失败记录错误并可经 Host 幂等补写且数据版本只推进一次", function()
    local account_store = fake:account_store()
    local revives_store = fake:ordered_store("snake_revives")
    account_store.data["acc-1"] = make_account_record(
      0,
      Config.REVIVE.PARADISE_COIN_REVIVE_PRICE,
      nil,
      0,
      0
    )
    revives_store.set_failures = 10

    assert.is_true(ServerApp.Host.mount())
    local player = { UserId = "acc-1" }
    fake:set_player(player)
    assert.is_true(ServerApp.Host.load_account(player))

    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "retry-lb-enter-1",
    }))
    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
      request_id = "retry-lb-color-1",
      color_index = 2,
    }))
    local max_wait_ticks = math.ceil(
      (Config.ARENA.WIDTH_M / Config.MOVEMENT.BASE_SPEED_MPS + 10) * Config.TICK_RATE
    )
    local max_wait_rounds = math.ceil(max_wait_ticks / Protocol.SNAPSHOT.INTERVAL_TICKS)
    for _ = 1, max_wait_rounds do
      fake:advance_time(SNAPSHOT_STEP_S)
      local out = fake:outbound(Protocol.CHANNELS.SNAPSHOT)
      local snap = assert(Protocol.decode(out[#out].payload))
      if #snap.revive_waiting == 1 then
        break
      end
    end

    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 3, {
      request_id = "retry-lb-revive-1",
      mode = Protocol.REVIVE_MODES.PARADISE_COIN,
    }))
    fake:advance_time(FIXED_STEP_S)
    assert.are.equal(1, account_store.data["acc-1"].lifetime_revive_count)
    assert.is_nil(revives_store.data["acc-1"])
    assert.is_true(#ServerApp.Host.get_account_errors().persistence >= 4)

    revives_store.set_failures = 0
    local retry_ok, retry_err = ServerApp.Host.retry_pending_leaderboards()
    assert.is_true(retry_ok, tostring(retry_err))
    assert.are.equal(1, account_store.data["acc-1"].lifetime_revive_count)
    assert.are.equal(1, revives_store.data["acc-1"])

    local refresh_ok, message, refresh_err = ServerApp.Host.refresh_leaderboard(
      Protocol.LEADERBOARD_BOARDS.REVIVES
    )
    assert.is_true(refresh_ok, tostring(refresh_err))
    assert.are.equal(1, message.data_version)
    assert.are.same({
      { rank = 1, account_id = "acc-1", value = 1 },
    }, message.entries)
  end)

  it("经 Host 购买写入后超时重试，随后玩家已复活导致战场应用失败时完成本地补偿并保留人工复核", function()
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
    fake.commodity_service:complete_purchase("snake_body", 1, player)
    assert.are.equal(0, #receipts)
    assert.are.equal(initial_balance - body_price, account_store.data["acc-1"].gold_beans)
    assert.are.equal(1, account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    assert.is_not_nil(account_store.data["acc-1"].processed_requests[request_id])

    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 4, {
      request_id = "host-to-revive-1",
      mode = Protocol.REVIVE_MODES.PARADISE_COIN,
    }))
    fake:advance_time(SNAPSHOT_STEP_S)
    assert.are.equal(0, #latest_snapshot_for(fake, player).revive_waiting)

    local retry_ok, retry_reason = ServerApp.Host.retry_pending_purchase("acc-1")
    assert.is_false(retry_ok)
    assert.are.equal(Protocol.REJECTION_REASONS.INVALID_STATE, retry_reason)
    assert.are.equal(1, #fake.commodity_service.prompt_calls)
    assert.are.equal(1, #receipts)
    assert.is_false(receipts[1].ok)
    assert.are.equal(request_id, receipts[1].request_id)
    assert.are.equal(Protocol.REJECTION_REASONS.INVALID_STATE, receipts[1].reason)
    assert.are.equal(0, receipts[1].cost)
    assert.are.equal(initial_balance, receipts[1].balance)
    assert.are.equal(0, receipts[1].level)
    assert.are.equal(initial_balance, account_store.data["acc-1"].gold_beans)
    assert.are.equal(0, account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    assert.is_nil(account_store.data["acc-1"].processed_requests[request_id])
    for i = 1, #account_store.data["acc-1"].processed_request_order do
      assert.is_true(account_store.data["acc-1"].processed_request_order[i] ~= request_id)
    end

    fake:advance_time(SNAPSHOT_STEP_S)
    local rolled_back_player = latest_snapshot_for(fake, player).local_player
    assert.are.equal(initial_balance, rolled_back_player.gold_beans)
    assert.are.equal(0, rolled_back_player.upgrades.SNAKE_BODY)
    assert.is_true(has_purchase_error("persist", request_id))
    assert.is_true(has_purchase_error("apply_core", request_id))

    local second_retry_ok, second_retry_err = ServerApp.Host.retry_pending_purchase("acc-1")
    assert.is_false(second_retry_ok)
    assert.are.equal("pending_not_retryable", second_retry_err)

    -- 原 request_id 已发失败回执，重放命中回执幂等且不再次触发人工复核冲突回执。
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 5, {
      request_id = request_id,
      product = Protocol.UPGRADES.SNAKE_BODY,
    }))
    assert.are.equal(1, #fake.commodity_service.prompt_calls)
    assert.are.equal(1, #receipts)

    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 6, {
      request_id = "host-blocked-by-manual-review",
      product = Protocol.UPGRADES.SPEED,
    }))
    assert.are.equal(1, #fake.commodity_service.prompt_calls)
    assert.are.equal(2, #receipts)
    assert.is_false(receipts[2].ok)
    assert.are.equal(Protocol.REJECTION_REASONS.CONFLICT, receipts[2].reason)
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
    fake.commodity_service:complete_purchase("snake_body", 1, player)
    assert.are.equal(initial_balance - body_price, account_store.data["acc-1"].gold_beans)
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
    assert.are.equal(initial_balance - body_price, account_store.data["acc-1"].gold_beans)
    assert.are.equal(1, account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    assert.are.equal(1, #fake.commodity_service.prompt_calls)
    assert.are.equal(1, #receipts)
    assert.is_true(receipts[1].ok)
    assert.are.equal(request_id, receipts[1].request_id)
    assert.are.equal(1, receipts[1].level)
    assert.are.equal(body_price, receipts[1].cost)
    assert.are.equal(initial_balance - body_price, receipts[1].balance)

    fake:advance_time(SNAPSHOT_STEP_S)
    local completed_snap = assert(latest_snapshot_for(fake, player))
    assert.are.equal(initial_balance - body_price, completed_snap.local_player.gold_beans)
    assert.are.equal(1, completed_snap.local_player.upgrades.SNAKE_BODY)
    assert.is_not_nil(completed_snap.local_player.revive)
    assert.are.equal(1, #completed_snap.revive_waiting)

    -- 补完一次后 pending 已清除，不可再次补完或重复回执。
    local again_ok, again_err = ServerApp.Host.retry_pending_purchase("acc-1")
    assert.is_false(again_ok)
    assert.are.equal("no_pending_purchase", again_err)
    assert.are.equal(1, #receipts)
    assert.are.equal(1, account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    assert.are.equal(initial_balance - body_price, account_store.data["acc-1"].gold_beans)
    local order_count = 0
    for i = 1, #account_store.data["acc-1"].processed_request_order do
      if account_store.data["acc-1"].processed_request_order[i] == request_id then
        order_count = order_count + 1
      end
    end
    assert.are.equal(1, order_count)
  end)

  it("无榜单事件的拍不调度榜单事务任务", function()
    local tasks = install_deferred_task_queue(fake)
    assert.is_true(ServerApp.Host.mount())
    local player = fake:make_player("acc-1")
    fake:add_player(player)
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "no-leaderboard-enter",
    }))
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
      request_id = "no-leaderboard-color",
      color_index = 1,
    }))

    tasks.pause()
    fake:advance_time(FIXED_STEP_S)
    assert.are.equal(0, tasks.pending_count())
    tasks.resume()
  end)

  it("同账号同榜同拍两条不同增量 ID 经 Host 均被计入人屠榜与账号真源", function()
    local account_store = fake:account_store()
    local kills_store = fake:ordered_store("snake_kills")
    account_store.data["acc-killer"] = make_account_record(0, 0, {
      SNAKE_BODY = Config.PERMANENT_UPGRADES.SNAKE_BODY.MAX_LEVELS,
      SPEED = 0,
      SIZE = Config.PERMANENT_UPGRADES.SIZE.MAX_LEVELS,
      MAGNET = 0,
      REVIVE_TIME_CARD = 0,
    }, 0, 0)
    account_store.data["acc-victim-1"] = make_account_record(0, 0, {
      SNAKE_BODY = 0,
      SPEED = Config.PERMANENT_UPGRADES.SPEED.MAX_LEVELS,
      SIZE = 0,
      MAGNET = 0,
      REVIVE_TIME_CARD = 0,
    }, 0, 0)
    account_store.data["acc-victim-2"] = make_account_record(0, 0, {
      SNAKE_BODY = 0,
      SPEED = Config.PERMANENT_UPGRADES.SPEED.MAX_LEVELS,
      SIZE = 0,
      MAGNET = 0,
      REVIVE_TIME_CARD = 0,
    }, 0, 0)

    local event_packets = {}
    fake:remote(Protocol.CHANNELS.EVENT).OnClientEvent:Connect(function(wire)
      event_packets[#event_packets + 1] = assert(Protocol.decode(wire))
    end)

    assert.is_true(ServerApp.Host.mount())
    local killer = fake:make_player("acc-killer")
    local victim_1 = fake:make_player("acc-victim-1")
    local victim_2 = fake:make_player("acc-victim-2")
    fake:add_player(killer)
    fake:add_player(victim_1)
    fake:add_player(victim_2)

    local players = { killer, victim_1, victim_2 }
    for i = 1, #players do
      local player = players[i]
      send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
        request_id = "dk-enter-" .. tostring(i),
      }))
      send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
        request_id = "dk-color-" .. tostring(i),
        color_index = i,
      }))
    end

    local seq_killer = 3
    local seq_v1 = 3
    local seq_v2 = 3
    local protection_ticks = Config.SPAWN.PROTECTION_S * Config.TICK_RATE
    local post_protection_margin_ticks = 15
    local center_hold_radius_m = 10
    local killer_target_segment_first = 6
    local killer_target_segment_second = 16
    local total_rounds = math.ceil(
      (protection_ticks + post_protection_margin_ticks) / Protocol.SNAPSHOT.INTERVAL_TICKS
    )
    local same_tick_double_kill_tick = nil

    for _ = 1, total_rounds do
      fake:advance_time(SNAPSHOT_STEP_S)
      local killer_snap = latest_snapshot_for(fake, killer)
      local v1_snap = latest_snapshot_for(fake, victim_1)
      local v2_snap = latest_snapshot_for(fake, victim_2)
      local killer_snake = find_snake_by_account(killer_snap, "acc-killer")
      local v1_snake = find_snake_by_account(v1_snap, "acc-victim-1")
      local v2_snake = find_snake_by_account(v2_snap, "acc-victim-2")

      for idx = 1, #event_packets do
        local packet = event_packets[idx]
        local kills_by_tick = {}
        for ev_idx = 1, #packet.events do
          local ev = packet.events[ev_idx]
          if ev.event_type == Protocol.EVENT_TYPES.LEADERBOARD_DELTA
            and ev.board == Protocol.LEADERBOARD_BOARDS.KILLS
            and ev.account_id == "acc-killer"
          then
            kills_by_tick[ev.tick] = (kills_by_tick[ev.tick] or 0) + 1
            if kills_by_tick[ev.tick] >= 2 then
              same_tick_double_kill_tick = ev.tick
            end
          end
        end
      end
      if same_tick_double_kill_tick ~= nil then
        break
      end

      if killer_snake ~= nil then
        local target_kx = 0
        local target_ky = 0
        local dist_sq_m = killer_snake.x_m * killer_snake.x_m
          + killer_snake.y_m * killer_snake.y_m
        if dist_sq_m < center_hold_radius_m * center_hold_radius_m then
          target_kx = killer_snake.x_m - killer_snake.y_m
          target_ky = killer_snake.y_m + killer_snake.x_m + center_hold_radius_m
        end
        seq_killer = steer_towards(
          fake,
          killer,
          seq_killer,
          killer_snake.x_m,
          killer_snake.y_m,
          target_kx,
          target_ky
        )
        local segs = killer_snake.segments or {}
        local target_seg_1 = segs[killer_target_segment_first] or killer_snake
        local target_seg_2 = segs[killer_target_segment_second] or segs[#segs] or killer_snake
        if v1_snake ~= nil then
          seq_v1 = steer_towards(
            fake,
            victim_1,
            seq_v1,
            v1_snake.x_m,
            v1_snake.y_m,
            target_seg_1.x_m,
            target_seg_1.y_m
          )
        end
        if v2_snake ~= nil then
          seq_v2 = steer_towards(
            fake,
            victim_2,
            seq_v2,
            v2_snake.x_m,
            v2_snake.y_m,
            target_seg_2.x_m,
            target_seg_2.y_m
          )
        end
      end
    end

    assert.is_not_nil(same_tick_double_kill_tick)
    assert.are.equal(2, account_store.data["acc-killer"].lifetime_kill_count)
    assert.are.equal(2, kills_store.data["acc-killer"])

    local refresh_ok, message, refresh_err = ServerApp.Host.refresh_leaderboard(
      Protocol.LEADERBOARD_BOARDS.KILLS
    )
    assert.is_true(refresh_ok, tostring(refresh_err))
    assert.are.equal(2, message.data_version)
    assert.are.same({
      { rank = 1, account_id = "acc-killer", value = 2 },
    }, message.entries)
  end)

  it("异步榜单补写实际执行时校验会话有效性：dispose 或重建会话后旧任务不写回", function()
    local tasks = install_deferred_task_queue(fake)
    local account_store = fake:account_store()
    local revives_store = fake:ordered_store("snake_revives")
    account_store.data["acc-1"] = make_account_record(
      0,
      Config.REVIVE.PARADISE_COIN_REVIVE_PRICE * 2,
      nil,
      0,
      0
    )

    assert.is_true(ServerApp.Host.mount())
    local player = fake:make_player("acc-1")
    fake:set_player(player)
    fake:add_player(player)
    assert.are.equal("loaded", ServerApp.Host.get_account_status("acc-1"))

    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "async-sess-enter-1",
    }))
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
      request_id = "async-sess-color-1",
      color_index = 1,
    }))
    wait_until_revive_waiting(fake, player)

    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 3, {
      request_id = "async-sess-revive-1",
      mode = Protocol.REVIVE_MODES.PARADISE_COIN,
    }))
    tasks.pause()
    fake:advance_time(FIXED_STEP_S)
    assert.are.equal(1, tasks.pending_count())
    assert.are.equal(0, account_store.data["acc-1"].lifetime_revive_count)
    assert.is_nil(revives_store.data["acc-1"])

    tasks.resume()
    assert.is_true(ServerApp.Host.dispose())
    assert.is_true(ServerApp.Host.mount())
    assert.are.equal("loaded", ServerApp.Host.get_account_status("acc-1"))
    local calls_before_flush = #account_store.calls
    assert.are.equal(1, tasks.flush())
    assert.are.equal(calls_before_flush, #account_store.calls)
    assert.are.equal(0, account_store.data["acc-1"].lifetime_revive_count)
    assert.is_nil(revives_store.data["acc-1"])

    tasks.resume()
    revives_store.set_failures = 10
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "async-retry-enter-1",
    }))
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
      request_id = "async-retry-color-1",
      color_index = 2,
    }))
    wait_until_revive_waiting(fake, player)
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 3, {
      request_id = "async-retry-revive-1",
      mode = Protocol.REVIVE_MODES.PARADISE_COIN,
    }))
    fake:advance_time(FIXED_STEP_S)
    assert.are.equal(1, account_store.data["acc-1"].lifetime_revive_count)
    assert.is_nil(revives_store.data["acc-1"])

    revives_store.set_failures = 0
    tasks.pause()
    assert.is_true(ServerApp.Host.retry_pending_leaderboards())
    assert.are.equal(1, tasks.pending_count())
    assert.is_true(ServerApp.Host.dispose())
    assert.are.equal(1, tasks.flush())
    assert.is_nil(revives_store.data["acc-1"])
  end)

  it("异步榜单补写实际执行时校验玩家在线资格：仅离场玩家被跳过，同拍在线玩家仍正常写回", function()
    local tasks = install_deferred_task_queue(fake)
    local account_store = fake:account_store()
    local revives_store = fake:ordered_store("snake_revives")
    account_store.data["acc-1"] = make_account_record(
      0,
      Config.REVIVE.PARADISE_COIN_REVIVE_PRICE,
      nil,
      0,
      0
    )
    account_store.data["acc-2"] = make_account_record(
      0,
      Config.REVIVE.PARADISE_COIN_REVIVE_PRICE,
      nil,
      0,
      0
    )

    assert.is_true(ServerApp.Host.mount())
    local player_1 = fake:make_player("acc-1")
    local player_2 = fake:make_player("acc-2")
    fake:add_player(player_1)
    fake:add_player(player_2)
    assert.are.equal("loaded", ServerApp.Host.get_account_status("acc-1"))
    assert.are.equal("loaded", ServerApp.Host.get_account_status("acc-2"))

    send_command_as(fake, player_1, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "online-enter-1",
    }))
    send_command_as(fake, player_1, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
      request_id = "online-color-1",
      color_index = 1,
    }))
    send_command_as(fake, player_2, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "online-enter-2",
    }))
    send_command_as(fake, player_2, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
      request_id = "online-color-2",
      color_index = 2,
    }))

    wait_until_revive_waiting(fake, { player_1, player_2 })

    send_command_as(fake, player_1, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 3, {
      request_id = "online-revive-1",
      mode = Protocol.REVIVE_MODES.PARADISE_COIN,
    }))
    send_command_as(fake, player_2, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 3, {
      request_id = "online-revive-2",
      mode = Protocol.REVIVE_MODES.PARADISE_COIN,
    }))

    tasks.pause()
    fake:advance_time(FIXED_STEP_S)
    assert.are.equal(1, tasks.pending_count())
    assert.are.equal(0, account_store.data["acc-1"].lifetime_revive_count)
    assert.are.equal(0, account_store.data["acc-2"].lifetime_revive_count)

    fake:remove_player(player_1)
    assert.are.equal("loaded", ServerApp.Host.get_account_status("acc-2"))
    assert.are.equal(1, tasks.flush())
    assert.are.equal(0, account_store.data["acc-1"].lifetime_revive_count)
    assert.is_nil(revives_store.data["acc-1"])
    assert.are.equal(1, account_store.data["acc-2"].lifetime_revive_count)
    assert.are.equal(1, revives_store.data["acc-2"])

    tasks.resume()
    local refresh_ok, message, refresh_err = ServerApp.Host.refresh_leaderboard(
      Protocol.LEADERBOARD_BOARDS.REVIVES
    )
    assert.is_true(refresh_ok, tostring(refresh_err))
    assert.are.equal(1, message.data_version)
    assert.are.same({
      { rank = 1, account_id = "acc-2", value = 1 },
    }, message.entries)
  end)

  it("离场后的延迟普通指令不得恢复在线资格并放行后续榜单写回", function()
    local tasks = install_deferred_task_queue(fake)
    local account_store = fake:account_store()
    local revives_store = fake:ordered_store("snake_revives")
    account_store.data["acc-1"] = make_account_record(
      0,
      Config.REVIVE.PARADISE_COIN_REVIVE_PRICE,
      nil,
      0,
      0
    )

    assert.is_true(ServerApp.Host.mount())
    local player = fake:make_player("acc-1")
    fake:add_player(player)
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "offline-command-enter-1",
    }))
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
      request_id = "offline-command-color-1",
      color_index = 1,
    }))
    wait_until_revive_waiting(fake, player)
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 3, {
      request_id = "offline-command-revive-1",
      mode = Protocol.REVIVE_MODES.PARADISE_COIN,
    }))

    tasks.pause()
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.DIRECTION_INPUT, 4, {
      direction_x = 1,
      direction_y = 0,
    }))
    fake:advance_time(FIXED_STEP_S)
    assert.are.equal(2, tasks.pending_count())
    fake:remove_player(player)
    assert.are.equal(2, tasks.flush())

    assert.are.equal(0, account_store.data["acc-1"].lifetime_revive_count)
    assert.is_nil(revives_store.data["acc-1"])
  end)
end)

describe("AccountTransactions owner 端口契约", function()
  it("已 LOADED 但上下文同步失败时不重读档且可重试，就绪后缓存同步结果", function()
    local status = "loaded"
    local load_calls = 0
    local sync_calls = 0
    local sync_ok = false
    local transactions = GateHarness.Transactions.Account.new({
      persistence = {
        get_status = function()
          return status
        end,
        load_account = function()
          load_calls = load_calls + 1
          status = "loaded"
          return true, {}, nil
        end,
        get_account_context = function()
          return { gold_beans = 7, permanent_levels = { SNAKE_BODY = 1 } }
        end,
      },
      arena = {
        sync_account_context = function(_, account_id, context)
          assert.are.equal("acc-sync", account_id)
          assert.are.equal(7, context.gold_beans)
          sync_calls = sync_calls + 1
          return sync_ok, sync_ok and nil or "context_sync_failed"
        end,
      },
    })

    local ready, err = transactions:ensure_ready("acc-sync")
    assert.is_false(ready)
    assert.are.equal("context_sync_failed", err)
    assert.are.equal("loaded", status)
    assert.are.equal(1, sync_calls)
    assert.are.equal(0, load_calls)

    ready, err = transactions:ensure_ready("acc-sync")
    assert.is_false(ready)
    assert.are.equal("context_sync_failed", err)
    assert.are.equal(2, sync_calls)
    assert.are.equal(0, load_calls)

    sync_ok = true
    assert.is_true(transactions:ensure_ready("acc-sync"))
    assert.are.equal(3, sync_calls)
    assert.are.equal(0, load_calls)
    assert.is_true(transactions:ensure_ready("acc-sync"))
    assert.are.equal(3, sync_calls)
  end)
end)
