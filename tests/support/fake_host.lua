-- 离线宿主替身：模拟 SE 的 RunService、RemoteEvent、DataStoreService、CommodityService 与全局注入。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local FakeServices = require("tests.support.fake_services")
local GoodsCatalog = require("tests.support.server_gate_harness").GoodsCatalog

local Config = Kernel.Config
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
    local_player = nil,
    _installed = false,
    _prev_game = nil,
    _prev_remote_event = nil,
    _prev_enums = nil,
    _engine_types = setmetatable({}, { __mode = "k" }),
  }, FakeHost)

  self.heartbeat = Signal.new()
  self.frame_update = Signal.new()
  self.run_service = {
    Heartbeat = self.heartbeat,
    FrameUpdate = self.frame_update,
  }
  self.enums = FakeServices.new_enums()
  self.task_service = FakeServices.TaskService.new()
  self.players_service = FakeServices.PlayersService.new()
  self.data_store_service = FakeServices.DataStoreService.new()
  self.commodity_service = FakeServices.CommodityService.new()
  for _, entry in ipairs(GoodsCatalog.list()) do
    local product, raw_id = entry.product, entry.raw_id
    local currency, price
    local upgrade = Config.PERMANENT_UPGRADES[product]
    if upgrade ~= nil then
      currency = self.enums.CurrencyType.GOLD
      price = upgrade.PRICE_GOLD_BEANS
    elseif product == Protocol.REVIVE_MODES.KEEP_REVIVE then
      currency = self.enums.CurrencyType.GOLD
      price = Config.REVIVE.KEEP_REVIVE_PRICE_GOLD_BEANS
    else
      assert(product == Protocol.REVIVE_MODES.PARADISE_COIN, "未预期的商品键: " .. tostring(product))
      currency = self.enums.CurrencyType.GALLERY
      price = Config.REVIVE.PARADISE_COIN_REVIVE_PRICE
    end
    self.commodity_service:register_goods(raw_id, {
      RawId = raw_id,
      IsForSale = true,
      Price = { [currency] = price },
    })
  end
  self.services.RunService = self.run_service
  self.services.DataStoreService = self.data_store_service
  self.services.CommodityService = self.commodity_service
  self.services.Task = self.task_service
  self.services.Players = self.players_service
  self.local_player = self:make_player("acc-1")
  self.players_service.LocalPlayer = self.local_player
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

function FakeHost:make_player(user_id)
  local signals = {}
  local player = {
    UserId = user_id,
    LoseClient = Signal.new(),
    _custom_event_signals = signals,
  }
  player.GetCustomEventSignal = function(_, event_name)
    local signal = signals[event_name]
    if signal == nil then
      signal = Signal.new()
      signals[event_name] = signal
    end
    return signal
  end
  player.GetName = function()
    return tostring(user_id)
  end
  return player
end

-- 从商品目录真源查询商品键对应的平台正式 RawId，供测试断言与假宿主商品表对齐。
function FakeHost:goods_raw_id(product)
  return GoodsCatalog.get_raw_id(product)
end

function FakeHost:add_player(player)
  return self.players_service:add_player(player)
end

function FakeHost:remove_player(player)
  self.players_service:remove_player(player)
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
  self._prev_enums = _G.Enums
  _G.game = self.game
  _G.RemoteEvent = self.RemoteEvent
  _G.Enums = self.enums
end

function FakeHost:uninstall()
  if not self._installed then
    return
  end
  self._installed = false
  _G.game = self._prev_game
  _G.RemoteEvent = self._prev_remote_event
  _G.Enums = self._prev_enums
  self._prev_game = nil
  self._prev_remote_event = nil
  self._prev_enums = nil
end

function FakeHost:set_player(player)
  self.local_player = player
  self.players_service.LocalPlayer = player
end

-- 用弱键标记宿主 fake 对象的引擎类名，不在 fake 对象表上写入任何标记字段。
function FakeHost:tag_engine_type(value, class_name)
  assert(value ~= nil, "tag_engine_type 需要非 nil 对象")
  self._engine_types[value] = class_name
  return value
end

-- 临时包装 _G.type 模拟 SE 引擎按类名返回类型；无论回调返回或抛错都恢复原 _G.type。
-- 支持 with_engine_type(fn)（仅查弱键标记）或 with_engine_type(custom_fn, fn)。
function FakeHost:with_engine_type(engine_type_fn, fn)
  if fn == nil then
    fn = engine_type_fn
    engine_type_fn = nil
  end
  assert(type(fn) == "function", "with_engine_type 需要回调函数")
  local original_type = _G.type
  local engine_types = self._engine_types
  _G.type = function(value)
    if engine_type_fn ~= nil then
      local custom = engine_type_fn(value, original_type)
      if custom ~= nil then
        return custom
      end
    end
    local tagged = engine_types[value]
    if tagged ~= nil then
      return tagged
    end
    return original_type(value)
  end
  local results = table.pack(pcall(fn))
  _G.type = original_type
  if not results[1] then
    error(results[2], 0)
  end
  return table.unpack(results, 2, results.n)
end

function FakeHost:advance_time(delta_seconds)
  self.heartbeat:Fire(delta_seconds)
end

function FakeHost:advance_frame(delta_seconds)
  self.frame_update:Fire(delta_seconds)
end

function FakeHost:outbound(event_name)
  return self.sent[event_name] or {}
end

function FakeHost:account_store(name, scope)
  return self.data_store_service:GetDataStore(name or "snake_accounts", scope or "global")
end

function FakeHost:ordered_store(name, scope)
  return self.data_store_service:GetOrderedDataStore(name, scope or "global")
end

return FakeHost
