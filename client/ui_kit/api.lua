-- 客户端 UI 工具包门面：仅导出纯 Lua 视图模型与可注入节点的面板，不直接访问引擎。
local HudModel = require("client.ui_kit.hud_model")
local HudPanel = require("client.ui_kit.hud_panel")
local ReviveModel = require("client.ui_kit.revive_model")
local RevivePanel = require("client.ui_kit.revive_panel")

return {
  HudModel = HudModel,
  HudPanel = HudPanel,
  ReviveModel = ReviveModel,
  RevivePanel = RevivePanel,
}
