-- 客户端 UI 工具包门面：仅导出可注入节点的面板与布局/Token 工具，不直接访问引擎。
local PanelBase = require("client.arena_panels.panel_base")
local Tokens = require("client.arena_panels.ui_tokens")
local Layout = require("client.arena_panels.ui_layout")

return {
  HudPanel = require("client.arena_panels.hud_panel"),
  skill_name = PanelBase.skill_name,
  ColorPanel = require("client.arena_panels.color_panel"),
  LeaderboardPanel = require("client.arena_panels.leaderboard_panel"),
  RevivePanel = require("client.arena_panels.revive_panel"),
  GmPanel = require("client.arena_panels.gm_panel"),
  LayoutUtil = Layout.Util,
  Tokens = Tokens,
  Layout = Layout,
}
