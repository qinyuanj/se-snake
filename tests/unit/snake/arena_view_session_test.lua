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
local FIRE_RING_EFFECT_TICKS = assert(math.tointeger(
  Kernel.Config.SKILLS.FireRing.EXPAND_EFFECT_DURATION_S * Kernel.Config.TICK_RATE
))
local SCALPEL_EFFECT_TICKS = assert(math.tointeger(
  Kernel.Config.SKILLS.Scalpel.SLASH_EFFECT_DURATION_S * Kernel.Config.TICK_RATE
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

local function make_snapshot(seq, tick, snakes, effects)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.SNAPSHOT, seq, {
    tick = tick,
    snakes = snakes or {},
    pickups = {},
    placed = {},
    projectiles = {},
    effects = effects or {},
  })
end

local function make_event(seq, events)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.EVENT, seq, { events = events })
end

describe("client ArenaView 无头会话", function()
  it("公开纯数据入口原子拒绝非法投射物类型且不消费快照序号", function()
    local arena_view = ArenaViewApi.ArenaView.new()
    assert.is_true(arena_view:receive_message(make_snapshot(1, 60)))
    local malformed = make_snapshot(2, 61)
    malformed.projectiles = 42

    local accepted, error_code = arena_view:receive_message(malformed)
    assert.is_false(accepted)
    assert.are.equal(Protocol.ERRORS.INVALID_FIELD, error_code)
    assert.are.equal(60, arena_view:view().latest_tick)
    assert.is_true(arena_view:receive_message(make_snapshot(2, 61)))
    assert.are.equal(61, arena_view:view().latest_tick)
  end)

  it("公开纯数据事件入口先完整校验再原子分派", function()
    local factory = FakeVisualFactory.new()
    local arena_view = ArenaViewApi.ArenaView.new({ factory = factory })
    local valid_cast = {
      event_type = Protocol.EVENT_TYPES.SKILL_CAST,
      tick = 61,
      entity_id = 7,
      skill = Protocol.SKILLS.INK_BOMB,
      x_m = 0,
      y_m = 0,
      heading_rad = 0,
      target_x_m = 20,
      target_y_m = 0,
      radius_m = 5,
      duration_ticks = INK_BOMB_FLIGHT_TICKS,
    }
    local invalid_cast = {
      event_type = Protocol.EVENT_TYPES.SKILL_CAST,
      tick = "not-a-tick",
      entity_id = 8,
      skill = Protocol.SKILLS.INK_BOMB,
      x_m = 0,
      y_m = 0,
      heading_rad = 0,
      target_x_m = 20,
      target_y_m = 0,
      radius_m = 5,
      duration_ticks = INK_BOMB_FLIGHT_TICKS,
    }
    local accepted, error_code = arena_view:receive_message(make_event(1, { valid_cast, invalid_cast }))
    assert.is_false(accepted)
    assert.are.equal("invalid_field", error_code)
    assert.are.equal(0, #factory:active_records("InkBombWarning"))
    assert.is_true(arena_view:receive_message(make_snapshot(1, 60)))
    assert.are.equal(60, arena_view:view().latest_tick)
  end)

  it("单会话只初始化一次共享外观配置并供两流复用", function()
    local color_reads = 0
    local rgb_values = { r = 10, g = 20, b = 30 }
    local rgb = setmetatable({}, {
      __index = function(_, key)
        color_reads = color_reads + 1
        return rgb_values[key]
      end,
    })
    local arena_view = assert(ArenaViewApi.ArenaView.new({
      config = {
        palette = {
          { index = 1, rgb = rgb },
        },
      },
    }))
    assert.are.equal(3, color_reads, "RGB 三通道各拷贝一次，单会话不得重复初始化外观")

    local snake = make_snake("acc-1", 0, 7)
    snake.color_index = 1
    assert.is_true(arena_view:receive_message(make_snapshot(1, 60, { snake })))
    assert.is_true(arena_view:attach_factory(FakeVisualFactory.new()))
    assert.are.equal(3, color_reads, "两流消费同一外观配置时不得再次读取原始 RGB")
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
    assert.is_true(arena_view:dispose())
    assert.is_true(arena_view:dispose())
    assert.are.equal(0, first_factory.active_count)
    assert.are.equal(1, first_factory.destroy_count)
  end)

  it("较新事件不阻断随后到达的较旧有效快照且两流一致对账", function()
    local factory = FakeVisualFactory.new()
    local arena_view = ArenaViewApi.ArenaView.new({ factory = factory })
    assert.is_true(arena_view:receive_message(make_snapshot(1, 60, {
      make_snake("acc-1", GOLDEN_BELL_TICKS, 7),
    })))
    local old_shield = factory:find_active("GoldenBellShield")
    local head = factory:find_active("SnakeHead")
    local entity_update_count = head.update_count
    local stale_accepted, stale_error = arena_view:receive_message(make_snapshot(1, 62, {
      make_snake("acc-1", 0, 7),
    }))
    assert.is_false(stale_accepted)
    assert.are.equal("stale_snapshot", stale_error)
    assert.is_false(old_shield.destroyed)
    assert.are.equal(entity_update_count, head.update_count)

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
    assert.are.equal(entity_update_count, head.update_count)

    assert.is_true(arena_view:receive_message(make_snapshot(2, 63, {
      make_snake("acc-2", 0, 8),
    })))
    assert.is_true(old_shield.destroyed)
    assert.is_not_nil(factory:find_active("SnakeHead"))
    assert.are.equal(8, factory:find_active("SnakeHead").descriptor.entity_id)
    assert.is_not_nil(factory:find_active("InkBombWarning"))
    assert.are.equal(63, arena_view:view().latest_tick)
  end)

  it("事件推进视觉时钟后接受较旧快照不倒退瞬态剩余时长与进度", function()
    local factory = FakeVisualFactory.new()
    local arena_view = ArenaViewApi.ArenaView.new({ factory = factory })
    local initial = make_snapshot(1, 50)
    initial.placed = {
      {
        entity_id = 90,
        kind = Protocol.PLACED_KINDS.AUTO_TURRET,
        owner_id = 7,
        color_index = 8,
        x_m = 2,
        y_m = 3,
        radius_m = 10,
        remaining_ticks = 900,
        activation_ticks = 0,
        cooldown_ticks = 8,
      },
    }
    assert.is_true(arena_view:receive_message(initial))
    assert.is_false(arena_view:receive_message(make_event(2, {
      {
        event_type = Protocol.EVENT_TYPES.SKILL_HIT,
        tick = 51,
        entity_id = 90,
        victim_id = 3,
        skill = Protocol.SKILLS.AUTO_TURRET,
        x_m = 5,
        y_m = 3,
        score_delta = -10,
      },
    })))
    assert.is_false(arena_view:receive_message(make_event(3, {
      {
        event_type = Protocol.EVENT_TYPES.SKILL_CAST,
        tick = 55,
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

    local attack = factory:find_active("AutoTurretAttack")
    -- 0.2 s × 30 tick/s = 6 tick；从 tick 51 到视觉 tick 55 已过 4 tick，剩余 2 tick。
    local expected_remaining = 2
    local expected_progress = 5 / 6
    assert.are.equal(expected_remaining, attack.descriptor.remaining_ticks)
    assert.is_near(expected_progress, attack.descriptor.progress, 1e-9)

    assert.is_true(arena_view:receive_message(make_snapshot(4, 53)))
    assert.are.equal(expected_remaining, attack.descriptor.remaining_ticks)
    assert.is_near(expected_progress, attack.descriptor.progress, 1e-9)
    assert.are.equal(53, arena_view:view().latest_tick)
  end)

  it("事件推进视觉水位后旧快照不回收未确认 FireRing/ScalpelSlash 且仍更新其余状态", function()
    local factory = FakeVisualFactory.new()
    local arena_view = ArenaViewApi.ArenaView.new({ factory = factory })
    assert.is_true(arena_view:receive_message(make_snapshot(1, 50)))
    assert.is_false(arena_view:receive_message(make_event(2, {
      {
        event_type = Protocol.EVENT_TYPES.SKILL_CAST,
        tick = 54,
        entity_id = 7,
        skill = Protocol.SKILLS.FIRE_RING,
        x_m = 5,
        y_m = 6,
        heading_rad = 0,
        radius_m = 5,
        duration_ticks = FIRE_RING_EFFECT_TICKS,
      },
      {
        event_type = Protocol.EVENT_TYPES.SKILL_CAST,
        tick = 54,
        entity_id = 8,
        skill = Protocol.SKILLS.SCALPEL,
        x_m = 1,
        y_m = 2,
        heading_rad = 0,
        length_m = 10,
        width_m = 2,
        duration_ticks = SCALPEL_EFFECT_TICKS,
      },
    })))
    assert.is_false(arena_view:receive_message(make_event(3, {
      {
        event_type = Protocol.EVENT_TYPES.SKILL_CAST,
        tick = 55,
        entity_id = 8,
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
    local ring = factory:find_active("FireRing")
    local slash = factory:find_active("ScalpelSlash")
    assert.is_false(ring.destroyed)
    assert.are.equal(10, slash.descriptor.length_m)

    local delayed = make_snapshot(4, 53, {
      make_snake("acc-1", GOLDEN_BELL_TICKS, 7),
    })
    delayed.effects = {}
    assert.is_true(arena_view:receive_message(delayed))

    assert.are.equal(53, arena_view:view().latest_tick)
    assert.is_false(ring.destroyed)
    assert.is_true(ring.active)
    assert.are.equal(ring, factory:find_active("FireRing"))
    assert.is_false(slash.destroyed)
    assert.is_true(slash.active)
    assert.are.equal(slash, factory:find_active("ScalpelSlash"))
    assert.are.equal(10, slash.descriptor.length_m)
    local shield = factory:find_active("GoldenBellShield")
    assert.are.equal(7, shield.descriptor.entity_id)
    assert.are.equal(GOLDEN_BELL_TICKS, shield.descriptor.remaining_ticks)
    assert.are.equal(1, #factory:active_records("InkBombWarning"))

    assert.is_true(arena_view:receive_message(make_snapshot(5, 56)))
    assert.is_true(ring.destroyed)
    assert.are.equal(0, #factory:active_records("FireRing"))
    assert.is_true(slash.destroyed)
    assert.are.equal(0, #factory:active_records("ScalpelSlash"))
  end)

  it("事件特效获权威快照确认后仍随真实快照消失回收", function()
    local factory = FakeVisualFactory.new()
    local arena_view = ArenaViewApi.ArenaView.new({ factory = factory })
    assert.is_false(arena_view:receive_message(make_event(1, {
      {
        event_type = Protocol.EVENT_TYPES.SKILL_CAST,
        tick = 60,
        entity_id = 7,
        skill = Protocol.SKILLS.FIRE_RING,
        x_m = 5,
        y_m = 6,
        heading_rad = 0,
        radius_m = 5,
        duration_ticks = FIRE_RING_EFFECT_TICKS,
      },
      {
        event_type = Protocol.EVENT_TYPES.SKILL_CAST,
        tick = 60,
        entity_id = 8,
        skill = Protocol.SKILLS.SCALPEL,
        x_m = 1,
        y_m = 2,
        heading_rad = 0,
        length_m = 10,
        width_m = 2,
        duration_ticks = SCALPEL_EFFECT_TICKS,
      },
    })))
    local ring = factory:find_active("FireRing")
    local slash = factory:find_active("ScalpelSlash")

    assert.is_true(arena_view:receive_message(make_snapshot(2, 60, nil, {
      {
        entity_id = 70,
        kind = Protocol.EFFECT_KINDS.FIRE_RING,
        owner_id = 7,
        x_m = 5,
        y_m = 6,
        radius_m = 5,
        remaining_ticks = FIRE_RING_EFFECT_TICKS,
      },
      {
        entity_id = 80,
        kind = Protocol.EFFECT_KINDS.SCALPEL_SLASH,
        owner_id = 8,
        x_m = 1,
        y_m = 2,
        heading_rad = 0,
        length_m = 10,
        width_m = 2,
        remaining_ticks = SCALPEL_EFFECT_TICKS,
      },
    })))
    assert.are.equal(ring, factory:find_active("FireRing"))
    assert.are.equal(slash, factory:find_active("ScalpelSlash"))
    assert.are.equal(70, ring.descriptor.entity_id)
    assert.are.equal(80, slash.descriptor.entity_id)

    local next_snapshot = make_snapshot(3, 62, nil, {
      {
        entity_id = 70,
        kind = Protocol.EFFECT_KINDS.FIRE_RING,
        owner_id = 7,
        x_m = 5,
        y_m = 6,
        radius_m = 5,
        remaining_ticks = FIRE_RING_EFFECT_TICKS - 2,
      },
    })
    assert.is_true(arena_view:receive_message(next_snapshot))
    assert.is_true(slash.destroyed)
    assert.is_false(ring.destroyed)
    assert.are.equal(FIRE_RING_EFFECT_TICKS - 2, ring.descriptor.remaining_ticks)

    assert.is_true(arena_view:receive_message(make_snapshot(4, 64)))
    assert.is_true(ring.destroyed)
    assert.are.equal(0, #factory:active_records("FireRing"))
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

  it("注入工厂 handle:destroy 直接抛错时逐句柄隔离且失败后保留待释放句柄供重试", function()
    local factory = FakeVisualFactory.new()
    local arena_view = ArenaViewApi.ArenaView.new({ factory = factory })
    assert.is_true(arena_view:receive_message(make_snapshot(1, 60, {
      make_snake("acc-1", 0, 7),
      make_snake("acc-2", 0, 8),
      make_snake("acc-3", 0, 9),
    })))
    local records = factory:active_records("SnakeHead")
    assert.are.equal(3, #records)
    local failed_record = records[1]
    local failed_record_2 = records[2]
    local kept_record = records[3]
    failed_record.destroy_error = "simulated_handle_throw_failure"
    failed_record_2.destroy_error = "simulated_handle_throw_failure_2"

    local disposed, dispose_error = arena_view:dispose()
    assert.is_false(disposed)
    assert.are.equal("render_dispose_failed", dispose_error)
    assert.is_false(failed_record.destroyed)
    assert.is_false(failed_record_2.destroyed)
    assert.is_true(kept_record.destroyed)
    assert.are.equal(1, failed_record.destroy_attempt_count)
    assert.are.equal(1, failed_record_2.destroy_attempt_count)
    assert.are.equal(1, kept_record.destroy_attempt_count)

    assert.is_true(arena_view:dispose())
    assert.is_true(failed_record.destroyed)
    assert.is_true(failed_record_2.destroyed)
    assert.are.equal(2, failed_record.destroy_attempt_count)
    assert.are.equal(2, failed_record_2.destroy_attempt_count)
    assert.are.equal(1, kept_record.destroy_attempt_count)
    assert.are.equal(0, factory.active_count)
    assert.is_true(arena_view:dispose())
    assert.are.equal(2, failed_record.destroy_attempt_count)
  end)

  it("巨大化蛇头蛇节使用蛇体真实直径且护盾按同一蛇体直径放大", function()
    local factory = FakeVisualFactory.new()
    local arena_view = ArenaViewApi.ArenaView.new({ factory = factory })
    local snake = make_snake("acc-1", GOLDEN_BELL_TICKS)
    snake.attributes.size_tier = 2
    snake.buffs.giantize_ticks = 30
    snake.segments = { { x_m = 11, y_m = -8 } }
    assert.is_true(arena_view:receive_message(make_snapshot(1, 60, { snake })))

    -- 基础直径 1 m，体型 2 阶为 120%，巨大化再加 100 个百分点，蛇体直径手算为 2.2 m。
    local expected_snake_diameter_m = 2.2
    local head = factory:find_active("SnakeHead").descriptor
    local segment = factory:find_active("SnakeSegment").descriptor
    for _, descriptor in ipairs({ head, segment }) do
      assert.is_near(expected_snake_diameter_m, descriptor.scale_x_m, 1e-9)
      assert.is_near(expected_snake_diameter_m, descriptor.scale_y_m, 1e-9)
      assert.is_near(expected_snake_diameter_m, descriptor.scale_z_m, 1e-9)
      assert.is_near(expected_snake_diameter_m / 2, descriptor.radius_m, 1e-9)
      assert.is_near(expected_snake_diameter_m / 2, descriptor.height_m, 1e-9)
    end

    local shield = factory:find_active("GoldenBellShield").descriptor
    assert.is_near(expected_snake_diameter_m, shield.snake_diameter_m, 1e-9)
    -- 金钟罩外壳直径为蛇体直径的 1.8 倍，手算 3.96 m，不能拿静态默认 diameter_m 互比。
    local expected_shield_diameter_m = 3.96
    assert.is_near(expected_shield_diameter_m, shield.scale_x_m, 1e-9)
    assert.is_near(expected_shield_diameter_m, shield.scale_y_m, 1e-9)
    assert.is_near(expected_shield_diameter_m, shield.scale_z_m, 1e-9)
    assert.is_near(expected_shield_diameter_m / 2, shield.radius_m, 1e-9)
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
    for _ = 1, 3 do
      fake:advance_frame(CLIENT_FRAME_DT_S)
    end
    assert.are.equal(1, #world.created)

    assert.is_true(ClientApp.Bootstrap.attach_visual_factory())
    assert.are.equal(1, #world.created)
    restore_world()
    restore_world = nil
  end)

  it("宿主通道复用协议已归一化快照而纯数据入口保留默认校验", function()
    local arena_view = ArenaViewApi.ArenaView.new()
    local snapshot_validations = 0
    local original_validate = Protocol.validate_message
    Protocol.validate_message = function(message)
      if type(message) == "table" and message.type == Protocol.MESSAGE_TYPES.SNAPSHOT then
        snapshot_validations = snapshot_validations + 1
      end
      return original_validate(message)
    end
    local ok, err = pcall(function()
      assert.is_true(arena_view:receive_message(make_snapshot(1, 60)))
      assert.is_true(snapshot_validations > 0, "纯数据入口必须调用公开协议校验")

      assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1" }))
      snapshot_validations = 0
      fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(assert(Protocol.encode(
        make_snapshot(2, 61)
      )))
      assert.are.equal(0, snapshot_validations, "Channel 已解码归一化的快照不应再次做 schema 归一化")
      assert.are.equal(61, ClientApp.Bootstrap.view().latest_tick)
    end)
    Protocol.validate_message = original_validate
    assert.is_true(ok, err)
  end)

  it("延迟挂接同一工厂同时驱动两流并公开只读视图与指令通道", function()
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1" }))
    local snake = make_snake(Kernel.AccountToken.encode("acc-1"), GOLDEN_BELL_TICKS)
    local initial_snapshot = make_snapshot(1, 60, { snake })
    initial_snapshot.local_player = {
      entity_id = 7,
      account_id = Kernel.AccountToken.encode("acc-1"),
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
        death_x_m = 12,
        death_y_m = -8,
        remaining_ticks = 120,
        total_ticks = 240,
        available_modes = { Protocol.REVIVE_MODES.FREE, Protocol.REVIVE_MODES.KEEP_REVIVE },
      },
    }
    local wire = assert(Protocol.encode(initial_snapshot))
    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(wire)
    assert.are.equal(60, ClientApp.Bootstrap.view().latest_tick)

    local wrong_version_wire = assert(wire:gsub('"version":3', '"version":2', 1))
    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(wrong_version_wire)
    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients("not-json")
    assert.are.equal(60, ClientApp.Bootstrap.view().latest_tick)

    local factory = FakeVisualFactory.new()
    local invalid_attached, invalid_error = ClientApp.Bootstrap.attach_visual_factory({ factory = 42 })
    assert.is_nil(invalid_attached)
    assert.are.equal("invalid_visual_factory", invalid_error)
    assert.is_true(ClientApp.Bootstrap.attach_visual_factory(factory))
    assert.are.equal(2, factory.create_count)
    assert.is_true(ClientApp.Bootstrap.attach_visual_factory({ factory = factory }))
    assert.are.equal(2, factory.create_count)

    local head = factory:find_active("SnakeHead")
    local shield = factory:find_active("GoldenBellShield")
    local view = assert(ClientApp.Bootstrap.view())
    assert.are.equal(7, view.local_entity_id)
    assert.is_true(view.camera.has_target)
    assert.has_error(function()
      view.latest_tick = 99
    end)

    local input = assert(ClientApp.Bootstrap.input())
    local outbound = {}
    fake:remote(Protocol.CHANNELS.COMMAND).OnServerEvent:Connect(function(_, payload)
      outbound[#outbound + 1] = assert(Protocol.decode(payload))
    end)
    assert.is_true(input:set_direction(1, 0))
    assert.is_true(input:choose_revive("keep_revive"))
    assert.is_true(input:purchase_request("SNAKE_BODY"))
    assert.are.equal(3, #outbound)
    assert.are.equal(Protocol.MESSAGE_TYPES.DIRECTION_INPUT, outbound[1].type)
    assert.are.equal(1, outbound[1].direction_x)
    assert.are.equal(0, outbound[1].direction_y)
    assert.are.equal(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, outbound[2].type)
    assert.are.equal("keep_revive", outbound[2].mode)
    assert.are.equal(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, outbound[3].type)
    assert.are.equal("SNAKE_BODY", outbound[3].product)
    assert.are.equal(60, view.latest_tick)
    assert.are.equal(10, view.snakes[1].score)
    -- 指令发出后未收到新快照或回执前，权威倒计时、余额与永久等级不得被本地乐观改写。
    assert.is_nil(view.revive_waiting)
    assert.are.equal(12, view.local_player.revive.death_x_m)
    assert.are.equal(-8, view.local_player.revive.death_y_m)
    assert.are.equal(120, view.local_player.revive.remaining_ticks)
    assert.are.equal(100, view.local_player.gold_beans)
    assert.are.equal(50, view.local_player.paradise_coins)
    assert.are.equal(1, view.local_player.upgrades.SNAKE_BODY)

    assert.is_true(ClientApp.Bootstrap.dispose())
    assert.is_nil(ClientApp.Bootstrap.view())
    assert.is_nil(ClientApp.Bootstrap.input())
    assert.are.equal(0, fake.run_service.FrameUpdate:listener_count())
    fake.run_service.FrameUpdate:Fire(CLIENT_FRAME_DT_S)
    assert.is_nil(ClientApp.Bootstrap.view())
    assert.is_nil(ClientApp.Bootstrap.input())
    assert.are.equal(0, factory.active_count)
    assert.is_true(head.destroyed)
    assert.is_true(shield.destroyed)
  end)

  it("注入工厂 handle:destroy 抛错时宿主 dispose 返回失败并在重试时只补销毁失败句柄", function()
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1" }))
    local factory = FakeVisualFactory.new()
    assert.is_true(ClientApp.Bootstrap.attach_visual_factory(factory))
    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(assert(Protocol.encode(make_snapshot(1, 60, {
      make_snake("acc-1", 0, 7),
      make_snake("acc-2", 0, 8),
      make_snake("acc-3", 0, 9),
    }))))
    local records = factory:active_records("SnakeHead")
    assert.are.equal(3, #records)
    local failed_record = records[1]
    local failed_record_2 = records[2]
    local kept_record = records[3]
    failed_record.destroy_error = "simulated_host_handle_throw_failure"
    failed_record_2.destroy_error = "simulated_host_handle_throw_failure_2"

    local disposed, dispose_error = ClientApp.Bootstrap.dispose()
    assert.is_false(disposed)
    assert.are.equal("render_dispose_failed", dispose_error)
    assert.is_false(failed_record.destroyed)
    assert.is_false(failed_record_2.destroyed)
    assert.is_true(kept_record.destroyed)
    assert.is_nil(ClientApp.Bootstrap.view())
    assert.are.equal(1, kept_record.destroy_attempt_count)
    assert.are.equal(1, failed_record_2.destroy_attempt_count)

    assert.is_true(ClientApp.Bootstrap.dispose())
    assert.is_true(failed_record.destroyed)
    assert.is_true(failed_record_2.destroyed)
    assert.are.equal(2, failed_record.destroy_attempt_count)
    assert.are.equal(2, failed_record_2.destroy_attempt_count)
    assert.are.equal(1, kept_record.destroy_attempt_count)
    assert.is_true(ClientApp.Bootstrap.dispose())
    assert.are.equal(2, failed_record.destroy_attempt_count)
  end)

  it("复合句柄仅部分子单位销毁失败时保留存活子单位并幂等补销毁", function()
    local world
    world, restore_world = FakeWorld.install(fake)
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1" }))
    assert.is_true(ClientApp.Bootstrap.attach_visual_factory())
    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(assert(Protocol.encode(
      make_snapshot(1, 60, { make_snake("acc-1", 0, 7) })
    )))
    fake:remote(Protocol.CHANNELS.EVENT):FireAllClients(assert(Protocol.encode(make_event(2, {
      {
        event_type = Protocol.EVENT_TYPES.SKILL_CAST,
        tick = 60,
        entity_id = 7,
        skill = Protocol.SKILLS.SCALPEL,
        x_m = 1,
        y_m = 2,
        heading_rad = 0,
        length_m = 10,
        width_m = 2,
        duration_ticks = SCALPEL_EFFECT_TICKS,
      },
    }))))
    assert.are.equal(6, #world.created)

    -- world.created[2..6] 是同一个 ScalpelSlash trail 复合句柄的 5 个子单位。
    local failed_entity_unit = world.created[1]
    local failed_error_unit = world.created[3]
    local failed_false_unit = world.created[6]
    local failed_set = {
      [failed_entity_unit] = true,
      [failed_error_unit] = true,
      [failed_false_unit] = true,
    }
    local attempts = {}
    for i = 1, #world.created do
      local unit = world.created[i]
      attempts[unit] = 0
      local original_destroy = unit.Destroy
      unit.Destroy = function(self)
        attempts[self] = attempts[self] + 1
        if failed_set[self] and attempts[self] == 1 then
          if self == failed_entity_unit or self == failed_error_unit then
            error("simulated_world_destroy_failure")
          end
          return false
        end
        return original_destroy(self)
      end
    end

    local disposed, dispose_error = ClientApp.Bootstrap.dispose()
    assert.is_false(disposed)
    assert.are.equal("render_dispose_failed", dispose_error)
    assert.is_nil(ClientApp.Bootstrap.view())
    assert.is_nil(ClientApp.Bootstrap.input())
    assert.is_false(failed_entity_unit.destroyed)
    assert.is_false(failed_error_unit.destroyed)
    assert.is_false(failed_false_unit.destroyed)
    assert.are.equal(3, world.destroy_count)

    local other_units = {}
    for i = 1, #world.created do
      local unit = world.created[i]
      if not failed_set[unit] then
        other_units[#other_units + 1] = unit
        assert.is_true(unit.destroyed)
        assert.are.equal(1, attempts[unit])
      end
    end
    assert.are.equal(3, #other_units)

    assert.is_true(ClientApp.Bootstrap.dispose())
    assert.is_true(failed_entity_unit.destroyed)
    assert.is_true(failed_error_unit.destroyed)
    assert.is_true(failed_false_unit.destroyed)
    assert.are.equal(2, attempts[failed_entity_unit])
    assert.are.equal(2, attempts[failed_error_unit])
    assert.are.equal(2, attempts[failed_false_unit])
    assert.are.equal(6, world.destroy_count)
    for _, unit in ipairs(other_units) do
      assert.are.equal(1, attempts[unit])
    end
    assert.is_true(ClientApp.Bootstrap.dispose())
    assert.are.equal(2, attempts[failed_entity_unit])
    assert.are.equal(2, attempts[failed_error_unit])
    assert.are.equal(2, attempts[failed_false_unit])
  end)
end)
