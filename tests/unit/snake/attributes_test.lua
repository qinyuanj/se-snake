local Core = require("tests.support.player_core")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local FakeRng = require("tests.support.fake_rng")

local Config = Kernel.Config
local Formulas = Kernel.Formulas
local FIXED_SEED = 20261220
local UNIT_CENTER = 0.5
local FIRST_NATURAL_SPAWN_TICK = Config.TICK_RATE / Config.NATURAL_SPAWN_POOL.RATE_PER_S
local COLLISION_OFFSET_M = 0.3
local HALF_WIDTH_M = Config.ARENA.WIDTH_M / 2
local HALF_HEIGHT_M = Config.ARENA.HEIGHT_M / 2
local NATURAL_MARGIN_M = Config.NATURAL_SPAWN_POOL.BOUNDARY_MARGIN_M
local MIN_X_M = -HALF_WIDTH_M + NATURAL_MARGIN_M
local MAX_X_M = HALF_WIDTH_M - NATURAL_MARGIN_M
local MIN_Y_M = -HALF_HEIGHT_M + NATURAL_MARGIN_M
local MAX_Y_M = HALF_HEIGHT_M - NATURAL_MARGIN_M
local NATURAL_WEIGHT_ORDER = {
  Protocol.PICKUP_KINDS.FOOD1,
  Protocol.PICKUP_KINDS.FOOD3,
  Protocol.PICKUP_KINDS.FOOD5,
  Protocol.PICKUP_KINDS.SPEED_PICKUP,
  Protocol.PICKUP_KINDS.SIZE_PICKUP,
  Protocol.PICKUP_KINDS.MAGNET_PICKUP,
}

local function first_weight_roll(pickup_kind)
  local cumulative = 0
  for i = 1, #NATURAL_WEIGHT_ORDER do
    local kind = NATURAL_WEIGHT_ORDER[i]
    if kind == pickup_kind then
      return cumulative + 1
    end
    cumulative = cumulative + Config.NATURAL_SPAWN_POOL.WEIGHTS[kind]
  end
  error("未知自然刷新拾取物: " .. tostring(pickup_kind))
end

local WEIGHT_ROLLS = {
  SPEED_PICKUP = first_weight_roll(Protocol.PICKUP_KINDS.SPEED_PICKUP),
  SIZE_PICKUP = first_weight_roll(Protocol.PICKUP_KINDS.SIZE_PICKUP),
  MAGNET_PICKUP = first_weight_roll(Protocol.PICKUP_KINDS.MAGNET_PICKUP),
}

local function unit_for_x(x_m)
  return (x_m - MIN_X_M) / (MAX_X_M - MIN_X_M)
end

local function unit_for_y(y_m)
  return (y_m - MIN_Y_M) / (MAX_Y_M - MIN_Y_M)
end

local function natural_spawn_values(heading_unit, x_units, y_units, rolls)
  local units = { heading_unit, UNIT_CENTER, UNIT_CENTER }
  for i = 1, #rolls do
    units[#units + 1] = x_units[i]
    units[#units + 1] = y_units[i]
  end
  return {
    int_values = rolls,
    unit_values = units,
  }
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

local function choose_revive_message(seq, request_id)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, seq, {
    request_id = request_id,
    mode = Protocol.REVIVE_MODES.FREE,
  })
end

local function spawn_snake(sim, account_id)
  assert.are.equal(true, sim:submit(account_id, enter_message(1, account_id .. ":enter"), 1))
  assert.are.equal(true, sim:submit(
    account_id,
    select_color_message(2, account_id .. ":color", 5),
    1
  ))
  assert.are.equal(1, sim:step())
  sim:drain_events()
  return sim:snapshot().snakes[1]
end

local function step_to(sim, target_tick)
  local tick = sim:snapshot().tick
  while tick < target_tick do
    tick = sim:step()
  end
end

describe("server.arena 公开门面：StatPickup 与三层属性上限", function()
  it("账号会话永久等级默认 0，注入后出生快照反映有效档位且不计入局内拾取计数", function()
    local default_sim = Core.Simulation.new({ seed = FIXED_SEED })
    local default_born = spawn_snake(default_sim, "acc-default")
    assert.are.equal(0, default_born.attributes.speed_tier)
    assert.are.equal(0, default_born.attributes.size_tier)
    assert.are.equal(0, default_born.attributes.magnet_tier)
    assert.are.same({ speed = 0, size = 0, magnet = 0 }, default_born.stat_pickup_counts)

    local injected_sim = Core.Simulation.new({ seed = FIXED_SEED })
    assert.is_true(injected_sim:set_permanent_levels("acc-injected", {
      SPEED = 10,
      SIZE = 5,
      MAGNET = 4,
    }))
    local injected = spawn_snake(injected_sim, "acc-injected")
    assert.are.equal(10, injected.attributes.speed_tier)
    assert.are.equal(5, injected.attributes.size_tier)
    assert.are.equal(4, injected.attributes.magnet_tier)
    assert.are.same({ speed = 0, size = 0, magnet = 0 }, injected.stat_pickup_counts)
  end)

  it("永久等级注入拒绝非法账号、非法字段与越界档位，且失败时不产生部分写入", function()
    local cases = {
      { "", { SPEED = 1 } },
      { "acc-1", "not-a-table" },
      { "acc-1", { UNKNOWN = 1 } },
      { "acc-1", { SPEED = -1 } },
      { "acc-1", { SPEED = Config.ATTRIBUTES.SPEED.MAX_BASE_TIERS + 1 } },
      { "acc-1", { SPEED = 1.5 } },
      { "acc-1", { SPEED = "1" } },
      { "acc-1", { SPEED = math.huge } },
      { "acc-1", { SPEED = 0 / 0 } },
      { "acc-1", { SPEED = 3, MAGNET = -1 } },
    }
    for _, case in ipairs(cases) do
      local sim = Core.Simulation.new({ seed = FIXED_SEED })
      local ok, err = sim:set_permanent_levels(case[1], case[2])
      assert.is_false(ok)
      assert.is_string(err)
      local born = spawn_snake(sim, "acc-1")
      assert.are.equal(0, born.attributes.speed_tier)
      assert.are.equal(0, born.attributes.size_tier)
      assert.are.equal(0, born.attributes.magnet_tier)
    end
  end)

  it("会话永久等级在出生时决定有效速度、间距、碰撞范围与吸收半径", function()
    local sim = Core.Simulation.new({ seed = FIXED_SEED })
    assert.is_true(sim:set_permanent_levels("acc-1", {
      SPEED = 10,
      SIZE = 5,
      MAGNET = 4,
    }))
    local born = spawn_snake(sim, "acc-1")

    assert.are.equal(
      Formulas.effectiveSpeedMps(10, 0, false, false, false),
      Core.Attributes.speed_mps(born)
    )
    assert.are.equal(
      Formulas.effectiveDiameterM(5, 0, false),
      Core.Attributes.diameter_m(born)
    )
    assert.are.equal(
      Formulas.effectiveDiameterM(5, 0, false) / 2,
      Core.Attributes.head_collision_radius_m(born)
    )
    assert.are.equal(
      Core.Attributes.head_collision_radius_m(born),
      Core.Attributes.segment_collision_radius_m(born)
    )
    assert.are.equal(
      Formulas.effectiveFollowSpacingM(5, 0, false),
      Core.Attributes.follow_spacing_m(born)
    )
    assert.are.equal(
      Formulas.effectiveMagnetRadiusM(4, 0, false),
      Core.Attributes.magnet_radius_m(born)
    )

    local heading_rad = born.heading_rad
    local step_m = Core.Attributes.speed_mps(born) / Config.TICK_RATE
    assert.are.equal(2, sim:step())
    local moved = sim:snapshot().snakes[1]
    assert.is_near(born.x_m + math.cos(heading_rad) * step_m, moved.x_m, 1e-9)
    assert.is_near(born.y_m + math.sin(heading_rad) * step_m, moved.y_m, 1e-9)

    local spacing_m = Core.Attributes.follow_spacing_m(moved)
    assert.is_near(moved.x_m - math.cos(heading_rad) * spacing_m, moved.segments[1].x_m, 1e-9)
    assert.is_near(moved.y_m - math.sin(heading_rad) * spacing_m, moved.segments[1].y_m, 1e-9)

    assert.are.equal(2.0, Core.Absorption.effective_radius_m(moved))
    assert.is_true(Core.Absorption.is_in_forward_semicircle(
      moved,
      moved.x_m + math.cos(heading_rad) * 1.99,
      moved.y_m + math.sin(heading_rad) * 1.99
    ))

    local absorb_step_m = Formulas.absorptionSpeedMps(Core.Attributes.speed_mps(moved)) / Config.TICK_RATE
    local contact_offset_m = absorb_step_m + Core.Attributes.head_collision_radius_m(moved) - 0.01
    local _, _, picked = Core.Absorption.advance_absorbed_pickup(
      moved,
      moved.x_m + math.cos(heading_rad) * contact_offset_m,
      moved.y_m + math.sin(heading_rad) * contact_offset_m
    )
    assert.is_true(picked)
  end)

  it("SpeedPickup 提升速度档位并写入快照与拾取事件，下一 tick 按新速度移动", function()
    local base_step_m = Formulas.effectiveSpeedMps(0, 0, false, false, false) / Config.TICK_RATE
    local pickup_x_m = FIRST_NATURAL_SPAWN_TICK * base_step_m + COLLISION_OFFSET_M
    local rng = FakeRng.new(natural_spawn_values(
      UNIT_CENTER,
      { unit_for_x(pickup_x_m) },
      { unit_for_y(0) },
      { WEIGHT_ROLLS.SPEED_PICKUP }
    ))
    local sim = Core.Simulation.new({ rng = rng })
    spawn_snake(sim, "acc-1")
    step_to(sim, FIRST_NATURAL_SPAWN_TICK)
    local spawned = sim:snapshot().pickups[1]
    assert.are.equal(Protocol.PICKUP_KINDS.SPEED_PICKUP, spawned.pickup_kind)

    step_to(sim, FIRST_NATURAL_SPAWN_TICK + 1)
    local snapshot = sim:snapshot()
    assert.are.same({}, snapshot.pickups)
    local snake = snapshot.snakes[1]
    assert.are.equal(1, snake.attributes.speed_tier)
    assert.are.same({ speed = 1, size = 0, magnet = 0 }, snake.stat_pickup_counts)
    assert.are.equal(
      Formulas.effectiveSpeedMps(1, 0, false, false, false),
      Core.Attributes.speed_mps(snake)
    )
    assert.are.equal(Config.SCORE.INITIAL, snake.score)

    local events = sim:drain_events()
    assert.are.equal(1, #events)
    assert.are.equal(Protocol.EVENT_TYPES.PICKUP, events[1].event_type)
    assert.are.equal(spawned.entity_id, events[1].pickup_id)
    assert.are.equal(Protocol.PICKUP_KINDS.SPEED_PICKUP, events[1].pickup_kind)
    assert.are.equal(0, events[1].score_delta)
    assert.are.equal(1, events[1].stat_pickup_count)

    local heading_rad = snake.heading_rad
    step_to(sim, FIRST_NATURAL_SPAWN_TICK + 2)
    local moved = sim:snapshot().snakes[1]
    local new_step_m = Formulas.effectiveSpeedMps(1, 0, false, false, false) / Config.TICK_RATE
    assert.is_near(snake.x_m + math.cos(heading_rad) * new_step_m, moved.x_m, 1e-9)
    assert.is_near(snake.y_m + math.sin(heading_rad) * new_step_m, moved.y_m, 1e-9)
  end)

  it("SizePickup 提升体型并即时同步跟随间距与蛇头蛇身碰撞半径", function()
    local base_step_m = Formulas.effectiveSpeedMps(0, 0, false, false, false) / Config.TICK_RATE
    local first_pickup_x_m = FIRST_NATURAL_SPAWN_TICK * base_step_m + COLLISION_OFFSET_M
    local second_spawn_tick = FIRST_NATURAL_SPAWN_TICK * 2
    local second_pickup_x_m = second_spawn_tick * base_step_m + 0.53
    local rng = FakeRng.new(natural_spawn_values(
      UNIT_CENTER,
      { unit_for_x(first_pickup_x_m), unit_for_x(second_pickup_x_m) },
      { unit_for_y(0), unit_for_y(0) },
      { WEIGHT_ROLLS.SIZE_PICKUP, WEIGHT_ROLLS.SIZE_PICKUP }
    ))
    local sim = Core.Simulation.new({ rng = rng })
    spawn_snake(sim, "acc-1")

    step_to(sim, FIRST_NATURAL_SPAWN_TICK + 1)
    local first = sim:snapshot().snakes[1]
    assert.are.equal(1, first.attributes.size_tier)
    assert.are.same({ speed = 0, size = 1, magnet = 0 }, first.stat_pickup_counts)
    assert.are.equal(0.55, Core.Attributes.head_collision_radius_m(first))
    assert.are.equal(0.55, Core.Attributes.segment_collision_radius_m(first))
    local spacing_after_first_m = Formulas.effectiveFollowSpacingM(1, 0, false)
    assert.are.equal(spacing_after_first_m, Core.Attributes.follow_spacing_m(first))
    assert.is_near(first.x_m - spacing_after_first_m, first.segments[1].x_m, 1e-9)
    assert.is_near(first.y_m, first.segments[1].y_m, 1e-9)
    assert.are.equal(Config.SCORE.INITIAL, first.score)

    local first_events = sim:drain_events()
    assert.are.equal(1, #first_events)
    assert.are.equal(1, first_events[1].stat_pickup_count)

    step_to(sim, second_spawn_tick)
    assert.are.equal(1, #sim:snapshot().pickups)
    step_to(sim, second_spawn_tick + 1)
    local second = sim:snapshot().snakes[1]
    assert.are.equal(2, second.attributes.size_tier)
    assert.are.same({ speed = 0, size = 2, magnet = 0 }, second.stat_pickup_counts)
    assert.are.equal(0.6, Core.Attributes.head_collision_radius_m(second))
    assert.are.equal(0.6, Core.Attributes.segment_collision_radius_m(second))
    local spacing_after_second_m = Formulas.effectiveFollowSpacingM(2, 0, false)
    assert.are.equal(spacing_after_second_m, Core.Attributes.follow_spacing_m(second))
    assert.is_near(second.x_m - spacing_after_second_m, second.segments[1].x_m, 1e-9)
    assert.is_near(second.y_m, second.segments[1].y_m, 1e-9)

    local second_events = sim:drain_events()
    assert.are.equal(1, #second_events)
    assert.are.equal(Protocol.PICKUP_KINDS.SIZE_PICKUP, second_events[1].pickup_kind)
    assert.are.equal(2, second_events[1].stat_pickup_count)
  end)

  it("MagnetPickup 提升吸收半径并使碰撞范围外的前方道具可被吸附拾取", function()
    local base_step_m = Formulas.effectiveSpeedMps(0, 0, false, false, false) / Config.TICK_RATE
    local spawn_ticks = {
      FIRST_NATURAL_SPAWN_TICK,
      FIRST_NATURAL_SPAWN_TICK * 2,
      FIRST_NATURAL_SPAWN_TICK * 3,
    }
    local offsets_m = { COLLISION_OFFSET_M, COLLISION_OFFSET_M, 0.8 }
    local x_units = {}
    local y_units = {}
    local rolls = {}
    for i = 1, #spawn_ticks do
      x_units[i] = unit_for_x(spawn_ticks[i] * base_step_m + offsets_m[i])
      y_units[i] = unit_for_y(0)
      rolls[i] = WEIGHT_ROLLS.MAGNET_PICKUP
    end
    local rng = FakeRng.new(natural_spawn_values(UNIT_CENTER, x_units, y_units, rolls))
    local sim = Core.Simulation.new({ rng = rng })
    spawn_snake(sim, "acc-1")

    step_to(sim, spawn_ticks[1] + 1)
    local first = sim:snapshot().snakes[1]
    assert.are.equal(1, first.attributes.magnet_tier)
    assert.are.same({ speed = 0, size = 0, magnet = 1 }, first.stat_pickup_counts)
    assert.are.equal(0.5, Core.Attributes.magnet_radius_m(first))
    assert.are.equal(0.5, Core.Absorption.effective_radius_m(first))
    assert.are.equal(1, sim:drain_events()[1].stat_pickup_count)

    step_to(sim, spawn_ticks[2] + 1)
    local second = sim:snapshot().snakes[1]
    assert.are.equal(2, second.attributes.magnet_tier)
    assert.are.same({ speed = 0, size = 0, magnet = 2 }, second.stat_pickup_counts)
    assert.are.equal(1.0, Core.Attributes.magnet_radius_m(second))
    assert.are.equal(2, sim:drain_events()[1].stat_pickup_count)

    step_to(sim, spawn_ticks[3])
    assert.are.equal(1, #sim:snapshot().pickups)
    step_to(sim, spawn_ticks[3] + 1)
    local snapshot = sim:snapshot()
    assert.are.same({}, snapshot.pickups)
    local third = snapshot.snakes[1]
    assert.are.equal(3, third.attributes.magnet_tier)
    assert.are.same({ speed = 0, size = 0, magnet = 3 }, third.stat_pickup_counts)
    assert.are.equal(1.5, Core.Attributes.magnet_radius_m(third))
    assert.are.equal(Config.SCORE.INITIAL, third.score)
    local events = sim:drain_events()
    assert.are.equal(1, #events)
    assert.are.equal(Protocol.PICKUP_KINDS.MAGNET_PICKUP, events[1].pickup_kind)
    assert.are.equal(3, events[1].stat_pickup_count)
  end)

  it("永久与局内共用 30 档上限：达上限后继续拾取仍消耗但计数不产生隐藏叠层", function()
    local permanent_speed = Config.ATTRIBUTES.SPEED.MAX_BASE_TIERS - 1
    local permanent_speed_mps = Formulas.effectiveSpeedMps(permanent_speed, 0, false, false, false)
    local permanent_step_m = permanent_speed_mps / Config.TICK_RATE
    local capped_step_m = Formulas.effectiveSpeedMps(30, 0, false, false, false) / Config.TICK_RATE
    local first_pickup_x_m = FIRST_NATURAL_SPAWN_TICK * permanent_step_m + COLLISION_OFFSET_M
    local second_spawn_tick = FIRST_NATURAL_SPAWN_TICK * 2
    local head_x_at_second_pickup_m = FIRST_NATURAL_SPAWN_TICK * permanent_step_m
      + FIRST_NATURAL_SPAWN_TICK * capped_step_m
    local second_pickup_x_m = head_x_at_second_pickup_m + COLLISION_OFFSET_M
    local rng = FakeRng.new(natural_spawn_values(
      UNIT_CENTER,
      { unit_for_x(first_pickup_x_m), unit_for_x(second_pickup_x_m) },
      { unit_for_y(0), unit_for_y(0) },
      { WEIGHT_ROLLS.SPEED_PICKUP, WEIGHT_ROLLS.SPEED_PICKUP }
    ))
    local sim = Core.Simulation.new({ rng = rng })
    assert.is_true(sim:set_permanent_levels("acc-1", { SPEED = permanent_speed }))
    spawn_snake(sim, "acc-1")

    step_to(sim, FIRST_NATURAL_SPAWN_TICK + 1)
    local first = sim:snapshot().snakes[1]
    assert.are.equal(Config.ATTRIBUTES.SPEED.MAX_BASE_TIERS, first.attributes.speed_tier)
    assert.are.same({ speed = 1, size = 0, magnet = 0 }, first.stat_pickup_counts)
    assert.are.equal(
      Formulas.effectiveSpeedMps(30, 0, false, false, false),
      Core.Attributes.speed_mps(first)
    )
    local first_events = sim:drain_events()
    assert.are.equal(1, #first_events)
    assert.are.equal(1, first_events[1].stat_pickup_count)

    step_to(sim, second_spawn_tick)
    assert.are.equal(1, #sim:snapshot().pickups)
    step_to(sim, second_spawn_tick + 1)
    local second_snapshot = sim:snapshot()
    assert.are.same({}, second_snapshot.pickups)
    local second = second_snapshot.snakes[1]
    assert.is_near(head_x_at_second_pickup_m, second.x_m, 1e-9)
    assert.are.equal(Config.ATTRIBUTES.SPEED.MAX_BASE_TIERS, second.attributes.speed_tier)
    assert.are.same({ speed = 1, size = 0, magnet = 0 }, second.stat_pickup_counts)
    assert.are.equal(
      Formulas.effectiveSpeedMps(30, 0, false, false, false),
      Core.Attributes.speed_mps(second)
    )
    assert.are.equal(Config.SCORE.INITIAL, second.score)
    local second_events = sim:drain_events()
    assert.are.equal(1, #second_events)
    assert.are.equal(Protocol.PICKUP_KINDS.SPEED_PICKUP, second_events[1].pickup_kind)
    assert.are.equal(0, second_events[1].score_delta)
    assert.are.equal(1, second_events[1].stat_pickup_count)
  end)

  it("三项永久等级满 30 档时继续拾取仍被消耗且档位与计数保持上限", function()
    local max_tiers = Config.ATTRIBUTES.SPEED.MAX_BASE_TIERS
    local speed_step_m = Formulas.effectiveSpeedMps(max_tiers, 0, false, false, false) / Config.TICK_RATE
    local spawn_ticks = {
      FIRST_NATURAL_SPAWN_TICK,
      FIRST_NATURAL_SPAWN_TICK * 2,
      FIRST_NATURAL_SPAWN_TICK * 3,
    }
    local rolls = {
      WEIGHT_ROLLS.SPEED_PICKUP,
      WEIGHT_ROLLS.SIZE_PICKUP,
      WEIGHT_ROLLS.MAGNET_PICKUP,
    }
    local expected_kinds = {
      Protocol.PICKUP_KINDS.SPEED_PICKUP,
      Protocol.PICKUP_KINDS.SIZE_PICKUP,
      Protocol.PICKUP_KINDS.MAGNET_PICKUP,
    }
    local x_units = {}
    local y_units = {}
    for i = 1, #spawn_ticks do
      x_units[i] = unit_for_x(spawn_ticks[i] * speed_step_m + COLLISION_OFFSET_M)
      y_units[i] = unit_for_y(0)
    end
    local rng = FakeRng.new(natural_spawn_values(UNIT_CENTER, x_units, y_units, rolls))
    local sim = Core.Simulation.new({ rng = rng })
    assert.is_true(sim:set_permanent_levels("acc-1", {
      SPEED = max_tiers,
      SIZE = max_tiers,
      MAGNET = max_tiers,
    }))
    spawn_snake(sim, "acc-1")
    step_to(sim, spawn_ticks[#spawn_ticks] + 1)

    local snapshot = sim:snapshot()
    assert.are.same({}, snapshot.pickups)
    local snake = snapshot.snakes[1]
    assert.are.equal(max_tiers, snake.attributes.speed_tier)
    assert.are.equal(max_tiers, snake.attributes.size_tier)
    assert.are.equal(max_tiers, snake.attributes.magnet_tier)
    assert.are.same({ speed = 0, size = 0, magnet = 0 }, snake.stat_pickup_counts)
    assert.are.equal(
      Formulas.effectiveSpeedMps(max_tiers, 0, false, false, false),
      Core.Attributes.speed_mps(snake)
    )
    assert.are.equal(
      Formulas.effectiveFollowSpacingM(max_tiers, 0, false),
      Core.Attributes.follow_spacing_m(snake)
    )
    assert.are.equal(
      Formulas.effectiveMagnetRadiusM(max_tiers, 0, false),
      Core.Attributes.magnet_radius_m(snake)
    )
    assert.are.equal(Config.SCORE.INITIAL, snake.score)

    local events = sim:drain_events()
    assert.are.equal(#rolls, #events)
    for i = 1, #rolls do
      assert.are.equal(Protocol.EVENT_TYPES.PICKUP, events[i].event_type)
      assert.are.equal(expected_kinds[i], events[i].pickup_kind)
      assert.are.equal(0, events[i].score_delta)
      assert.are.equal(0, events[i].stat_pickup_count)
    end
  end)

  it("复活重置局内拾取计数但保留账号会话永久等级", function()
    local permanent_speed_mps = Formulas.effectiveSpeedMps(5, 0, false, false, false)
    local permanent_step_m = permanent_speed_mps / Config.TICK_RATE
    local pickup_x_m = FIRST_NATURAL_SPAWN_TICK * permanent_step_m + COLLISION_OFFSET_M
    local rng = FakeRng.new({
      int_values = { WEIGHT_ROLLS.SPEED_PICKUP },
      int_default = 1,
      unit_values = {
        UNIT_CENTER,
        UNIT_CENTER,
        UNIT_CENTER,
        unit_for_x(pickup_x_m),
        unit_for_y(0),
      },
      unit_default = 0.0,
    })
    local sim = Core.Simulation.new({
      rng = rng,
      permanent_upgrades = { ["acc-1"] = { REVIVE_TIME_CARD = 12 } },
    })
    assert.is_true(sim:set_permanent_levels("acc-1", { SPEED = 5, SIZE = 2, MAGNET = 3 }))
    spawn_snake(sim, "acc-1")
    step_to(sim, FIRST_NATURAL_SPAWN_TICK + 1)
    local before_revive = sim:snapshot().snakes[1]
    assert.are.equal(6, before_revive.attributes.speed_tier)
    assert.are.same({ speed = 1, size = 0, magnet = 0 }, before_revive.stat_pickup_counts)

    while #sim:snapshot().snakes > 0 do
      sim:step()
    end
    local waiting = sim:snapshot().revive_waiting[1]
    assert.is_not_nil(waiting)
    for _ = 1, waiting.remaining_ticks do
      sim:step()
    end
    local ready_tick = sim:snapshot().tick
    assert.are.equal(true, sim:submit(
      "acc-1",
      choose_revive_message(3, "free-attribute-reset"),
      ready_tick + 1
    ))
    assert.are.equal(ready_tick + 1, sim:step())

    local revived = sim:snapshot().snakes[1]
    assert.are.equal(Formulas.initialScore(0), revived.score)
    assert.are.equal(5, revived.attributes.speed_tier)
    assert.are.equal(2, revived.attributes.size_tier)
    assert.are.equal(3, revived.attributes.magnet_tier)
    assert.are.same({ speed = 0, size = 0, magnet = 0 }, revived.stat_pickup_counts)
    assert.are.equal(permanent_speed_mps, Core.Attributes.speed_mps(revived))
    assert.are.equal(
      Formulas.effectiveFollowSpacingM(2, 0, false),
      Core.Attributes.follow_spacing_m(revived)
    )
    assert.are.equal(
      Formulas.effectiveMagnetRadiusM(3, 0, false),
      Core.Attributes.magnet_radius_m(revived)
    )
  end)

  it("体型档位同步放大蛇头对蛇身与双蛇头碰撞范围", function()
    local function scaled_snake(entity_id, permanent_size_levels, size_pickup_count, x_m)
      return {
        entity_id = entity_id,
        in_use = true,
        x_m = x_m,
        y_m = 0,
        permanent_size_levels = permanent_size_levels,
        size_pickup_count = size_pickup_count,
        speed_boots_ticks = 0,
        giantize_ticks = 0,
        vacuum_ticks = 0,
        golden_bell_ticks = 0,
        protection_ticks = 0,
        mud_slowed = false,
        segment_x_m = { x_m },
        segment_y_m = { 0 },
        segment_count = 1,
      }
    end

    local big = scaled_snake(1, 5, 1, 0)
    assert.are.equal(Core.Attributes.head_collision_radius_m(big), Core.Collision.effective_radius_m(big))
    assert.are.equal(0.8, Core.Collision.effective_radius_m(big))

    local in_contact = scaled_snake(2, 0, 0, 1.25)
    assert.is_true(Core.Collision.head_on_head_contact(big, in_contact))
    assert.is_true(Core.Collision.head_on_body_contact(in_contact, big))

    local out_of_contact = scaled_snake(3, 0, 0, 1.35)
    assert.is_false(Core.Collision.head_on_head_contact(big, out_of_contact))
    assert.is_false(Core.Collision.head_on_body_contact(out_of_contact, big))

    local base_only = scaled_snake(4, 0, 0, 0)
    local base_probe = scaled_snake(5, 0, 0, 1.05)
    assert.is_false(Core.Collision.head_on_head_contact(base_only, base_probe))
    assert.is_false(Core.Collision.head_on_body_contact(base_probe, base_only))
  end)
end)
