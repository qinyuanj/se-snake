-- DropPool：事件驱动的爆出物池，独立计数、软上限淘汰、整数 tick 过期与受害者拾取冷却。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Events = require("server.arena.events")

local Config = Kernel.Config
local Formulas = Kernel.Formulas
local DROP_POOL_CONFIG = Config.DROP_POOL
---@type string
local DROP_POOL = Protocol.PICKUP_POOLS.DROP
---@type string
local FOOD10 = Protocol.PICKUP_KINDS.FOOD10
---@type string
local SPEED_PICKUP = Protocol.PICKUP_KINDS.SPEED_PICKUP
---@type string
local SIZE_PICKUP = Protocol.PICKUP_KINDS.SIZE_PICKUP
---@type string
local MAGNET_PICKUP = Protocol.PICKUP_KINDS.MAGNET_PICKUP
local SOFT_CAP = assert(math.tointeger(DROP_POOL_CONFIG.SOFT_CAP))
local EVICT_OLDEST = DROP_POOL_CONFIG.EVICT_OLDEST
local LIFETIME_TICKS = assert(math.tointeger(
  DROP_POOL_CONFIG.ITEM_LIFETIME_S * Config.TICK_RATE
))
local HALF_WIDTH_M = Config.ARENA.WIDTH_M / 2
local HALF_HEIGHT_M = Config.ARENA.HEIGHT_M / 2
local STAT_PICKUP_SCATTER_RADIUS_M = DROP_POOL_CONFIG.STAT_PICKUP_SCATTER_RADIUS_M
local GOLDEN_ANGLE_RAD = math.pi * (3 - math.sqrt(5))
---@type { field: string, kind: string }[]
local STAT_DROP_SPECS = {
  { field = "speed_pickup_count", kind = SPEED_PICKUP },
  { field = "size_pickup_count", kind = SIZE_PICKUP },
  { field = "magnet_pickup_count", kind = MAGNET_PICKUP },
}

local DropPool = {}

local function clamp(value, lower, upper)
  if value < lower then
    return lower
  end
  if value > upper then
    return upper
  end
  return value
end

---@param segment_count integer
---@param permanent_body_levels integer
---@return integer
function DropPool.food10_drop_count(segment_count, permanent_body_levels)
  return assert(math.tointeger(Formulas.deathFood10DropCount(
    segment_count,
    permanent_body_levels
  )))
end

---@param pickup_count integer
---@return integer
function DropPool.stat_pickup_drop_count(pickup_count)
  return assert(math.tointeger(Formulas.statPickupDropCount(pickup_count)))
end

---@param pickup table?
---@param entity_id integer?
---@return boolean
function DropPool.is_in_cooldown(pickup, entity_id)
  if pickup == nil or entity_id == nil then
    return false
  end
  local cooldown_entity_id = pickup.cooldown_entity_id
  if cooldown_entity_id == nil or cooldown_entity_id == 0 or cooldown_entity_id ~= entity_id then
    return false
  end
  local cooldown_ticks = pickup.cooldown_ticks
  return cooldown_ticks ~= nil and cooldown_ticks > 0
end

-- 写入指定拾取物对某受害者的拾取冷却；冷却 tick 为整数，0 表示清除。
---@param state SimulationState
---@param pickup_id integer
---@param entity_id integer
---@param cooldown_ticks integer
---@return boolean
function DropPool.set_pickup_cooldown(state, pickup_id, entity_id, cooldown_ticks)
  if state == nil or state.pickups == nil then
    return false
  end
  return state.pickups:apply_cooldown(pickup_id, entity_id, cooldown_ticks, state.tick)
end

---@param state SimulationState
---@param events SnakeEventQueue?
---@param pickup_kind string
---@param x_m number
---@param y_m number
---@param source_entity_id integer?
---@param cooldown_entity_id integer?
---@param cooldown_ticks integer?
---@return integer?
function DropPool.spawn(
  state,
  events,
  pickup_kind,
  x_m,
  y_m,
  source_entity_id,
  cooldown_entity_id,
  cooldown_ticks
)
  local pickups = state.pickups
  if pickups.drop_count >= SOFT_CAP then
    if not EVICT_OLDEST or pickups:evict_oldest(DROP_POOL) == nil then
      return nil
    end
  end
  local clamped_x_m = clamp(x_m, -HALF_WIDTH_M, HALF_WIDTH_M)
  local clamped_y_m = clamp(y_m, -HALF_HEIGHT_M, HALF_HEIGHT_M)
  local slot = pickups:add(
    state,
    pickup_kind,
    clamped_x_m,
    clamped_y_m,
    DROP_POOL,
    LIFETIME_TICKS,
    cooldown_entity_id,
    cooldown_ticks
  )
  if slot == nil then
    return nil
  end
  if events ~= nil then
    local event = Events.push(events, Protocol.EVENT_TYPES.DROP, state.tick)
    if event ~= nil then
      event.pickup_id = slot.entity_id
      event.pickup_kind = pickup_kind
      event.x_m = slot.x_m
      event.y_m = slot.y_m
      local source = math.tointeger(source_entity_id) or 0
      if source > 0 then
        event.source_entity_id = source
      end
    end
  end
  return slot.entity_id
end

---@param state SimulationState
---@param events SnakeEventQueue?
---@param x_m number
---@param y_m number
---@param source_entity_id integer?
---@param cooldown_entity_id integer?
---@param cooldown_ticks integer?
---@return integer?
function DropPool.spawn_food10(
  state,
  events,
  x_m,
  y_m,
  source_entity_id,
  cooldown_entity_id,
  cooldown_ticks
)
  return DropPool.spawn(
    state,
    events,
    FOOD10,
    x_m,
    y_m,
    source_entity_id,
    cooldown_entity_id,
    cooldown_ticks
  )
end

-- 在第⑨阶段推进过期与冷却；同 tick 新建或刷新的计时跳过首拍，保证完整生命周期。
---@param state SimulationState
---@param tick integer?
function DropPool.advance_timers(state, tick)
  local pickups = state.pickups
  for i = 1, pickups.capacity do
    local slot = pickups.slots[i]
    if slot ~= nil and slot.in_use then
      local removed = false
      if slot.pool == DROP_POOL then
        if tick == nil or slot.expires_start_tick ~= tick then
          local remaining = slot.expires_in_ticks - 1
          if remaining <= 0 then
            pickups:remove_at(i)
            removed = true
          else
            slot.expires_in_ticks = remaining
          end
        end
      end
      if not removed
        and slot.cooldown_ticks > 0
        and (tick == nil or slot.cooldown_start_tick ~= tick)
      then
        local cooldown = slot.cooldown_ticks - 1
        slot.cooldown_ticks = cooldown
        if cooldown <= 0 then
          slot.cooldown_entity_id = 0
          slot.cooldown_start_tick = 0
        end
      end
    end
  end
end

local DROP_SAFE_MIN_X_M = -HALF_WIDTH_M + Config.NATURAL_SPAWN_POOL.BOUNDARY_MARGIN_M
local DROP_SAFE_MAX_X_M = HALF_WIDTH_M - Config.NATURAL_SPAWN_POOL.BOUNDARY_MARGIN_M
local DROP_SAFE_MIN_Y_M = -HALF_HEIGHT_M + Config.NATURAL_SPAWN_POOL.BOUNDARY_MARGIN_M
local DROP_SAFE_MAX_Y_M = HALF_HEIGHT_M - Config.NATURAL_SPAWN_POOL.BOUNDARY_MARGIN_M

local function spawn_death_drop(state, events, pickup_kind, x_m, y_m, source_entity_id)
  local safe_x_m = clamp(x_m, DROP_SAFE_MIN_X_M, DROP_SAFE_MAX_X_M)
  local safe_y_m = clamp(y_m, DROP_SAFE_MIN_Y_M, DROP_SAFE_MAX_Y_M)
  return DropPool.spawn(state, events, pickup_kind, safe_x_m, safe_y_m, source_entity_id, 0, 0)
end

-- 阵亡掉落：蛇身折损为 Food10，局内属性道具按折损公式爆出同类，永久强化不参与。
---@param state SimulationState
---@param events SnakeEventQueue?
---@param snake table
---@return integer
function DropPool.settle_death(state, events, snake)
  if snake == nil then
    return 0
  end
  local segment_count = math.tointeger(snake.segment_count) or 0
  local permanent_body_levels = math.tointeger(snake.permanent_body_levels) or 0
  local food10_count = DropPool.food10_drop_count(segment_count, permanent_body_levels)
  local spawned = 0
  local segment_x_m = snake.segment_x_m
  local segment_y_m = snake.segment_y_m
  for i = 1, food10_count do
    local x_m = snake.x_m
    local y_m = snake.y_m
    if segment_x_m ~= nil
      and segment_y_m ~= nil
      and i <= segment_count
      and segment_x_m[i] ~= nil
      and segment_y_m[i] ~= nil
    then
      x_m = segment_x_m[i]
      y_m = segment_y_m[i]
    end
    if spawn_death_drop(state, events, FOOD10, x_m, y_m, snake.entity_id) ~= nil then
      spawned = spawned + 1
    end
  end
  local scatter_index = 0
  for i = 1, #STAT_DROP_SPECS do
    local spec = STAT_DROP_SPECS[i]
    local picked_count = math.tointeger(snake[spec.field]) or 0
    local drop_count = DropPool.stat_pickup_drop_count(picked_count)
    for _ = 1, drop_count do
      scatter_index = scatter_index + 1
      local angle_rad = scatter_index * GOLDEN_ANGLE_RAD
      local x_m = snake.x_m + math.cos(angle_rad) * STAT_PICKUP_SCATTER_RADIUS_M
      local y_m = snake.y_m + math.sin(angle_rad) * STAT_PICKUP_SCATTER_RADIUS_M
      if spawn_death_drop(state, events, spec.kind, x_m, y_m, snake.entity_id) ~= nil then
        spawned = spawned + 1
      end
    end
  end
  if snake.held_skill ~= nil then
    local held_drop_count = assert(math.tointeger(DROP_POOL_CONFIG.HELD_SKILL_DROP_COUNT))
    for _ = 1, held_drop_count do
      if spawn_death_drop(
        state,
        events,
        snake.held_skill,
        snake.x_m,
        snake.y_m,
        snake.entity_id
      ) ~= nil then
        spawned = spawned + 1
      end
    end
  end
  return spawned
end

return DropPool
