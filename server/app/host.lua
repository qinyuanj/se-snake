local spoke = require("common.packages.spoke.api")
local Protocol = require("common.protocol.api").Protocol
local Runtime = require("server.app.runtime")

-- 静态作用域只执行一次初始化块，随后立即释放闭包引用。
local StaticScope = spoke.Epoch.extend("StaticScope", {
  auto_arm_tick_after_init = false,
  constructor = function(self, block)
    if block ~= nil and type(block) ~= "function" then
      error("StaticScope.new expects a block function", 2)
    end
    self._block = block
  end,
  init = function(self, s)
    local block = self._block
    self._block = nil
    if block ~= nil then
      block(s)
    end
    return nil
  end,
})

local Host = {
  StaticScope = StaticScope,
}

---@class ServerHostConnection
---@field Disconnect fun(self: ServerHostConnection)

---@class ServerHostSignal
---@field Connect fun(self: ServerHostSignal, callback: fun(...: any)): ServerHostConnection

---@class ServerHostRemoteEvent
---@field OnServerEvent ServerHostSignal
---@field FireAllClients fun(self: ServerHostRemoteEvent, payload: any)
---@field FireClient fun(self: ServerHostRemoteEvent, player: any, payload: any)

---@class ServerHostSession
---@field runtime SnakeRuntime
---@field outbound table<string, ServerHostRemoteEvent>
---@field connections ServerHostConnection[]

---@type string[]
local SERVER_TO_CLIENT_CHANNELS = {}
for _, channel_name in pairs(Protocol.CHANNELS) do
  if channel_name ~= Protocol.CHANNELS.COMMAND then
    SERVER_TO_CLIENT_CHANNELS[#SERVER_TO_CLIENT_CHANNELS + 1] = channel_name
  end
end
table.sort(SERVER_TO_CLIENT_CHANNELS)

---@type ServerHostSession?
local active_session = nil

---@param player any
---@return string?
local function resolve_account_id(player)
  if player == nil then
    return nil
  end
  local player_type = type(player)
  if player_type ~= "table" and player_type ~= "userdata" then
    return nil
  end
  local user_id = player.UserId
  if type(user_id) == "string" and #user_id > 0 then
    return user_id
  end
  return nil
end

---@param session ServerHostSession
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

---@param session ServerHostSession
---@param message table
---@return ServerHostRemoteEvent?, string?, string?
local function encode_and_resolve(session, message)
  local wire, encode_err = session.runtime:encode_message(message)
  if wire == nil then
    return nil, nil, encode_err
  end
  local remote = session.outbound[message.channel]
  if remote == nil then
    return nil, nil, Protocol.ERRORS.CHANNEL_MISMATCH
  end
  return remote, wire, nil
end

-- 宿主编排挂载入口：幂等创建模拟、定时驱动与网络通道，重复调用不重复订阅。
---@return boolean, string?
function Host.mount()
  if active_session ~= nil then
    return true
  end
  if game == nil or RemoteEvent == nil then
    return false, "host_unavailable"
  end
  ---@type any
  local run_service = game:GetService("RunService")
  if run_service == nil or run_service.Heartbeat == nil then
    return false, "run_service_unavailable"
  end
  ---@type ServerHostRemoteEvent?
  local command_remote = RemoteEvent.New(Protocol.CHANNELS.COMMAND)
  if command_remote == nil then
    return false, "remote_event_unavailable"
  end

  ---@type ServerHostSession
  local session = {
    runtime = Runtime.new(),
    outbound = {},
    connections = {},
  }
  local function broadcast(channel_name, wire)
    local remote = session.outbound[channel_name]
    if remote == nil then
      return false, "unknown_channel"
    end
    remote:FireAllClients(wire)
    return true
  end
  session.runtime:bind_transport({ broadcast = broadcast })

  for i = 1, #SERVER_TO_CLIENT_CHANNELS do
    local channel_name = SERVER_TO_CLIENT_CHANNELS[i]
    ---@type ServerHostRemoteEvent?
    local remote = RemoteEvent.New(channel_name)
    if remote == nil then
      session.runtime:dispose()
      return false, "remote_event_unavailable"
    end
    session.outbound[channel_name] = remote
  end

  local command_connection = command_remote.OnServerEvent:Connect(function(player, payload)
    if active_session ~= session then
      return
    end
    local account_id = resolve_account_id(player)
    if account_id == nil then
      return
    end
    session.runtime:receive_wire(account_id, payload)
  end)
  session.connections[#session.connections + 1] = command_connection

  local heartbeat_connection = run_service.Heartbeat:Connect(function(delta_seconds)
    if active_session ~= session then
      return
    end
    session.runtime:advance(delta_seconds)
  end)
  session.connections[#session.connections + 1] = heartbeat_connection

  active_session = session
  return true
end

-- 宿主编排释放入口：幂等断开定时器与网络订阅，并释放运行期引用。
---@return boolean
function Host.dispose()
  local session = active_session
  if session == nil then
    return true
  end
  active_session = nil
  disconnect_all(session)
  session.outbound = {}
  session.runtime:dispose()
  return true
end

---@param message table
---@return boolean, string?
function Host.broadcast(message)
  local session = active_session
  if session == nil then
    return false, "not_mounted"
  end
  local remote, wire, err = encode_and_resolve(session, message)
  if remote == nil then
    return false, err
  end
  remote:FireAllClients(wire)
  return true
end

---@param player any
---@param message table
---@return boolean, string?
function Host.send_to(player, message)
  local session = active_session
  if session == nil then
    return false, "not_mounted"
  end
  if player == nil then
    return false, "invalid_player"
  end
  local remote, wire, err = encode_and_resolve(session, message)
  if remote == nil then
    return false, err
  end
  remote:FireClient(player, wire)
  return true
end

return Host
