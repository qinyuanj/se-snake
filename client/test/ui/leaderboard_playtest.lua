-- 榜单自测：4 Tab 互斥切换、榜头字阶、CoreGui 模态安全带、两榜满数据可见行数与防重叠。
---@type any
local RunService = game:GetService("RunService")
if RunService == nil or not RunService:IsStudio() then return end
local Protocol = require("common.arena_messages.api").Protocol
local Bootstrap = require("client.gate.api").Bootstrap
local TF = require("client.test.ui.ui_playtest_framework")
local PH = require("client.test.ui.playtest_helpers")

local FULL_ENTRY_COUNT = 10 -- 满榜数据条数上限（横屏目标画幅 10 行全显）
local TABS = { "kills", "revives", "contribution", "coins" }
local TAB_CARDS = {
  kills = "leaderboard_kills_card",
  revives = "leaderboard_revives_card",
  contribution = "leaderboard_platform_contribution_card",
  coins = "leaderboard_platform_coins_card",
}
local BOARD_TITLES = { kills = "人屠榜", revives = "复活榜" }
local PLATFORM_TITLES = { contribution = "贡献榜", coins = "投币榜" }

---@type any
local manual_panel = nil
local manual_nodes = {}
---@type any
local manual_frame = nil

local function full_entries(board_id)
  local is_kills = board_id == Protocol.LEADERBOARD_BOARDS.KILLS
  local prefix = is_kills and "人屠取证" or "复活取证"
  local base = is_kills and 900 or 500
  local entries = {}
  for index = 1, FULL_ENTRY_COUNT do
    entries[index] = {
      rank = index,
      account_id = "playtest_" .. board_id .. "_" .. tostring(index),
      display_name = prefix .. string.format("%02d", index),
      value = base - index * 7,
    }
  end
  return entries
end

local function lookup_node(by_name, name)
  if by_name ~= nil then
    return PH.must_node(by_name, name)
  end
  return TF.findNode(name)
end

local function assert_active_tab(r, scope_prefix, by_name, active_tab)
  for _, tab in ipairs(TABS) do
    local card = lookup_node(by_name, TAB_CARDS[tab])
    if tab == active_tab then
      r:assertVisible(scope_prefix .. "_" .. active_tab .. "_active_card", card)
    else
      r:assertHidden(scope_prefix .. "_" .. active_tab .. "_hides_" .. tab, card)
    end
  end
  local platform_title = lookup_node(by_name, "leaderboard_platform_title")
  if active_tab == "kills" or active_tab == "revives" then
    r:assertHidden(scope_prefix .. "_" .. active_tab .. "_hides_platform_title", platform_title)
  else
    r:assertVisible(scope_prefix .. "_" .. active_tab .. "_shows_platform_title", platform_title)
    PH.assert_font_min(r, scope_prefix .. "_" .. active_tab .. "_platform_title", platform_title, 12)
    local title_node = lookup_node(by_name, "leaderboard_platform_" .. active_tab .. "_title")
    r:assertVisible(scope_prefix .. "_" .. active_tab .. "_card_title_visible", title_node)
    r:assertText(scope_prefix .. "_" .. active_tab .. "_card_title_text", title_node, PLATFORM_TITLES[active_tab])
    PH.assert_font_min(r, scope_prefix .. "_" .. active_tab .. "_card_title", title_node, 12)
  end
end

local function assert_board_headers(r, scope_prefix, by_name, board)
  local card_name = TAB_CARDS[board]
  local bg = lookup_node(by_name, "leaderboard_modal_bg")
  local card = lookup_node(by_name, card_name)
  PH.assert_inside(r, card, bg, scope_prefix .. "_" .. card_name)
  local prefix = "leaderboard_" .. board
  local title = lookup_node(by_name, prefix .. "_title")
  r:assertVisible(scope_prefix .. "_" .. board .. "_title_visible", title)
  r:assertText(scope_prefix .. "_" .. board .. "_title_text", title, BOARD_TITLES[board])
  PH.assert_font_min(r, scope_prefix .. "_" .. board .. "_title", title, 12)
  PH.assert_inside(r, title, card, scope_prefix .. "_" .. board .. "_title")
  for _, suffix in ipairs({ "rank_caption", "player_caption", "value_caption" }) do
    local caption = lookup_node(by_name, prefix .. "_" .. suffix)
    r:assertVisible(scope_prefix .. "_" .. board .. "_" .. suffix .. "_visible", caption)
    PH.assert_font_min(r, scope_prefix .. "_" .. board .. "_" .. suffix, caption, 12)
    PH.assert_inside(r, caption, card, scope_prefix .. "_" .. board .. "_" .. suffix)
  end
end

local function assert_full_board_rows(r, by_name, board, expected_entries)
  local prefix = "leaderboard_" .. board
  local card = PH.must_node(by_name, TAB_CARDS[board])
  local visible_count = 0
  local gap_seen = false
  local prev_rank_y = nil
  for index = 1, FULL_ENTRY_COUNT do
    local row_name = prefix .. "_row_" .. tostring(index)
    local rank = PH.must_node(by_name, row_name .. "_rank")
    local player = PH.must_node(by_name, row_name .. "_player")
    local value = PH.must_node(by_name, row_name .. "_value")
    PH.assert_inside(r, rank, card, row_name .. "_rank")
    PH.assert_inside(r, player, card, row_name .. "_player")
    PH.assert_inside(r, value, card, row_name .. "_value")
    if rank.Visible == true then
      visible_count = visible_count + 1
      r:assert(row_name .. "_no_gap", not gap_seen, "visible row after hidden slot")
      local exp = expected_entries[index]
      r:assertEqual(row_name .. "_rank_text", rank.Text, tostring(exp.rank))
      r:assertEqual(row_name .. "_player_text", player.Text, exp.display_name)
      r:assertEqual(row_name .. "_value_text", value.Text, tostring(exp.value))
      r:assertVisible(row_name .. "_player_shown", player)
      r:assertVisible(row_name .. "_value_shown", value)
      PH.assert_font_min(r, row_name .. "_rank_font", rank, 12)
      PH.assert_font_min(r, row_name .. "_player_font", player, 12)
      PH.assert_font_min(r, row_name .. "_value_font", value, 12)
      -- EUI y 轴向上，连续行必须自上而下分离且不重叠。
      if prev_rank_y ~= nil then
        r:assert(row_name .. "_non_overlapping_y",
          rank.Position.y + rank.Size.y <= prev_rank_y + 1,
          "prev_y=" .. tostring(prev_rank_y) .. " cur_top=" .. tostring(rank.Position.y + rank.Size.y))
      end
      prev_rank_y = rank.Position.y
    else
      gap_seen = true
      r:assertHidden(row_name .. "_player_hidden", player)
      r:assertHidden(row_name .. "_value_hidden", value)
    end
  end
  if manual_frame ~= nil and not manual_frame.is_portrait and manual_frame.modal_avail_height >= 640 then
    r:assertEqual(board .. "_landscape_full_10_rows", visible_count, FULL_ENTRY_COUNT)
  else
    r:assert(board .. "_visible_rows_in_bounds", visible_count >= 1 and visible_count <= FULL_ENTRY_COUNT,
      "visible=" .. tostring(visible_count))
  end
  r:assertHidden(board .. "_empty_placeholder_hidden", PH.must_node(by_name, prefix .. "_empty"))
  print("[TEST:GEOM] board=" .. board .. " visible_rows=" .. tostring(visible_count)
    .. " card=" .. tostring(card.Size.x) .. "x" .. tostring(card.Size.y))
end

local KILLS_FIXTURE = full_entries(Protocol.LEADERBOARD_BOARDS.KILLS)
local REVIVES_FIXTURE = full_entries(Protocol.LEADERBOARD_BOARDS.REVIVES)

local steps = {
  TF.scene("选色入场"),
  { name = "select_color", delay = 0.8, fn = function(r)
    TF.safeClick(r, "color_3_button")
  end },
  { name = "wait_enter", delay = 2.0, fn = function(r)
    PH.ensure_dev_immortal(120)
    r:assertVisible("hud_card_visible", TF.findNode("hud_card_bg"))
    r:assertVisible("leaderboard_toggle_visible", TF.findNode("btn_toggle_leaderboard"))
  end },
  TF.scene("真实榜单 4 Tab 全量互斥切换与榜头字阶"),
  { name = "open_leaderboard", delay = 0.6, fn = function(r)
    TF.safeClick(r, "btn_toggle_leaderboard")
    r:assertVisible("leaderboard_open_immediate", TF.findNode("leaderboard_modal_bg"))
  end },
  { name = "check_live_kills_tab", delay = 0.4, fn = function(r)
    r:assertVisible("leaderboard_mask_visible", TF.findNode("leaderboard_modal_mask"))
    local bg = TF.findNodeOrFail(r, "leaderboard_modal_bg", "leaderboard_modal_bg")
    r:assertVisible("leaderboard_bg_visible", bg)
    if bg ~= nil then PH.assert_modal_safe_area(r, bg, "live_leaderboard_modal") end
    for _, tab in ipairs(TABS) do
      r:assertVisible("live_tab_visible_" .. tab, TF.findNode("leaderboard_tab_" .. tab))
    end
    assert_active_tab(r, "live", nil, "kills")
    assert_board_headers(r, "live", nil, "kills")
  end },
  { name = "click_live_revives_tab", delay = 0.2, fn = function(r)
    TF.safeClick(r, "leaderboard_tab_revives")
  end },
  { name = "check_live_revives_tab", delay = 0.4, fn = function(r)
    assert_active_tab(r, "live", nil, "revives")
    assert_board_headers(r, "live", nil, "revives")
  end },
  { name = "click_live_contribution_tab", delay = 0.2, fn = function(r)
    TF.safeClick(r, "leaderboard_tab_contribution")
  end },
  { name = "check_live_contribution_tab", delay = 0.4, fn = function(r)
    assert_active_tab(r, "live", nil, "contribution")
  end },
  { name = "click_live_coins_tab", delay = 0.2, fn = function(r)
    TF.safeClick(r, "leaderboard_tab_coins")
  end },
  { name = "check_live_coins_tab", delay = 0.4, fn = function(r)
    assert_active_tab(r, "live", nil, "coins")
  end },
  { name = "close_live_leaderboard", delay = 0.2, fn = function(r)
    TF.safeClick(r, "btn_toggle_leaderboard")
  end },
  { name = "check_live_leaderboard_closed", delay = 0.4, fn = function(r)
    r:assertHidden("live_leaderboard_bg_closed", TF.findNode("leaderboard_modal_bg"))
  end },
  TF.scene("满数据独立面板：两榜各 10 条真实渲染与 CoreGui 安全带"),
  { name = "create_full_leaderboard_panel", delay = 0.4, fn = function(r)
    local before = PH.snapshot_nodes()
    local panel = Bootstrap.create_leaderboard_panel()
    r:assertNotNil("manual_panel_created", panel)
    assert(panel ~= nil, "Bootstrap.create_leaderboard_panel returned nil")
    manual_panel = panel
    manual_nodes = PH.diff_nodes(before)
    -- 使用较高 data_version，避免会话内低版本真实榜单广播覆盖独立满数据夹具。
    local ok_kills = panel:apply_message(Protocol.new_message(Protocol.MESSAGE_TYPES.LEADERBOARD, 1, {
      board = Protocol.LEADERBOARD_BOARDS.KILLS, data_version = 100001, entries = KILLS_FIXTURE,
    }))
    local ok_revives = panel:apply_message(Protocol.new_message(Protocol.MESSAGE_TYPES.LEADERBOARD, 2, {
      board = Protocol.LEADERBOARD_BOARDS.REVIVES, data_version = 100002, entries = REVIVES_FIXTURE,
    }))
    r:assert("manual_kills_message_accepted", ok_kills == true, "kills rejected")
    r:assert("manual_revives_message_accepted", ok_revives == true, "revives rejected")
    panel:set_visible(true)
  end },
  { name = "check_full_modal_safe_area_and_kills", delay = 0.4, fn = function(r)
    local bg = PH.must_node(manual_nodes, "leaderboard_modal_bg")
    local mask = PH.must_node(manual_nodes, "leaderboard_modal_mask")
    r:assertVisible("manual_bg_visible", bg)
    r:assertVisible("manual_mask_visible", mask)
    PH.assert_inside(r, bg, mask, "manual_modal")
    manual_frame = PH.assert_modal_safe_area(r, bg, "manual_leaderboard_modal")
    r:assertEqual("manual_kills_model_entries", #manual_panel:view().boards_by_id.kills.entries, FULL_ENTRY_COUNT)
    r:assertVisible("manual_title_visible", PH.must_node(manual_nodes, "leaderboard_title"))
    r:assertVisible("manual_subtitle_visible", PH.must_node(manual_nodes, "leaderboard_subtitle"))
    PH.assert_font_min(r, "manual_title", PH.must_node(manual_nodes, "leaderboard_title"), 12)
    PH.assert_font_min(r, "manual_subtitle", PH.must_node(manual_nodes, "leaderboard_subtitle"), 12)
    assert_active_tab(r, "manual", manual_nodes, "kills")
    assert_board_headers(r, "manual", manual_nodes, "kills")
    assert_full_board_rows(r, manual_nodes, "kills", KILLS_FIXTURE)
  end },
  { name = "manual_revives_tab", delay = 0.2, fn = function(_r)
    TF.dispatchClick(PH.must_node(manual_nodes, "leaderboard_tab_revives"))
  end },
  { name = "check_manual_revives_full", delay = 0.4, fn = function(r)
    assert_active_tab(r, "manual", manual_nodes, "revives")
    assert_board_headers(r, "manual", manual_nodes, "revives")
    assert_full_board_rows(r, manual_nodes, "revives", REVIVES_FIXTURE)
  end },
  { name = "manual_contribution_tab", delay = 0.2, fn = function(_r)
    TF.dispatchClick(PH.must_node(manual_nodes, "leaderboard_tab_contribution"))
  end },
  { name = "check_manual_contribution", delay = 0.4, fn = function(r)
    assert_active_tab(r, "manual", manual_nodes, "contribution")
    PH.assert_inside(r, PH.must_node(manual_nodes, "leaderboard_platform_contribution_card"),
      PH.must_node(manual_nodes, "leaderboard_modal_bg"), "manual_platform_contribution_card")
  end },
  { name = "manual_coins_tab", delay = 0.2, fn = function(_r)
    TF.dispatchClick(PH.must_node(manual_nodes, "leaderboard_tab_coins"))
  end },
  { name = "check_manual_coins", delay = 0.4, fn = function(r)
    assert_active_tab(r, "manual", manual_nodes, "coins")
    PH.assert_inside(r, PH.must_node(manual_nodes, "leaderboard_platform_coins_card"),
      PH.must_node(manual_nodes, "leaderboard_modal_bg"), "manual_platform_coins_card")
  end },
  { name = "back_to_full_kills", delay = 0.2, fn = function(_r)
    TF.dispatchClick(PH.must_node(manual_nodes, "leaderboard_tab_kills"))
  end },
  { name = "check_final_full_kills", delay = 0.4, fn = function(r)
    assert_active_tab(r, "manual", manual_nodes, "kills")
    assert_full_board_rows(r, manual_nodes, "kills", KILLS_FIXTURE)
  end },
  TF.screenshotStep("leaderboard_full_kills"),
}

local runner = TF.createRunner("leaderboard_panel")
TF.runSteps(runner, steps)
