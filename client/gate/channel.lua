-- 客户端消息通道：统一校验进出站协议并分发解码后的消息，不访问引擎全局。
local Protocol = require("common.arena_messages.api").Protocol
local CH = Protocol.CHANNELS
-- 下行通道按分发组归类：REVIVE 与 SHOP 共享 "receipt" 合并回执组，避免复活与商店回执互相抢占。
local CHANNEL_GROUPS = {
  [CH.SNAPSHOT] = "snapshot", [CH.EVENT] = "event", [CH.LEADERBOARD] = "leaderboard",
  [CH.REVIVE] = "receipt", [CH.SHOP] = "receipt",
}

---@class ClientMessageListener
---@field dispose fun()

---@class ClientMessageChannel
---@field _entries { fn: (fun(message: table))?, group: (string|false)? }[]
---@field _pending table[]
---@field _active_count integer
---@field _disposed boolean
---@field _head integer
---@field _tail integer
local Channel = {}
Channel.__index = Channel

local function reset(self, disposed)
  self._disposed, self._entries, self._active_count, self._pending, self._head, self._tail = disposed, {}, 0, {}, 1, 0
  return self
end

---@return ClientMessageChannel
function Channel.new() return setmetatable(reset({}, false), Channel) end

-- 省略 channel_name 接收全部通道；传入时按 CHANNEL_GROUPS 归组，未登记通道不匹配任何消息。
---@param listener fun(message: table)
---@param channel_name string?
---@return ClientMessageListener?, string?
function Channel:on_message(listener, channel_name)
  if self._disposed then return nil, "disposed" end
  if type(listener) ~= "function" then return nil, "invalid_listener" end
  local group = nil
  if channel_name ~= nil then group = CHANNEL_GROUPS[channel_name] or false end
  local entry = { fn = listener, group = group }
  self._entries[#self._entries + 1], self._active_count = entry, self._active_count + 1
  return { dispose = function()
    if entry.fn == nil then return end
    entry.fn, self._active_count = nil, self._active_count - 1
    if self._active_count == 0 then self._entries = {} end
  end }
end

---@return table?, string?
function Channel:receive_wire(wire, expected_channel)
  if self._disposed then return nil, "disposed" end
  local body, err = Protocol.unwrap_payload(wire)
  if body ~= nil then body, err = Protocol.decode(body) end
  if body == nil then return nil, err end
  if body.channel ~= expected_channel then return nil, Protocol.ERRORS.CHANNEL_MISMATCH end
  return body
end

function Channel:enqueue(message) self._tail, self._pending[self._tail + 1] = self._tail + 1, message end

function Channel:drain(consume)
  -- 固定循环尾界：消费期间重入 enqueue 的消息延后到下一轮 drain，避免插队。
  for index = self._head, self._tail do
    if self._disposed then return end
    local message = self._pending[index]
    self._pending[index], self._head = nil, index + 1
    if message ~= nil then consume(message) end
  end
  if self._head > self._tail then self._head, self._tail = 1, 0 end
end

function Channel:dispatch(message)
  if self._disposed then return end
  local group, entries = CHANNEL_GROUPS[message.channel], self._entries
  for i = 1, #entries do
    if self._disposed then return end
    local e = entries[i]
    if e ~= nil and e.fn ~= nil and (e.group == nil or e.group == group) then pcall(e.fn, message) end
  end
end

---@return boolean, string?
function Channel:send(remote, message)
  if self._disposed then return false, "disposed" end
  if remote == nil or type(remote.FireServer) ~= "function" then return false, "remote_unavailable" end
  if type(message) ~= "table" then return false, Protocol.ERRORS.INVALID_PAYLOAD end
  if message.channel ~= CH.COMMAND then return false, Protocol.ERRORS.CHANNEL_MISMATCH end
  local env, err = Protocol.encode_envelope(message)
  if env == nil then return false, err end
  local ok, fire_err = pcall(remote.FireServer, remote, env)
  return ok, not ok and tostring(fire_err) or nil
end

---@return boolean
function Channel:dispose()
  if not self._disposed then reset(self, true) end
  return true
end

return Channel
