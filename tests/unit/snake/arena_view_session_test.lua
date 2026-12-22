local Protocol = require("common.arena_messages.api").Protocol
local Kernel = require("common.arena_rules.api")
local ArenaViewApi = require("client.arena_view.api")
local ClientApp = require("client.gate.api")
local FakeVisualFactory = require("tests.support.fake_visual_factory")
local FakeHost = require("tests.support.fake_host")
local FakeWorld = require("tests.support.fake_world")

local CLIENT_FRAME_DT_S = 1 / 60
local GOLDEN_BELL_TICKS = assert(math.tointeger(
  Kernel.Config.SKILLS.GoldenBell.DURATION_S * Kernel.Config.TICK_RATE
))
local INK_BOMB_FLIGHT_TICKS = assert(math.tointeger(
  Kernel.Config.SKILLS.InkBomb.FLIGHT_S * Kernel.Config.TICK_RATE
))

local function make_snake(account_id, golden_bell_ticks, entity_id)
  return {
    entity_id = entity_id or 7,
    kind = Protocol.ENTITY_KINDS.PLAYER,
    account_id = account_id,
    color_index = 3,
    x_m = 12,
    y_m = -8,
    heading_rad = 0,
    score = 10,
    segments = {},
    attributes = { speed_tier = 0, size_tier = 0, magnet_tier = 0 },
    buffs = {
      speed_boots_ticks = 0,
      giantize_ticks = 0,
      vacuum_ticks = 0,
      golden_bell_ticks = golden_bell_ticks or 0,
      protection_ticks = 0,
      mud_slowed = false,
    },
    leaving = false,
  }
end

local function make_snapshot(seq, tick, snakes)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.SNAPSHOT, seq, {
    tick = tick,
    snakes = snakes or {},
    pickups = {},
    placed = {},
    projectiles = {},
    effects = {},
    revive_waiting = {},
  })
end

local function make_event(seq, events)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.EVENT, seq, { events = events })
end

describe("client ArenaView 无头会话", function()
  it("整条会话只解析一次共享外观配置", function()
    local color_reads = 0
    local rgb_values = { r = 10, g = 20, b = 30 }
    local rgb = setmetatable({}, {
      __index = function(_, key)
        color_reads = color_reads + 1
        return rgb_values[key]
      end,
    })
    local arena_view = ArenaViewApi.ArenaView.new({
      config = {
        palette = {
          { index = 1, rgb = rgb },
        },
      },
    })
    assert.is_not_nil(arena_view)
    assert.are.equal(3, color_reads)
  end)

  it("复用只读视图并在补设本地账号后立即刷新相机目标", function()
    assert.is_not_nil(ArenaViewApi.ArenaView)
    local arena_view = ArenaViewApi.ArenaView.new()
    local initial_view = arena_view:view()
    assert.is_nil(initial_view.local_entity_id)
    assert.is_false(initial_view.camera.has_target)

    assert.is_true(arena_view:receive_message(make_snapshot(1, 10, {
      make_snake("acc-1"),
    })))
    assert.are.equal(10, arena_view:view().latest_tick)
    assert.are.equal(12, arena_view:view().snakes[1].x_m)
    assert.is_nil(arena_view:view().local_entity_id)

    arena_view:set_local_account_id("acc-1")
    local resolved_view = arena_view:view()
    assert.are.equal(7, resolved_view.local_entity_id)
    assert.is_true(resolved_view.camera.has_target)
    assert.are.equal(12, resolved_view.camera.x_m)
    assert.are.equal(-8, resolved_view.camera.y_m)
    assert.are.equal(initial_view, resolved_view)
    assert.are.equal(initial_view, arena_view:advance(CLIENT_FRAME_DT_S))
    assert.has_error(function()
      resolved_view.latest_tick = 99
    end)
    local _, camera_iterator_state = pairs(resolved_view.camera)
    assert.are.equal(resolved_view.camera, camera_iterator_state)
    assert.has_error(function()
      camera_iterator_state.x_m = 777
    end)
    assert.are.equal(12, resolved_view.camera.x_m)
  end)

  it("公开纯数据入口原子拒绝非法技能字段且不消费快照序号", function()
    local arena_view = ArenaViewApi.ArenaView.new()
    assert.is_true(arena_view:receive_message(make_snapshot(1, 60)))
    local malformed = make_snapshot(2, 61)
    malformed.projectiles = 42

    local accepted, error_code = arena_view:receive_message(malformed)
    assert.is_false(accepted)
    assert.are.equal("invalid_field", error_code)
    assert.are.equal(60, arena_view:view().latest_tick)
    assert.is_true(arena_view:receive_message(make_snapshot(2, 61)))
    assert.are.equal(61, arena_view:view().latest_tick)
  end)
end)

describe("client ArenaView 双流生命周期", function()
  it("工厂在构造与延迟挂接入口一致校验且整会话只允许一份", function()
    local invalid_view, invalid_error = ArenaViewApi.ArenaView.new({ factory = 42 })
    assert.is_nil(invalid_view)
    assert.are.equal("invalid_visual_factory", invalid_error)

    local first_factory = FakeVisualFactory.new()
    local second_factory = FakeVisualFactory.new()
    local arena_view = assert(ArenaViewApi.ArenaView.new({ factory = first_factory }))
    assert.is_true(arena_view:receive_message(make_snapshot(1, 60, {
      make_snake("acc-1"),
    })))
    local create_count = first_factory.create_count
    assert.is_true(arena_view:attach_factory(first_factory))
    assert.are.equal(create_count, first_factory.create_count)
    local attached, attach_error = arena_view:attach_factory(second_factory)
    assert.is_false(attached)
    assert.are.equal("factory_already_attached", attach_error)
    assert.are.equal(0, second_factory.create_count)
  end)

  it("延迟挂接同一工厂立即补建两条独立流并幂等释放", function()
    local arena_view = ArenaViewApi.ArenaView.new()
    assert.is_true(arena_view:receive_message(make_snapshot(1, 60, {
      make_snake("acc-1", GOLDEN_BELL_TICKS),
    })))
    local factory = FakeVisualFactory.new()

    assert.is_true(arena_view:attach_factory(factory))
    assert.are.equal(2, factory.active_count)
    local head = factory:find_active("SnakeHead")
    local shield = factory:find_active("GoldenBellShield")
    assert.are.equal(1, head.id)
    assert.are.equal(1, shield.id)
    assert.are_not.equal(head, shield)

    assert.is_true(arena_view:attach_factory(factory))
    assert.are.equal(2, factory.create_count)
    assert.is_true(arena_view:dispose())
    assert.is_true(arena_view:dispose())
    assert.are.equal(0, factory.active_count)
    assert.are.equal(2, factory.destroy_count)
    assert.is_true(head.destroyed)
    assert.is_true(shield.destroyed)
  end)

  it("旧快照不穿透技能流而事件直通且不冗余同步实体流", function()
    local arena_view = ArenaViewApi.ArenaView.new()
    local factory = FakeVisualFactory.new()
    assert.is_true(arena_view:attach_factory(factory))
    assert.is_true(arena_view:receive_message(make_snapshot(2, 61, {
      make_snake("acc-1", GOLDEN_BELL_TICKS),
    })))
    local head = factory:find_active("SnakeHead")
    local shield = factory:find_active("GoldenBellShield")
    local entity_update_count = head.update_count

    local accepted, error_code = arena_view:receive_message(make_snapshot(1, 62, {
      make_snake("acc-1", 0),
    }))
    assert.is_false(accepted)
    assert.are.equal("stale_snapshot", error_code)
    assert.is_true(shield.active)
    assert.are.equal(entity_update_count, head.update_count)

    accepted = arena_view:receive_message(make_event(3, {
      {
        event_type = Protocol.EVENT_TYPES.SKILL_CAST,
        tick = 62,
        entity_id = 7,
        skill = Protocol.SKILLS.INK_BOMB,
        x_m = 0,
        y_m = 0,
        heading_rad = 0,
        target_x_m = 20,
        target_y_m = 0,
        radius_m = 5,
        duration_ticks = INK_BOMB_FLIGHT_TICKS,
      },
    }))
    assert.is_false(accepted)
    assert.is_not_nil(factory:find_active("InkBombWarning"))
    assert.are.equal(entity_update_count, head.update_count)
  end)

  it("较新事件不阻断随后到达的较旧有效快照且两流一致对账", function()
    local factory = FakeVisualFactory.new()
    local arena_view = ArenaViewApi.ArenaView.new({ factory = factory })
    assert.is_true(arena_view:receive_message(make_snapshot(1, 60, {
      make_snake("acc-1", GOLDEN_BELL_TICKS, 7),
    })))
    local old_shield = factory:find_active("GoldenBellShield")
    assert.is_false(arena_view:receive_message(make_event(3, {
      {
        event_type = Protocol.EVENT_TYPES.SKILL_CAST,
        tick = 64,
        entity_id = 7,
        skill = Protocol.SKILLS.INK_BOMB,
        x_m = 0,
        y_m = 0,
        heading_rad = 0,
        target_x_m = 20,
        target_y_m = 0,
        radius_m = 5,
        duration_ticks = INK_BOMB_FLIGHT_TICKS,
      },
    })))
    assert.is_not_nil(factory:find_active("InkBombWarning"))

    assert.is_true(arena_view:receive_message(make_snapshot(2, 63, {
      make_snake("acc-2", 0, 8),
    })))
    assert.is_true(old_shield.destroyed)
    assert.is_not_nil(factory:find_active("SnakeHead"))
    assert.are.equal(8, factory:find_active("SnakeHead").descriptor.entity_id)
    assert.is_not_nil(factory:find_active("InkBombWarning"))
    assert.are.equal(63, arena_view:view().latest_tick)
  end)

  it("两流渲染异常分别隔离且不阻断相机推进", function()
    local function new_failing_factory(fail_kind)
      local factory = FakeVisualFactory.new()
      local create = factory.create
      function factory:create(descriptor)
        if descriptor.kind == fail_kind then
          error("simulated_render_failure")
        end
        return create(self, descriptor)
      end
      return factory
    end

    local skill_factory = new_failing_factory("GoldenBellShield")
    local skill_failure_view = ArenaViewApi.ArenaView.new({
      local_account_id = "acc-1",
      factory = skill_factory,
    })
    assert.is_true(skill_failure_view:receive_message(make_snapshot(1, 60, {
      make_snake("acc-1", GOLDEN_BELL_TICKS),
    })))
    assert.is_not_nil(skill_factory:find_active("SnakeHead"))
    assert.are.equal(0, #skill_factory:active_records("GoldenBellShield"))
    assert.is_true(skill_failure_view:advance(CLIENT_FRAME_DT_S).camera.has_target)

    local entity_factory = new_failing_factory("SnakeHead")
    local entity_failure_view = ArenaViewApi.ArenaView.new({
      local_account_id = "acc-1",
      factory = entity_factory,
    })
    assert.is_true(entity_failure_view:receive_message(make_snapshot(1, 60, {
      make_snake("acc-1", GOLDEN_BELL_TICKS),
    })))
    assert.is_true(entity_failure_view:advance(CLIENT_FRAME_DT_S).camera.has_target)
    assert.are.equal(12, entity_failure_view:view().camera.x_m)
    assert.are.equal(0, #entity_factory:active_records("SnakeHead"))
    assert.is_not_nil(entity_factory:find_active("GoldenBellShield"))
  end)

  it("注入工厂在创建与更新时收到实体和技能只读描述符", function()
    local factory = FakeVisualFactory.new({ assert_read_only = true })
    local arena_view = ArenaViewApi.ArenaView.new({ factory = factory })
    assert.is_true(arena_view:receive_message(make_snapshot(1, 60, {
      make_snake("acc-1", GOLDEN_BELL_TICKS),
    })))
    assert.is_not_nil(factory:find_active("SnakeHead"))
    assert.is_not_nil(factory:find_active("GoldenBellShield"))
    arena_view:advance(CLIENT_FRAME_DT_S)
    assert.is_true(arena_view:receive_message(make_snapshot(2, 61, {
      make_snake("acc-1", GOLDEN_BELL_TICKS - 1),
    })))
  end)

  it("巨大化蛇头蛇节与护盾共享同一直径投影", function()
    local factory = FakeVisualFactory.new()
    local arena_view = ArenaViewApi.ArenaView.new({ factory = factory })
    local snake = make_snake("acc-1", GOLDEN_BELL_TICKS)
    snake.buffs.giantize_ticks = 30
    snake.segments = { { x_m = 11, y_m = -8 } }
    assert.is_true(arena_view:receive_message(make_snapshot(1, 60, { snake })))
    local diameter_m = factory:find_active("SnakeHead").descriptor.diameter_m
    assert.are.equal(diameter_m, factory:find_active("SnakeSegment").descriptor.diameter_m)
    assert.are.equal(diameter_m, factory:find_active("GoldenBellShield").descriptor.diameter_m)
  end)

  it("销毁逐句柄隔离且失败后保留待释放句柄供幂等重试", function()
    local factory = FakeVisualFactory.new()
    local arena_view = ArenaViewApi.ArenaView.new({ factory = factory })
    assert.is_true(arena_view:receive_message(make_snapshot(1, 60, {
      make_snake("acc-1", 0, 7),
      make_snake("acc-2", 0, 8),
    })))
    local records = factory:active_records("SnakeHead")
    assert.are.equal(2, #records)
    records[1].destroy_error = "simulated_destroy_failure"

    local disposed, dispose_error = arena_view:dispose()
    assert.is_false(disposed)
    assert.are.equal("render_dispose_failed", dispose_error)
    assert.is_false(records[1].destroyed)
    assert.is_true(records[2].destroyed)
    assert.are.equal(1, records[1].destroy_attempt_count)

    assert.is_true(arena_view:dispose())
    assert.is_true(records[1].destroyed)
    assert.are.equal(2, records[1].destroy_attempt_count)
    assert.are.equal(0, factory.active_count)
    assert.is_true(arena_view:dispose())
    assert.are.equal(2, records[1].destroy_attempt_count)
  end)
end)

describe("client ArenaView 宿主集成", function()
  local fake
  local restore_world

  before_each(function()
    ClientApp.Bootstrap.dispose()
    fake = FakeHost.new()
    fake:install()
  end)

  after_each(function()
    if restore_world ~= nil then
      restore_world()
      restore_world = nil
    end
    ClientApp.Bootstrap.dispose()
    fake:uninstall()
  end)

  it("World 就绪而 UI 未就绪时自动补挂一次且不重复换厂", function()
    local previous_world = _G.World
    local previous_vector3 = _G.Vector3
    local previous_color3 = _G.Color3
    local previous_cframe = _G.CFrame
    _G.World = nil
    _G.Vector3 = nil
    _G.Color3 = nil
    _G.CFrame = nil
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1", auto_mount = true }))
    local snapshot = make_snapshot(1, 60)
    snapshot.pickups = {
      {
        entity_id = 94,
        pickup_kind = Protocol.PICKUP_KINDS.FOOD5,
        x_m = 6,
        y_m = 7,
        pool = Protocol.PICKUP_POOLS.NATURAL,
      },
    }
    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(assert(Protocol.encode(snapshot)))
    local world
    local restore_fake_world
    world, restore_fake_world = FakeWorld.install(fake)
    restore_world = function()
      restore_fake_world()
      _G.World = previous_world
      _G.Vector3 = previous_vector3
      _G.Color3 = previous_color3
      _G.CFrame = previous_cframe
    end
    fake:advance_frame(CLIENT_FRAME_DT_S)
    assert.are.equal(1, #world.created)

    assert.is_true(ClientApp.Bootstrap.attach_visual_factory())
    assert.are.equal(1, #world.created)
    restore_world()
    restore_world = nil
  end)

  it("手动挂接同一工厂同时驱动两流并公开宿主只读视图", function()
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1" }))
    local factory = FakeVisualFactory.new()
    local invalid_attached, invalid_error = ClientApp.Bootstrap.attach_visual_factory({ factory = 42 })
    assert.is_nil(invalid_attached)
    assert.are.equal("invalid_visual_factory", invalid_error)
    assert.is_true(ClientApp.Bootstrap.attach_visual_factory(factory))
    assert.is_true(ClientApp.Bootstrap.attach_visual_factory(factory))
    assert.are.equal(0, factory.create_count)
    local snake = make_snake(Kernel.AccountToken.encode("acc-1"), GOLDEN_BELL_TICKS)

    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(assert(Protocol.encode(
      make_snapshot(1, 60, { snake })
    )))
    assert.is_not_nil(factory:find_active("SnakeHead"))
    assert.is_not_nil(factory:find_active("GoldenBellShield"))
    local view = assert(ClientApp.Bootstrap.view())
    assert.are.equal(7, view.local_entity_id)
    assert.is_true(view.camera.has_target)
    assert.has_error(function()
      view.latest_tick = 99
    end)

    assert.is_true(ClientApp.Bootstrap.dispose())
    assert.is_nil(ClientApp.Bootstrap.view())
    assert.are.equal(0, factory.active_count)
  end)
end)
