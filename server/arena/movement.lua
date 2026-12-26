-- 蛇头按固定步长持续推进，蛇身节按当前间距跟随。
local Kernel = require("common.arena_rules.api")
local Attributes = require("server.arena.attributes")
local Collision = require("server.arena.collision")
local MudSwamp = require("server.arena.mud_swamp")

local Config = Kernel.Config
local TICK_RATE = Config.TICK_RATE
local TWO_PI = math.pi * 2
local MAX_TURN_RAD_PER_TICK = math.rad(Config.MOVEMENT.TURN_RATE_DEG_PER_S) / TICK_RATE
local HALF_WIDTH_M = Config.ARENA.WIDTH_M / 2
local HALF_HEIGHT_M = Config.ARENA.HEIGHT_M / 2
local CONTACT_EPSILON_M = 1e-9
local DIRECTION_EPSILON = 1e-10
local WALL_RETURN_LOOKAHEAD_TICKS = 2
local PATH_INITIAL_CAPACITY = 128

local Movement = {}

local function is_finite_number(value)
  return type(value) == "number"
    and value == value
    and value ~= math.huge
    and value ~= -math.huge
end

local function normalize_angle(rad)
  local normalized = rad % TWO_PI
  if normalized > math.pi then
    normalized = normalized - TWO_PI
  end
  return normalized
end

---@param snake table
---@param tick integer?
---@return number
function Movement.effective_speed_mps(snake, tick)
  return Attributes.speed_mps(snake, tick)
end

local function effective_spacing_m(snake, tick)
  return Attributes.follow_spacing_m(snake, tick)
end

local function ring_index(start, capacity, offset)
  return ((start - 1 + offset) % capacity) + 1
end

local function ensure_path_capacity(snake, needed)
  local capacity = snake.path_capacity
  if capacity >= needed then
    return
  end
  local new_capacity = capacity
  if new_capacity < PATH_INITIAL_CAPACITY then
    new_capacity = PATH_INITIAL_CAPACITY
  end
  while new_capacity < needed do
    new_capacity = new_capacity * 2
  end
  local new_x = {}
  local new_y = {}
  for i = 1, new_capacity do
    new_x[i] = 0
    new_y[i] = 0
  end
  local old_x = snake.path_x_m
  local old_y = snake.path_y_m
  local count = snake.path_count
  local start = snake.path_start
  if old_x ~= nil and old_y ~= nil and count > 0 and capacity > 0 then
    for offset = 0, count - 1 do
      local old_index = ring_index(start, capacity, offset)
      new_x[offset + 1] = old_x[old_index]
      new_y[offset + 1] = old_y[old_index]
    end
  end
  snake.path_x_m = new_x
  snake.path_y_m = new_y
  snake.path_capacity = new_capacity
  snake.path_start = 1
end

local function append_path_point(snake, x_m, y_m)
  local count = snake.path_count
  local capacity = snake.path_capacity
  if count <= 0 then
    ensure_path_capacity(snake, 1)
    snake.path_start = 1
    snake.path_x_m[1] = x_m
    snake.path_y_m[1] = y_m
    snake.path_count = 1
    snake.path_total_length_m = 0
    return
  end
  local newest_slot = ring_index(snake.path_start, capacity, count - 1)
  local dx = x_m - snake.path_x_m[newest_slot]
  local dy = y_m - snake.path_y_m[newest_slot]
  local segment_length_m = math.sqrt(dx * dx + dy * dy)
  if segment_length_m <= 0 then
    return
  end
  if count >= capacity then
    ensure_path_capacity(snake, count + 1)
    capacity = snake.path_capacity
  end
  local slot = ring_index(snake.path_start, capacity, count)
  snake.path_x_m[slot] = x_m
  snake.path_y_m[slot] = y_m
  snake.path_count = count + 1
  snake.path_total_length_m = snake.path_total_length_m + segment_length_m
end

local function trim_path(snake, spacing_m)
  local max_keep_m = (snake.segment_count + 1) * spacing_m
  local count = snake.path_count
  local capacity = snake.path_capacity
  local start = snake.path_start
  while count >= 2 do
    local second = (start % capacity) + 1
    local dx = snake.path_x_m[second] - snake.path_x_m[start]
    local dy = snake.path_y_m[second] - snake.path_y_m[start]
    local first_length_m = math.sqrt(dx * dx + dy * dy)
    if snake.path_total_length_m - first_length_m < max_keep_m then
      break
    end
    snake.path_total_length_m = snake.path_total_length_m - first_length_m
    start = second
    count = count - 1
  end
  snake.path_start = start
  snake.path_count = count
end

local function update_segments_from_path(snake, spacing_m)
  local segment_count = snake.segment_count
  local segment_x_m = snake.segment_x_m
  local segment_y_m = snake.segment_y_m
  if segment_count <= 0 or segment_x_m == nil or segment_y_m == nil then
    return
  end
  local capacity = snake.path_capacity
  local start = snake.path_start
  local count = snake.path_count
  if count <= 0 then
    return
  end
  local newest_offset = count - 1
  local cur_slot = ring_index(start, capacity, newest_offset)
  local cur_x = snake.path_x_m[cur_slot]
  local cur_y = snake.path_y_m[cur_slot]
  if count == 1 then
    for segment_index = 1, segment_count do
      segment_x_m[segment_index] = cur_x
      segment_y_m[segment_index] = cur_y
    end
    return
  end

  local target_distance_m = spacing_m
  local travelled_m = 0.0
  local segment_index = 1
  for offset = newest_offset - 1, 0, -1 do
    local next_slot = ring_index(start, capacity, offset)
    local next_x = snake.path_x_m[next_slot]
    local next_y = snake.path_y_m[next_slot]
    local dx = next_x - cur_x
    local dy = next_y - cur_y
    local segment_length_m = math.sqrt(dx * dx + dy * dy)
    if segment_length_m > 0 then
      while segment_index <= segment_count
        and travelled_m + segment_length_m >= target_distance_m
      do
        local ratio = (target_distance_m - travelled_m) / segment_length_m
        segment_x_m[segment_index] = cur_x + dx * ratio
        segment_y_m[segment_index] = cur_y + dy * ratio
        segment_index = segment_index + 1
        target_distance_m = target_distance_m + spacing_m
      end
      travelled_m = travelled_m + segment_length_m
    end
    cur_x = next_x
    cur_y = next_y
    if segment_index > segment_count then
      return
    end
  end
  while segment_index <= segment_count do
    segment_x_m[segment_index] = cur_x
    segment_y_m[segment_index] = cur_y
    segment_index = segment_index + 1
  end
end

local function constrain_head(snake, limit_x, limit_y)
  local x = math.max(-limit_x, math.min(limit_x, snake.x_m))
  local y = math.max(-limit_y, math.min(limit_y, snake.y_m))
  if x ~= snake.x_m or y ~= snake.y_m then
    snake.x_m, snake.y_m = x, y
    append_path_point(snake, x, y)
  end
end

---@param snake table
---@param spacing_m number?
---@param tick integer?
function Movement.sync_segments(snake, spacing_m, tick)
  local radius_m = Collision.effective_radius_m(snake, tick)
  constrain_head(snake, HALF_WIDTH_M - radius_m, HALF_HEIGHT_M - radius_m)
  spacing_m = spacing_m or effective_spacing_m(snake, tick)
  update_segments_from_path(snake, spacing_m)
end

---@param state SimulationState
---@param snake table
function Movement.reset(state, snake)
  if snake == nil then
    return
  end
  snake.spawn_tick = state.tick
  snake.wall_turn_sign = 0
  snake.leaving_corner = false
  snake.has_direction_input = false
  snake.release_after_move = false
  snake.last_direction_input_tick = nil
  snake.target_heading_rad = snake.heading_rad

  local spacing_m = effective_spacing_m(snake, state.tick)
  local segment_count = snake.segment_count or 0
  local tail_distance_m = spacing_m * (segment_count + 1)
  ensure_path_capacity(snake, 2)
  snake.path_start = 1
  snake.path_count = 2
  local dir_x = math.cos(snake.heading_rad)
  local dir_y = math.sin(snake.heading_rad)
  snake.path_x_m[1] = snake.x_m - dir_x * tail_distance_m
  snake.path_y_m[1] = snake.y_m - dir_y * tail_distance_m
  snake.path_x_m[2] = snake.x_m
  snake.path_y_m[2] = snake.y_m
  snake.path_total_length_m = tail_distance_m
end

---@param snake table
---@param direction_x any
---@param direction_y any
---@param tick integer?
function Movement.set_direction_input(snake, direction_x, direction_y, tick)
  if snake == nil then
    return
  end
  if not is_finite_number(direction_x) or not is_finite_number(direction_y) then
    return
  end
  if direction_x == 0 and direction_y == 0 then
    if tick ~= nil and snake.has_direction_input and snake.last_direction_input_tick == tick then
      snake.release_after_move = true
    else
      snake.has_direction_input = false
      snake.wall_turn_sign = 0
      snake.leaving_corner = false
      snake.release_after_move = false
      snake.last_direction_input_tick = nil
      snake.target_heading_rad = snake.heading_rad
    end
    return
  end
  snake.has_direction_input = true
  snake.release_after_move = false
  snake.last_direction_input_tick = tick
  snake.target_heading_rad = math.atan(direction_y, direction_x)
end

local function direction_components(angle)
  local dx = math.abs(angle) == math.pi / 2 and 0 or math.cos(angle)
  local dy = angle % math.pi == 0 and 0 or math.sin(angle)
  return dx, dy
end

local function distance_to_edge(position_m, direction, limit_m)
  if direction > 0 then
    return (limit_m - position_m) / direction, 1
  elseif direction < 0 then
    return (-limit_m - position_m) / direction, -1
  end
  return math.huge, 0
end

local function turn_towards(heading, target)
  local delta = normalize_angle(target - heading)
  if delta > MAX_TURN_RAD_PER_TICK then
    return normalize_angle(heading + MAX_TURN_RAD_PER_TICK)
  elseif delta < -MAX_TURN_RAD_PER_TICK then
    return normalize_angle(heading - MAX_TURN_RAD_PER_TICK)
  end
  return normalize_angle(target)
end

local function follow_wall_turn(snake, limit_x, limit_y, step_m, input_x, input_y)
  local sign = snake.wall_turn_sign
  local tangent = snake.wall_tangent_rad
  local tx, ty = direction_components(tangent)
  local nx, ny = -sign * ty, sign * tx
  if input_x * nx + input_y * ny < 0 or input_x * tx + input_y * ty < -DIRECTION_EPSILON then
    snake.wall_turn_sign = 0
    return turn_towards(snake.heading_rad, snake.target_heading_rad)
  end

  if normalize_angle(tangent - snake.heading_rad) * sign > DIRECTION_EPSILON then
    return turn_towards(snake.heading_rad, tangent)
  end
  -- 瞄准墙上前方两拍的位置，临近内缘时保留一拍转角，避免渐近而永不触边。
  local gap_m = nx ~= 0 and limit_x - nx * snake.x_m or limit_y - ny * snake.y_m
  local approach = math.max(MAX_TURN_RAD_PER_TICK, math.atan(gap_m, step_m * WALL_RETURN_LOOKAHEAD_TICKS))
  return turn_towards(snake.heading_rad, tangent + sign * approach)
end

local function steer(snake, limit_x, limit_y, step_m)
  local heading = snake.heading_rad
  if not snake.has_direction_input then
    return heading
  end
  local target = snake.target_heading_rad
  local vertical = math.abs(snake.x_m) == limit_x and math.abs(heading) == math.pi / 2
  local horizontal = math.abs(snake.y_m) == limit_y and heading % math.pi == 0
  if snake.wall_turn_sign ~= 0 then
    return follow_wall_turn(snake, limit_x, limit_y, step_m, direction_components(target))
  end
  if vertical or horizontal then
    local dx, dy = direction_components(target)
    local outward = vertical and dx * snake.x_m or dy * snake.y_m
    if outward >= 0 then
      local tangent = vertical and dy or dx
      local forward = vertical and math.sin(heading) or math.cos(heading)
      local along = tangent * forward
      if along > DIRECTION_EPSILON then
        snake.leaving_corner = false
      end
      if snake.leaving_corner or outward == 0 or along >= -DIRECTION_EPSILON then
        return heading
      end
      -- 两条反向切线相差恰好半圈，首拍必须选经过场内的一侧。
      local cross = vertical and forward * snake.x_m or -forward * snake.y_m
      snake.wall_turn_sign = cross > 0 and 1 or -1
      snake.wall_tangent_rad = normalize_angle(heading + math.pi)
      return normalize_angle(heading + snake.wall_turn_sign * MAX_TURN_RAD_PER_TICK)
    end
  end
  snake.leaving_corner = false
  return turn_towards(heading, target)
end

local function advance(snake, tick, remaining_m)
  local radius_m = Collision.effective_radius_m(snake, tick)
  local limit_x = HALF_WIDTH_M - radius_m
  local limit_y = HALF_HEIGHT_M - radius_m
  constrain_head(snake, limit_x, limit_y)
  snake.heading_rad = steer(snake, limit_x, limit_y, remaining_m)
  local x, y = snake.x_m, snake.y_m
  local dx, dy = direction_components(snake.heading_rad)
  while true do
    local to_x, side_x = distance_to_edge(x, dx, limit_x)
    local to_y, side_y = distance_to_edge(y, dy, limit_y)
    local travel_m = math.min(to_x, to_y)
    if travel_m > remaining_m + CONTACT_EPSILON_M then
      break
    end
    if math.abs(to_x - to_y) <= CONTACT_EPSILON_M then
      x, y = side_x * limit_x, side_y * limit_y
      dx, dy = 0, -side_y
    elseif to_x < to_y then
      x, y = side_x * limit_x, y + dy * to_x
      dx, dy = 0, math.abs(dy) > DIRECTION_EPSILON and side_y or -side_x
      if dy * y >= limit_y - CONTACT_EPSILON_M then
        dy = -dy
      end
    else
      x, y = x + dx * to_y, side_y * limit_y
      dx, dy = math.abs(dx) > DIRECTION_EPSILON and side_x or side_y, 0
      if dx * x >= limit_x - CONTACT_EPSILON_M then
        dx = -dx
      end
    end
    snake.leaving_corner = false
    snake.wall_turn_sign = 0
    if snake.has_direction_input and math.abs(x) >= limit_x - CONTACT_EPSILON_M
      and math.abs(y) >= limit_y - CONTACT_EPSILON_M
    then
      local input_x, input_y = direction_components(snake.target_heading_rad)
      snake.leaving_corner = input_x * x >= 0 and input_y * y >= 0
    end
    remaining_m = math.max(0, remaining_m - travel_m)
    append_path_point(snake, x, y)
    snake.heading_rad = math.atan(dy, dx)
  end
  snake.x_m = x + dx * remaining_m
  snake.y_m = y + dy * remaining_m
end

local function step_snake(snake, tick)
  local step_m = Movement.effective_speed_mps(snake, tick) / TICK_RATE
  advance(snake, tick, step_m)

  local spacing_m = effective_spacing_m(snake, tick)
  append_path_point(snake, snake.x_m, snake.y_m)
  trim_path(snake, spacing_m)
  update_segments_from_path(snake, spacing_m)
  if snake.release_after_move then
    snake.has_direction_input = false
    snake.release_after_move = false
    snake.leaving_corner = false
    snake.wall_turn_sign = 0
    snake.last_direction_input_tick = nil
    snake.target_heading_rad = snake.heading_rad
  end
end

---@param state SimulationState
function Movement.step(state)
  MudSwamp.update_slowed(state)
  local tick = state.tick
  for i = 1, state.snake_capacity do
    local snake = state.snakes[i]
    if snake ~= nil and snake.in_use and tick > snake.spawn_tick then
      step_snake(snake, tick)
    end
  end
end

return Movement
