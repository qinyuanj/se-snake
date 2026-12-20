-- 权威模拟状态：实体结构在初始化期预分配，释放槽位后循环复用。
local Kernel = require("common.kernel.api")
local Protocol = require("common.protocol.api").Protocol
local Rng = require("server.core.rng")
local Pickups = require("server.core.pickups")
local NaturalSpawn = require("server.core.natural_spawn")

local Config = Kernel.Config
local Formulas = Kernel.Formulas
local MAX_SNAKES = Protocol.LIMITS.MAX_SNAKES
local MAX_SEGMENTS = Protocol.LIMITS.MAX_SEGMENTS
local MAX_ENTITY_ID = Protocol.LIMITS.MAX_ENTITY_ID
local MIN_ENTITY_ID = Protocol.LIMITS.MIN_ENTITY_ID
---@type integer
local MIN_COLOR_INDEX = Protocol.LIMITS.MIN_COLOR_INDEX
local DEFAULT_SEED = 1

---@class SimulationState
---@field tick integer
---@field snapshot_tick integer
---@field next_entity_id integer
---@field snakes table[]
---@field snake_capacity integer
---@field snake_free_top integer
---@field snake_free_slots integer[]
---@field rng SnakeRng
---@field pickups PickupState
---@field natural_spawn NaturalSpawnState
local State = {}
State.__index = State

---@return table
local function new_snake_slot()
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
    speed_tier = 0,
    size_tier = 0,
    magnet_tier = 0,
    speed_boots_ticks = 0,
    giantize_ticks = 0,
    vacuum_ticks = 0,
    golden_bell_ticks = 0,
    protection_ticks = 0,
    mud_slowed = false,
    held_skill = nil,
    leaving = false,
  }
end

---@param options { seed: integer?, rng: SnakeRng? }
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
  local snakes = {}
  local free_slots = {}
  for i = 1, MAX_SNAKES do
    snakes[i] = new_snake_slot()
    free_slots[i] = MAX_SNAKES - i + 1
  end
  local pickups = Pickups.new()
  return setmetatable({
    tick = 0,
    snapshot_tick = 0,
    next_entity_id = MIN_ENTITY_ID,
    snakes = snakes,
    snake_capacity = MAX_SNAKES,
    snake_free_top = MAX_SNAKES,
    snake_free_slots = free_slots,
    rng = rng,
    pickups = pickups,
    natural_spawn = NaturalSpawn.new({ rng = rng }),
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

---@return table?
function State:allocate_snake()
  if self.snake_free_top < 1 or self.next_entity_id > MAX_ENTITY_ID then
    return nil
  end
  local slot_index = self.snake_free_slots[self.snake_free_top]
  if slot_index == nil then
    return nil
  end
  self.snake_free_top = self.snake_free_top - 1
  local snake = self.snakes[slot_index]
  if snake == nil then
    return nil
  end
  snake.in_use = true
  snake.entity_id = self.next_entity_id
  snake.kind = nil
  snake.account_id = nil
  snake.color_index = 1
  snake.x_m = 0
  snake.y_m = 0
  snake.heading_rad = 0
  snake.score = 0
  snake.segment_count = 0
  snake.speed_tier = 0
  snake.size_tier = 0
  snake.magnet_tier = 0
  snake.speed_boots_ticks = 0
  snake.giantize_ticks = 0
  snake.vacuum_ticks = 0
  snake.golden_bell_ticks = 0
  snake.protection_ticks = 0
  snake.mud_slowed = false
  snake.held_skill = nil
  snake.leaving = false
  self.next_entity_id = self.next_entity_id + 1
  return snake
end

---@param account_id string
---@return table?, boolean
function State:spawn_player(account_id)
  local existing = self:find_snake_by_account(account_id)
  if existing then
    return existing, false
  end
  local snake = self:allocate_snake()
  if not snake then
    return nil, false
  end

  local half_width_m = Config.ARENA.WIDTH_M / 2
  local half_height_m = Config.ARENA.HEIGHT_M / 2
  local margin_m = Config.SPAWN.BOUNDARY_MARGIN_M
  snake.kind = Protocol.ENTITY_KINDS.PLAYER
  snake.account_id = account_id
  snake.color_index = self.rng:range_int(MIN_COLOR_INDEX, Config.PALETTE.COLOR_COUNT)
  snake.x_m = self.rng:range_float(-half_width_m + margin_m, half_width_m - margin_m)
  snake.y_m = self.rng:range_float(-half_height_m + margin_m, half_height_m - margin_m)
  snake.heading_rad = self.rng:range_float(-math.pi, math.pi)
  snake.score = Formulas.initialScore(0)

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
    snake.segment_x_m = segment_x_m
    snake.segment_y_m = segment_y_m
  end
  local spacing_m = Formulas.effectiveFollowSpacingM(0, 0, false)
  local dir_x = math.cos(snake.heading_rad)
  local dir_y = math.sin(snake.heading_rad)
  for i = 1, segment_count do
    segment_x_m[i] = snake.x_m - dir_x * spacing_m * i
    segment_y_m[i] = snake.y_m - dir_y * spacing_m * i
  end
  return snake, true
end

return State
