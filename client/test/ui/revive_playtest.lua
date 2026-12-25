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

local Config = Kernel.Config
local COLOR = UiKit.Tokens.COLOR
local FIXTURE_WAIT_TICKS = 120 -- 30Hz 下精确对应 4.0s
local FIXTURE_WAIT_TEXT = string.format("%.1fs", FIXTURE_WAIT_TICKS / Config.TICK_RATE)
local SHOP_KEYS = { "SNAKE_BODY", "SIZE", "SPEED", "MAGNET", "REVIVE_TIME_CARD" }
local COIN_MODE = Protocol.REVIVE_MODES.PARADISE_COIN
local KEEP_MODE = Protocol.REVIVE_MODES.KEEP_REVIVE
local MODE_DEFS = {
  { id = COIN_MODE, label = "乐园币复活" },
  { id = KEEP_MODE, label = "保级复活" },
}
local MODE_EFFECTS = {
  [COIN_MODE] = "立即复活，重置本局成长属性，仅保留商城永久强化",
  [KEEP_MODE] = "跳过倒计时立即复活，保留阵亡前全部状态",
}
local COUNTDOWN_EFFECT_TEXT = "倒计时结束自动复活，重置本局成长属性，仅保留商城永久强化"
local MODE_STATUS = { ["可复活"] = true, ["不可用"] = true, ["待确认"] = true }
local SHOP_STATUS = { ["购买"] = true, ["已满级"] = true, ["待确认"] = true, ["不可用"] = true }
local SHOP_EFFECTS = {
  SNAKE_BODY = "出生蛇身 +1 节", SPEED = "出生速度 +10%", SIZE = "体型间距 +10%",
  MAGNET = "吸收半径 +0.5m", REVIVE_TIME_CARD = "复活等待 -5s",
}
local SAFE_CHILDREN = {
  "revive_shop_title", "revive_shop_card", "revive_countdown_card",
  "revive_mode_paradise_coin_card", "revive_mode_keep_revive_card", "revive_feedback_text",
}
local REMOVED_NAMES = {
  "revive_mode_free_card", "revive_mode_free_button", "revive_penalty_card", "revive_penalty_text",
}

---@type any
local manual_panel = nil
local manual_nodes = {}

local function countdown_seconds(text)
  if type(text) ~= "string" then return nil end
  return tonumber(text:match("^(%d+%.%d+)s$"))
end

local function shop_fixture_item(key, level, at_max, unavailable)
  local spec = Config.PERMANENT_UPGRADES[key]
  return {
    level = level,
    max_level = spec.MAX_LEVELS,
    price_gold_beans = spec.PRICE_GOLD_BEANS,
    at_max_level = at_max,
    unavailable = unavailable,
  }
end

local function make_fixture_source(tick, remaining_ticks, available_modes)
  local shop = {}
  for _, key in ipairs(SHOP_KEYS) do
    shop[key] = shop_fixture_item(key, 0, false, false)
  end
  local body_max = Config.PERMANENT_UPGRADES.SNAKE_BODY.MAX_LEVELS
  shop.SNAKE_BODY = shop_fixture_item("SNAKE_BODY", body_max, true, false)
  shop.SPEED = shop_fixture_item("SPEED", 0, false, true)
  return {
    tick = tick,
    local_player = {
      entity_id = 7,
      account_id = "playtest_local",
      session_revive_count = 99,
      revive = {
        remaining_ticks = remaining_ticks,
        total_ticks = 600,
        available_modes = available_modes,
      },
      shop = shop,
    },
  }
end

-- 底板铺满全屏；安全区约束落在内容区各直接子卡与底部反馈上。
local function assert_fullscreen_safe_content(r, get_node, tag)
  local root_size = PH.root_node().Size
  local bg = get_node("revive_modal_bg")
  r:assertVisible(tag .. "_bg_visible", bg)
  if bg ~= nil then
    r:assert(tag .. "_bg_fullscreen",
      math.abs(bg.Position.x) <= 1 and math.abs(bg.Position.y) <= 1
        and math.abs(bg.Size.x - root_size.x) <= 1 and math.abs(bg.Size.y - root_size.y) <= 1,
      "pos=" .. tostring(bg.Position) .. " size=" .. tostring(bg.Size)
        .. " root=" .. tostring(root_size.x) .. "x" .. tostring(root_size.y))
  end
  for _, name in ipairs(SAFE_CHILDREN) do
    local node = get_node(name)
    if node ~= nil then PH.assert_modal_safe_area(r, node, tag .. "_" .. name) end
  end
end

local function assert_removed_nodes(r, tag, node_set)
  for _, node_name in ipairs(REMOVED_NAMES) do
    r:assert(tag .. "_absent_" .. node_name, TF.findNode(node_name) == nil, "节点仍存在: " .. node_name)
    if node_set ~= nil then
      r:assert(tag .. "_manual_absent_" .. node_name, node_set[node_name] == nil, "手动实例仍存在: " .. node_name)
    end
  end
end

local function assert_manual_mode(r, mode_id, expected_status, expected_touch)
  local prefix = "revive_mode_" .. mode_id
  local card = PH.must_node(manual_nodes, prefix .. "_card")
  local label = PH.must_node(manual_nodes, prefix .. "_label")
  local price = PH.must_node(manual_nodes, prefix .. "_price")
  local effect = PH.must_node(manual_nodes, prefix .. "_effect")
  local status = PH.must_node(manual_nodes, prefix .. "_status")
  local button = PH.must_node(manual_nodes, prefix .. "_button")
  local button_text = PH.must_node(manual_nodes, prefix .. "_button_text")
  r:assertVisible(prefix .. "_manual_card_visible", card)
  r:assertVisible(prefix .. "_manual_label_visible", label)
  r:assertVisible(prefix .. "_manual_price_visible", price)
  r:assertVisible(prefix .. "_manual_effect_visible", effect)
  r:assertVisible(prefix .. "_manual_status_visible", status)
  r:assertVisible(prefix .. "_manual_button_visible", button)
  r:assertVisible(prefix .. "_manual_button_text_visible", button_text)
  r:assertEqual(prefix .. "_effect_text", effect.Text, MODE_EFFECTS[mode_id])
  r:assertEqual(prefix .. "_status_text", status.Text, expected_status)
  r:assertTouchEnabled(prefix .. "_touch_expected", button, expected_touch)
  PH.assert_button_color(r, prefix .. "_btn", button, expected_touch and COLOR.BTN_GOLD or COLOR.BTN_DISABLED)
end

local function assert_manual_shop(r, key, expected_label, expected_touch)
  local prefix = "revive_shop_" .. key
  local name = PH.must_node(manual_nodes, prefix .. "_name")
  local price = PH.must_node(manual_nodes, prefix .. "_price")
  local level = PH.must_node(manual_nodes, prefix .. "_level")
  local status = PH.must_node(manual_nodes, prefix .. "_status")
  local button = PH.must_node(manual_nodes, prefix .. "_button")
  local label = PH.must_node(manual_nodes, prefix .. "_button_text")
  r:assertVisible(prefix .. "_manual_name_visible", name)
  r:assertVisible(prefix .. "_manual_price_visible", price)
  r:assertVisible(prefix .. "_manual_level_visible", level)
  r:assertVisible(prefix .. "_manual_status_visible", status)
  r:assertVisible(prefix .. "_manual_button_visible", button)
  r:assertVisible(prefix .. "_manual_button_text_visible", label)
  r:assertEqual(prefix .. "_button_label", label.Text, expected_label)
  r:assertEqual(prefix .. "_effect_text", status.Text, SHOP_EFFECTS[key])
  r:assertTouchEnabled(prefix .. "_touch_expected", button, expected_touch)
  PH.assert_button_color(r, prefix .. "_btn", button, expected_touch and COLOR.BTN_BLUE or COLOR.BTN_DISABLED)
end

local steps = {
  TF.scene("选色入场"),
  { name = "select_color", delay = 0.6, fn = function(r)
    TF.safeClick(r, "color_3_button")
  end },
  { name = "wait_enter", delay = 1.2, fn = function(r)
    r:assertVisible("hud_card_visible", TF.findNode("hud_card_bg"))
  end },
  TF.scene("通过 GM 触发真实阵亡"),
  { name = "open_gm", delay = 0.3, fn = function(r)
    TF.safeClick(r, "gm_toggle")
  end },
  { name = "open_quick_tab", delay = 0.3, fn = function(r)
    r:assertVisible("gm_drawer_visible", TF.findNode("gm_drawer"))
    TF.safeClick(r, "gm_tab_quick")
  end },
  { name = "click_kill", delay = 0.2, fn = function(r)
    r:assertVisible("gm_page_quick_visible", TF.findNode("gm_page_quick"))
    r:assertVisible("gm_drawer_open_at_kill", TF.findNode("gm_drawer"))
    TF.safeClick(r, "gm_quick_kill")
  end },
  TF.scene("真实复活等待：全屏安全区、两张付费复活卡与商城状态"),
  { name = "check_revive_panel", delay = 1.0, fn = function(r)
    local root = TF.findNodeOrFail(r, "revive_root", "revive_root")
    TF.findNodeOrFail(r, "revive_modal_bg", "revive_modal_bg")
    r:assertVisible("revive_root_visible", root)
    assert_fullscreen_safe_content(r, TF.findNode, "live")
    local caption = TF.findNodeOrFail(r, "revive_countdown_caption", "revive_countdown_caption")
    local value = TF.findNodeOrFail(r, "revive_countdown_value", "revive_countdown_value")
    local effect = TF.findNodeOrFail(r, "revive_countdown_effect", "revive_countdown_effect")
    r:assertVisible("revive_countdown_caption_visible", caption)
    r:assertVisible("revive_countdown_value_visible", value)
    r:assertVisible("revive_countdown_effect_visible", effect)
    r:assertText("live_countdown_effect_text", effect, COUNTDOWN_EFFECT_TEXT)
    PH.assert_font_min(r, "revive_countdown_value", value, 12)
    assert_removed_nodes(r, "live", nil)
    local view = Bootstrap.view()
    local lp = type(view) == "table" and view.local_player or nil
    local revive_data = type(lp) == "table" and lp.revive or nil
    r:assertNotNil("live_snapshot_revive_present", revive_data)
    r:assert("live_snapshot_remaining_ticks_positive",
      type(revive_data) == "table" and type(revive_data.remaining_ticks) == "number" and revive_data.remaining_ticks > 0,
      "remaining_ticks=" .. tostring(revive_data and revive_data.remaining_ticks))
    local seconds = value ~= nil and countdown_seconds(value.Text) or nil
    r:assertNotNil("live_countdown_seconds_parsed", seconds)
    r:assert("live_countdown_first_positive", seconds ~= nil and seconds > 0,
      "first=" .. tostring(seconds) .. " text=" .. tostring(value and value.Text))
    r.shared.countdown_first = seconds
  end },
  { name = "check_live_revive_modes", delay = 0.3, fn = function(r)
    for _, def in ipairs(MODE_DEFS) do
      local prefix = "revive_mode_" .. def.id
      r:assertVisible(prefix .. "_card_visible", TF.findNode(prefix .. "_card"))
      local label_node = TF.findNodeOrFail(r, prefix .. "_label", prefix .. "_label")
      r:assertVisible(prefix .. "_label_visible", label_node)
      r:assertText(prefix .. "_label_text", label_node, def.label)
      local price = TF.findNodeOrFail(r, prefix .. "_price", prefix .. "_price")
      r:assertVisible(prefix .. "_price_visible", price)
      r:assert(prefix .. "_price_nonempty", price ~= nil and type(price.Text) == "string" and #price.Text > 0,
        "price=" .. tostring(price and price.Text))
      local effect = TF.findNodeOrFail(r, prefix .. "_effect", prefix .. "_effect")
      r:assertVisible(prefix .. "_effect_visible", effect)
      r:assertText(prefix .. "_effect_text", effect, MODE_EFFECTS[def.id])
      local status = TF.findNodeOrFail(r, prefix .. "_status", prefix .. "_status")
      local button = TF.findNodeOrFail(r, prefix .. "_button", prefix .. "_button")
      local button_text = TF.findNodeOrFail(r, prefix .. "_button_text", prefix .. "_button_text")
      if status ~= nil and button ~= nil and button_text ~= nil then
        r:assertVisible(prefix .. "_status_visible", status)
        r:assertVisible(prefix .. "_button_visible", button)
        r:assertVisible(prefix .. "_button_text_visible", button_text)
        r:assert(prefix .. "_status_known", MODE_STATUS[status.Text] == true, "status=" .. tostring(status.Text))
        r:assertText(prefix .. "_button_text", button_text, def.label)
        local is_ready = status.Text == "可复活"
        r:assertTouchEnabled(prefix .. "_touch_matches_ready", button, is_ready)
        PH.assert_button_color(r, prefix .. "_live_btn", button, is_ready and COLOR.BTN_GOLD or COLOR.BTN_DISABLED)
      end
    end
  end },
  { name = "check_live_revive_shop", delay = 0.4, fn = function(r)
    r:assertVisible("revive_shop_title_visible", TF.findNode("revive_shop_title"))
    r:assertVisible("revive_shop_card_visible", TF.findNode("revive_shop_card"))
    for _, key in ipairs(SHOP_KEYS) do
      local prefix = "revive_shop_" .. key
      local name = TF.findNodeOrFail(r, prefix .. "_name", prefix .. "_name")
      local price = TF.findNodeOrFail(r, prefix .. "_price", prefix .. "_price")
      local level = TF.findNodeOrFail(r, prefix .. "_level", prefix .. "_level")
      local status = TF.findNodeOrFail(r, prefix .. "_status", prefix .. "_status")
      local button = TF.findNodeOrFail(r, prefix .. "_button", prefix .. "_button")
      local label = TF.findNodeOrFail(r, prefix .. "_button_text", prefix .. "_button_text")
      r:assertVisible(prefix .. "_name_visible", name)
      r:assertVisible(prefix .. "_price_visible", price)
      r:assertVisible(prefix .. "_level_visible", level)
      r:assertVisible(prefix .. "_status_visible", status)
      r:assertVisible(prefix .. "_button_visible", button)
      r:assertVisible(prefix .. "_button_text_visible", label)
      PH.assert_font_min(r, prefix .. "_name_font", name, 12)
      PH.assert_font_min(r, prefix .. "_button_font", label, 12)
      if level ~= nil and status ~= nil and button ~= nil and label ~= nil then
        r:assert(prefix .. "_level_format", type(level.Text) == "string"
          and level.Text:match("^%d+/%d+$") ~= nil, "level=" .. tostring(level.Text))
        if key == "SNAKE_BODY" then
          r:assert("live_body_max_99", level.Text:match("/99$") ~= nil, "level=" .. tostring(level.Text))
        end
        r:assertEqual(prefix .. "_effect_text", status.Text, SHOP_EFFECTS[key])
        r:assert(prefix .. "_status_known", SHOP_STATUS[label.Text] == true, "button_label=" .. tostring(label.Text))
        local can_buy = label.Text == "购买"
        r:assertTouchEnabled(prefix .. "_button_touch", button, can_buy)
        PH.assert_button_color(r, prefix .. "_live_btn", button, can_buy and COLOR.BTN_BLUE or COLOR.BTN_DISABLED)
      end
    end
  end },
  { name = "check_live_countdown_decreased", delay = 1.2, fn = function(r)
    local value = TF.findNodeOrFail(r, "revive_countdown_value", "revive_countdown_value")
    local seconds = value ~= nil and countdown_seconds(value.Text) or nil
    r:assertNotNil("live_countdown_second_sample", seconds)
    r:assert("live_countdown_strictly_decreased",
      r.shared.countdown_first ~= nil and r.shared.countdown_first > 0
        and seconds ~= nil and seconds < r.shared.countdown_first,
      "first=" .. tostring(r.shared.countdown_first) .. " second=" .. tostring(seconds))
  end },
  TF.scene("手动实例覆盖付费卡、商城组合态、按钮配色与全屏安全区"),
  { name = "create_manual_revive_panel", delay = 0.3, fn = function(r)
    local before = PH.snapshot_nodes()
    local panel = Bootstrap.create_revive_panel()
    r:assertNotNil("manual_revive_created", panel)
    assert(panel ~= nil, "Bootstrap.create_revive_panel returned nil")
    manual_panel = panel
    manual_nodes = PH.diff_nodes(before)
    local mask_z = PH.must_node(manual_nodes, "revive_modal_mask").LocalZOrder
    local bg_z = PH.must_node(manual_nodes, "revive_modal_bg").LocalZOrder
    local shop_z = PH.must_node(manual_nodes, "revive_shop_card").LocalZOrder
    r:assert("manual_default_z_order_monotonic", mask_z < bg_z and bg_z < shop_z,
      "mask=" .. tostring(mask_z) .. " bg=" .. tostring(bg_z) .. " shop=" .. tostring(shop_z))
    for _, node in pairs(manual_nodes) do
      if type(node.LocalZOrder) == "number" then node.LocalZOrder = node.LocalZOrder + 1000 end
    end
    panel:set_visible(true)
    panel:Update(make_fixture_source(1000, FIXTURE_WAIT_TICKS, {
      Protocol.REVIVE_MODES.FREE, COIN_MODE, KEEP_MODE,
    }))
  end },
  { name = "check_manual_countdown_paid_modes", delay = 0.3, fn = function(r)
    local value = PH.must_node(manual_nodes, "revive_countdown_value")
    r:assertVisible("manual_countdown_value_visible", value)
    r:assertText("manual_countdown_exact_4s", value, FIXTURE_WAIT_TEXT)
    r:assertText("manual_countdown_effect", PH.must_node(manual_nodes, "revive_countdown_effect"), COUNTDOWN_EFFECT_TEXT)
    assert_removed_nodes(r, "manual_initial", manual_nodes)
    assert_manual_mode(r, COIN_MODE, "可复活", true)
    assert_manual_mode(r, KEEP_MODE, "可复活", true)
  end },
  { name = "check_manual_zero_countdown_paid_modes", delay = 0.2, fn = function(r)
    manual_panel:Update(make_fixture_source(1010, 0, {
      Protocol.REVIVE_MODES.FREE, COIN_MODE, KEEP_MODE,
    }))
    r:assertText("manual_zero_countdown_text", PH.must_node(manual_nodes, "revive_countdown_value"), "0.0s")
    assert_removed_nodes(r, "manual_zero", manual_nodes)
    assert_manual_mode(r, COIN_MODE, "可复活", true)
    assert_manual_mode(r, KEEP_MODE, "可复活", true)
  end },
  { name = "prepare_manual_final_states", delay = 0.2, fn = function(r)
    manual_panel:Update(make_fixture_source(1020, FIXTURE_WAIT_TICKS, {
      Protocol.REVIVE_MODES.FREE, COIN_MODE,
    }))
    r:assert("manual_pending_purchase_started",
      manual_panel:begin_purchase(Protocol.UPGRADES.MAGNET, "revive-playtest-pending-1") == true,
      "begin_purchase rejected")
  end },
  { name = "check_manual_final_states_and_safe_area", delay = 0.4, fn = function(r)
    r:assertText("manual_final_countdown_exact_4s", PH.must_node(manual_nodes, "revive_countdown_value"), FIXTURE_WAIT_TEXT)
    assert_removed_nodes(r, "manual_final", manual_nodes)
    assert_manual_mode(r, COIN_MODE, "可复活", true)
    assert_manual_mode(r, KEEP_MODE, "不可用", false)
    assert_manual_shop(r, "SNAKE_BODY", "已满级", false)
    assert_manual_shop(r, "SPEED", "不可用", false)
    assert_manual_shop(r, "MAGNET", "待确认", false)
    assert_manual_shop(r, "SIZE", "购买", true)
    assert_manual_shop(r, "REVIVE_TIME_CARD", "购买", true)

    local root_container = PH.must_node(manual_nodes, "revive_root")
    local bg = PH.must_node(manual_nodes, "revive_modal_bg")
    r:assertVisible("manual_root_visible", root_container)
    assert_fullscreen_safe_content(r, function(name) return manual_nodes[name] end, "manual")
    local root_size = PH.root_node().Size
    r:assert("manual_revive_root_inside_screen",
      root_container.Position.x >= -1 and root_container.Position.y >= -1
        and root_container.Position.x + root_container.Size.x <= root_size.x + 1
        and root_container.Position.y + root_container.Size.y <= root_size.y + 1,
      "manual revive root outside screen")
    PH.assert_inside(r, bg, root_container, "manual_revive_modal")
    for _, def in ipairs(MODE_DEFS) do
      local prefix = "revive_mode_" .. def.id
      local card = PH.must_node(manual_nodes, prefix .. "_card")
      PH.assert_inside(r, card, bg, prefix .. "_card")
      for _, suffix in ipairs({ "label", "price", "effect", "status", "button" }) do
        PH.assert_inside(r, PH.must_node(manual_nodes, prefix .. "_" .. suffix), card, prefix .. "_" .. suffix)
      end
    end
    local countdown_card = PH.must_node(manual_nodes, "revive_countdown_card")
    PH.assert_inside(r, countdown_card, bg, "revive_countdown_card")
    for _, name in ipairs({ "revive_countdown_caption", "revive_countdown_value", "revive_countdown_effect" }) do
      PH.assert_inside(r, PH.must_node(manual_nodes, name), countdown_card, name)
    end
    local shop_card = PH.must_node(manual_nodes, "revive_shop_card")
    PH.assert_inside(r, shop_card, bg, "revive_shop_card")
    for _, key in ipairs(SHOP_KEYS) do
      local prefix = "revive_shop_" .. key
      for _, suffix in ipairs({ "name", "price", "level", "status", "button" }) do
        PH.assert_inside(r, PH.must_node(manual_nodes, prefix .. "_" .. suffix), shop_card, prefix .. "_" .. suffix)
      end
    end
  end },
  TF.screenshotStep("revive_waiting_shop_states"),
}

local runner = TF.createRunner("revive_panel")
TF.runSteps(runner, steps)
