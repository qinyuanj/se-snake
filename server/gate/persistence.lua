-- 宿主持久化编排：带 schema 版本号、有限重试、错误记录与加载失败写回阻断，零引擎全局。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol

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

local function valid_currency_spend(currency_field, currency_amount)
  return (currency_field == "gold_beans" or currency_field == "paradise_coins")
    and math.type(currency_amount) == "integer"
    and currency_amount >= 1
    and currency_amount <= MAX_SCORE
end

---@param value integer
---@param amount integer
---@return integer
local function subtract_floor_zero(value, amount)
  local next_value = value - amount
  if next_value < 0 then
    next_value = 0
  end
  return next_value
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
---@field _statuses table<string, string>
---@field _errors table[]
local Persistence = {
  SCHEMA_VERSION = SCHEMA_VERSION,
  STATUS = STATUS,
}
Persistence.__index = Persistence

---@class SnakePendingLeaderboardDelta
---@field board string?
---@field account_id string
---@field delta integer?
---@field delta_id string
---@field currency_only boolean?
---@field currency_field string?
---@field currency_amount integer?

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
    _statuses = {},
    _errors = {},
  }, Persistence)
end

function Persistence:_record_error(op, account_id, key, attempt, max_attempts, err)
  local entry = {
    op = op,
    account_id = account_id,
    key = key,
    attempt = attempt,
    max_attempts = max_attempts,
    error = tostring(err),
  }
  self._errors[#self._errors + 1] = entry
  while #self._errors > self._max_errors do
    table.remove(self._errors, 1)
  end
end

function Persistence:_with_retry(op, account_id, key, fn)
  local max_attempts = self._max_retries + 1
  local last_err = nil
  for attempt = 1, max_attempts do
    local ok, value, err = fn()
    if ok then
      return true, value, nil
    end
    last_err = err or "storage_error"
    self:_record_error(op, account_id, key, attempt, max_attempts, last_err)
  end
  return false, nil, tostring(last_err)
end

---@param account_id string
---@return string
function Persistence:get_status(account_id)
  return self._statuses[account_id] or STATUS.UNLOADED
end

---@param account_id string
---@return table?
function Persistence:get_account_context(account_id)
  local record = self._records[account_id]
  local context = to_account_context(record)
  if context == nil then
    return nil
  end
  -- 核心已扣费但写前失败的待决项尚未进入 record；重载后须补扣以免把旧余额退回核心。
  for _, entry in pairs(self._pending_leaderboard_deltas) do
    if entry.account_id == account_id and record.processed_leaderboard_deltas[entry.delta_id] == nil then
      if entry.currency_field == "gold_beans" and entry.currency_amount ~= nil then
        context.gold_beans = subtract_floor_zero(context.gold_beans, entry.currency_amount)
      elseif entry.currency_field == "paradise_coins" and entry.currency_amount ~= nil then
        context.paradise_coins = subtract_floor_zero(context.paradise_coins, entry.currency_amount)
      end
      if not entry.currency_only
        and entry.board == Protocol.LEADERBOARD_BOARDS.REVIVES
        and entry.delta ~= nil
      then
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

-- 加载账号存档：成功且 key 不存在时返回默认记录且不主动空写回；失败则置 load_failed 阻断后续写回。
---@param account_id string
---@return boolean, table?, string?
function Persistence:load_account(account_id)
  if not valid_account_id(account_id) then
    return false, nil, "invalid_account_id"
  end
  local store = self._account_store
  if store == nil or store.get_async == nil then
    self._statuses[account_id] = STATUS.LOAD_FAILED
    self:_record_error("get_async", account_id, account_id, 1, 1, "account_store_unavailable")
    return false, nil, "account_store_unavailable"
  end
  self._statuses[account_id] = STATUS.LOADING
  local ok, raw, err = self:_with_retry("get_async", account_id, account_id, function()
    return store.get_async(account_id)
  end)
  if not ok then
    self._statuses[account_id] = STATUS.LOAD_FAILED
    return false, nil, err
  end
  local record
  if raw == nil then
    record = new_default_record()
  else
    local normalized, norm_err = normalize_record(raw)
    if normalized == nil then
      self._statuses[account_id] = STATUS.LOAD_FAILED
      self:_record_error("normalize_record", account_id, account_id, 1, 1, norm_err)
      return false, nil, norm_err
    end
    record = normalized
  end
  self._records[account_id] = record
  self._statuses[account_id] = STATUS.LOADED
  return true, deep_copy(record), nil
end

-- 原子更新账号存档：仅允许已加载账号写回；transform 须无副作用以兼容冲突重入。
---@param account_id string
---@param transform_fn fun(record: table, key_info: any): table?
---@return boolean, table?, string?, boolean?
function Persistence:update_account(account_id, transform_fn)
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
    did_abort = false
    transform_err = nil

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
    return validated
  end

  local ok, result, err = self:_with_retry("update_async", account_id, account_id, function()
    return store.update_async(account_id, wrapped_transform)
  end)
  if not ok then
    return false, nil, err, false
  end
  if transform_err ~= nil then
    self:_record_error("update_transform", account_id, account_id, 1, 1, transform_err)
    return false, nil, transform_err, true
  end
  if did_abort or result == nil then
    if last_seen ~= nil then
      self._records[account_id] = last_seen
    end
    return true, deep_copy(self._records[account_id]), nil, true
  end
  local normalized, norm_err = normalize_record(result)
  if normalized == nil then
    self:_record_error("normalize_result", account_id, account_id, 1, 1, norm_err)
    return false, nil, norm_err, false
  end
  self._records[account_id] = normalized
  return true, deep_copy(normalized), nil, false
end

function Persistence:_leaderboard_store(board)
  if board == Protocol.LEADERBOARD_BOARDS.KILLS then
    return self._kills_store
  elseif board == Protocol.LEADERBOARD_BOARDS.REVIVES then
    return self._revives_store
  end
  return nil
end

function Persistence:_read_leaderboard_meta(allow_missing_store)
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
    end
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

function Persistence:_update_leaderboard_meta(board, delta_id)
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
    end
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
---@return boolean, string?
function Persistence:set_leaderboard_value(board, account_id, integer_value)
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
  end)
  if not ok then
    return false, err
  end
  return true, nil
end

function Persistence:_remember_pending_leaderboard_delta(
  board,
  account_id,
  delta,
  delta_id,
  currency_field,
  currency_amount
)
  local key = pending_leaderboard_key(account_id, delta_id)
  ---@type SnakePendingLeaderboardDelta?
  local entry = self._pending_leaderboard_deltas[key]
  if entry == nil then
    ---@type SnakePendingLeaderboardDelta
    entry = {
      board = board,
      account_id = account_id,
      delta = delta,
      delta_id = delta_id,
    }
    self._pending_leaderboard_deltas[key] = entry
  end
  entry.board = board
  entry.account_id = account_id
  entry.delta = delta
  entry.delta_id = delta_id
  entry.currency_only = nil
  entry.currency_field = currency_field
  entry.currency_amount = currency_amount
end

function Persistence:_clear_pending_leaderboard_delta(account_id, delta_id)
  self._pending_leaderboard_deltas[pending_leaderboard_key(account_id, delta_id)] = nil
end

function Persistence:retry_pending_leaderboards()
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
    if entry ~= nil then
      local ok, err
      if entry.currency_only == true and entry.currency_field ~= nil and entry.currency_amount ~= nil then
        ok, err = self:record_currency_spend(
          entry.account_id,
          entry.delta_id,
          entry.currency_field,
          entry.currency_amount
        )
      elseif entry.board ~= nil and entry.delta ~= nil then
        local delta_ok, _, delta_err = self:record_leaderboard_delta(
          entry.board,
          entry.account_id,
          entry.delta,
          entry.delta_id,
          entry.currency_field,
          entry.currency_amount
        )
        ok, err = delta_ok, delta_err
        if delta_ok then
          changed_boards[#changed_boards + 1] = entry.board
        end
      end
      if not ok then
        return false, err, changed_boards
      end
    end
  end
  return true, nil, changed_boards
end

-- 先以账号 DataStore 为真源累加计数并按需同事务扣减复活货币，再把最新整数投影写入 OrderedDataStore（非跨库原子）。
---@param board string
---@param account_id string
---@param delta integer
---@param delta_id string?
---@param currency_field string?
---@param currency_amount integer?
---@return boolean, integer?, string?
function Persistence:record_leaderboard_delta(
  board,
  account_id,
  delta,
  delta_id,
  currency_field,
  currency_amount
)
  if math.type(delta) ~= "integer" or delta < 1 or delta > MAX_SCORE then
    return false, nil, "invalid_delta"
  end
  if currency_field ~= nil or currency_amount ~= nil then
    if not valid_currency_spend(currency_field, currency_amount) then
      return false, nil, "invalid_currency_spend"
    end
  end
  local field = LEADERBOARD_FIELD_BY_BOARD[board]
  if field == nil then
    return false, nil, "unknown_leaderboard"
  end
  if not valid_account_id(account_id) then
    return false, nil, "invalid_account_id"
  end
  if delta_id == nil then
    self._auto_delta_seq = self._auto_delta_seq + 1
    delta_id = "auto:" .. tostring(self._auto_delta_seq)
  elseif not valid_delta_id(delta_id) then
    return false, nil, "invalid_delta_id"
  end

  self:_remember_pending_leaderboard_delta(
    board,
    account_id,
    delta,
    delta_id,
    currency_field,
    currency_amount
  )
  ---@type { total: integer, duplicate: boolean, conflict: boolean? }?
  local outcome = nil
  local ok, updated, err = self:update_account(account_id, function(record)
    outcome = nil
    local existing = record.processed_leaderboard_deltas[delta_id]
    if existing ~= nil then
      if type(existing) ~= "table"
        or existing.currency_only == true
        or existing.board ~= board
        or existing.delta ~= delta
        or existing.currency_field ~= currency_field
        or existing.currency_amount ~= currency_amount
      then
        outcome = { total = record[field], duplicate = false, conflict = true }
        return nil
      end
      outcome = { total = record[field], duplicate = true }
      return nil
    end
    local next_value = record[field] + delta
    if next_value > MAX_SCORE then
      next_value = MAX_SCORE
    end
    record[field] = next_value
    if currency_field ~= nil and currency_amount ~= nil then
      local next_balance = record[currency_field] - currency_amount
      if next_balance < 0 then
        next_balance = 0
      end
      record[currency_field] = next_balance
    end
    record.processed_leaderboard_deltas[delta_id] = {
      board = board,
      delta = delta,
      value = next_value,
      currency_field = currency_field,
      currency_amount = currency_amount,
    }
    record.processed_leaderboard_delta_order[#record.processed_leaderboard_delta_order + 1] = delta_id
    outcome = { total = next_value, duplicate = false }
    return record
  end)
  if not ok or updated == nil or outcome == nil then
    return false, nil, err
  end
  local total = outcome.total
  if outcome.conflict then
    self:_clear_pending_leaderboard_delta(account_id, delta_id)
    return false, total, "delta_id_conflict"
  end
  local projection_ok, projection_err = self:set_leaderboard_value(
    board,
    account_id,
    total
  )
  if not projection_ok then
    return false, total, projection_err
  end
  local version_ok, version_err = self:_update_leaderboard_meta(board, delta_id)
  if not version_ok then
    return false, total, version_err
  end
  self:_clear_pending_leaderboard_delta(account_id, delta_id)
  return true, total, nil
end

function Persistence:_remember_pending_currency_spend(account_id, spend_id, currency_field, currency_amount)
  local key = pending_leaderboard_key(account_id, spend_id)
  ---@type SnakePendingLeaderboardDelta?
  local entry = self._pending_leaderboard_deltas[key]
  if entry == nil then
    entry = {
      account_id = account_id,
      delta_id = spend_id,
    }
    self._pending_leaderboard_deltas[key] = entry
  end
  entry.board = nil
  entry.delta = nil
  entry.currency_only = true
  entry.currency_field = currency_field
  entry.currency_amount = currency_amount
end

-- 离场前已确认成功的付费复活只补扣货币：复用账号去重表幂等，不递增复活榜计数、不写 OrderedDataStore。
---@param account_id string
---@param spend_id string
---@param currency_field string
---@param currency_amount integer
---@return boolean, string?
function Persistence:record_currency_spend(account_id, spend_id, currency_field, currency_amount)
  if not valid_account_id(account_id) then
    return false, "invalid_account_id"
  end
  if not valid_delta_id(spend_id) then
    return false, "invalid_delta_id"
  end
  if not valid_currency_spend(currency_field, currency_amount) then
    return false, "invalid_currency_spend"
  end

  self:_remember_pending_currency_spend(account_id, spend_id, currency_field, currency_amount)
  ---@type { duplicate: boolean?, conflict: boolean? }?
  local outcome = nil
  local ok, _, err = self:update_account(account_id, function(record)
    outcome = nil
    local existing = record.processed_leaderboard_deltas[spend_id]
    if existing ~= nil then
      if type(existing) ~= "table"
        or existing.currency_only ~= true
        or existing.currency_field ~= currency_field
        or existing.currency_amount ~= currency_amount
      then
        outcome = { conflict = true }
        return nil
      end
      outcome = { duplicate = true }
      return nil
    end
    local next_balance = subtract_floor_zero(record[currency_field], currency_amount)
    record[currency_field] = next_balance
    record.processed_leaderboard_deltas[spend_id] = {
      currency_only = true,
      value = next_balance,
      currency_field = currency_field,
      currency_amount = currency_amount,
    }
    record.processed_leaderboard_delta_order[#record.processed_leaderboard_delta_order + 1] = spend_id
    outcome = { duplicate = false }
    return record
  end)
  if not ok or outcome == nil then
    return false, err
  end
  self:_clear_pending_leaderboard_delta(account_id, spend_id)
  if outcome.conflict then
    return false, "delta_id_conflict"
  end
  return true, nil
end

---@param board string
---@param limit integer?
---@return boolean, table?, string?
function Persistence:read_leaderboard(board, limit)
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
  local meta_ok, meta, meta_err = self:_read_leaderboard_meta(true)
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
      end)
    end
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
  self._statuses = {}
end

return Persistence
