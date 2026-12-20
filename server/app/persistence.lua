-- 宿主持久化编排：带 schema 版本号、有限重试、错误记录与加载失败写回阻断，零引擎全局。
local Kernel = require("common.kernel.api")
local Protocol = require("common.protocol.api").Protocol

local Config = Kernel.Config
local MAX_SCORE = Protocol.LIMITS.MAX_SCORE
local MAX_ACCOUNT_ID_BYTES = Protocol.LIMITS.MAX_ACCOUNT_ID_BYTES
local DEFAULT_MAX_RETRIES = 3
local DEFAULT_MAX_ERRORS = 100
local DEFAULT_MAX_PROCESSED_REQUESTS = Protocol.LIMITS.MAX_TRACKED_REQUESTS
local SCHEMA_VERSION = 1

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

local function clamp_processed_requests(record, max_entries)
  local order = record.processed_request_order
  local requests = record.processed_requests
  while #order > max_entries do
    local oldest = table.remove(order, 1)
    if oldest ~= nil then
      requests[oldest] = nil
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
---@field _backoff (fun(attempt: integer))?
---@field _records table<string, table>
---@field _statuses table<string, string>
---@field _errors table[]
local Persistence = {
  SCHEMA_VERSION = SCHEMA_VERSION,
  STATUS = STATUS,
  new_default_record = new_default_record,
  to_account_context = to_account_context,
}
Persistence.__index = Persistence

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
    _backoff = options.backoff,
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
    if attempt < max_attempts and self._backoff ~= nil then
      self._backoff(attempt)
    end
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
function Persistence:get_account(account_id)
  return deep_copy(self._records[account_id])
end

---@param account_id string
---@return table?
function Persistence:get_account_context(account_id)
  return to_account_context(self._records[account_id])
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
    clamp_processed_requests(validated, max_processed_requests)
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
  local store
  if board == Protocol.LEADERBOARD_BOARDS.KILLS then
    store = self._kills_store
  elseif board == Protocol.LEADERBOARD_BOARDS.REVIVES then
    store = self._revives_store
  else
    return false, "unknown_leaderboard"
  end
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

-- 先以账号 DataStore 为真源累加计数，再把最新整数投影写入 OrderedDataStore（非跨库原子）。
---@param board string
---@param account_id string
---@param delta integer
---@return boolean, integer?, string?
function Persistence:record_leaderboard_delta(board, account_id, delta)
  if math.type(delta) ~= "integer" or delta < 1 or delta > MAX_SCORE then
    return false, nil, "invalid_delta"
  end
  local field
  if board == Protocol.LEADERBOARD_BOARDS.KILLS then
    field = "lifetime_kill_count"
  elseif board == Protocol.LEADERBOARD_BOARDS.REVIVES then
    field = "lifetime_revive_count"
  else
    return false, nil, "unknown_leaderboard"
  end
  local ok, updated, err = self:update_account(account_id, function(record)
    local next_value = record[field] + delta
    if next_value > MAX_SCORE then
      next_value = MAX_SCORE
    end
    record[field] = next_value
    return record
  end)
  if not ok or updated == nil then
    return false, nil, err
  end
  local projection_ok, projection_err = self:set_leaderboard_value(
    board,
    account_id,
    updated[field]
  )
  if not projection_ok then
    return false, updated[field], projection_err
  end
  return true, updated[field], nil
end

function Persistence:dispose()
  self._account_store = nil
  self._kills_store = nil
  self._revives_store = nil
  self._backoff = nil
  self._records = {}
  self._statuses = {}
end

return Persistence
