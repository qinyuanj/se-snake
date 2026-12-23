-- 手术刀：瞬发前方矩形斩击，命中蛇头直接击杀，仅命中蛇身自最靠前节起斩断并爆出 Food10。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Events = require("server.arena.events")
local Collision = require("server.arena.collision")
local DropPool = require("server.arena.drop_pool")
local SpatialGrid = require("server.arena.spatial_grid")

local Config = Kernel.Config
local Formulas = Kernel.Formulas
local MAX_SEGMENTS = Protocol.LIMITS.MAX_SEGMENTS
local SKILL_CONFIG = Config.SKILLS.Scalpel
local LENGTH_M = SKILL_CONFIG.LENGTH_M
local WIDTH_M = SKILL_CONFIG.WIDTH_M
local HALF_WIDTH_M = SKILL_CONFIG.HALF_WIDTH_M
local SLASH_EFFECT_TICKS = assert(math.tointeger(
  SKILL_CONFIG.SLASH_EFFECT_DURATION_S * Config.TICK_RATE
))
local SLASH_QUERY_RADIUS_M = math.sqrt(LENGTH_M * LENGTH_M + HALF_WIDTH_M * HALF_WIDTH_M)
local GRID_COLS = SpatialGrid.GRID_COLS
local SEGMENT_STRIDE = SpatialGrid.SEGMENT_STRIDE

local Scalpel = {}

local function is_point_in_slash(origin_x_m, origin_y_m, dir_x_m, dir_y_m, target_x_m, target_y_m)
  local dx_m = target_x_m - origin_x_m
  local dy_m = target_y_m - origin_y_m
  local forward_m = dx_m * dir_x_m + dy_m * dir_y_m
  if forward_m < 0 or forward_m > LENGTH_M then
    return false
  end
  local lateral_m = dy_m * dir_x_m - dx_m * dir_y_m
  return math.abs(lateral_m) <= HALF_WIDTH_M
end

local function find_first_cut_segment(victim, origin_x_m, origin_y_m, dir_x_m, dir_y_m)
  local segment_count = math.tointeger(victim.segment_count) or 0
  local segment_x_m = victim.segment_x_m
  local segment_y_m = victim.segment_y_m
  if segment_x_m == nil or segment_y_m == nil then
    return nil
  end
  for i = 1, segment_count do
    local x_m = segment_x_m[i]
    local y_m = segment_y_m[i]
    if x_m ~= nil
      and y_m ~= nil
      and is_point_in_slash(origin_x_m, origin_y_m, dir_x_m, dir_y_m, x_m, y_m)
    then
      return i, x_m, y_m
    end
  end
  return nil
end

local function cut_body(state, events, caster, victim, first_index, hit_x_m, hit_y_m)
  local total_segments = math.tointeger(victim.segment_count) or 0
  local cut_count = total_segments - first_index + 1
  local score_delta = -cut_count * Config.SCORE.PER_SEGMENT
  if events ~= nil then
    local hit = Events.push(events, Protocol.EVENT_TYPES.SKILL_HIT, state.tick)
    if hit ~= nil then
      hit.entity_id = caster.entity_id
      hit.victim_id = victim.entity_id
      hit.skill = Protocol.SKILLS.SCALPEL
      hit.x_m = hit_x_m
      hit.y_m = hit_y_m
      hit.score_delta = score_delta
    end
  end
  local segment_x_m = victim.segment_x_m
  local segment_y_m = victim.segment_y_m
  for i = first_index, total_segments do
    local x_m = victim.x_m
    local y_m = victim.y_m
    if segment_x_m ~= nil and segment_y_m ~= nil then
      x_m = segment_x_m[i] or x_m
      y_m = segment_y_m[i] or y_m
    end
    DropPool.spawn_food10(state, events, x_m, y_m, victim.entity_id, 0, 0)
  end
  local previous_score = victim.score
  victim.score = previous_score + score_delta
  local remaining_segments = math.tointeger(Formulas.segmentsFromScore(victim.score)) or 0
  if remaining_segments < 0 then
    remaining_segments = 0
  elseif remaining_segments > MAX_SEGMENTS then
    remaining_segments = MAX_SEGMENTS
  end
  victim.segment_count = remaining_segments
  return previous_score
end

---@param state SimulationState
---@param snake table
---@param events SnakeEventQueue?
---@return boolean
function Scalpel.cast(state, snake, events)
  if state == nil or snake == nil or state.effects == nil then
    return false
  end
  local slot = state.effects:allocate(state)
  if slot == nil then
    return false
  end
  slot.kind = Protocol.EFFECT_KINDS.SCALPEL_SLASH
  slot.owner_id = snake.entity_id
  slot.x_m = snake.x_m
  slot.y_m = snake.y_m
  slot.heading_rad = snake.heading_rad
  slot.length_m = LENGTH_M
  slot.width_m = WIDTH_M
  slot.remaining_ticks = SLASH_EFFECT_TICKS
  slot.created_tick = state.tick
  snake.held_skill = nil
  if events ~= nil then
    local event = Events.push(events, Protocol.EVENT_TYPES.SKILL_CAST, state.tick)
    if event ~= nil then
      event.entity_id = snake.entity_id
      event.skill = Protocol.SKILLS.SCALPEL
      event.x_m = snake.x_m
      event.y_m = snake.y_m
      event.heading_rad = snake.heading_rad
      event.length_m = LENGTH_M
      event.width_m = WIDTH_M
      event.duration_ticks = SLASH_EFFECT_TICKS
    end
  end
  local origin_x_m = snake.x_m
  local origin_y_m = snake.y_m
  local dir_x_m = math.cos(snake.heading_rad)
  local dir_y_m = math.sin(snake.heading_rad)
  local grid = SpatialGrid.ensure(state)
  SpatialGrid.rebuild_snakes(grid, state)
  local snakes = state.snakes
  local token = SpatialGrid.begin_candidates(grid)
  local head_head = grid.head_head
  local head_next = grid.head_next
  local segment_head = grid.segment_head
  local min_column, max_column, min_row, max_row = SpatialGrid.cell_range(
    origin_x_m,
    origin_y_m,
    SLASH_QUERY_RADIUS_M
  )
  for row = min_row, max_row do
    local row_offset = (row - 1) * GRID_COLS
    for column = min_column, max_column do
      local cell_index = row_offset + column
      local head_slot = head_head[cell_index] or 0
      while head_slot ~= 0 do
        SpatialGrid.add_candidate(grid, head_slot, token)
        head_slot = head_next[head_slot] or 0
      end
      local entry = segment_head[cell_index] or 0
      while entry ~= 0 do
        local snake_slot = assert(math.tointeger((entry - 1) // SEGMENT_STRIDE + 1))
        local segment_index = assert(math.tointeger((entry - 1) % SEGMENT_STRIDE + 1))
        local victim_snake = snakes[snake_slot]
        local victim_next = victim_snake ~= nil and victim_snake.segment_grid_next or nil
        local next_entry = victim_next ~= nil and (victim_next[segment_index] or 0) or 0
        if victim_snake ~= nil
          and victim_snake.in_use
          and segment_index <= (victim_snake.segment_count or 0)
        then
          SpatialGrid.add_candidate(grid, snake_slot, token)
        end
        entry = next_entry
      end
    end
  end
  local candidates, candidate_count = SpatialGrid.sort_candidates(grid)
  local has_death = false
  for candidate_index = 1, candidate_count do
    local candidate_slot = candidates[candidate_index] or 0
    local victim = snakes[candidate_slot]
    if victim ~= nil
      and victim.in_use
      and victim.entity_id ~= snake.entity_id
      and victim.pending_death_cause == nil
      and not Collision.is_invulnerable(victim, state.tick)
    then
      if is_point_in_slash(origin_x_m, origin_y_m, dir_x_m, dir_y_m, victim.x_m, victim.y_m) then
        Collision.mark_death_by(
          victim,
          Protocol.DEATH_CAUSES.SCALPEL,
          snake.entity_id,
          snake.kind,
          snake.account_id
        )
        has_death = true
      else
        local first_index, hit_x_m, hit_y_m = find_first_cut_segment(
          victim,
          origin_x_m,
          origin_y_m,
          dir_x_m,
          dir_y_m
        )
        if first_index ~= nil then
          local previous_score = cut_body(state, events, snake, victim, first_index, hit_x_m, hit_y_m)
          if not Formulas.isAliveAtScore(victim.score) then
            Collision.mark_death_by(
              victim,
              Protocol.DEATH_CAUSES.SCALPEL,
              snake.entity_id,
              snake.kind,
              snake.account_id,
              previous_score
            )
            has_death = true
          end
        end
      end
    end
  end
  if has_death then
    Collision.settle_deaths(state, events)
  end
  return true
end

return Scalpel
