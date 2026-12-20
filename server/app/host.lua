local spoke = require("common.packages.spoke.api")
local Protocol = require("common.protocol.api").Protocol
local Runtime = require("server.app.runtime")
local Persistence = require("server.app.persistence")
local Purchase = require("server.app.purchase")

-- 数据存储集合名须满足 SE DataStoreErrorCode：<= 50 字符，仅字母/数字/下划线。
local ACCOUNT_STORE_NAME = "snake_accounts"
local KILLS_BOARD_STORE_NAME = "snake_kills"
local REVIVES_BOARD_STORE_NAME = "snake_revives"
local DEFAULT_STORE_SCOPE = "global"
local PURCHASE_PANEL_SHOW_TIME_S = 10

-- 待实机编辑器商品 RawId 配置确认后替换；此处仅作为宿主映射占位键。
local GOODS_ID_BY_PRODUCT = {
  [Protocol.UPGRADES.SNAKE_BODY] = "snake_body",
  [Protocol.UPGRADES.SPEED] = "speed",
  [Protocol.UPGRADES.SIZE] = "size",
  [Protocol.UPGRADES.MAGNET] = "magnet",
  [Protocol.UPGRADES.REVIVE_TIME_CARD] = "revive_time_card",
}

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
---@field persistence SnakePersistence
---@field purchase SnakePurchaseOrchestrator?
---@field players table<string, any>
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

local function build_account_port(account_store)
  return {
    get_async = function(key)
      local ok, value = pcall(account_store.GetAsync, account_store, key)
      if not ok then
        return false, nil, tostring(value)
      end
      return true, value, nil
    end,
    update_async = function(key, transform_fn)
      local ok, value = pcall(account_store.UpdateAsync, account_store, key, transform_fn)
      if not ok then
        return false, nil, tostring(value)
      end
      return true, value, nil
    end,
  }
end

local function read_ordered_entries(ordered_store, ascending, page_size)
  local pages = ordered_store:GetSortedAsync(ascending, page_size)
  if pages == nil then
    error("ordered_pages_unavailable")
  end
  local entries = {}
  while true do
    local page = pages:GetCurrentPage()
    if type(page) ~= "table" then
      error("ordered_page_invalid")
    end
    for i = 1, #page do
      local item = page[i]
      if type(item) == "table" then
        entries[#entries + 1] = {
          account_id = item.Key,
          value = item.Value,
        }
      end
    end
    if pages.IsFinished then
      break
    end
    local advanced = pages:AdvanceToNextPageAsync()
    if not advanced then
      break
    end
  end
  return entries
end

local function build_ordered_port(ordered_store)
  return {
    set_async = function(key, value)
      local ok, version_or_err = pcall(ordered_store.SetAsync, ordered_store, key, value)
      if not ok then
        return false, nil, tostring(version_or_err)
      end
      return true, version_or_err, nil
    end,
    list_async = function(ascending, page_size)
      local ok, entries_or_err = pcall(
        read_ordered_entries,
        ordered_store,
        ascending,
        page_size
      )
      if not ok then
        return false, nil, tostring(entries_or_err)
      end
      return true, entries_or_err, nil
    end,
  }
end

local function resolve_goods_currency_and_price(info)
  local currency_type = Enums ~= nil and Enums.CurrencyType or nil
  local gold_id = currency_type ~= nil and currency_type.GOLD or nil
  if gold_id ~= nil and type(info.Price) == "table" and info.Price[gold_id] ~= nil then
    return Protocol.CURRENCIES.GOLD_BEANS, info.Price[gold_id]
  end
  if gold_id ~= nil and info.BuyCoinId == gold_id and info.BuyCoinNum ~= nil then
    return Protocol.CURRENCIES.GOLD_BEANS, info.BuyCoinNum
  end
  return nil, nil
end

local function build_commerce_port(commodity_service)
  return {
    get_goods_id = function(product)
      return GOODS_ID_BY_PRODUCT[product]
    end,
    get_goods_info = function(raw_goods_id)
      local ok, info = pcall(commodity_service.GetGoodsInfo, commodity_service, raw_goods_id)
      if not ok then
        return nil, tostring(info)
      end
      if type(info) ~= "table" then
        return nil, "goods_not_found"
      end
      local currency, price = resolve_goods_currency_and_price(info)
      return {
        raw_id = info.RawId or raw_goods_id,
        is_for_sale = info.IsForSale == true,
        currency = currency,
        price = price,
      }, nil
    end,
    prompt_purchase = function(player, raw_goods_id, show_time_s)
      local ok, err = pcall(
        commodity_service.ShowGoodsPurchasePanel,
        commodity_service,
        player,
        raw_goods_id,
        show_time_s
      )
      if not ok then
        return false, tostring(err)
      end
      return true, nil
    end,
  }
end

local function send_to_session_player(session, player, message)
  if player == nil then
    return false, "invalid_player"
  end
  local remote, wire, err = encode_and_resolve(session, message)
  if remote == nil then
    return false, err
  end
  remote:FireClient(player, wire)
  return true, nil
end

local function load_session_account(session, account_id)
  local ok, _, err = session.persistence:load_account(account_id)
  if not ok then
    return false, err
  end
  local context = session.persistence:get_account_context(account_id)
  if context ~= nil then
    session.runtime:set_account_context(account_id, context)
  end
  return true, nil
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
  ---@type any
  local data_store_service = game:GetService("DataStoreService")
  if data_store_service == nil
    or data_store_service.GetDataStore == nil
    or data_store_service.GetOrderedDataStore == nil
  then
    return false, "data_store_unavailable"
  end
  ---@type any
  local commodity_service = game:GetService("CommodityService")
  if commodity_service == nil
    or commodity_service.GetGoodsInfo == nil
    or commodity_service.ShowGoodsPurchasePanel == nil
    or commodity_service.GoodsPurchaseCompleted == nil
  then
    return false, "commodity_service_unavailable"
  end
  ---@type ServerHostRemoteEvent?
  local command_remote = RemoteEvent.New(Protocol.CHANNELS.COMMAND)
  if command_remote == nil then
    return false, "remote_event_unavailable"
  end

  local account_store = data_store_service:GetDataStore(ACCOUNT_STORE_NAME, DEFAULT_STORE_SCOPE)
  -- SE 无独立 OrderedDataStoreService，有序存储必须从 DataStoreService:GetOrderedDataStore 获取。
  local kills_store = data_store_service:GetOrderedDataStore(
    KILLS_BOARD_STORE_NAME,
    DEFAULT_STORE_SCOPE
  )
  local revives_store = data_store_service:GetOrderedDataStore(
    REVIVES_BOARD_STORE_NAME,
    DEFAULT_STORE_SCOPE
  )
  if account_store == nil or kills_store == nil or revives_store == nil then
    return false, "data_store_unavailable"
  end

  local runtime = Runtime.new()
  local run_nonce = tostring(math.random(1, 2147483647))
  local persistence = Persistence.new({
    account_store = build_account_port(account_store),
    kills_store = build_ordered_port(kills_store),
    revives_store = build_ordered_port(revives_store),
  })

  ---@type ServerHostSession
  local session = {
    runtime = runtime,
    persistence = persistence,
    purchase = nil,
    players = {},
    outbound = {},
    connections = {},
  }
  local purchase = Purchase.new({
    persistence = persistence,
    commerce = build_commerce_port(commodity_service),
    show_time_s = PURCHASE_PANEL_SHOW_TIME_S,
    validate_purchase = function(account_id, product)
      return runtime:validate_purchase(account_id, product)
    end,
    apply_purchase = function(account_id, product, request_id)
      return runtime:apply_purchase(account_id, product, request_id)
    end,
    sync_account_context = function(account_id, context)
      runtime:set_account_context(account_id, context)
    end,
    send_receipt = function(player, fields)
      local receipt, msg_err = Protocol.new_message(
        Protocol.MESSAGE_TYPES.PURCHASE_RESULT,
        runtime:next_outbound_seq(),
        fields
      )
      if receipt == nil then
        return false, msg_err
      end
      return send_to_session_player(session, player, receipt)
    end,
  })
  session.purchase = purchase

  local function broadcast(channel_name, wire)
    local remote = session.outbound[channel_name]
    if remote == nil then
      return false, "unknown_channel"
    end
    remote:FireAllClients(wire)
    return true
  end
  runtime:bind_transport({ broadcast = broadcast })
  runtime:bind_purchase_handler(function(account_id, message)
    local player = session.players[account_id]
    if player == nil then
      return false, "invalid_player"
    end
    return purchase:request_purchase(player, account_id, message)
  end)
  runtime:bind_event_observer(function(events)
    local delta_ordinals = {}
    for i = 1, #events do
      local event = events[i]
      if event.event_type == Protocol.EVENT_TYPES.LEADERBOARD_DELTA then
        local account_id = event.account_id
        local board = event.board
        local delta = event.delta
        if type(account_id) == "string"
          and session.players[account_id] ~= nil
          and persistence:get_status(account_id) == Persistence.STATUS.LOADED
          and (board == Protocol.LEADERBOARD_BOARDS.KILLS
            or board == Protocol.LEADERBOARD_BOARDS.REVIVES)
          and math.type(delta) == "integer"
          and delta >= 1
        then
          local ordinal_key = board .. "\0" .. tostring(event.tick) .. "\0" .. account_id
          local ordinal = (delta_ordinals[ordinal_key] or 0) + 1
          delta_ordinals[ordinal_key] = ordinal
          local delta_id = "ld:"
            .. run_nonce
            .. ":"
            .. board
            .. ":"
            .. tostring(event.tick)
            .. ":"
            .. account_id
            .. ":"
            .. tostring(ordinal)
          persistence:record_leaderboard_delta(board, account_id, delta, delta_id)
        end
      end
    end
  end)

  for i = 1, #SERVER_TO_CLIENT_CHANNELS do
    local channel_name = SERVER_TO_CLIENT_CHANNELS[i]
    ---@type ServerHostRemoteEvent?
    local remote = RemoteEvent.New(channel_name)
    if remote == nil then
      purchase:dispose()
      persistence:dispose()
      runtime:dispose()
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
    session.players[account_id] = player
    if persistence:get_status(account_id) == Persistence.STATUS.UNLOADED then
      load_session_account(session, account_id)
    end
    runtime:receive_wire(account_id, payload)
  end)
  session.connections[#session.connections + 1] = command_connection

  local purchase_connection = commodity_service.GoodsPurchaseCompleted:Connect(
    function(goods_id, goods_num, player)
      if active_session ~= session then
        return
      end
      local account_id = resolve_account_id(player)
      if account_id == nil then
        return
      end
      purchase:on_purchase_completed(account_id, goods_id, goods_num)
    end
  )
  session.connections[#session.connections + 1] = purchase_connection

  local heartbeat_connection = run_service.Heartbeat:Connect(function(delta_seconds)
    if active_session ~= session then
      return
    end
    runtime:advance(delta_seconds)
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
  session.players = {}
  session.outbound = {}
  if session.purchase ~= nil then
    session.purchase:dispose()
  end
  session.persistence:dispose()
  session.runtime:dispose()
  return true
end

---@param player any
---@return boolean, string?
function Host.load_account(player)
  local session = active_session
  if session == nil then
    return false, "not_mounted"
  end
  local account_id = resolve_account_id(player)
  if account_id == nil then
    return false, "invalid_player"
  end
  session.players[account_id] = player
  return load_session_account(session, account_id)
end

---@param account_id string
---@return boolean, string?
function Host.retry_pending_purchase(account_id)
  local session = active_session
  if session == nil or session.purchase == nil then
    return false, "not_mounted"
  end
  return session.purchase:retry_pending(account_id)
end

---@return boolean, string?
function Host.retry_pending_leaderboards()
  local session = active_session
  if session == nil then
    return false, "not_mounted"
  end
  return session.persistence:retry_pending_leaderboards()
end

---@param board string
---@param limit integer?
---@return boolean, table?, string?
function Host.refresh_leaderboard(board, limit)
  local session = active_session
  if session == nil then
    return false, nil, "not_mounted"
  end
  local snapshot_ok, snapshot, snapshot_err = session.persistence:read_leaderboard(board, limit)
  if not snapshot_ok then
    return false, nil, snapshot_err
  end
  local message, message_err = Protocol.new_message(
    Protocol.MESSAGE_TYPES.LEADERBOARD,
    session.runtime:next_outbound_seq(),
    snapshot
  )
  if message == nil then
    return false, nil, message_err
  end
  local remote, wire, encode_err = encode_and_resolve(session, message)
  if remote == nil then
    return false, nil, encode_err
  end
  remote:FireAllClients(wire)
  return true, message, nil
end

---@param account_id string
---@return string
function Host.get_account_status(account_id)
  local session = active_session
  if session == nil then
    return Persistence.STATUS.UNLOADED
  end
  return session.persistence:get_status(account_id)
end

---@return { persistence: table[], purchase: table[] }
function Host.get_account_errors()
  local session = active_session
  if session == nil then
    return { persistence = {}, purchase = {} }
  end
  return {
    persistence = session.persistence:get_errors(),
    purchase = session.purchase ~= nil and session.purchase:get_errors() or {},
  }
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
  return send_to_session_player(session, player, message)
end

return Host
