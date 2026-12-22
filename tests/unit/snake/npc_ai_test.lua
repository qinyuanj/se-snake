local Core = require("server.arena.api")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol

local Config = Kernel.Config
local TICK_RATE = Config.TICK_RATE
local FIXED_SEED = 20261220
local HALF_WIDTH_M = Config.ARENA.WIDTH_M / 2
local HALF_HEIGHT_M = Config.ARENA.HEIGHT_M / 2
local SAFE_MIN_X_M = -HALF_WIDTH_M + Config.SPAWN.BOUNDARY_MARGIN_M
local SAFE_MAX_X_M = HALF_WIDTH_M - Config.SPAWN.BOUNDARY_MARGIN_M
local SAFE_MIN_Y_M = -HALF_HEIGHT_M + Config.SPAWN.BOUNDARY_MARGIN_M
local SAFE_MAX_Y_M = HALF_HEIGHT_M - Config.SPAWN.BOUNDARY_MARGIN_M
local NATURAL_MIN_X_M = -HALF_WIDTH_M + Config.NATURAL_SPAWN_POOL.BOUNDARY_MARGIN_M
local NATURAL_MAX_X_M = HALF_WIDTH_M - Config.NATURAL_SPAWN_POOL.BOUNDARY_MARGIN_M
local NATURAL_MIN_Y_M = -HALF_HEIGHT_M + Config.NATURAL_SPAWN_POOL.BOUNDARY_MARGIN_M
local NATURAL_MAX_Y_M = HALF_HEIGHT_M - Config.NATURAL_SPAWN_POOL.BOUNDARY_MARGIN_M
local BASE_STEP_M = Config.MOVEMENT.BASE_SPEED_MPS / TICK_RATE
local FOOD1_ROLL = 1

local function unit_for_heading(heading_rad)
  heading_rad = math.atan(math.sin(heading_rad), math.cos(heading_rad))
  return (heading_rad + math.pi) / (math.pi * 2)
end

local function unit_for_range(value_m, min_m, max_m)
  return (value_m - min_m) / (max_m - min_m)
end

local function unit_for_spawn_x(x_m)
  return unit_for_range(x_m, SAFE_MIN_X_M, SAFE_MAX_X_M)
end

local function unit_for_spawn_y(y_m)
  return unit_for_range(y_m, SAFE_MIN_Y_M, SAFE_MAX_Y_M)
end

local function unit_for_natural_x(x_m)
  return unit_for_range(x_m, NATURAL_MIN_X_M, NATURAL_MAX_X_M)
end

local function unit_for_natural_y(y_m)
  return unit_for_range(y_m, NATURAL_MIN_Y_M, NATURAL_MAX_Y_M)
end

local function new_script_rng()
  local rng = {
    floats = {},
    ints = {},
    float_default = 0.005,
    int_default = FOOD1_ROLL,
  }
  function rng:push_float(value)
    self.floats[#self.floats + 1] = value
  end
  function rng:push_int(value)
    self.ints[#self.ints + 1] = value
  end
  function rng:range_int(_min_value, _max_value)
    if #self.ints > 0 then
      return table.remove(self.ints, 1)
    end
    return self.int_default
  end
  function rng:range_float(min_value, max_value)
    local unit = self.float_default
    if #self.floats > 0 then
      unit = table.remove(self.floats, 1)
    end
    return min_value + (max_value - min_value) * unit
  end
  return rng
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

local function spawn_player_at(sim, rng, account_id, tick, x_m, y_m, heading_rad)
  rng:push_float(unit_for_heading(heading_rad))
  rng:push_float(unit_for_spawn_x(x_m))
  rng:push_float(unit_for_spawn_y(y_m))
  assert.is_true(sim:submit(
    account_id,
    enter_message(1, account_id .. ":enter"),
    tick
  ))
  assert.is_true(sim:submit(
    account_id,
    select_color_message(2, account_id .. ":color", 1),
    tick
  ))
end

local function step_to(sim, target_tick)
  local tick = sim:snapshot().tick
  while tick < target_tick do
    tick = sim:step()
  end
  return tick
end

local function find_snake(snapshot, entity_id)
  for i = 1, #snapshot.snakes do
    local snake = snapshot.snakes[i]
    if snake.entity_id == entity_id then
      return snake
    end
  end
  return nil
end

local function find_pickup(snapshot, entity_id)
  for i = 1, #snapshot.pickups do
    local pickup = snapshot.pickups[i]
    if pickup.entity_id == entity_id then
      return pickup
    end
  end
  return nil
end

local function boundary_distance(snake)
  return math.min(
    snake.x_m + HALF_WIDTH_M,
    HALF_WIDTH_M - snake.x_m,
    snake.y_m + HALF_HEIGHT_M,
    HALF_HEIGHT_M - snake.y_m
  )
end

local function clearance_from_snakes(snapshot, snake)
  local min_sq = math.huge
  for i = 1, #snapshot.snakes do
    local other = snapshot.snakes[i]
    if other.entity_id ~= snake.entity_id then
      local dx_m = other.x_m - snake.x_m
      local dy_m = other.y_m - snake.y_m
      local dist_sq = dx_m * dx_m + dy_m * dy_m
      if dist_sq < min_sq then
        min_sq = dist_sq
      end
      for j = 1, #other.segments do
        local segment = other.segments[j]
        local sx_m = segment.x_m - snake.x_m
        local sy_m = segment.y_m - snake.y_m
        local segment_sq = sx_m * sx_m + sy_m * sy_m
        if segment_sq < min_sq then
          min_sq = segment_sq
        end
      end
    end
  end
  return math.sqrt(min_sq)
end

local function find_isolated_npc(snapshot, min_clearance_m, min_boundary_m)
  local best = nil
  local best_clearance = -1
  for i = 1, #snapshot.snakes do
    local snake = snapshot.snakes[i]
    if snake.kind == Protocol.ENTITY_KINDS.NPC
      and boundary_distance(snake) >= min_boundary_m
    then
      local clearance = clearance_from_snakes(snapshot, snake)
      if clearance >= min_clearance_m
        and (clearance > best_clearance
          or (clearance == best_clearance
            and (best == nil or snake.entity_id < best.entity_id)))
      then
        best = snake
        best_clearance = clearance
      end
    end
  end
  return best, best_clearance
end

local function spawn_observer(sim, rng)
  spawn_player_at(sim, rng, "observer", 1, -89, -89, 0)
  assert.are.equal(1, sim:step())
  sim:drain_events()
end

local function collect_events_of_type(events, event_type)
  local matched = {}
  for i = 1, #events do
    if events[i].event_type == event_type then
      matched[#matched + 1] = events[i]
    end
  end
  return matched
end

local function nearest_outward_normal(snake)
  local right_m = HALF_WIDTH_M - snake.x_m
  local left_m = snake.x_m + HALF_WIDTH_M
  local top_m = HALF_HEIGHT_M - snake.y_m
  local bottom_m = snake.y_m + HALF_HEIGHT_M
  local nearest_m = math.min(right_m, left_m, top_m, bottom_m)
  if nearest_m == right_m then
    return 1, 0, nearest_m
  elseif nearest_m == left_m then
    return -1, 0, nearest_m
  elseif nearest_m == top_m then
    return 0, 1, nearest_m
  end
  return 0, -1, nearest_m
end

local function find_outward_npc(snapshot, max_boundary_m, min_outward_dot)
  local best = nil
  local best_dot = -math.huge
  for i = 1, #snapshot.snakes do
    local snake = snapshot.snakes[i]
    if snake.kind == Protocol.ENTITY_KINDS.NPC then
      local out_x, out_y, distance_m = nearest_outward_normal(snake)
      local dot = math.cos(snake.heading_rad) * out_x + math.sin(snake.heading_rad) * out_y
      if distance_m <= max_boundary_m
        and dot >= min_outward_dot
        and (dot > best_dot
          or (dot == best_dot and (best == nil or snake.entity_id < best.entity_id)))
      then
        best = snake
        best_dot = dot
      end
    end
  end
  return best, best_dot
end

local function angle_delta(a, b)
  local delta = (b - a) % (math.pi * 2)
  if delta > math.pi then
    delta = delta - math.pi * 2
  end
  return delta
end

local function direction_angle(from_x_m, from_y_m, to_x_m, to_y_m)
  return math.atan(to_y_m - from_y_m, to_x_m - from_x_m)
end

local function is_decision_tick(tick)
  local current = 1
  local phase = 0
  while current < tick do
    current = current + (phase == 0 and 8 or 7)
    phase = (phase + 1) % 2
  end
  return current == tick
end

local function point_clearance(snapshot, x_m, y_m)
  local min_sq = math.huge
  for i = 1, #snapshot.snakes do
    local snake = snapshot.snakes[i]
    local dx_m = snake.x_m - x_m
    local dy_m = snake.y_m - y_m
    local dist_sq = dx_m * dx_m + dy_m * dy_m
    if dist_sq < min_sq then
      min_sq = dist_sq
    end
    for j = 1, #snake.segments do
      local segment = snake.segments[j]
      local sx_m = segment.x_m - x_m
      local sy_m = segment.y_m - y_m
      local segment_sq = sx_m * sx_m + sy_m * sy_m
      if segment_sq < min_sq then
        min_sq = segment_sq
      end
    end
  end
  return math.sqrt(min_sq)
end

local function is_safe_spawn_point(snapshot, x_m, y_m, heading_rad, min_clearance_m)
  if x_m < SAFE_MIN_X_M or x_m > SAFE_MAX_X_M
    or y_m < SAFE_MIN_Y_M or y_m > SAFE_MAX_Y_M
  then
    return false
  end
  if point_clearance(snapshot, x_m, y_m) < min_clearance_m then
    return false
  end
  local spacing_m = Config.SNAKE.BASE_FOLLOW_SPACING_M
  local segment_x_m = x_m - math.cos(heading_rad) * spacing_m
  local segment_y_m = y_m - math.sin(heading_rad) * spacing_m
  return point_clearance(snapshot, segment_x_m, segment_y_m) >= min_clearance_m
end

local function find_attack_spawn_point(snapshot, actor, skill)
  local distances
  local angle_offsets_deg
  if skill == Protocol.SKILLS.INK_BOMB then
    distances = { 20, 19, 21, 18, 22 }
    angle_offsets_deg = { 0, 10, -10 }
  elseif skill == Protocol.SKILLS.MUD_SWAMP then
    distances = { 10, 9, 11, 8, 12 }
    angle_offsets_deg = { 0, 10, -10, 20, -20, 30, -30 }
  elseif skill == Protocol.SKILLS.FIRE_RING then
    distances = { 5.05, 5.1, 5.02 }
    angle_offsets_deg = { 0, 3, -3, 6, -6 }
  elseif skill == Protocol.SKILLS.SCALPEL then
    distances = { 8, 7, 9, 6 }
    angle_offsets_deg = { 0 }
  else
    return nil
  end
  for _, distance_m in ipairs(distances) do
    for _, offset_deg in ipairs(angle_offsets_deg) do
      local angle_rad = actor.heading_rad + math.rad(offset_deg)
      local x_m = actor.x_m + math.cos(angle_rad) * distance_m
      local y_m = actor.y_m + math.sin(angle_rad) * distance_m
      local enemy_heading_rad = math.atan(
        math.sin(actor.heading_rad + math.pi),
        math.cos(actor.heading_rad + math.pi)
      )
      if is_safe_spawn_point(snapshot, x_m, y_m, enemy_heading_rad, 5.01) then
        return x_m, y_m, enemy_heading_rad
      end
    end
  end
  return nil
end

describe("server.arena 公开门面：NPC AI 边界回场", function()
  local function edge_lure(offset_m)
    local rng = new_script_rng()
    local sim = Core.Simulation.new({ seed = FIXED_SEED, rng = rng })
    spawn_observer(sim, rng)

    local chosen = assert(find_outward_npc(sim:snapshot(), 15, 0.85))
    local chosen_id = chosen.entity_id
    assert.is_true(boundary_distance(chosen) < 15)

    step_to(sim, 5)
    local snapshot5 = sim:snapshot()
    local actor = assert(find_snake(snapshot5, chosen_id))
    local out_x, out_y = nearest_outward_normal(actor)
    local lure_x_m = actor.x_m
    local lure_y_m = actor.y_m
    if out_x ~= 0 then
      lure_x_m = out_x * (HALF_WIDTH_M - Config.NATURAL_SPAWN_POOL.BOUNDARY_MARGIN_M)
      lure_y_m = lure_y_m + offset_m
    else
      lure_y_m = out_y * (HALF_HEIGHT_M - Config.NATURAL_SPAWN_POOL.BOUNDARY_MARGIN_M)
      lure_x_m = lure_x_m + offset_m
    end
    rng:push_int(FOOD1_ROLL)
    rng:push_float(unit_for_natural_x(lure_x_m))
    rng:push_float(unit_for_natural_y(lure_y_m))
    assert.are.equal(6, sim:step())

    local lure_id = nil
    for _, pickup in ipairs(sim:snapshot().pickups) do
      if math.abs(pickup.x_m - lure_x_m) < 1e-6
        and math.abs(pickup.y_m - lure_y_m) < 1e-6
      then
        lure_id = pickup.entity_id
        break
      end
    end
    assert.is_not_nil(lure_id)
    sim:drain_events()
    return sim, chosen_id, out_x, out_y, lure_id
  end

  it("固定种子脚本化：接近边界小于 5 m 的 NPC 强制朝场内转向且不撞墙", function()
    local sim, chosen_id, out_x, out_y, lure_id = edge_lure(0)
    local enter_tick = nil
    local enter_distance = nil
    for tick = 7, 130 do
      assert.are.equal(tick, sim:step())
      for _, event in ipairs(sim:drain_events()) do
        assert.is_false(
          event.event_type == Protocol.EVENT_TYPES.DEATH
            and event.entity_id == chosen_id
            and event.cause == Protocol.DEATH_CAUSES.WALL,
          "回场 NPC 不应撞墙死亡"
        )
      end
      local now = assert(find_snake(sim:snapshot(), chosen_id))
      local distance_m = boundary_distance(now)
      if distance_m < 5 then
        assert.is_true(math.cos(now.heading_rad) * out_x + math.sin(now.heading_rad) * out_y > 0.9)
        enter_tick = tick
        enter_distance = distance_m
        break
      end
    end
    assert.is_not_nil(enter_tick, "NPC 应接近边界进入 5 m 范围")
    assert.is_true(enter_distance < 5)

    for tick = enter_tick + 1, enter_tick + 20 do
      assert.are.equal(tick, sim:step())
      if tick == enter_tick + 1 then
        local turning = assert(find_snake(sim:snapshot(), chosen_id))
        assert.is_true(math.cos(turning.heading_rad) * out_x + math.sin(turning.heading_rad) * out_y < 0.98)
      end
      for _, event in ipairs(sim:drain_events()) do
        assert.is_false(
          event.event_type == Protocol.EVENT_TYPES.DEATH
            and event.entity_id == chosen_id
            and event.cause == Protocol.DEATH_CAUSES.WALL,
          "回场 NPC 不应撞墙死亡"
        )
      end
    end
    local after = assert(find_snake(sim:snapshot(), chosen_id))
    assert.is_not_nil(find_pickup(sim:snapshot(), lure_id))
    local outward_component = math.cos(after.heading_rad) * out_x
      + math.sin(after.heading_rad) * out_y
    assert.is_true(
      outward_component < -0.5,
      "回场后航向应指向场内，实际 outward dot=" .. tostring(outward_component)
    )
    assert.is_true(
      boundary_distance(after) > enter_distance,
      "回场后应远离边界"
    )
  end)

  it("距墙恰好 5 m 时仍追逐诱饵，进入后下一拍才回场", function()
    local low_m, high_m = 1.757541473, 1.757541474
    for _ = 1, 30 do
      local offset_m = (low_m + high_m) / 2
      local sim, npc_id, out_x, out_y = edge_lure(offset_m)
      step_to(sim, 24)
      local edge = assert(find_snake(sim:snapshot(), npc_id))
      local distance_m = boundary_distance(edge)
      if distance_m == 5 then
        assert.is_true(math.cos(edge.heading_rad) * out_x + math.sin(edge.heading_rad) * out_y > 0.9)
        step_to(sim, 25)
        local inside = assert(find_snake(sim:snapshot(), npc_id))
        assert.is_near(0, angle_delta(edge.heading_rad, inside.heading_rad), 1e-9)
        assert.is_true(boundary_distance(inside) < 5)
        step_to(sim, 26)
        local turning = assert(find_snake(sim:snapshot(), npc_id))
        assert.is_near(math.rad(12), math.abs(angle_delta(inside.heading_rad, turning.heading_rad)), 1e-9)
        return
      end
      if distance_m < 5 then low_m = offset_m else high_m = offset_m end
    end
    error("无法通过公开诱饵夹具到达 5 m 边界")
  end)
end)

describe("server.arena 公开门面：NPC AI 无目标平滑漫游", function()
  local function run_wander(seed, ticks)
    local rng = new_script_rng()
    rng.int_default = 830
    local sim = Core.Simulation.new({ seed = seed, rng = rng })
    spawn_observer(sim, rng)
    step_to(sim, 5)
    local tracked = assert(find_isolated_npc(sim:snapshot(), 25, 25))
    local tracked_id = tracked.entity_id
    rng:push_float(unit_for_natural_x(tracked.x_m + math.cos(tracked.heading_rad) * BASE_STEP_M))
    rng:push_float(unit_for_natural_y(tracked.y_m + math.sin(tracked.heading_rad) * BASE_STEP_M))
    step_to(sim, 7)
    local history = {}
    for index = 1, ticks do
      local snapshot = sim:snapshot()
      local now = assert(find_snake(snapshot, tracked_id))
      assert.are.equal(Protocol.SKILLS.FIRE_RING, now.held_skill)
      assert.is_true(boundary_distance(now) >= 5)
      for _, pickup in ipairs(snapshot.pickups) do
        assert.are.equal(Protocol.SKILLS.FIRE_RING, pickup.pickup_kind)
      end
      history[index] = {
        x_m = now.x_m,
        y_m = now.y_m,
        heading_rad = now.heading_rad,
      }
      sim:drain_events()
      if index < ticks then sim:step() end
    end
    return tracked_id, history
  end

  it("固定种子无目标时持续前进、逐 tick 受限转向且同种子完全可复现", function()
    local max_turn_rad = math.rad(Config.MOVEMENT.TURN_RATE_DEG_PER_S) / TICK_RATE
    local first_id, first = run_wander(FIXED_SEED, 40)
    local second_id, second = run_wander(FIXED_SEED, 40)
    assert.are.equal(first_id, second_id)
    assert.are.same(first, second)

    local changed_ticks = 0
    local max_observed_delta = 0
    for tick = 2, #first do
      local previous = first[tick - 1]
      local current = first[tick]
      local dx_m = current.x_m - previous.x_m
      local dy_m = current.y_m - previous.y_m
      local moved_m = math.sqrt(dx_m * dx_m + dy_m * dy_m)
      assert.is_near(BASE_STEP_M, moved_m, 1e-9, "tick " .. tostring(tick) .. " 应持续前进")
      local delta_rad = math.abs(angle_delta(previous.heading_rad, current.heading_rad))
      assert.is_true(
        delta_rad <= max_turn_rad + 1e-9,
        "tick " .. tostring(tick) .. " 转向超过 360°/s 上限"
      )
      if delta_rad > 1e-6 then
        changed_ticks = changed_ticks + 1
      end
      if delta_rad > max_observed_delta then
        max_observed_delta = delta_rad
      end
    end
    assert.is_true(changed_ticks >= 5, "无目标时应随机漫游而非固定直行")
    assert.is_true(max_observed_delta > 0.05, "漫游应产生可见转向")
  end)
end)

describe("server.arena 公开门面：NPC AI 目标选择与重选", function()
  it("固定种子脚本化：决策拍重选最近目标，拾取当前目标后立即重选", function()
    local rng = new_script_rng()
    local sim = Core.Simulation.new({ seed = FIXED_SEED, rng = rng })
    spawn_observer(sim, rng)
    step_to(sim, 5)

    local snapshot5 = sim:snapshot()
    local npc = assert(find_isolated_npc(snapshot5, 20, 25))
    local npc_id = npc.entity_id

    local target_a_x_m = npc.x_m + math.cos(npc.heading_rad) * 12
    local target_a_y_m = npc.y_m + math.sin(npc.heading_rad) * 12
    rng:push_int(FOOD1_ROLL)
    rng:push_float(unit_for_natural_x(target_a_x_m))
    rng:push_float(unit_for_natural_y(target_a_y_m))
    assert.are.equal(6, sim:step())
    local target_a_id = nil
    for _, pickup in ipairs(sim:snapshot().pickups) do
      if math.abs(pickup.x_m - target_a_x_m) < 1e-6
        and math.abs(pickup.y_m - target_a_y_m) < 1e-6
      then
        target_a_id = pickup.entity_id
        break
      end
    end
    assert.is_not_nil(target_a_id)
    sim:drain_events()

    step_to(sim, 9)
    local at_decision_9 = assert(find_snake(sim:snapshot(), npc_id))
    local to_a_angle = direction_angle(
      at_decision_9.x_m,
      at_decision_9.y_m,
      target_a_x_m,
      target_a_y_m
    )
    assert.is_true(
      math.abs(angle_delta(at_decision_9.heading_rad, to_a_angle)) < 1.2,
      "决策拍应转向 12 m 外的最接近目标"
    )
    sim:drain_events()
    step_to(sim, 17)

    local snapshot17 = sim:snapshot()
    local npc17 = assert(find_snake(snapshot17, npc_id))
    local to_a_17 = direction_angle(npc17.x_m, npc17.y_m, target_a_x_m, target_a_y_m)
    local dir_a_x = math.cos(to_a_17)
    local dir_a_y = math.sin(to_a_17)
    local perp_x = -dir_a_y
    local perp_y = dir_a_x
    local target_b_x_m = npc17.x_m + perp_x * 4
    local target_b_y_m = npc17.y_m + perp_y * 4
    rng:push_int(FOOD1_ROLL)
    rng:push_float(unit_for_natural_x(target_b_x_m))
    rng:push_float(unit_for_natural_y(target_b_y_m))
    assert.are.equal(18, sim:step())
    local target_b_id = nil
    for _, pickup in ipairs(sim:snapshot().pickups) do
      if math.abs(pickup.x_m - target_b_x_m) < 1e-6
        and math.abs(pickup.y_m - target_b_y_m) < 1e-6
      then
        target_b_id = pickup.entity_id
        break
      end
    end
    assert.is_not_nil(target_b_id)
    sim:drain_events()

    step_to(sim, 23)
    local npc23 = assert(find_snake(sim:snapshot(), npc_id))
    local to_a_23 = direction_angle(npc23.x_m, npc23.y_m, target_a_x_m, target_a_y_m)
    local to_b_23 = direction_angle(npc23.x_m, npc23.y_m, target_b_x_m, target_b_y_m)
    assert.is_true(
      math.abs(angle_delta(npc23.heading_rad, to_a_23)) < 0.35,
      "非决策拍不应提前切向更近的新目标"
    )
    assert.is_true(
      math.abs(angle_delta(npc23.heading_rad, to_b_23)) > 0.9,
      "新目标应在下一决策拍才被纳入转向"
    )

    local target_c_x_m = npc23.x_m - perp_x * 7
    local target_c_y_m = npc23.y_m - perp_y * 7
    rng:push_int(FOOD1_ROLL)
    rng:push_float(unit_for_natural_x(target_c_x_m))
    rng:push_float(unit_for_natural_y(target_c_y_m))
    assert.are.equal(24, sim:step())
    assert.is_true(is_decision_tick(24))
    local target_c_id = nil
    for _, pickup in ipairs(sim:snapshot().pickups) do
      if math.abs(pickup.x_m - target_c_x_m) < 1e-6
        and math.abs(pickup.y_m - target_c_y_m) < 1e-6
      then
        target_c_id = pickup.entity_id
        break
      end
    end
    assert.is_not_nil(target_c_id)
    sim:drain_events()

    local npc24 = assert(find_snake(sim:snapshot(), npc_id))
    local to_b_24 = direction_angle(npc24.x_m, npc24.y_m, target_b_x_m, target_b_y_m)
    assert.are.equal(25, sim:step())
    local npc25 = assert(find_snake(sim:snapshot(), npc_id))
    local to_b_25 = direction_angle(npc25.x_m, npc25.y_m, target_b_x_m, target_b_y_m)
    assert.is_true(
      math.abs(angle_delta(npc25.heading_rad, to_b_25))
        < math.abs(angle_delta(npc24.heading_rad, to_b_24)),
      "决策拍 24 后应在 tick 25 转向更近目标 B"
    )
    sim:drain_events()

    local pickup_tick = nil
    for tick = 26, 60 do
      assert.are.equal(tick, sim:step())
      local events = sim:drain_events()
      for _, event in ipairs(events) do
        if event.event_type == Protocol.EVENT_TYPES.PICKUP
          and event.entity_id == npc_id
          and event.pickup_id == target_b_id
        then
          pickup_tick = tick
          break
        end
      end
      if pickup_tick ~= nil then
        break
      end
    end
    assert.is_not_nil(pickup_tick, "NPC 应拾取目标 B")
    assert.is_false(
      is_decision_tick(pickup_tick + 1),
      "测试需落在非决策拍以验证拾取后立即重选，实际 tick=" .. tostring(pickup_tick)
    )

    local at_pickup = sim:snapshot()
    local npc_at_pickup = assert(find_snake(at_pickup, npc_id))
    local to_c_at_pickup = direction_angle(
      npc_at_pickup.x_m,
      npc_at_pickup.y_m,
      target_c_x_m,
      target_c_y_m
    )
    assert.is_true(
      math.abs(angle_delta(npc_at_pickup.heading_rad, to_c_at_pickup)) > 0.5,
      "拾取前仍应朝 B 而非 C 前进"
    )
    assert.is_not_nil(find_pickup(at_pickup, target_c_id))

    assert.are.equal(pickup_tick + 1, sim:step())
    sim:drain_events()
    local after_pickup = assert(find_snake(sim:snapshot(), npc_id))
    local to_c_after = direction_angle(
      after_pickup.x_m,
      after_pickup.y_m,
      target_c_x_m,
      target_c_y_m
    )
    assert.is_true(
      math.abs(angle_delta(after_pickup.heading_rad, to_c_after))
        < math.abs(angle_delta(npc_at_pickup.heading_rad, to_c_at_pickup)),
      "拾取 B 后应立即重选最近目标 C 并在下一 tick 转向"
    )
  end)
end)

describe("server.arena 公开门面：NPC AI 攻击技能释放", function()
  for _, skill in ipairs({
    Protocol.SKILLS.INK_BOMB,
    Protocol.SKILLS.MUD_SWAMP,
    Protocol.SKILLS.FIRE_RING,
    Protocol.SKILLS.SCALPEL,
  }) do
    it("固定种子脚本化：持 " .. skill .. " 时仅在决策拍且几何命中时释放", function()
      local rng = new_script_rng()
      local sim = Core.Simulation.new({ seed = FIXED_SEED, rng = rng })
      spawn_observer(sim, rng)
      step_to(sim, 5)

      local snapshot5 = sim:snapshot()
      local npc = assert(find_isolated_npc(snapshot5, 25, 25))
      local npc_id = npc.entity_id
      local predicted_x_m = npc.x_m + math.cos(npc.heading_rad) * BASE_STEP_M
      local predicted_y_m = npc.y_m + math.sin(npc.heading_rad) * BASE_STEP_M

      local skill_roll = ({
        [Protocol.SKILLS.INK_BOMB] = 810,
        [Protocol.SKILLS.MUD_SWAMP] = 850,
        [Protocol.SKILLS.FIRE_RING] = 830,
        [Protocol.SKILLS.SCALPEL] = 890,
      })[skill]
      rng:push_int(skill_roll)
      rng:push_float(unit_for_natural_x(predicted_x_m))
      rng:push_float(unit_for_natural_y(predicted_y_m))
      assert.are.equal(6, sim:step())
      assert.are.equal(7, sim:step())
      local pickup_events = collect_events_of_type(sim:drain_events(), Protocol.EVENT_TYPES.PICKUP)
      assert.are.equal(1, #pickup_events)
      assert.are.equal(npc_id, pickup_events[1].entity_id)
      assert.are.equal(skill, pickup_events[1].pickup_kind)

      local holding_snapshot = sim:snapshot()
      local holding = assert(find_snake(holding_snapshot, npc_id))
      assert.are.equal(skill, holding.held_skill)

      assert.are.equal(8, sim:step())
      assert.is_false(is_decision_tick(8))
      assert.are.same({}, collect_events_of_type(
        sim:drain_events(),
        Protocol.EVENT_TYPES.SKILL_CAST
      ))
      assert.are.equal(skill, assert(find_snake(sim:snapshot(), npc_id)).held_skill)

      step_to(sim, 9)
      assert.are.same({}, collect_events_of_type(
        sim:drain_events(),
        Protocol.EVENT_TYPES.SKILL_CAST
      ))
      local at_nine = sim:snapshot()
      local actor_nine = assert(find_snake(at_nine, npc_id))
      assert.are.equal(skill, actor_nine.held_skill)

      local cast_tick = nil
      local previous_actor = actor_nine
      local current_tick = 9
      while current_tick < 130 and cast_tick == nil do
        current_tick = sim:step()
        sim:drain_events()
        local snapshot = sim:snapshot()
        local actor = assert(find_snake(snapshot, npc_id))
        local next_tick = current_tick + 1
        if is_decision_tick(next_tick) then
          local heading_stable = math.abs(
            angle_delta(previous_actor.heading_rad, actor.heading_rad)
          ) < 1e-9
          local spawn_x_m, spawn_y_m, enemy_heading_rad = nil, nil, nil
          if skill ~= Protocol.SKILLS.SCALPEL or heading_stable then
            spawn_x_m, spawn_y_m, enemy_heading_rad =
              find_attack_spawn_point(snapshot, actor, skill)
          end
          if spawn_x_m ~= nil then
            spawn_player_at(
              sim,
              rng,
              "enemy",
              next_tick,
              spawn_x_m,
              spawn_y_m,
              enemy_heading_rad
            )
            assert.are.equal(next_tick, sim:step())
            local events = sim:drain_events()
            local casts = collect_events_of_type(events, Protocol.EVENT_TYPES.SKILL_CAST)
            local matched = nil
            for i = 1, #casts do
              if casts[i].entity_id == npc_id and casts[i].skill == skill then
                matched = casts[i]
                break
              end
            end
            assert.is_not_nil(matched, "应在决策拍 " .. tostring(next_tick) .. " 释放 " .. skill)
            cast_tick = next_tick
            local cast_snapshot = sim:snapshot()
            local caster = assert(find_snake(cast_snapshot, npc_id))
            assert.is_nil(caster.held_skill)
            if skill == Protocol.SKILLS.INK_BOMB then
              local found = false
              for _, projectile in ipairs(cast_snapshot.projectiles) do
                if projectile.kind == Protocol.PROJECTILE_KINDS.INK_BOMB
                  and projectile.owner_id == npc_id
                then
                  found = true
                end
              end
              assert.is_true(found, "应生成 InkBomb 抛投物")
            elseif skill == Protocol.SKILLS.MUD_SWAMP then
              local found = false
              for _, placed in ipairs(cast_snapshot.placed) do
                if placed.kind == Protocol.PLACED_KINDS.MUD_SWAMP
                  and placed.owner_id == npc_id
                then
                  found = true
                end
              end
              assert.is_true(found, "应生成 MudSwamp 放置物")
            elseif skill == Protocol.SKILLS.FIRE_RING then
              local found = false
              for _, effect in ipairs(cast_snapshot.effects) do
                if effect.kind == Protocol.EFFECT_KINDS.FIRE_RING
                  and effect.owner_id == npc_id
                then
                  found = true
                end
              end
              assert.is_true(found, "应生成 FireRing 特效")
            else
              local found = false
              for _, effect in ipairs(cast_snapshot.effects) do
                if effect.kind == Protocol.EFFECT_KINDS.SCALPEL_SLASH
                  and effect.owner_id == npc_id
                then
                  found = true
                end
              end
              assert.is_true(found, "应生成 ScalpelSlash 特效")
            end
            break
          end
        end
        previous_actor = actor
      end
      assert.is_not_nil(cast_tick, "NPC 应在有限 tick 内满足 " .. skill .. " 释放条件")
    end)
  end
end)

describe("server.arena 公开门面：NPC AI 目标失效与筛选", function()
  local function replace_target_on_side(side)
    local rng = new_script_rng()
    local sim = Core.Simulation.new({ seed = FIXED_SEED, rng = rng })
    spawn_observer(sim, rng)
    step_to(sim, 5)

    local snapshot5 = sim:snapshot()
    local npc = assert(find_isolated_npc(snapshot5, 20, 25))
    local npc_id = npc.entity_id
    local target_a_x_m = npc.x_m + math.cos(npc.heading_rad) * 10
    local target_a_y_m = npc.y_m + math.sin(npc.heading_rad) * 10
    rng:push_int(FOOD1_ROLL)
    rng:push_float(unit_for_natural_x(target_a_x_m))
    rng:push_float(unit_for_natural_y(target_a_y_m))
    assert.are.equal(6, sim:step())
    local target_a_id = nil
    for _, pickup in ipairs(sim:snapshot().pickups) do
      if math.abs(pickup.x_m - target_a_x_m) < 1e-6
        and math.abs(pickup.y_m - target_a_y_m) < 1e-6
      then
        target_a_id = pickup.entity_id
        break
      end
    end
    assert.is_not_nil(target_a_id)
    step_to(sim, 11)
    sim:drain_events()

    local npc11 = assert(find_snake(sim:snapshot(), npc_id))
    local to_a_11 = direction_angle(npc11.x_m, npc11.y_m, target_a_x_m, target_a_y_m)
    local dir_a_x = math.cos(to_a_11)
    local dir_a_y = math.sin(to_a_11)
    local target_b_x_m = npc11.x_m - dir_a_y * 4 * side
    local target_b_y_m = npc11.y_m + dir_a_x * 4 * side
    rng:push_int(FOOD1_ROLL)
    rng:push_float(unit_for_natural_x(target_b_x_m))
    rng:push_float(unit_for_natural_y(target_b_y_m))
    assert.are.equal(12, sim:step())
    local target_b_id = nil
    for _, pickup in ipairs(sim:snapshot().pickups) do
      if math.abs(pickup.x_m - target_b_x_m) < 1e-6
        and math.abs(pickup.y_m - target_b_y_m) < 1e-6
      then
        target_b_id = pickup.entity_id
        break
      end
    end
    assert.is_not_nil(target_b_id)
    step_to(sim, 13)
    sim:drain_events()
    assert.is_not_nil(find_pickup(sim:snapshot(), target_a_id))
    spawn_player_at(sim, rng, "collector", 14, target_a_x_m, target_a_y_m, to_a_11)

    assert.are.equal(14, sim:step())
    local collected = collect_events_of_type(sim:drain_events(), Protocol.EVENT_TYPES.PICKUP)
    local collector = assert(sim:snapshot("collector").local_player)
    local removed_by_collector = false
    for _, event in ipairs(collected) do
      if event.pickup_id == target_a_id and event.entity_id == collector.entity_id then
        removed_by_collector = true
      end
    end
    assert.is_true(removed_by_collector)
    local npc14 = assert(find_snake(sim:snapshot(), npc_id))
    local to_b_14 = direction_angle(npc14.x_m, npc14.y_m, target_b_x_m, target_b_y_m)
    assert.are.equal(15, sim:step())
    sim:drain_events()
    assert.is_false(is_decision_tick(15))
    local npc15 = assert(find_snake(sim:snapshot(), npc_id))
    local to_b_15 = direction_angle(npc15.x_m, npc15.y_m, target_b_x_m, target_b_y_m)
    local desired_turn = angle_delta(npc14.heading_rad, to_b_14)
    local turn_limit = math.rad(12)
    assert.is_true(math.abs(desired_turn) > turn_limit)
    assert.is_near(desired_turn > 0 and turn_limit or -turn_limit,
      angle_delta(npc14.heading_rad, npc15.heading_rad), 1e-9)
    assert.is_true(
      math.abs(angle_delta(npc15.heading_rad, to_b_15))
        < math.abs(angle_delta(npc14.heading_rad, to_b_14)),
      "目标 A 被移除后应立即转向最近目标 B"
    )
    assert.is_not_nil(find_pickup(sim:snapshot(), target_b_id))
  end

  it("固定种子脚本化：当前目标被移除后在非决策拍立即重选最近目标", function()
    replace_target_on_side(1)
    replace_target_on_side(-1)
  end)

  local function prefer_legal_pickup(roll, kind)
    local rng = new_script_rng()
    local sim = Core.Simulation.new({ seed = FIXED_SEED, rng = rng })
    spawn_observer(sim, rng)
    step_to(sim, 5)

    local snapshot5 = sim:snapshot()
    local npc = assert(find_isolated_npc(snapshot5, 25, 25))
    local npc_id = npc.entity_id
    local predicted_x_m = npc.x_m + math.cos(npc.heading_rad) * BASE_STEP_M
    local predicted_y_m = npc.y_m + math.sin(npc.heading_rad) * BASE_STEP_M
    rng:push_int(830)
    rng:push_float(unit_for_natural_x(predicted_x_m))
    rng:push_float(unit_for_natural_y(predicted_y_m))
    assert.are.equal(6, sim:step())
    assert.are.equal(7, sim:step())
    local pickups = collect_events_of_type(sim:drain_events(), Protocol.EVENT_TYPES.PICKUP)
    assert.are.equal(1, #pickups)
    assert.are.equal(npc_id, pickups[1].entity_id)
    assert.are.equal(Protocol.SKILLS.FIRE_RING, pickups[1].pickup_kind)

    step_to(sim, 11)
    local npc11 = assert(find_snake(sim:snapshot(), npc_id))
    local gold_x_m = npc11.x_m + math.sin(npc11.heading_rad) * 3
    local gold_y_m = npc11.y_m - math.cos(npc11.heading_rad) * 3
    rng:push_int(901)
    rng:push_float(unit_for_natural_x(gold_x_m))
    rng:push_float(unit_for_natural_y(gold_y_m))
    step_to(sim, 12)
    local gold_id = nil
    for _, pickup in ipairs(sim:snapshot().pickups) do
      if math.abs(pickup.x_m - gold_x_m) < 1e-6
        and math.abs(pickup.y_m - gold_y_m) < 1e-6
      then
        gold_id = pickup.entity_id
        break
      end
    end
    assert.is_not_nil(gold_id)
    sim:drain_events()

    step_to(sim, 17)
    local npc17 = assert(find_snake(sim:snapshot(), npc_id))
    local food_angle_rad = npc17.heading_rad + math.pi / 2
    local food_x_m = npc17.x_m + math.cos(food_angle_rad) * 10
    local food_y_m = npc17.y_m + math.sin(food_angle_rad) * 10
    rng:push_int(roll)
    rng:push_float(unit_for_natural_x(food_x_m))
    rng:push_float(unit_for_natural_y(food_y_m))
    step_to(sim, 18)
    local food_id = nil
    for _, pickup in ipairs(sim:snapshot().pickups) do
      if math.abs(pickup.x_m - food_x_m) < 1e-6
        and math.abs(pickup.y_m - food_y_m) < 1e-6
      then
        food_id = pickup.entity_id
        break
      end
    end
    assert.is_not_nil(food_id)
    assert.are.equal(kind, assert(find_pickup(sim:snapshot(), food_id)).pickup_kind)
    sim:drain_events()

    step_to(sim, 23)
    local npc23 = assert(find_snake(sim:snapshot(), npc_id))
    assert.are.equal(Protocol.SKILLS.FIRE_RING, npc23.held_skill)
    assert.is_not_nil(find_pickup(sim:snapshot(), gold_id))
    assert.is_not_nil(find_pickup(sim:snapshot(), food_id))
    local gold_distance_m = math.sqrt(
      (gold_x_m - npc23.x_m) ^ 2 + (gold_y_m - npc23.y_m) ^ 2
    )
    local food_distance_m = math.sqrt(
      (food_x_m - npc23.x_m) ^ 2 + (food_y_m - npc23.y_m) ^ 2
    )
    assert.is_true(
      gold_distance_m < food_distance_m,
      "夹具需保证被屏蔽的技能道具更近"
    )

    assert.are.equal(24, sim:step())
    assert.is_true(is_decision_tick(24))
    local npc24 = assert(find_snake(sim:snapshot(), npc_id))
    local to_food_24 = direction_angle(npc24.x_m, npc24.y_m, food_x_m, food_y_m)
    local to_gold_24 = direction_angle(npc24.x_m, npc24.y_m, gold_x_m, gold_y_m)
    assert.is_true(angle_delta(npc24.heading_rad, to_food_24) > 0)
    assert.is_true(angle_delta(npc24.heading_rad, to_gold_24) < 0)
    assert.are.equal(25, sim:step())
    local npc25 = assert(find_snake(sim:snapshot(), npc_id))
    local to_food_25 = direction_angle(npc25.x_m, npc25.y_m, food_x_m, food_y_m)
    assert.is_true(
      math.abs(angle_delta(npc25.heading_rad, to_food_25))
        < math.abs(angle_delta(npc24.heading_rad, to_food_24)),
      "应改选并转向合法目标：" .. kind
    )
    assert.is_not_nil(find_pickup(sim:snapshot(), gold_id))
    assert.is_not_nil(find_pickup(sim:snapshot(), food_id))
    assert.are.equal(Protocol.SKILLS.FIRE_RING, npc25.held_skill)
  end

  it("固定种子脚本化：持有技能时跳过更近的 SkillPickup，改选合法目标", function()
    for _, row in ipairs({
      { FOOD1_ROLL, Protocol.PICKUP_KINDS.FOOD1 },
      { 550, Protocol.PICKUP_KINDS.FOOD3 },
      { 650, Protocol.PICKUP_KINDS.FOOD5 },
      { 700, Protocol.PICKUP_KINDS.SPEED_PICKUP },
      { 750, Protocol.PICKUP_KINDS.SIZE_PICKUP },
      { 800, Protocol.PICKUP_KINDS.MAGNET_PICKUP },
    }) do
      prefer_legal_pickup(row[1], row[2])
    end
  end)

  it("固定种子脚本化：其他 NPC 将敌方 DisguiseMine 当作可追逐目标", function()
    local function after_cast(roll)
      local rng = new_script_rng()
      local sim = Core.Simulation.new({ seed = FIXED_SEED, rng = rng })
      spawn_observer(sim, rng)
      step_to(sim, 5)
      local placer = assert(find_isolated_npc(sim:snapshot(), 20, 25))
      rng:push_int(roll)
      rng:push_float(unit_for_natural_x(placer.x_m + math.cos(placer.heading_rad) * BASE_STEP_M))
      rng:push_float(unit_for_natural_y(placer.y_m + math.sin(placer.heading_rad) * BASE_STEP_M))
      step_to(sim, 7)
      local pickups = collect_events_of_type(sim:drain_events(), Protocol.EVENT_TYPES.PICKUP)
      assert.are.equal(1, #pickups)
      assert.are.equal(placer.entity_id, pickups[1].entity_id)
      return sim, placer.entity_id
    end

    local sim, placer_id = after_cast(990)

    local snapshot7 = sim:snapshot()
    local mine = nil
    for _, placed in ipairs(snapshot7.placed) do
      if placed.kind == Protocol.PLACED_KINDS.DISGUISE_MINE
        and placed.owner_id == placer_id
      then
        mine = placed
        break
      end
    end
    assert.is_not_nil(mine, "应放置敌方 DisguiseMine")
    assert.are.equal(Protocol.PICKUP_KINDS.FOOD5, mine.disguise_as)

    local chaser = nil
    local best_boundary = -1
    for _, candidate in ipairs(snapshot7.snakes) do
      if candidate.kind == Protocol.ENTITY_KINDS.NPC
        and candidate.entity_id ~= placer_id
      then
        local distance_m = boundary_distance(candidate)
        if distance_m > best_boundary then
          best_boundary = distance_m
          chaser = candidate
        end
      end
    end
    assert.is_not_nil(chaser)
    local chaser_id = chaser.entity_id

    step_to(sim, 9)
    sim:drain_events()
    local chaser9 = assert(find_snake(sim:snapshot(), chaser_id))
    local to_mine_9 = direction_angle(chaser9.x_m, chaser9.y_m, mine.x_m, mine.y_m)
    assert.are.equal(10, sim:step())
    sim:drain_events()
    local chaser10 = assert(find_snake(sim:snapshot(), chaser_id))
    local to_mine_10 = direction_angle(chaser10.x_m, chaser10.y_m, mine.x_m, mine.y_m)
    assert.is_true(
      math.abs(angle_delta(chaser10.heading_rad, to_mine_10))
        < math.abs(angle_delta(chaser9.heading_rad, to_mine_9)),
      "NPC 应转向追逐敌方 DisguiseMine"
    )
    step_to(sim, 15)
    local owner = assert(find_snake(sim:snapshot(), placer_id))
    local control, control_id = after_cast(870)
    assert.are.equal(Protocol.PLACED_KINDS.AUTO_TURRET, control:snapshot().placed[1].kind)
    step_to(control, 15)
    local control_owner = assert(find_snake(control:snapshot(), control_id))
    assert.is_near(control_owner.heading_rad, owner.heading_rad, 1e-9, "放置者不应追逐自身地雷")
    assert.is_near(control_owner.x_m, owner.x_m, 1e-9)
    assert.is_near(control_owner.y_m, owner.y_m, 1e-9)
    local still_there = false
    for _, placed in ipairs(sim:snapshot().placed) do
      if placed.entity_id == mine.entity_id then
        still_there = true
        break
      end
    end
    assert.is_true(still_there)
  end)

  it("炮台受击的 NPC 不会在决策拍掉头追逐自己的冷却 Food10", function()
    local rng = new_script_rng()
    rng.int_default = 830
    local sim = Core.Simulation.new({ seed = FIXED_SEED, rng = rng })
    spawn_observer(sim, rng)
    step_to(sim, 5)
    local npc = assert(find_isolated_npc(sim:snapshot(), 25, 25))
    for _, feed in ipairs({ { tick = 6, roll = 830 }, { tick = 18, roll = 650 }, { tick = 24, roll = 650 } }) do
      step_to(sim, feed.tick - 1)
      local snake = assert(find_snake(sim:snapshot(), npc.entity_id))
      rng:push_int(feed.roll)
      rng:push_float(unit_for_natural_x(snake.x_m + math.cos(snake.heading_rad) * BASE_STEP_M))
      rng:push_float(unit_for_natural_y(snake.y_m + math.sin(snake.heading_rad) * BASE_STEP_M))
      step_to(sim, feed.tick + 1)
    end
    step_to(sim, 91)
    sim:drain_events()
    local before = assert(find_snake(sim:snapshot(), npc.entity_id))
    assert.are.equal(20, before.score)
    spawn_player_at(sim, rng, "turret_owner", 92, before.x_m + 7, before.y_m, math.pi)
    step_to(sim, 95)
    rng:push_int(870)
    rng:push_float(unit_for_natural_x(before.x_m + 7 - BASE_STEP_M * 5))
    rng:push_float(unit_for_natural_y(before.y_m))
    step_to(sim, 97)
    local turret_owner = assert(sim:snapshot("turret_owner").local_player)
    assert.are.equal(Protocol.SKILLS.AUTO_TURRET,
      assert(find_snake(sim:snapshot(), turret_owner.entity_id)).held_skill)
    assert.is_true(sim:submit("turret_owner", Protocol.new_message(Protocol.MESSAGE_TYPES.CAST_SKILL, 3, {
      request_id = "turret_owner:cast",
      skill = Protocol.SKILLS.AUTO_TURRET,
    }), 98))
    step_to(sim, 99)
    local snapshot = sim:snapshot()
    local victim = assert(find_snake(snapshot, npc.entity_id))
    assert.are.equal(10, victim.score)
    local drop
    for _, pickup in ipairs(snapshot.pickups) do
      if pickup.cooldown_entity_id == npc.entity_id then drop = pickup end
    end
    assert.is_not_nil(drop)
    assert.are.equal(Protocol.PICKUP_KINDS.FOOD10, drop.pickup_kind)
    assert.are.equal(29, drop.cooldown_ticks)
    local distance_m = math.sqrt((drop.x_m - victim.x_m)^2 + (drop.y_m - victim.y_m)^2)
    assert.is_near(7 / 3, distance_m, 1e-8)
    for _, pickup in ipairs(snapshot.pickups) do
      if pickup.entity_id ~= drop.entity_id then
        assert.is_true((pickup.x_m - victim.x_m)^2 + (pickup.y_m - victim.y_m)^2 > distance_m^2)
      end
    end
    assert.are.equal(100, sim:step())
    local after = assert(find_snake(sim:snapshot(), npc.entity_id))
    local to_drop = direction_angle(after.x_m, after.y_m, drop.x_m, drop.y_m)
    assert.is_near(math.pi, math.abs(angle_delta(after.heading_rad, to_drop)), 1e-8)
    assert.are.equal(28, assert(find_pickup(sim:snapshot(), drop.entity_id)).cooldown_ticks)
  end)
end)

describe("server.arena 公开门面：NPC AI 不做高级避蛇", function()
  it("固定种子脚本化：蛇身横在路径上时 NPC 仍保持直线追逐目标", function()
    local rng = new_script_rng()
    local sim = Core.Simulation.new({ seed = FIXED_SEED, rng = rng })
    spawn_observer(sim, rng)
    step_to(sim, 5)

    local snapshot5 = sim:snapshot()
    local npc = assert(find_isolated_npc(snapshot5, 20, 25))
    local npc_id = npc.entity_id
    local target_x_m = npc.x_m + math.cos(npc.heading_rad) * 15
    local target_y_m = npc.y_m + math.sin(npc.heading_rad) * 15
    rng:push_int(FOOD1_ROLL)
    rng:push_float(unit_for_natural_x(target_x_m))
    rng:push_float(unit_for_natural_y(target_y_m))
    assert.are.equal(6, sim:step())
    local target_id = nil
    for _, pickup in ipairs(sim:snapshot().pickups) do
      if math.abs(pickup.x_m - target_x_m) < 1e-6
        and math.abs(pickup.y_m - target_y_m) < 1e-6
      then
        target_id = pickup.entity_id
        break
      end
    end
    assert.is_not_nil(target_id)
    step_to(sim, 9)
    sim:drain_events()

    local previous_actor = assert(find_snake(sim:snapshot(), npc_id))
    local spawn_tick = nil
    for tick = 10, 50 do
      assert.are.equal(tick, sim:step())
      sim:drain_events()
      local snapshot = sim:snapshot()
      local actor = assert(find_snake(snapshot, npc_id))
      local to_target = direction_angle(actor.x_m, actor.y_m, target_x_m, target_y_m)
      local aligned = math.abs(angle_delta(actor.heading_rad, to_target)) < 0.05
      local stable = math.abs(angle_delta(
        previous_actor.heading_rad,
        actor.heading_rad
      )) < 1e-9
      local remaining_m = math.sqrt(
        (target_x_m - actor.x_m) ^ 2 + (target_y_m - actor.y_m) ^ 2
      )
      if aligned and stable and remaining_m > 6 then
        local forked_angle = actor.heading_rad + math.pi / 2
        local perp_x = math.cos(forked_angle)
        local perp_y = math.sin(forked_angle)
        local head_x_m = actor.x_m + math.cos(actor.heading_rad) * 6 + perp_x * 3
        local head_y_m = actor.y_m + math.sin(actor.heading_rad) * 6 + perp_y * 3
        local candidate_heading = math.atan(perp_y, perp_x)
        if is_safe_spawn_point(snapshot, head_x_m, head_y_m, candidate_heading, 5.01) then
          assert.is_true(sim:set_account_context("enemy", { permanent_levels = { SNAKE_BODY = 10 } }))
          spawn_player_at(
            sim,
            rng,
            "enemy",
            tick + 1,
            head_x_m,
            head_y_m,
            candidate_heading
          )
          spawn_tick = tick + 1
          break
        end
      end
      previous_actor = actor
    end
    assert.is_not_nil(spawn_tick, "应找到可横置敌方蛇身的直线路径")

    assert.are.equal(spawn_tick, sim:step())
    sim:drain_events()
    local spawn_snapshot = sim:snapshot()
    local actor_at_spawn = assert(find_snake(spawn_snapshot, npc_id))
    local enemy_at_spawn = nil
    for _, snake in ipairs(spawn_snapshot.snakes) do
      if snake.account_id == "enemy" then
        enemy_at_spawn = snake
        break
      end
    end
    assert.is_not_nil(enemy_at_spawn)
    assert.are.equal(11, #enemy_at_spawn.segments)

    local path_dir_x = math.cos(actor_at_spawn.heading_rad)
    local path_dir_y = math.sin(actor_at_spawn.heading_rad)
    local body_crosses_path = false
    for _, segment in ipairs(enemy_at_spawn.segments) do
      local dx_m = segment.x_m - actor_at_spawn.x_m
      local dy_m = segment.y_m - actor_at_spawn.y_m
      local forward_m = dx_m * path_dir_x + dy_m * path_dir_y
      local lateral_m = dy_m * path_dir_x - dx_m * path_dir_y
      if forward_m > 0 and math.abs(lateral_m) <= 0.5 then
        body_crosses_path = true
        break
      end
    end
    assert.is_true(body_crosses_path, "敌方蛇身应横跨 NPC 直线路径")

    local heading_at_spawn = actor_at_spawn.heading_rad
    local previous_heading = heading_at_spawn
    for step_index = 1, 8 do
      local expected_tick = spawn_tick + step_index
      assert.are.equal(expected_tick, sim:step())
      sim:drain_events()
      local snapshot = sim:snapshot()
      local actor = assert(find_snake(snapshot, npc_id))
      local to_target = direction_angle(actor.x_m, actor.y_m, target_x_m, target_y_m)
      assert.is_true(
        math.abs(angle_delta(actor.heading_rad, to_target)) < 0.06,
        "NPC 不应为蛇身绕障偏航"
      )
      assert.is_true(
        math.abs(angle_delta(previous_heading, actor.heading_rad)) < 1e-9,
        "无避蛇逻辑时航向应保持直线"
      )
      previous_heading = actor.heading_rad
    end
    assert.is_not_nil(find_pickup(sim:snapshot(), target_id))
  end)
end)

describe("server.arena 公开门面：NPC AI 拾取即用技能", function()
  local immediate_skills = {
    { skill = Protocol.SKILLS.GOLDEN_BELL, roll = 901, buff = "golden_bell_ticks" },
    { skill = Protocol.SKILLS.VACUUM, roll = 921, buff = "vacuum_ticks" },
    { skill = Protocol.SKILLS.SPEED_BOOTS, roll = 941, buff = "speed_boots_ticks" },
    { skill = Protocol.SKILLS.GIANTIZE, roll = 961, buff = "giantize_ticks" },
    { skill = Protocol.SKILLS.AUTO_TURRET, roll = 870, placed = Protocol.PLACED_KINDS.AUTO_TURRET },
    { skill = Protocol.SKILLS.DISGUISE_MINE, roll = 990, placed = Protocol.PLACED_KINDS.DISGUISE_MINE },
  }

  for _, case in ipairs(immediate_skills) do
    it("拾取 " .. case.skill .. " 当 tick 立即释放并消耗头顶技能", function()
      local rng = new_script_rng()
      local sim = Core.Simulation.new({ seed = FIXED_SEED, rng = rng })
      spawn_observer(sim, rng)
      step_to(sim, 5)

      local snapshot5 = sim:snapshot()
      local npc = assert(find_isolated_npc(snapshot5, 6, 15))
      local predicted_x_m = npc.x_m + math.cos(npc.heading_rad) * BASE_STEP_M
      local predicted_y_m = npc.y_m + math.sin(npc.heading_rad) * BASE_STEP_M

      rng:push_int(case.roll)
      rng:push_float(unit_for_natural_x(predicted_x_m))
      rng:push_float(unit_for_natural_y(predicted_y_m))
      assert.are.equal(6, sim:step())
      local spawned_pickup = nil
      for _, pickup in ipairs(sim:snapshot().pickups) do
        if math.abs(pickup.x_m - predicted_x_m) < 1e-6
          and math.abs(pickup.y_m - predicted_y_m) < 1e-6
        then
          spawned_pickup = pickup
          break
        end
      end
      assert.is_not_nil(spawned_pickup)
      assert.are.equal(case.skill, spawned_pickup.pickup_kind)

      assert.are.equal(7, sim:step())
      local events = sim:drain_events()
      local pickups = collect_events_of_type(events, Protocol.EVENT_TYPES.PICKUP)
      assert.are.equal(1, #pickups)
      assert.are.equal(npc.entity_id, pickups[1].entity_id)
      assert.are.equal(spawned_pickup.entity_id, pickups[1].pickup_id)
      local casts = collect_events_of_type(events, Protocol.EVENT_TYPES.SKILL_CAST)
      assert.are.equal(1, #casts)
      assert.are.equal(npc.entity_id, casts[1].entity_id)
      assert.are.equal(case.skill, casts[1].skill)
      assert.are.equal(7, casts[1].tick)

      local snapshot7 = sim:snapshot()
      local actor = assert(find_snake(snapshot7, npc.entity_id))
      assert.is_nil(actor.held_skill)
      if case.buff ~= nil then
        local full_ticks = Config.SKILLS[case.skill].DURATION_S * TICK_RATE
        assert.are.equal(full_ticks, actor.buffs[case.buff])
        assert.are.same({}, snapshot7.placed)
      else
        assert.are.equal(1, #snapshot7.placed)
        assert.are.equal(case.placed, snapshot7.placed[1].kind)
        assert.are.equal(npc.entity_id, snapshot7.placed[1].owner_id)
        if case.skill == Protocol.SKILLS.DISGUISE_MINE then
          assert.are.equal(Protocol.PICKUP_KINDS.FOOD5, snapshot7.placed[1].disguise_as)
        end
      end
    end)
  end
end)

describe("server.arena 公开门面：NPC 攻击技能决策拍几何边界", function()
  local function polar(distance_m, angle_deg)
    local angle_rad = math.rad(angle_deg)
    return distance_m * math.cos(angle_rad), distance_m * math.sin(angle_rad)
  end

  local function prepare_boundary(group)
    local rng = new_script_rng()
    rng.int_default = 830
    local sim = Core.Simulation.new({ seed = group.seed or FIXED_SEED, rng = rng })
    spawn_observer(sim, rng)
    step_to(sim, 5)
    local npc = assert(find_isolated_npc(sim:snapshot(), 25, 25))
    rng:push_int(group.roll)
    rng:push_float(unit_for_natural_x(npc.x_m + math.cos(npc.heading_rad) * BASE_STEP_M))
    rng:push_float(unit_for_natural_y(npc.y_m + math.sin(npc.heading_rad) * BASE_STEP_M))
    step_to(sim, 7)
    return sim, rng, npc
  end

  local function run_boundary(group, label, forward_m, lateral_m, expected, options)
    options = options or {}
    local sim, rng, npc = prepare_boundary(group)
    step_to(sim, 17)
    local actor = assert(find_snake(sim:snapshot(), npc.entity_id))
    assert.are.equal(group.skill, actor.held_skill, label)
    local dir_x, dir_y = math.cos(actor.heading_rad), math.sin(actor.heading_rad)
    local at_x = actor.x_m + dir_x * BASE_STEP_M * 7
    local at_y = actor.y_m + dir_y * BASE_STEP_M * 7
    local target_x = at_x + dir_x * forward_m - dir_y * lateral_m
    local target_y = at_y + dir_y * forward_m + dir_x * lateral_m
    local heading = actor.heading_rad + (options.heading_offset or 0)
    local moves = options.moves or 0
    if 24 - moves <= 17 then sim, rng = prepare_boundary(group) end
    if options.body then
      assert.is_true(sim:set_account_context("target", { permanent_levels = { SNAKE_BODY = 10 } }))
    end
    step_to(sim, 23 - moves)
    sim:drain_events()
    spawn_player_at(sim, rng, "target", 24 - moves,
      target_x - math.cos(heading) * BASE_STEP_M * moves,
      target_y - math.sin(heading) * BASE_STEP_M * moves, heading)
    step_to(sim, 23)
    for _, event in ipairs(collect_events_of_type(sim:drain_events(), Protocol.EVENT_TYPES.SKILL_CAST)) do
      assert.are_not.equal(npc.entity_id, event.entity_id, label)
    end
    assert.are.equal(24, sim:step())
    local snapshot = sim:snapshot()
    local caster = assert(find_snake(snapshot, npc.entity_id))
    local target = assert(sim:snapshot("target").local_player)
    local enemy = assert(find_snake(snapshot, target.entity_id))
    assert.is_near(at_x, caster.x_m, 1e-8, label)
    assert.is_near(at_y, caster.y_m, 1e-8, label)
    assert.is_near(0, angle_delta(actor.heading_rad, caster.heading_rad), 1e-8, label)
    assert.is_near(target_x, enemy.x_m, 1e-8, label)
    assert.is_near(target_y, enemy.y_m, 1e-8, label)
    if options.body then
      assert.are.equal(11, #enemy.segments, label)
      local tail = enemy.segments[#enemy.segments]
      assert.is_true((tail.x_m - at_x) * dir_x + (tail.y_m - at_y) * dir_y < options.body, label)
    end
    local matched = false
    for _, event in ipairs(collect_events_of_type(sim:drain_events(), Protocol.EVENT_TYPES.SKILL_CAST)) do
      if event.entity_id == npc.entity_id then
        assert.are.equal(group.skill, event.skill, label)
        assert.are.equal(24, event.tick, label)
        matched = true
      end
    end
    assert.are.equal(expected, matched, label)
    if expected then
      assert.is_nil(caster.held_skill, label)
    else
      assert.are.equal(group.skill, caster.held_skill, label)
    end
  end

  for _, group in ipairs({
    { skill = Protocol.SKILLS.INK_BOMB, roll = 810, seed = 20261229,
      near = 15, far = 25, angle = 30, center = 20 },
    { skill = Protocol.SKILLS.MUD_SWAMP, roll = 850,
      near = 5, far = 15, angle = 45, center = 10 },
  }) do
    it(group.skill .. " 扇形内外长宽边界由决策拍施放验证", function()
      for _, row in ipairs({
        { group.near, 0, true, { heading_offset = math.pi } },
        { group.far, 0, true },
        { group.near - 0.05, 0, false, { heading_offset = math.pi, moves = 3 } },
        { group.far + 0.05, 0, false },
        { group.center, group.angle, true },
        { group.center, -group.angle, true },
        { group.center, group.angle + 0.5, false },
        { group.center, -group.angle - 0.5, false },
        { group.center, 150, false },
      }) do
        local forward_m, lateral_m = polar(row[1], row[2])
        run_boundary(group, row[1] .. " m / " .. row[2] .. "°", forward_m, lateral_m, row[3], row[4])
      end
      local body_group = { skill = group.skill, roll = group.roll, seed = 20261229 }
      run_boundary(body_group, "仅蛇身进入扇形", group.far + 1, 0, false, { body = group.far })
    end)
  end

  it("FireRing 只识别 5 m 闭圆内的敌方蛇头", function()
    local group = { skill = Protocol.SKILLS.FIRE_RING, roll = 830 }
    run_boundary(group, "正前方 5 m", 5, 0, true, { heading_offset = math.pi })
    run_boundary(group, "侧方 5 m", 3, 4, true, { heading_offset = math.pi, moves = 3 })
    run_boundary(group, "圈外 5.05 m", 5.05, 0, false, { heading_offset = math.pi })
    run_boundary(group, "仅蛇身入圈", 6, 0, false, { body = 5 })
  end)

  it("Scalpel 识别闭矩形两侧边界与单独入界的敌方蛇身", function()
    local group = { skill = Protocol.SKILLS.SCALPEL, roll = 890 }
    for _, sign in ipairs({ -1, 1 }) do
      run_boundary(group, "端点与侧边 " .. sign, 10, sign, true)
      run_boundary(group, "侧边外 " .. sign, 10, sign * 1.05, false)
    end
    run_boundary(group, "仅蛇身入界", 11.5, 0, true, { body = 10 })
    run_boundary(group, "蛇头蛇身均在侧边外", 11.5, 1.05, false, { body = 10 })
    run_boundary(group, "矩形后端闭边界", 0, 1, true, { heading_offset = -math.pi / 2, moves = 15 })
    run_boundary(group, "矩形后端外", -0.05, 1, false, { heading_offset = -math.pi / 2, moves = 15 })
    run_boundary(group, "矩形前端外", 10.05, 0, false, { heading_offset = math.pi })
  end)
end)

