local spoke = require("common.packages.spoke.api")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Runtime = require("server.gate.runtime")
local Persistence = require("server.gate.persistence")
local Purchase = require("server.gate.purchase")

-- 数据存储集合名须满足 SE DataStoreErrorCode：<= 50 字符，仅字母/数字/下划线。
local ACCOUNT_STORE_NAME = "snake_accounts"
local KILLS_BOARD_STORE_NAME = "snake_kills"
local REVIVES_BOARD_STORE_NAME = "snake_revives"
local DEFAULT_STORE_SCOPE = "global"
local PURCHASE_PANEL_SHOW_TIME_S = 10
local GM_EVENT_NAME = Kernel.Config.EVENTS.GM
local GM_ACTION_PATTERN = "^[A-Za-z0-9_%.-]+$"
-- 开发期 GM 构建开关：生产构建恒为关闭，既不注册 GM 传输通道也不接受 GM 自定义事件。
local DEV_GM_CHANNEL = Kernel.DevConfig.GM_CHANNEL

-- 按运行期真源读取构建开关：生产构建恒为关闭。
local function dev_gm_enabled()
  return Kernel.DevConfig.GM_ENABLED == true
end

-- 待实机编辑器商品 RawId 配置确认后替换；此处仅作为宿主映射占位键。
local GOODS_ID_BY_PRODUCT = {
  [Protocol.UPGRADES.SNAKE_BODY] = "snake_body",
  [Protocol.UPGRADES.SPEED] = "speed",
  [Protocol.UPGRADES.SIZE] = "size",
  [Protocol.UPGRADES.MAGNET] = "magnet",
  [Protocol.UPGRADES.REVIVE_TIME_CARD] = "revive_time_card",
}

local GM_ALLOWED_FIELDS = {
  action = true,
  target_id = true,
  x_m = true,
  y_m = true,
  pickup_kind = true,
  skill = true,
  value = true,
  text = true,
}

-- 协议信封头字段：解包开发期 GM RemoteEvent 时剥离头字段，其余字段统一进入 validate_gm_payload。
local GM_ENVELOPE_HEADER_FIELDS = {
  type = true,
  seq = true,
  version = true,
  channel = true,
  request_id = true,
}

local GM_SKILL_SET = {}
for _, skill in pairs(Protocol.SKILLS) do
  GM_SKILL_SET[skill] = true
end

local GM_PICKUP_SET = {}
for _, pickup_kind in pairs(Protocol.PICKUP_KINDS) do
  GM_PICKUP_SET[pickup_kind] = true
end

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
---@field task_service table?
---@field players_service table?
---@field players table<string, any>
---@field player_order string[]
---@field player_connections table<string, ServerHostConnection[]>
---@field command_remote ServerHostRemoteEvent?
---@field gm_remote ServerHostRemoteEvent?
---@field outbound table<string, ServerHostRemoteEvent>
---@field connections ServerHostConnection[]
---@field gm_seq integer
---@field had_player boolean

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

local function is_finite_number(value)
  return type(value) == "number"
    and value == value
    and value ~= math.huge
    and value ~= -math.huge
end

---@param service_name string
---@return any?
local function get_game_service(service_name)
  if game == nil or type(game.GetService) ~= "function" then
    return nil
  end
  local ok, service = pcall(game.GetService, game, service_name)
  if not ok then
    return nil
  end
  return service
end

---@param player any
---@return string?
local function resolve_account_id(player)
  if player == nil then
    return nil
  end
  local ok, user_id = pcall(function()
    return player.UserId
  end)
  if not ok or user_id == nil then
    return nil
  end
  local text = tostring(user_id)
  if #text == 0 then
    return nil
  end
  return Kernel.AccountToken.encode(text)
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

---@param task_service table?
---@param fn fun(): any, any
---@return any, any
local function run_spawned(task_service, fn)
  local completed = false
  local first, second = nil, nil
  local spawn = task_service ~= nil and task_service.Spawn or nil
  if spawn ~= nil then
    spawn(task_service, function()
      first, second = fn()
      completed = true
    end)
  else
    first, second = fn()
    completed = true
  end
  if completed then
    return first, second
  end
  return true, nil
end

---@param message table
---@return table?, string?
local function encode_message_envelope(message)
  local wire, encode_err = Protocol.encode(message)
  if wire == nil then
    return nil, encode_err
  end
  return Protocol.wrap_wire(wire)
end

---@param session ServerHostSession
---@param message table
---@return ServerHostRemoteEvent?, table?, string?
local function encode_and_resolve(session, message)
  local envelope, encode_err = encode_message_envelope(message)
  if envelope == nil then
    return nil, nil, encode_err
  end
  local remote = session.outbound[message.channel]
  if remote == nil then
    return nil, nil, Protocol.ERRORS.CHANNEL_MISMATCH
  end
  return remote, envelope, nil
end

---@param session ServerHostSession
---@param channel_name string
---@param wire string
---@return boolean, string?
local function broadcast_wire_envelope(session, channel_name, wire)
  local remote = session.outbound[channel_name]
  if remote == nil then
    return false, Protocol.ERRORS.CHANNEL_MISMATCH
  end
  local envelope, wrap_err = Protocol.wrap_wire(wire)
  if envelope == nil then
    return false, wrap_err
  end
  remote:FireAllClients(envelope)
  return true, nil
end

---@param session ServerHostSession
---@param player any
---@param message table
---@return boolean, string?
local function send_to_session_player(session, player, message)
  if player == nil then
    return false, "invalid_player"
  end
  local remote, envelope, err = encode_and_resolve(session, message)
  if remote == nil then
    return false, err
  end
  remote:FireClient(player, envelope)
  return true, nil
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

---@param session ServerHostSession
---@param account_id string
---@return boolean, string?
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

---@param session ServerHostSession
---@param account_id string
local function detach_player_connections(session, account_id)
  local connections = session.player_connections[account_id]
  session.player_connections[account_id] = nil
  if connections ~= nil then
    for i = #connections, 1, -1 do
      local connection = connections[i]
      if connection ~= nil then
        connection:Disconnect()
      end
    end
  end
end

---@param session ServerHostSession
---@param account_id string
local function remove_player_order(session, account_id)
  local order = session.player_order
  for i = #order, 1, -1 do
    if order[i] == account_id then
      table.remove(order, i)
      return
    end
  end
end

---@param session ServerHostSession
---@param account_id string
---@param recycle_if_empty boolean?
local function cleanup_session_player(session, account_id, recycle_if_empty)
  detach_player_connections(session, account_id)
  session.players[account_id] = nil
  remove_player_order(session, account_id)
  if session.runtime ~= nil then
    session.runtime:leave(account_id)
  end
  if session.purchase ~= nil then
    session.purchase:cancel_pending(account_id)
  end
  if recycle_if_empty == true
    and active_session == session
    and session.had_player
    and #session.player_order == 0
  then
    Host.dispose()
  end
end

---@param payload any
---@return table?
local function validate_gm_payload(payload)
  if type(payload) ~= "table" then
    return nil
  end
  for key in pairs(payload) do
    if not GM_ALLOWED_FIELDS[key] then
      return nil
    end
  end

  local action = payload.action
  if type(action) ~= "string"
    or #action < 1
    or #action > Protocol.LIMITS.MAX_GM_ACTION_BYTES
    or action:match(GM_ACTION_PATTERN) == nil
  then
    return nil
  end

  local fields = { action = action }
  if payload.target_id ~= nil then
    if type(payload.target_id) ~= "number" then
      return nil
    end
    local target_id = math.tointeger(payload.target_id)
    if target_id == nil
      or target_id < Protocol.LIMITS.MIN_ENTITY_ID
      or target_id > Protocol.LIMITS.MAX_ENTITY_ID
    then
      return nil
    end
    fields.target_id = target_id
  end
  if payload.x_m ~= nil then
    local x_m = payload.x_m
    if not is_finite_number(x_m)
      or x_m < Protocol.LIMITS.ARENA_MIN_M
      or x_m > Protocol.LIMITS.ARENA_MAX_M
    then
      return nil
    end
    fields.x_m = x_m
  end
  if payload.y_m ~= nil then
    local y_m = payload.y_m
    if not is_finite_number(y_m)
      or y_m < Protocol.LIMITS.ARENA_MIN_M
      or y_m > Protocol.LIMITS.ARENA_MAX_M
    then
      return nil
    end
    fields.y_m = y_m
  end
  if payload.pickup_kind ~= nil then
    if type(payload.pickup_kind) ~= "string" or not GM_PICKUP_SET[payload.pickup_kind] then
      return nil
    end
    fields.pickup_kind = payload.pickup_kind
  end
  if payload.skill ~= nil then
    if type(payload.skill) ~= "string" or not GM_SKILL_SET[payload.skill] then
      return nil
    end
    fields.skill = payload.skill
  end
  if payload.value ~= nil then
    local value = payload.value
    if not is_finite_number(value) or math.abs(value) > Protocol.LIMITS.MAX_GM_VALUE_ABS then
      return nil
    end
    fields.value = value
  end
  if payload.text ~= nil then
    local text = payload.text
    if type(text) ~= "string" or #text < 1 or #text > Protocol.LIMITS.MAX_STRING_BYTES then
      return nil
    end
    fields.text = text
  end
  return fields
end

---@param session ServerHostSession
---@param account_id string
---@param payload any
---@return boolean, string?
local function submit_gm_payload(session, account_id, payload)
  local fields = validate_gm_payload(payload)
  if fields == nil then
    return false, Protocol.ERRORS.INVALID_PAYLOAD
  end
  session.gm_seq = session.gm_seq + 1
  fields.request_id = "gm-" .. tostring(session.gm_seq)
  local message, message_err = Protocol.new_message(
    Protocol.MESSAGE_TYPES.GM_COMMAND,
    session.gm_seq,
    fields
  )
  if message == nil then
    return false, message_err
  end
  return session.runtime:submit_gm(account_id, message)
end

---@param message table
---@return table?
local function extract_gm_fields(message)
  if type(message) ~= "table" or message.type ~= Protocol.MESSAGE_TYPES.GM_COMMAND then
    return nil
  end
  local raw = {}
  for key, value in pairs(message) do
    if not GM_ENVELOPE_HEADER_FIELDS[key] then
      if not GM_ALLOWED_FIELDS[key] then
        return nil
      end
      raw[key] = value
    end
  end
  return raw
end

---@param session ServerHostSession
---@param player any
---@param account_id string
---@return boolean
local function attach_player_connections(session, player, account_id)
  if session.players[account_id] == player and session.player_connections[account_id] ~= nil then
    return true
  end
  if session.players[account_id] ~= nil and session.players[account_id] ~= player then
    cleanup_session_player(session, account_id)
  else
    detach_player_connections(session, account_id)
  end

  if session.players[account_id] == nil then
    session.players[account_id] = player
    session.player_order[#session.player_order + 1] = account_id
    session.had_player = true
  else
    session.players[account_id] = player
  end

  local player_connections = {}
  local lose_client = player.LoseClient
  if lose_client ~= nil and lose_client.Connect ~= nil then
    local connection = lose_client:Connect(function()
      if active_session ~= session then
        return
      end
      if session.players[account_id] == player then
        cleanup_session_player(session, account_id, true)
      end
    end)
    if connection ~= nil then
      player_connections[#player_connections + 1] = connection
    end
  end

  ---@type any
  local gm_signal = nil
  if dev_gm_enabled() and type(player.GetCustomEventSignal) == "function" then
    local ok, signal = pcall(player.GetCustomEventSignal, player, GM_EVENT_NAME)
    if ok then
      gm_signal = signal
    end
  end
  if gm_signal ~= nil and gm_signal.Connect ~= nil then
    local connection = gm_signal:Connect(function(payload)
      if active_session ~= session then
        return
      end
      if session.players[account_id] ~= player then
        return
      end
      submit_gm_payload(session, account_id, payload)
    end)
    if connection ~= nil then
      player_connections[#player_connections + 1] = connection
    end
  end

  session.player_connections[account_id] = player_connections
  return true
end

-- 宿主编排挂载入口：幂等创建模拟、定时驱动与网络通道，重复调用不重复订阅。
---@return boolean, string?
function Host.mount()
  if active_session ~= nil then
    return true
  end
  if game == nil or type(game.GetService) ~= "function" then
    return false, "host_unavailable"
  end
  if RemoteEvent == nil or type(RemoteEvent.New) ~= "function" then
    return false, "host_unavailable"
  end
  local run_service = get_game_service("RunService")
  if run_service == nil or run_service.Heartbeat == nil then
    return false, "run_service_unavailable"
  end
  local players_service = get_game_service("Players")
  if players_service == nil
    or players_service.PlayerAdded == nil
    or players_service.PlayerRemoving == nil
    or type(players_service.GetPlayers) ~= "function"
  then
    return false, "players_unavailable"
  end
  local task_service = get_game_service("Task")
  if task_service == nil or type(task_service.Spawn) ~= "function" then
    return false, "task_service_unavailable"
  end
  local data_store_service = get_game_service("DataStoreService")
  if data_store_service == nil
    or data_store_service.GetDataStore == nil
    or data_store_service.GetOrderedDataStore == nil
  then
    return false, "data_store_unavailable"
  end
  local commodity_service = get_game_service("CommodityService")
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
    task_service = task_service,
    players_service = players_service,
    players = {},
    player_order = {},
    player_connections = {},
    command_remote = command_remote,
    gm_remote = nil,
    outbound = {},
    connections = {},
    gm_seq = 0,
    had_player = false,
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

  local function snapshot_and_broadcast()
    local order = session.player_order
    if #order == 0 then
      local wire, wire_err = runtime:snapshot_wire(nil)
      if wire == nil then
        return false, wire_err
      end
      return broadcast_wire_envelope(session, Protocol.CHANNELS.SNAPSHOT, wire)
    end
    ---@type string
    local snapshot_channel = Protocol.CHANNELS.SNAPSHOT
    local snapshot_remote = session.outbound[snapshot_channel]
    if snapshot_remote == nil then
      return false, Protocol.ERRORS.CHANNEL_MISMATCH
    end
    for i = 1, #order do
      local account_id = order[i]
      local player = session.players[account_id]
      if player ~= nil then
        local wire, wire_err = runtime:snapshot_wire(account_id)
        if wire == nil then
          return false, wire_err
        end
        local envelope, wrap_err = Protocol.wrap_wire(wire)
        if envelope == nil then
          return false, wrap_err
        end
        snapshot_remote:FireClient(player, envelope)
      end
    end
    return true, nil
  end

  runtime:bind_transport({
    broadcast = function(channel_name, wire)
      return broadcast_wire_envelope(session, channel_name, wire)
    end,
    send_snapshot = snapshot_and_broadcast,
    deliver = function(account_id, message)
      local player = session.players[account_id]
      if player == nil then
        return false, "invalid_player"
      end
      return send_to_session_player(session, player, message)
    end,
  })
  runtime:bind_purchase_handler(function(account_id, message)
    local player = session.players[account_id]
    if player == nil then
      return false, "invalid_player"
    end
    return purchase:request_purchase(player, account_id, message)
  end)
  runtime:bind_event_observer(function(events)
    local has_leaderboard_delta = false
    for i = 1, #events do
      if events[i].event_type == Protocol.EVENT_TYPES.LEADERBOARD_DELTA then
        has_leaderboard_delta = true
        break
      end
    end
    if not has_leaderboard_delta then
      return
    end
    run_spawned(task_service, function()
      if active_session ~= session then
        return
      end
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

  active_session = session

  local function on_player_joined(player)
    if active_session ~= session then
      return
    end
    local account_id = resolve_account_id(player)
    if account_id == nil then
      return
    end
    attach_player_connections(session, player, account_id)
    local status = persistence:get_status(account_id)
    if status == Persistence.STATUS.UNLOADED or status == Persistence.STATUS.LOAD_FAILED then
      run_spawned(task_service, function()
        return load_session_account(session, account_id)
      end)
    end
  end

  local player_added_connection = players_service.PlayerAdded:Connect(on_player_joined)
  session.connections[#session.connections + 1] = player_added_connection
  local player_removing_connection = players_service.PlayerRemoving:Connect(function(player)
    if active_session ~= session then
      return
    end
    local account_id = resolve_account_id(player)
    if account_id ~= nil and session.players[account_id] == player then
      cleanup_session_player(session, account_id, true)
    end
  end)
  session.connections[#session.connections + 1] = player_removing_connection

  local online_players = players_service:GetPlayers()
  if type(online_players) == "table" then
    for i = 1, #online_players do
      on_player_joined(online_players[i])
    end
  end

  local command_connection = command_remote.OnServerEvent:Connect(function(player, payload)
    if active_session ~= session then
      return
    end
    local account_id = resolve_account_id(player)
    if account_id == nil then
      return
    end
    run_spawned(task_service, function()
      if active_session ~= session then
        return
      end
      attach_player_connections(session, player, account_id)
      local status = persistence:get_status(account_id)
      if status == Persistence.STATUS.UNLOADED or status == Persistence.STATUS.LOAD_FAILED then
        local load_ok, load_err = load_session_account(session, account_id)
        if not load_ok then
          return false, load_err
        end
        status = persistence:get_status(account_id)
      end
      if status ~= Persistence.STATUS.LOADED then
        return false, "account_loading"
      end
      return runtime:receive_wire(account_id, payload)
    end)
  end)
  session.connections[#session.connections + 1] = command_connection

  -- 开发期 GM 专用通道：仅开发构建创建；生产构建不存在该 RemoteEvent，玩家无法伪造 GM 指令。
  if dev_gm_enabled() then
    ---@type ServerHostRemoteEvent?
    local gm_remote = RemoteEvent.New(DEV_GM_CHANNEL)
    if gm_remote == nil then
      purchase:dispose()
      persistence:dispose()
      runtime:dispose()
      return false, "remote_event_unavailable"
    end
    session.gm_remote = gm_remote
    local gm_connection = gm_remote.OnServerEvent:Connect(function(player, payload)
      if active_session ~= session then
        return
      end
      local account_id = resolve_account_id(player)
      if account_id == nil then
        return
      end
      local message = Protocol.decode_payload(payload)
      if message == nil then
        return
      end
      local raw_fields = extract_gm_fields(message)
      if raw_fields == nil then
        return
      end
      run_spawned(task_service, function()
        if active_session ~= session then
          return
        end
        attach_player_connections(session, player, account_id)
        return submit_gm_payload(session, account_id, raw_fields)
      end)
    end)
    session.connections[#session.connections + 1] = gm_connection
  end

  local purchase_connection = commodity_service.GoodsPurchaseCompleted:Connect(
    function(goods_id, goods_num, player)
      if active_session ~= session then
        return
      end
      local account_id = resolve_account_id(player)
      if account_id == nil then
        return
      end
      run_spawned(task_service, function()
        if active_session ~= session then
          return
        end
        return purchase:on_purchase_completed(account_id, goods_id, goods_num)
      end)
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
  local order = session.player_order
  while order ~= nil and #order > 0 do
    cleanup_session_player(session, order[#order])
  end
  for account_id in pairs(session.player_connections) do
    detach_player_connections(session, account_id)
  end
  disconnect_all(session)
  session.players = {}
  session.player_order = {}
  session.player_connections = {}
  session.outbound = {}
  session.command_remote = nil
  session.gm_remote = nil
  session.task_service = nil
  session.players_service = nil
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
  attach_player_connections(session, player, account_id)
  return run_spawned(session.task_service, function()
    return load_session_account(session, account_id)
  end)
end

---@param account_id string
---@return boolean, string?
function Host.retry_pending_purchase(account_id)
  local session = active_session
  if session == nil or session.purchase == nil then
    return false, "not_mounted"
  end
  return run_spawned(session.task_service, function()
    return session.purchase:retry_pending(account_id)
  end)
end

---@return boolean, string?
function Host.retry_pending_leaderboards()
  local session = active_session
  if session == nil then
    return false, "not_mounted"
  end
  return run_spawned(session.task_service, function()
    return session.persistence:retry_pending_leaderboards()
  end)
end

---@param board string
---@param limit integer?
---@return boolean, table?, string?
function Host.refresh_leaderboard(board, limit)
  local session = active_session
  if session == nil then
    return false, nil, "not_mounted"
  end
  local completed = false
  local result_ok, result_message, result_err = false, nil, nil
  local function task_fn()
    local snap_ok, snapshot, snap_err = session.persistence:read_leaderboard(board, limit)
    if not snap_ok then
      result_ok, result_message, result_err = false, nil, snap_err
      completed = true
      return
    end
    local message, message_err = Protocol.new_message(
      Protocol.MESSAGE_TYPES.LEADERBOARD,
      session.runtime:next_outbound_seq(),
      snapshot
    )
    if message == nil then
      result_ok, result_message, result_err = false, nil, message_err
      completed = true
      return
    end
    local remote, envelope, encode_err = encode_and_resolve(session, message)
    if remote == nil then
      result_ok, result_message, result_err = false, nil, encode_err
      completed = true
      return
    end
    remote:FireAllClients(envelope)
    result_ok, result_message, result_err = true, message, nil
    completed = true
  end
  if session.task_service ~= nil and session.task_service.Spawn ~= nil then
    session.task_service:Spawn(task_fn)
  else
    task_fn()
  end
  if completed then
    return result_ok, result_message, result_err
  end
  return true, nil, nil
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
  local remote, envelope, err = encode_and_resolve(session, message)
  if remote == nil then
    return false, err
  end
  remote:FireAllClients(envelope)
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
