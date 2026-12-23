-- 属性结算：永久等级与局内拾取共用基础上限，有效值统一经 Formulas 计算。
local Kernel = require("common.arena_rules.api")

local Config = Kernel.Config
local Formulas = Kernel.Formulas

local Attributes = {}

local STAT_PICKUP_FIELDS = {
  SPEED = { pickup = "speed_pickup_count", permanent = "permanent_speed_levels" },
  SIZE = { pickup = "size_pickup_count", permanent = "permanent_size_levels" },
  MAGNET = { pickup = "magnet_pickup_count", permanent = "permanent_magnet_levels" },
}

local function attributes_of(snake)
  return snake.attributes or snake
end

local function buffs_of(snake)
  return snake.buffs or snake
end

local function buff_active(buffs, ticks_field, expires_field, tick)
  if (buffs[ticks_field] or 0) <= 0 then
    return false
  end
  local expires_tick = buffs[expires_field]
  if tick ~= nil
    and expires_tick ~= nil
    and expires_tick > 0
    and tick >= expires_tick
  then
    return false
  end
  return true
end

local function speed_inputs(snake)
  if snake.speed_pickup_count ~= nil or snake.permanent_speed_levels ~= nil then
    return snake.permanent_speed_levels or 0, snake.speed_pickup_count or 0
  end
  local attributes = attributes_of(snake)
  return attributes.speed_tier or 0, 0
end

local function size_inputs(snake)
  if snake.size_pickup_count ~= nil or snake.permanent_size_levels ~= nil then
    return snake.permanent_size_levels or 0, snake.size_pickup_count or 0
  end
  local attributes = attributes_of(snake)
  return attributes.size_tier or 0, 0
end

local function magnet_inputs(snake)
  if snake.magnet_pickup_count ~= nil or snake.permanent_magnet_levels ~= nil then
    return snake.permanent_magnet_levels or 0, snake.magnet_pickup_count or 0
  end
  local attributes = attributes_of(snake)
  return attributes.magnet_tier or 0, 0
end

---@param snake table
---@return integer
function Attributes.speed_tier(snake)
  local permanent_levels, pickup_count = speed_inputs(snake)
  return Formulas.effectiveBaseTier(
    permanent_levels,
    pickup_count,
    Config.ATTRIBUTES.SPEED.MAX_BASE_TIERS
  )
end

---@param snake table
---@return integer
function Attributes.size_tier(snake)
  local permanent_levels, pickup_count = size_inputs(snake)
  return Formulas.effectiveBaseTier(
    permanent_levels,
    pickup_count,
    Config.ATTRIBUTES.SIZE.MAX_BASE_TIERS
  )
end

---@param snake table
---@return integer
function Attributes.magnet_tier(snake)
  local permanent_levels, pickup_count = magnet_inputs(snake)
  return Formulas.effectiveBaseTier(
    permanent_levels,
    pickup_count,
    Config.ATTRIBUTES.MAGNET.MAX_BASE_TIERS
  )
end

---@param snake table
---@param tick integer?
---@return number
function Attributes.speed_mps(snake, tick)
  local permanent_levels, pickup_count = speed_inputs(snake)
  local buffs = buffs_of(snake)
  return Formulas.effectiveSpeedMps(
    permanent_levels,
    pickup_count,
    buff_active(buffs, "speed_boots_ticks", "speed_boots_expires_tick", tick),
    buffs.mud_slowed == true,
    buff_active(buffs, "golden_bell_ticks", "golden_bell_expires_tick", tick)
  )
end

---@param snake table
---@param tick integer?
---@return number
function Attributes.diameter_m(snake, tick)
  local permanent_levels, pickup_count = size_inputs(snake)
  local buffs = buffs_of(snake)
  return Formulas.effectiveDiameterM(
    permanent_levels,
    pickup_count,
    buff_active(buffs, "giantize_ticks", "giantize_expires_tick", tick)
  )
end

---@param snake table
---@param tick integer?
---@return number
function Attributes.head_collision_radius_m(snake, tick)
  return Attributes.diameter_m(snake, tick) / 2
end

---@param snake table
---@param tick integer?
---@return number
function Attributes.follow_spacing_m(snake, tick)
  local permanent_levels, pickup_count = size_inputs(snake)
  local buffs = buffs_of(snake)
  return Formulas.effectiveFollowSpacingM(
    permanent_levels,
    pickup_count,
    buff_active(buffs, "giantize_ticks", "giantize_expires_tick", tick)
  )
end

---@param snake table
---@param tick integer?
---@return number
function Attributes.magnet_radius_m(snake, tick)
  local permanent_levels, pickup_count = magnet_inputs(snake)
  local buffs = buffs_of(snake)
  return Formulas.effectiveMagnetRadiusM(
    permanent_levels,
    pickup_count,
    buff_active(buffs, "vacuum_ticks", "vacuum_expires_tick", tick)
  )
end

---@param snake table
---@param pickup_kind string
---@return integer?
function Attributes.apply_stat_pickup(snake, pickup_kind)
  local stat = Config.STAT_PICKUPS[pickup_kind]
  if stat == nil then
    return nil
  end
  local attribute = stat.ATTRIBUTE
  local fields = STAT_PICKUP_FIELDS[attribute]
  local attribute_config = Config.ATTRIBUTES[attribute]
  local permanent_levels = snake[fields.permanent] or 0
  if permanent_levels < 0 then
    permanent_levels = 0
  elseif permanent_levels > attribute_config.MAX_BASE_TIERS then
    permanent_levels = attribute_config.MAX_BASE_TIERS
  end
  local capacity = attribute_config.MAX_BASE_TIERS - permanent_levels
  local pickup_count = snake[fields.pickup] or 0
  -- 局内拾取计数以 30 - 永久等级 封顶；达上限后仍返回当前计数供事件上报。
  if pickup_count > capacity then
    pickup_count = capacity
  elseif pickup_count < capacity then
    local next_count = pickup_count + stat.TIER_GAIN
    if next_count > capacity then
      next_count = capacity
    end
    pickup_count = next_count
  end
  snake[fields.pickup] = pickup_count
  return pickup_count
end

return Attributes
