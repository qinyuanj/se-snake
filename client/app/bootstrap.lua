local spoke = require("common.packages.spoke.api")
local Protocol = require("common.protocol.api").Protocol
local Channel = require("client.app.channel")
local Input = require("client.app.input")
local Projection = require("client.app.projection")

-- 静态作用域只执行一次初始化块，随后立即释放闭包引用。
local StaticScope = spoke.Epoch.extend("StaticScope", {
  auto_arm_tick_after_init = false,
  constructor = function(self, initFn)
    if initFn ~= nil and type(initFn) ~= "function" then
      error("StaticScope.new expects a block function", 2)
    end
    self._init_fn = initFn
  end,
  init = function(self, s)
    local initFn = self._init_fn
    self._init_fn = nil
    if initFn ~= nil then
      initFn(s)
    end
    return nil
  end,
})

local Bootstrap = {
  StaticScope = StaticScope,
}

---@class ClientBootstrapConnection
---@field Disconnect fun(self: ClientBootstrapConnection)

---@class ClientBootstrapSignal
---@field Connect fun(self: ClientBootstrapSignal, callback: fun(payload: any)): ClientBootstrapConnection

---@class ClientBootstrapRemoteEvent
---@field OnClientEvent ClientBootstrapSignal
---@field FireServer fun(self: ClientBootstrapRemoteEvent, payload: string)

---@class ClientBootstrapSession
---@field command_remote ClientBootstrapRemoteEvent?
---@field connections ClientBootstrapConnection[]
---@field projection ClientProjection?
---@field input ClientInput?
---@field projection_listener ClientMessageListener?

---@type string[]
local SERVER_TO_CLIENT_CHANNELS = {}
for _, channel_name in pairs(Protocol.CHANNELS) do
  if channel_name ~= Protocol.CHANNELS.COMMAND then
    SERVER_TO_CLIENT_CHANNELS[#SERVER_TO_CLIENT_CHANNELS + 1] = channel_name
  end
end
table.sort(SERVER_TO_CLIENT_CHANNELS)

local channel = Channel.new()
---@type ClientBootstrapSession?
local active_session = nil

---@param session ClientBootstrapSession
local function disconnect_all(session)
  local connections = session.connections
  for i = #connections, 1, -1 do
    local connection = connections[i]
    if connection ~= nil then
      connection:Disconnect()
    end
  end
  session.connections = {}
end

-- 客户端编排初始化入口：幂等建立全部服务端下行通道订阅。
---@param options table?
---@return boolean, string?
function Bootstrap.init(options)
  if active_session ~= nil then
    return true
  end
  if game == nil or RemoteEvent == nil then
    return false, "host_unavailable"
  end
  ---@type ClientBootstrapRemoteEvent?
  local command_remote = RemoteEvent.New(Protocol.CHANNELS.COMMAND)
  if command_remote == nil then
    return false, "remote_event_unavailable"
  end

  local local_account_id = nil
  if type(options) == "table" then
    local_account_id = options.local_account_id
  end
  local projection = Projection.new({ local_account_id = local_account_id })
  local input = Input.new({
    send = function(message)
      return Bootstrap.send(message)
    end,
  })

  ---@type ClientBootstrapSession
  local session = {
    command_remote = command_remote,
    connections = {},
    projection = projection,
    input = input,
  }
  for i = 1, #SERVER_TO_CLIENT_CHANNELS do
    local channel_name = SERVER_TO_CLIENT_CHANNELS[i]
    ---@type ClientBootstrapRemoteEvent?
    local remote = RemoteEvent.New(channel_name)
    if remote == nil or remote.OnClientEvent == nil then
      disconnect_all(session)
      return false, "remote_event_unavailable"
    end
    local connection = remote.OnClientEvent:Connect(function(payload)
      if active_session ~= session then
        return
      end
      channel:receive_wire(payload, channel_name)
    end)
    session.connections[#session.connections + 1] = connection
  end

  local projection_listener, listener_error = channel:on_message(function(message)
    if active_session ~= session then
      return
    end
    projection:receive_message(message)
  end)
  if projection_listener == nil then
    disconnect_all(session)
    return false, listener_error
  end
  session.projection_listener = projection_listener

  active_session = session
  return true
end

-- 客户端编排释放入口：幂等断开网络订阅并清空消息通道监听器。
---@return boolean
function Bootstrap.dispose()
  local session = active_session
  active_session = nil
  if session ~= nil then
    if session.projection_listener ~= nil then
      session.projection_listener:dispose()
    end
    disconnect_all(session)
    session.command_remote = nil
    session.projection = nil
    session.input = nil
    session.projection_listener = nil
  end
  channel:dispose()
  channel = Channel.new()
  return true
end

---@return ClientProjection?
function Bootstrap.projection()
  local session = active_session
  if session == nil then
    return nil
  end
  return session.projection
end

---@return ClientInput?
function Bootstrap.input()
  local session = active_session
  if session == nil then
    return nil
  end
  return session.input
end

---@param delta_seconds number
---@return boolean
function Bootstrap.advance(delta_seconds)
  local session = active_session
  if session == nil or session.projection == nil or session.input == nil then
    return false
  end
  session.projection:advance(delta_seconds)
  session.input:advance(delta_seconds)
  return true
end

---@param listener fun(message: table)
---@return ClientMessageListener?, string?
function Bootstrap.on_message(listener)
  return channel:on_message(listener)
end

---@param message table
---@return boolean, string?
function Bootstrap.send(message)
  local session = active_session
  if session == nil then
    return false, "not_initialized"
  end
  return channel:send(session.command_remote, message)
end

return Bootstrap
