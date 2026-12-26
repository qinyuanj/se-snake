-- 榜单自测：4 Tab 互斥切换、榜头字阶、CoreGui 模态安全带、两榜满数据可见行数与防重叠。
---@type any
local RunService = game:GetService("RunService")
if RunService == nil or not RunService:IsStudio() then return end

local Protocol = require("common.arena_messages.api").Protocol
local Bootstrap = require("client.gate.api").Bootstrap
local TF = require("client.test.ui.ui_playtest_framework")
local PH = require("client.test.ui.playtest_helpers")

local FULL_COUNT, TABS = 10, { "kills", "revives", "contribution", "coins" }
local TAB_META = {
  kills = { "leaderboard_kills_card", "人屠榜", true }, revives = { "leaderboard_revives_card", "复活榜", true },
  contribution = { "leaderboard_platform_contribution_card", "贡献榜", false },
  coins = { "leaderboard_platform_coins_card", "投币榜", false },
}

---@type any
local manual_panel = nil
---@type any
local manual_frame = nil
local manual_nodes, node = {}, PH.node

local function assert_tab(r, scope, ns, tab)
  for _, t in ipairs(TABS) do
    local card = node(ns, TAB_META[t][1])
    r:assert(scope .. "_" .. tab .. "_" .. t, card ~= nil and card.Visible == (t == tab))
  end
  local meta, ptitle = TAB_META[tab], node(ns, "leaderboard_platform_title")
  if meta[3] then
    r:assertHidden(scope .. "_" .. tab .. "_hides_platform", ptitle)
    local cols = PH.prefixed("leaderboard_" .. tab, { "title", "rank_caption", "player_caption", "value_caption" })
    PH.assert_box(r, node(ns, "leaderboard_modal_bg"), meta[1], ns, cols, scope)
    PH.assert_visible_all(r, scope, ns, cols, 12)
    return r:assertText(scope .. "_" .. tab .. "_title", node(ns, cols[1]), meta[2])
  end
  local key = "leaderboard_platform_" .. tab .. "_title"
  PH.assert_visible_all(r, scope .. "_" .. tab, ns, { "leaderboard_platform_title", key }, 12)
  r:assertText(scope .. "_" .. tab .. "_card_title", node(ns, key), meta[2])
  if ns ~= nil then PH.assert_inside(r, node(ns, meta[1]), node(ns, "leaderboard_modal_bg"), "manual_" .. tab) end
end

local function assert_full_rows(r, board, expected)
  local m = manual_nodes
  local prefix, card, vis, gap_seen, prev_y = "leaderboard_" .. board, node(m, TAB_META[board][1]), 0, false, nil
  for i = 1, FULL_COUNT do
    local row = prefix .. "_row_" .. i
    local cols = PH.prefixed(row, { "rank", "player", "value" })
    PH.assert_inside_all(r, card, m, "", cols)
    local rk, pl, vl = node(m, cols[1]), node(m, cols[2]), node(m, cols[3])
    if rk.Visible == true then
      vis = vis + 1
      r:assert(row .. "_ok", not gap_seen and rk.Text == tostring(expected[i].rank)
        and pl.Text == expected[i].display_name and vl.Text == tostring(expected[i].value))
      PH.assert_visible_all(r, "", m, cols, 12)
      -- EUI y 轴向上，连续行必须自上而下分离且不重叠。
      if prev_y ~= nil then r:assert(row .. "_non_overlap_y", rk.Position.y + rk.Size.y <= prev_y + 1) end
      prev_y = rk.Position.y
    else
      gap_seen = true
      r:assert(row .. "_hidden", pl.Visible == false and vl.Visible == false)
    end
  end
  local full_ok = manual_frame ~= nil and not manual_frame.is_portrait and manual_frame.modal_avail_height >= 640
  r:assert(board .. "_rows_ok", ((full_ok and vis == FULL_COUNT) or (not full_ok and vis >= 1 and vis <= FULL_COUNT))
    and node(m, prefix .. "_empty").Visible == false)
  print(string.format("[TEST:GEOM] board=%s visible_rows=%d card=%sx%s", board, vis, card.Size.x, card.Size.y))
end

local B, FIXTURES = Protocol.LEADERBOARD_BOARDS, {}
for _, cfg in ipairs({ { B.KILLS, "人屠取证", 900 }, { B.REVIVES, "复活取证", 500 } }) do
  local list = {}
  for i = 1, FULL_COUNT do
    list[i] = {
      rank = i, account_id = "playtest_" .. cfg[1] .. "_" .. i,
      display_name = cfg[2] .. string.format("%02d", i), value = cfg[3] - i * 7,
    }
  end
  FIXTURES[cfg[1]] = list
end
local steps = PH.enter_arena_steps(0.8, 2.0, {
  immortal = 120, check_nodes = { "hud_card_bg", "btn_toggle_leaderboard" },
})

local function add_tab_steps(scope, is_manual, tabs)
  for _, tab in ipairs(tabs) do
    local btn = "leaderboard_tab_" .. tab
    local target = is_manual and function() return node(manual_nodes, btn) end or btn
    steps[#steps + 1] = PH.click_step(scope .. "_click_" .. tab, target, 0.2)
    steps[#steps + 1] = { name = scope .. "_check_" .. tab, delay = 0.4, fn = function(r)
      assert_tab(r, scope, is_manual and manual_nodes or nil, tab)
      if is_manual and FIXTURES[tab] ~= nil then assert_full_rows(r, tab, FIXTURES[tab]) end
    end }
  end
end

steps[#steps + 1] = TF.scene("真实榜单 4 Tab 全量互斥切换与榜头字阶")
steps[#steps + 1] = PH.click_step("open_leaderboard", "btn_toggle_leaderboard", 0.6)
steps[#steps + 1] = { name = "check_live_kills_tab", delay = 0.4, fn = function(r)
  PH.assert_visible_all(r, "live", nil, {
    "leaderboard_modal_mask", "leaderboard_modal_bg",
    "leaderboard_tab_kills", "leaderboard_tab_revives", "leaderboard_tab_contribution", "leaderboard_tab_coins",
  })
  local bg = TF.findNode("leaderboard_modal_bg")
  if bg ~= nil then PH.assert_modal_safe_area(r, bg, "live_leaderboard_modal") end
  assert_tab(r, "live", nil, "kills")
end }
add_tab_steps("live", false, { "revives", "contribution", "coins" })
steps[#steps + 1] = PH.click_step("close_live_leaderboard", "btn_toggle_leaderboard", 0.2)

steps[#steps + 1] = TF.scene("满数据独立面板：两榜各 10 条真实渲染与 CoreGui 安全带")
steps[#steps + 1] = { name = "create_and_check_manual_kills", delay = 0.4, fn = function(r)
  r:assertHidden("live_leaderboard_bg_closed", TF.findNode("leaderboard_modal_bg"))
  manual_panel, manual_nodes = PH.open_manual_panel(r, Bootstrap.create_leaderboard_panel, "manual_panel")
  -- 使用高 data_version 避免会话内真实广播覆盖满数据夹具。
  for i, board in ipairs({ B.KILLS, B.REVIVES }) do
    r:assert("manual_" .. board .. "_accepted", manual_panel:apply_message(Protocol.new_message(
      Protocol.MESSAGE_TYPES.LEADERBOARD, i, { board = board, data_version = 100000 + i, entries = FIXTURES[board] }
    )) == true)
  end
  manual_panel:set_visible(true)
  local bg = node(manual_nodes, "leaderboard_modal_bg")
  PH.assert_visible_all(r, "manual", manual_nodes, { "leaderboard_modal_bg", "leaderboard_modal_mask" })
  PH.assert_visible_all(r, "manual", manual_nodes, { "leaderboard_title", "leaderboard_subtitle" }, 12)
  PH.assert_inside(r, bg, node(manual_nodes, "leaderboard_modal_mask"), "manual_modal")
  manual_frame = PH.assert_modal_safe_area(r, bg, "manual_leaderboard_modal")
  r:assertEqual("manual_kills_entries", #manual_panel:view().boards_by_id.kills.entries, FULL_COUNT)
  assert_tab(r, "manual", manual_nodes, "kills")
  assert_full_rows(r, "kills", FIXTURES.kills)
end }
add_tab_steps("manual", true, { "revives", "contribution", "coins", "kills" })
steps[#steps + 1] = TF.screenshotStep("leaderboard_full_kills")

TF.runSteps(TF.createRunner("leaderboard_panel"), steps)
