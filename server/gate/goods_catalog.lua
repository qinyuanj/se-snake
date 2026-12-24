-- 平台正式商品 RawId 单一真源：服务端宿主适配、离线假宿主与实机服务端只读探针共同读取。
-- 仅依赖零引擎依赖的协议门面，确保在服务端沙箱与 exec 同步求值环境中均可安全加载。
local Protocol = require("common.arena_messages.api").Protocol

-- 已在平台商店上架并通过实机 GetGoodsInfo 核对的正式商品 RawId，更换时仅需修改本表。
local RAW_ID_BY_PRODUCT = {
  [Protocol.UPGRADES.SNAKE_BODY] = "ayx0SFBQdmOAyYV8",
  [Protocol.UPGRADES.SPEED] = "ayx0SVBQdmOAyYV9",
  [Protocol.UPGRADES.SIZE] = "ayx0SlBQdmOAyYV+",
  [Protocol.UPGRADES.MAGNET] = "ayx0S1BQdmOAyYV/",
  [Protocol.UPGRADES.REVIVE_TIME_CARD] = "ayx0TFBQdmOAyYWA",
  [Protocol.REVIVE_MODES.KEEP_REVIVE] = "ayx0WlBQdmOAyYWG",
  [Protocol.REVIVE_MODES.PARADISE_COIN] = "ayx0W1BQdmOAyYWH",
}

---@type table<string, string>
local raw_ids = setmetatable({}, {
  __index = RAW_ID_BY_PRODUCT,
  __newindex = function(_, key)
    error("正式商品目录为只读映射，禁止修改字段: " .. tostring(key), 2)
  end,
  __len = function()
    local count = 0
    for _ in pairs(RAW_ID_BY_PRODUCT) do
      count = count + 1
    end
    return count
  end,
  -- __pairs 经闭包迭代底表并返回 nil state，不向调用方泄漏底表引用。
  __pairs = function()
    return function(_, key)
      return next(RAW_ID_BY_PRODUCT, key)
    end, nil, nil
  end,
  __metatable = false,
})

local GoodsCatalog = {
  raw_ids = raw_ids,
}

-- 按商品键查询平台正式 RawId；未知商品键返回 nil。
---@param product string
---@return string?
function GoodsCatalog.get_raw_id(product)
  return RAW_ID_BY_PRODUCT[product]
end

-- 返回按商品键排序的独立条目数组副本，供预注册与只读可达性探针逐项遍历并安全序列化返回。
---@return { product: string, raw_id: string }[]
function GoodsCatalog.list()
  local entries = {}
  for product, raw_id in pairs(RAW_ID_BY_PRODUCT) do
    entries[#entries + 1] = { product = product, raw_id = raw_id }
  end
  table.sort(entries, function(a, b)
    return a.product < b.product
  end)
  return entries
end

return GoodsCatalog
