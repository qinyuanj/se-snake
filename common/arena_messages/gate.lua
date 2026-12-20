-- 指令网关：按客户端维护指令限频、单调序号与请求 ID 幂等元数据。
local constants = require("common.arena_messages.constants")
local messages = require("common.arena_messages.messages")
local wire = require("common.arena_messages.wire")

local CommandGate = {}
CommandGate.__index = CommandGate

local LIMITS = constants.LIMITS
local VERDICTS = constants.VERDICTS

local function valid_client_id(client_id)
  if type(client_id) == "string" then
    return #client_id > 0
  end
  return math.type(client_id) == "integer"
end

local function normalize_limits(overrides)
  local limits = {}
  for message_type, limit in pairs(messages.RATE_LIMITS) do
    limits[message_type] = limit
  end
  if overrides ~= nil then
    for message_type, override in pairs(overrides) do
      local base = limits[message_type]
      if base then
        local capacity = override.capacity or base.capacity
        local refill_ticks = override.refill_ticks or base.refill_ticks
        if wire.is_integer_in_range(capacity, 1, LIMITS.MAX_SEQ)
          and wire.is_integer_in_range(refill_ticks, 1, LIMITS.MAX_SEQ)
        then
          limits[message_type] = { capacity = capacity, refill_ticks = refill_ticks }
        end
      end
    end
  end
  return limits
end

function CommandGate.new(options)
  options = options or {}
  local max_tracked = options.max_tracked_requests
  if not wire.is_integer_in_range(max_tracked, 1, LIMITS.MAX_SEQ) then
    max_tracked = LIMITS.MAX_TRACKED_REQUESTS
  end
  return setmetatable({
    _limits = normalize_limits(options.limits),
    _max_tracked_requests = max_tracked,
    _clients = {},
  }, CommandGate)
end

local function check_internal(self, client_id, message, tick)
  if not valid_client_id(client_id) then
    return VERDICTS.INVALID_MESSAGE
  end
  if not wire.is_integer_in_range(tick, 0, LIMITS.MAX_TICK) then
    return VERDICTS.INVALID_MESSAGE
  end
  if type(message) ~= "table" then
    return VERDICTS.INVALID_MESSAGE
  end
  if message.version ~= constants.VERSION then
    return VERDICTS.INVALID_MESSAGE
  end
  local message_type = message.type
  local definition = messages.MESSAGE_DEFINITIONS[message_type]
  if not definition or definition.channel ~= constants.CHANNELS.COMMAND then
    return VERDICTS.INVALID_MESSAGE
  end
  if not wire.is_integer_in_range(message.seq, 0, LIMITS.MAX_SEQ) then
    return VERDICTS.INVALID_MESSAGE
  end
  local limit = self._limits[message_type]
  if not limit then
    return VERDICTS.INVALID_MESSAGE
  end
  local request_id = message.request_id
  if definition.requires_request_id then
    if type(request_id) ~= "string"
      or #request_id < 1
      or #request_id > LIMITS.MAX_REQUEST_ID_BYTES
    then
      return VERDICTS.INVALID_MESSAGE
    end
  else
    request_id = nil
  end

  local state = self._clients[client_id]
  if not state then
    state = {
      last_seq = nil,
      buckets = {},
      seen = {},
      order = {},
    }
    self._clients[client_id] = state
  end

  -- 幂等判断先于序号与限频：重复请求可安全重放首次结果，且不消耗新额度。
  if request_id ~= nil then
    local existing = state.seen[request_id]
    if existing then
      if existing.type ~= message_type then
        return VERDICTS.REQUEST_ID_CONFLICT
      end
      return VERDICTS.DUPLICATE
    end
  end

  if state.last_seq ~= nil and message.seq <= state.last_seq then
    return VERDICTS.STALE_SEQUENCE
  end

  local bucket = state.buckets[message_type]
  if not bucket then
    bucket = { tokens = limit.capacity, last_refill_tick = tick }
    state.buckets[message_type] = bucket
  elseif tick > bucket.last_refill_tick then
    local elapsed = tick - bucket.last_refill_tick
    local gained_steps = math.floor(elapsed / limit.refill_ticks)
    if gained_steps > 0 then
      local tokens = bucket.tokens + gained_steps
      if tokens > limit.capacity then
        tokens = limit.capacity
      end
      bucket.tokens = tokens
      bucket.last_refill_tick = bucket.last_refill_tick + gained_steps * limit.refill_ticks
    end
  end
  if bucket.tokens < 1 then
    local wait_ticks = limit.refill_ticks - (tick - bucket.last_refill_tick)
    if wait_ticks < 1 then
      wait_ticks = 1
    end
    return VERDICTS.RATE_LIMITED, wait_ticks
  end

  bucket.tokens = bucket.tokens - 1
  state.last_seq = message.seq
  if request_id ~= nil then
    state.seen[request_id] = { type = message_type }
    state.order[#state.order + 1] = request_id
    if #state.order > self._max_tracked_requests then
      local oldest = table.remove(state.order, 1)
      state.seen[oldest] = nil
    end
  end
  return VERDICTS.ACCEPT
end

function CommandGate:check(client_id, message, tick)
  local ok, verdict, detail = pcall(check_internal, self, client_id, message, tick)
  if not ok then
    return VERDICTS.INVALID_MESSAGE
  end
  return verdict, detail
end

function CommandGate:forget(client_id)
  self._clients[client_id] = nil
end

return {
  CommandGate = CommandGate,
}
