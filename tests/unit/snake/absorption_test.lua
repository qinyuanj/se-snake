local Core = require("tests.support.player_core")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local FakeRng = require("tests.support.fake_rng")
local Helpers = require("tests.support.arena_test_helpers")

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
local MAGNET_PICKUP_ROLL = 751
local MUD_SWAMP_ROLL = 841
local GOLDEN_BELL_ROLL = 901
local VACUUM_ROLL = 921
local SPEED_BOOTS_ROLL = 941
local GIANTIZE_ROLL = 961
local COLLISION_OFFSET_M = 0.3
local CLEARANCE_OFFSET_M = 1.3
local EPSILON = 1e-9

local build_exact_rng = FakeRng.exact

local function project_straight(start_x_m, start_y_m, heading_rad, step_m, moves)
  local current_x_m = start_x_m
  local current_y_m = start_y_m
  for _ = 1, moves do
    current_x_m = current_x_m + math.cos(heading_rad) * step_m
    current_y_m = current_y_m + math.sin(heading_rad) * step_m
  end
  return current_x_m, current_y_m
end

local function project_by_speed(start_x_m, start_y_m, heading_rad, speed_fn, target_tick)
  local current_x_m = start_x_m
  local current_y_m = start_y_m
  for tick = SPAWN_TICK + 1, target_tick do
    local step_m = speed_fn(tick) / Config.TICK_RATE
    current_x_m = current_x_m + math.cos(heading_rad) * step_m
    current_y_m = current_y_m + math.sin(heading_rad) * step_m
  end
  return current_x_m, current_y_m
end

local function find_pickup_by_id(pickups, entity_id)
  for i = 1, #pickups do
    if pickups[i].entity_id == entity_id then
      return pickups[i]
    end
  end
  return nil
end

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
    -- 通过公开 Simulation 验证 MAGNET=4（有效吸附半径 2.0 m）：仅牵引前方 180° 半圆内目标且按 30 m/s 飞向蛇头；
    -- 后方（dx < 0）与半径外（> 2.0 m）物品保持静止。
    local step_m = Formulas.effectiveSpeedMps(0, 0, false, false, false) / Config.TICK_RATE
    local absorb_step_m = Formulas.absorptionSpeedMps(10) / Config.TICK_RATE
    -- 蛇在 tick=1 出生于 x=0，tick S 末蛇头位于 (S-1)*step_m。
    local behind_x_m = 5 * step_m - 1.2
    local outside_x_m = 11 * step_m + 0.5
    local outside_y_m = 3.5
    local front_x_m = 18 * step_m + 1.99
    local side_x_m = 23 * step_m + 1.0
    local rng = FakeRng.new({
      int_values = { 1, 1, 1, 1 },
      int_default = 1,
      unit_values = {
        UNIT_CENTER,
        UNIT_CENTER,
        UNIT_CENTER,
        unit_for_x(behind_x_m),
        unit_for_y(0),
        unit_for_x(outside_x_m),
        unit_for_y(outside_y_m),
        unit_for_x(front_x_m),
        unit_for_y(0),
        unit_for_x(side_x_m),
        unit_for_y(1.8),
      },
      unit_default = 0.99,
    })
    local sim = Core.Simulation.new({ rng = rng })
    assert.is_true(sim:set_account_context("acc-1", { permanent_levels = { MAGNET = 4 } }))
    spawn_snake(sim)

    -- 第 6 拍刷新在蛇头后方 1.2 m（虽在 2 m 半径内但位于后半球），第 7 拍不发生牵引。
    for _ = 2, 7 do
      sim:step()
    end
    local after_behind = sim:snapshot()
    assert.are.equal(1, #after_behind.pickups)
    assert.is_near(behind_x_m, after_behind.pickups[1].x_m, 1e-9)

    -- 第 12 拍刷新在前方 2.5 m（超出 2 m 半径），第 13 拍不发生牵引。
    for _ = 8, 13 do
      sim:step()
    end
    local after_outside = sim:snapshot()
    assert.are.equal(2, #after_outside.pickups)
    local outside_id = after_outside.pickups[2].entity_id
    assert.is_near(outside_x_m, after_outside.pickups[2].x_m, 1e-9)
    assert.is_near(outside_y_m, after_outside.pickups[2].y_m, 1e-9)
    local behind_id = after_behind.pickups[1].entity_id

    -- 第 18 拍刷新在前方 1.9 m（半圆与半径内），第 19 拍按 30 m/s 向蛇头移动 1.0 m，第 20 拍触达拾取。
    for _ = 14, 18 do
      sim:step()
    end
    local at_18 = sim:snapshot()
    assert.are.equal(3, #at_18.pickups)
    local front_id = at_18.pickups[3].entity_id
    sim:step()
    local after_front_pull = sim:snapshot()
    local snake_at_19 = after_front_pull.snakes[1]
    local tracked_front = nil
    local tracked_behind = nil
    local tracked_outside = nil
    for i = 1, #after_front_pull.pickups do
      local item = after_front_pull.pickups[i]
      if item.entity_id == front_id then
        tracked_front = item
      elseif item.entity_id == behind_id then
        tracked_behind = item
      elseif item.entity_id == outside_id then
        tracked_outside = item
      end
    end
    assert.is_not_nil(tracked_behind)
    assert.is_near(behind_x_m, tracked_behind.x_m, 1e-9)
    assert.is_not_nil(tracked_outside)
    assert.is_near(outside_x_m, tracked_outside.x_m, 1e-9)
    assert.is_near(outside_y_m, tracked_outside.y_m, 1e-9)
    assert.is_not_nil(tracked_front)
    assert.is_near(front_x_m - absorb_step_m, tracked_front.x_m, 1e-9)
    assert.is_true(math.abs(tracked_front.x_m - snake_at_19.x_m) < 1.99)

    -- 第 24 拍刷新在前方侧边（dx=+1.0, dy=+1.6，距蛇头 ~1.89 m <= 2.0 m），第 25 拍被牵引靠近蛇头。
    for _ = 20, 24 do
      sim:step()
    end
    local at_24 = sim:snapshot()
    local side_id = at_24.pickups[#at_24.pickups].entity_id
    sim:step()
    local after_side = sim:snapshot()
    local side_pulled = false
    for i = 1, #after_side.pickups do
      if after_side.pickups[i].entity_id == side_id and after_side.pickups[i].y_m < 1.6 then
        side_pulled = true
      end
    end
    assert.is_true(side_pulled, "前方侧边半径内的物品应被向蛇头牵引")
  end)

  it("常规磁吸遵循等半径与正负侧轴闭边界，旋转朝向后前半圆随朝向同步切换", function()
    local magnet_radius_m = Formulas.effectiveMagnetRadiusM(2, 0, false)
    assert.is_near(1.0, magnet_radius_m, EPSILON)
    local direct_radius_m = Config.SNAKE.BASE_COLLISION_RADIUS_M
    local step_m = Formulas.effectiveSpeedMps(0, 0, false, false, false) / Config.TICK_RATE
    local start_x_m = -10.0
    local start_y_m = -10.0
    local cases = {
      { heading_rad = 0.0, forward_m = 1.0, side_m = 0.0, expect_absorb = true, label = "+X 正前等半径" },
      { heading_rad = 0.0, forward_m = 0.0, side_m = 1.0, expect_absorb = true, label = "+X +90度侧轴" },
      { heading_rad = 0.0, forward_m = 0.0, side_m = -1.0, expect_absorb = true, label = "+X -90度侧轴" },
      { heading_rad = 0.0, forward_m = 1.001, side_m = 0.0, expect_absorb = false, label = "+X 超出半径外侧" },
      { heading_rad = 0.0, forward_m = -0.75, side_m = 0.0, expect_absorb = false, label = "+X 后半球排除" },
      { heading_rad = math.pi / 2, forward_m = 1.0, side_m = 0.0, expect_absorb = true, label = "+Y 正前等半径" },
      { heading_rad = math.pi / 2, forward_m = 0.0, side_m = 1.0, expect_absorb = true, label = "+Y 侧轴闭边界" },
      { heading_rad = math.pi / 2, forward_m = -0.75, side_m = 0.0, expect_absorb = false, label = "+Y 后半球 -Y 排除" },
    }

    for _, case in ipairs(cases) do
      local head_x_m, head_y_m = project_straight(
        start_x_m,
        start_y_m,
        case.heading_rad,
        step_m,
        FIRST_NATURAL_SPAWN_TICK
      )
      local unit_x = math.cos(case.heading_rad)
      local unit_y = math.sin(case.heading_rad)
      local pickup_x_m = head_x_m + case.forward_m * unit_x - case.side_m * unit_y
      local pickup_y_m = head_y_m + case.forward_m * unit_y + case.side_m * unit_x
      local sim = Core.Simulation.new({
        rng = build_exact_rng(
          { case.heading_rad, start_x_m, start_y_m, pickup_x_m, pickup_y_m },
          { FOOD1_ROLL }
        ),
      })
      assert.is_true(sim:set_account_context("acc-1", { permanent_levels = { MAGNET = 2 } }))
      spawn_snake(sim)
      step_to(sim, FIRST_NATURAL_SPAWN_TICK)
      local at_spawn = sim:snapshot()
      assert.are.equal(1, #at_spawn.pickups, case.label)
      local item_id = at_spawn.pickups[1].entity_id
      sim:drain_events()

      assert.are.equal(FIRST_NATURAL_SPAWN_TICK + 1, sim:step())
      local after = sim:snapshot()
      local snake = after.snakes[1]
      local initial_dist_m = math.sqrt((pickup_x_m - snake.x_m) ^ 2 + (pickup_y_m - snake.y_m) ^ 2)
      assert.is_true(initial_dist_m > direct_radius_m, case.label .. " 样本须在直接碰撞半径外")
      local tracked = find_pickup_by_id(after.pickups, item_id)
      local pickup_events = Helpers.events_of_type(sim:drain_events(), Protocol.EVENT_TYPES.PICKUP)
      if case.expect_absorb then
        assert.is_nil(tracked, case.label .. " 命中磁吸闭边界后应于当拍吸附拾取")
        assert.are.equal(1, #pickup_events, case.label)
        assert.are.equal(item_id, pickup_events[1].pickup_id, case.label)
      else
        assert.is_not_nil(tracked, case.label .. " 边界外或后半球不应被吸附")
        assert.is_near(pickup_x_m, tracked.x_m, EPSILON, case.label)
        assert.is_near(pickup_y_m, tracked.y_m, EPSILON, case.label)
        assert.are.equal(0, #pickup_events, case.label)
      end
    end
  end)

  it("磁吸牵引速度随当前有效蛇速实时变化，覆盖速度档位、飞毛腿、敌泥坑与金钟罩免慢", function()
    local observe_tick = 97
    local target_spawn_tick = observe_tick - 1
    local target_spawn_index = assert(math.tointeger(target_spawn_tick / FIRST_NATURAL_SPAWN_TICK))
    local mud_cast_tick = observe_tick - 12
    local mud_override_mps = Config.SPECIAL_OVERRIDES.ENEMY_MUD_SWAMP.SPEED_MPS
    local start_x_m = -80.0
    local start_y_m = -20.0
    local pull_distance_m = 4.0
    local cases = {
      { label = "基础蛇速 30 m/s", speed_level = 0, expected_step_m = 30 / Config.TICK_RATE },
      { label = "SPEED=20 对应 50 m/s", speed_level = 20, expected_step_m = 50 / Config.TICK_RATE },
      { label = "SPEED=30 对应 60 m/s", speed_level = 30, expected_step_m = 60 / Config.TICK_RATE },
      { label = "满速+飞毛腿 70 m/s", speed_level = 30, boots = true, expected_step_m = 70 / Config.TICK_RATE },
      { label = "敌泥坑锁速回落 30 m/s", speed_level = 30, boots = true, mud = true, expected_step_m = 30 / Config.TICK_RATE },
      {
        label = "敌泥坑+金钟罩免慢保持 70 m/s",
        speed_level = 30,
        boots = true,
        mud = true,
        bell = true,
        expected_step_m = 70 / Config.TICK_RATE,
      },
    }

    for _, case in ipairs(cases) do
      local base_mps = Formulas.effectiveSpeedMps(case.speed_level, 0, false, false, false)
      local boots_mps = Formulas.effectiveSpeedMps(case.speed_level, 0, true, false, false)
      local function speed_before_mud(tick)
        if case.boots and tick >= 8 then
          return boots_mps
        end
        return base_mps
      end
      local boots_x_m, boots_y_m = project_by_speed(start_x_m, start_y_m, 0.0, speed_before_mud, 7)
      local bell_x_m, bell_y_m = project_by_speed(start_x_m, start_y_m, 0.0, speed_before_mud, 13)
      local prev_x_m = project_by_speed(start_x_m, start_y_m, 0.0, speed_before_mud, observe_tick - 1)
      local observe_mps = (case.mud and not case.bell) and mud_override_mps or speed_before_mud(observe_tick)
      local head_x_m = prev_x_m + observe_mps / Config.TICK_RATE
      local pickup_x_m = head_x_m + pull_distance_m
      local pickup_y_m = start_y_m

      local caster_heading_rad = math.pi / 2
      local caster_cast_x_m = prev_x_m
      local caster_cast_y_m = start_y_m - Config.SKILLS.MudSwamp.CAST_DISTANCE_M
      local caster_step_m = Formulas.effectiveSpeedMps(0, 0, false, false, false) / Config.TICK_RATE
      local caster_spawn_x_m = caster_cast_x_m
      local caster_spawn_y_m = caster_cast_y_m - (mud_cast_tick - 2) * caster_step_m
      local mud_item_x_m, mud_item_y_m = project_straight(
        caster_spawn_x_m,
        caster_spawn_y_m,
        caster_heading_rad,
        caster_step_m,
        18
      )

      local float_values = { 0.0, start_x_m, start_y_m }
      if case.mud then
        float_values[#float_values + 1] = caster_heading_rad
        float_values[#float_values + 1] = caster_spawn_x_m
        float_values[#float_values + 1] = caster_spawn_y_m
      end
      local scheduled = {
        [1] = case.boots and { roll = SPEED_BOOTS_ROLL, x_m = boots_x_m, y_m = boots_y_m } or nil,
        [2] = case.bell and { roll = GOLDEN_BELL_ROLL, x_m = bell_x_m, y_m = bell_y_m } or nil,
        [3] = case.mud and { roll = MUD_SWAMP_ROLL, x_m = mud_item_x_m, y_m = mud_item_y_m } or nil,
        [target_spawn_index] = { roll = FOOD1_ROLL, x_m = pickup_x_m, y_m = pickup_y_m },
      }
      local int_values = {}
      for index = 1, target_spawn_index do
        local entry = scheduled[index]
        int_values[index] = entry and entry.roll or FOOD1_ROLL
        float_values[#float_values + 1] = entry and entry.x_m or 70.0
        float_values[#float_values + 1] = entry and entry.y_m or -80.0
      end

      local sim = Core.Simulation.new({ rng = build_exact_rng(float_values, int_values) })
      local spawns = { { account_id = "acc-target", color_index = 1 } }
      if case.mud then
        spawns[#spawns + 1] = { account_id = "acc-caster", color_index = 2 }
      end
      Helpers.submit_spawns(sim, spawns, {
        ["acc-target"] = { SPEED = case.speed_level, MAGNET = 20 },
      })
      assert.are.equal(SPAWN_TICK, sim:step())
      sim:drain_events()

      local target_id = nil
      for tick = SPAWN_TICK + 1, observe_tick do
        if case.boots and tick == 8 then
          assert.are.equal(Protocol.SKILLS.SPEED_BOOTS, Helpers.find_snake(sim:snapshot(), "acc-target").held_skill)
          assert.is_true(Helpers.submit_cast(sim, "acc-target", 10, Protocol.SKILLS.SPEED_BOOTS, tick))
        end
        if case.bell and tick == 14 then
          assert.are.equal(Protocol.SKILLS.GOLDEN_BELL, Helpers.find_snake(sim:snapshot(), "acc-target").held_skill)
          assert.is_true(Helpers.submit_cast(sim, "acc-target", 11, Protocol.SKILLS.GOLDEN_BELL, tick))
        end
        if case.mud and tick == mud_cast_tick then
          assert.are.equal(Protocol.SKILLS.MUD_SWAMP, Helpers.find_snake(sim:snapshot(), "acc-caster").held_skill)
          assert.is_true(Helpers.submit_cast(sim, "acc-caster", 12, Protocol.SKILLS.MUD_SWAMP, tick))
        end
        assert.are.equal(tick, sim:step())
        if tick == target_spawn_tick then
          for _, pickup in ipairs(sim:snapshot().pickups) do
            if math.abs(pickup.x_m - pickup_x_m) < EPSILON and math.abs(pickup.y_m - pickup_y_m) < EPSILON then
              target_id = pickup.entity_id
            end
          end
          assert.is_not_nil(target_id, case.label .. " 应在第 96 拍生成目标 Food1")
        end
        if tick < observe_tick then
          sim:drain_events()
        end
      end

      local snap = sim:snapshot()
      local target_snake = Helpers.find_snake(snap, "acc-target")
      local tracked = find_pickup_by_id(snap.pickups, target_id)
      local pickup_events = Helpers.events_of_type(sim:drain_events(), Protocol.EVENT_TYPES.PICKUP)
      assert.is_not_nil(tracked, case.label .. " 单拍牵引后不应提前拾取")
      assert.are.equal(0, #pickup_events, case.label)
      local moved_m = math.sqrt((tracked.x_m - pickup_x_m) ^ 2 + (tracked.y_m - pickup_y_m) ^ 2)
      assert.is_near(case.expected_step_m, moved_m, EPSILON, case.label)
      assert.is_near(pull_distance_m - case.expected_step_m, Helpers.distance_between(target_snake, tracked), EPSILON)
      if case.mud then
        assert.are.equal(not case.bell, target_snake.buffs.mud_slowed, case.label)
      end
    end
  end)

  it("磁吸牵引完成拾取阈值使用巨大化放大后的头半径，并对比未施放与外侧样本", function()
    local start_x_m = -30.0
    local start_y_m = -20.0
    local step_m = Formulas.effectiveSpeedMps(0, 0, false, false, false) / Config.TICK_RATE
    local giant_pickup_x_m, giant_pickup_y_m = project_straight(start_x_m, start_y_m, 0.0, step_m, 6)
    local target_spawn_tick = 120
    local target_spawn_index = assert(math.tointeger(target_spawn_tick / FIRST_NATURAL_SPAWN_TICK))
    local observe_tick = target_spawn_tick + 1
    local base_radius_m = Config.SNAKE.BASE_COLLISION_RADIUS_M
    local giant_radius_m = Formulas.effectiveDiameterM(0, 0, true) / 2
    assert.is_near(1.0, giant_radius_m, EPSILON)

    local cases = {
      { label = "巨大化 1.99 m 当拍吸到", cast_giant = true, dist_m = 1.99, expect_picked = true },
      { label = "未施放对照 1.99 m 当拍不拾", cast_giant = false, dist_m = 1.99, expect_picked = false },
      { label = "巨大化 2.01 m 外侧当拍不拾", cast_giant = true, dist_m = 2.01, expect_picked = false },
    }

    for _, case in ipairs(cases) do
      local direct_radius_m = case.cast_giant and giant_radius_m or base_radius_m
      assert.is_true(case.dist_m > direct_radius_m, case.label .. " 起始距离须大于直接拾取半径")
      local head_x_m, head_y_m = project_straight(start_x_m, start_y_m, 0.0, step_m, observe_tick - 1)
      local target_x_m = head_x_m + case.dist_m
      local target_y_m = head_y_m
      local float_values = { 0.0, start_x_m, start_y_m, giant_pickup_x_m, giant_pickup_y_m }
      local int_values = { GIANTIZE_ROLL }
      for index = 2, target_spawn_index do
        int_values[index] = FOOD1_ROLL
        if index == target_spawn_index then
          float_values[#float_values + 1] = target_x_m
          float_values[#float_values + 1] = target_y_m
        else
          float_values[#float_values + 1] = -50.0
          float_values[#float_values + 1] = 60.0
        end
      end

      local sim = Core.Simulation.new({ rng = build_exact_rng(float_values, int_values) })
      assert.is_true(sim:set_account_context("acc-1", { permanent_levels = { MAGNET = 10 } }))
      spawn_snake(sim)
      step_to(sim, 7)
      assert.are.equal(Protocol.SKILLS.GIANTIZE, sim:snapshot().snakes[1].held_skill)
      if case.cast_giant then
        assert.is_true(Helpers.submit_cast(sim, "acc-1", 3, Protocol.SKILLS.GIANTIZE, 8))
      end
      step_to(sim, target_spawn_tick)
      sim:drain_events()

      local target_id = nil
      for _, pickup in ipairs(sim:snapshot().pickups) do
        if math.abs(pickup.x_m - target_x_m) < EPSILON and math.abs(pickup.y_m - target_y_m) < EPSILON then
          target_id = pickup.entity_id
        end
      end
      assert.is_not_nil(target_id, case.label .. " 应刷新目标 Food1")

      assert.are.equal(observe_tick, sim:step())
      local snap = sim:snapshot()
      local snake = snap.snakes[1]
      if case.cast_giant then
        assert.is_true(snake.buffs.giantize_ticks > 0, case.label)
      else
        assert.are.equal(0, snake.buffs.giantize_ticks, case.label)
      end
      local tracked = find_pickup_by_id(snap.pickups, target_id)
      local matched_events = {}
      for _, event in ipairs(Helpers.events_of_type(sim:drain_events(), Protocol.EVENT_TYPES.PICKUP)) do
        if event.pickup_id == target_id then
          matched_events[#matched_events + 1] = event
        end
      end
      if case.expect_picked then
        assert.is_nil(tracked, case.label)
        assert.are.equal(1, #matched_events, case.label)
        assert.are.equal(Protocol.PICKUP_KINDS.FOOD1, matched_events[1].pickup_kind)
      else
        assert.is_not_nil(tracked, case.label)
        assert.are.equal(0, #matched_events, case.label)
        assert.is_near(case.dist_m - 1.0, Helpers.distance_between(snake, tracked), EPSILON, case.label)
      end
    end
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

  it("直接接触同拍拾取两件 MagnetPickup 后，紧随的吸附阶段立即感知新磁场并拾取接触外 Food1", function()
    -- 全场初始无磁场（MAGNET=0，基础接触半径 0.5 m）。
    -- 第 6/12/18 拍依次刷新 2 件 MagnetPickup 与 1 件 Food1：
    -- 到第 19 拍，2 件 MagnetPickup 位于蛇头正前方 0.2 m（直接接触拾取，半径 0 -> 1.0 m），
    -- Food1 位于蛇头正前方 0.85 m（在基础接触半径 0.5 m 外、在新磁吸半径 1.0 m 内）。
    local start_x_m = -20.0
    local start_y_m = 0.0
    local step_m = Formulas.effectiveSpeedMps(0, 0, false, false, false) / Config.TICK_RATE
    local target_tick = 19
    local head_x_m, head_y_m = project_straight(start_x_m, start_y_m, 0.0, step_m, target_tick - 1)
    local direct_magnet_x_m = head_x_m + 0.2
    local food_x_m = head_x_m + 0.85
    local sim = Core.Simulation.new({
      rng = build_exact_rng(
        {
          0.0, start_x_m, start_y_m,
          direct_magnet_x_m, head_y_m,
          direct_magnet_x_m, head_y_m,
          food_x_m, head_y_m,
        },
        { MAGNET_PICKUP_ROLL, MAGNET_PICKUP_ROLL, FOOD1_ROLL }
      ),
      npc_enabled = false,
    })
    spawn_snake(sim)

    step_to(sim, target_tick - 1)
    local before = sim:snapshot()
    assert.are.equal(3, #before.pickups, "第 18 拍末应有 2 件 MagnetPickup 与 1 件 Food1 留场")
    assert.are.equal(Config.SCORE.INITIAL, before.snakes[1].score)
    assert.are.equal(0, before.snakes[1].stat_pickup_counts.magnet)
    sim:drain_events()

    assert.are.equal(target_tick, sim:step())
    local after = sim:snapshot()
    local snake = after.snakes[1]
    assert.are.equal(2, snake.stat_pickup_counts.magnet)
    assert.is_near(1.0, Formulas.effectiveMagnetRadiusM(0, snake.stat_pickup_counts.magnet, false), EPSILON)
    assert.are.equal(Config.SCORE.INITIAL + Config.FOOD.Food1.SCORE, snake.score)
    assert.are.same({}, after.pickups, "同拍直接接触产生 1.0 m 磁场后，0.85 m 处 Food1 应于当拍被吸附拾取")
    local pickup_events = Helpers.events_of_type(sim:drain_events(), Protocol.EVENT_TYPES.PICKUP)
    assert.are.equal(3, #pickup_events)
  end)

  it("Vacuum 到期后两件在途 MagnetPickup 同拍到达使半径从 0 升至 1.0 m，后续槽位 Food1 同拍被吸附得分 11", function()
    -- 构造 Vacuum 到期后的零磁场同拍刷新反例（全程通过公开 Simulation 驱动）：
    -- 1) tick 6 刷新 Vacuum，tick 7 贴脸拾取，tick 8 施放（expires_tick = 908）；
    -- 2) tick 12/18 刷新 2 件 MagnetPickup 到槽位 1/2，落点位于 tick 907 蛇头前方 9.9 m；
    -- 3) tick 24 刷新 GoldenBell 供蛇 tick 25 贴脸持有（不施放），阻止 Vacuum 远程吸附槽位 3 的 SpeedBoots；
    -- 4) tick 30 刷新 SpeedBoots 到槽位 3，落点位于 tick 909 蛇头位置；槽位 4..100 填满远离区 Food1（tick 612 满池）；
    -- 5) tick 26..865 走 7 圈 120 拍对称正方形闭环回到 (-32, -40)，tick 866..914 沿 +X 直线前进；
    -- 6) tick 907（Vacuum 最后有效拍）2 件 MagnetPickup 进入在途归属；tick 908 Vacuum 到期；
    -- 7) tick 909 贴脸拾取槽位 3 的 SpeedBoots 释放槽位 3，tick 912 刷新 Food1 入槽位 3，位于 tick 914 蛇头前方 0.85 m；
    -- 8) tick 914 进入吸附阶段时全场无磁场（has_magnet=false），2 件在途 MagnetPickup 距蛇头 ~0.567 m（> 0.5 m 直接接触外），
    --    在槽位 1/2 依次拾取后将磁吸半径由 0 升至 1.0 m，单调刷新后槽位 3 的 Food1 当拍被吸附拾取，积分由 10 升至 11。
    local start_x_m = -40.0
    local start_y_m = -40.0
    local step_m = Formulas.effectiveSpeedMps(0, 0, false, false, false) / Config.TICK_RATE
    local vacuum_cast_tick = 8
    local vacuum_duration_ticks = assert(math.tointeger(Config.SKILLS.Vacuum.DURATION_S * Config.TICK_RATE))
    local vacuum_expire_tick = vacuum_cast_tick + vacuum_duration_ticks
    assert.are.equal(908, vacuum_expire_tick)

    -- 25 拍直线（24 步 = 8 m）到 (-32, -40)；7 圈 120 拍对称闭环（tick 26..865）精确回到 (-32, -40)；
    -- tick 866..907（42 步 = 14 m）到达 (-18, -40)。
    local loop_start_tick = 26
    local loop_end_tick = loop_start_tick + 7 * 120 - 1
    assert.are.equal(865, loop_end_tick)
    local h907_x_m = -32.0 + (907 - loop_end_tick) * step_m
    local h909_x_m = -32.0 + (909 - loop_end_tick) * step_m
    local h914_x_m = -32.0 + (914 - loop_end_tick) * step_m
    local vacuum_x_m = start_x_m + 6 * step_m + 0.1
    local bell_x_m = start_x_m + 24 * step_m + 0.1
    local magnet_x_m = h907_x_m + 9.9
    local food_x_m = h914_x_m + 0.85

    local float_values = {
      0.0, start_x_m, start_y_m,
      vacuum_x_m, start_y_m, -- 第 1 次刷新（第 6 拍，槽位 1）：Vacuum
      magnet_x_m, start_y_m, -- 第 2 次刷新（第 12 拍，槽位 1）：MagnetPickup #1
      magnet_x_m, start_y_m, -- 第 3 次刷新（第 18 拍，槽位 2）：MagnetPickup #2
      bell_x_m, start_y_m, -- 第 4 次刷新（第 24 拍，槽位 3）：GoldenBell
      h909_x_m, start_y_m, -- 第 5 次刷新（第 30 拍，槽位 3）：SpeedBoots
    }
    local int_values = {
      VACUUM_ROLL,
      MAGNET_PICKUP_ROLL,
      MAGNET_PICKUP_ROLL,
      GOLDEN_BELL_ROLL,
      SPEED_BOOTS_ROLL,
    }
    -- spawn 6..102（97 个，tick 36..612）填满槽位 4..100 至满池 100。
    for _ = 1, 97 do
      int_values[#int_values + 1] = FOOD1_ROLL
      float_values[#float_values + 1] = 80.0
      float_values[#float_values + 1] = 80.0
    end
    -- spawn 103（tick 912，槽位 3 被 SpeedBoots 释放后的唯一空位）：目标 Food1。
    int_values[#int_values + 1] = FOOD1_ROLL
    float_values[#float_values + 1] = food_x_m
    float_values[#float_values + 1] = start_y_m

    local sim = Core.Simulation.new({
      rng = build_exact_rng(float_values, int_values),
      npc_enabled = false,
    })
    spawn_snake(sim)

    local loop_dirs = {
      { 0, 1 },
      { -1, 0 },
      { 0, -1 },
      { 1, 0 },
    }
    local seq = 10
    local food_id = nil
    local magnet_ids = {}

    for tick = SPAWN_TICK + 1, 913 do
      if tick == vacuum_cast_tick then
        assert.are.equal(Protocol.SKILLS.VACUUM, sim:snapshot().snakes[1].held_skill)
        seq = seq + 1
        assert.is_true(Helpers.submit_cast(sim, "acc-1", seq, Protocol.SKILLS.VACUUM, tick))
      elseif tick >= loop_start_tick and tick <= loop_end_tick then
        local offset = tick - loop_start_tick
        if offset % 30 == 0 then
          local dir = loop_dirs[(math.floor(offset / 30) % 4) + 1]
          seq = seq + 1
          assert.is_true(sim:submit(
            "acc-1",
            Helpers.direction_message(seq, dir[1], dir[2]),
            tick
          ))
        end
      end
      assert.are.equal(tick, sim:step())
      sim:drain_events()

      if tick == 906 then
        local snap = sim:snapshot()
        assert.is_near(h907_x_m - step_m, snap.snakes[1].x_m, 1e-6)
        assert.is_near(start_y_m, snap.snakes[1].y_m, 1e-6)
        assert.are.equal(100, #snap.pickups, "第 906 拍自然刷新池应满 100 个")
        for _, pickup in ipairs(snap.pickups) do
          if pickup.pickup_kind == Protocol.PICKUP_KINDS.MAGNET_PICKUP then
            magnet_ids[#magnet_ids + 1] = pickup.entity_id
            assert.is_near(magnet_x_m, pickup.x_m, EPSILON, "第 906 拍前 MagnetPickup 不得提前被吸")
          end
        end
        assert.are.equal(2, #magnet_ids)
      elseif tick == 907 then
        local snap = sim:snapshot()
        assert.are.equal(1, snap.snakes[1].buffs.vacuum_ticks)
        for _, id in ipairs(magnet_ids) do
          local item = find_pickup_by_id(snap.pickups, id)
          assert.is_not_nil(item)
          assert.is_near(magnet_x_m - 1.0, item.x_m, 1e-6, "Vacuum 最后一拍应牵引两件 MagnetPickup 入途")
        end
      elseif tick == 908 then
        local snap = sim:snapshot()
        assert.are.equal(0, snap.snakes[1].buffs.vacuum_ticks, "第 908 拍 Vacuum 应已到期")
        for _, id in ipairs(magnet_ids) do
          local item = find_pickup_by_id(snap.pickups, id)
          assert.is_not_nil(item)
          assert.is_near(magnet_x_m - 2.0, item.x_m, 1e-6, "Vacuum 到期后已在途 MagnetPickup 仍继续飞向原主")
        end
      elseif tick == 912 then
        local snap = sim:snapshot()
        for _, pickup in ipairs(snap.pickups) do
          if pickup.pickup_kind == Protocol.PICKUP_KINDS.FOOD1
            and math.abs(pickup.x_m - food_x_m) < 1e-6
            and math.abs(pickup.y_m - start_y_m) < 1e-6
          then
            food_id = pickup.entity_id
          end
        end
        assert.is_not_nil(food_id, "第 912 拍应在槽位 3 刷新目标 Food1")
      elseif tick == 913 then
        local snap = sim:snapshot()
        local snake = snap.snakes[1]
        assert.are.equal(Config.SCORE.INITIAL, snake.score, "第 913 拍末目标 Food1 不得提前拾取")
        assert.are.equal(0, snake.stat_pickup_counts.magnet, "第 913 拍末两件 MagnetPickup 仍应在途")
        local tracked_food = find_pickup_by_id(snap.pickups, food_id)
        assert.is_not_nil(tracked_food)
        assert.is_near(food_x_m, tracked_food.x_m, EPSILON, "无磁场时未在途 Food1 应保持静止")
        for _, id in ipairs(magnet_ids) do
          local item = find_pickup_by_id(snap.pickups, id)
          assert.is_not_nil(item)
          assert.is_true(item.x_m - h914_x_m > Config.SNAKE.BASE_COLLISION_RADIUS_M, "第 914 拍前须在直接接触半径外")
        end
      end
    end

    assert.are.equal(914, sim:step())
    local final = sim:snapshot()
    local snake = final.snakes[1]
    assert.is_near(h914_x_m, snake.x_m, 1e-6)
    assert.are.equal(2, snake.stat_pickup_counts.magnet, "两件在途 MagnetPickup 应于第 914 拍同拍拾取")
    assert.is_near(1.0, Formulas.effectiveMagnetRadiusM(0, snake.stat_pickup_counts.magnet, false), EPSILON)
    assert.are.equal(
      Config.SCORE.INITIAL + Config.FOOD.Food1.SCORE,
      snake.score,
      "同拍刷新磁场后，后续槽位 Food1 应于第 914 拍被吸附拾取使积分达到 11"
    )
    assert.is_nil(find_pickup_by_id(final.pickups, food_id), "目标 Food1 不应留场")
    for _, id in ipairs(magnet_ids) do
      assert.is_nil(find_pickup_by_id(final.pickups, id))
    end
  end)
end)

describe("R3地雷磁吸：自然刷新 DisguiseMine 技能道具与放置地雷豁免区分", function()
  local DISGUISE_MINE_ROLL = 981

  local function run_natural_mine_magnet(magnet_level)
    local natural_tick = FIRST_NATURAL_SPAWN_TICK
    local spawn = { x_m = -20, y_m = 30, heading_rad = 0 }
    local hx7, hy7 = project_straight(
      spawn.x_m,
      spawn.y_m,
      spawn.heading_rad,
      Helpers.BASE_STEP_M,
      6
    )
    local pickup_x, pickup_y = hx7 + 4.0, hy7
    local sim = Core.Simulation.new({
      rng = FakeRng.new({
        int_values = { [1] = DISGUISE_MINE_ROLL },
        int_default = FOOD1_ROLL,
        unit_values = {
          Helpers.unit_for_heading(spawn.heading_rad),
          Helpers.unit_for_spawn_x(spawn.x_m),
          Helpers.unit_for_spawn_y(spawn.y_m),
          unit_for_x(pickup_x),
          unit_for_y(pickup_y),
        },
        unit_default = 0.0,
      }),
      npc_enabled = false,
    })
    Helpers.submit_spawns(sim, { "acc-mine-mag" }, { ["acc-mine-mag"] = { MAGNET = magnet_level } }, SPAWN_TICK)
    assert.are.equal(SPAWN_TICK, sim:step())
    sim:drain_events()
    local hero0 = sim:snapshot().snakes[1]
    assert.is_near(spawn.x_m, hero0.x_m, 1e-6)
    assert.is_near(spawn.y_m, hero0.y_m, 1e-6)

    step_to(sim, natural_tick + 1)
    local found = nil
    local pickup_count = 0
    for _, pickup in ipairs(sim:snapshot().pickups) do
      pickup_count = pickup_count + 1
      if pickup.pickup_kind == Protocol.SKILLS.DISGUISE_MINE
        and pickup.pool == Protocol.PICKUP_POOLS.NATURAL
      then
        found = pickup
      end
    end
    assert.are.equal(1, pickup_count, "截至第 7 拍只应有第 1 个自然刷新拾取物")
    assert.is_not_nil(found, "第 1 个自然刷新应为 DisguiseMine 技能道具")
    local mine_id = found.entity_id
    if magnet_level == 0 then
      assert.is_near(pickup_x, found.x_m, 1e-6)
      assert.is_near(pickup_y, found.y_m, 1e-6)
    end

    step_to(sim, 10)
    local snap = sim:snapshot()
    local hero = assert(Helpers.find_snake(snap, "acc-mine-mag"))
    local still_on_ground = find_pickup_by_id(snap.pickups, mine_id)
    return hero, still_on_ground, pickup_x, pickup_y
  end

  it("R3地雷磁吸：无磁吸半径对照时自然地雷道具留在原地，有磁吸半径且未持技能时吸到头顶", function()
    local radius20 = Formulas.effectiveMagnetRadiusM(20, 0, false)
    assert.is_true(radius20 > 4.5)
    local hero0, ground0, pickup_x0, pickup_y0 = run_natural_mine_magnet(0)
    assert.is_nil(hero0.held_skill, "无吸收半径对照不应拾取 4m 外技能道具")
    assert.is_not_nil(ground0, "无吸收半径对照地雷道具应留在地面")
    assert.is_near(pickup_x0, ground0.x_m, 1e-6)
    assert.is_near(pickup_y0, ground0.y_m, 1e-6)

    local hero20, ground20 = run_natural_mine_magnet(20)
    assert.are.equal(Protocol.SKILLS.DISGUISE_MINE, hero20.held_skill, "未持技能时自然地雷技能道具应可被磁吸拾取")
    assert.is_nil(ground20)
  end)
end)
