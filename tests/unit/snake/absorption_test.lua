local Core = require("tests.support.player_core")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local FakeRng = require("tests.support.fake_rng")

local Config = Kernel.Config
local Formulas = Kernel.Formulas

local UNIT_CENTER = 0.5
local SPAWN_TICK = 1
local FIRST_NATURAL_SPAWN_TICK = Config.TICK_RATE / Config.NATURAL_SPAWN_POOL.RATE_PER_S
local HALF_WIDTH_M = Config.ARENA.WIDTH_M / 2
local HALF_HEIGHT_M = Config.ARENA.HEIGHT_M / 2
local SPAWN_MARGIN_M = Config.NATURAL_SPAWN_POOL.BOUNDARY_MARGIN_M
local MIN_X_M = -HALF_WIDTH_M + SPAWN_MARGIN_M
local MAX_X_M = HALF_WIDTH_M - SPAWN_MARGIN_M
local MIN_Y_M = -HALF_HEIGHT_M + SPAWN_MARGIN_M
local MAX_Y_M = HALF_HEIGHT_M - SPAWN_MARGIN_M
local FOOD1_ROLL = 1
local COLLISION_OFFSET_M = 0.3
local CLEARANCE_OFFSET_M = 1.3

local function unit_for_x(x_m)
  return (x_m - MIN_X_M) / (MAX_X_M - MIN_X_M)
end

local function unit_for_y(y_m)
  return (y_m - MIN_Y_M) / (MAX_Y_M - MIN_Y_M)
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
    unit_values = units,
  }
end

describe("server.arena 公开门面：吸附拾取与 Food 积分成长", function()
  it("初始 10 分且 R=0 时仅在蛇头碰撞范围内拾取 Food1 并从自然池移除", function()
    local step_m = Formulas.effectiveSpeedMps(0, 0, false, false, false) / Config.TICK_RATE
    local pickup_x_m = FIRST_NATURAL_SPAWN_TICK * step_m + CLEARANCE_OFFSET_M
    local rng = FakeRng.new(natural_spawn_values(
      UNIT_CENTER,
      { unit_for_x(pickup_x_m) },
      { unit_for_y(0) },
      { FOOD1_ROLL }
    ))
    local sim = Core.Simulation.new({ rng = rng })
    local born = spawn_snake(sim)

    assert.are.equal(Config.SCORE.INITIAL, born.score)
    assert.are.equal(1, #born.segments)
    assert.are.equal(Formulas.segmentsFromScore(born.score), #born.segments)

    step_to(sim, FIRST_NATURAL_SPAWN_TICK)
    local spawned = sim:snapshot().pickups
    assert.are.equal(1, #spawned)
    assert.are.equal(Protocol.PICKUP_KINDS.FOOD1, spawned[1].pickup_kind)
    assert.is_near(pickup_x_m, spawned[1].x_m, 1e-9)

    step_to(sim, FIRST_NATURAL_SPAWN_TICK + 3)
    assert.are.equal(1, #sim:snapshot().pickups)
    assert.are.equal(Config.SCORE.INITIAL, sim:snapshot().snakes[1].score)

    step_to(sim, FIRST_NATURAL_SPAWN_TICK + 4)
    local snap = sim:snapshot()
    assert.are.same({}, snap.pickups)
    assert.are.equal(Config.SCORE.INITIAL + Config.FOOD.Food1.SCORE, snap.snakes[1].score)
    assert.are.equal(1, #snap.snakes[1].segments)
  end)

  it("拾取 Food3/Food5 按配置增分，跨 10 分进位同步新增蛇身节并与快照一致", function()
    local step_m = Formulas.effectiveSpeedMps(0, 0, false, false, false) / Config.TICK_RATE
    local spawn_ticks = { 6, 12, 18, 24 }
    local rolls = {
      351, -- Food3 权重区间起点。
      551, -- Food5 权重区间起点。
      1, -- Food1 权重区间起点。
      1, -- Food1 权重区间起点。
    }
    local x_units = {}
    local y_units = {}
    for i = 1, #spawn_ticks do
      local pickup_x_m = spawn_ticks[i] * step_m + COLLISION_OFFSET_M
      x_units[i] = unit_for_x(pickup_x_m)
      y_units[i] = unit_for_y(0)
    end
    local rng = FakeRng.new(natural_spawn_values(UNIT_CENTER, x_units, y_units, rolls))
    local sim = Core.Simulation.new({ rng = rng })
    spawn_snake(sim)

    local expected_scores = { 13, 18, 19, 20 }
    local expected_segments = { 1, 1, 1, 2 }
    for i = 1, #spawn_ticks do
      step_to(sim, spawn_ticks[i] + 1)
      local snake = sim:snapshot().snakes[1]
      assert.are.equal(expected_scores[i], snake.score)
      assert.are.equal(expected_segments[i], #snake.segments)
      assert.are.equal(Formulas.segmentsFromScore(snake.score), #snake.segments)
    end

    local final = sim:snapshot()
    local snake = final.snakes[1]
    local spacing_m = Formulas.effectiveFollowSpacingM(0, 0, false)
    for segment_index = 1, #snake.segments do
      local segment = snake.segments[segment_index]
      assert.is_number(segment.x_m)
      assert.is_number(segment.y_m)
      assert.is_near(snake.x_m - spacing_m * segment_index, segment.x_m, 1e-6)
      assert.is_near(snake.y_m, segment.y_m, 1e-6)
    end

    local encoded, encode_err = Protocol.encode(Protocol.new_message(
      Protocol.MESSAGE_TYPES.SNAPSHOT,
      1,
      final
    ))
    assert.is_string(encoded, tostring(encode_err))
  end)

  it("拾取产出协议对齐的 pickup 事件，非 Food 拾取物消耗后暂不改变积分", function()
    local step_m = Formulas.effectiveSpeedMps(0, 0, false, false, false) / Config.TICK_RATE
    local spawn_ticks = { 6, 12 }
    local rolls = {
      351, -- Food3 食物权重区间起点。
      651, -- SpeedPickup 属性道具权重区间起点。
    }
    local x_units = {}
    local y_units = {}
    for i = 1, #spawn_ticks do
      x_units[i] = unit_for_x(spawn_ticks[i] * step_m + COLLISION_OFFSET_M)
      y_units[i] = unit_for_y(0)
    end
    local sim = Core.Simulation.new({
      rng = FakeRng.new(natural_spawn_values(UNIT_CENTER, x_units, y_units, rolls)),
    })
    local born = spawn_snake(sim)

    step_to(sim, spawn_ticks[1])
    local food_pickup = sim:snapshot().pickups[1]
    assert.are.equal(Protocol.PICKUP_KINDS.FOOD3, food_pickup.pickup_kind)
    step_to(sim, spawn_ticks[1] + 1)
    local food_events = sim:drain_events()
    assert.are.equal(1, #food_events)
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.PICKUP,
      tick = spawn_ticks[1] + 1,
      entity_id = born.entity_id,
      pickup_id = food_pickup.entity_id,
      pickup_kind = Protocol.PICKUP_KINDS.FOOD3,
      x_m = food_pickup.x_m,
      y_m = food_pickup.y_m,
      score_delta = Config.FOOD.Food3.SCORE,
    }, food_events[1])

    local encoded, encode_err = Protocol.encode(Protocol.new_message(
      Protocol.MESSAGE_TYPES.EVENT,
      1,
      { events = food_events }
    ))
    assert.is_string(encoded, tostring(encode_err))

    step_to(sim, spawn_ticks[2])
    local stat_pickup = sim:snapshot().pickups[1]
    assert.are.equal(Protocol.PICKUP_KINDS.SPEED_PICKUP, stat_pickup.pickup_kind)
    step_to(sim, spawn_ticks[2] + 1)
    assert.are.same({}, sim:snapshot().pickups)
    assert.are.equal(Config.SCORE.INITIAL + Config.FOOD.Food3.SCORE, sim:snapshot().snakes[1].score)
    local stat_events = sim:drain_events()
    assert.are.equal(1, #stat_events)
    assert.are.equal(Protocol.EVENT_TYPES.PICKUP, stat_events[1].event_type)
    assert.are.equal(stat_pickup.entity_id, stat_events[1].pickup_id)
    assert.are.equal(Protocol.PICKUP_KINDS.SPEED_PICKUP, stat_events[1].pickup_kind)
    assert.are.equal(0, stat_events[1].score_delta)
  end)

  it("R>0 时有效半径按 Formulas 结算，仅覆盖前方 180° 半圆与半径边界", function()
    local forward_snake = {
      x_m = 0,
      y_m = 0,
      heading_rad = 0,
      attributes = { speed_tier = 0, size_tier = 0, magnet_tier = 2 },
      buffs = {
        speed_boots_ticks = 0,
        giantize_ticks = 0,
        vacuum_ticks = 0,
        golden_bell_ticks = 0,
        mud_slowed = false,
      },
    }

    assert.are.equal(1.0, Core.Absorption.effective_radius_m(forward_snake))
    assert.is_true(Core.Absorption.can_absorb(forward_snake, {
      pickup_kind = Protocol.PICKUP_KINDS.FOOD1,
    }))
    assert.is_false(Core.Absorption.can_absorb(forward_snake, nil))
    assert.is_true(Core.Absorption.is_in_forward_semicircle(forward_snake, 1.0, 0))
    assert.is_true(Core.Absorption.is_in_forward_semicircle(forward_snake, 0, 1.0))
    assert.is_true(Core.Absorption.is_in_forward_semicircle(forward_snake, 0, -1.0))
    assert.is_false(Core.Absorption.is_in_forward_semicircle(forward_snake, -0.001, 0))
    assert.is_false(Core.Absorption.is_in_forward_semicircle(forward_snake, 1.001, 0))

    local vacuum_snake = {
      x_m = 0,
      y_m = 0,
      heading_rad = 0,
      attributes = { magnet_tier = 2 },
      buffs = { vacuum_ticks = 1 },
    }
    assert.are.equal(
      Config.ATTRIBUTES.MAGNET.RADIUS_PER_TIER_M * 2 + Config.SKILLS.Vacuum.MAGNET_RADIUS_BONUS_M,
      Core.Absorption.effective_radius_m(vacuum_snake)
    )
    assert.is_true(Core.Absorption.is_in_forward_semicircle(vacuum_snake, 10.5, 0))
    assert.is_false(Core.Absorption.is_in_forward_semicircle(vacuum_snake, -0.1, 0))

    local zero_radius_snake = {
      x_m = 1,
      y_m = 2,
      heading_rad = math.pi / 2,
      attributes = { magnet_tier = 0 },
      buffs = { vacuum_ticks = 0 },
    }
    assert.are.equal(0, Core.Absorption.effective_radius_m(zero_radius_snake))
    assert.is_false(Core.Absorption.is_in_forward_semicircle(zero_radius_snake, 1, 2.1))

    local internal_snake = {
      x_m = 1,
      y_m = 2,
      heading_rad = math.pi / 2,
      magnet_tier = 1,
      vacuum_ticks = 0,
    }
    assert.are.equal(0.5, Core.Absorption.effective_radius_m(internal_snake))
    assert.is_true(Core.Absorption.is_in_forward_semicircle(internal_snake, 1, 2.5))
    assert.is_false(Core.Absorption.is_in_forward_semicircle(internal_snake, 1, 1.5))
  end)

  it("吸附速度取 max(30, 当前有效蛇速+20)，并随速度档位、Buff 与泥坑状态变化", function()
    local function snapshot_snake(speed_tier, speed_boots_ticks, mud_slowed, golden_bell_ticks)
      return {
        x_m = 0,
        y_m = 0,
        heading_rad = 0,
        attributes = { speed_tier = speed_tier, size_tier = 0, magnet_tier = 0 },
        buffs = {
          speed_boots_ticks = speed_boots_ticks,
          giantize_ticks = 0,
          vacuum_ticks = 0,
          golden_bell_ticks = golden_bell_ticks,
          mud_slowed = mud_slowed,
        },
      }
    end

    assert.are.equal(30, Core.Absorption.attraction_speed_mps(snapshot_snake(0, 0, false, 0)))
    assert.are.equal(50, Core.Absorption.attraction_speed_mps(snapshot_snake(20, 0, false, 0)))
    assert.are.equal(60, Core.Absorption.attraction_speed_mps(snapshot_snake(30, 0, false, 0)))
    assert.are.equal(70, Core.Absorption.attraction_speed_mps(snapshot_snake(30, 1, false, 0)))
    assert.are.equal(30, Core.Absorption.attraction_speed_mps(snapshot_snake(30, 1, true, 0)))
    assert.are.equal(70, Core.Absorption.attraction_speed_mps(snapshot_snake(30, 1, true, 1)))

    local internal_snake = {
      speed_tier = 30,
      speed_boots_ticks = 1,
      mud_slowed = false,
      golden_bell_ticks = 0,
    }
    assert.are.equal(70, Core.Absorption.attraction_speed_mps(internal_snake))
  end)

  it("指定受害者处于拾取冷却时不可吸附或拾取，其他蛇与冷却归零后不受限制", function()
    local victim = {
      entity_id = 10,
      held_skill = nil,
      x_m = 0,
      y_m = 0,
      heading_rad = 0,
      attributes = { magnet_tier = 1 },
      buffs = { vacuum_ticks = 0 },
    }
    local bystander = {
      entity_id = 11,
      held_skill = nil,
      x_m = 0,
      y_m = 0,
      heading_rad = 0,
      attributes = { magnet_tier = 1 },
      buffs = { vacuum_ticks = 0 },
    }
    local pickup = {
      pickup_kind = Protocol.PICKUP_KINDS.FOOD10,
      cooldown_entity_id = 10,
      cooldown_ticks = 30,
    }
    assert.is_false(Core.Absorption.can_absorb(victim, pickup))
    assert.is_true(Core.Absorption.can_absorb(bystander, pickup))

    pickup.cooldown_ticks = 0
    assert.is_true(Core.Absorption.can_absorb(victim, pickup))
    pickup.cooldown_ticks = 30
    pickup.cooldown_entity_id = 11
    assert.is_true(Core.Absorption.can_absorb(victim, pickup))
    assert.is_false(Core.Absorption.can_absorb(bystander, pickup))
  end)

  it("吸附目标按当前速度逐 tick 飞向蛇头，进入蛇头碰撞半径即触达拾取", function()
    local function snapshot_snake(speed_tier, speed_boots_ticks, giantize_ticks)
      return {
        x_m = 0,
        y_m = 0,
        heading_rad = 0,
        attributes = { speed_tier = speed_tier, size_tier = 0, magnet_tier = 30 },
        buffs = {
          speed_boots_ticks = speed_boots_ticks,
          giantize_ticks = giantize_ticks,
          vacuum_ticks = 0,
          golden_bell_ticks = 0,
          mud_slowed = false,
        },
      }
    end

    local base_step_m = Formulas.absorptionSpeedMps(10) / Config.TICK_RATE
    local x_m, y_m, picked = Core.Absorption.advance_absorbed_pickup(
      snapshot_snake(0, 0, 0),
      10,
      0
    )
    assert.is_false(picked)
    assert.is_near(10 - base_step_m, x_m, 1e-9)
    assert.is_near(0, y_m, 1e-9)

    local high_speed_step_m = Formulas.absorptionSpeedMps(50) / Config.TICK_RATE
    x_m, y_m, picked = Core.Absorption.advance_absorbed_pickup(snapshot_snake(30, 1, 0), 10, 0)
    assert.is_false(picked)
    assert.is_near(10 - high_speed_step_m, x_m, 1e-9)
    assert.is_near(0, y_m, 1e-9)

    local contact_x_m = base_step_m + Config.SNAKE.BASE_COLLISION_RADIUS_M - 0.01
    x_m, y_m, picked = Core.Absorption.advance_absorbed_pickup(
      snapshot_snake(0, 0, 0),
      contact_x_m,
      0
    )
    assert.is_true(picked)
    assert.is_near(0, x_m, 1e-9)
    assert.is_near(0, y_m, 1e-9)

    local giantize_contact_x_m = base_step_m + Config.SNAKE.BASE_COLLISION_RADIUS_M * 2 - 0.01
    x_m, y_m, picked = Core.Absorption.advance_absorbed_pickup(
      snapshot_snake(0, 0, 1),
      giantize_contact_x_m,
      0
    )
    assert.is_true(picked)
    assert.is_near(0, x_m, 1e-9)
    assert.is_near(0, y_m, 1e-9)
  end)

  it("固定 tick 下拾取序列、快照与事件完全可复现，拾取后自然刷新继续补充", function()
    local step_m = Formulas.effectiveSpeedMps(0, 0, false, false, false) / Config.TICK_RATE
    local spawn_ticks = { 6, 12, 18 }
    local rolls = { 351, 551, 651 }
    local pickup_x_m = {
      spawn_ticks[1] * step_m + COLLISION_OFFSET_M,
      spawn_ticks[2] * step_m + COLLISION_OFFSET_M,
      50,
    }
    local pickup_y_m = { 0, 0, 50 }

    local function run()
      local x_units = {}
      local y_units = {}
      for i = 1, #spawn_ticks do
        x_units[i] = unit_for_x(pickup_x_m[i])
        y_units[i] = unit_for_y(pickup_y_m[i])
      end
      local sim = Core.Simulation.new({
        rng = FakeRng.new(natural_spawn_values(UNIT_CENTER, x_units, y_units, rolls)),
      })
      spawn_snake(sim)
      step_to(sim, spawn_ticks[1] + 1)
      assert.are.equal(Config.SCORE.INITIAL + Config.FOOD.Food3.SCORE, sim:snapshot().snakes[1].score)
      step_to(sim, spawn_ticks[2] + 1)
      assert.are.same({}, sim:snapshot().pickups)
      assert.are.equal(
        Config.SCORE.INITIAL + Config.FOOD.Food3.SCORE + Config.FOOD.Food5.SCORE,
        sim:snapshot().snakes[1].score
      )
      step_to(sim, spawn_ticks[3])
      local snapshot = sim:snapshot()
      assert.are.equal(1, #snapshot.pickups)
      assert.are.equal(Protocol.PICKUP_KINDS.SPEED_PICKUP, snapshot.pickups[1].pickup_kind)
      assert.are.equal(Protocol.PICKUP_POOLS.NATURAL, snapshot.pickups[1].pool)
      assert.is_near(50, snapshot.pickups[1].x_m, 1e-9)
      assert.is_near(50, snapshot.pickups[1].y_m, 1e-9)
      assert.are.equal(Formulas.segmentsFromScore(snapshot.snakes[1].score), #snapshot.snakes[1].segments)
      return snapshot, sim:drain_events()
    end

    local snapshot_a, events_a = run()
    local snapshot_b, events_b = run()
    assert.are.same(snapshot_a, snapshot_b)
    assert.are.same(events_a, events_b)
    assert.are.equal(2, #events_a)

    local encoded_snapshot, snapshot_err = Protocol.encode(Protocol.new_message(
      Protocol.MESSAGE_TYPES.SNAPSHOT,
      1,
      snapshot_a
    ))
    assert.is_string(encoded_snapshot, tostring(snapshot_err))
    local encoded_events, events_err = Protocol.encode(Protocol.new_message(
      Protocol.MESSAGE_TYPES.EVENT,
      1,
      { events = events_a }
    ))
    assert.is_string(encoded_events, tostring(events_err))
  end)
end)
