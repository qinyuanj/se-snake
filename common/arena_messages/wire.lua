-- 安全 JSON 线格式：只解析数据字面量，不执行任何代码。
local M = {}

local ARRAY_MT = { __json_type = "array" }
local OBJECT_MT = { __json_type = "object" }
local NULL = setmetatable({}, { __json_type = "null" })

M.array_mt = ARRAY_MT
M.object_mt = OBJECT_MT
M.null = NULL

local ESCAPE_MAP = {
  ['"'] = '"',
  ["\\"] = "\\",
  ["/"] = "/",
  b = "\b",
  f = "\f",
  n = "\n",
  r = "\r",
  t = "\t",
}

local ESCAPE_OUT = {
  ['"'] = '\\"',
  ["\\"] = "\\\\",
  ["\b"] = "\\b",
  ["\f"] = "\\f",
  ["\n"] = "\\n",
  ["\r"] = "\\r",
  ["\t"] = "\\t",
}

local function utf8_char(cp)
  if cp <= 0x7F then
    return string.char(cp)
  elseif cp <= 0x7FF then
    return string.char(0xC0 + math.floor(cp / 0x40), 0x80 + cp % 0x40)
  elseif cp <= 0xFFFF then
    return string.char(
      0xE0 + math.floor(cp / 0x1000),
      0x80 + math.floor(cp / 0x40) % 0x40,
      0x80 + cp % 0x40
    )
  elseif cp <= 0x10FFFF then
    return string.char(
      0xF0 + math.floor(cp / 0x40000),
      0x80 + math.floor(cp / 0x1000) % 0x40,
      0x80 + math.floor(cp / 0x40) % 0x40,
      0x80 + cp % 0x40
    )
  end
  return nil
end

local function is_finite_number(value)
  return value == value and value ~= math.huge and value ~= -math.huge
end

M.is_finite_number = is_finite_number

function M.is_integer_in_range(value, min_value, max_value)
  return type(value) == "number"
    and is_finite_number(value)
    and math.floor(value) == value
    and value >= min_value
    and value <= max_value
end

function M.escape_string(value)
  local out = { '"' }
  local start = 1
  for i = 1, #value do
    local b = value:byte(i)
    if b == 34 or b == 92 or b < 32 then
      if i > start then
        out[#out + 1] = value:sub(start, i - 1)
      end
      local ch = value:sub(i, i)
      out[#out + 1] = ESCAPE_OUT[ch] or string.format("\\u%04x", b)
      start = i + 1
    end
  end
  if start <= #value then
    out[#out + 1] = value:sub(start)
  end
  out[#out + 1] = '"'
  return table.concat(out)
end

function M.format_number(value)
  if math.type(value) == "integer" then
    return string.format("%d", value)
  end
  if not is_finite_number(value) then
    return nil
  end
  if value == 0 then
    return "0"
  end
  local formats = { "%.14g", "%.15g", "%.16g", "%.17g" }
  for i = 1, #formats do
    local text = string.format(formats[i], value)
    if tonumber(text) == value then
      return text
    end
  end
  return string.format("%.17g", value)
end

function M.parse(text, opts)
  if type(text) ~= "string" then
    return nil, "malformed_wire"
  end
  local max_depth = (opts and opts.max_depth) or 32
  local max_items = (opts and opts.max_items) or 4096
  local len = #text
  local pos = 1

  local function fail()
    error("malformed_wire", 0)
  end

  local function skip_ws()
    while pos <= len do
      local b = text:byte(pos)
      if b == 32 or b == 9 or b == 10 or b == 13 then
        pos = pos + 1
      else
        break
      end
    end
  end

  local function parse_string()
    pos = pos + 1
    local parts = {}
    while true do
      local p = assert(text:find('["\\%c]', pos))
      if p > pos then
        parts[#parts + 1] = text:sub(pos, p - 1)
      end
      local b = text:byte(p)
      if b == 34 then
        pos = p + 1
        return table.concat(parts)
      elseif b == 92 then
        local esc = text:sub(p + 1, p + 1)
        if esc == "u" then
          local hex = text:sub(p + 2, p + 5)
          if #hex ~= 4 or not hex:match("^[0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]$") then
            fail()
          end
          ---@type number
          local cp = assert(tonumber(hex, 16))
          if cp >= 0xD800 and cp <= 0xDBFF then
            if text:sub(p + 6, p + 7) ~= "\\u" then
              fail()
            end
            local low_hex = text:sub(p + 8, p + 11)
            if #low_hex ~= 4 or not low_hex:match("^[0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]$") then
              fail()
            end
            local low = assert(tonumber(low_hex, 16))
            if low < 0xDC00 or low > 0xDFFF then
              fail()
            end
            cp = 0x10000 + (cp - 0xD800) * 0x400 + (low - 0xDC00)
            pos = p + 12
          elseif cp >= 0xDC00 and cp <= 0xDFFF then
            fail()
          else
            pos = p + 6
          end
          local encoded = utf8_char(cp)
          if not encoded then
            fail()
          end
          parts[#parts + 1] = encoded
        else
          local rep = ESCAPE_MAP[esc]
          if not rep then
            fail()
          end
          parts[#parts + 1] = rep
          pos = p + 2
        end
      else
        fail()
      end
    end
  end

  local function parse_number()
    local start = pos
    if text:byte(pos) == 45 then
      pos = pos + 1
    end
    local b = text:byte(pos)
    if b == 48 then
      pos = pos + 1
    elseif b and b >= 49 and b <= 57 then
      repeat
        pos = pos + 1
        b = text:byte(pos)
      until not (b and b >= 48 and b <= 57)
    else
      fail()
    end
    if text:byte(pos) == 46 then
      pos = pos + 1
      b = text:byte(pos)
      if not (b and b >= 48 and b <= 57) then
        fail()
      end
      repeat
        pos = pos + 1
        b = text:byte(pos)
      until not (b and b >= 48 and b <= 57)
    end
    b = text:byte(pos)
    if b == 101 or b == 69 then
      pos = pos + 1
      b = text:byte(pos)
      if b == 43 or b == 45 then
        pos = pos + 1
      end
      b = text:byte(pos)
      if not (b and b >= 48 and b <= 57) then
        fail()
      end
      repeat
        pos = pos + 1
        b = text:byte(pos)
      until not (b and b >= 48 and b <= 57)
    end
    local token = text:sub(start, pos - 1)
    local value = assert(tonumber(token))
    if not is_finite_number(value) then
      fail()
    end
    return value
  end

  ---@type fun(depth: integer): any
  local parse_value

  local function parse_object(depth)
    if depth > max_depth then
      fail()
    end
    pos = pos + 1
    local obj = setmetatable({}, OBJECT_MT)
    skip_ws()
    if text:byte(pos) == 125 then
      pos = pos + 1
      return obj
    end
    local count = 0
    while true do
      count = count + 1
      if count > max_items then
        fail()
      end
      skip_ws()
      if text:byte(pos) ~= 34 then
        fail()
      end
      local key = parse_string()
      if obj[key] ~= nil then
        fail()
      end
      skip_ws()
      if text:byte(pos) ~= 58 then
        fail()
      end
      pos = pos + 1
      obj[key] = parse_value(depth + 1)
      skip_ws()
      local b = text:byte(pos)
      if b == 44 then
        pos = pos + 1
      elseif b == 125 then
        pos = pos + 1
        return obj
      else
        fail()
      end
    end
  end

  local function parse_array(depth)
    if depth > max_depth then
      fail()
    end
    pos = pos + 1
    local arr = setmetatable({}, ARRAY_MT)
    skip_ws()
    if text:byte(pos) == 93 then
      pos = pos + 1
      return arr
    end
    local count = 0
    while true do
      count = count + 1
      if count > max_items then
        fail()
      end
      arr[count] = parse_value(depth + 1)
      skip_ws()
      local b = text:byte(pos)
      if b == 44 then
        pos = pos + 1
      elseif b == 93 then
        pos = pos + 1
        return arr
      else
        fail()
      end
    end
  end

  parse_value = function(depth)
    if depth > max_depth then
      fail()
    end
    skip_ws()
    local b = text:byte(pos)
    if not b then
      fail()
    end
    if b == 123 then
      return parse_object(depth)
    elseif b == 91 then
      return parse_array(depth)
    elseif b == 34 then
      return parse_string()
    elseif b == 116 then
      if text:sub(pos, pos + 3) ~= "true" then
        fail()
      end
      pos = pos + 4
      return true
    elseif b == 102 then
      if text:sub(pos, pos + 4) ~= "false" then
        fail()
      end
      pos = pos + 5
      return false
    elseif b == 110 then
      if text:sub(pos, pos + 3) ~= "null" then
        fail()
      end
      pos = pos + 4
      return NULL
    elseif b == 45 or (b >= 48 and b <= 57) then
      return parse_number()
    end
    fail()
  end

  local ok, value = pcall(function()
    local parsed = parse_value(0)
    skip_ws()
    if pos <= len then
      fail()
    end
    return parsed
  end)
  if not ok then
    return nil, "malformed_wire"
  end
  return value, nil
end

return M
