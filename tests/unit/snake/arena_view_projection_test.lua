local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local ArenaViewApi = require("client.arena_view.api")
local ArenaHelpers = require("tests.support.arena_test_helpers")

local TICK_S = 1 / Kernel.Config.TICK_RATE
local NIL, near, fields = ArenaHelpers.NIL, ArenaHelpers.near, ArenaHelpers.assert_fields
local SHOP_BASE = {
  { "SNAKE_BODY", 2, 20, 5, false }, { "SPEED", 30, 30, 15, true },
  { "SIZE", 1, 30, 10, false }, { "MAGNET", 0, 30, 20, false }, { "REVIVE_TIME_CARD", 12, 12, 5, true },
}

local function merge(base, extra)
  for k, v in pairs(extra or {}) do base[k] = v end
  return base
end

local function make_snake(opts) return ArenaHelpers.make_snake(merge({ entity_id = 7, color_index = 3 }, opts)) end

local function make_pickup(id, kind, x, y)
  return { entity_id = id, pickup_kind = kind or "Food1", x_m = x or 0, y_m = y or 0, pool = "natural" }
end

local function make_snap(seq, tick, snakes, pickups, lp)
  return ArenaHelpers.make_snapshot({ seq = seq, tick = tick, snakes = snakes, pickups = pickups, local_player = lp })
end

local function push_snap(av, seq, tick, snakes, pickups, lp)
  assert.is_true(av:receive_message(make_snap(seq, tick, snakes, pickups, lp)))
  return av:view()
end

local function make_shop(speed_ov)
  local s = {}
  for _, c in ipairs(SHOP_BASE) do
    s[c[1]] = { level = c[2], max_level = c[3], price_gold_beans = c[4], at_max_level = c[5] }
  end
  if speed_ov ~= nil then merge(s.SPEED, speed_ov) end
  return s
end

local function make_lp(ov)
  return merge({
    entity_id = 7, account_id = "acc-1", gold_beans = 0, paradise_coins = 0,
    lifetime_revive_count = 0, session_revive_count = 0,
    upgrades = { SNAKE_BODY = 0, SPEED = 0, SIZE = 0, MAGNET = 0, REVIVE_TIME_CARD = 0 },
  }, ov)
end

local function assert_ro(cases)
  for _, c in ipairs(cases) do
    assert.has_error(function() c[1][c[2]] = c[3] end)
  end
end

describe("client ArenaView 快照投影与相机行为", function()
  it("权威快照只读投影、输入隔离与非法/过期消息原子拒绝", function()
    local av = ArenaViewApi.ArenaView.new({ local_account_id = "acc-1" })
    local msg = make_snap(1, 10, {
      make_snake({ x_m = 12.5, y_m = -3, heading_rad = 0.5, score = 20,
        segments = { { x_m = 11.5, y_m = -3 }, { x_m = 10.5, y_m = -3 } } }),
    }, { make_pickup(101, "Food1", 4, 5), make_pickup(102, "Food3", -6, 7) })
    assert.is_true(av:receive_message(msg))
    local v = av:view()
    fields(v, { latest_tick = 10, render_tick = 10, local_entity_id = 7 })
    assert.is_true(#v.snakes == 1 and #v.pickups == 2)
    fields(v.snakes[1], { x_m = 12.5, y_m = -3, heading_rad = 0.5, score = 20,
      segments = { { x_m = 11.5, y_m = -3 }, { x_m = 10.5, y_m = -3 } } })
    fields(v.pickups[1], { entity_id = 101, pickup_kind = "Food1", x_m = 4 })
    fields(v.pickups[2], { entity_id = 102, x_m = -6 })
    msg.snakes[1].x_m, msg.snakes[1].segments[1].x_m, msg.pickups[1].x_m = 999, 999, -999
    assert.is_true(v.snakes[1].x_m == 12.5 and v.snakes[1].segments[1].x_m == 11.5 and v.pickups[1].x_m == 4)
    assert_ro({ { v.snakes[1], "x_m", 1 }, { v.snakes[1].segments[1], "x_m", 1 }, { v.pickups[1], "x_m", 1 } })

    local wrong_ver, malformed, ERR = make_snap(2, 11), make_snap(2, 11), Protocol.ERRORS
    wrong_ver.version, malformed.snakes = Protocol.VERSION + 1, "bad"
    for _, c in ipairs({
      { wrong_ver, ERR.VERSION_MISMATCH }, { ArenaHelpers.enter_message(2, "req-1"), ERR.CHANNEL_MISMATCH },
      { make_snap(2, 10, { make_snake({ x_m = 50, y_m = 50 }) }), "stale_snapshot" },
      { make_snap(1, 11, { make_snake({ x_m = 50, y_m = 50 }) }), "stale_snapshot" },
      { make_snap(2, 11, { make_snake({ x_m = 0 / 0, y_m = 0 }) }), nil }, { malformed, ERR.INVALID_FIELD },
      { make_snap(2, 11, { make_snake() }, { make_pickup(101, "NotAPickup") }), ERR.INVALID_FIELD },
      { make_snap(2, 11, { make_snake({ kind = "dragon" }) }), ERR.INVALID_FIELD },
      { make_snap(2, 11, { make_snake() }, nil, make_lp({ gold_beans = { 100 } })), ERR.INVALID_FIELD },
    }) do
      local ok, err = av:receive_message(c[1])
      assert.is_false(ok)
      if c[2] ~= nil then assert.are.equal(c[2], err) end
      if c[2] == nil then assert.is_not_nil(err) end
    end
    assert.is_true(v.latest_tick == 10 and v.snakes[1].x_m == 12.5)
    assert.are.equal(11, push_snap(av, 2, 11, { make_snake({ x_m = 13.5, y_m = -3 }) }).latest_tick)
  end)

  it("相邻快照间线性插值蛇体、拾取物与相机，朝向走最短弧且端点钳制", function()
    local av = ArenaViewApi.ArenaView.new({ local_account_id = "acc-1" })
    push_snap(av, 1, 10, {
      make_snake({ segments = { { x_m = -1, y_m = 0 }, { x_m = -2, y_m = 0 } } }),
      make_snake({ entity_id = 8, account_id = "acc-2", x_m = 50, y_m = 50 }),
    }, { make_pickup(100, "Food1", 4, 0), make_pickup(101, "Food1", 9, 9) })
    local v = push_snap(av, 2, 12, {
      make_snake({ x_m = 2, y_m = 4, heading_rad = math.pi / 2,
        segments = { { x_m = 0, y_m = 0 }, { x_m = 1, y_m = 1 }, { x_m = 2, y_m = 2 } } }),
      make_snake({ entity_id = 8, account_id = "acc-2", x_m = 60, y_m = 60 }),
    }, { make_pickup(100, "Food1", 8, 0), make_pickup(102, "Food5", -2, 6) })
    local s1 = v.snakes[1]
    fields(v, { render_tick = 10, alpha = 0 })
    fields(s1, { x_m = 0, y_m = 0 })
    assert.is_true(#s1.segments == 3 and s1.segments[1].x_m == -1 and s1.segments[3].x_m == 2)
    fields(v.pickups[1], { entity_id = 100, x_m = 4 })
    fields(v.pickups[2], { entity_id = 102, x_m = -2 })
    fields(v.camera, { pitch_deg = 55, has_target = true, entity_id = 7, x_m = 0, y_m = 0 })

    av:advance(TICK_S)
    fields(v, { render_tick = 11, alpha = 0.5 })
    fields(s1, { x_m = 1, y_m = 2, heading_rad = near(math.pi / 4),
      segments = { { x_m = -0.5, y_m = 0 }, { x_m = -0.5, y_m = 0.5 }, { x_m = 2, y_m = 2 } } })
    fields(v.camera, { x_m = 1, y_m = 2, pitch_deg = Kernel.Config.CAMERA.PITCH_DEG })
    assert_ro({ { v.camera, "pitch_deg", 10 } })
    assert.is_true(v.pickups[1].x_m == 6 and v.pickups[2].x_m == -2)

    av:advance(TICK_S)
    fields(v, { render_tick = 12, alpha = 1 })
    fields(s1, { x_m = 2, y_m = 4, heading_rad = near(math.pi / 2) })
    fields(v.camera, { x_m = 2, y_m = 4 })
    assert.are.equal(8, v.pickups[1].x_m)
    av:advance(10 * TICK_S)
    assert.is_true(v.render_tick == 12 and s1.x_m == 2)

    local angle_av, deg = ArenaViewApi.ArenaView.new(), math.pi / 180
    local n_base = { entity_id = 1, kind = "npc", account_id = "n" }
    push_snap(angle_av, 1, 1, { make_snake(merge({ heading_rad = 170 * deg }, n_base)) })
    push_snap(angle_av, 2, 3, { make_snake(merge({ heading_rad = -170 * deg }, n_base)) })
    angle_av:advance(TICK_S)
    local diff = (angle_av:view().snakes[1].heading_rad - math.pi + math.pi) % (2 * math.pi) - math.pi
    assert.is_near(0, math.abs(diff), 1e-9)
  end)

  it("本地账号补设/切换、local_player 优先、空帧清空与只读视图缓冲复用", function()
    local av = ArenaViewApi.ArenaView.new()
    local init_v, s2 = av:view(), make_snake({ entity_id = 8, account_id = "acc-2", x_m = 30, y_m = 40 })
    push_snap(av, 1, 1, {
      make_snake({ x_m = 12, y_m = -8, segments = { { x_m = 11, y_m = -8 } } }), s2,
    }, { make_pickup(100, "Food1", 5, 0) })
    assert.is_nil(init_v.local_entity_id)
    av:set_local_account_id("acc-1")
    local rv = av:view()
    assert.is_true(rv == init_v and rv.local_entity_id == 7)
    fields(rv.camera, { has_target = true, x_m = 12, y_m = -8 })
    assert_ro({ { rv, "latest_tick", 99 } })
    assert.are.equal(12, ArenaHelpers.assert_read_only_pairs(rv.camera).x_m)

    local v = push_snap(av, 2, 3, {
      make_snake({ x_m = 13, y_m = -4, segments = { { x_m = 12, y_m = -4 } } }), s2,
    }, { make_pickup(100, "Food1", 6, 0) })
    local snake, seg, pickup = v.snakes[1], v.snakes[1].segments[1], v.pickups[1]
    av:advance(TICK_S)
    local nv = av:view()
    assert.is_true(nv == v and nv.snakes[1] == snake and nv.snakes[1].segments[1] == seg
      and nv.pickups[1] == pickup and nv.snakes[1].x_m == 12.5)
    fields(nv.camera, { x_m = 12.5, y_m = -6 })
    assert.are.equal(init_v, av:advance(TICK_S))

    av:set_local_account_id("acc-2")
    assert.is_true(av:view() == v and v.local_entity_id == 8)
    fields(v.camera, { has_target = true, entity_id = 8, x_m = 30, y_m = 40 })
    av:set_local_account_id("acc-missing")
    assert.is_true(v.local_entity_id == nil and not v.camera.has_target)
    assert.are.equal(v, push_snap(av, 3, 5, {}, {}))
    assert.is_true(v.latest_tick == 5 and v.local_entity_id == nil
      and #v.snakes == 0 and #v.pickups == 0 and not v.camera.has_target)

    local lv = push_snap(ArenaViewApi.ArenaView.new(), 1, 5, {
      make_snake({ x_m = 1, y_m = 1 }), make_snake({ entity_id = 8, account_id = "acc-2", x_m = 10, y_m = 20 }),
    }, {}, make_lp({ entity_id = 8, account_id = "acc-2" }))
    assert.are.equal(8, lv.local_entity_id)
    fields(lv.camera, { entity_id = 8, x_m = 10, y_m = 20 })
  end)

  it("相机视距基准覆盖 20m、随体型/巨大化平滑拉远且本地蛇缺席时保位", function()
    local av = ArenaViewApi.ArenaView.new({ local_account_id = "acc-1" })
    local cam = push_snap(av, 1, 10, { make_snake({ x_m = 4, y_m = 5 }) }).camera
    local base_d = cam.distance_m
    assert.is_true(base_d * math.cos(cam.pitch_deg * math.pi / 180) >= Kernel.Config.SKILLS.InkBomb.CAST_DISTANCE_M
      and cam.target_distance_m == base_d and cam.x_m == 4)
    push_snap(av, 2, 12, { make_snake({ x_m = 4, y_m = 5, attributes = { size_tier = 1 } }) })
    local grown = cam.target_distance_m
    assert.is_true(grown > base_d and math.abs(cam.distance_m - base_d) < 1e-9)
    av:advance(TICK_S)
    assert.is_true(cam.distance_m > base_d and cam.distance_m < grown)
    av:advance(2)
    assert.is_true(math.abs(cam.distance_m - grown) < 1e-3)
    local giant = make_snake({ x_m = 4, y_m = 5, attributes = { size_tier = 1 }, buffs = { giantize_ticks = 90 } })
    push_snap(av, 3, 14, { giant })
    assert.is_true(cam.target_distance_m > grown)
    push_snap(av, 4, 15, { make_snake({ entity_id = 8, account_id = "acc-2", x_m = 40, y_m = 40 }) })
    fields(cam, { has_target = false, entity_id = NIL, x_m = 4, y_m = 5 })
    av:advance(TICK_S)
    assert.are.equal(4, cam.x_m)
  end)

  it("权威得分、复活与商城原样投影，unavailable 跨帧隔离与只读拒写", function()
    local av = ArenaViewApi.ArenaView.new({ local_account_id = "acc-1" })
    local shop, modes = make_shop(), { "free", "paradise_coin", "keep_revive" }
    local lp = make_lp({
      gold_beans = 100, paradise_coins = 50, lifetime_revive_count = 2, session_revive_count = 1,
      upgrades = { SNAKE_BODY = 1, SPEED = 2, SIZE = 3, MAGNET = 4, REVIVE_TIME_CARD = 5 }, shop = shop,
      revive = { death_x_m = 1.25, death_y_m = -2.5, remaining_ticks = 120, total_ticks = 240,
        available_modes = modes },
    })
    local segs = { { x_m = -1, y_m = 0 }, { x_m = -2, y_m = 0 }, { x_m = -3, y_m = 0 }, { x_m = -4, y_m = 0 } }
    local v = push_snap(av, 1, 10, { make_snake({ score = 3, segments = segs }) }, {}, lp)
    local lp_v = v.local_player
    assert.is_nil(v.revive_waiting)
    for k in pairs(v) do assert.are_not.equal("revive_waiting", k) end
    assert.is_true(v.snakes[1].score == 3 and #v.snakes[1].segments == 4)
    fields(lp_v, { entity_id = 7, gold_beans = 100, paradise_coins = 50, lifetime_revive_count = 2,
      session_revive_count = 1 })
    fields(lp_v.upgrades, { SNAKE_BODY = 1, REVIVE_TIME_CARD = 5 })
    fields(lp_v.revive, { death_x_m = 1.25, death_y_m = -2.5, remaining_ticks = 120, total_ticks = 240,
      available_modes = { "free", "paradise_coin", "keep_revive" } })
    fields(lp_v.shop.SNAKE_BODY, { level = 2, max_level = 20, price_gold_beans = 5, at_max_level = false,
      unavailable = false })
    assert.is_true(lp_v.shop.SPEED.at_max_level and lp_v.shop.REVIVE_TIME_CARD.at_max_level)

    shop.SNAKE_BODY.level, lp.revive.death_x_m, lp.revive.death_y_m, modes[1] = 19, 99, -99, "keep_revive"
    assert.is_true(lp_v.shop.SNAKE_BODY.level == 2 and lp_v.revive.death_x_m == 1.25
      and lp_v.revive.death_y_m == -2.5 and lp_v.revive.available_modes[1] == "free")
    av:advance(1)
    assert.is_true(v.local_player == lp_v and v.revive_waiting == nil and v.local_entity_id == 7
      and v.snakes[1].score == 3 and #v.snakes[1].segments == 4)
    fields(lp_v.revive, { death_x_m = 1.25, death_y_m = -2.5, remaining_ticks = 120 })
    assert_ro({
      { lp_v, "gold_beans", 1 }, { lp_v.upgrades, "SNAKE_BODY", 99 }, { lp_v.revive, "remaining_ticks", 1 },
      { lp_v.revive, "death_x_m", 9 }, { lp_v.revive, "death_y_m", -9 },
      { lp_v.revive.available_modes, 1, "keep_revive" }, { lp_v.shop.SNAKE_BODY, "level", 9 },
      { lp_v.shop.SNAKE_BODY, "unavailable", true },
    })
    local bad_shop, bad_lp = make_shop(), merge({}, lp)
    bad_shop.SNAKE_BODY.max_level, bad_lp.shop = 0, bad_shop
    local ok, err = av:receive_message(make_snap(2, 11, {}, {}, bad_lp))
    assert.is_true(ok == false and err == Protocol.ERRORS.INVALID_FIELD and v.latest_tick == 10)

    push_snap(av, 2, 20, { make_snake({ score = 10, segments = { { x_m = -1, y_m = 0 } } }) }, {}, make_lp({
      gold_beans = 95, paradise_coins = 50, lifetime_revive_count = 2, session_revive_count = 2,
      upgrades = { SNAKE_BODY = 2, SPEED = 2, SIZE = 3, MAGNET = 4, REVIVE_TIME_CARD = 5 },
    }))
    av:advance(20 * TICK_S)
    fields(v.local_player, { gold_beans = 95, revive = NIL, shop = NIL })
    assert.is_true(v.local_player.upgrades.SNAKE_BODY == 2 and v.snakes[1].score == 10 and #v.snakes[1].segments == 1)

    local s1 = make_shop({ at_max_level = false, level = 2, unavailable = true })
    local rev_u = { death_x_m = -6.5, death_y_m = 8.25, remaining_ticks = 150, total_ticks = 180,
      available_modes = { "free" } }
    local lp_u = make_lp({ gold_beans = 50, paradise_coins = 20, shop = s1, revive = rev_u })
    local snap_u = make_snap(3, 25, {}, {}, lp_u)
    assert.is_true(av:receive_message(snap_u))
    assert.is_true(v.local_player.shop.SPEED.unavailable and not v.local_player.shop.SNAKE_BODY.unavailable)
    fields(v.local_player.revive, { death_x_m = -6.5, death_y_m = 8.25 })
    s1.SPEED.unavailable, snap_u.local_player.shop.SPEED.unavailable = false, false
    assert.is_true(v.local_player.shop.SPEED.unavailable)
    av:advance(TICK_S)
    assert.is_true(v.local_player.shop.SPEED.unavailable)
    rev_u.remaining_ticks = 147
    push_snap(av, 4, 28, {}, {}, make_lp({ gold_beans = 50, paradise_coins = 20, revive = rev_u,
      shop = make_shop({ at_max_level = false, level = 2, unavailable = false }) }))
    assert.is_false(v.local_player.shop.SPEED.unavailable)
    av:advance(TICK_S)
    assert.is_false(v.local_player.shop.SPEED.unavailable)
  end)
end)
