-- 复活等待与复活商城自测：阵亡后倒计时、商城条目与购买禁用态。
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
  end },
  TF.scene("通过 GM 触发阵亡"),
  { name = "open_gm", delay = 0.5, fn = function(r)
    local toggle = TF.findNodeOrFail(r, "gm_toggle", "gm_toggle")
    TF.dispatchClick(toggle)
  end },
  { name = "open_quick_tab", delay = 0.6, fn = function(r)
    r:assertVisible("gm_drawer_visible", TF.findNode("gm_drawer"))
    TF.dispatchClick(TF.findNodeOrFail(r, "gm_tab_quick", "gm_tab_quick"))
  end },
  { name = "click_kill", delay = 0.5, fn = function(r)
    r:assertVisible("gm_page_quick_visible", TF.findNode("gm_page_quick"))
    TF.safeClick(r, "gm_quick_kill")
  end },
  TF.scene("复活等待与复活商城"),
  { name = "check_revive_panel", delay = 3.0, fn = function(r)
    local root = TF.findNodeOrFail(r, "revive_root", "revive_root")
    r:assertVisible("revive_root_visible", root)
    r:assertVisible("revive_modal_bg_visible", TF.findNode("revive_modal_bg"))
    r:assertVisible("revive_countdown_caption_visible", TF.findNode("revive_countdown_caption"))
    r:assertVisible("revive_countdown_value_visible", TF.findNode("revive_countdown_value"))
  end },
  { name = "check_revive_shop", delay = 0.5, fn = function(r)
    r:assertVisible("revive_shop_title_visible", TF.findNode("revive_shop_title"))
    r:assertVisible("revive_shop_card_visible", TF.findNode("revive_shop_card"))
    local keys = { "SNAKE_BODY", "SPEED", "SIZE", "MAGNET", "REVIVE_TIME_CARD" }
    for _, key in ipairs(keys) do
      local level = TF.findNode("revive_shop_" .. key .. "_level")
      local button = TF.findNode("revive_shop_" .. key .. "_button")
      r:assertNotNil("revive_shop_" .. key .. "_level_exists", level)
      r:assertNotNil("revive_shop_" .. key .. "_button_exists", button)
      if level ~= nil then
        r:assertVisible("revive_shop_" .. key .. "_level_visible", level)
      end
      if button ~= nil then
        r:assertVisible("revive_shop_" .. key .. "_button_visible", button)
        -- 色块按钮没有 EUIButton.Disabled 字段，禁用态表现为 TouchEnabled=false。
        local label = TF.findNode("revive_shop_" .. key .. "_button_text")
        r:assertNotNil("revive_shop_" .. key .. "_button_text_exists", label)
        if label ~= nil then
          r:assertTouchEnabled("revive_shop_" .. key .. "_button_touch", button, label.Text == "购买")
        end
      end
    end
  end },
  TF.screenshotStep("revive"),
}

local runner = TF.createRunner("revive_panel")
TF.runSteps(runner, steps)
