-- 开发期 GM 抽屉自测：展开、Tab 切换、无敌按钮独立取证、属性加档、发技能、改分及 HUD/蛇体快照联动。
---@type any
local RunService = game:GetService("RunService")
if RunService == nil or not RunService:IsStudio() then return end

local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local TF = require("client.test.ui.ui_playtest_framework")
local PH = require("client.test.ui.playtest_helpers")

local TICK_RATE, TABS = Kernel.Config.TICK_RATE, { "attr", "body", "skill", "immortal", "quick" }

local function check_ints(r, list) for _, p in ipairs(list) do r:assertEqual(p[1], PH.node_int(p[2]), p[3]) end end

local steps = PH.enter_arena_steps(0.6, 1.2, {
  scene = "选色入场并展开 GM 抽屉（未预置无敌）", require_gm = true, check_snake = true,
})

local function add_attr(key, cn_label)
  steps[#steps + 1] = { name = "inc_" .. key, delay = 0.3, fn = function(r)
    local s = PH.find_local_snake()
    local tier = s and s.attributes and s.attributes[key .. "_tier"] or nil
    r:assertNotNil("snake_" .. key .. "_before", tier)
    r.shared[key .. "_before"] = tier or 0
    TF.safeClick(r, "gm_attr_" .. key .. "_plus")
  end }
  steps[#steps + 1] = { name = "wait_" .. key, delay = 1.0, fn = function(r)
    local exp, s = r.shared[key .. "_before"] + 1, PH.find_local_snake()
    r:assert("gm_" .. key .. "_ack", PH.text_has("gm_status", cn_label) and PH.text_has("gm_status", tostring(exp)))
    r:assertEqual("snake_" .. key .. "_inc", s and s.attributes and s.attributes[key .. "_tier"], exp)
    check_ints(r, {
      { "hud_" .. key, "stat_" .. key .. "_value", exp }, { "gm_" .. key, "gm_attr_" .. key .. "_value", exp },
    })
    r.shared["exp_" .. key] = exp
  end }
end

steps[#steps + 1] = PH.click_step("open_gm", "gm_toggle", 0.2)
steps[#steps + 1] = { name = "check_gm_and_open_immortal", delay = 0.3, fn = function(r)
  PH.assert_visible_all(r, "", nil, { "gm_drawer", "gm_title", "gm_status" })
  PH.log_node_geom("gm_drawer", TF.findNode("gm_drawer"))
  local vis = 0
  for _, tab in ipairs(TABS) do
    r:assertVisible("gm_tab_" .. tab, TF.findNode("gm_tab_" .. tab))
    local page = TF.findNodeOrFail(r, "gm_page_" .. tab, "gm_page_" .. tab)
    if page ~= nil and page.Visible == true then vis = vis + 1 end
  end
  r:assertEqual("gm_visible_page_count", vis, 1)
  TF.safeClick(r, "gm_tab_immortal")
end }
steps[#steps + 1] = { name = "click_immortal", delay = 0.2, fn = function(r)
  r:assertVisible("gm_page_immortal", TF.findNode("gm_page_immortal"))
  TF.safeClick(r, "gm_immortal_on")
end }
steps[#steps + 1] = { name = "verify_immortal_10s_and_extend", delay = 1.0, fn = function(r)
  local s = PH.find_local_snake()
  local ticks = s and s.buffs and s.buffs.golden_bell_ticks or 0
  local sec = PH.parse_seconds((TF.findNode("status_golden_bell_time") or {}).Text)
  r:assert("immortal_10s_ok", PH.text_has("gm_status", "无敌锁开启 10 秒")
    and PH.text_has("status_golden_bell_name", "金钟罩") and ticks > 0 and ticks <= 10 * TICK_RATE
    and sec ~= nil and sec > 0 and sec <= 10.5)
  r:assert("extend_immortal_120s", PH.ensure_dev_immortal(120) == true)
end }
steps[#steps + 1] = { name = "verify_120s_and_open_attr", delay = 0.8, fn = function(r)
  local s = PH.find_local_snake()
  r:assert("immortal_120s_ok", PH.text_has("gm_status", "120")
    and (s and s.buffs and s.buffs.golden_bell_ticks or 0) > 90 * TICK_RATE)
  TF.safeClick(r, "gm_tab_attr")
end }

steps[#steps + 1] = { name = "check_attr_page", delay = 0.4, fn = function(r)
  PH.assert_visible_all(r, "", nil,
    { "gm_page_attr", "gm_attr_speed_label", "gm_attr_speed_plus", "gm_attr_speed_minus" })
  r:assertHidden("gm_page_body_hidden", TF.findNode("gm_page_body"))
end }
add_attr("speed", "速度档位")
add_attr("size", "体型档位")
steps[#steps + 1] = { name = "open_and_click_skill", delay = 0.3, fn = function(r)
  TF.safeClick(r, "gm_tab_skill")
  r:assertVisible("gm_page_skill", TF.findNode("gm_page_skill"))
  TF.safeClick(r, "gm_skill_GoldenBell")
end }
steps[#steps + 1] = { name = "wait_skill_and_click_score", delay = 1.0, fn = function(r)
  local s = PH.find_local_snake()
  r:assert("gm_skill_ok", PH.text_has("gm_status", "GoldenBell") and PH.text_has("skill_name", "金钟罩")
    and s ~= nil and s.held_skill == Protocol.SKILLS.GOLDEN_BELL)
  r:assertVisible("gm_drawer_open", TF.findNode("gm_drawer"))
  r.shared.sc0, r.shared.sg0 = s and s.score or 0, s and #(s.segments or {}) or 0
  TF.safeClick(r, "gm_tab_body")
  r:assertVisible("gm_page_body", TF.findNode("gm_page_body"))
  TF.safeClick(r, "gm_body_score_plus")
end }
steps[#steps + 1] = { name = "wait_score_and_collapse", delay = 1.0, fn = function(r)
  local s = PH.find_local_snake()
  if s == nil then return r:assertNotNil("snake_after_score", nil) end
  local segs = #(s.segments or {})
  r:assert("score_grew", PH.text_has("gm_status", "积分") and s.score >= r.shared.sc0 + 100 and segs > r.shared.sg0)
  check_ints(r, {
    { "gm_score", "gm_body_score_value", s.score }, { "hud_score", "stat_score_value", s.score },
    { "gm_segments", "gm_body_segment_value", segs }, { "hud_segments", "stat_segments_value", segs },
  })
  print(string.format("[TEST:GEOM] gm_snake_linkage score=%s->%s segs=%s->%s speed=%s size=%s skill=%s",
    r.shared.sc0, s.score, r.shared.sg0, segs, s.attributes.speed_tier, s.attributes.size_tier, tostring(s.held_skill)))
  TF.safeClick(r, "gm_collapse")
end }

steps[#steps + 1] = { name = "verify_hud_and_reopen_gm", delay = 0.6, fn = function(r)
  local s = PH.find_local_snake()
  r:assertNotNil("snake_alive", s)
  PH.assert_visible_all(r, "hud", nil, { "hud_card_bg", "status_golden_bell_name", "hud_skill_bg" })
  r:assert("hud_skill_still_bell", PH.text_has("skill_name", "金钟罩"))
  if s ~= nil then
    check_ints(r, {
      { "hud_score", "stat_score_value", s.score }, { "hud_segments", "stat_segments_value", #s.segments },
      { "hud_speed", "stat_speed_value", r.shared.exp_speed }, { "hud_size", "stat_size_value", r.shared.exp_size },
    })
  end
  PH.click_all(r, { "gm_toggle", "gm_tab_body" })
end }
steps[#steps + 1] = { name = "verify_final_gm_body", delay = 0.4, fn = function(r)
  PH.assert_visible_all(r, "final", nil, { "gm_drawer", "gm_page_body" })
end }
steps[#steps + 1] = TF.screenshotStep("gm_panel")

TF.runSteps(TF.createRunner("gm_panel"), steps)
