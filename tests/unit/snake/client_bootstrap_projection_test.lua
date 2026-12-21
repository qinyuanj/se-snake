local FakeHost = require("tests.support.fake_host")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local ClientApp = require("client.gate.api")

local TICK_S = 1 / Kernel.Config.TICK_RATE

local function make_snake(opts)
  opts = opts or {}
  return {
    entity_id = opts.entity_id or 7,
    kind = "player",
    account_id = opts.account_id or "acc-1",
    color_index = 3,
    x_m = opts.x_m or 0,
    y_m = opts.y_m or 0,
    heading_rad = 0,
    score = opts.score or 10,
    segments = opts.segments or {},
    attributes = { speed_tier = 0, size_tier = 0, magnet_tier = 0 },
    buffs = {
      speed_boots_ticks = 0,
      giantize_ticks = 0,
      vacuum_ticks = 0,
      golden_bell_ticks = 0,
      protection_ticks = 0,
      mud_slowed = false,
    },
    leaving = false,
  }
end

local function make_snapshot(seq, tick, snakes, extra)
  local fields = {
    tick = tick,
    snakes = snakes or {},
    pickups = {},
    placed = {},
    projectiles = {},
    effects = {},
    revive_waiting = {},
  }
  if extra ~= nil then
    for key, value in pairs(extra) do
      fields[key] = value
    end
  end
  return Protocol.new_message(Protocol.MESSAGE_TYPES.SNAPSHOT, seq, fields)
end

describe("client.gate Bootstrap 投影与输入集成", function()
  local fake

  before_each(function()
    ClientApp.Bootstrap.dispose()
    fake = FakeHost.new()
    fake:install()
  end)

  after_each(function()
    ClientApp.Bootstrap.dispose()
    fake:uninstall()
  end)

  it("初始化后自动投影下行快照，advance 同步推进插值与相机", function()
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1" }))
    local projection = assert(ClientApp.Bootstrap.projection())
    assert.is_table(projection)

    local wire_one = assert(Protocol.encode(make_snapshot(1, 10, {
      make_snake({ entity_id = 7, x_m = 0, y_m = 0 }),
    })))
    local wire_two = assert(Protocol.encode(make_snapshot(2, 12, {
      make_snake({
        entity_id = 7,
        x_m = 2,
        y_m = 4,
        segments = { { x_m = 1, y_m = 4 } },
      }),
    })))
    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(wire_one)
    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(wire_two)
    assert.are.equal(12, projection:view().latest_tick)
    assert.are.equal(0, projection:view().snakes[1].x_m)

    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(wire_one:gsub('"version":2', '"version":3', 1))
    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients("not-json")
    assert.are.equal(12, projection:view().latest_tick)

    assert.is_true(ClientApp.Bootstrap.advance(TICK_S))
    assert.are.equal(11, projection:view().render_tick)
    assert.are.equal(1, projection:view().snakes[1].x_m)
    assert.are.equal(2, projection:view().snakes[1].y_m)
    assert.are.equal(1, projection:view().camera.x_m)
    assert.are.equal(2, projection:view().camera.y_m)

    assert.is_true(ClientApp.Bootstrap.dispose())
    assert.is_nil(ClientApp.Bootstrap.projection())
    assert.is_nil(ClientApp.Bootstrap.input())
    assert.is_false(ClientApp.Bootstrap.advance(TICK_S))
  end)

  it("输入控制器经 Bootstrap 发送合法指令且不本地改写投影", function()
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1" }))
    local projection = assert(ClientApp.Bootstrap.projection())
    local input = assert(ClientApp.Bootstrap.input())

    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(assert(Protocol.encode(make_snapshot(
      1,
      10,
      { make_snake({ entity_id = 7, x_m = 1, y_m = 2 }) },
      {
        local_player = {
          entity_id = 7,
          account_id = "acc-1",
          gold_beans = 100,
          paradise_coins = 50,
          lifetime_revive_count = 0,
          session_revive_count = 1,
          upgrades = {
            SNAKE_BODY = 1,
            SPEED = 0,
            SIZE = 0,
            MAGNET = 0,
            REVIVE_TIME_CARD = 0,
          },
          revive = {
            remaining_ticks = 120,
            total_ticks = 240,
            available_modes = { "free", "keep_revive" },
          },
        },
      }
    ))))
    local before = projection:view()
    assert.are.equal(120, before.local_player.revive.remaining_ticks)
    assert.are.equal(100, before.local_player.gold_beans)
    assert.are.equal(1, before.local_player.upgrades.SNAKE_BODY)

    local outbound = {}
    fake:remote(Protocol.CHANNELS.COMMAND).OnServerEvent:Connect(function(player, wire)
      outbound[#outbound + 1] = { player = player, payload = wire }
    end)

    assert.is_true(input:set_direction(1, 0))
    assert.is_true(input:choose_revive("keep_revive"))
    assert.is_true(input:purchase_request("SNAKE_BODY"))

    assert.are.equal(3, #outbound)
    assert.are.equal(fake.local_player, outbound[1].player)
    local direction = assert(Protocol.decode(outbound[1].payload))
    assert.are.equal(Protocol.MESSAGE_TYPES.DIRECTION_INPUT, direction.type)
    assert.are.equal(1, direction.direction_x)
    assert.are.equal(0, direction.direction_y)
    local revive = assert(Protocol.decode(outbound[2].payload))
    assert.are.equal(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, revive.type)
    assert.are.equal("keep_revive", revive.mode)
    local purchase = assert(Protocol.decode(outbound[3].payload))
    assert.are.equal(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, purchase.type)
    assert.are.equal("SNAKE_BODY", purchase.product)

    local after = projection:view()
    assert.are.equal(120, after.local_player.revive.remaining_ticks)
    assert.are.equal(100, after.local_player.gold_beans)
    assert.are.equal(1, after.local_player.upgrades.SNAKE_BODY)
  end)
end)
