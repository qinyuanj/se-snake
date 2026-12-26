-- 进房选色自测：12 个色块与按钮齐备、可见、CoreGui 安全带合规并记录多画幅几何。
---@type any
local RunService = game:GetService("RunService")
if RunService == nil or not RunService:IsStudio() then return end

local TF = require("client.test.ui.ui_playtest_framework")
local PH = require("client.test.ui.playtest_helpers")

local COLOR_COUNT = 12

local steps = {
  TF.scene("初始状态：进房选色面板"),
  { name = "check_color_panel_and_geometry", delay = 1.0, fn = function(r)
    PH.assert_visible_all(r, "", nil, { "color_modal_mask", "color_modal_bg" })
    PH.assert_visible_all(r, "", nil, { "color_title", "color_hint" }, 12)
    r:assertText("color_title_text", TF.findNode("color_title"), "选择蛇体配色")
    local bg = TF.findNode("color_modal_bg")
    if bg ~= nil then PH.assert_modal_safe_area(r, bg, "color_modal") end
    local vis_sw, vis_btn, missing = 0, 0, ""
    for i = 1, COLOR_COUNT do
      local p = "color_" .. i
      local sw, btn = TF.findNode(p .. "_swatch"), TF.findNode(p .. "_button")
      if sw == nil or btn == nil then
        missing = missing .. " " .. i
      else
        if sw.Visible == true then vis_sw = vis_sw + 1 end
        if btn.Visible == true then vis_btn = vis_btn + 1 end
        r:assertTouchEnabled(p .. "_button_touch", btn, true)
        r:assertTouchEnabled(p .. "_swatch_touch", sw, true)
      end
      if bg ~= nil then PH.assert_box(r, bg, p .. "_card", nil, { p .. "_swatch", p .. "_button" }) end
    end
    r:assertEqual("color_count_missing", missing, "")
    r:assertEqual("visible_swatch_count", vis_sw, COLOR_COUNT)
    r:assertEqual("visible_button_count", vis_btn, COLOR_COUNT)
  end },
  TF.screenshotStep("color_panel"),
}

TF.runSteps(TF.createRunner("color_panel"), steps)
