-- 消息编解码入口：严格信封校验、模式归一化与确定性线格式。
local constants = require("common.arena_messages.constants")
local messages = require("common.arena_messages.messages")
local schema = require("common.arena_messages.schema")
local wire = require("common.arena_messages.wire")

local M = {}

local ERRORS = constants.ERRORS
local LIMITS = constants.LIMITS
local RESERVED_KEYS = { version = true, channel = true, type = true, seq = true }

local KNOWN_CHANNELS = {}
for _, channel in pairs(constants.CHANNELS) do
  KNOWN_CHANNELS[channel] = true
end

local KNOWN_ERRORS = {}
for _, code in pairs(ERRORS) do
  KNOWN_ERRORS[code] = true
end

---@return never
local function abort(code)
  error(code, 0)
end

local function read_envelope(message)
  local version = message.version
  if version == nil then
    abort(ERRORS.MISSING_FIELD)
  end
  if type(version) ~= "number" or not wire.is_finite_number(version) or math.floor(version) ~= version then
    abort(ERRORS.INVALID_FIELD)
  end
  if version ~= constants.VERSION then
    abort(ERRORS.VERSION_MISMATCH)
  end

  local channel = message.channel
  if channel == nil then
    abort(ERRORS.MISSING_FIELD)
  end
  if type(channel) ~= "string" then
    abort(ERRORS.INVALID_FIELD)
  end
  if not KNOWN_CHANNELS[channel] then
    abort(ERRORS.UNKNOWN_CHANNEL)
  end

  local message_type = message.type
  if message_type == nil then
    abort(ERRORS.MISSING_FIELD)
  end
  if type(message_type) ~= "string" then
    abort(ERRORS.INVALID_FIELD)
  end
  local def = messages.MESSAGE_DEFINITIONS[message_type]
  if not def then
    abort(ERRORS.UNKNOWN_TYPE)
  end
  if def.channel ~= channel then
    abort(ERRORS.CHANNEL_MISMATCH)
  end

  local seq = message.seq
  if seq == nil then
    abort(ERRORS.MISSING_FIELD)
  end
  if type(seq) ~= "number" or not wire.is_finite_number(seq) or math.floor(seq) ~= seq then
    abort(ERRORS.INVALID_FIELD)
  end
  local seq_integer = math.tointeger(seq)
  if not seq_integer or seq_integer < 0 or seq_integer > LIMITS.MAX_SEQ then
    abort(ERRORS.INVALID_FIELD)
  end

  return {
    version = constants.VERSION,
    channel = channel,
    type = message_type,
    seq = seq_integer,
    def = def,
  }
end

local function run_encode(message)
  if type(message) ~= "table" then
    abort(ERRORS.INVALID_PAYLOAD)
  end
  local envelope = read_envelope(message)
  local spec = envelope.def.schema
  local payload, payload_err = schema.validate_payload(
    spec, message, false, LIMITS.MAX_JSON_DEPTH, RESERVED_KEYS
  )
  if not payload then
    abort(payload_err or ERRORS.INVALID_FIELD)
  end
  local out = {
    '{"version":', tostring(envelope.version),
    ',"channel":', wire.escape_string(envelope.channel),
    ',"type":', wire.escape_string(envelope.type),
    ',"seq":', tostring(envelope.seq),
  }
  for i = 1, #spec.order do
    local name = spec.order[i]
    local field_value = payload[name]
    if field_value ~= nil then
      out[#out + 1] = ","
      out[#out + 1] = wire.escape_string(name)
      out[#out + 1] = ":"
      schema.serialize_value(spec.defs[name].spec, field_value, out)
    end
  end
  out[#out + 1] = "}"
  local encoded = table.concat(out)
  if #encoded > LIMITS.MAX_WIRE_BYTES then
    abort(ERRORS.MESSAGE_TOO_LARGE)
  end
  return encoded
end

function M.encode(message)
  local ok, result = pcall(run_encode, message)
  if not ok then
    if type(result) == "string" and KNOWN_ERRORS[result] then
      return nil, result
    end
    return nil, ERRORS.INVALID_PAYLOAD
  end
  if type(result) ~= "string" then
    return nil, ERRORS.INVALID_PAYLOAD
  end
  return result
end

local function normalize_message(raw, from_wire)
  local envelope = read_envelope(raw)
  local spec = envelope.def.schema
  local payload, payload_err = schema.validate_payload(
    spec, raw, from_wire, LIMITS.MAX_JSON_DEPTH, RESERVED_KEYS
  )
  if not payload then
    abort(payload_err or ERRORS.INVALID_FIELD)
  end
  local message = {
    version = envelope.version,
    channel = envelope.channel,
    type = envelope.type,
    seq = envelope.seq,
  }
  for i = 1, #spec.order do
    local name = spec.order[i]
    if payload[name] ~= nil then
      message[name] = payload[name]
    end
  end
  return message
end

local function run_decode(encoded)
  if type(encoded) ~= "string" or #encoded == 0 then
    abort(ERRORS.MALFORMED_WIRE)
  end
  if #encoded > LIMITS.MAX_WIRE_BYTES then
    abort(ERRORS.MESSAGE_TOO_LARGE)
  end
  local raw, parse_err = wire.parse(encoded, {
    max_depth = LIMITS.MAX_JSON_DEPTH,
    max_items = LIMITS.MAX_JSON_ITEMS,
  })
  if not raw then
    abort(parse_err or ERRORS.MALFORMED_WIRE)
  end
  if getmetatable(raw) ~= wire.object_mt then
    abort(ERRORS.INVALID_PAYLOAD)
  end
  return normalize_message(raw, true)
end

function M.decode(encoded)
  local ok, result = pcall(run_decode, encoded)
  if not ok then
    if type(result) == "string" and KNOWN_ERRORS[result] then
      return nil, result
    end
    return nil, ERRORS.MALFORMED_WIRE
  end
  if type(result) ~= "table" then
    return nil, ERRORS.MALFORMED_WIRE
  end
  return result
end

function M.validate_message(message)
  local ok, result = pcall(normalize_message, message, false)
  if not ok then
    if type(result) == "string" and KNOWN_ERRORS[result] then
      return nil, result
    end
    return nil, ERRORS.INVALID_PAYLOAD
  end
  return result
end

-- RemoteEvent 传输信封：固定 { version, wire } 单表负载，版本与 wire 类型都在共用协议层校验。
function M.wrap_wire(encoded_wire)
  if type(encoded_wire) ~= "string" then
    return nil, ERRORS.INVALID_PAYLOAD
  end
  return {
    version = constants.VERSION,
    wire = encoded_wire,
  }, nil
end

function M.unwrap_payload(payload)
  if type(payload) == "string" then
    return payload, nil
  end
  if type(payload) ~= "table" then
    return nil, ERRORS.INVALID_PAYLOAD
  end
  for key in pairs(payload) do
    if key ~= "version" and key ~= "wire" then
      return nil, ERRORS.UNKNOWN_FIELD
    end
  end
  local version = payload.version
  if version == nil then
    return nil, ERRORS.MISSING_FIELD
  end
  if type(version) ~= "number" or not wire.is_finite_number(version) or math.floor(version) ~= version then
    return nil, ERRORS.INVALID_FIELD
  end
  if version ~= constants.VERSION then
    return nil, ERRORS.VERSION_MISMATCH
  end
  if type(payload.wire) ~= "string" then
    return nil, ERRORS.INVALID_FIELD
  end
  return payload.wire, nil
end

function M.encode_envelope(message)
  local encoded, err = M.encode(message)
  if encoded == nil then
    return nil, err
  end
  return {
    version = constants.VERSION,
    wire = encoded,
  }, nil
end

function M.decode_payload(payload)
  local encoded, unwrap_err = M.unwrap_payload(payload)
  if encoded == nil then
    return nil, unwrap_err
  end
  return M.decode(encoded)
end

return M
