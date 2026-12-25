-- 带 tick 的指令队列：按绝对 tick 与提交顺序确定性结算，并复用协议指令网关。
local Protocol = require("common.arena_messages.api").Protocol
local Kernel = require("common.arena_rules.api")
local Events = require("server.arena.events")
local Accounts = require("server.arena.accounts")
local Revive = require("server.arena.revive")
local Session = require("server.arena.session")
local Movement = require("server.arena.movement")
local Skills = require("server.arena.skills")
local Shop = require("server.arena.shop")
local Gm = require("server.arena.gm")
local MAX_ACCOUNT_ID_BYTES = Protocol.LIMITS.MAX_ACCOUNT_ID_BYTES

-- 开发期 GM 构建开关：按运行期真源读取，生产构建恒为关闭。
local function dev_gm_enabled()
  return Kernel.DevConfig.GM_ENABLED == true
end

---@class SnakeCommands
---@field _pending table[]
---@field _count integer
---@field _gate table
---@field _gm_gate table
---@field _results table[]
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

local function is_pending_direction(entry, account_id, target_tick)
  return entry ~= nil
    and entry.account_id == account_id
    and entry.tick == target_tick
    and entry.message.type == Protocol.MESSAGE_TYPES.DIRECTION_INPUT
end

local DEV_GM_GATE_OPTIONS = {
  limits = {
    [Protocol.MESSAGE_TYPES.GM_COMMAND] = {
      capacity = 60,
      refill_ticks = 1,
    },
  },
}

---@return SnakeCommands
function Commands.new()
  return setmetatable({
    _pending = {},
    _count = 0,
    _gate = Protocol.CommandGate.new(),
    _gm_gate = Protocol.CommandGate.new(DEV_GM_GATE_OPTIONS),
    _results = {},
  }, Commands)
end

local REVIVE_REASON_BY_ERROR = {
  ["不支持的复活方式"] = Protocol.REJECTION_REASONS.INVALID_PAYLOAD,
}

local function revive_reason(err)
  return REVIVE_REASON_BY_ERROR[err] or Protocol.REJECTION_REASONS.INVALID_STATE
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
  if message.type == Protocol.MESSAGE_TYPES.DIRECTION_INPUT then
    local pending = self._pending
    ---@type integer?
    local first_index = nil
    local last_is_release = false
    for index = 1, self._count do
      local entry = pending[index]
      if entry ~= nil and is_pending_direction(entry, account_id, target_tick) then
        if first_index == nil then
          first_index = index
        end
        last_is_release = entry.message.direction_x == 0 and entry.message.direction_y == 0
      end
    end
    if first_index ~= nil then
      local is_release = message.direction_x == 0 and message.direction_y == 0
      local first_entry = pending[first_index]
      if is_release and last_is_release then
        return true
      end
      if not is_release and first_entry ~= nil then
        local first_message = first_entry.message
        first_message.direction_x = message.direction_x
        first_message.direction_y = message.direction_y
        local write_index = 0
        for read_index = 1, self._count do
          local entry = pending[read_index]
          local remove = read_index ~= first_index
            and is_pending_direction(entry, account_id, target_tick)
          if not remove then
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
        return true
      end
    end
  end
  self._count = self._count + 1
  self._pending[self._count] = {
    account_id = account_id,
    message = copy_message(message),
    tick = target_tick,
  }
  return true
end

-- GM 调试指令使用独立闸门与特权提交入口，不占用普通玩家指令序号与限频额度。
---@param account_id string
---@param message table
---@param target_tick integer
---@param next_tick integer
---@return boolean, string?
function Commands:submit_gm(account_id, message, target_tick, next_tick)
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
    privileged_gm = true,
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

function Commands.apply_revive(state, events, account_id, mode, request_id, tick)
  local snake, session, choose_err = Session.choose_revive(state, account_id, mode)
  local result = {
    account_id = account_id,
    request_id = request_id,
    entity_id = snake ~= nil and snake.entity_id or Protocol.LIMITS.MIN_ENTITY_ID,
    mode = mode,
    ok = snake ~= nil and session ~= nil,
  }
  if snake ~= nil and session ~= nil then
    push_revive_event(events, state, snake, session, mode, tick)
  else
    local current_session = state.sessions[account_id]
    if current_session ~= nil and current_session.entity_id ~= nil then
      result.entity_id = current_session.entity_id
    end
    result.reason = revive_reason(choose_err)
  end
  return result
end

-- 免费复活倒计时归零自动触发：按 session_order 确定性结算，不生成客户端命令回执。
---@param state SimulationState
---@param events SnakeEventQueue
---@param tick integer
function Commands.advance_auto_revives(state, events, tick)
  local order = state.session_order
  for i = 1, #order do
    local account_id = order[i]
    local session = state.sessions[account_id]
    if session ~= nil
      and session.status == Revive.STATUS_REVIVE_WAITING
      and session.revive_waiting ~= nil
      and Revive.remaining_ticks(state, session) == 0
    then
      local snake, revived_session = Session.choose_revive(state, account_id, Protocol.REVIVE_MODES.FREE)
      if snake ~= nil and revived_session ~= nil then
        push_revive_event(events, state, snake, revived_session, Protocol.REVIVE_MODES.FREE, tick)
      end
    end
  end
end

---@param state SimulationState
---@param events SnakeEventQueue
---@param entry table
---@param tick integer
function Commands:_apply(state, events, entry, tick)
  local verdict
  if entry.privileged_gm == true then
    verdict = self._gm_gate:check(entry.account_id, entry.message, tick)
  else
    verdict = self._gate:check(entry.account_id, entry.message, tick)
  end
  if verdict ~= Protocol.VERDICTS.ACCEPT then
    return
  end
  local message_type = entry.message.type
  if message_type == Protocol.MESSAGE_TYPES.ENTER_ROOM then
    Session.enter(state, entry.account_id)
  elseif message_type == Protocol.MESSAGE_TYPES.SELECT_COLOR then
    select_color(state, events, entry, tick)
  elseif message_type == Protocol.MESSAGE_TYPES.CHOOSE_REVIVE then
    self._results[#self._results + 1] = Commands.apply_revive(
      state, events, entry.account_id, entry.message.mode, entry.message.request_id, tick
    )
  elseif message_type == Protocol.MESSAGE_TYPES.PURCHASE_REQUEST then
    local result = Shop.purchase(state, entry.account_id, entry.message.product)
    Shop.push_result(events, tick, entry.account_id, entry.message.request_id, result)
  elseif message_type == Protocol.MESSAGE_TYPES.DIRECTION_INPUT then
    local snake = state:find_snake_by_account(entry.account_id)
    if snake ~= nil then
      Movement.set_direction_input(
        snake,
        entry.message.direction_x,
        entry.message.direction_y,
        tick
      )
    end
  elseif message_type == Protocol.MESSAGE_TYPES.CAST_SKILL then
    cast_skill(state, events, entry)
  elseif message_type == Protocol.MESSAGE_TYPES.GM_COMMAND then
    -- 生产构建的 GM 开关恒为关闭：即便有指令绕过传输层进入队列，也一律忽略且不改写权威状态。
    if not dev_gm_enabled() then
      return
    end
    Gm.execute(state, events, entry, tick)
  end
end

---@return table[]
function Commands:drain_results()
  local results = self._results
  self._results = {}
  return results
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
  self._gm_gate:forget(account_id)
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
