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
  }
  state.sessions[account_id] = session
  return session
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
