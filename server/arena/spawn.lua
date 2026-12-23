-- 出生装配：在安全点创建或重置蛇体，并管理出生保护计时。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Accounts = require("server.arena.accounts")
local Movement = require("server.arena.movement")
local Attributes = require("server.arena.attributes")

local Config = Kernel.Config
local Formulas = Kernel.Formulas
local MAX_SEGMENTS = Protocol.LIMITS.MAX_SEGMENTS
local SPAWN_PROTECTION_TICKS = Config.SPAWN.PROTECTION_S * Config.TICK_RATE
local MIN_COLOR_INDEX = assert(math.tointeger(Protocol.LIMITS.MIN_COLOR_INDEX))
local MAX_COLOR_INDEX = assert(math.tointeger(Config.PALETTE.COLOR_COUNT))
local HALF_WIDTH_M = Config.ARENA.WIDTH_M / 2
local HALF_HEIGHT_M = Config.ARENA.HEIGHT_M / 2
local SPAWN_MARGIN_M = Config.SPAWN.BOUNDARY_MARGIN_M
local SAFE_MIN_X_M = -HALF_WIDTH_M + SPAWN_MARGIN_M
local SAFE_MAX_X_M = HALF_WIDTH_M - SPAWN_MARGIN_M
local SAFE_MIN_Y_M = -HALF_HEIGHT_M + SPAWN_MARGIN_M
local SAFE_MAX_Y_M = HALF_HEIGHT_M - SPAWN_MARGIN_M
local SNAKE_CLEARANCE_M = Config.SPAWN.SNAKE_CLEARANCE_M
local SNAKE_CLEARANCE_SQ = SNAKE_CLEARANCE_M * SNAKE_CLEARANCE_M
local SAFE_POINT_RANDOM_ATTEMPTS = 64
local SAFE_POINT_FALLBACK_GRID_SEGMENTS = 8
local MAX_BODY_LEVELS = Config.PERMANENT_UPGRADES.SNAKE_BODY.MAX_LEVELS

local Spawn = {}

---@return number
local function nearest_distance_sq(blockers, x_m, y_m)
  local nearest_sq = math.huge
  for i = 1, #blockers do
    local blocker = blockers[i]
    local dx = x_m - blocker.x_m
    local dy = y_m - blocker.y_m
    local distance_sq = dx * dx + dy * dy
    if distance_sq < nearest_sq then
      nearest_sq = distance_sq
    end
  end
  return nearest_sq
end

local function footprint_distance_sq(blockers, x_m, y_m, segment_offset_x_m, segment_offset_y_m)
  local distance_sq = nearest_distance_sq(blockers, x_m, y_m)
  if segment_offset_x_m ~= nil and segment_offset_y_m ~= nil then
    local segment_distance_sq = nearest_distance_sq(
      blockers,
      x_m + segment_offset_x_m,
      y_m + segment_offset_y_m
    )
    if segment_distance_sq < distance_sq then
      distance_sq = segment_distance_sq
    end
  end
  return distance_sq
end

---@param rng SnakeRng
---@param blockers table[]
---@param segment_offset_x_m number?
---@param segment_offset_y_m number?
---@return number, number
function Spawn.choose_safe_point(rng, blockers, segment_offset_x_m, segment_offset_y_m)
  blockers = blockers or {}
  local best_x_m = SAFE_MIN_X_M
  local best_y_m = SAFE_MIN_Y_M
  local best_distance_sq = -1.0
  for _ = 1, SAFE_POINT_RANDOM_ATTEMPTS do
    local x_m = rng:range_float(SAFE_MIN_X_M, SAFE_MAX_X_M)
    local y_m = rng:range_float(SAFE_MIN_Y_M, SAFE_MAX_Y_M)
    local distance_sq = footprint_distance_sq(blockers, x_m, y_m, segment_offset_x_m, segment_offset_y_m)
    if distance_sq >= SNAKE_CLEARANCE_SQ then
      return x_m, y_m
    end
    if distance_sq > best_distance_sq then
      best_distance_sq = distance_sq
      best_x_m = x_m
      best_y_m = y_m
    end
  end

  -- 极端拥挤时在安全区固定网格内取到最近蛇体最远的点，保证有限步返回。
  local span_x_m = SAFE_MAX_X_M - SAFE_MIN_X_M
  local span_y_m = SAFE_MAX_Y_M - SAFE_MIN_Y_M
  for grid_x = 0, SAFE_POINT_FALLBACK_GRID_SEGMENTS do
    local x_m = SAFE_MIN_X_M + span_x_m * grid_x / SAFE_POINT_FALLBACK_GRID_SEGMENTS
    for grid_y = 0, SAFE_POINT_FALLBACK_GRID_SEGMENTS do
      local y_m = SAFE_MIN_Y_M + span_y_m * grid_y / SAFE_POINT_FALLBACK_GRID_SEGMENTS
      local distance_sq = footprint_distance_sq(blockers, x_m, y_m, segment_offset_x_m, segment_offset_y_m)
      if distance_sq > best_distance_sq then
        best_distance_sq = distance_sq
        best_x_m = x_m
        best_y_m = y_m
      end
    end
  end
  return best_x_m, best_y_m
end

---@param state SimulationState
---@param ignore_snake table
---@return table[]
local function collect_blockers(state, ignore_snake)
  local blockers = {}
  for i = 1, state.snake_capacity do
    local snake = state.snakes[i]
    if snake ~= nil and snake.in_use and snake ~= ignore_snake then
      blockers[#blockers + 1] = { x_m = snake.x_m, y_m = snake.y_m }
      local segment_x_m = snake.segment_x_m
      local segment_y_m = snake.segment_y_m
      if segment_x_m ~= nil and segment_y_m ~= nil then
        for segment_index = 1, snake.segment_count do
          blockers[#blockers + 1] = {
            x_m = segment_x_m[segment_index],
            y_m = segment_y_m[segment_index],
          }
        end
      end
    end
  end
  return blockers
end

---@param state SimulationState
---@param snake table
---@param rng SnakeRng
local function place_at_safe_point(state, snake, rng)
  local blockers = collect_blockers(state, snake)
  local heading_rad = rng:range_float(-math.pi, math.pi)
  local spacing_m = Attributes.follow_spacing_m(snake, state.tick)
  local dir_x = math.cos(heading_rad)
  local dir_y = math.sin(heading_rad)
  local segment_offset_x_m = -dir_x * spacing_m
  local segment_offset_y_m = -dir_y * spacing_m
  local x_m, y_m = Spawn.choose_safe_point(
    rng,
    blockers,
    segment_offset_x_m,
    segment_offset_y_m
  )
  snake.x_m = x_m
  snake.y_m = y_m
  snake.heading_rad = heading_rad

  local segment_count = Formulas.segmentsFromScore(snake.score)
  if segment_count > MAX_SEGMENTS then
    segment_count = MAX_SEGMENTS
  end
  snake.segment_count = segment_count
  local segment_x_m = snake.segment_x_m
  local segment_y_m = snake.segment_y_m
  if segment_x_m == nil or segment_y_m == nil then
    segment_x_m = {}
    segment_y_m = {}
    local segment_grid_next = snake.segment_grid_next
    if segment_grid_next == nil then
      segment_grid_next = {}
    end
    -- 蛇身槽位按协议上限一次预分配，避免成长时在 tick 内逐节扩容。
    for i = 1, MAX_SEGMENTS do
      segment_x_m[i] = 0
      segment_y_m[i] = 0
      segment_grid_next[i] = 0
    end
    snake.segment_x_m = segment_x_m
    snake.segment_y_m = segment_y_m
    snake.segment_grid_next = segment_grid_next
  end
  for i = 1, segment_count do
    segment_x_m[i] = snake.x_m - dir_x * spacing_m * i
    segment_y_m[i] = snake.y_m - dir_y * spacing_m * i
  end
  Movement.reset(state, snake)
end

---@param state SimulationState
---@param snake table
---@param color_index integer
---@param score number
---@param body_levels integer
---@param permanent_levels table?
---@param restore table?
---@param rng SnakeRng
---@param first_active_tick integer?
local function place_snake(state, snake, color_index, score, body_levels, permanent_levels, restore, rng, first_active_tick)
  snake.color_index = color_index
  snake.permanent_body_levels = body_levels
  snake.permanent_speed_levels = permanent_levels ~= nil and permanent_levels.SPEED or 0
  snake.permanent_size_levels = permanent_levels ~= nil and permanent_levels.SIZE or 0
  snake.permanent_magnet_levels = permanent_levels ~= nil and permanent_levels.MAGNET or 0
  snake.speed_pickup_count = restore ~= nil and restore.speed_pickup_count or 0
  snake.size_pickup_count = restore ~= nil and restore.size_pickup_count or 0
  snake.magnet_pickup_count = restore ~= nil and restore.magnet_pickup_count or 0
  snake.score = restore ~= nil and restore.score or score
  snake.speed_boots_ticks = 0
  snake.speed_boots_start_tick = 0
  snake.speed_boots_expires_tick = 0
  snake.giantize_ticks = 0
  snake.giantize_start_tick = 0
  snake.giantize_expires_tick = 0
  snake.vacuum_ticks = 0
  snake.vacuum_start_tick = 0
  snake.vacuum_expires_tick = 0
  snake.golden_bell_ticks = 0
  snake.golden_bell_start_tick = 0
  snake.golden_bell_expires_tick = 0
  snake.protection_ticks = SPAWN_PROTECTION_TICKS
  local protection_start_tick = first_active_tick or state.tick
  snake.protection_start_tick = protection_start_tick
  snake.protection_expires_tick = protection_start_tick + SPAWN_PROTECTION_TICKS
  snake.mud_slowed = false
  snake.held_skill = restore ~= nil and restore.held_skill or nil
  snake.leaving = false
  place_at_safe_point(state, snake, rng)
end

---@param state SimulationState
---@param snake table
---@param account_id string
---@param color_index integer
---@param restore table?
function Spawn.place_player(state, snake, account_id, color_index, restore)
  local account = nil
  if account_id ~= nil then
    account = Accounts.ensure(state, account_id)
  end
  local permanent_levels = account ~= nil and account.permanent_levels or nil
  local body_levels = permanent_levels ~= nil and permanent_levels.SNAKE_BODY or 0
  if body_levels < 0 then
    body_levels = 0
  elseif body_levels > MAX_BODY_LEVELS then
    body_levels = MAX_BODY_LEVELS
  end
  snake.kind = Protocol.ENTITY_KINDS.PLAYER
  snake.account_id = account_id
  place_snake(
    state,
    snake,
    color_index,
    Formulas.initialScore(body_levels),
    body_levels,
    permanent_levels,
    restore,
    state.rng
  )
end

---@param state SimulationState
---@param account_id string
---@param color_index integer
---@param restore table?
---@return table?
function Spawn.spawn_player(state, account_id, color_index, restore)
  local snake = state:allocate_snake()
  if not snake then
    return nil
  end
  Spawn.place_player(state, snake, account_id, color_index, restore)
  return snake
end

---@param state SimulationState
---@param snake table
---@param first_active_tick integer?
function Spawn.place_npc(state, snake, first_active_tick)
  snake.kind = Protocol.ENTITY_KINDS.NPC
  snake.account_id = nil
  local color_index = state.npc_rng:range_int(MIN_COLOR_INDEX, MAX_COLOR_INDEX)
  place_snake(
    state,
    snake,
    color_index,
    Formulas.initialScore(0),
    0,
    nil,
    nil,
    state.npc_rng,
    first_active_tick
  )
end

---@param state SimulationState
---@param first_active_tick integer?
---@return table?
function Spawn.spawn_npc(state, first_active_tick)
  local snake = state:allocate_npc_snake()
  if not snake then
    return nil
  end
  Spawn.place_npc(state, snake, first_active_tick)
  return snake
end

---@param state SimulationState
---@param tick integer?
function Spawn.advance_protection(state, tick)
  for i = 1, state.snake_capacity do
    local snake = state.snakes[i]
    if snake ~= nil
      and snake.in_use
      and snake.protection_ticks > 0
      and (tick == nil or tick > (snake.protection_start_tick or 0))
    then
      if snake.protection_ticks > 1 then
        snake.protection_ticks = snake.protection_ticks - 1
      else
        snake.protection_ticks = 0
      end
    end
  end
end

return Spawn
