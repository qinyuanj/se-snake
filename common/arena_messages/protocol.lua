-- 双端共享协议门面拥有者：汇总隔离常量副本、指令限频闸口、消息构造与编解码入口。
local codec = require("common.arena_messages.codec")
local definitions = require("common.arena_messages.definitions")
local wire = require("common.arena_messages.wire")

local RESERVED_KEYS = { version = true, channel = true, type = true, seq = true }
local LIMITS, VERDICTS = definitions.LIMITS, definitions.VERDICTS

-- 对外导出常量使用隔离副本，防止调用方修改污染协议内部真源。
---@generic T
---@param value T
---@return T
local function clone(value)
  if type(value) ~= "table" then return value end
  local out = {}
  for key, item in pairs(value) do out[key] = clone(item) end
  return out
end

-- 指令网关：按客户端维护指令限频、单调序号与请求 ID 幂等元数据。
local CommandGate = {}
CommandGate.__index = CommandGate

local function normalize_limits(overrides)
  local limits = {}
  for msg_type, limit in pairs(definitions.RATE_LIMITS) do limits[msg_type] = limit end
  if overrides ~= nil then
    for msg_type, ov in pairs(overrides) do
      local base = limits[msg_type]
      local cap = base and (ov.capacity or base.capacity)
      local refill = base and (ov.refill_ticks or base.refill_ticks)
      if base and wire.is_integer_in_range(cap, 1, LIMITS.MAX_SEQ)
        and wire.is_integer_in_range(refill, 1, LIMITS.MAX_SEQ)
      then
        limits[msg_type] = { capacity = cap, refill_ticks = refill }
      end
    end
  end
  return limits
end

function CommandGate.new(options)
  options = options or {}
  local max_tracked = wire.is_integer_in_range(options.max_tracked_requests, 1, LIMITS.MAX_SEQ)
    and options.max_tracked_requests or LIMITS.MAX_TRACKED_REQUESTS
  return setmetatable({
    _limits = normalize_limits(options.limits), _max_tracked_requests = max_tracked, _clients = {},
  }, CommandGate)
end

local function check_internal(self, client_id, message, tick)
  local valid_client = (type(client_id) == "string" and #client_id > 0) or math.type(client_id) == "integer"
  if not valid_client or not wire.is_integer_in_range(tick, 0, LIMITS.MAX_TICK)
    or type(message) ~= "table" or message.version ~= definitions.VERSION
  then
    return VERDICTS.INVALID_MESSAGE
  end
  local msg_type = message.type
  local def, limit = definitions.MESSAGE_DEFINITIONS[msg_type], self._limits[msg_type]
  if not def or def.channel ~= definitions.CHANNELS.COMMAND
    or not limit or not wire.is_integer_in_range(message.seq, 0, LIMITS.MAX_SEQ)
  then
    return VERDICTS.INVALID_MESSAGE
  end
  local request_id = def.requires_request_id and message.request_id or nil
  if def.requires_request_id
    and (type(request_id) ~= "string" or #request_id < 1 or #request_id > LIMITS.MAX_REQUEST_ID_BYTES)
  then
    return VERDICTS.INVALID_MESSAGE
  end

  local state = self._clients[client_id]
  if not state then
    state = { last_seq = nil, buckets = {}, seen = {}, order = {} }
    self._clients[client_id] = state
  end
  -- 幂等判断先于序号与限频：重复请求可安全重放首次结果，且不消耗新额度。
  if request_id ~= nil then
    local existing = state.seen[request_id]
    if existing then return existing.type ~= msg_type and VERDICTS.REQUEST_ID_CONFLICT or VERDICTS.DUPLICATE end
  end
  if state.last_seq ~= nil and message.seq <= state.last_seq then return VERDICTS.STALE_SEQUENCE end

  local bucket = state.buckets[msg_type]
  if not bucket then
    bucket = { tokens = limit.capacity, last_refill_tick = tick }
    state.buckets[msg_type] = bucket
  elseif tick > bucket.last_refill_tick then
    local gained = (tick - bucket.last_refill_tick) // limit.refill_ticks
    if gained > 0 then
      bucket.tokens = math.min(limit.capacity, bucket.tokens + gained)
      bucket.last_refill_tick = bucket.last_refill_tick + gained * limit.refill_ticks
    end
  end
  if bucket.tokens < 1 then
    return VERDICTS.RATE_LIMITED, math.max(1, limit.refill_ticks - (tick - bucket.last_refill_tick))
  end

  bucket.tokens, state.last_seq = bucket.tokens - 1, message.seq
  if request_id ~= nil then
    state.seen[request_id] = { type = msg_type }
    state.order[#state.order + 1] = request_id
    if #state.order > self._max_tracked_requests then state.seen[table.remove(state.order, 1)] = nil end
  end
  return VERDICTS.ACCEPT
end

function CommandGate:check(client_id, message, tick)
  local ok, verdict, detail = pcall(check_internal, self, client_id, message, tick)
  if not ok then return VERDICTS.INVALID_MESSAGE end
  return verdict, detail
end
function CommandGate:forget(client_id) self._clients[client_id] = nil end

local Protocol = {
  VERSION = definitions.VERSION, CHANNELS = clone(definitions.CHANNELS), ERRORS = clone(definitions.ERRORS),
  VERDICTS = clone(VERDICTS), LIMITS = clone(LIMITS), MESSAGE_TYPES = clone(definitions.MESSAGE_TYPES),
  SKILLS = clone(definitions.SKILLS), PICKUP_KINDS = clone(definitions.PICKUP_KINDS),
  PICKUP_POOLS = clone(definitions.PICKUP_POOLS), REVIVE_MODES = clone(definitions.REVIVE_MODES),
  UPGRADES = clone(definitions.UPGRADES), CURRENCIES = clone(definitions.CURRENCIES),
  LEADERBOARD_BOARDS = clone(definitions.LEADERBOARD_BOARDS),
  PLATFORM_LEADERBOARD_BOARDS = clone(definitions.PLATFORM_LEADERBOARD_BOARDS),
  ENTITY_KINDS = clone(definitions.ENTITY_KINDS), DEATH_CAUSES = clone(definitions.DEATH_CAUSES),
  REJECTION_REASONS = clone(definitions.REJECTION_REASONS), EVENT_TYPES = clone(definitions.EVENT_TYPES),
  PLACED_KINDS = clone(definitions.PLACED_KINDS), PROJECTILE_KINDS = clone(definitions.PROJECTILE_KINDS),
  EFFECT_KINDS = clone(definitions.EFFECT_KINDS), RATE_LIMITS = clone(definitions.RATE_LIMITS),
  SNAPSHOT = clone(definitions.SNAPSHOT),
  CommandGate = CommandGate, SnapshotEncoder = codec.SnapshotEncoder,
  encode = codec.encode, validate_message = codec.validate_message, encode_envelope = codec.encode_envelope,
  wrap_wire = codec.wrap_wire, unwrap_payload = codec.unwrap_payload,
  decode_payload = codec.decode_payload, decode = codec.decode_payload,
}

function Protocol.new_message(message_type, seq, fields)
  local def = definitions.MESSAGE_DEFINITIONS[message_type]
  if not def then return nil, definitions.ERRORS.UNKNOWN_TYPE end
  if fields ~= nil and type(fields) ~= "table" then return nil, definitions.ERRORS.INVALID_PAYLOAD end
  local message = { version = definitions.VERSION, channel = def.channel, type = message_type, seq = seq }
  if fields ~= nil then
    for key, value in pairs(fields) do
      if RESERVED_KEYS[key] then return nil, definitions.ERRORS.INVALID_FIELD end
      message[key] = value
    end
  end
  return message
end

return Protocol
