-- 开发期 GM 抽屉自测：展开、Tab 切换、无敌按钮独立取证、属性加档、发技能、改分及 HUD/蛇体快照联动。
---@type any
local RunService = game:GetService("RunService")
if RunService == nil or not RunService:IsStudio() then return end
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local TF = require("client.test.ui.ui_playtest_framework")
local PH = require("client.test.ui.playtest_helpers")

local TICK_RATE = Kernel.Config.TICK_RATE
local TABS = { "attr", "body", "skill", "immortal", "quick" }

local function parse_seconds(text)
  if type(text) ~= "string" then return nil end
  return tonumber(text:match("(%d+%.?%d*)s"))
end

local function parse_int(text)
  if type(text) ~= "string" then return nil end
  return tonumber(text:match("^%s*(%d+)%s*$"))
end

local steps = {
  TF.scene("选色入场并快速展开 GM 抽屉（未预置无敌）"),
  { name = "select_color", delay = 0.6, fn = function(r)
    TF.safeClick(r, "color_3_button")
  end },
  { name = "wait_enter", delay = 1.2, fn = function(r)
    r:assert("gm_enabled_in_dev_build", Kernel.DevConfig.GM_ENABLED == true, "GM_ENABLED must be true")
    r:assertVisible("hud_card_visible", TF.findNode("hud_card_bg"))
    local snake = PH.find_local_snake()
    r:assertNotNil("local_snake_present_on_enter", snake)
  end },
  { name = "open_gm", delay = 0.2, fn = function(r)
    local toggle = TF.findNodeOrFail(r, "gm_toggle", "gm_toggle")
    r:assertVisible("gm_toggle_visible", toggle)
    TF.dispatchClick(toggle)
  end },
  { name = "check_gm_structure", delay = 0.3, fn = function(r)
    local drawer = TF.findNodeOrFail(r, "gm_drawer", "gm_drawer")
    r:assertVisible("gm_drawer_visible", drawer)
    r:assertVisible("gm_title_visible", TF.findNode("gm_title"))
    r:assertVisible("gm_status_visible", TF.findNode("gm_status"))
    PH.log_node_geom("gm_drawer", drawer)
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
  TF.scene("先测无敌按钮独有 10 秒链路，验证后再续时 120 秒保护后续步骤"),
  { name = "open_immortal_tab", delay = 0.2, fn = function(r)
    TF.dispatchClick(TF.findNodeOrFail(r, "gm_tab_immortal", "gm_tab_immortal"))
  end },
  { name = "click_immortal", delay = 0.2, fn = function(r)
    r:assertVisible("gm_page_immortal_visible", TF.findNode("gm_page_immortal"))
    TF.safeClick(r, "gm_immortal_on")
  end },
  { name = "verify_immortal_button_10s_applied", delay = 1.0, fn = function(r)
    local status = TF.findNodeOrFail(r, "gm_status", "gm_status")
    if status ~= nil then
      r:assert("gm_immortal_10s_ack",
        type(status.Text) == "string" and status.Text:find("无敌锁开启 10 秒", 1, true) ~= nil,
        "status=" .. tostring(status.Text))
    end
    local snake = PH.find_local_snake()
    r:assertNotNil("snake_alive_after_immortal_button", snake)
    if snake ~= nil and type(snake.buffs) == "table" then
      local ticks = snake.buffs.golden_bell_ticks
      r:assert("snake_golden_bell_10s_window",
        type(ticks) == "number" and ticks > 0 and ticks <= 10 * TICK_RATE,
        "golden_bell_ticks=" .. tostring(ticks))
    end
    local bell_name = TF.findNodeOrFail(r, "status_golden_bell_name", "status_golden_bell_name")
    local bell_time = TF.findNodeOrFail(r, "status_golden_bell_time", "status_golden_bell_time")
    if bell_name ~= nil then
      r:assert("golden_bell_row_text",
        type(bell_name.Text) == "string" and bell_name.Text:find("金钟罩", 1, true) ~= nil,
        "text=" .. tostring(bell_name.Text))
    end
    if bell_time ~= nil then
      local sec = parse_seconds(bell_time.Text)
      r:assert("golden_bell_10s_countdown",
        sec ~= nil and sec > 0 and sec <= 10.5,
        "text=" .. tostring(bell_time.Text))
    end
  end },
  { name = "extend_immortal_after_button_verified", delay = 0.2, fn = function(r)
    -- 按钮 10 秒链路已独立证实，现续至 120 秒保护后续属性/技能/改分观察窗口。
    local sent = PH.ensure_dev_immortal(120)
    r:assert("extend_immortal_sent", sent == true, "send_gm failed")
  end },
  { name = "verify_immortal_extended_120s", delay = 0.8, fn = function(r)
    local status = TF.findNode("gm_status")
    if status ~= nil then
      r:assert("gm_immortal_120s_ack",
        type(status.Text) == "string" and status.Text:find("120", 1, true) ~= nil,
        "status=" .. tostring(status.Text))
    end
    local snake = PH.find_local_snake()
    r:assert("snake_golden_bell_extended",
      snake ~= nil and snake.buffs ~= nil and snake.buffs.golden_bell_ticks > 90 * TICK_RATE,
      "ticks=" .. tostring(snake and snake.buffs and snake.buffs.golden_bell_ticks))
  end },
  TF.scene("属性加档并核对 GM、HUD 与本地蛇快照"),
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
  { name = "read_speed_before", delay = 0.2, fn = function(r)
    local snake = PH.find_local_snake()
    r:assertNotNil("snake_before_speed", snake)
    local tier = snake ~= nil and snake.attributes and snake.attributes.speed_tier or nil
    r:assertNotNil("snake_speed_tier_before", tier)
    r.shared.speed_before = tier or 0
  end },
  { name = "click_speed_plus", delay = 0.3, fn = function(r)
    TF.safeClick(r, "gm_attr_speed_plus")
  end },
  { name = "wait_speed_applied", delay = 1.0, fn = function(r)
    local expected = r.shared.speed_before + 1
    local status = TF.findNodeOrFail(r, "gm_status", "gm_status")
    if status ~= nil then
      r:assert("gm_speed_ack",
        type(status.Text) == "string" and status.Text:find("速度档位", 1, true) ~= nil
          and status.Text:find(tostring(expected), 1, true) ~= nil,
        "status=" .. tostring(status.Text))
    end
    local snake = PH.find_local_snake()
    r:assertEqual("snake_speed_tier_incremented",
      snake and snake.attributes and snake.attributes.speed_tier, expected)
    r:assertText("hud_speed_matches_expected_tier", TF.findNode("stat_speed_value"), tostring(expected))
    r:assertText("gm_speed_matches_expected_tier", TF.findNode("gm_attr_speed_value"), tostring(expected))
    r.shared.expected_speed = expected
  end },
  { name = "read_size_before", delay = 0.2, fn = function(r)
    local snake = PH.find_local_snake()
    r:assertNotNil("snake_before_size", snake)
    local tier = snake ~= nil and snake.attributes and snake.attributes.size_tier or nil
    r:assertNotNil("snake_size_tier_before", tier)
    r.shared.size_before = tier or 0
  end },
  { name = "click_size_plus", delay = 0.3, fn = function(r)
    TF.safeClick(r, "gm_attr_size_plus")
  end },
  { name = "wait_size_applied", delay = 1.0, fn = function(r)
    local expected = r.shared.size_before + 1
    local status = TF.findNodeOrFail(r, "gm_status", "gm_status")
    if status ~= nil then
      r:assert("gm_size_ack",
        type(status.Text) == "string" and status.Text:find("体型档位", 1, true) ~= nil
          and status.Text:find(tostring(expected), 1, true) ~= nil,
        "status=" .. tostring(status.Text))
    end
    local snake = PH.find_local_snake()
    r:assertEqual("snake_size_tier_incremented",
      snake and snake.attributes and snake.attributes.size_tier, expected)
    r:assertText("hud_size_matches_expected_tier", TF.findNode("stat_size_value"), tostring(expected))
    r:assertText("gm_size_matches_expected_tier", TF.findNode("gm_attr_size_value"), tostring(expected))
    r.shared.expected_size = expected
  end },
  TF.scene("发放头顶技能并核对 HUD 与本地蛇快照"),
  { name = "open_skill_tab", delay = 0.3, fn = function(r)
    TF.dispatchClick(TF.findNodeOrFail(r, "gm_tab_skill", "gm_tab_skill"))
  end },
  { name = "click_skill", delay = 0.3, fn = function(r)
    r:assertVisible("gm_page_skill_visible", TF.findNode("gm_page_skill"))
    TF.safeClick(r, "gm_skill_GoldenBell")
  end },
  { name = "wait_skill_applied", delay = 1.0, fn = function(r)
    local status = TF.findNodeOrFail(r, "gm_status", "gm_status")
    if status ~= nil then
      r:assert("gm_skill_ack",
        type(status.Text) == "string" and status.Text:find("GoldenBell", 1, true) ~= nil,
        "status=" .. tostring(status.Text))
    end
    local snake = PH.find_local_snake()
    r:assertEqual("snake_held_skill_golden_bell", snake and snake.held_skill, Protocol.SKILLS.GOLDEN_BELL)
    local skill_name = TF.findNodeOrFail(r, "skill_name", "skill_name")
    if skill_name ~= nil then
      r:assert("hud_skill_shows_golden_bell",
        type(skill_name.Text) == "string" and skill_name.Text:find("金钟罩", 1, true) ~= nil,
        "skill_name=" .. tostring(skill_name.Text))
    end
    r:assertVisible("gm_drawer_still_open_at_skill", TF.findNode("gm_drawer"))
  end },
  TF.scene("改分 +100 并核对积分、节数与蛇体快照联动"),
  { name = "open_body_tab", delay = 0.3, fn = function(r)
    TF.dispatchClick(TF.findNodeOrFail(r, "gm_tab_body", "gm_tab_body"))
  end },
  { name = "read_score_before", delay = 0.2, fn = function(r)
    local snake = PH.find_local_snake()
    r:assertNotNil("snake_before_score", snake)
    r.shared.score_before = snake and snake.score or 0
    r.shared.segments_before = snake and type(snake.segments) == "table" and #snake.segments or 0
  end },
  { name = "click_score_plus", delay = 0.3, fn = function(r)
    r:assertVisible("gm_page_body_visible", TF.findNode("gm_page_body"))
    TF.safeClick(r, "gm_body_score_plus")
  end },
  { name = "wait_score_applied", delay = 1.0, fn = function(r)
    local status = TF.findNodeOrFail(r, "gm_status", "gm_status")
    if status ~= nil then
      r:assert("gm_score_ack",
        type(status.Text) == "string" and status.Text:find("积分", 1, true) ~= nil,
        "status=" .. tostring(status.Text))
    end
    local snake = PH.find_local_snake()
    r:assertNotNil("snake_after_score", snake)
    if snake ~= nil then
      r:assert("snake_score_added_at_least_100",
        snake.score >= r.shared.score_before + 100,
        "before=" .. tostring(r.shared.score_before) .. " after=" .. tostring(snake.score))
      local seg_count = type(snake.segments) == "table" and #snake.segments or 0
      r:assert("snake_segments_grew_with_score",
        seg_count > r.shared.segments_before,
        "before=" .. tostring(r.shared.segments_before) .. " after=" .. tostring(seg_count))
      local gm_score = parse_int(TF.findNode("gm_body_score_value").Text)
      local hud_score = parse_int(TF.findNode("stat_score_value").Text)
      r:assertEqual("gm_score_matches_snake", gm_score, snake.score)
      r:assertEqual("hud_score_matches_snake", hud_score, snake.score)
      local gm_seg = parse_int(TF.findNode("gm_body_segment_value").Text)
      local hud_seg = parse_int(TF.findNode("stat_segments_value").Text)
      r:assertNotNil("gm_segment_parsed_nonnil", gm_seg)
      r:assertNotNil("hud_segment_parsed_nonnil", hud_seg)
      r:assertEqual("gm_segments_matches_snake", gm_seg, seg_count)
      r:assertEqual("hud_segments_matches_snake", hud_seg, seg_count)
      print("[TEST:GEOM] gm_snake_linkage score=" .. tostring(r.shared.score_before) .. "->" .. tostring(snake.score)
        .. " segments=" .. tostring(r.shared.segments_before) .. "->" .. tostring(seg_count)
        .. " speed=" .. tostring(snake.attributes.speed_tier)
        .. " size=" .. tostring(snake.attributes.size_tier)
        .. " skill=" .. tostring(snake.held_skill))
    end
  end },
  TF.scene("收起抽屉核对可见 HUD 与快照一致，再重开抽屉截展开终态图"),
  { name = "collapse_gm_drawer", delay = 0.3, fn = function(r)
    TF.safeClick(r, "gm_collapse")
  end },
  { name = "verify_visible_hud_matches_snake", delay = 0.6, fn = function(r)
    local snake = PH.find_local_snake()
    r:assertNotNil("snake_alive_in_hud_mode", snake)
    r:assertVisible("hud_card_visible_after_collapse", TF.findNode("hud_card_bg"))
    r:assertVisible("golden_bell_row_visible_in_hud", TF.findNode("status_golden_bell_name"))
    r:assertVisible("hud_skill_card_visible_in_hud", TF.findNode("hud_skill_bg"))
    r:assert("hud_skill_still_golden_bell",
      string.find(TF.findNode("skill_name").Text, "金钟罩", 1, true) ~= nil,
      TF.findNode("skill_name").Text)
    if snake ~= nil then
      r:assertEqual("hud_score_matches_snapshot", parse_int(TF.findNode("stat_score_value").Text), snake.score)
      r:assertEqual("hud_segments_matches_snapshot", parse_int(TF.findNode("stat_segments_value").Text), #snake.segments)
      r:assertEqual("hud_speed_matches_expected", parse_int(TF.findNode("stat_speed_value").Text), r.shared.expected_speed)
      r:assertEqual("hud_size_matches_expected", parse_int(TF.findNode("stat_size_value").Text), r.shared.expected_size)
    end
  end },
  { name = "reopen_gm_drawer_for_final_screenshot", delay = 0.3, fn = function(r)
    TF.safeClick(r, "gm_toggle")
  end },
  { name = "check_gm_reopened_and_body_tab", delay = 0.4, fn = function(r)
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
