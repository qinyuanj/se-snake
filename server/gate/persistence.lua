-- 宿主持久化与事务编排：带 schema 版本号、有限重试、错误记录、账号门控与榜单双写状态机，零引擎全局。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Spoke = require("common.packages.spoke.api")

local LIMITS = Protocol.LIMITS
local MAX_SCORE, MAX_AID, AID_PAT = LIMITS.MAX_SCORE, LIMITS.MAX_ACCOUNT_ID_BYTES, "^[A-Za-z0-9_%.:@%-]+$"
local DEFAULT_MAX_RETRIES, DEFAULT_MAX_ERRORS, SCHEMA_VERSION = 3, 100, 2
-- OrderedDataStore:GetSortedAsync 的 pageSize 平台上限为 100；复用账号 DataStore 保存榜单元版本与去重记录。
local ORDERED_PAGE_SIZE, ORDERED_MAX_PAGES, META_KEY, META_VER = 100, 64, "__snake_leaderboard_meta__", 1
local STATUS = { UNLOADED = "unloaded", LOADING = "loading", LOADED = "loaded", LOAD_FAILED = "load_failed" }
local KILLS_BOARD, REVIVES_BOARD = Protocol.LEADERBOARD_BOARDS.KILLS, Protocol.LEADERBOARD_BOARDS.REVIVES
local LEADERBOARD_BOARDS = { KILLS_BOARD, REVIVES_BOARD }
local BOARD_FIELDS = { [KILLS_BOARD] = "lifetime_kill_count", [REVIVES_BOARD] = "lifetime_revive_count" }
local COUNT_FIELDS = { "gold_beans", "paradise_coins", "lifetime_kill_count", "lifetime_revive_count" }
local META_TABLES = { "processed_delta_ids", "processed_delta_order" }
local RECORD_TABLES = {
  "processed_requests", "processed_request_order", "processed_leaderboard_deltas", "processed_leaderboard_delta_order",
}

local UPGRADE_LIMITS = {}
for key, spec in pairs(Kernel.Config.PERMANENT_UPGRADES) do
  UPGRADE_LIMITS[#UPGRADE_LIMITS + 1] = { key = key, max = spec.MAX_LEVELS }
end
table.sort(UPGRADE_LIMITS, function(a, b) return a.key < b.key end)

---@class SnakeAccountRecord
---@field schema_version integer
---@field revision integer
---@field gold_beans integer
---@field paradise_coins integer
---@field lifetime_kill_count integer
---@field lifetime_revive_count integer
---@field permanent_levels table<string, integer>
---@field processed_requests table<string, table>
---@field processed_request_order string[]
---@field processed_leaderboard_deltas table<string, table>
---@field processed_leaderboard_delta_order string[]

---@class SnakeLeaderboardMeta
---@field schema_version integer
---@field boards table<string, table>

---@class SnakeAccountLoad
---@field account_id string
---@field previous_status string
---@field order integer
---@field is_current fun(): boolean

---@class SnakePendingLeaderboardDelta
---@field board string
---@field account_id string
---@field delta integer
---@field delta_id string
---@field source_committed? boolean
---@field initial_owner? fun(): boolean
---@field queued? boolean
---@field in_flight_owner? fun(): boolean

-- 区块一：纯数据深拷贝、校验与档案/榜单元归一化。
local function deep_copy(v)
  if type(v) ~= "table" then return v end
  local copy = {}
  for k, item in pairs(v) do copy[k] = deep_copy(item) end
  return copy
end

local function copy_tables(dst, src, fields, prefix)
  for _, f in ipairs(fields) do
    local v = src[f]
    if v ~= nil then
      if type(v) ~= "table" then return false, prefix .. f end
      dst[f] = deep_copy(v)
    end
  end
  return true, nil
end

local function valid_aid(id) return type(id) == "string" and #id > 0 and #id <= MAX_AID and id:match(AID_PAT) ~= nil end

local function exact_int(v, a, b) return math.type(v) == "integer" and v >= a and (not b or v <= b) and v or nil end

local function parse_uint(v, hi)
  if v == nil then return 0 end
  local n = type(v) == "number" and math.tointeger(v) or nil
  return n ~= nil and n >= 0 and (hi == nil or n <= hi) and n or nil
end

local function clamp_tracked(items, order, max_n)
  while #order > max_n do
    local oldest = table.remove(order, 1)
    if oldest ~= nil then items[oldest] = nil end
  end
end

local function error_text(err)
  local ok, msg = pcall(tostring, err)
  return ok and msg or "storage_error"
end

local function defer_spawn(ports, fn, on_fail)
  ports.defer(function()
    local ok, err = ports.spawn(fn)
    if not ok and on_fail then on_fail(err) end
  end)
end

local function normalize_meta(raw)
  local boards, pre = {}, "invalid_leaderboard_meta:"
  for _, b in ipairs(LEADERBOARD_BOARDS) do
    boards[b] = { data_version = 0, processed_delta_ids = {}, processed_delta_order = {} }
  end
  if raw == nil then return { schema_version = META_VER, boards = boards }, nil end
  if type(raw) ~= "table" then return nil, "corrupted_leaderboard_meta" end
  if raw.schema_version ~= nil and not exact_int(raw.schema_version, 1, META_VER) then
    return nil, "unsupported_leaderboard_meta_schema_version"
  end
  if raw.boards ~= nil and type(raw.boards) ~= "table" then return nil, pre .. "boards" end
  for name, rb in pairs(raw.boards or {}) do
    if BOARD_FIELDS[name] == nil then return nil, pre .. "unknown_board" end
    if type(rb) ~= "table" then return nil, pre .. "board" end
    boards[name].data_version = parse_uint(rb.data_version, MAX_SCORE)
    if boards[name].data_version == nil then return nil, pre .. "data_version" end
    local ok, err = copy_tables(boards[name], rb, META_TABLES, pre)
    if not ok then return nil, err end
  end
  return { schema_version = META_VER, boards = boards }, nil
end

-- 归一化与版本校验：未知高版本或损坏记录一律拒载，避免用空数据覆盖已有进度。
local function normalize_record(raw)
  if raw ~= nil and type(raw) ~= "table" then return nil, "corrupted_record" end
  -- 无版本号旧记录仅允许按 v1 兼容迁移，高版本或非法类型一律拒载。
  if raw ~= nil and raw.schema_version ~= nil and not exact_int(raw.schema_version, 1, SCHEMA_VERSION) then
    return nil, "unsupported_schema_version"
  end
  local levels = {}
  for _, item in ipairs(UPGRADE_LIMITS) do levels[item.key] = 0 end
  local rec = {
    schema_version = SCHEMA_VERSION, revision = 0, gold_beans = 0, paradise_coins = 0,
    lifetime_kill_count = 0, lifetime_revive_count = 0, permanent_levels = levels,
    processed_requests = {}, processed_request_order = {},
    processed_leaderboard_deltas = {}, processed_leaderboard_delta_order = {},
  }
  if raw == nil then return rec, nil end
  rec.revision = raw.revision == nil and 0 or exact_int(raw.revision, 0)
  if rec.revision == nil then return nil, "invalid_field:revision" end
  for _, f in ipairs(COUNT_FIELDS) do
    rec[f] = parse_uint(raw[f], MAX_SCORE)
    if rec[f] == nil then return nil, "invalid_field:" .. f end
  end
  if raw.permanent_levels ~= nil then
    if type(raw.permanent_levels) ~= "table" then return nil, "invalid_field:permanent_levels" end
    for _, item in ipairs(UPGRADE_LIMITS) do
      levels[item.key] = parse_uint(raw.permanent_levels[item.key], item.max)
      if levels[item.key] == nil then return nil, "invalid_field:permanent_levels" end
    end
  end
  local ok, err = copy_tables(rec, raw, RECORD_TABLES, "invalid_field:")
  return ok and rec or nil, err
end

-- 区块二：Persistence 核心实例、重试管道与统一 _atomic_update。
---@class SnakePersistence
---@field _account_store? table
---@field _stores table<string, table?>
---@field _max_retries integer
---@field _max_errors integer
---@field _max_processed_requests integer
---@field _auto_delta_seq integer
---@field _pending_leaderboard_deltas table<string, SnakePendingLeaderboardDelta>
---@field _leaderboard_meta? SnakeLeaderboardMeta
---@field _records table<string, SnakeAccountRecord>
---@field _record_orders table<string, integer>
---@field _next_record_order integer
---@field _loads table<string, SnakeAccountLoad>
---@field _is_session_alive? fun(): boolean
---@field _statuses table<string, string>
---@field _errors table[]
local Persistence = { SCHEMA_VERSION = SCHEMA_VERSION, STATUS = STATUS }
Persistence.__index = Persistence

---@param options? table
---@return SnakePersistence
function Persistence.new(options)
  options = options or {}
  return setmetatable({
    _account_store = options.account_store,
    _stores = { [KILLS_BOARD] = options.kills_store, [REVIVES_BOARD] = options.revives_store },
    _max_retries = exact_int(options.max_retries, 0) or DEFAULT_MAX_RETRIES,
    _max_errors = exact_int(options.max_errors, 1) or DEFAULT_MAX_ERRORS,
    _max_processed_requests = exact_int(options.max_processed_requests, 1) or LIMITS.MAX_TRACKED_REQUESTS,
    _auto_delta_seq = 0, _pending_leaderboard_deltas = {}, _leaderboard_meta = nil,
    _records = {}, _record_orders = {}, _next_record_order = 0, _loads = {},
    _is_session_alive = options.is_session_alive, _statuses = {}, _errors = {},
  }, Persistence)
end

function Persistence:_record_error(op, aid, key, err, attempt, max_attempts)
  self._errors[#self._errors + 1] = {
    op = op, account_id = aid, key = key,
    attempt = attempt or 1, max_attempts = max_attempts or 1, error = error_text(err),
  }
  while #self._errors > self._max_errors do table.remove(self._errors, 1) end
end

function Persistence:_fail_once(op, aid, key, err)
  self:_record_error(op, aid, key, err)
  return false, nil, err
end

function Persistence:_is_current(fn)
  return (not self._is_session_alive or self._is_session_alive()) and (not fn or fn())
end

function Persistence:_with_retry(op, aid, key, fn, is_current)
  if not self:_is_current(is_current) then return false, nil, "stale_task" end
  local max_n, last_err = self._max_retries + 1, nil
  for i = 1, max_n do
    local called, ok, value, err = pcall(fn)
    if not self:_is_current(is_current) then return false, nil, "stale_task" end
    if called and ok then return true, value, nil end
    last_err = error_text((called and err or ok) or "storage_error")
    self:_record_error(op, aid, key, last_err, i, max_n)
  end
  return false, nil, last_err
end

---@return string
function Persistence:get_status(aid) return self._statuses[aid] or STATUS.UNLOADED end

---@return SnakeAccountContext?
function Persistence:get_account_context(aid)
  local rec = self._records[aid]
  if rec == nil then return nil end
  local levels, revives = {}, rec.lifetime_revive_count or 0
  for _, item in ipairs(UPGRADE_LIMITS) do levels[item.key] = rec.permanent_levels[item.key] or 0 end
  for _, e in pairs(self._pending_leaderboard_deltas) do
    if e.account_id == aid and e.board == REVIVES_BOARD and not rec.processed_leaderboard_deltas[e.delta_id]
      and (not e.initial_owner or e.initial_owner()) and (not e.in_flight_owner or e.in_flight_owner())
    then
      revives = math.min(revives + e.delta, MAX_SCORE)
    end
  end
  return {
    gold_beans = rec.gold_beans, paradise_coins = rec.paradise_coins,
    lifetime_revive_count = revives, permanent_levels = levels,
  }
end

function Persistence:get_receipt(aid, rid)
  local r = self._records[aid]
  return r ~= nil and deep_copy(r.processed_requests[rid]) or nil
end

function Persistence:get_errors() return deep_copy(self._errors) end

-- 档案版本按真源提交增长；同版本的读写响应按请求顺序安装，兼容无版本存档与外部刷新。
function Persistence:_install_record(aid, rec, order)
  local cur = self._records[aid]
  if not cur or rec.revision > cur.revision or (rec.revision == cur.revision and order >= self._record_orders[aid]) then
    self._records[aid], self._record_orders[aid] = rec, order
  end
  return self._records[aid]
end

-- 统一同步/异步读档管线：缺键时载入默认档，不主动写回。
function Persistence:_run_load(aid, is_current, async_driver)
  if not self:_is_current(is_current) then return false, nil, "stale_task" end
  if not valid_aid(aid) then return false, nil, "invalid_account_id" end
  local prev = self._loads[aid]
  self._next_record_order = self._next_record_order + 1
  local load = {
    account_id = aid, order = self._next_record_order,
    previous_status = prev and prev.previous_status or self:get_status(aid),
  }
  load.is_current = function() return self._loads[aid] == load and self:_is_current(is_current) end
  self._loads[aid], self._statuses[aid] = load, STATUS.LOADING
  local function read()
    local st = self._account_store
    if not load.is_current() then return false, nil, "stale_task" end
    if not st or not st.get_async then return self:_fail_once("get_async", aid, aid, "account_store_unavailable") end
    return self:_with_retry("get_async", aid, aid, function() return st.get_async(aid) end, load.is_current)
  end
  local function finish(ok, raw, err)
    if not load.is_current() then return false, nil, "stale_task" end
    self._loads[aid] = nil
    local called, rec, norm_err = ok, nil, err
    if ok then called, rec, norm_err = pcall(normalize_record, raw) end
    if not ok or not called or rec == nil then
      self._statuses[aid] = STATUS.LOAD_FAILED
      if not ok then return false, nil, err end
      return self:_fail_once("normalize_record", aid, aid, called and norm_err or error_text(rec))
    end
    self._statuses[aid] = STATUS.LOADED
    return true, deep_copy(self:_install_record(aid, rec, load.order)), nil
  end
  if async_driver then return async_driver(read, finish) end
  return finish(read())
end

function Persistence:load_account(aid, is_current) return self:_run_load(aid, is_current) end

function Persistence:cancel_load(aid)
  local load = self._loads[aid]
  if load then self._loads[aid], self._statuses[aid] = nil, load.previous_status end
end

-- 统一 DataStore UpdateAsync 原子读写管道（服务账号存档与榜单元数据）。
function Persistence:_atomic_update(is_meta, aid, key, mutate, is_current)
  local op = is_meta and "update_leaderboard_meta" or "update_async"
  local tr_op = is_meta and "update_leaderboard_meta_transform" or "update_transform"
  local res_op = is_meta and "normalize_leaderboard_meta_result" or "normalize_result"
  local norm = is_meta and normalize_meta or normalize_record
  local store, src = self._account_store, "not_submitted"
  local function fail(err_op, reason, aborted)
    self:_record_error(err_op, aid, key, reason)
    return false, nil, reason, aborted, src
  end
  if not store or not store.update_async then return fail(op, "account_store_unavailable", false) end
  if type(mutate) ~= "function" then return false, nil, "invalid_transform", false, src end
  local proposed, last_seen, did_abort, tr_err = false, nil, false, nil
  local function abort_with(reason)
    tr_err, did_abort = reason, true
    return nil
  end
  local function wrapped_transform(current_raw, key_info)
    -- UpdateAsync 冲突重试会重入 transform，每轮必须重置临时状态。
    last_seen, proposed, did_abort, tr_err = nil, false, false, nil
    if not self:_is_current(is_current) then return nil end
    local base, norm_err = norm(current_raw)
    if base == nil then return abort_with(norm_err) end
    last_seen = deep_copy(base)
    local nw = mutate(deep_copy(base), key_info)
    if nw == nil then return abort_with(nil) end
    if not is_meta then
      ---@cast base SnakeAccountRecord
      local write_err
      nw, write_err = normalize_record(nw)
      if nw == nil then return abort_with(write_err) end
      clamp_tracked(nw.processed_requests, nw.processed_request_order, self._max_processed_requests)
      clamp_tracked(nw.processed_leaderboard_deltas, nw.processed_leaderboard_delta_order, self._max_processed_requests)
      if base.revision == math.maxinteger then return abort_with("account_revision_exhausted") end
      nw.revision = base.revision + 1
    end
    proposed = true
    return nw
  end
  local ok, result, err = self:_with_retry(op, aid, key, function()
    proposed = false
    local called, wrote, value, write_err = pcall(store.update_async, key, wrapped_transform)
    if called and wrote and proposed and value ~= nil then
      src = "committed"
    elseif proposed then
      src = "uncertain"
    end
    if not called then error(wrote, 0) end
    return wrote, value, write_err
  end, is_current)
  if not ok then return false, nil, err, false, src end
  if tr_err ~= nil then return fail(tr_op, tr_err, true) end
  if (not is_meta and did_abort) or result == nil then
    if is_meta and last_seen == nil then return fail(op, "missing_meta_result", true) end
    return true, last_seen, nil, true, src
  end
  local normalized, norm_err = norm(result)
  if normalized == nil then return fail(res_op, norm_err, false) end
  return true, normalized, nil, false, src
end

-- 原子更新账号存档：仅允许已加载账号写回；transform 须无副作用以兼容冲突重入。
function Persistence:update_account(aid, transform_fn, is_current)
  if not self:_is_current(is_current) then return false, nil, "stale_task", false end
  if not valid_aid(aid) then return false, nil, "invalid_account_id", false end
  if self:get_status(aid) ~= STATUS.LOADED then
    self:_record_error("update_account", aid, aid, "account_not_loaded")
    return false, nil, "account_not_loaded", false
  end
  self._next_record_order = self._next_record_order + 1
  local order = self._next_record_order
  local ok, val, err, aborted, src = self:_atomic_update(false, aid, aid, transform_fn, is_current)
  if not ok then return false, nil, err, aborted, src end
  if val ~= nil then self:_install_record(aid, val, order) end
  return true, deep_copy(self._records[aid]), nil, aborted, src
end

-- 区块三：榜单投影、榜单元版本、双写 4 阶段状态机与有序读取。
function Persistence:set_leaderboard_value(board, aid, int_val, is_current)
  if not valid_aid(aid) then return false, "invalid_account_id" end
  if self:get_status(aid) ~= STATUS.LOADED then
    self:_record_error("set_leaderboard", aid, aid, "account_not_loaded")
    return false, "account_not_loaded"
  end
  if not exact_int(int_val, 0, MAX_SCORE) then return false, "invalid_leaderboard_value" end
  if BOARD_FIELDS[board] == nil then return false, "unknown_leaderboard" end
  local store = self._stores[board]
  if not store or not store.set_async then
    self:_record_error("ordered_set_async", aid, aid, "ordered_store_unavailable")
    return false, "ordered_store_unavailable"
  end
  local ok, _, err = self:_with_retry("ordered_set_async", aid, aid,
    function() return store.set_async(aid, int_val) end, is_current)
  return ok, err
end

function Persistence:discard_waiting_leaderboard_deltas(aid)
  local failed = self:get_status(aid) == STATUS.LOAD_FAILED
  for k, e in pairs(self._pending_leaderboard_deltas) do
    if e.account_id == aid and e.initial_owner and (failed or not e.initial_owner()) then
      self._pending_leaderboard_deltas[k] = nil
    end
  end
end

function Persistence:_stage_leaderboard_delta(board, aid, delta, delta_id, is_current)
  if not self:_is_current(is_current) then return nil, "stale_task" end
  if not exact_int(delta, 1, MAX_SCORE) then return nil, "invalid_delta" end
  if BOARD_FIELDS[board] == nil then return nil, "unknown_leaderboard" end
  if not valid_aid(aid) then return nil, "invalid_account_id" end
  if delta_id == nil then
    self._auto_delta_seq = self._auto_delta_seq + 1
    delta_id = "auto:" .. tostring(self._auto_delta_seq)
  elseif type(delta_id) ~= "string" or #delta_id == 0 or #delta_id > LIMITS.MAX_STRING_BYTES
    or delta_id:find("\0", 1, true)
  then
    return nil, "invalid_delta_id"
  end
  local key = aid .. "\0" .. delta_id
  local ex = self._pending_leaderboard_deltas[key]
  if ex then
    if ex.board ~= board or ex.delta ~= delta then return nil, "delta_id_conflict" end
    return ex, nil, false
  end
  local entry = { board = board, account_id = aid, delta = delta, delta_id = delta_id, initial_owner = is_current }
  self._pending_leaderboard_deltas[key] = entry
  return entry, nil, true
end

-- 榜单双写 4 阶段：归属与加载态校验 → 账号真源累加 → OrderedDataStore 投影 → 榜单元版本推进。
function Persistence:_write_pending_delta(entry, is_current)
  local board, aid, delta, delta_id = entry.board, entry.account_id, entry.delta, entry.delta_id
  local pending, key, init_owner = self._pending_leaderboard_deltas, aid .. "\0" .. delta_id, entry.initial_owner
  if pending[key] ~= entry then return false, nil, "stale_task" end
  entry.queued, is_current = false, init_owner or is_current
  local function fail(val, reason, clear)
    entry.in_flight_owner = nil
    if clear then pending[key] = nil end
    return false, val, reason
  end
  if not self:_is_current(is_current) then return fail(nil, "stale_task", init_owner ~= nil) end
  local status = self:get_status(aid)
  if status == STATUS.LOADING then return false, nil, "account_loading" end
  if init_owner and status ~= STATUS.LOADED then return fail(nil, "account_not_loaded", true) end
  local field = BOARD_FIELDS[board]
  entry.initial_owner, entry.in_flight_owner = nil, is_current
  ---@type { total: number, duplicate: boolean, conflict?: boolean }?
  local outcome = nil
  local ok, updated, err, _, src = self:update_account(aid, function(rec)
    outcome = nil
    local pd, po = rec.processed_leaderboard_deltas, rec.processed_leaderboard_delta_order
    local ex = pd[delta_id]
    if ex ~= nil or entry.source_committed then
      local bad = ex ~= nil and (type(ex) ~= "table" or ex.board ~= board or ex.delta ~= delta)
      outcome = { total = rec[field], duplicate = not bad, conflict = bad or nil }
      return nil
    end
    local nv = rec[field] + delta < MAX_SCORE and rec[field] + delta or MAX_SCORE
    rec[field], pd[delta_id], po[#po + 1] = nv, { board = board, delta = delta, value = nv }, delta_id
    outcome = { total = nv, duplicate = false }
    return rec
  end, is_current)
  if src == "committed" or (outcome and outcome.duplicate) then entry.source_committed = true end
  if not self:_is_current(is_current) then
    return fail(nil, "stale_task", init_owner ~= nil and not entry.source_committed and src ~= "uncertain")
  end
  if not ok or not updated or not outcome or (not outcome.conflict and not entry.source_committed) then
    return fail(nil, err or "leaderboard_source_unconfirmed")
  end
  local total = math.max(outcome.total, updated[field])
  if outcome.conflict then return fail(total, "delta_id_conflict", true) end
  local set_ok, set_err = self:set_leaderboard_value(board, aid, total, is_current)
  if not set_ok then return fail(total, set_err) end
  local m_ok, meta, m_err = self:_atomic_update(true, nil, META_KEY, function(cur)
    local b = cur.boards[board]
    if b.processed_delta_ids[delta_id] then return nil end
    b.data_version = math.min(b.data_version + 1, MAX_SCORE)
    b.processed_delta_ids[delta_id], b.processed_delta_order[#b.processed_delta_order + 1] = true, delta_id
    clamp_tracked(b.processed_delta_ids, b.processed_delta_order, self._max_processed_requests)
    return cur
  end, is_current)
  if not m_ok then return fail(total, m_err) end
  self._leaderboard_meta, pending[key] = meta, nil
  return true, total, nil
end

-- 先以账号 DataStore 为真源累加计数，再把最新整数投影写入 OrderedDataStore（非跨库原子）。
function Persistence:record_leaderboard_delta(board, aid, delta, delta_id, is_current)
  local entry, err = self:_stage_leaderboard_delta(board, aid, delta, delta_id, is_current)
  if entry == nil then return false, nil, err end
  return self:_write_pending_delta(entry, is_current)
end

function Persistence:retry_pending_leaderboards(account_guard)
  local changed, keys = {}, {}
  for k in pairs(self._pending_leaderboard_deltas) do keys[#keys + 1] = k end
  table.sort(keys)
  for _, k in ipairs(keys) do
    local e = self._pending_leaderboard_deltas[k]
    if e and not e.queued then
      local ok, _, err = self:_write_pending_delta(e, account_guard and account_guard(e.account_id) or nil)
      if not ok and err ~= "account_loading" then return false, err, changed end
      if ok then changed[#changed + 1] = e.board end
    end
  end
  return true, nil, changed
end

function Persistence:read_leaderboard(board, limit, is_current)
  if BOARD_FIELDS[board] == nil then return false, nil, "unknown_leaderboard" end
  local max_e = LIMITS.MAX_LEADERBOARD_ENTRIES
  limit = limit == nil and max_e or limit
  if not exact_int(limit, 1) then return false, nil, "invalid_leaderboard_limit" end
  limit = limit < max_e and limit or max_e
  local store, acct_store = self._stores[board], self._account_store
  if not store or not store.list_async then
    return self:_fail_once("ordered_get_sorted", nil, board, "ordered_store_read_unavailable")
  end
  local meta = self._leaderboard_meta or assert(normalize_meta(nil))
  if acct_store and acct_store.get_async then
    local ok, raw, err = self:_with_retry("get_leaderboard_meta", nil, META_KEY,
      function() return acct_store.get_async(META_KEY) end, is_current)
    if not ok then return false, nil, err end
    local parsed, norm_err = normalize_meta(raw)
    if parsed == nil then return self:_fail_once("normalize_leaderboard_meta", nil, META_KEY, norm_err) end
    self._leaderboard_meta, meta = parsed, parsed
  end
  local entries = {}
  local read_ok, complete, read_err = self:_with_retry("ordered_get_sorted", nil, board, function()
    entries = {}
    local boundary
    return store.list_async(ORDERED_PAGE_SIZE, ORDERED_MAX_PAGES, function(aid, value)
      if math.type(value) ~= "integer" then return false end
      if boundary and value < boundary then return true end
      if valid_aid(aid) and value >= 0 and value <= MAX_SCORE then
        entries[#entries + 1] = { account_id = aid, value = value }
        if #entries == limit then boundary = value end
      end
      return false
    end, is_current)
  end, is_current)
  if not read_ok then return false, nil, read_err end
  if not complete then return self:_fail_once("ordered_get_sorted", nil, board, "ordered_page_limit_exceeded") end
  -- 真实 OrderedDataStore 不保证同分稳定顺序，必须在应用层按数值降序、账号 ID 升序重排。
  table.sort(entries, function(l, r)
    return l.value > r.value or (l.value == r.value and l.account_id < r.account_id)
  end)
  for i = #entries, limit + 1, -1 do entries[i] = nil end
  for i = 1, #entries do entries[i].rank = i end
  return true, { board = board, data_version = meta.boards[board].data_version, entries = entries }, nil
end

-- 区块四：内聚 Spoke 事务协作者（账号加载门控与榜单串行写入器）。
---@param builder SpokeEffectBuilder
function Persistence:bind_account_gate(builder, aid, is_current, arena, ports)
  ---@type table?
  local loading = nil
  local synced, pulse, queue = false, Spoke.Trigger.new("AccountWork"), {}
  local function run_all(list)
    for _, fn in ipairs(list) do if is_current() then fn() end end
    return true
  end
  local U, F = STATUS.UNLOADED, STATUS.LOAD_FAILED
  local function needs_load() return self:get_status(aid) == U or self:get_status(aid) == F end
  local function submit(work)
    queue[#queue + 1] = work
    pulse:invoke()
    ports.flush()
  end
  local function sync_ctx()
    local ctx = self:get_account_context(aid)
    if not ctx then return false, "account_context_unavailable" end
    local called, ok, err = pcall(arena.sync_account_context, arena, aid, ctx)
    if not called then return false, "account_context_unavailable" end
    synced = ok == true
    return ok, err
  end
  local function start_load(req)
    synced = false
    local started, _, err = self:_run_load(aid, is_current, function(read, finish)
      req.waiting, loading = req.waiting or (loading and loading.waiting) or {}, req
      local function complete(ok, raw, read_err)
        if not is_current() then
          req.ok, req.err = false, "stale_task"
          return
        end
        submit(function()
          local loaded, _, load_err = finish(ok, raw, read_err)
          if loading == req then loading = nil end
          req.ok, req.err = loaded, load_err
          if loaded then
            req.ok, req.err = sync_ctx()
            ports.resume_leaderboards(aid)
            if req.ok and #req.waiting > 0 then defer_spawn(ports, function() return run_all(req.waiting) end) end
          elseif load_err ~= "stale_task" then
            self:discard_waiting_leaderboard_deltas(aid)
          end
        end)
      end
      defer_spawn(ports, function()
        complete(read())
        return req.ok ~= false, req.err
      end, function(e) if req.ok == nil then complete(false, nil, e) end end)
      return true
    end)
    if not started then req.ok, req.err = false, err end
  end
  builder:call(Spoke.Reaction.new("AccountGate", function()
    local work = queue
    queue = {}
    run_all(work)
  end, { pulse }))
  builder:on_cleanup(function() queue, loading = {}, nil end)
  return {
    needs_load = needs_load,
    reload = function()
      local res = {}
      submit(function() start_load(res) end)
      return res.ok ~= false, res.err
    end,
    when_ready = function(work)
      local s = self:get_status(aid)
      if s == STATUS.LOADING then return false, "account_loading" end
      if s == STATUS.LOADED and synced then return work() end
      submit(function()
        if needs_load() then
          start_load({ waiting = { work } })
        elseif loading then
          loading.waiting[#loading.waiting + 1] = work
        elseif synced or sync_ctx() then
          defer_spawn(ports, function() return run_all({ work }) end)
        end
      end)
      return true, nil
    end,
  }
end

-- 挂载会话级榜单串行写入器：保持数据面结束前不派发、单飞串行与派发失败回退契约。
---@param builder SpokeEffectBuilder
function Persistence:mount_leaderboard_worker(builder, options)
  local pulse, ports, is_active = Spoke.Trigger.new("LeaderboardWork"), options.ports, options.is_session_active
  local busy, queue = false, {}
  local function push(work)
    queue[#queue + 1] = work
    pulse:invoke()
  end
  local function dispatch()
    if busy or not is_active() or #queue == 0 then return end
    local work = table.remove(queue, 1)
    busy = true
    local function complete(ok, err, release)
      for _, e in ipairs(release and work.deltas or {}) do
        if e.queued then
          e.queued = false
          self:_record_error("leaderboard_spawn", e.account_id, e.delta_id, err)
        end
      end
      work.ok, work.err = ok, err
      if is_active() then
        busy = false
        pulse:invoke()
      end
    end
    defer_spawn(ports, function()
      local called, wrote, write_err, boards = pcall(work.run)
      if not called then wrote, write_err = false, "host_task_failed" end
      complete(wrote, write_err, not called)
      if is_active() then
        if boards and #boards > 0 then options.on_boards_changed(boards) end
        if work.after then work.after() end
      end
      return wrote, write_err
    end, function(err) if work.ok == nil then complete(false, err, true) end end)
  end
  builder:call(Spoke.Reaction.new("LeaderboardWrites", dispatch, { pulse }))
  builder:on_cleanup(function() queue = {} end)
  local function enqueue_deltas(deltas, after)
    push({ deltas = deltas, after = after, run = function()
      local changed, boards = {}, {}
      for _, e in ipairs(deltas) do
        if not is_active() then break end
        if self:_write_pending_delta(e) then changed[e.board] = true end
      end
      for _, b in ipairs(LEADERBOARD_BOARDS) do if is_active() and changed[b] then boards[#boards + 1] = b end end
      return true, nil, boards
    end })
  end
  return {
    retry_pending = function()
      local work = { run = function() return self:retry_pending_leaderboards(options.account_guard) end }
      push(work)
      ports.flush()
      return work.ok ~= false, work.err
    end,
    resume_after_load = function(aid)
      local waiting = {}
      for _, e in pairs(self._pending_leaderboard_deltas) do
        if e.account_id == aid and e.initial_owner and not e.queued then e.queued, waiting[#waiting + 1] = true, e end
      end
      if #waiting == 0 then return end
      table.sort(waiting, function(l, r) return l.delta_id < r.delta_id end)
      enqueue_deltas(waiting)
    end,
    observe = function(events)
      ---@type SnakePendingLeaderboardDelta[]?, SnakePlayerEpoch[]?
      local deltas, spawns = nil, nil
      local ordinals, matched = nil, false
      for _, ev in ipairs(events) do
        local is_d = ev.event_type == Protocol.EVENT_TYPES.LEADERBOARD_DELTA
        local is_s = ev.event_type == Protocol.EVENT_TYPES.SPAWN and ev.kind == Protocol.ENTITY_KINDS.PLAYER
        local aid = ev.account_id
        local ep = (is_d or is_s) and options.player_epoch(aid) or nil
        if ep and ep.is_current() then
          matched = true
          local s = is_d and self:get_status(aid) or nil
          if s == STATUS.LOADED or s == STATUS.LOADING then
            deltas, ordinals = deltas or {}, ordinals or {}
            local p = string.format("ld:%s:%s:%s:%s:", options.run_nonce, ev.board, tostring(ev.tick), aid)
            ordinals[p] = (ordinals[p] or 0) + 1
            local e, _, new = self:_stage_leaderboard_delta(ev.board, aid, ev.delta, p .. ordinals[p], ep.is_current)
            if e and new then e.queued, deltas[#deltas + 1] = true, e end
          elseif not is_d and type(aid) == "string" then
            spawns = spawns or {}
            spawns[#spawns + 1] = ep
          end
        end
      end
      if not matched then return end
      enqueue_deltas(deltas or {}, spawns and function()
        local on_spawn = options.on_player_spawn
        if on_spawn and is_active() then for _, ep in ipairs(spawns) do if ep.is_current() then on_spawn(ep) end end end
      end or nil)
    end,
  }
end

function Persistence:dispose()
  self._account_store, self._stores, self._leaderboard_meta, self._auto_delta_seq = nil, {}, nil, 0
  self._pending_leaderboard_deltas, self._loads, self._statuses = {}, {}, {}
  self._records, self._record_orders = {}, {}
end

return Persistence
