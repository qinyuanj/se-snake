-- 吸附、拾取与 Food 积分成长结算。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Movement = require("server.arena.movement")
local Events = require("server.arena.events")
local Attributes = require("server.arena.attributes")
local Collision = require("server.arena.collision")
local Skills = require("server.arena.skills")
local DropPool = require("server.arena.drop_pool")
local SpatialGrid = require("server.arena.spatial_grid")

local Config = Kernel.Config
local Formulas = Kernel.Formulas
local FORWARD_ARC_COS = math.cos(math.rad(Config.ABSORPTION.FORWARD_ARC_DEG / 2))
local MAX_HEAD_RADIUS_M = Config.ATTRIBUTES.SIZE.TEMP_MAX_DIAMETER_M / 2
local MAX_MAGNET_RADIUS_M = Config.ATTRIBUTES.MAGNET.TEMP_MAX_RADIUS_M
local GRID_COLS = SpatialGrid.GRID_COLS
-- 半圆边界取闭区间，容忍 90° 三角函数在浮点运算下的微小误差。
local ARC_BOUNDARY_EPSILON_M = 1e-9

local Absorption = {}

local function is_active_snake(snake)
  return snake ~= nil and snake.in_use
end

---@param snake table?
---@param pickup table?
---@return boolean
local function can_absorb(snake, pickup)
  if snake == nil or pickup == nil then
    return false
  end
  if DropPool.is_in_cooldown(pickup, snake.entity_id) then
    return false
  end
  local pickup_kind = pickup.pickup_kind
  if pickup_kind == nil then
    pickup_kind = pickup.kind
  end
  if type(pickup_kind) ~= "string" then
    return false
  end
  if Config.FOOD[pickup_kind] ~= nil or Config.STAT_PICKUPS[pickup_kind] ~= nil then
    return true
  end
  return Skills.is_skill(pickup_kind) and snake.held_skill == nil
end

---@param snake table?
---@param tick integer?
---@return number
local function effective_radius_m(snake, tick)
  if snake == nil then
    return 0
  end
  return Attributes.magnet_radius_m(snake, tick)
end

---@param snake table
---@param target_x_m number
---@param target_y_m number
---@param radius_m number
---@return boolean
local function is_in_forward_semicircle(snake, target_x_m, target_y_m, radius_m)
  if snake == nil or radius_m <= 0 then
    return false
  end
  local dx_m = target_x_m - snake.x_m
  local dy_m = target_y_m - snake.y_m
  local distance_sq = dx_m * dx_m + dy_m * dy_m
  if distance_sq > radius_m * radius_m then
    return false
  end
  local distance_m = math.sqrt(distance_sq)
  local forward_dot = dx_m * math.cos(snake.heading_rad) + dy_m * math.sin(snake.heading_rad)
  return forward_dot + ARC_BOUNDARY_EPSILON_M >= distance_m * FORWARD_ARC_COS
end

---@param snake table
---@param tick integer?
---@return number
local function attraction_speed_mps(snake, tick)
  return Formulas.absorptionSpeedMps(Attributes.speed_mps(snake, tick))
end

---@param snake table
---@param pickup_x_m number
---@param pickup_y_m number
---@param tick integer?
---@return number, number, boolean
local function advance_absorbed_pickup(snake, pickup_x_m, pickup_y_m, tick)
  if snake == nil then
    return pickup_x_m, pickup_y_m, false
  end
  local dx_m = snake.x_m - pickup_x_m
  local dy_m = snake.y_m - pickup_y_m
  local distance_m = math.sqrt(dx_m * dx_m + dy_m * dy_m)
  local contact_radius_m = Collision.effective_radius_m(snake, tick)
  local step_m = attraction_speed_mps(snake, tick) / Config.TICK_RATE
  if distance_m <= step_m + contact_radius_m then
    return snake.x_m, snake.y_m, true
  end
  local ratio = step_m / distance_m
  return pickup_x_m + dx_m * ratio, pickup_y_m + dy_m * ratio, false
end

local function apply_pickup(snake, pickup_kind, tick)
  local stat_pickup_count = Attributes.apply_stat_pickup(snake, pickup_kind)
  if stat_pickup_count ~= nil then
    if Config.STAT_PICKUPS[pickup_kind].ATTRIBUTE == "SIZE" then
      Movement.sync_segments(snake, nil, tick)
    end
    return 0, stat_pickup_count
  end
  if Skills.pickup(snake, pickup_kind) then
    return 0, nil
  end
  local food = Config.FOOD[pickup_kind]
  if food == nil then
    return 0, nil
  end
  local score_delta = food.SCORE
  snake.score = Formulas.clampLiveScore(snake.score + score_delta)
  local segment_count = Formulas.segmentsFromScore(snake.score)
  snake.segment_count = segment_count
  if snake.segment_x_m == nil or snake.segment_y_m == nil then
    snake.segment_x_m = snake.segment_x_m or {}
    snake.segment_y_m = snake.segment_y_m or {}
  end
  Movement.sync_segments(snake, nil, tick)
  return score_delta, nil
end

local function pick_pickup(state, events, snake, pickup)
  local pickup_id = pickup.entity_id
  local pickup_kind = pickup.pickup_kind
  local x_m = pickup.x_m
  local y_m = pickup.y_m
  if not state.pickups:remove(pickup_id) then
    return false
  end
  local score_delta, stat_pickup_count = apply_pickup(snake, pickup_kind, state.tick)
  if events ~= nil then
    local event = Events.push(events, Protocol.EVENT_TYPES.PICKUP, state.tick)
    if event ~= nil then
      event.entity_id = snake.entity_id
      event.pickup_id = pickup_id
      event.pickup_kind = pickup_kind
      event.x_m = x_m
      event.y_m = y_m
      event.score_delta = score_delta
      event.stat_pickup_count = stat_pickup_count
    end
  end
  return true
end

local function step_direct_collision(state, events, grid)
  local pickups = state.pickups
  local snakes = state.snakes
  local head_head = grid.head_head
  local head_next = grid.head_next
  for pickup_index = 1, pickups.capacity do
    local pickup = pickups.slots[pickup_index]
    if pickup ~= nil and pickup.in_use then
      local best_slot = 0
      local best_snake = nil
      local min_column, max_column, min_row, max_row = SpatialGrid.cell_range(
        pickup.x_m,
        pickup.y_m,
        MAX_HEAD_RADIUS_M
      )
      for row = min_row, max_row do
        local row_offset = (row - 1) * GRID_COLS
        for column = min_column, max_column do
          local snake_slot = head_head[row_offset + column]
          while snake_slot ~= 0 do
            if best_slot == 0 or snake_slot < best_slot then
              local snake = snakes[snake_slot]
              if is_active_snake(snake) then
                local dx_m = pickup.x_m - snake.x_m
                local dy_m = pickup.y_m - snake.y_m
                local contact_radius_m = Collision.effective_radius_m(snake, state.tick)
                if dx_m * dx_m + dy_m * dy_m <= contact_radius_m * contact_radius_m
                  and not DropPool.is_in_cooldown(pickup, snake.entity_id)
                then
                  best_slot = snake_slot
                  best_snake = snake
                end
              end
            end
            snake_slot = head_next[snake_slot]
          end
        end
      end
      if best_snake ~= nil then
        pick_pickup(state, events, best_snake, pickup)
      end
    end
  end
end

local function find_snake_by_entity_id(state, entity_id)
  for snake_index = 1, state.snake_capacity do
    local snake = state.snakes[snake_index]
    if snake ~= nil and snake.in_use and snake.entity_id == entity_id then
      return snake
    end
  end
  return nil
end

local function has_any_magnet(state, tick)
  local snakes = state.snakes
  for snake_index = 1, state.snake_capacity do
    local snake = snakes[snake_index]
    if is_active_snake(snake) and effective_radius_m(snake, tick) > 0 then
      return true
    end
  end
  return false
end

local function find_absorbing_snake(state, pickup, grid, has_magnet, tick)
  local owner_id = pickup.absorbed_by_entity_id or 0
  if owner_id ~= 0 then
    local owner = find_snake_by_entity_id(state, owner_id)
    if is_active_snake(owner) and can_absorb(owner, pickup) then
      return owner
    end
    pickup.absorbed_by_entity_id = 0
  end
  if not has_magnet then
    return nil
  end
  local snakes = state.snakes
  local head_head = grid.head_head
  local head_next = grid.head_next
  local best_slot = 0
  ---@type table?
  local best_snake = nil
  local min_column, max_column, min_row, max_row = SpatialGrid.cell_range(
    pickup.x_m,
    pickup.y_m,
    MAX_MAGNET_RADIUS_M
  )
  for row = min_row, max_row do
    local row_offset = (row - 1) * GRID_COLS
    for column = min_column, max_column do
      local snake_slot = head_head[row_offset + column]
      while snake_slot ~= 0 do
        if best_slot == 0 or snake_slot < best_slot then
          local snake = snakes[snake_slot]
          if is_active_snake(snake) then
            local radius_m = effective_radius_m(snake, tick)
            if radius_m > 0
              and can_absorb(snake, pickup)
              and is_in_forward_semicircle(snake, pickup.x_m, pickup.y_m, radius_m)
            then
              best_slot = snake_slot
              best_snake = snake
            end
          end
        end
        snake_slot = head_next[snake_slot]
      end
    end
  end
  if best_snake ~= nil then
    pickup.absorbed_by_entity_id = best_snake.entity_id
  end
  return best_snake
end

local function step_absorption(state, events, grid)
  local tick = state.tick
  -- 仅在直接接触拾取结算完成后初始化阶段局部提示，避免漏判刚经直接接触获得磁场的蛇。
  local has_magnet = has_any_magnet(state, tick)
  local pickups = state.pickups
  for pickup_index = 1, pickups.capacity do
    local pickup = pickups.slots[pickup_index]
    if pickup ~= nil and pickup.in_use then
      local snake = find_absorbing_snake(state, pickup, grid, has_magnet, tick)
      if snake ~= nil then
        local x_m, y_m, picked = advance_absorbed_pickup(
          snake,
          pickup.x_m,
          pickup.y_m,
          tick
        )
        pickup.x_m = x_m
        pickup.y_m = y_m
        if picked and pick_pickup(state, events, snake, pickup) then
          if not has_magnet and effective_radius_m(snake, tick) > 0 then
            has_magnet = true
          end
        end
      end
    end
  end
end

---@param state SimulationState
---@param events SnakeEventQueue
function Absorption.step(state, events)
  local grid = SpatialGrid.ensure(state)
  SpatialGrid.rebuild_snakes(grid, state)
  step_direct_collision(state, events, grid)
  step_absorption(state, events, grid)
end

return Absorption
