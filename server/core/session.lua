-- 会话选色与出生流程：进房先进入安全等待态，合法选色后才生成玩家蛇体。
local Kernel = require("common.kernel.api")
local Protocol = require("common.protocol.api").Protocol
local Spawn = require("server.core.spawn")
local Revive = require("server.core.revive")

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

local function normalize_upgrades(source)
  local upgrades = {}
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
    upgrades[item.key] = level
  end
  return upgrades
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
    entity_id = nil,
    gold_beans = 0,
    paradise_coins = 0,
    lifetime_revive_count = 0,
    session_revive_count = 0,
    upgrades = normalize_upgrades(state.permanent_upgrades_by_account[account_id]),
    revive_waiting = nil,
  }
  state.sessions[account_id] = session
  state.session_order[#state.session_order + 1] = account_id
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
  local snake = Spawn.spawn_player(state, account_id, normalized, session.upgrades)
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
  local snake = Spawn.spawn_player(state, account_id, session.color_index, session.upgrades)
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
  if not valid_account_id(account_id) or state.sessions[account_id] == nil then
    return false
  end
  for i = 1, state.snake_capacity do
    local snake = state.snakes[i]
    if snake ~= nil and snake.in_use and snake.account_id == account_id then
      state:release_snake_at(i)
    end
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
