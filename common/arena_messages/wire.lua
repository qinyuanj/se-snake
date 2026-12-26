-- 安全 JSON 线格式：只解析数据字面量，不执行任何代码。
local M = {}

local ARRAY_MT, OBJECT_MT = { __json_type = "array" }, { __json_type = "object" }
local NULL = setmetatable({}, { __json_type = "null" })
local ESCAPE_MAP = { ['"'] = '"', ["\\"] = "\\", ["/"] = "/", b = "\b", f = "\f", n = "\n", r = "\r", t = "\t" }
local ESCAPE_OUT = { ['"'] = '\\"', ["\\"] = "\\\\", ["\b"] = "\\b", ["\f"] = "\\f", ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t" }
local FLOAT_FORMATS = { "%.14g", "%.15g", "%.16g", "%.17g" }
local LITERALS = { [116] = { "true", true }, [102] = { "false", false }, [110] = { "null", NULL } }

M.array_mt, M.object_mt, M.null, M.ESCAPE_OUT = ARRAY_MT, OBJECT_MT, NULL, ESCAPE_OUT

local function utf8_char(cp)
  if cp <= 0x7F then return string.char(cp) end
  if cp <= 0x7FF then return string.char(0xC0 | (cp >> 6), 0x80 | (cp & 0x3F)) end
  if cp <= 0xFFFF then return string.char(0xE0 | (cp >> 12), 0x80 | ((cp >> 6) & 0x3F), 0x80 | (cp & 0x3F)) end
  if cp <= 0x10FFFF then
    return string.char(0xF0 | (cp >> 18), 0x80 | ((cp >> 12) & 0x3F), 0x80 | ((cp >> 6) & 0x3F), 0x80 | (cp & 0x3F))
  end
  return nil
end

local function is_finite_number(value) return value == value and value ~= math.huge and value ~= -math.huge end
M.is_finite_number = is_finite_number

function M.is_integer_in_range(value, min_value, max_value)
  return type(value) == "number" and is_finite_number(value)
    and math.floor(value) == value and value >= min_value and value <= max_value
end

local function escape_char(ch) return ESCAPE_OUT[ch] or string.format("\\u%04x", ch:byte()) end
function M.escape_string(value) return '"' .. value:gsub('["\\\0-\31]', escape_char) .. '"' end

function M.format_number(value)
  if math.type(value) == "integer" then return string.format("%d", value) end
  if not is_finite_number(value) then return nil end
  if value == 0 then return "0" end
  for i = 1, #FLOAT_FORMATS do
    local text = string.format(FLOAT_FORMATS[i], value)
    if tonumber(text) == value then return text end
  end
  return string.format("%.17g", value)
end

function M.parse(text, opts)
  if type(text) ~= "string" then return nil, "malformed_wire" end
  local max_depth = (opts and opts.max_depth) or 32
  local max_items = (opts and opts.max_items) or 4096
  local len, pos = #text, 1

  ---@return never
  local function fail() error("malformed_wire", 0) end

  local function skip_ws()
    local _, ws_end = text:find("^[ \t\r\n]+", pos)
    if ws_end then pos = ws_end + 1 end
  end

  local function read_hex4(at)
    local hex = text:sub(at, at + 3)
    if #hex ~= 4 or not hex:match("^%x%x%x%x$") then fail() end
    return assert(tonumber(hex, 16))
  end

  local function parse_string()
    pos = pos + 1
    local parts = {}
    while true do
      local p = text:find('["\\%c]', pos)
      if not p then fail() end
      if p > pos then parts[#parts + 1] = text:sub(pos, p - 1) end
      local b = text:byte(p)
      if b == 34 then
        pos = p + 1
        return table.concat(parts)
      end
      if b ~= 92 then fail() end
      local esc = text:sub(p + 1, p + 1)
      if esc == "u" then
        local cp = read_hex4(p + 2)
        if cp >= 0xD800 and cp <= 0xDBFF then
          if text:sub(p + 6, p + 7) ~= "\\u" then fail() end
          local low = read_hex4(p + 8)
          if low < 0xDC00 or low > 0xDFFF then fail() end
          cp = 0x10000 + ((cp - 0xD800) << 10) + (low - 0xDC00)
          pos = p + 12
        elseif cp >= 0xDC00 and cp <= 0xDFFF then
          fail()
        else
          pos = p + 6
        end
        local encoded = utf8_char(cp)
        if not encoded then fail() end
        parts[#parts + 1] = encoded
      else
        local rep = ESCAPE_MAP[esc]
        if not rep then fail() end
        parts[#parts + 1] = rep
        pos = p + 2
      end
    end
  end

  -- 严格按 RFC 8259 校验数字语法：拒绝前导零、缺失小数/指数数字及非有限值。
  local function parse_number()
    local _, e = text:find("^-?0", pos)
    if e then
      local nb = text:byte(e + 1)
      if nb and nb >= 48 and nb <= 57 then fail() end
    else
      _, e = text:find("^-?[1-9]%d*", pos)
      if not e then fail() end
    end
    if text:byte(e + 1) == 46 then
      _, e = text:find("^%.%d+", e + 1)
      if not e then fail() end
    end
    local eb = text:byte(e + 1)
    if eb == 101 or eb == 69 then
      _, e = text:find("^[eE][+-]?%d+", e + 1)
      if not e then fail() end
    end
    local value = tonumber(text:sub(pos, e))
    if not value or not is_finite_number(value) then fail() end
    pos = e + 1
    return value
  end

  ---@type fun(depth: integer): any
  local parse_value

  local function parse_container(depth, is_obj)
    if depth > max_depth then fail() end
    local close_byte = is_obj and 125 or 93
    pos = pos + 1
    local container = setmetatable({}, is_obj and OBJECT_MT or ARRAY_MT)
    skip_ws()
    if text:byte(pos) == close_byte then
      pos = pos + 1
      return container
    end
    local count = 0
    while true do
      count = count + 1
      if count > max_items then fail() end
      if is_obj then
        skip_ws()
        if text:byte(pos) ~= 34 then fail() end
        local key = parse_string()
        if container[key] ~= nil then fail() end
        skip_ws()
        if text:byte(pos) ~= 58 then fail() end
        pos = pos + 1
        container[key] = parse_value(depth + 1)
      else
        container[count] = parse_value(depth + 1)
      end
      skip_ws()
      local b = text:byte(pos)
      if b == 44 then
        pos = pos + 1
      elseif b == close_byte then
        pos = pos + 1
        return container
      else
        fail()
      end
    end
  end

  parse_value = function(depth)
    if depth > max_depth then fail() end
    skip_ws()
    local b = text:byte(pos)
    if not b then fail() end
    if b == 123 then return parse_container(depth, true) end
    if b == 91 then return parse_container(depth, false) end
    if b == 34 then return parse_string() end
    local lit = LITERALS[b]
    if lit then
      local tok = lit[1]
      if text:sub(pos, pos + #tok - 1) ~= tok then fail() end
      pos = pos + #tok
      return lit[2]
    end
    if b == 45 or (b >= 48 and b <= 57) then return parse_number() end
    fail()
  end

  local ok, value = pcall(function()
    local parsed = parse_value(0)
    skip_ws()
    if pos <= len then fail() end
    return parsed
  end)
  if not ok then return nil, "malformed_wire" end
  return value, nil
end

return M
