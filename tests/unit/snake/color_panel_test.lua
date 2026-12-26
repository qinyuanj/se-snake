local Kernel = require("common.arena_rules.api")
local UiKit = require("client.arena_panels.api")
local ArenaViewApi = require("client.arena_view.api")
local Spoke = require("common.packages.spoke.api")
local FakeUiFactory = require("tests.support.fake_ui_factory")
local H = require("tests.support.arena_test_helpers")

local COLOR_COUNT, NIL = Kernel.Config.PALETTE.COLOR_COUNT, H.NIL
local TEXT_KINDS = { EUITextLabel = true, EUIButton = true }

local function make_view(ci)
  if ci == nil then return { local_entity_id = 7, snakes = {} } end
  return { local_entity_id = 7, snakes = { H.make_snake({ entity_id = 7, color_index = ci }) } }
end

local function new_panel(opts, manual)
  local f = FakeUiFactory.new()
  local p, n = UiKit.ColorPanel.new(f, opts):Init(), f.nodes
  local g = function(k) return n["color_" .. k] end
  if not manual then return f, p, g end
  return f, p, g, Spoke.SpokeTree.spawn_manual(Spoke.LambdaEpoch.new(function(b) p:attach_spoke(b) end))
end

local function apply(p, tree, view, sw, sh)
  if view ~= nil then p:Update(view) end
  if sw ~= nil then assert.is_true(p:Relayout(sw, sh)) end
  if tree ~= nil then tree:flush() end
end

local function overlaps(a, b)
  return a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h
end

local function assert_in(a, b, label)
  assert.is_true(a.w > 0 and a.h > 0 and a.x >= b.x - 1 and a.y >= b.y - 1
    and a.x + a.w <= b.x + b.w + 1 and a.y + a.h <= b.y + b.h + 1, label)
end

local function gsnap(f)
  local out = {}
  for i, nd in ipairs(f.order) do
    local r = nd:world_rect()
    out[i] = { nd.name, r.x, r.y, r.w, r.h, nd.FontSize, nd:is_effectively_visible() }
  end
  return out
end

local function count_tree(nd)
  local s = 1
  for _, ch in ipairs(nd.children) do s = s + count_tree(ch) end
  return s
end

describe("client.arena_panels ColorPanel 进房选色面板", function()
  it("原生选色构造链同步写入遮罩与提交反馈，释放后停止投影", function()
    local _, p, g = new_panel(nil, false)
    local mask, btn = g("modal_mask"), g("5_button")
    apply(p, nil, make_view(nil), 1280, 720)
    assert.is_true(mask.Size.width == 1280 and mask.Size.height == 720 and mask.Visible and not btn.Disabled)
    assert.is_true(p:begin_select(5, "color-5"))
    assert.is_true(btn.Disabled and g("status").Text == "已提交配色，等待服务端确认")
    p:dispose()
    local lw, vw = mask.set_size_calls, mask.set_visible_calls
    p:Relayout(720, 1280)
    p:Update(make_view(5))
    p:set_visible(false)
    assert.is_false(p:begin_select(6, "color-6"))
    assert.is_true(mask.set_size_calls == lw and mask.set_visible_calls == vw)
  end)

  it("Init 12 色、手动树 Memo 零写、多分辨率重排与非法回退、点击/pending/确认全闭环", function()
    assert.has_error(function() UiKit.ColorPanel.new(nil) end)
    assert.has_error(function() UiKit.ColorPanel.new(FakeUiFactory.new()):Relayout(1920, 1080) end)
    local req, w, fonts = {}, nil, {}
    local f, p, g, tree = new_panel({ on_select = function(ci) req[#req + 1] = ci end }, true)
    local init_cnt, bg, st, c5, b5 = f.create_count, g("modal_bg"), g("status"), g("5_card"), g("5_button")
    assert.is_true(g("modal_mask") ~= nil and bg ~= nil and g("modal_mask").parent == nil and bg.parent == nil
      and #bg.children == COLOR_COUNT + 3 and #f.order == 1 + count_tree(bg))
    for _, nd in ipairs(f.order) do assert.is_false(nd.Visible, nd.name) end
    p:Init()
    assert.is_true(f.create_count == init_cnt and #f.order == init_cnt)
    for rep = 1, 2 do
      apply(p, nil, make_view(nil), 1920, 1080)
      if rep == 1 then assert.is_false(c5.Visible) end
      tree:flush()
      local cur = { st.set_text_calls, c5.set_color_calls, c5.set_position_calls, b5.set_disabled_calls }
      if rep == 1 then w = cur end
      if rep == 2 then assert.are.same(w, cur) end
    end
    local view, pal, seen = p:view(), ArenaViewApi.Config.PALETTE, {}
    assert.is_true(c5.Visible and view.visible and view.status_text == "请选择蛇体配色"
      and #view.colors == COLOR_COUNT and #pal == COLOR_COUNT)
    for i = 1, COLOR_COUNT do
      local c, ref, card, sw, btn = view.colors[i], pal[i], g(i .. "_card"), g(i .. "_swatch"), g(i .. "_button")
      assert.is_true(card.parent == bg and sw.parent == card and btn.parent == card and #card.children == 2
        and #c.label > 0 and g(i .. "_button_text").parent == btn and g(i .. "_button_text").Text == c.label
        and not btn.Disabled and c.index == i and c.label == ref.name and c.r == ref.rgb.r and c.g == ref.rgb.g
        and c.b == ref.rgb.b and sw.Color.r == c.r and sw.Color.g == c.g and sw.Color.b == c.b)
      local key = c.r .. "," .. c.g .. "," .. c.b
      assert.is_nil(seen[key], "12 种配色必须彼此可区分")
      seen[key] = true
      assert.is_true(btn:simulate_click())
      assert.are.equal(i, req[i])
    end
    assert.are.same({ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 }, req)
    assert.is_true(p:view().visible and p:view().confirmed_color_index == nil)

    for _, res in ipairs({ { 1920, 1080, 4 }, { 1280, 720, 4 }, { 2560, 1440, 4 }, { 720, 1280, 3 } }) do
      local sw, sh, exp_cols = res[1], res[2], res[3]
      apply(p, tree, nil, sw, sh)
      local vp, bg_r, cols, rows, col_n, row_n, cards =
        { x = 0, y = 0, w = sw, h = sh }, bg:world_rect(), {}, {}, 0, 0, {}
      for _, nd in ipairs(f.order) do
        if nd:is_effectively_visible() then
          local r = nd:world_rect()
          assert_in(r, vp, nd.name)
          if TEXT_KINDS[nd.kind] then assert.is_true(nd.FontSize >= 12 and r.h >= nd.FontSize, nd.name) end
        end
      end
      for i = 1, COLOR_COUNT do
        local c, s, b = g(i .. "_card"), g(i .. "_swatch"), g(i .. "_button")
        assert.is_true(c:is_effectively_visible() and s:is_effectively_visible() and b:is_effectively_visible(), i)
        local cr, sr, br = c:world_rect(), s:world_rect(), b:world_rect()
        for _, pr in ipairs({ { cr, bg_r }, { sr, cr }, { br, cr } }) do assert_in(pr[1], pr[2], c.name) end
        assert.is_false(overlaps(sr, br), c.name)
        for _, prev in ipairs(cards) do assert.is_false(overlaps(prev, cr)) end
        cards[#cards + 1] = cr
        if cols[sr.x] == nil then cols[sr.x], col_n = 0, col_n + 1 end
        cols[sr.x] = cols[sr.x] + 1
        if rows[sr.y] == nil then rows[sr.y], row_n = true, row_n + 1 end
      end
      assert.is_true(col_n == exp_cols and row_n == math.ceil(COLOR_COUNT / exp_cols) and f.create_count == init_cnt)
      for _, cnt in pairs(cols) do assert.are.equal(COLOR_COUNT / exp_cols, cnt) end
      fonts[sw] = g("title").FontSize
    end
    assert.is_true(fonts[1280] < fonts[1920] and fonts[1920] < fonts[2560])
    apply(p, tree, nil, 1920, 1080)
    local snap, lw, lh = gsnap(f), f.layout_width, f.layout_height
    for _, bad in ipairs({
      { 0, 1080 }, { 1920, -1 }, { 0 / 0, 1080 }, { 1920, 0 / 0 },
      { -1, 1080 }, { math.huge, 1080 }, { nil, 1080 }, { 1920, nil },
    }) do assert.is_false(p:Relayout(bad[1], bad[2])) end
    assert.are.same(snap, gsnap(f))
    assert.is_true(f.layout_width == lw and f.layout_height == lh and f.create_count == init_cnt)

    w = { st.set_text_calls, c5.set_color_calls, c5.set_position_calls, b5.set_disabled_calls }
    assert.is_true(p:begin_select(5, "color-req-5"))
    assert.is_false(b5.Disabled)
    tree:flush()
    H.assert_fields(p:view(), {
      pending_color_index = 5, confirmed_color_index = NIL, visible = true, status_text = "已提交配色，等待服务端确认",
    })
    assert.are.same({ w[1] + 1, w[2] + 1, w[3], w[4] + 1 },
      { st.set_text_calls, c5.set_color_calls, c5.set_position_calls, b5.set_disabled_calls })
    assert.is_true(b5.Disabled and #req == COLOR_COUNT)
    for _, nd in ipairs({ b5, g("7_button") }) do assert.is_false(nd:simulate_click()) end
    for _, b in ipairs({ { 0, "bad-index" }, { 5, "" } }) do assert.is_false(p:begin_select(b[1], b[2])) end
    local sv = make_view(5)
    apply(p, tree, sv, 720, 1280)
    local v = p:view()
    assert.is_true(v.confirmed_color_index == 5 and v.pending_color_index == nil and v.selected_color_index == 5
      and not v.visible and not c5.Visible and c5.set_position_calls > w[3] and c5.set_color_calls == w[2] + 1
      and sv.snakes[1].color_index == 5 and v.status_text:find(v.colors[5].label, 1, true) ~= nil and tree.fault == nil)
    apply(p, tree, make_view(9))
    assert.is_true(p:view().confirmed_color_index == 9 and not p:view().visible and f.create_count == init_cnt)
    tree:dispose()
  end)
end)
