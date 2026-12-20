-- 客户端 UI 工具包门面：仅导出纯 Lua 视图模型与可注入节点的面板，不直接访问引擎。
local HudModel = require("client.arena_panels.hud_model")
local HudPanel = require("client.arena_panels.hud_panel")
local ColorModel = require("client.arena_panels.color_model")
local ColorPanel = require("client.arena_panels.color_panel")
local LeaderboardModel = require("client.arena_panels.leaderboard_model")
local LeaderboardPanel = require("client.arena_panels.leaderboard_panel")
local ReviveModel = require("client.arena_panels.revive_model")
local RevivePanel = require("client.arena_panels.revive_panel")
local LayoutUtil = require("client.arena_panels.layout_util")

return {
  HudModel = HudModel,
  HudPanel = HudPanel,
  ColorModel = ColorModel,
  ColorPanel = ColorPanel,
  LeaderboardModel = LeaderboardModel,
  LeaderboardPanel = LeaderboardPanel,
  ReviveModel = ReviveModel,
  RevivePanel = RevivePanel,
  LayoutUtil = LayoutUtil,
}
