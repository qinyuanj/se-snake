-- 客户端输入采集：归一化摇杆方向并按协议限频生成合法指令，不本地判定任何玩法结果。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol

local Config = Kernel.Config
local TICK_EPSILON = 1e-9
local DEFAULT_DEADZONE = 0.05
local DIRECTION_CHANGE_EPSILON = 0.001
local DEFAULT_CLIENT_ID = "local_client"
local DEFAULT_REQUEST_PREFIX = "client"
local REQUEST_ID_PATTERN = "^[A-Za-z0-9_%.:@%-]+$"
local MAX_REQUEST_ID_BYTES = Protocol.LIMITS.MAX_REQUEST_ID_BYTES
local MIN_COLOR_INDEX = Protocol.LIMITS.MIN_COLOR_INDEX
local MAX_COLOR_INDEX = Protocol.LIMITS.MAX_COLOR_INDEX

local function build_value_set(source)
  local set = {}
  for _, value in pairs(source) do
    set[value] = true
  end
  return set
end

local SKILL_SET = build_value_set(Protocol.SKILLS)
local REVIVE_MODE_SET = build_value_set(Protocol.REVIVE_MODES)
local UPGRADE_SET = build_value_set(Protocol.UPGRADES)

---@class ClientInput
---@field _send (fun(message: table): boolean, string?)?
---@field _gate table
---@field _client_id string
---@field _tick_rate number
---@field _deadzone number
---@field _request_prefix string
---@field _tick integer
---@field _elapsed_ticks number
---@field _seq integer
---@field _pending_direction boolean
---@field _pending_x number
---@field _pending_y number
---@field _has_sent_direction boolean
---@field _last_sent_x number
---@field _last_sent_y number
---@field _direction_blocked_tick integer?
local Input = {}
Input.__index = Input

Input.DIRECTION_DEADZONE = DEFAULT_DEADZONE
Input.DIRECTION_CHANGE_EPSILON = DIRECTION_CHANGE_EPSILON
Input.REASONS = {
  UNCHANGED = "unchanged",
  SEND_FAILED = "send_failed",
}

local function is_finite_number(value)
  return type(value) == "number"
    and value == value
    and value ~= math.huge
    and value ~= -math.huge
end

local function clamp(value, lower, upper)
  if value < lower then
    return lower
  end
  if value > upper then
    return upper
  end
  return value
end

---@param options table?
---@return ClientInput
function Input.new(options)
  options = options or {}
  local send = options.send
  if send ~= nil and type(send) ~= "function" then
    error("Input.new 的 send 必须是函数", 2)
  end
  local tick_rate = options.tick_rate
  if not is_finite_number(tick_rate) or tick_rate <= 0 then
    tick_rate = Config.TICK_RATE
  end
  local deadzone = options.deadzone
  if not is_finite_number(deadzone) or deadzone < 0 or deadzone >= 1 then
    deadzone = DEFAULT_DEADZONE
  end
  local request_prefix = options.request_prefix
  if type(request_prefix) ~= "string"
    or #request_prefix < 1
    or #request_prefix > 32
    or not request_prefix:match(REQUEST_ID_PATTERN)
  then
    request_prefix = DEFAULT_REQUEST_PREFIX
  end
  local client_id = options.client_id
  if not ((type(client_id) == "string" and #client_id > 0) or math.type(client_id) == "integer") then
    client_id = DEFAULT_CLIENT_ID
  end
  return setmetatable({
    _send = send,
    _gate = options.gate or Protocol.CommandGate.new(),
    _client_id = client_id,
    _tick_rate = tick_rate,
    _deadzone = deadzone,
    _request_prefix = request_prefix,
    _tick = 0,
    _elapsed_ticks = 0,
    _seq = 0,
    _pending_direction = false,
    _pending_x = 0,
    _pending_y = 0,
    _has_sent_direction = false,
    _last_sent_x = 0,
    _last_sent_y = 0,
    _direction_blocked_tick = nil,
  }, Input)
end

---@param message table
---@return boolean, string?
function Input:_dispatch(message)
  local send = self._send
  if send == nil then
    return true, nil
  end
  local ok, err = send(message)
  if ok then
    return true, nil
  end
  return false, err or Input.REASONS.SEND_FAILED
end

function Input:_direction_matches_sent(x, y)
  return self._has_sent_direction
    and math.abs(x - self._last_sent_x) <= DIRECTION_CHANGE_EPSILON
    and math.abs(y - self._last_sent_y) <= DIRECTION_CHANGE_EPSILON
end

local function valid_request_id(request_id)
  return type(request_id) == "string"
    and #request_id >= 1
    and #request_id <= MAX_REQUEST_ID_BYTES
    and request_id:match(REQUEST_ID_PATTERN) ~= nil
end

function Input:tick()
  return self._tick
end

function Input:pending_direction()
  return self._pending_direction
end

function Input:flush_direction()
  if not self._pending_direction then
    return false, Input.REASONS.UNCHANGED
  end
  local x = self._pending_x
  local y = self._pending_y
  if self:_direction_matches_sent(x, y) then
    self._pending_direction = false
    return false, Input.REASONS.UNCHANGED
  end
  if self._direction_blocked_tick == self._tick then
    return false, Protocol.VERDICTS.RATE_LIMITED
  end
  local sent, send_error, message = self:_submit_command(Protocol.MESSAGE_TYPES.DIRECTION_INPUT, {
    direction_x = x,
    direction_y = y,
  }, nil, nil)
  if not sent then
    if send_error == Protocol.VERDICTS.RATE_LIMITED then
      self._direction_blocked_tick = self._tick
    else
      self._direction_blocked_tick = nil
    end
    return false, send_error
  end
  self._direction_blocked_tick = nil
  self._has_sent_direction = true
  self._last_sent_x = x
  self._last_sent_y = y
  self._pending_direction = false
  return true, nil, message
end

---@param message_type string
---@param fields table
---@param request_tag string?
---@param request_id string?
---@return boolean, string?, table?
function Input:_submit_command(message_type, fields, request_tag, request_id)
  local seq = self._seq + 1
  if request_tag ~= nil then
    if request_id ~= nil then
      if not valid_request_id(request_id) then
        return false, Protocol.ERRORS.INVALID_FIELD
      end
      fields.request_id = request_id
    else
      fields.request_id = self._request_prefix .. "-" .. request_tag .. "-" .. tostring(seq)
    end
  end
  local message, message_error = Protocol.new_message(message_type, seq, fields)
  if message == nil then
    return false, message_error
  end
  local verdict = self._gate:check(self._client_id, message, self._tick)
  if verdict ~= Protocol.VERDICTS.ACCEPT then
    return false, verdict
  end
  self._seq = seq
  local sent, send_error = self:_dispatch(message)
  if not sent then
    return false, send_error, message
  end
  return true, nil, message
end

function Input:enter_room(request_id)
  return self:_submit_command(Protocol.MESSAGE_TYPES.ENTER_ROOM, {}, "enter", request_id)
end

function Input:select_color(color_index, request_id)
  if not is_finite_number(color_index)
    or color_index ~= math.floor(color_index)
    or color_index < MIN_COLOR_INDEX
    or color_index > MAX_COLOR_INDEX
  then
    return false, Protocol.ERRORS.INVALID_FIELD
  end
  return self:_submit_command(Protocol.MESSAGE_TYPES.SELECT_COLOR, {
    color_index = math.tointeger(color_index),
  }, "select", request_id)
end

function Input:choose_revive(mode, request_id)
  if type(mode) ~= "string" or not REVIVE_MODE_SET[mode] then
    return false, Protocol.ERRORS.INVALID_FIELD
  end
  return self:_submit_command(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, {
    mode = mode,
  }, "revive", request_id)
end

function Input:purchase_request(product, request_id)
  if type(product) ~= "string" or not UPGRADE_SET[product] then
    return false, Protocol.ERRORS.INVALID_FIELD
  end
  return self:_submit_command(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, {
    product = product,
  }, "purchase", request_id)
end

function Input:cast_skill(skill, request_id)
  if type(skill) ~= "string" or not SKILL_SET[skill] then
    return false, Protocol.ERRORS.INVALID_FIELD
  end
  return self:_submit_command(Protocol.MESSAGE_TYPES.CAST_SKILL, {
    skill = skill,
  }, "skill", request_id)
end

function Input:set_direction(direction_x, direction_y)
  if not is_finite_number(direction_x) or not is_finite_number(direction_y) then
    return false, Protocol.ERRORS.INVALID_FIELD
  end
  local x = clamp(direction_x, -1, 1)
  local y = clamp(direction_y, -1, 1)
  local magnitude = math.sqrt(x * x + y * y)
  if magnitude < self._deadzone then
    x = 0
    y = 0
  elseif magnitude > 1 then
    x = x / magnitude
    y = y / magnitude
  end
  if self:_direction_matches_sent(x, y) then
    self._pending_direction = false
    return false, Input.REASONS.UNCHANGED
  end
  self._pending_direction = true
  self._pending_x = x
  self._pending_y = y
  return self:flush_direction()
end

function Input:advance(delta_seconds)
  if is_finite_number(delta_seconds) and delta_seconds > 0 then
    self._elapsed_ticks = self._elapsed_ticks + delta_seconds * self._tick_rate
    local whole_ticks = math.floor(self._elapsed_ticks + TICK_EPSILON)
    if whole_ticks > 0 then
      self._tick = self._tick + whole_ticks
      self._elapsed_ticks = self._elapsed_ticks - whole_ticks
      if self._elapsed_ticks < 0 then
        self._elapsed_ticks = 0
      end
    end
  end
  self:flush_direction()
  return self._tick
end

return Input
