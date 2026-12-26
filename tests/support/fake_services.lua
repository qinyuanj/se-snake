-- 离线 SE 服务替身：模拟 DataStore、OrderedDataStore、Commodity、Task 与 Players。
local FakeServices = {}

local function class()
  local c = {}
  c.__index = c
  return c
end

local function deep_copy(value)
  if type(value) ~= "table" then return value end
  local copy = {}
  for key, item in pairs(value) do copy[key] = deep_copy(item) end
  return copy
end

local Connection, Signal, DataStore = class(), class(), class()
local DataStoreSvc, CommoditySvc, TaskSvc, PlayersSvc = class(), class(), class(), class()

function Connection:Disconnect() self.Connected, self._fn = false, nil end

function Signal.new() return setmetatable({ _connections = {} }, Signal) end

function Signal:Connect(fn)
  assert(type(fn) == "function", "Signal:Connect 需要函数")
  local conn = setmetatable({ Connected = true, _fn = fn }, Connection)
  self._connections[#self._connections + 1] = conn
  return conn
end

function Signal:Fire(...)
  for i = 1, #self._connections do
    local conn = self._connections[i]
    if conn.Connected and conn._fn ~= nil then conn._fn(...) end
  end
end

function Signal:listener_count()
  local count = 0
  for i = 1, #self._connections do
    if self._connections[i].Connected then count = count + 1 end
  end
  return count
end

local function consume_failure(store, field, err_msg)
  if store[field] > 0 then
    store[field] = store[field] - 1
    error(err_msg)
  end
end

local function check_ordered_int(store, value)
  if store.ordered and math.type(value) ~= "integer" then error("ordered_value_must_be_integer") end
end

function DataStore.new(name, scope, ordered)
  return setmetatable({
    name = name, scope = scope or "global", ordered = ordered == true, data = {}, versions = {}, calls = {},
    get_failures = 0, set_failures = 0, update_failures = 0, update_failures_after_write = 0,
    reverse_ties = false, conflict_retries = 0,
  }, DataStore)
end

function DataStore:_record(op, key, value)
  self.calls[#self.calls + 1] = { op = op, key = key, value = deep_copy(value) }
  if self.on_call ~= nil then self.on_call(op, key, value) end
end

function DataStore:_write_value(key, value)
  check_ordered_int(self, value)
  self.data[key], self.versions[key] = deep_copy(value), (self.versions[key] or 0) + 1
  return self.versions[key]
end

function DataStore:GetAsync(key)
  self:_record("GetAsync", key, nil)
  consume_failure(self, "get_failures", "simulated_get_error")
  return deep_copy(self.data[key]), nil
end

function DataStore:SetAsync(key, value)
  self:_record("SetAsync", key, value)
  check_ordered_int(self, value)
  consume_failure(self, "set_failures", "simulated_set_error")
  return tostring(self:_write_value(key, value)), nil
end

function DataStore:UpdateAsync(key, transform_fn)
  self:_record("UpdateAsync", key, nil)
  consume_failure(self, "update_failures", "simulated_update_error")
  local new_value = nil
  for _ = 1, 1 + self.conflict_retries do new_value = transform_fn(deep_copy(self.data[key]), nil) end
  if new_value == nil then return nil, nil end
  self:_write_value(key, new_value)
  consume_failure(self, "update_failures_after_write", "simulated_timeout_after_write")
  return deep_copy(new_value), nil
end

function DataStore:GetSortedAsync(asc, ps, lo, hi)
  self:_record("GetSortedAsync", "", { ascending = asc, page_size = ps, min_value = lo, max_value = hi })
  local entries = {}
  for key, value in pairs(self.data) do
    if (lo == nil or value >= lo) and (hi == nil or value <= hi) then
      entries[#entries + 1] = { Key = key, Scope = self.scope, Value = value }
    end
  end
  table.sort(entries, function(a, b)
    if a.Value ~= b.Value then
      if asc then return a.Value < b.Value end
      return a.Value > b.Value
    end
    if self.reverse_ties then return a.Key > b.Key end
    return a.Key < b.Key
  end)

  local limit = (ps ~= nil and ps > 0) and ps or 100
  if self.max_page_size ~= nil and limit > self.max_page_size then limit = self.max_page_size end
  local total, cursor, pages = #entries, 1, { IsFinished = #entries <= limit }

  function pages.GetCurrentPage()
    self:_record("GetCurrentPage", "", nil)
    local slice = {}
    for i = cursor, math.min(total, cursor + limit - 1) do slice[#slice + 1] = deep_copy(entries[i]) end
    return slice
  end

  function pages.AdvanceToNextPageAsync()
    if pages.IsFinished then return false end
    cursor, pages.IsFinished = cursor + limit, cursor + limit * 2 - 1 >= total
    return true
  end

  return pages
end

local function open_store(bucket, name, scope, ordered)
  local key = tostring(scope or "global") .. "::" .. tostring(name)
  if bucket[key] == nil then bucket[key] = DataStore.new(name, scope, ordered) end
  return bucket[key]
end

function DataStoreSvc.new() return setmetatable({ stores = {}, ordered_stores = {} }, DataStoreSvc) end

function DataStoreSvc:GetDataStore(name, scope) return open_store(self.stores, name, scope, false) end

function DataStoreSvc:GetOrderedDataStore(name, scope) return open_store(self.ordered_stores, name, scope, true) end

function CommoditySvc.new()
  return setmetatable({
    goods = {}, GoodsPurchaseCompleted = Signal.new(), prompt_calls = {}, auto_complete = false,
  }, CommoditySvc)
end

function CommoditySvc:register_goods(raw_id, info) self.goods[raw_id] = deep_copy(info) end

function CommoditySvc:GetGoodsInfo(goods_id) return deep_copy(self.goods[goods_id]) end

function CommoditySvc:ShowGoodsPurchasePanel(player, raw_goods_id, show_time)
  self.prompt_calls[#self.prompt_calls + 1] = { player = player, raw_goods_id = raw_goods_id, show_time = show_time }
  if self.on_prompt ~= nil then self.on_prompt(player, raw_goods_id, show_time) end
  if self.prompt_error ~= nil then error(self.prompt_error) end
  if self.auto_complete then self.GoodsPurchaseCompleted:Fire(raw_goods_id, 1, player) end
end

function CommoditySvc:complete_purchase(id, n, p) self.GoodsPurchaseCompleted:Fire(id, n or 1, p) end

-- 离线 Task 替身同步立即执行，并记录当前调用是否处于 Task:Spawn 协程上下文内。
function TaskSvc.new() return setmetatable({ depth = 0, spawn_calls = 0 }, TaskSvc) end

function TaskSvc:Spawn(fn)
  assert(type(fn) == "function", "Task:Spawn 需要函数")
  self.spawn_calls, self.depth = self.spawn_calls + 1, self.depth + 1
  local ok, err = pcall(fn)
  self.depth = self.depth - 1
  if not ok then error(err, 2) end
  return true
end

function PlayersSvc.new()
  return setmetatable({ PlayerAdded = Signal.new(), PlayerRemoving = Signal.new(), _players = {} }, PlayersSvc)
end

function PlayersSvc:GetPlayers()
  local list = {}
  for i = 1, #self._players do list[i] = self._players[i] end
  return list
end

function PlayersSvc:add_online(player)
  self._players[#self._players + 1] = player
  return player
end

function PlayersSvc:add_player(player)
  self:add_online(player)
  self.PlayerAdded:Fire(player)
  return player
end

function PlayersSvc:remove_player(player)
  for i = 1, #self._players do
    if self._players[i] == player then
      table.remove(self._players, i)
      break
    end
  end
  self.PlayerRemoving:Fire(player)
end

function FakeServices.new_enums() return { CurrencyType = { GALLERY = 0, GOLD = 1 } } end

FakeServices.Signal, FakeServices.DataStore = Signal, DataStore
FakeServices.DataStoreService, FakeServices.CommodityService = DataStoreSvc, CommoditySvc
FakeServices.TaskService, FakeServices.PlayersService = TaskSvc, PlayersSvc

return FakeServices
