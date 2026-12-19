-- Lua 把解释器记在 arg 的负索引，但位置随启动选项前移：
--   lua s.lua            -> arg[-1]
--   lua -e 语句 s.lua     -> arg[-3]（arg[-1] 是语句原文，arg[-2] 是 "-e"）
--   lua -lluacov s.lua   -> arg[-2]（arg[-1] 是 "-lluacov"）
-- 只读 arg[-1] 会在带启动选项时把语句原文当解释器，因此向前查找真实可执行文件。
local M = {}

local MAX_BACK = 8

local function looks_like_exe(value)
  if type(value) ~= "string" or value == "" or value:match("^%-") then
    return false
  end
  local file = io.open(value, "rb")
  if not file then
    return false
  end
  file:close()
  return true
end

function M.path()
  for index = -1, -MAX_BACK, -1 do
    if looks_like_exe(arg[index]) then
      return arg[index]
    end
  end
  return "lua"
end

return M
