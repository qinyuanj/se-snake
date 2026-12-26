-- 范围杀伤与斩击技能：InkBomb 抛投、FireRing 扩散与 Scalpel 前方矩形斩击。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local SpatialGrid = require("server.arena.spatial_grid")
local State = require("server.arena.state")
local Pickups = require("server.arena.pickups")
local Collision = require("server.arena.collision")

local Config, Formulas = Kernel.Config, Kernel.Formulas
local Events, clamp = State.Events, State.clamp
local TICK_RATE = Config.TICK_RATE
local HALF_WIDTH_M, HALF_HEIGHT_M = Config.ARENA.WIDTH_M / 2, Config.ARENA.HEIGHT_M / 2
local INK_CFG, FIRE_CFG, SCALPEL_CFG = Config.SKILLS.InkBomb, Config.SKILLS.FireRing, Config.SKILLS.Scalpel
local INK_FLIGHT_TICKS = assert(math.tointeger(INK_CFG.FLIGHT_S * TICK_RATE))
local FIRE_EFFECT_TICKS = assert(math.tointeger(FIRE_CFG.EXPAND_EFFECT_DURATION_S * TICK_RATE))
local SLASH_EFFECT_TICKS = assert(math.tointeger(SCALPEL_CFG.SLASH_EFFECT_DURATION_S * TICK_RATE))
local SCALPEL_LEN_M, SCALPEL_W_M, SCALPEL_HALF_W_M = SCALPEL_CFG.LENGTH_M, SCALPEL_CFG.WIDTH_M, SCALPEL_CFG.HALF_WIDTH_M
local SLASH_QUERY_R_M = math.sqrt(SCALPEL_LEN_M * SCALPEL_LEN_M + SCALPEL_HALF_W_M * SCALPEL_HALF_W_M)
local GRID_COLS, SEGMENT_STRIDE = SpatialGrid.GRID_COLS, SpatialGrid.SEGMENT_STRIDE

local CombatSkills = {}

local function push_cast_event(events, tick, snake, skill, duration_ticks, radius_m, tx, ty, length_m, width_m)
  if events == nil then return end
  local e = Events.push(events, Protocol.EVENT_TYPES.SKILL_CAST, tick)
  if e == nil then return end
  e.entity_id, e.skill = snake.entity_id, skill
  e.x_m, e.y_m, e.heading_rad, e.duration_ticks = snake.x_m, snake.y_m, snake.heading_rad, duration_ticks
  if radius_m ~= nil then e.radius_m = radius_m end
  if tx ~= nil then e.target_x_m, e.target_y_m = tx, ty end
  if length_m ~= nil then e.length_m, e.width_m = length_m, width_m end
end

local function kill_snakes_in_radius(state, events, owner_id, owner_kind, owner_account_id, cx, cy, radius_m, cause)
  local radius_sq, marked = radius_m * radius_m, false
  local grid = SpatialGrid.ensure(state)
  SpatialGrid.rebuild_snakes(grid, state)
  local head_head, head_next, snakes = grid.head_head, grid.head_next, state.snakes
  local min_col, max_col, min_row, max_row = SpatialGrid.cell_range(cx, cy, radius_m)
  for row = min_row, max_row do
    local row_offset = (row - 1) * GRID_COLS
    for col = min_col, max_col do
      local slot = head_head[row_offset + col] or 0
      while slot ~= 0 do
        local victim = snakes[slot]
        if victim ~= nil and victim.in_use and victim.entity_id ~= owner_id
          and victim.pending_death_cause == nil and not Collision.is_invulnerable(victim, state.tick)
        then
          local dx, dy = victim.x_m - cx, victim.y_m - cy
          if dx * dx + dy * dy <= radius_sq then
            Collision.mark_death_by(victim, cause, owner_id, owner_kind, owner_account_id)
            marked = true
          end
        end
        slot = head_next[slot] or 0
      end
    end
  end
  if marked then Collision.settle_deaths(state, events) end
end

function CombatSkills.cast_ink_bomb(state, snake, events)
  local slot = state.projectiles:allocate(state)
  if slot == nil then return false end
  local sx, sy = snake.x_m, snake.y_m
  local tx = clamp(sx + math.cos(snake.heading_rad) * INK_CFG.CAST_DISTANCE_M, -HALF_WIDTH_M, HALF_WIDTH_M)
  local ty = clamp(sy + math.sin(snake.heading_rad) * INK_CFG.CAST_DISTANCE_M, -HALF_HEIGHT_M, HALF_HEIGHT_M)
  slot.kind = Protocol.PROJECTILE_KINDS.INK_BOMB
  slot.owner_id, slot.owner_kind, slot.owner_account_id = snake.entity_id, snake.kind, snake.account_id
  slot.x_m, slot.y_m, slot.start_x_m, slot.start_y_m, slot.target_x_m, slot.target_y_m = sx, sy, sx, sy, tx, ty
  slot.radius_m = INK_CFG.RADIUS_M
  slot.remaining_ticks, slot.total_ticks, slot.created_tick = INK_FLIGHT_TICKS, INK_FLIGHT_TICKS, state.tick
  snake.held_skill = nil
  push_cast_event(events, state.tick, snake, Protocol.SKILLS.INK_BOMB, INK_FLIGHT_TICKS, INK_CFG.RADIUS_M, tx, ty)
  return true
end

function CombatSkills.cast_fire_ring(state, snake, events)
  local slot = state.effects:allocate(state)
  if slot == nil then return false end
  local cx, cy = snake.x_m, snake.y_m
  slot.kind, slot.owner_id, slot.x_m, slot.y_m = Protocol.EFFECT_KINDS.FIRE_RING, snake.entity_id, cx, cy
  slot.radius_m, slot.remaining_ticks, slot.created_tick = FIRE_CFG.RADIUS_M, FIRE_EFFECT_TICKS, state.tick
  snake.held_skill = nil
  push_cast_event(events, state.tick, snake, Protocol.SKILLS.FIRE_RING, FIRE_EFFECT_TICKS, FIRE_CFG.RADIUS_M)
  kill_snakes_in_radius(
    state, events, snake.entity_id, snake.kind, snake.account_id,
    cx, cy, FIRE_CFG.RADIUS_M, Protocol.DEATH_CAUSES.FIRE_RING
  )
  return true
end

local function is_point_in_slash(ox, oy, dir_x, dir_y, tx, ty)
  local dx, dy = tx - ox, ty - oy
  local forward = dx * dir_x + dy * dir_y
  return forward >= 0 and forward <= SCALPEL_LEN_M and math.abs(dy * dir_x - dx * dir_y) <= SCALPEL_HALF_W_M
end

local function find_first_cut_segment(victim, ox, oy, dir_x, dir_y)
  local seg_x, seg_y = victim.segment_x_m, victim.segment_y_m
  if seg_x == nil or seg_y == nil then return nil end
  for i = 1, math.tointeger(victim.segment_count) or 0 do
    local x_m, y_m = seg_x[i], seg_y[i]
    if x_m ~= nil and y_m ~= nil and is_point_in_slash(ox, oy, dir_x, dir_y, x_m, y_m) then
      return i, x_m, y_m
    end
  end
  return nil
end

local function cut_body(state, events, caster, victim, first_index, hit_x_m, hit_y_m)
  local total = math.tointeger(victim.segment_count) or 0
  local score_delta = -(total - first_index + 1) * Config.SCORE.PER_SEGMENT
  if events ~= nil then
    local hit = Events.push(events, Protocol.EVENT_TYPES.SKILL_HIT, state.tick)
    if hit ~= nil then
      hit.entity_id, hit.victim_id, hit.skill = caster.entity_id, victim.entity_id, Protocol.SKILLS.SCALPEL
      hit.x_m, hit.y_m, hit.score_delta = hit_x_m, hit_y_m, score_delta
    end
  end
  local seg_x, seg_y = victim.segment_x_m, victim.segment_y_m
  for i = first_index, total do
    Pickups.spawn_food10(
      state, events, (seg_x and seg_x[i]) or victim.x_m, (seg_y and seg_y[i]) or victim.y_m, victim.entity_id, 0, 0
    )
  end
  local previous_score = victim.score
  victim.score = Formulas.clampLiveScore(previous_score + score_delta)
  victim.segment_count = Formulas.segmentsFromScore(victim.score)
  return previous_score
end

function CombatSkills.cast_scalpel(state, snake, events)
  if state == nil or snake == nil or state.effects == nil then return false end
  local slot = state.effects:allocate(state)
  if slot == nil then return false end
  local ox, oy, heading = snake.x_m, snake.y_m, snake.heading_rad
  slot.kind, slot.owner_id, slot.x_m, slot.y_m, slot.heading_rad =
    Protocol.EFFECT_KINDS.SCALPEL_SLASH, snake.entity_id, ox, oy, heading
  slot.length_m, slot.width_m, slot.remaining_ticks, slot.created_tick =
    SCALPEL_LEN_M, SCALPEL_W_M, SLASH_EFFECT_TICKS, state.tick
  snake.held_skill = nil
  push_cast_event(events, state.tick, snake, Protocol.SKILLS.SCALPEL, SLASH_EFFECT_TICKS, nil, nil, nil, SCALPEL_LEN_M, SCALPEL_W_M)
  local dir_x, dir_y = math.cos(heading), math.sin(heading)
  local grid = SpatialGrid.ensure(state)
  SpatialGrid.rebuild_snakes(grid, state)
  local snakes, token = state.snakes, SpatialGrid.begin_candidates(grid)
  local head_head, head_next, segment_head = grid.head_head, grid.head_next, grid.segment_head
  local min_col, max_col, min_row, max_row = SpatialGrid.cell_range(ox, oy, SLASH_QUERY_R_M)
  for row = min_row, max_row do
    local row_offset = (row - 1) * GRID_COLS
    for col = min_col, max_col do
      local cell = row_offset + col
      local head_slot = head_head[cell] or 0
      while head_slot ~= 0 do
        SpatialGrid.add_candidate(grid, head_slot, token)
        head_slot = head_next[head_slot] or 0
      end
      local entry = segment_head[cell] or 0
      while entry ~= 0 do
        local snake_slot = assert(math.tointeger((entry - 1) // SEGMENT_STRIDE + 1))
        local seg_idx = assert(math.tointeger((entry - 1) % SEGMENT_STRIDE + 1))
        local victim_snake = snakes[snake_slot]
        local victim_next = victim_snake ~= nil and victim_snake.segment_grid_next or nil
        local next_entry = victim_next ~= nil and (victim_next[seg_idx] or 0) or 0
        if victim_snake ~= nil and victim_snake.in_use and seg_idx <= (victim_snake.segment_count or 0) then
          SpatialGrid.add_candidate(grid, snake_slot, token)
        end
        entry = next_entry
      end
    end
  end
  local candidates, count = SpatialGrid.sort_candidates(grid)
  local has_death = false
  for idx = 1, count do
    local victim = snakes[candidates[idx] or 0]
    if victim ~= nil and victim.in_use and victim.entity_id ~= snake.entity_id
      and victim.pending_death_cause == nil and not Collision.is_invulnerable(victim, state.tick)
    then
      if is_point_in_slash(ox, oy, dir_x, dir_y, victim.x_m, victim.y_m) then
        Collision.mark_death_by(victim, Protocol.DEATH_CAUSES.SCALPEL, snake.entity_id, snake.kind, snake.account_id)
        has_death = true
      else
        local first_index, hit_x_m, hit_y_m = find_first_cut_segment(victim, ox, oy, dir_x, dir_y)
        if first_index ~= nil then
          local prev = cut_body(state, events, snake, victim, first_index, hit_x_m, hit_y_m)
          if not Formulas.isAliveAtScore(victim.score) then
            Collision.mark_death_by(victim, Protocol.DEATH_CAUSES.SCALPEL, snake.entity_id, snake.kind, snake.account_id, prev)
            has_death = true
          end
        end
      end
    end
  end
  if has_death then Collision.settle_deaths(state, events) end
  return true
end

local function advance_pool(state, events, pool, tick, is_projectile)
  if pool == nil then return end
  for i = 1, pool.capacity do
    local slot = pool.slots[i]
    if slot ~= nil and slot.in_use and (tick == nil or slot.created_tick ~= tick) then
      local remaining = slot.remaining_ticks - 1
      if remaining > 0 then
        slot.remaining_ticks = remaining
        if is_projectile then
          local ratio = (slot.total_ticks - remaining) / slot.total_ticks
          slot.x_m = slot.start_x_m + (slot.target_x_m - slot.start_x_m) * ratio
          slot.y_m = slot.start_y_m + (slot.target_y_m - slot.start_y_m) * ratio
        end
      else
        local owner_id, owner_kind, owner_account_id = slot.owner_id, slot.owner_kind, slot.owner_account_id
        local tx, ty, radius_m = slot.target_x_m, slot.target_y_m, slot.radius_m
        pool:release_at(i)
        if is_projectile then
          kill_snakes_in_radius(
            state, events, owner_id, owner_kind, owner_account_id, tx, ty, radius_m, Protocol.DEATH_CAUSES.INK_BOMB
          )
        end
      end
    end
  end
end

function CombatSkills.advance(state, events, tick)
  advance_pool(state, events, state.projectiles, tick, true)
  advance_pool(state, events, state.effects, tick, false)
end

return CombatSkills
