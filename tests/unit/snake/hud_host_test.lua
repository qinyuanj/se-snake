local FakeHost = require("tests.support.fake_host")
local FakeWorld = require("tests.support.fake_world")
local ArenaHelpers = require("tests.support.arena_test_helpers")
local Protocol = require("common.arena_messages.api").Protocol
local ClientApp = require("client.gate.api")
local UiKit = require("client.arena_panels.api")
local Spoke = require("common.packages.spoke.api")

local T, BS, fields = UiKit.Tokens, ClientApp.Bootstrap, ArenaHelpers.assert_fields
local C = {
  lbl = { r = 168, g = 184, b = 212, a = 255 }, surf = { r = 20, g = 30, b = 48, a = 255 },
  norm = { r = 240, g = 245, b = 255, a = 255 }, acc = { r = 255, g = 214, b = 86, a = 255 },
  slot = { r = 34, g = 48, b = 72, a = 255 }, dis = { r = 150, g = 150, b = 150, a = 255 },
  gold = { r = 58, g = 42, b = 0, a = 255 }, white = { r = 255, g = 255, b = 255, a = 255 },
}
local Z0, CARD, SCORE, MASK = { x = 0, y = 0 }, "hud_card_bg", "stat_score_value", "color_modal_mask"
local ATT1 = { stat_score_caption = 1, color_title = 1 }
local ATT2 = { stat_score_caption = 2, color_title = 2 }

-- 双分辨率 HUD 节点矩阵：{ name, pos_720, size_720, props_720, pos_1080, size_1080, props_1080 }
local HUD_SPECS = {
  { CARD, { 32, 452 }, { 176, 132 },
    { unit_type = "EUIImage", Image = T.ASSET.ROUND_RECT, Color = C.surf }, { 48, 680 }, { 264, 196 } },
  { "hud_status_bg", { 32, 288 }, { 176, 156 }, { Color = C.surf }, { 48, 456 }, { 264, 212 } },
  { "hud_skill_bg", { 1136, 464 }, { 112, 108 }, { Color = C.surf }, { 1704, 712 }, { 168, 152 } },
  { "stat_score_caption", { 8, 104 }, { 48, 20 }, { Text = "积分", FontSize = 12, TextColor = C.lbl },
    { 12, 156 }, { 72, 28 }, { FontSize = 16 } },
  { SCORE, { 60, 104 }, { 108, 20 }, { FontSize = 13, TextColor = C.norm },
    { 92, 156 }, { 160, 28 }, { FontSize = 20 } },
  { "stat_segments_value", nil, nil, { TextColor = C.norm } }, { "stat_speed_value", nil, nil, { TextColor = C.acc } },
  { "stat_size_value", nil, nil, { TextColor = C.acc } },
  { "stat_magnet_value", { 60, 8 }, nil, { TextColor = C.acc } }, { "stat_magnet_caption", { 8, 8 } },
  { "skill_caption", { 8, 84 }, { 96, 16 }, { Text = "头顶技能", TextColor = C.acc }, { 12, 116 }, { 144, 24 } },
  { "skill_slot_bg", { 34, 36 }, { 44, 44 }, { Image = T.ASSET.SKILL_SLOT, Color = C.slot }, { 52, 44 }, { 64, 64 } },
  { "skill_icon", { 38, 40 }, { 36, 36 }, nil, { 56, 48 }, { 56, 56 } },
  { "skill_name", { 8, 16 }, { 96, 16 }, { TextColor = C.norm }, { 12, 12 }, { 144, 24 } },
  { "status_speed_boots_icon", { 8, 130 }, { 16, 16 }, { Image = "official://image/14050" }, { 12, 174 }, { 24, 24 } },
  { "status_speed_boots_name", { 28, 128 }, { 60, 20 }, { Text = "飞毛腿", TextColor = C.lbl },
    { 44, 172 }, { 88, 28 } },
  { "status_speed_boots_time", { 92, 128 }, { 76, 20 }, { TextColor = C.norm }, { 140, 172 }, { 112, 28 } },
  { "status_protection_time", { 92, 8 }, { 76, 20 }, nil, { 140, 12 } },
}

local function src(score, extra)
  local snake = { entity_id = 7, score = score }
  for k, v in pairs(extra or {}) do snake[k] = v end
  return { local_entity_id = 7, snakes = { snake } }
end

local function spawn_manual(...)
  local list = { ... }
  return Spoke.SpokeTree.spawn_manual(Spoke.LambdaEpoch.new(function(b)
    for _, p in ipairs(list) do p:attach_spoke(b) end
  end))
end

describe("client.gate Bootstrap HUD 宿主适配入口", function()
  local fake, restore, ui, owned = nil, nil, nil, {}

  local function own(x)
    owned[#owned + 1] = x
    return x
  end

  local function N(name) return ui:require_node(name) end

  local function assert_nodes(specs, offset)
    local o = offset or 0
    for _, s in ipairs(specs) do
      local n = N(s[1])
      if s[2 + o] ~= nil then assert.are.same({ x = s[2 + o][1], y = s[2 + o][2] }, n.Position, s[1]) end
      if s[3 + o] ~= nil then assert.are.same({ x = s[3 + o][1], y = s[3 + o][2] }, n.Size, s[1]) end
      if s[4 + o] ~= nil then fields(n, s[4 + o], s[1]) end
    end
  end

  local function on_write(target_name, target_key, fn)
    ui.on_write = function(name, key, val, backing)
      if (target_name == nil or name == target_name) and key == target_key then fn(name, val, backing) end
    end
  end

  local function on_score2(fn_or_err)
    local st = { n = 0, reject = type(fn_or_err) == "string" }
    on_write(SCORE, "Text", function(_, val, backing)
      if val ~= "2" then return end
      st.n = st.n + 1
      if type(fn_or_err) == "function" then fn_or_err(st.n, val, backing) end
      if type(fn_or_err) == "string" and st.reject then error(fn_or_err) end
    end)
    return st
  end

  local function teardown()
    for i = #owned, 1, -1 do owned[i]:dispose() end
    owned, ui = {}, nil
    BS.dispose()
    if restore ~= nil then restore() end
    if fake ~= nil then fake:uninstall() end
    restore, fake = nil, nil
  end

  local function mount(w, h)
    teardown()
    fake = FakeHost.new()
    fake:install()
    ui, restore = FakeWorld.install_ui(fake, { resolution = { x = w or 1280, y = h or 720 } })
    return ui
  end

  local function mount_hud(score, extra)
    mount()
    local hud = own(assert(BS.create_hud()))
    if score ~= nil then hud:Update(src(score, extra)) end
    return hud
  end

  local function uikit_pair()
    local fac = own(assert(BS.create_ui_factory()))
    return own(UiKit.HudPanel.new(fac):Init()), own(UiKit.ColorPanel.new(fac):Init())
  end

  after_each(teardown)

  it("create_ui_factory 创建控件、按钮三态、释放拒操作与无宿主不可用", function()
    mount()
    local fac = assert(BS.create_ui_factory())
    local lbl = assert(fac:create_label("score", { color = T.COLOR.HUD_LABEL }))
    local img = assert(fac:create_image("icon", { image = T.ASSET.ROUND_RECT, color = T.COLOR.HUD_SURFACE }))
    assert.are.equal(2, #ui.created)
    assert_nodes({
      { "score", nil, nil, { unit_type = "EUITextLabel", Parent = ui.root, Visible = false, Anchor = Z0,
        TextColor = C.lbl, TouchEnabled = false } },
      { "icon", nil, nil, { unit_type = "EUIImage", Parent = ui.root, Visible = false, Anchor = Z0, Color = C.surf,
        Image = T.ASSET.ROUND_RECT, TouchEnabled = false } },
    })
    for _, s in ipairs({
      { lbl, "set_text", "积分" }, { lbl, "set_visible", true }, { lbl, "set_position", 120, 240 },
      { lbl, "set_size", 96, 32 }, { lbl, "set_font_size", 24 },
      { img, "set_image", "official://image/14095" }, { img, "set_visible", true },
    }) do s[1][s[2]](s[1], s[3], s[4]) end
    local btn = assert(fac:create_button("btn_cast_skill", {
      image = T.ASSET.SKILL_BTN, press_image = T.ASSET.SKILL_BTN_PRESS, disable_image = T.ASSET.SKILL_BTN,
      color = T.COLOR.TINT_WHITE, press_color = T.COLOR.SKILL_BTN_PRESS, disable_color = T.COLOR.SKILL_BTN_DISABLED,
      text = "释放技能", text_color = T.COLOR.BTN_GOLD_TEXT, disabled = true,
    }))
    local bn, en = ui.created[3], assert(fac:create_button("btn_enabled"))
    assert_nodes({
      { "score", { 120, 448 }, { 96, 32 }, { Text = "积分", Visible = true, FontSize = 24 } },
      { "icon", nil, nil, { Image = "official://image/14095", Visible = true } },
      { "btn_cast_skill", nil, nil, { unit_type = "EUIImage", Anchor = Z0, Image = T.ASSET.SKILL_BTN,
        Color = C.dis, TouchEnabled = false } },
      { "btn_cast_skill_text", nil, nil, { unit_type = "EUITextLabel", Parent = bn, TextColor = C.gold,
        Text = "释放技能", FontSize = 20 } },
      { "btn_enabled", nil, nil, { TouchEnabled = true, Image = T.ASSET.ROUND_RECT } },
    })
    btn:set_disabled(false)
    fields(bn, { TouchEnabled = true, Color = C.white })
    for _, s in ipairs({ { btn, "set_disabled", true }, { btn, "set_size", 108, 108 },
      { btn, "set_position", 100, 200 }, { en, "set_disabled", true } }) do s[1][s[2]](s[1], s[3], s[4]) end
    fields(bn, { TouchEnabled = false, Color = C.dis, Position = { x = 100, y = 412 }, Size = { x = 108, y = 108 } })
    assert.is_false(N("btn_enabled").TouchEnabled)

    mount()
    local f2, noop = assert(BS.create_ui_factory()), function() end
    local i2 = assert(f2:create_image("first"))
    local p1, d1 = ui.created[1].Parent, f2:dispose()
    assert.is_true(p1 == ui.root and d1 and ui.created[1].Parent == nil)
    assert.error_matches(function() f2:create_image("second") end, "ui_factory_disposed$", 1, false)
    assert.error_matches(function() i2:on_click(noop) end, "ui_factory_disposed$", 1, false)
    local d2 = f2:dispose()
    assert.is_true(d2 and #ui.created == 1 and ui.removed == 1)

    teardown()
    fake = FakeHost.new()
    fake:install()
    local pw = _G.World
    _G.World = nil
    local f_nil, e1 = BS.create_ui_factory()
    _G.World = pw
    local f_no_eui, e2 = BS.create_ui_factory()
    assert.is_true(f_nil == nil and f_no_eui == nil and e1 == "ui_unavailable" and e2 ~= nil)
  end)

  it("create_hud 组装 5 行 HUD 并按引擎左下原点换算双分辨率坐标", function()
    local panel = mount_hud()
    assert.is_true(BS.view() == nil and #ui.created == 35 and ui.created[1].Name == CARD)
    for _, n in ipairs(ui.created) do assert.are.same(Z0, n.Anchor, n.Name) end
    assert_nodes(HUD_SPECS, 0)
    local before, ok = #ui.created, panel:Relayout(1920, 1080)
    assert.is_true(ok and #ui.created == before and not ui.created[1].Visible)
    panel:Update(src(37))
    assert.is_true(ui.created[1].Visible and N(SCORE).Text == "37")
    assert_nodes(HUD_SPECS, 3)
  end)

  it("初始几何与静态文案拒写回滚及各类恢复路径，画幅加 1px 只写变化坐标", function()
    for _, persistent in ipairs({ true, false }) do
      local attempts = 0
      mount()
      on_write(CARD, "Size", function()
        attempts = attempts + 1
        if persistent or attempts == 1 then error("宿主拒绝 Size") end
      end)
      local panel, err = BS.create_hud()
      if panel ~= nil then own(panel) end
      if persistent then
        assert.is_true(panel == nil and attempts > 0 and type(err) == "string"
          and #ui.created == 35 and ui.removed == 35)
        for _, n in ipairs(ui.created) do assert.is_nil(n.Parent) end
      else
        assert.is_true(panel ~= nil and err == nil and attempts == 2 and N(CARD).Size.x == 176)
      end
    end

    for _, mode in ipairs({ "ctor", "rollback", "idle", "update", "relayout", "manual" }) do
      local att = { stat_score_caption = 0, color_title = 0 }
      mount(1920, 1080)
      on_write(nil, "Text", function(name)
        if att[name] == nil then return end
        att[name] = att[name] + 1
        if mode == "rollback" or att[name] == 1 then error("宿主拒绝初始文案") end
      end)
      if mode == "ctor" then
        own(assert(BS.create_hud()))
        own(assert(BS.create_color_panel()))
      elseif mode == "rollback" then
        local h, he = BS.create_hud()
        local c, ce = BS.create_color_panel()
        assert.is_true(h == nil and c == nil and type(he) == "string" and type(ce) == "string"
          and #ui.created > 0 and #ui.created == ui.removed)
      elseif mode == "idle" then
        assert(BS.init({ auto_mount = true }))
        fake:advance_frame(1 / 60)
      else
        local h, c = uikit_pair()
        assert.are.same(ATT1, att)
        local tree
        if mode == "manual" then tree = own(spawn_manual(h, c)) end
        if mode ~= "relayout" then h:Update({}) end
        if mode == "update" then c:Update({}) end
        if mode == "relayout" then assert.is_true(h:Relayout(1920, 1080)) end
        if mode ~= "update" then assert.is_true(c:Relayout(1920, 1080)) end
        if tree ~= nil then
          assert.are.same({ ATT1, true }, { att, tree:has_pending() })
          tree:flush()
          assert.is_true(not tree:has_pending() and tree.fault == nil)
        end
      end
      assert.are.same(ATT2, att, mode)
      if mode ~= "rollback" then
        assert.is_true(N("stat_score_caption").Text == "积分" and N("color_title").Text == "选择蛇体配色", mode)
      end
    end

    for _, case in ipairs({
      { BS.create_hud, CARD, { x = 48, y = 680 }, { hud_card_bg = { { x = 48, y = 681 } },
        hud_status_bg = { { x = 48, y = 457 } }, hud_skill_bg = { { x = 1704, y = 713 } } } },
      { BS.create_color_panel, MASK, Z0, { color_modal_bg = { { x = 420, y = 237 } } } },
    }) do
      local prev, writes = {}, {}
      mount(1920, 1080)
      local panel = own(assert(case[1]()))
      panel:Update(src(1))
      assert.is_true(panel:Relayout(1920, 1080))
      assert.are.same(case[3], N(case[2]).Position)
      for _, n in ipairs(ui.created) do prev[n.Name] = n.Position end
      for name, pos in pairs(case[4]) do assert.are.same({ x = pos[1].x, y = pos[1].y - 1 }, prev[name], name) end
      on_write(nil, "Position", function(name, val)
        writes[name] = writes[name] or {}
        writes[name][#writes[name] + 1] = val
      end)
      assert.is_true(panel:Relayout(1920, 1081))
      assert.are.same(case[4], writes)
      for _, n in ipairs(ui.created) do
        local exp = prev[n.Name]
        if case[4][n.Name] ~= nil then exp = case[4][n.Name][1] end
        assert.are.same(exp, n.Position, n.Name)
      end
    end
  end)

  it("积分/选色/尺寸重入显隐与重排，及跨面板重入显隐收敛", function()
    local extra = { held_skill = Protocol.SKILLS.INK_BOMB, buffs = { speed_boots_ticks = 30 } }
    local hud = mount_hud(10, extra)
    local names, obs = {
      CARD, "stat_score_caption", SCORE, "hud_skill_bg", "skill_caption", "skill_slot_bg", "skill_name", "skill_icon",
      "hud_status_bg", "status_speed_boots_name", "status_speed_boots_time", "status_speed_boots_icon",
    }, {}
    for _, n in ipairs(names) do assert.is_true(N(n).Visible, n) end
    on_write(SCORE, "Text", function(_, val)
      if val ~= "99" then return end
      hud:set_visible(false)
      for i, t in ipairs(names) do obs[i] = N(t).Visible end
    end)
    hud:Update(src(99, extra))
    for i, n in ipairs(names) do assert.is_true(not obs[i] and not N(n).Visible, n) end
    assert.are.equal("99", N(SCORE).Text)

    for _, mk in ipairs({
      function() return own(UiKit.ColorPanel.new(own(assert(BS.create_ui_factory()))):Init()) end,
      function() return own(assert(BS.create_color_panel({}))) end,
    }) do
      mount()
      local color, cobs = mk(), nil
      color:Update({ snakes = {} })
      assert.is_true(N(MASK).Visible and N("color_4_button").Visible)
      on_write("color_status", "Text", function(_, val)
        if val ~= "已提交配色，等待服务端确认" then return end
        color:set_visible(false)
        cobs = { N(MASK).Visible, N("color_4_button").Visible }
      end)
      local ok = color:begin_select(4, "reentrant-color")
      assert.is_true(ok and not N(MASK).Visible and not N("color_4_button").Visible and not cobs[1] and not cobs[2])
    end

    for _, c in ipairs({ { false, 1 }, { true, 2 } }) do
      local rhud, robs = mount_hud(1), nil
      assert.are.equal(176, N(CARD).Size.x)
      local st = on_score2(function(n)
        if c[1] and n == 1 then error("宿主暂时拒绝积分") end
        robs = { rhud:Relayout(1920, 1080), N(CARD).Size.x }
      end)
      rhud:Update(src(2))
      if c[1] and st.n == 1 then rhud:Update(src(2)) end
      assert.is_true(st.n == c[2] and N(CARD).Size.x == 264 and N(SCORE).Text == "2" and robs[1] and robs[2] == 264)
    end

    local shud, sobs = mount_hud(), nil
    on_write(CARD, "Size", function(_, val)
      if val.x == 264 then sobs = { shud:Relayout(720, 1280), N(CARD).Size.x } end
    end)
    local ok1 = shud:Relayout(1920, 1080)
    assert.is_true(ok1 and sobs[1] and sobs[2] == 144 and N(CARD).Size.x == 144)
    local ok2 = shud:Relayout(720, 1280)
    assert.is_true(ok2 and N(CARD).Size.x == 144)

    local xhud = mount_hud()
    local xcol, calls = own(assert(BS.create_color_panel())), 0
    xhud:Update({ snakes = {} })
    xcol:Update({ snakes = {} })
    on_write(nil, "Visible", function(name, val)
      if val ~= false then return end
      if name == CARD then
        calls = calls + 1
        xcol:set_visible(false)
      elseif name == MASK then
        calls = calls + 1
        xhud:set_visible(true)
      end
    end)
    xhud:set_visible(false)
    assert.is_true(calls == 2 and N(CARD).Visible and N(SCORE).Visible and not N(MASK).Visible)
    xhud:set_visible(true)
    assert.is_true(N(CARD).Visible and N(SCORE).Visible)
    ui.on_write = nil
    xhud:set_visible(false)
    assert.is_true(not N(CARD).Visible and not N(SCORE).Visible)
  end)

  it("重入与 ABA 拒写保护、共享工厂隔离及外部 Manual 树恢复", function()
    for _, should_error in ipairs({ true, false }) do
      local hud, inner = mount_hud(1), nil
      local st = on_score2(function(n)
        if n ~= 1 then return end
        hud:Update(src(3))
        inner = N(SCORE).Text
        if should_error then error("宿主拒绝旧积分") end
      end)
      hud:Update(src(2))
      assert.is_true(inner == "3" and N(SCORE).Text == "3" and hud:view().score == 3)
      if should_error then
        hud:Update(src(3))
        assert.is_true(N(SCORE).Text == "3" and st.n == 1)
      end
    end

    mount()
    assert.is_true(BS.init({ auto_mount = false }))
    local ahud, nested, writes = own(assert(BS.create_hud())), nil, 0
    ahud:Update(src(1))
    on_write(SCORE, "Text", function(_, val, backing)
      writes = writes + 1
      if val ~= "2" then return end
      ahud:Update(src(1))
      nested = N(SCORE).Text
      backing.Text = val
      error("宿主写入旧积分后抛错")
    end)
    ahud:Update(src(2))
    assert.is_true(nested == "1" and N(SCORE).Text == "1" and ahud:view().score == 1)
    local converged = writes
    ahud:Update(src(1))
    fake:advance_frame(1 / 60)
    assert.is_true(N(SCORE).Text == "1" and writes == converged)

    for _, case in ipairs({ { BS.create_hud, CARD, SCORE }, { BS.create_color_panel, MASK, "color_4_button_text" } }) do
      mount()
      local panel, rejects, vnest = own(assert(case[1]())), 0, nil
      panel:Update({ snakes = {} })
      assert.is_true(N(case[2]).Visible and N(case[3]).Visible)
      on_write(case[2], "Visible", function(_, val)
        if val then return end
        rejects = rejects + 1
        panel:set_visible(true)
        vnest = { N(case[2]).Visible, N(case[3]).Visible }
        error("宿主拒绝旧隐藏")
      end)
      panel:set_visible(false)
      assert.is_true(vnest[1] and vnest[2] and N(case[2]).Visible and N(case[3]).Visible)
      panel:set_visible(true)
      assert.is_true(rejects == 1 and N(case[2]).Visible and N(case[3]).Visible)
    end

    mount()
    local ghud, gcol = uikit_pair()
    ghud:Update(src(1))
    local gst = on_score2("宿主拒绝积分")
    ghud:Update(src(2))
    local before, live_ok = gst.n, gcol:Relayout(1920, 1080)
    ghud:dispose()
    local after_ok = gcol:Relayout(1280, 720)
    gst.reject = false
    gcol:Update({ snakes = {} })
    assert.is_true(before > 0 and live_ok and after_ok and gst.n == before
      and N(SCORE).Text == "1" and N(MASK).Size.x == 1280)

    mount()
    local mhud = UiKit.HudPanel.new(own(assert(BS.create_ui_factory()))):Init()
    local tree = own(spawn_manual(mhud))
    mhud:Update(src(1))
    tree:flush()
    assert.are.equal("1", N(SCORE).Text)
    local mst = on_score2("宿主暂时拒绝积分")
    local v2 = mhud:Update(src(2))
    assert.is_true(v2.score == 2 and N(SCORE).Text == "1" and mst.n == 0)
    tree:flush()
    assert.is_true(mst.n == 1 and N(SCORE).Text == "1")
    mst.reject = false
    mhud:Update(src(2))
    tree:flush()
    assert.is_true(tree.fault == nil and mhud:view().score == 2 and N(SCORE).Text == "2" and mst.n == 2)
    mhud:Update(src(3))
    tree:flush()
    mhud:dispose()
    assert.is_true(N(SCORE).Text == "3" and not tree.is_detached)
  end)
end)
