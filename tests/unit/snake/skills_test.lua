local Core = require("tests.support.player_core")
local Kernel = require("common.kernel.api")
local Protocol = require("common.protocol.api").Protocol
local FakeRng = require("tests.support.fake_rng")

local Config = Kernel.Config
local Formulas = Kernel.Formulas

local UNIT_CENTER = 0.5
local SPAWN_TICK = 1
local FIRST_NATURAL_SPAWN_TICK = assert(math.tointeger(
  Config.TICK_RATE / Config.NATURAL_SPAWN_POOL.RATE_PER_S
))
local HALF_WIDTH_M = Config.ARENA.WIDTH_M / 2
local HALF_HEIGHT_M = Config.ARENA.HEIGHT_M / 2
local SPAWN_MARGIN_M = Config.NATURAL_SPAWN_POOL.BOUNDARY_MARGIN_M
local MIN_X_M = -HALF_WIDTH_M + SPAWN_MARGIN_M
local MAX_X_M = HALF_WIDTH_M - SPAWN_MARGIN_M
local MIN_Y_M = -HALF_HEIGHT_M + SPAWN_MARGIN_M
local MAX_Y_M = HALF_HEIGHT_M - SPAWN_MARGIN_M
local SPAWN_MIN_X_M = -HALF_WIDTH_M + Config.SPAWN.BOUNDARY_MARGIN_M
local SPAWN_MAX_X_M = HALF_WIDTH_M - Config.SPAWN.BOUNDARY_MARGIN_M
local BASE_STEP_M = Formulas.effectiveSpeedMps(0, 0, false, false, false) / Config.TICK_RATE
local COLLISION_OFFSET_M = 0.3

local GOLDEN_BELL_ROLL = 901
local VACUUM_ROLL = 921
local SPEED_BOOTS_ROLL = 941
local GIANTIZE_ROLL = 961
local DISGUISE_MINE_ROLL = 981
local FOOD1_ROLL = 1
local AUTO_TURRET_ROLL = 861

local function unit_for_x(x_m)
  return (x_m - MIN_X_M) / (MAX_X_M - MIN_X_M)
end

local function unit_for_y(y_m)
  return (y_m - MIN_Y_M) / (MAX_Y_M - MIN_Y_M)
end

local function safe_spawn_unit_for_x(x_m)
  return (x_m - SPAWN_MIN_X_M) / (SPAWN_MAX_X_M - SPAWN_MIN_X_M)
end

local function enter_message(seq, request_id)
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

local function cast_skill_message(seq, request_id, skill)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.CAST_SKILL, seq, {
    request_id = request_id,
    skill = skill,
  })
end

local function spawn_snake(sim)
  assert.are.equal(true, sim:submit("acc-1", enter_message(1, "acc-1:enter"), SPAWN_TICK))
  assert.are.equal(true, sim:submit(
    "acc-1",
    select_color_message(2, "acc-1:color", 5),
    SPAWN_TICK
  ))
  assert.are.equal(SPAWN_TICK, sim:step())
  sim:drain_events()
  return sim:snapshot().snakes[1]
end

local function step_to(sim, target_tick)
  local tick = sim:snapshot().tick
  while tick < target_tick do
    tick = sim:step()
  end
end

local function natural_spawn_values(heading_unit, x_units, y_units, rolls)
  local units = { heading_unit, UNIT_CENTER, UNIT_CENTER }
  for i = 1, #rolls do
    units[#units + 1] = x_units[i]
    units[#units + 1] = y_units[i]
  end
  return {
    int_values = rolls,
    int_default = FOOD1_ROLL,
    unit_values = units,
    unit_default = UNIT_CENTER,
  }
end

local function pickup_by_kind(snapshot, pickup_kind)
  for i = 1, #snapshot.pickups do
    local pickup = snapshot.pickups[i]
    if pickup.pickup_kind == pickup_kind then
      return pickup
    end
  end
  return nil
end

describe("server.core 公开门面：技能持有与自身 Buff", function()
  it("贴脸拾取新技能替换旧技能且旧技能直接消失不掉落", function()
    local first_pickup_x_m = FIRST_NATURAL_SPAWN_TICK * BASE_STEP_M + COLLISION_OFFSET_M
    local second_spawn_tick = FIRST_NATURAL_SPAWN_TICK * 2
    local second_pickup_x_m = second_spawn_tick * BASE_STEP_M + COLLISION_OFFSET_M
    local rng = FakeRng.new(natural_spawn_values(
      UNIT_CENTER,
      { unit_for_x(first_pickup_x_m), unit_for_x(second_pickup_x_m) },
      { unit_for_y(0), unit_for_y(0) },
      { GOLDEN_BELL_ROLL, VACUUM_ROLL }
    ))
    local sim = Core.Simulation.new({ rng = rng })
    spawn_snake(sim)

    step_to(sim, FIRST_NATURAL_SPAWN_TICK + 1)
    local first_snapshot = sim:snapshot()
    local first = first_snapshot.snakes[1]
    assert.are.equal(Protocol.SKILLS.GOLDEN_BELL, first.held_skill)
    assert.are.equal(Config.SCORE.INITIAL, first.score)
    assert.are.same({}, first_snapshot.pickups)
    local first_events = sim:drain_events()
    assert.are.equal(1, #first_events)
    assert.are.equal(Protocol.EVENT_TYPES.PICKUP, first_events[1].event_type)
    assert.are.equal(Protocol.PICKUP_KINDS.GOLDEN_BELL, first_events[1].pickup_kind)
    assert.are.equal(0, first_events[1].score_delta)

    step_to(sim, second_spawn_tick)
    assert.are.equal(Protocol.PICKUP_KINDS.VACUUM, sim:snapshot().pickups[1].pickup_kind)
    step_to(sim, second_spawn_tick + 1)
    local snapshot = sim:snapshot()
    local snake = snapshot.snakes[1]
    assert.are.equal(Protocol.SKILLS.VACUUM, snake.held_skill)
    assert.are.equal(Config.SCORE.INITIAL, snake.score)
    assert.are.same({}, snapshot.pickups)
    local second_events = sim:drain_events()
    assert.are.equal(1, #second_events)
    assert.are.equal(Protocol.EVENT_TYPES.PICKUP, second_events[1].event_type)
    assert.are.equal(Protocol.PICKUP_KINDS.VACUUM, second_events[1].pickup_kind)
    assert.are.equal(0, second_events[1].score_delta)
  end)

  it("吸附谓词在持有时排除技能道具，并始终豁免 DisguiseMine", function()
    local empty = { held_skill = nil }
    local holding = { held_skill = Protocol.SKILLS.GOLDEN_BELL }

    assert.is_true(Core.Absorption.can_absorb(empty, {
      pickup_kind = Protocol.PICKUP_KINDS.FOOD1,
    }))
    assert.is_true(Core.Absorption.can_absorb(empty, {
      pickup_kind = Protocol.PICKUP_KINDS.FOOD10,
    }))
    assert.is_true(Core.Absorption.can_absorb(empty, {
      pickup_kind = Protocol.PICKUP_KINDS.SPEED_PICKUP,
    }))
    assert.is_true(Core.Absorption.can_absorb(empty, {
      pickup_kind = Protocol.PICKUP_KINDS.GOLDEN_BELL,
    }))
    assert.is_true(Core.Absorption.can_absorb(empty, {
      pickup_kind = Protocol.PICKUP_KINDS.INK_BOMB,
    }))
    assert.is_false(Core.Absorption.can_absorb(empty, {
      pickup_kind = Protocol.PICKUP_KINDS.DISGUISE_MINE,
    }))
    assert.is_false(Core.Absorption.can_absorb(empty, {
      kind = Protocol.PLACED_KINDS.DISGUISE_MINE,
    }))
    assert.is_false(Core.Absorption.can_absorb(empty, {
      pickup_kind = "UnknownPickup",
    }))
    assert.is_false(Core.Absorption.can_absorb(empty, nil))

    assert.is_true(Core.Absorption.can_absorb(holding, {
      pickup_kind = Protocol.PICKUP_KINDS.FOOD1,
    }))
    assert.is_true(Core.Absorption.can_absorb(holding, {
      pickup_kind = Protocol.PICKUP_KINDS.FOOD10,
    }))
    assert.is_true(Core.Absorption.can_absorb(holding, {
      pickup_kind = Protocol.PICKUP_KINDS.SPEED_PICKUP,
    }))
    assert.is_true(Core.Absorption.can_absorb(holding, {
      pickup_kind = Protocol.PICKUP_KINDS.SIZE_PICKUP,
    }))
    assert.is_true(Core.Absorption.can_absorb(holding, {
      pickup_kind = Protocol.PICKUP_KINDS.MAGNET_PICKUP,
    }))
    assert.is_false(Core.Absorption.can_absorb(holding, {
      pickup_kind = Protocol.PICKUP_KINDS.VACUUM,
    }))
    assert.is_false(Core.Absorption.can_absorb(holding, {
      pickup_kind = Protocol.PICKUP_KINDS.DISGUISE_MINE,
    }))
  end)

  it("已持有时远程吸附不吸技能道具，且食物仍可被吸附拾取", function()
    local remote_speed_boots_x_m = 14.0
    local direct_golden_bell_x_m = FIRST_NATURAL_SPAWN_TICK * 2 * BASE_STEP_M
      + COLLISION_OFFSET_M
    local food_x_m = 9.0
    local rng = FakeRng.new(natural_spawn_values(
      UNIT_CENTER,
      {
        unit_for_x(remote_speed_boots_x_m),
        unit_for_x(direct_golden_bell_x_m),
        unit_for_x(food_x_m),
      },
      { unit_for_y(0), unit_for_y(0), unit_for_y(0) },
      { SPEED_BOOTS_ROLL, GOLDEN_BELL_ROLL, FOOD1_ROLL }
    ))
    local sim = Core.Simulation.new({ rng = rng })
    assert.is_true(sim:set_permanent_levels("acc-1", { MAGNET = 30 }))
    spawn_snake(sim)

    step_to(sim, FIRST_NATURAL_SPAWN_TICK * 2)
    local before_direct = sim:snapshot()
    local moving_speed_boots = pickup_by_kind(
      before_direct,
      Protocol.PICKUP_KINDS.SPEED_BOOTS
    )
    local golden_bell = pickup_by_kind(before_direct, Protocol.PICKUP_KINDS.GOLDEN_BELL)
    assert.is_not_nil(moving_speed_boots)
    assert.is_not_nil(golden_bell)
    assert.is_near(8.0, moving_speed_boots.x_m, 1e-9)

    step_to(sim, FIRST_NATURAL_SPAWN_TICK * 2 + 1)
    local after_direct = sim:snapshot()
    assert.are.equal(Protocol.SKILLS.GOLDEN_BELL, after_direct.snakes[1].held_skill)
    local stopped_speed_boots = pickup_by_kind(
      after_direct,
      Protocol.PICKUP_KINDS.SPEED_BOOTS
    )
    assert.is_not_nil(stopped_speed_boots)
    assert.is_near(8.0, stopped_speed_boots.x_m, 1e-9)
    sim:drain_events()

    step_to(sim, FIRST_NATURAL_SPAWN_TICK * 3)
    assert.is_not_nil(pickup_by_kind(sim:snapshot(), Protocol.PICKUP_KINDS.FOOD1))
    step_to(sim, FIRST_NATURAL_SPAWN_TICK * 3 + 3)
    local final = sim:snapshot()
    local snake = final.snakes[1]
    assert.are.equal(Protocol.SKILLS.GOLDEN_BELL, snake.held_skill)
    assert.are.equal(Config.SCORE.INITIAL + Config.FOOD.Food1.SCORE, snake.score)
    assert.is_nil(pickup_by_kind(final, Protocol.PICKUP_KINDS.FOOD1))
    local held_speed_boots = pickup_by_kind(final, Protocol.PICKUP_KINDS.SPEED_BOOTS)
    assert.is_not_nil(held_speed_boots)
    assert.is_near(8.0, held_speed_boots.x_m, 1e-9)
    local events = sim:drain_events()
    assert.are.equal(1, #events)
    assert.are.equal(Protocol.EVENT_TYPES.PICKUP, events[1].event_type)
    assert.are.equal(Protocol.PICKUP_KINDS.FOOD1, events[1].pickup_kind)
    assert.are.equal(Config.FOOD.Food1.SCORE, events[1].score_delta)
  end)

  it("释放金钟罩经协议命令路径结算并接入统一无敌矩阵", function()
    local pickup_x_m = FIRST_NATURAL_SPAWN_TICK * BASE_STEP_M + COLLISION_OFFSET_M
    local rng = FakeRng.new(natural_spawn_values(
      UNIT_CENTER,
      { unit_for_x(pickup_x_m) },
      { unit_for_y(0) },
      { GOLDEN_BELL_ROLL }
    ))
    local sim = Core.Simulation.new({ rng = rng })
    spawn_snake(sim)
    step_to(sim, FIRST_NATURAL_SPAWN_TICK + 1)
    local before_cast = sim:snapshot().snakes[1]
    assert.are.equal(Protocol.SKILLS.GOLDEN_BELL, before_cast.held_skill)
    sim:drain_events()

    local cast_tick = FIRST_NATURAL_SPAWN_TICK + 2
    local wire = assert(Protocol.encode(cast_skill_message(
      3,
      "acc-1:cast-golden-bell",
      Protocol.SKILLS.GOLDEN_BELL
    )))
    local message = assert(Protocol.decode(wire))
    assert.are.equal(true, sim:submit("acc-1", message, cast_tick))
    assert.are.equal(cast_tick, sim:step())

    local snapshot = sim:snapshot()
    local snake = snapshot.snakes[1]
    local full_ticks = Config.SKILLS.GoldenBell.DURATION_S * Config.TICK_RATE
    assert.are.equal(full_ticks, snake.buffs.golden_bell_ticks)
    assert.are.equal("integer", math.type(snake.buffs.golden_bell_ticks))
    assert.is_nil(snake.held_skill)
    assert.are.equal(0, snake.buffs.speed_boots_ticks)
    assert.are.equal(0, snake.buffs.vacuum_ticks)
    assert.are.equal(0, snake.buffs.giantize_ticks)
    assert.is_true(Core.Spawn.is_invulnerable(snake))
    assert.is_true(Core.Collision.is_invulnerable(snake))

    local events = sim:drain_events()
    assert.are.equal(1, #events)
    assert.are.equal(Protocol.EVENT_TYPES.SKILL_CAST, events[1].event_type)
    assert.are.equal(cast_tick, events[1].tick)
    assert.are.equal(snake.entity_id, events[1].entity_id)
    assert.are.equal(Protocol.SKILLS.GOLDEN_BELL, events[1].skill)
    assert.are.equal(full_ticks, events[1].duration_ticks)
    assert.is_near(before_cast.x_m, events[1].x_m, 1e-9)
    assert.is_near(before_cast.y_m, events[1].y_m, 1e-9)
    assert.is_near(before_cast.heading_rad, events[1].heading_rad, 1e-9)
    assert.is_string(assert(Protocol.encode(Protocol.new_message(
      Protocol.MESSAGE_TYPES.EVENT,
      1,
      { events = events }
    ))))

    local protection_expired_tick = SPAWN_TICK + Config.SPAWN.PROTECTION_S * Config.TICK_RATE
    step_to(sim, protection_expired_tick)
    local still_guarded = sim:snapshot().snakes[1]
    assert.are.equal(0, still_guarded.buffs.protection_ticks)
    assert.are.equal(full_ticks - (protection_expired_tick - cast_tick), still_guarded.buffs.golden_bell_ticks)
    assert.is_true(Core.Spawn.is_invulnerable(still_guarded))

    local turn_west = Protocol.new_message(Protocol.MESSAGE_TYPES.DIRECTION_INPUT, 4, {
      direction_x = -1,
      direction_y = 0,
    })
    assert.are.equal(true, sim:submit("acc-1", turn_west, protection_expired_tick + 1))
    step_to(sim, cast_tick + full_ticks)
    local expired = sim:snapshot().snakes[1]
    assert.are.equal(0, expired.buffs.golden_bell_ticks)
    assert.is_false(Core.Spawn.is_invulnerable(expired))
  end)

  it("重复释放同种 Buff 只刷新满时长整数 tick 且不叠加", function()
    local first_x_m = FIRST_NATURAL_SPAWN_TICK * BASE_STEP_M + COLLISION_OFFSET_M
    local second_spawn_tick = FIRST_NATURAL_SPAWN_TICK * 2
    local second_x_m = second_spawn_tick * BASE_STEP_M + COLLISION_OFFSET_M
    local rng = FakeRng.new(natural_spawn_values(
      UNIT_CENTER,
      { unit_for_x(first_x_m), unit_for_x(second_x_m) },
      { unit_for_y(0), unit_for_y(0) },
      { GOLDEN_BELL_ROLL, GOLDEN_BELL_ROLL }
    ))
    local sim = Core.Simulation.new({ rng = rng })
    spawn_snake(sim)
    step_to(sim, FIRST_NATURAL_SPAWN_TICK + 1)
    sim:drain_events()

    local full_ticks = Config.SKILLS.GoldenBell.DURATION_S * Config.TICK_RATE
    local first_cast_tick = FIRST_NATURAL_SPAWN_TICK + 2
    assert.are.equal(true, sim:submit(
      "acc-1",
      cast_skill_message(3, "acc-1:cast-golden-1", Protocol.SKILLS.GOLDEN_BELL),
      first_cast_tick
    ))
    step_to(sim, first_cast_tick)
    assert.are.equal(full_ticks, sim:snapshot().snakes[1].buffs.golden_bell_ticks)
    sim:drain_events()

    step_to(sim, second_spawn_tick + 1)
    local recast_ready = sim:snapshot().snakes[1]
    assert.are.equal(Protocol.SKILLS.GOLDEN_BELL, recast_ready.held_skill)
    assert.are.equal(full_ticks - 5, recast_ready.buffs.golden_bell_ticks)
    sim:drain_events()

    local second_cast_tick = second_spawn_tick + 2
    assert.are.equal(true, sim:submit(
      "acc-1",
      cast_skill_message(4, "acc-1:cast-golden-2", Protocol.SKILLS.GOLDEN_BELL),
      second_cast_tick
    ))
    step_to(sim, second_cast_tick)
    local refreshed = sim:snapshot().snakes[1]
    assert.are.equal(full_ticks, refreshed.buffs.golden_bell_ticks)
    assert.are.equal("integer", math.type(refreshed.buffs.golden_bell_ticks))
    assert.is_nil(refreshed.held_skill)
    assert.is_true(Core.Spawn.is_invulnerable(refreshed))
    local events = sim:drain_events()
    assert.are.equal(1, #events)
    assert.are.equal(Protocol.EVENT_TYPES.SKILL_CAST, events[1].event_type)
    assert.are.equal(full_ticks, events[1].duration_ticks)
  end)

  it("释放飞毛腿获得 30 秒 +100% 速度并可突破基础上限至 50 m/s", function()
    local max_base_tiers = Config.ATTRIBUTES.SPEED.MAX_BASE_TIERS
    local base_speed_mps = Formulas.effectiveSpeedMps(
      max_base_tiers,
      0,
      false,
      false,
      false
    )
    local boosted_speed_mps = Formulas.effectiveSpeedMps(
      max_base_tiers,
      0,
      true,
      false,
      false
    )
    local base_step_m = base_speed_mps / Config.TICK_RATE
    local boosted_step_m = boosted_speed_mps / Config.TICK_RATE
    local first_pickup_x_m = FIRST_NATURAL_SPAWN_TICK * base_step_m + COLLISION_OFFSET_M
    local second_spawn_tick = FIRST_NATURAL_SPAWN_TICK * 2
    local first_cast_tick = FIRST_NATURAL_SPAWN_TICK + 2
    local second_cast_tick = second_spawn_tick + 2
    local second_pickup_x_m = FIRST_NATURAL_SPAWN_TICK * base_step_m
      + FIRST_NATURAL_SPAWN_TICK * boosted_step_m
      + COLLISION_OFFSET_M
    local rng = FakeRng.new(natural_spawn_values(
      UNIT_CENTER,
      { unit_for_x(first_pickup_x_m), unit_for_x(second_pickup_x_m) },
      { unit_for_y(0), unit_for_y(0) },
      { SPEED_BOOTS_ROLL, SPEED_BOOTS_ROLL }
    ))
    local sim = Core.Simulation.new({ rng = rng })
    assert.is_true(sim:set_permanent_levels("acc-1", { SPEED = max_base_tiers }))
    spawn_snake(sim)
    step_to(sim, FIRST_NATURAL_SPAWN_TICK + 1)
    local before_cast = sim:snapshot().snakes[1]
    assert.are.equal(Protocol.SKILLS.SPEED_BOOTS, before_cast.held_skill)
    sim:drain_events()

    assert.are.equal(true, sim:submit(
      "acc-1",
      cast_skill_message(3, "acc-1:cast-speed-1", Protocol.SKILLS.SPEED_BOOTS),
      first_cast_tick
    ))
    step_to(sim, first_cast_tick)
    local full_ticks = Config.SKILLS.SpeedBoots.DURATION_S * Config.TICK_RATE
    local snapshot = sim:snapshot()
    local snake = snapshot.snakes[1]
    assert.are.equal(full_ticks, snake.buffs.speed_boots_ticks)
    assert.are.equal("integer", math.type(snake.buffs.speed_boots_ticks))
    assert.is_nil(snake.held_skill)
    assert.are.equal(50, boosted_speed_mps)
    assert.are.equal(boosted_speed_mps, Core.Attributes.speed_mps(snake))
    assert.is_near(before_cast.x_m + boosted_step_m, snake.x_m, 1e-9)
    sim:drain_events()

    step_to(sim, second_spawn_tick + 1)
    local recast_ready = sim:snapshot().snakes[1]
    assert.are.equal(Protocol.SKILLS.SPEED_BOOTS, recast_ready.held_skill)
    assert.are.equal(full_ticks - 5, recast_ready.buffs.speed_boots_ticks)
    assert.are.equal(boosted_speed_mps, Core.Attributes.speed_mps(recast_ready))
    sim:drain_events()

    assert.are.equal(true, sim:submit(
      "acc-1",
      cast_skill_message(4, "acc-1:cast-speed-2", Protocol.SKILLS.SPEED_BOOTS),
      second_cast_tick
    ))
    step_to(sim, second_cast_tick)
    local refreshed = sim:snapshot().snakes[1]
    assert.are.equal(full_ticks, refreshed.buffs.speed_boots_ticks)
    assert.are.equal(boosted_speed_mps, Core.Attributes.speed_mps(refreshed))
  end)

  it("释放巨大化同步放大体型、碰撞半径与跟随间距至 500%", function()
    local max_base_tiers = Config.ATTRIBUTES.SIZE.MAX_BASE_TIERS
    local pickup_x_m = FIRST_NATURAL_SPAWN_TICK * BASE_STEP_M + COLLISION_OFFSET_M
    local rng = FakeRng.new(natural_spawn_values(
      UNIT_CENTER,
      { unit_for_x(pickup_x_m) },
      { unit_for_y(0) },
      { GIANTIZE_ROLL }
    ))
    local sim = Core.Simulation.new({ rng = rng })
    assert.is_true(sim:set_permanent_levels("acc-1", { SIZE = max_base_tiers }))
    spawn_snake(sim)
    step_to(sim, FIRST_NATURAL_SPAWN_TICK + 1)
    local before_cast = sim:snapshot().snakes[1]
    assert.are.equal(Protocol.SKILLS.GIANTIZE, before_cast.held_skill)
    assert.are.equal(4.0, Core.Attributes.diameter_m(before_cast))
    assert.are.equal(4.0, Core.Attributes.follow_spacing_m(before_cast))
    sim:drain_events()

    local cast_tick = FIRST_NATURAL_SPAWN_TICK + 2
    assert.are.equal(true, sim:submit(
      "acc-1",
      cast_skill_message(3, "acc-1:cast-giantize", Protocol.SKILLS.GIANTIZE),
      cast_tick
    ))
    step_to(sim, cast_tick)
    local full_ticks = Config.SKILLS.Giantize.DURATION_S * Config.TICK_RATE
    local snapshot = sim:snapshot()
    local snake = snapshot.snakes[1]
    assert.are.equal(full_ticks, snake.buffs.giantize_ticks)
    assert.are.equal("integer", math.type(snake.buffs.giantize_ticks))
    assert.is_nil(snake.held_skill)
    assert.are.equal(5.0, Core.Attributes.diameter_m(snake))
    assert.are.equal(5.0, Core.Attributes.follow_spacing_m(snake))
    assert.are.equal(2.5, Core.Attributes.head_collision_radius_m(snake))
    assert.are.equal(2.5, Core.Attributes.segment_collision_radius_m(snake))
    assert.is_near(snake.x_m - 5.0, snake.segments[1].x_m, 1e-9)
    assert.is_near(snake.y_m, snake.segments[1].y_m, 1e-9)

    local events = sim:drain_events()
    assert.are.equal(1, #events)
    assert.are.equal(Protocol.EVENT_TYPES.SKILL_CAST, events[1].event_type)
    assert.are.equal(Protocol.SKILLS.GIANTIZE, events[1].skill)
    assert.are.equal(full_ticks, events[1].duration_ticks)

    step_to(sim, cast_tick + 1)
    local next_tick = sim:snapshot().snakes[1]
    assert.are.equal(full_ticks - 1, next_tick.buffs.giantize_ticks)
    assert.are.equal(5.0, Core.Attributes.diameter_m(next_tick))
    assert.are.equal(5.0, Core.Attributes.follow_spacing_m(next_tick))
  end)

  it("释放吸尘器将前方吸附半径扩至 25 m 且仍豁免 DisguiseMine", function()
    local max_base_tiers = Config.ATTRIBUTES.MAGNET.MAX_BASE_TIERS
    local vacuum_pickup_x_m = FIRST_NATURAL_SPAWN_TICK * BASE_STEP_M + COLLISION_OFFSET_M
    local golden_bell_x_m = 24.0
    local disguise_mine_x_m = 30.0
    local rng = FakeRng.new(natural_spawn_values(
      UNIT_CENTER,
      {
        unit_for_x(vacuum_pickup_x_m),
        unit_for_x(golden_bell_x_m),
        unit_for_x(disguise_mine_x_m),
      },
      { unit_for_y(0), unit_for_y(0), unit_for_y(0) },
      { VACUUM_ROLL, GOLDEN_BELL_ROLL, DISGUISE_MINE_ROLL }
    ))
    local sim = Core.Simulation.new({ rng = rng })
    assert.is_true(sim:set_permanent_levels("acc-1", { MAGNET = max_base_tiers }))
    spawn_snake(sim)
    step_to(sim, FIRST_NATURAL_SPAWN_TICK + 1)
    local before_cast = sim:snapshot().snakes[1]
    assert.are.equal(Protocol.SKILLS.VACUUM, before_cast.held_skill)
    assert.are.equal(15.0, Core.Attributes.magnet_radius_m(before_cast))
    sim:drain_events()

    local cast_tick = FIRST_NATURAL_SPAWN_TICK + 2
    assert.are.equal(true, sim:submit(
      "acc-1",
      cast_skill_message(3, "acc-1:cast-vacuum", Protocol.SKILLS.VACUUM),
      cast_tick
    ))
    step_to(sim, cast_tick)
    local full_ticks = Config.SKILLS.Vacuum.DURATION_S * Config.TICK_RATE
    local snapshot = sim:snapshot()
    local snake = snapshot.snakes[1]
    assert.are.equal(full_ticks, snake.buffs.vacuum_ticks)
    assert.are.equal("integer", math.type(snake.buffs.vacuum_ticks))
    assert.is_nil(snake.held_skill)
    assert.are.equal(25.0, Core.Attributes.magnet_radius_m(snake))
    assert.are.equal(25.0, Core.Absorption.effective_radius_m(snake))
    assert.is_true(Core.Absorption.is_in_forward_semicircle(
      snake,
      snake.x_m + math.cos(snake.heading_rad) * 24.9,
      snake.y_m + math.sin(snake.heading_rad) * 24.9
    ))
    assert.is_false(Core.Absorption.is_in_forward_semicircle(
      snake,
      snake.x_m + math.cos(snake.heading_rad) * 25.1,
      snake.y_m + math.sin(snake.heading_rad) * 25.1
    ))
    sim:drain_events()

    step_to(sim, FIRST_NATURAL_SPAWN_TICK * 3 + 2)
    local mid = sim:snapshot()
    local moving_golden_bell = pickup_by_kind(mid, Protocol.PICKUP_KINDS.GOLDEN_BELL)
    local disguise_mine = pickup_by_kind(mid, Protocol.PICKUP_KINDS.DISGUISE_MINE)
    assert.is_not_nil(moving_golden_bell)
    assert.is_not_nil(disguise_mine)
    assert.is_near(16.0, moving_golden_bell.x_m, 1e-9)
    assert.is_near(disguise_mine_x_m, disguise_mine.x_m, 1e-9)
    assert.is_near(0, disguise_mine.y_m, 1e-9)
    assert.is_nil(mid.snakes[1].held_skill)
    sim:drain_events()

    step_to(sim, cast_tick + 19)
    local picked = sim:snapshot()
    assert.are.equal(Protocol.SKILLS.GOLDEN_BELL, picked.snakes[1].held_skill)
    assert.is_nil(pickup_by_kind(picked, Protocol.PICKUP_KINDS.GOLDEN_BELL))
    local still_mine = pickup_by_kind(picked, Protocol.PICKUP_KINDS.DISGUISE_MINE)
    assert.is_not_nil(still_mine)
    assert.is_near(disguise_mine_x_m, still_mine.x_m, 1e-9)
    local events = sim:drain_events()
    assert.are.equal(1, #events)
    assert.are.equal(Protocol.PICKUP_KINDS.GOLDEN_BELL, events[1].pickup_kind)
  end)

  it("未持有、错配、未知与未实现技能释放均由服务端拒绝且不消耗", function()
    local pickup_x_m = FIRST_NATURAL_SPAWN_TICK * BASE_STEP_M + COLLISION_OFFSET_M
    local rng = FakeRng.new(natural_spawn_values(
      UNIT_CENTER,
      { unit_for_x(pickup_x_m) },
      { unit_for_y(0) },
      { AUTO_TURRET_ROLL }
    ))
    local sim = Core.Simulation.new({ rng = rng })
    spawn_snake(sim)

    assert.are.equal(true, sim:submit(
      "acc-1",
      cast_skill_message(3, "acc-1:cast-empty", Protocol.SKILLS.GOLDEN_BELL),
      2
    ))
    step_to(sim, 2)
    assert.are.same({}, sim:drain_events())
    assert.is_nil(sim:snapshot().snakes[1].held_skill)
    assert.are.equal(0, sim:snapshot().snakes[1].buffs.golden_bell_ticks)

    step_to(sim, FIRST_NATURAL_SPAWN_TICK + 1)
    assert.are.equal(Protocol.SKILLS.AUTO_TURRET, sim:snapshot().snakes[1].held_skill)
    sim:drain_events()

    assert.are.equal(true, sim:submit(
      "acc-1",
      cast_skill_message(4, "acc-1:cast-mismatch", Protocol.SKILLS.GOLDEN_BELL),
      8
    ))
    step_to(sim, 8)
    assert.are.same({}, sim:drain_events())
    assert.are.equal(Protocol.SKILLS.AUTO_TURRET, sim:snapshot().snakes[1].held_skill)

    assert.are.equal(true, sim:submit(
      "acc-1",
      cast_skill_message(5, "acc-1:cast-unimplemented", Protocol.SKILLS.AUTO_TURRET),
      9
    ))
    step_to(sim, 9)
    assert.are.same({}, sim:drain_events())
    assert.are.equal(Protocol.SKILLS.AUTO_TURRET, sim:snapshot().snakes[1].held_skill)

    assert.are.equal(true, sim:submit(
      "acc-1",
      cast_skill_message(6, "acc-1:cast-unknown", "UnknownSkill"),
      10
    ))
    step_to(sim, 10)
    assert.are.same({}, sim:drain_events())
    local final = sim:snapshot().snakes[1]
    assert.are.equal(Protocol.SKILLS.AUTO_TURRET, final.held_skill)
    assert.are.equal(0, final.buffs.golden_bell_ticks)
    assert.are.equal(0, final.buffs.speed_boots_ticks)
    assert.are.equal(0, final.buffs.giantize_ticks)
    assert.are.equal(0, final.buffs.vacuum_ticks)
  end)

  it("阵亡后释放技能被服务端拒绝且不产生事件", function()
    local spawn_x_m = 88.0
    local pickup_x_m = spawn_x_m
      + FIRST_NATURAL_SPAWN_TICK * BASE_STEP_M
      + COLLISION_OFFSET_M
    local rng = FakeRng.new({
      int_values = { GOLDEN_BELL_ROLL },
      int_default = FOOD1_ROLL,
      unit_values = {
        UNIT_CENTER,
        safe_spawn_unit_for_x(spawn_x_m),
        unit_for_y(0),
        unit_for_x(pickup_x_m),
        unit_for_y(0),
      },
      unit_default = UNIT_CENTER,
    })
    local sim = Core.Simulation.new({ rng = rng })
    spawn_snake(sim)
    step_to(sim, FIRST_NATURAL_SPAWN_TICK + 1)
    assert.are.equal(Protocol.SKILLS.GOLDEN_BELL, sim:snapshot().snakes[1].held_skill)

    local death_tick = SPAWN_TICK + Config.SPAWN.PROTECTION_S * Config.TICK_RATE
    step_to(sim, death_tick)
    assert.are.same({}, sim:snapshot().snakes)
    sim:drain_events()

    assert.are.equal(true, sim:submit(
      "acc-1",
      cast_skill_message(3, "acc-1:cast-dead", Protocol.SKILLS.GOLDEN_BELL),
      death_tick + 1
    ))
    step_to(sim, death_tick + 1)
    assert.are.same({}, sim:snapshot().snakes)
    assert.are.same({}, sim:drain_events())
  end)

  it("放置物离房清理入口按所有者移除并保留其他实体", function()
    local state = {
      placed = {
        { entity_id = 1, owner_id = 10 },
        { entity_id = 2, owner_id = 20 },
        { entity_id = 3, owner_id = 10 },
      },
    }
    assert.are.equal(2, Core.Skills.clear_placed_on_leave(state, 10))
    assert.are.equal(1, #state.placed)
    assert.are.equal(2, state.placed[1].entity_id)
    assert.are.equal(20, state.placed[1].owner_id)
    assert.are.equal(0, Core.Skills.clear_placed_on_leave(state, 10))
    assert.are.equal(0, Core.Skills.clear_placed_on_leave({}, 10))
  end)
end)
