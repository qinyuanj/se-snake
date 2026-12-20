-- 快照流式线格式编码器：复用输出缓冲与行记录，按快照 schema 字段序写出 JSON，不创建逐实体临时表/字符串。
local constants = require("common.arena_messages.constants")
local messages = require("common.arena_messages.messages")

local M = {}

local SNAPSHOT_SCHEMA = messages.MESSAGE_DEFINITIONS[messages.MESSAGE_TYPES.SNAPSHOT].schema
local SNAKE_SCHEMA = assert(SNAPSHOT_SCHEMA.defs.snakes.spec.items)
local PICKUP_SCHEMA = assert(SNAPSHOT_SCHEMA.defs.pickups.spec.items)
local PLACED_SCHEMA = assert(SNAPSHOT_SCHEMA.defs.placed.spec.items)
local PROJECTILE_SCHEMA = assert(SNAPSHOT_SCHEMA.defs.projectiles.spec.items)
local EFFECT_SCHEMA = assert(SNAPSHOT_SCHEMA.defs.effects.spec.items)
local REVIVE_SCHEMA = assert(SNAPSHOT_SCHEMA.defs.revive_waiting.spec.items)
local LOCAL_PLAYER_SCHEMA = assert(SNAPSHOT_SCHEMA.defs.local_player.spec)

local SNAPSHOT_FIELD_ORDER = SNAPSHOT_SCHEMA.order
if SNAPSHOT_FIELD_ORDER[1] ~= "tick"
  or SNAPSHOT_FIELD_ORDER[2] ~= "snakes"
  or SNAPSHOT_FIELD_ORDER[3] ~= "pickups"
  or SNAPSHOT_FIELD_ORDER[4] ~= "placed"
  or SNAPSHOT_FIELD_ORDER[5] ~= "projectiles"
  or SNAPSHOT_FIELD_ORDER[6] ~= "effects"
  or SNAPSHOT_FIELD_ORDER[7] ~= "revive_waiting"
then
  error("快照流式编码器要求固定字段顺序")
end

local KEY_TOKENS = {}
local function collect_keys(spec)
  if spec == nil or type(spec) ~= "table" then
    return
  end
  local kind = spec.type
  if kind == "object" then
    local order = spec.order
    for i = 1, #order do
      local name = order[i]
      if KEY_TOKENS[name] == nil then
        KEY_TOKENS[name] = '"' .. name .. '":'
      end
      collect_keys(spec.defs[name].spec)
    end
  elseif kind == "array" then
    collect_keys(spec.items)
  elseif kind == "variant" then
    if KEY_TOKENS[spec.discriminator] == nil then
      KEY_TOKENS[spec.discriminator] = '"' .. spec.discriminator .. '":'
    end
    for _, variant in pairs(spec.variants) do
      collect_keys(variant)
    end
  end
end
collect_keys(SNAPSHOT_SCHEMA)

---@type string[]
local DIGIT_CHARS = { "0", "1", "2", "3", "4", "5", "6", "7", "8", "9" }
---@type string[]
local DIGIT_BUFFER = {}
for i = 1, 32 do
  DIGIT_BUFFER[i] = "0"
end
---@type integer[]
local FRACTION_BUFFER = {}
for i = 1, 12 do
  FRACTION_BUFFER[i] = 0
end
local ESCAPE_OUT = {
  ['"'] = '\\"',
  ["\\"] = "\\\\",
  ["\b"] = "\\b",
  ["\f"] = "\\f",
  ["\n"] = "\\n",
  ["\r"] = "\\r",
  ["\t"] = "\\t",
}
---@type table<integer, string>
local ESCAPE_BYTES = {}
for b = 0, 31 do
  local hex = string.format("%02x", b)
  ESCAPE_BYTES[b] = "\\u00" .. hex
end

local QUOTE = '"'
local COMMA = ","
local LBRACE = "{"
local RBRACE = "}"
local LBRACKET = "["
local RBRACKET = "]"
local TRUE_TOKEN = "true"
local FALSE_TOKEN = "false"
local MINUS_TOKEN = "-"
local DOT_TOKEN = "."
local ENVELOPE_PREFIX = '{"version":'
local ENVELOPE_MIDDLE = ',"channel":"snake:snapshot","type":"snapshot","seq":'
local TICK_PREFIX = ',"tick":'
local LOCAL_PLAYER_PREFIX = ',"local_player":'

---@type number[]
local SCALES = {}
local scale = 1
for i = 0, 12 do
  SCALES[i] = scale
  scale = scale * 10
end

local ZERO_TOKEN = "0"

---@param enc SnapshotEncoder
---@param token string
local function push(enc, token)
  local count = enc.count + 1
  enc.count = count
  enc.out[count] = token
end

---@param enc SnapshotEncoder
---@param value integer
local function write_uint(enc, value)
  if value < 0 then
    push(enc, MINUS_TOKEN)
    value = -value
  end
  if value == 0 then
    push(enc, ZERO_TOKEN)
    return
  end
  local digits = 0
  while value > 0 do
    digits = digits + 1
    DIGIT_BUFFER[digits] = assert(DIGIT_CHARS[(value % 10) + 1])
    value = value // 10
  end
  for i = digits, 1, -1 do
    push(enc, DIGIT_BUFFER[i])
  end
end

---@param enc SnapshotEncoder
---@param value number
---@param decimals integer
local function write_fixed(enc, value, decimals)
  if value ~= value or value == math.huge or value == -math.huge then
    push(enc, ZERO_TOKEN)
    return
  end
  local scale_value = assert(math.tointeger(SCALES[decimals]))
  local negative = value < 0
  if negative then
    value = -value
  end
  local scaled = assert(math.tointeger(math.floor(value * scale_value + 0.5)))
  if scaled == 0 then
    negative = false
  end
  if negative then
    push(enc, MINUS_TOKEN)
  end
  local integer_part = scaled // scale_value
  local fraction = scaled % scale_value
  if integer_part == 0 then
    push(enc, ZERO_TOKEN)
  else
    local digits = 0
    local remainder = integer_part
    while remainder > 0 do
      digits = digits + 1
      DIGIT_BUFFER[digits] = assert(DIGIT_CHARS[(remainder % 10) + 1])
      remainder = remainder // 10
    end
    for i = digits, 1, -1 do
      push(enc, DIGIT_BUFFER[i])
    end
  end
  if fraction ~= 0 then
    push(enc, DOT_TOKEN)
    local remainder = fraction
    for i = 1, decimals do
      FRACTION_BUFFER[i] = remainder % 10
      remainder = remainder // 10
    end
    local zero_suffix = 0
    while zero_suffix < decimals and FRACTION_BUFFER[zero_suffix + 1] == 0 do
      zero_suffix = zero_suffix + 1
    end
    for i = decimals, zero_suffix + 1, -1 do
      push(enc, assert(DIGIT_CHARS[FRACTION_BUFFER[i] + 1]))
    end
  end
end

---@param enc SnapshotEncoder
---@param value string
local function write_string(enc, value)
  local length = #value
  local needs_escape = false
  for i = 1, length do
    local b = value:byte(i)
    if b == 34 or b == 92 or b < 32 then
      needs_escape = true
      break
    end
  end
  push(enc, QUOTE)
  if not needs_escape then
    push(enc, value)
  else
    local start = 1
    for i = 1, length do
      local b = value:byte(i)
      if b == 34 or b == 92 or b < 32 then
        if i > start then
          push(enc, value:sub(start, i - 1))
        end
        local ch = value:sub(i, i)
        push(enc, ESCAPE_OUT[ch] or ESCAPE_BYTES[b])
        start = i + 1
      end
    end
    if start <= length then
      push(enc, value:sub(start))
    end
  end
  push(enc, QUOTE)
end

---@param enc SnapshotEncoder
---@param spec table
---@param value any
local function serialize_value(enc, spec, value)
  local kind = spec.type
  if kind == "int" then
    write_uint(enc, value)
  elseif kind == "number" or kind == "angle" then
    write_fixed(enc, value, enc.decimals)
  elseif kind == "bool" then
    push(enc, value and TRUE_TOKEN or FALSE_TOKEN)
  elseif kind == "string" or kind == "enum" then
    write_string(enc, value)
  elseif kind == "array" then
    push(enc, LBRACKET)
    local items = spec.items
    local count = #value
    for i = 1, count do
      if i > 1 then
        push(enc, COMMA)
      end
      serialize_value(enc, items, value[i])
    end
    push(enc, RBRACKET)
  elseif kind == "object" then
    push(enc, LBRACE)
    local order = spec.order
    local first = true
    for i = 1, #order do
      local name = order[i]
      local field_value = value[name]
      if field_value ~= nil then
        if first then
          first = false
        else
          push(enc, COMMA)
        end
        push(enc, KEY_TOKENS[name])
        serialize_value(enc, spec.defs[name].spec, field_value)
      end
    end
    push(enc, RBRACE)
  elseif kind == "variant" then
    local disc = value[spec.discriminator]
    local variant = spec.variants[disc]
    push(enc, LBRACE)
    local order = variant.order
    local first = true
    for i = 1, #order do
      local name = order[i]
      local field_value = value[name]
      if field_value ~= nil then
        if first then
          first = false
        else
          push(enc, COMMA)
        end
        push(enc, KEY_TOKENS[name])
        serialize_value(enc, variant.defs[name].spec, field_value)
      end
    end
    push(enc, RBRACE)
  end
end

local function new_item_row()
  return {
    level = 0,
    max_level = 1,
    price_gold_beans = 0,
    at_max_level = false,
  }
end

local function new_local_player_row()
  local shop = {}
  for _, key in pairs(messages.UPGRADES) do
    shop[key] = new_item_row()
  end
  local revive = { available_modes = {} }
  local row = {
    upgrades = {},
    shop = shop,
    revive = revive,
    revive_backing = revive,
  }
  return row
end

---@class SnapshotEncoder
---@field out string[]
---@field count integer
---@field decimals integer
---@field snake_row table
---@field snake_segment_count integer
---@field pickup_row table
---@field placed_row table
---@field projectile_row table
---@field effect_row table
---@field revive_row table
---@field local_player_row table
---@field local_mode_count integer
---@field first_snake boolean
---@field first_pickup boolean
---@field first_placed boolean
---@field first_projectile boolean
---@field first_effect boolean
---@field first_revive boolean
local Encoder = {}
Encoder.__index = Encoder

---@return SnapshotEncoder
function M.new()
  local snake_row = {
    segments = {},
    attributes = {},
    stat_pickup_counts = {},
    buffs = {},
  }
  return setmetatable({
    out = {},
    count = 0,
    decimals = constants.SNAPSHOT.POSITION_DECIMALS,
    snake_row = snake_row,
    snake_segment_count = 0,
    pickup_row = {},
    placed_row = {},
    projectile_row = {},
    effect_row = {},
    revive_row = {},
    local_player_row = new_local_player_row(),
    local_mode_count = 0,
    first_snake = true,
    first_pickup = true,
    first_placed = true,
    first_projectile = true,
    first_effect = true,
    first_revive = true,
  }, Encoder)
end

function Encoder:begin(seq, tick)
  self.count = 0
  self.first_snake = true
  self.first_pickup = true
  self.first_placed = true
  self.first_projectile = true
  self.first_effect = true
  self.first_revive = true
  push(self, ENVELOPE_PREFIX)
  write_uint(self, constants.VERSION)
  push(self, ENVELOPE_MIDDLE)
  write_uint(self, seq)
  push(self, TICK_PREFIX)
  write_uint(self, tick)
  push(self, COMMA)
  push(self, KEY_TOKENS.snakes)
  push(self, LBRACKET)
end

function Encoder:add_snake()
  if self.first_snake then
    self.first_snake = false
  else
    push(self, COMMA)
  end
  serialize_value(self, SNAKE_SCHEMA, self.snake_row)
end

function Encoder:end_snakes()
  push(self, RBRACKET)
  push(self, COMMA)
  push(self, KEY_TOKENS.pickups)
  push(self, LBRACKET)
end

function Encoder:add_pickup()
  if self.first_pickup then
    self.first_pickup = false
  else
    push(self, COMMA)
  end
  serialize_value(self, PICKUP_SCHEMA, self.pickup_row)
end

function Encoder:end_pickups()
  push(self, RBRACKET)
  push(self, COMMA)
  push(self, KEY_TOKENS.placed)
  push(self, LBRACKET)
end

function Encoder:add_placed()
  if self.first_placed then
    self.first_placed = false
  else
    push(self, COMMA)
  end
  serialize_value(self, PLACED_SCHEMA, self.placed_row)
end

function Encoder:end_placed()
  push(self, RBRACKET)
  push(self, COMMA)
  push(self, KEY_TOKENS.projectiles)
  push(self, LBRACKET)
end

function Encoder:add_projectile()
  if self.first_projectile then
    self.first_projectile = false
  else
    push(self, COMMA)
  end
  serialize_value(self, PROJECTILE_SCHEMA, self.projectile_row)
end

function Encoder:end_projectiles()
  push(self, RBRACKET)
  push(self, COMMA)
  push(self, KEY_TOKENS.effects)
  push(self, LBRACKET)
end

function Encoder:add_effect()
  if self.first_effect then
    self.first_effect = false
  else
    push(self, COMMA)
  end
  serialize_value(self, EFFECT_SCHEMA, self.effect_row)
end

function Encoder:end_effects()
  push(self, RBRACKET)
  push(self, COMMA)
  push(self, KEY_TOKENS.revive_waiting)
  push(self, LBRACKET)
end

function Encoder:add_revive_waiting()
  if self.first_revive then
    self.first_revive = false
  else
    push(self, COMMA)
  end
  serialize_value(self, REVIVE_SCHEMA, self.revive_row)
end

function Encoder:end_revive_waiting()
  push(self, RBRACKET)
end

function Encoder:add_local_player()
  push(self, LOCAL_PLAYER_PREFIX)
  serialize_value(self, LOCAL_PLAYER_SCHEMA, self.local_player_row)
end

function Encoder:set_local_modes(modes, count)
  local destination = self.local_player_row.revive.available_modes
  for i = count + 1, self.local_mode_count do
    destination[i] = nil
  end
  for i = 1, count do
    destination[i] = modes[i]
  end
  self.local_mode_count = count
end

function Encoder:finish()
  push(self, RBRACE)
  local wire = table.concat(self.out, "", 1, self.count)
  self.count = 0
  return wire
end

return M
