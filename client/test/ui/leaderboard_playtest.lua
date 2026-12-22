-- 榜单自测：开关切换、弹窗结构、平台展示卡与遮罩。
---@type any
local RunService = game:GetService("RunService")
if RunService == nil or not RunService:IsStudio() then return end
local TF = require("client.test.ui.ui_playtest_framework")

local steps = {
  TF.scene("选色入场"),
  { name = "select_color", delay = 1.0, fn = function(r)
    TF.safeClick(r, "color_3_button")
  end },
  { name = "wait_enter", delay = 2.5, fn = function(r)
    r:assertVisible("hud_card_visible", TF.findNode("hud_card_bg"))
    r:assertVisible("leaderboard_toggle_visible", TF.findNode("btn_toggle_leaderboard"))
  end },
  TF.scene("打开榜单"),
  { name = "open_leaderboard", delay = 0.8, fn = function(r)
    local toggle = TF.findNodeOrFail(r, "btn_toggle_leaderboard", "btn_toggle_leaderboard")
    TF.dispatchClick(toggle)
  end },
  { name = "check_leaderboard_structure", delay = 0.5, fn = function(r)
    local mask = TF.findNodeOrFail(r, "leaderboard_modal_mask", "leaderboard_modal_mask")
    local bg = TF.findNodeOrFail(r, "leaderboard_modal_bg", "leaderboard_modal_bg")
    r:assertVisible("leaderboard_mask_visible", mask)
    r:assertVisible("leaderboard_bg_visible", bg)
    r:assertVisible("leaderboard_title_visible", TF.findNode("leaderboard_title"))
    r:assertVisible("leaderboard_subtitle_visible", TF.findNode("leaderboard_subtitle"))
    r:assertVisible("leaderboard_kills_card_visible", TF.findNode("leaderboard_kills_card"))
    r:assertVisible("leaderboard_revives_card_visible", TF.findNode("leaderboard_revives_card"))
    r:assertText("leaderboard_kills_title_text", TF.findNode("leaderboard_kills_title"), "人屠榜")
    r:assertText("leaderboard_revives_title_text", TF.findNode("leaderboard_revives_title"), "复活榜")
    r:assertVisible("platform_contribution_card_visible", TF.findNode("leaderboard_platform_contribution_card"))
    r:assertVisible("platform_coins_card_visible", TF.findNode("leaderboard_platform_coins_card"))
    r:assertText("platform_contribution_title", TF.findNode("leaderboard_platform_contribution_title"), "贡献榜")
    r:assertText("platform_coins_title", TF.findNode("leaderboard_platform_coins_title"), "投币榜")
  end },
  { name = "check_rows_and_headers", delay = 0.5, fn = function(r)
    for _, board in ipairs({ "kills", "revives" }) do
      local caption = TF.findNode("leaderboard_" .. board .. "_rank_caption")
      local value_caption = TF.findNode("leaderboard_" .. board .. "_value_caption")
      r:assertVisible(board .. "_rank_caption_visible", caption)
      r:assertVisible(board .. "_value_caption_visible", value_caption)
      if caption ~= nil then
        r:assert(board .. "_rank_caption_font", caption.FontSize >= 12, "font " .. tostring(caption.FontSize))
      end
    end
  end },
  { name = "check_modal_centered", delay = 0.3, fn = function(r)
    local bg = TF.findNode("leaderboard_modal_bg")
    local mask = TF.findNode("leaderboard_modal_mask")
    r:assertNotNil("bg_exists", bg)
    r:assertNotNil("mask_exists", mask)
    if bg ~= nil and mask ~= nil then
      local inside = bg.Position.x >= mask.Position.x - 1
        and bg.Position.x + bg.Size.x <= mask.Position.x + mask.Size.x + 1
      r:assert("leaderboard_inside_mask", inside, "panel outside mask")
    end
  end },
  TF.screenshotStep("leaderboard"),
}

local runner = TF.createRunner("leaderboard_panel")
TF.runSteps(runner, steps)
