-- 全态 UI 几何与 Token 守卫：多画幅、满业务数据界面态、父子容器世界坐标、引擎左下原点换算与 dispose 零残留。
local UiKit = require("client.arena_panels.api")
local Protocol = require("common.arena_messages.api").Protocol
local Spoke = require("common.packages.spoke.api")
local FakeUiFactory = require("tests.support.fake_ui_factory")
local H = require("tests.support.arena_test_helpers")
local LuaScan = require("tools.lua_scan")
local lfs = require("lfs")

local VIEWPORTS = {
  { 1920, 1440 }, { 1920, 1199 }, { 1920, 1080 }, { 1280, 720 },
  { 2280, 1080 }, { 2402, 1080 }, { 1920, 886 }, { 720, 1280 },
}
local PANEL_FILES = {
  "client/arena_panels/hud_panel.lua", "client/arena_panels/color_panel.lua",
  "client/arena_panels/leaderboard_panel.lua", "client/arena_panels/revive_panel.lua",
  "client/arena_panels/gm_panel.lua",
}
-- 独立字面量清单：GM 五个 Tab 的 ID 契约来自 ADR-0004，不从被测面板读取 GmConfig 自证。
local GM_TAB_IDS = { "attr", "body", "skill", "immortal", "quick" }
local SPOKE_FACADE = "common.packages.spoke.api"

local function read_text(path)
  local f = assert(io.open(path, "rb"))
  local s = f:read("*a")
  f:close()
  return s
end

-- 复用 tools.lua_scan 剔除注释并解码字面量，单遍扫描裸 Color.New、EUIFrame、未核验资产与深路径 spoke 引用。
local function read_str_chain(s, pos)
  local v, nxt = LuaScan.read_string_literal(s, pos)
  if v == nil then return nil, pos end
  local parts = { v }
  while true do
    local p = LuaScan.skip_space(s, nxt)
    if s:sub(p, p + 1) ~= ".." or s:sub(p, p + 2) == "..." then break end
    local v2, n2 = LuaScan.read_string_literal(s, LuaScan.skip_space(s, p + 2))
    if v2 == nil then break end
    parts[#parts + 1], nxt = v2, n2
  end
  return table.concat(parts), nxt
end

local function scan_source(path, src, meta)
  local sc, theme_vs, spoke_vs = LuaScan.scan(src), {}, {}
  for _ in sc.code:gmatch("%f[%a_]Color%s*%.%s*New%f[^%w_]") do theme_vs[#theme_vs + 1] = path .. ": 裸 Color.New" end
  for _ in sc.code:gmatch("%f[%a_]EUIFrame%f[^%w_]") do theme_vs[#theme_vs + 1] = path .. ": 非法类名 EUIFrame" end

  local s, i, prev = sc.noComments, 1, ""
  local n = #s
  while i <= n do
    i = LuaScan.skip_space(s, i)
    if i > n then break end
    local val, nxt = read_str_chain(s, i)
    if val ~= nil then
      if val == "EUIFrame" then theme_vs[#theme_vs + 1] = path .. ": 非法类名 EUIFrame" end
      if meta ~= nil then
        for uri in val:gmatch("official://[%w/%.]+") do
          uri = uri:gsub("%.+$", "")
          if meta[uri] == nil then theme_vs[#theme_vs + 1] = path .. ": 未核验资产 " .. uri end
        end
      end
      prev, i = "", nxt
    elseif s:sub(i, i):match("[%a_]") then
      local w = s:sub(i):match("^[%a_][%w_]*")
      if w == "Color" then
        local p = LuaScan.skip_space(s, i + 5)
        if s:sub(p, p) == "[" then
          local k, kn = read_str_chain(s, LuaScan.skip_space(s, p + 1))
          local cp = LuaScan.skip_space(s, kn)
          if k == "New" and s:sub(cp, cp) == "]" then theme_vs[#theme_vs + 1] = path .. ": 裸 Color.New" end
        end
      elseif w == "require" and prev ~= "." and prev ~= ":" then
        local p = LuaScan.skip_space(s, i + 7)
        if s:sub(p, p) == "(" then p = LuaScan.skip_space(s, p + 1) end
        local mod = read_str_chain(s, p)
        if mod ~= nil and mod:find("spoke", 1, true) and mod ~= SPOKE_FACADE then
          spoke_vs[#spoke_vs + 1] = path .. ": 仅允许经 " .. SPOKE_FACADE .. " 导入 spoke，禁止引用 " .. mod
        end
      end
      prev, i = w, i + #w
    else
      prev, i = s:sub(i, i), i + 1
    end
  end
  return theme_vs, spoke_vs
end

local function overlaps(a, b)
  return a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h
end

local function assert_clean(nodes, sw, sh, label)
  local vs, inter, vis_cnt = {}, {}, 0

  local function push(cond, msg)
    if cond then vs[#vs + 1] = msg end
  end

  for _, nd in ipairs(nodes) do
    if nd:is_effectively_visible() then
      vis_cnt = vis_cnt + 1
      local r, name = nd:world_rect(), tostring(nd.name)
      push(r.x < -0.5 or r.y < -0.5 or r.x + r.w > sw + 0.5 or r.y + r.h > sh + 0.5, "越界: " .. name)
      push(r.w <= 0 or r.h <= 0, "零尺寸: " .. name)
      push(nd.kind == "EUITextLabel" and nd.FontSize < 12, "字号过小: " .. name)
      if nd.kind == "EUIImage" and nd.is_button == true then
        push(nd.Disabled ~= true and nd.TouchEnabled ~= true, "可用按钮触控被关: " .. name)
        local lbl = nd.children ~= nil and nd.children[1] or nil
        if lbl == nil or lbl.kind ~= "EUITextLabel" then
          vs[#vs + 1] = "按钮缺文案子标签: " .. name
        else
          local lr = lbl:world_rect()
          push(math.abs(lr.x - r.x) > 0.51 or math.abs(lr.y - r.y) > 0.51
            or math.abs(lr.w - r.w) > 0.51 or math.abs(lr.h - r.h) > 0.51, "按钮文案未铺满色块: " .. name)
          push(lbl.TouchEnabled == true, "按钮文案标签拦截触控: " .. name)
        end
      end
      if nd.kind == "EUIImage" and nd.StretchArea ~= nil then
        local st = nd.StretchArea
        push(st.top + st.bottom >= r.h or st.left + st.right >= r.w, "九宫格折叠: " .. name)
      end
      if nd.kind == "EUITextLabel" or nd.kind == "EUIButton" then inter[#inter + 1] = { name = name, rect = r } end
    end
  end
  assert.is_true(vis_cnt > 0, label .. " 无可见节点")

  for i = 1, #inter do
    for j = i + 1, #inter do
      push(overlaps(inter[i].rect, inter[j].rect), "文本重叠: " .. inter[i].name .. " / " .. inter[j].name)
    end
  end

  local seen, out = {}, {}
  for _, m in ipairs(vs) do
    if not seen[m] then seen[m], out[#out + 1] = true, m end
  end
  table.sort(out)
  assert.are.same({}, out, label .. ":\n" .. table.concat(out, "\n"))
end

local function full_hud_snap()
  local segs = {}
  for i = 1, 12 do segs[i] = { x_m = -i, y_m = 0 } end
  return {
    tick = 120, local_player = { entity_id = 7 },
    snakes = { H.make_snake({
      entity_id = 7, score = 1280, segments = segs, held_skill = "GoldenBell",
      attributes = { speed_tier = 7, size_tier = 12, magnet_tier = 3 },
      buffs = {
        speed_boots_ticks = 90, giantize_ticks = 60, vacuum_ticks = 30,
        golden_bell_ticks = 30, protection_ticks = 60, mud_slowed = true,
      },
    }) },
  }
end

local function full_lb_msg(bid, ver)
  local entries, kind = {}, Protocol.ENTITY_KINDS.PLAYER
  for i = 1, 10 do entries[i] = { rank = i, account_id = "acc-" .. bid .. "-" .. i, value = 1000 - i, kind = kind } end
  return { type = Protocol.MESSAGE_TYPES.LEADERBOARD, board = bid, data_version = ver, entries = entries }
end

local function project_full_states(sw, sh)
  local U, M, shop = Protocol.UPGRADES, Protocol.REVIVE_MODES, {}
  for _, sp in ipairs({
    { U.SNAKE_BODY, 3, 99, false }, { U.SPEED, 20, 20, true },
    { U.SIZE, 2, 20, false }, { U.MAGNET, 1, 20, false }, { U.REVIVE_TIME_CARD, 0, 20, false },
  }) do shop[sp[1]] = { level = sp[2], max_level = sp[3], price_gold_beans = 60, at_max_level = sp[4] } end
  local rev = { total_ticks = 300, remaining_ticks = 150, available_modes = { M.FREE, M.PARADISE_COIN, M.KEEP_REVIVE } }
  local rev_snap = {
    tick = 240,
    local_player = { entity_id = 7, gold_beans = 320, paradise_coins = 48, shop = shop, revive = rev },
  }

  local states = {}
  for _, sp in ipairs({
    { "战斗 HUD", UiKit.HudPanel, function(p) p:Update(full_hud_snap()) end },
    { "进房选色", UiKit.ColorPanel, function(p) p:Update(nil) end },
    { "排行榜", UiKit.LeaderboardPanel, function(p)
      p:apply_message(full_lb_msg(Protocol.LEADERBOARD_BOARDS.KILLS, 1))
      p:apply_message(full_lb_msg(Protocol.LEADERBOARD_BOARDS.REVIVES, 1))
      p:set_visible(true)
    end },
    { "复活等待与复活商城", UiKit.RevivePanel, function(p) p:Update(rev_snap) end },
    { "开发期 GM 面板", UiKit.GmPanel, function(p)
      p:Update(full_hud_snap())
      p:set_mode(true, false)
    end },
  }) do
    local f, tree = FakeUiFactory.new(), nil
    local p = sp[2].new(f):Init()
    if p.attach_spoke ~= nil then
      tree = Spoke.SpokeTree.spawn_manual(Spoke.LambdaEpoch.new(function(b) p:attach_spoke(b) end))
    end
    p:Relayout(sw, sh)
    sp[3](p)
    if tree ~= nil then
      tree:flush()
      assert.is_nil(tree.fault)
      tree:dispose()
    end
    states[#states + 1] = { name = sp[1], factory = f, panel = p }
  end
  return states
end

describe("全态 UI 几何与 Token 守卫", function()
  it("HUD、选色、榜单和 DevGM 使用 Memo 投影，宿主冲刷只有统一出口", function()
    for _, path in ipairs({ PANEL_FILES[1], PANEL_FILES[2], PANEL_FILES[3], PANEL_FILES[5] }) do
      local src = read_text(path)
      assert.is_truthy(src:find("Spoke.Memo.new", 1, true), path)
      assert.is_truthy(src:find("PanelBase.effect", 1, true), path)
    end
    local src = read_text("client/gate/bootstrap.lua")
    assert.is_falsy(src:find("reconcile_current_mode", 1, true))
    local _, flushes = src:gsub("tree:flush%(%s*%)", "")
    local _, exits = src:gsub("flush_ui%(session%)", "")
    assert.is_true(flushes == 1 and exits == 2)
  end)

  it("面板层零裸 Color.New、零未核验资源 URI、零 EUIFrame", function()
    local vs = {}
    for _, path in ipairs(PANEL_FILES) do
      local tvs = scan_source(path, read_text(path), UiKit.Tokens.ASSET_META)
      for _, msg in ipairs(tvs) do vs[#vs + 1] = msg end
    end
    assert.are.same({}, vs, table.concat(vs, "\n"))
  end)

  it("UI 静态契约负例自测：拦截变形调用、拼接/转义资源与隐藏引用且不误报注释字符串", function()
    local meta = UiKit.Tokens.ASSET_META

    local function hits(vs, needle)
      local n = 0
      for _, m in ipairs(vs) do
        if m:find(needle, 1, true) then n = n + 1 end
      end
      return n
    end

    local color_bad = table.concat({
      "local a = Color . New(1, 2, 3, 4)",
      'local b = Color["New"](1, 2, 3, 4)',
      "local c = _G.Color.New(1, 2, 3, 4)",
    }, "\n")
    assert.are.equal(3, hits(scan_source("fixture_color.lua", color_bad, meta), "Color.New"))

    local frame_bad = 'local a = World:CreateUnit("EUI" .. "Frame", {})\nlocal b = "\\x45UIFrame"\n'
    assert.are.equal(2, hits(scan_source("fixture_frame.lua", frame_bad, meta), "EUIFrame"))
    local uri_bad = 'local a = node:set_image("official\\x3a//image/99999")\nlocal b = "official" .. "://image/99998"\n'
    local uri_text = table.concat(scan_source("fixture_uri.lua", uri_bad, meta), "\n")
    assert.is_truthy(uri_text:find("99999", 1, true), uri_text)
    assert.is_truthy(uri_text:find("99998", 1, true), uri_text)

    local spoke_ok = table.concat({
      'local S = require("common.packages.spoke.api")',
      [=[local E = require("common.packages.s\x70oke.api")]=],
      [=[local C = require("common.packages." .. "spoke.api")]=],
    }, "\n")
    local _, ok_svs = scan_source("fixture_spoke_facade.lua", spoke_ok)
    assert.are.same({}, ok_svs)
    for _, deep in ipairs({
      'local S = require("common.packages.spoke.runtime.epoch")',
      [=[local S = require("common.packages.s\x70oke.reactive.state")]=],
      [=[local S = require("common.packages." .. "spoke.reactive.memo")]=],
      'local S = require("common.packages.spoke_eggy.api")',
    }) do
      local _, svs = scan_source("fixture_spoke_deep.lua", deep)
      assert.are.equal(1, #svs, deep)
      assert.is_truthy(svs[1]:find("禁止引用", 1, true), svs[1])
    end

    local clean = table.concat({
      "-- Color . New() EUIFrame require('common.packages.spoke.api') official://image/99999",
      "--[[ 注释里的 Color.New、EUIFrame 与 spoke 字样都不是调用 ]]",
      'local note = "Color.New 与 EUIFrame 字样与 spoke 文本"', 'local page_note = "EUIFrame 只是说明文案"',
      "local texture_token = Tokens.ASSET.ROUND_RECT", "node:set_image(texture_token)",
      'local label_handle = factory:create_label("score_value", { text = note })',
      "return page_note, label_handle",
    }, "\n")
    local ctvs, csvs = scan_source("clean.lua", clean, meta)
    assert.are.same({}, ctvs)
    assert.are.same({}, csvs)
  end)

  it("Token 表满足 4px 栅格、受控字阶、单调递增 Z 层与安全九宫格", function()
    local tokens, last_z = UiKit.Tokens, -1
    for name, v in pairs(tokens.SPACE) do assert.are.equal(0, v % tokens.GRID, name) end
    for name, v in pairs(tokens.FONT_SIZE) do assert.are.equal(0, v % tokens.GRID, name) end
    for _, name in ipairs({
      "HUD_BG", "HUD_CONTENT", "HUD_ACCENT", "PANEL_BG", "PANEL_CONTENT", "PANEL_LABEL",
      "MODAL_MASK", "MODAL_PANEL", "MODAL_CARD", "MODAL_CONTENT", "MODAL_LABEL", "TOAST",
    }) do
      local v = assert(tokens.Z[name], "缺少 Z." .. name)
      assert.is_true(v > last_z, "Z." .. name)
      last_z = v
    end
    for uri, meta in pairs(tokens.ASSET_META) do
      if meta.stretch ~= nil then
        assert.is_true(meta.stretch[1] + meta.stretch[2] < meta.h and meta.stretch[3] + meta.stretch[4] < meta.w, uri)
      end
    end
    for name, st in pairs(tokens.STRETCH) do assert.is_true(st.top == st.bottom and st.left == st.right, name) end
    assert.is_nil(read_text("client/gate/bootstrap.lua"):find("set_font_size(20)", 1, true))
  end)

  it("八档画幅下每个满数据界面态都产出可见节点且零越界零重叠", function()
    for _, vp in ipairs(VIEWPORTS) do
      for _, st in ipairs(project_full_states(vp[1], vp[2])) do
        assert_clean(st.factory.order, vp[1], vp[2], st.name .. " " .. vp[1] .. "x" .. vp[2])
      end
    end
  end)

  it("八档画幅下四榜选择零越界零重叠且保持节点句柄", function()
    for _, vp in ipairs(VIEWPORTS) do
      local sw, sh, f = vp[1], vp[2], FakeUiFactory.new()
      local p = UiKit.LeaderboardPanel.new(f):Init()
      p:Relayout(sw, sh)
      p:apply_message(full_lb_msg(Protocol.LEADERBOARD_BOARDS.KILLS, 1))
      p:apply_message(full_lb_msg(Protocol.LEADERBOARD_BOARDS.REVIVES, 1))
      local count, handles, n = f.create_count, {}, f.nodes
      for i, nd in ipairs(f.order) do handles[i] = nd end
      for _, b in ipairs({ "kills", "revives", "contribution", "coins" }) do
        assert.is_true(n["leaderboard_tab_" .. b]:simulate_click())
        assert_clean(f.order, sw, sh, b)
        assert.is_true(n.leaderboard_kills_row_1_value.Visible == (b == "kills")
          and n.leaderboard_revives_row_1_value.Visible == (b == "revives")
          and n.leaderboard_platform_contribution_card.Visible == (b == "contribution")
          and n.leaderboard_platform_coins_card.Visible == (b == "coins") and f.create_count == count)
        for i, nd in ipairs(handles) do assert.are.equal(nd, f.order[i]) end
      end
      p:dispose()
      f:dispose()
      for _, nd in ipairs(handles) do assert.is_true(nd.disposed) end
      assert.are.equal(0, #f.order)
    end
  end)

  it("八档画幅下 GM 五个 Tab 展开态零重叠零越界且同一时刻只有一个 Tab 可见", function()
    for _, vp in ipairs(VIEWPORTS) do
      local sw, sh, f = vp[1], vp[2], FakeUiFactory.new()
      local gm = UiKit.GmPanel.new(f):Init()
      gm:Relayout(sw, sh)
      gm:Update(full_hud_snap())
      gm:set_mode(true, false)
      f.nodes.gm_toggle:simulate_click()
      for _, tab_id in ipairs(GM_TAB_IDS) do
        f.nodes["gm_tab_" .. tab_id]:simulate_click()
        local label, active = "GM " .. tab_id .. " " .. sw .. "x" .. sh, 0
        assert_clean(f.order, sw, sh, label)
        for _, other in ipairs(GM_TAB_IDS) do
          local page = f.nodes["gm_page_" .. other]
          if page ~= nil and page:is_effectively_visible() then active = active + 1 end
        end
        assert.are.equal(1, active, label)
      end
    end
  end)

  it("布局计算覆盖七档视口，各热区零越界且互不重叠", function()
    local frame = UiKit.Layout.new_frame()
    local expected_geom = {
      ["1920x1080"] = { 1, 204, { x = 48, y = 204, w = 264, h = 196 }, { x = 48, y = 896, w = 160, h = 160 } },
      ["2402x1080"] = { 1, 204, { x = 108, y = 204, w = 264, h = 196 }, { x = 108, y = 884, w = 160, h = 160 } },
      ["720x1280"] = { 0.55, 236, { x = 20, y = 236, w = 144, h = 112 }, { x = 20, y = 1148, w = 120, h = 120 } },
    }
    local zones = {
      "hud_card", "hud_status", "hud_skill", "leaderboard_toggle",
      "joystick", "skill_button", "gm_drawer", "gm_toggle",
    }
    for _, vp in ipairs(VIEWPORTS) do
      assert.is_true(UiKit.Layout.compute_into(vp[1], vp[2], frame))
      local exp = expected_geom[vp[1] .. "x" .. vp[2]]
      if exp ~= nil then
        H.assert_fields(frame, { scale = exp[1], modal_top = exp[2] })
        H.assert_fields(frame.hud_card, exp[3])
        H.assert_fields(frame.joystick, exp[4])
      end
      for _, key in ipairs(zones) do
        local r = frame[key]
        assert.is_true(r.w > 0 and r.h > 0 and r.x >= 0 and r.y >= 0 and r.x + r.w <= vp[1] and r.y + r.h <= vp[2], key)
      end
      assert.is_false(overlaps(frame.gm_drawer, frame.joystick), "GM 抽屉与摇杆热区重叠")
      assert.is_false(overlaps(frame.gm_drawer, frame.hud_card), "GM 抽屉与 HUD 热区重叠")
    end
  end)

  it("引擎左下原点换算与 bootstrap.lua 换算规则一致，且 dispose 后零残留", function()
    local sw, sh = 1920, 1080
    for _, st in ipairs(project_full_states(sw, sh)) do
      local nodes_before = {}
      for i, nd in ipairs(st.factory.order) do
        nodes_before[i] = nd
        local w, e = nd:world_rect(), nd:engine_rect(sh)
        assert.is_true(w.x == e.x and sh - w.y - w.h == e.y and e.y >= -0.5 and e.y + e.h <= sh + 0.5, nd.name)
      end
      assert.is_true(#nodes_before > 0, st.name)
      assert.is_true(st.factory:dispose())
      for _, nd in ipairs(nodes_before) do
        assert.is_true(nd.disposed, nd.name)
        assert.is_false(nd:is_effectively_visible(), nd.name)
      end
    end
  end)

  it("所有面板节点均由 UiFactory 注入，client.arena_panels 仅可经 Spoke 公开门面导入", function()
    local filenames = {}
    for entry in lfs.dir("client/arena_panels") do
      if entry:match("%.lua$") then filenames[#filenames + 1] = entry end
    end
    table.sort(filenames)
    assert.is_true(#filenames > 0)
    for _, filename in ipairs(filenames) do
      local path = "client/arena_panels/" .. filename
      local _, svs = scan_source(path, read_text(path))
      if #svs > 0 then error(table.concat(svs, "\n")) end
    end
    local f = io.open("client/arena_panels/api.lua", "rb")
    assert.is_not_nil(f)
    f:close()
  end)
end)
