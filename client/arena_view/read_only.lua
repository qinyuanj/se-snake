-- 公开视觉反馈门面的只读包装：调用方不可回写模型内部状态或渲染描述。
local READ_ONLY_ERROR_PREFIX = "视觉反馈只读视图，禁止修改字段: "

local ReadOnly = {}

function ReadOnly.wrap(backing)
  local proxy = {}
  local function iterate(_, key)
    return next(backing, key)
  end
  return setmetatable(proxy, {
    __index = backing,
    __newindex = function(_, key)
      error(READ_ONLY_ERROR_PREFIX .. tostring(key), 2)
    end,
    __len = function()
      return #backing
    end,
    __pairs = function()
      return iterate, proxy, nil
    end,
    __metatable = false,
  })
end

return ReadOnly
