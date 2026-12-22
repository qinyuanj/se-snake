package.path = table.concat({
  "./?.lua",
  "./?/init.lua",
  package.path,
}, ";")

-- require 加载的 tests/support 模块以 _G 为 _ENV，busted 的文件级环境覆盖不到它们。
-- 与 busted 导出给测试文件的 assert 保持同一 luassert 实例，避免 support 断言退化为原生函数。
_G.assert = require("luassert")

return function()
  return true
end
