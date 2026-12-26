local Kernel = require("common.arena_rules.api")
local UiKit = require("client.arena_panels.api")
local ArenaViewApi = require("client.arena_view.api")
local Spoke = require("common.packages.spoke.api")
local FakeUiFactory = require("tests.support.fake_ui_factory")
local H = require("tests.support.arena_test_helpers")

local Layout, Tokens, TICK_S, NIL = UiKit.Layout, UiKit.Tokens, 1 / Kernel.Config.TICK_RATE, H.NIL
local STAT_IDS = { "score", "segments", "speed", "size", "magnet" }
local STATUS_IDS = { "speed_boots", "giantize", "vacuum", "golden_bell", "mud_swamp", "protection" }
local ALL_STATUS = { "hud_status_bg" }
for _, id in ipairs(STATUS_IDS) do
  for _, sfx in ipairs({ "_icon", "_name", "_time" }) do ALL_STATUS[#ALL_STATUS + 1] = "status_" .. id .. sfx end
end
local VP_SPECS = {
  ["1920x1080"] = { 1, 16, 20 }, ["1920x886"] = { 886 / 1080, 13, 16 },
  ["1280x720"] = { 2 / 3, 12, 13 }, ["720x1280"] = { 0.55, 12, 12 },
}

local function segs(cnt)
  local out = {}
  for i = 1, cnt do out[i] = { x_m = -i, y_m = 0 } end
  return out
end

local function make_snake(opts)
  local o = { entity_id = 7, color_index = 3 }
  for k, v in pairs(opts or {}) do o[k] = v end
  return H.make_snake(o)
end

local function vsnake(opts)
  if opts == false then return { local_entity_id = 7, snakes = {} } end
  local s = make_snake(opts)
  return { local_entity_id = s.entity_id or 7, snakes = { s } }
end

local function full_opts()
  return {
    score = 37, held_skill = "GoldenBell", segments = segs(3),
    attributes = { speed_tier = 7, size_tier = 12, magnet_tier = 3 },
    buffs = {
      speed_boots_ticks = 299, giantize_ticks = 150, vacuum_ticks = 60,
      golden_bell_ticks = 30, protection_ticks = 90, mud_slowed = true,
    },
  }
end

local function boot_hud(manual, sw, sh)
  local f = FakeUiFactory.new()
  local p, tree = UiKit.HudPanel.new(f):Init(), nil
  if manual then
    tree = Spoke.SpokeTree.spawn_manual(Spoke.LambdaEpoch.new(function(b) p:attach_spoke(b) end))
  end
  if sw ~= nil then
    assert.is_true(p:Relayout(sw, sh))
    if tree ~= nil then tree:flush() end
  end
  return f, p, f.nodes, tree
end

local function push_snake(p, tree, opts)
  p:Update(vsnake(opts))
  tree:flush()
end

local function snode(n, k) return n[k] or n["status_" .. k] end

local function assert_vis(f, on, off)
  for _, k in ipairs(on or {}) do assert.is_true(assert(snode(f.nodes, k), k):is_effectively_visible(), k) end
  for _, k in ipairs(off or {}) do assert.is_false(assert(snode(f.nodes, k), k):is_effectively_visible(), k) end
end

local function assert_in(r, b, label)
  assert.is_true(r.x >= b.x and r.y >= b.y and r.x + r.w <= b.x + b.w and r.y + r.h <= b.y + b.h, label)
end

local function assert_layout(f, sw, sh, stacks)
  local vp, vis, frame, n = { x = 0, y = 0, w = sw, h = sh }, 0, Layout.new_frame(), f.nodes
  assert.is_true(Layout.compute_into(sw, sh, frame))
  local spec = assert(VP_SPECS[sw .. "x" .. sh])
  assert.are.equal(spec[1], frame.scale)
  for _, it in ipairs(f.order) do
    if it:is_effectively_visible() then
      vis = vis + 1
      local r = it:world_rect()
      assert.is_true(r.w > 0 and r.h > 0, it.name)
      assert_in(r, vp, it.name)
      if it.parent ~= nil then assert_in(r, it.parent:world_rect(), it.name) end
      if it.kind == "EUITextLabel" then
        local exp = it.name:match("_value$") and spec[3] or spec[2]
        assert.is_true(it.FontSize == exp and it.FontSize >= 12 and it.FontSize <= Tokens.FONT_SIZE.BODY, it.name)
      end
    end
  end
  assert.is_true(vis > 0)
  local cr, sr = n.hud_card_bg:world_rect(), n.hud_status_bg:world_rect()
  local pc, ps = cr.y, sr.y
  for _, id in ipairs(STAT_IDS) do
    local c, v = n["stat_" .. id .. "_caption"]:world_rect(), n["stat_" .. id .. "_value"]:world_rect()
    assert.is_true(c.y == v.y and c.x + c.w <= v.x and (not stacks or (c.y >= pc and c.y + c.h <= cr.y + cr.h)), id)
    pc = c.y + c.h
  end
  for _, id in ipairs(STATUS_IDS) do
    local ic = n["status_" .. id .. "_icon"]:world_rect()
    local nm, tm = n["status_" .. id .. "_name"]:world_rect(), n["status_" .. id .. "_time"]:world_rect()
    assert.is_true(ic.x + ic.w <= nm.x and nm.x + nm.w <= tm.x
      and (not stacks or (nm.y >= ps and nm.y + nm.h <= sr.y + sr.h)), id)
    ps = nm.y + nm.h
  end
  local sc, ss = n.skill_caption:world_rect(), n.skill_slot_bg:world_rect()
  assert.is_true(sc.y + sc.h <= ss.y and ss.y + ss.h <= n.skill_name:world_rect().y)
  assert_in(n.skill_icon:world_rect(), ss, "skill_icon")
end

-- 独立父原点 (ox, oy) 校验组内子节点局部 Position、Size、世界矩形 world_rect 与可选字号。
local function assert_geom(f, ox, oy, specs)
  for _, s in ipairs(specs) do
    local it = assert(f.nodes[s[1]], s[1])
    if s[2] then assert.is_true(it.Position.x == s[2] and it.Position.y == s[3], s[1] .. " pos") end
    if s[4] then assert.is_true(it.Size.width == s[4] and it.Size.height == s[5], s[1] .. " size") end
    if ox ~= nil then
      local r, ew, eh = it:world_rect(), s[4] or it.Size.width, s[5] or it.Size.height
      assert.is_true(r.x == ox + (s[2] or it.Position.x) and r.y == oy + (s[3] or it.Position.y)
        and r.w == ew and r.h == eh, s[1] .. " world")
    end
    if s[6] then assert.are.equal(s[6], it.FontSize, s[1]) end
  end
end

local function assert_stats(n, v1, v2, v3, v4, v5)
  assert.is_true(n.stat_score_value.Text == v1 and n.stat_segments_value.Text == v2
    and n.stat_speed_value.Text == v3 and n.stat_size_value.Text == v4 and n.stat_magnet_value.Text == v5)
end

local function hook(obj, key, wrap)
  local orig = obj[key]
  obj[key] = function(self, ...) return wrap(orig, self, ...) end
end

describe("client.arena_panels HUD 面板", function()
  it("setter 重入与布局端口抛错恢复：ABA、旧值回写、底板重入与拒写补写均收敛", function()
    local _, p, n = boot_hud(false)
    local card, score, shown, hidden = n.hud_card_bg, n.stat_score_value, nil, nil
    p:Update(vsnake({ score = 1 }))
    hook(card, "set_visible", function(orig, self, vis)
      if not vis and shown == nil then
        p:set_visible(true)
        shown = { card.Visible, score.Visible }
        p:set_visible(false)
        hidden = { card.Visible, score.Visible }
      end
      return orig(self, vis)
    end)
    p:set_visible(false)
    assert.are.same({ { true, true }, { false, false }, false, false }, { shown, hidden, card.Visible, score.Visible })
    p:dispose()

    local src, nested, calls = vsnake({ score = 1 }), nil, 0
    _, p, n = boot_hud(false)
    score = n.stat_score_value
    p:Update(src)
    hook(score, "set_text", function(orig, self, text)
      orig(self, text)
      if text == "2" then
        src.snakes[1].score = 1
        p:Update(src)
        nested = score.Text
      end
    end)
    src.snakes[1].score = 2
    p:Update(src)
    assert.is_true(nested == "1" and score.Text == "1")
    p:dispose()

    local t
    _, p, n, t = boot_hud(true)
    push_snake(p, t, { score = 1 })
    card, score = n.hud_card_bg, n.stat_score_value
    hook(card, "set_visible", function(orig, self, vis)
      if not vis and calls == 0 then
        calls = 1
        p:set_visible(true)
      end
      orig(self, vis)
    end)
    p:set_visible(false)
    t:flush()
    assert.is_true(calls == 1 and card.Visible and score.Visible)
    p:set_visible(false)
    t:flush()
    assert.is_true(not card.Visible and not score.Visible)
    p:dispose()
    t:dispose()

    for _, c in ipairs({
      { UiKit.HudPanel, "hud_card_bg", 144, 112 }, { UiKit.ColorPanel, "color_modal_mask", 720, 1280 },
    }) do
      for _, throw_once in ipairs({ false, true }) do
        local f = FakeUiFactory.new()
        local cp = c[1].new(f):Init()
        assert.is_true(cp:Relayout(1280, 720))
        if throw_once then
          hook(f, "set_layout_size", function(orig, self)
            self.set_layout_size = orig
            error("layout_fail")
          end)
          local ok, res = pcall(cp.Relayout, cp, 1920, 1080)
          if ok then assert.is_false(res) end
        end
        local root, attempts = f.nodes[c[2]], 0
        hook(root, "set_size", function(orig, self, w, h)
          attempts = attempts + 1
          if attempts == 1 then return false end
          return orig(self, w, h)
        end)
        assert.is_true(cp:Relayout(720, 1280))
        assert.is_true(attempts == 2 and root.Size.width == c[3] and root.Size.height == c[4])
        cp:dispose()
      end
    end
  end)

  it("Init 建齐 35 节点且幂等，原生同步写入几何积分并在双 dispose 后停投", function()
    local f, p, n = boot_hud(false)
    local first_cnt, card, score = f.create_count, n.hud_card_bg, n.stat_score_value
    assert.are.equal(35, first_cnt)
    for _, item in ipairs(f.order) do assert.is_false(item.Visible, item.name) end
    for _, name in ipairs({
      "hud_card_bg", "hud_status_bg", "hud_skill_bg", "skill_caption", "skill_slot_bg", "skill_icon", "skill_name",
    }) do assert.is_not_nil(n[name], name) end
    for _, id in ipairs(STAT_IDS) do
      assert.is_true(n["stat_" .. id .. "_caption"] ~= nil and n["stat_" .. id .. "_value"] ~= nil, id)
    end
    assert.is_true(n.stat_attr_caption == nil and n.stat_attr_value == nil)
    p:Init()
    assert.is_true(f.create_count == first_cnt and #f.order == first_cnt)
    assert.has_error(function() UiKit.HudPanel.new(nil) end)
    assert.is_true(p:Relayout(1280, 720))
    p:Update(vsnake({ score = 73 }))
    assert.is_true(card.Size.width == 176 and score.Text == "73" and card.Visible)
    p:dispose()
    p:dispose()
    local lw, tw, vw = card.set_size_calls, score.set_text_calls, card.set_visible_calls
    p:Relayout(720, 1280)
    p:Update(vsnake({ score = 74 }))
    p:set_visible(false)
    assert.is_true(card.set_size_calls == lw and score.set_text_calls == tw and card.set_visible_calls == vw)
  end)

  it("Update 投影 5 行主卡、技能卡、6 状态行与只读视图，按 local_player 选蛇且不本地递减", function()
    local f, p, n, tree = boot_hud(true)
    local init_cnt, score_val = f.create_count, n.stat_score_value
    local core = { "hud_card_bg", "hud_skill_bg", "skill_caption", "skill_slot_bg", "skill_icon", "skill_name" }
    push_snake(p, tree, full_opts())
    assert_vis(f, { "hud_card_bg", "hud_skill_bg", "hud_status_bg", "giantize_icon", "giantize_name" },
      { "protection_icon" })
    for _, r in ipairs({
      { "score", "积分", "37" }, { "segments", "蛇身节", "3" }, { "speed", "速度", "7" },
      { "size", "体型", "12" }, { "magnet", "吸收", "3" },
    }) do
      assert_vis(f, { "stat_" .. r[1] .. "_caption", "stat_" .. r[1] .. "_value" })
      assert.is_true(n["stat_" .. r[1] .. "_caption"].Text == r[2] and n["stat_" .. r[1] .. "_value"].Text == r[3])
    end
    for _, pr in ipairs({
      { "skill_caption", "Text", "头顶技能" }, { "skill_slot_bg", "Image", Tokens.ASSET.SKILL_SLOT },
      { "skill_icon", "Image", "official://image/14095" }, { "skill_name", "Text", "金钟罩" },
      { "speed_boots_icon", "Image", "official://image/14050" }, { "speed_boots_name", "Text", "飞毛腿" },
      { "speed_boots_time", "Text", "10.0s" }, { "giantize_time", "Text", "5.0s" },
      { "vacuum_time", "Text", "2.0s" }, { "golden_bell_time", "Text", "1.0s" },
      { "mud_swamp_icon", "Image", "official://image/21675" }, { "mud_swamp_name", "Text", "泥巴沼泽" },
      { "mud_swamp_time", "Text", "生效中" }, { "protection_name", "Text", "出生保护" },
      { "protection_time", "Text", "3.0s" },
    }) do
      local nd = assert(snode(n, pr[1]), pr[1])
      assert.is_true(nd:is_effectively_visible() and nd[pr[2]] == pr[3], pr[1])
    end

    local view = p:view()
    assert.is_true(view.held_skill == "GoldenBell" and view.buffs.giantize.remaining_ticks == 150
      and view.buffs.vacuum.remaining_ticks == 60 and view.buffs.golden_bell.remaining_ticks == 30
      and view.protection.remaining_ticks == 90)
    H.assert_fields(view.attributes, { speed_tier = 7, size_tier = 12, magnet_tier = 3 })
    local sb = view.buffs.speed_boots
    H.assert_fields(sb, { active = true, remaining_ticks = 299, remaining_s = H.near(299 * TICK_S) })
    H.assert_fields(view.debuffs.mud_swamp, { active = true, remaining_ticks = NIL, remaining_s = NIL })
    for _, c in ipairs({
      { view, "score", 1 }, { view.buffs.speed_boots, "remaining_ticks", 1 }, { view.protection, "active", false },
      { view.attributes, "speed_tier", 1 }, { view.debuffs.mud_swamp, "active", false },
    }) do
      assert.has_error(function() c[1][c[2]] = c[3] end)
    end

    push_snake(p, tree, { score = 10, segments = segs(1), held_skill = "AutoTurret" })
    assert_vis(f, core, ALL_STATUS)
    assert.is_true(n.skill_name.Text == "自动炮台" and n.skill_icon.Image == "official://image/15178"
      and f.create_count == init_cnt and n.stat_score_value == score_val)
    assert_stats(n, "10", "1", "0", "0", "0")
    for _, sp in ipairs({ { false, false }, { { score = 8 }, true } }) do
      push_snake(p, tree, sp[1])
      H.assert_fields(p:view(), { has_snake = sp[2], held_skill = NIL, held_skill_name = NIL, held_skill_icon = NIL })
      if not sp[2] then
        assert_stats(n, "0", "0", "0", "0", "0")
        assert_vis(f, { "hud_card_bg" }, {
          "hud_skill_bg", "skill_caption", "skill_slot_bg", "skill_icon", "skill_name", "hud_status_bg",
          "speed_boots_name", "speed_boots_time", "protection_name", "protection_time",
        })
        H.assert_fields(p:view().buffs.speed_boots, { active = false, remaining_ticks = 0, remaining_s = 0 })
        assert.is_false(p:view().debuffs.mud_swamp.active)
      end
    end

    local av = ArenaViewApi.ArenaView.new({ local_account_id = "acc-1" })
    local lp = {
      entity_id = 7, account_id = "acc-1", gold_beans = 0, paradise_coins = 0, lifetime_revive_count = 0,
      session_revive_count = 0, upgrades = { SNAKE_BODY = 0, SPEED = 0, SIZE = 0, MAGNET = 0, REVIVE_TIME_CARD = 0 },
    }
    assert.is_true(av:receive_message(H.make_snapshot({
      seq = 1, tick = 10, local_player = lp, snakes = { make_snake({
        score = 3, segments = segs(4), attributes = { speed_tier = 9, size_tier = 4, magnet_tier = 21 },
        buffs = { speed_boots_ticks = 1 },
      }) },
    })))
    for step = 1, 2 do
      if step == 2 then av:advance(10 * TICK_S) end
      p:Update(av:view())
      tree:flush()
      assert_stats(n, "3", "4", "9", "4", "21")
      assert.are.equal("0.1s", n.status_speed_boots_time.Text)
    end
    assert.are.equal(1, p:view().buffs.speed_boots.remaining_ticks)
    local clear_snap = H.make_snapshot({ seq = 2, tick = 12, local_player = lp, snakes = { make_snake() } })
    assert.is_true(av:receive_message(clear_snap))
    p:Update(av:view())
    tree:flush()
    assert.is_true(not p:view().buffs.speed_boots.active and f.create_count == init_cnt)
    assert_vis(f, nil, { "speed_boots_time" })

    local remote = make_snake({
      entity_id = 8, account_id = "acc-2", score = 999, attributes = { speed_tier = 1, size_tier = 2, magnet_tier = 3 },
    })
    local mine = make_snake({
      entity_id = 7, account_id = "acc-1", score = 37, segments = segs(2),
      attributes = { speed_tier = 7, size_tier = 12, magnet_tier = 4 },
    })
    p:Update({ local_player = { entity_id = 7 }, snakes = { remote, mine } })
    tree:flush()
    assert_stats(n, "37", "2", "7", "12", "4")
    assert.are.equal(37, p:view().score)
    p:Update({ local_player = { entity_id = 7 }, snakes = { remote } })
    tree:flush()
    assert.is_true(not p:view().has_snake and n.stat_score_value.Text == "0")
    tree:dispose()
  end)

  it("Relayout 四档视口逐像素几何、字号、同行不重叠与非法分辨率回退", function()
    assert.has_error(function() UiKit.HudPanel.new(FakeUiFactory.new()):Relayout(1920, 1080) end)
    local f, p, n, tree = boot_hud(true)
    local init_cnt, first_nd = f.create_count, f.order[1]
    push_snake(p, tree, full_opts())
    for _, vc in ipairs({
      { 1920, 1080, true, {
        { nil, nil, { { "hud_card_bg", 48, 204, 264, 196 }, { "hud_status_bg", 48, 412, 264, 212 },
          { "hud_skill_bg", 1704, 216, 168, 152 } } },
        { 1704, 216, { { "skill_caption", 12, 12, 144, 24, 16 }, { "skill_slot_bg", 52, 44, 64, 64 },
          { "skill_icon", 56, 48, 56, 56 }, { "skill_name", 12, 116, 144, 24 } } },
      }, true },
      { 1920, 886, true, {
        { nil, nil, { { "hud_card_bg", 88, 168, 216, 168 }, { "hud_status_bg", 88, 344, 216, 180 },
          { "hud_skill_bg", 1696, 176, 136, 124 } } },
        { 88, 168, { { "stat_score_caption", 8, 8, 60, 24, 13 }, { "stat_score_value", 76, 8, 132, 24, 16 },
          { "stat_magnet_caption", 8, 136, 60, 24 }, { "stat_magnet_value", 76, 136, 132, 24 } } },
        { 1696, 176, { { "skill_caption", 8, 8, 120, 20, 13 }, { "skill_slot_bg", 42, 36, 52, 52 },
          { "skill_icon", 46, 40, 44, 44 }, { "skill_name", 8, 96, 120, 20 } } },
        { 88, 344, { { "status_speed_boots_icon", 8, 10, 20, 20 }, { "status_speed_boots_name", 36, 8, 72, 24, 13 },
          { "status_speed_boots_time", 116, 8, 92, 24 }, { "status_protection_time", 116, 148, 92, 24 } } },
      } },
      { 1280, 720, false, {
        { nil, nil, { { "hud_card_bg", 32, 136 }, { "stat_score_value", nil, nil, nil, nil, 13 } } },
        { 32, 136, { { "stat_score_caption", 8, 8, 48, 20, 12 } } },
      } },
      { 720, 1280, false, {
        { nil, nil, { { "hud_card_bg", 20, 236 }, { "stat_score_caption", nil, nil, nil, nil, 12 },
          { "stat_score_value", nil, nil, nil, nil, 12 } } },
      } },
    }) do
      assert.is_true(p:Relayout(vc[1], vc[2]))
      tree:flush()
      for _, g in ipairs(vc[4]) do assert_geom(f, g[1], g[2], g[3]) end

      if vc[5] then
        for i, id in ipairs(STAT_IDS) do
          local y = 12 + (i - 1) * 36
          assert_geom(f, 48, 204, {
            { "stat_" .. id .. "_caption", 12, y, 72, 28, 16 }, { "stat_" .. id .. "_value", 92, y, 160, 28, 20 },
          })
        end
        for i, id in ipairs(STATUS_IDS) do
          local y = 12 + (i - 1) * 32
          assert_geom(f, 48, 412, {
            { "status_" .. id .. "_icon", 12, y + 2, 24, 24 },
            { "status_" .. id .. "_name", 44, y, 88, 28, 16 }, { "status_" .. id .. "_time", 140, y, 112, 28, 16 },
          })
        end
      end
      assert_layout(f, vc[1], vc[2], vc[3])
      if vc[2] == 886 then assert.is_true(n.skill_caption:world_rect().x > n.stat_score_caption:world_rect().x) end
    end
    assert.is_true(p:Relayout(1920, 886))
    tree:flush()
    for _, bad in ipairs({ { 0, 0 }, { -100, 720 } }) do assert.is_false(p:Relayout(bad[1], bad[2])) end
    assert_geom(f, nil, nil, { { "hud_card_bg", 88, 168 } })
    assert_geom(f, 88, 168, { { "stat_score_caption", 8, 8, 60, 24 } })
    assert.is_true(f.create_count == init_cnt and f.order[1] == first_nd)
    tree:dispose()
  end)

  it("手动树 Memo 零写、#101 隐藏期重显、R4 紧凑排布与超 30s 时长及释放停投", function()
    local f, p, n, tree = boot_hud(true)
    local init_cnt, score, status, card = f.create_count, n.stat_score_value, n.status_speed_boots_time, n.hud_status_bg
    local src, init_w = vsnake({ score = 19, buffs = { speed_boots_ticks = 30 } }), score.set_text_calls
    p:Update(src)
    p:Relayout(1920, 1080)
    assert.are.equal(init_w, score.set_text_calls)
    tree:flush()
    assert.is_true(score.Text == "19" and status.Text == "1.0s")
    local sw, tw, lw = score.set_text_calls, status.set_text_calls, card.set_size_calls
    p:Update(vsnake({ score = 19, buffs = { speed_boots_ticks = 30 } }))
    src.snakes[1].buffs.speed_boots_ticks = 29
    p:Update(src)
    p:Relayout(1920, 1080)
    tree:flush()
    assert.is_true(p:view().buffs.speed_boots.remaining_ticks == 29
      and score.set_text_calls == sw and status.set_text_calls == tw and card.set_size_calls == lw)
    src.snakes[1].score, src.snakes[1].buffs.speed_boots_ticks = 20, 27
    p:Update(src)
    tree:flush()
    assert.is_true(score.Text == "20" and status.Text == "0.9s" and score.set_text_calls == sw + 1
      and status.set_text_calls == tw + 1 and card.set_size_calls == lw and tree.fault == nil)

    for _, st in ipairs({
      { false, { golden_bell_ticks = 150, protection_ticks = 90 }, nil, nil, ALL_STATUS },
      { true, nil, 84,
        { "hud_status_bg", "golden_bell_icon", "golden_bell_name", "golden_bell_time",
          "protection_name", "protection_time" },
        { "protection_icon", "speed_boots_name", "giantize_name", "vacuum_name", "mud_swamp_name" },
        { { "golden_bell_name", nil, 12 }, { "protection_name", nil, 44 } },
        { { "golden_bell_time", "5.0s" }, { "protection_time", "3.0s" } } },
      { nil, {}, nil, nil, ALL_STATUS },
      { false, { vacuum_ticks = 60 }, nil, nil, { "hud_card_bg", "stat_score_value", "hud_status_bg" } },
      { true, nil, 52, { "hud_status_bg", "vacuum_icon", "vacuum_name", "vacuum_time" },
        { "golden_bell_icon", "golden_bell_name", "golden_bell_time", "protection_name", "protection_time" },
        { { "vacuum_name", 44, 12 } } },
      { false, nil, nil, nil, ALL_STATUS },
      { true, { vacuum_ticks = 300 }, 52, { "hud_status_bg", "vacuum_name" }, { "speed_boots_name", "giantize_name" },
        { { "vacuum_name", 44, 12 }, { "vacuum_time", 140, 12 } }, nil, "vacuum_time" },
      { nil, { golden_bell_ticks = 150, mud_slowed = true }, 84, nil, { "vacuum_name" },
        { { "golden_bell_name", nil, 12 }, { "golden_bell_time", nil, 12 }, { "mud_swamp_name", nil, 44 } } },
    }) do
      if st[1] ~= nil then p:set_visible(st[1]) end
      if st[2] ~= nil then push_snake(p, tree, { buffs = st[2] }) end
      if st[2] == nil then tree:flush() end
      assert_vis(f, st[4], st[5])
      if st[3] ~= nil then assert.are.equal(st[3], card.Size.height) end
      for _, ps in ipairs(st[6] or {}) do
        local nd = snode(n, ps[1])
        if ps[2] ~= nil then assert.are.equal(ps[2], nd.Position.x, ps[1]) end
        assert.are.equal(ps[3], nd.Position.y, ps[1])
      end
      for _, tx in ipairs(st[7] or {}) do assert.are.equal(tx[2], snode(n, tx[1]).Text, tx[1]) end
      if st[8] ~= nil then
        local r, sb = snode(n, st[8]):world_rect(), card:world_rect()
        assert.is_true(r.y + r.h <= sb.y + sb.h)
      end
    end
    assert.is_true(p:Relayout(1920, 886))
    tree:flush()
    assert_layout(f, 1920, 886, false)

    local bg_r, mud_r = card:world_rect(), n.status_mud_swamp_name:world_rect()
    assert.is_true(mud_r.y + mud_r.h <= bg_r.y + bg_r.h)
    push_snake(p, tree, { buffs = {} })
    assert_vis(f, nil, { "hud_status_bg" })

    push_snake(p, tree, { score = 20, buffs = { golden_bell_ticks = 9000, speed_boots_ticks = 900 } })
    assert.is_true(p:view().buffs.golden_bell.text == "300.0s"
      and n.status_golden_bell_time.Text == "300.0s" and status.Text == "30.0s")
    push_snake(p, tree, { score = 20, buffs = { golden_bell_ticks = 901 } })
    assert.is_true(n.status_golden_bell_time.Text == "30.1s" and f.create_count == init_cnt)
    p:dispose()
    push_snake(p, tree, { score = 21 })
    assert.is_true(score.Text == "20" and not tree.is_detached)
    tree:dispose()
  end)
end)
