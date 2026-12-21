-- 模式驱动的安全校验、归一化与确定性序列化。
local constants = require("common.arena_messages.constants")
local wire = require("common.arena_messages.wire")

local M = {}

local ERRORS = constants.ERRORS
local TWO_PI = math.pi * 2

function M.int(min_value, max_value, opts)
  return {
    type = "int",
    min = min_value,
    max = max_value,
    clamp = opts ~= nil and opts.clamp == true,
  }
end

function M.number(min_value, max_value, opts)
  return {
    type = "number",
    min = min_value,
    max = max_value,
    clamp = opts ~= nil and opts.clamp == true,
  }
end

function M.angle()
  return { type = "angle" }
end

function M.bool()
  return { type = "bool" }
end

function M.string(min_len, max_len, pattern)
  return {
    type = "string",
    min_len = min_len,
    max_len = max_len,
    pattern = pattern,
  }
end

function M.enum_map(values)
  local set = {}
  for _, value in pairs(values) do
    set[value] = true
  end
  return { type = "enum", values = values, set = set }
end

function M.array(items, opts)
  opts = opts or {}
  return {
    type = "array",
    items = items,
    min_items = opts.min_items or 0,
    max_items = opts.max_items or 1024,
  }
end

function M.object(fields)
  local defs = {}
  local order = {}
  local allowed = {}
  for i = 1, #fields do
    local field = fields[i]
    defs[field.name] = field
    order[#order + 1] = field.name
    allowed[field.name] = true
  end
  return {
    type = "object",
    defs = defs,
    order = order,
    allowed = allowed,
  }
end

function M.variant(discriminator, variants)
  return {
    type = "variant",
    discriminator = discriminator,
    variants = variants,
  }
end

---@type fun(spec: table, value: any, from_wire: boolean, max_depth: integer, depth: integer, ignore_keys: table?): any, string?
local validate_value

local function validate_object(spec, value, from_wire, max_depth, depth, ignore_keys)
  if type(value) ~= "table" or value == wire.null then
    return nil, ERRORS.INVALID_FIELD
  end
  if from_wire and getmetatable(value) ~= wire.object_mt then
    return nil, ERRORS.INVALID_FIELD
  end
  for key in pairs(value) do
    if type(key) ~= "string" then
      return nil, ERRORS.UNKNOWN_FIELD
    end
    if not spec.allowed[key] and not (ignore_keys and ignore_keys[key]) then
      return nil, ERRORS.UNKNOWN_FIELD
    end
  end
  local out = {}
  for i = 1, #spec.order do
    local name = spec.order[i]
    local field = spec.defs[name]
    local field_value = value[name]
    if field_value == nil then
      if not field.optional then
        return nil, ERRORS.MISSING_FIELD
      end
    elseif field_value == wire.null then
      return nil, ERRORS.INVALID_FIELD
    else
      local normalized, err = validate_value(field.spec, field_value, from_wire, max_depth, depth + 1, nil)
      if err then
        return nil, err
      end
      out[name] = normalized
    end
  end
  return out, nil
end

local function validate_array(spec, value, from_wire, max_depth, depth)
  if type(value) ~= "table" or value == wire.null then
    return nil, ERRORS.INVALID_FIELD
  end
  if from_wire and getmetatable(value) ~= wire.array_mt then
    return nil, ERRORS.INVALID_FIELD
  end
  local count = 0
  for key in pairs(value) do
    if math.type(key) ~= "integer" or key < 1 then
      return nil, ERRORS.INVALID_FIELD
    end
    if key > count then
      count = key
    end
  end
  if count < spec.min_items or count > spec.max_items then
    return nil, ERRORS.INVALID_FIELD
  end
  local out = {}
  for i = 1, count do
    if value[i] == nil or value[i] == wire.null then
      return nil, ERRORS.INVALID_FIELD
    end
    local normalized, err = validate_value(spec.items, value[i], from_wire, max_depth, depth + 1, nil)
    if err then
      return nil, err
    end
    out[i] = normalized
  end
  return out, nil
end

validate_value = function(spec, value, from_wire, max_depth, depth, ignore_keys)
  if depth > max_depth then
    return nil, ERRORS.INVALID_FIELD
  end
  local kind = spec.type
  if kind == "int" then
    if type(value) ~= "number" or not wire.is_finite_number(value) or math.floor(value) ~= value then
      return nil, ERRORS.INVALID_FIELD
    end
    local integer = math.tointeger(value)
    if not integer then
      return nil, ERRORS.INVALID_FIELD
    end
    if spec.min and integer < spec.min then
      if spec.clamp then
        integer = spec.min
      else
        return nil, ERRORS.INVALID_FIELD
      end
    end
    if spec.max and integer > spec.max then
      if spec.clamp then
        integer = spec.max
      else
        return nil, ERRORS.INVALID_FIELD
      end
    end
    return integer, nil
  elseif kind == "number" then
    if type(value) ~= "number" or not wire.is_finite_number(value) then
      return nil, ERRORS.INVALID_FIELD
    end
    if spec.min and value < spec.min then
      if spec.clamp then
        value = spec.min
      else
        return nil, ERRORS.INVALID_FIELD
      end
    end
    if spec.max and value > spec.max then
      if spec.clamp then
        value = spec.max
      else
        return nil, ERRORS.INVALID_FIELD
      end
    end
    return value, nil
  elseif kind == "angle" then
    if type(value) ~= "number" or not wire.is_finite_number(value) then
      return nil, ERRORS.INVALID_FIELD
    end
    local normalized = value % TWO_PI
    if normalized > math.pi then
      normalized = normalized - TWO_PI
    end
    return normalized, nil
  elseif kind == "bool" then
    if type(value) ~= "boolean" then
      return nil, ERRORS.INVALID_FIELD
    end
    return value, nil
  elseif kind == "string" or kind == "enum" then
    if type(value) ~= "string" or value:find("\0", 1, true) then
      return nil, ERRORS.INVALID_FIELD
    end
    if kind == "enum" then
      if not spec.set[value] then
        return nil, ERRORS.INVALID_FIELD
      end
      return value, nil
    end
    local length = #value
    if spec.min_len and length < spec.min_len then
      return nil, ERRORS.INVALID_FIELD
    end
    if spec.max_len and length > spec.max_len then
      return nil, ERRORS.INVALID_FIELD
    end
    if spec.pattern and not value:match(spec.pattern) then
      return nil, ERRORS.INVALID_FIELD
    end
    return value, nil
  elseif kind == "array" then
    return validate_array(spec, value, from_wire, max_depth, depth)
  elseif kind == "object" then
    return validate_object(spec, value, from_wire, max_depth, depth, ignore_keys)
  elseif kind == "variant" then
    if type(value) ~= "table" or value == wire.null then
      return nil, ERRORS.INVALID_FIELD
    end
    if from_wire and getmetatable(value) ~= wire.object_mt then
      return nil, ERRORS.INVALID_FIELD
    end
    local disc = value[spec.discriminator]
    if disc == nil then
      return nil, ERRORS.MISSING_FIELD
    end
    if type(disc) ~= "string" then
      return nil, ERRORS.INVALID_FIELD
    end
    local variant = spec.variants[disc]
    if not variant then
      return nil, ERRORS.INVALID_FIELD
    end
    return validate_value(variant, value, from_wire, max_depth, depth, ignore_keys)
  end
  return nil, ERRORS.INVALID_FIELD
end

function M.validate_payload(spec, value, from_wire, max_depth, ignore_keys)
  return validate_value(spec, value, from_wire, max_depth, 0, ignore_keys)
end

function M.serialize_value(spec, value, out)
  local kind = spec.type
  if kind == "int" then
    out[#out + 1] = string.format("%d", value)
  elseif kind == "number" or kind == "angle" then
    out[#out + 1] = wire.format_number(value)
  elseif kind == "bool" then
    out[#out + 1] = value and "true" or "false"
  elseif kind == "string" or kind == "enum" then
    out[#out + 1] = wire.escape_string(value)
  elseif kind == "array" then
    out[#out + 1] = "["
    for i = 1, #value do
      if i > 1 then
        out[#out + 1] = ","
      end
      M.serialize_value(spec.items, value[i], out)
    end
    out[#out + 1] = "]"
  elseif kind == "object" then
    out[#out + 1] = "{"
    local first = true
    for i = 1, #spec.order do
      local name = spec.order[i]
      local field_value = value[name]
      if field_value ~= nil then
        if not first then
          out[#out + 1] = ","
        end
        first = false
        out[#out + 1] = wire.escape_string(name)
        out[#out + 1] = ":"
        M.serialize_value(spec.defs[name].spec, field_value, out)
      end
    end
    out[#out + 1] = "}"
  elseif kind == "variant" then
    local disc = value[spec.discriminator]
    local variant = spec.variants[disc]
    out[#out + 1] = "{"
    out[#out + 1] = wire.escape_string(spec.discriminator)
    out[#out + 1] = ":"
    out[#out + 1] = wire.escape_string(disc)
    for i = 1, #variant.order do
      local name = variant.order[i]
      if name ~= spec.discriminator then
        local field_value = value[name]
        if field_value ~= nil then
          out[#out + 1] = ","
          out[#out + 1] = wire.escape_string(name)
          out[#out + 1] = ":"
          M.serialize_value(variant.defs[name].spec, field_value, out)
        end
      end
    end
    out[#out + 1] = "}"
  end
end

return M
