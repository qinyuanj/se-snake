-- 战斗 HUD 自测：选色入场后 HUD、操控键、榜单开关、GM 入口（按 DevConfig 分叉）及多画幅几何。
---@type any
local RunService = game:GetService("RunService")
if RunService == nil or not RunService:IsStudio() then return end
local Kernel = require("common.arena_rules.api")
local TF = require("client.test.ui.ui_playtest_framework")
local PH = require("client.test.ui.playtest_helpers")

local STAT_ROWS = { "score", "segments", "speed", "size", "magnet" }
local REQUIRED_HUD_CONTROLS = { "hud_card_bg", "hud_status_bg", "joystick_move", "btn_cast_skill", "btn_toggle_leaderboard" }

local function rects_disjoint(a, b)
  return (a.Position.x + a.Size.x <= b.Position.x + 1)
    or (b.Position.x + b.Size.x <= a.Position.x + 1)
    or (a.Position.y + a.Size.y <= b.Position.y + 1)
    or (b.Position.y + b.Size.y <= a.Position.y + 1)
end

local steps = {
  TF.scene("选色入场"),
  { name = "select_color", delay = 0.8, fn = function(r)
    TF.safeClick(r, "color_3_button")
  end },
  { name = "wait_enter", delay = 2.0, fn = function(r)
    -- 开发构建下续无敌，避免无操控蛇在 HUD 校验与截图期间撞墙进入复活态。
    PH.ensure_dev_immortal(120)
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
      PH.assert_font_min(r, "stat_" .. key .. "_caption", caption, 12)
      PH.assert_font_min(r, "stat_" .. key .. "_value", value, 12)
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
  { name = "check_gm_entry_by_build_mode", delay = 0.3, fn = function(r)
    local gm_toggle = TF.findNode("gm_toggle")
    if Kernel.DevConfig.GM_ENABLED == true then
      r:assertNotNil("gm_toggle_required_in_dev", gm_toggle)
      r:assertVisible("gm_toggle_visible", gm_toggle)
      local gm_label = TF.findNodeOrFail(r, "gm_toggle_text", "gm_toggle_text")
      PH.assert_font_min(r, "gm_toggle_label", gm_label, 12)
      -- ADR-0004: GM 入口锚在左侧 HUD 统计卡右侧、与 HUD 同顶对齐，并避让榜单开关与摇杆/技能键。
      local hud_card = TF.findNodeOrFail(r, "hud_card_bg", "hud_card_bg")
      if gm_toggle ~= nil and hud_card ~= nil then
        local gm_top = gm_toggle.Position.y + gm_toggle.Size.y
        local hud_top = hud_card.Position.y + hud_card.Size.y
        r:assert("gm_toggle_right_of_hud",
          gm_toggle.Position.x >= hud_card.Position.x + hud_card.Size.x - 1,
          "gm_x=" .. tostring(gm_toggle.Position.x) .. " hud_right=" .. tostring(hud_card.Position.x + hud_card.Size.x))
        r:assertInRange("gm_toggle_top_aligned_with_hud", gm_top, hud_top, 2.0)
        for _, other_name in ipairs({ "btn_toggle_leaderboard", "joystick_move", "btn_cast_skill" }) do
          local other = TF.findNode(other_name)
          r:assert("gm_toggle_disjoint_" .. other_name, other ~= nil and rects_disjoint(gm_toggle, other),
            "overlap with " .. other_name)
        end
      end
    else
      r:assert("gm_toggle_absent_in_prod", gm_toggle == nil, "prod build must have zero gm_toggle")
      r:assert("gm_drawer_absent_in_prod", TF.findNode("gm_drawer") == nil, "prod build must have zero gm_drawer")
    end
  end },
  { name = "check_controls_inside_screen", delay = 0.2, fn = function(r)
    local eui = PH.eui_manager()
    local root = PH.root_node()
    local rw, rh = root.Size.x, root.Size.y
    local dev = eui:GetDeviceResolution()
    local names = {}
    for _, n in ipairs(REQUIRED_HUD_CONTROLS) do names[#names + 1] = n end
    if Kernel.DevConfig.GM_ENABLED == true then names[#names + 1] = "gm_toggle" end
    for _, name in ipairs(names) do
      local node = TF.findNodeOrFail(r, name, name)
      if node ~= nil then
        r:assert(name .. "_inside_screen",
          node.Position.x >= -1 and node.Position.y >= -1
            and node.Position.x + node.Size.x <= rw + 1
            and node.Position.y + node.Size.y <= rh + 1,
          "pos=" .. tostring(node.Position.x) .. "," .. tostring(node.Position.y)
            .. " size=" .. tostring(node.Size.x) .. "x" .. tostring(node.Size.y)
            .. " root=" .. tostring(rw) .. "x" .. tostring(rh))
        PH.log_node_geom(name, node)
      end
    end
    local skill_label = TF.findNodeOrFail(r, "btn_cast_skill_text", "btn_cast_skill_text")
    PH.assert_font_min(r, "skill_button_label", skill_label, 12)
    PH.log_node_geom("btn_cast_skill_text", skill_label)
    local lb_label = TF.findNodeOrFail(r, "btn_toggle_leaderboard_text", "btn_toggle_leaderboard_text")
    PH.assert_font_min(r, "leaderboard_toggle_label", lb_label, 12)
    PH.log_node_geom("btn_toggle_leaderboard_text", lb_label)
    print("[TEST:GEOM] hud_viewport resolution=" .. tostring(dev.x) .. "x" .. tostring(dev.y)
      .. " root=" .. tostring(rw) .. "x" .. tostring(rh))
  end },
  { name = "hud_visible_before_screenshot", delay = 0.3, fn = function(r)
    r:assertVisible("hud_card_still_visible_at_shot", TF.findNode("hud_card_bg"))
    r:assertVisible("joystick_still_visible_at_shot", TF.findNode("joystick_move"))
    r:assertVisible("skill_button_still_visible_at_shot", TF.findNode("btn_cast_skill"))
    r:assertVisible("leaderboard_toggle_still_visible_at_shot", TF.findNode("btn_toggle_leaderboard"))
    if Kernel.DevConfig.GM_ENABLED == true then
      r:assertVisible("gm_toggle_still_visible_at_shot", TF.findNode("gm_toggle"))
    end
  end },
  TF.screenshotStep("hud"),
}

local runner = TF.createRunner("hud_panel")
TF.runSteps(runner, steps)
