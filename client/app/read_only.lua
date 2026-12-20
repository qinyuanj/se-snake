-- 公开投影门面的只读包装：外部只能读取内部缓冲，不能通过写入污染投影状态。
local READ_ONLY_ERROR_PREFIX = "只读视图，禁止修改字段: "

local ReadOnly = {}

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
