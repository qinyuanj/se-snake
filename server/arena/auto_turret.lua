-- AutoTurret 自动炮台：脚下放置、整数 tick 节拍攻击与到期清理。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Events = require("server.arena.events")
local Collision = require("server.arena.collision")
local DropPool = require("server.arena.drop_pool")
local Movement = require("server.arena.movement")
local SpatialGrid = require("server.arena.spatial_grid")

local Config = Kernel.Config
local Formulas = Kernel.Formulas
local SKILL_CONFIG = Config.SKILLS.AutoTurret
local AUTO_TURRET_KIND = Protocol.PLACED_KINDS.AUTO_TURRET
local AUTO_TURRET_SKILL = Protocol.SKILLS.AUTO_TURRET

local DURATION_TICKS = assert(math.tointeger(SKILL_CONFIG.DURATION_S * Config.TICK_RATE))
local ATTACK_RADIUS_M = SKILL_CONFIG.ATTACK_RADIUS_M
local MAX_ACTIVE_COUNT = assert(math.tointeger(SKILL_CONFIG.MAX_ACTIVE_COUNT))
local SCORE_DAMAGE = assert(math.tointeger(SKILL_CONFIG.SCORE_DAMAGE))
local DROP_FOOD10_COUNT = assert(math.tointeger(SKILL_CONFIG.DROP_FOOD10_COUNT))
local VICTIM_PICKUP_COOLDOWN_TICKS = assert(math.tointeger(
  SKILL_CONFIG.VICTIM_PICKUP_COOLDOWN_S * Config.TICK_RATE
))
local ATTACK_INTERVAL_HALF_TICKS = assert(math.tointeger(
  SKILL_CONFIG.ATTACK_INTERVAL_S * Config.TICK_RATE * 2
))
-- 0.25 s 在 30 Hz 下折合 7.5 tick，以 8/7 tick 整数交替等价调度，避免浮点累加。
local SHORT_INTERVAL_TICKS = ATTACK_INTERVAL_HALF_TICKS // 2
local LONG_INTERVAL_TICKS = SHORT_INTERVAL_TICKS + (ATTACK_INTERVAL_HALF_TICKS % 2)
local MAX_SEGMENTS = Protocol.LIMITS.MAX_SEGMENTS
local GRID_COLS = SpatialGrid.GRID_COLS
local SEGMENT_STRIDE = SpatialGrid.SEGMENT_STRIDE

local AutoTurret = {}

---@param entity table
---@return integer
local function next_interval_ticks(entity)
  local phase = entity.attack_phase or 0
  if phase == 0 then
    return LONG_INTERVAL_TICKS
  end
  return SHORT_INTERVAL_TICKS
end

---@param entity table
local function advance_attack_phase(entity)
  entity.attack_phase = ((entity.attack_phase or 0) + 1) % 2
end

---@param entity table?
---@param owner_id integer
---@param owner_account_id string?
---@return boolean
local function belongs_to_owner(entity, owner_id, owner_account_id)
  if entity == nil or entity.kind ~= AUTO_TURRET_KIND then
    return false
  end
  if entity.owner_id == owner_id then
    return true
  end
  return owner_account_id ~= nil and entity.owner_account_id == owner_account_id
end

---@param entity table
---@param snake table?
---@return boolean
local function is_enemy_snake(entity, snake)
  if snake == nil or not snake.in_use or snake.pending_death_cause ~= nil then
    return false
  end
  if snake.entity_id == entity.owner_id then
    return false
  end
  if entity.owner_account_id ~= nil and snake.account_id == entity.owner_account_id then
    return false
  end
  return true
end

---@param state SimulationState
---@param entity table
---@param grid SpatialGrid
---@return table?, number?, number?
local function find_target(state, entity, grid)
  local snakes = state.snakes
  local x_m = entity.x_m
  local y_m = entity.y_m
  local radius_m = entity.radius_m
  local radius_sq = radius_m * radius_m
  local min_column, max_column, min_row, max_row = SpatialGrid.cell_range(
    x_m,
    y_m,
    radius_m
  )
  local segment_head = grid.segment_head

  ---@type table?
  local best_segment_owner = nil
  local best_segment_x_m = 0
  local best_segment_y_m = 0
  local best_segment_owner_id = math.huge
  local best_segment_index = math.huge
  local best_segment_dist_sq = math.huge

  for row = min_row, max_row do
    local row_offset = (row - 1) * GRID_COLS
    for column = min_column, max_column do
      local entry = segment_head[row_offset + column] or 0
      while entry ~= 0 do
        local snake_slot = (entry - 1) // SEGMENT_STRIDE + 1
        local segment_index = (entry - 1) % SEGMENT_STRIDE + 1
        local snake = snakes[snake_slot]
        local snake_grid_next = snake ~= nil and snake.segment_grid_next or nil
        local next_entry = snake_grid_next ~= nil
          and (snake_grid_next[segment_index] or 0) or 0
        if snake ~= nil and is_enemy_snake(entity, snake) then
          local segment_count = snake.segment_count or 0
          if segment_index <= segment_count then
            local segment_x_m = snake.segment_x_m
            local segment_y_m = snake.segment_y_m
            local sx = segment_x_m ~= nil and segment_x_m[segment_index] or nil
            local sy = segment_y_m ~= nil and segment_y_m[segment_index] or nil
            if sx ~= nil and sy ~= nil then
              local dx_m = sx - x_m
              local dy_m = sy - y_m
              local dist_sq = dx_m * dx_m + dy_m * dy_m
              if dist_sq <= radius_sq then
                local entity_id = snake.entity_id
                if dist_sq < best_segment_dist_sq
                  or (dist_sq == best_segment_dist_sq
                    and (entity_id < best_segment_owner_id
                      or (entity_id == best_segment_owner_id
                        and segment_index < best_segment_index)))
                then
                  best_segment_dist_sq = dist_sq
                  best_segment_owner_id = entity_id
                  best_segment_index = segment_index
                  best_segment_owner = snake
                  best_segment_x_m = sx
                  best_segment_y_m = sy
                end
              end
            end
          end
        end
        entry = next_entry
      end
    end
  end

  if best_segment_owner ~= nil then
    return best_segment_owner, best_segment_x_m, best_segment_y_m
  end

  ---@type table?
  local best_head = nil
  local best_head_id = math.huge
  local best_head_dist_sq = math.huge
  local head_head = grid.head_head
  local head_next = grid.head_next
  for row = min_row, max_row do
    local row_offset = (row - 1) * GRID_COLS
    for column = min_column, max_column do
      local snake_slot = head_head[row_offset + column] or 0
      while snake_slot ~= 0 do
        local snake = snakes[snake_slot]
        if snake ~= nil and is_enemy_snake(entity, snake) then
          local dx_m = snake.x_m - x_m
          local dy_m = snake.y_m - y_m
          local dist_sq = dx_m * dx_m + dy_m * dy_m
          if dist_sq <= radius_sq
            and (dist_sq < best_head_dist_sq
              or (dist_sq == best_head_dist_sq and snake.entity_id < best_head_id))
          then
            best_head = snake
            best_head_id = snake.entity_id
            best_head_dist_sq = dist_sq
          end
        end
        snake_slot = head_next[snake_slot] or 0
      end
    end
  end
  if best_head ~= nil then
    return best_head, best_head.x_m, best_head.y_m
  end
  return nil
end

---@param state SimulationState
---@param entity table
---@param events SnakeEventQueue?
---@param victim table
---@param hit_x_m number
---@param hit_y_m number
---@return boolean
local function apply_hit(state, entity, events, victim, hit_x_m, hit_y_m)
  if Collision.is_invulnerable(victim, state.tick) then
    return false
  end
  local previous_score = victim.score
  local score = previous_score - SCORE_DAMAGE
  victim.score = score
  local segment_count = Formulas.segmentsFromScore(score)
  if segment_count > MAX_SEGMENTS then
    segment_count = MAX_SEGMENTS
  elseif segment_count < 0 then
    segment_count = 0
  end
  victim.segment_count = segment_count
  Movement.sync_segments(victim, nil, state.tick)

  if events ~= nil then
    local event = Events.push(events, Protocol.EVENT_TYPES.SKILL_HIT, state.tick)
    if event ~= nil then
      event.entity_id = entity.entity_id
      event.victim_id = victim.entity_id
      event.skill = AUTO_TURRET_SKILL
      event.x_m = hit_x_m
      event.y_m = hit_y_m
      event.score_delta = -SCORE_DAMAGE
    end
  end
  for _ = 1, DROP_FOOD10_COUNT do
    DropPool.spawn_food10(
      state,
      events,
      hit_x_m,
      hit_y_m,
      victim.entity_id,
      victim.entity_id,
      VICTIM_PICKUP_COOLDOWN_TICKS
    )
  end
  if not Formulas.isAliveAtScore(score) then
    Collision.mark_death_by(
      victim,
      Protocol.DEATH_CAUSES.AUTO_TURRET,
      entity.owner_id,
      entity.owner_kind,
      entity.owner_account_id,
      previous_score
    )
    Collision.settle_deaths(state, events)
  end
  return true
end

---@param state SimulationState
---@param snake table
---@param events SnakeEventQueue?
---@param first_active_tick integer?
---@return boolean
function AutoTurret.cast(state, snake, events, first_active_tick)
  if state == nil or snake == nil then
    return false
  end
  local placed = state.placed
  if placed == nil then
    placed = {}
    state.placed = placed
  end
  local owner_id = snake.entity_id
  local owner_account_id = snake.account_id
  local owner_turret_count = 0
  ---@type integer?
  local oldest_index = nil
  local oldest_entity_id = math.huge
  for i = 1, #placed do
    local entity = placed[i]
    if belongs_to_owner(entity, owner_id, owner_account_id) then
      owner_turret_count = owner_turret_count + 1
      if entity.entity_id < oldest_entity_id then
        oldest_entity_id = entity.entity_id
        oldest_index = i
      end
    end
  end
  ---@type integer?
  local replace_index = nil
  if owner_turret_count >= MAX_ACTIVE_COUNT then
    replace_index = oldest_index
  end
  local effective_placed_count = #placed
  if replace_index ~= nil then
    effective_placed_count = effective_placed_count - 1
  end
  if effective_placed_count >= Protocol.LIMITS.MAX_PLACED
    or state.next_entity_id == nil
    or state.next_entity_id > Protocol.LIMITS.MAX_ENTITY_ID
  then
    return false
  end
  if replace_index ~= nil then
    table.remove(placed, replace_index)
  end

  local entity_id = state.next_entity_id
  state.next_entity_id = entity_id + 1
  snake.held_skill = nil
  local active_from_tick = first_active_tick or state.tick

  placed[#placed + 1] = {
    entity_id = entity_id,
    kind = AUTO_TURRET_KIND,
    owner_id = owner_id,
    owner_kind = snake.kind,
    owner_account_id = owner_account_id,
    color_index = snake.color_index,
    x_m = snake.x_m,
    y_m = snake.y_m,
    radius_m = ATTACK_RADIUS_M,
    remaining_ticks = DURATION_TICKS,
    activation_ticks = 0,
    cooldown_ticks = 0,
    cooldown_updated_tick = 0,
    created_tick = state.tick,
    active_from_tick = active_from_tick,
    expires_tick = active_from_tick + DURATION_TICKS,
    attack_phase = 0,
  }

  if events ~= nil then
    local event = Events.push(events, Protocol.EVENT_TYPES.SKILL_CAST, state.tick)
    if event ~= nil then
      event.entity_id = snake.entity_id
      event.skill = AUTO_TURRET_SKILL
      event.x_m = snake.x_m
      event.y_m = snake.y_m
      event.heading_rad = snake.heading_rad
      event.target_x_m = snake.x_m
      event.target_y_m = snake.y_m
      event.radius_m = ATTACK_RADIUS_M
      event.duration_ticks = DURATION_TICKS
    end
  end
  return true
end

---@param state SimulationState
---@param events SnakeEventQueue?
---@param tick integer?
function AutoTurret.advance(state, events, tick)
  local placed = state.placed
  if placed == nil then
    return
  end
  local write_index = 0
  local count = #placed
  for read_index = 1, count do
    local entity = placed[read_index]
    if entity ~= nil then
      local expired = false
      if entity.kind == AUTO_TURRET_KIND then
        if tick == nil or tick > (entity.active_from_tick or entity.created_tick) then
          local remaining = entity.remaining_ticks - 1
          if remaining <= 0 then
            expired = true
            if events ~= nil then
              local event = Events.push(events, Protocol.EVENT_TYPES.SKILL_EXPIRE, state.tick)
              if event ~= nil then
                event.entity_id = entity.entity_id
                event.skill = AUTO_TURRET_SKILL
                event.x_m = entity.x_m
                event.y_m = entity.y_m
              end
            end
          else
            entity.remaining_ticks = remaining
            if entity.cooldown_ticks > 0
              and entity.cooldown_updated_tick ~= tick
            then
              entity.cooldown_ticks = entity.cooldown_ticks - 1
            end
          end
        end
      end
      if not expired then
        write_index = write_index + 1
        placed[write_index] = entity
      end
    end
  end
  for i = write_index + 1, count do
    placed[i] = nil
  end
end

---@param state SimulationState
---@param events SnakeEventQueue?
function AutoTurret.step(state, events)
  local placed = state.placed
  if placed == nil then
    return
  end
  local grid = SpatialGrid.ensure(state)
  SpatialGrid.rebuild_snakes(grid, state)
  local tick = state.tick
  for index = 1, #placed do
    local entity = placed[index]
    if entity ~= nil
      and entity.kind == AUTO_TURRET_KIND
      and entity.remaining_ticks > 0
      and (entity.expires_tick == nil or tick < entity.expires_tick)
      and entity.cooldown_ticks <= 1
    then
      entity.cooldown_ticks = next_interval_ticks(entity)
      entity.cooldown_updated_tick = tick
      advance_attack_phase(entity)
      local victim, hit_x_m, hit_y_m = find_target(state, entity, grid)
      if victim ~= nil and hit_x_m ~= nil and hit_y_m ~= nil then
        apply_hit(state, entity, events, victim, hit_x_m, hit_y_m)
      end
    end
  end
end

return AutoTurret
