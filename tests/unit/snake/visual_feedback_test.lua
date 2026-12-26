local ArenaViewApi = require("client.arena_view.api")
local ClientApp = require("client.gate.api")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local FakeHost = require("tests.support.fake_host")
local FakeVisualFactory = require("tests.support.fake_visual_factory")
local VisualSnapshots = require("tests.support.visual_snapshots")
local FakeWorld = require("tests.support.fake_world")

local function copy_table(source)
  if type(source) ~= "table" then
    return source
  end
  local copy = {}
  for key, value in pairs(source) do
    if type(value) == "table" then
      copy[key] = copy_table(value)
    else
      copy[key] = value
    end
  end
  return copy
end

local function snapshot_message(seq, tick, fields)
  local payload = {
    tick = tick,
    snakes = {},
    pickups = {},
    placed = {},
    projectiles = {},
    effects = {},
  }
  if fields ~= nil then
    for key, value in pairs(fields) do
      payload[key] = value
    end
  end
  return assert(Protocol.new_message(Protocol.MESSAGE_TYPES.SNAPSHOT, seq, payload))
end

local function event_message(seq, events)
  return assert(Protocol.new_message(Protocol.MESSAGE_TYPES.EVENT, seq, { events = events }))
end

local function snapshot_snake(entity_id, x_m, y_m, color_index, golden_bell_ticks, protection_ticks)
  return {
    entity_id = entity_id,
    kind = Protocol.ENTITY_KINDS.PLAYER,
    account_id = "acc-" .. entity_id,
    color_index = color_index,
    x_m = x_m,
    y_m = y_m,
    heading_rad = 0,
    score = 20,
    segments = { { x_m = x_m - 1, y_m = y_m } },
    attributes = { speed_tier = 0, size_tier = 0, magnet_tier = 0 },
    buffs = {
      speed_boots_ticks = 0,
      giantize_ticks = 0,
      vacuum_ticks = 0,
      golden_bell_ticks = golden_bell_ticks,
      protection_ticks = protection_ticks,
      mud_slowed = false,
    },
    leaving = false,
  }
end

local function new_visual_view(factory, config)
  return ArenaViewApi.ArenaView.new({ config = config, factory = factory })
end

local function receive_visual(arena_view, message)
  local accepted, error_code = arena_view:receive_message(message)
  if message.type == Protocol.MESSAGE_TYPES.SNAPSHOT then
    assert.is_true(accepted, error_code)
  else
    assert.is_false(accepted, error_code)
    assert.is_nil(error_code)
  end
  return accepted, error_code
end

local APPEARANCE_FIELDS = {
  "appearance_key",
  "shape",
  "model_id",
  "mesh_id",
  "fallback_mesh_id",
  "using_fallback",
  "effect_id",
  "audio_id",
  "icon_id",
  "color",
  "alpha",
  "tint_color",
  "material_key",
  "skin_mode",
  "diameter_m",
  "center_height_m",
  "ground_m",
}

local function assert_uniform_scale(descriptor, diameter_m)
  assert.are.equal(diameter_m, descriptor.scale_x_m, descriptor.appearance_key)
  assert.are.equal(diameter_m, descriptor.scale_y_m, descriptor.appearance_key)
  assert.are.equal(diameter_m, descriptor.scale_z_m, descriptor.appearance_key)
end

local function assert_same_appearance(expected, actual)
  for _, field in ipairs(APPEARANCE_FIELDS) do
    assert.are.same(copy_table(expected[field]), copy_table(actual[field]), field)
  end
end

describe("client 视觉反馈配置与外观映射", function()
  it("12 种配色全部存在且 RGB 两两可区分", function()
    local palette = ArenaViewApi.Config.PALETTE
    assert.are.equal(12, #palette)
    local seen = {}
    for index = 1, 12 do
      local entry = palette[index]
      assert.are.equal(index, entry.index)
      local rgb = entry.rgb
      assert.is_true(rgb.r >= 0 and rgb.r <= 255)
      assert.is_true(rgb.g >= 0 and rgb.g <= 255)
      assert.is_true(rgb.b >= 0 and rgb.b <= 255)
      local key = rgb.r .. "," .. rgb.g .. "," .. rgb.b
      assert.is_nil(seen[key], "配色索引不可共享同一 RGB: " .. key)
      seen[key] = true
    end
  end)

  it("所有 SHAPES 与 MODELS 网格均登记实测基础尺寸、默认皮肤与轴心", function()
    local config = ArenaViewApi.Config
    local sources = { config.SHAPES, config.MODELS }
    for _, source in ipairs(sources) do
      for key, value in pairs(source) do
        local mesh = type(value) == "table" and value.mesh or value
        local spec = config.MESH_SPECS[mesh]
        assert.is_not_nil(spec, "缺少 MESH_SPECS: " .. tostring(key) .. " -> " .. tostring(mesh))
        assert.is_true(spec.size.x > 0 and spec.size.y > 0 and spec.size.z > 0)
        assert.is_true(spec.pivot == "center" or spec.pivot == "bottom")
        assert.is_string(spec.skin)
        assert.is_true(spec.skin ~= "")
        assert.is_true(spec.tint1.r >= 0 and spec.tint1.g >= 0 and spec.tint1.b >= 0)
      end
    end
  end)

  it("可配置资产映射读取模型、特效、音效与图标并在缺失时安全回退", function()
    local config = {
      models = { Food5 = "custom://model/food5" },
      effects = { Food5 = "custom://effect/food5" },
      audio = { Food5 = "custom://audio/food5" },
      icons = { Food5 = "custom://image/food5" },
    }
    local factory = FakeVisualFactory.new()
    local arena_view = new_visual_view(factory, config)
    receive_visual(arena_view, snapshot_message(1, 70, {
      placed = {
        VisualSnapshots.disguise_mine(),
      },
    }))
    local resolved = factory:find_active("DisguiseMine").descriptor
    assert.are.equal("custom://model/food5", resolved.model_id)
    assert.are.equal("custom://model/food5", resolved.mesh_id)
    assert.are.equal("custom://effect/food5", resolved.effect_id)
    assert.are.equal("custom://audio/food5", resolved.audio_id)
    assert.are.equal("custom://image/food5", resolved.icon_id)
    assert.is_false(resolved.using_fallback)

    local fallback_factory = FakeVisualFactory.new()
    local fallback_view = new_visual_view(fallback_factory, {
      models = { Food5 = "" },
      effects = {},
      audio = {},
      icons = {},
    })
    receive_visual(fallback_view, snapshot_message(1, 70, {
      pickups = {
        VisualSnapshots.food5_pickup(),
      },
    }))
    local fallback = fallback_factory:find_active("Pickup").descriptor
    assert.is_true(fallback.using_fallback)
    assert.is_nil(fallback.model_id)
    assert.is_nil(fallback.effect_id)
    assert.is_nil(fallback.audio_id)
    assert.are.equal(ArenaViewApi.Config.SHAPES.sphere.mesh, fallback.mesh_id)
    assert.are.equal(ArenaViewApi.Config.SHAPES.sphere.mesh, fallback.fallback_mesh_id)
    assert.are.equal(ArenaViewApi.Config.FALLBACK_ICON, fallback.icon_id)
  end)
end)

describe("client 基础世界实体占位模型", function()
  it("同一镜头下四种食物与默认蛇身节等大，体型成长和巨大化只放大蛇体", function()
    local factory = FakeVisualFactory.new()
    local view = new_visual_view(factory)
    local snake = snapshot_snake(7, 0, 0, 8, 0, 0)
    view:set_local_account_id(snake.account_id)
    local camera = view:view().camera
    local distance_m = camera.distance_m
    local stages = {
      { size_tier = 0, giantize_ticks = 0, diameter_m = 1.0 },
      { size_tier = 5, giantize_ticks = 0, diameter_m = 1.5 },
      { size_tier = 5, giantize_ticks = 30, diameter_m = 2.5 },
    }
    for seq, stage in ipairs(stages) do
      snake.attributes.size_tier = stage.size_tier
      snake.buffs.giantize_ticks = stage.giantize_ticks
      receive_visual(view, snapshot_message(seq, seq * Protocol.SNAPSHOT.INTERVAL_TICKS, {
        snakes = { snake },
        pickups = VisualSnapshots.food_row(),
      }))
      assert.are.equal(7, camera.entity_id)
      assert.are.equal(distance_m, camera.distance_m)
      for _, kind in ipairs({ "SnakeHead", "SnakeSegment" }) do
        assert_uniform_scale(factory:find_active(kind).descriptor, stage.diameter_m)
      end

      local foods = {}
      for _, record in ipairs(factory:active_records("Pickup")) do
        local food = record.descriptor
        foods[food.appearance_key] = food
      end
      for _, kind in ipairs({ "Food1", "Food3", "Food5", "Food10" }) do
        local food = assert(foods[kind], kind)
        assert.are.equal(1.0, food.diameter_m, kind)
        assert_uniform_scale(food, 1.0)
        assert.are.equal(0.5, food.height_m, kind)
        assert.are.equal(0, food.ground_m, kind)
      end
    end
    view:dispose()
  end)

  it("蛇头、蛇节、拾取物与头顶技能输出稳定描述并在消失时销毁", function()
    local factory = FakeVisualFactory.new()
    local arena_view = new_visual_view(factory)
    local snake = snapshot_snake(7, 4, 5, 8, 0, 0)
    snake.held_skill = Protocol.SKILLS.INK_BOMB
    receive_visual(arena_view, snapshot_message(1, 60, {
      snakes = {
        snake,
      },
      pickups = {
        {
          entity_id = 9,
          pickup_kind = Protocol.PICKUP_KINDS.FOOD1,
          x_m = 1,
          y_m = 2,
          pool = Protocol.PICKUP_POOLS.NATURAL,
        },
      },
    }))
    assert.are.equal(4, factory.active_count)

    local head = factory:find_active("SnakeHead")
    assert.are.equal(7, head.descriptor.entity_id)
    assert.are.equal(4, head.descriptor.x_m)
    assert.are.equal(5, head.descriptor.y_m)
    assert.are.same({ r = 67, g = 97, b = 238 }, copy_table(head.descriptor.color))

    local segment = factory:find_active("SnakeSegment")
    assert.are.equal(1, segment.descriptor.segment_index)
    assert.are.equal(3, segment.descriptor.x_m)
    assert.are.equal(0.42, segment.descriptor.alpha)

    local held = factory:find_active("HeldSkill")
    assert.are.equal(Protocol.SKILLS.INK_BOMB, held.descriptor.appearance_key)
    assert.are.equal(2.0, held.descriptor.height_m)

    local pickup = factory:find_active("Pickup")
    assert.are.equal(Protocol.PICKUP_KINDS.FOOD1, pickup.descriptor.appearance_key)
    assert.are.equal(1.0, pickup.descriptor.diameter_m)
    assert.are.equal(0.5, pickup.descriptor.height_m)

    receive_visual(arena_view, snapshot_message(2, 63))
    assert.are.equal(0, factory.active_count)
    assert.are.equal(4, factory.destroy_count)
  end)
end)

describe("client 视觉反馈生命周期", function()
  it("InkBomb 从飞行预警、落点爆炸到结束销毁", function()
    local factory = FakeVisualFactory.new()
    local arena_view = new_visual_view(factory)

    assert.is_false(receive_visual(arena_view, event_message(1, {
      {
        event_type = Protocol.EVENT_TYPES.SKILL_CAST,
        tick = 10,
        entity_id = 7,
        skill = Protocol.SKILLS.INK_BOMB,
        x_m = 0,
        y_m = 0,
        heading_rad = 0,
        target_x_m = 20,
        target_y_m = 0,
        radius_m = 5,
        duration_ticks = 18,
      },
    })))
    assert.are.equal(2, factory.active_count)
    local warning = factory:find_active("InkBombWarning")
    assert.are.equal("flight", warning.descriptor.phase)
    assert.are.equal(20, warning.descriptor.x_m)
    assert.are.equal(5, warning.descriptor.radius_m)
    local projectile = factory:find_active("InkBombProjectile")
    assert.are.equal(0, projectile.descriptor.x_m)

    assert.is_true(receive_visual(arena_view, snapshot_message(2, 11, {
      projectiles = {
        {
          entity_id = 99,
          kind = Protocol.PROJECTILE_KINDS.INK_BOMB,
          owner_id = 7,
          x_m = 10,
          y_m = 0,
          target_x_m = 20,
          target_y_m = 0,
          radius_m = 5,
          remaining_ticks = 9,
        },
      },
    })))
    assert.are.equal(2, factory.active_count)
    projectile = factory:find_active("InkBombProjectile")
    assert.are.equal(10, projectile.descriptor.x_m)
    assert.are.equal(9, projectile.descriptor.remaining_ticks)
    assert.are.equal(99, projectile.descriptor.entity_id)

    assert.is_true(receive_visual(arena_view, snapshot_message(3, 12)))
    assert.is_false(warning.active)
    assert.is_true(factory.records[warning.id].destroyed)
    assert.is_true(factory.records[projectile.id].destroyed)
    local explosion = factory:find_active("InkBombExplosion")
    assert.are.equal("explosion", explosion.descriptor.phase)
    assert.are.equal(20, explosion.descriptor.x_m)
    assert.are.equal(5, explosion.descriptor.radius_m)
    assert.are.equal(
      ArenaViewApi.Config.TIMING.InkBombExplosionTicks,
      explosion.descriptor.remaining_ticks
    )

    assert.is_true(receive_visual(arena_view, snapshot_message(4, 17)))
    assert.is_true(factory.records[explosion.id].active)
    assert.are.equal(1, factory.records[explosion.id].descriptor.remaining_ticks)

    assert.is_true(receive_visual(arena_view, snapshot_message(5, 18)))
    assert.are.equal(0, factory.active_count)
    assert.is_true(factory.records[explosion.id].destroyed)
  end)

  it("MudSwamp 从落点预警、落地生效到到期结束", function()
    local factory = FakeVisualFactory.new()
    local arena_view = new_visual_view(factory)

    assert.is_false(receive_visual(arena_view, event_message(1, {
      {
        event_type = Protocol.EVENT_TYPES.SKILL_CAST,
        tick = 20,
        entity_id = 7,
        skill = Protocol.SKILLS.MUD_SWAMP,
        x_m = 0,
        y_m = 0,
        heading_rad = 0,
        target_x_m = 10,
        target_y_m = 0,
        radius_m = 10,
        duration_ticks = 900,
      },
    })))
    local landing = factory:find_active("MudSwampLanding")
    assert.are.equal("landing", landing.descriptor.phase)
    assert.are.equal(10, landing.descriptor.x_m)
    assert.are.equal(10, landing.descriptor.radius_m)
    assert.are.equal("official://audio/10739", landing.descriptor.audio_id)

    assert.is_true(receive_visual(arena_view, snapshot_message(2, 21, {
      placed = {
        {
          entity_id = 50,
          kind = Protocol.PLACED_KINDS.MUD_SWAMP,
          owner_id = 7,
          color_index = 1,
          x_m = 10,
          y_m = 0,
          radius_m = 10,
          remaining_ticks = 900,
          activation_ticks = 12,
        },
      },
    })))
    landing = factory:find_active("MudSwampLanding")
    assert.are.equal(50, landing.descriptor.entity_id)
    assert.are.equal(12, landing.descriptor.activation_ticks)

    assert.is_true(receive_visual(arena_view, snapshot_message(3, 33, {
      placed = {
        {
          entity_id = 50,
          kind = Protocol.PLACED_KINDS.MUD_SWAMP,
          owner_id = 7,
          color_index = 1,
          x_m = 10,
          y_m = 0,
          radius_m = 10,
          remaining_ticks = 888,
          activation_ticks = 0,
        },
      },
    })))
    assert.is_true(factory.records[landing.id].destroyed)
    local pool = factory:find_active("MudSwampPool")
    assert.are.equal("active", pool.descriptor.phase)
    assert.are.equal(50, pool.descriptor.entity_id)
    assert.are.equal(888, pool.descriptor.remaining_ticks)

    assert.is_false(receive_visual(arena_view, event_message(4, {
      {
        event_type = Protocol.EVENT_TYPES.SKILL_EXPIRE,
        tick = 34,
        entity_id = 50,
        skill = Protocol.SKILLS.MUD_SWAMP,
        x_m = 10,
        y_m = 0,
      },
    })))
    assert.are.equal(0, factory.active_count)
    assert.is_true(factory.records[pool.id].destroyed)
  end)

  it("FireRing 瞬发扩散并随权威特效结束而消失", function()
    local factory = FakeVisualFactory.new()
    local arena_view = new_visual_view(factory)

    assert.is_false(receive_visual(arena_view, event_message(1, {
      {
        event_type = Protocol.EVENT_TYPES.SKILL_CAST,
        tick = 30,
        entity_id = 7,
        skill = Protocol.SKILLS.FIRE_RING,
        x_m = 5,
        y_m = 6,
        heading_rad = 0,
        radius_m = 5,
        duration_ticks = 9,
      },
    })))
    local ring = factory:find_active("FireRing")
    assert.are.equal("expanding", ring.descriptor.phase)
    assert.is_true(ring.descriptor.progress > 0)

    assert.is_true(receive_visual(arena_view, snapshot_message(2, 30, {
      effects = {
        {
          entity_id = 70,
          kind = Protocol.EFFECT_KINDS.FIRE_RING,
          owner_id = 7,
          x_m = 5,
          y_m = 6,
          radius_m = 5,
          remaining_ticks = 9,
        },
      },
    })))
    ring = factory:find_active("FireRing")
    local first_radius = ring.descriptor.current_radius_m
    assert.are.equal(70, ring.descriptor.entity_id)

    assert.is_true(receive_visual(arena_view, snapshot_message(3, 34, {
      effects = {
        {
          entity_id = 70,
          kind = Protocol.EFFECT_KINDS.FIRE_RING,
          owner_id = 7,
          x_m = 5,
          y_m = 6,
          radius_m = 5,
          remaining_ticks = 5,
        },
      },
    })))
    ring = factory:find_active("FireRing")
    assert.is_true(ring.descriptor.current_radius_m > first_radius)
    assert.are.equal(9, ring.descriptor.total_ticks)

    assert.is_true(receive_visual(arena_view, snapshot_message(4, 39)))
    assert.are.equal(0, factory.active_count)
    assert.is_true(factory.records[ring.id].destroyed)
  end)

  it("Scalpel 斩击轨迹按朝向居中显示并随效果结束销毁", function()
    local factory = FakeVisualFactory.new()
    local arena_view = new_visual_view(factory)

    assert.is_false(receive_visual(arena_view, event_message(1, {
      {
        event_type = Protocol.EVENT_TYPES.SKILL_CAST,
        tick = 40,
        entity_id = 7,
        skill = Protocol.SKILLS.SCALPEL,
        x_m = 1,
        y_m = 2,
        heading_rad = math.pi / 2,
        length_m = 10,
        width_m = 2,
        duration_ticks = 9,
      },
    })))
    local slash = factory:find_active("ScalpelSlash")
    assert.are.equal("trail", slash.descriptor.shape)
    assert.is_near(1, slash.descriptor.x_m, 1e-9)
    assert.is_near(7, slash.descriptor.y_m, 1e-9)
    assert.are.equal(10, slash.descriptor.length_m)
    assert.are.equal(2, slash.descriptor.width_m)
    assert.are.equal(1, slash.descriptor.origin_x_m)
    assert.are.equal(2, slash.descriptor.origin_y_m)
    assert.is_near(1, slash.descriptor.target_x_m, 1e-9)
    assert.is_near(12, slash.descriptor.target_y_m, 1e-9)

    assert.is_true(receive_visual(arena_view, snapshot_message(2, 40, {
      effects = {
        {
          entity_id = 80,
          kind = Protocol.EFFECT_KINDS.SCALPEL_SLASH,
          owner_id = 7,
          x_m = 1,
          y_m = 2,
          heading_rad = math.pi / 2,
          length_m = 10,
          width_m = 2,
          remaining_ticks = 9,
        },
      },
    })))
    slash = factory:find_active("ScalpelSlash")
    assert.are.equal(80, slash.descriptor.entity_id)
    assert.is_near(1, slash.descriptor.x_m, 1e-9)
    assert.is_near(7, slash.descriptor.y_m, 1e-9)
    assert.is_near(1, slash.descriptor.target_x_m, 1e-9)
    assert.is_near(12, slash.descriptor.target_y_m, 1e-9)

    assert.is_true(receive_visual(arena_view, snapshot_message(3, 49)))
    assert.are.equal(0, factory.active_count)
    assert.is_true(factory.records[slash.id].destroyed)
  end)

  it("AutoTurret 放置后按施放者配色显示，攻击连线随瞬时反馈结束销毁", function()
    local factory = FakeVisualFactory.new()
    local arena_view = new_visual_view(factory)

    assert.is_false(receive_visual(arena_view, event_message(1, {
      {
        event_type = Protocol.EVENT_TYPES.SKILL_CAST,
        tick = 50,
        entity_id = 7,
        skill = Protocol.SKILLS.AUTO_TURRET,
        x_m = 2,
        y_m = 3,
        heading_rad = 0,
        target_x_m = 2,
        target_y_m = 3,
        radius_m = 10,
        duration_ticks = 900,
      },
      {
        event_type = Protocol.EVENT_TYPES.SKILL_HIT,
        tick = 50,
        entity_id = 90,
        victim_id = 3,
        skill = Protocol.SKILLS.AUTO_TURRET,
        x_m = 5,
        y_m = 3,
        score_delta = -10,
      },
    })))
    assert.is_not_nil(factory:find_active("AutoTurret"))

    assert.is_true(receive_visual(arena_view, snapshot_message(2, 50, {
      placed = {
        {
          entity_id = 90,
          kind = Protocol.PLACED_KINDS.AUTO_TURRET,
          owner_id = 7,
          color_index = 8,
          x_m = 2,
          y_m = 3,
          radius_m = 10,
          remaining_ticks = 900,
          activation_ticks = 0,
          cooldown_ticks = 8,
        },
      },
    })))
    local turret = factory:find_active("AutoTurret")
    assert.are.equal(90, turret.descriptor.entity_id)
    assert.are.equal(8, turret.descriptor.color_index)
    assert.are.same(ArenaViewApi.Config.PALETTE[8].rgb, copy_table(turret.descriptor.color))
    local attack = factory:find_active("AutoTurretAttack")
    assert.are.equal("attacking", attack.descriptor.phase)
    assert.are.equal(2, attack.descriptor.origin_x_m)
    assert.are.equal(5, attack.descriptor.target_x_m)
    assert.are.equal(3, attack.descriptor.length_m)
    assert.are.equal("official://audio/5128", attack.descriptor.audio_id)

    assert.is_true(receive_visual(arena_view, snapshot_message(3, 55, {
      placed = {
        {
          entity_id = 90,
          kind = Protocol.PLACED_KINDS.AUTO_TURRET,
          owner_id = 7,
          color_index = 12,
          x_m = 2,
          y_m = 3,
          radius_m = 10,
          remaining_ticks = 895,
          activation_ticks = 0,
          cooldown_ticks = 3,
        },
      },
    })))
    assert.is_true(factory.records[attack.id].active)
    assert.are.equal(1, factory.records[attack.id].descriptor.remaining_ticks)
    turret = factory:find_active("AutoTurret")
    assert.are.same(ArenaViewApi.Config.PALETTE[12].rgb, copy_table(turret.descriptor.color))

    assert.is_true(receive_visual(arena_view, snapshot_message(4, 56, {
      placed = {
        {
          entity_id = 90,
          kind = Protocol.PLACED_KINDS.AUTO_TURRET,
          owner_id = 7,
          color_index = 12,
          x_m = 2,
          y_m = 3,
          radius_m = 10,
          remaining_ticks = 894,
          activation_ticks = 0,
          cooldown_ticks = 2,
        },
      },
    })))
    assert.is_true(factory.records[attack.id].destroyed)
    assert.are.equal(1, factory.active_count)

    assert.is_false(receive_visual(arena_view, event_message(5, {
      {
        event_type = Protocol.EVENT_TYPES.SKILL_EXPIRE,
        tick = 57,
        entity_id = 90,
        skill = Protocol.SKILLS.AUTO_TURRET,
        x_m = 2,
        y_m = 3,
      },
    })))
    assert.are.equal(0, factory.active_count)
    assert.is_true(factory.records[turret.id].destroyed)
  end)

  it("GoldenBell 与出生保护护盾分别随状态开关创建和销毁", function()
    local factory = FakeVisualFactory.new()
    local arena_view = new_visual_view(factory)

    assert.is_false(receive_visual(arena_view, event_message(1, {
      {
        event_type = Protocol.EVENT_TYPES.SKILL_CAST,
        tick = 59,
        entity_id = 7,
        skill = Protocol.SKILLS.GOLDEN_BELL,
        x_m = 4,
        y_m = 5,
        heading_rad = 0,
        duration_ticks = 300,
      },
      {
        event_type = Protocol.EVENT_TYPES.SPAWN,
        tick = 60,
        entity_id = 7,
        kind = Protocol.ENTITY_KINDS.PLAYER,
        color_index = 8,
        x_m = 4,
        y_m = 5,
        heading_rad = 0,
        protection_ticks = 90,
      },
    })))
    local golden = factory:find_active("GoldenBellShield")
    local protection = factory:find_active("SpawnProtectionShield")
    assert.are.equal(7, golden.descriptor.entity_id)
    assert.are.equal(7, protection.descriptor.entity_id)
    assert.are_not.same(copy_table(golden.descriptor.color), copy_table(protection.descriptor.color))

    assert.is_true(receive_visual(arena_view, snapshot_message(2, 60, {
      snakes = { snapshot_snake(7, 4, 5, 8, 300, 90) },
    })))
    assert.are.equal(4, factory.active_count)

    assert.is_true(receive_visual(arena_view, snapshot_message(3, 61, {
      snakes = { snapshot_snake(7, 4, 5, 8, 0, 80) },
    })))
    assert.is_true(golden.destroyed)
    protection = factory:find_active("SpawnProtectionShield")
    assert.are.equal(80, protection.descriptor.remaining_ticks)
    assert.are.equal(3, factory.active_count)

    assert.is_true(receive_visual(arena_view, snapshot_message(4, 62, {
      snakes = { snapshot_snake(7, 4, 5, 8, 0, 0) },
    })))
    assert.are.equal(2, factory.active_count)
    assert.is_true(protection.destroyed)
  end)

  it("DisguiseMine 的占位渲染外观与 Food5 完全一致并随快照消失", function()
    local factory = FakeVisualFactory.new()
    local arena_view = new_visual_view(factory)
    local food_factory = FakeVisualFactory.new()
    local food_view = new_visual_view(food_factory)
    receive_visual(food_view, snapshot_message(1, 70, {
      pickups = {
        VisualSnapshots.food5_pickup(),
      },
    }))
    local food5 = food_factory:find_active("Pickup").descriptor

    local fields = VisualSnapshots.mine_states(snapshot_snake(7, 4, 5, 8, 0, 0))
    receive_visual(arena_view, snapshot_message(1, 70, fields))
    local mine = factory:find_active("DisguiseMine")
    assert.are.equal("Food5", mine.descriptor.disguised_as)
    assert.are.equal("Food5", food5.appearance_key)
    assert.are.equal("sphere", food5.shape)
    for _, kind in ipairs({ "Pickup", "HeldSkill", "DisguiseMine" }) do
      local descriptor = factory:find_active(kind).descriptor
      assert_same_appearance(food5, descriptor)
      assert.are.equal(1.0, descriptor.diameter_m, kind)
      assert_uniform_scale(descriptor, 1.0)
    end
    assert.are.equal(0.5, mine.descriptor.height_m)
    assert.are.equal(0.5, factory:find_active("Pickup").descriptor.height_m)
    assert.is_near(2.1, factory:find_active("HeldSkill").descriptor.height_m, 1e-9)

    assert.is_true(receive_visual(arena_view, snapshot_message(2, 71)))
    assert.are.equal(0, factory.active_count)
    assert.is_true(mine.destroyed)
  end)
end)

describe("client ArenaView 双渲染流描述符隔离与生命周期回收", function()
  it("实体流与技能表现流分配相同描述符 ID 时可共用工厂同时显示并分别回收", function()
    local shared_factory = FakeVisualFactory.new({ assert_read_only = true })
    local arena_view = new_visual_view(shared_factory)

    local snake = snapshot_snake(7, 4, 5, 8, 300, 0)
    snake.segments = {}
    local snap1 = snapshot_message(1, 60, { snakes = { snake } })
    assert.is_true(arena_view:receive_message(snap1))
    assert.are.equal(2, shared_factory.active_count)
    local head = shared_factory:find_active("SnakeHead")
    local shield = shared_factory:find_active("GoldenBellShield")
    assert.are_not.equal(head, shield)
    assert.are.equal(head.id, shield.id)

    local shield_updates = shield.update_count
    local shield_read_only_updates = shield.read_only_update_count
    local ticking_snake = snapshot_snake(7, 4, 5, 8, 299, 0)
    ticking_snake.segments = {}
    assert.is_true(arena_view:receive_message(snapshot_message(2, 61, { snakes = { ticking_snake } })))
    assert.is_true(shield.update_count > shield_updates)
    assert.is_true(shield.read_only_update_count > shield_read_only_updates)

    local moved_snake = snapshot_snake(7, 6, 5, 8, 0, 0)
    moved_snake.segments = {}
    local snap2 = snapshot_message(3, 63, { snakes = { moved_snake } })
    assert.is_true(arena_view:receive_message(snap2))
    arena_view:advance(Protocol.SNAPSHOT.INTERVAL_TICKS / Kernel.Config.TICK_RATE)
    assert.are.equal(1, shared_factory.active_count)
    assert.is_true(shield.destroyed)
    assert.is_false(head.destroyed)
    assert.is_true(head.active)
    assert.are.equal(6, head.descriptor.x_m)
    assert.is_true(head.read_only_update_count > 0, "复用工厂更新也必须收到只读描述符")

    local factory2 = FakeVisualFactory.new()
    local arena_view2 = new_visual_view(factory2)
    local mine_placed = {
      entity_id = 95,
      kind = Protocol.PLACED_KINDS.DISGUISE_MINE,
      owner_id = 7,
      color_index = 8,
      x_m = 10,
      y_m = 12,
      radius_m = 0,
      remaining_ticks = 1800,
      activation_ticks = 0,
      disguise_as = Protocol.PICKUP_KINDS.FOOD5,
    }
    local plain_snake = snapshot_snake(7, 4, 5, 8, 0, 0)
    plain_snake.segments = {}
    local both_snap = snapshot_message(1, 70, {
      snakes = { plain_snake },
      placed = { mine_placed },
    })
    assert.is_true(arena_view2:receive_message(both_snap))
    assert.are.equal(2, factory2.active_count)
    local head2 = factory2:find_active("SnakeHead")
    local mine = factory2:find_active("DisguiseMine")
    assert.are.equal(head2.id, mine.id)

    local mine_only_snap = snapshot_message(2, 73, { placed = { mine_placed } })
    assert.is_true(arena_view2:receive_message(mine_only_snap))
    assert.are.equal(1, factory2.active_count)
    assert.is_true(head2.destroyed)
    assert.is_false(mine.destroyed)
    assert.is_true(mine.active)

    local empty_snap = snapshot_message(3, 76)
    assert.is_true(arena_view2:receive_message(empty_snap))
    assert.are.equal(0, factory2.active_count)
    assert.is_true(mine.destroyed)
    assert.are.equal(2, factory2.destroy_count)
  end)
end)

describe("client.gate Bootstrap 视觉反馈宿主适配", function()
  local fake
  local restore_world

  before_each(function()
    ClientApp.Bootstrap.dispose()
    fake = FakeHost.new()
    fake:install()
  end)

  after_each(function()
    ClientApp.Bootstrap.dispose()
    if restore_world ~= nil then
      restore_world()
      restore_world = nil
    end
    fake:uninstall()
  end)

  it("快照与领域事件经 Bootstrap 驱动 World:CreateUnit 占位并在结束时销毁", function()
    local world
    world, restore_world = FakeWorld.install(fake)
    assert.is_true(ClientApp.Bootstrap.init())
    local factory = assert(ClientApp.Bootstrap.create_visual_factory({ meters_to_units = 2 }))
    assert.is_true(ClientApp.Bootstrap.attach_visual_factory(factory))

    fake:remote(Protocol.CHANNELS.EVENT):FireAllClients(assert(Protocol.encode(event_message(1, {
      {
        event_type = Protocol.EVENT_TYPES.SKILL_CAST,
        tick = 10,
        entity_id = 7,
        skill = Protocol.SKILLS.INK_BOMB,
        x_m = 0,
        y_m = 0,
        heading_rad = 0,
        target_x_m = 20,
        target_y_m = 0,
        radius_m = 5,
        duration_ticks = 18,
      },
    }))))
    assert.are.equal(2, #world.created)
    local warning_unit = world.created[1]
    assert.are.equal("RenderUnit", warning_unit.unit_type)
    assert.are.equal("official://mesh/59269", warning_unit.mesh_id)
    assert.are.same({ x = 40, y = 0.12, z = 0 }, warning_unit.Position)
    assert.is_near(20 / 3, warning_unit.Scale.x, 1e-9)
    assert.is_near(0.1, warning_unit.Scale.y, 1e-9)
    assert.is_near(20 / 3, warning_unit.Scale.z, 1e-9)
    assert.are.equal(0, #warning_unit.color_calls, "UseSkinList=false 时不得走槽位染色而漏掉 ModelColor1")
    assert.are.same({ r = 255, g = 72, b = 72 }, warning_unit.rendered_color1)
    assert.are.equal(0, warning_unit.secondary_slot_writes, "写 ModelColor2~4 会把原生槽 1 重置回默认色")

    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(assert(Protocol.encode(snapshot_message(2, 11, {
      projectiles = {
        {
          entity_id = 99,
          kind = Protocol.PROJECTILE_KINDS.INK_BOMB,
          owner_id = 7,
          x_m = 10,
          y_m = 0,
          target_x_m = 20,
          target_y_m = 0,
          radius_m = 5,
          remaining_ticks = 9,
        },
      },
    }))))
    assert.are.equal(2, #world.created)
    assert.are.same({ x = 20, y = 0.9, z = 0 }, world.created[2].Position)

    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(assert(Protocol.encode(snapshot_message(3, 12))))
    assert.are.equal(3, #world.created)
    assert.is_true(world.created[1].destroyed)
    assert.is_true(world.created[2].destroyed)
    assert.are.equal("official://mesh/90003", world.created[3].mesh_id)

    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(assert(Protocol.encode(snapshot_message(4, 18))))
    assert.is_true(world.created[3].destroyed)
    assert.are.equal(3, world.destroy_count)

    local previous_world = _G.World
    _G.World = nil
    local unavailable, unavailable_error = ClientApp.Bootstrap.create_visual_factory()
    _G.World = previous_world
    assert.is_nil(unavailable)
    assert.are.equal("visual_unavailable", unavailable_error)
  end)

  it("缺失资源时宿主工厂回退到基础几何占位模型", function()
    local world
    world, restore_world = FakeWorld.install(fake)
    world.fail_meshes["custom://missing-food5"] = true
    assert.is_true(ClientApp.Bootstrap.init({
      visual_config = {
        models = { Food5 = "custom://missing-food5" },
        effects = {},
        audio = {},
        icons = {},
      },
    }))
    local factory = assert(ClientApp.Bootstrap.create_visual_factory())
    assert.is_true(ClientApp.Bootstrap.attach_visual_factory(factory))

    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(assert(Protocol.encode(snapshot_message(1, 70, {
      placed = {
        VisualSnapshots.disguise_mine(),
      },
    }))))
    assert.are.equal(1, #world.created)
    local unit = world.created[1]
    assert.are.same({ "custom://missing-food5", "official://mesh/54402" }, unit.mesh_attempts)
    assert.are.equal("official://mesh/54402", unit.mesh_id)
  end)

  it("缺失模型以 official://skin/0 静默返回时也回退到基础几何", function()
    local world
    world, restore_world = FakeWorld.install(fake)
    world.missing_skin_meshes["custom://silent-missing-food5"] = true
    assert.is_true(ClientApp.Bootstrap.init({
      visual_config = {
        models = { Food5 = "custom://silent-missing-food5" },
        effects = {},
        audio = {},
        icons = {},
      },
    }))
    local factory = assert(ClientApp.Bootstrap.create_visual_factory())
    assert.is_true(ClientApp.Bootstrap.attach_visual_factory(factory))

    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(assert(Protocol.encode(snapshot_message(1, 70, {
      placed = {
        VisualSnapshots.disguise_mine(),
      },
    }))))
    assert.are.equal(1, #world.created)
    local unit = world.created[1]
    assert.are.same({ "custom://silent-missing-food5", "official://mesh/54402" }, unit.mesh_attempts)
    assert.are.equal("official://mesh/54402", unit.mesh_id)
    assert.are_not.equal("official://skin/0", unit.SkinId)
    assert.are.same({ r = 180, g = 130, b = 70 }, unit.rendered_color1)
  end)

  it("AutoTurret 使用官方加农炮并按实测包围盒等比贴地", function()
    local world
    world, restore_world = FakeWorld.install(fake)
    assert.is_true(ClientApp.Bootstrap.init())
    local factory = assert(ClientApp.Bootstrap.create_visual_factory())
    assert.is_true(ClientApp.Bootstrap.attach_visual_factory(factory))

    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(assert(Protocol.encode(snapshot_message(1, 70, {
      placed = {
        {
          entity_id = 90,
          kind = Protocol.PLACED_KINDS.AUTO_TURRET,
          owner_id = 7,
          color_index = 8,
          x_m = 2,
          y_m = 3,
          radius_m = 10,
          remaining_ticks = 900,
          activation_ticks = 0,
          cooldown_ticks = 8,
        },
      },
    }))))

    assert.are.equal(1, #world.created)
    local turret = world.created[1]
    assert.are.same({ "official://mesh/57287" }, turret.mesh_attempts)
    assert.are.equal("official://skin/57287_0", turret.SkinId)
    assert.are.same({ x = 2, y = 0, z = 3 }, turret.Position)
    assert.is_near(0.3, turret.Scale.x, 1e-9)
    assert.is_near(0.3, turret.Scale.y, 1e-9)
    assert.is_near(0.3, turret.Scale.z, 1e-9)
    assert.is_near(0.75, turret.Size.x, 1e-6)
    assert.is_near(1.2, turret.Size.y, 1e-6)
    assert.is_near(1.2, turret.Size.z, 1e-6)
    assert.are.same({ r = 210, g = 170, b = 123 }, turret.default_tint1)
    assert.are.same({ r = 67, g = 97, b = 238 }, turret.rendered_color1)
    assert.are.equal(0, turret.secondary_slot_writes)
  end)

  it("未拾取、头顶持有和放置的伪装地雷与 Food5 共用模型、默认皮肤和缩放", function()
    local world
    world, restore_world = FakeWorld.install(fake)
    assert.is_true(ClientApp.Bootstrap.init())
    local factory = assert(ClientApp.Bootstrap.create_visual_factory())
    assert.is_true(ClientApp.Bootstrap.attach_visual_factory(factory))

    local fields = VisualSnapshots.mine_states(snapshot_snake(7, 4, 5, 8, 0, 0))
    local food = VisualSnapshots.food5_pickup()
    food.x_m = 10
    fields.pickups[2] = food
    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(assert(Protocol.encode(snapshot_message(1, 70, fields))))
    assert.are.equal(6, #world.created)
    local by_x = {}
    for _, unit in ipairs(world.created) do
      if unit.mesh_id == "official://mesh/58149" then
        by_x[unit.Position.x] = unit
      end
    end
    local food5 = assert(by_x[10])
    assert.is_near(1.0, food5.Size.x, 1e-6)
    assert.is_near(1.0, food5.Size.z, 1e-6)
    assert.is_near(0, food5.Position.y, 1e-9)
    local placed, pickup, held = assert(by_x[6]), assert(by_x[8]), assert(by_x[4])
    assert.are.equal(food5.Position.y, placed.Position.y)
    assert.are.equal(food5.Position.y, pickup.Position.y)
    assert.is_near(1.6, held.Position.y, 1e-9, "底面悬在默认蛇头上方 0.6 m")
    for _, mine in ipairs({ placed, pickup, held }) do
      assert.are.equal(food5.SkinId, mine.SkinId)
      assert.are.same(food5.Scale, mine.Scale)
      assert.are.same(food5.rendered_color1, mine.rendered_color1)
      assert.are.equal(food5.rendered_alpha, mine.rendered_alpha)
      assert.are.equal(0, mine.model_color1_writes)
      assert.are.equal(0, mine.secondary_slot_writes)
    end
  end)

  it("三种属性道具为 1 米蓝绿紫球且出生保护为可透视半透明球壳", function()
    local world
    world, restore_world = FakeWorld.install(fake)
    assert.is_true(ClientApp.Bootstrap.init())
    local factory = assert(ClientApp.Bootstrap.create_visual_factory())
    assert.is_true(ClientApp.Bootstrap.attach_visual_factory(factory))

    local snake = snapshot_snake(7, 0, 0, 3, 0, 60)
    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(assert(Protocol.encode(snapshot_message(1, 70, {
      snakes = { snake },
      pickups = {
        { entity_id = 21, pickup_kind = Protocol.PICKUP_KINDS.SPEED_PICKUP, x_m = 10, y_m = 0, pool = Protocol.PICKUP_POOLS.NATURAL },
        { entity_id = 22, pickup_kind = Protocol.PICKUP_KINDS.SIZE_PICKUP, x_m = 14, y_m = 0, pool = Protocol.PICKUP_POOLS.NATURAL },
        { entity_id = 23, pickup_kind = Protocol.PICKUP_KINDS.MAGNET_PICKUP, x_m = 18, y_m = 0, pool = Protocol.PICKUP_POOLS.NATURAL },
      },
    }))))
    local by_x = {}
    local shield = nil
    for i = 1, #world.created do
      local unit = world.created[i]
      if unit.Position.x == 10 or unit.Position.x == 14 or unit.Position.x == 18 then
        by_x[unit.Position.x] = unit
      elseif unit.Position.x == 0 and unit.rendered_alpha < 1 then
        shield = unit
      end
    end
    assert.is_not_nil(by_x[10])
    assert.is_not_nil(by_x[14])
    assert.is_not_nil(by_x[18])
    assert.is_not_nil(shield)
    assert.are.same({ r = 58, g = 154, b = 255 }, by_x[10].rendered_color1)
    assert.are.same({ r = 80, g = 200, b = 120 }, by_x[14].rendered_color1)
    assert.are.same({ r = 170, g = 120, b = 255 }, by_x[18].rendered_color1)
    for _, unit in pairs(by_x) do
      assert.is_near(1, unit.Size.x, 1e-6)
      assert.is_near(1, unit.Size.y, 1e-6)
      assert.is_near(1, unit.Size.z, 1e-6)
      assert.is_near(0.5, unit.Position.y, 1e-6)
    end
    assert.is_near(0.2, shield.rendered_alpha, 1e-6)
    assert.are.same({ r = 105, g = 210, b = 255 }, shield.rendered_color1)
    assert.is_near(1.55, shield.Size.x, 1e-6)
    assert.is_near(0.5, shield.Position.y, 1e-6, "球壳中心必须与蛇头球心重合")
  end)

  it("Bootstrap 双渲染流分配相同描述符 ID 时同时显示、分别回收，并保持相机同步", function()
    local world
    world, restore_world = FakeWorld.install(fake)
    local CLIENT_FRAME_HZ = 60
    local CLIENT_FRAME_DT_S = 1 / CLIENT_FRAME_HZ
    local INTERP_SETTLE_FRAMES = math.ceil(
      Protocol.SNAPSHOT.INTERVAL_TICKS * 2 * (CLIENT_FRAME_HZ / Kernel.Config.TICK_RATE)
    )
    local account_token = Kernel.AccountToken.encode("acc-7")
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-7", auto_mount = true }))

    local snake = snapshot_snake(7, 4, 5, 8, 300, 0)
    snake.account_id = account_token
    snake.segments = {}
    local mine_placed = {
      entity_id = 95,
      kind = Protocol.PLACED_KINDS.DISGUISE_MINE,
      owner_id = 7,
      color_index = 8,
      x_m = 10,
      y_m = 12,
      radius_m = 0,
      remaining_ticks = 1800,
      activation_ticks = 0,
      disguise_as = Protocol.PICKUP_KINDS.FOOD5,
    }
    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(assert(Protocol.encode(
      snapshot_message(1, 60, {
        snakes = { snake },
        placed = { mine_placed },
      })
    )))
    fake.run_service.FrameUpdate:Fire(CLIENT_FRAME_DT_S)
    assert.is_not_nil(world.camera.CFrame)
    local camera_focus = world.camera.Focus
    assert.is_not_nil(camera_focus)
    assert.is_near(4, camera_focus.x, 1e-9)
    assert.is_near(5, camera_focus.z, 1e-9)

    assert.are.equal(3, #world.created)
    assert.are.equal(0, world.destroy_count)

    local head_mesh_id = ArenaViewApi.Config.MODELS.SnakeHead
    local head_unit = nil
    local shield_unit = nil
    local mine_unit = nil
    for i = 1, #world.created do
      local unit = world.created[i]
      assert.is_false(unit.destroyed)
      if unit.mesh_id == head_mesh_id and unit.Position.x == 4 and unit.rendered_alpha == 1 then
        head_unit = unit
      elseif unit.Position.x == 4 and unit.Position.z == 5 and unit.rendered_alpha < 1 then
        shield_unit = unit
      elseif unit.Position.x == 10 and unit.Position.z == 12 then
        mine_unit = unit
      end
    end
    assert.is_not_nil(head_unit)
    assert.is_not_nil(shield_unit)
    assert.is_not_nil(mine_unit)
    assert.are.same({ r = 67, g = 97, b = 238 }, head_unit.rendered_color1)
    assert.is_near(1, head_unit.Size.x, 1e-6, "默认蛇头视觉直径必须等于碰撞直径 1m")
    assert.is_near(1, head_unit.Size.y, 1e-6)
    assert.is_near(1, head_unit.Size.z, 1e-6)
    assert.is_near(0.5, head_unit.Position.y, 1e-6)
    assert.are.same({ r = 255, g = 205, b = 76 }, shield_unit.rendered_color1)
    assert.is_near(0.2, shield_unit.rendered_alpha, 1e-6)
    assert.is_near(1.8, shield_unit.Size.x, 1e-6)

    snake.x_m = 6
    snake.y_m = 5
    snake.buffs.golden_bell_ticks = 0
    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(assert(Protocol.encode(
      snapshot_message(2, 63, {
        snakes = { snake },
        placed = { mine_placed },
      })
    )))
    for _ = 1, INTERP_SETTLE_FRAMES do
      fake.run_service.FrameUpdate:Fire(CLIENT_FRAME_DT_S)
    end
    assert.is_true(shield_unit.destroyed)
    assert.are.equal(1, shield_unit.destroy_calls)
    assert.is_false(head_unit.destroyed)
    assert.is_false(mine_unit.destroyed)
    assert.is_near(6, head_unit.Position.x, 1e-9)
    assert.are.equal(camera_focus, world.camera.Focus)
    assert.is_near(6, world.camera.Focus.x, 1e-9)
    assert.is_near(5, world.camera.Focus.z, 1e-9)

    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(assert(Protocol.encode(
      snapshot_message(3, 66, {
        snakes = {},
        placed = { mine_placed },
      })
    )))
    assert.is_true(head_unit.destroyed)
    assert.are.equal(1, head_unit.destroy_calls)
    assert.is_false(mine_unit.destroyed)
    assert.are.equal(2, world.destroy_count)
  end)

  it("Bootstrap 推进一个 tick 精确落在两快照插值中点并同步 World 相机", function()
    local world
    world, restore_world = FakeWorld.install(fake)
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1", auto_mount = true }))
    local account_token = Kernel.AccountToken.encode("acc-1")
    local start_snake = snapshot_snake(7, 0, 0, 3, 0, 0)
    local end_snake = snapshot_snake(7, 2, 4, 3, 0, 0)
    start_snake.account_id = account_token
    end_snake.account_id = account_token

    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(assert(Protocol.encode(
      snapshot_message(1, 10, { snakes = { start_snake } })
    )))
    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(assert(Protocol.encode(
      snapshot_message(2, 12, { snakes = { end_snake } })
    )))

    local view = assert(ClientApp.Bootstrap.view())
    assert.are.equal(10, view.render_tick)
    assert.are.equal(0, view.snakes[1].x_m)
    assert.are.equal(0, view.snakes[1].y_m)

    fake.run_service.FrameUpdate:Fire(1 / 30)
    view = assert(ClientApp.Bootstrap.view())
    assert.are.equal(11, view.render_tick)
    assert.is_near(1, view.snakes[1].x_m, 1e-9)
    assert.is_near(2, view.snakes[1].y_m, 1e-9)
    assert.is_near(1, view.camera.x_m, 1e-9)
    assert.is_near(2, view.camera.y_m, 1e-9)
    assert.is_not_nil(world.camera.Focus)
    assert.is_near(1, world.camera.Focus.x, 1e-9)
    assert.is_near(2, world.camera.Focus.z, 1e-9)
  end)

  it("Bootstrap.dispose 释放实体流与技能表现流全部句柄且互不干扰", function()
    local world
    world, restore_world = FakeWorld.install(fake)
    local account_token = Kernel.AccountToken.encode("acc-7")
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-7", auto_mount = true }))

    local snake = snapshot_snake(7, 4, 5, 8, 300, 90)
    snake.account_id = account_token
    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(assert(Protocol.encode(
      snapshot_message(1, 60, {
        snakes = { snake },
        pickups = {
          {
            entity_id = 11,
            pickup_kind = Protocol.PICKUP_KINDS.FOOD1,
            x_m = 2,
            y_m = 3,
            pool = Protocol.PICKUP_POOLS.NATURAL,
          },
        },
        placed = {
          {
            entity_id = 95,
            kind = Protocol.PLACED_KINDS.DISGUISE_MINE,
            owner_id = 7,
            color_index = 8,
            x_m = 10,
            y_m = 12,
            radius_m = 0,
            remaining_ticks = 1800,
            activation_ticks = 0,
            disguise_as = Protocol.PICKUP_KINDS.FOOD5,
          },
        },
      })
    )))
    fake.run_service.FrameUpdate:Fire(1 / 60)
    assert.is_not_nil(world.camera.CFrame)
    assert.are.equal(6, #world.created)
    assert.are.equal(0, world.destroy_count)

    assert.is_true(ClientApp.Bootstrap.dispose())
    assert.are.equal(6, world.destroy_count)
    for i = 1, #world.created do
      assert.is_true(world.created[i].destroyed)
      assert.are.equal(1, world.created[i].destroy_calls)
    end

    assert.is_true(ClientApp.Bootstrap.dispose())
    assert.are.equal(6, world.destroy_count)
    for i = 1, #world.created do
      assert.are.equal(1, world.created[i].destroy_calls)
    end
    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(assert(Protocol.encode(
      snapshot_message(2, 63, { snakes = { snake } })
    )))
    fake:remote(Protocol.CHANNELS.EVENT):FireAllClients(assert(Protocol.encode(
      event_message(3, {
        {
          event_type = Protocol.EVENT_TYPES.SKILL_CAST,
          tick = 64,
          entity_id = 7,
          skill = Protocol.SKILLS.FIRE_RING,
          x_m = 4,
          y_m = 5,
          heading_rad = 0,
          radius_m = 5,
          duration_ticks = 9,
        },
      })
    )))
    assert.are.equal(6, #world.created)
  end)

  it("稳态帧复用预分配 Vector3 并原地更新坐标，仅保留 CFrame.LookAlong 构造", function()
    local world
    world, restore_world = FakeWorld.install(fake)
    local account_token = Kernel.AccountToken.encode("acc-7")
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-7" }))
    local factory = assert(ClientApp.Bootstrap.create_visual_factory())
    assert.is_true(ClientApp.Bootstrap.attach_visual_factory(factory))

    local snake = snapshot_snake(7, 4, 5, 8, 300, 90)
    snake.account_id = account_token
    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(assert(Protocol.encode(
      snapshot_message(1, 60, {
        snakes = { snake },
        projectiles = {
          {
            entity_id = 99,
            kind = Protocol.PROJECTILE_KINDS.INK_BOMB,
            owner_id = 7,
            x_m = 4,
            y_m = 5,
            target_x_m = 20,
            target_y_m = 5,
            radius_m = 5,
            remaining_ticks = 9,
          },
        },
      })
    )))
    fake.run_service.FrameUpdate:Fire(1 / 60)
    assert.is_not_nil(world.camera.CFrame)
    local vector_calls_before = world.vector3_calls
    local cframe_calls_before = world.cframe_lookalong_calls
    assert.is_true(vector_calls_before > 0)
    assert.are.equal(1, cframe_calls_before)

    local head_unit = nil
    for i = 1, #world.created do
      local unit = world.created[i]
      if unit.mesh_id == ArenaViewApi.Config.MODELS.SnakeHead
        and unit.Position.x == 4
        and unit.rendered_alpha == 1
      then
        head_unit = unit
        break
      end
    end
    assert.is_not_nil(head_unit)
    local position_vector = head_unit.Position
    local scale_vector = head_unit.Scale
    assert.is_near(4, position_vector.x, 1e-9)
    assert.is_near(0.5, position_vector.y, 1e-9)
    assert.is_near(5, position_vector.z, 1e-9)

    snake.x_m = 6
    snake.y_m = 5
    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(assert(Protocol.encode(
      snapshot_message(2, 63, {
        snakes = { snake },
        projectiles = {
          {
            entity_id = 99,
            kind = Protocol.PROJECTILE_KINDS.INK_BOMB,
            owner_id = 7,
            x_m = 6,
            y_m = 5,
            target_x_m = 20,
            target_y_m = 5,
            radius_m = 5,
            remaining_ticks = 6,
          },
        },
      })
    )))
    assert.are.equal(vector_calls_before, world.vector3_calls)
    for _ = 1, 10 do
      fake.run_service.FrameUpdate:Fire(1 / 60)
    end
    assert.are.equal(vector_calls_before, world.vector3_calls)
    assert.are.equal(cframe_calls_before + 10, world.cframe_lookalong_calls)
    assert.are.equal(position_vector, head_unit.Position)
    assert.are.equal(scale_vector, head_unit.Scale)
    assert.is_near(6, head_unit.Position.x, 1e-9)
    assert.is_near(0.5, head_unit.Position.y, 1e-9)
    assert.is_near(5, head_unit.Position.z, 1e-9)
    assert.is_near(1 / 3, head_unit.Scale.x, 1e-9)
    assert.is_near(1 / 3, head_unit.Scale.y, 1e-9)
    assert.is_near(1 / 3, head_unit.Scale.z, 1e-9)
  end)

  local function skill_color_cases()
    return {
      { key = "InkBomb", rgb = { r = 35, g = 35, b = 48 } },
      { key = "Scalpel", rgb = { r = 220, g = 244, b = 255 } },
      { key = "GoldenBell", rgb = { r = 255, g = 205, b = 76 } },
      { key = "Vacuum", rgb = { r = 105, g = 210, b = 255 } },
      { key = "SpeedBoots", rgb = { r = 58, g = 154, b = 255 } },
      { key = "Giantize", rgb = { r = 80, g = 200, b = 120 } },
    }
  end

  local function skill_pickups(skill_colors)
    local pickups = {}
    for index, item in ipairs(skill_colors) do
      pickups[index] = {
        entity_id = 100 + index,
        pickup_kind = item.key,
        x_m = index * 10,
        y_m = 0,
        pool = Protocol.PICKUP_POOLS.NATURAL,
      }
    end
    return pickups
  end

  it("六种技能模型首帧与稳态保留自然槽色且不覆写 ModelColor1", function()
    local skill_colors = skill_color_cases()
    local world
    world, restore_world = FakeWorld.install(fake)
    local factory = assert(ClientApp.Bootstrap.create_visual_factory({ meters_to_units = 1 }))
    local view = assert(ArenaViewApi.ArenaView.new({ factory = factory }))
    local pickups = skill_pickups(skill_colors)
    receive_visual(view, snapshot_message(1, 10, { pickups = pickups }))
    for index, item in ipairs(skill_colors) do
      local unit = world.created[index]
      local spec = ArenaViewApi.Config.MESH_SPECS[unit.mesh_id]
      assert.are.equal(ArenaViewApi.Config.MODELS[item.key], unit.mesh_id)
      assert.are.equal(0, unit.model_color1_writes, item.key .. " 首帧自然模型不得覆写 ModelColor1")
      assert.are.same(spec.tint1, unit.rendered_color1)
    end
    receive_visual(view, snapshot_message(2, 13, { pickups = pickups }))
    for index, item in ipairs(skill_colors) do
      assert.are.equal(0, world.created[index].model_color1_writes, item.key .. " 自然稳态不得写 ModelColor1")
    end
    view:dispose()
  end)

  it("六种技能模型缺失时回退基础几何并写各自描述符颜色", function()
    local skill_colors = {
      { key = "InkBomb", rgb = { r = 35, g = 35, b = 48 } },
      { key = "Scalpel", rgb = { r = 220, g = 244, b = 255 } },
      { key = "GoldenBell", rgb = { r = 255, g = 205, b = 76 } },
      { key = "Vacuum", rgb = { r = 105, g = 210, b = 255 } },
      { key = "SpeedBoots", rgb = { r = 58, g = 154, b = 255 } },
      { key = "Giantize", rgb = { r = 80, g = 200, b = 120 } },
    }
    local world
    world, restore_world = FakeWorld.install(fake)
    local factory = assert(ClientApp.Bootstrap.create_visual_factory({ meters_to_units = 1 }))
    local view = assert(ArenaViewApi.ArenaView.new({ factory = factory }))
    local pickups = skill_pickups(skill_colors)
    for _, item in ipairs(skill_colors) do
      world.fail_meshes[ArenaViewApi.Config.MODELS[item.key]] = true
    end
    receive_visual(view, snapshot_message(1, 10, { pickups = pickups }))
    for index, item in ipairs(skill_colors) do
      local unit = world.created[index]
      assert.are.equal(ArenaViewApi.Config.SHAPES.sphere.mesh, unit.mesh_id)
      assert.are.same(item.rgb, unit.rendered_color1, item.key .. " 回退基础几何不得白模")
      assert.are.equal(1, unit.model_color1_writes)
    end
    receive_visual(view, snapshot_message(2, 13, { pickups = pickups }))
    for index in ipairs(skill_colors) do
      assert.are.equal(1, world.created[index].model_color1_writes, "稳态不得重复写 ModelColor1")
    end
    view:dispose()
  end)

  it("自然模型只在染色切回自然时恢复实测 tint1 且未知网格不写猜测颜色", function()
    local world
    world, restore_world = FakeWorld.install(fake)
    local factory = assert(ClientApp.Bootstrap.create_visual_factory({ meters_to_units = 1 }))
    local base = {
      id = 1,
      shape = "sphere",
      mesh_id = "official://mesh/58178",
      fallback_mesh_id = ArenaViewApi.Config.SHAPES.sphere.mesh,
      using_fallback = false,
      tint_color = true,
      color = { r = 58, g = 154, b = 255 },
      alpha = 1,
      diameter_m = 1.2,
      x_m = 0,
      y_m = 0,
      height_m = 0.6,
    }
    local handle = assert(factory:create(base))
    local unit = world.created[1]
    assert.are.equal(1, unit.model_color1_writes)
    assert.are.same({ r = 58, g = 154, b = 255 }, unit.rendered_color1)

    handle:update(base)
    assert.are.equal(1, unit.model_color1_writes, "染色稳态不得重复写 ModelColor1")
    base.tint_color = false
    base.color = { r = 1, g = 2, b = 3 }
    handle:update(base)
    assert.are.equal(2, unit.model_color1_writes, "染色切回自然必须恢复默认皮肤 tint1 一次")
    assert.are.same({ r = 229, g = 119, b = 169 }, unit.rendered_color1)
    handle:update(base)
    assert.are.equal(2, unit.model_color1_writes, "自然稳态不得重复写 ModelColor1")
    handle:destroy()

    local unknown_base = {
      id = 2,
      shape = "sphere",
      mesh_id = "custom://unregistered-shared-mesh",
      fallback_mesh_id = ArenaViewApi.Config.SHAPES.sphere.mesh,
      using_fallback = false,
      tint_color = true,
      color = { r = 58, g = 154, b = 255 },
      alpha = 1,
      diameter_m = 1,
      x_m = 10,
      y_m = 0,
      height_m = 0.5,
    }
    handle = assert(factory:create(unknown_base))
    unit = world.created[2]
    assert.are.equal("custom://unregistered-shared-mesh", unit.mesh_id)
    assert.are.equal(1, unit.model_color1_writes)
    unknown_base.tint_color = false
    handle:update(unknown_base)
    assert.are.equal(1, unit.model_color1_writes, "缺少实测 spec/tint1 时不得拿默认白色覆写槽 1")
    assert.are.same({ r = 58, g = 154, b = 255 }, unit.rendered_color1)
    handle:destroy()
  end)

  it("SetRenderMeshWithDefaultSkin 后读取 SkinId 抛错按装载失败回退基础几何", function()
    local world
    world, restore_world = FakeWorld.install(fake)
    local config = ArenaViewApi.Config
    local primary_mesh = config.MODELS.SpeedPickup
    world.on_read = function(target, key)
      if key == "SkinId" and target.RenderMeshId == primary_mesh then
        error("engine SkinId getter failed")
      end
    end
    local factory = assert(ClientApp.Bootstrap.create_visual_factory({ meters_to_units = 1 }))
    local handle = factory:create({
      id = 1,
      shape = "sphere",
      mesh_id = primary_mesh,
      fallback_mesh_id = config.SHAPES.sphere.mesh,
      using_fallback = false,
      tint_color = true,
      color = { r = 58, g = 154, b = 255 },
      alpha = 1,
      diameter_m = 1,
      x_m = 0,
      y_m = 0,
      height_m = 0.5,
    })
    assert.is_not_nil(handle, "SkinId 读取抛错必须视为本次 mesh 装载失败并继续尝试 fallback")
    local unit = world.created[1]
    assert.are.equal(config.SHAPES.sphere.mesh, unit.mesh_id)
    assert.are_not.equal("official://skin/0", unit.SkinId)
    assert.are.same({ r = 58, g = 154, b = 255 }, unit.rendered_color1)
    handle:destroy()
  end)

  it("单个 RenderUnit 颜色与透明度写入抛错不阻断兄弟 unit 且稳态不重写", function()
    local world
    world, restore_world = FakeWorld.install(fake)
    local config = ArenaViewApi.Config
    local factory = assert(ClientApp.Bootstrap.create_visual_factory({ meters_to_units = 1 }))
    local handle = assert(factory:create({
      id = 1,
      shape = "line",
      mesh_id = config.MODELS.SpeedPickup,
      fallback_mesh_id = config.SHAPES.sphere.mesh,
      using_fallback = false,
      tint_color = true,
      color = { r = 10, g = 20, b = 30 },
      alpha = 0.5,
      diameter_m = 0.5,
      length_m = 3,
      origin_x_m = 0,
      target_x_m = 3,
      height_m = 0.5,
    }))
    assert.are.equal(3, #world.created)
    local u1, u2, u3 = world.created[1], world.created[2], world.created[3]

    world.on_write = function(target, key)
      if target == u1 and (key == "ModelColor1" or key == "ModelAlpha") then
        error("u1 rejected " .. tostring(key))
      end
      if target == u2 and key == "ModelAlpha" then
        error("u2 rejected alpha")
      end
    end
    local desc2 = {
      id = 1,
      shape = "line",
      mesh_id = config.MODELS.SpeedPickup,
      fallback_mesh_id = config.SHAPES.sphere.mesh,
      using_fallback = false,
      tint_color = true,
      color = { r = 40, g = 50, b = 60 },
      alpha = 0.8,
      diameter_m = 0.5,
      length_m = 3,
      origin_x_m = 5,
      target_x_m = 8,
      height_m = 0.5,
    }
    local ok, err = pcall(handle.update, handle, desc2)
    assert.is_true(ok, tostring(err))
    assert.are.same({ r = 40, g = 50, b = 60 }, u2.rendered_color1, "同 unit 的 ModelAlpha 失败不得连带跳过 ModelColor1")
    assert.are.same({ r = 40, g = 50, b = 60 }, u3.rendered_color1)
    assert.are.equal(0.8, u3.rendered_alpha)
    assert.is_near(7.5, u3.Position.x, 1e-9)
    assert.is_near(5.5, u1.Position.x, 1e-9, "染色失败不得跳过本 unit 的位移变换")

    local attempts = {}
    world.on_write = function(_, key)
      attempts[key] = (attempts[key] or 0) + 1
    end
    handle:update(desc2)
    assert.is_nil(attempts.ModelColor1)
    assert.is_nil(attempts.ModelAlpha)
    assert.is_nil(attempts.Position)
    assert.is_nil(attempts.Scale)
    handle:destroy()
  end)

  it("主模型与回退模型均占位失败后下次同描述符仍重试且恢复后稳态不再重载", function()
    local world
    world, restore_world = FakeWorld.install(fake)
    local config = ArenaViewApi.Config
    local primary_mesh = config.MODELS.SpeedPickup
    local fallback_mesh = config.SHAPES.sphere.mesh
    world.missing_skin_meshes[primary_mesh] = true
    world.missing_skin_meshes[fallback_mesh] = true
    local factory = assert(ClientApp.Bootstrap.create_visual_factory({ meters_to_units = 1 }))
    local desc = {
      id = 1,
      shape = "sphere",
      mesh_id = primary_mesh,
      fallback_mesh_id = fallback_mesh,
      using_fallback = false,
      tint_color = true,
      color = { r = 58, g = 154, b = 255 },
      alpha = 1,
      diameter_m = 1,
      x_m = 0,
      y_m = 0,
      height_m = 0.5,
    }
    local handle = assert(factory:create(desc))
    local unit = world.created[1]
    assert.are.equal("official://skin/0", unit.SkinId)
    assert.are.equal(2, #unit.mesh_attempts)

    world.missing_skin_meshes[primary_mesh] = nil
    handle:update(desc)
    assert.are.equal(3, #unit.mesh_attempts, "上次全部装载失败时不得因缓存跳过同描述符重试")
    assert.are.equal(primary_mesh, unit.mesh_id)
    assert.are_not.equal("official://skin/0", unit.SkinId)
    assert.are.same({ r = 58, g = 154, b = 255 }, unit.rendered_color1)

    handle:update(desc)
    handle:update(desc)
    assert.are.equal(3, #unit.mesh_attempts, "装载恢复后稳态不得重复调用 SetRenderMeshWithDefaultSkin")
    handle:destroy()
  end)

  it("四种食物按实测包围盒最大边等比缩放至 1 m，贴地并保留默认多槽配色", function()
    local world
    world, restore_world = FakeWorld.install(fake)
    local factory = assert(ClientApp.Bootstrap.create_visual_factory({ meters_to_units = 1 }))
    local view = new_visual_view(factory)
    receive_visual(view, snapshot_message(1, 10, { pickups = VisualSnapshots.food_row() }))
    assert.are.equal(4, #world.created)
    local by_x = {}
    for _, unit in ipairs(world.created) do
      by_x[unit.Position.x] = unit
    end
    local foods = {
      { x = 2, mesh = "55702", scale = 1.0 },
      { x = 4, mesh = "58178", scale = 0.1 },
      { x = 6, mesh = "58149", scale = 1 / 6.5 },
      { x = 8, mesh = "58068", scale = 1 / 1.54 },
    }
    for _, food in ipairs(foods) do
      local unit = assert(by_x[food.x], food.mesh)
      assert.are.equal("official://mesh/" .. food.mesh, unit.mesh_id)
      assert.are.equal("official://skin/" .. food.mesh .. "_0", unit.SkinId)
      assert.are.equal(0, unit.model_color1_writes)
      assert.are.equal(0, unit.secondary_slot_writes)
      assert.is_near(0, unit.Position.y, 1e-9)
      assert.is_near(food.scale, unit.Scale.x, 1e-9)
      assert.is_near(food.scale, unit.Scale.y, 1e-9)
      assert.is_near(food.scale, unit.Scale.z, 1e-9)
      assert.is_near(1.0, math.max(unit.Size.x, unit.Size.y, unit.Size.z), 1e-6)
    end
    local donut = by_x[4]
    assert.is_near(1.0, donut.Size.x, 1e-6)
    assert.is_near(0.35, donut.Size.y, 1e-6, "甜甜圈必须保持自然扁平比例")
    assert.is_near(1.0, donut.Size.z, 1e-6)
    assert.are.same({ r = 229, g = 119, b = 169 }, donut.rendered_color1)
    view:dispose()
  end)
end)

describe("R1地雷头顶：逻辑技能身份与渲染外观别名解耦", function()
  it("R1地雷头顶：DisguiseMine 持有期间跨快照复用同一渲染描述，切换技能才替换", function()
    local factory = FakeVisualFactory.new()
    local arena_view = new_visual_view(factory)
    local function snake_with_skill(skill)
      local snake = snapshot_snake(7, 4, 5, 3, 0, 0)
      snake.segments = {}
      snake.held_skill = skill
      return snake
    end

    local mine_skill = Protocol.SKILLS.DISGUISE_MINE
    assert.is_string(mine_skill)
    receive_visual(arena_view, snapshot_message(1, 70, {
      snakes = { snake_with_skill(mine_skill) },
    }))
    local held = factory:find_active("HeldSkill")
    local held_id = held.id
    local create_after_first = factory.create_count
    assert.are.equal(mine_skill, held.descriptor.skill)

    for index = 2, 5 do
      receive_visual(arena_view, snapshot_message(index, 70 + index, {
        snakes = { snake_with_skill(mine_skill) },
      }))
      arena_view:advance(Protocol.SNAPSHOT.INTERVAL_TICKS / Kernel.Config.TICK_RATE)
      assert.is_true(held.active, "同种头顶地雷持有期间不得被销毁")
      assert.is_false(held.destroyed)
      assert.are.equal(held_id, factory:find_active("HeldSkill").id)
      assert.are.equal(create_after_first, factory.create_count)
    end

    receive_visual(arena_view, snapshot_message(6, 80, {
      snakes = { snake_with_skill(Protocol.SKILLS.GOLDEN_BELL) },
    }))
    assert.is_true(held.destroyed, "切换为金钟罩后旧头顶描述应回收")
    local bell = factory:find_active("HeldSkill")
    assert.are_not.equal(held_id, bell.id)
    assert.are.equal(Protocol.SKILLS.GOLDEN_BELL, bell.descriptor.skill)
    arena_view:dispose()
  end)
end)
