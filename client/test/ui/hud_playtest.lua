-- 战斗 HUD 自测：选色入场后 HUD、操控键、榜单开关、GM 入口（按 DevConfig 分叉）及多画幅几何。
---@type any
local RunService = game:GetService("RunService")
if RunService == nil or not RunService:IsStudio() then return end

local Kernel = require("common.arena_rules.api")
local TF = require("client.test.ui.ui_playtest_framework")
local PH = require("client.test.ui.playtest_helpers")

local STAT_ROWS = { "score", "segments", "speed", "size", "magnet" }
local HUD_CONTROLS = { "hud_card_bg", "hud_status_bg", "joystick_move", "btn_cast_skill", "btn_toggle_leaderboard" }
local GM_ENABLED = Kernel.DevConfig.GM_ENABLED == true

local function rects_disjoint(a, b)
  return (a.Position.x + a.Size.x <= b.Position.x + 1) or (b.Position.x + b.Size.x <= a.Position.x + 1)
    or (a.Position.y + a.Size.y <= b.Position.y + 1) or (b.Position.y + b.Size.y <= a.Position.y + 1)
end

local steps = PH.enter_arena_steps(0.8, 2.0, { immortal = 120, check_hidden = "color_modal_bg" }, {
  TF.scene("战斗 HUD 结构、GM 分叉与屏幕几何"),
  { name = "check_hud_and_controls", delay = 0.5, fn = function(r)
    PH.assert_visible_all(r, "", nil, { "hud_card_bg", "hud_status_bg" })
    for _, key in ipairs(STAT_ROWS) do
      PH.assert_visible_all(r, "", nil, { "stat_" .. key .. "_caption", "stat_" .. key .. "_value" }, 12)
    end
    r:assertText("stat_score_caption_text", TF.findNode("stat_score_caption"), "积分")
    r:assertText("stat_segments_caption_text", TF.findNode("stat_segments_caption"), "蛇身节")
    local gm_toggle, hud_card = TF.findNode("gm_toggle"), TF.findNode("hud_card_bg")
    if GM_ENABLED then
      PH.assert_visible_all(r, "", nil, { "gm_toggle" })
      PH.assert_font_min(r, "gm_toggle_label", TF.findNode("gm_toggle_text"), 12)
      -- ADR-0004：GM 入口锚在左侧 HUD 统计卡右侧、与 HUD 同顶对齐，并避让榜单开关与摇杆/技能键。
      if gm_toggle ~= nil and hud_card ~= nil then
        r:assert("gm_toggle_right_of_hud", gm_toggle.Position.x >= hud_card.Position.x + hud_card.Size.x - 1)
        r:assertInRange("gm_toggle_top_aligned_with_hud",
          gm_toggle.Position.y + gm_toggle.Size.y, hud_card.Position.y + hud_card.Size.y, 2.0)
        for _, other in ipairs({ "btn_toggle_leaderboard", "joystick_move", "btn_cast_skill" }) do
          local node = TF.findNode(other)
          r:assert("gm_toggle_disjoint_" .. other, node ~= nil and rects_disjoint(gm_toggle, node))
        end
      end
    else
      r:assert("gm_toggle_absent_in_prod", gm_toggle == nil)
      r:assert("gm_drawer_absent_in_prod", TF.findNode("gm_drawer") == nil)
    end
    local dev = assert(TF.euiManager, "no euiManager"):GetDeviceResolution()
    local rs, names = assert(TF.rootNode, "no rootNode").Size, { table.unpack(HUD_CONTROLS) }
    if GM_ENABLED then names[#names + 1] = "gm_toggle" end
    PH.assert_visible_all(r, "shot", nil, names)
    for _, name in ipairs(names) do
      local node = TF.findNode(name)
      PH.assert_inside(r, node, nil, name .. "_screen")
      PH.log_node_geom(name, node)
    end
    local skill, joy = TF.findNode("btn_cast_skill"), TF.findNode("joystick_move")
    if skill ~= nil then r:assert("skill_button_size_ok", skill.Size.x >= 48 and skill.Size.y >= 48) end
    if joy ~= nil then r:assert("joystick_size_ok", joy.Size.x >= 96) end
    for _, label in ipairs({ "btn_cast_skill_text", "btn_toggle_leaderboard_text" }) do
      local node = TF.findNodeOrFail(r, label, label)
      PH.assert_font_min(r, label, node, 12)
      PH.log_node_geom(label, node)
    end
    print(string.format("[TEST:GEOM] hud_viewport resolution=%sx%s root=%sx%s", dev.x, dev.y, rs.x, rs.y))
  end },
  TF.screenshotStep("hud"),
})

TF.runSteps(TF.createRunner("hud_panel"), steps)
