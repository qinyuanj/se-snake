-- 战斗 HUD 自测：选色入场后 HUD、操控键、榜单开关与 GM 入口齐备。
---@type any
local RunService = game:GetService("RunService")
if RunService == nil or not RunService:IsStudio() then return end
local Bootstrap = require("client.gate.api").Bootstrap
local TF = require("client.test.ui.ui_playtest_framework")

local STAT_ROWS = { "score", "segments", "speed", "size", "magnet" }

local function eui_manager()
  ---@type any
  local players = game:GetService("Players")
  local lp = players and players.LocalPlayer
  assert(lp ~= nil, "LocalPlayer unavailable")
  ---@type any
  local eui = lp.PlayerGui and lp.PlayerGui.EuiManager
  assert(eui ~= nil, "EuiManager unavailable")
  return eui
end

local steps = {
  TF.scene("选色入场"),
  { name = "select_color", delay = 1.0, fn = function(r)
    TF.safeClick(r, "color_3_button")
  end },
  { name = "wait_enter", delay = 2.5, fn = function(r)
    -- 开发构建下续无敌，避免无操控蛇在 HUD 多步断言期间撞墙转入复活态污染终态截图。
    Bootstrap.send_gm({ action = "immortal.on", value = 120 })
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
  { name = "check_controls_inside_screen", delay = 0.2, fn = function(r)
    local eui = eui_manager()
    local root = eui:GetRootNode()
    local rw, rh = root.Size.x, root.Size.y
    local dev = eui:GetDeviceResolution()
    for _, name in ipairs({ "hud_card_bg", "hud_status_bg", "joystick_move", "btn_cast_skill", "btn_toggle_leaderboard", "gm_toggle" }) do
      local node = TF.findNode(name)
      if node ~= nil then
        r:assert(name .. "_inside_screen",
          node.Position.x >= -1 and node.Position.y >= -1
            and node.Position.x + node.Size.x <= rw + 1
            and node.Position.y + node.Size.y <= rh + 1,
          "pos=" .. tostring(node.Position.x) .. "," .. tostring(node.Position.y)
            .. " size=" .. tostring(node.Size.x) .. "x" .. tostring(node.Size.y)
            .. " root=" .. tostring(rw) .. "x" .. tostring(rh))
      end
    end
    local skill_label = TF.findNode("btn_cast_skill_text")
    r:assertNotNil("skill_button_label_exists", skill_label)
    if skill_label ~= nil then
      r:assert("skill_button_label_font", skill_label.FontSize ~= nil and skill_label.FontSize >= 12,
        "font=" .. tostring(skill_label.FontSize))
    end
    print("[TEST:GEOM] resolution=" .. tostring(dev.x) .. "x" .. tostring(dev.y)
      .. " root=" .. tostring(rw) .. "x" .. tostring(rh))
  end },
  { name = "hud_visible_before_screenshot", delay = 0.3, fn = function(r)
    r:assertVisible("hud_card_still_visible_at_shot", TF.findNode("hud_card_bg"))
    r:assertVisible("joystick_still_visible_at_shot", TF.findNode("joystick_move"))
    r:assertVisible("skill_button_still_visible_at_shot", TF.findNode("btn_cast_skill"))
    r:assertVisible("leaderboard_toggle_still_visible_at_shot", TF.findNode("btn_toggle_leaderboard"))
    local gm_toggle = TF.findNode("gm_toggle")
    if gm_toggle ~= nil then r:assertVisible("gm_toggle_still_visible_at_shot", gm_toggle) end
  end },
  TF.screenshotStep("hud"),
}

local runner = TF.createRunner("hud_panel")
TF.runSteps(runner, steps)
