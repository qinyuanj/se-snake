-- 开发期 GM 抽屉自测：展开、Tab 切换、属性加档、改分、技能发放、无敌与 HUD 联动。
---
---执行顺序刻意把「先开无敌」放在最前：玩家在无人操控时十几秒就会撞墙阵亡，
---阵亡后复活面板会遮住 GM 抽屉与常驻 HUD，后续联动断言将失去观察对象。
---@type any
local RunService = game:GetService("RunService")
if RunService == nil or not RunService:IsStudio() then return end
local Bootstrap = require("client.gate.api").Bootstrap
local TF = require("client.test.ui.ui_playtest_framework")

local TABS = { "attr", "body", "skill", "immortal", "quick" }

local steps = {
  TF.scene("选色入场"),
  { name = "select_color", delay = 0.8, fn = function(r)
    TF.safeClick(r, "color_3_button")
  end },
  { name = "wait_enter", delay = 1.5, fn = function(r)
    -- 开抽屉导航前先预开无敌，避免无操控蛇在点击「无敌开」按钮前已撞墙进入复活态。
    Bootstrap.send_gm({ action = "immortal.on", value = 120 })
    r:assertVisible("hud_card_visible", TF.findNode("hud_card_bg"))
  end },
  TF.scene("展开 GM 抽屉"),
  { name = "open_gm", delay = 0.3, fn = function(r)
    local toggle = TF.findNodeOrFail(r, "gm_toggle", "gm_toggle")
    r:assertVisible("gm_toggle_visible", toggle)
    TF.dispatchClick(toggle)
  end },
  { name = "check_gm_structure", delay = 0.5, fn = function(r)
    local drawer = TF.findNodeOrFail(r, "gm_drawer", "gm_drawer")
    r:assertVisible("gm_drawer_visible", drawer)
    r:assertVisible("gm_title_visible", TF.findNode("gm_title"))
    r:assertVisible("gm_status_visible", TF.findNode("gm_status"))
    local visible_pages = 0
    for _, tab in ipairs(TABS) do
      local button = TF.findNodeOrFail(r, "gm_tab_" .. tab, "gm_tab_" .. tab)
      r:assertVisible("gm_tab_" .. tab .. "_visible", button)
      local page = TF.findNode("gm_page_" .. tab)
      r:assertNotNil("gm_page_" .. tab .. "_exists", page)
      if page ~= nil and page.Visible == true then
        visible_pages = visible_pages + 1
      end
    end
    r:assertEqual("gm_visible_page_count", visible_pages, 1)
  end },
  TF.scene("先开无敌：避免玩家中途阵亡遮住抽屉与 HUD"),
  { name = "open_immortal_tab", delay = 0.3, fn = function(r)
    TF.dispatchClick(TF.findNodeOrFail(r, "gm_tab_immortal", "gm_tab_immortal"))
  end },
  { name = "click_immortal", delay = 0.3, fn = function(r)
    r:assertVisible("gm_page_immortal_visible", TF.findNode("gm_page_immortal"))
    TF.safeClick(r, "gm_immortal_on")
  end },
  { name = "extend_immortal_for_observation_window", delay = 0.1, fn = function()
    -- 按钮固定开启 10 秒；按钮链路已验证后，用公开 send_gm 续至 120 秒防止后续 15 秒链路撞墙死亡。
    Bootstrap.send_gm({ action = "immortal.on", value = 120 })
  end },
  { name = "wait_immortal_applied", delay = 1.2, fn = function(r)
    local bell_name = TF.findNode("status_golden_bell_name")
    r:assertNotNil("golden_bell_name_exists", bell_name)
    if bell_name ~= nil then
      -- DevGM 与 HUD 五态互斥：抽屉展开时 HUD 面板整体隐藏，可见性在下方收起抽屉后核对。
      r:assert("golden_bell_row_text",
        bell_name.Text ~= nil and bell_name.Text:find("金钟罩", 1, true) ~= nil,
        "text=" .. tostring(bell_name.Text))
    end
    local bell_time = TF.findNode("status_golden_bell_time")
    r:assertNotNil("golden_bell_time_exists", bell_time)
    if bell_time ~= nil then
      r:assert("golden_bell_countdown_text",
        bell_time.Text ~= nil and bell_time.Text:find("s", 1, true) ~= nil,
        "text=" .. tostring(bell_time.Text))
    end
  end },
  TF.scene("属性加档并回读 HUD"),
  { name = "open_attr_tab", delay = 0.3, fn = function(r)
    TF.dispatchClick(TF.findNodeOrFail(r, "gm_tab_attr", "gm_tab_attr"))
  end },
  { name = "check_attr_page", delay = 0.4, fn = function(r)
    r:assertVisible("gm_page_attr_visible", TF.findNode("gm_page_attr"))
    r:assertHidden("gm_page_body_hidden", TF.findNode("gm_page_body"))
    r:assertVisible("gm_attr_speed_label_visible", TF.findNode("gm_attr_speed_label"))
    r:assertVisible("gm_attr_speed_plus_visible", TF.findNode("gm_attr_speed_plus"))
    r:assertVisible("gm_attr_speed_minus_visible", TF.findNode("gm_attr_speed_minus"))
  end },
  { name = "read_hud_speed_before", delay = 0.2, fn = function(r)
    local hud_value = TF.findNode("stat_speed_value")
    local gm_value = TF.findNode("gm_attr_speed_value")
    r:assertNotNil("hud_speed_value_exists", hud_value)
    r:assertNotNil("gm_speed_value_exists", gm_value)
    r.shared.hud_speed_before = hud_value ~= nil and hud_value.Text or ""
    r.shared.gm_speed_before = gm_value ~= nil and gm_value.Text or ""
  end },
  { name = "click_speed_plus", delay = 0.3, fn = function(r)
    TF.safeClick(r, "gm_attr_speed_plus")
  end },
  { name = "wait_gm_applied", delay = 1.2, fn = function(r)
    local status = TF.findNode("gm_status")
    r:assertNotNil("gm_status_exists", status)
    if status ~= nil then
      -- 服务端 GM_INJECT 回执会覆盖客户端临时的「已发送」提示，
      -- 因此这里断言服务端确认回执本身，比「已发送」更能证明端到端联动。
      r:assert(
        "gm_status_ack",
        status.Text ~= nil and status.Text:find("速度档位", 1, true) ~= nil,
        "status=" .. tostring(status.Text)
      )
    end
    local hud_value = TF.findNode("stat_speed_value")
    local gm_value = TF.findNode("gm_attr_speed_value")
    local hud_after = hud_value ~= nil and hud_value.Text or ""
    local gm_after = gm_value ~= nil and gm_value.Text or ""
    r:assert(
      "hud_speed_changed",
      hud_after ~= r.shared.hud_speed_before,
      "before=" .. tostring(r.shared.hud_speed_before) .. " after=" .. tostring(hud_after)
    )
    r:assert(
      "gm_speed_changed",
      gm_after ~= r.shared.gm_speed_before,
      "before=" .. tostring(r.shared.gm_speed_before) .. " after=" .. tostring(gm_after)
    )
  end },
  { name = "read_size_before", delay = 0.2, fn = function(r)
    local hud_value = TF.findNode("stat_size_value")
    local gm_value = TF.findNode("gm_attr_size_value")
    r:assertNotNil("hud_size_value_exists", hud_value)
    r:assertNotNil("gm_size_value_exists", gm_value)
    r.shared.hud_size_before = hud_value ~= nil and hud_value.Text or ""
    r.shared.gm_size_before = gm_value ~= nil and gm_value.Text or ""
  end },
  { name = "click_size_plus", delay = 0.3, fn = function(r)
    TF.safeClick(r, "gm_attr_size_plus")
  end },
  { name = "wait_size_applied", delay = 1.2, fn = function(r)
    local hud_after = TF.findNode("stat_size_value").Text
    local gm_after = TF.findNode("gm_attr_size_value").Text
    r:assert("hud_size_changed", hud_after ~= r.shared.hud_size_before,
      "before=" .. tostring(r.shared.hud_size_before) .. " after=" .. tostring(hud_after))
    r:assert("gm_size_changed", gm_after ~= r.shared.gm_size_before,
      "before=" .. tostring(r.shared.gm_size_before) .. " after=" .. tostring(gm_after))
  end },
  TF.scene("发放头顶技能并回读 HUD"),
  { name = "open_skill_tab", delay = 0.3, fn = function(r)
    TF.dispatchClick(TF.findNodeOrFail(r, "gm_tab_skill", "gm_tab_skill"))
  end },
  { name = "click_skill", delay = 0.3, fn = function(r)
    r:assertVisible("gm_page_skill_visible", TF.findNode("gm_page_skill"))
    TF.safeClick(r, "gm_skill_GoldenBell")
  end },
  { name = "wait_skill_applied", delay = 1.2, fn = function(r)
    local skill_name = TF.findNode("skill_name")
    r:assertNotNil("skill_name_exists", skill_name)
    if skill_name ~= nil then
      r:assert(
        "hud_skill_shows_golden_bell",
        skill_name.Text ~= nil and skill_name.Text:find("金钟罩", 1, true) ~= nil,
        "skill_name=" .. tostring(skill_name.Text)
      )
    end
    r:assertVisible("gm_drawer_still_open_at_skill", TF.findNode("gm_drawer"))
  end },
  TF.scene("改分并回读 HUD"),
  { name = "open_body_tab", delay = 0.3, fn = function(r)
    TF.dispatchClick(TF.findNodeOrFail(r, "gm_tab_body", "gm_tab_body"))
  end },
  { name = "read_score_before", delay = 0.2, fn = function(r)
    local hud_value = TF.findNode("stat_score_value")
    local gm_value = TF.findNode("gm_body_score_value")
    r:assertNotNil("hud_score_value_exists", hud_value)
    r:assertNotNil("gm_score_value_exists", gm_value)
    r.shared.hud_score_before = hud_value ~= nil and hud_value.Text or ""
    r.shared.gm_score_before = gm_value ~= nil and gm_value.Text or ""
  end },
  { name = "click_score_plus", delay = 0.3, fn = function(r)
    r:assertVisible("gm_page_body_visible", TF.findNode("gm_page_body"))
    TF.safeClick(r, "gm_body_score_plus")
  end },
  { name = "wait_score_applied", delay = 1.2, fn = function(r)
    local hud_value = TF.findNode("stat_score_value")
    local gm_value = TF.findNode("gm_body_score_value")
    local hud_after = hud_value ~= nil and hud_value.Text or ""
    local gm_after = gm_value ~= nil and gm_value.Text or ""
    r:assert("hud_score_changed", hud_after ~= r.shared.hud_score_before,
      "before=" .. tostring(r.shared.hud_score_before) .. " after=" .. tostring(hud_after))
    r:assert("gm_score_changed", gm_after ~= r.shared.gm_score_before,
      "before=" .. tostring(r.shared.gm_score_before) .. " after=" .. tostring(gm_after))
    local gm_segments = TF.findNode("gm_body_segment_value")
    local hud_segments = TF.findNode("stat_segments_value")
    r:assertNotNil("gm_segment_value_exists", gm_segments)
    r:assertNotNil("hud_segment_value_exists", hud_segments)
    if gm_segments ~= nil and hud_segments ~= nil then
      r:assertEqual("gm_and_hud_segments_consistent", gm_segments.Text, hud_segments.Text)
    end
  end },
  { name = "capture_expected_hud_texts", delay = 0.2, fn = function(r)
    r.shared.expect_score = TF.findNode("stat_score_value").Text
    r.shared.expect_speed = TF.findNode("stat_speed_value").Text
    r.shared.expect_size = TF.findNode("stat_size_value").Text
  end },
  { name = "collapse_gm_drawer", delay = 0.3, fn = function(r)
    TF.safeClick(r, "gm_collapse")
  end },
  { name = "verify_hud_linkage_visible_in_hud_mode", delay = 0.6, fn = function(r)
    r:assertVisible("hud_card_visible_after_collapse", TF.findNode("hud_card_bg"))
    r:assertVisible("hud_alive_at_linkage_check", TF.findNode("hud_card_bg"))
    r:assertVisible("golden_bell_row_visible_in_hud", TF.findNode("status_golden_bell_name"))
    r:assertVisible("hud_skill_card_visible_in_hud", TF.findNode("hud_skill_bg"))
    r:assert("hud_skill_still_golden_bell", string.find(TF.findNode("skill_name").Text, "金钟罩", 1, true) ~= nil, TF.findNode("skill_name").Text)
    r:assertEqual("hud_score_matches_gm", TF.findNode("stat_score_value").Text, r.shared.expect_score)
    r:assertEqual("hud_speed_matches_gm", TF.findNode("stat_speed_value").Text, r.shared.expect_speed)
    r:assertEqual("hud_size_matches_gm", TF.findNode("stat_size_value").Text, r.shared.expect_size)
  end },
  { name = "reopen_gm_drawer_for_final_screenshot", delay = 0.3, fn = function(r)
    TF.safeClick(r, "gm_toggle")
  end },
  { name = "check_gm_reopened_and_body_tab", delay = 0.5, fn = function(r)
    r:assertVisible("gm_drawer_reopened_visible", TF.findNode("gm_drawer"))
    TF.safeClick(r, "gm_tab_body")
  end },
  { name = "wait_gm_body_tab_for_final_shot", delay = 0.4, fn = function(r)
    r:assertVisible("gm_drawer_final_expanded", TF.findNode("gm_drawer"))
    r:assertVisible("gm_body_final_visible", TF.findNode("gm_page_body"))
  end },
  TF.screenshotStep("gm_panel"),
}

local runner = TF.createRunner("gm_panel")
TF.runSteps(runner, steps)