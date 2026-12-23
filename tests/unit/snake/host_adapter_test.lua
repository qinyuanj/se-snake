local FakeHost = require("tests.support.fake_host")
local HostTestHelpers = require("tests.support.host_test_helpers")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local ServerApp = require("server.gate.api")
local ClientApp = require("client.gate.api")

local FIXED_STEP_S = 1 / Kernel.Config.TICK_RATE
local SNAPSHOT_INTERVAL_TICKS = Protocol.SNAPSHOT.INTERVAL_TICKS
local SNAPSHOT_STEP_S = FIXED_STEP_S * SNAPSHOT_INTERVAL_TICKS
local CLIP_RADIUS_M = Protocol.SNAPSHOT.CLIP_RADIUS_M
local CLIP_TOLERANCE_M = 0.01
local SEPARATION_TARGET_M = CLIP_RADIUS_M + 10
local CORNER_TARGET_M = 80

local make_account_record = HostTestHelpers.make_account_record
local find_snake_by_account = HostTestHelpers.find_snake_by_account

local function send_command_as(fake_host, player, message)
  HostTestHelpers.send_command_as(fake_host, player, message, { via_fire_server = true })
end

local function unit_direction_to(from_x_m, from_y_m, to_x_m, to_y_m)
  local dx_m = to_x_m - from_x_m
  local dy_m = to_y_m - from_y_m
  local distance_m = math.sqrt(dx_m * dx_m + dy_m * dy_m)
  if distance_m <= 1e-6 then
    return 1, 0
  end
  return dx_m / distance_m, dy_m / distance_m
end

local function min_distance_to_snake_m(center_x_m, center_y_m, snake)
  local dx_m = snake.x_m - center_x_m
  local dy_m = snake.y_m - center_y_m
  local best_m = math.sqrt(dx_m * dx_m + dy_m * dy_m)
  for i = 1, #snake.segments do
    local segment = snake.segments[i]
    local sdx_m = segment.x_m - center_x_m
    local sdy_m = segment.y_m - center_y_m
    local seg_dist_m = math.sqrt(sdx_m * sdx_m + sdy_m * sdy_m)
    if seg_dist_m < best_m then
      best_m = seg_dist_m
    end
  end
  return best_m
end

local function latest_snapshot_for(fake_host, player)
  return HostTestHelpers.latest_snapshot_for(fake_host, player)
end

local function assert_clipped_snapshot(snapshot, entry, expected)
  assert.is_not_nil(snapshot.local_player)
  assert.are.equal(expected.account_id, snapshot.local_player.account_id)
  assert.are.equal(expected.gold_beans, snapshot.local_player.gold_beans)
  assert.are.equal(expected.paradise_coins, snapshot.local_player.paradise_coins)
  assert.are.equal(expected.lifetime_revive_count, snapshot.local_player.lifetime_revive_count)
  assert.are.equal(expected.snake_body_level, snapshot.local_player.upgrades.SNAKE_BODY)
  assert.are.equal(expected.speed_level, snapshot.local_player.upgrades.SPEED)
  local self_snake = assert(find_snake_by_account(snapshot, expected.account_id))
  assert.is_nil(find_snake_by_account(snapshot, expected.excluded_account_id))
  assert.is_nil(entry.payload.wire:find('"' .. expected.excluded_account_id .. '"', 1, true))
  for snake_index = 1, #snapshot.snakes do
    local dist_m = min_distance_to_snake_m(self_snake.x_m, self_snake.y_m, snapshot.snakes[snake_index])
    assert.is_true(dist_m <= CLIP_RADIUS_M + CLIP_TOLERANCE_M)
  end
  for pickup_index = 1, #snapshot.pickups do
    local pickup = snapshot.pickups[pickup_index]
    local dx_m = pickup.x_m - self_snake.x_m
    local dy_m = pickup.y_m - self_snake.y_m
    assert.is_true(math.sqrt(dx_m * dx_m + dy_m * dy_m) <= CLIP_RADIUS_M + CLIP_TOLERANCE_M)
  end
end

local function player_count(snapshot)
  local count = 0
  for i = 1, #snapshot.snakes do
    if snapshot.snakes[i].kind == Protocol.ENTITY_KINDS.PLAYER then
      count = count + 1
    end
  end
  return count
end

local function select_color_message(seq, request_id, color_index)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, seq, {
    request_id = request_id,
    color_index = color_index,
  })
end

describe("server.gate Host 宿主适配", function()
  local fake

  before_each(function()
    fake = FakeHost.new()
    fake:install()
  end)

  after_each(function()
    ServerApp.Host.dispose()
    ClientApp.Bootstrap.dispose()
    fake:uninstall()
  end)

  it("按 30 Hz 固定步长累加帧时间并推进权威模拟", function()
    local snapshots = {}
    fake:remote(Protocol.CHANNELS.SNAPSHOT).OnClientEvent:Connect(function(wire)
      local message = assert(Protocol.decode(wire))
      snapshots[#snapshots + 1] = message
    end)

    assert.is_true(ServerApp.Host.mount())

    fake:advance_time(FIXED_STEP_S / 2)
    assert.are.equal(0, #snapshots)
    fake:advance_time(FIXED_STEP_S / 2)
    assert.are.equal(0, #snapshots)
    fake:advance_time(FIXED_STEP_S * (Protocol.SNAPSHOT.INTERVAL_TICKS - 1))
    assert.are.equal(1, #snapshots)
    assert.are.equal(Protocol.MESSAGE_TYPES.SNAPSHOT, snapshots[1].type)
    assert.are.equal(Protocol.CHANNELS.SNAPSHOT, snapshots[1].channel)
    assert.are.equal(Protocol.SNAPSHOT.INTERVAL_TICKS, snapshots[1].tick)

    for _ = 1, Kernel.Config.TICK_RATE - Protocol.SNAPSHOT.INTERVAL_TICKS do
      fake:advance_time(FIXED_STEP_S)
    end
    assert.are.equal(
      Kernel.Config.TICK_RATE / Protocol.SNAPSHOT.INTERVAL_TICKS,
      #snapshots
    )
    assert.are.equal(Kernel.Config.TICK_RATE, snapshots[#snapshots].tick)
  end)

  it("跨心跳保留帧时间余数并忽略非正、NaN 与无穷时间", function()
    local snapshots = {}
    fake:remote(Protocol.CHANNELS.SNAPSHOT).OnClientEvent:Connect(function(wire)
      snapshots[#snapshots + 1] = assert(Protocol.decode(wire))
    end)
    assert.is_true(ServerApp.Host.mount())

    fake:advance_time(FIXED_STEP_S / 2)
    fake:advance_time(FIXED_STEP_S / 4)
    assert.are.equal(0, #snapshots)
    fake:advance_time(FIXED_STEP_S / 4)
    assert.are.equal(0, #snapshots)

    fake:advance_time(0)
    fake:advance_time(-1)
    fake:advance_time(0 / 0)
    fake:advance_time(math.huge)
    assert.are.equal(0, #snapshots)

    fake:advance_time(FIXED_STEP_S * (Protocol.SNAPSHOT.INTERVAL_TICKS - 1))
    assert.are.equal(1, #snapshots)

    fake:advance_time(0.5)
    assert.are.equal(6, #snapshots)
    assert.are.equal(18, snapshots[#snapshots].tick)
  end)

  it("mount 与 dispose 幂等并释放全部定时器、网络与商品完成订阅", function()
    local snapshot_count = 0
    fake:remote(Protocol.CHANNELS.SNAPSHOT).OnClientEvent:Connect(function()
      snapshot_count = snapshot_count + 1
    end)

    assert.is_nil(fake.game:GetService("OrderedDataStoreService"))
    assert.is_true(ServerApp.Host.mount())
    assert.is_true(ServerApp.Host.mount())
    assert.are.equal(1, fake.heartbeat:listener_count())
    assert.are.equal(1, fake:remote(Protocol.CHANNELS.COMMAND).OnServerEvent:listener_count())
    assert.are.equal(1, fake.commodity_service.GoodsPurchaseCompleted:listener_count())
    assert.are.equal(1, fake.players_service.PlayerAdded:listener_count())
    assert.are.equal(1, fake.players_service.PlayerRemoving:listener_count())
    fake:advance_time(FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)
    assert.are.equal(1, snapshot_count)

    assert.is_true(ServerApp.Host.dispose())
    assert.is_true(ServerApp.Host.dispose())
    assert.are.equal(0, fake.heartbeat:listener_count())
    assert.are.equal(0, fake:remote(Protocol.CHANNELS.COMMAND).OnServerEvent:listener_count())
    assert.are.equal(0, fake.commodity_service.GoodsPurchaseCompleted:listener_count())
    assert.are.equal(0, fake.players_service.PlayerAdded:listener_count())
    assert.are.equal(0, fake.players_service.PlayerRemoving:listener_count())
    fake:advance_time(FIXED_STEP_S * Kernel.Config.TICK_RATE)
    assert.are.equal(1, snapshot_count)

    assert.is_true(ServerApp.Host.mount())
    assert.are.equal(1, fake.heartbeat:listener_count())
    assert.are.equal(1, fake.commodity_service.GoodsPurchaseCompleted:listener_count())
    fake:advance_time(FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)
    assert.are.equal(2, snapshot_count)
    local outbound = fake:outbound(Protocol.CHANNELS.SNAPSHOT)
    local latest = assert(Protocol.decode(outbound[#outbound].payload))
    assert.are.equal(Protocol.SNAPSHOT.INTERVAL_TICKS, latest.tick)
  end)

  it("经共用协议接收进房与选色指令，并在 tick 后广播事件与只读快照", function()
    local events = {}
    local snapshots = {}
    fake:remote(Protocol.CHANNELS.EVENT).OnClientEvent:Connect(function(wire)
      assert.is_table(wire)
      assert.are.equal(Protocol.VERSION, wire.version)
      assert.is_string(wire.wire)
      events[#events + 1] = assert(Protocol.decode(wire))
    end)
    fake:remote(Protocol.CHANNELS.SNAPSHOT).OnClientEvent:Connect(function(wire)
      assert.is_table(wire)
      assert.are.equal(Protocol.VERSION, wire.version)
      assert.is_string(wire.wire)
      snapshots[#snapshots + 1] = assert(Protocol.decode(wire))
    end)

    assert.is_true(ServerApp.Host.mount())
    local request = Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "enter-1",
    })
    local wire = assert(Protocol.encode(request))
    fake:remote(Protocol.CHANNELS.COMMAND):FireServer(wire)
    fake:advance_time(FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)

    assert.are.equal(0, #events)
    assert.are.equal(1, #snapshots)
    assert.are.equal(Protocol.MESSAGE_TYPES.SNAPSHOT, snapshots[1].type)
    assert.are.equal(Protocol.SNAPSHOT.INTERVAL_TICKS, snapshots[1].tick)
    assert.are.equal(0, #snapshots[1].snakes)

    local color_wire = assert(Protocol.encode(select_color_message(2, "color-1", 7)))
    fake:remote(Protocol.CHANNELS.COMMAND):FireServer(color_wire)
    fake:advance_time(FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)

    assert.are.equal(1, #events)
    assert.are.equal(Protocol.MESSAGE_TYPES.EVENT, events[1].type)
    assert.are.equal(Protocol.CHANNELS.EVENT, events[1].channel)
    assert.are.equal(1, #events[1].events)
    assert.are.equal(Protocol.EVENT_TYPES.SPAWN, events[1].events[1].event_type)
    assert.are.equal("acc-1", events[1].events[1].account_id)

    assert.are.equal(2, #snapshots)
    assert.are.equal(Protocol.MESSAGE_TYPES.SNAPSHOT, snapshots[2].type)
    assert.are.equal(Protocol.SNAPSHOT.INTERVAL_TICKS * 2, snapshots[2].tick)
    assert.are.equal(1, player_count(snapshots[2]))
    assert.are.equal("acc-1", snapshots[2].snakes[1].account_id)
    assert.are.equal(7, snapshots[2].snakes[1].color_index)
    assert.is_true(snapshots[2].seq > events[1].seq)
  end)

  it("拒绝版本不匹配、非法负载与无效玩家且不污染后续合法指令", function()
    local events = {}
    local snapshots = {}
    fake:remote(Protocol.CHANNELS.EVENT).OnClientEvent:Connect(function(wire)
      events[#events + 1] = assert(Protocol.decode(wire))
    end)
    fake:remote(Protocol.CHANNELS.SNAPSHOT).OnClientEvent:Connect(function(wire)
      snapshots[#snapshots + 1] = assert(Protocol.decode(wire))
    end)

    assert.is_true(ServerApp.Host.mount())
    local request = Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "enter-version",
    })
    local wire = assert(Protocol.encode(request))
    local mismatched_wire = assert(wire:gsub('"version":2', '"version":3', 1))
    assert.are_not.equal(wire, mismatched_wire)

    local command_remote = fake:remote(Protocol.CHANNELS.COMMAND)
    command_remote:FireServer(mismatched_wire)
    command_remote:FireServer("not-json")
    command_remote:FireServer(123)
    command_remote:FireServer(assert(Protocol.encode(Protocol.new_message(
      Protocol.MESSAGE_TYPES.SNAPSHOT,
      99,
      {
        tick = 0,
        snakes = {},
        pickups = {},
        placed = {},
        projectiles = {},
        effects = {},
        revive_waiting = {},
      }
    ))))
    fake:set_player({})
    command_remote:FireServer(wire)
    fake:set_player({ UserId = "acc-1" })
    fake:advance_time(FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)

    assert.are.equal(0, #events)
    assert.are.equal(1, #snapshots)
    assert.are.equal(0, #snapshots[1].snakes)

    command_remote:FireServer(wire)
    fake:advance_time(FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)
    assert.are.equal(0, #events)
    assert.are.equal(2, #snapshots)
    assert.are.equal(0, #snapshots[2].snakes)

    local color_wire = assert(Protocol.encode(select_color_message(2, "color-version", 5)))
    command_remote:FireServer(color_wire)
    fake:advance_time(FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)
    assert.are.equal(1, player_count(snapshots[3]))
    assert.are.equal("acc-1", snapshots[3].snakes[1].account_id)
    assert.are.equal(5, snapshots[3].snakes[1].color_index)
    assert.are.equal(1, #events)
    assert.are.equal(Protocol.EVENT_TYPES.SPAWN, events[1].events[1].event_type)
  end)

  it("显式广播与单播经共用协议发送并拒绝版本不匹配，释放后拒绝发送", function()
    local received = {}
    fake:remote(Protocol.CHANNELS.SNAPSHOT).OnClientEvent:Connect(function(wire)
      received[#received + 1] = assert(Protocol.decode(wire))
    end)

    assert.is_true(ServerApp.Host.mount())
    local message = Protocol.new_message(Protocol.MESSAGE_TYPES.SNAPSHOT, 7, {
      tick = 0,
      snakes = {},
      pickups = {},
      placed = {},
      projectiles = {},
      effects = {},
      revive_waiting = {},
    })
    assert.are.same({ true, n = 1 }, table.pack(ServerApp.Host.broadcast(message)))
    assert.are.equal(1, #received)
    assert.are.equal(7, received[1].seq)

    local target = { UserId = "acc-2" }
    assert.is_true(ServerApp.Host.send_to(target, message))
    assert.are.equal(2, #received)
    local outbound = fake:outbound(Protocol.CHANNELS.SNAPSHOT)
    assert.are.equal(target, outbound[#outbound].player)

    local mismatched = Protocol.new_message(Protocol.MESSAGE_TYPES.SNAPSHOT, 8, {
      tick = 0,
      snakes = {},
      pickups = {},
      placed = {},
      projectiles = {},
      effects = {},
      revive_waiting = {},
    })
    mismatched.version = Protocol.VERSION + 1
    local ok, err = ServerApp.Host.broadcast(mismatched)
    assert.is_false(ok)
    assert.are.equal(Protocol.ERRORS.VERSION_MISMATCH, err)

    local command = Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "not-outbound",
    })
    ok, err = ServerApp.Host.broadcast(command)
    assert.is_false(ok)
    assert.are.equal(Protocol.ERRORS.CHANNEL_MISMATCH, err)
    assert.are.equal(2, #received)

    assert.is_true(ServerApp.Host.dispose())
    ok, err = ServerApp.Host.broadcast(message)
    assert.is_false(ok)
    assert.are.equal("not_mounted", err)
    ok, err = ServerApp.Host.send_to(target, message)
    assert.is_false(ok)
    assert.are.equal("not_mounted", err)
  end)

  it("一次宿主回调补多拍时每拍当拍交付事件与定向回执，且空拍不发事件", function()
    fake:ordered_store("snake_kills").data["acc-history"] = 6
    assert.is_true(ServerApp.Host.mount())
    local player1 = fake:make_player("acc-1")
    local player2 = fake:make_player("acc-2")
    fake:add_player(player1)
    fake:add_player(player2)

    send_command_as(fake, player1, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "batch-enter-p1",
    }))
    send_command_as(fake, player2, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "batch-enter-p2",
    }))
    fake:advance_time(FIXED_STEP_S)

    local timeline = {}
    local all_seqs = {}
    local triggered_tick3 = false

    local function record_delivery(channel, envelope)
      local outbound = fake:outbound(channel)
      local last = outbound[#outbound]
      local decoded = assert(Protocol.decode_payload(envelope))
      all_seqs[#all_seqs + 1] = decoded.seq
      timeline[#timeline + 1] = {
        channel = channel,
        player = last.player,
        broadcast = last.broadcast == true,
        message = decoded,
      }
      return decoded
    end

    fake:remote(Protocol.CHANNELS.EVENT).OnClientEvent:Connect(function(envelope)
      record_delivery(Protocol.CHANNELS.EVENT, envelope)
    end)
    fake:remote(Protocol.CHANNELS.REVIVE).OnClientEvent:Connect(function(envelope)
      local decoded = record_delivery(Protocol.CHANNELS.REVIVE, envelope)
      if decoded.request_id == "batch-revive-p2" then
        send_command_as(fake, player2, select_color_message(3, "batch-color-p2", 8))
      end
    end)
    fake:remote(Protocol.CHANNELS.SNAPSHOT).OnClientEvent:Connect(function(envelope)
      local decoded = record_delivery(Protocol.CHANNELS.SNAPSHOT, envelope)
      if decoded.tick == SNAPSHOT_INTERVAL_TICKS and not triggered_tick3 then
        triggered_tick3 = true
        player1:GetCustomEventSignal(Kernel.Config.EVENTS.GM):Fire({
          action = "ping",
          text = "tick-4",
        })
        send_command_as(fake, player1, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 3, {
          request_id = "batch-revive-p1",
          mode = Protocol.REVIVE_MODES.FREE,
        }))
      end
    end)
    send_command_as(fake, player1, select_color_message(2, "batch-color-p1", 3))
    send_command_as(fake, player2, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 2, {
      request_id = "batch-revive-p2",
      mode = Protocol.REVIVE_MODES.FREE,
    }))

    local catchup_ticks = SNAPSHOT_INTERVAL_TICKS * 2 - 1
    fake:advance_time(FIXED_STEP_S * catchup_ticks)

    assert.are.equal(8, #timeline)

    assert.are.equal(Protocol.CHANNELS.EVENT, timeline[1].channel)
    assert.is_true(timeline[1].broadcast)
    assert.are.equal(1, #timeline[1].message.events)
    assert.are.equal(Protocol.EVENT_TYPES.SPAWN, timeline[1].message.events[1].event_type)
    assert.are.equal(2, timeline[1].message.events[1].tick)
    assert.are.equal("acc-1", timeline[1].message.events[1].account_id)

    assert.are.equal(Protocol.CHANNELS.REVIVE, timeline[2].channel)
    assert.are.equal(player2, timeline[2].player)
    assert.is_false(timeline[2].broadcast)
    assert.are.equal("batch-revive-p2", timeline[2].message.request_id)
    assert.is_false(timeline[2].message.ok)
    assert.are.equal(Protocol.REJECTION_REASONS.INVALID_STATE, timeline[2].message.reason)

    assert.are.equal(Protocol.CHANNELS.EVENT, timeline[3].channel)
    assert.are.equal(1, #timeline[3].message.events)
    assert.are.equal(Protocol.EVENT_TYPES.SPAWN, timeline[3].message.events[1].event_type)
    assert.are.equal(3, timeline[3].message.events[1].tick)
    assert.are.equal("acc-2", timeline[3].message.events[1].account_id)

    assert.are.equal(Protocol.CHANNELS.SNAPSHOT, timeline[4].channel)
    assert.are.equal(player1, timeline[4].player)
    assert.are.equal(3, timeline[4].message.tick)
    assert.are.equal(Protocol.CHANNELS.SNAPSHOT, timeline[5].channel)
    assert.are.equal(player2, timeline[5].player)
    assert.are.equal(3, timeline[5].message.tick)

    -- 生产构建下 GM 自定义事件不注册，被静默忽略且不产出任何事件。

    assert.are.equal(Protocol.CHANNELS.REVIVE, timeline[6].channel)
    assert.are.equal(player1, timeline[6].player)
    assert.is_false(timeline[6].broadcast)
    assert.are.equal("batch-revive-p1", timeline[6].message.request_id)
    assert.is_false(timeline[6].message.ok)

    assert.are.equal(Protocol.CHANNELS.SNAPSHOT, timeline[7].channel)
    assert.are.equal(player1, timeline[7].player)
    assert.are.equal(6, timeline[7].message.tick)
    assert.are.equal(Protocol.CHANNELS.SNAPSHOT, timeline[8].channel)
    assert.are.equal(player2, timeline[8].player)
    assert.are.equal(6, timeline[8].message.tick)

    local outbound = fake:outbound(Protocol.CHANNELS.LEADERBOARD)
    assert.are.equal(4, #outbound)
    local by_player = { [player1] = {}, [player2] = {} }
    for _, sent in ipairs(outbound) do
      local message = assert(Protocol.decode_payload(sent.payload))
      local boards = assert(by_player[sent.player])
      assert.is_nil(boards[message.board])
      boards[message.board] = message
    end
    local kills = Protocol.LEADERBOARD_BOARDS.KILLS
    local revives = Protocol.LEADERBOARD_BOARDS.REVIVES
    assert.are.same(by_player[player1], by_player[player2])
    assert.are.same({ { rank = 1, account_id = "acc-history", value = 6 } }, by_player[player1][kills].entries)
    assert.are.equal(0, by_player[player1][kills].data_version)
    assert.are.same({}, by_player[player1][revives].entries)
    assert.are.equal(0, by_player[player1][revives].data_version)
    all_seqs[#all_seqs + 1] = by_player[player1][kills].seq
    all_seqs[#all_seqs + 1] = by_player[player1][revives].seq
    table.sort(all_seqs)
    for index, seq in ipairs(all_seqs) do
      assert.are.equal(index, seq)
    end
    local event_count = #fake:outbound(Protocol.CHANNELS.EVENT)
    fake:advance_time(ServerApp.Host.LEADERBOARD.REFRESH_COOLDOWN_S)
    assert.are.equal(event_count, #fake:outbound(Protocol.CHANNELS.EVENT))
    assert.are.equal(4, #fake:outbound(Protocol.CHANNELS.LEADERBOARD))
  end)

  it("双玩家同拍收包各自只收到本人裁剪快照与账号视图，无本地蛇玩家退化全量", function()
    local account_store = fake:account_store()
    account_store.data["acc-1"] = make_account_record(120, 310, {
      SNAKE_BODY = 2,
      SPEED = 0,
      SIZE = 0,
      MAGNET = 0,
      REVIVE_TIME_CARD = 0,
    }, 4, 1)
    account_store.data["acc-2"] = make_account_record(45, 680, {
      SNAKE_BODY = 0,
      SPEED = 3,
      SIZE = 0,
      MAGNET = 0,
      REVIVE_TIME_CARD = 0,
    }, 9, 2)
    account_store.data["acc-3"] = make_account_record(15, 50, nil, 1, 0)

    assert.is_true(ServerApp.Host.mount())
    local player1 = fake:make_player("acc-1")
    local player2 = fake:make_player("acc-2")
    local observer = fake:make_player("acc-3")
    fake:add_player(player1)
    fake:add_player(player2)
    fake:add_player(observer)

    send_command_as(fake, player1, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "iso-enter-1",
    }))
    send_command_as(fake, player2, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "iso-enter-2",
    }))
    send_command_as(fake, observer, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "iso-enter-3",
    }))
    send_command_as(fake, player1, select_color_message(2, "iso-color-1", 2))
    send_command_as(fake, player2, select_color_message(2, "iso-color-2", 9))
    fake:advance_time(SNAPSHOT_STEP_S)

    local initial_full = assert(latest_snapshot_for(fake, observer))
    local initial_snake1 = assert(find_snake_by_account(initial_full, "acc-1"))
    local initial_snake2 = assert(find_snake_by_account(initial_full, "acc-2"))

    local dir1_x, dir1_y = unit_direction_to(
      initial_snake1.x_m,
      initial_snake1.y_m,
      -CORNER_TARGET_M,
      -CORNER_TARGET_M
    )
    local dir2_x, dir2_y = unit_direction_to(
      initial_snake2.x_m,
      initial_snake2.y_m,
      CORNER_TARGET_M,
      CORNER_TARGET_M
    )
    send_command_as(fake, player1, Protocol.new_message(Protocol.MESSAGE_TYPES.DIRECTION_INPUT, 3, {
      direction_x = dir1_x,
      direction_y = dir1_y,
    }))
    send_command_as(fake, player2, Protocol.new_message(Protocol.MESSAGE_TYPES.DIRECTION_INPUT, 3, {
      direction_x = dir2_x,
      direction_y = dir2_y,
    }))

    local max_rounds = math.ceil(
      (Kernel.Config.SPAWN.PROTECTION_S * Kernel.Config.TICK_RATE) / SNAPSHOT_INTERVAL_TICKS
    ) - 1
    local separated = false
    for _ = 1, max_rounds do
      local full = assert(latest_snapshot_for(fake, observer))
      local snake1 = assert(find_snake_by_account(full, "acc-1"))
      local snake2 = assert(find_snake_by_account(full, "acc-2"))
      if min_distance_to_snake_m(snake1.x_m, snake1.y_m, snake2) > SEPARATION_TARGET_M
        and min_distance_to_snake_m(snake2.x_m, snake2.y_m, snake1) > SEPARATION_TARGET_M
      then
        separated = true
        break
      end
      fake:advance_time(SNAPSHOT_STEP_S)
    end
    assert.is_true(separated, "双玩家应在出生保护期内拉开超过 50m 裁剪半径")

    local outbound = fake:outbound(Protocol.CHANNELS.SNAPSHOT)
    local last_batch = {
      outbound[#outbound - 2],
      outbound[#outbound - 1],
      outbound[#outbound],
    }
    assert.are.equal(player1, last_batch[1].player)
    assert.are.equal(player2, last_batch[2].player)
    assert.are.equal(observer, last_batch[3].player)
    assert.is_nil(last_batch[1].broadcast)
    assert.is_nil(last_batch[2].broadcast)
    assert.is_nil(last_batch[3].broadcast)

    local snap1 = assert(Protocol.decode_payload(last_batch[1].payload))
    local snap2 = assert(Protocol.decode_payload(last_batch[2].payload))
    local snap3 = assert(Protocol.decode_payload(last_batch[3].payload))
    assert.are.equal(snap1.tick, snap2.tick)
    assert.are.equal(snap1.tick, snap3.tick)
    assert.are.equal(snap1.seq + 1, snap2.seq)
    assert.are.equal(snap2.seq + 1, snap3.seq)

    assert_clipped_snapshot(snap1, last_batch[1], {
      account_id = "acc-1",
      excluded_account_id = "acc-2",
      gold_beans = 120,
      paradise_coins = 310,
      lifetime_revive_count = 4,
      snake_body_level = 2,
      speed_level = 0,
    })
    assert_clipped_snapshot(snap2, last_batch[2], {
      account_id = "acc-2",
      excluded_account_id = "acc-1",
      gold_beans = 45,
      paradise_coins = 680,
      lifetime_revive_count = 9,
      snake_body_level = 0,
      speed_level = 3,
    })

    assert.is_nil(snap3.local_player)
    assert.is_not_nil(find_snake_by_account(snap3, "acc-1"))
    assert.is_not_nil(find_snake_by_account(snap3, "acc-2"))
  end)

  it("购买分流不占用普通指令序列，且同账号离场重入不受旧序列污染", function()
    local account_store = fake:account_store()
    account_store.data["acc-1"] = make_account_record(100, 100, nil, 0, 0)

    local shop_receipts = {}
    fake:remote(Protocol.CHANNELS.SHOP).OnClientEvent:Connect(function(envelope)
      local outbound = fake:outbound(Protocol.CHANNELS.SHOP)
      shop_receipts[#shop_receipts + 1] = {
        player = outbound[#outbound].player,
        message = assert(Protocol.decode_payload(envelope)),
      }
    end)

    assert.is_true(ServerApp.Host.mount())
    local player1 = fake:make_player("acc-1")
    local observer = fake:make_player("acc-2")
    fake:add_player(player1)
    fake:add_player(observer)

    send_command_as(fake, player1, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "route-enter-1",
    }))
    send_command_as(fake, observer, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "route-enter-2",
    }))
    send_command_as(fake, player1, select_color_message(2, "route-color-1", 4))
    fake:advance_time(SNAPSHOT_STEP_S)

    local before_turn_snap = assert(latest_snapshot_for(fake, player1))
    local snake_before = assert(find_snake_by_account(before_turn_snap, "acc-1"))

    -- 高 seq 购买请求走购买通道但不推进普通指令序列：后续 seq=3 的方向指令仍被接收。
    send_command_as(fake, player1, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 50, {
      request_id = "split-buy-high-seq",
      product = Protocol.UPGRADES.SNAKE_BODY,
    }))
    assert.are.equal(0, #fake.commodity_service.prompt_calls)
    assert.are.equal(1, #shop_receipts)
    assert.are.equal(player1, shop_receipts[1].player)
    assert.are.equal("split-buy-high-seq", shop_receipts[1].message.request_id)
    assert.is_false(shop_receipts[1].message.ok)
    assert.are.equal(Protocol.REJECTION_REASONS.INVALID_STATE, shop_receipts[1].message.reason)

    local turn_target_x = -math.sin(snake_before.heading_rad)
    local turn_target_y = math.cos(snake_before.heading_rad)
    send_command_as(fake, player1, Protocol.new_message(Protocol.MESSAGE_TYPES.DIRECTION_INPUT, 3, {
      direction_x = turn_target_x,
      direction_y = turn_target_y,
    }))
    fake:advance_time(SNAPSHOT_STEP_S)
    local after_turn_snap = assert(latest_snapshot_for(fake, player1))
    local snake_after = assert(find_snake_by_account(after_turn_snap, "acc-1"))
    assert.are_not.equal(snake_before.heading_rad, snake_after.heading_rad)

    -- 低于普通指令当前 seq 的购买请求也不被普通序列闸口吞掉，仍投递到购买处理器。
    send_command_as(fake, player1, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 1, {
      request_id = "split-buy-low-seq",
      product = Protocol.UPGRADES.SPEED,
    }))
    assert.are.equal(2, #shop_receipts)
    assert.are.equal("split-buy-low-seq", shop_receipts[2].message.request_id)

    local function count_snapshots_for(target)
      local count = 0
      local outbound = fake:outbound(Protocol.CHANNELS.SNAPSHOT)
      for i = 1, #outbound do
        if outbound[i].player == target then
          count = count + 1
        end
      end
      return count
    end
    local count_before_leave = count_snapshots_for(player1)
    fake:remove_player(player1)
    fake:advance_time(SNAPSHOT_STEP_S)
    assert.are.equal(count_before_leave, count_snapshots_for(player1))
    local after_leave_full = assert(latest_snapshot_for(fake, observer))
    assert.is_nil(find_snake_by_account(after_leave_full, "acc-1"))

    local player1_rejoin = fake:make_player("acc-1")
    fake:add_player(player1_rejoin)
    send_command_as(fake, player1_rejoin, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "rejoin-enter-1",
    }))
    send_command_as(fake, player1_rejoin, select_color_message(2, "rejoin-color-1", 11))
    fake:advance_time(SNAPSHOT_STEP_S)

    local after_rejoin_full = assert(latest_snapshot_for(fake, observer))
    local rejoined_snake = assert(find_snake_by_account(after_rejoin_full, "acc-1"))
    assert.are.equal(11, rejoined_snake.color_index)
    local rejoined_local = assert(latest_snapshot_for(fake, player1_rejoin))
    assert.is_not_nil(rejoined_local.local_player)
    assert.are.equal("acc-1", rejoined_local.local_player.account_id)
    assert.are.equal(0, rejoined_local.local_player.session_revive_count)

    fake:remove_player(player1_rejoin)
    assert.are.equal(1, fake.heartbeat:listener_count())
    fake:remove_player(observer)
    assert.are.equal(1, fake.heartbeat:listener_count())
    assert.is_true(ServerApp.Host.dispose())
    assert.are.equal(0, fake.heartbeat:listener_count())
  end)

  it("宿主全通道出站保持协议 v2、全局递增出站序号与重编码字节一致", function()
    local outbound_channels = {
      Protocol.CHANNELS.EVENT,
      Protocol.CHANNELS.REVIVE,
      Protocol.CHANNELS.SHOP,
      Protocol.CHANNELS.SNAPSHOT,
      Protocol.CHANNELS.LEADERBOARD,
    }

    local function run_session_and_capture(host_fake)
      local account_store = host_fake:account_store()
      account_store.data["acc-1"] = make_account_record(50, 100, nil, 1, 0)

      local captured = {}
      local seen = {}
      for i = 1, #outbound_channels do
        local channel = outbound_channels[i]
        host_fake:remote(channel).OnClientEvent:Connect(function(envelope)
          assert.is_table(envelope)
          assert.are.equal(2, envelope.version)
          assert.is_string(envelope.wire)
          local decoded = assert(Protocol.decode_payload(envelope))
          captured[#captured + 1] = {
            channel = channel,
            wire = envelope.wire,
            message = decoded,
          }
          seen[channel] = (seen[channel] or 0) + 1
        end)
      end

      assert.is_true(ServerApp.Host.mount())
      local player1 = host_fake:make_player("acc-1")
      host_fake:add_player(player1)

      send_command_as(host_fake, player1, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
        request_id = "seq-enter-1",
      }))
      send_command_as(host_fake, player1, select_color_message(2, "seq-color-1", 5))
      send_command_as(host_fake, player1, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 3, {
        request_id = "seq-revive-1",
        mode = Protocol.REVIVE_MODES.FREE,
      }))
      host_fake:advance_time(SNAPSHOT_STEP_S)

      send_command_as(host_fake, player1, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 4, {
        request_id = "seq-buy-1",
        product = Protocol.UPGRADES.SNAKE_BODY,
      }))
      local ok, _, err = ServerApp.Host.refresh_leaderboard(Protocol.LEADERBOARD_BOARDS.REVIVES)
      assert.is_true(ok, tostring(err))
      return captured, seen
    end

    local stream, seen_channels = run_session_and_capture(fake)

    for i = 1, #outbound_channels do
      local channel = outbound_channels[i]
      assert.is_true((seen_channels[channel] or 0) >= 1, "缺少出站通道: " .. channel)
    end

    local max_decimals = Protocol.SNAPSHOT.POSITION_DECIMALS
    local snapshot_decimal_fields = { "x_m", "y_m", "heading_rad" }
    for i = 1, #stream do
      local item = stream[i]
      assert.are.equal(2, item.message.version)
      assert.are.equal(item.channel, item.message.channel)
      assert.are.equal(i, item.message.seq)
      if item.channel == Protocol.CHANNELS.SNAPSHOT then
        local matched_fields = 0
        for field_index = 1, #snapshot_decimal_fields do
          local field_name = snapshot_decimal_fields[field_index]
          local pattern = '"' .. field_name .. '":%-?%d+%.(%d+)'
          for frac in item.wire:gmatch(pattern) do
            matched_fields = matched_fields + 1
            assert.is_true(#frac <= max_decimals, field_name .. " 小数位超出三位定标")
          end
        end
        assert.is_true(matched_fields > 0)
        local reencoded = assert(Protocol.encode(item.message))
        assert.are.same(item.message, assert(Protocol.decode(reencoded)))
      else
        assert.are.equal(item.wire, assert(Protocol.encode(item.message)))
      end
    end

    assert.is_true(ServerApp.Host.dispose())
    fake:uninstall()
    fake = FakeHost.new()
    fake:install()
    local replay_stream = run_session_and_capture(fake)
    assert.are.equal(#stream, #replay_stream)
    for i = 1, #stream do
      assert.are.equal(stream[i].channel, replay_stream[i].channel)
      assert.are.equal(stream[i].wire, replay_stream[i].wire)
    end
  end)
end)
