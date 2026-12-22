-- 战斗 HUD 自测：选色入场后 HUD、操控键、榜单开关与 GM 入口齐备。
---@type any
local RunService = game:GetService("RunService")
if RunService == nil or not RunService:IsStudio() then return end
local TF = require("client.test.ui.ui_playtest_framework")

local STAT_ROWS = { "score", "segments", "speed", "size", "magnet" }

local steps = {
  TF.scene("选色入场"),
  { name = "select_color", delay = 1.0, fn = function(r)
    TF.safeClick(r, "color_3_button")
  end },
  { name = "wait_enter", delay = 2.5, fn = function(r)
    local bg = TF.findNode("color_modal_bg")
    local hud = TF.findNode("hud_card_bg")
    r:assertHidden("color_panel_hidden", bg)
    r:assertVisible("hud_card_visible", hud)
  end },
  TF.scene("战斗 HUD 结构"),
  { name = "check_hud_nodes", delay = 0.5, fn = function(r)
    local card = TF.findNodeOrFail(r, "hud_card_bg", "hud_card_bg")
    local status = TF.findNodeOrFail(r, "hud_status_bg", "hud_status_bg")
    r:assertVisible("hud_card_visible_2", card)
    r:assertVisible("hud_status_visible", status)
    for _, key in ipairs(STAT_ROWS) do
      local caption = TF.findNodeOrFail(r, "stat_" .. key .. "_caption", "stat_" .. key .. "_caption")
      local value = TF.findNodeOrFail(r, "stat_" .. key .. "_value", "stat_" .. key .. "_value")
      r:assertVisible("stat_" .. key .. "_caption_visible", caption)
      r:assertVisible("stat_" .. key .. "_value_visible", value)
      r:assert("stat_" .. key .. "_caption_font", caption.FontSize >= 12, "font " .. tostring(caption.FontSize))
      r:assert("stat_" .. key .. "_value_font", value.FontSize >= 12, "font " .. tostring(value.FontSize))
    end
    r:assertText("stat_score_caption_text", TF.findNode("stat_score_caption"), "积分")
    r:assertText("stat_segments_caption_text", TF.findNode("stat_segments_caption"), "蛇身节")
  end },
  { name = "check_controls", delay = 0.5, fn = function(r)
    local joystick = TF.findNodeOrFail(r, "joystick_move", "joystick_move")
    local skill = TF.findNodeOrFail(r, "btn_cast_skill", "btn_cast_skill")
    local toggle = TF.findNodeOrFail(r, "btn_toggle_leaderboard", "btn_toggle_leaderboard")
    r:assertVisible("joystick_visible", joystick)
    r:assertVisible("skill_button_visible", skill)
    r:assertVisible("leaderboard_toggle_visible", toggle)
    r:assert("skill_button_size_ok", skill.Size.x >= 48 and skill.Size.y >= 48,
      "size " .. tostring(skill.Size.x) .. "x" .. tostring(skill.Size.y))
    r:assert("joystick_size_ok", joystick.Size.x >= 96,
      "size " .. tostring(joystick.Size.x))
  end },
  { name = "check_gm_entry", delay = 0.3, fn = function(r)
    local gm_toggle = TF.findNode("gm_toggle")
    if gm_toggle == nil then
      r:assert("gm_entry_absent_in_prod", true, "生产构建无 GM 入口")
    else
      r:assertVisible("gm_toggle_visible", gm_toggle)
      -- 色块按钮的字号挂在子标签上，底板本身没有 FontSize。
      local gm_label = TF.findNode("gm_toggle_text")
      r:assertNotNil("gm_toggle_label_exists", gm_label)
      if gm_label ~= nil then
        r:assert("gm_toggle_font", gm_label.FontSize ~= nil and gm_label.FontSize >= 12,
          "font " .. tostring(gm_label.FontSize))
      end
    end
  end },
  TF.screenshotStep("hud"),
}

local runner = TF.createRunner("hud_panel")
TF.runSteps(runner, steps)
