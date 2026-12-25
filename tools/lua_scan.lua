-- 共享 Lua 词法切分原语：纯标准库 + tools/lua_literal，裸 Lua 5.4 与 CI 工具链均可直接加载。
-- 只提供词法事实（代码掩码、字面量、注释与位置读取）；各调用方保留独立的规则谓词与断言。
local lua_literal = require("tools.lua_literal")

local M = {}
M.decode_short_string = lua_literal.decode_short_string

local BYTE_DASH = string.byte("-")
local BYTE_DQUOTE = string.byte('"')
local BYTE_SQUOTE = string.byte("'")
local BYTE_BACKSLASH = string.byte("\\")
local BYTE_LBRACKET = string.byte("[")

local cache = {}

local function count_newlines(src, a, b)
  if b < a then return 0 end
  local _, count = src:sub(a, b):gsub("\n", "")
  return count
end

function M.scan(src)
  local hit = cache[src]
  if hit ~= nil then return hit end
  local both, no_comments, literals, comments = {}, {}, {}, {}
  local i, n = 1, #src
  local plain = 1
  local line = 1
  local unclosed = false

  local function flush(upto)
    if upto >= plain then
      local text = src:sub(plain, upto)
      both[#both + 1] = text
      no_comments[#no_comments + 1] = text
      line = line + count_newlines(src, plain, upto)
    end
  end

  while i <= n do
    local next_i = src:find("[-\"'%[]", i)
    if not next_i then break end
    i = next_i
    local b = src:byte(i)
    if b == BYTE_DASH then
      if i < n and src:byte(i + 1) == BYTE_DASH then
        flush(i - 1)
        local eq = src:match("^%-%-%[(=*)%[", i)
        local e
        local is_block = eq ~= nil
        if is_block then
          local close = "]" .. eq .. "]"
          local _, found = src:find(close, i + 4 + #eq, true)
          if not found then unclosed = true end
          e = found or n
        else
          local nl = src:find("\n", i, true)
          e = nl and (nl - 1) or n
        end
        local raw = src:sub(i, e)
        local start_line = line
        local end_line = line + count_newlines(src, i, e)
        local body = is_block and raw:gsub("^%-%-%[=*%[", ""):gsub("%]=*%]$", "") or raw
        comments[#comments + 1] = {
          line = start_line, endLine = end_line, block = is_block, raw = raw, text = body,
        }
        line = end_line
        local masked = raw:gsub("[^\n]", " ")
        both[#both + 1] = masked
        no_comments[#no_comments + 1] = masked
        i = e + 1
        plain = i
      else
        i = i + 1
      end
    elseif b == BYTE_DQUOTE or b == BYTE_SQUOTE then
      flush(i - 1)
      local j = i + 1
      local closed = false
      local pat = (b == BYTE_DQUOTE) and '["\\]' or "['\\]"
      while j <= n do
        local str_hit = src:find(pat, j)
        if not str_hit then break end
        if src:byte(str_hit) == BYTE_BACKSLASH then
          j = str_hit + 2
        else
          j = str_hit
          closed = true
          break
        end
      end
      if closed then
        literals[#literals + 1] = src:sub(i + 1, j - 1)
      else
        unclosed = true
      end
      local stop = closed and j or n
      line = line + count_newlines(src, i, stop)
      both[#both + 1] = src:sub(i, stop):gsub("[^\n]", " ")
      no_comments[#no_comments + 1] = src:sub(i, stop)
      i = stop + 1
      plain = i
    elseif b == BYTE_LBRACKET then
      local eq = src:match("^%[(=*)%[", i)
      if eq ~= nil then
        flush(i - 1)
        local close = "]" .. eq .. "]"
        local s, e = src:find(close, i + 2 + #eq, true)
        if e ~= nil then
          literals[#literals + 1] = src:sub(i + 2 + #eq, s - 1)
        else
          unclosed = true
        end
        local stop = e or n
        line = line + count_newlines(src, i, stop)
        both[#both + 1] = src:sub(i, stop):gsub("[^\n]", " ")
        no_comments[#no_comments + 1] = src:sub(i, stop)
        i = stop + 1
        plain = i
      else
        i = i + 1
      end
    end
  end
  flush(n)

  local res = {
    code = table.concat(both),
    noComments = table.concat(no_comments),
    literals = literals,
    comments = comments,
    unclosed = unclosed,
  }
  cache[src] = res
  return res
end

function M.skip_space(src, position)
  local _, last = src:find("^[ \t\r\n]*", position)
  return last + 1
end

function M.read_string_literal(src, position)
  local first = src:byte(position)
  if first == BYTE_DQUOTE or first == BYTE_SQUOTE then
    local cursor = position + 1
    while cursor <= #src do
      local current = src:byte(cursor)
      if current == BYTE_BACKSLASH then
        cursor = cursor + 2
      elseif current == first then
        local decoded = lua_literal.decode_short_string(src:sub(position + 1, cursor - 1))
        if decoded == nil then return nil, position end
        return decoded, cursor + 1
      else
        cursor = cursor + 1
      end
    end
    return nil, position
  end
  local equals = src:match("^%[(=*)%[", position)
  if equals ~= nil then
    local close = "]" .. equals .. "]"
    local close_start, close_end = src:find(close, position + 2 + #equals, true)
    if close_start ~= nil then
      local value = src:sub(position + 2 + #equals, close_start - 1)
      if value:sub(1, 1) == "\n" then value = value:sub(2) end
      return value, close_end + 1
    end
  end
  return nil, position
end

return M
