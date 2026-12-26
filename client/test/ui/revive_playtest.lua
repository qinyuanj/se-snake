-- 复活等待与复活商城自测：真实 GM 击杀验证自动免费复活与倒计时递减，手动实例覆盖付费卡与商城组合态、全屏和安全区。
---@type any
local RunService = game:GetService("RunService")
if RunService == nil or not RunService:IsStudio() then return end

local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local UiKit = require("client.arena_panels.api")
local Bootstrap = require("client.gate.api").Bootstrap
local TF = require("client.test.ui.ui_playtest_framework")
local PH = require("client.test.ui.playtest_helpers")

local Config, COLOR = Kernel.Config, UiKit.Tokens.COLOR
local WAIT_TICKS = 120 -- 30Hz 下精确对应 4.0s
local WAIT_TEXT = string.format("%.1fs", WAIT_TICKS / Config.TICK_RATE)
local COIN_MODE, KEEP_MODE = Protocol.REVIVE_MODES.PARADISE_COIN, Protocol.REVIVE_MODES.KEEP_REVIVE
local MODE_DEFS = {
  { id = COIN_MODE, label = "乐园币复活", effect = "立即复活，重置本局成长属性，仅保留商城永久强化" },
  { id = KEEP_MODE, label = "保级复活", effect = "跳过倒计时立即复活，保留阵亡前全部状态" },
}
local SHOP_SPECS = {
  { key = "SNAKE_BODY", effect = "出生蛇身 +1 节", label = "已满级", touch = false },
  { key = "SIZE", effect = "体型间距 +10%", label = "购买", touch = true },
  { key = "SPEED", effect = "出生速度 +10%", label = "不可用", touch = false },
  { key = "MAGNET", effect = "吸收半径 +0.5m", label = "待确认", touch = false },
  { key = "REVIVE_TIME_CARD", effect = "复活等待 -5s", label = "购买", touch = true },
}
local CD_EFFECT = "倒计时结束自动复活，重置本局成长属性，仅保留商城永久强化"
local MODE_OK = { ["可复活"] = true, ["不可用"] = true, ["待确认"] = true }
local SHOP_OK = { ["购买"] = true, ["已满级"] = true, ["待确认"] = true, ["不可用"] = true }
local SAFE_CHILDREN = {
  "revive_shop_title", "revive_shop_card", "revive_countdown_card",
  "revive_mode_paradise_coin_card", "revive_mode_keep_revive_card", "revive_feedback_text",
}
local REMOVED_NAMES = {
  "revive_mode_free_card", "revive_mode_free_button", "revive_penalty_card", "revive_penalty_text",
}

local node = PH.node

local function make_fixture(tick, rem, modes)
  local shop = {}
  for _, it in ipairs(SHOP_SPECS) do
    local s = Config.PERMANENT_UPGRADES[it.key]
    shop[it.key] = {
      level = it.key == "SNAKE_BODY" and s.MAX_LEVELS or 0, max_level = s.MAX_LEVELS,
      price_gold_beans = s.PRICE_GOLD_BEANS, at_max_level = it.key == "SNAKE_BODY", unavailable = it.key == "SPEED",
    }
  end
  return { tick = tick, local_player = {
    entity_id = 7, account_id = "playtest_local", session_revive_count = 99, shop = shop,
    revive = { remaining_ticks = rem, total_ticks = 600, available_modes = modes },
  } }
end

-- 底板铺满全屏；安全区约束落在内容区各直接子卡与底部反馈上。
local function assert_fullscreen_safe(r, lk, tag)
  local rs, bg = assert(TF.rootNode, "no rootNode").Size, node(lk, "revive_modal_bg")
  r:assertVisible(tag .. "_bg_visible", bg)
  if bg ~= nil then
    r:assert(tag .. "_bg_fullscreen", math.abs(bg.Position.x) <= 1 and math.abs(bg.Position.y) <= 1
      and math.abs(bg.Size.x - rs.x) <= 1 and math.abs(bg.Size.y - rs.y) <= 1)
  end
  for _, name in ipairs(SAFE_CHILDREN) do
    local n = node(lk, name)
    if n ~= nil then PH.assert_modal_safe_area(r, n, tag .. "_" .. name) end
  end
end

local function assert_removed(r, tag, ns)
  for _, name in ipairs(REMOVED_NAMES) do
    r:assert(tag .. "_absent_" .. name, TF.findNode(name) == nil and (ns == nil or ns[name] == nil))
  end
end

local function assert_btn(r, p, btn, touch, col)
  r:assertTouchEnabled(p .. "_touch", btn, touch)
  local c = btn ~= nil and btn.Color or nil
  r:assert(p .. "_btn_color_match", c ~= nil and PH.color_near(c, col, 2))
end

local function assert_mode(r, lk, def, exp_st, exp_t)
  local p = "revive_mode_" .. def.id
  PH.assert_visible_all(r, lk and "m" or "l", lk,
    PH.prefixed(p, { "card", "label", "price", "effect", "status", "button", "button_text" }))
  local pr, st, btn = node(lk, p .. "_price"), node(lk, p .. "_status"), node(lk, p .. "_button")
  local lb, ef, bt = node(lk, p .. "_label"), node(lk, p .. "_effect"), node(lk, p .. "_button_text")
  r:assert(p .. "_texts", lb.Text == def.label and ef.Text == def.effect and bt.Text == def.label
    and pr ~= nil and type(pr.Text) == "string" and #pr.Text > 0)
  if st == nil or btn == nil then return end
  local touch = st.Text == "可复活"
  if exp_st ~= nil then touch = exp_t end
  r:assert(p .. "_status", (exp_st ~= nil and st.Text == exp_st) or (exp_st == nil and MODE_OK[st.Text] == true))
  assert_btn(r, p, btn, touch, touch and COLOR.BTN_GOLD or COLOR.BTN_DISABLED)
end

local function assert_shop(r, lk, it, is_m)
  local p = "revive_shop_" .. it.key
  PH.assert_visible_all(r, is_m and "m" or "l", lk,
    PH.prefixed(p, { "name", "price", "level", "status", "button", "button_text" }))
  local lv, st, btn, lbl = node(lk, p .. "_level"), node(lk, p .. "_status"),
    node(lk, p .. "_button"), node(lk, p .. "_button_text")
  PH.assert_font_min(r, p .. "_nf", node(lk, p .. "_name"), 12)
  PH.assert_font_min(r, p .. "_bf", lbl, 12)
  if lv == nil or st == nil or btn == nil or lbl == nil then return end
  local touch = lbl.Text == "购买"
  if is_m then touch = it.touch end
  local live_ok = type(lv.Text) == "string" and lv.Text:match("^%d+/%d+$") ~= nil
    and (it.key ~= "SNAKE_BODY" or lv.Text:match("/99$") ~= nil) and SHOP_OK[lbl.Text] == true
  r:assert(p .. "_state", st.Text == it.effect and ((is_m and lbl.Text == it.label) or (not is_m and live_ok)))
  assert_btn(r, p, btn, touch, touch and COLOR.BTN_BLUE or COLOR.BTN_DISABLED)
end

local steps = PH.enter_arena_steps(0.6, 1.2, { check_nodes = { "hud_card_bg" } }, {
  TF.scene("通过 GM 触发真实阵亡并验证实时复活面板"),
  PH.click_step("open_gm", "gm_toggle", 0.3),
  PH.click_step("open_quick_tab", "gm_tab_quick", 0.3),
  PH.click_step("click_kill", "gm_quick_kill", 0.2),

  { name = "check_revive_panel_and_items", delay = 1.0, fn = function(r)
    PH.assert_visible_all(r, "live", nil, {
      "revive_root", "revive_modal_bg", "revive_shop_title", "revive_shop_card",
      "revive_countdown_caption", "revive_countdown_value", "revive_countdown_effect",
    })
    assert_fullscreen_safe(r, nil, "live")
    local val, view = TF.findNode("revive_countdown_value"), Bootstrap.view()
    r:assertText("live_cd_effect", TF.findNode("revive_countdown_effect"), CD_EFFECT)
    PH.assert_font_min(r, "revive_countdown_value", val, 12)
    assert_removed(r, "live", nil)
    local rev = type(view) == "table" and view.local_player and view.local_player.revive or nil
    local sec = val ~= nil and PH.parse_seconds(val.Text) or nil
    r:assert("live_rem_pos", type(rev) == "table" and (rev.remaining_ticks or 0) > 0 and sec ~= nil and sec > 0)
    r.shared.cd1 = sec
    for _, def in ipairs(MODE_DEFS) do assert_mode(r, nil, def, nil, nil) end
    for _, it in ipairs(SHOP_SPECS) do assert_shop(r, nil, it, false) end
  end },

  { name = "check_live_countdown_decreased", delay = 1.2, fn = function(r)
    local sec = PH.parse_seconds((TF.findNode("revive_countdown_value") or {}).Text)
    r:assert("live_countdown_decreased", r.shared.cd1 ~= nil and sec ~= nil and sec < r.shared.cd1)
  end },

  TF.scene("手动实例覆盖付费卡、商城组合态、按钮配色与全屏安全区"),
  { name = "create_and_verify_manual_revive", delay = 0.4, fn = function(r)
    local panel, m = PH.open_manual_panel(r, Bootstrap.create_revive_panel, "manual_revive")
    r:assert("manual_z_order", node(m, "revive_modal_mask").LocalZOrder < node(m, "revive_modal_bg").LocalZOrder
      and node(m, "revive_modal_bg").LocalZOrder < node(m, "revive_shop_card").LocalZOrder)
    for _, n in pairs(m) do
      if type(n.LocalZOrder) == "number" then n.LocalZOrder = n.LocalZOrder + 1000 end
    end
    panel:set_visible(true)
    local all_m = { Protocol.REVIVE_MODES.FREE, COIN_MODE, KEEP_MODE }
    for _, ph in ipairs({
      { "init", 1000, WAIT_TICKS, all_m, WAIT_TEXT, "可复活", true },
      { "zero", 1010, 0, all_m, "0.0s", "可复活", true },
      { "final", 1020, WAIT_TICKS, { Protocol.REVIVE_MODES.FREE, COIN_MODE }, WAIT_TEXT, "不可用", false },
    }) do
      panel:Update(make_fixture(ph[2], ph[3], ph[4]))
      r:assertText(ph[1] .. "_cd", node(m, "revive_countdown_value"), ph[5])
      assert_removed(r, ph[1], m)
      assert_mode(r, m, MODE_DEFS[1], "可复活", true)
      assert_mode(r, m, MODE_DEFS[2], ph[6], ph[7])
    end

    r:assertText("manual_cd_effect", node(m, "revive_countdown_effect"), CD_EFFECT)
    r:assert("manual_pending", panel:begin_purchase(Protocol.UPGRADES.MAGNET, "revive-playtest-pending-1") == true)
    for _, it in ipairs(SHOP_SPECS) do assert_shop(r, m, it, true) end
    local root_c, bg, shop_c = node(m, "revive_root"), node(m, "revive_modal_bg"), node(m, "revive_shop_card")
    r:assertVisible("manual_root_visible", root_c)
    assert_fullscreen_safe(r, m, "manual")
    PH.assert_inside(r, root_c, nil, "manual_revive_root_screen")
    PH.assert_inside(r, bg, root_c, "manual_revive_modal")
    PH.assert_box(r, bg, "revive_countdown_card", m, PH.prefixed("revive_countdown", { "caption", "value", "effect" }))
    for _, def in ipairs(MODE_DEFS) do
      local p = "revive_mode_" .. def.id
      PH.assert_box(r, bg, p .. "_card", m, PH.prefixed(p, { "label", "price", "effect", "status", "button" }))
    end
    PH.assert_inside(r, shop_c, bg, "revive_shop_card")
    for _, it in ipairs(SHOP_SPECS) do
      PH.assert_inside_all(r, shop_c, m, "",
        PH.prefixed("revive_shop_" .. it.key, { "name", "price", "level", "status", "button" }))
    end
  end },
  TF.screenshotStep("revive_waiting_shop_states"),
})

TF.runSteps(TF.createRunner("revive_panel"), steps)
