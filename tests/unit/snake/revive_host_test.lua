local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local ArenaHelpers = require("tests.support.arena_test_helpers")
local FakeHost = require("tests.support.fake_host")
local FakeWorld = require("tests.support.fake_world")
local ClientApp = require("client.gate.api")

local Config, CH, MT, BS = Kernel.Config, Protocol.CHANNELS, Protocol.MESSAGE_TYPES, ClientApp.Bootstrap
local UPGRADES, MODES, fields = Protocol.UPGRADES, Protocol.REVIVE_MODES, ArenaHelpers.assert_fields
local SHOP_KEYS = { "SNAKE_BODY", "SPEED", "SIZE", "MAGNET", "REVIVE_TIME_CARD" }

-- 仅登记子文案名与父节点名匹配的真实按钮，排除 revive_feedback_text -> revive_modal_bg。
local function panel_buttons(ui)
  local out = {}
  for _, n in ipairs(ui.created) do
    if n.unit_type == "EUITextLabel" and type(n.Name) == "string" and n.Name:sub(-5) == "_text"
      and n.Parent ~= nil and n.Parent.Name == n.Name:sub(1, -6)
    then out[#out + 1] = n.Parent end
  end
  return out
end

local function eff_vis(cur)
  while cur ~= nil and cur.kind ~= "EUIRootNode" do
    if cur.Visible == false or cur.removed_from_parent or cur.destroyed then return false end
    cur = cur.Parent
  end
  return true
end

local function abs_bl(cur)
  local x, y = 0, 0
  while cur ~= nil and cur.kind ~= "EUIRootNode" do
    if cur.Position ~= nil then x, y = x + cur.Position.x, y + cur.Position.y end
    cur = cur.Parent
  end
  return x, y
end

local function tap_node(ui, target)
  local bx, by = abs_bl(target)
  local px, py, win, wz, wi = bx + target.Size.x * 0.5, by + target.Size.y * 0.5, nil, -math.huge, -1
  for i, n in ipairs(ui.created) do
    if n.TouchEnabled == true and eff_vis(n) then
      local x, y = abs_bl(n)
      local w, h, z = n.Size ~= nil and n.Size.x or 0, n.Size ~= nil and n.Size.y or 0, n.LocalZOrder or 0
      if px >= x and px <= x + w and py >= y and py <= y + h and (z > wz or (z == wz and i > wi)) then
        win, wz, wi = n, z, i
      end
    end
  end
  assert.is_not_nil(win, "点击位置应有可触控命中节点")
  win.fire_click()
  return win
end

local function watch_visible(nodes, masks, init_peak, on_write)
  local state = { peak = init_peak }
  for _, node in ipairs(nodes) do
    local vis = node.Visible
    node.Visible = nil
    setmetatable(node, {
      __index = function(_, k)
        if k == "Visible" then return vis end
      end,

      __newindex = function(self, k, v)
        if k ~= "Visible" then return rawset(self, k, v) end
        if on_write ~= nil then on_write(self, v) end
        vis = v
        local shown = 0
        for _, m in ipairs(masks) do
          if eff_vis(m) then shown = shown + 1 end
        end
        state.peak = math.max(state.peak, shown)
      end,
    })
  end
  return state
end

local function make_snap(seq, tick, alive, opts)
  opts = opts or {}
  local body_lv, unavail, shop, upg = opts.snake_body_level or 0, opts.shop_unavailable or {}, {}, {}
  for _, k in ipairs(SHOP_KEYS) do
    local lv, spec = k == "SNAKE_BODY" and body_lv or 0, Config.PERMANENT_UPGRADES[k]
    upg[k], shop[k] = lv, { level = lv, max_level = spec.MAX_LEVELS, price_gold_beans = spec.PRICE_GOLD_BEANS,
      at_max_level = lv >= spec.MAX_LEVELS, unavailable = unavail[k] }
  end
  local lp = { entity_id = 7, account_id = "acc-1", gold_beans = opts.gold_beans or 20, shop = shop, upgrades = upg,
    paradise_coins = opts.paradise_coins or 100, lifetime_revive_count = opts.lifetime_revive_count or 0,
    session_revive_count = opts.session_revive_count or 0 }
  local snakes = {}
  if alive then
    snakes[1] = ArenaHelpers.make_snake({ entity_id = 7, color_index = 3, score = 30,
      buffs = { golden_bell_ticks = opts.golden_bell_ticks or 0, protection_ticks = opts.protection_ticks or 0 } })
  else
    local rem = opts.remaining_ticks
    if rem == nil then rem = 180 end
    lp.revive = { death_x_m = opts.death_x_m or 0, death_y_m = opts.death_y_m or 0, remaining_ticks = rem,
      total_ticks = opts.total_ticks or 240, available_modes = { MODES.FREE, MODES.PARADISE_COIN, MODES.KEEP_REVIVE } }
  end
  return ArenaHelpers.make_snapshot({ seq = seq, tick = tick, snakes = snakes, local_player = lp })
end

describe("client.gate Bootstrap 复活与商城面板宿主适配", function()
  local fake, restore

  local function fire_ch(ch, msg) fake:remote(ch).OnClientEvent:Fire(assert(Protocol.encode(msg))) end

  local function send_snap(seq, tick, alive, opts)
    local msg = make_snap(seq, tick, alive, opts)
    fire_ch(CH.SNAPSHOT, msg)
    return msg
  end

  local function fire_rev(seq, req_id, mode)
    fire_ch(CH.REVIVE, Protocol.new_message(MT.REVIVE_RESULT, seq, {
      request_id = req_id, entity_id = 7, account_id = "acc-1", mode = mode or MODES.KEEP_REVIVE, ok = true,
    }))
  end

  local function teardown()
    BS.dispose()
    if restore ~= nil then restore() end
    if fake ~= nil then fake:uninstall() end
    restore, fake = nil, nil
  end

  local function boot_ui(auto_mount, res)
    teardown()
    fake = FakeHost.new()
    fake:install()
    local ui
    ui, restore = FakeWorld.install_ui(
      fake, { resolution = res or { x = 1280, y = 720 }, track_writes = false, with_enums = false }
    )
    if auto_mount ~= nil then assert.is_true(BS.init({ local_account_id = "acc-1", auto_mount = auto_mount })) end
    return ui
  end

  after_each(teardown)

  it("create_ui_factory 按钮适配与 create_revive_panel 接线、回执及 dispose 停用", function()
    local ui = boot_ui()
    local btn, clicked = assert(assert(BS.create_ui_factory()):create_button("buy")), 0
    btn:on_click(function() clicked = clicked + 1 end)
    for _, s in ipairs({
      { "set_text", "购买" }, { "set_font_size", 20 }, { "set_disabled", true },
      { "set_visible", true }, { "set_position", 100, 200 }, { "set_size", 120, 44 },
    }) do btn[s[1]](btn, s[2], s[3]) end
    fields(ui.created[1], { unit_type = "EUIImage", Parent = ui.root, TouchEnabled = false, Visible = true,
      Position = { x = 100, y = 476 }, Size = { x = 120, y = 44 } })
    fields(assert(ui.by_name.buy_text), { Text = "购买", FontSize = 20 })
    ui.created[1].fire_click()
    assert.are.equal(1, clicked)

    ui = boot_ui(false)
    local panel, btns, sent = assert(BS.create_revive_panel()), panel_buttons(ui), {}
    fake:remote(CH.COMMAND).OnServerEvent:Connect(function(_, p) sent[#sent + 1] = assert(Protocol.decode(p)) end)
    assert.is_true(#btns == 7 and ui.by_name.revive_mode_free_button == nil)
    for i, name in ipairs({
      "revive_mode_paradise_coin_button", "revive_mode_keep_revive_button", "revive_shop_SNAKE_BODY_button",
      "revive_shop_SIZE_button", "revive_shop_SPEED_button", "revive_shop_MAGNET_button",
      "revive_shop_REVIVE_TIME_CARD_button",
    }) do assert.are.equal(ui.by_name[name], btns[i], name) end
    send_snap(1, 100, false)
    local mask = assert(ui.by_name.revive_modal_mask)
    assert.is_true(not panel:view().visible and not eff_vis(mask))
    panel:Update(BS.view())
    assert.is_true(panel:view().visible and eff_vis(mask) and panel:view().countdown_text == "6.0s")
    btns[7].fire_click()
    assert.is_true(#sent == 1 and panel:view().shop_by_id.REVIVE_TIME_CARD.pending and not btns[7].TouchEnabled)
    fields(sent[1], { type = MT.PURCHASE_REQUEST, product = UPGRADES.REVIVE_TIME_CARD })
    fire_ch(CH.SHOP, Protocol.new_message(MT.PURCHASE_RESULT, 1, {
      request_id = sent[1].request_id, entity_id = 7, account_id = "acc-1", product = UPGRADES.REVIVE_TIME_CARD,
      ok = true, level = 1, max_level = 12, cost = 5, currency = Protocol.CURRENCIES.GOLD_BEANS,
      balance = 15, revive_remaining_ticks = 30,
    }))
    assert.is_true(not panel:view().shop_by_id.REVIVE_TIME_CARD.pending)
    fields(panel:view(), { gold_beans = ArenaHelpers.NIL, countdown_text = "1.0s" })
    btns[2].fire_click()
    assert.is_true(#sent == 2 and panel:view().modes_by_id.keep_revive.pending)
    fields(sent[2], { type = MT.CHOOSE_REVIVE, mode = MODES.KEEP_REVIVE })
    fire_rev(1, sent[2].request_id)
    assert.is_true(not panel:view().visible and not eff_vis(mask))
    assert.is_true(BS.dispose())
    for _, ch in ipairs({ CH.SNAPSHOT, CH.SHOP, CH.REVIVE }) do
      assert.are.equal(0, fake:remote(ch).OnClientEvent:listener_count())
    end
    send_snap(2, 101, false)
    btns[2].fire_click()
    assert.is_true(not panel:view().visible and #sent == 2)
  end)

  it("手动与自动挂载并存互斥，等待事实冷却补挂直接投影最新等待和画幅", function()
    local ui = boot_ui(true)
    local color, auto_m = assert(ui.by_name.color_modal_mask), assert(ui.by_name.revive_modal_mask)
    local panel, manual_m = assert(BS.create_revive_panel()), assert(ui.by_name.revive_modal_mask)
    assert.is_true(auto_m ~= manual_m and auto_m.Parent.Parent == ui.root and manual_m.Parent.Parent == ui.root
      and eff_vis(color) and not eff_vis(auto_m) and not eff_vis(manual_m))
    local watch = watch_visible(
      { color, auto_m, auto_m.Parent, manual_m, manual_m.Parent }, { color, auto_m, manual_m }, 1
    )
    local waiting = send_snap(1, 100, false)
    assert.is_true(not eff_vis(color) and eff_vis(auto_m) and not eff_vis(manual_m)
      and not panel:view().visible and watch.peak == 1)
    send_snap(2, 101, true)
    assert.is_false(eff_vis(auto_m))
    panel:Update(waiting)
    assert.is_true(eff_vis(manual_m) and panel:view().countdown_text == "6.0s")
    send_snap(3, 102, true)
    assert.is_true(eff_vis(manual_m) and watch.peak == 1)

    local res, attempts = { x = 1280, y = 720 }, 0
    local n = boot_ui(nil, res).by_name
    local orig = _G.World.CreateUnit
    _G.World.CreateUnit = function(w, ut, v)
      if v.Name == "revive_modal_bg" then
        attempts = attempts + 1
        if attempts == 1 then return nil end
      end
      return orig(w, ut, v)
    end
    assert.is_true(BS.init({ local_account_id = "acc-1", auto_mount = true }))
    local col2, hud2 = assert(n.color_modal_mask), assert(n.hud_card_bg)
    assert.is_true(col2.Visible and n.revive_root.removed_from_parent and n.revive_modal_bg == nil)
    send_snap(1, 100, false)
    assert.is_true(not col2.Visible and not hud2.Visible and n.gm_drawer == nil)
    send_snap(2, 120, false, { remaining_ticks = 27, snake_body_level = 3, session_revive_count = 2 })
    res.x, res.y = 720, 1280
    fake:advance_frame(0.5)
    assert.are.equal(1, attempts)
    fake:advance_frame(0.5)
    local mask = assert(n.revive_modal_mask)
    assert.are.same({ x = 720, y = 1280 }, mask.Size)
    assert.is_true(attempts == 2 and eff_vis(mask) and n.revive_countdown_value.Text == "0.9s"
      and n.revive_shop_SNAKE_BODY_level.Text == "3/99" and n.color_modal_mask == col2 and n.hud_card_bg == hud2)
  end)

  it("选色遮罩拒写有序接管，阵亡消费最新快照，榜单触控不被遮罩吞且复活不重开", function()
    local n = boot_ui(true).by_name
    local color, revive = assert(n.color_modal_mask), assert(n.revive_modal_mask)
    local board, hud = assert(n.leaderboard_modal_mask), assert(n.hud_card_bg)
    local keep, hide_att, refuse, reqs = assert(n.revive_mode_keep_revive_button), 0, true, 0
    local entries = { color, revive, board, hud }
    local watch = watch_visible(entries, entries, 0, function(self, v)
      if self ~= color or v then return end
      hide_att = hide_att + 1
      if refuse then error("引擎拒绝隐藏选色") end
    end)
    fake:remote(CH.COMMAND).OnServerEvent:Connect(function(_, p)
      local m = assert(Protocol.decode(p))
      if m.type ~= MT.CHOOSE_REVIVE then return end
      reqs = reqs + 1
      fire_rev(reqs, m.request_id, m.mode)
    end)
    send_snap(1, 100, false)
    keep.fire_click()
    assert.is_true(hide_att > 0 and color.Visible and not revive.Visible and reqs == 0)
    refuse = false
    fake:advance_frame(1 / 60)
    assert.is_true(not color.Visible and eff_vis(revive))
    keep.fire_click()
    assert.is_true(reqs == 1 and not revive.Visible and n.revive_feedback_text.Text == "复活成功")
    send_snap(2, 100, false)
    keep.fire_click()
    assert.is_true(not revive.Visible and reqs == 1)
    send_snap(3, 101, true)
    assert.is_true(hud.Visible)
    n.btn_toggle_leaderboard.fire_click()
    assert.is_true(board.Visible)
    send_snap(4, 120, false)
    assert.is_true(not board.Visible and revive.Visible and watch.peak == 1)

    local ui = boot_ui(true)
    n = ui.by_name
    local cap, coin_b, keep_b, bg, toggle = n.revive_countdown_caption, n.revive_mode_paradise_coin_button,
      n.revive_mode_keep_revive_button, n.leaderboard_modal_bg, assert(n.btn_toggle_leaderboard)
    fields(n, { revive_gold_beans_value = ArenaHelpers.NIL, revive_paradise_coins_value = ArenaHelpers.NIL,
      revive_mode_free_button = ArenaHelpers.NIL })
    assert.is_true(not cap.Visible and not coin_b.Visible and not keep_b.Visible)
    send_snap(1, 100, true)
    assert.is_true(not cap.Visible and toggle.Visible and not bg.Visible)
    assert.are.equal(toggle, tap_node(ui, toggle))
    assert.is_true(n.leaderboard_title.Visible and bg.Visible and n.leaderboard_modal_mask.Visible)
    assert.are.equal(toggle, tap_node(ui, toggle))
    assert.is_true(not bg.Visible and not n.leaderboard_modal_mask.Visible
      and n.btn_toggle_leaderboard_text.Text == "榜单")
    toggle.fire_click()
    assert.is_true(n.leaderboard_title.Visible)
    send_snap(1, 99, false, { remaining_ticks = 180, gold_beans = 99 })
    assert.is_true(BS.view().latest_tick == 100 and not cap.Visible and n.leaderboard_title.Visible)
    local opts = { remaining_ticks = 180, gold_beans = 25, paradise_coins = 80, snake_body_level = 2 }
    send_snap(2, 110, false, opts)
    assert.is_true(n.revive_countdown_value.Visible and n.revive_countdown_value.Text == "6.0s"
      and coin_b.Visible and coin_b.TouchEnabled and keep_b.Visible and keep_b.TouchEnabled
      and n.revive_shop_SNAKE_BODY_level.Text == "2/99" and cap.Visible
      and not n.leaderboard_title.Visible and not bg.Visible and not toggle.Visible)
    opts.remaining_ticks, opts.gold_beans = 0, 20
    send_snap(3, 290, false, opts)
    assert.is_true(n.revive_countdown_value.Text == "0.0s" and coin_b.TouchEnabled)
    send_snap(4, 300, true)
    assert.is_true(not cap.Visible and not coin_b.Visible and toggle.Visible and not bg.Visible
      and n.btn_toggle_leaderboard_text.Text == "榜单")
    opts.remaining_ticks = 150
    send_snap(5, 330, false, opts)
    assert.is_true(cap.Visible and n.revive_countdown_value.Text == "5.0s")
  end)

  it("#101 复活首条快照即显状态行零新建节点，shop.SPEED.unavailable 下行禁购恢复", function()
    local ui = boot_ui(true)
    local n = ui.by_name
    send_snap(1, 100, true)
    send_snap(2, 110, false, { remaining_ticks = 0 })
    assert.is_false(eff_vis(assert(n.hud_card_bg)))
    local count = #ui.created
    send_snap(3, 120, true, { protection_ticks = Config.SPAWN.PROTECTION_S * Config.TICK_RATE,
      golden_bell_ticks = 150 })
    for _, name in ipairs({
      "hud_status_bg", "status_protection_name", "status_protection_time", "status_golden_bell_icon",
      "status_golden_bell_name", "status_golden_bell_time",
    }) do assert.is_true(eff_vis(assert(n[name])), name) end
    assert.is_true(n.status_protection_time.Text == "3.0s"
      and not eff_vis(assert(n.status_vacuum_name)) and #ui.created == count)

    n = boot_ui(true).by_name
    local sent, opts = {}, { death_x_m = 6.5, death_y_m = -4.25, shop_unavailable = { SPEED = true } }
    fake:remote(CH.COMMAND).OnServerEvent:Connect(function(_, p) sent[#sent + 1] = assert(Protocol.decode(p)) end)
    send_snap(1, 100, false, opts)
    fake:advance_frame(1 / 60)
    local view, sp_b, sp_t = assert(BS.view()), n.revive_shop_SPEED_button, n.revive_shop_SPEED_button_text
    fields(view.local_player.revive, { death_x_m = 6.5, death_y_m = -4.25 })
    assert.is_true(view.revive_waiting == nil and view.local_player.shop.SPEED.unavailable
      and not sp_b.TouchEnabled and sp_t.Text == "不可用"
      and n.revive_shop_SNAKE_BODY_button.TouchEnabled and n.revive_shop_SNAKE_BODY_button_text.Text == "购买")
    sp_b.fire_click()
    assert.are.equal(0, #sent)
    opts.shop_unavailable = { SPEED = false }
    send_snap(2, 103, false, opts)
    fake:advance_frame(1 / 60)
    assert.is_true(not BS.view().local_player.shop.SPEED.unavailable and sp_b.TouchEnabled and sp_t.Text == "购买")
    sp_b.fire_click()
    assert.are.equal(1, #sent)
    fields(sent[1], { type = MT.PURCHASE_REQUEST, product = UPGRADES.SPEED })
  end)
end)
