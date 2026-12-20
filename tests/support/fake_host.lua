-- 离线宿主替身：模拟 SE 的 RunService、RemoteEvent 双端通道与全局注入。
local Connection = {}
Connection.__index = Connection

function Connection:Disconnect()
  if not self.Connected then
    return
  end
  self.Connected = false
  self._fn = nil
end

local Signal = {}
Signal.__index = Signal

function Signal.new()
  return setmetatable({
    _connections = {},
  }, Signal)
end

function Signal:Connect(fn)
  assert(type(fn) == "function", "Signal:Connect 需要函数")
  local connection = setmetatable({
    Connected = true,
    _fn = fn,
  }, Connection)
  self._connections[#self._connections + 1] = connection
  return connection
end

function Signal:Fire(...)
  local connections = self._connections
  local count = #connections
  for i = 1, count do
    local connection = connections[i]
    if connection.Connected and connection._fn ~= nil then
      connection._fn(...)
    end
  end
end

function Signal:listener_count()
  local count = 0
  local connections = self._connections
  for i = 1, #connections do
    if connections[i].Connected then
      count = count + 1
    end
  end
  return count
end

local FakeHost = {}
FakeHost.__index = FakeHost

function FakeHost.new()
  local self = setmetatable({
    services = {},
    remote_events = {},
    sent = {},
    local_player = { UserId = "acc-1" },
    _installed = false,
    _prev_game = nil,
    _prev_remote_event = nil,
  }, FakeHost)

  self.heartbeat = Signal.new()
  self.run_service = { Heartbeat = self.heartbeat }
  self.services.RunService = self.run_service
  self.game = {
    GetService = function(_, service_name)
      return self.services[service_name]
    end,
  }
  self.RemoteEvent = {
    New = function(event_name)
      return self:remote(event_name)
    end,
  }
  return self
end

function FakeHost:remote(event_name)
  local cached = self.remote_events[event_name]
  if cached ~= nil then
    return cached
  end
  local fake = self
  local remote = {
    OnServerEvent = Signal.new(),
    OnClientEvent = Signal.new(),
  }
  local function fire_server(remote_self, payload)
    local player = fake.local_player
    remote_self.OnServerEvent:Fire(player, payload)
  end
  local function fire_client(remote_self, player, payload)
    local messages = fake.sent[event_name]
    if messages == nil then
      messages = {}
      fake.sent[event_name] = messages
    end
    messages[#messages + 1] = { player = player, payload = payload }
    remote_self.OnClientEvent:Fire(payload)
  end
  local function fire_all_clients(remote_self, payload)
    local messages = fake.sent[event_name]
    if messages == nil then
      messages = {}
      fake.sent[event_name] = messages
    end
    messages[#messages + 1] = { broadcast = true, payload = payload }
    remote_self.OnClientEvent:Fire(payload)
  end
  remote.FireServer = fire_server
  remote.FireClient = fire_client
  remote.FireAllClients = fire_all_clients
  self.remote_events[event_name] = remote
  return remote
end

function FakeHost:install()
  if self._installed then
    return
  end
  self._installed = true
  self._prev_game = _G.game
  self._prev_remote_event = _G.RemoteEvent
  _G.game = self.game
  _G.RemoteEvent = self.RemoteEvent
end

function FakeHost:uninstall()
  if not self._installed then
    return
  end
  self._installed = false
  _G.game = self._prev_game
  _G.RemoteEvent = self._prev_remote_event
  self._prev_game = nil
  self._prev_remote_event = nil
end

function FakeHost:set_player(player)
  self.local_player = player
end

function FakeHost:advance_time(delta_seconds)
  self.heartbeat:Fire(delta_seconds)
end

function FakeHost:outbound(event_name)
  return self.sent[event_name] or {}
end

return FakeHost
