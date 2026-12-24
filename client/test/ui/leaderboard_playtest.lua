-- 榜单自测：4 Tab 互斥切换、满数据可见行数、行/卡片安全区与平台展示卡。
---@type any
local RunService = game:GetService("RunService")
if RunService == nil or not RunService:IsStudio() then return end
local Protocol = require("common.arena_messages.api").Protocol
local Bootstrap = require("client.gate.api").Bootstrap
local TF = require("client.test.ui.ui_playtest_framework")

local MAX_ROWS = 10 -- LeaderboardConfig.MAX_VISIBLE_ENTRIES：满数据上限 10 行
local TABS = { "kills", "revives", "contribution", "coins" }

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

-- EUI 节点无稳定跨父级 Parent 链假设；同实例节点在同步创建前后按引用差集精确收集，
-- 避免与自动挂载面板同名节点互相串扰。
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

local function assert_inside_bg(r, by_name, card_name)
  local bg = must_node(by_name, "leaderboard_modal_bg")
  local card = must_node(by_name, card_name)
  r:assertVisible(card_name .. "_visible", card)
  assert_inside(r, card, bg, card_name)
  local card_w = card.Size.x
  local card_h = card.Size.y
  for _, suffix in ipairs({ "title", "rank_caption", "player_caption", "value_caption" }) do
    local node = by_name[card_name .. "_" .. suffix]
    if node ~= nil then
      r:assert(node.Name .. "_in_card",
        node.Position.x >= -1 and node.Position.x + node.Size.x <= card_w + 1
          and node.Position.y >= -1 and node.Position.y + node.Size.y <= card_h + 1,
        "child outside card")
    end
  end
end

local function assert_full_board_rows(r, by_name, board, card_name)
  local prefix = "leaderboard_" .. board
  local card = must_node(by_name, card_name)
  local visible_count = 0
  local gap_seen = false
  for index = 1, MAX_ROWS do
    local row_name = prefix .. "_row_" .. tostring(index)
    local rank = must_node(by_name, row_name .. "_rank")
    local player = must_node(by_name, row_name .. "_player")
    local value = must_node(by_name, row_name .. "_value")
    -- 超出的隐藏行也会折叠在最后一行槽位内，所有槽位均不得越出子卡。
    assert_inside(r, rank, card, row_name .. "_rank")
    assert_inside(r, player, card, row_name .. "_player")
    assert_inside(r, value, card, row_name .. "_value")
    if rank.Visible == true then
      visible_count = visible_count + 1
      r:assert(row_name .. "_no_gap", not gap_seen, "visible row after hidden slot")
      r:assertEqual(row_name .. "_rank_text", rank.Text, tostring(index))
      r:assert(row_name .. "_player_nonempty",
        player.Text ~= nil and player.Text ~= "" and player.Text ~= "--",
        "empty player text")
      r:assertVisible(row_name .. "_player_shown", player)
      r:assertVisible(row_name .. "_value_shown", value)
    else
      gap_seen = true
      r:assertHidden(row_name .. "_player_hidden", player)
      r:assertHidden(row_name .. "_value_hidden", value)
    end
  end
  r:assertEqual(board .. "_full_visible_rows", visible_count, MAX_ROWS)
  r:assertHidden(board .. "_empty_placeholder_hidden", must_node(by_name, prefix .. "_empty"))
  print("[TEST:GEOM] board=" .. board .. " visible_rows=" .. tostring(visible_count)
    .. " card=" .. tostring(card.Size.x) .. "x" .. tostring(card.Size.y))
end

local function assert_platform_tab(r, by_name, board)
  for _, other in ipairs(TABS) do
    local expected = other == board
    if other == "kills" or other == "revives" then
      local card = must_node(by_name, "leaderboard_" .. other .. "_card")
      if expected then r:assertVisible("active_card_" .. other, card) else r:assertHidden("inactive_card_" .. other, card) end
    else
      local id = other == "contribution" and "contribution" or "coins"
      local card = must_node(by_name, "leaderboard_platform_" .. id .. "_card")
      if expected then r:assertVisible("active_platform_" .. id, card) else r:assertHidden("inactive_platform_" .. id, card) end
    end
  end
  if board == "kills" or board == "revives" then
    r:assertHidden("platform_title_hidden", must_node(by_name, "leaderboard_platform_title"))
  end
  if board == "contribution" or board == "coins" then
    local bg = must_node(by_name, "leaderboard_modal_bg")
    local card = must_node(by_name, "leaderboard_platform_" .. board .. "_card")
    assert_inside(r, card, bg, "platform_card_" .. board)
    r:assertVisible("platform_title_shown", must_node(by_name, "leaderboard_platform_title"))
  end
end

local function full_entries(board_offset)
  local entries = {}
  for index = 1, MAX_ROWS do
    entries[index] = {
      rank = index,
      account_id = "playtest_full_" .. tostring(board_offset + index),
      display_name = "取证玩家" .. string.format("%02d", index),
      value = 1000 - board_offset - index * 7,
    }
  end
  return entries
end

local steps = {
  TF.scene("选色入场"),
  { name = "select_color", delay = 1.0, fn = function(r)
    TF.safeClick(r, "color_3_button")
  end },
  { name = "wait_enter", delay = 2.5, fn = function(r)
    -- 开发构建下开启长时无敌，避免无操控蛇在 4 Tab 切换前撞墙转入复活态而拒绝榜单开关。
    Bootstrap.send_gm({ action = "immortal.on", value = 120 })
    r:assertVisible("hud_card_visible", TF.findNode("hud_card_bg"))
    r:assertVisible("leaderboard_toggle_visible", TF.findNode("btn_toggle_leaderboard"))
  end },
  TF.scene("真实榜单 4 Tab 互斥切换"),
  { name = "open_leaderboard", delay = 0.8, fn = function(r)
    TF.safeClick(r, "btn_toggle_leaderboard")
    r:assertVisible("leaderboard_open_immediate", TF.findNode("leaderboard_modal_bg"))
  end },
  { name = "check_default_kills_tab", delay = 0.6, fn = function(r)
    r:assertVisible("leaderboard_mask_visible", TF.findNode("leaderboard_modal_mask"))
    r:assertVisible("leaderboard_bg_visible", TF.findNode("leaderboard_modal_bg"))
    for _, tab in ipairs(TABS) do
      r:assertVisible("live_tab_visible_" .. tab, TF.findNode("leaderboard_tab_" .. tab))
    end
    r:assertText("live_kills_title", TF.findNode("leaderboard_kills_title"), "人屠榜")
    r:assertText("live_revives_title", TF.findNode("leaderboard_revives_title"), "复活榜")
    r:assertVisible("live_kills_card_on", TF.findNode("leaderboard_kills_card"))
    r:assertHidden("live_revives_card_off", TF.findNode("leaderboard_revives_card"))
    r:assertHidden("live_contribution_off", TF.findNode("leaderboard_platform_contribution_card"))
    r:assertHidden("live_coins_off", TF.findNode("leaderboard_platform_coins_card"))
  end },
  { name = "click_live_revives_tab", delay = 0.2, fn = function(r)
    TF.safeClick(r, "leaderboard_tab_revives")
  end },
  { name = "check_live_revives_tab", delay = 0.5, fn = function(r)
    r:assertVisible("live_revives_card_on", TF.findNode("leaderboard_revives_card"))
    r:assertHidden("live_kills_card_off", TF.findNode("leaderboard_kills_card"))
    r:assertHidden("live_contribution_off_2", TF.findNode("leaderboard_platform_contribution_card"))
  end },
  { name = "click_live_contribution_tab", delay = 0.2, fn = function(r)
    TF.safeClick(r, "leaderboard_tab_contribution")
  end },
  { name = "check_live_contribution_tab", delay = 0.5, fn = function(r)
    r:assertVisible("live_contribution_on", TF.findNode("leaderboard_platform_contribution_card"))
    r:assertHidden("live_kills_off_2", TF.findNode("leaderboard_kills_card"))
    r:assertHidden("live_revives_off_2", TF.findNode("leaderboard_revives_card"))
    r:assertHidden("live_coins_off_2", TF.findNode("leaderboard_platform_coins_card"))
    r:assertText("live_contribution_text", TF.findNode("leaderboard_platform_contribution_title"), "贡献榜")
  end },
  { name = "click_live_coins_tab", delay = 0.2, fn = function(r)
    TF.safeClick(r, "leaderboard_tab_coins")
  end },
  { name = "check_live_coins_tab", delay = 0.5, fn = function(r)
    r:assertVisible("live_coins_on", TF.findNode("leaderboard_platform_coins_card"))
    r:assertHidden("live_contribution_off_3", TF.findNode("leaderboard_platform_contribution_card"))
    r:assertText("live_coins_text", TF.findNode("leaderboard_platform_coins_title"), "投币榜")
  end },
  { name = "close_live_leaderboard", delay = 0.2, fn = function(r)
    TF.safeClick(r, "btn_toggle_leaderboard")
  end },
  { name = "check_live_leaderboard_closed", delay = 0.5, fn = function(r)
    r:assertHidden("live_leaderboard_bg_closed", TF.findNode("leaderboard_modal_bg"))
  end },
  TF.scene("满数据独立面板：两榜各 10 条真实渲染"),
  { name = "create_full_leaderboard_panel", delay = 0.4, fn = function(r)
    local eui = eui_manager()
    local before = snapshot_nodes(eui)
    local panel = Bootstrap.create_leaderboard_panel()
    r:assertNotNil("manual_panel_created", panel)
    assert(panel ~= nil, "Bootstrap.create_leaderboard_panel returned nil")
    manual_panel = panel
    manual_nodes = diff_nodes(eui, before)
    local ok_kills = panel:apply_message(Protocol.new_message(Protocol.MESSAGE_TYPES.LEADERBOARD, 1, {
      board = Protocol.LEADERBOARD_BOARDS.KILLS, data_version = 101, entries = full_entries(0),
    }))
    local ok_revives = panel:apply_message(Protocol.new_message(Protocol.MESSAGE_TYPES.LEADERBOARD, 2, {
      board = Protocol.LEADERBOARD_BOARDS.REVIVES, data_version = 102, entries = full_entries(100),
    }))
    r:assert("manual_kills_message_accepted", ok_kills == true, "kills rejected")
    r:assert("manual_revives_message_accepted", ok_revives == true, "revives rejected")
    panel:set_visible(true)
  end },
  { name = "check_full_modal_safe_area", delay = 0.4, fn = function(r)
    local bg = must_node(manual_nodes, "leaderboard_modal_bg")
    local mask = must_node(manual_nodes, "leaderboard_modal_mask")
    local eui = eui_manager()
    local root_size = eui:GetRootNode().Size
    local dev = eui:GetDeviceResolution()
    r:assertVisible("manual_bg_visible", bg)
    r:assertVisible("manual_mask_visible", mask)
    assert_inside(r, bg, mask, "manual_modal")
    r:assert("manual_bg_inside_root_size",
      bg.Position.x >= -1 and bg.Position.y >= -1
        and bg.Position.x + bg.Size.x <= root_size.x + 1
        and bg.Position.y + bg.Size.y <= root_size.y + 1,
      "modal bg outside root size " .. tostring(root_size.x) .. "x" .. tostring(root_size.y))
    print("[TEST:GEOM] resolution=" .. tostring(dev.x) .. "x" .. tostring(dev.y)
      .. " root=" .. tostring(root_size.x) .. "x" .. tostring(root_size.y)
      .. " modal_bg=" .. tostring(bg.Position.x) .. "," .. tostring(bg.Position.y)
      .. " " .. tostring(bg.Size.x) .. "x" .. tostring(bg.Size.y))
    r:assertEqual("manual_kills_model_entries", #manual_panel:view().boards_by_id.kills.entries, MAX_ROWS)
    r:assertVisible("manual_title_visible", must_node(manual_nodes, "leaderboard_title"))
    r:assertVisible("manual_subtitle_visible", must_node(manual_nodes, "leaderboard_subtitle"))
    assert_inside_bg(r, manual_nodes, "leaderboard_kills_card")
    assert_full_board_rows(r, manual_nodes, "kills", "leaderboard_kills_card")
  end },
  { name = "manual_revives_tab", delay = 0.2, fn = function(_r)
    TF.dispatchClick(must_node(manual_nodes, "leaderboard_tab_revives"))
  end },
  { name = "check_manual_revives_full", delay = 0.4, fn = function(r)
    assert_platform_tab(r, manual_nodes, "revives")
    assert_inside_bg(r, manual_nodes, "leaderboard_revives_card")
    assert_full_board_rows(r, manual_nodes, "revives", "leaderboard_revives_card")
  end },
  { name = "manual_contribution_tab", delay = 0.2, fn = function(_r)
    TF.dispatchClick(must_node(manual_nodes, "leaderboard_tab_contribution"))
  end },
  { name = "check_manual_contribution", delay = 0.4, fn = function(r)
    assert_platform_tab(r, manual_nodes, "contribution")
  end },
  { name = "manual_coins_tab", delay = 0.2, fn = function(_r)
    TF.dispatchClick(must_node(manual_nodes, "leaderboard_tab_coins"))
  end },
  { name = "check_manual_coins", delay = 0.4, fn = function(r)
    assert_platform_tab(r, manual_nodes, "coins")
  end },
  { name = "back_to_full_kills", delay = 0.2, fn = function(_r)
    TF.dispatchClick(must_node(manual_nodes, "leaderboard_tab_kills"))
  end },
  { name = "check_final_full_kills", delay = 0.4, fn = function(r)
    assert_platform_tab(r, manual_nodes, "kills")
    assert_full_board_rows(r, manual_nodes, "kills", "leaderboard_kills_card")
  end },
  TF.screenshotStep("leaderboard_full_kills"),
}

local runner = TF.createRunner("leaderboard_panel")
TF.runSteps(runner, steps)
