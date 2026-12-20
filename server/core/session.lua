-- 会话选色、永久强化与出生流程：进房先进入安全等待态，合法选色后才生成玩家蛇体。
local Kernel = require("common.kernel.api")
local Protocol = require("common.protocol.api").Protocol
local Spawn = require("server.core.spawn")
local Revive = require("server.core.revive")
local Skills = require("server.core.skills")

local Config = Kernel.Config
local MIN_COLOR_INDEX = Protocol.LIMITS.MIN_COLOR_INDEX
local MAX_COLOR_INDEX = Config.PALETTE.COLOR_COUNT
local MAX_ACCOUNT_ID_BYTES = Protocol.LIMITS.MAX_ACCOUNT_ID_BYTES
local STATUS_WAITING = "waiting"
local STATUS_ACTIVE = "active"

local Session = {}

local UPGRADE_LIMITS = {
  { key = Protocol.UPGRADES.SNAKE_BODY, max = Config.PERMANENT_UPGRADES.SNAKE_BODY.MAX_LEVELS },
  { key = Protocol.UPGRADES.SPEED, max = Config.PERMANENT_UPGRADES.SPEED.MAX_LEVELS },
  { key = Protocol.UPGRADES.SIZE, max = Config.PERMANENT_UPGRADES.SIZE.MAX_LEVELS },
  { key = Protocol.UPGRADES.MAGNET, max = Config.PERMANENT_UPGRADES.MAGNET.MAX_LEVELS },
  {
    key = Protocol.UPGRADES.REVIVE_TIME_CARD,
    max = Config.PERMANENT_UPGRADES.REVIVE_TIME_CARD.MAX_LEVELS,
  },
}

local UPGRADE_MAX_BY_KEY = {}
for i = 1, #UPGRADE_LIMITS do
  local item = UPGRADE_LIMITS[i]
  UPGRADE_MAX_BY_KEY[item.key] = item.max
end

local function normalize_permanent_levels(source)
  local levels = {}
  for i = 1, #UPGRADE_LIMITS do
    local item = UPGRADE_LIMITS[i]
    local level = 0
    local raw = source ~= nil and source[item.key] or nil
    if type(raw) == "number" then
      local integer = math.tointeger(raw)
      if integer ~= nil then
        if integer < 0 then
          integer = 0
        elseif integer > item.max then
          integer = item.max
        end
        level = integer
      end
    end
    levels[item.key] = level
  end
  return levels
end

local function valid_account_id(account_id)
  return type(account_id) == "string"
    and #account_id > 0
    and #account_id <= MAX_ACCOUNT_ID_BYTES
end

local function normalize_color_index(color_index)
  if type(color_index) ~= "number" then
    return nil
  end
  local normalized = math.tointeger(color_index)
  if normalized == nil or normalized < MIN_COLOR_INDEX or normalized > MAX_COLOR_INDEX then
    return nil
  end
  return normalized
end

---@param state SimulationState
---@param account_id string
---@return table?
function Session.enter(state, account_id)
  if not valid_account_id(account_id) then
    return nil
  end
  local existing = state.sessions[account_id]
  if existing ~= nil then
    return existing
  end
  local session = {
    status = STATUS_WAITING,
    color_index = nil,
    permanent_levels = normalize_permanent_levels(state.permanent_upgrades_by_account[account_id]),
    entity_id = nil,
    gold_beans = 0,
    paradise_coins = 0,
    lifetime_revive_count = 0,
    session_revive_count = 0,
    revive_waiting = nil,
  }
  state.sessions[account_id] = session
  state.session_order[#state.session_order + 1] = account_id
  return session
end

-- 永久等级写入账号会话；蛇体在出生与复活时读取，不直接改写当前存活蛇体。
---@param state SimulationState
---@param account_id string
---@param levels table
---@return boolean, string?
function Session.set_permanent_levels(state, account_id, levels)
  if not valid_account_id(account_id) then
    return false, "账号标识非法"
  end
  if type(levels) ~= "table" then
    return false, "永久等级必须是表"
  end
  local accepted = {}
  for key, value in pairs(levels) do
    local max_levels = UPGRADE_MAX_BY_KEY[key]
    if max_levels == nil then
      return false, "未知永久等级字段: " .. tostring(key)
    end
    if type(value) ~= "number"
      or math.tointeger(value) == nil
      or value < 0
      or value > max_levels
    then
      return false, "永久等级非法: " .. tostring(key)
    end
    accepted[key] = math.tointeger(value)
  end
  local existing = state.sessions[account_id]
  local base = existing ~= nil and existing.permanent_levels
    or state.permanent_upgrades_by_account[account_id]
  local merged = normalize_permanent_levels(base)
  for key, value in pairs(accepted) do
    merged[key] = value
  end
  ---@type table?
  local session = existing
  if session == nil then
    session = Session.enter(state, account_id)
  end
  if session == nil then
    return false, "账号标识非法"
  end
  session.permanent_levels = merged
  state.permanent_upgrades_by_account[account_id] = normalize_permanent_levels(merged)
  return true
end

---@param state SimulationState
---@param account_id string
---@param color_index any
---@return table?
function Session.select_color(state, account_id, color_index)
  local session = state.sessions[account_id]
  if session == nil or session.status ~= STATUS_WAITING then
    return nil
  end
  local normalized = normalize_color_index(color_index)
  if normalized == nil then
    return nil
  end
  if state:find_snake_by_account(account_id) ~= nil then
    return nil
  end
  local snake = Spawn.spawn_player(state, account_id, normalized)
  if snake == nil then
    return nil
  end
  session.color_index = normalized
  session.entity_id = snake.entity_id
  session.status = STATUS_ACTIVE
  return snake
end

---@param state SimulationState
---@param account_id string
---@param mode string
---@return table?, table?, string?
function Session.choose_revive(state, account_id, mode)
  if not valid_account_id(account_id) then
    return nil, nil, "账号标识非法"
  end
  if mode ~= Protocol.REVIVE_MODES.FREE then
    return nil, nil, "当前仅支持免费复活"
  end
  local session = state.sessions[account_id]
  if session == nil then
    return nil, nil, "玩家不在会话中"
  end
  if session.status ~= Revive.STATUS_REVIVE_WAITING then
    return nil, nil, "当前不在复活等待态"
  end
  if session.color_index == nil then
    return nil, nil, "尚未选择配色"
  end
  if Revive.remaining_ticks(state, session) > 0 then
    return nil, nil, "复活倒计时尚未归零"
  end
  local snake = Spawn.spawn_player(state, account_id, session.color_index)
  if snake == nil then
    return nil, nil, "出生点分配失败"
  end
  session.session_revive_count = session.session_revive_count + 1
  session.status = STATUS_ACTIVE
  session.entity_id = snake.entity_id
  session.revive_waiting = nil
  return snake, session
end

---@param state SimulationState
---@param account_id string
---@return boolean
function Session.leave(state, account_id)
  if not valid_account_id(account_id) then
    return false
  end
  local session = state.sessions[account_id]
  if session == nil then
    return false
  end
  local entity_id = session.entity_id
  for i = 1, state.snake_capacity do
    local snake = state.snakes[i]
    if snake ~= nil and snake.in_use and snake.account_id == account_id then
      entity_id = snake.entity_id
      state:release_snake_at(i)
    end
  end
  if entity_id ~= nil then
    Skills.clear_placed_on_leave(state, entity_id)
  end
  state.sessions[account_id] = nil
  local order = state.session_order
  for i = 1, #order do
    if order[i] == account_id then
      table.remove(order, i)
      break
    end
  end
  return true
end

return Session
