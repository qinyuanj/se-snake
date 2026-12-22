-- 客户端消息通道：统一校验进出站协议并分发解码后的消息，不访问引擎全局。
local Protocol = require("common.arena_messages.api").Protocol

---@class ClientMessageListener
---@field dispose fun()

---@class ClientMessageChannel
---@field _listeners table<integer, fun(message: table)>
---@field _listener_order integer[]
---@field _next_listener_id integer
---@field _active_count integer
---@field _disposed boolean
local Channel = {}
Channel.__index = Channel

local function remove_listener(channel, id)
  if channel._listeners[id] == nil then
    return
  end
  channel._listeners[id] = nil
  channel._active_count = channel._active_count - 1
  if channel._active_count == 0 then
    channel._listeners = {}
    channel._listener_order = {}
    channel._next_listener_id = 0
  end
end

---@return ClientMessageChannel
function Channel.new()
  return setmetatable({
    _listeners = {},
    _listener_order = {},
    _next_listener_id = 0,
    _active_count = 0,
    _disposed = false,
  }, Channel)
end

---@param listener fun(message: table)
---@return ClientMessageListener?, string?
function Channel:on_message(listener)
  if self._disposed then
    return nil, "disposed"
  end
  if type(listener) ~= "function" then
    return nil, "invalid_listener"
  end
  self._next_listener_id = self._next_listener_id + 1
  local id = self._next_listener_id
  self._listeners[id] = listener
  self._listener_order[#self._listener_order + 1] = id
  self._active_count = self._active_count + 1

  local owner = self
  local disposed = false
  local handle = {}
  handle.dispose = function()
    if disposed then
      return
    end
    disposed = true
    remove_listener(owner, id)
  end
  return handle
end

---@param wire any
---@param expected_channel string?
---@return table?, string?
function Channel:receive_wire(wire, expected_channel)
  if self._disposed then
    return nil, "disposed"
  end
  local message, decode_err = Protocol.decode_payload(wire)
  if message == nil then
    return nil, decode_err
  end
  if expected_channel ~= nil and message.channel ~= expected_channel then
    return nil, Protocol.ERRORS.CHANNEL_MISMATCH
  end

  local listeners = self._listeners
  local order = self._listener_order
  local count = #order
  for i = 1, count do
    ---@type fun(message: table)?
    local listener = listeners[order[i]]
    if listener ~= nil then
      ---@cast listener fun(...: any)
      pcall(listener, message)
    end
  end
  return message, nil
end

---@param remote any
---@param message any
---@return boolean, string?
function Channel:send(remote, message)
  if self._disposed then
    return false, "disposed"
  end
  if remote == nil then
    return false, "remote_unavailable"
  end
  if type(remote.FireServer) ~= "function" then
    return false, "remote_unavailable"
  end
  if type(message) ~= "table" then
    return false, Protocol.ERRORS.INVALID_PAYLOAD
  end
  if message.channel ~= Protocol.CHANNELS.COMMAND then
    return false, Protocol.ERRORS.CHANNEL_MISMATCH
  end
  local envelope, encode_err = Protocol.encode_envelope(message)
  if envelope == nil then
    return false, encode_err
  end
  local ok, fire_err = pcall(remote.FireServer, remote, envelope)
  if not ok then
    return false, tostring(fire_err)
  end
  return true
end

function Channel:dispose()
  if self._disposed then
    return true
  end
  self._disposed = true
  self._listeners = {}
  self._listener_order = {}
  self._next_listener_id = 0
  self._active_count = 0
  return true
end

return Channel
