-- 宿主持久化编排：带 schema 版本号、有限重试、错误记录与加载失败写回阻断，零引擎全局。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Spoke = require("common.packages.spoke.api")

local Config = Kernel.Config
local MAX_SCORE = Protocol.LIMITS.MAX_SCORE
local MAX_ACCOUNT_ID_BYTES = Protocol.LIMITS.MAX_ACCOUNT_ID_BYTES
local DEFAULT_MAX_RETRIES = 3
local DEFAULT_MAX_ERRORS = 100
local ACCOUNT_ID_PATTERN = "^[A-Za-z0-9_%.:@%-]+$"
local DEFAULT_MAX_PROCESSED_REQUESTS = Protocol.LIMITS.MAX_TRACKED_REQUESTS
local SCHEMA_VERSION = 2
local MAX_LEADERBOARD_ENTRIES = Protocol.LIMITS.MAX_LEADERBOARD_ENTRIES
-- OrderedDataStore:GetSortedAsync 的 pageSize 平台上限为 100。
local ORDERED_STORE_PAGE_SIZE = 100
local ORDERED_STORE_MAX_PAGES = 64
-- 复用账号 DataStore 保存榜单数据版本与去重记录，不另建存储集合。
local LEADERBOARD_META_KEY = "__snake_leaderboard_meta__"
local LEADERBOARD_META_SCHEMA_VERSION = 1

local STATUS = {
  UNLOADED = "unloaded",
  LOADING = "loading",
  LOADED = "loaded",
  LOAD_FAILED = "load_failed",
}

local UPGRADE_LIMITS = {
  { key = Protocol.UPGRADES.SNAKE_BODY, max = Config.PERMANENT_UPGRADES.SNAKE_BODY.MAX_LEVELS },
  { key = Protocol.UPGRADES.SPEED, max = Config.PERMANENT_UPGRADES.SPEED.MAX_LEVELS },
  { key = Protocol.UPGRADES.SIZE, max = Config.PERMANENT_UPGRADES.SIZE.MAX_LEVELS },
  { key = Protocol.UPGRADES.MAGNET, max = Config.PERMANENT_UPGRADES.MAGNET.MAX_LEVELS },
  {
    key = Protocol.UPGRADES.REVIVE_TIME_CARD,
    max = Config.PERMANENT_UPGRADES.REVIVE_TIME_CARD.MAX_LEVELS,
  },
}

local COUNT_FIELDS = {
  "gold_beans",
  "paradise_coins",
  "lifetime_kill_count",
  "lifetime_revive_count",
}

local LEADERBOARD_FIELD_BY_BOARD = {
  [Protocol.LEADERBOARD_BOARDS.KILLS] = "lifetime_kill_count",
  [Protocol.LEADERBOARD_BOARDS.REVIVES] = "lifetime_revive_count",
}

local LEADERBOARD_BOARDS = {
  Protocol.LEADERBOARD_BOARDS.KILLS,
  Protocol.LEADERBOARD_BOARDS.REVIVES,
}

local function pending_leaderboard_key(account_id, delta_id)
  return account_id .. "\0" .. delta_id
end

local function valid_delta_id(delta_id)
  return type(delta_id) == "string"
    and #delta_id >= 1
    and #delta_id <= Protocol.LIMITS.MAX_STRING_BYTES
    and delta_id:find("\0", 1, true) == nil
end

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

local function valid_account_id(account_id)
  return type(account_id) == "string"
    and #account_id > 0
    and #account_id <= MAX_ACCOUNT_ID_BYTES
    and account_id:match(ACCOUNT_ID_PATTERN) ~= nil
end

local function normalize_count(raw)
  if raw == nil then
    return 0
  end
  if type(raw) ~= "number" then
    return nil
  end
  local integer = math.tointeger(raw)
  if integer == nil or integer < 0 or integer > MAX_SCORE then
    return nil
  end
  return integer
end

local function new_default_levels()
  local levels = {}
  for i = 1, #UPGRADE_LIMITS do
    levels[UPGRADE_LIMITS[i].key] = 0
  end
  return levels
end

local function new_default_record()
  return {
    schema_version = SCHEMA_VERSION,
    revision = 0,
    gold_beans = 0,
    paradise_coins = 0,
    lifetime_kill_count = 0,
    lifetime_revive_count = 0,
    permanent_levels = new_default_levels(),
    processed_requests = {},
    processed_request_order = {},
    processed_leaderboard_deltas = {},
    processed_leaderboard_delta_order = {},
  }
end

local function new_board_meta()
  return {
    data_version = 0,
    processed_delta_ids = {},
    processed_delta_order = {},
  }
end

local function new_leaderboard_meta()
  return {
    schema_version = LEADERBOARD_META_SCHEMA_VERSION,
    boards = {
      [Protocol.LEADERBOARD_BOARDS.KILLS] = new_board_meta(),
      [Protocol.LEADERBOARD_BOARDS.REVIVES] = new_board_meta(),
    },
  }
end

local function normalize_levels(raw)
  if raw == nil then
    return new_default_levels()
  end
  if type(raw) ~= "table" then
    return nil
  end
  local levels = new_default_levels()
  for i = 1, #UPGRADE_LIMITS do
    local item = UPGRADE_LIMITS[i]
    local value = raw[item.key]
    if value ~= nil then
      if type(value) ~= "number" then
        return nil
      end
      local integer = math.tointeger(value)
      if integer == nil or integer < 0 or integer > item.max then
        return nil
      end
      levels[item.key] = integer
    end
  end
  return levels
end

local function normalize_board_meta(raw)
  if raw == nil then
    return new_board_meta(), nil
  end
  if type(raw) ~= "table" then
    return nil, "invalid_leaderboard_meta:board"
  end
  local data_version = normalize_count(raw.data_version)
  if data_version == nil then
    return nil, "invalid_leaderboard_meta:data_version"
  end
  local board = new_board_meta()
  board.data_version = data_version
  if raw.processed_delta_ids ~= nil then
    if type(raw.processed_delta_ids) ~= "table" then
      return nil, "invalid_leaderboard_meta:processed_delta_ids"
    end
    board.processed_delta_ids = deep_copy(raw.processed_delta_ids)
  end
  if raw.processed_delta_order ~= nil then
    if type(raw.processed_delta_order) ~= "table" then
      return nil, "invalid_leaderboard_meta:processed_delta_order"
    end
    board.processed_delta_order = deep_copy(raw.processed_delta_order)
  end
  return board, nil
end

local function normalize_leaderboard_meta(raw)
  if raw == nil then
    return new_leaderboard_meta(), nil
  end
  if type(raw) ~= "table" then
    return nil, "corrupted_leaderboard_meta"
  end
  local version = raw.schema_version
  if version ~= nil
    and (math.type(version) ~= "integer"
      or version < 1
      or version > LEADERBOARD_META_SCHEMA_VERSION)
  then
    return nil, "unsupported_leaderboard_meta_schema_version"
  end
  if raw.boards ~= nil and type(raw.boards) ~= "table" then
    return nil, "invalid_leaderboard_meta:boards"
  end
  local meta = new_leaderboard_meta()
  if raw.boards ~= nil then
    for board_name in pairs(raw.boards) do
      if LEADERBOARD_FIELD_BY_BOARD[board_name] == nil then
        return nil, "invalid_leaderboard_meta:unknown_board"
      end
    end
    for i = 1, #LEADERBOARD_BOARDS do
      local board_name = LEADERBOARD_BOARDS[i]
      local board, board_err = normalize_board_meta(raw.boards[board_name])
      if board == nil then
        return nil, board_err
      end
      meta.boards[board_name] = board
    end
  end
  return meta, nil
end

-- 归一化与版本校验：未知高版本或损坏记录一律拒载，避免用空数据覆盖已有进度。
local function normalize_record(raw)
  if type(raw) ~= "table" then
    return nil, "corrupted_record"
  end
  local version = raw.schema_version
  -- 无版本号旧记录仅允许按 v1 兼容迁移，高版本或非法类型一律拒载。
  if version ~= nil and (math.type(version) ~= "integer" or version < 1 or version > SCHEMA_VERSION) then
    return nil, "unsupported_schema_version"
  end

  local record = new_default_record()
  record.schema_version = SCHEMA_VERSION
  local revision = raw.revision
  if revision ~= nil then
    if math.type(revision) ~= "integer" or revision < 0 then
      return nil, "invalid_field:revision"
    end
    record.revision = revision
  end
  for i = 1, #COUNT_FIELDS do
    local field = COUNT_FIELDS[i]
    local normalized = normalize_count(raw[field])
    if normalized == nil then
      return nil, "invalid_field:" .. field
    end
    record[field] = normalized
  end
  local levels = normalize_levels(raw.permanent_levels)
  if levels == nil then
    return nil, "invalid_field:permanent_levels"
  end
  record.permanent_levels = levels

  if raw.processed_requests ~= nil then
    if type(raw.processed_requests) ~= "table" then
      return nil, "invalid_field:processed_requests"
    end
    record.processed_requests = deep_copy(raw.processed_requests)
  end
  if raw.processed_request_order ~= nil then
    if type(raw.processed_request_order) ~= "table" then
      return nil, "invalid_field:processed_request_order"
    end
    record.processed_request_order = deep_copy(raw.processed_request_order)
  end
  if raw.processed_leaderboard_deltas ~= nil then
    if type(raw.processed_leaderboard_deltas) ~= "table" then
      return nil, "invalid_field:processed_leaderboard_deltas"
    end
    record.processed_leaderboard_deltas = deep_copy(raw.processed_leaderboard_deltas)
  end
  if raw.processed_leaderboard_delta_order ~= nil then
    if type(raw.processed_leaderboard_delta_order) ~= "table" then
      return nil, "invalid_field:processed_leaderboard_delta_order"
    end
    record.processed_leaderboard_delta_order = deep_copy(raw.processed_leaderboard_delta_order)
  end
  return record, nil
end

local function to_account_context(record)
  if record == nil then
    return nil
  end
  local levels = record.permanent_levels or new_default_levels()
  return {
    gold_beans = record.gold_beans,
    paradise_coins = record.paradise_coins,
    lifetime_revive_count = record.lifetime_revive_count,
    permanent_levels = {
      SNAKE_BODY = levels.SNAKE_BODY or 0,
      SPEED = levels.SPEED or 0,
      SIZE = levels.SIZE or 0,
      MAGNET = levels.MAGNET or 0,
      REVIVE_TIME_CARD = levels.REVIVE_TIME_CARD or 0,
    },
  }
end

local function clamp_tracked_entries(items, order, max_entries)
  while #order > max_entries do
    local oldest = table.remove(order, 1)
    if oldest ~= nil then
      items[oldest] = nil
    end
  end
end

---@class SnakePersistence
---@field _account_store table?
---@field _kills_store table?
---@field _revives_store table?
---@field _max_retries integer
---@field _max_errors integer
---@field _max_processed_requests integer
---@field _leaderboard_meta table?
---@field _pending_leaderboard_deltas table<string, SnakePendingLeaderboardDelta>
---@field _records table<string, table>
---@field _record_orders table<string, integer>
---@field _next_record_order integer
---@field _loads table<string, SnakeAccountLoad>
---@field _is_session_alive (fun(): boolean)?
---@field _statuses table<string, SpokeState>
---@field _errors table[]
local Persistence = {
  SCHEMA_VERSION = SCHEMA_VERSION,
  STATUS = STATUS,
}
Persistence.__index = Persistence

---@class SnakeAccountLoad
---@field account_id string
---@field status SpokeState
---@field previous_status string
---@field order integer
---@field is_current fun(): boolean

---@class SnakePendingLeaderboardDelta
---@field board string
---@field account_id string
---@field delta integer
---@field delta_id string
---@field source_committed boolean?
---@field initial_owner (fun(): boolean)?
---@field queued boolean?
---@field in_flight_owner (fun(): boolean)?

---@param options table?
---@return SnakePersistence
function Persistence.new(options)
  options = options or {}
  local max_retries = options.max_retries
  if math.type(max_retries) ~= "integer" or max_retries < 0 then
    max_retries = DEFAULT_MAX_RETRIES
  end
  local max_errors = options.max_errors
  if math.type(max_errors) ~= "integer" or max_errors < 1 then
    max_errors = DEFAULT_MAX_ERRORS
  end
  local max_processed_requests = options.max_processed_requests
  if math.type(max_processed_requests) ~= "integer" or max_processed_requests < 1 then
    max_processed_requests = DEFAULT_MAX_PROCESSED_REQUESTS
  end
  return setmetatable({
    _account_store = options.account_store,
    _kills_store = options.kills_store,
    _revives_store = options.revives_store,
    _max_retries = max_retries,
    _max_errors = max_errors,
    _max_processed_requests = max_processed_requests,
    _auto_delta_seq = 0,
    _pending_leaderboard_deltas = {},
    _leaderboard_meta = nil,
    _records = {},
    _record_orders = {},
    _next_record_order = 0,
    _loads = {},
    _is_session_alive = options.is_session_alive,
    _statuses = {},
    _errors = {},
  }, Persistence)
end

local function error_text(err)
  local ok, message = pcall(tostring, err)
  return ok and message or "storage_error"
end

function Persistence:_record_error(op, account_id, key, attempt, max_attempts, err)
  local entry = {
    op = op,
    account_id = account_id,
    key = key,
    attempt = attempt,
    max_attempts = max_attempts,
    error = error_text(err),
  }
  self._errors[#self._errors + 1] = entry
  while #self._errors > self._max_errors do
    table.remove(self._errors, 1)
  end
end

function Persistence:record_leaderboard_dispatch_error(account_id, delta_id, err)
  self:_record_error("leaderboard_spawn", account_id, delta_id, 1, 1, err)
end

function Persistence:_is_current(is_current)
  return (self._is_session_alive == nil or self._is_session_alive())
    and (is_current == nil or is_current())
end

function Persistence:_with_retry(op, account_id, key, fn, is_current)
  if not self:_is_current(is_current) then
    return false, nil, "stale_task"
  end
  local max_attempts = self._max_retries + 1
  local last_err = nil
  for attempt = 1, max_attempts do
    local called, ok, value, err = pcall(fn)
    if not self:_is_current(is_current) then
      return false, nil, "stale_task"
    end
    if called and ok then
      return true, value, nil
    end
    last_err = error_text((called and err or ok) or "storage_error")
    self:_record_error(op, account_id, key, attempt, max_attempts, last_err)
  end
  return false, nil, last_err
end

---@param account_id string
---@return string
function Persistence:get_status(account_id)
  local status = self._statuses[account_id]
  return status ~= nil and status:now() or STATUS.UNLOADED
end

---@param account_id string
---@return table?
function Persistence:get_account_context(account_id)
  local record = self._records[account_id]
  local context = to_account_context(record)
  if context == nil then
    return nil
  end
  for _, entry in pairs(self._pending_leaderboard_deltas) do
    if entry.account_id == account_id and record.processed_leaderboard_deltas[entry.delta_id] == nil
      and (entry.initial_owner == nil or entry.initial_owner())
      and (entry.in_flight_owner == nil or entry.in_flight_owner()) then
      if entry.board == Protocol.LEADERBOARD_BOARDS.REVIVES then
        local next_count = context.lifetime_revive_count + entry.delta
        context.lifetime_revive_count = next_count < MAX_SCORE and next_count or MAX_SCORE
      end
    end
  end
  return context
end

---@param account_id string
---@param request_id string
---@return table?
function Persistence:get_receipt(account_id, request_id)
  local record = self._records[account_id]
  if record == nil or record.processed_requests == nil then
    return nil
  end
  return deep_copy(record.processed_requests[request_id])
end

---@return table[]
function Persistence:get_errors()
  return deep_copy(self._errors)
end

function Persistence:_next_order()
  self._next_record_order = self._next_record_order + 1
  return self._next_record_order
end

-- 档案版本按真源提交增长。同版本的读写响应按请求顺序安装，兼容无版本的存档与外部刷新。
function Persistence:_install_record(account_id, record, order)
  local current = self._records[account_id]
  if current == nil or record.revision > current.revision
    or (record.revision == current.revision and order >= self._record_orders[account_id]) then
    self._records[account_id] = record
    self._record_orders[account_id] = order
  end
  return self._records[account_id]
end

---@param account_id string
---@param is_current? fun(): boolean
---@return SnakeAccountLoad?, string?
function Persistence:begin_load(account_id, is_current)
  if not self:_is_current(is_current) then
    return nil, "stale_task"
  end
  if not valid_account_id(account_id) then
    return nil, "invalid_account_id"
  end
  local status = self._statuses[account_id]
  if status == nil then
    status = Spoke.State.new("AccountLoadStatus", STATUS.UNLOADED)
    self._statuses[account_id] = status
  end
  local previous = self._loads[account_id]
  ---@type SnakeAccountLoad
  local load = {
    account_id = account_id,
    status = status,
    previous_status = previous ~= nil and previous.previous_status or status:now(),
    order = self:_next_order(),
    is_current = function()
      return self:_is_current(is_current)
    end,
  }
  self._loads[account_id] = load
  status:set(STATUS.LOADING)
  return load, nil
end

---@param load SnakeAccountLoad
function Persistence:_owns_load(load)
  return self._loads[load.account_id] == load and load.is_current()
end

---@param load SnakeAccountLoad
---@return boolean, any, string?
function Persistence:read_load(load)
  if not self:_owns_load(load) then
    return false, nil, "stale_task"
  end
  local account_id = load.account_id
  local store = self._account_store
  if store == nil or store.get_async == nil then
    self:_record_error("get_async", account_id, account_id, 1, 1, "account_store_unavailable")
    return false, nil, "account_store_unavailable"
  end
  return self:_with_retry("get_async", account_id, account_id, function()
    return store.get_async(account_id)
  end, function()
    return self:_owns_load(load)
  end)
end

---@param load SnakeAccountLoad
---@param ok boolean
---@param raw any
---@param err string?
---@return boolean, table?, string?
function Persistence:finish_load(load, ok, raw, err)
  if not self:_owns_load(load) then
    return false, nil, "stale_task"
  end
  local account_id = load.account_id
  self._loads[account_id] = nil
  if not ok then
    load.status:set(STATUS.LOAD_FAILED)
    return false, nil, err
  end
  local record
  if raw == nil then
    record = new_default_record()
  else
    local called, normalized, norm_err = pcall(normalize_record, raw)
    if not called or normalized == nil then
      local reason = called and norm_err or error_text(normalized)
      load.status:set(STATUS.LOAD_FAILED)
      self:_record_error("normalize_record", account_id, account_id, 1, 1, reason)
      return false, nil, reason
    end
    record = normalized
  end
  record = self:_install_record(account_id, record, load.order)
  load.status:set(STATUS.LOADED)
  return true, deep_copy(record), nil
end

-- 缺键时载入默认档，不主动写回。
---@param account_id string
---@param is_current? fun(): boolean
---@return boolean, table?, string?
function Persistence:load_account(account_id, is_current)
  local load, err = self:begin_load(account_id, is_current)
  if load == nil then
    return false, nil, err
  end
  return self:finish_load(load, self:read_load(load))
end

function Persistence:cancel_load(account_id)
  local load = self._loads[account_id]
  if load ~= nil then
    self._loads[account_id] = nil
    load.status:set(load.previous_status)
  end
end

-- 原子更新账号存档：仅允许已加载账号写回；transform 须无副作用以兼容冲突重入。
---@param account_id string
---@param transform_fn fun(record: table, key_info: any): table?
---@param is_current? fun(): boolean
---@return boolean, table?, string?, boolean?, string? source_status
function Persistence:update_account(account_id, transform_fn, is_current)
  if not self:_is_current(is_current) then
    return false, nil, "stale_task", false
  end
  if not valid_account_id(account_id) then
    return false, nil, "invalid_account_id", false
  end
  if self:get_status(account_id) ~= STATUS.LOADED then
    self:_record_error("update_account", account_id, account_id, 1, 1, "account_not_loaded")
    return false, nil, "account_not_loaded", false
  end
  local store = self._account_store
  if store == nil or store.update_async == nil then
    self:_record_error("update_async", account_id, account_id, 1, 1, "account_store_unavailable")
    return false, nil, "account_store_unavailable", false
  end
  if type(transform_fn) ~= "function" then
    return false, nil, "invalid_transform", false
  end

  local order = self:_next_order()
  local proposed = false
  local source_status = "not_submitted"
  ---@type table?
  local last_seen = nil
  ---@type boolean
  local did_abort = false
  ---@type string?
  local transform_err = nil
  local max_processed_requests = self._max_processed_requests

  local function wrapped_transform(current_raw, key_info)
    -- UpdateAsync 冲突重试会重入 transform，每轮必须重置状态。
    last_seen = nil
    proposed = false
    did_abort = false
    transform_err = nil
    if not self:_is_current(is_current) then
      return nil
    end

    local base_record
    if current_raw == nil then
      base_record = new_default_record()
    else
      local normalized, norm_err = normalize_record(current_raw)
      if normalized == nil then
        transform_err = norm_err
        did_abort = true
        return nil
      end
      base_record = normalized
    end
    last_seen = deep_copy(base_record)

    local next_raw = transform_fn(deep_copy(base_record), key_info)
    if next_raw == nil then
      did_abort = true
      return nil
    end
    local validated, validate_err = normalize_record(next_raw)
    if validated == nil then
      transform_err = validate_err
      did_abort = true
      return nil
    end
    clamp_tracked_entries(
      validated.processed_requests,
      validated.processed_request_order,
      max_processed_requests
    )
    clamp_tracked_entries(
      validated.processed_leaderboard_deltas,
      validated.processed_leaderboard_delta_order,
      max_processed_requests
    )
    if base_record.revision == math.maxinteger then
      transform_err = "account_revision_exhausted"
      did_abort = true
      return nil
    end
    validated.revision = base_record.revision + 1
    proposed = true
    return validated
  end

  local ok, result, err = self:_with_retry("update_async", account_id, account_id, function()
    proposed = false
    local called, wrote, value, write_err = pcall(store.update_async, account_id, wrapped_transform)
    if called and wrote and proposed and value ~= nil then
      source_status = "committed"
    elseif proposed then
      source_status = "uncertain"
    end
    if not called then
      error(wrote, 0)
    end
    return wrote, value, write_err
  end, is_current)
  if not ok then
    return false, nil, err, false, source_status
  end
  if transform_err ~= nil then
    self:_record_error("update_transform", account_id, account_id, 1, 1, transform_err)
    return false, nil, transform_err, true, source_status
  end
  if did_abort or result == nil then
    if last_seen ~= nil then
      self:_install_record(account_id, last_seen, order)
    end
    return true, deep_copy(self._records[account_id]), nil, true, source_status
  end
  local normalized, norm_err = normalize_record(result)
  if normalized == nil then
    self:_record_error("normalize_result", account_id, account_id, 1, 1, norm_err)
    return false, nil, norm_err, false, source_status
  end
  return true, deep_copy(self:_install_record(account_id, normalized, order)), nil, false, source_status
end

function Persistence:_leaderboard_store(board)
  if board == Protocol.LEADERBOARD_BOARDS.KILLS then
    return self._kills_store
  elseif board == Protocol.LEADERBOARD_BOARDS.REVIVES then
    return self._revives_store
  end
  return nil
end

function Persistence:_read_leaderboard_meta(allow_missing_store, is_current)
  local store = self._account_store
  if store == nil or store.get_async == nil then
    if allow_missing_store then
      return true, deep_copy(self._leaderboard_meta or new_leaderboard_meta()), nil
    end
    self:_record_error(
      "get_leaderboard_meta",
      nil,
      LEADERBOARD_META_KEY,
      1,
      1,
      "account_store_unavailable"
    )
    return false, nil, "account_store_unavailable"
  end
  local ok, raw, err = self:_with_retry(
    "get_leaderboard_meta",
    nil,
    LEADERBOARD_META_KEY,
    function()
      return store.get_async(LEADERBOARD_META_KEY)
    end,
    is_current
  )
  if not ok then
    return false, nil, err
  end
  local meta, norm_err = normalize_leaderboard_meta(raw)
  if meta == nil then
    self:_record_error(
      "normalize_leaderboard_meta",
      nil,
      LEADERBOARD_META_KEY,
      1,
      1,
      norm_err
    )
    return false, nil, norm_err
  end
  self._leaderboard_meta = meta
  return true, deep_copy(meta), nil
end

function Persistence:_update_leaderboard_meta(board, delta_id, is_current)
  local store = self._account_store
  if store == nil or store.update_async == nil then
    self:_record_error(
      "update_leaderboard_meta",
      nil,
      LEADERBOARD_META_KEY,
      1,
      1,
      "account_store_unavailable"
    )
    return false, "account_store_unavailable"
  end
  local transform_err = nil
  local observed = nil
  local max_processed = self._max_processed_requests
  local function transform(current_raw)
    transform_err = nil
    observed = nil
    if not self:_is_current(is_current) then
      return nil
    end
    local meta, norm_err = normalize_leaderboard_meta(current_raw)
    if meta == nil then
      transform_err = norm_err
      return nil
    end
    observed = deep_copy(meta)
    local board_meta = meta.boards[board]
    if board_meta.processed_delta_ids[delta_id] then
      return nil
    end
    if board_meta.data_version < MAX_SCORE then
      board_meta.data_version = board_meta.data_version + 1
    end
    board_meta.processed_delta_ids[delta_id] = true
    board_meta.processed_delta_order[#board_meta.processed_delta_order + 1] = delta_id
    clamp_tracked_entries(
      board_meta.processed_delta_ids,
      board_meta.processed_delta_order,
      max_processed
    )
    return meta
  end
  local ok, result, err = self:_with_retry(
    "update_leaderboard_meta",
    nil,
    LEADERBOARD_META_KEY,
    function()
      return store.update_async(LEADERBOARD_META_KEY, transform)
    end,
    is_current
  )
  if not ok then
    return false, err
  end
  if transform_err ~= nil then
    self:_record_error(
      "update_leaderboard_meta_transform",
      nil,
      LEADERBOARD_META_KEY,
      1,
      1,
      transform_err
    )
    return false, transform_err
  end
  local meta
  if result == nil then
    meta = observed
  else
    local norm_err
    meta, norm_err = normalize_leaderboard_meta(result)
    if meta == nil then
      self:_record_error(
        "normalize_leaderboard_meta_result",
        nil,
        LEADERBOARD_META_KEY,
        1,
        1,
        norm_err
      )
      return false, norm_err
    end
  end
  if meta == nil then
    self:_record_error(
      "update_leaderboard_meta",
      nil,
      LEADERBOARD_META_KEY,
      1,
      1,
      "missing_meta_result"
    )
    return false, "missing_meta_result"
  end
  self._leaderboard_meta = meta
  return true, nil
end

---@param board string
---@param account_id string
---@param integer_value integer
---@param is_current? fun(): boolean
---@return boolean, string?
function Persistence:set_leaderboard_value(board, account_id, integer_value, is_current)
  if not valid_account_id(account_id) then
    return false, "invalid_account_id"
  end
  if self:get_status(account_id) ~= STATUS.LOADED then
    self:_record_error("set_leaderboard", account_id, account_id, 1, 1, "account_not_loaded")
    return false, "account_not_loaded"
  end
  if math.type(integer_value) ~= "integer" or integer_value < 0 or integer_value > MAX_SCORE then
    return false, "invalid_leaderboard_value"
  end
  if LEADERBOARD_FIELD_BY_BOARD[board] == nil then
    return false, "unknown_leaderboard"
  end
  local store = self:_leaderboard_store(board)
  if store == nil or store.set_async == nil then
    self:_record_error("ordered_set_async", account_id, account_id, 1, 1, "ordered_store_unavailable")
    return false, "ordered_store_unavailable"
  end
  local ok, _, err = self:_with_retry("ordered_set_async", account_id, account_id, function()
    return store.set_async(account_id, integer_value)
  end, is_current)
  if not ok then
    return false, err
  end
  return true, nil
end

function Persistence:_clear_pending_leaderboard_delta(account_id, delta_id)
  self._pending_leaderboard_deltas[pending_leaderboard_key(account_id, delta_id)] = nil
end

---@param account_id string
function Persistence:take_waiting_leaderboard_deltas(account_id)
  ---@type SnakePendingLeaderboardDelta[]
  local waiting = {}
  for _, entry in pairs(self._pending_leaderboard_deltas) do
    if entry.account_id == account_id and entry.initial_owner ~= nil and not entry.queued then
      entry.queued = true
      waiting[#waiting + 1] = entry
    end
  end
  table.sort(waiting, function(left, right) return left.delta_id < right.delta_id end)
  return waiting
end

function Persistence:discard_waiting_leaderboard_deltas(account_id)
  local load_failed = self:get_status(account_id) == STATUS.LOAD_FAILED
  for key, entry in pairs(self._pending_leaderboard_deltas) do
    if entry.account_id == account_id and entry.initial_owner ~= nil and (load_failed or not entry.initial_owner()) then
      self._pending_leaderboard_deltas[key] = nil
    end
  end
end

---@param account_guard? fun(account_id: string): fun(): boolean
function Persistence:retry_pending_leaderboards(account_guard)
  local changed_boards = {}
  ---@type string[]
  local keys = {}
  for key in pairs(self._pending_leaderboard_deltas) do
    keys[#keys + 1] = key
  end
  table.sort(keys)
  for i = 1, #keys do
    local key_name = keys[i]
    ---@type SnakePendingLeaderboardDelta?
    local entry = self._pending_leaderboard_deltas[key_name]
    if entry ~= nil and not entry.queued then
      local current = account_guard and account_guard(entry.account_id) or nil
      local ok, _, err = self:write_pending_leaderboard_delta(entry, current)
      if not ok and err ~= "account_loading" then
        return false, err, changed_boards
      end
      if ok then
        changed_boards[#changed_boards + 1] = entry.board
      end
    end
  end
  return true, nil, changed_boards
end

---@param board string
---@param account_id string
---@param delta integer
---@param delta_id string?
---@param is_current? fun(): boolean
---@return SnakePendingLeaderboardDelta?, string?, boolean?
function Persistence:stage_leaderboard_delta(board, account_id, delta, delta_id, is_current)
  if not self:_is_current(is_current) then
    return nil, "stale_task"
  end
  if math.type(delta) ~= "integer" or delta < 1 or delta > MAX_SCORE then
    return nil, "invalid_delta"
  end
  if LEADERBOARD_FIELD_BY_BOARD[board] == nil then
    return nil, "unknown_leaderboard"
  end
  if not valid_account_id(account_id) then
    return nil, "invalid_account_id"
  end
  local stable_id = delta_id
  if stable_id == nil then
    self._auto_delta_seq = self._auto_delta_seq + 1
    stable_id = "auto:" .. tostring(self._auto_delta_seq)
  elseif not valid_delta_id(stable_id) then
    return nil, "invalid_delta_id"
  end

  local key = pending_leaderboard_key(account_id, stable_id)
  local existing = self._pending_leaderboard_deltas[key]
  if existing ~= nil then
    if existing.board ~= board or existing.delta ~= delta then
      return nil, "delta_id_conflict"
    end
    return existing, nil, false
  end
  ---@type SnakePendingLeaderboardDelta
  local entry = { board = board, account_id = account_id, delta = delta, delta_id = stable_id }
  self._pending_leaderboard_deltas[key] = entry
  return entry, nil, true
end

---@param entry SnakePendingLeaderboardDelta
---@param is_current? fun(): boolean
---@return boolean, integer?, string?
function Persistence:write_pending_leaderboard_delta(entry, is_current)
  local board, account_id, delta, delta_id = entry.board, entry.account_id, entry.delta, entry.delta_id
  if self._pending_leaderboard_deltas[pending_leaderboard_key(account_id, delta_id)] ~= entry then
    return false, nil, "stale_task"
  end
  entry.queued = false
  local initial_owner = entry.initial_owner
  is_current = initial_owner or is_current
  if not self:_is_current(is_current) then
    if initial_owner ~= nil then
      self:_clear_pending_leaderboard_delta(account_id, delta_id)
    end
    return false, nil, "stale_task"
  end
  local status = self:get_status(account_id)
  if status == STATUS.LOADING then
    return false, nil, "account_loading"
  end
  if initial_owner ~= nil and status ~= STATUS.LOADED then
    self:_clear_pending_leaderboard_delta(account_id, delta_id)
    return false, nil, "account_not_loaded"
  end
  local field = LEADERBOARD_FIELD_BY_BOARD[board]
  entry.initial_owner = nil
  entry.in_flight_owner = is_current
  ---@type { total: integer, duplicate: boolean, conflict: boolean? }?
  local outcome = nil
  local ok, updated, err, _, source_status = self:update_account(account_id, function(record)
    outcome = nil
    local existing = record.processed_leaderboard_deltas[delta_id]
    if existing ~= nil then
      if type(existing) ~= "table"
        or existing.board ~= board
        or existing.delta ~= delta
      then
        outcome = { total = record[field], duplicate = false, conflict = true }
        return nil
      end
      outcome = { total = record[field], duplicate = true }
      return nil
    end
    if entry.source_committed then
      outcome = { total = record[field], duplicate = true }
      return nil
    end
    local next_value = record[field] + delta
    if next_value > MAX_SCORE then
      next_value = MAX_SCORE
    end
    record[field] = next_value
    record.processed_leaderboard_deltas[delta_id] = {
      board = board,
      delta = delta,
      value = next_value,
    }
    record.processed_leaderboard_delta_order[#record.processed_leaderboard_delta_order + 1] = delta_id
    outcome = { total = next_value, duplicate = false }
    return record
  end, is_current)
  if source_status == "committed" or (outcome ~= nil and outcome.duplicate) then
    entry.source_committed = true
  end
  if not self:_is_current(is_current) then
    entry.in_flight_owner = nil
    if initial_owner ~= nil and not entry.source_committed and source_status ~= "uncertain" then
      self:_clear_pending_leaderboard_delta(account_id, delta_id)
    end
    return false, nil, "stale_task"
  end
  if not ok or updated == nil or outcome == nil
    or (not outcome.conflict and not entry.source_committed) then
    entry.in_flight_owner = nil
    return false, nil, err or "leaderboard_source_unconfirmed"
  end
  local total = math.max(outcome.total, updated[field])
  if outcome.conflict then
    self:_clear_pending_leaderboard_delta(account_id, delta_id)
    return false, total, "delta_id_conflict"
  end
  local projection_ok, projection_err = self:set_leaderboard_value(
    board,
    account_id,
    total,
    is_current
  )
  if not projection_ok then
    entry.in_flight_owner = nil
    return false, total, projection_err
  end
  local version_ok, version_err = self:_update_leaderboard_meta(board, delta_id, is_current)
  if not version_ok then
    entry.in_flight_owner = nil
    return false, total, version_err
  end
  self:_clear_pending_leaderboard_delta(account_id, delta_id)
  return true, total, nil
end

-- 先以账号 DataStore 为真源累加计数，再把最新整数投影写入 OrderedDataStore（非跨库原子）。
function Persistence:record_leaderboard_delta(board, account_id, delta, delta_id, is_current)
  local entry, err, created = self:stage_leaderboard_delta(board, account_id, delta, delta_id, is_current)
  if entry == nil then
    return false, nil, err
  end
  if created then
    entry.initial_owner = is_current
  end
  return self:write_pending_leaderboard_delta(entry, is_current)
end

---@param board string
---@param limit integer?
---@param is_current? fun(): boolean
---@return boolean, table?, string?
function Persistence:read_leaderboard(board, limit, is_current)
  if LEADERBOARD_FIELD_BY_BOARD[board] == nil then
    return false, nil, "unknown_leaderboard"
  end
  if limit == nil then
    limit = MAX_LEADERBOARD_ENTRIES
  elseif math.type(limit) ~= "integer" or limit < 1 then
    return false, nil, "invalid_leaderboard_limit"
  elseif limit > MAX_LEADERBOARD_ENTRIES then
    limit = MAX_LEADERBOARD_ENTRIES
  end
  local store = self:_leaderboard_store(board)
  if store == nil or store.list_async == nil then
    self:_record_error(
      "ordered_get_sorted",
      nil,
      board,
      1,
      1,
      "ordered_store_read_unavailable"
    )
    return false, nil, "ordered_store_read_unavailable"
  end
  local meta_ok, meta, meta_err = self:_read_leaderboard_meta(true, is_current)
  if not meta_ok then
    return false, nil, meta_err
  end
  local entries = {}
  local read_ok, complete, read_err = self:_with_retry(
    "ordered_get_sorted",
    nil,
    board,
    function()
      entries = {}
      local boundary_value
      return store.list_async(ORDERED_STORE_PAGE_SIZE, ORDERED_STORE_MAX_PAGES, function(account_id, value)
        if math.type(value) ~= "integer" then
          return false
        end
        if boundary_value ~= nil and value < boundary_value then
          return true
        end
        if valid_account_id(account_id) and value >= 0 and value <= MAX_SCORE then
          entries[#entries + 1] = { account_id = account_id, value = value }
          if #entries == limit then
            boundary_value = value
          end
        end
        return false
      end, is_current)
    end,
    is_current
  )
  if not read_ok then
    return false, nil, read_err
  end
  if not complete then
    self:_record_error("ordered_get_sorted", nil, board, 1, 1, "ordered_page_limit_exceeded")
    return false, nil, "ordered_page_limit_exceeded"
  end
  -- 真实 OrderedDataStore 不保证同分稳定顺序，必须在应用层按数值降序、账号 ID 升序重排。
  table.sort(entries, function(left, right)
    if left.value ~= right.value then
      return left.value > right.value
    end
    return left.account_id < right.account_id
  end)
  for i = #entries, limit + 1, -1 do
    entries[i] = nil
  end
  for i = 1, #entries do
    entries[i].rank = i
  end
  return true, {
    board = board,
    data_version = meta.boards[board].data_version,
    entries = entries,
  }, nil
end

function Persistence:dispose()
  self._account_store = nil
  self._kills_store = nil
  self._revives_store = nil
  self._auto_delta_seq = 0
  self._pending_leaderboard_deltas = {}
  self._leaderboard_meta = nil
  self._records = {}
  self._record_orders = {}
  self._loads = {}
  self._statuses = {}
end

return Persistence
