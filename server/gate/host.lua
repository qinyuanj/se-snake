local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Runtime = require("server.gate.runtime")
local Persistence = require("server.gate.persistence")
local Purchase = require("server.gate.purchase")
local Transactions = require("server.gate.transactions")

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
  [Protocol.REVIVE_MODES.KEEP_REVIVE] = "keep_revive",
  [Protocol.REVIVE_MODES.PARADISE_COIN] = "paradise_coin_revive",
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

local Host = {}
Host.LEADERBOARD = {
  CACHE_TTL_S = 2,
  REFRESH_COOLDOWN_S = 0.5,
}

local LEADERBOARD_BOARDS = { Protocol.LEADERBOARD_BOARDS.KILLS, Protocol.LEADERBOARD_BOARDS.REVIVES }
local MAX_LEADERBOARD_ENTRIES = Protocol.LIMITS.MAX_LEADERBOARD_ENTRIES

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
---@field account_transactions table?
---@field purchase SnakePurchaseOrchestrator?
---@field task_service table?
---@field players_service table?
---@field players table<string, any>
---@field offline_players table<any, boolean>
---@field player_order string[]
---@field player_connections table<string, ServerHostConnection[]>
---@field command_remote ServerHostRemoteEvent?
---@field gm_remote ServerHostRemoteEvent?
---@field outbound table<string, ServerHostRemoteEvent>
---@field connections ServerHostConnection[]
---@field gm_seq integer
---@field leaderboards table<string, table>
---@field leaderboard_time_s number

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
    if connection ~= nil and connection.Disconnect ~= nil then
      pcall(connection.Disconnect, connection)
    end
  end
  session.connections = {}
end

---@param signal any
---@param callback fun(...: any)
---@return any?
local function safe_connect(signal, callback)
  if signal == nil or signal.Connect == nil then
    return nil
  end
  local ok, connection = pcall(signal.Connect, signal, callback)
  if not ok or connection == nil then
    return nil
  end
  return connection
end

local function read_lose_client_signal(player)
  return player.LoseClient
end

---@param session ServerHostSession
---@param signal any
---@param callback fun(...: any)
---@return boolean
local function track_connect(session, signal, callback)
  local connection = safe_connect(signal, callback)
  if connection == nil then
    return false
  end
  session.connections[#session.connections + 1] = connection
  return true
end

---@param remote any
local function destroy_remote(remote)
  if remote ~= nil and remote.Destroy ~= nil then
    pcall(remote.Destroy, remote)
  end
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

local MAX_DISPLAY_NAME_BYTES = Protocol.LIMITS.MAX_DISPLAY_NAME_BYTES

local function read_player_name(player)
  return player.Name
end

local function is_utf8_continuation(byte)
  return byte ~= nil and byte >= 0x80 and byte <= 0xBF
end

local function sanitize_display_name(value)
  if type(value) ~= "string" then
    return nil
  end
  local length = #value
  if length == 0 then
    return nil
  end
  local out = {}
  local used_bytes = 0
  local index = 1
  while index <= length do
    local byte = string.byte(value, index)
    if byte < 128 then
      if byte >= 32 and byte ~= 127 then
        if used_bytes + 1 > MAX_DISPLAY_NAME_BYTES then
          break
        end
        out[#out + 1] = string.char(byte)
        used_bytes = used_bytes + 1
      end
      index = index + 1
    else
      local char_len = 0
      if byte >= 0xC2 and byte <= 0xDF then
        char_len = 2
      elseif byte >= 0xE0 and byte <= 0xEF then
        char_len = 3
      elseif byte >= 0xF0 and byte <= 0xF4 then
        char_len = 4
      end
      local valid = char_len > 0 and index + char_len - 1 <= length
      if valid then
        for offset = 1, char_len - 1 do
          if not is_utf8_continuation(string.byte(value, index + offset)) then
            valid = false
            break
          end
        end
      end
      if not valid then
        index = index + 1
      else
        if used_bytes + char_len > MAX_DISPLAY_NAME_BYTES then
          break
        end
        out[#out + 1] = value:sub(index, index + char_len - 1)
        used_bytes = used_bytes + char_len
        index = index + char_len
      end
    end
  end
  local result = table.concat(out):gsub("^ +", ""):gsub(" +$", "")
  if result == "" then
    return nil
  end
  return result
end

local function online_raw_name(session, account_id)
  local player = session.players[account_id]
  if player == nil or session.offline_players[player] then
    return nil
  end
  local ok, raw_name = pcall(read_player_name, player)
  if not ok then
    return nil
  end
  return raw_name
end

local function leaderboard_payload(session, cache)
  local snapshot = cache.snapshot
  for index, entry in ipairs(snapshot.entries) do
    local raw_name = online_raw_name(session, entry.account_id)
    if raw_name ~= cache.raw_names[index] then
      cache.raw_names[index] = raw_name
      local name = sanitize_display_name(raw_name)
      if name ~= cache.names[index] then
        cache.names[index] = name
        cache.envelope = nil
      end
    end
  end
  if cache.envelope ~= nil then
    return cache.envelope
  end
  local entries = {}
  for index, entry in ipairs(snapshot.entries) do
    entries[index] = {
      rank = entry.rank,
      account_id = entry.account_id,
      value = entry.value,
      display_name = cache.names[index],
    }
  end
  local message, message_err = Protocol.new_message(
    Protocol.MESSAGE_TYPES.LEADERBOARD,
    session.runtime:next_outbound_seq(),
    { board = snapshot.board, data_version = snapshot.data_version, entries = entries }
  )
  if message == nil then
    return nil, nil, message_err
  end
  local envelope, encode_err = encode_message_envelope(message)
  cache.envelope = envelope
  return envelope, message, encode_err
end

local function send_waiting_leaderboard(session, state, envelope)
  local waiting = state.waiting
  state.waiting = {}
  local remote = session.outbound[Protocol.CHANNELS.LEADERBOARD]
  for account_id, player in pairs(waiting) do
    if active_session == session and session.players[account_id] == player then
      remote:FireClient(player, envelope)
    end
  end
end

local function read_and_push_leaderboard(session, board, state, limit, broadcast)
  if active_session ~= session then
    return false, nil, "not_mounted"
  end
  local snap_ok, snapshot, snap_err = session.persistence:read_leaderboard(board, limit)
  if not snap_ok or snapshot == nil then
    return false, nil, snap_err
  end
  if active_session ~= session then
    return false, nil, "not_mounted"
  end
  if snapshot.data_version < state.last_version then
    return false, nil, "stale_leaderboard_version"
  end
  local cache = {
    snapshot = snapshot,
    raw_names = {},
    names = {},
    expires_s = session.leaderboard_time_s + Host.LEADERBOARD.CACHE_TTL_S,
  }
  local envelope, message, encode_err = leaderboard_payload(session, cache)
  if envelope == nil then
    return false, nil, encode_err
  end
  state.last_version = snapshot.data_version
  state.cache = limit == nil and cache or nil
  if broadcast then
    if limit == nil then
      state.waiting = {}
    end
    session.outbound[Protocol.CHANNELS.LEADERBOARD]:FireAllClients(envelope)
  else
    send_waiting_leaderboard(session, state, envelope)
  end
  return true, message, nil
end

local function finish_leaderboard_refresh(session, board, state, limit, broadcast)
  local consumed_dirty = broadcast and limit == nil and state.dirty
  if consumed_dirty then
    state.dirty = false
  end
  local ok, message, err = read_and_push_leaderboard(session, board, state, limit, broadcast)
  if not ok and err ~= "ordered_page_limit_exceeded" then
    state.dirty = state.dirty or consumed_dirty
  end
  if err == "ordered_page_limit_exceeded" then
    state.waiting = {}
  end
  if consumed_dirty or (not ok and not broadcast) then
    state.refresh_after_s = session.leaderboard_time_s + Host.LEADERBOARD.REFRESH_COOLDOWN_S
  end
  return ok, message, err
end

local function run_leaderboard_refresh(session, board, state, limit, broadcast)
  local ok, message, err = finish_leaderboard_refresh(session, board, state, limit, broadcast)
  local forced = state.forced_limits
  local index = 1
  while active_session == session and index <= #forced do
    finish_leaderboard_refresh(session, board, state, forced[index].limit, true)
    index = index + 1
  end
  state.forced_limits = {}
  state.in_flight = false
  return ok, message, err
end

local function flush_leaderboard(session, board, in_task)
  local state = session.leaderboards[board]
  if state.in_flight or session.leaderboard_time_s < state.refresh_after_s then
    return
  end
  local broadcast = state.dirty
  if not broadcast and next(state.waiting) == nil then
    return
  end
  state.in_flight = true
  if in_task then
    run_leaderboard_refresh(session, board, state, nil, broadcast)
  else
    run_spawned(session.task_service, function()
      run_leaderboard_refresh(session, board, state, nil, broadcast)
    end)
  end
end

local function leaderboard_boards_changed(session, boards)
  if active_session ~= session then
    return
  end
  for _, board in ipairs(boards) do
    session.leaderboards[board].dirty = true
  end
  for _, board in ipairs(boards) do
    flush_leaderboard(session, board, true)
  end
end

local function send_spawn_leaderboard(session, board, account_id)
  local player = session.players[account_id]
  if player == nil or session.offline_players[player] then
    return
  end
  local state = session.leaderboards[board]
  local cache = state.cache
  if cache ~= nil and session.leaderboard_time_s < cache.expires_s then
    local envelope = leaderboard_payload(session, cache)
    if envelope ~= nil then
      session.outbound[Protocol.CHANNELS.LEADERBOARD]:FireClient(player, envelope)
      return
    end
  end
  state.waiting[account_id] = player
  flush_leaderboard(session, board, true)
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

local function visit_ordered_entries(ordered_store, page_size, max_pages, visit)
  local pages = ordered_store:GetSortedAsync(false, page_size)
  if pages == nil then
    error("ordered_pages_unavailable")
  end
  for page_number = 1, max_pages do
    local page = pages:GetCurrentPage()
    if type(page) ~= "table" then
      error("ordered_page_invalid")
    end
    for i = 1, #page do
      local item = page[i]
      if type(item) == "table" and visit(item.Key, item.Value) then
        return true
      end
    end
    if pages.IsFinished then
      return true
    end
    if page_number < max_pages and not pages:AdvanceToNextPageAsync() then
      error("ordered_page_advance_failed")
    end
  end
  return false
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
    list_async = function(page_size, max_pages, visit)
      local ok, complete_or_err = pcall(
        visit_ordered_entries,
        ordered_store,
        page_size,
        max_pages,
        visit
      )
      if not ok then
        return false, nil, tostring(complete_or_err)
      end
      return true, complete_or_err, nil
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
  local gallery_id = currency_type ~= nil and currency_type.GALLERY or nil
  if gallery_id ~= nil and type(info.Price) == "table" and info.Price[gallery_id] ~= nil then
    return Protocol.CURRENCIES.PARADISE_COINS, info.Price[gallery_id]
  end
  if gallery_id ~= nil and info.BuyCoinId == gallery_id and info.BuyCoinNum ~= nil then
    return Protocol.CURRENCIES.PARADISE_COINS, info.BuyCoinNum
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
local function detach_player_connections(session, account_id)
  local connections = session.player_connections[account_id]
  session.player_connections[account_id] = nil
  if connections ~= nil then
    for i = #connections, 1, -1 do
      local connection = connections[i]
      if connection ~= nil and connection.Disconnect ~= nil then
        pcall(connection.Disconnect, connection)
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
local function cleanup_session_player(session, account_id)
  session.players[account_id] = nil
  if session.purchase ~= nil then
    session.purchase:cancel_pending(account_id)
  end
  for _, state in pairs(session.leaderboards) do
    state.waiting[account_id] = nil
  end
  remove_player_order(session, account_id)
  if session.runtime ~= nil then
    session.runtime:leave(account_id)
  end
  detach_player_connections(session, account_id)
end

---@param session ServerHostSession
local function dispose_server_session(session)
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
  for _, remote in pairs(session.outbound) do
    destroy_remote(remote)
  end
  session.outbound = {}
  destroy_remote(session.command_remote)
  destroy_remote(session.gm_remote)
  session.command_remote = nil
  session.gm_remote = nil
  if session.purchase ~= nil then
    pcall(session.purchase.dispose, session.purchase)
  end
  if session.persistence ~= nil then
    pcall(session.persistence.dispose, session.persistence)
  end
  if session.runtime ~= nil then
    pcall(session.runtime.dispose, session.runtime)
  end
  session.task_service = nil
  session.players_service = nil
  session.account_transactions = nil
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
  else
    session.players[account_id] = player
  end

  ---@type ServerHostConnection[]
  local player_connections = {}
  local ok_lose, lose_client = pcall(read_lose_client_signal, player)
  if ok_lose and lose_client ~= nil then
    local connection = safe_connect(lose_client, function()
      if active_session ~= session then
        return
      end
      if session.players[account_id] == player then
        session.offline_players[player] = true
        cleanup_session_player(session, account_id)
      end
    end)
    if connection == nil then
      for i = #player_connections, 1, -1 do
        local partial = player_connections[i]
        if partial ~= nil and partial.Disconnect ~= nil then
          pcall(partial.Disconnect, partial)
        end
      end
      session.players[account_id] = nil
      remove_player_order(session, account_id)
      return false
    end
    player_connections[#player_connections + 1] = connection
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
    local connection = safe_connect(gm_signal, function(payload)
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

---@param channel_name string
---@return ServerHostRemoteEvent?
local function new_remote_event(channel_name)
  local ok, remote = pcall(RemoteEvent.New, channel_name)
  if not ok or remote == nil then
    return nil
  end
  ---@cast remote ServerHostRemoteEvent
  return remote
end

-- 兼容 GetPlayers 返回数组或字典：数组部分保持索引顺序，字典余项按键字符串排序避免无序 pairs 决定入场顺序。
---@param online_players any
---@return any[]
local function collect_online_players(online_players)
  local result = {}
  if type(online_players) ~= "table" then
    return result
  end
  local array_count = #online_players
  for i = 1, array_count do
    if online_players[i] ~= nil then
      result[#result + 1] = online_players[i]
    end
  end
  local extra_entries = {}
  for key, player in pairs(online_players) do
    local in_array = type(key) == "number" and math.floor(key) == key and key >= 1 and key <= array_count
    if player ~= nil and not in_array then
      extra_entries[#extra_entries + 1] = { sort_key = tostring(key), player = player }
    end
  end
  table.sort(extra_entries, function(left, right)
    return left.sort_key < right.sort_key
  end)
  for i = 1, #extra_entries do
    result[#result + 1] = extra_entries[i].player
  end
  return result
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
  local command_remote = new_remote_event(Protocol.CHANNELS.COMMAND)
  if command_remote == nil
    or command_remote.OnServerEvent == nil
    or command_remote.OnServerEvent.Connect == nil
  then
    destroy_remote(command_remote)
    return false, "remote_event_unavailable"
  end

  local account_ok, account_store = pcall(
    data_store_service.GetDataStore,
    data_store_service,
    ACCOUNT_STORE_NAME,
    DEFAULT_STORE_SCOPE
  )
  -- SE 无独立 OrderedDataStoreService，有序存储必须从 DataStoreService:GetOrderedDataStore 获取。
  local kills_ok, kills_store = pcall(
    data_store_service.GetOrderedDataStore,
    data_store_service,
    KILLS_BOARD_STORE_NAME,
    DEFAULT_STORE_SCOPE
  )
  local revives_ok, revives_store = pcall(
    data_store_service.GetOrderedDataStore,
    data_store_service,
    REVIVES_BOARD_STORE_NAME,
    DEFAULT_STORE_SCOPE
  )
  if not account_ok or not kills_ok or not revives_ok
    or account_store == nil or kills_store == nil or revives_store == nil
  then
    destroy_remote(command_remote)
    return false, "data_store_unavailable"
  end

  local runtime = Runtime.new()
  local run_nonce = tostring(math.random(1, 2147483647))
  local persistence = Persistence.new({
    account_store = build_account_port(account_store),
    kills_store = build_ordered_port(kills_store),
    revives_store = build_ordered_port(revives_store),
  })
  local account_transactions = Transactions.Account.new({
    persistence = persistence,
    arena = runtime,
  })

  ---@type ServerHostSession
  local session = {
    runtime = runtime,
    persistence = persistence,
    account_transactions = account_transactions,
    purchase = nil,
    task_service = task_service,
    players_service = players_service,
    players = {},
    offline_players = setmetatable({}, { __mode = "k" }),
    player_order = {},
    player_connections = {},
    command_remote = command_remote,
    gm_remote = nil,
    outbound = {},
    connections = {},
    gm_seq = 0,
    leaderboards = {},
    leaderboard_time_s = 0,
  }
  for _, board in ipairs(LEADERBOARD_BOARDS) do
    session.leaderboards[board] = {
      dirty = false,
      in_flight = false,
      refresh_after_s = 0,
      last_version = 0,
      waiting = {},
      forced_limits = {},
    }
  end
  local purchase = Purchase.new({
    persistence = persistence,
    commerce = build_commerce_port(commodity_service),
    show_time_s = PURCHASE_PANEL_SHOW_TIME_S,
    arena = runtime,
    send_receipt = function(fields)
      local receipt, msg_err = Protocol.new_message(
        fields.mode ~= nil and Protocol.MESSAGE_TYPES.REVIVE_RESULT or Protocol.MESSAGE_TYPES.PURCHASE_RESULT,
        runtime:next_outbound_seq(),
        fields
      )
      if receipt == nil then
        return false, msg_err
      end
      return send_to_session_player(session, session.players[fields.account_id], receipt)
    end,
  })
  session.purchase = purchase
  runtime:set_unavailable_products(purchase:check_catalog())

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
  local leaderboard_transactions = Transactions.Leaderboard.new({
    persistence = persistence,
    run_nonce = run_nonce,
    spawn = function(fn)
      return run_spawned(task_service, fn)
    end,
    is_session_active = function()
      return active_session == session
    end,
    is_player_online = function(account_id)
      return session.players[account_id] ~= nil
    end,
    on_boards_changed = function(boards)
      leaderboard_boards_changed(session, boards)
    end,
    on_player_spawn = function(account_id)
      if active_session ~= session then
        return
      end
      for _, board in ipairs(LEADERBOARD_BOARDS) do
        if active_session ~= session then
          return
        end
        send_spawn_leaderboard(session, board, account_id)
      end
    end,
  })
  runtime:bind_event_observer(function(events)
    leaderboard_transactions:observe(events)
  end)

  for i = 1, #SERVER_TO_CLIENT_CHANNELS do
    local channel_name = SERVER_TO_CLIENT_CHANNELS[i]
    local remote = new_remote_event(channel_name)
    if remote == nil then
      dispose_server_session(session)
      return false, "remote_event_unavailable"
    end
    session.outbound[channel_name] = remote
  end

  -- 开发期 GM 专用通道：仅开发构建创建；生产构建不存在该 RemoteEvent，玩家无法伪造 GM 指令。
  if dev_gm_enabled() then
    local gm_remote = new_remote_event(DEV_GM_CHANNEL)
    if gm_remote == nil or gm_remote.OnServerEvent == nil then
      destroy_remote(gm_remote)
      dispose_server_session(session)
      return false, "remote_event_unavailable"
    end
    session.gm_remote = gm_remote
  end

  local function join_player(player)
    local account_id = resolve_account_id(player)
    if account_id == nil then
      return
    end
    session.offline_players[player] = nil
    if not attach_player_connections(session, player, account_id) then
      error("player_connect_failed")
    end
    if account_transactions:needs_load(account_id) then
      run_spawned(task_service, function()
        return account_transactions:reload(account_id)
      end)
    end
  end

  local function on_player_joined(player)
    if active_session ~= session then
      return
    end
    pcall(join_player, player)
  end

  local connected = track_connect(session, players_service.PlayerAdded, on_player_joined)
    and track_connect(session, players_service.PlayerRemoving, function(player)
      if active_session ~= session then
        return
      end
      local account_id = resolve_account_id(player)
      if account_id ~= nil then
        session.offline_players[player] = true
        if session.players[account_id] == player then
          cleanup_session_player(session, account_id)
        end
      end
    end)
    and track_connect(session, command_remote.OnServerEvent, function(player, payload)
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
        if session.offline_players[player] then
          return false, "player_offline"
        end
        attach_player_connections(session, player, account_id)
        local connections = session.player_connections[account_id]
        local ready, ready_err = account_transactions:ensure_ready(account_id)
        if not ready then
          return false, ready_err
        end
        if active_session ~= session or session.players[account_id] ~= player
          or session.player_connections[account_id] ~= connections then
          return false, "player_offline"
        end
        return runtime:receive_wire(account_id, payload)
      end)
    end)
    and (session.gm_remote == nil or track_connect(session, session.gm_remote.OnServerEvent, function(player, payload)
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
    end))
    and track_connect(session, commodity_service.GoodsPurchaseCompleted, function(goods_id, goods_num, player)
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
        return purchase:on_purchase_completed(account_id, goods_id, goods_num, player)
      end)
    end)
    and track_connect(session, run_service.Heartbeat, function(delta_seconds)
      if active_session ~= session then
        return
      end
      if is_finite_number(delta_seconds) and delta_seconds > 0 then
        session.leaderboard_time_s = session.leaderboard_time_s + delta_seconds
        purchase:advance(delta_seconds)
      end
      runtime:advance(delta_seconds)
      if active_session == session then
        for _, board in ipairs(LEADERBOARD_BOARDS) do
          flush_leaderboard(session, board, false)
        end
      end
    end)

  if not connected then
    dispose_server_session(session)
    return false, "host_connect_failed"
  end

  local players_ok, online_players = pcall(players_service.GetPlayers, players_service)
  if not players_ok then
    dispose_server_session(session)
    return false, "get_players_failed"
  end
  local initial_players = collect_online_players(online_players)
  for i = 1, #initial_players do
    local join_ok = pcall(join_player, initial_players[i])
    if not join_ok then
      dispose_server_session(session)
      return false, "initial_player_join_failed"
    end
  end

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
  dispose_server_session(session)
  return true
end

---@param player any
---@return boolean, string?
function Host.load_account(player)
  local session = active_session
  if session == nil then
    return false, "not_mounted"
  end
  local account_transactions = session.account_transactions
  if account_transactions == nil then
    return false, "not_mounted"
  end
  local account_id = resolve_account_id(player)
  if account_id == nil then
    return false, "invalid_player"
  end
  attach_player_connections(session, player, account_id)
  return run_spawned(session.task_service, function()
    return account_transactions:reload(account_id)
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
    local ok, err, changed_boards = session.persistence:retry_pending_leaderboards()
    leaderboard_boards_changed(session, changed_boards)
    return ok, err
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
  local state = session.leaderboards[board]
  if state == nil then
    return false, nil, "unknown_leaderboard"
  end
  if limit ~= nil and (math.type(limit) ~= "integer" or limit < 1) then
    return false, nil, "invalid_leaderboard_limit"
  end
  if limit == nil or limit >= MAX_LEADERBOARD_ENTRIES then
    limit = nil
  end
  if state.in_flight then
    state.forced_limits[#state.forced_limits + 1] = { limit = limit }
    return true, nil, nil
  end
  state.in_flight = true
  local completed = false
  local result_ok, result_message, result_err = false, nil, nil
  local function task_fn()
    result_ok, result_message, result_err = run_leaderboard_refresh(session, board, state, limit, true)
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
