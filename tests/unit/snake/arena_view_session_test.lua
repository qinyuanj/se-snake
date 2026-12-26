local Protocol = require("common.arena_messages.api").Protocol
local Kernel = require("common.arena_rules.api")
local ArenaViewApi = require("client.arena_view.api")
local ClientApp = require("client.gate.api")
local ArenaHelpers = require("tests.support.arena_test_helpers")
local FakeVisualFactory = require("tests.support.fake_visual_factory")
local FakeHost = require("tests.support.fake_host")
local FakeWorld = require("tests.support.fake_world")

local DT, TR, S = 1 / 60, Kernel.Config.TICK_RATE, Kernel.Config.SKILLS
local BELL_T = assert(math.tointeger(S.GoldenBell.DURATION_S * TR))
local INK_T = assert(math.tointeger(S.InkBomb.FLIGHT_S * TR))
local RING_T = assert(math.tointeger(S.FireRing.EXPAND_EFFECT_DURATION_S * TR))
local SLASH_T = assert(math.tointeger(S.Scalpel.SLASH_EFFECT_DURATION_S * TR))
local CH, MT, EV, PSK = Protocol.CHANNELS, Protocol.MESSAGE_TYPES, Protocol.EVENT_TYPES, Protocol.SKILLS
local BS, fields, near = ClientApp.Bootstrap, ArenaHelpers.assert_fields, ArenaHelpers.near
local FR, SS, IW, SH, GB = "FireRing", "ScalpelSlash", "InkBombWarning", "SnakeHead", "GoldenBellShield"
local CAST_DEF = {
  [PSK.INK_BOMB] = { target_x_m = 20, target_y_m = 0, radius_m = 5, duration_ticks = INK_T },
  [PSK.FIRE_RING] = { x_m = 5, y_m = 6, radius_m = 5, duration_ticks = RING_T },
  [PSK.SCALPEL] = { x_m = 1, y_m = 2, length_m = 10, width_m = 2, duration_ticks = SLASH_T },
}

local function merge(base, extra)
  for k, v in pairs(extra or {}) do base[k] = v end
  return base
end

local function make_snake(acc, bell, id, extra)
  return ArenaHelpers.make_snake(merge({ entity_id = id or 7, account_id = acc, color_index = 3, x_m = 12, y_m = -8,
    buffs = { golden_bell_ticks = bell or 0 } }, extra))
end

local function make_snap(seq, tick, snakes, effects, extra)
  return ArenaHelpers.make_snapshot(merge({ seq = seq, tick = tick, snakes = snakes, effects = effects }, extra))
end

local function make_ev(seq, events) return Protocol.new_message(MT.EVENT, seq, { events = events }) end

local function cast_ev(tick, eid, skill, extra)
  return merge(merge({ event_type = EV.SKILL_CAST, tick = tick, entity_id = eid, skill = skill, x_m = 0, y_m = 0,
    heading_rad = 0 }, CAST_DEF[skill]), extra)
end

local function new_av()
  local f = FakeVisualFactory.new()
  local av = assert(ArenaViewApi.ArenaView.new({ factory = f }))
  return av, f,
    function(seq, tick, snakes, effects, extra)
      assert.is_true(av:receive_message(make_snap(seq, tick, snakes, effects, extra)))
    end,
    function(seq, events) assert.is_false(av:receive_message(make_ev(seq, events))) end
end

local function fire_msg(fake, ch, msg) fake:remote(ch):FireAllClients(assert(Protocol.encode(msg))) end

local function assert_destroy_retry(dispose_fn, records, after_first_fn)
  assert.are.equal(3, #records)
  local f1, f2, kept = records[1], records[2], records[3]
  f1.destroy_error, f2.destroy_error = "simulated_throw_1", "simulated_throw_2"
  local ok, err = dispose_fn()
  assert.is_true(ok == false and err == "render_dispose_failed" and not f1.destroyed and not f2.destroyed
    and kept.destroyed and f1.destroy_attempt_count == 1 and f2.destroy_attempt_count == 1
    and kept.destroy_attempt_count == 1)
  if after_first_fn ~= nil then after_first_fn() end
  assert.is_true(dispose_fn())
  assert.is_true(f1.destroyed and f2.destroyed and f1.destroy_attempt_count == 2
    and f2.destroy_attempt_count == 2 and kept.destroy_attempt_count == 1)
  assert.is_true(dispose_fn())
  assert.are.equal(2, f1.destroy_attempt_count)
end

describe("client ArenaView 无头会话与双流生命周期", function()
  it("无头入口原子拒绝非法投射物与事件，共享外观配置只初始化一次", function()
    local av1 = ArenaViewApi.ArenaView.new()
    assert.is_true(av1:receive_message(make_snap(1, 60)))
    local bad = make_snap(2, 61)
    bad.projectiles = 42
    local ok1, err1 = av1:receive_message(bad)
    assert.is_true(ok1 == false and err1 == Protocol.ERRORS.INVALID_FIELD and av1:view().latest_tick == 60)
    assert.is_true(av1:receive_message(make_snap(2, 61)))
    assert.are.equal(61, av1:view().latest_tick)

    local av2, f2, snap2 = new_av()
    local ok2, err2 = av2:receive_message(make_ev(1, {
      cast_ev(61, 7, PSK.INK_BOMB), cast_ev("not-a-tick", 8, PSK.INK_BOMB),
    }))
    assert.is_true(ok2 == false and err2 == "invalid_field" and #f2:active_records(IW) == 0)
    snap2(1, 60)
    assert.are.equal(60, av2:view().latest_tick)

    local reads, vals = 0, { r = 10, g = 20, b = 30 }
    local rgb = setmetatable({}, { __index = function(_, k)
      reads = reads + 1
      return vals[k]
    end })
    local av3 = assert(ArenaViewApi.ArenaView.new({ config = { palette = { { index = 1, rgb = rgb } } } }))
    assert.are.equal(3, reads)
    assert.is_true(av3:receive_message(make_snap(1, 60, { make_snake("acc-1", 0, 7, { color_index = 1 }) })))
    assert.is_true(av3:attach_factory(FakeVisualFactory.new()))
    assert.are.equal(3, reads)
  end)

  it("工厂校验/重复挂接/幂等销毁、巨大化蛇体护盾与异常销毁重试", function()
    local bad_v, bad_err = ArenaViewApi.ArenaView.new({ factory = 42 })
    local av, f1, snap = new_av()
    local f2 = FakeVisualFactory.new()
    snap(1, 60, { make_snake("acc-1") })
    local count, ok1 = f1.create_count, av:attach_factory(f1)
    local ok, err = av:attach_factory(f2)
    assert.is_true(bad_v == nil and bad_err == "invalid_visual_factory" and ok1
      and f1.create_count == count and ok == false and err == "factory_already_attached" and f2.create_count == 0)
    local d1, d2 = av:dispose(), av:dispose()
    assert.is_true(d1 and d2)
    fields(f1, { active_count = 0, destroy_count = 1 })

    local _, fs, snaps = new_av()
    snaps(1, 60, { make_snake("acc-1", BELL_T, 7, { attributes = { size_tier = 2 },
      buffs = { golden_bell_ticks = BELL_T, giantize_ticks = 30 }, segments = { { x_m = 11, y_m = -8 } } }) })
    -- 基础直径 1 m，体型 2 阶为 120%，巨大化再加 100 个百分点，蛇体直径 2.2 m；金钟罩 1.8 倍为 3.96 m。
    local d, sd = 2.2, 3.96
    for _, kind in ipairs({ SH, "SnakeSegment" }) do
      fields(fs:find_active(kind).descriptor, { scale_x_m = near(d), scale_y_m = near(d), scale_z_m = near(d),
        radius_m = near(d / 2), height_m = near(d / 2) })
    end
    fields(fs:find_active(GB).descriptor, { snake_diameter_m = near(d), scale_x_m = near(sd), scale_y_m = near(sd),
      scale_z_m = near(sd), radius_m = near(sd / 2) })

    for _, c in ipairs({ { GB, SH, false }, { SH, GB, true } }) do
      local f = FakeVisualFactory.new()
      local create = f.create

      function f:create(desc)
        if desc.kind == c[1] then error("simulated_render_failure") end
        return create(self, desc)
      end

      local eav = ArenaViewApi.ArenaView.new({ local_account_id = "acc-1", factory = f })
      assert.is_true(eav:receive_message(make_snap(1, 60, { make_snake("acc-1", BELL_T) })))
      local view = eav:advance(DT)
      assert.is_true(view.camera.has_target)
      assert.are.equal(0, #f:active_records(c[1]))
      assert.is_not_nil(f:find_active(c[2]))
      if c[3] then assert.are.equal(12, eav:view().camera.x_m) end
    end

    local dav, df, dsnap = new_av()
    dsnap(1, 60, { make_snake("acc-1", 0, 7), make_snake("acc-2", 0, 8), make_snake("acc-3", 0, 9) })
    assert_destroy_retry(function() return dav:dispose() end, df:active_records(SH))
    assert.are.equal(0, df.active_count)
  end)

  it("双流视觉时钟与水位对账：事件不阻旧快照、不倒退瞬态且未确认不回收", function()
    local av1, f1, snap1, ev1 = new_av()
    snap1(1, 60, { make_snake("acc-1", BELL_T, 7) })
    local old_shield, head = f1:find_active(GB), f1:find_active(SH)
    local updates = head.update_count
    local ok, err = av1:receive_message(make_snap(1, 62, { make_snake("acc-1", 0, 7) }))
    assert.is_true(ok == false and err == "stale_snapshot"
      and not old_shield.destroyed and head.update_count == updates)
    ev1(3, { cast_ev(64, 7, PSK.INK_BOMB) })
    assert.is_true(f1:find_active(IW) ~= nil and head.update_count == updates)
    snap1(2, 63, { make_snake("acc-2", 0, 8) })
    assert.is_true(old_shield.destroyed and f1:find_active(SH).descriptor.entity_id == 8
      and f1:find_active(IW) ~= nil and av1:view().latest_tick == 63)

    local av2, f2, snap2, ev2 = new_av()
    snap2(1, 50, nil, nil, { placed = { { entity_id = 90, kind = Protocol.PLACED_KINDS.AUTO_TURRET, owner_id = 7,
      color_index = 8, x_m = 2, y_m = 3, radius_m = 10, remaining_ticks = 900, activation_ticks = 0,
      cooldown_ticks = 8 } } })
    ev2(2, { { event_type = EV.SKILL_HIT, tick = 51, entity_id = 90, victim_id = 3, skill = PSK.AUTO_TURRET,
      x_m = 5, y_m = 3, score_delta = -10 } })
    ev2(3, { cast_ev(55, 7, PSK.INK_BOMB) })
    local attack, exp_atk = f2:find_active("AutoTurretAttack"), { remaining_ticks = 2, progress = near(5 / 6) }
    -- 0.2 s × 30 tick/s = 6 tick；从 tick 51 到视觉 tick 55 已过 4 tick，剩余 2 tick。
    fields(attack.descriptor, exp_atk)
    snap2(4, 53)
    fields(attack.descriptor, exp_atk)
    assert.are.equal(53, av2:view().latest_tick)

    local av3, f3, snap3, ev3 = new_av()
    snap3(1, 50)
    ev3(2, { cast_ev(54, 7, PSK.FIRE_RING), cast_ev(54, 8, PSK.SCALPEL) })
    ev3(3, { cast_ev(55, 8, PSK.INK_BOMB) })
    local ring, slash = f3:find_active(FR), f3:find_active(SS)
    assert.is_true(not ring.destroyed and slash.descriptor.length_m == 10)
    snap3(4, 53, { make_snake("acc-1", BELL_T, 7) }, {})
    assert.is_true(av3:view().latest_tick == 53 and not ring.destroyed and ring.active and f3:find_active(FR) == ring
      and not slash.destroyed and slash.active and f3:find_active(SS) == slash and slash.descriptor.length_m == 10
      and #f3:active_records(IW) == 1)
    fields(f3:find_active(GB).descriptor, { entity_id = 7, remaining_ticks = BELL_T })
    snap3(5, 56)
    assert.is_true(ring.destroyed and slash.destroyed and #f3:active_records(FR) == 0 and #f3:active_records(SS) == 0)

    local _, f4, snap4, ev4 = new_av()
    local EK = Protocol.EFFECT_KINDS
    ev4(1, { cast_ev(60, 7, PSK.FIRE_RING), cast_ev(60, 8, PSK.SCALPEL) })
    local r4, s4 = f4:find_active(FR), f4:find_active(SS)
    local fire_e = { entity_id = 70, kind = EK.FIRE_RING, owner_id = 7, x_m = 5, y_m = 6, radius_m = 5,
      remaining_ticks = RING_T }
    snap4(2, 60, nil, { fire_e, { entity_id = 80, kind = EK.SCALPEL_SLASH, owner_id = 8, x_m = 1, y_m = 2,
      heading_rad = 0, length_m = 10, width_m = 2, remaining_ticks = SLASH_T } })
    assert.is_true(f4:find_active(FR) == r4 and f4:find_active(SS) == s4
      and r4.descriptor.entity_id == 70 and s4.descriptor.entity_id == 80)
    fire_e.remaining_ticks = RING_T - 2
    snap4(3, 62, nil, { fire_e })
    assert.is_true(s4.destroyed and not r4.destroyed and r4.descriptor.remaining_ticks == RING_T - 2)
    snap4(4, 64)
    assert.is_true(r4.destroyed and #f4:active_records(FR) == 0)
  end)
end)

describe("client ArenaView 宿主集成", function()
  local fake, restore_world

  local function teardown()
    if restore_world ~= nil then restore_world() end
    BS.dispose()
    if fake ~= nil then fake:uninstall() end
    restore_world, fake = nil, nil
  end

  local function boot_host()
    teardown()
    fake = FakeHost.new()
    fake:install()
  end

  before_each(boot_host)

  after_each(teardown)

  it("World 后就绪自动补挂一次，宿主通道免重复校验而纯入口保留校验", function()
    local pw, pv3, pc3, pcf = _G.World, _G.Vector3, _G.Color3, _G.CFrame
    _G.World, _G.Vector3, _G.Color3, _G.CFrame = nil, nil, nil, nil
    assert.is_true(BS.init({ local_account_id = "acc-1", auto_mount = true }))
    fire_msg(fake, CH.SNAPSHOT, make_snap(1, 60, nil, nil, { pickups = { ArenaHelpers.food5_pickup() } }))
    local world, restore_fw = FakeWorld.install(fake)
    restore_world = function()
      restore_fw()
      _G.World, _G.Vector3, _G.Color3, _G.CFrame = pw, pv3, pc3, pcf
    end
    for _ = 1, 4 do fake:advance_frame(DT) end
    local c1, att = #world.created, BS.attach_visual_factory()
    assert.is_true(c1 == 1 and att and #world.created == 1)
    boot_host()

    local av, validations, orig = ArenaViewApi.ArenaView.new(), 0, Protocol.validate_message
    Protocol.validate_message = function(msg)
      if type(msg) == "table" and msg.type == MT.SNAPSHOT then validations = validations + 1 end
      return orig(msg)
    end
    local ok, err = pcall(function()
      assert.is_true(av:receive_message(make_snap(1, 60)))
      assert.is_true(validations > 0)
      assert.is_true(BS.init({ local_account_id = "acc-1" }))
      validations = 0
      fire_msg(fake, CH.SNAPSHOT, make_snap(2, 61))
      assert.is_true(validations == 0 and BS.view().latest_tick == 61)
    end)
    Protocol.validate_message = orig
    assert.is_true(ok, err)
  end)

  it("延迟挂接同一工厂驱动两流公开只读视图，发令不乐观改写且销毁重试幂等", function()
    assert.is_true(BS.init({ local_account_id = "acc-1" }))
    local tok = Kernel.AccountToken.encode("acc-1")
    local wire = assert(Protocol.encode(make_snap(1, 60, { make_snake(tok, BELL_T) }, nil, {
      local_player = { entity_id = 7, account_id = tok, gold_beans = 100, paradise_coins = 50,
        lifetime_revive_count = 0, session_revive_count = 1,
        upgrades = { SNAKE_BODY = 1, SPEED = 0, SIZE = 0, MAGNET = 0, REVIVE_TIME_CARD = 0 },
        revive = { death_x_m = 12, death_y_m = -8, remaining_ticks = 120, total_ticks = 240,
          available_modes = { Protocol.REVIVE_MODES.FREE, Protocol.REVIVE_MODES.KEEP_REVIVE } } },
    })))
    for _, p in ipairs({ wire, assert(wire:gsub('"version":3', '"version":2', 1)), "not-json" }) do
      fake:remote(CH.SNAPSHOT):FireAllClients(p)
    end
    local factory, bad_ok, bad_err = FakeVisualFactory.new(), BS.attach_visual_factory({ factory = 42 })
    assert.is_true(BS.view().latest_tick == 60 and bad_ok == nil and bad_err == "invalid_visual_factory")
    assert.is_true(BS.attach_visual_factory(factory))
    assert.is_true(BS.attach_visual_factory({ factory = factory }))
    local head, shield = factory:find_active(SH), factory:find_active(GB)
    local view, input, outbound = assert(BS.view()), assert(BS.input()), {}
    assert.is_true(factory.create_count == 2 and view.local_entity_id == 7 and view.camera.has_target)
    assert.has_error(function() view.latest_tick = 99 end)
    fake:remote(CH.COMMAND).OnServerEvent:Connect(function(_, p)
      outbound[#outbound + 1] = assert(Protocol.decode(p))
    end)
    for i, c in ipairs({
      { "set_direction", 1, 0, { type = MT.DIRECTION_INPUT, direction_x = 1, direction_y = 0 } },
      { "choose_revive", "keep_revive", nil, { type = MT.CHOOSE_REVIVE, mode = "keep_revive" } },
      { "purchase_request", "SNAKE_BODY", nil, { type = MT.PURCHASE_REQUEST, product = "SNAKE_BODY" } },
    }) do
      assert.is_true(input[c[1]](input, c[2], c[3]))
      fields(outbound[i], c[4])
    end
    -- 指令发出后未收到新快照或回执前，权威倒计时、余额与永久等级不得被本地乐观改写。
    fields(view, { latest_tick = 60, revive_waiting = ArenaHelpers.NIL })
    fields(view.local_player, { gold_beans = 100, paradise_coins = 50 })
    fields(view.local_player.revive, { death_x_m = 12, death_y_m = -8, remaining_ticks = 120 })
    assert.is_true(#outbound == 3 and view.snakes[1].score == 10 and view.local_player.upgrades.SNAKE_BODY == 1)
    assert.is_true(BS.dispose())
    assert.is_true(BS.view() == nil and BS.input() == nil and fake.run_service.FrameUpdate:listener_count() == 0)
    fake.run_service.FrameUpdate:Fire(DT)
    assert.is_true(BS.view() == nil and BS.input() == nil and factory.active_count == 0
      and head.destroyed and shield.destroyed)

    assert.is_true(BS.init({ local_account_id = "acc-1" }))
    local f_retry = FakeVisualFactory.new()
    assert.is_true(BS.attach_visual_factory(f_retry))
    fire_msg(fake, CH.SNAPSHOT, make_snap(1, 60, {
      make_snake("acc-1", 0, 7), make_snake("acc-2", 0, 8), make_snake("acc-3", 0, 9),
    }))
    assert_destroy_retry(BS.dispose, f_retry:active_records(SH), function() assert.is_nil(BS.view()) end)

    local world
    world, restore_world = FakeWorld.install(fake)
    local in_ok, at_ok = BS.init({ local_account_id = "acc-1" }), BS.attach_visual_factory()
    assert.is_true(in_ok and at_ok)
    fire_msg(fake, CH.SNAPSHOT, make_snap(1, 60, { make_snake("acc-1", 0, 7) }))
    fire_msg(fake, CH.EVENT, make_ev(2, { cast_ev(60, 7, PSK.SCALPEL) }))
    assert.are.equal(6, #world.created)
    -- world.created[2..6] 是同一个 ScalpelSlash trail 复合句柄的 5 个子单位。
    local f_ent, f_err, f_false = world.created[1], world.created[3], world.created[6]
    local fail_set, attempts = { [f_ent] = true, [f_err] = true, [f_false] = true }, {}
    for _, u in ipairs(world.created) do
      attempts[u] = 0
      local orig = u.Destroy
      u.Destroy = function(self)
        attempts[self] = attempts[self] + 1
        if fail_set[self] and attempts[self] == 1 then
          if self == f_ent or self == f_err then error("simulated_world_destroy_failure") end
          return false
        end
        return orig(self)
      end
    end
    local ok, err = BS.dispose()
    assert.is_true(ok == false and err == "render_dispose_failed" and BS.view() == nil
      and BS.input() == nil and world.destroy_count == 3)
    for _, u in ipairs(world.created) do assert.is_true(u.destroyed == (not fail_set[u]) and attempts[u] == 1) end
    assert.is_true(BS.dispose())
    assert.are.equal(6, world.destroy_count)
    for _, u in ipairs(world.created) do
      assert.is_true(u.destroyed and attempts[u] == (fail_set[u] and 2 or 1))
    end
    assert.is_true(BS.dispose())
    for _, u in ipairs({ f_ent, f_err, f_false }) do assert.are.equal(2, attempts[u]) end
  end)
end)
