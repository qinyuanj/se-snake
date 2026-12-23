-- 开发期 GM 权威操作：在 Tick 内真正改写权威状态，并回传回显事件。
--
-- 门控：仅在 DevConfig.GM_ENABLED 为真的开发构建中由 commands.lua 调用；
-- 生产构建该开关恒为 false，本模块既不会被触发，也不会注册任何传输通道。
-- 边界：只改写局内状态（拾取计数、积分、头顶技能、金钟罩无敌），绝不污染账号永久强化等级或出生保护。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Movement = require("server.arena.movement")
local Skills = require("server.arena.skills")
local Collision = require("server.arena.collision")
local Events = require("server.arena.events")

local Config = Kernel.Config
local Formulas = Kernel.Formulas
local MAX_SEGMENTS = Protocol.LIMITS.MAX_SEGMENTS
local MAX_SCORE = Protocol.LIMITS.MAX_SCORE
local TICK_RATE = Config.TICK_RATE

---@class ServerGmAttributeField
---@field permanent string
---@field pickup string
---@field max_tiers integer
---@field label string

local Gm = {}

--- 属性档位字段映射：permanent 只读用于计算局内可累加空间，GM 仅写入局内 pickup 计数。
---@type table<string, ServerGmAttributeField>
local ATTRIBUTE_FIELDS = {
  SPEED = {
    permanent = "permanent_speed_levels",
    pickup = "speed_pickup_count",
    max_tiers = Config.ATTRIBUTES.SPEED.MAX_BASE_TIERS,
    label = "速度",
  },
  SIZE = {
    permanent = "permanent_size_levels",
    pickup = "size_pickup_count",
    max_tiers = Config.ATTRIBUTES.SIZE.MAX_BASE_TIERS,
    label = "体型",
  },
  MAGNET = {
    permanent = "permanent_magnet_levels",
    pickup = "magnet_pickup_count",
    max_tiers = Config.ATTRIBUTES.MAGNET.MAX_BASE_TIERS,
    label = "吸收",
  },
}

---@type string[]
local ATTRIBUTE_KEYS = { "SPEED", "SIZE", "MAGNET" }

---@param value number
---@param lower number
---@param upper number
---@return integer
local function clamp_int(value, lower, upper)
  local low = math.tointeger(math.floor(lower)) or 0
  local high = math.tointeger(math.floor(upper)) or low
  local normalized = math.tointeger(math.floor(value + 0.5)) or low
  if normalized < low then
    return low
  end
  if normalized > high then
    return high
  end
  return normalized
end

---@param snake table
---@param score number
---@return integer
local function apply_score(snake, score, tick)
  local clamped = clamp_int(score, 0, MAX_SCORE)
  snake.score = clamped
  local segment_count = math.tointeger(Formulas.segmentsFromScore(clamped)) or 0
  if segment_count > MAX_SEGMENTS then
    segment_count = MAX_SEGMENTS
  end
  snake.segment_count = segment_count
  Movement.sync_segments(snake, nil, tick)
  return clamped
end

---@param snake table
---@param fields ServerGmAttributeField
---@param attribute_key string
---@param target_total_tier number
---@return integer
local function apply_session_attribute_tier(snake, fields, attribute_key, target_total_tier, tick)
  local permanent = clamp_int(snake[fields.permanent] or 0, 0, fields.max_tiers)
  local max_pickup = fields.max_tiers - permanent
  local pickup = clamp_int(target_total_tier - permanent, 0, max_pickup)
  snake[fields.pickup] = pickup
  if attribute_key == "SIZE" then
    Movement.sync_segments(snake, nil, tick)
  end
  return clamp_int(permanent + pickup, 0, fields.max_tiers)
end

---@param snake table
---@param fields ServerGmAttributeField
---@return integer
local function current_tier(snake, fields)
  local permanent = snake[fields.permanent] or 0
  local pickup = snake[fields.pickup] or 0
  return clamp_int(permanent + pickup, 0, fields.max_tiers)
end

--- 无敌锁仅控制金钟罩状态，严禁混写出生保护 protection_ticks。
---@param snake table
---@param ticks integer
---@param tick integer
local function apply_golden_bell(snake, ticks, tick)
  if ticks > 0 then
    snake.golden_bell_ticks = ticks
    snake.golden_bell_start_tick = tick
    snake.golden_bell_expires_tick = tick + ticks
  else
    snake.golden_bell_ticks = 0
    snake.golden_bell_start_tick = 0
    snake.golden_bell_expires_tick = 0
  end
end

--- 清理全部局内临时技能 Buff，不触碰永久等级与出生保护。
---@param snake table
local function clear_buffs(snake)
  snake.speed_boots_ticks = 0
  snake.speed_boots_start_tick = 0
  snake.speed_boots_expires_tick = 0
  snake.giantize_ticks = 0
  snake.giantize_start_tick = 0
  snake.giantize_expires_tick = 0
  snake.vacuum_ticks = 0
  snake.vacuum_start_tick = 0
  snake.vacuum_expires_tick = 0
  snake.golden_bell_ticks = 0
  snake.golden_bell_start_tick = 0
  snake.golden_bell_expires_tick = 0
  snake.mud_slowed = false
end

---@param seconds number
---@return integer
local function immortal_ticks(seconds)
  local ticks = math.tointeger(math.floor(seconds * TICK_RATE + 0.5))
  if ticks == nil or ticks < 1 then
    return 0
  end
  return ticks
end

---@param action string
---@return string?
local function attribute_by_action(action)
  if action == "attr.speed.delta" or action == "attr.speed.max" then
    return "SPEED"
  end
  if action == "attr.size.delta" or action == "attr.size.max" then
    return "SIZE"
  end
  if action == "attr.magnet.delta" or action == "attr.magnet.max" then
    return "MAGNET"
  end
  return nil
end

---执行一条 GM 操作并返回回显文案；未识别的 action 返回失败文案且不改写状态。
---@param snake table
---@param message table
---@param tick integer
---@return boolean, string
function Gm.apply(snake, message, tick)
  local action = message.action
  local value = message.value
  if type(action) ~= "string" then
    return false, "缺少 action"
  end

  local attribute_key = attribute_by_action(action)
  if attribute_key ~= nil then
    local fields = ATTRIBUTE_FIELDS[attribute_key]
    if fields == nil then
      return false, "未知属性字段"
    end
    local current = current_tier(snake, fields)
    local target
    if action:sub(-4) == ".max" then
      target = fields.max_tiers
    else
      local delta = 1
      if type(value) == "number" then
        delta = clamp_int(value, -fields.max_tiers, fields.max_tiers)
      end
      target = current + delta
    end
    local tier = apply_session_attribute_tier(snake, fields, attribute_key, target, tick)
    return true, fields.label .. "档位 → " .. tostring(tier)
  end

  if action == "score.delta" then
    local delta = 100
    if type(value) == "number" then
      delta = clamp_int(value, -MAX_SCORE, MAX_SCORE)
    end
    local score = apply_score(snake, (snake.score or 0) + delta, tick)
    return true, "积分 → " .. tostring(score)
  end

  if action == "score.set" then
    if type(value) ~= "number" then
      return false, "缺少 value"
    end
    local score = apply_score(snake, value, tick)
    return true, "积分 → " .. tostring(score)
  end

  if action == "skill.grant" then
    local skill = message.skill
    if type(skill) ~= "string" or not Skills.is_skill(skill) then
      return false, "技能标识非法"
    end
    Skills.pickup(snake, skill)
    return true, "头顶技能 → " .. skill
  end

  if action == "skill.clear" then
    snake.held_skill = nil
    return true, "头顶技能已清空"
  end

  if action == "immortal.on" then
    ---@type number
    local seconds = 10
    if type(value) == "number" then
      seconds = value
    end
    if seconds < 1 then
      seconds = 1
    elseif seconds > 300 then
      seconds = 300
    end
    apply_golden_bell(snake, immortal_ticks(seconds), tick)
    return true, "无敌锁开启 " .. tostring(math.floor(seconds)) .. " 秒"
  end

  if action == "immortal.off" then
    apply_golden_bell(snake, 0, tick)
    return true, "无敌锁已关闭"
  end

  if action == "quick.max" then
    for i = 1, #ATTRIBUTE_KEYS do
      local key = ATTRIBUTE_KEYS[i]
      local fields = key ~= nil and ATTRIBUTE_FIELDS[key] or nil
      if key ~= nil and fields ~= nil then
        apply_session_attribute_tier(snake, fields, key, fields.max_tiers)
      end
    end
    local score = apply_score(snake, Config.PERMANENT_UPGRADES.SNAKE_BODY.MAX_INITIAL_SCORE, tick)
    apply_golden_bell(snake, immortal_ticks(10), tick)
    return true, "开局满配：积分 " .. tostring(score)
  end

  if action == "quick.reset_score" then
    local body_levels = snake.permanent_body_levels or 0
    local score = apply_score(snake, Formulas.initialScore(body_levels), tick)
    return true, "积分已重置为 " .. tostring(score)
  end

  if action == "quick.kill" then
    Collision.mark_death_by(snake, Protocol.DEATH_CAUSES.WALL, 0, nil, nil)
    return true, "已触发阵亡"
  end

  if action == "quick.clear" then
    clear_buffs(snake)
    snake.held_skill = nil
    for i = 1, #ATTRIBUTE_KEYS do
      local key = ATTRIBUTE_KEYS[i]
      local fields = key ~= nil and ATTRIBUTE_FIELDS[key] or nil
      if key ~= nil and fields ~= nil then
        snake[fields.pickup] = 0
        if key == "SIZE" then
          Movement.sync_segments(snake, nil, tick)
        end
      end
    end
    local body_levels = snake.permanent_body_levels or 0
    local score = apply_score(snake, Formulas.initialScore(body_levels), tick)
    return true, "状态已清空：积分 " .. tostring(score)
  end

  return false, "未知 GM 指令"
end

---在 Tick 内执行 GM 指令并推送回显事件。
---@param state SimulationState
---@param events SnakeEventQueue
---@param entry table
---@param tick integer
---@return boolean
function Gm.execute(state, events, entry, tick)
  local snake = state:find_snake_by_account(entry.account_id)
  if snake == nil then
    return false
  end
  local ok, text = Gm.apply(snake, entry.message, tick)
  local event = Events.push(events, Protocol.EVENT_TYPES.GM_INJECT, tick)
  if event == nil then
    return ok
  end
  event.action = entry.message.action
  event.entity_id = snake.entity_id
  event.value = entry.message.value
  event.text = text
  return ok
end

return Gm
