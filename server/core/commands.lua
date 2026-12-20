-- 带 tick 的指令队列：按绝对 tick 与提交顺序确定性结算，并复用协议指令网关。
local Protocol = require("common.protocol.api").Protocol
local Events = require("server.core.events")
local Accounts = require("server.core.accounts")
local Session = require("server.core.session")
local Movement = require("server.core.movement")
local Skills = require("server.core.skills")
local Shop = require("server.core.shop")
local MAX_ACCOUNT_ID_BYTES = Protocol.LIMITS.MAX_ACCOUNT_ID_BYTES

---@class SnakeCommands
---@field _pending table[]
---@field _count integer
---@field _gate table
local Commands = {}
Commands.__index = Commands

local function valid_account_id(account_id)
  return type(account_id) == "string"
    and #account_id > 0
    and #account_id <= MAX_ACCOUNT_ID_BYTES
end

local function copy_message(message)
  local copy = {}
  for key, value in pairs(message) do
    copy[key] = value
  end
  return copy
end

---@return SnakeCommands
function Commands.new()
  return setmetatable({
    _pending = {},
    _count = 0,
    _gate = Protocol.CommandGate.new(),
  }, Commands)
end

---@param account_id string
---@param message table
---@param target_tick integer
---@param next_tick integer
---@return boolean, string?
function Commands:submit(account_id, message, target_tick, next_tick)
  if not valid_account_id(account_id) then
    return false, "account_id 必须是非空字符串"
  end
  if type(message) ~= "table" then
    return false, "指令必须是协议消息表"
  end
  if math.type(target_tick) ~= "integer"
    or target_tick < next_tick
    or target_tick > Protocol.LIMITS.MAX_TICK
  then
    return false, "指令 tick 超出可排队范围"
  end
  self._count = self._count + 1
  self._pending[self._count] = {
    account_id = account_id,
    message = copy_message(message),
    tick = target_tick,
  }
  return true
end

---@param events SnakeEventQueue
---@param snake table
---@param tick integer
local function push_spawn_event(events, snake, tick)
  local event = Events.push(events, Protocol.EVENT_TYPES.SPAWN, tick)
  if not event then
    return
  end
  event.entity_id = snake.entity_id
  event.kind = snake.kind
  event.account_id = snake.account_id
  event.color_index = snake.color_index
  event.x_m = snake.x_m
  event.y_m = snake.y_m
  event.heading_rad = snake.heading_rad
  event.protection_ticks = snake.protection_ticks
end

---@param state SimulationState
---@param events SnakeEventQueue
---@param entry table
---@param tick integer
local function select_color(state, events, entry, tick)
  local snake = Session.select_color(state, entry.account_id, entry.message.color_index)
  if not snake then
    return
  end
  push_spawn_event(events, snake, tick)
end

---@param state SimulationState
---@param events SnakeEventQueue
---@param entry table
local function cast_skill(state, events, entry)
  local snake = state:find_snake_by_account(entry.account_id)
  if snake == nil then
    return
  end
  Skills.cast(state, snake, entry.message.skill, events)
end

---@param events SnakeEventQueue
---@param state SimulationState
---@param snake table
---@param session table
---@param mode string
---@param tick integer
local function push_revive_event(events, state, snake, session, mode, tick)
  local event = Events.push(events, Protocol.EVENT_TYPES.REVIVE, tick)
  if not event then
    return
  end
  local account = Accounts.ensure(state, snake.account_id)
  event.entity_id = snake.entity_id
  event.account_id = snake.account_id
  event.mode = mode
  event.x_m = snake.x_m
  event.y_m = snake.y_m
  event.heading_rad = snake.heading_rad
  event.protection_ticks = snake.protection_ticks
  event.score = snake.score
  event.session_revive_count = session.session_revive_count
  event.lifetime_revive_count = account.lifetime_revive_count
  if snake.kind ~= Protocol.ENTITY_KINDS.PLAYER then
    return
  end
  local delta = Events.push(events, Protocol.EVENT_TYPES.LEADERBOARD_DELTA, tick)
  if delta ~= nil then
    delta.board = Protocol.LEADERBOARD_BOARDS.REVIVES
    delta.account_id = snake.account_id
    delta.delta = 1
  end
end

---@param events SnakeEventQueue
---@param entry table
---@param tick integer
local function gm_inject(events, entry, tick)
  local message = entry.message
  local event = Events.push(events, Protocol.EVENT_TYPES.GM_INJECT, tick)
  if not event then
    return
  end
  event.action = message.action
  event.entity_id = message.target_id
  event.x_m = message.x_m
  event.y_m = message.y_m
  event.value = message.value
  event.text = message.text
end

---@param state SimulationState
---@param events SnakeEventQueue
---@param entry table
---@param tick integer
function Commands:_apply(state, events, entry, tick)
  local verdict = self._gate:check(entry.account_id, entry.message, tick)
  if verdict ~= Protocol.VERDICTS.ACCEPT then
    return
  end
  local message_type = entry.message.type
  if message_type == Protocol.MESSAGE_TYPES.ENTER_ROOM then
    Session.enter(state, entry.account_id)
  elseif message_type == Protocol.MESSAGE_TYPES.SELECT_COLOR then
    select_color(state, events, entry, tick)
  elseif message_type == Protocol.MESSAGE_TYPES.CHOOSE_REVIVE then
    local mode = entry.message.mode
    local snake, session = Session.choose_revive(
      state,
      entry.account_id,
      mode
    )
    if snake ~= nil and session ~= nil then
      push_revive_event(events, state, snake, session, mode, tick)
    end
  elseif message_type == Protocol.MESSAGE_TYPES.PURCHASE_REQUEST then
    local result = Shop.purchase(state, entry.account_id, entry.message.product)
    Shop.push_result(events, tick, entry.account_id, entry.message.request_id, result)
  elseif message_type == Protocol.MESSAGE_TYPES.DIRECTION_INPUT then
    local snake = state:find_snake_by_account(entry.account_id)
    if snake ~= nil then
      Movement.set_direction_input(
        snake,
        entry.message.direction_x,
        entry.message.direction_y
      )
    end
  elseif message_type == Protocol.MESSAGE_TYPES.CAST_SKILL then
    cast_skill(state, events, entry)
  elseif message_type == Protocol.MESSAGE_TYPES.GM_COMMAND then
    gm_inject(events, entry, tick)
  end
end

---@param state SimulationState
---@param events SnakeEventQueue
---@param tick integer
function Commands:apply_due(state, events, tick)
  local pending = self._pending
  local write_index = 0
  local count = self._count
  for read_index = 1, count do
    local entry = pending[read_index]
    if entry == nil then
      pending[read_index] = nil
    elseif entry.tick == tick then
      self:_apply(state, events, entry, tick)
      pending[read_index] = nil
    elseif entry.tick > tick then
      write_index = write_index + 1
      if write_index ~= read_index then
        pending[write_index] = entry
        pending[read_index] = nil
      end
    else
      pending[read_index] = nil
    end
  end
  self._count = write_index
end

---@param account_id string
function Commands:forget(account_id)
  self._gate:forget(account_id)
  local pending = self._pending
  local write_index = 0
  local count = self._count
  for read_index = 1, count do
    local entry = pending[read_index]
    if entry ~= nil and entry.account_id ~= account_id then
      write_index = write_index + 1
      if write_index ~= read_index then
        pending[write_index] = entry
        pending[read_index] = nil
      end
    elseif entry ~= nil then
      pending[read_index] = nil
    end
  end
  self._count = write_index
end

return Commands
