-- 复活等待与复活商城自测：真实 GM 击杀倒计时/三方式/商城状态 + 确定性禁用态终态截图。
---@type any
local RunService = game:GetService("RunService")
if RunService == nil or not RunService:IsStudio() then return end
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Bootstrap = require("client.gate.api").Bootstrap
local TF = require("client.test.ui.ui_playtest_framework")

local Config = Kernel.Config
local SHOP_KEYS = { "SNAKE_BODY", "SPEED", "SIZE", "MAGNET", "REVIVE_TIME_CARD" }
local MODE_DEFS = {
  { id = Protocol.REVIVE_MODES.FREE, label = "免费复活" },
  { id = Protocol.REVIVE_MODES.PARADISE_COIN, label = "乐园币复活" },
  { id = Protocol.REVIVE_MODES.KEEP_REVIVE, label = "保级复活" },
}
local MODE_STATUS = { ["可复活"] = true, ["等待中"] = true, ["不可用"] = true, ["待确认"] = true }
local SHOP_STATUS = { ["购买"] = true, ["已满级"] = true, ["待确认"] = true, ["不可用"] = true }
local SHOP_EFFECTS = {
  SNAKE_BODY = "出生蛇身 +1 节", SPEED = "出生速度 +10%", SIZE = "体型间距 +10%",
  MAGNET = "吸收半径 +0.5m", REVIVE_TIME_CARD = "复活等待 -5s",
}

---@type any
local manual_panel = nil
local manual_nodes = {}

local function eui_manager()
  ---@type any
  local players = game:GetService("Players")
  local lp = players and players.LocalPlayer
  assert(lp ~= nil, "LocalPlayer unavailable")
  ---@type any
  local eui = lp.PlayerGui and lp.PlayerGui.EuiManager
  assert(eui ~= nil, "EuiManager unavailable")
  return eui
end

-- 实机 GetChildren/GetDescendants 每次返回新的 Lua 包装表，不能拿包装表本身做 key；
-- 以节点稳定 UnitId 为键做前后差集，才能精确排除自动挂载面板的同名节点。
local function snapshot_nodes(eui)
  local list = eui:GetRootNode():GetDescendants()
  assert(type(list) == "table", "GetDescendants must return table")
  local by_id = {}
  for _, node in ipairs(list) do
    assert(node.UnitId ~= nil, "EUI node missing UnitId")
    by_id[node.UnitId] = node
  end
  return by_id
end

local function diff_nodes(eui, before)
  local after = snapshot_nodes(eui)
  local by_name = {}
  for unit_id, node in pairs(after) do
    if before[unit_id] == nil and type(node.Name) == "string" then
      by_name[node.Name] = node
    end
  end
  return by_name
end

local function must_node(by_name, name)
  local node = by_name[name]
  assert(node ~= nil, "missing manual node " .. name)
  return node
end

local function assert_inside(r, child, parent, name)
  local pos, size, psize = child.Position, child.Size, parent.Size
  r:assert(name .. "_inside_x",
    pos.x >= -1 and pos.x + size.x <= psize.x + 1,
    "x=" .. tostring(pos.x) .. " w=" .. tostring(size.x) .. " pw=" .. tostring(psize.x))
  r:assert(name .. "_inside_y",
    pos.y >= -1 and pos.y + size.y <= psize.y + 1,
    "y=" .. tostring(pos.y) .. " h=" .. tostring(size.y) .. " ph=" .. tostring(psize.y))
end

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

local function assert_manual_mode(r, mode_id, expected_status, expected_touch)
  local prefix = "revive_mode_" .. mode_id
  local status = must_node(manual_nodes, prefix .. "_status")
  local button = must_node(manual_nodes, prefix .. "_button")
  r:assertEqual(prefix .. "_status_text", status.Text, expected_status)
  r:assert(prefix .. "_touch_expected", button.TouchEnabled == expected_touch,
    "expected TouchEnabled=" .. tostring(expected_touch) .. " actual=" .. tostring(button.TouchEnabled))
end

local function assert_manual_shop(r, key, expected_label, expected_touch)
  local prefix = "revive_shop_" .. key
  local status = must_node(manual_nodes, prefix .. "_status")
  local button = must_node(manual_nodes, prefix .. "_button")
  local label = must_node(manual_nodes, prefix .. "_button_text")
  r:assertEqual(prefix .. "_button_label", label.Text, expected_label)
  r:assertEqual(prefix .. "_effect_text", status.Text, SHOP_EFFECTS[key])
  r:assert(prefix .. "_touch_expected", button.TouchEnabled == expected_touch,
    "expected TouchEnabled=" .. tostring(expected_touch) .. " actual=" .. tostring(button.TouchEnabled))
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
  TF.scene("真实复活等待：倒计时、三种复活按钮与商城状态"),
  { name = "check_revive_panel", delay = 2.0, fn = function(r)
    local root = TF.findNodeOrFail(r, "revive_root", "revive_root")
    r:assertVisible("revive_root_visible", root)
    r:assertVisible("revive_modal_bg_visible", TF.findNode("revive_modal_bg"))
    r:assertVisible("revive_countdown_caption_visible", TF.findNode("revive_countdown_caption"))
    local value = TF.findNodeOrFail(r, "revive_countdown_value", "revive_countdown_value")
    local seconds = value ~= nil and countdown_seconds(value.Text) or nil
    r:assertNotNil("live_countdown_seconds_parsed", seconds)
    r.shared.countdown_first = seconds
  end },
  { name = "check_live_revive_modes", delay = 0.4, fn = function(r)
    for _, def in ipairs(MODE_DEFS) do
      local prefix = "revive_mode_" .. def.id
      r:assertVisible(prefix .. "_card_visible", TF.findNode(prefix .. "_card"))
      r:assertText(prefix .. "_label_text", TF.findNode(prefix .. "_label"), def.label)
      local price = TF.findNode(prefix .. "_price")
      r:assert(prefix .. "_price_nonempty", price ~= nil and type(price.Text) == "string" and #price.Text > 0,
        "price=" .. tostring(price and price.Text))
      if price ~= nil and def.id == Protocol.REVIVE_MODES.FREE then
        r:assertText(prefix .. "_free_price", price, "免费")
      end
      local status = TF.findNode(prefix .. "_status")
      local button = TF.findNode(prefix .. "_button")
      local label = TF.findNode(prefix .. "_button_text")
      r:assertNotNil(prefix .. "_status_exists", status)
      r:assertNotNil(prefix .. "_button_exists", button)
      r:assertNotNil(prefix .. "_button_text_exists", label)
      if status ~= nil and button ~= nil and label ~= nil then
        r:assertVisible(prefix .. "_status_visible", status)
        r:assertVisible(prefix .. "_button_visible", button)
        r:assert(prefix .. "_status_known", MODE_STATUS[status.Text] == true, "status=" .. tostring(status.Text))
        r:assertText(prefix .. "_button_text", label, def.label)
        r:assert(prefix .. "_touch_matches_ready", button.TouchEnabled == (status.Text == "可复活"),
          "touch=" .. tostring(button.TouchEnabled) .. " status=" .. tostring(status.Text))
      end
    end
  end },
  { name = "check_live_revive_shop", delay = 0.5, fn = function(r)
    r:assertVisible("revive_shop_title_visible", TF.findNode("revive_shop_title"))
    r:assertVisible("revive_shop_card_visible", TF.findNode("revive_shop_card"))
    for _, key in ipairs(SHOP_KEYS) do
      local prefix = "revive_shop_" .. key
      local name = TF.findNode(prefix .. "_name")
      local price = TF.findNode(prefix .. "_price")
      local level = TF.findNode(prefix .. "_level")
      local status = TF.findNode(prefix .. "_status")
      local button = TF.findNode(prefix .. "_button")
      local label = TF.findNode(prefix .. "_button_text")
      r:assertNotNil(prefix .. "_name_exists", name)
      r:assertNotNil(prefix .. "_level_exists", level)
      r:assertNotNil(prefix .. "_price_exists", price)
      r:assertNotNil(prefix .. "_button_exists", button)
      r:assertNotNil(prefix .. "_button_text_exists", label)
      if level ~= nil then r:assertVisible(prefix .. "_level_visible", level) end
      if status ~= nil and button ~= nil and label ~= nil then
        r:assertVisible(prefix .. "_status_visible", status)
        r:assertVisible(prefix .. "_button_visible", button)
        r:assert(prefix .. "_level_format", level ~= nil and type(level.Text) == "string"
          and level.Text:match("^%d+/%d+$") ~= nil, "level=" .. tostring(level and level.Text))
        r:assertEqual(prefix .. "_effect_text", status.Text, SHOP_EFFECTS[key])
        r:assert(prefix .. "_status_known", SHOP_STATUS[label.Text] == true, "button_label=" .. tostring(label.Text))
        r:assertTouchEnabled(prefix .. "_button_touch", button, label.Text == "购买")
      end
    end
  end },
  { name = "check_live_countdown_decreased", delay = 1.2, fn = function(r)
    local value = TF.findNode("revive_countdown_value")
    local seconds = value ~= nil and countdown_seconds(value.Text) or nil
    r:assertNotNil("live_countdown_second_sample", seconds)
    if seconds ~= nil and r.shared.countdown_first ~= nil then
      r:assert("live_countdown_decreased",
        seconds < r.shared.countdown_first or (r.shared.countdown_first == 0 and seconds == 0),
        "first=" .. tostring(r.shared.countdown_first) .. " second=" .. tostring(seconds))
    end
  end },
  TF.scene("手动实例覆盖多组合购买禁用态与安全区"),
  { name = "create_manual_revive_panel", delay = 0.3, fn = function(r)
    local eui = eui_manager()
    local before = snapshot_nodes(eui)
    local panel = Bootstrap.create_revive_panel()
    r:assertNotNil("manual_revive_created", panel)
    assert(panel ~= nil, "Bootstrap.create_revive_panel returned nil")
    manual_panel = panel
    manual_nodes = diff_nodes(eui, before)
    -- 整体抬高本实例局部 Z 层，确保终态截图不被底层真实复活面板遮住。
    for _, node in pairs(manual_nodes) do
      if type(node.LocalZOrder) == "number" then node.LocalZOrder = node.LocalZOrder + 1000 end
    end
    panel:set_visible(true)
    panel:Update(make_fixture_source(1000, 120, {
      Protocol.REVIVE_MODES.FREE, Protocol.REVIVE_MODES.PARADISE_COIN, Protocol.REVIVE_MODES.KEEP_REVIVE,
    }))
  end },
  { name = "check_manual_countdown_waiting_free", delay = 0.3, fn = function(r)
    local value = must_node(manual_nodes, "revive_countdown_value")
    local seconds = countdown_seconds(value.Text)
    r:assertNotNil("manual_countdown_parsed", seconds)
    r:assert("manual_countdown_still_positive", seconds ~= nil and seconds > 0, "text=" .. tostring(value.Text))
    assert_manual_mode(r, Protocol.REVIVE_MODES.FREE, "等待中", false)
    assert_manual_mode(r, Protocol.REVIVE_MODES.PARADISE_COIN, "可复活", true)
    assert_manual_mode(r, Protocol.REVIVE_MODES.KEEP_REVIVE, "可复活", true)
  end },
  { name = "check_manual_free_ready_at_zero", delay = 0.2, fn = function(r)
    manual_panel:Update(make_fixture_source(1010, 0, {
      Protocol.REVIVE_MODES.FREE, Protocol.REVIVE_MODES.PARADISE_COIN, Protocol.REVIVE_MODES.KEEP_REVIVE,
    }))
    r:assertText("manual_zero_countdown_text", must_node(manual_nodes, "revive_countdown_value"), "0.0s")
    assert_manual_mode(r, Protocol.REVIVE_MODES.FREE, "可复活", true)
    assert_manual_mode(r, Protocol.REVIVE_MODES.KEEP_REVIVE, "可复活", true)
  end },
  { name = "prepare_manual_final_states", delay = 0.2, fn = function(r)
    manual_panel:Update(make_fixture_source(1020, 120, { Protocol.REVIVE_MODES.FREE, Protocol.REVIVE_MODES.PARADISE_COIN }))
    r:assert("manual_pending_purchase_started",
      manual_panel:begin_purchase(Protocol.UPGRADES.MAGNET, "revive-playtest-pending-1") == true,
      "begin_purchase rejected")
  end },
  { name = "check_manual_final_states_and_safe_area", delay = 0.4, fn = function(r)
    assert_manual_mode(r, Protocol.REVIVE_MODES.FREE, "等待中", false)
    assert_manual_mode(r, Protocol.REVIVE_MODES.PARADISE_COIN, "可复活", true)
    assert_manual_mode(r, Protocol.REVIVE_MODES.KEEP_REVIVE, "不可用", false)
    assert_manual_shop(r, "SNAKE_BODY", "已满级", false)
    assert_manual_shop(r, "SPEED", "不可用", false)
    assert_manual_shop(r, "MAGNET", "待确认", false)
    assert_manual_shop(r, "SIZE", "购买", true)
    assert_manual_shop(r, "REVIVE_TIME_CARD", "购买", true)

    local root_container = must_node(manual_nodes, "revive_root")
    local bg = must_node(manual_nodes, "revive_modal_bg")
    r:assertVisible("manual_root_visible", root_container)
    r:assertVisible("manual_bg_visible", bg)
    assert_inside(r, bg, root_container, "manual_revive_modal")
    local eui = eui_manager()
    local root_size = eui:GetRootNode().Size
    local dev = eui:GetDeviceResolution()
    r:assert("manual_revive_root_inside_screen",
      root_container.Position.x >= -1 and root_container.Position.y >= -1
        and root_container.Size.x <= root_size.x + 1 and root_container.Size.y <= root_size.y + 1,
      "manual revive root outside screen")
    for _, def in ipairs(MODE_DEFS) do
      local prefix = "revive_mode_" .. def.id
      local card = must_node(manual_nodes, prefix .. "_card")
      assert_inside(r, card, bg, prefix .. "_card")
      for _, suffix in ipairs({ "label", "price", "status" }) do
        assert_inside(r, must_node(manual_nodes, prefix .. "_" .. suffix), card, prefix .. "_" .. suffix)
      end
      assert_inside(r, must_node(manual_nodes, prefix .. "_button"), card, prefix .. "_button")
    end
    local shop_card = must_node(manual_nodes, "revive_shop_card")
    assert_inside(r, shop_card, bg, "revive_shop_card")
    for _, key in ipairs(SHOP_KEYS) do
      local prefix = "revive_shop_" .. key
      for _, suffix in ipairs({ "name", "price", "level", "status", "button" }) do
        assert_inside(r, must_node(manual_nodes, prefix .. "_" .. suffix), shop_card, prefix .. "_" .. suffix)
      end
    end
    print("[TEST:GEOM] resolution=" .. tostring(dev.x) .. "x" .. tostring(dev.y)
      .. " root=" .. tostring(root_size.x) .. "x" .. tostring(root_size.y)
      .. " modal_bg=" .. tostring(bg.Position.x) .. "," .. tostring(bg.Position.y)
      .. " " .. tostring(bg.Size.x) .. "x" .. tostring(bg.Size.y))
  end },
  TF.screenshotStep("revive_waiting_shop_states"),
}

local runner = TF.createRunner("revive_panel")
TF.runSteps(runner, steps)
