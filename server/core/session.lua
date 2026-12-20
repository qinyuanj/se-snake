-- 会话选色与出生流程：进房先进入安全等待态，合法选色后才生成玩家蛇体。
local Kernel = require("common.kernel.api")
local Protocol = require("common.protocol.api").Protocol
local Spawn = require("server.core.spawn")

local Config = Kernel.Config
local MIN_COLOR_INDEX = Protocol.LIMITS.MIN_COLOR_INDEX
local MAX_COLOR_INDEX = Config.PALETTE.COLOR_COUNT
local MAX_ACCOUNT_ID_BYTES = Protocol.LIMITS.MAX_ACCOUNT_ID_BYTES
local STATUS_WAITING = "waiting"
local STATUS_ACTIVE = "active"
local PERMANENT_ATTRIBUTE_KEYS = { "SPEED", "SIZE", "MAGNET" }

local Session = {}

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

local function new_permanent_levels()
  return {
    SPEED = 0,
    SIZE = 0,
    MAGNET = 0,
  }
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
    permanent_levels = new_permanent_levels(),
  }
  state.sessions[account_id] = session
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
  local existing = state.sessions[account_id]
  local normalized = new_permanent_levels()
  if existing ~= nil then
    for i = 1, #PERMANENT_ATTRIBUTE_KEYS do
      local key = PERMANENT_ATTRIBUTE_KEYS[i]
      normalized[key] = existing.permanent_levels[key]
    end
  end
  for key, value in pairs(levels) do
    if key ~= "SPEED" and key ~= "SIZE" and key ~= "MAGNET" then
      return false, "未知永久等级字段: " .. tostring(key)
    end
    local max_levels = Config.PERMANENT_UPGRADES[key].MAX_LEVELS
    if type(value) ~= "number" or math.tointeger(value) == nil or value < 0 or value > max_levels then
      return false, "永久等级非法: " .. tostring(key)
    end
    normalized[key] = math.tointeger(value)
  end
  local session = Session.enter(state, account_id)
  if session == nil then
    return false, "账号标识非法"
  end
  session.permanent_levels = normalized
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
  session.status = STATUS_ACTIVE
  return snake
end

---@param state SimulationState
---@param account_id string
---@return table?, string?
function Session.revive(state, account_id)
  if not valid_account_id(account_id) then
    return nil, "账号标识非法"
  end
  local session = state.sessions[account_id]
  if session == nil then
    return nil, "玩家不在会话中"
  end
  if session.color_index == nil then
    return nil, "尚未选择配色"
  end
  local snake = state:find_snake_by_account(account_id)
  if snake ~= nil then
    Spawn.place_player(state, snake, account_id, session.color_index)
  else
    snake = Spawn.spawn_player(state, account_id, session.color_index)
  end
  if snake == nil then
    return nil, "出生点分配失败"
  end
  session.status = STATUS_ACTIVE
  return snake
end

return Session
