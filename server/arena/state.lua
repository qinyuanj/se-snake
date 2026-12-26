-- 权威模拟状态：实体结构在初始化期预分配，释放槽位后循环复用。
local Protocol = require("common.arena_messages.api").Protocol
local Rng = require("server.arena.rng")
local Pickups = require("server.arena.pickups")
local AreaSkills = require("server.arena.area_skills")
local SpatialGrid = require("server.arena.spatial_grid")

local MAX_SNAKES = Protocol.LIMITS.MAX_SNAKES
local MAX_ENTITY_ID = Protocol.LIMITS.MAX_ENTITY_ID
local MIN_ENTITY_ID = Protocol.LIMITS.MIN_ENTITY_ID
local DEFAULT_SEED = 1
local NPC_RNG_SEED_SALT = 0x9e3779b9
local SEGMENT_STRIDE = SpatialGrid.SEGMENT_STRIDE

---@class SimulationState
---@field tick integer
---@field snapshot_tick integer
---@field next_entity_id integer
---@field snakes table[]
---@field snake_capacity integer
---@field rng SnakeRng
---@field npc_rng SnakeRng
---@field npc_enabled boolean
---@field sessions table<string, table>
---@field session_order string[]
---@field account_contexts table<string, SnakeAccountContext>
---@field unavailable_products table<string, boolean>
---@field pickups PickupState
---@field projectiles ProjectilePool
---@field effects EffectPool
---@field placed table?
---@field spatial_grid table?
local State = {}
State.__index = State

---@return table
local function new_snake_slot()
  local segment_grid_next = {}
  for i = 1, SEGMENT_STRIDE do
    segment_grid_next[i] = 0
  end
  return {
    in_use = false,
    entity_id = 0,
    kind = nil,
    account_id = nil,
    color_index = 1,
    x_m = 0,
    y_m = 0,
    heading_rad = 0,
    score = 0,
    segment_count = 0,
    segment_x_m = nil,
    segment_y_m = nil,
    segment_grid_next = segment_grid_next,
    permanent_body_levels = 0,
    permanent_speed_levels = 0,
    permanent_size_levels = 0,
    permanent_magnet_levels = 0,
    speed_pickup_count = 0,
    size_pickup_count = 0,
    magnet_pickup_count = 0,
    speed_boots_ticks = 0,
    speed_boots_start_tick = 0,
    speed_boots_expires_tick = 0,
    giantize_ticks = 0,
    giantize_start_tick = 0,
    giantize_expires_tick = 0,
    vacuum_ticks = 0,
    vacuum_start_tick = 0,
    vacuum_expires_tick = 0,
    golden_bell_ticks = 0,
    golden_bell_start_tick = 0,
    golden_bell_expires_tick = 0,
    protection_ticks = 0,
    protection_start_tick = 0,
    protection_expires_tick = 0,
    mud_slowed = false,
    held_skill = nil,
    leaving = false,
    spawn_tick = 0,
    has_direction_input = false,
    leaving_corner = false,
    wall_turn_sign = 0,
    wall_tangent_rad = 0,
    release_after_move = false,
    target_heading_rad = 0,
    path_x_m = nil,
    path_y_m = nil,
    path_capacity = 0,
    path_start = 0,
    path_count = 0,
    path_total_length_m = 0,
    pending_death_cause = nil,
    pending_killer_id = 0,
    pending_killer_kind = nil,
    pending_killer_account_id = nil,
    ai_target_id = 0,
    ai_target_is_placed = false,
    ai_next_decision_tick = 0,
    ai_decision_phase = 0,
  }
end

local function reset_snake_runtime(snake)
  snake.kind = nil
  snake.account_id = nil
  snake.color_index = 1
  snake.x_m = 0
  snake.y_m = 0
  snake.heading_rad = 0
  snake.score = 0
  snake.pre_death_score = nil
  snake.segment_count = 0
  snake.permanent_body_levels = 0
  snake.permanent_speed_levels = 0
  snake.permanent_size_levels = 0
  snake.permanent_magnet_levels = 0
  snake.speed_pickup_count = 0
  snake.size_pickup_count = 0
  snake.magnet_pickup_count = 0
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
  snake.protection_ticks = 0
  snake.protection_start_tick = 0
  snake.protection_expires_tick = 0
  snake.mud_slowed = false
  snake.held_skill = nil
  snake.leaving = false
  snake.spawn_tick = 0
  snake.has_direction_input = false
  snake.leaving_corner = false
  snake.wall_turn_sign = 0
  snake.wall_tangent_rad = 0
  snake.release_after_move = false
  snake.last_direction_input_tick = nil
  snake.target_heading_rad = 0
  snake.path_start = 0
  snake.path_count = 0
  snake.path_total_length_m = 0
  snake.pending_death_cause = nil
  snake.pending_killer_id = 0
  snake.pending_killer_kind = nil
  snake.pending_killer_account_id = nil
  snake.ai_target_id = 0
  snake.ai_target_is_placed = false
  snake.ai_next_decision_tick = 0
  snake.ai_decision_phase = 0
end

---@param options { seed: integer?, rng: SnakeRng?, npc_enabled: boolean? }
---@return SimulationState
function State.new(options)
  local seed = options.seed
  if seed == nil then
    seed = DEFAULT_SEED
  end
  local rng = options.rng
  if rng == nil then
    rng = Rng.new(seed)
  end
  -- NPC 使用独立派生随机流，保证玩家与自然刷新序列不被 NPC 调度扰动。
  local npc_rng = Rng.new((seed + NPC_RNG_SEED_SALT) & 0xffffffff)
  local snakes = {}
  for i = 1, MAX_SNAKES do
    snakes[i] = new_snake_slot()
  end
  local pickups = Pickups.new()
  return setmetatable({
    tick = 0,
    snapshot_tick = 0,
    next_entity_id = MIN_ENTITY_ID,
    snakes = snakes,
    snake_capacity = MAX_SNAKES,
    rng = rng,
    npc_rng = npc_rng,
    npc_enabled = options.npc_enabled ~= false,
    sessions = {},
    session_order = {},
    account_contexts = {},
    unavailable_products = {},
    pickups = pickups,
    placed = {},
    projectiles = AreaSkills.new_projectile_pool(),
    effects = AreaSkills.new_effect_pool(),
    spatial_grid = SpatialGrid.new(),
  }, State)
end

---@param account_id string
---@return table?
function State:find_snake_by_account(account_id)
  for i = 1, self.snake_capacity do
    local snake = self.snakes[i]
    if snake ~= nil and snake.in_use and snake.account_id == account_id then
      return snake
    end
  end
  return nil
end

---@param slot_index integer
---@return table?
local function allocate_at(self, slot_index)
  local snake = self.snakes[slot_index]
  if snake == nil or snake.in_use then
    return nil
  end
  snake.in_use = true
  snake.entity_id = self.next_entity_id
  reset_snake_runtime(snake)
  self.next_entity_id = self.next_entity_id + 1
  return snake
end

-- 玩家优先占用低槽位、NPC 优先占用高槽位，保证快照中真人实体顺序稳定。
---@return table?
function State:allocate_snake()
  if self.next_entity_id > MAX_ENTITY_ID then
    return nil
  end
  for slot_index = 1, self.snake_capacity do
    local snake = self.snakes[slot_index]
    if snake ~= nil and not snake.in_use then
      return allocate_at(self, slot_index)
    end
  end
  return nil
end

---@return table?
function State:allocate_npc_snake()
  if self.next_entity_id > MAX_ENTITY_ID then
    return nil
  end
  for slot_index = self.snake_capacity, 1, -1 do
    local snake = self.snakes[slot_index]
    if snake ~= nil and not snake.in_use then
      return allocate_at(self, slot_index)
    end
  end
  return nil
end

---@param slot_index integer
---@return boolean
function State:release_snake_at(slot_index)
  local snake = self.snakes[slot_index]
  if snake == nil or not snake.in_use then
    return false
  end
  snake.in_use = false
  snake.entity_id = 0
  reset_snake_runtime(snake)
  return true
end

return State
