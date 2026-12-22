-- client/test/ui/api.lua：试玩自测资产模块门面。
--
-- 本目录只存放 Studio 试玩自测框架与分场景自测脚本，不注册到公共 unit/integration/E2E 入口；
-- 跨目录引用只允许经本门面，目录内部脚本之间可直接互相 require。
local Api = {}

---取试玩自测框架模块（Studio 外返回空表）。
---@return table
function Api.framework()
  return require("client.test.ui.ui_playtest_framework")
end

return Api
