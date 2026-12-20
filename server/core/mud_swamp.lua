-- 泥巴沼泽放置与计时：落点、落地延迟、持续时长与到期事件统一由 Config 推导。
local Kernel = require("common.kernel.api")
local Protocol = require("common.protocol.api").Protocol
local Events = require("server.core.events")

local Config = Kernel.Config
local SKILL_CONFIG = Config.SKILLS.MudSwamp
local MUD_SWAMP_KIND = Protocol.PLACED_KINDS.MUD_SWAMP
local MUD_SWAMP_SKILL = Protocol.SKILLS.MUD_SWAMP
local LANDING_TICKS = assert(math.tointeger(SKILL_CONFIG.LANDING_S * Config.TICK_RATE))
local DURATION_TICKS = assert(math.tointeger(SKILL_CONFIG.DURATION_S * Config.TICK_RATE))
local HALF_WIDTH_M = Config.ARENA.WIDTH_M / 2
local HALF_HEIGHT_M = Config.ARENA.HEIGHT_M / 2

local MudSwamp = {}

local function clamp(value, lower, upper)
  if value < lower then
    return lower
  end
  if value > upper then
    return upper
  end
  return value
end

---@param state SimulationState
---@param snake table
---@param events SnakeEventQueue?
---@return boolean
function MudSwamp.cast(state, snake, events)
  if state == nil or snake == nil then
    return false
  end
  local placed = state.placed
  if placed == nil then
    placed = {}
    state.placed = placed
  end
  if #placed >= Protocol.LIMITS.MAX_PLACED
    or state.next_entity_id == nil
    or state.next_entity_id > Protocol.LIMITS.MAX_ENTITY_ID
  then
    return false
  end

  local target_x_m = clamp(
    snake.x_m + math.cos(snake.heading_rad) * SKILL_CONFIG.CAST_DISTANCE_M,
    -HALF_WIDTH_M,
    HALF_WIDTH_M
  )
  local target_y_m = clamp(
    snake.y_m + math.sin(snake.heading_rad) * SKILL_CONFIG.CAST_DISTANCE_M,
    -HALF_HEIGHT_M,
    HALF_HEIGHT_M
  )
  local entity_id = state.next_entity_id
  state.next_entity_id = entity_id + 1
  snake.held_skill = nil

  placed[#placed + 1] = {
    entity_id = entity_id,
    kind = MUD_SWAMP_KIND,
    owner_id = snake.entity_id,
    color_index = snake.color_index,
    x_m = target_x_m,
    y_m = target_y_m,
    radius_m = SKILL_CONFIG.RADIUS_M,
    remaining_ticks = DURATION_TICKS,
    activation_ticks = LANDING_TICKS,
  }

  if events ~= nil then
    local event = Events.push(events, Protocol.EVENT_TYPES.SKILL_CAST, state.tick)
    if event ~= nil then
      event.entity_id = snake.entity_id
      event.skill = MUD_SWAMP_SKILL
      event.x_m = snake.x_m
      event.y_m = snake.y_m
      event.heading_rad = snake.heading_rad
      event.target_x_m = target_x_m
      event.target_y_m = target_y_m
      event.radius_m = SKILL_CONFIG.RADIUS_M
      event.duration_ticks = DURATION_TICKS
    end
  end
  return true
end

---@param state SimulationState
---@param events SnakeEventQueue?
function MudSwamp.advance(state, events)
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
      if entity.kind == MUD_SWAMP_KIND then
        if entity.activation_ticks > 0 then
          entity.activation_ticks = entity.activation_ticks - 1
        else
          entity.remaining_ticks = entity.remaining_ticks - 1
          if entity.remaining_ticks <= 0 then
            expired = true
            if events ~= nil then
              local event = Events.push(events, Protocol.EVENT_TYPES.SKILL_EXPIRE, state.tick)
              if event ~= nil then
                event.entity_id = entity.entity_id
                event.skill = MUD_SWAMP_SKILL
                event.x_m = entity.x_m
                event.y_m = entity.y_m
              end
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
function MudSwamp.update_slowed(state)
  local placed = state.placed
  local snakes = state.snakes
  local capacity = state.snake_capacity
  for i = 1, capacity do
    local snake = snakes[i]
    if snake ~= nil and snake.in_use and not snake.leaving then
      local slowed = false
      if placed ~= nil
        and #placed > 0
        and (snake.protection_ticks or 0) <= 0
        and (snake.golden_bell_ticks or 0) <= 0
      then
        local x_m = snake.x_m
        local y_m = snake.y_m
        local entity_id = snake.entity_id
        for j = 1, #placed do
          local entity = placed[j]
          if entity ~= nil
            and entity.kind == MUD_SWAMP_KIND
            and entity.activation_ticks == 0
            and entity.remaining_ticks > 0
            and entity.owner_id ~= entity_id
          then
            local dx_m = x_m - entity.x_m
            local dy_m = y_m - entity.y_m
            local radius_m = entity.radius_m
            if dx_m * dx_m + dy_m * dy_m <= radius_m * radius_m then
              slowed = true
              break
            end
          end
        end
      end
      snake.mud_slowed = slowed
    elseif snake ~= nil then
      snake.mud_slowed = false
    end
  end
end

return MudSwamp
