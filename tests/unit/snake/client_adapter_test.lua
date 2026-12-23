local FakeHost = require("tests.support.fake_host")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local ClientApp = require("client.gate.api")
local ServerApp = require("server.gate.api")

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
local SERVER_TO_CLIENT_CHANNELS = {
  Protocol.CHANNELS.SNAPSHOT,
  Protocol.CHANNELS.EVENT,
  Protocol.CHANNELS.REVIVE,
  Protocol.CHANNELS.SHOP,
  Protocol.CHANNELS.LEADERBOARD,
}

local function snapshot_message(seq, tick)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.SNAPSHOT, seq, {
    tick = tick,
    snakes = {},
    pickups = {},
    placed = {},
    projectiles = {},
    effects = {},
    revive_waiting = {},
  })
end

local function enter_room_message(seq, request_id)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, seq, {
    request_id = request_id,
  })
end

local function select_color_message(seq, request_id, color_index)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, seq, {
    request_id = request_id,
    color_index = color_index,
  })
end

describe("client.gate Bootstrap 消息通道", function()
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

  it("init 与 dispose 幂等并释放全部网络订阅与监听器", function()
    local received = {}
    local handle = ClientApp.Bootstrap.on_message(function(message)
      received[#received + 1] = message
    end)

    local ok, err = ClientApp.Bootstrap.send(enter_room_message(1, "before-init"))
    assert.is_false(ok)
    assert.are.equal("not_initialized", err)

    assert.is_true(ClientApp.Bootstrap.init())
    assert.is_true(ClientApp.Bootstrap.init())
    for _, channel in ipairs(SERVER_TO_CLIENT_CHANNELS) do
      assert.are.equal(1, fake:remote(channel).OnClientEvent:listener_count(), channel)
    end
    assert.are.equal(0, fake:remote(Protocol.CHANNELS.COMMAND).OnClientEvent:listener_count())

    local wire = assert(Protocol.encode(snapshot_message(1, 3)))
    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(wire)
    assert.are.equal(1, #received)
    assert.are.equal(3, received[1].tick)

    assert.is_true(ClientApp.Bootstrap.dispose())
    assert.is_true(ClientApp.Bootstrap.dispose())
    for _, channel in ipairs(SERVER_TO_CLIENT_CHANNELS) do
      assert.are.equal(0, fake:remote(channel).OnClientEvent:listener_count(), channel)
    end
    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(wire)
    assert.are.equal(1, #received)
    handle:dispose()

    assert.is_true(ClientApp.Bootstrap.init())
    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(wire)
    assert.are.equal(1, #received)
    local fresh = {}
    ClientApp.Bootstrap.on_message(function(message)
      fresh[#fresh + 1] = message
    end)
    local next_wire = assert(Protocol.encode(snapshot_message(2, 4)))
    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(next_wire)
    assert.are.equal(1, #fresh)
    assert.are.equal(4, fresh[1].tick)
  end)

  it("消息通道仅分发当前版本的合法协议消息并隔离坏负载", function()
    assert.is_true(ClientApp.Bootstrap.init())
    local messages = {}
    ClientApp.Bootstrap.on_message(function(message)
      messages[#messages + 1] = message
    end)
    local after_error = 0
    ClientApp.Bootstrap.on_message(function()
      error("listener boom")
    end)
    ClientApp.Bootstrap.on_message(function()
      after_error = after_error + 1
    end)

    local snapshot_wire = assert(Protocol.encode(snapshot_message(1, 5)))
    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(snapshot_wire)
    assert.are.equal(1, #messages)
    assert.are.equal(5, messages[1].tick)
    assert.are.equal(1, after_error)

    local event_wire = assert(Protocol.encode(Protocol.new_message(
      Protocol.MESSAGE_TYPES.EVENT,
      2,
      {
        events = {
          {
            event_type = Protocol.EVENT_TYPES.GM_INJECT,
            tick = 1,
            action = "inspect",
          },
        },
      }
    )))
    fake:remote(Protocol.CHANNELS.EVENT):FireAllClients(event_wire)
    assert.are.equal(2, #messages)
    assert.are.equal(Protocol.MESSAGE_TYPES.EVENT, messages[2].type)

    local mismatched_wire = assert(snapshot_wire:gsub('"version":2', '"version":3', 1))
    assert.are_not.equal(snapshot_wire, mismatched_wire)
    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(mismatched_wire)
    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients("not-json")
    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients({ version = Protocol.VERSION + 1 })
    fake:remote(Protocol.CHANNELS.EVENT):FireAllClients(snapshot_wire)
    assert.are.equal(2, #messages)
    assert.are.equal(2, after_error)
  end)

  it("Bootstrap.send 仅编码并发送当前协议的指令消息", function()
    assert.is_true(ClientApp.Bootstrap.init())
    local sent = {}
    fake:remote(Protocol.CHANNELS.COMMAND).OnServerEvent:Connect(function(player, wire)
      sent[#sent + 1] = {
        player = player,
        message = assert(Protocol.decode(wire)),
      }
    end)

    assert.is_true(ClientApp.Bootstrap.send(enter_room_message(1, "enter-1")))
    assert.are.equal(1, #sent)
    assert.are.equal(fake.local_player, sent[1].player)
    assert.are.equal(Protocol.MESSAGE_TYPES.ENTER_ROOM, sent[1].message.type)
    assert.are.equal(1, sent[1].message.seq)

    local ok, err = ClientApp.Bootstrap.send("not-a-message")
    assert.is_false(ok)
    assert.are.equal(Protocol.ERRORS.INVALID_PAYLOAD, err)

    local mismatched = enter_room_message(2, "enter-version")
    mismatched.version = Protocol.VERSION + 1
    ok, err = ClientApp.Bootstrap.send(mismatched)
    assert.is_false(ok)
    assert.are.equal(Protocol.ERRORS.VERSION_MISMATCH, err)

    ok, err = ClientApp.Bootstrap.send(snapshot_message(3, 0))
    assert.is_false(ok)
    assert.are.equal(Protocol.ERRORS.CHANNEL_MISMATCH, err)
    assert.are.equal(1, #sent)

    assert.is_true(ClientApp.Bootstrap.dispose())
    ok, err = ClientApp.Bootstrap.send(enter_room_message(4, "after-dispose"))
    assert.is_false(ok)
    assert.are.equal("not_initialized", err)
  end)
end)

describe("双端宿主适配经 FakeHost 的最小链路", function()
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

  it("客户端发送进房与选色指令，服务端步进后广播事件与快照并由客户端解码", function()
    assert.is_true(ServerApp.Host.mount())
    assert.is_true(ClientApp.Bootstrap.init())
    local received = {}
    local leaderboard_received = {}
    ClientApp.Bootstrap.on_message(function(message)
      if message.type == Protocol.MESSAGE_TYPES.LEADERBOARD then
        leaderboard_received[#leaderboard_received + 1] = message
      else
        received[#received + 1] = message
      end
    end)

    local request = enter_room_message(1, "enter-e2e")
    local valid_wire = assert(Protocol.encode(request))
    assert.is_true(ClientApp.Bootstrap.send(request))
    fake:advance_time(FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)

    assert.are.equal(1, #received)
    assert.are.equal(Protocol.MESSAGE_TYPES.SNAPSHOT, received[1].type)
    assert.are.equal(0, #received[1].snakes)

    local color_request = select_color_message(2, "color-e2e", 7)
    assert.is_true(ClientApp.Bootstrap.send(color_request))
    fake:advance_time(FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)

    assert.are.equal(3, #received)
    assert.are.equal(Protocol.MESSAGE_TYPES.EVENT, received[2].type)
    assert.are.equal(Protocol.EVENT_TYPES.SPAWN, received[2].events[1].event_type)
    assert.are.equal(Protocol.MESSAGE_TYPES.SNAPSHOT, received[3].type)
    assert.are.equal(1, player_count(received[3]))
    assert.are.equal("acc-1", received[3].snakes[1].account_id)
    assert.are.equal(7, received[3].snakes[1].color_index)
    assert.is_true(#leaderboard_received >= 2, "选色确认后应收到人屠榜与复活榜自动推送")

    local mismatched_wire = assert(valid_wire:gsub('"version":2', '"version":3', 1))
    assert.are_not.equal(valid_wire, mismatched_wire)
    fake:remote(Protocol.CHANNELS.COMMAND):FireServer(mismatched_wire)
    fake:advance_time(FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)
    assert.are.equal(4, #received)
    assert.are.equal(Protocol.MESSAGE_TYPES.SNAPSHOT, received[4].type)
    assert.are.equal(1, player_count(received[4]))

    assert.is_true(ServerApp.Host.dispose())
    assert.is_true(ClientApp.Bootstrap.dispose())
    assert.are.equal(0, fake.heartbeat:listener_count())
    assert.are.equal(0, fake:remote(Protocol.CHANNELS.COMMAND).OnServerEvent:listener_count())
    for _, channel in ipairs(SERVER_TO_CLIENT_CHANNELS) do
      assert.are.equal(0, fake:remote(channel).OnClientEvent:listener_count(), channel)
    end
  end)
end)
