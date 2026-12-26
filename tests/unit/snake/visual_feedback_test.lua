local ArenaViewApi = require("client.arena_view.api")
local ClientApp = require("client.gate.api")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local FakeHost = require("tests.support.fake_host")
local FakeVisualFactory = require("tests.support.fake_visual_factory")
local ArenaHelpers = require("tests.support.arena_test_helpers")
local FakeWorld = require("tests.support.fake_world")

local CH, MT, EV, BS = Protocol.CHANNELS, Protocol.MESSAGE_TYPES, Protocol.EVENT_TYPES, ClientApp.Bootstrap
local PSK, PK, PLK, PRK, EK =
  Protocol.SKILLS, Protocol.PICKUP_KINDS, Protocol.PLACED_KINDS, Protocol.PROJECTILE_KINDS, Protocol.EFFECT_KINDS
local fields, near, NIL, CFG = ArenaHelpers.assert_fields, ArenaHelpers.near, ArenaHelpers.NIL, ArenaViewApi.Config
local APPEARANCE_FIELDS = {
  "appearance_key", "shape", "model_id", "mesh_id", "fallback_mesh_id", "using_fallback", "effect_id", "audio_id",
  "icon_id", "color", "alpha", "tint_color", "material_key", "skin_mode", "diameter_m", "center_height_m", "ground_m",
}
local SKILL_COLORS = {
  { "InkBomb", { r = 35, g = 35, b = 48 } }, { "Scalpel", { r = 220, g = 244, b = 255 } },
  { "GoldenBell", { r = 255, g = 205, b = 76 } }, { "Vacuum", { r = 105, g = 210, b = 255 } },
  { "SpeedBoots", { r = 58, g = 154, b = 255 } }, { "Giantize", { r = 80, g = 200, b = 120 } },
}

local function merge(base, extra)
  for k, v in pairs(extra or {}) do base[k] = v end
  return base
end

local function make_snap(seq, tick, extra)
  return ArenaHelpers.make_snapshot(merge({ seq = seq, tick = tick }, extra))
end

local function make_snake(id, x, y, color, bell, prot, extra)
  return ArenaHelpers.make_snake(merge({
    entity_id = id, account_id = "acc-" .. id, color_index = color, x_m = x, y_m = y, score = 20,
    segments = { { x_m = x - 1, y_m = y } }, buffs = { golden_bell_ticks = bell or 0, protection_ticks = prot or 0 },
  }, extra))
end

local function pickup(id, kind, x, y, pool)
  return { entity_id = id, pickup_kind = kind, x_m = x, y_m = y, pool = pool or Protocol.PICKUP_POOLS.NATURAL }
end

local function placed_of(id, kind, x, y, rem, extra)
  local p = { entity_id = id, kind = kind, owner_id = 7, color_index = 8, x_m = x, y_m = y, radius_m = 10,
    remaining_ticks = rem or 900, activation_ticks = 0 }
  if kind == PLK.AUTO_TURRET then p.cooldown_ticks = 8 end
  return merge(p, extra)
end

local function mine(x, y)
  local m = ArenaHelpers.disguise_mine()
  if x ~= nil then m.x_m, m.y_m = x, y end
  return m
end

local function ink_proj(x, y, rem, ty)
  return { entity_id = 99, kind = PRK.INK_BOMB, owner_id = 7, x_m = x, y_m = y, target_x_m = 20, target_y_m = ty or 0,
    radius_m = 5, remaining_ticks = rem }
end

local function ev_of(tick, eid, skill, extra, etype)
  local e = { event_type = etype or EV.SKILL_CAST, tick = tick, entity_id = eid, skill = skill, x_m = 0, y_m = 0 }
  if etype == nil or etype == EV.SKILL_CAST or etype == EV.SPAWN then e.heading_rad = 0 end
  return merge(e, extra)
end

local function desc_unit(extra)
  return merge({ id = 1, shape = "sphere", mesh_id = CFG.MODELS.SpeedPickup, fallback_mesh_id = CFG.SHAPES.sphere.mesh,
    using_fallback = false, tint_color = true, color = { r = 58, g = 154, b = 255 }, alpha = 1, diameter_m = 1,
    x_m = 0, y_m = 0, height_m = 0.5 }, extra)
end

local function recv(av, msg)
  local ok, err = av:receive_message(msg)
  if msg.type == MT.SNAPSHOT then assert.is_true(ok, err) end
  if msg.type ~= MT.SNAPSHOT then assert.is_true(ok == false and err == nil) end
end

local function new_vf(config, f_opts)
  local f = FakeVisualFactory.new(f_opts)
  local av = ArenaViewApi.ArenaView.new({ config = config, factory = f })
  return av, f,
    function(seq, tick, extra) recv(av, make_snap(seq, tick, extra)) end,
    function(seq, list) recv(av, assert(Protocol.new_message(MT.EVENT, seq, { events = list }))) end
end

local function check_desc(f, kind, exp, cnt)
  local rec = assert(f:find_active(kind), "缺少视觉对象: " .. kind)
  fields(rec.descriptor, exp, kind)
  if cnt ~= nil then assert.are.equal(cnt, f.active_count, kind) end
  return rec
end

local function check_u(u, f_exp, sc, sz, py)
  if f_exp ~= nil then fields(u, f_exp) end
  if sc ~= nil then fields(u.Scale, { x = near(sc[1], sc[4]), y = near(sc[2], sc[4]), z = near(sc[3], sc[4]) }) end
  if sz ~= nil then fields(u.Size, { x = near(sz[1], sz[4]), y = near(sz[2], sz[4]), z = near(sz[3], sz[4]) }) end
  if py ~= nil then assert.is_near(py[1], u.Position.y, py[2] or 1e-6) end
end

describe("client 视觉反馈配置、外观映射与生命周期", function()
  it("12 色唯一、MESH_SPECS 全量登记、资产映射/回退与基础世界实体占位", function()
    local palette, seen = CFG.PALETTE, {}
    assert.are.equal(12, #palette)
    for i = 1, 12 do
      local c = palette[i].rgb
      local k = c.r .. "," .. c.g .. "," .. c.b
      assert.is_true(palette[i].index == i and c.r >= 0 and c.r <= 255 and c.g >= 0 and c.g <= 255
        and c.b >= 0 and c.b <= 255 and seen[k] == nil, "RGB 无效或重复: " .. k)
      seen[k] = true
    end
    for _, src in ipairs({ CFG.SHAPES, CFG.MODELS }) do
      for k, v in pairs(src) do
        local spec = assert(CFG.MESH_SPECS[type(v) == "table" and v.mesh or v], "缺少 MESH_SPECS: " .. tostring(k))
        assert.is_true(spec.size.x > 0 and spec.size.y > 0 and spec.size.z > 0
          and (spec.pivot == "center" or spec.pivot == "bottom") and type(spec.skin) == "string" and spec.skin ~= ""
          and spec.tint1.r >= 0 and spec.tint1.g >= 0 and spec.tint1.b >= 0)
      end
    end
    local _, f1, snap1 = new_vf({
      models = { Food5 = "custom://model/food5" }, effects = { Food5 = "custom://effect/food5" },
      audio = { Food5 = "custom://audio/food5" }, icons = { Food5 = "custom://image/food5" },
    })
    snap1(1, 70, { placed = { mine() } })
    check_desc(f1, "DisguiseMine", {
      model_id = "custom://model/food5", mesh_id = "custom://model/food5", effect_id = "custom://effect/food5",
      audio_id = "custom://audio/food5", icon_id = "custom://image/food5", using_fallback = false,
    })
    local _, f2, snap2 = new_vf({ models = { Food5 = "" }, effects = {}, audio = {}, icons = {} })
    snap2(1, 70, { pickups = { ArenaHelpers.food5_pickup() } })
    check_desc(f2, "Pickup", {
      using_fallback = true, model_id = NIL, effect_id = NIL, audio_id = NIL,
      mesh_id = CFG.SHAPES.sphere.mesh, fallback_mesh_id = CFG.SHAPES.sphere.mesh, icon_id = CFG.FALLBACK_ICON,
    })
    local _, f3, snap3 = new_vf()
    snap3(1, 60, { snakes = { make_snake(7, 4, 5, 8, 0, 0, { held_skill = PSK.INK_BOMB }) },
      pickups = { pickup(9, PK.FOOD1, 1, 2) } })
    assert.are.equal(4, f3.active_count)
    for _, s in ipairs({
      { "SnakeHead", { entity_id = 7, x_m = 4, y_m = 5, color = { r = 67, g = 97, b = 238 } } },
      { "SnakeSegment", { segment_index = 1, x_m = 3, alpha = 0.42 } },
      { "HeldSkill", { appearance_key = PSK.INK_BOMB, height_m = 2.0 } },
      { "Pickup", { appearance_key = PK.FOOD1, diameter_m = 0.7, height_m = 0.35 } },
    }) do check_desc(f3, s[1], s[2]) end
    snap3(2, 63)
    fields(f3, { active_count = 0, destroy_count = 4 })
  end)

  it("六大技能生命周期与伪装地雷外观一致", function()
    local _, f, snap, ev = new_vf()
    ev(1, { ev_of(10, 7, PSK.INK_BOMB, { target_x_m = 20, target_y_m = 0, radius_m = 5, duration_ticks = 18 }) })
    local warn = check_desc(f, "InkBombWarning", { phase = "flight", x_m = 20, radius_m = 5 }, 2)
    check_desc(f, "InkBombProjectile", { x_m = 0 })
    snap(2, 11, { projectiles = { ink_proj(10, 0, 9) } })
    local proj = check_desc(f, "InkBombProjectile", { x_m = 10, remaining_ticks = 9, entity_id = 99 }, 2)
    snap(3, 12)
    assert.is_true(not warn.active and f.records[warn.id].destroyed and f.records[proj.id].destroyed)
    local boom = check_desc(f, "InkBombExplosion", { phase = "explosion", x_m = 20, radius_m = 5,
      remaining_ticks = CFG.TIMING.InkBombExplosionTicks })
    snap(4, 17)
    assert.is_true(f.records[boom.id].active and f.records[boom.id].descriptor.remaining_ticks == 1)
    snap(5, 18)
    assert.is_true(f.active_count == 0 and f.records[boom.id].destroyed)

    _, f, snap, ev = new_vf()
    ev(1, { ev_of(20, 7, PSK.MUD_SWAMP, { target_x_m = 10, target_y_m = 0, radius_m = 10, duration_ticks = 900 }) })
    check_desc(f, "MudSwampLanding", { phase = "landing", x_m = 10, radius_m = 10,
      audio_id = "official://audio/10739" })
    local mud = placed_of(50, PLK.MUD_SWAMP, 10, 0, 900, { color_index = 1, activation_ticks = 12 })
    snap(2, 21, { placed = { mud } })
    local land = check_desc(f, "MudSwampLanding", { entity_id = 50, activation_ticks = 12 })
    mud.remaining_ticks, mud.activation_ticks = 888, 0
    snap(3, 33, { placed = { mud } })
    assert.is_true(f.records[land.id].destroyed)
    local pool = check_desc(f, "MudSwampPool", { phase = "active", entity_id = 50, remaining_ticks = 888 })
    ev(4, { ev_of(34, 50, PSK.MUD_SWAMP, { x_m = 10, y_m = 0 }, EV.SKILL_EXPIRE) })
    assert.is_true(f.active_count == 0 and f.records[pool.id].destroyed)

    _, f, snap, ev = new_vf()
    ev(1, { ev_of(30, 7, PSK.FIRE_RING, { x_m = 5, y_m = 6, radius_m = 5, duration_ticks = 9 }) })
    assert.is_true(check_desc(f, "FireRing", { phase = "expanding" }).descriptor.progress > 0)
    local eff = { entity_id = 70, kind = EK.FIRE_RING, owner_id = 7, x_m = 5, y_m = 6, radius_m = 5,
      remaining_ticks = 9 }
    snap(2, 30, { effects = { eff } })
    local r1 = check_desc(f, "FireRing", { entity_id = 70 }).descriptor.current_radius_m
    eff.remaining_ticks = 5
    snap(3, 34, { effects = { eff } })
    local ring = check_desc(f, "FireRing", { total_ticks = 9 })
    assert.is_true(ring.descriptor.current_radius_m > r1)
    snap(4, 39)
    assert.is_true(f.active_count == 0 and f.records[ring.id].destroyed)

    _, f, snap, ev = new_vf()
    ev(1, { ev_of(40, 7, PSK.SCALPEL, { x_m = 1, y_m = 2, heading_rad = math.pi / 2, length_m = 10, width_m = 2,
      duration_ticks = 9 }) })
    check_desc(f, "ScalpelSlash", { shape = "trail", x_m = near(1), y_m = near(7), length_m = 10, width_m = 2,
      origin_x_m = 1, origin_y_m = 2, target_x_m = near(1), target_y_m = near(12) })
    snap(2, 40, { effects = { { entity_id = 80, kind = EK.SCALPEL_SLASH, owner_id = 7, x_m = 1, y_m = 2,
      heading_rad = math.pi / 2, length_m = 10, width_m = 2, remaining_ticks = 9 } } })
    local slash = check_desc(f, "ScalpelSlash", { entity_id = 80, x_m = near(1), y_m = near(7),
      target_x_m = near(1), target_y_m = near(12) })
    snap(3, 49)
    assert.is_true(f.active_count == 0 and f.records[slash.id].destroyed)

    _, f, snap, ev = new_vf()
    ev(1, {
      ev_of(50, 7, PSK.AUTO_TURRET, { x_m = 2, y_m = 3, target_x_m = 2, target_y_m = 3, radius_m = 10,
        duration_ticks = 900 }),
      ev_of(50, 90, PSK.AUTO_TURRET, { victim_id = 3, x_m = 5, y_m = 3, score_delta = -10 }, EV.SKILL_HIT),
    })
    assert.is_not_nil(f:find_active("AutoTurret"))
    snap(2, 50, { placed = { placed_of(90, PLK.AUTO_TURRET, 2, 3, 900) } })
    local t = check_desc(f, "AutoTurret", { entity_id = 90, color_index = 8, color = CFG.PALETTE[8].rgb })
    local atk = check_desc(f, "AutoTurretAttack", { phase = "attacking", origin_x_m = 2, target_x_m = 5, length_m = 3,
      audio_id = "official://audio/5128" })
    snap(3, 55, { placed = { placed_of(90, PLK.AUTO_TURRET, 2, 3, 895, { color_index = 12, cooldown_ticks = 3 }) } })
    assert.is_true(f.records[atk.id].active and f.records[atk.id].descriptor.remaining_ticks == 1)
    assert.are.same(CFG.PALETTE[12].rgb, f:find_active("AutoTurret").descriptor.color)
    snap(4, 56, { placed = { placed_of(90, PLK.AUTO_TURRET, 2, 3, 894, { color_index = 12, cooldown_ticks = 2 }) } })
    assert.is_true(f.records[atk.id].destroyed and f.active_count == 1)
    ev(5, { ev_of(57, 90, PSK.AUTO_TURRET, { x_m = 2, y_m = 3 }, EV.SKILL_EXPIRE) })
    assert.is_true(f.active_count == 0 and f.records[t.id].destroyed)

    _, f, snap, ev = new_vf()
    ev(1, {
      ev_of(59, 7, PSK.GOLDEN_BELL, { x_m = 4, y_m = 5, duration_ticks = 300 }),
      ev_of(60, 7, nil, { kind = Protocol.ENTITY_KINDS.PLAYER, color_index = 8, x_m = 4, y_m = 5,
        protection_ticks = 90 }, EV.SPAWN),
    })
    local gold = check_desc(f, "GoldenBellShield", { entity_id = 7 })
    local prot = check_desc(f, "SpawnProtectionShield", { entity_id = 7 })
    assert.are_not.same(gold.descriptor.color, prot.descriptor.color)
    snap(2, 60, { snakes = { make_snake(7, 4, 5, 8, 300, 90) } })
    assert.are.equal(4, f.active_count)
    snap(3, 61, { snakes = { make_snake(7, 4, 5, 8, 0, 80) } })
    assert.is_true(gold.destroyed and f.active_count == 3)
    check_desc(f, "SpawnProtectionShield", { remaining_ticks = 80 })
    snap(4, 62, { snakes = { make_snake(7, 4, 5, 8, 0, 0) } })
    assert.is_true(f.active_count == 2 and prot.destroyed)

    local _, fm, msnap = new_vf()
    local _, ff, fsnap = new_vf()
    fsnap(1, 70, { pickups = { ArenaHelpers.food5_pickup() } })
    local food5 = ff:find_active("Pickup").descriptor
    msnap(1, 70, { placed = { mine() } })
    local m = check_desc(fm, "DisguiseMine", { appearance_key = "Food5", disguised_as = "Food5", shape = "sphere",
      diameter_m = 1.8, scale_x_m = food5.diameter_m, height_m = food5.center_height_m })
    for _, k in ipairs(APPEARANCE_FIELDS) do assert.are.same(food5[k], m.descriptor[k], k) end
    msnap(2, 71)
    assert.is_true(fm.active_count == 0 and fm.records[m.id].destroyed)
  end)

  it("双渲染流同 ID 描述符隔离回收与 R1地雷头顶 跨快照复用", function()
    local av1, f1, snap1 = new_vf(nil, { assert_read_only = true })
    snap1(1, 60, { snakes = { make_snake(7, 4, 5, 8, 300, 0, { segments = {} }) } })
    local head, shield = f1:find_active("SnakeHead"), f1:find_active("GoldenBellShield")
    local su, sro = shield.update_count, shield.read_only_update_count
    assert.is_true(head ~= shield and f1.active_count == 2 and head.id == shield.id)
    snap1(2, 61, { snakes = { make_snake(7, 4, 5, 8, 299, 0, { segments = {} }) } })
    assert.is_true(shield.update_count > su and shield.read_only_update_count > sro)
    snap1(3, 63, { snakes = { make_snake(7, 6, 5, 8, 0, 0, { segments = {} }) } })
    av1:advance(Protocol.SNAPSHOT.INTERVAL_TICKS / Kernel.Config.TICK_RATE)
    assert.is_true(f1.active_count == 1 and shield.destroyed and not head.destroyed and head.active
      and head.descriptor.x_m == 6 and head.read_only_update_count > 0)

    local _, f2, snap2 = new_vf()
    local mine_p = mine(10, 12)
    snap2(1, 70, { snakes = { make_snake(7, 4, 5, 8, 0, 0, { segments = {} }) }, placed = { mine_p } })
    local head2, m = f2:find_active("SnakeHead"), f2:find_active("DisguiseMine")
    assert.are.equal(head2.id, m.id)
    snap2(2, 73, { placed = { mine_p } })
    assert.is_true(f2.active_count == 1 and head2.destroyed and not m.destroyed and m.active)
    snap2(3, 76)
    assert.is_true(f2.active_count == 0 and f2.destroy_count == 2 and m.destroyed)

    local av3, f3, snap3 = new_vf()
    local mine_sk = assert(PSK.DISGUISE_MINE)
    snap3(1, 70, { snakes = { make_snake(7, 4, 5, 3, 0, 0, { segments = {}, held_skill = mine_sk }) } })
    local held = check_desc(f3, "HeldSkill", { skill = mine_sk })
    local held_id, created_1 = held.id, f3.create_count
    for i = 2, 5 do
      snap3(i, 70 + i, { snakes = { make_snake(7, 4, 5, 3, 0, 0, { segments = {}, held_skill = mine_sk }) } })
      av3:advance(Protocol.SNAPSHOT.INTERVAL_TICKS / Kernel.Config.TICK_RATE)
      assert.is_true(held.active and not held.destroyed
        and f3:find_active("HeldSkill").id == held_id and f3.create_count == created_1)
    end
    snap3(6, 80, { snakes = { make_snake(7, 4, 5, 3, 0, 0, { segments = {}, held_skill = PSK.GOLDEN_BELL }) } })
    local bell = check_desc(f3, "HeldSkill", { skill = PSK.GOLDEN_BELL })
    assert.is_true(type(mine_sk) == "string" and held_id ~= bell.id and held.destroyed)
    av3:dispose()
  end)
end)

describe("client.gate Bootstrap 视觉反馈宿主适配", function()
  local fake, restore_world

  local function teardown()
    BS.dispose()
    if restore_world ~= nil then restore_world() end
    if fake ~= nil then fake:uninstall() end
    restore_world, fake = nil, nil
  end

  local function mount_world(init_opts, vf_opts)
    teardown()
    fake = FakeHost.new()
    fake:install()
    local world
    world, restore_world = FakeWorld.install(fake)
    if init_opts ~= false then
      assert.is_true(BS.init(init_opts))
      if vf_opts ~= false then assert.is_true(BS.attach_visual_factory(assert(BS.create_visual_factory(vf_opts)))) end
    end
    return world
  end

  local function mount_fac() return mount_world(false), assert(BS.create_visual_factory({ meters_to_units = 1 })) end

  local function find_u(world, a, b)
    local is_fn = type(a) == "function"
    for _, u in ipairs(world.created) do
      if (is_fn and a(u)) or (not is_fn and u.Position.x == a and u.Position.z == b) then return u end
    end
    return nil
  end

  local function find_head(world, x)
    return assert(find_u(world, function(u)
      return u.mesh_id == CFG.MODELS.SnakeHead and u.Position.x == x and u.rendered_alpha == 1
    end))
  end

  local function step(n, dt)
    for _ = 1, n or 1 do fake.run_service.FrameUpdate:Fire(dt or (1 / 60)) end
  end

  local function fire_snap(seq, tick, f)
    fake:remote(CH.SNAPSHOT):FireAllClients(assert(Protocol.encode(make_snap(seq, tick, f))))
  end

  local function fire_ev(seq, evs)
    fake:remote(CH.EVENT):FireAllClients(
      assert(Protocol.encode(assert(Protocol.new_message(MT.EVENT, seq, { events = evs }))))
    )
  end

  after_each(teardown)

  it("CreateUnit 占位、缺失模型与 SkinId 回退及主回退双失败重试", function()
    local world = mount_world(nil, { meters_to_units = 2 })
    fire_ev(1, { ev_of(10, 7, PSK.INK_BOMB, { target_x_m = 20, target_y_m = 0, radius_m = 5, duration_ticks = 18 }) })
    local w = world.created[1]
    assert.is_true(#world.created == 2 and #w.color_calls == 0)
    check_u(w, { unit_type = "RenderUnit", mesh_id = "official://mesh/59269", Position = { x = 40, y = 0.12, z = 0 },
      rendered_color1 = { r = 255, g = 72, b = 72 }, secondary_slot_writes = 0 }, { 20 / 3, 0.1, 20 / 3 })
    fire_snap(2, 11, { projectiles = { ink_proj(10, 0, 9) } })
    assert.is_true(#world.created == 2 and world.created[2].Position.x == 20 and world.created[2].Position.y == 0.9
      and world.created[2].Position.z == 0)
    fire_snap(3, 12)
    assert.is_true(#world.created == 3 and world.created[1].destroyed and world.created[2].destroyed
      and world.created[3].mesh_id == "official://mesh/90003")
    fire_snap(4, 18)
    assert.is_true(world.created[3].destroyed and world.destroy_count == 3)
    local pw = _G.World
    _G.World = nil
    local unavail, err = BS.create_visual_factory()
    _G.World = pw
    assert.is_true(unavail == nil and err == "visual_unavailable")

    for _, c in ipairs({
      { "fail_meshes", "custom://missing-food5", false },
      { "missing_skin_meshes", "custom://silent-missing-food5", true },
    }) do
      local wm = mount_world(false)
      wm[c[1]][c[2]] = true
      assert.is_true(BS.init({ visual_config = { models = { Food5 = c[2] }, effects = {}, audio = {}, icons = {} } }))
      assert.is_true(BS.attach_visual_factory(assert(BS.create_visual_factory())))
      fire_snap(1, 70, { placed = { mine() } })
      local u = wm.created[1]
      assert.are.equal(1, #wm.created)
      fields(u, { mesh_attempts = { c[2], "official://mesh/54402" }, mesh_id = "official://mesh/54402" })
      if c[3] then
        assert.is_true(u.SkinId ~= "official://skin/0")
        assert.are.same({ r = 180, g = 130, b = 70 }, u.rendered_color1)
      end
    end

    local wr, fac = mount_fac()
    wr.on_read = function(target, key)
      if key == "SkinId" and target.RenderMeshId == CFG.MODELS.SpeedPickup then error("engine SkinId getter failed") end
    end
    local h = assert(fac:create(desc_unit()))
    fields(wr.created[1], { mesh_id = CFG.SHAPES.sphere.mesh, rendered_color1 = { r = 58, g = 154, b = 255 } })
    assert.are_not.equal("official://skin/0", wr.created[1].SkinId)
    h:destroy()

    local w2, fac2 = mount_fac()
    local primary, fallback, d = CFG.MODELS.SpeedPickup, CFG.SHAPES.sphere.mesh, desc_unit()
    w2.missing_skin_meshes[primary], w2.missing_skin_meshes[fallback] = true, true
    local h2, u2 = assert(fac2:create(d)), w2.created[1]
    assert.is_true(u2.SkinId == "official://skin/0" and #u2.mesh_attempts == 2)
    w2.missing_skin_meshes[primary] = nil
    h2:update(d)
    fields(u2, { mesh_id = primary, rendered_color1 = { r = 58, g = 154, b = 255 } })
    assert.is_true(#u2.mesh_attempts == 3 and u2.SkinId ~= "official://skin/0")
    for _ = 1, 2 do h2:update(d) end
    assert.are.equal(3, #u2.mesh_attempts)
    h2:destroy()
  end)

  it("官模包围盒贴地：AutoTurret、食物地雷、三属性球保护壳与 Food5/Food10 缩放", function()
    local world = mount_world()
    fire_snap(1, 70, {
      snakes = { make_snake(7, 0, 0, 3, 0, 60) },
      placed = { placed_of(90, PLK.AUTO_TURRET, 2, 3, 900), mine(30, 30) },
      pickups = {
        pickup(11, PK.FOOD3, 1, 2), pickup(12, PK.FOOD5, 5, 6), pickup(13, PK.FOOD10, 8, 9, Protocol.PICKUP_POOLS.DROP),
        pickup(21, PK.SPEED_PICKUP, 10, 0), pickup(22, PK.SIZE_PICKUP, 14, 0), pickup(23, PK.MAGNET_PICKUP, 18, 0),
      },
    })
    check_u(assert(find_u(world, 2, 3)), {
      mesh_attempts = { "official://mesh/57287" }, SkinId = "official://skin/57287_0",
      Position = { x = 2, y = 0, z = 3 }, default_tint1 = { r = 210, g = 170, b = 123 },
      rendered_color1 = { r = 67, g = 97, b = 238 }, secondary_slot_writes = 0,
    }, { 0.3, 0.3, 0.3 }, { 0.75, 1.2, 1.2, 1e-6 })
    local food5, m = assert(find_u(world, 5, 6)), assert(find_u(world, 30, 30))
    check_u(assert(find_u(world, 1, 2)), {
      mesh_id = "official://mesh/58178", rendered_color1 = { r = 229, g = 119, b = 169 }, secondary_slot_writes = 0,
    }, nil, { 1.2, 1.2 * 3.5 / 10, 1.2, 1e-6 }, { 0, 1e-9 })
    check_u(food5, { mesh_id = "official://mesh/58149" }, { 1.8 / 6.5, 1.8 / 6.5, 1.8 / 6.5 }, nil, { 0, 1e-9 })
    fields(food5.Size, { x = near(1.8, 1e-6), z = near(1.8, 1e-6) })
    check_u(assert(find_u(world, 8, 9)), { mesh_id = "official://mesh/58068" },
      { 1.0 / 1.54, 1.0 / 1.54, 1.0 / 1.54 }, nil, { 0, 1e-9 })
    assert.is_true(math.abs(m.Size.x - 1.8) < 1e-6 and m.Position.y == food5.Position.y)
    fields(m, { mesh_id = food5.mesh_id, Scale = food5.Scale, rendered_color1 = food5.rendered_color1,
      rendered_alpha = food5.rendered_alpha })
    for _, c in ipairs({
      { 10, { r = 58, g = 154, b = 255 } }, { 14, { r = 80, g = 200, b = 120 } }, { 18, { r = 170, g = 120, b = 255 } },
    }) do check_u(assert(find_u(world, c[1], 0)), { rendered_color1 = c[2] }, nil, { 1, 1, 1, 1e-6 }, { 0.5, 1e-6 }) end
    local shield = assert(find_u(world, function(u) return u.Position.x == 0 and u.rendered_alpha < 1 end))
    fields(shield, { rendered_alpha = near(0.2, 1e-6), rendered_color1 = { r = 105, g = 210, b = 255 } })
    assert.is_true(math.abs(shield.Size.x - 1.55) < 1e-6 and math.abs(shield.Position.y - 0.5) < 1e-6)
  end)

  it("六种技能自然槽色/回退着色、自然模型切回 tint1 与单 unit 写抛错容错", function()
    for _, fail_all in ipairs({ false, true }) do
      local world, fac = mount_fac()
      local view, pickups = assert(ArenaViewApi.ArenaView.new({ factory = fac })), {}
      for i, item in ipairs(SKILL_COLORS) do
        pickups[i] = pickup(100 + i, item[1], i * 10, 0)
        if fail_all then world.fail_meshes[CFG.MODELS[item[1]]] = true end
      end
      recv(view, make_snap(1, 10, { pickups = pickups }))
      local exp_w = fail_all and 1 or 0
      for i, item in ipairs(SKILL_COLORS) do
        local u = world.created[i]
        local exp_mesh, exp_col = CFG.MODELS[item[1]], CFG.MESH_SPECS[u.mesh_id].tint1
        if fail_all then exp_mesh, exp_col = CFG.SHAPES.sphere.mesh, item[2] end
        fields(u, { mesh_id = exp_mesh, rendered_color1 = exp_col, model_color1_writes = exp_w }, item[1])
      end
      recv(view, make_snap(2, 13, { pickups = pickups }))
      for i, item in ipairs(SKILL_COLORS) do assert.are.equal(exp_w, world.created[i].model_color1_writes, item[1]) end
      view:dispose()
    end

    local world, fac = mount_fac()
    for i, c in ipairs({
      { { mesh_id = "official://mesh/58178", diameter_m = 1.2, height_m = 0.6 },
        { model_color1_writes = 2, rendered_color1 = { r = 229, g = 119, b = 169 } } },
      { { id = 2, mesh_id = "custom://unregistered-shared-mesh", x_m = 10 },
        { model_color1_writes = 1, rendered_color1 = { r = 58, g = 154, b = 255 } } },
    }) do
      local d = desc_unit(c[1])
      local h, u = assert(fac:create(d)), world.created[i]
      fields(u, { mesh_id = d.mesh_id, model_color1_writes = 1, rendered_color1 = { r = 58, g = 154, b = 255 } })
      h:update(d)
      assert.are.equal(1, u.model_color1_writes)
      d.tint_color, d.color = false, { r = 1, g = 2, b = 3 }
      h:update(d)
      fields(u, c[2])
      h:update(d)
      assert.are.equal(c[2].model_color1_writes, u.model_color1_writes)
      h:destroy()
    end

    local wl, facl = mount_fac()

    local function line_desc(col, a, ox, tx)
      return desc_unit({ shape = "line", color = col, alpha = a, diameter_m = 0.5, length_m = 3,
        origin_x_m = ox, target_x_m = tx })
    end

    local hl = assert(facl:create(line_desc({ r = 10, g = 20, b = 30 }, 0.5, 0, 3)))
    assert.are.equal(3, #wl.created)
    local u1, u2, u3 = wl.created[1], wl.created[2], wl.created[3]
    wl.on_write = function(target, key)
      if target == u1 and (key == "ModelColor1" or key == "ModelAlpha") then error("u1 rejected " .. tostring(key)) end
      if target == u2 and key == "ModelAlpha" then error("u2 rejected alpha") end
    end
    local desc2 = line_desc({ r = 40, g = 50, b = 60 }, 0.8, 5, 8)
    local ok, err = pcall(hl.update, hl, desc2)
    fields(u3, { rendered_color1 = { r = 40, g = 50, b = 60 }, rendered_alpha = 0.8 })
    assert.is_true(ok and math.abs(u3.Position.x - 7.5) < 1e-9 and math.abs(u1.Position.x - 5.5) < 1e-9, tostring(err))
    assert.are.same({ r = 40, g = 50, b = 60 }, u2.rendered_color1)
    local attempts = {}
    wl.on_write = function(_, key) attempts[key] = (attempts[key] or 0) + 1 end
    hl:update(desc2)
    for _, k in ipairs({ "ModelColor1", "ModelAlpha", "Position", "Scale" }) do assert.is_nil(attempts[k], k) end
    hl:destroy()
  end)

  it("双流同 ID 相机同步、单 tick 插值、dispose 幂等与稳态零 Vector3 分配", function()
    local tok7, mine_p = Kernel.AccountToken.encode("acc-7"), mine(10, 12)

    local function s7(bell, prot, segs)
      return make_snake(7, 4, 5, 8, bell, prot, { account_id = tok7, segments = segs })
    end

    local world, snake = mount_world({ local_account_id = "acc-7", auto_mount = true }, false), s7(300, 0, {})
    local settle = math.ceil(Protocol.SNAPSHOT.INTERVAL_TICKS * 2 * (60 / Kernel.Config.TICK_RATE))
    fire_snap(1, 60, { snakes = { snake }, placed = { mine_p } })
    step(1)
    local focus = assert(world.camera.Focus)
    assert.is_true(world.camera.CFrame ~= nil and #world.created == 3 and world.destroy_count == 0)
    fields(focus, { x = near(4), z = near(5) })
    for _, u in ipairs(world.created) do assert.is_false(u.destroyed) end
    local head_u, mine_u = find_head(world, 4), assert(find_u(world, 10, 12))
    local shield_u = assert(find_u(world, function(u)
      return u.Position.x == 4 and u.Position.z == 5 and u.rendered_alpha < 1
    end))
    check_u(head_u, { rendered_color1 = { r = 67, g = 97, b = 238 } }, nil, { 1, 1, 1, 1e-6 }, { 0.5, 1e-6 })
    fields(shield_u, { rendered_color1 = { r = 255, g = 205, b = 76 }, rendered_alpha = near(0.2, 1e-6) })
    assert.is_near(1.8, shield_u.Size.x, 1e-6)
    snake.x_m, snake.y_m, snake.buffs.golden_bell_ticks = 6, 5, 0
    fire_snap(2, 63, { snakes = { snake }, placed = { mine_p } })
    step(settle)
    fields(shield_u, { destroyed = true, destroy_calls = 1 })
    assert.is_true(not head_u.destroyed and not mine_u.destroyed and world.camera.Focus == focus
      and math.abs(head_u.Position.x - 6) < 1e-9)
    fields(focus, { x = near(6), z = near(5) })
    fire_snap(3, 66, { snakes = {}, placed = { mine_p } })
    fields(head_u, { destroyed = true, destroy_calls = 1 })
    assert.is_true(not mine_u.destroyed and world.destroy_count == 2)

    local wi = mount_world({ local_account_id = "acc-1", auto_mount = true }, false)
    local tok1 = Kernel.AccountToken.encode("acc-1")
    fire_snap(1, 10, { snakes = { make_snake(7, 0, 0, 3, 0, 0, { account_id = tok1 }) } })
    fire_snap(2, 12, { snakes = { make_snake(7, 2, 4, 3, 0, 0, { account_id = tok1 }) } })
    local v = assert(BS.view())
    assert.is_true(v.render_tick == 10 and v.snakes[1].x_m == 0 and v.snakes[1].y_m == 0)
    step(1, 1 / 30)
    assert.are.equal(11, v.render_tick)
    for _, t in ipairs({ v.snakes[1], v.camera }) do fields(t, { x_m = near(1), y_m = near(2) }) end
    fields(assert(wi.camera.Focus), { x = near(1), z = near(2) })

    local wd, sd = mount_world({ local_account_id = "acc-7", auto_mount = true }, false), s7(300, 90)
    fire_snap(1, 60, { snakes = { sd }, pickups = { pickup(11, PK.FOOD1, 2, 3) }, placed = { mine_p } })
    step(1)
    assert.is_true(wd.camera.CFrame ~= nil and #wd.created == 6 and wd.destroy_count == 0)
    for _ = 1, 2 do
      local disposed = BS.dispose()
      assert.is_true(disposed and wd.destroy_count == 6)
      for _, u in ipairs(wd.created) do assert.is_true(u.destroyed and u.destroy_calls == 1) end
    end
    fire_snap(2, 63, { snakes = { sd } })
    fire_ev(3, { ev_of(64, 7, PSK.FIRE_RING, { x_m = 4, y_m = 5, radius_m = 5, duration_ticks = 9 }) })
    assert.are.equal(6, #wd.created)

    local ws, ss = mount_world({ local_account_id = "acc-7" }), s7(300, 90)
    fire_snap(1, 60, { snakes = { ss }, projectiles = { ink_proj(4, 5, 9, 5) } })
    step(1)
    local v3_before, cf_before, hu = ws.vector3_calls, ws.cframe_lookalong_calls, find_head(ws, 4)
    local pos_v, scale_v = hu.Position, hu.Scale
    assert.is_true(ws.camera.CFrame ~= nil and v3_before > 0 and cf_before == 1)
    fields(pos_v, { x = near(4), y = near(0.5), z = near(5) })
    ss.x_m, ss.y_m = 6, 5
    fire_snap(2, 63, { snakes = { ss }, projectiles = { ink_proj(6, 5, 6, 5) } })
    assert.are.equal(v3_before, ws.vector3_calls)
    step(10)
    assert.is_true(ws.vector3_calls == v3_before and ws.cframe_lookalong_calls == cf_before + 10
      and hu.Position == pos_v and hu.Scale == scale_v)
    check_u(hu, nil, { 1 / 3, 1 / 3, 1 / 3 })
    fields(hu.Position, { x = near(6), y = near(0.5), z = near(5) })
  end)
end)
