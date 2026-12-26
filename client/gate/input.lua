-- 客户端输入采集：归一化摇杆方向并按协议限频生成合法指令，不本地判定任何玩法结果。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol

local TICK_RATE, TICK_EPS, DEADZONE, DIR_EPS = Kernel.Config.TICK_RATE, 1e-9, 0.05, 0.001
local CLIENT_ID, REQ_PAT = "local_client", "^[A-Za-z0-9_%.:@%-]+$"
local MAX_REQ_BYTES = Protocol.LIMITS.MAX_REQUEST_ID_BYTES
local MIN_COLOR, MAX_COLOR = Protocol.LIMITS.MIN_COLOR_INDEX, Protocol.LIMITS.MAX_COLOR_INDEX

---@class ClientInput
---@field _send (fun(msg: table): boolean, string?)?
---@field _gate table
---@field _request_prefix string
---@field _direction_blocked_tick integer?
---@field choose_revive fun(self: ClientInput, mode: string, request_id: string?): boolean, string?, table?
---@field purchase_request fun(self: ClientInput, product: string, request_id: string?): boolean, string?, table?
---@field cast_skill fun(self: ClientInput, skill: string, request_id: string?): boolean, string?, table?
local Input = {
  DIRECTION_DEADZONE = DEADZONE,
  DIRECTION_CHANGE_EPSILON = DIR_EPS,
  REASONS = { UNCHANGED = "unchanged", SEND_FAILED = "send_failed" },
}
Input.__index = Input
local next_id = 0

local function is_finite(v) return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge end

---@param options table?
---@return ClientInput
function Input.new(options)
  local send = (options or {}).send
  if send ~= nil and type(send) ~= "function" then error("Input.new 的 send 必须是函数", 2) end
  next_id = next_id + 1
  -- 持久化 processed_requests 跨会话去重，默认请求前缀须跨 Input 实例与客户端重进均不同。
  local prefix = "c" .. tostring(math.random(100000000, 999999999))
    .. tostring(math.random(100000000, 999999999)) .. "-" .. tostring(next_id)
  return setmetatable({
    _send = send, _gate = Protocol.CommandGate.new(), _tick = 0, _elapsed_ticks = 0, _seq = 0,
    _request_prefix = prefix, _pending_direction = false, _pending_x = 0, _pending_y = 0,
    _has_sent_direction = false, _last_sent_x = 0, _last_sent_y = 0, _direction_blocked_tick = nil,
  }, Input)
end

function Input:_submit_command(msg_type, fields, tag, req_id)
  local seq = self._seq + 1
  if tag ~= nil then
    if req_id ~= nil then
      if type(req_id) ~= "string" or #req_id < 1 or #req_id > MAX_REQ_BYTES or req_id:match(REQ_PAT) == nil then
        return false, Protocol.ERRORS.INVALID_FIELD
      end
      fields.request_id = req_id
    else
      fields.request_id = self._request_prefix .. "-" .. tag .. "-" .. tostring(seq)
    end
  end
  local message, msg_err = Protocol.new_message(msg_type, seq, fields)
  if message == nil then return false, msg_err end
  local verdict = self._gate:check(CLIENT_ID, message, self._tick)
  if verdict ~= Protocol.VERDICTS.ACCEPT then return false, verdict end
  self._seq = seq
  if self._send ~= nil then
    local ok, err = self._send(message)
    if not ok then return false, err or Input.REASONS.SEND_FAILED, message end
  end
  return true, nil, message
end

function Input:flush_direction()
  if not self._pending_direction then return false, Input.REASONS.UNCHANGED end
  local x, y = self._pending_x, self._pending_y
  if self._has_sent_direction
    and math.abs(x - self._last_sent_x) <= DIR_EPS and math.abs(y - self._last_sent_y) <= DIR_EPS then
    self._pending_direction = false
    return false, Input.REASONS.UNCHANGED
  end
  if self._direction_blocked_tick == self._tick then return false, Protocol.VERDICTS.RATE_LIMITED end
  local sent, err, msg = self:_submit_command(
    Protocol.MESSAGE_TYPES.DIRECTION_INPUT, { direction_x = x, direction_y = y }
  )
  if not sent then
    self._direction_blocked_tick = err == Protocol.VERDICTS.RATE_LIMITED and self._tick or nil
    return false, err
  end
  self._direction_blocked_tick, self._has_sent_direction = nil, true
  self._last_sent_x, self._last_sent_y, self._pending_direction = x, y, false
  return true, nil, msg
end

function Input:enter_room(rid) return self:_submit_command(Protocol.MESSAGE_TYPES.ENTER_ROOM, {}, "enter", rid) end

function Input:select_color(ci, request_id)
  if not is_finite(ci) or ci ~= math.floor(ci) or ci < MIN_COLOR or ci > MAX_COLOR then
    return false, Protocol.ERRORS.INVALID_FIELD
  end
  return self:_submit_command(
    Protocol.MESSAGE_TYPES.SELECT_COLOR, { color_index = math.tointeger(ci) }, "select", request_id
  )
end

for _, spec in ipairs({
  { "choose_revive", Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, "mode", Protocol.REVIVE_MODES, "revive" },
  { "purchase_request", Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, "product", Protocol.UPGRADES, "purchase" },
  { "cast_skill", Protocol.MESSAGE_TYPES.CAST_SKILL, "skill", Protocol.SKILLS, "skill" },
}) do
  local allowed = {}
  for _, v in pairs(spec[4]) do allowed[v] = true end
  Input[spec[1]] = function(self, value, request_id)
    if type(value) ~= "string" or not allowed[value] then return false, Protocol.ERRORS.INVALID_FIELD end
    return self:_submit_command(spec[2], { [spec[3]] = value }, spec[5], request_id)
  end
end

function Input:set_direction(dx, dy)
  if not is_finite(dx) or not is_finite(dy) then return false, Protocol.ERRORS.INVALID_FIELD end
  local x, y = math.max(-1.0, math.min(1.0, dx)), math.max(-1.0, math.min(1.0, dy))
  local mag = math.sqrt(x * x + y * y)
  if mag < DEADZONE then
    x, y = 0.0, 0.0
  elseif mag > 1 then
    x, y = x / mag, y / mag
  end
  self._pending_direction, self._pending_x, self._pending_y = true, x, y
  return self:flush_direction()
end

function Input:advance(dt)
  if is_finite(dt) and dt > 0 then
    self._elapsed_ticks = self._elapsed_ticks + dt * TICK_RATE
    local whole = math.floor(self._elapsed_ticks + TICK_EPS)
    if whole > 0 then
      self._tick, self._elapsed_ticks = self._tick + whole, math.max(0, self._elapsed_ticks - whole)
    end
  end
  self:flush_direction()
  return self._tick
end

return Input
