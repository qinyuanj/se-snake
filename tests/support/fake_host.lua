-- 离线宿主替身：模拟 SE 的 RunService、RemoteEvent、DataStoreService、CommodityService 与全局注入。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local FakeServices = require("tests.support.fake_services")
local GoodsCatalog = require("tests.support.server_gate_harness").GoodsCatalog

local Config, Signal = Kernel.Config, FakeServices.Signal

local function record_sent(fake, event_name, entry)
  local messages = fake.sent[event_name] or {}
  fake.sent[event_name] = messages
  messages[#messages + 1] = entry
end

local function register_catalog_goods(commodity_service, currency_type)
  for _, entry in ipairs(GoodsCatalog.list()) do
    local product, raw_id = entry.product, entry.raw_id
    local upgrade, currency = Config.PERMANENT_UPGRADES[product], currency_type.GOLD
    local price
    if upgrade ~= nil then
      price = upgrade.PRICE_GOLD_BEANS
    elseif product == Protocol.REVIVE_MODES.KEEP_REVIVE then
      price = Config.REVIVE.KEEP_REVIVE_PRICE_GOLD_BEANS
    else
      assert(product == Protocol.REVIVE_MODES.PARADISE_COIN, "未预期的商品键: " .. tostring(product))
      currency, price = currency_type.GALLERY, Config.REVIVE.PARADISE_COIN_REVIVE_PRICE
    end
    commodity_service:register_goods(raw_id, { RawId = raw_id, IsForSale = true, Price = { [currency] = price } })
  end
end

local Host = {}
Host.__index = Host

function Host.new()
  local hb, fu, enums = Signal.new(), Signal.new(), FakeServices.new_enums()
  local task_svc, players_svc = FakeServices.TaskService.new(), FakeServices.PlayersService.new()
  local ds_svc, comm_svc = FakeServices.DataStoreService.new(), FakeServices.CommodityService.new()
  local run_svc = { Heartbeat = hb, FrameUpdate = fu }
  register_catalog_goods(comm_svc, enums.CurrencyType)
  local self = setmetatable({
    heartbeat = hb, frame_update = fu, run_service = run_svc, enums = enums, task_service = task_svc,
    players_service = players_svc, data_store_service = ds_svc, commodity_service = comm_svc,
    services = {
      RunService = run_svc, DataStoreService = ds_svc,
      CommodityService = comm_svc, Task = task_svc, Players = players_svc,
    },
    remote_events = {}, sent = {}, _installed = false, _engine_types = setmetatable({}, { __mode = "k" }),
  }, Host)
  self.local_player = self:make_player("acc-1")
  self.players_service.LocalPlayer = self.local_player
  self.game = { GetService = function(_, service_name) return self.services[service_name] end }
  self.RemoteEvent = { New = function(event_name) return self:remote(event_name) end }
  return self
end

function Host:make_player(user_id)
  local signals = {}
  return {
    UserId = user_id, LoseClient = Signal.new(), _custom_event_signals = signals,
    GetCustomEventSignal = function(_, event_name)
      if signals[event_name] == nil then signals[event_name] = Signal.new() end
      return signals[event_name]
    end,
  }
end

function Host:remote(event_name)
  local cached = self.remote_events[event_name]
  if cached ~= nil then return cached end
  local fake, remote = self, { OnServerEvent = Signal.new(), OnClientEvent = Signal.new() }

  function remote.FireServer(remote_self, payload) remote_self.OnServerEvent:Fire(fake.local_player, payload) end

  function remote.FireClient(remote_self, player, payload)
    record_sent(fake, event_name, { player = player, payload = payload })
    remote_self.OnClientEvent:Fire(payload)
  end

  function remote.FireAllClients(remote_self, payload)
    record_sent(fake, event_name, { broadcast = true, payload = payload })
    remote_self.OnClientEvent:Fire(payload)
  end

  self.remote_events[event_name] = remote
  return remote
end

function Host:install()
  if self._installed then return end
  self._installed = true
  self._prev_game, self._prev_remote_event, self._prev_enums = _G.game, _G.RemoteEvent, _G.Enums
  _G.game, _G.RemoteEvent, _G.Enums = self.game, self.RemoteEvent, self.enums
end

function Host:uninstall()
  if not self._installed then return end
  self._installed = false
  _G.game, _G.RemoteEvent, _G.Enums = self._prev_game, self._prev_remote_event, self._prev_enums
  self._prev_game, self._prev_remote_event, self._prev_enums = nil, nil, nil
end

-- 临时包装 _G.type 模拟 SE 引擎按类名返回类型；无论回调返回或抛错都恢复原 _G.type。
-- 支持 with_engine_type(fn)（仅查弱键标记）或 with_engine_type(custom_fn, fn)。
function Host:with_engine_type(engine_type_fn, fn)
  if fn == nil then fn, engine_type_fn = engine_type_fn, nil end
  assert(type(fn) == "function", "with_engine_type 需要回调函数")
  local original_type, engine_types = _G.type, self._engine_types
  _G.type = function(value)
    local custom = engine_type_fn ~= nil and engine_type_fn(value, original_type) or nil
    if custom ~= nil then return custom end
    return engine_types[value] or original_type(value)
  end
  local results = table.pack(pcall(fn))
  _G.type = original_type
  if not results[1] then error(results[2], 0) end
  return table.unpack(results, 2, results.n)
end

function Host:add_player(player) return self.players_service:add_player(player) end

function Host:remove_player(player) self.players_service:remove_player(player) end

function Host:set_player(player) self.local_player, self.players_service.LocalPlayer = player, player end

function Host:advance_time(dt) self.heartbeat:Fire(dt) end

function Host:advance_frame(dt) self.frame_update:Fire(dt) end

function Host:outbound(event_name) return self.sent[event_name] or {} end

function Host:account_store(n, s) return self.data_store_service:GetDataStore(n or "snake_accounts", s or "global") end

function Host:ordered_store(n, s) return self.data_store_service:GetOrderedDataStore(n, s or "global") end

function Host:tag_engine_type(value, class_name)
  assert(value ~= nil, "tag_engine_type 需要非 nil 对象")
  self._engine_types[value] = class_name
  return value
end

return Host
