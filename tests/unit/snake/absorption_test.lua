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
