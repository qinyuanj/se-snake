-- 查找当前 Lua 解释器路径：带 -e/-l 启动时 arg 负索引前移，向前探测可执行文件。
local M = {}

local function looks_like_exe(value)
  if type(value) ~= "string" or value == "" or value:match("^%-") then return false end
  local file = io.open(value, "rb")
  if not file then return false end
  file:close()
  return true
end

function M.path()
  for index = -1, -8, -1 do
    if looks_like_exe(arg[index]) then return arg[index] end
  end
  return "lua"
end

return M
