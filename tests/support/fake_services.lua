-- 离线 SE 持久化与商业化服务替身：模拟 DataStoreService、OrderedDataStore、CommodityService 与 Enums.CurrencyType。
local FakeServices = {}

local function deep_copy(value)
  if type(value) ~= "table" then
    return value
  end
  local copy = {}
  for key, item in pairs(value) do
    copy[key] = deep_copy(item)
  end
  return copy
end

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
  for i = 1, #connections do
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

local FakeDataStore = {}
FakeDataStore.__index = FakeDataStore

function FakeDataStore.new(name, scope, ordered)
  return setmetatable({
    name = name,
    scope = scope or "global",
    ordered = ordered == true,
    data = {},
    versions = {},
    get_failures = 0,
    set_failures = 0,
    update_failures = 0,
    update_failures_after_write = 0,
    reverse_ties = false,
    max_page_size = nil,
    conflict_retries = 0,
    calls = {},
    on_call = nil,
  }, FakeDataStore)
end

function FakeDataStore:_record(op, key, value)
  self.calls[#self.calls + 1] = {
    op = op,
    key = key,
    value = deep_copy(value),
  }
  if self.on_call ~= nil then
    self.on_call(op, key, value)
  end
end

function FakeDataStore:GetAsync(key)
  self:_record("GetAsync", key, nil)
  if self.get_failures > 0 then
    self.get_failures = self.get_failures - 1
    error("simulated_get_error")
  end
  return deep_copy(self.data[key]), nil
end

function FakeDataStore:SetAsync(key, value)
  self:_record("SetAsync", key, value)
  if self.ordered and math.type(value) ~= "integer" then
    error("ordered_value_must_be_integer")
  end
  if self.set_failures > 0 then
    self.set_failures = self.set_failures - 1
    error("simulated_set_error")
  end
  self.data[key] = deep_copy(value)
  local version = (self.versions[key] or 0) + 1
  self.versions[key] = version
  return tostring(version), nil
end

function FakeDataStore:UpdateAsync(key, transform_fn)
  self:_record("UpdateAsync", key, nil)
  if self.update_failures > 0 then
    self.update_failures = self.update_failures - 1
    error("simulated_update_error")
  end
  local attempts = 1 + self.conflict_retries
  local new_value = nil
  for _ = 1, attempts do
    new_value = transform_fn(deep_copy(self.data[key]), nil)
  end
  if new_value == nil then
    return nil, nil
  end
  if self.ordered and math.type(new_value) ~= "integer" then
    error("ordered_value_must_be_integer")
  end
  self.data[key] = deep_copy(new_value)
  local version = (self.versions[key] or 0) + 1
  self.versions[key] = version
  if self.update_failures_after_write > 0 then
    self.update_failures_after_write = self.update_failures_after_write - 1
    error("simulated_timeout_after_write")
  end
  return deep_copy(new_value), nil
end

function FakeDataStore:GetSortedAsync(ascending, page_size, min_value, max_value)
  self:_record("GetSortedAsync", "", {
    ascending = ascending,
    page_size = page_size,
    min_value = min_value,
    max_value = max_value,
  })
  local entries = {}
  for key, value in pairs(self.data) do
    local include = true
    if min_value ~= nil and value < min_value then
      include = false
    end
    if max_value ~= nil and value > max_value then
      include = false
    end
    if include then
      entries[#entries + 1] = {
        Key = key,
        Scope = self.scope,
        UpdatedTime = self.versions[key] or 0,
        Value = value,
      }
    end
  end
  table.sort(entries, function(left, right)
    if left.Value ~= right.Value then
      if ascending then
        return left.Value < right.Value
      end
      return left.Value > right.Value
    end
    if self.reverse_ties then
      return left.Key > right.Key
    end
    return left.Key < right.Key
  end)
  local limit = page_size
  if limit == nil or limit <= 0 then
    limit = 100
  end
  if self.max_page_size ~= nil and limit > self.max_page_size then
    limit = self.max_page_size
  end
  local total = #entries
  local cursor = 1
  local function current_page()
    local slice = {}
    local last_index = math.min(total, cursor + limit - 1)
    for index = cursor, last_index do
      slice[#slice + 1] = deep_copy(entries[index])
    end
    return slice
  end
  local pages = {}
  pages.IsFinished = total <= limit
  pages.GetCurrentPage = function()
    self:_record("GetCurrentPage", "", nil)
    return current_page()
  end
  pages.AdvanceToNextPageAsync = function()
    if pages.IsFinished then
      return false
    end
    cursor = cursor + limit
    pages.IsFinished = cursor + limit - 1 >= total
    return true
  end
  return pages
end

function FakeServices.new_enums()
  return {
    CurrencyType = {
      GALLERY = 0,
      GOLD = 1,
    },
  }
end

local FakeDataStoreService = {}
FakeDataStoreService.__index = FakeDataStoreService

function FakeDataStoreService.new()
  return setmetatable({
    stores = {},
    ordered_stores = {},
  }, FakeDataStoreService)
end

local function store_key(name, scope)
  return tostring(scope or "global") .. "::" .. tostring(name)
end

function FakeDataStoreService:GetDataStore(name, scope)
  local key = store_key(name, scope)
  local store = self.stores[key]
  if store == nil then
    store = FakeDataStore.new(name, scope, false)
    self.stores[key] = store
  end
  return store
end

function FakeDataStoreService:GetOrderedDataStore(name, scope)
  local key = store_key(name, scope)
  local store = self.ordered_stores[key]
  if store == nil then
    store = FakeDataStore.new(name, scope, true)
    self.ordered_stores[key] = store
  end
  return store
end

local FakeCommodityService = {}
FakeCommodityService.__index = FakeCommodityService

function FakeCommodityService.new()
  return setmetatable({
    goods = {},
    GoodsPurchaseCompleted = Signal.new(),
    prompt_calls = {},
    prompt_error = nil,
    get_goods_error = nil,
    auto_complete = false,
    on_prompt = nil,
  }, FakeCommodityService)
end

function FakeCommodityService:register_goods(raw_id, info)
  self.goods[raw_id] = deep_copy(info)
end

function FakeCommodityService:GetGoods()
  if self.get_goods_error ~= nil then
    error(self.get_goods_error)
  end
  return deep_copy(self.goods)
end

function FakeCommodityService:GetGoodsInfo(goods_id)
  if self.get_goods_error ~= nil then
    error(self.get_goods_error)
  end
  return deep_copy(self.goods[goods_id])
end

function FakeCommodityService:ShowGoodsPurchasePanel(player, raw_goods_id, show_time)
  self.prompt_calls[#self.prompt_calls + 1] = {
    player = player,
    raw_goods_id = raw_goods_id,
    show_time = show_time,
  }
  if self.on_prompt ~= nil then
    self.on_prompt(player, raw_goods_id, show_time)
  end
  if self.prompt_error ~= nil then
    error(self.prompt_error)
  end
  if self.auto_complete then
    self.GoodsPurchaseCompleted:Fire(raw_goods_id, 1, player)
  end
end

function FakeCommodityService:complete_purchase(raw_goods_id, goods_num, player)
  self.GoodsPurchaseCompleted:Fire(raw_goods_id, goods_num or 1, player)
end

local FakeTaskService = {}
FakeTaskService.__index = FakeTaskService

function FakeTaskService.new()
  return setmetatable({
    depth = 0,
    spawn_calls = 0,
  }, FakeTaskService)
end

-- 离线 Task 替身同步立即执行，并记录当前调用是否处于 Task:Spawn 协程上下文内。
function FakeTaskService:Spawn(fn)
  assert(type(fn) == "function", "Task:Spawn 需要函数")
  self.spawn_calls = self.spawn_calls + 1
  self.depth = self.depth + 1
  local ok, err = pcall(fn)
  self.depth = self.depth - 1
  if not ok then
    error(err, 2)
  end
  return true
end

local FakePlayersService = {}
FakePlayersService.__index = FakePlayersService

function FakePlayersService.new()
  local service = setmetatable({
    PlayerAdded = Signal.new(),
    PlayerRemoving = Signal.new(),
    LocalPlayer = nil,
    _players = {},
  }, FakePlayersService)
  return service
end

function FakePlayersService:GetPlayers()
  local list = {}
  for i = 1, #self._players do
    list[i] = self._players[i]
  end
  return list
end

function FakePlayersService:GetPlayerByUserId(user_id)
  for i = 1, #self._players do
    local player = self._players[i]
    if tostring(player.UserId) == tostring(user_id) then
      return player
    end
  end
  return nil
end

function FakePlayersService:add_online(player)
  self._players[#self._players + 1] = player
  return player
end

function FakePlayersService:add_player(player)
  self:add_online(player)
  self.PlayerAdded:Fire(player)
  return player
end

function FakePlayersService:remove_player(player)
  for i = 1, #self._players do
    if self._players[i] == player then
      table.remove(self._players, i)
      break
    end
  end
  self.PlayerRemoving:Fire(player)
end

FakeServices.Signal = Signal
FakeServices.DataStore = FakeDataStore
FakeServices.DataStoreService = FakeDataStoreService
FakeServices.CommodityService = FakeCommodityService
FakeServices.TaskService = FakeTaskService
FakeServices.PlayersService = FakePlayersService

return FakeServices
