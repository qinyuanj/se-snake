-- 预分配均匀空间网格：每拍按位置重建链表索引，范围查询复用固定单元格头与候选缓冲。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol

local Config = Kernel.Config
local WIDTH_M = Config.ARENA.WIDTH_M
local HEIGHT_M = Config.ARENA.HEIGHT_M
local HALF_WIDTH_M = WIDTH_M / 2
local HALF_HEIGHT_M = HEIGHT_M / 2
local CELL_SIZE_M = 10
local GRID_COLS = assert(math.tointeger(WIDTH_M / CELL_SIZE_M))
local GRID_ROWS = assert(math.tointeger(HEIGHT_M / CELL_SIZE_M))
local CELL_COUNT = GRID_COLS * GRID_ROWS
local MAX_SNAKES = assert(math.tointeger(Protocol.LIMITS.MAX_SNAKES))
local MAX_SEGMENTS = assert(math.tointeger(Protocol.LIMITS.MAX_SEGMENTS))
local MAX_PICKUPS = assert(math.tointeger(Protocol.LIMITS.MAX_PICKUPS))
local MAX_PLACED = assert(math.tointeger(Protocol.LIMITS.MAX_PLACED))
local CANDIDATE_TOKEN_LIMIT = 1000000000

---@class SpatialGrid
---@field head_head integer[]
---@field head_next integer[]
---@field segment_head integer[]
---@field pickup_head integer[]
---@field pickup_next integer[]
---@field placed_head integer[]
---@field placed_next integer[]
---@field candidate_stamp integer[]
---@field candidate_slots integer[]
---@field head_death_flag boolean[]
---@field head_best_distance_sq number[]
---@field head_best_killer_id integer[]
---@field head_best_killer_slot integer[]
---@field perimeter_cells integer[]
---@field candidate_token integer
---@field candidate_count integer

local SpatialGrid = {}
SpatialGrid.__index = SpatialGrid
SpatialGrid.CELL_SIZE_M = CELL_SIZE_M
SpatialGrid.GRID_COLS = GRID_COLS
SpatialGrid.GRID_ROWS = GRID_ROWS
SpatialGrid.SEGMENT_STRIDE = MAX_SEGMENTS

---@param size integer
---@return integer[]
local function zero_array(size)
  local array = {}
  for i = 1, size do
    array[i] = 0
  end
  return array
end

---@param value number
---@param lower integer
---@param upper integer
---@return integer
local function clamp(value, lower, upper)
  if value < lower then
    return lower
  end
  if value > upper then
    return upper
  end
  return math.tointeger(value) or lower
end

---@param x_m number
---@param y_m number
---@return integer
function SpatialGrid.cell_index(x_m, y_m)
  local column = math.floor((x_m + HALF_WIDTH_M) / CELL_SIZE_M) + 1
  local row = math.floor((y_m + HALF_HEIGHT_M) / CELL_SIZE_M) + 1
  column = clamp(column, 1, GRID_COLS)
  row = clamp(row, 1, GRID_ROWS)
  return math.tointeger((row - 1) * GRID_COLS + column) or 1
end

---@param x_m number
---@param y_m number
---@param radius_m number
---@return integer, integer, integer, integer
function SpatialGrid.cell_range(x_m, y_m, radius_m)
  local min_column = math.floor((x_m - radius_m + HALF_WIDTH_M) / CELL_SIZE_M) + 1
  local max_column = math.floor((x_m + radius_m + HALF_WIDTH_M) / CELL_SIZE_M) + 1
  local min_row = math.floor((y_m - radius_m + HALF_HEIGHT_M) / CELL_SIZE_M) + 1
  local max_row = math.floor((y_m + radius_m + HALF_HEIGHT_M) / CELL_SIZE_M) + 1
  return clamp(min_column, 1, GRID_COLS),
    clamp(max_column, 1, GRID_COLS),
    clamp(min_row, 1, GRID_ROWS),
    clamp(max_row, 1, GRID_ROWS)
end

---@return SpatialGrid
function SpatialGrid.new()
  return setmetatable({
    head_head = zero_array(CELL_COUNT),
    head_next = zero_array(MAX_SNAKES),
    segment_head = zero_array(CELL_COUNT),
    pickup_head = zero_array(CELL_COUNT),
    pickup_next = zero_array(MAX_PICKUPS),
    placed_head = zero_array(CELL_COUNT),
    placed_next = zero_array(MAX_PLACED),
    candidate_stamp = zero_array(MAX_SNAKES),
    candidate_slots = zero_array(MAX_SNAKES),
    head_death_flag = zero_array(MAX_SNAKES),
    head_best_distance_sq = zero_array(MAX_SNAKES),
    head_best_killer_id = zero_array(MAX_SNAKES),
    head_best_killer_slot = zero_array(MAX_SNAKES),
    perimeter_cells = zero_array(CELL_COUNT),
    candidate_token = 0,
    candidate_count = 0,
  }, SpatialGrid)
end

---@param state SimulationState
---@return SpatialGrid
function SpatialGrid.ensure(state)
  local grid = state.spatial_grid
  if grid == nil then
    grid = SpatialGrid.new()
    state.spatial_grid = grid
  end
  return grid
end

local function clear_cell_heads(heads)
  for i = 1, CELL_COUNT do
    heads[i] = 0
  end
end

---@param grid SpatialGrid
---@param state SimulationState
function SpatialGrid.rebuild_snakes(grid, state)
  local head_head = grid.head_head
  local segment_head = grid.segment_head
  clear_cell_heads(head_head)
  clear_cell_heads(segment_head)
  local head_next = grid.head_next
  local snakes = state.snakes
  local capacity = state.snake_capacity
  for slot = 1, capacity do
    local snake = snakes[slot]
    if snake ~= nil and snake.in_use and snake.x_m ~= nil and snake.y_m ~= nil then
      local cell = SpatialGrid.cell_index(snake.x_m, snake.y_m)
      head_next[slot] = head_head[cell] or 0
      head_head[cell] = slot

      local segment_count = math.tointeger(snake.segment_count) or 0
      local segment_x_m = snake.segment_x_m
      local segment_y_m = snake.segment_y_m
      if segment_count > 0 and segment_x_m ~= nil and segment_y_m ~= nil then
        local segment_next = snake.segment_grid_next
        if segment_next == nil then
          segment_next = zero_array(MAX_SEGMENTS)
          snake.segment_grid_next = segment_next
        end
        local base_entry = assert(math.tointeger((slot - 1) * MAX_SEGMENTS))
        for segment_index = 1, segment_count do
          local segment_x = segment_x_m[segment_index]
          local segment_y = segment_y_m[segment_index]
          if segment_x ~= nil and segment_y ~= nil then
            local segment_cell = SpatialGrid.cell_index(segment_x, segment_y)
            local entry = assert(math.tointeger(base_entry + segment_index))
            segment_next[segment_index] = segment_head[segment_cell] or 0
            segment_head[segment_cell] = entry
          end
        end
      end
    end
  end
end

---@param grid SpatialGrid
---@param state SimulationState
function SpatialGrid.rebuild_pickups(grid, state)
  local pickup_head = grid.pickup_head
  clear_cell_heads(pickup_head)
  local pickup_next = grid.pickup_next
  local pickups = state.pickups
  if pickups == nil then
    return
  end
  local slots = pickups.slots
  local capacity = pickups.capacity
  for slot = 1, capacity do
    local pickup = slots[slot]
    if pickup ~= nil and pickup.in_use then
      local cell = SpatialGrid.cell_index(pickup.x_m, pickup.y_m)
      pickup_next[slot] = pickup_head[cell] or 0
      pickup_head[cell] = slot
    end
  end
end

---@param grid SpatialGrid
---@param state SimulationState
function SpatialGrid.rebuild_placed(grid, state)
  local placed_head = grid.placed_head
  clear_cell_heads(placed_head)
  local placed_next = grid.placed_next
  local placed = state.placed
  if placed == nil then
    return
  end
  local count = #placed
  for index = 1, count do
    local entity = placed[index]
    if entity ~= nil then
      local cell = SpatialGrid.cell_index(entity.x_m, entity.y_m)
      placed_next[index] = placed_head[cell] or 0
      placed_head[cell] = index
    end
  end
end

---@param grid SpatialGrid
---@return integer
function SpatialGrid.begin_candidates(grid)
  local token = grid.candidate_token + 1
  if token >= CANDIDATE_TOKEN_LIMIT then
    local stamps = grid.candidate_stamp
    for i = 1, MAX_SNAKES do
      stamps[i] = 0
    end
    token = 1
  end
  grid.candidate_token = token
  grid.candidate_count = 0
  return token
end

---@param grid SpatialGrid
---@param slot integer
---@param token integer
---@return boolean
function SpatialGrid.add_candidate(grid, slot, token)
  local stamps = grid.candidate_stamp
  if stamps[slot] == token then
    return false
  end
  stamps[slot] = token
  local count = grid.candidate_count + 1
  grid.candidate_count = count
  grid.candidate_slots[count] = slot
  return true
end

---@param grid SpatialGrid
---@return integer[], integer
function SpatialGrid.sort_candidates(grid)
  local slots = grid.candidate_slots
  local count = grid.candidate_count
  for i = 2, count do
    local value = slots[i]
    local j = i - 1
    while j >= 1 and slots[j] > value do
      slots[j + 1] = slots[j]
      j = j - 1
    end
    slots[j + 1] = value
  end
  return slots, count
end

return SpatialGrid
