-- 伪装地雷：部署于蛇头身后并伪装为 Food5，计时、替换与敌方蛇头触发均由 Config 推导。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Events = require("server.arena.events")
local Collision = require("server.arena.collision")
local SpatialGrid = require("server.arena.spatial_grid")

local Config = Kernel.Config
local SKILL_CONFIG = Config.SKILLS.DisguiseMine
local DISGUISE_MINE_KIND = Protocol.PLACED_KINDS.DISGUISE_MINE
local DISGUISE_MINE_SKILL = Protocol.SKILLS.DISGUISE_MINE
---@type string
local DISGUISE_MINE_DEATH_CAUSE = Protocol.DEATH_CAUSES.DISGUISE_MINE
local PLACE_BEHIND_M = SKILL_CONFIG.PLACE_BEHIND_M
local DURATION_TICKS = assert(math.tointeger(SKILL_CONFIG.DURATION_S * Config.TICK_RATE))
local MAX_ACTIVE_COUNT = assert(math.tointeger(SKILL_CONFIG.MAX_ACTIVE_COUNT))
local DISGUISE_AS = SKILL_CONFIG.DISGUISE_AS
local HALF_WIDTH_M = Config.ARENA.WIDTH_M / 2
local HALF_HEIGHT_M = Config.ARENA.HEIGHT_M / 2
local MAX_HEAD_RADIUS_M = Config.ATTRIBUTES.SIZE.TEMP_MAX_DIAMETER_M / 2
local GRID_COLS = SpatialGrid.GRID_COLS

local DisguiseMine = {}

local function clamp(value, lower, upper)
  if value < lower then
    return lower
  end
  if value > upper then
    return upper
  end
  return value
end

local function push_expire_event(events, tick, entity)
  if events == nil then
    return
  end
  local event = Events.push(events, Protocol.EVENT_TYPES.SKILL_EXPIRE, tick)
  if event ~= nil then
    event.entity_id = entity.entity_id
    event.skill = DISGUISE_MINE_SKILL
    event.x_m = entity.x_m
    event.y_m = entity.y_m
  end
end

local function belongs_to_owner(entity, owner_id, owner_account_id)
  if entity == nil or entity.kind ~= DISGUISE_MINE_KIND then
    return false
  end
  if entity.owner_id == owner_id then
    return true
  end
  return owner_account_id ~= nil and entity.owner_account_id == owner_account_id
end

local function find_oldest_owner_mine(placed, owner_id, owner_account_id)
  local active_count = 0
  local oldest_index = nil
  for i = 1, #placed do
    local entity = placed[i]
    if belongs_to_owner(entity, owner_id, owner_account_id) then
      active_count = active_count + 1
      if oldest_index == nil then
        oldest_index = i
      end
    end
  end
  return active_count, oldest_index
end

local function remove_placed_at(placed, index)
  local count = #placed
  local removed = placed[index]
  for i = index, count - 1 do
    placed[i] = placed[i + 1]
  end
  placed[count] = nil
  return removed
end

---@param state SimulationState
---@param snake table
---@param events SnakeEventQueue?
---@param first_active_tick integer?
---@return boolean
function DisguiseMine.cast(state, snake, events, first_active_tick)
  if state == nil or snake == nil then
    return false
  end
  local placed = state.placed
  if placed == nil then
    placed = {}
    state.placed = placed
  end
  if state.next_entity_id == nil
    or state.next_entity_id > Protocol.LIMITS.MAX_ENTITY_ID
  then
    return false
  end
  local active_count, oldest_index = find_oldest_owner_mine(
    placed,
    snake.entity_id,
    snake.account_id
  )
  local should_evict = active_count >= MAX_ACTIVE_COUNT and oldest_index ~= nil
  if not should_evict and #placed >= Protocol.LIMITS.MAX_PLACED then
    return false
  end
  if should_evict then
    local evicted = remove_placed_at(placed, oldest_index)
    if evicted ~= nil then
      push_expire_event(events, state.tick, evicted)
    end
  end

  local target_x_m = clamp(
    snake.x_m - math.cos(snake.heading_rad) * PLACE_BEHIND_M,
    -HALF_WIDTH_M,
    HALF_WIDTH_M
  )
  local target_y_m = clamp(
    snake.y_m - math.sin(snake.heading_rad) * PLACE_BEHIND_M,
    -HALF_HEIGHT_M,
    HALF_HEIGHT_M
  )
  local entity_id = state.next_entity_id
  state.next_entity_id = entity_id + 1
  snake.held_skill = nil
  local active_from_tick = first_active_tick or state.tick

  placed[#placed + 1] = {
    entity_id = entity_id,
    kind = DISGUISE_MINE_KIND,
    owner_id = snake.entity_id,
    owner_kind = snake.kind,
    owner_account_id = snake.account_id,
    created_tick = state.tick,
    color_index = snake.color_index,
    x_m = target_x_m,
    y_m = target_y_m,
    radius_m = 0,
    remaining_ticks = DURATION_TICKS,
    activation_ticks = 0,
    active_from_tick = active_from_tick,
    expires_tick = active_from_tick + DURATION_TICKS,
    disguise_as = DISGUISE_AS,
  }

  if events ~= nil then
    local event = Events.push(events, Protocol.EVENT_TYPES.SKILL_CAST, state.tick)
    if event ~= nil then
      event.entity_id = snake.entity_id
      event.skill = DISGUISE_MINE_SKILL
      event.x_m = snake.x_m
      event.y_m = snake.y_m
      event.heading_rad = snake.heading_rad
      event.target_x_m = target_x_m
      event.target_y_m = target_y_m
      event.radius_m = 0
      event.duration_ticks = DURATION_TICKS
    end
  end
  return true
end

---@param state SimulationState
---@param events SnakeEventQueue?
---@param tick integer?
function DisguiseMine.advance(state, events, tick)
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
      if entity.kind == DISGUISE_MINE_KIND then
        if tick == nil or tick > (entity.active_from_tick or entity.created_tick) then
          entity.remaining_ticks = entity.remaining_ticks - 1
          if entity.remaining_ticks <= 0 then
            expired = true
            push_expire_event(events, state.tick, entity)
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

local function is_head_touching_mine(snake, mine, tick)
  local dx_m = mine.x_m - snake.x_m
  local dy_m = mine.y_m - snake.y_m
  local radius_m = Collision.effective_radius_m(snake, tick)
  return dx_m * dx_m + dy_m * dy_m <= radius_m * radius_m
end

---@param state SimulationState
---@param events SnakeEventQueue?
function DisguiseMine.resolve_triggers(state, events)
  local placed = state.placed
  if placed == nil or #placed == 0 then
    return
  end
  local grid = SpatialGrid.ensure(state)
  SpatialGrid.rebuild_snakes(grid, state)
  local head_head = grid.head_head
  local head_next = grid.head_next
  local snakes = state.snakes
  local write_index = 0
  local count = #placed
  local marked_death = false
  for read_index = 1, count do
    local entity = placed[read_index]
    if entity ~= nil then
      local detonated = false
      if entity.kind == DISGUISE_MINE_KIND
        and entity.remaining_ticks > 0
        and (entity.expires_tick == nil or state.tick < entity.expires_tick)
      then
        local owner_id = entity.owner_id
        local best_slot = 0
        ---@type table?
        local best_snake = nil
        local min_column, max_column, min_row, max_row = SpatialGrid.cell_range(
          entity.x_m,
          entity.y_m,
          MAX_HEAD_RADIUS_M
        )
        for row = min_row, max_row do
          local row_offset = (row - 1) * GRID_COLS
          for column = min_column, max_column do
            local snake_slot = head_head[row_offset + column] or 0
            while snake_slot ~= 0 do
              if best_slot == 0 or snake_slot < best_slot then
                local snake = snakes[snake_slot]
                if snake ~= nil
                  and snake.in_use
                  and snake.pending_death_cause == nil
                  and not belongs_to_owner(entity, snake.entity_id, snake.account_id)
                  and not Collision.is_invulnerable(snake, state.tick)
                  and is_head_touching_mine(snake, entity, state.tick)
                then
                  best_slot = snake_slot
                  best_snake = snake
                end
              end
              snake_slot = head_next[snake_slot] or 0
            end
          end
        end
        if best_snake ~= nil then
          if events ~= nil then
            local hit = Events.push(events, Protocol.EVENT_TYPES.SKILL_HIT, state.tick)
            if hit ~= nil then
              hit.entity_id = owner_id
              hit.victim_id = best_snake.entity_id
              hit.skill = DISGUISE_MINE_SKILL
              hit.x_m = entity.x_m
              hit.y_m = entity.y_m
              hit.score_delta = -(math.tointeger(best_snake.score) or 0)
            end
          end
          Collision.mark_death_by(
            best_snake,
            DISGUISE_MINE_DEATH_CAUSE,
            owner_id,
            entity.owner_kind,
            entity.owner_account_id
          )
          marked_death = true
          detonated = true
        end
      end
      if not detonated then
        write_index = write_index + 1
        placed[write_index] = entity
      end
    end
  end
  for i = write_index + 1, count do
    placed[i] = nil
  end
  -- 阶段④已判死即结算移除，避免阶段⑤碰撞仍把已死蛇身当活体并给已死属主记击杀。
  if marked_death then
    Collision.settle_deaths(state, events)
  end
end

return DisguiseMine
