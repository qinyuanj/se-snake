-- Lua 短字符串字面量内容解码：供仓库守卫与 UI 词法守卫共用；畸形转义统一返回 nil, err。
local LuaLiteral = {}

local SIMPLE_ESCAPES = {
  a = "\a",
  b = "\b",
  f = "\f",
  n = "\n",
  r = "\r",
  t = "\t",
  v = "\v",
  ["\\"] = "\\",
  ['"'] = '"',
  ["'"] = "'",
}

---@param raw string 不含首尾引号的短字符串内容
---@return string?, string?
function LuaLiteral.decode_short_string(raw)
  local out = {}
  local i = 1
  while i <= #raw do
    local ch = raw:sub(i, i)
    if ch ~= "\\" then
      out[#out + 1] = ch
      i = i + 1
    else
      local escape = raw:sub(i + 1, i + 1)
      local mapped = SIMPLE_ESCAPES[escape]
      if mapped ~= nil then
        out[#out + 1] = mapped
        i = i + 2
      elseif escape == "z" then
        i = i + 2
        while i <= #raw and raw:sub(i, i):match("%s") do
          i = i + 1
        end
      elseif escape == "x" then
        local hex = raw:sub(i + 2, i + 3)
        if not hex:match("^%x%x$") then
          return nil, "非法两位十六进制转义"
        end
        out[#out + 1] = string.char(tonumber(hex, 16))
        i = i + 4
      elseif escape == "u" and raw:sub(i + 2, i + 2) == "{" then
        local close = raw:find("}", i + 3, true)
        local hex = close and raw:sub(i + 3, close - 1) or ""
        local codepoint = hex:match("^%x+$") and tonumber(hex, 16) or nil
        if codepoint == nil
          or codepoint > 0x10FFFF
          or (codepoint >= 0xD800 and codepoint <= 0xDFFF)
        then
          return nil, "非法 Unicode 码点转义"
        end
        local ok, char = pcall(utf8.char, codepoint)
        if not ok then
          return nil, "Unicode 码点无法编码"
        end
        out[#out + 1] = char
        i = close + 1
      elseif escape == "\n" then
        out[#out + 1] = "\n"
        i = i + 2
      elseif escape == "\r" then
        out[#out + 1] = "\n"
        i = raw:sub(i + 2, i + 2) == "\n" and i + 3 or i + 2
      elseif escape:match("^%d$") then
        local digits = raw:sub(i + 1):match("^%d%d?%d?")
        local value = tonumber(digits, 10)
        if value == nil or value > 255 then
          return nil, "十进制字节转义超出 0..255"
        end
        out[#out + 1] = string.char(value)
        i = i + 1 + #digits
      else
        return nil, "未知或截断的转义序列"
      end
    end
  end
  return table.concat(out)
end

return LuaLiteral
