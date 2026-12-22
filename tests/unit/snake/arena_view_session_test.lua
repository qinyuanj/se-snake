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
local TURRET_ATTACK_TICKS = ArenaViewApi.Config.TIMING.AutoTurretAttackTicks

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
    local expected_remaining = TURRET_ATTACK_TICKS - (55 - 51)
    assert.are.equal(2, expected_remaining)
    assert.are.equal(expected_remaining, attack.descriptor.remaining_ticks)
    local expected_progress = (TURRET_ATTACK_TICKS - expected_remaining + 1) / TURRET_ATTACK_TICKS
    assert.are.equal(expected_progress, attack.descriptor.progress)

    assert.is_true(arena_view:receive_message(make_snapshot(4, 53)))
    assert.are.equal(expected_remaining, attack.descriptor.remaining_ticks)
    assert.are.equal(expected_progress, attack.descriptor.progress)
    assert.are.equal(53, arena_view:view().latest_tick)
  end)

  it("事件推进视觉水位后旧快照不回收未确认 FireRing 且仍更新其余状态", function()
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
    assert.is_false(ring.destroyed)

    local delayed = make_snapshot(4, 53, {
      make_snake("acc-1", GOLDEN_BELL_TICKS, 7),
    })
    delayed.effects = {}
    assert.is_true(arena_view:receive_message(delayed))

    assert.are.equal(53, arena_view:view().latest_tick)
    assert.is_false(ring.destroyed)
    assert.is_true(ring.active)
    assert.are.equal(ring, factory:find_active("FireRing"))
    local shield = factory:find_active("GoldenBellShield")
    assert.are.equal(7, shield.descriptor.entity_id)
    assert.are.equal(GOLDEN_BELL_TICKS, shield.descriptor.remaining_ticks)
    assert.are.equal(1, #factory:active_records("InkBombWarning"))

    assert.is_true(arena_view:receive_message(make_snapshot(5, 56)))
    assert.is_true(ring.destroyed)
    assert.are.equal(0, #factory:active_records("FireRing"))
  end)

  it("事件推进视觉水位后旧快照不回收未确认 ScalpelSlash 且非旧快照仍按原行为回收", function()
    local factory = FakeVisualFactory.new()
    local arena_view = ArenaViewApi.ArenaView.new({ factory = factory })
    assert.is_true(arena_view:receive_message(make_snapshot(1, 50)))
    assert.is_false(arena_view:receive_message(make_event(2, {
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
    local slash = factory:find_active("ScalpelSlash")
    assert.are.equal(10, slash.descriptor.length_m)

    assert.is_true(arena_view:receive_message(make_snapshot(4, 53, {
      make_snake("acc-1", GOLDEN_BELL_TICKS, 7),
    })))
    assert.are.equal(53, arena_view:view().latest_tick)
    assert.is_false(slash.destroyed)
    assert.is_true(slash.active)
    assert.are.equal(slash, factory:find_active("ScalpelSlash"))
    assert.are.equal(10, slash.descriptor.length_m)
    assert.is_not_nil(factory:find_active("GoldenBellShield"))

    assert.is_true(arena_view:receive_message(make_snapshot(5, 56)))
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

  it("注入工厂在创建与更新时收到实体和技能只读描述符", function()
    local factory = FakeVisualFactory.new({ assert_read_only = true })
    local arena_view = ArenaViewApi.ArenaView.new({ factory = factory })
    assert.is_true(arena_view:receive_message(make_snapshot(1, 60, {
      make_snake("acc-1", GOLDEN_BELL_TICKS),
    })))
    local head = factory:find_active("SnakeHead")
    local shield = factory:find_active("GoldenBellShield")
    local head_updates = head.update_count
    local head_read_only_updates = head.read_only_update_count
    arena_view:advance(CLIENT_FRAME_DT_S)
    assert.is_true(head.update_count > head_updates)
    assert.is_true(head.read_only_update_count > head_read_only_updates)
    local shield_updates = shield.update_count
    local shield_read_only_updates = shield.read_only_update_count
    assert.is_true(arena_view:receive_message(make_snapshot(2, 61, {
      make_snake("acc-1", GOLDEN_BELL_TICKS - 1),
    })))
    assert.is_true(shield.update_count > shield_updates)
    assert.is_true(shield.read_only_update_count > shield_read_only_updates)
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

  it("宿主通道复用协议已归一化快照而纯数据入口保留默认校验", function()
    local arena_view = ArenaViewApi.ArenaView.new()
    local calls = 0
    local original_validate = Protocol.validate_message
    Protocol.validate_message = function(message)
      calls = calls + 1
      return original_validate(message)
    end
    local ok, err = pcall(function()
      assert.is_true(arena_view:receive_message(make_snapshot(1, 60)))
      assert.is_true(calls > 0, "纯数据入口必须调用协议完整校验")

      calls = 0
      assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1" }))
      fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(assert(Protocol.encode(
        make_snapshot(1, 61)
      )))
      assert.are.equal(0, calls, "Channel 已解码归一化的快照不应再次做 schema 归一化")
      assert.are.equal(61, ClientApp.Bootstrap.view().latest_tick)
    end)
    Protocol.validate_message = original_validate
    assert.is_true(ok, err)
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

  it("注入工厂首次销毁失败时宿主返回失败并在重试时只补销毁失败句柄", function()
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1" }))
    local factory = FakeVisualFactory.new()
    assert.is_true(ClientApp.Bootstrap.attach_visual_factory(factory))
    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(assert(Protocol.encode(make_snapshot(1, 60, {
      make_snake("acc-1", 0, 7),
      make_snake("acc-2", 0, 8),
    }))))
    local records = factory:active_records("SnakeHead")
    assert.are.equal(2, #records)
    local failed_record = records[1]
    local succeeded_record = records[2]
    failed_record.destroy_error = "simulated_host_destroy_failure"

    local disposed, dispose_error = ClientApp.Bootstrap.dispose()
    assert.is_false(disposed)
    assert.are.equal("render_dispose_failed", dispose_error)
    assert.is_false(failed_record.destroyed)
    assert.is_true(succeeded_record.destroyed)
    assert.is_nil(ClientApp.Bootstrap.view())

    assert.is_true(ClientApp.Bootstrap.dispose())
    assert.is_true(failed_record.destroyed)
    assert.are.equal(2, failed_record.destroy_attempt_count)
    assert.are.equal(1, succeeded_record.destroy_attempt_count)
    assert.is_true(ClientApp.Bootstrap.dispose())
    assert.are.equal(2, failed_record.destroy_attempt_count)
  end)

  it("默认 World 句柄首次销毁子单位失败时宿主保留重试状态", function()
    local world
    world, restore_world = FakeWorld.install(fake)
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1" }))
    assert.is_true(ClientApp.Bootstrap.attach_visual_factory())
    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(assert(Protocol.encode(
      make_snapshot(1, 60, {
        make_snake("acc-1", 0, 7),
        make_snake("acc-2", 0, 8),
      })
    )))
    assert.is_true(#world.created >= 2)

    local failed_unit = world.created[1]
    local original_destroy = failed_unit.Destroy
    local attempts = 0
    failed_unit.Destroy = function(self)
      attempts = attempts + 1
      if attempts == 1 then
        error("simulated_world_destroy_failure")
      end
      return original_destroy(self)
    end

    local disposed, dispose_error = ClientApp.Bootstrap.dispose()
    assert.is_false(disposed)
    assert.are.equal("render_dispose_failed", dispose_error)
    assert.is_false(failed_unit.destroyed)
    assert.are.equal(1, attempts)

    local other_units = {}
    for i = 2, #world.created do
      other_units[#other_units + 1] = world.created[i]
      assert.is_true(world.created[i].destroyed)
      assert.are.equal(1, world.created[i].destroy_calls)
    end
    assert.is_true(#other_units >= 1)

    assert.is_true(ClientApp.Bootstrap.dispose())
    assert.is_true(failed_unit.destroyed)
    assert.are.equal(2, attempts)
    for _, unit in ipairs(other_units) do
      assert.are.equal(1, unit.destroy_calls)
    end
    assert.is_true(ClientApp.Bootstrap.dispose())
    assert.are.equal(2, attempts)
  end)
end)
