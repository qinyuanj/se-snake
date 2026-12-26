-- 共享 Lua 词法切分与短字符串解码原语：纯标准库零 luarocks 依赖，裸 Lua 5.4 与 CI 均可直载。
local M = {}

local SIMPLE_ESCAPES = {
  a = "\a", b = "\b", f = "\f", n = "\n", r = "\r", t = "\t", v = "\v",
  ["\\"] = "\\", ['"'] = '"', ["'"] = "'",
}
local cache = {}

---@param raw string 不含首尾引号的短字符串内容
---@return string?, string?
function M.decode_short_string(raw)
  local out, i, n = {}, 1, #raw
  while i <= n do
    local bs = raw:find("\\", i, true)
    if not bs then
      out[#out + 1] = raw:sub(i)
      break
    end
    if bs > i then out[#out + 1] = raw:sub(i, bs - 1) end
    local esc = raw:sub(bs + 1, bs + 1)
    local ch, next_i = SIMPLE_ESCAPES[esc], bs + 2
    if ch ~= nil then
      out[#out + 1] = ch
    elseif esc == "z" then
      next_i = select(2, raw:find("^%s*", bs + 2)) + 1
    elseif esc == "x" then
      local hex = raw:sub(bs + 2, bs + 3)
      if not hex:match("^%x%x$") then return nil, "非法两位十六进制转义" end
      out[#out + 1], next_i = string.char(tonumber(hex, 16)), bs + 4
    elseif esc == "u" and raw:sub(bs + 2, bs + 2) == "{" then
      local close = raw:find("}", bs + 3, true)
      local hex = close and raw:sub(bs + 3, close - 1) or ""
      local cp = hex:match("^%x+$") and tonumber(hex, 16) or nil
      if not cp or cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF) then return nil, "非法 Unicode 码点转义" end
      local ok, c = pcall(utf8.char, cp)
      if not ok then return nil, "Unicode 码点无法编码" end
      out[#out + 1], next_i = c, close + 1
    elseif esc == "\n" or esc == "\r" then
      out[#out + 1] = "\n"
      if esc == "\r" and raw:sub(bs + 2, bs + 2) == "\n" then next_i = bs + 3 end
    elseif esc:match("^%d$") then
      local digits = raw:sub(bs + 1):match("^%d%d?%d?")
      local val = tonumber(digits, 10)
      if not val or val > 255 then return nil, "十进制字节转义超出 0..255" end
      out[#out + 1], next_i = string.char(val), bs + 1 + #digits
    else
      return nil, "未知或截断的转义序列"
    end
    i = next_i
  end
  return table.concat(out)
end

local function find_short_end(src, start, qb)
  local pat, j, n = (qb == 34) and '["\\]' or "['\\]", start + 1, #src
  while j <= n do
    local hit = src:find(pat, j)
    if not hit or src:byte(hit) ~= 92 then return hit end
    j = hit + 2
  end
end

local function match_long(src, pos)
  local eq = src:match("^%[(=*)%[", pos)
  if eq == nil then return nil end
  local bs = pos + 2 + #eq
  local cs, ce = src:find("]" .. eq .. "]", bs, true)
  return bs, cs, ce
end

function M.scan(src)
  if cache[src] ~= nil then return cache[src] end
  local both, no_c, lits, cmts, i, n, plain, line, unclosed = {}, {}, {}, {}, 1, #src, 1, 1, false

  local function flush(upto)
    if upto < plain then return end
    local text = src:sub(plain, upto)
    both[#both + 1], no_c[#no_c + 1] = text, text
    line = line + select(2, text:gsub("\n", ""))
  end

  local function emit(stop, is_c)
    flush(i - 1)
    local sl, raw = line, src:sub(i, stop)
    local masked = raw:gsub("[^\n]", " ")
    both[#both + 1], no_c[#no_c + 1] = masked, is_c and masked or raw
    line = line + select(2, raw:gsub("\n", ""))
    i, plain = stop + 1, stop + 1
    return raw, sl
  end

  while i <= n do
    local ni = src:find("[-\"'%[]", i)
    if not ni then break end
    i = ni
    local b = src:byte(i)
    if b == 45 and src:byte(i + 1) == 45 then
      local bs, _, ce = match_long(src, i + 2)
      local blk = bs ~= nil
      if blk and not ce then unclosed = true end
      local raw, sl = emit(blk and (ce or n) or ((src:find("\n", i, true) or (n + 1)) - 1), true)
      local body = blk and raw:gsub("^%-%-%[=*%[", ""):gsub("%]=*%]$", "") or raw
      cmts[#cmts + 1] = { line = sl, endLine = line, block = blk, raw = raw, text = body }
    elseif b == 34 or b == 39 then
      local stop = find_short_end(src, i, b)
      if stop then lits[#lits + 1] = src:sub(i + 1, stop - 1) else unclosed = true end
      emit(stop or n, false)
    elseif b == 91 then
      local bs, cs, ce = match_long(src, i)
      if bs then
        if ce then lits[#lits + 1] = src:sub(bs, cs - 1) else unclosed = true end
        emit(ce or n, false)
      else i = i + 1 end
    else i = i + 1 end
  end
  flush(n)
  local res = { code = table.concat(both), noComments = table.concat(no_c),
    literals = lits, comments = cmts, unclosed = unclosed }
  cache[src] = res
  return res
end

function M.skip_space(src, pos) return select(2, src:find("^[ \t\r\n]*", pos)) + 1 end

function M.read_string_literal(src, pos)
  local first = src:byte(pos)
  if first == 34 or first == 39 then
    local stop = find_short_end(src, pos, first)
    local dec = stop and M.decode_short_string(src:sub(pos + 1, stop - 1)) or nil
    if dec ~= nil then return dec, stop + 1 end
    return nil, pos
  end
  local bs, cs, ce = match_long(src, pos)
  if bs and cs then return src:sub(bs, cs - 1):gsub("^\n", ""), ce + 1 end
  return nil, pos
end

return M
