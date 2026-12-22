-- 双端共享协议门面的实现拥有者：汇总常量、消息定义与编解码。
local codec = require("common.arena_messages.codec")
local constants = require("common.arena_messages.constants")
local gate = require("common.arena_messages.gate")
local messages = require("common.arena_messages.messages")
local snapshot_encoder = require("common.arena_messages.snapshot_encoder")
local Kernel = require("common.arena_rules.api")

local RESERVED_KEYS = { version = true, channel = true, type = true, seq = true }

---@param source table
---@return table<string, any>
local function copy_map(source)
  local target = {}
  for key, value in pairs(source) do
    target[key] = value
  end
  return target
end

---@param value any
---@return any
local function copy_value(value)
  if type(value) ~= "table" then
    return value
  end
  local target = {}
  for key, item in pairs(value) do
    target[key] = copy_value(item)
  end
  return target
end

local function copy_rate_limits(source)
  local target = {}
  for message_type, limit in pairs(source) do
    target[message_type] = {
      capacity = limit.capacity,
      refill_ticks = limit.refill_ticks,
    }
  end
  return target
end

local Protocol = {
  VERSION = constants.VERSION,
  CHANNELS = copy_map(constants.CHANNELS),
  ERRORS = copy_map(constants.ERRORS),
  VERDICTS = copy_map(constants.VERDICTS),
  LIMITS = copy_map(constants.LIMITS),
  MESSAGE_TYPES = copy_map(messages.MESSAGE_TYPES),
  SKILLS = copy_map(messages.SKILLS),
  PICKUP_KINDS = copy_map(messages.PICKUP_KINDS),
  PICKUP_POOLS = copy_map(messages.PICKUP_POOLS),
  REVIVE_MODES = copy_map(messages.REVIVE_MODES),
  UPGRADES = copy_map(messages.UPGRADES),
  CURRENCIES = copy_map(messages.CURRENCIES),
  LEADERBOARD_BOARDS = copy_map(messages.LEADERBOARD_BOARDS),
  PLATFORM_LEADERBOARD_BOARDS = copy_value(messages.PLATFORM_LEADERBOARD_BOARDS),
  ENTITY_KINDS = copy_map(messages.ENTITY_KINDS),
  DEATH_CAUSES = copy_map(messages.DEATH_CAUSES),
  REJECTION_REASONS = copy_map(messages.REJECTION_REASONS),
  EVENT_TYPES = copy_map(messages.EVENT_TYPES),
  PLACED_KINDS = copy_map(messages.PLACED_KINDS),
  PROJECTILE_KINDS = copy_map(messages.PROJECTILE_KINDS),
  EFFECT_KINDS = copy_map(messages.EFFECT_KINDS),
  RATE_LIMITS = copy_rate_limits(messages.RATE_LIMITS),
  SNAPSHOT = copy_map(constants.SNAPSHOT),
  CommandGate = gate.CommandGate,
  SnapshotEncoder = snapshot_encoder,
}

Protocol.SNAPSHOT.INTERVAL_TICKS = assert(math.tointeger(
  Kernel.Config.TICK_RATE / Protocol.SNAPSHOT.BROADCAST_HZ
))

function Protocol.new_message(message_type, seq, fields)
  local definition = messages.MESSAGE_DEFINITIONS[message_type]
  if not definition then
    return nil, constants.ERRORS.UNKNOWN_TYPE
  end
  if fields ~= nil and type(fields) ~= "table" then
    return nil, constants.ERRORS.INVALID_PAYLOAD
  end
  local message = {
    version = constants.VERSION,
    channel = definition.channel,
    type = message_type,
    seq = seq,
  }
  if fields ~= nil then
    for key, value in pairs(fields) do
      if RESERVED_KEYS[key] then
        return nil, constants.ERRORS.INVALID_FIELD
      end
      message[key] = value
    end
  end
  return message
end

Protocol.encode = codec.encode
Protocol.validate_message = codec.validate_message
Protocol.encode_envelope = codec.encode_envelope
Protocol.wrap_wire = codec.wrap_wire
Protocol.unwrap_payload = codec.unwrap_payload
Protocol.decode_payload = codec.decode_payload
Protocol.decode = codec.decode_payload

return Protocol
