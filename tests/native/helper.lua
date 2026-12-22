package.path = table.concat({
  "./?.lua",
  "./?/init.lua",
  package.path,
}, ";")

-- require 加载的 tests/support 模块以 _G 为 _ENV，busted 的文件级环境覆盖不到它们。
-- 与 busted 导出给测试文件的 assert 保持同一 luassert 实例，避免 support 断言退化为原生函数。
_G.assert = require("luassert")

-- luassert 的 deepcompare 用 next 遍历原始键，会把 __metatable = false 的只读快照代理当成空表 {}，
-- 导致 are.same({}, 非空快照字段) 恒真。比较前把这类空原始键代理物化为普通表，只影响 same 不影响 equal。
local luassert_util = require("luassert.util")
if not luassert_util.__proxy_materialize_wrapped then
  local raw_deepcompare = luassert_util.deepcompare
  local function materialize(value, seen)
    if type(value) ~= "table" or getmetatable(value) ~= false or next(value) ~= nil then
      return value
    end
    seen = seen or {}
    if seen[value] ~= nil then
      return seen[value]
    end
    local out = {}
    seen[value] = out
    for key, item in pairs(value) do
      out[materialize(key, seen)] = materialize(item, seen)
    end
    return out
  end
  luassert_util.deepcompare = function(t1, t2, ...)
    return raw_deepcompare(materialize(t1), materialize(t2), ...)
  end
  luassert_util.__proxy_materialize_wrapped = true
end

return function()
  return true
end
