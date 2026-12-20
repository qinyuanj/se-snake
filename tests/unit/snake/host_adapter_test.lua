local FakeHost = require("tests.support.fake_host")
local Kernel = require("common.kernel.api")
local Protocol = require("common.protocol.api").Protocol
local ServerApp = require("server.app.api")
local ClientApp = require("client.app.api")

local FIXED_STEP_S = 1 / Kernel.Config.TICK_RATE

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

describe("server.app Host 宿主适配", function()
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

  it("mount 与 dispose 幂等并释放定时器与网络订阅", function()
    local snapshot_count = 0
    fake:remote(Protocol.CHANNELS.SNAPSHOT).OnClientEvent:Connect(function()
      snapshot_count = snapshot_count + 1
    end)

    assert.is_true(ServerApp.Host.mount())
    assert.is_true(ServerApp.Host.mount())
    assert.are.equal(1, fake.heartbeat:listener_count())
    assert.are.equal(1, fake:remote(Protocol.CHANNELS.COMMAND).OnServerEvent:listener_count())
    fake:advance_time(FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)
    assert.are.equal(1, snapshot_count)

    assert.is_true(ServerApp.Host.dispose())
    assert.is_true(ServerApp.Host.dispose())
    assert.are.equal(0, fake.heartbeat:listener_count())
    assert.are.equal(0, fake:remote(Protocol.CHANNELS.COMMAND).OnServerEvent:listener_count())
    fake:advance_time(FIXED_STEP_S * Kernel.Config.TICK_RATE)
    assert.are.equal(1, snapshot_count)

    assert.is_true(ServerApp.Host.mount())
    assert.are.equal(1, fake.heartbeat:listener_count())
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
    assert.is_true(ServerApp.Host.broadcast(message))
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
end)
