-- 客户端 UI 工具包门面：仅导出可注入节点的面板与布局/Token 工具，不直接访问引擎。
local HudPanel = require("client.arena_panels.hud_panel")
local ColorPanel = require("client.arena_panels.color_panel")
local LeaderboardPanel = require("client.arena_panels.leaderboard_panel")
local RevivePanel = require("client.arena_panels.revive_panel")
local GmPanel = require("client.arena_panels.gm_panel")
local LayoutUtil = require("client.arena_panels.layout_util")
local Tokens = require("client.arena_panels.ui_tokens")
local Layout = require("client.arena_panels.ui_layout")

return {
  HudPanel = HudPanel,
  skill_name = require("client.arena_panels.hud_config").skill_name,
  ColorPanel = ColorPanel,
  LeaderboardPanel = LeaderboardPanel,
  RevivePanel = RevivePanel,
  GmPanel = GmPanel,
  LayoutUtil = LayoutUtil,
  Tokens = Tokens,
  Layout = Layout,
}
