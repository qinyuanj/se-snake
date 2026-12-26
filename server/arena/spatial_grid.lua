-- 预分配均匀空间网格：每拍按位置重建链表索引，范围查询复用固定单元格头与候选缓冲。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol

local Config, LIMITS = Kernel.Config, Protocol.LIMITS
local HALF_WIDTH_M, HALF_HEIGHT_M = Config.ARENA.WIDTH_M / 2, Config.ARENA.HEIGHT_M / 2
local CELL_SIZE_M = 10
local GRID_COLS = assert(math.tointeger(Config.ARENA.WIDTH_M / CELL_SIZE_M))
local GRID_ROWS = assert(math.tointeger(Config.ARENA.HEIGHT_M / CELL_SIZE_M))
local CELL_COUNT = GRID_COLS * GRID_ROWS
local MAX_SNAKES = assert(math.tointeger(LIMITS.MAX_SNAKES))
local MAX_SEGMENTS = assert(math.tointeger(LIMITS.MAX_SEGMENTS))
local MAX_PICKUPS = assert(math.tointeger(LIMITS.MAX_PICKUPS))
local MAX_PLACED = assert(math.tointeger(LIMITS.MAX_PLACED))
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
local SpatialGrid = {
  CELL_SIZE_M = CELL_SIZE_M, GRID_COLS = GRID_COLS, GRID_ROWS = GRID_ROWS, SEGMENT_STRIDE = MAX_SEGMENTS,
}
SpatialGrid.__index = SpatialGrid

local function zero_array(size)
  local array = {}
  for i = 1, size do array[i] = 0 end
  return array
end

local function coord_to_cell(coord_m, half_m, upper)
  local cell = math.floor((coord_m + half_m) / CELL_SIZE_M) + 1
  if cell < 1 then return 1 end
  if cell > upper then return upper end
  return math.tointeger(cell) or 1
end

function SpatialGrid.cell_index(x_m, y_m)
  local col = coord_to_cell(x_m, HALF_WIDTH_M, GRID_COLS)
  local row = coord_to_cell(y_m, HALF_HEIGHT_M, GRID_ROWS)
  return math.tointeger((row - 1) * GRID_COLS + col) or 1
end

function SpatialGrid.cell_range(x_m, y_m, radius_m)
  return coord_to_cell(x_m - radius_m, HALF_WIDTH_M, GRID_COLS),
    coord_to_cell(x_m + radius_m, HALF_WIDTH_M, GRID_COLS),
    coord_to_cell(y_m - radius_m, HALF_HEIGHT_M, GRID_ROWS),
    coord_to_cell(y_m + radius_m, HALF_HEIGHT_M, GRID_ROWS)
end

---@return SpatialGrid
function SpatialGrid.new()
  return setmetatable({
    head_head = zero_array(CELL_COUNT), segment_head = zero_array(CELL_COUNT),
    pickup_head = zero_array(CELL_COUNT), placed_head = zero_array(CELL_COUNT),
    perimeter_cells = zero_array(CELL_COUNT),
    head_next = zero_array(MAX_SNAKES), candidate_stamp = zero_array(MAX_SNAKES),
    candidate_slots = zero_array(MAX_SNAKES), head_death_flag = zero_array(MAX_SNAKES),
    head_best_distance_sq = zero_array(MAX_SNAKES), head_best_killer_id = zero_array(MAX_SNAKES),
    head_best_killer_slot = zero_array(MAX_SNAKES),
    pickup_next = zero_array(MAX_PICKUPS), placed_next = zero_array(MAX_PLACED),
    candidate_token = 0, candidate_count = 0,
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
  for i = 1, CELL_COUNT do heads[i] = 0 end
end

local function rebuild_point_list(head, next_links, list, count, require_in_use)
  clear_cell_heads(head)
  if list == nil then return end
  for idx = 1, count do
    local item = list[idx]
    if item ~= nil and (not require_in_use or item.in_use) then
      local cell = SpatialGrid.cell_index(item.x_m, item.y_m)
      next_links[idx] = head[cell] or 0
      head[cell] = idx
    end
  end
end

function SpatialGrid.rebuild_snakes(grid, state)
  local head_head, segment_head = grid.head_head, grid.segment_head
  clear_cell_heads(head_head)
  clear_cell_heads(segment_head)
  local head_next, snakes = grid.head_next, state.snakes
  for slot = 1, state.snake_capacity do
    local snake = snakes[slot]
    if snake ~= nil and snake.in_use and snake.x_m ~= nil and snake.y_m ~= nil then
      local cell = SpatialGrid.cell_index(snake.x_m, snake.y_m)
      head_next[slot] = head_head[cell] or 0
      head_head[cell] = slot
      local segment_count = math.tointeger(snake.segment_count) or 0
      local seg_x, seg_y = snake.segment_x_m, snake.segment_y_m
      if segment_count > 0 and seg_x ~= nil and seg_y ~= nil then
        local seg_next = snake.segment_grid_next
        if seg_next == nil then
          seg_next = zero_array(MAX_SEGMENTS)
          snake.segment_grid_next = seg_next
        end
        local base_entry = assert(math.tointeger((slot - 1) * MAX_SEGMENTS))
        for idx = 1, segment_count do
          local sx, sy = seg_x[idx], seg_y[idx]
          if sx ~= nil and sy ~= nil then
            local seg_cell = SpatialGrid.cell_index(sx, sy)
            seg_next[idx] = segment_head[seg_cell] or 0
            segment_head[seg_cell] = assert(math.tointeger(base_entry + idx))
          end
        end
      end
    end
  end
end

function SpatialGrid.rebuild_pickups(grid, state)
  local pickups = state.pickups
  rebuild_point_list(grid.pickup_head, grid.pickup_next, pickups and pickups.slots or nil, pickups and pickups.capacity or 0, true)
end

function SpatialGrid.rebuild_placed(grid, state)
  local placed = state.placed
  rebuild_point_list(grid.placed_head, grid.placed_next, placed, placed and #placed or 0, false)
end

function SpatialGrid.begin_candidates(grid)
  local token = grid.candidate_token + 1
  if token >= CANDIDATE_TOKEN_LIMIT then
    local stamps = grid.candidate_stamp
    for i = 1, MAX_SNAKES do stamps[i] = 0 end
    token = 1
  end
  grid.candidate_token, grid.candidate_count = token, 0
  return token
end

function SpatialGrid.add_candidate(grid, slot, token)
  local stamps = grid.candidate_stamp
  if stamps[slot] == token then return false end
  stamps[slot] = token
  local count = grid.candidate_count + 1
  grid.candidate_count = count
  grid.candidate_slots[count] = slot
  return true
end

---@return integer[], integer
function SpatialGrid.sort_candidates(grid)
  local slots, count = grid.candidate_slots, grid.candidate_count
  for i = 2, count do
    local value, j = slots[i], i - 1
    while j >= 1 and slots[j] > value do
      slots[j + 1] = slots[j]
      j = j - 1
    end
    slots[j + 1] = value
  end
  return slots, count
end

return SpatialGrid
