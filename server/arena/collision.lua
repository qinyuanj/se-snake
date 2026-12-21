-- 蛇头边界、蛇身与双蛇头碰撞判定及击杀归属。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Events = require("server.arena.events")
local Revive = require("server.arena.revive")
local Attributes = require("server.arena.attributes")
local Placed = require("server.arena.placed")
local DropPool = require("server.arena.drop_pool")
local SpatialGrid = require("server.arena.spatial_grid")

local Config = Kernel.Config
local HALF_WIDTH_M = Config.ARENA.WIDTH_M / 2
local HALF_HEIGHT_M = Config.ARENA.HEIGHT_M / 2
local MAX_HEAD_RADIUS_M = Config.ATTRIBUTES.SIZE.TEMP_MAX_DIAMETER_M / 2
local GRID_COLS = SpatialGrid.GRID_COLS
local SEGMENT_STRIDE = SpatialGrid.SEGMENT_STRIDE

local Collision = {}

local function clamp(value, lower, upper)
  if value < lower then
    return lower
  end
  if value > upper then
    return upper
  end
  return value
end

local function buffs_of(snake)
  return snake.buffs or snake
end

local function is_active_snake(snake)
  return snake ~= nil and snake.in_use
end

---@param snake table?
---@param tick integer?
---@return boolean
function Collision.is_invulnerable(snake, tick)
  if snake == nil or snake.in_use == false then
    return false
  end
  local buffs = buffs_of(snake)
  local protection_ticks = snake.protection_ticks
  if protection_ticks == nil and buffs ~= nil then
    protection_ticks = buffs.protection_ticks
  end
  local golden_bell_ticks = snake.golden_bell_ticks
  if golden_bell_ticks == nil and buffs ~= nil then
    golden_bell_ticks = buffs.golden_bell_ticks
  end
  local protection_active = (protection_ticks or 0) > 0
  local protection_expires_tick = snake.protection_expires_tick
  if protection_active
    and tick ~= nil
    and protection_expires_tick ~= nil
    and protection_expires_tick > 0
    and tick >= protection_expires_tick
  then
    protection_active = false
  end
  local golden_bell_active = (golden_bell_ticks or 0) > 0
  local golden_bell_expires_tick = snake.golden_bell_expires_tick
  if golden_bell_active
    and tick ~= nil
    and golden_bell_expires_tick ~= nil
    and golden_bell_expires_tick > 0
    and tick >= golden_bell_expires_tick
  then
    golden_bell_active = false
  end
  return protection_active or golden_bell_active
end

---@param snake table?
---@return number
function Collision.effective_radius_m(snake)
  if snake == nil then
    return 0
  end
  return Attributes.head_collision_radius_m(snake)
end

---@param snake table?
---@return boolean
function Collision.is_wall_contact(snake)
  if snake == nil then
    return false
  end
  local radius_m = Collision.effective_radius_m(snake)
  return snake.x_m - radius_m <= -HALF_WIDTH_M
    or snake.x_m + radius_m >= HALF_WIDTH_M
    or snake.y_m - radius_m <= -HALF_HEIGHT_M
    or snake.y_m + radius_m >= HALF_HEIGHT_M
end

---@param snake table?
---@param tick integer?
---@return boolean
function Collision.is_wall_lethal(snake, tick)
  if snake == nil or snake.in_use == false then
    return false
  end
  return not Collision.is_invulnerable(snake, tick) and Collision.is_wall_contact(snake)
end

-- 无敌蛇贴墙滑行时钳制到接触内缘；非无敌蛇仅维持协议坐标范围，交由碰撞阶段判死。
---@param snake table?
---@param tick integer?
function Collision.clamp_to_arena(snake, tick)
  if snake == nil then
    return
  end
  local inset_m = 0.0
  if Collision.is_invulnerable(snake, tick) then
    inset_m = Collision.effective_radius_m(snake)
  end
  local max_x_m = HALF_WIDTH_M - inset_m
  local max_y_m = HALF_HEIGHT_M - inset_m
  snake.x_m = clamp(snake.x_m, -max_x_m, max_x_m)
  snake.y_m = clamp(snake.y_m, -max_y_m, max_y_m)
end

---@param head table?
---@param owner table?
---@return boolean
function Collision.head_on_body_contact(head, owner)
  if head == nil or owner == nil then
    return false
  end
  if head == owner then
    return false
  end
  if head.entity_id ~= nil and head.entity_id == owner.entity_id then
    return false
  end
  local radius_sum_m = Collision.effective_radius_m(head)
    + Collision.effective_radius_m(owner)
  local threshold_sq = radius_sum_m * radius_sum_m
  local segments = owner.segments
  if segments ~= nil then
    for i = 1, #segments do
      local segment = segments[i]
      local dx_m = segment.x_m - head.x_m
      local dy_m = segment.y_m - head.y_m
      if dx_m * dx_m + dy_m * dy_m <= threshold_sq then
        return true
      end
    end
    return false
  end
  local segment_x_m = owner.segment_x_m
  local segment_y_m = owner.segment_y_m
  if segment_x_m == nil or segment_y_m == nil then
    return false
  end
  for i = 1, owner.segment_count or 0 do
    local dx_m = segment_x_m[i] - head.x_m
    local dy_m = segment_y_m[i] - head.y_m
    if dx_m * dx_m + dy_m * dy_m <= threshold_sq then
      return true
    end
  end
  return false
end

---@param first table?
---@param second table?
---@return boolean
function Collision.head_on_head_contact(first, second)
  if first == nil or second == nil then
    return false
  end
  if first == second then
    return false
  end
  if first.entity_id ~= nil and first.entity_id == second.entity_id then
    return false
  end
  local radius_sum_m = Collision.effective_radius_m(first)
    + Collision.effective_radius_m(second)
  local dx_m = first.x_m - second.x_m
  local dy_m = first.y_m - second.y_m
  return dx_m * dx_m + dy_m * dy_m <= radius_sum_m * radius_sum_m
end

local function push_death_event(events, tick, snake, cause, killer_id)
  if events == nil then
    return
  end
  local event = Events.push(events, Protocol.EVENT_TYPES.DEATH, tick)
  if event == nil then
    return
  end
  event.entity_id = snake.entity_id
  event.cause = cause
  event.killer_id = killer_id
  event.x_m = snake.x_m
  event.y_m = snake.y_m
end

local function push_kill_events(
  events,
  tick,
  killer_id,
  killer_kind,
  killer_account_id,
  victim_id,
  cause
)
  if events == nil then
    return
  end
  local kill = Events.push(events, Protocol.EVENT_TYPES.KILL, tick)
  if kill == nil then
    return
  end
  kill.killer_id = killer_id
  kill.victim_id = victim_id
  kill.cause = cause
  if killer_kind ~= Protocol.ENTITY_KINDS.PLAYER
    or type(killer_account_id) ~= "string"
    or #killer_account_id == 0
  then
    return
  end
  local delta = Events.push(events, Protocol.EVENT_TYPES.LEADERBOARD_DELTA, tick)
  if delta == nil then
    return
  end
  delta.board = Protocol.LEADERBOARD_BOARDS.KILLS
  delta.account_id = killer_account_id
  delta.delta = 1
end

local function mark_death_fields(snake, cause, killer_id, killer_kind, killer_account_id)
  if snake.pending_death_cause ~= nil then
    return
  end
  snake.pending_death_cause = cause
  if killer_id == nil or killer_id <= 0 then
    snake.pending_killer_id = 0
    snake.pending_killer_kind = nil
    snake.pending_killer_account_id = nil
    return
  end
  snake.pending_killer_id = killer_id
  snake.pending_killer_kind = killer_kind
  snake.pending_killer_account_id = killer_account_id
end

---@param snake table
---@param cause string
---@param killer_id integer
---@param killer_kind string?
---@param killer_account_id string?
function Collision.mark_death_by(snake, cause, killer_id, killer_kind, killer_account_id)
  if snake == nil then
    return
  end
  mark_death_fields(snake, cause, killer_id, killer_kind, killer_account_id)
end

---@param state SimulationState
---@param events SnakeEventQueue?
function Collision.step(state, events)
  local tick = state.tick
  local snakes = state.snakes
  local capacity = state.snake_capacity
  for i = 1, capacity do
    local snake = snakes[i]
    if snake ~= nil
      and is_active_snake(snake)
      and Collision.is_wall_lethal(snake, tick)
    then
      mark_death_fields(snake, Protocol.DEATH_CAUSES.WALL, 0, nil, nil)
    end
  end
  local grid = SpatialGrid.ensure(state)
  SpatialGrid.rebuild_snakes(grid, state)
  local head_head = grid.head_head
  local head_next = grid.head_next
  local segment_head = grid.segment_head
  local head_contact_radius_m = MAX_HEAD_RADIUS_M * 2
  for i = 1, capacity do
    local first = snakes[i]
    if first ~= nil
      and is_active_snake(first)
      and first.pending_death_cause == nil
    then
      local token = SpatialGrid.begin_candidates(grid)
      local min_column, max_column, min_row, max_row = SpatialGrid.cell_range(
        first.x_m,
        first.y_m,
        head_contact_radius_m
      )
      for row = min_row, max_row do
        local row_offset = (row - 1) * GRID_COLS
        for column = min_column, max_column do
          local candidate_slot = head_head[row_offset + column] or 0
          while candidate_slot ~= 0 do
            if candidate_slot > i then
              SpatialGrid.add_candidate(grid, candidate_slot, token)
            end
            candidate_slot = head_next[candidate_slot] or 0
          end
        end
      end
      local candidates, candidate_count = SpatialGrid.sort_candidates(grid)
      for candidate_index = 1, candidate_count do
        local candidate_slot = candidates[candidate_index] or 0
        local second = snakes[candidate_slot]
        if second ~= nil
          and is_active_snake(second)
          and second.pending_death_cause == nil
          and Collision.head_on_head_contact(first, second)
        then
          local cause = Protocol.DEATH_CAUSES.HEAD_ON_HEAD
          local first_invulnerable = Collision.is_invulnerable(first, tick)
          local second_invulnerable = Collision.is_invulnerable(second, tick)
          -- 金钟罩与出生保护均适用统一无敌矩阵：双头对撞只要有任一方无敌即按穿过处理。
          if first_invulnerable or second_invulnerable then
            break
          else
            mark_death_fields(first, cause, second.entity_id, second.kind, second.account_id)
            mark_death_fields(second, cause, first.entity_id, first.kind, first.account_id)
            break
          end
        end
      end
    end
  end
  for i = 1, capacity do
    local head = snakes[i]
    if head ~= nil
      and is_active_snake(head)
      and head.pending_death_cause == nil
      and not Collision.is_invulnerable(head, tick)
    then
      local head_radius_m = Collision.effective_radius_m(head)
      local query_radius_m = head_radius_m + MAX_HEAD_RADIUS_M
      local min_column, max_column, min_row, max_row = SpatialGrid.cell_range(
        head.x_m,
        head.y_m,
        query_radius_m
      )
      local best_owner_slot = 0
      ---@type table?
      local best_owner = nil
      for row = min_row, max_row do
        local row_offset = (row - 1) * GRID_COLS
        for column = min_column, max_column do
          local entry = segment_head[row_offset + column] or 0
          while entry ~= 0 do
            local owner_slot = assert(math.tointeger((entry - 1) // SEGMENT_STRIDE + 1))
            local segment_index = assert(math.tointeger((entry - 1) % SEGMENT_STRIDE + 1))
            local owner_snake = snakes[owner_slot]
            local owner_grid_next = owner_snake ~= nil and owner_snake.segment_grid_next or nil
            local next_entry = owner_grid_next ~= nil
              and (owner_grid_next[segment_index] or 0) or 0
            if owner_slot ~= i and (best_owner_slot == 0 or owner_slot < best_owner_slot)
              and owner_snake ~= nil
              and is_active_snake(owner_snake)
            then
              local owner_radius_m = Collision.effective_radius_m(owner_snake)
              local threshold_m = head_radius_m + owner_radius_m
              local segment_x_m = owner_snake.segment_x_m
              local segment_y_m = owner_snake.segment_y_m
              local segment_x = segment_x_m ~= nil and segment_x_m[segment_index] or nil
              local segment_y = segment_y_m ~= nil and segment_y_m[segment_index] or nil
              if segment_x ~= nil and segment_y ~= nil then
                local dx_m = segment_x - head.x_m
                local dy_m = segment_y - head.y_m
                if dx_m * dx_m + dy_m * dy_m <= threshold_m * threshold_m then
                  best_owner_slot = owner_slot
                  best_owner = owner_snake
                end
              end
            end
            entry = next_entry
          end
        end
      end
      if best_owner ~= nil then
        mark_death_fields(
          head,
          Protocol.DEATH_CAUSES.SNAKE_BODY,
          best_owner.entity_id,
          best_owner.kind,
          best_owner.account_id
        )
      end
    end
  end
  Collision.settle_deaths(state, events)
end

---@param state SimulationState
---@param events SnakeEventQueue?
function Collision.settle_deaths(state, events)
  local tick = state.tick
  local snakes = state.snakes
  local capacity = state.snake_capacity
  for i = 1, capacity do
    local snake = snakes[i]
    if snake ~= nil
      and is_active_snake(snake)
      and snake.pending_death_cause ~= nil
    then
      local cause = snake.pending_death_cause
      local killer_id = snake.pending_killer_id
      local victim_id = snake.entity_id
      local death_killer_id = nil
      if killer_id > 0 then
        death_killer_id = killer_id
      end
      push_death_event(events, tick, snake, cause, death_killer_id)
      if killer_id > 0 then
        push_kill_events(
          events,
          tick,
          killer_id,
          snake.pending_killer_kind,
          snake.pending_killer_account_id,
          victim_id,
          cause
        )
      end
      if snake.kind == Protocol.ENTITY_KINDS.NPC and snake.leaving then
        Placed.clear_by_owner(state, snake.entity_id)
      end
      DropPool.settle_death(state, events, snake)
      Revive.begin_waiting(state, snake)
      state:release_snake_at(i)
    end
  end
end

return Collision
