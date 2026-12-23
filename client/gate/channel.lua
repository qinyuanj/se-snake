-- 客户端消息通道：统一校验进出站协议并分发解码后的消息，不访问引擎全局。
local Protocol = require("common.arena_messages.api").Protocol
local Spoke = require("common.packages.spoke.api")

local channels = Protocol.CHANNELS

---@class ClientMessageListener
---@field dispose fun()

---@class ClientMessageChannel
---@field _listeners table<integer, fun(message: table)>
---@field _listener_order integer[]
---@field _next_listener_id integer
---@field _active_count integer
---@field _disposed boolean
---@field _pulses table<string, SpokeTrigger>
---@field triggers SpokeTrigger[]
---@field _pending table[]
---@field _head integer
---@field _tail integer
---@field _last_snapshot_wire string?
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
  local snapshot = Spoke.Trigger.new("SnapshotAccepted")
  local event = Spoke.Trigger.new("DomainEvent")
  local leaderboard = Spoke.Trigger.new("Leaderboard")
  local receipt = Spoke.Trigger.new("Receipt")
  return setmetatable({
    _listeners = {},
    _listener_order = {},
    _next_listener_id = 0,
    _active_count = 0,
    _disposed = false,
    _pulses = {
      [channels.SNAPSHOT] = snapshot,
      [channels.EVENT] = event,
      [channels.LEADERBOARD] = leaderboard,
      [channels.REVIVE] = receipt,
      [channels.SHOP] = receipt,
    },
    triggers = { snapshot, event, leaderboard, receipt },
    _pending = {},
    _head = 1,
    _tail = 0,
  }, Channel)
end

---@param listener fun(message: table)
---@param channel_name string?
---@return ClientMessageListener?, string?
function Channel:on_message(listener, channel_name)
  if self._disposed then
    return nil, "disposed"
  end
  if type(listener) ~= "function" then
    return nil, "invalid_listener"
  end
  self._next_listener_id = self._next_listener_id + 1
  local id = self._next_listener_id
  if channel_name ~= nil then
    local pulse = self._pulses[channel_name]
    self._listeners[id] = function(message)
      if self._pulses[message.channel] == pulse then
        listener(message)
      end
    end
  else
    self._listeners[id] = listener
  end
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
---@param expected_channel string
---@return table?, string?
function Channel:receive_wire(wire, expected_channel)
  if self._disposed then
    return nil, "disposed"
  end
  local encoded, unwrap_err = Protocol.unwrap_payload(wire)
  if encoded == nil then return nil, unwrap_err end
  -- 快照序号门禁已拒绝完全相同的重放；只缓存最近一份已校验线报文。
  if expected_channel == channels.SNAPSHOT and encoded == self._last_snapshot_wire then
    return nil, "stale_snapshot"
  end
  local message, decode_err = Protocol.decode(encoded)
  if message == nil then
    return nil, decode_err
  end
  if message.channel ~= expected_channel then
    return nil, Protocol.ERRORS.CHANNEL_MISMATCH
  end
  if expected_channel == channels.SNAPSHOT then self._last_snapshot_wire = encoded end
  return message
end

---@param message table
function Channel:publish(message)
  if self._disposed then
    return
  end
  self._pulses[message.channel]:invoke(message)
end

---@param message table
function Channel:enqueue(message)
  self._tail = self._tail + 1
  self._pending[self._tail] = message
end

---@param consume fun(message: table)
function Channel:drain(consume)
  for index = self._head, self._tail do
    if self._disposed then
      return
    end
    local message = self._pending[index]
    ---@cast message -nil
    self._pending[index] = nil
    self._head = index + 1
    consume(message)
  end
  if self._head > self._tail then
    self._head = 1
    self._tail = 0
  end
end

---@param message table
function Channel:dispatch(message)
  local listeners = self._listeners
  local order = self._listener_order
  local count = #order
  for i = 1, count do
    if self._disposed then
      return
    end
    ---@type fun(message: table)?
    local listener = listeners[order[i]]
    if listener ~= nil then
      ---@cast listener fun(...: any)
      pcall(listener, message)
    end
  end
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
  if message.channel ~= channels.COMMAND then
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
  self._last_snapshot_wire = nil
  self._listeners = {}
  self._listener_order = {}
  self._next_listener_id = 0
  self._active_count = 0
  self._pending = {}
  self._head = 1
  self._tail = 0
  return true
end

return Channel
