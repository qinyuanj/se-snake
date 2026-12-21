-- 客户端 UI 只读视图包装：外部只能读取内部预分配表，不能写入污染视图模型。
local READ_ONLY_ERROR_PREFIX = "只读视图，禁止修改字段: "

local ReadOnly = {}

---@param backing table
---@return table
function ReadOnly.wrap(backing)
  return setmetatable({}, {
    __index = backing,
    __newindex = function(_, key)
      error(READ_ONLY_ERROR_PREFIX .. tostring(key), 2)
    end,
    __len = function()
      return #backing
    end,
    __pairs = function()
      return next, backing, nil
    end,
    __metatable = false,
  })
end

return ReadOnly
