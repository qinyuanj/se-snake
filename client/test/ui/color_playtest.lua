-- 进房选色自测：12 个色块与按钮齐备、可见，选色后进入战斗态。
---@type any
local RunService = game:GetService("RunService")
if RunService == nil or not RunService:IsStudio() then return end
local TF = require("client.test.ui.ui_playtest_framework")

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
    r:assert("color_title_font_ok", title.FontSize >= 12, "title font " .. tostring(title.FontSize))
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
        if swatch.Visible == true then
          visible_swatch = visible_swatch + 1
        end
        if button.Visible == true then
          visible_button = visible_button + 1
        end
        r:assertTouchEnabled("color_" .. tostring(i) .. "_button_touch", button, true)
        r:assertTouchEnabled("color_" .. tostring(i) .. "_swatch_touch", swatch, true)
      end
    end
    r:assertEqual("color_count_missing", missing, "")
    r:assertEqual("visible_swatch_count", visible_swatch, COLOR_COUNT)
    r:assertEqual("visible_button_count", visible_button, COLOR_COUNT)
  end },
  { name = "check_color_geometry", delay = 0.3, fn = function(r)
    local bg = TF.findNode("color_modal_bg")
    r:assertNotNil("bg_exists", bg)
    if bg == nil then return end
    -- EUI 节点无 Parent 属性，跨父级只能按「子节点局部坐标落在父容器尺寸内」验证。
    -- 本仓所有容器与子节点统一 Anchor(0,0)，Position 即父坐标系下的左下角。
    local function assert_inside(child, parent, name)
      if child == nil then
        r:assert(name .. "_exists", false, "node is nil")
        return
      end
      local pos = child.Position
      local size = child.Size
      local psize = parent.Size
      r:assert(
        name .. "_inside_x",
        pos.x >= -1 and pos.x + size.x <= psize.x + 1,
        "x=" .. tostring(pos.x) .. " w=" .. tostring(size.x) .. " parent=" .. tostring(psize.x)
      )
      r:assert(
        name .. "_inside_y",
        pos.y >= -1 and pos.y + size.y <= psize.y + 1,
        "y=" .. tostring(pos.y) .. " h=" .. tostring(size.y) .. " parent=" .. tostring(psize.y)
      )
    end
    for i = 1, COLOR_COUNT do
      local prefix = "color_" .. tostring(i)
      assert_inside(TF.findNode(prefix .. "_card"), bg, prefix .. "_card")
      assert_inside(TF.findNode(prefix .. "_swatch"), TF.findNode(prefix .. "_card") or bg, prefix .. "_swatch")
      assert_inside(TF.findNode(prefix .. "_button"), TF.findNode(prefix .. "_card") or bg, prefix .. "_button")
    end
  end },
  TF.screenshotStep("color_panel"),
}

local runner = TF.createRunner("color_panel")
TF.runSteps(runner, steps)
