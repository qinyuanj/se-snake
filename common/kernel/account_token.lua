-- 账号标识协议安全编码：安全账号原样保留，真实 UserId 特殊字符映射到协议 token 字符集。
local MAX_ACCOUNT_ID_BYTES = 64
local PREFIX = "_b64_"
local SAFE_PATTERN = "^[A-Za-z0-9_.:@%-]+$"
local ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"

local M = {}

local function base64url(text)
  local out = {}
  local index = 1
  while index <= #text do
    local b1 = string.byte(text, index)
    local b2 = string.byte(text, index + 1)
    local b3 = string.byte(text, index + 2)
    local combined = b1 * 65536 + (b2 or 0) * 256 + (b3 or 0)
    local c1 = math.floor(combined / 262144) % 64 + 1
    local c2 = math.floor(combined / 4096) % 64 + 1
    out[#out + 1] = ALPHABET:sub(c1, c1)
    out[#out + 1] = ALPHABET:sub(c2, c2)
    if b2 ~= nil then
      local c3 = math.floor(combined / 64) % 64 + 1
      out[#out + 1] = ALPHABET:sub(c3, c3)
    end
    if b3 ~= nil then
      local c4 = combined % 64 + 1
      out[#out + 1] = ALPHABET:sub(c4, c4)
    end
    index = index + 3
  end
  return table.concat(out)
end

---@param raw any
---@return string?
function M.encode(raw)
  if raw == nil then
    return nil
  end
  local text = tostring(raw)
  if #text == 0 then
    return nil
  end
  if #text <= MAX_ACCOUNT_ID_BYTES
    and text:match(SAFE_PATTERN) ~= nil
    and text:sub(1, #PREFIX) ~= PREFIX
  then
    return text
  end
  local encoded = PREFIX .. base64url(text)
  if #encoded > MAX_ACCOUNT_ID_BYTES then
    return nil
  end
  return encoded
end

return M
