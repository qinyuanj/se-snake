local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Spoke = require("common.packages.spoke.api")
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
local MAX_HEARTBEAT_DRAIN_ROUNDS = 8
local GM_EVENT_NAME = Kernel.Config.EVENTS.GM
local GM_ACTION_PATTERN = "^[A-Za-z0-9_%.-]+$"
-- 开发期 GM 构建开关：生产构建恒为关闭，既不注册 GM 传输通道也不接受 GM 自定义事件。
local DEV_GM_CHANNEL = Kernel.DevConfig.GM_CHANNEL

-- 按运行期真源读取构建开关：生产构建恒为关闭。
local function dev_gm_enabled()
  return Kernel.DevConfig.GM_ENABLED == true
end

-- 已在平台商店上架并通过实机 GetGoodsInfo 核对的正式商品 RawId。
local GOODS_ID_BY_PRODUCT = {
  [Protocol.UPGRADES.SNAKE_BODY] = "ayx0SFBQdmOAyYV8",
  [Protocol.UPGRADES.SPEED] = "ayx0SVBQdmOAyYV9",
  [Protocol.UPGRADES.SIZE] = "ayx0SlBQdmOAyYV+",
  [Protocol.UPGRADES.MAGNET] = "ayx0S1BQdmOAyYV/",
  [Protocol.UPGRADES.REVIVE_TIME_CARD] = "ayx0TFBQdmOAyYWA",
  [Protocol.REVIVE_MODES.KEEP_REVIVE] = "ayx0WlBQdmOAyYWG",
  [Protocol.REVIVE_MODES.PARADISE_COIN] = "ayx0W1BQdmOAyYWH",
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

---@class ServerHostSession
---@field runtime SnakeRuntime
---@field persistence SnakePersistence
---@field account_transactions SnakeAccountTransactions
---@field leaderboard_transactions SnakeLeaderboardTransactions
---@field transaction_ports SnakeTransactionPorts
---@field account_generations table<string, integer>
---@field purchase SnakePurchaseOrchestrator
---@field task_service any
---@field players table<string, ServerPlayerEpoch>
---@field player_objects table<any, ServerPlayerEpoch>
---@field offline_players table<any, boolean>
---@field player_order string[]
---@field snapshot_players ServerPlayerEpoch[]
---@field outbound table<string, any>
---@field player_dock SpokeDock
---@field tree SpokeTreeInstance?
---@field ports any
---@field control_queue fun()[]
---@field deferred_tasks fun()[]
---@field pending_joins table<string, ServerJoinIntent>
---@field initial_joins ServerJoinIntent[]?
---@field control_ready boolean
---@field flushing thread?
---@field dispatching boolean
---@field in_frame boolean
---@field pending_delta_s number
---@field attaching integer
---@field cancelled boolean
---@field init_error string?
---@field gm_seq integer
---@field leaderboards table<string, table>
---@field leaderboard_time_s number

---@class ServerPlayerEpoch
---@field session ServerHostSession
---@field player any
---@field account_id string
---@field ready boolean
---@field connections any[]
---@field is_current fun(): boolean
---@field account SnakeAccountGate

---@class ServerJoinIntent
---@field account_id string
---@field player any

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
---@type ServerHostSession?
local mounting_session = nil

local function session_alive(session)
  return active_session == session or (mounting_session == session and not session.cancelled)
end

local function owns_player(session, epoch)
  return session_alive(session) and session.players[epoch.account_id] == epoch
end

local function current_player(session, account_id)
  local epoch = session.players[account_id]
  return epoch ~= nil and epoch.ready and epoch.player or nil
end

local function is_finite_number(value)
  return type(value) == "number"
    and value == value
    and value ~= math.huge
    and value ~= -math.huge
end

local function read_member(object, key)
  return object[key]
end

local function member(object, key)
  if object == nil then
    return nil
  end
  local ok, value = pcall(read_member, object, key)
  if ok then
    return value
  end
  return nil
end

local function call_method(object, key, ...)
  return object[key](object, ...)
end

local function get_game_service(service_name)
  local ok, service = pcall(call_method, game, "GetService", service_name)
  if ok then
    return service
  end
  return nil
end

local function resolve_account_id(player)
  local user_id = member(player, "UserId")
  if user_id ~= nil then
    local ok, value = pcall(tostring, user_id)
    if ok and #value > 0 then
      return Kernel.AccountToken.encode(value)
    end
  end
  return nil
end

local function track_connect(builder, signal, callback)
  local ok, connection = pcall(call_method, signal, "Connect", callback)
  if not ok or connection == nil then
    return false
  end
  builder:on_cleanup(function()
    pcall(call_method, connection, "Disconnect")
  end)
  return true
end

local function report_control_error(err)
  pcall(print, "server host control", err)
end

local function drain_control(session)
  local queue = session.control_queue
  local index = 1
  while index <= #queue and active_session == session do
    local ok, err = pcall(queue[index])
    if not ok then
      report_control_error(err)
    end
    index = index + 1
  end
  for i = #queue, 1, -1 do
    queue[i] = nil
  end
end

local function flush_control(session)
  local tree = session.tree
  local owner = session.flushing
  if tree == nil or not session_alive(session) or session.in_frame or session.attaching > 0
    or (owner ~= nil and (not session.dispatching or coroutine.status(owner) ~= "suspended"))
    or (not tree:has_pending() and #session.deferred_tasks == 0) then
    return
  end
  local thread = coroutine.running()
  session.flushing = thread
  session.dispatching = false
  while session_alive(session) do
    if tree:has_pending() then
      local ok, err = pcall(tree.flush, tree)
      if tree.fault ~= nil or not ok then
        report_control_error(tree.fault or err)
        break
      end
    end
    if session.control_ready and active_session == session then
      session.control_ready = false
      drain_control(session)
    end
    local tasks = session.deferred_tasks
    if #tasks > 0 then
      session.deferred_tasks = {}
      for index = 1, #tasks do
        if not session_alive(session) then
          break
        end
        session.dispatching = true
        local ok, err = pcall(tasks[index])
        session.flushing = thread
        session.dispatching = false
        if not ok then
          report_control_error(err)
        end
      end
    end
    if not tree:has_pending() and #session.deferred_tasks == 0 then
      break
    end
  end
  session.flushing = nil
end

local function enqueue_control(session, fn)
  local queue = session.control_queue
  queue[#queue + 1] = fn
  session.ports:request_tick()
  flush_control(session)
end

local function spawn_task(session, fn)
  if not session_alive(session) then
    return false, nil, "not_mounted"
  end
  local completed = false
  local result_ok, value, err = false, nil, nil
  local spawned = pcall(call_method, session.task_service, "Spawn", function()
    if session_alive(session) then
      local called
      called, result_ok, value, err = pcall(fn)
      if not called then
        result_ok, value, err = false, nil, "host_task_failed"
      end
    else
      err = "not_mounted"
    end
    completed = true
  end)
  if not spawned then
    return false, nil, "host_task_failed"
  end
  if completed then
    return result_ok, value, err
  end
  return true, nil, nil
end

local function run_spawned(session, fn)
  local ok, result, err = spawn_task(session, fn)
  return ok, result or err
end

local function fire_remote(session, remote, method_name, ...)
  if active_session ~= session then
    return false, "not_mounted"
  end
  local ok, err = pcall(call_method, remote, method_name, ...)
  if not ok then
    return false, tostring(err)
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
---@return any, table?, string?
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
  return fire_remote(session, remote, "FireAllClients", envelope)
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
  return fire_remote(session, remote, "FireClient", player, envelope)
end

local MAX_DISPLAY_NAME_BYTES = Protocol.LIMITS.MAX_DISPLAY_NAME_BYTES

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
  local epoch = session.players[account_id]
  if epoch ~= nil and epoch.ready then
    local name = member(epoch.player, "Name")
    if owns_player(session, epoch) then
      return name
    end
  end
  return nil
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
  for _, epoch in pairs(waiting) do
    if epoch.is_current() then
      fire_remote(session, remote, "FireClient", epoch.player, envelope)
    end
  end
end

local function read_and_push_leaderboard(session, board, state, limit, broadcast)
  if active_session ~= session then
    return false, nil, "not_mounted"
  end
  local function still_needed()
    return active_session == session and (broadcast or next(state.waiting) ~= nil)
  end
  local snap_ok, snapshot, snap_err = session.persistence:read_leaderboard(board, limit, still_needed)
  if active_session ~= session then
    return false, nil, "not_mounted"
  end
  if not snap_ok or snapshot == nil then
    return false, nil, snap_err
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
  if not still_needed() then
    return false, nil, "leaderboard_stale"
  end
  state.last_version = snapshot.data_version
  state.cache = limit == nil and cache or nil
  if broadcast then
    if limit == nil then
      state.waiting = {}
    end
    local sent, err = fire_remote(session, session.outbound[Protocol.CHANNELS.LEADERBOARD], "FireAllClients", envelope)
    if not sent then
      return false, nil, err
    end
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
  local called, ok, message, err = pcall(finish_leaderboard_refresh, session, board, state, limit, broadcast)
  local forced = state.forced_limits
  local index = 1
  while active_session == session and index <= #forced do
    pcall(finish_leaderboard_refresh, session, board, state, forced[index].limit, true)
    index = index + 1
  end
  state.forced_limits = {}
  state.in_flight = false
  if not called then
    return false, nil, "host_task_failed"
  end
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
    local ok = spawn_task(session, function()
      return run_leaderboard_refresh(session, board, state, nil, broadcast)
    end)
    if not ok then
      state.in_flight = false
    end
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

local function send_spawn_leaderboard(session, board, epoch)
  if not epoch.is_current() then
    return
  end
  local state = session.leaderboards[board]
  local cache = state.cache
  if cache ~= nil and session.leaderboard_time_s < cache.expires_s then
    local envelope = leaderboard_payload(session, cache)
    if not epoch.is_current() then
      return
    end
    if envelope ~= nil and fire_remote(session, session.outbound[Protocol.CHANNELS.LEADERBOARD],
      "FireClient", epoch.player, envelope) then
      return
    end
    if not epoch.is_current() then
      return
    end
  end
  state.waiting[epoch.account_id] = epoch
  flush_leaderboard(session, board, true)
end

local function build_account_port(account_store)
  return {
    get_async = function(key)
      local ok, value = pcall(call_method, account_store, "GetAsync", key)
      if not ok then
        return false, nil, tostring(value)
      end
      return true, value, nil
    end,
    update_async = function(key, transform_fn)
      local ok, value = pcall(call_method, account_store, "UpdateAsync", key, transform_fn)
      if not ok then
        return false, nil, tostring(value)
      end
      return true, value, nil
    end,
  }
end

local function visit_ordered_entries(ordered_store, page_size, max_pages, visit, is_current)
  local pages = ordered_store:GetSortedAsync(false, page_size)
  if pages == nil then
    error("ordered_pages_unavailable")
  end
  for page_number = 1, max_pages do
    if is_current ~= nil and not is_current() then
      return false
    end
    local page = pages:GetCurrentPage()
    if is_current ~= nil and not is_current() then
      return false
    end
    if type(page) ~= "table" then
      error("ordered_page_invalid")
    end
    for i = 1, #page do
      local item = page[i]
      if type(item) == "table" and visit(item.Key, item.Value) then
        return true
      end
    end
    local finished = pages.IsFinished
    if is_current ~= nil and not is_current() then
      return false
    end
    if finished then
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
      local ok, version_or_err = pcall(call_method, ordered_store, "SetAsync", key, value)
      if not ok then
        return false, nil, tostring(version_or_err)
      end
      return true, version_or_err, nil
    end,
    list_async = function(page_size, max_pages, visit, is_current)
      local ok, complete_or_err = pcall(
        visit_ordered_entries,
        ordered_store,
        page_size,
        max_pages,
        visit,
        is_current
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

local function read_goods_info(info, raw_goods_id)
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
end

local function build_commerce_port(session, commodity_service)
  return {
    get_goods_id = function(product)
      return GOODS_ID_BY_PRODUCT[product]
    end,
    get_goods_info = function(raw_goods_id)
      if not session_alive(session) then
        return nil, "not_mounted"
      end
      local ok, info = pcall(call_method, commodity_service, "GetGoodsInfo", raw_goods_id)
      if not ok then
        return nil, tostring(info)
      end
      return read_goods_info(info, raw_goods_id)
    end,
    prompt_purchase = function(player, raw_goods_id, show_time_s)
      local ok, err = pcall(call_method, commodity_service, "ShowGoodsPurchasePanel", player, raw_goods_id, show_time_s)
      if not ok then
        return false, tostring(err)
      end
      return true, nil
    end,
  }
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

local function revoke_join(session, player, account_id)
  local intent = session.pending_joins[account_id]
  if intent ~= nil and intent.player == player then
    session.pending_joins[account_id] = nil
  end
  session.offline_players[player] = true
end

local function revoke_player(session, epoch, offline)
  local account_id = epoch.account_id
  if session.players[account_id] ~= epoch then
    return
  end
  session.players[account_id] = nil
  session.player_objects[epoch.player] = nil
  if offline then
    revoke_join(session, epoch.player, account_id)
  end
  session.purchase:cancel_pending(account_id)
  session.persistence:cancel_load(account_id)
  session.persistence:discard_waiting_leaderboard_deltas(account_id)
  for _, state in pairs(session.leaderboards) do
    state.waiting[account_id] = nil
  end
  remove_player_order(session, account_id)
  session.runtime:leave(account_id)
end

local function cleanup_session_player(session, epoch, offline)
  if owns_player(session, epoch) then
    revoke_player(session, epoch, offline)
    session.player_dock:drop(epoch.account_id)
  end
end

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

local PlayerEpoch = Spoke.Epoch.extend("OnlinePlayer", {
  auto_arm_tick_after_init = false,
  init = function(epoch, builder)
    epoch.account = epoch.session.account_transactions:bind(
      builder, epoch.account_id, epoch.is_current, epoch.session.transaction_ports
    )
    builder:call(epoch.session.purchase:player_epoch(epoch.account_id))
    builder:on_cleanup(function()
      revoke_player(epoch.session, epoch, true)
    end)
    builder:on_cleanup(function()
      for index = #epoch.connections, 1, -1 do
        pcall(call_method, epoch.connections[index], "Disconnect")
        epoch.connections[index] = nil
      end
    end)
  end,
})

local function connect_player_signal(session, epoch, signal, callback)
  local ok, connection = pcall(call_method, signal, "Connect", callback)
  if not ok or connection == nil then
    return false
  end
  if owns_player(session, epoch) then
    epoch.connections[#epoch.connections + 1] = connection
  else
    pcall(call_method, connection, "Disconnect")
  end
  return true
end

local function connect_player_signals(session, epoch)
  local player = epoch.player
  local lose_client = member(player, "LoseClient")
  if not owns_player(session, epoch) then
    return true
  end
  if lose_client ~= nil and not connect_player_signal(session, epoch, lose_client, function()
    cleanup_session_player(session, epoch, true)
    flush_control(session)
  end) then
    return false
  end
  if dev_gm_enabled() and owns_player(session, epoch) then
    local ok, signal = pcall(call_method, player, "GetCustomEventSignal", GM_EVENT_NAME)
    if ok and signal ~= nil and owns_player(session, epoch) then
      connect_player_signal(session, epoch, signal, function(payload)
        if epoch.ready and owns_player(session, epoch) then
          enqueue_control(session, function()
            if owns_player(session, epoch) then
              submit_gm_payload(session, epoch.account_id, payload)
            end
          end)
        end
      end)
    end
  end
  return true
end

---@param session ServerHostSession
---@return ServerJoinIntent?, string?
local function declare_join(session, player, account_id, from_players)
  if not session_alive(session) then
    return nil, "not_mounted"
  end
  local intent = session.pending_joins[account_id]
  if intent ~= nil and intent.player == player then
    if not from_players then
      return intent
    end
    return nil
  end
  local current = session.players[account_id]
  if from_players and current ~= nil and current.player == player then
    return nil
  end
  if not from_players and (intent ~= nil or current ~= nil or session.offline_players[player]) then
    return nil, "player_offline"
  end
  if intent ~= nil then
    revoke_join(session, intent.player, account_id)
  end
  intent = { account_id = account_id, player = player }
  session.pending_joins[account_id] = intent
  session.offline_players[player] = nil
  return intent
end

---@param session ServerHostSession
---@param intent ServerJoinIntent
---@return ServerPlayerEpoch?, string?
local function attach_player(session, intent)
  local account_id, player = intent.account_id, intent.player
  if not session_alive(session) or session.pending_joins[account_id] ~= intent or session.offline_players[player] then
    return nil, "player_offline"
  end
  local current = session.players[account_id]
  if current ~= nil and current.player == player then
    return current
  end
  if current ~= nil then
    cleanup_session_player(session, current, true)
    if not session_alive(session) or session.pending_joins[account_id] ~= intent or session.offline_players[player] then
      return nil, "player_offline"
    end
    current = session.players[account_id]
    if current ~= nil then
      return current
    end
  end
  ---@type ServerPlayerEpoch
  local epoch = PlayerEpoch.new()
  epoch.session = session
  epoch.player = player
  epoch.account_id = account_id
  epoch.ready = false
  epoch.connections = {}
  epoch.is_current = function()
    return epoch.ready and owns_player(session, epoch)
  end
  session.account_generations[account_id] = (session.account_generations[account_id] or 0) + 1
  session.players[account_id] = epoch
  session.player_objects[player] = epoch
  session.player_order[#session.player_order + 1] = account_id
  local installed = pcall(session.player_dock.call, session.player_dock, account_id, epoch)
  if not installed or not connect_player_signals(session, epoch) then
    if session.pending_joins[account_id] == intent then
      session.pending_joins[account_id] = nil
    end
    cleanup_session_player(session, epoch, false)
    return nil, "player_connect_failed"
  end
  if not owns_player(session, epoch) then
    return nil, "player_offline"
  end
  epoch.ready = true
  if session.pending_joins[account_id] == intent then
    session.pending_joins[account_id] = nil
  end
  return epoch
end

---@param session ServerHostSession
---@return ServerPlayerEpoch?, string?
local function command_player(session, player)
  if player == nil then
    return nil, "invalid_player"
  end
  local epoch = session.player_objects[player]
  if epoch ~= nil then
    return epoch
  end
  local account_id = resolve_account_id(player)
  if account_id == nil then
    return nil, "invalid_player"
  end
  local intent, err = declare_join(session, player, account_id, false)
  if intent == nil then
    return nil, err
  end
  return attach_player(session, intent)
end

local function require_mount(session, condition, code)
  if not condition or session.cancelled then
    session.init_error = code
    error(code, 0)
  end
end

local function new_remote_event(session, builder, channel_name)
  local ok, remote = pcall(member(RemoteEvent, "New"), channel_name)
  if ok and remote ~= nil then
    builder:on_cleanup(function()
      pcall(call_method, remote, "Destroy")
    end)
  end
  require_mount(session, ok and remote ~= nil, "remote_event_unavailable")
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

---@param intent ServerJoinIntent
local function join_player(session, intent)
  local epoch, err = attach_player(session, intent)
  if epoch == nil then
    return err == "player_offline", err
  end
  if session.tree ~= nil and epoch.is_current() and epoch.account.needs_load() then
    local _, load_err = epoch.account.reload()
    if load_err == "host_task_failed" then
      return false, load_err
    end
  end
  return true
end

local function snapshot_and_broadcast(session)
  local runtime = session.runtime
  local order = session.player_order
  if #order == 0 then
    if next(session.pending_joins) ~= nil then
      return true, nil
    end
    local wire, wire_err = runtime:snapshot_wire(nil)
    if wire == nil then
      return false, wire_err
    end
    return broadcast_wire_envelope(session, Protocol.CHANNELS.SNAPSHOT, wire)
  end
  local players = session.snapshot_players
  local count = #order
  for index = 1, count do
    players[index] = session.players[order[index]]
  end
  local remote = session.outbound[Protocol.CHANNELS.SNAPSHOT]
  for index = 1, count do
    local epoch = players[index]
    players[index] = nil
    if epoch.is_current() then
      local wire, wire_err = runtime:snapshot_wire(epoch.account_id)
      if wire == nil then
        return false, wire_err
      end
      local envelope, wrap_err = Protocol.wrap_wire(wire)
      if envelope == nil then
        return false, wrap_err
      end
      fire_remote(session, remote, "FireClient", epoch.player, envelope)
    end
  end
  return true, nil
end

local function advance_frame(session, delta_seconds)
  session.leaderboard_time_s = session.leaderboard_time_s + delta_seconds
  local ok, err = pcall(session.purchase.advance, session.purchase, delta_seconds)
  if not ok then
    report_control_error(err)
  end
  if active_session == session then
    session.runtime:advance(delta_seconds)
  end
  for _, board in ipairs(LEADERBOARD_BOARDS) do
    if active_session ~= session then
      break
    end
    flush_leaderboard(session, board, false)
  end
end

local function connect_session_signals(session, builder, added, removing, command, gm, completed, heartbeat)
  local function on_player_added(player)
    if not session_alive(session) or player == nil then
      return
    end
    local account_id = resolve_account_id(player)
    if account_id == nil or not session_alive(session) then
      return
    end
    local previous = session.players[account_id]
    local intent = declare_join(session, player, account_id, true)
    if intent == nil then
      return
    end
    session.attaching = session.attaching + 1
    local initial_joins = session.initial_joins
    if initial_joins ~= nil then
      initial_joins[#initial_joins + 1] = intent
    else
      enqueue_control(session, function()
        local ok, err = join_player(session, intent)
        if not ok then
          report_control_error(err)
        end
      end)
    end
    if previous ~= nil and previous.player ~= player then
      cleanup_session_player(session, previous, true)
    end
    session.attaching = session.attaching - 1
    flush_control(session)
  end

  local function on_player_removing(player)
    if not session_alive(session) or player == nil then
      return
    end
    session.offline_players[player] = true
    for account_id, intent in pairs(session.pending_joins) do
      if intent.player == player then
        session.pending_joins[account_id] = nil
      end
    end
    local epoch = session.player_objects[player]
    if epoch ~= nil then
      cleanup_session_player(session, epoch, true)
    end
    flush_control(session)
  end

  local function dispatch_command(player, payload, is_gm)
    if active_session ~= session then
      return
    end
    local decoded, message = pcall(Protocol.decode_payload, payload)
    if not decoded or type(message) ~= "table" or message.channel ~= Protocol.CHANNELS.COMMAND
      or (message.type == Protocol.MESSAGE_TYPES.GM_COMMAND) ~= is_gm then
      return
    end
    local gm_fields = is_gm and extract_gm_fields(message) or nil
    if is_gm and gm_fields == nil then
      return
    end
    session.attaching = session.attaching + 1
    local called, epoch = pcall(command_player, session, player)
    session.attaching = session.attaching - 1
    flush_control(session)
    if not called or epoch == nil or not owns_player(session, epoch) then
      return
    end
    local function apply_command()
      if not epoch.is_current() then
        return false, "player_offline"
      end
      if gm_fields ~= nil then
        return submit_gm_payload(session, epoch.account_id, gm_fields)
      end
      return session.runtime:receive_command(epoch.account_id, message)
    end
    local function run_command()
      return run_spawned(session, function()
        if not epoch.is_current() then
          return false, "player_offline"
        end
        if gm_fields ~= nil then
          return apply_command()
        end
        return epoch.account.when_ready(apply_command)
      end)
    end
    if not epoch.ready then
      local tasks = session.deferred_tasks
      tasks[#tasks + 1] = run_command
    else
      run_command()
    end
  end

  return track_connect(builder, added, on_player_added)
    and track_connect(builder, removing, on_player_removing)
    and track_connect(builder, command, function(player, payload)
      dispatch_command(player, payload, false)
    end)
    and (gm == nil or track_connect(builder, gm, function(player, payload)
      dispatch_command(player, payload, true)
    end))
    and track_connect(builder, completed, function(goods_id, goods_num, player)
      if active_session ~= session then
        return
      end
      local account_id = resolve_account_id(player)
      if account_id ~= nil then
        run_spawned(session, function()
          return session.purchase:on_purchase_completed(account_id, goods_id, goods_num, player)
        end)
      end
    end)
    and track_connect(builder, heartbeat, function(delta_seconds)
      if active_session ~= session or not is_finite_number(delta_seconds) or delta_seconds <= 0 then
        return
      end
      session.pending_delta_s = session.pending_delta_s + delta_seconds
      if session.in_frame then
        return
      end
      session.in_frame = true
      local rounds = 0
      while rounds < MAX_HEARTBEAT_DRAIN_ROUNDS and active_session == session and session.pending_delta_s > 0 do
        local delta = session.pending_delta_s
        session.pending_delta_s = 0
        local ok, err = pcall(advance_frame, session, delta)
        rounds = rounds + 1
        if not ok then
          report_control_error(err)
        end
      end
      session.in_frame = false
      flush_control(session)
    end)
end

local function init_session(session, builder)
  require_mount(session, type(member(game, "GetService")) == "function"
    and type(member(RemoteEvent, "New")) == "function", "host_unavailable")
  local heartbeat = member(get_game_service("RunService"), "Heartbeat")
  require_mount(session, heartbeat ~= nil, "run_service_unavailable")
  local players_service = get_game_service("Players")
  local added = member(players_service, "PlayerAdded")
  local removing = member(players_service, "PlayerRemoving")
  require_mount(session, added ~= nil and removing ~= nil
    and type(member(players_service, "GetPlayers")) == "function", "players_unavailable")
  session.task_service = get_game_service("Task")
  require_mount(session, type(member(session.task_service, "Spawn")) == "function", "task_service_unavailable")
  local data_store_service = get_game_service("DataStoreService")
  require_mount(session, member(data_store_service, "GetDataStore") ~= nil
    and member(data_store_service, "GetOrderedDataStore") ~= nil, "data_store_unavailable")
  local commodity_service = get_game_service("CommodityService")
  local completed = member(commodity_service, "GoodsPurchaseCompleted")
  require_mount(session, completed ~= nil and member(commodity_service, "GetGoodsInfo") ~= nil
    and member(commodity_service, "ShowGoodsPurchasePanel") ~= nil, "commodity_service_unavailable")

  local command_remote = new_remote_event(session, builder, Protocol.CHANNELS.COMMAND)
  local command = member(command_remote, "OnServerEvent")
  require_mount(session, member(command, "Connect") ~= nil, "remote_event_unavailable")

  local account_ok, account_store = pcall(call_method, data_store_service, "GetDataStore",
    ACCOUNT_STORE_NAME, DEFAULT_STORE_SCOPE)
  require_mount(session, account_ok and account_store ~= nil, "data_store_unavailable")
  local kills_ok, kills_store = pcall(call_method, data_store_service, "GetOrderedDataStore",
    KILLS_BOARD_STORE_NAME, DEFAULT_STORE_SCOPE)
  require_mount(session, kills_ok and kills_store ~= nil, "data_store_unavailable")
  local revives_ok, revives_store = pcall(call_method, data_store_service, "GetOrderedDataStore",
    REVIVES_BOARD_STORE_NAME, DEFAULT_STORE_SCOPE)
  require_mount(session, revives_ok and revives_store ~= nil, "data_store_unavailable")

  local runtime = builder:use(Runtime.new())
  session.runtime = runtime
  local function alive()
    return session_alive(session)
  end
  local persistence = builder:use(Persistence.new({
    account_store = build_account_port(account_store),
    kills_store = build_ordered_port(kills_store),
    revives_store = build_ordered_port(revives_store),
    is_session_alive = alive,
  }))
  session.persistence = persistence
  session.account_transactions = Transactions.Account.new({ persistence = persistence, arena = runtime })
  session.transaction_ports = {
    flush = function()
      flush_control(session)
    end,
    defer = function(work)
      local tasks = session.deferred_tasks
      tasks[#tasks + 1] = work
    end,
    spawn = function(work)
      return run_spawned(session, function()
        local ok, err = work()
        flush_control(session)
        return ok, err
      end)
    end,
    resume_leaderboards = function(account_id)
      session.leaderboard_transactions:resume_after_load(account_id)
    end,
  }
  local purchase = builder:use(Purchase.new({
    persistence = persistence,
    commerce = build_commerce_port(session, commodity_service),
    show_time_s = PURCHASE_PANEL_SHOW_TIME_S,
    arena = runtime,
    is_session_alive = alive,
    flush = function()
      flush_control(session)
    end,
    send_receipt = function(fields)
      local receipt, err = Protocol.new_message(
        fields.mode ~= nil and Protocol.MESSAGE_TYPES.REVIVE_RESULT or Protocol.MESSAGE_TYPES.PURCHASE_RESULT,
        runtime:next_outbound_seq(), fields
      )
      if receipt == nil then
        return false, err
      end
      return send_to_session_player(session, current_player(session, fields.account_id), receipt)
    end,
  }))
  purchase:mount(builder)
  session.purchase = purchase
  runtime:set_unavailable_products(purchase:check_catalog())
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

  runtime:bind_transport({
    broadcast = function(channel_name, wire)
      return broadcast_wire_envelope(session, channel_name, wire)
    end,
    send_snapshot = function()
      return snapshot_and_broadcast(session)
    end,
    recipient = function(account_id)
      local epoch = session.players[account_id]
      return epoch ~= nil and epoch.ready and epoch or nil
    end,
    deliver = function(epoch, message)
      if not epoch.is_current() then
        return false, "invalid_player"
      end
      return send_to_session_player(session, epoch.player, message)
    end,
  })
  runtime:bind_purchase_handler(function(account_id, message)
    local player = current_player(session, account_id)
    if player == nil then
      return false, "invalid_player"
    end
    return purchase:request_purchase(player, account_id, message)
  end)
  local leaderboard_transactions = Transactions.Leaderboard.new(builder, {
    persistence = persistence,
    run_nonce = tostring(math.random(1, 2147483647)),
    ports = session.transaction_ports,
    is_session_active = function()
      return active_session == session
    end,
    player_epoch = function(account_id)
      return session.players[account_id]
    end,
    account_guard = function(account_id)
      local epoch = session.players[account_id]
      if epoch ~= nil then
        return epoch.is_current
      end
      local generation = session.account_generations[account_id]
      return function()
        return session.account_generations[account_id] == generation
      end
    end,
    on_boards_changed = function(boards)
      leaderboard_boards_changed(session, boards)
    end,
    on_player_spawn = function(epoch)
      for _, board in ipairs(LEADERBOARD_BOARDS) do
        send_spawn_leaderboard(session, board, epoch)
      end
    end,
  })
  session.leaderboard_transactions = leaderboard_transactions
  runtime:bind_event_observer(function(events)
    leaderboard_transactions:observe(events)
  end)

  for _, channel in ipairs(SERVER_TO_CLIENT_CHANNELS) do
    local remote = new_remote_event(session, builder, channel)
    require_mount(session, type(member(remote, "FireClient")) == "function"
      and type(member(remote, "FireAllClients")) == "function", "remote_event_unavailable")
    session.outbound[channel] = remote
  end
  local gm
  if dev_gm_enabled() then
    local remote = new_remote_event(session, builder, DEV_GM_CHANNEL)
    gm = member(remote, "OnServerEvent")
    require_mount(session, gm ~= nil, "remote_event_unavailable")
  end

  session.ports = builder:ports()
  require_mount(session, connect_session_signals(session, builder, added, removing, command, gm, completed, heartbeat),
    "host_connect_failed")
  session.player_dock = builder:call(Spoke.Dock.new("OnlinePlayers"))
  local players_ok, online_players = pcall(call_method, players_service, "GetPlayers")
  require_mount(session, players_ok, "get_players_failed")
  local collected, initial_players = pcall(collect_online_players, online_players)
  require_mount(session, collected, "get_players_failed")
  ---@cast initial_players any[]
  session.init_error = "initial_player_join_failed"
  for _, player in ipairs(initial_players) do
    local account_id = resolve_account_id(player)
    if account_id ~= nil and not session.offline_players[player] and session.player_objects[player] == nil then
      local intent = session.pending_joins[account_id]
      if intent == nil then
        intent = declare_join(session, player, account_id, true)
      end
      if intent ~= nil and intent.player == player then
        require_mount(session, join_player(session, intent), "initial_player_join_failed")
      end
    end
  end
  local initial_joins = assert(session.initial_joins)
  local index = 1
  while index <= #initial_joins do
    require_mount(session, join_player(session, initial_joins[index]), "initial_player_join_failed")
    index = index + 1
  end
  session.initial_joins = nil
  session.init_error = nil
  return function()
    session.control_ready = true
  end
end

local SessionRoot = Spoke.Epoch.extend("ServerSessionRoot", {
  auto_arm_tick_after_init = false,
  init = function(root, builder)
    return init_session(root.session, builder)
  end,
})

---@return boolean, string?
function Host.mount()
  if active_session then
    return true
  end
  if mounting_session then
    return false, "host_unavailable"
  end
  local root = SessionRoot.new()
  local session = {
    players = {},
    player_objects = {},
    offline_players = setmetatable({}, { __mode = "k" }),
    player_order = {},
    snapshot_players = {},
    leaderboards = {},
    outbound = {},
    control_queue = {},
    deferred_tasks = {},
    account_generations = {},
    pending_joins = {},
    initial_joins = {},
    attaching = 0,
    pending_delta_s = 0,
    gm_seq = 0,
    leaderboard_time_s = 0,
  }
  ---@cast session ServerHostSession
  root.session = session
  mounting_session = session
  local tree, fault = Spoke.SpokeTree.spawn_manual(root, nil, { rollback_on_error = true })
  session.tree = tree
  if fault == nil and tree.fault == nil and not session.cancelled then
    local initial_epochs = {}
    for _, account_id in ipairs(session.player_order) do
      initial_epochs[#initial_epochs + 1] = session.players[account_id]
    end
    for _, epoch in ipairs(initial_epochs) do
      if epoch.is_current() and epoch.account.needs_load() then
        local _, err = epoch.account.reload()
        if err == "host_task_failed" then
          session.init_error = "initial_player_join_failed"
          break
        end
      end
    end
  end
  mounting_session = nil
  if fault ~= nil or tree.fault ~= nil or session.cancelled or session.init_error ~= nil then
    tree:dispose()
    return false, session.init_error or "host_unavailable"
  end
  active_session = session
  if #session.control_queue > 0 then
    session.ports:request_tick()
  end
  flush_control(session)
  return true
end

---@return boolean
function Host.dispose()
  local session = active_session
  active_session = nil
  if session ~= nil and session.tree ~= nil then
    session.tree:dispose()
  elseif mounting_session ~= nil then
    mounting_session.cancelled = true
  end
  return true
end

---@param player any
---@return boolean, string?
function Host.load_account(player)
  local session = active_session
  if session == nil then
    return false, "not_mounted"
  end
  session.attaching = session.attaching + 1
  local called, epoch, err = pcall(command_player, session, player)
  session.attaching = session.attaching - 1
  flush_control(session)
  if not called then
    return false, "player_connect_failed"
  end
  if epoch == nil then
    return false, err
  end
  if not epoch.is_current() then
    return false, "player_offline"
  end
  return epoch.account.reload()
end

---@param account_id string
---@return boolean, string?
function Host.retry_pending_purchase(account_id)
  local session = active_session
  if session == nil or session.purchase == nil then
    return false, "not_mounted"
  end
  return run_spawned(session, function()
    return session.purchase:retry_pending(account_id)
  end)
end

---@return boolean, string?
function Host.retry_pending_leaderboards()
  local session = active_session
  if session == nil then
    return false, "not_mounted"
  end
  return session.leaderboard_transactions:retry_pending()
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
  local ok, message, err = spawn_task(session, function()
    return run_leaderboard_refresh(session, board, state, limit, true)
  end)
  if not ok then
    state.in_flight = false
  end
  return ok, message, err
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
  local ok, send_err = fire_remote(session, remote, "FireAllClients", envelope)
  if not ok then
    return false, send_err
  end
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
