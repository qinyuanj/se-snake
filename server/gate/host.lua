-- 服务端宿主适配入口：唯一允许访问 SE 引擎全局的服务端模块，负责会话生命周期、固定步长驱动、消息收发与运维 API。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Spoke = require("common.packages.spoke.api")
local Core = require("server.arena.api")
local Persistence = require("server.gate.persistence")
local Purchase = require("server.gate.purchase")
local GoodsCatalog = require("server.gate.goods_catalog")

-- 数据存储集合名须满足 SE DataStoreErrorCode：<= 50 字符，仅字母/数字/下划线。
local DEFAULT_STORE_SCOPE, PURCHASE_PANEL_SHOW_TIME_S, MAX_HEARTBEAT_DRAIN_ROUNDS = "global", 10, 8
local FIXED_STEP_S, ACCUMULATOR_EPSILON_S, FULL_LEADERBOARD = 1 / Kernel.Config.TICK_RATE, 1e-9, 0
local LEADERBOARD_BOARDS = { Protocol.LEADERBOARD_BOARDS.KILLS, Protocol.LEADERBOARD_BOARDS.REVIVES }
local GM_HEADER_KEYS = { version = true, channel = true, type = true, seq = true, request_id = true }
local SERVICE_SPECS = {
  { "RunService", "run_service_unavailable", "Heartbeat" },
  { "Players", "players_unavailable", "PlayerAdded PlayerRemoving GetPlayers()" },
  { "Task", "task_service_unavailable", "Spawn()" },
  { "DataStoreService", "data_store_unavailable", "GetDataStore GetOrderedDataStore" },
  { "CommodityService", "commodity_service_unavailable", "GoodsPurchaseCompleted GetGoodsInfo ShowGoodsPurchasePanel" },
}
local CURRENCY_MAP = { { "GOLD", Protocol.CURRENCIES.GOLD_BEANS }, { "GALLERY", Protocol.CURRENCIES.PARADISE_COINS } }
local Host = { LEADERBOARD = { CACHE_TTL_S = 2, REFRESH_COOLDOWN_S = 0.5 } }

local SERVER_TO_CLIENT_CHANNELS = {}
for _, ch in pairs(Protocol.CHANNELS) do
  if ch ~= Protocol.CHANNELS.COMMAND then SERVER_TO_CLIENT_CHANNELS[#SERVER_TO_CLIENT_CHANNELS + 1] = ch end
end
table.sort(SERVER_TO_CLIENT_CHANNELS)

---@class SnakeJoinIntent
---@field account_id string
---@field player table

---@class SnakePlayerEpoch
---@field session SnakeHostSession
---@field player table
---@field account_id string
---@field ready boolean
---@field connections table[]
---@field is_current fun(): boolean
---@field account table

---@class SnakeHostSession
---@field accumulator_s number
---@field outbound_seq integer
---@field attaching integer
---@field pending_delta_s number
---@field gm_seq integer
---@field leaderboard_time_s number
---@field players table<string, SnakePlayerEpoch>
---@field player_objects table<table, SnakePlayerEpoch>
---@field offline_players table<table, boolean>
---@field player_order string[]
---@field snapshot_players SnakePlayerEpoch[]
---@field leaderboards table<string, table>
---@field outbound table<string, table>
---@field control_queue function[]
---@field deferred_tasks function[]
---@field account_generations table<string, integer>
---@field pending_joins table<string, SnakeJoinIntent>
---@field initial_joins? SnakeJoinIntent[]
---@field simulation? SnakeSimulation
---@field snapshot_encoder? table
---@field persistence SnakePersistence
---@field purchase SnakePurchase
---@field arena SnakePurchaseArena
---@field task_service table
---@field transaction_ports table
---@field leaderboard_worker table
---@field ports { request_tick: fun(self: table) }
---@field player_dock SpokeDock
---@field tree? SpokeTreeInstance
---@field flushing? thread
---@field dispatching? boolean
---@field in_frame? boolean
---@field control_ready? boolean
---@field cancelled? boolean
---@field init_error? string

---@type SnakeHostSession?, SnakeHostSession?
local active_session, mounting_session = nil, nil

-- 区块一：宿主安全反射、控制面冲刷、任务派发与消息收发。
local function session_alive(s) return active_session == s or (mounting_session == s and not s.cancelled) end

local function owns_player(s, ep) return session_alive(s) and s.players[ep.account_id] == ep end

local function is_finite_number(v) return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge end

local function read_member(object, key) return object[key] end

local function member(object, key)
  if object == nil then return nil end
  local ok, value = pcall(read_member, object, key)
  if ok then return value end
  return nil
end

local function check_members(object, spec)
  if object == nil then return false end
  for token in spec:gmatch("%S+") do
    local is_fn = token:sub(-2) == "()"
    local val = member(object, is_fn and token:sub(1, -3) or token)
    if (is_fn and type(val) ~= "function") or (not is_fn and val == nil) then return false end
  end
  return true
end

local function call_method(object, key, ...) return object[key](object, ...) end

local function safe_call(object, method, ...)
  local ok, value = pcall(call_method, object, method, ...)
  if ok then return true, value, nil end
  return false, nil, tostring(value)
end

local function report_control_error(err) pcall(print, "server host control", err) end

local function next_outbound_seq(s)
  s.outbound_seq = s.outbound_seq + 1
  return s.outbound_seq
end

local function resolve_account_id(player)
  local uid = member(player, "UserId")
  if uid == nil then return nil end
  local ok, value = pcall(tostring, uid)
  return ok and #value > 0 and Kernel.AccountToken.encode(value) or nil
end

local function track_connect(builder, signal, callback)
  local ok, conn = pcall(call_method, signal, "Connect", callback)
  if not ok or conn == nil then return false end
  builder:on_cleanup(function() pcall(call_method, conn, "Disconnect") end)
  return true
end

local function flush_control(s)
  local tree, owner = s.tree, s.flushing
  if not tree or not session_alive(s) or s.in_frame or s.attaching > 0
    or (owner and (not s.dispatching or coroutine.status(owner) ~= "suspended"))
    or (not tree:has_pending() and #s.deferred_tasks == 0)
  then
    return
  end
  local thread = coroutine.running()
  s.flushing, s.dispatching = thread, false
  while session_alive(s) do
    if tree:has_pending() then
      local ok, err = pcall(tree.flush, tree)
      if tree.fault ~= nil or not ok then
        report_control_error(tree.fault or err)
        break
      end
    end
    if s.control_ready and active_session == s then
      s.control_ready = false
      local q, i = s.control_queue, 1
      while i <= #q and active_session == s do
        local ok, err = pcall(q[i])
        if not ok then report_control_error(err) end
        i = i + 1
      end
      for j = #q, 1, -1 do q[j] = nil end
    end
    local tasks = s.deferred_tasks
    if #tasks > 0 then
      s.deferred_tasks = {}
      for i = 1, #tasks do
        if not session_alive(s) then break end
        s.dispatching = true
        local ok, err = pcall(tasks[i])
        s.flushing, s.dispatching = thread, false
        if not ok then report_control_error(err) end
      end
    end
    if not tree:has_pending() and #s.deferred_tasks == 0 then break end
  end
  s.flushing = nil
end

local function enqueue_control(s, fn)
  s.control_queue[#s.control_queue + 1] = fn
  s.ports:request_tick()
  flush_control(s)
end

local function spawn_task(s, fn)
  if not session_alive(s) then return false, nil, "not_mounted" end
  local done, res_ok, val, err = false, false, nil, nil
  local ok = pcall(call_method, s.task_service, "Spawn", function()
    if session_alive(s) then
      local called
      called, res_ok, val, err = pcall(fn)
      if not called then res_ok, val, err = false, nil, "host_task_failed" end
    else
      err = "not_mounted"
    end
    done = true
  end)
  if not ok then return false, nil, "host_task_failed" end
  if done then return res_ok, val, err end
  return true, nil, nil
end

local function run_spawned(s, fn)
  local ok, res, err = spawn_task(s, fn)
  return ok, res or err
end

local function fire_remote(s, remote, method_name, ...)
  if active_session ~= s then return false, "not_mounted" end
  local ok, err = pcall(call_method, remote, method_name, ...)
  if ok then return true end
  return false, tostring(err)
end

local function encode_envelope(msg)
  local wire, err = Protocol.encode(msg)
  if not wire then return nil, err end
  return Protocol.wrap_wire(wire)
end

local function send_msg(s, message, player, is_broadcast)
  if not s then return false, "not_mounted" end
  if not is_broadcast and not player then return false, "invalid_player" end
  local env, err = encode_envelope(message)
  if not env then return false, err end
  local remote = s.outbound[message.channel]
  if not remote then return false, Protocol.ERRORS.CHANNEL_MISMATCH end
  if is_broadcast then return fire_remote(s, remote, "FireAllClients", env) end
  return fire_remote(s, remote, "FireClient", player, env)
end

local function send_new(s, msg_type, fields, player)
  local msg, err = Protocol.new_message(msg_type, next_outbound_seq(s), fields)
  if not msg then return false, err end
  return send_msg(s, msg, player, player == nil)
end

-- 区块二：榜单昵称清洗、刷新缓存与有序存储端口适配。
-- 纯字节 UTF-8 昵称清洗：零外部库依赖，剔除控制字符、校验多字节序列并按完整字符边界截断 <= 64 字节。
local function sanitize_display_name(value)
  if type(value) ~= "string" or #value == 0 then return nil end
  local out, used, i, len, max_b = {}, 0, 1, #value, Protocol.LIMITS.MAX_DISPLAY_NAME_BYTES
  while i <= len do
    local b = string.byte(value, i)
    local clen = b < 128 and 1 or (b >= 0xC2 and b <= 0xDF and 2)
      or (b >= 0xE0 and b <= 0xEF and 3) or (b >= 0xF0 and b <= 0xF4 and 4) or 0
    local ok = clen > 0 and i + clen - 1 <= len and (clen > 1 or (b >= 32 and b ~= 127))
    for off = 1, ok and clen - 1 or 0 do
      local cb = string.byte(value, i + off)
      if not cb or cb < 0x80 or cb > 0xBF then ok = false end
    end
    if ok then
      if used + clen > max_b then break end
      out[#out + 1], used, i = value:sub(i, i + clen - 1), used + clen, i + clen
    else
      i = i + 1
    end
  end
  local res = table.concat(out):gsub("^ +", ""):gsub(" +$", "")
  return res ~= "" and res or nil
end

local function leaderboard_payload(s, cache)
  local snap = cache.snapshot
  for idx, e in ipairs(snap.entries) do
    local ep = s.players[e.account_id]
    local raw = ep and ep.ready and member(ep.player, "Name") or nil
    if raw and not owns_player(s, ep) then raw = nil end
    if raw ~= cache.raw_names[idx] then
      cache.raw_names[idx] = raw
      local name = sanitize_display_name(raw)
      if name ~= cache.names[idx] then cache.names[idx], cache.envelope = name, nil end
    end
  end
  if cache.envelope then return cache.envelope end
  local entries = {}
  for idx, e in ipairs(snap.entries) do
    entries[idx] = { rank = e.rank, account_id = e.account_id, value = e.value, display_name = cache.names[idx] }
  end
  local msg, err = Protocol.new_message(Protocol.MESSAGE_TYPES.LEADERBOARD, next_outbound_seq(s), {
    board = snap.board, data_version = snap.data_version, entries = entries,
  })
  if not msg then return nil, nil, err end
  local env, enc_err = encode_envelope(msg)
  cache.envelope = env
  return env, msg, enc_err
end

local function enqueue_board_refresh(s, board, limit, in_task)
  local st, forced = s.leaderboards[board], limit ~= nil
  if st.in_flight then
    if forced then st.forced_limits[#st.forced_limits + 1] = limit end
    return true, nil, nil
  end
  if not forced then
    if s.leaderboard_time_s < st.refresh_after_s or (not st.dirty and not next(st.waiting)) then return true end
    limit = FULL_LEADERBOARD
  end
  local broadcast = forced or st.dirty
  st.in_flight = true
  ---@return boolean, table?, string?
  local function attempt(lim, push_all)
    local function needed() return active_session == s and (push_all or next(st.waiting) ~= nil) end
    local ok, snap, err = s.persistence:read_leaderboard(board, lim ~= FULL_LEADERBOARD and lim or nil, needed)
    if active_session ~= s then return false, nil, "not_mounted" end
    if not ok or not snap then return false, nil, err end
    if snap.data_version < st.last_version then return false, nil, "stale_leaderboard_version" end
    local cache = {
      snapshot = snap, raw_names = {}, names = {}, expires_s = s.leaderboard_time_s + Host.LEADERBOARD.CACHE_TTL_S,
    }
    local env, msg, enc_err = leaderboard_payload(s, cache)
    if not env then return false, nil, enc_err end
    if not needed() then return false, nil, "leaderboard_stale" end
    st.last_version, st.cache = snap.data_version, lim == FULL_LEADERBOARD and cache or nil
    local remote = s.outbound[Protocol.CHANNELS.LEADERBOARD]
    if push_all then
      if lim == FULL_LEADERBOARD then st.waiting = {} end
      local sent, send_err = fire_remote(s, remote, "FireAllClients", env)
      if not sent then return false, nil, send_err end
    else
      local waiting = st.waiting
      st.waiting = {}
      for _, ep in pairs(waiting) do
        if ep.is_current() then fire_remote(s, remote, "FireClient", ep.player, env) end
      end
    end
    return true, msg, nil
  end
  local function run_all()
    local cd = Host.LEADERBOARD.REFRESH_COOLDOWN_S
    local function step(lim, push_all)
      local consumed = push_all and lim == FULL_LEADERBOARD and st.dirty
      if consumed then st.dirty = false end
      local called, ok, msg, err = pcall(attempt, lim, push_all)
      if not called then ok, msg, err = false, nil, "host_task_failed" end
      if not ok and err ~= "ordered_page_limit_exceeded" then st.dirty = st.dirty or consumed end
      if err == "ordered_page_limit_exceeded" then st.waiting = {} end
      if consumed or (not ok and not push_all) then st.refresh_after_s = s.leaderboard_time_s + cd end
      return ok, msg, err
    end
    local ok, msg, err = step(limit, broadcast)
    while active_session == s and #st.forced_limits > 0 do step(table.remove(st.forced_limits, 1), true) end
    st.forced_limits, st.in_flight = {}, false
    return ok, msg, err
  end
  if in_task then return run_all() end
  local ok, msg, err = spawn_task(s, run_all)
  if not ok then st.in_flight = false end
  return ok, msg, err
end

local function build_ordered_port(store)
  local function visit_all(page_size, max_pages, visit, is_current)
    local pages = store:GetSortedAsync(false, page_size)
    if not pages then error("ordered_pages_unavailable") end
    for n = 1, max_pages do
      if is_current and not is_current() then return false end
      local page = pages:GetCurrentPage()
      if is_current and not is_current() then return false end
      if type(page) ~= "table" then error("ordered_page_invalid") end
      for _, item in ipairs(page) do if type(item) == "table" and visit(item.Key, item.Value) then return true end end
      local done = pages.IsFinished
      if is_current and not is_current() then return false end
      if done then return true end
      if n < max_pages and not pages:AdvanceToNextPageAsync() then error("ordered_page_advance_failed") end
    end
    return false
  end
  return {
    set_async = function(key, value) return safe_call(store, "SetAsync", key, value) end,
    list_async = function(ps, mp, visit, is_cur)
      local ok, res = pcall(visit_all, ps, mp, visit, is_cur)
      if ok then return true, res, nil end
      return false, nil, tostring(res)
    end,
  }
end

-- 区块三：玩家会话生命周期、GM 权威校验与固定步长推进。
local function revoke_join(s, player, aid)
  s.offline_players[player] = true
  for id, intent in pairs(aid and { [aid] = s.pending_joins[aid] } or s.pending_joins) do
    if intent.player == player then s.pending_joins[id] = nil end
  end
end

local function revoke_player(s, ep, offline)
  local aid = ep.account_id
  if s.players[aid] ~= ep then return end
  s.players[aid], s.player_objects[ep.player] = nil, nil
  if offline then revoke_join(s, ep.player, aid) end
  s.purchase:cancel_pending(aid)
  s.persistence:cancel_load(aid)
  s.persistence:discard_waiting_leaderboard_deltas(aid)
  for _, state in pairs(s.leaderboards) do state.waiting[aid] = nil end
  for i = #s.player_order, 1, -1 do
    if s.player_order[i] == aid then
      table.remove(s.player_order, i)
      break
    end
  end
  if s.simulation then s.simulation:leave(aid) end
end

local function cleanup_session_player(s, ep, offline)
  if owns_player(s, ep) then
    revoke_player(s, ep, offline)
    s.player_dock:drop(ep.account_id)
  end
end

-- GM 载荷校验直调共享协议：前置坐标越界拒绝（防 COORD 钳制）、拒绝裸 request_id、仅校验通过后递增 gm_seq。
local function submit_gm_payload(s, aid, payload)
  if type(payload) ~= "table" or payload.request_id ~= nil then return false, Protocol.ERRORS.INVALID_PAYLOAD end
  local lo, hi = Protocol.LIMITS.ARENA_MIN_M, Protocol.LIMITS.ARENA_MAX_M
  local function bad_xy(v) return v ~= nil and (not is_finite_number(v) or v < lo or v > hi) end
  if bad_xy(payload.x_m) or bad_xy(payload.y_m) then return false, Protocol.ERRORS.INVALID_PAYLOAD end
  local seq = s.gm_seq + 1
  local msg = Protocol.new_message(Protocol.MESSAGE_TYPES.GM_COMMAND, seq, payload)
  if msg == nil then return false, Protocol.ERRORS.INVALID_PAYLOAD end
  msg.request_id = "gm-" .. tostring(seq)
  local validated = Protocol.validate_message(msg)
  if validated == nil then return false, Protocol.ERRORS.INVALID_PAYLOAD end
  s.gm_seq = seq
  if s.simulation == nil then return false, "not_mounted" end
  return s.simulation:submit_gm(aid, validated)
end

local PlayerEpoch = Spoke.Epoch.extend("OnlinePlayer", {
  auto_arm_tick_after_init = false,
  init = function(ep, builder)
    local s = ep.session
    ep.account = s.persistence:bind_account_gate(builder, ep.account_id, ep.is_current, s.arena, s.transaction_ports)
    s.purchase:bind_player(ep.account_id, builder)
    builder:on_cleanup(function()
      for i = #ep.connections, 1, -1 do
        pcall(call_method, ep.connections[i], "Disconnect")
        ep.connections[i] = nil
      end
      revoke_player(s, ep, true)
    end)
  end,
})

local function connect_player_signals(s, ep)
  local function bind(signal, cb)
    local ok, conn = pcall(call_method, signal, "Connect", cb)
    if not ok or not conn then return false end
    if owns_player(s, ep) then
      ep.connections[#ep.connections + 1] = conn
    else
      pcall(call_method, conn, "Disconnect")
    end
    return true
  end
  local player, lose_client = ep.player, member(ep.player, "LoseClient")
  if not owns_player(s, ep) then return true end
  local function on_lose()
    cleanup_session_player(s, ep, true)
    flush_control(s)
  end
  if lose_client and not bind(lose_client, on_lose) then return false end
  if Kernel.DevConfig.GM_ENABLED ~= true or not owns_player(s, ep) then return true end
  local ok, sig = pcall(call_method, player, "GetCustomEventSignal", Kernel.Config.EVENTS.GM)
  if ok and sig and owns_player(s, ep) then
    bind(sig, function(payload)
      if ep.ready and owns_player(s, ep) then
        enqueue_control(s, function() if owns_player(s, ep) then submit_gm_payload(s, ep.account_id, payload) end end)
      end
    end)
  end
  return true
end

local function declare_join(s, player, aid, from_players)
  if not session_alive(s) then return nil, "not_mounted" end
  local intent, cur = s.pending_joins[aid], s.players[aid]
  if intent and intent.player == player then return (not from_players) and intent or nil end
  if from_players and cur and cur.player == player then return nil end
  if not from_players and (intent or cur or s.offline_players[player]) then return nil, "player_offline" end
  if intent then revoke_join(s, intent.player, aid) end
  intent = { account_id = aid, player = player }
  s.pending_joins[aid], s.offline_players[player] = intent, nil
  return intent
end

local function attach_player(s, intent)
  local aid, player = intent.account_id, intent.player
  local function pending_ok()
    return session_alive(s) and s.pending_joins[aid] == intent and not s.offline_players[player]
  end
  if not pending_ok() then return nil, "player_offline" end
  local cur = s.players[aid]
  if cur and cur.player == player then return cur end
  if cur then
    cleanup_session_player(s, cur, true)
    if not pending_ok() then return nil, "player_offline" end
    if s.players[aid] then return s.players[aid] end
  end
  ---@type SnakePlayerEpoch
  local ep = PlayerEpoch.new()
  ep.session, ep.player, ep.account_id, ep.ready, ep.connections = s, player, aid, false, {}
  ep.is_current = function() return ep.ready and owns_player(s, ep) end
  s.account_generations[aid] = (s.account_generations[aid] or 0) + 1
  s.players[aid], s.player_objects[player], s.player_order[#s.player_order + 1] = ep, ep, aid
  if not pcall(s.player_dock.call, s.player_dock, aid, ep) or not connect_player_signals(s, ep) then
    if s.pending_joins[aid] == intent then s.pending_joins[aid] = nil end
    cleanup_session_player(s, ep, false)
    return nil, "player_connect_failed"
  end
  if not owns_player(s, ep) then return nil, "player_offline" end
  ep.ready = true
  if s.pending_joins[aid] == intent then s.pending_joins[aid] = nil end
  return ep
end

local function command_player(s, player)
  ---@return SnakePlayerEpoch?, string?
  local function resolve()
    if player == nil then return nil, "invalid_player" end
    if s.player_objects[player] then return s.player_objects[player], nil end
    local aid = resolve_account_id(player)
    if aid == nil then return nil, "invalid_player" end
    local intent, join_err = declare_join(s, player, aid, false)
    if intent == nil then return nil, join_err end
    return attach_player(s, intent)
  end
  s.attaching = s.attaching + 1
  local called, ep, err = pcall(resolve)
  s.attaching = s.attaching - 1
  flush_control(s)
  if not called then return nil, "player_connect_failed" end
  return ep, err
end

local function ensure_account_loaded(ep)
  if not ep or not ep.is_current() or not ep.account.needs_load() then return true, nil end
  local _, err = ep.account.reload()
  return err ~= "host_task_failed", err == "host_task_failed" and err or nil
end

local function join_player(s, intent)
  local ep, err = attach_player(s, intent)
  if ep == nil then return err == "player_offline", err end
  return s.tree == nil or ensure_account_loaded(ep)
end

local function encode_snapshot(s, aid)
  local wire = s.simulation:write_snapshot_wire(next_outbound_seq(s), aid, s.snapshot_encoder)
  if #wire > Protocol.LIMITS.MAX_WIRE_BYTES then return nil, Protocol.ERRORS.MESSAGE_TOO_LARGE end
  return Protocol.wrap_wire(wire)
end

-- 单拍 6 步锁定：step → 捕获结果接收者 → 榜单观察 → 分块广播事件 → 定向回执 → 10 Hz 快照。
local function step_once(s)
  local sim = s.simulation
  if sim == nil then return false, "not_mounted" end
  local tick, events, results = sim:step(), sim:drain_events(), sim:drain_command_results()
  for _, r in ipairs(results) do
    local ep = s.players[r.account_id]
    r.recipient = ep and ep.ready and ep or nil
  end
  if #events > 0 then
    s.leaderboard_worker.observe(events)
    local max_ev, chunk, first, total = Protocol.LIMITS.MAX_EVENTS, {}, 1, #events
    local fields = { events = chunk }
    while first <= total do
      local count = math.min(total - first + 1, max_ev)
      for i = 1, count do chunk[i] = events[first + i - 1] end
      for i = count + 1, #chunk do chunk[i] = nil end
      local ok, err = send_new(s, Protocol.MESSAGE_TYPES.EVENT, fields, nil)
      if not ok and err ~= "not_mounted" and err ~= Protocol.ERRORS.CHANNEL_MISMATCH then return false, err end
      first = first + count
    end
  end
  for _, r in ipairs(results) do
    local rec = r.recipient
    r.recipient = nil
    if rec and rec.is_current() then
      local ok, err = send_new(s, Protocol.MESSAGE_TYPES.REVIVE_RESULT, r, rec.player)
      if not ok and err ~= "not_mounted" and err ~= Protocol.ERRORS.CHANNEL_MISMATCH then return false, err end
    end
  end
  if tick % Protocol.SNAPSHOT.INTERVAL_TICKS ~= 0 or not s.snapshot_encoder then return true end
  local order, snap_remote = s.player_order, s.outbound[Protocol.CHANNELS.SNAPSHOT]
  if #order == 0 then
    if next(s.pending_joins) ~= nil then return true, nil end
    local env, err = encode_snapshot(s, nil)
    if not env then return false, err end
    if not snap_remote then return false, Protocol.ERRORS.CHANNEL_MISMATCH end
    return fire_remote(s, snap_remote, "FireAllClients", env)
  end
  local players, count = s.snapshot_players, #order
  for i = 1, count do players[i] = s.players[order[i]] end
  for i = 1, count do
    local ep = players[i]
    players[i] = nil
    if ep.is_current() then
      local env, err = encode_snapshot(s, ep.account_id)
      if not env then return false, err end
      fire_remote(s, snap_remote, "FireClient", ep.player, env)
    end
  end
  return true
end

local function advance_frame(s, dt)
  s.leaderboard_time_s = s.leaderboard_time_s + dt
  local ok, err = pcall(s.purchase.advance, s.purchase, dt)
  if not ok then report_control_error(err) end
  if active_session == s and s.simulation then
    s.accumulator_s = s.accumulator_s + dt
    while s.simulation and s.accumulator_s + ACCUMULATOR_EPSILON_S >= FIXED_STEP_S do
      s.accumulator_s = math.max(0, s.accumulator_s - FIXED_STEP_S)
      step_once(s)
    end
  end
  for _, b in ipairs(LEADERBOARD_BOARDS) do
    if active_session ~= s then break end
    enqueue_board_refresh(s, b, nil, false)
  end
end

-- 区块四：会话信号连接、资源初始化与公开 Host 运维 API（精确 11 键，无元表）。
local function connect_session_signals(s, builder, services, command, gm)
  local function on_player_added(player)
    local aid = session_alive(s) and player and resolve_account_id(player) or nil
    local prev, intent = aid and s.players[aid] or nil, aid and declare_join(s, player, aid, true) or nil
    if not intent then return end
    s.attaching = s.attaching + 1
    if s.initial_joins then
      s.initial_joins[#s.initial_joins + 1] = intent
    else
      enqueue_control(s, function()
        local ok, err = join_player(s, intent)
        if not ok then report_control_error(err) end
      end)
    end
    if prev and prev.player ~= player then cleanup_session_player(s, prev, true) end
    s.attaching = s.attaching - 1
    flush_control(s)
  end
  local function on_player_removing(player)
    if not session_alive(s) or not player then return end
    revoke_join(s, player, nil)
    if s.player_objects[player] then cleanup_session_player(s, s.player_objects[player], true) end
    flush_control(s)
  end
  local function dispatch_command(player, payload, is_gm)
    if active_session ~= s then return end
    local decoded, msg = pcall(Protocol.decode_payload, payload)
    if not decoded or type(msg) ~= "table" or msg.channel ~= Protocol.CHANNELS.COMMAND
      or (msg.type == Protocol.MESSAGE_TYPES.GM_COMMAND) ~= is_gm
    then
      return
    end
    local gm_fields = nil
    if is_gm then
      gm_fields = {}
      for k, v in pairs(msg) do if not GM_HEADER_KEYS[k] then gm_fields[k] = v end end
    end
    local ep = command_player(s, player)
    if not ep or not owns_player(s, ep) then return end
    local function run_cmd()
      return run_spawned(s, function()
        if not ep.is_current() then return false, "player_offline" end
        if gm_fields then return submit_gm_payload(s, ep.account_id, gm_fields) end
        return ep.account.when_ready(function()
          if not ep.is_current() then return false, "player_offline" end
          if not s.simulation then return false, "not_mounted" end
          local paid = msg.type == Protocol.MESSAGE_TYPES.CHOOSE_REVIVE and msg.mode ~= Protocol.REVIVE_MODES.FREE
          if msg.type == Protocol.MESSAGE_TYPES.PURCHASE_REQUEST or paid then
            return s.purchase:request_purchase(ep.player, ep.account_id, msg)
          end
          return s.simulation:submit(ep.account_id, msg)
        end)
      end)
    end
    if ep.ready then
      run_cmd()
    else
      s.deferred_tasks[#s.deferred_tasks + 1] = run_cmd
    end
  end
  return track_connect(builder, member(services.Players, "PlayerAdded"), on_player_added)
    and track_connect(builder, member(services.Players, "PlayerRemoving"), on_player_removing)
    and track_connect(builder, command, function(p, payload) dispatch_command(p, payload, false) end)
    and (gm == nil or track_connect(builder, gm, function(p, payload) dispatch_command(p, payload, true) end))
    and track_connect(builder, member(services.CommodityService, "GoodsPurchaseCompleted"), function(gid, gnum, p)
      local aid = active_session == s and resolve_account_id(p) or nil
      if aid then run_spawned(s, function() return s.purchase:on_purchase_completed(aid, gid, gnum, p) end) end
    end)
    and track_connect(builder, member(services.RunService, "Heartbeat"), function(dt)
      if active_session ~= s or not is_finite_number(dt) or dt <= 0 then return end
      s.pending_delta_s = s.pending_delta_s + dt
      if s.in_frame then return end
      s.in_frame = true
      for _ = 1, MAX_HEARTBEAT_DRAIN_ROUNDS do
        if active_session ~= s or s.pending_delta_s <= 0 then break end
        local delta = s.pending_delta_s
        s.pending_delta_s = 0
        local ok, err = pcall(advance_frame, s, delta)
        if not ok then report_control_error(err) end
      end
      s.in_frame = false
      flush_control(s)
    end)
end

local function require_mount(s, condition, code)
  if not condition or s.cancelled then
    s.init_error = code
    error(code, 0)
  end
end

local function new_remote_event(s, builder, channel_name)
  local ok, remote = pcall(member(RemoteEvent, "New"), channel_name)
  if ok and remote then builder:on_cleanup(function() pcall(call_method, remote, "Destroy") end) end
  require_mount(s, ok and remote ~= nil, "remote_event_unavailable")
  return remote
end

---@param s SnakeHostSession
local function init_session(s, builder)
  require_mount(s, check_members(game, "GetService()") and check_members(RemoteEvent, "New()"), "host_unavailable")
  local services, stores = {}, {}
  for _, spec in ipairs(SERVICE_SPECS) do
    local ok, svc = pcall(call_method, game, "GetService", spec[1])
    require_mount(s, ok and check_members(svc, spec[3]), spec[2])
    services[spec[1]] = svc
  end
  s.task_service = services.Task
  local command = member(new_remote_event(s, builder, Protocol.CHANNELS.COMMAND), "OnServerEvent")
  require_mount(s, member(command, "Connect") ~= nil, "remote_event_unavailable")
  for i, name in ipairs({ "snake_accounts", "snake_kills", "snake_revives" }) do
    local method = i == 1 and "GetDataStore" or "GetOrderedDataStore"
    local ok, store = pcall(call_method, services.DataStoreService, method, name, DEFAULT_STORE_SCOPE)
    require_mount(s, ok and store ~= nil, "data_store_unavailable")
    stores[i] = store
  end
  s.simulation, s.snapshot_encoder = Core.Simulation.new(), Protocol.SnapshotEncoder.new()
  builder:on_cleanup(function() s.simulation, s.accumulator_s, s.snapshot_encoder = nil, 0, nil end)
  local function alive() return session_alive(s) end
  s.persistence = builder:use(Persistence.new({
    is_session_alive = alive,
    account_store = {
      get_async = function(k) return safe_call(stores[1], "GetAsync", k) end,
      update_async = function(k, fn) return safe_call(stores[1], "UpdateAsync", k, fn) end,
    },
    kills_store = build_ordered_port(stores[2]), revives_store = build_ordered_port(stores[3]),
  }))
  local function sim() return s.simulation end
  ---@type SnakePurchaseArena
  s.arena = {
    validate_purchase = function(_, id, p) return sim() and sim():validate_purchase(id, p) or nil end,
    apply_purchase = function(_, id, p, r) return sim() and sim():apply_purchase(id, p, r) or nil end,
    validate_revive = function(_, id) return sim() and sim():validate_revive(id) or nil end,
    apply_paid_revive = function(_, id, m, r) return sim() and sim():apply_paid_revive(id, m, r) or nil end,
    sync_account_context = function(_, id, ctx)
      if not s.simulation then return false, "not_mounted" end
      return s.simulation:set_account_context(id, ctx)
    end,
  }
  s.transaction_ports = {
    flush = function() flush_control(s) end,
    defer = function(work) s.deferred_tasks[#s.deferred_tasks + 1] = work end,
    spawn = function(work)
      return run_spawned(s, function()
        local ok, err = work()
        flush_control(s)
        return ok, err
      end)
    end,
    resume_leaderboards = function(aid) s.leaderboard_worker.resume_after_load(aid) end,
  }
  local commodity_svc = services.CommodityService
  s.purchase = builder:use(Purchase.new({
    persistence = s.persistence, arena = s.arena, show_time_s = PURCHASE_PANEL_SHOW_TIME_S, is_session_alive = alive,
    commerce = {
      get_goods_id = GoodsCatalog.get_raw_id,
      get_goods_info = function(raw_id)
        if not session_alive(s) then return nil, "not_mounted" end
        local ok, info, err = safe_call(commodity_svc, "GetGoodsInfo", raw_id)
        if not ok or type(info) ~= "table" then return nil, ok and "goods_not_found" or err end
        local ct, c, p = Enums and Enums.CurrencyType or nil, nil, nil
        for _, spec in ipairs(ct and CURRENCY_MAP or {}) do
          local cid = ct[spec[1]]
          local v = cid and (type(info.Price) == "table" and info.Price[cid]
            or info.BuyCoinId == cid and info.BuyCoinNum)
          if v then
            c, p = spec[2], v
            break
          end
        end
        return { raw_id = info.RawId or raw_id, is_for_sale = info.IsForSale == true, currency = c, price = p }
      end,
      prompt_purchase = function(player, raw_id, show_s)
        local ok, _, err = safe_call(commodity_svc, "ShowGoodsPurchasePanel", player, raw_id, show_s)
        return ok, err
      end,
    },
    send_receipt = function(fields)
      local mt = fields.mode ~= nil and Protocol.MESSAGE_TYPES.REVIVE_RESULT or Protocol.MESSAGE_TYPES.PURCHASE_RESULT
      local ep = s.players[fields.account_id]
      if not ep or not ep.ready then return false, "invalid_player" end
      return send_new(s, mt, fields, ep.player)
    end,
  })):mount(builder)
  s.simulation:set_unavailable_products(s.purchase:check_catalog())
  for _, b in ipairs(LEADERBOARD_BOARDS) do
    s.leaderboards[b] = {
      dirty = false, in_flight = false, refresh_after_s = 0, last_version = 0, waiting = {}, forced_limits = {},
    }
  end
  s.leaderboard_worker = s.persistence:mount_leaderboard_worker(builder, {
    run_nonce = tostring(math.random(1, 2147483647)), ports = s.transaction_ports,
    is_session_active = function() return active_session == s end,
    player_epoch = function(aid) return s.players[aid] end,
    account_guard = function(aid)
      local ep, gen = s.players[aid], s.account_generations[aid]
      return ep and ep.is_current or function() return s.account_generations[aid] == gen end
    end,
    on_boards_changed = function(boards)
      if active_session ~= s then return end
      for _, b in ipairs(boards) do s.leaderboards[b].dirty = true end
      for _, b in ipairs(boards) do enqueue_board_refresh(s, b, nil, true) end
    end,
    on_player_spawn = function(ep)
      local remote = s.outbound[Protocol.CHANNELS.LEADERBOARD]
      for _, b in ipairs(LEADERBOARD_BOARDS) do
        if not ep.is_current() then return end
        local st = s.leaderboards[b]
        local env = st.cache and s.leaderboard_time_s < st.cache.expires_s and leaderboard_payload(s, st.cache) or nil
        if not ep.is_current() then return end
        if not env or not fire_remote(s, remote, "FireClient", ep.player, env) then
          if not ep.is_current() then return end
          st.waiting[ep.account_id] = ep
          enqueue_board_refresh(s, b, nil, true)
        end
      end
    end,
  })
  for _, ch in ipairs(SERVER_TO_CLIENT_CHANNELS) do
    local remote = new_remote_event(s, builder, ch)
    require_mount(s, check_members(remote, "FireClient() FireAllClients()"), "remote_event_unavailable")
    s.outbound[ch] = remote
  end
  -- 开发期 GM 构建开关：生产构建恒为关闭，既不注册 GM 传输通道也不接受 GM 自定义事件。
  local gm = Kernel.DevConfig.GM_ENABLED == true
    and member(new_remote_event(s, builder, Kernel.DevConfig.GM_CHANNEL), "OnServerEvent") or nil
  if Kernel.DevConfig.GM_ENABLED == true then require_mount(s, gm ~= nil, "remote_event_unavailable") end
  s.ports = builder:ports()
  require_mount(s, connect_session_signals(s, builder, services, command, gm), "host_connect_failed")
  s.player_dock = builder:call(Spoke.Dock.new("OnlinePlayers"))
  local players_ok, raw_players = pcall(call_method, services.Players, "GetPlayers")
  require_mount(s, players_ok, "get_players_failed")
  -- 兼容 GetPlayers 返回数组或字典：数组部分保持索引顺序，字典余项按键字符串排序避免无序 pairs。
  local collected, initial_players = pcall(function()
    local res, keys, n = {}, {}, type(raw_players) == "table" and #raw_players or 0
    for i = 1, n do if raw_players[i] ~= nil then res[#res + 1] = raw_players[i] end end
    for k, p in pairs(type(raw_players) == "table" and raw_players or {}) do
      local ik = type(k) == "number" and math.tointeger(k) or nil
      if p ~= nil and not (ik and ik >= 1 and ik <= n) then keys[#keys + 1] = k end
    end
    table.sort(keys, function(l, r) return tostring(l) < tostring(r) end)
    for _, k in ipairs(keys) do res[#res + 1] = raw_players[k] end
    return res
  end)
  require_mount(s, collected, "get_players_failed")
  ---@cast initial_players table[]
  s.init_error = "initial_player_join_failed"
  local function must_join(intent) require_mount(s, join_player(s, intent), "initial_player_join_failed") end
  for _, player in ipairs(initial_players) do
    local aid = resolve_account_id(player)
    if aid and not s.offline_players[player] and not s.player_objects[player] then
      local intent = s.pending_joins[aid] or declare_join(s, player, aid, true)
      if intent and intent.player == player then must_join(intent) end
    end
  end
  local initial_joins, idx = assert(s.initial_joins), 1
  while idx <= #initial_joins do
    must_join(initial_joins[idx])
    idx = idx + 1
  end
  s.initial_joins, s.init_error = nil, nil
  return function() s.control_ready = true end
end

local SessionRoot = Spoke.Epoch.extend("ServerSessionRoot", {
  auto_arm_tick_after_init = false,
  init = function(root, builder) return init_session(root.session, builder) end,
})

---@return boolean, string?
function Host.mount()
  if active_session then return true end
  if mounting_session then return false, "host_unavailable" end
  local root = SessionRoot.new()
  local s = {
    accumulator_s = 0, outbound_seq = 0, attaching = 0, pending_delta_s = 0, gm_seq = 0, leaderboard_time_s = 0,
    players = {}, player_objects = {}, offline_players = setmetatable({}, { __mode = "k" }), player_order = {},
    snapshot_players = {}, leaderboards = {}, outbound = {}, control_queue = {}, deferred_tasks = {},
    account_generations = {}, pending_joins = {}, initial_joins = {},
  }
  ---@cast s SnakeHostSession
  root.session, mounting_session = s, s
  local tree, fault = Spoke.SpokeTree.spawn_manual(root, nil, { rollback_on_error = true })
  s.tree = tree
  if not fault and not tree.fault and not s.cancelled then
    for _, aid in ipairs({ table.unpack(s.player_order) }) do
      if not ensure_account_loaded(s.players[aid]) then
        s.init_error = "initial_player_join_failed"
        break
      end
    end
  end
  mounting_session = nil
  if fault or tree.fault or s.cancelled or s.init_error then
    tree:dispose()
    return false, s.init_error or "host_unavailable"
  end
  active_session = s
  if #s.control_queue > 0 then s.ports:request_tick() end
  flush_control(s)
  return true
end

---@return boolean
function Host.dispose()
  local s = active_session
  active_session = nil
  if s and s.tree then
    s.tree:dispose()
  elseif mounting_session then
    mounting_session.cancelled = true
  end
  return true
end

---@return boolean, string?
function Host.load_account(player)
  if not active_session then return false, "not_mounted" end
  local ep, err = command_player(active_session, player)
  if not ep then return false, err end
  if not ep.is_current() then return false, "player_offline" end
  return ep.account.reload()
end

---@return boolean, string?
function Host.retry_pending_purchase(account_id)
  if not active_session or not active_session.purchase then return false, "not_mounted" end
  return run_spawned(active_session, function() return active_session.purchase:retry_pending(account_id) end)
end

---@return boolean, string?
function Host.retry_pending_leaderboards()
  if not active_session then return false, "not_mounted" end
  return active_session.leaderboard_worker.retry_pending()
end

---@return boolean, table?, string?
function Host.refresh_leaderboard(board, limit)
  local s = active_session
  if not s then return false, nil, "not_mounted" end
  if not s.leaderboards[board] then return false, nil, "unknown_leaderboard" end
  if limit ~= nil and (math.type(limit) ~= "integer" or limit < 1) then
    return false, nil, "invalid_leaderboard_limit"
  end
  local max_e = Protocol.LIMITS.MAX_LEADERBOARD_ENTRIES
  return enqueue_board_refresh(s, board, (limit == nil or limit >= max_e) and FULL_LEADERBOARD or limit, false)
end

---@return string
function Host.get_account_status(account_id)
  return active_session and active_session.persistence:get_status(account_id) or Persistence.STATUS.UNLOADED
end

---@return { persistence: table[], purchase: table[] }
function Host.get_account_errors()
  local s = active_session
  if not s then return { persistence = {}, purchase = {} } end
  return { persistence = s.persistence:get_errors(), purchase = s.purchase and s.purchase:get_errors() or {} }
end

---@return boolean, string?
function Host.broadcast(message) return send_msg(active_session, message, nil, true) end

---@return boolean, string?
function Host.send_to(player, message) return send_msg(active_session, message, player, false) end

return Host
