-- 进房选色自测：12 个色块与按钮齐备、可见、CoreGui 安全带合规并记录多画幅几何。
---@type any
local RunService = game:GetService("RunService")
if RunService == nil or not RunService:IsStudio() then return end
local TF = require("client.test.ui.ui_playtest_framework")
local PH = require("client.test.ui.playtest_helpers")

local COLOR_COUNT = 12

local steps = {
  TF.scene("初始状态：进房选色面板"),
  { name = "check_color_panel", delay = 1.0, fn = function(r)
    local mask = TF.findNodeOrFail(r, "color_modal_mask", "color_modal_mask")
    local bg = TF.findNodeOrFail(r, "color_modal_bg", "color_modal_bg")
    local title = TF.findNodeOrFail(r, "color_title", "color_title")
    local hint = TF.findNodeOrFail(r, "color_hint", "color_hint")
    r:assertVisible("color_modal_mask_visible", mask)
    r:assertVisible("color_modal_bg_visible", bg)
    r:assertVisible("color_title_visible", title)
    r:assertVisible("color_hint_visible", hint)
    r:assertText("color_title_text", title, "选择蛇体配色")
    PH.assert_font_min(r, "color_title", title, 12)
    PH.assert_font_min(r, "color_hint", hint, 12)
  end },
  { name = "check_twelve_colors", delay = 0.5, fn = function(r)
    local visible_swatch = 0
    local visible_button = 0
    local missing = ""
    for i = 1, COLOR_COUNT do
      local swatch = TF.findNode("color_" .. tostring(i) .. "_swatch")
      local button = TF.findNode("color_" .. tostring(i) .. "_button")
      if swatch == nil or button == nil then
        missing = missing .. " " .. tostring(i)
      else
        if swatch.Visible == true then visible_swatch = visible_swatch + 1 end
        if button.Visible == true then visible_button = visible_button + 1 end
        r:assertTouchEnabled("color_" .. tostring(i) .. "_button_touch", button, true)
        r:assertTouchEnabled("color_" .. tostring(i) .. "_swatch_touch", swatch, true)
      end
    end
    r:assertEqual("color_count_missing", missing, "")
    r:assertEqual("visible_swatch_count", visible_swatch, COLOR_COUNT)
    r:assertEqual("visible_button_count", visible_button, COLOR_COUNT)
  end },
  { name = "check_color_geometry", delay = 0.3, fn = function(r)
    local bg = TF.findNodeOrFail(r, "color_modal_bg", "color_modal_bg")
    if bg == nil then return end
    PH.assert_modal_safe_area(r, bg, "color_modal")
    for i = 1, COLOR_COUNT do
      local prefix = "color_" .. tostring(i)
      local card = TF.findNode(prefix .. "_card")
      PH.assert_inside(r, card, bg, prefix .. "_card")
      PH.assert_inside(r, TF.findNode(prefix .. "_swatch"), card or bg, prefix .. "_swatch")
      PH.assert_inside(r, TF.findNode(prefix .. "_button"), card or bg, prefix .. "_button")
    end
  end },
  TF.screenshotStep("color_panel"),
}

local runner = TF.createRunner("color_panel")
TF.runSteps(runner, steps)
