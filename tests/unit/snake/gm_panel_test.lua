-- 开发期 GM 抽屉面板单测：父子容器、Init 幂等、五 Tab 互斥、意图派发、Manual 树、七档画幅与 dispose。
local UiKit = require("client.arena_panels.api")
local Spoke = require("common.packages.spoke.api")
local FakeUiFactory = require("tests.support.fake_ui_factory")
local H = require("tests.support.arena_test_helpers")

local Tokens = UiKit.Tokens
-- 独立字面量规格：五 Tab、三属性、十技能与四快捷意图来自 ADR-0004，避免拿 GmConfig 自证。
local TAB_SPECS = { { "attr", "属性" }, { "body", "蛇体" }, { "skill", "技能" }, { "immortal", "无敌" }, { "quick", "快捷" } }
local ATTR_IDS, QUICK_IDS = { "speed", "size", "magnet" }, { "max", "reset_score", "kill", "clear" }
local SKILL_IDS = {
  "InkBomb", "FireRing", "MudSwamp", "AutoTurret", "Scalpel",
  "GoldenBell", "Vacuum", "SpeedBoots", "Giantize", "DisguiseMine",
}
local VIEWPORTS = {
  { 1920, 1440 }, { 1920, 1199 }, { 1920, 1080 }, { 2280, 1080 }, { 2402, 1080 }, { 1920, 886 }, { 720, 1280 },
}

local function make_panel(manual, update)
  local f, cmds = FakeUiFactory.new(), {}
  local p, n = UiKit.GmPanel.new(f, { on_command = function(fld) cmds[#cmds + 1] = fld end }):Init(), f.nodes
  local g = function(k) return n["gm_" .. k] end
  if update then p:Update() end
  if not manual then return f, p, g, cmds end
  return f, p, g, cmds, assert(Spoke.SpokeTree.spawn_manual(Spoke.LambdaEpoch.new(function(b)
    p:attach_spoke(b)
  end)))
end

local function assert_sub_vis(root, expected)
  for _, ch in ipairs(root.children) do
    assert.are.equal(expected, ch:is_effectively_visible(), ch.name)
    assert_sub_vis(ch, expected)
  end
end

local function overlap(a, b)
  return a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h
end

local function assert_in_box(a, b, eps, label)
  assert.is_true(a.w > 0 and a.h > 0 and a.x >= b.x - eps and a.y >= b.y - eps
    and a.x + a.w <= b.x + b.w + eps and a.y + a.h <= b.y + b.h + eps, label)
end

local function click_cmd(g, cmds, name, exp)
  assert.is_true(assert(g(name), name):simulate_click(), name)
  assert.are.same(exp, cmds[#cmds], name)
end

describe("client.arena_panels GM 抽屉面板", function()
  it("Init 建齐容器与触控属性，五 Tab 互斥、20+ 意图派发、只读视图同步与 dispose 零残留", function()
    local f, p, g, cmds = make_panel(false, false)
    local created, seen, tabs, buttons = f.create_count, {}, 0, 0
    local drawer, toggle, view, skill_btn = assert(g("drawer")), g("toggle"), p:view(), g("skill_InkBomb")
    assert.is_true(created >= 50 and #f.order == created and drawer.kind == "EUILayout" and drawer.parent == nil
      and g("drawer_bg").parent == drawer and g("drawer_bg").Image == Tokens.ASSET.BLOCK
      and g("attr_speed_label").parent == g("page_attr") and skill_btn.parent == g("page_skill")
      and g("quick_max").parent == g("page_quick"))
    for _, tab in ipairs(TAB_SPECS) do
      local tn, pg = g("tab_" .. tab[1]), g("page_" .. tab[1])
      assert.is_true(g("tab_" .. tab[1] .. "_text").Text == tab[2] and g("tab_" .. tab[1] .. "_text").parent == tn
        and pg.kind == "EUILayout" and pg.parent == drawer)
    end
    p:Init()
    assert.are.equal(created, f.create_count)
    local bad_f = { create_label = function() return nil end }
    assert.has_error(function() UiKit.GmPanel.new(nil) end)
    assert.has_error(function() UiKit.GmPanel.new(bad_f) end)

    p:Update()
    p:Relayout(1920, 1080)
    for _, item in ipairs(f.order) do
      assert.is_nil(seen[item.name], item.name)
      seen[item.name] = true
      if item.name:match("^gm_tab_") and not item.name:match("_text$") then tabs = tabs + 1 end
      assert.is_nil(item.name:match("permanent") or item.name:match("upgrade"), item.name)
      if item.is_button == true then
        buttons = buttons + 1
        local pa = item.parent ~= nil and item.parent.name:match("^gm_page_") ~= nil
        assert.is_true(item.TouchEnabled == (not pa) and item.SwallowTouchEnabled and item.Disabled == pa, item.name)
      elseif item.kind == "EUITextLabel" then
        assert.is_true(not item.TouchEnabled and not item.SwallowTouchEnabled, item.name)
      elseif item.kind == "EUIImage" then
        assert.is_false(item.TouchEnabled, item.name)
      end
    end
    assert.is_true(tabs == 5 and buttons == 2 + #TAB_SPECS + #ATTR_IDS * 2 + 1 + 3 + #SKILL_IDS + 1 + 2 + #QUICK_IDS
      and not view.open and view.tab == "attr" and view.status == "就绪：等待指令"
      and toggle:is_effectively_visible() and not drawer:is_effectively_visible())
    assert_sub_vis(drawer, false)
    assert.is_false(skill_btn:simulate_click())
    assert.is_true(toggle:simulate_click())
    assert.is_true(not toggle.Visible and not toggle:is_effectively_visible() and drawer:is_effectively_visible()
      and view.open and g("attr_speed_plus").TouchEnabled and not skill_btn.TouchEnabled)

    for _, tab in ipairs(TAB_SPECS) do
      assert.is_true(g("tab_" .. tab[1]):simulate_click())
      assert.are.equal(tab[1], view.tab)
      for _, other in ipairs(TAB_SPECS) do
        local page, show = g("page_" .. other[1]), other[1] == tab[1]
        assert.are.equal(show, page:is_effectively_visible(), other[1])
        assert_sub_vis(page, show)
      end
      if tab[1] == "attr" then
        for _, id in ipairs(ATTR_IDS) do
          click_cmd(g, cmds, "attr_" .. id .. "_minus", { action = "attr." .. id .. ".delta", value = -1 })
          click_cmd(g, cmds, "attr_" .. id .. "_plus", { action = "attr." .. id .. ".delta", value = 1 })
        end
        local bmax = #cmds
        assert.is_true(g("attr_max"):simulate_click())
        assert.are.equal(bmax + #ATTR_IDS, #cmds)
        for i, id in ipairs(ATTR_IDS) do assert.are.same({ action = "attr." .. id .. ".max" }, cmds[bmax + i]) end
        local bhid = #cmds
        assert.is_false(skill_btn:simulate_click())
        assert.are.equal(bhid, #cmds)
      elseif tab[1] == "body" then
        assert.is_false(g("attr_speed_plus"):simulate_click())
        for _, c in ipairs({
          { "body_score_minus", "score.delta", -100 }, { "body_score_plus", "score.delta", 100 },
          { "body_score_set", "score.set", 9999 },
        }) do click_cmd(g, cmds, c[1], { action = c[2], value = c[3] }) end
      elseif tab[1] == "skill" then
        assert.is_false(g("attr_speed_plus").TouchEnabled)
        for _, id in ipairs(SKILL_IDS) do click_cmd(g, cmds, "skill_" .. id, { action = "skill.grant", skill = id }) end
        click_cmd(g, cmds, "skill_clear", { action = "skill.clear" })
      elseif tab[1] == "immortal" then
        click_cmd(g, cmds, "immortal_on", { action = "immortal.on", value = 10 })
        click_cmd(g, cmds, "immortal_off", { action = "immortal.off" })
      else
        for _, id in ipairs(QUICK_IDS) do click_cmd(g, cmds, "quick_" .. id, { action = "quick." .. id }) end
      end
    end

    local allowed = {
      ["score.delta"] = true, ["score.set"] = true, ["skill.grant"] = true,
      ["skill.clear"] = true, ["immortal.on"] = true, ["immortal.off"] = true,
    }
    for _, id in ipairs(ATTR_IDS) do
      allowed["attr." .. id .. ".delta"], allowed["attr." .. id .. ".max"] = true, true
    end
    for _, id in ipairs(QUICK_IDS) do allowed["quick." .. id] = true end
    assert.is_true(#cmds > 20)
    for _, cmd in ipairs(cmds) do
      local act = tostring(cmd.action)
      assert.is_true(allowed[cmd.action] == true and act:match("permanent") == nil and act:match("upgrade") == nil, act)
    end

    p:set_status("已发送：attr.speed.delta")
    p:Update({ local_entity_id = 7, snakes = { {
      entity_id = 7, score = 123, segments = { 1, 2, 3, 4, 5 },
      attributes = { speed_tier = 2, size_tier = 3, magnet_tier = 4 },
    } } })
    for _, pr in ipairs({
      { "attr_speed_value", "2" }, { "attr_size_value", "3" }, { "attr_magnet_value", "4" },
      { "body_score_value", "123" }, { "body_segment_value", "5" }, { "status", "已发送：attr.speed.delta" },
    }) do assert.are.equal(pr[2], g(pr[1]).Text, pr[1]) end
    assert.are.equal(created, f.create_count)

    assert.is_true(g("tab_body"):simulate_click())
    p:set_status("已发送")
    assert.is_true(view.tab == "body" and view.status == "已发送")
    assert.is_true(g("collapse"):simulate_click())
    assert.is_true(toggle:is_effectively_visible() and not drawer:is_effectively_visible() and not view.open)
    assert_sub_vis(drawer, false)
    assert.are.same({ open = false, tab = "body", status = "已发送" }, H.assert_read_only_pairs(view))
    assert.is_true(rawequal(view, p:view()))
    for _, m in ipairs({
      { true, true, false, true, false }, { false, false, false, false, false },
      { false, true, false, true, false }, { true, true, true, false, true },
    }) do
      if m[1] then assert.is_true(toggle:simulate_click()) end
      p:set_mode(m[2], m[3])
      assert.is_true(toggle:is_effectively_visible() == m[4] and drawer:is_effectively_visible() == m[5])
    end

    local collected = {}
    for i, item in ipairs(f.order) do collected[i] = item end
    assert.is_true(f:dispose())
    assert.is_true(f:dispose())
    assert.is_true(#f.order == 0 and #f.text_nodes == 0 and next(f.nodes) == nil)
    for _, item in ipairs(collected) do
      assert.is_true(item.disposed and not item.Visible and not item:is_effectively_visible(), item.name)
    end
  end)

  it("外部 Manual 树冲刷才更新 GM，同 Tab 零无关写且旧页按钮投影前后均拒点", function()
    local f, p, g, cmds, tree = make_panel(true, false)
    local status, score, tab, attr = g("status"), g("body_score_value"), g("tab_attr"), g("attr_speed_plus")
    p:Relayout(1920, 1080)
    p:set_mode(false, true)
    p:set_status("已发送")
    p:Update({ local_entity_id = 7, snakes = { { entity_id = 7, score = 22 } } })
    assert.is_true(score.Text == "0" and not g("drawer").Visible)
    tree:flush()
    assert.is_true(score.Text == "22" and status.Text == "已发送")
    click_cmd(g, cmds, "attr_speed_plus", { action = "attr.speed.delta", value = 1 })
    local writes, colors = status.set_text_calls, tab.set_color_calls
    assert.is_true(tab:simulate_click())
    p:set_status("已发送")
    tree:flush()
    assert.is_true(status.set_text_calls == writes and tab.set_color_calls == colors)
    assert.is_true(g("tab_body"):simulate_click())
    assert.is_true(g("page_attr").Visible and attr.Visible and attr.TouchEnabled)
    attr.OnClicked:Fire()
    assert.are.equal(1, #cmds)
    tree:flush()
    assert.is_true(g("page_body").Visible and not g("page_attr").Visible and not attr.Visible
      and not attr.TouchEnabled and g("body_score_plus").TouchEnabled and status.set_text_calls == writes)
    attr.OnClicked:Fire()
    assert.are.equal(1, #cmds)
    assert.is_true(g("tab_quick"):simulate_click())
    tree:flush()
    click_cmd(g, cmds, "quick_kill", { action = "quick.kill" })
    assert.is_true(#cmds == 2 and tree.fault == nil)
    p:dispose()
    tree:dispose()
    f:dispose()
  end)

  it("七档画幅下抽屉与 HUD/摇杆/技能卡/榜单热区零越界零重叠，子控件使用局部坐标", function()
    local f, p, g = make_panel(false, false)
    local created, frame, drawer, toggle = f.create_count, UiKit.Layout.new_frame(), g("drawer"), g("toggle")
    local hotzones = { "hud_card", "hud_status", "leaderboard_toggle", "hud_skill", "joystick", "skill_button" }

    for _, vp in ipairs(VIEWPORTS) do
      local sw, sh = vp[1], vp[2]
      local label, box = sw .. "x" .. sh, { x = 0, y = 0, w = sw, h = sh }
      assert.is_true(p:Relayout(sw, sh), label)
      assert.are.equal(created, f.create_count, label)
      assert.is_true(UiKit.Layout.compute_into(sw, sh, frame), label)
      local dr, tr = drawer:world_rect(), toggle:world_rect()
      H.assert_fields(dr, frame.gm_drawer, label)
      H.assert_fields(tr, frame.gm_toggle, label)
      assert.is_true(frame.hud_card.y == tr.y and tr.x >= frame.hud_card.x + frame.hud_card.w, label)
      assert_in_box(dr, box, 0, label .. " drawer")
      assert_in_box(tr, box, 0, label .. " toggle")
      for _, key in ipairs(hotzones) do
        assert.is_true(not overlap(dr, frame[key]) and not overlap(tr, frame[key]), label .. "/" .. key)
      end
      for _, item in ipairs(f.order) do
        local w, e = item:world_rect(), item:engine_rect(sh)
        assert.is_true(w.x == e.x and sh - w.y - w.h == e.y, item.name)
      end
      if not drawer:is_effectively_visible() then assert.is_true(toggle:simulate_click(), label) end
      for _, tab in ipairs(TAB_SPECS) do
        assert.is_true(g("tab_" .. tab[1]):simulate_click(), label)
        local leaves = {}
        for _, item in ipairs(f.order) do
          if item:is_effectively_visible() then
            assert_in_box(item:world_rect(), dr, 0.01, label .. " " .. item.name)
            if item.parent ~= nil then
              assert.is_true(item.Position.x >= 0 and item.Position.y >= 0
                and item.Position.x + item.Size.width <= item.parent.Size.width + 0.01
                and item.Position.y + item.Size.height <= item.parent.Size.height + 0.01, item.name)
            end
            if item.kind == "EUITextLabel" then
              assert.is_true(item.FontSize >= 12, item.name)
              for _, prev in ipairs(leaves) do assert.is_false(overlap(prev, item:world_rect())) end
              leaves[#leaves + 1] = item:world_rect()
            end
          end
        end
        assert.is_true(#leaves > 0, label .. " " .. tab[1])
      end
    end

    local before = drawer:world_rect()
    for _, bad in ipairs({ { 0, 0 }, { -100, 500 }, { 1280, 0 } }) do assert.is_false(p:Relayout(bad[1], bad[2])) end
    assert.are.same(before, drawer:world_rect())
    assert.are.equal(created, f.create_count)
  end)
end)
