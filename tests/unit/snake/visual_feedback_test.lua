local VisualFeedback = require("client.arena_view.api")
local ClientApp = require("client.gate.api")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local FakeHost = require("tests.support.fake_host")
local FakeVisualFactory = require("tests.support.fake_visual_factory")

local function copy_table(source)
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

describe("client 视觉反馈配置与外观映射", function()
  it("12 种配色全部存在且 RGB 两两可区分", function()
    local palette = VisualFeedback.Config.PALETTE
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

  it("DisguiseMine 与 Food5 解析为完全一致的占位外观", function()
    local appearance = VisualFeedback.Appearance.new()
    local food5 = copy_table(appearance:resolve("Food5"))
    local disguise = copy_table(appearance:resolve("DisguiseMine"))
    assert.are.same(food5, disguise)
    assert.are.equal("Food5", disguise.appearance_key)
    assert.are.equal("sphere", disguise.shape)
    assert.are.equal(1.8, disguise.diameter_m)
  end)

  it("可配置资产映射读取模型、特效、音效与图标资源 ID", function()
    local config = {
      models = { Food5 = "custom://model/food5" },
      effects = { Food5 = "custom://effect/food5" },
      audio = { Food5 = "custom://audio/food5" },
      icons = { Food5 = "custom://image/food5" },
    }
    local appearance = VisualFeedback.Appearance.new(config)
    local resolved = appearance:resolve("DisguiseMine")
    assert.are.equal("custom://model/food5", resolved.model_id)
    assert.are.equal("custom://model/food5", resolved.mesh_id)
    assert.are.equal("custom://effect/food5", resolved.effect_id)
    assert.are.equal("custom://audio/food5", resolved.audio_id)
    assert.are.equal("custom://image/food5", resolved.icon_id)
    assert.is_false(resolved.using_fallback)
  end)

  it("缺失模型、特效、音效与图标时回退到安全几何占位与默认图标", function()
    local appearance = VisualFeedback.Appearance.new({
      models = { Food5 = "" },
      effects = {},
      audio = {},
      icons = {},
    })
    local resolved = appearance:resolve("Food5")
    assert.is_true(resolved.using_fallback)
    assert.is_nil(resolved.model_id)
    assert.is_nil(resolved.effect_id)
    assert.is_nil(resolved.audio_id)
    assert.are.equal(VisualFeedback.Config.SHAPES.sphere.mesh, resolved.mesh_id)
    assert.are.equal(VisualFeedback.Config.SHAPES.sphere.mesh, resolved.fallback_mesh_id)
    assert.are.equal(VisualFeedback.Config.FALLBACK_ICON, resolved.icon_id)
  end)
end)

describe("client 基础世界实体占位模型", function()
  it("蛇头、蛇节、拾取物与头顶技能输出稳定描述并在消失时销毁", function()
    local model = VisualFeedback.EntityModel.new()
    local factory = FakeVisualFactory.new()
    local renderer = VisualFeedback.Renderer.new(factory)

    local descriptors = model:sync({
      snakes = {
        {
          entity_id = 7,
          color_index = 8,
          x_m = 4,
          y_m = 5,
          heading_rad = 0,
          held_skill = Protocol.SKILLS.INK_BOMB,
          segments = { { x_m = 3, y_m = 5 } },
          attributes = { size_tier = 0 },
          buffs = { giantize_ticks = 0 },
        },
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
    })
    renderer:sync(descriptors)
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
    assert.are.equal(0.7, pickup.descriptor.diameter_m)
    assert.are.equal(0.35, pickup.descriptor.height_m)

    model:sync({ snakes = {}, pickups = {} })
    renderer:sync(model:descriptors())
    assert.are.equal(0, factory.active_count)
    assert.are.equal(4, factory.destroy_count)
  end)
end)

local function snapshot_message(seq, tick, fields)
  local payload = {
    tick = tick,
    snakes = {},
    pickups = {},
    placed = {},
    projectiles = {},
    effects = {},
    revive_waiting = {},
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

describe("client 反馈描述只读契约", function()
  it("EntityModel 与 Model 的 descriptors 返回只读视图，禁止外部写入内部数组或描述字段", function()
    local entity_model = VisualFeedback.EntityModel.new()
    local entity_descriptors = entity_model:sync({
      snakes = { snapshot_snake(7, 4, 5, 8, 0, 0) },
      pickups = {},
    })
    local head_index = nil
    for i = 1, #entity_descriptors do
      if entity_descriptors[i].kind == "SnakeHead" then
        head_index = i
        break
      end
    end
    assert.is_not_nil(head_index)
    local head = entity_descriptors[head_index]
    assert.are.equal(4, head.x_m)
    assert.has_error(function()
      entity_descriptors[head_index] = {}
    end)
    assert.has_error(function()
      entity_descriptors[#entity_descriptors + 1] = {}
    end)
    assert.has_error(function()
      head.x_m = 99
    end)
    assert.has_error(function()
      table.insert(entity_descriptors, {})
    end)
    assert.are.equal(4, head.x_m)
    local entity_same = entity_model:descriptors()
    assert.are.equal(entity_descriptors, entity_same)
    assert.has_error(function()
      entity_same[head_index] = nil
    end)
    local cleared = entity_model:sync({ snakes = {}, pickups = {} })
    assert.are.equal(0, #cleared)

    local visual_model = VisualFeedback.Model.new()
    assert.is_true(visual_model:receive_message(snapshot_message(1, 10, {
      snakes = { snapshot_snake(7, 4, 5, 8, 300, 90) },
    })))
    local model_descriptors = visual_model:descriptors()
    assert.is_true(#model_descriptors >= 1)
    assert.has_error(function()
      model_descriptors[1] = {}
    end)
    assert.has_error(function()
      model_descriptors[1].x_m = 99
    end)
    assert.has_error(function()
      table.insert(model_descriptors, {})
    end)
    assert.are.equal(model_descriptors, visual_model:descriptors())
  end)
end)

describe("client 视觉反馈生命周期", function()
  it("InkBomb 从飞行预警、落点爆炸到结束销毁", function()
    local model = VisualFeedback.Model.new()
    local factory = FakeVisualFactory.new()
    local renderer = VisualFeedback.Renderer.new(factory)

    assert.is_true(model:receive_message(event_message(1, {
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
    renderer:sync(model:descriptors())
    assert.are.equal(2, factory.active_count)
    local warning = factory:find_active("InkBombWarning")
    assert.are.equal("flight", warning.descriptor.phase)
    assert.are.equal(20, warning.descriptor.x_m)
    assert.are.equal(5, warning.descriptor.radius_m)
    local projectile = factory:find_active("InkBombProjectile")
    assert.are.equal(0, projectile.descriptor.x_m)

    assert.is_true(model:receive_message(snapshot_message(2, 11, {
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
    renderer:sync(model:descriptors())
    assert.are.equal(2, factory.active_count)
    projectile = factory:find_active("InkBombProjectile")
    assert.are.equal(10, projectile.descriptor.x_m)
    assert.are.equal(9, projectile.descriptor.remaining_ticks)
    assert.are.equal(99, projectile.descriptor.entity_id)

    assert.is_true(model:receive_message(snapshot_message(3, 12)))
    renderer:sync(model:descriptors())
    assert.is_nil(factory.records[warning.id].active and true or nil)
    assert.is_true(factory.records[warning.id].destroyed)
    assert.is_true(factory.records[projectile.id].destroyed)
    local explosion = factory:find_active("InkBombExplosion")
    assert.are.equal("explosion", explosion.descriptor.phase)
    assert.are.equal(20, explosion.descriptor.x_m)
    assert.are.equal(5, explosion.descriptor.radius_m)
    assert.are.equal(
      VisualFeedback.Config.TIMING.InkBombExplosionTicks,
      explosion.descriptor.remaining_ticks
    )

    assert.is_true(model:receive_message(snapshot_message(4, 17)))
    renderer:sync(model:descriptors())
    assert.is_true(factory.records[explosion.id].active)
    assert.are.equal(1, factory.records[explosion.id].descriptor.remaining_ticks)

    assert.is_true(model:receive_message(snapshot_message(5, 18)))
    renderer:sync(model:descriptors())
    assert.are.equal(0, factory.active_count)
    assert.is_true(factory.records[explosion.id].destroyed)
  end)

  it("MudSwamp 从落点预警、落地生效到到期结束", function()
    local model = VisualFeedback.Model.new()
    local factory = FakeVisualFactory.new()
    local renderer = VisualFeedback.Renderer.new(factory)

    assert.is_true(model:receive_message(event_message(1, {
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
    renderer:sync(model:descriptors())
    local landing = factory:find_active("MudSwampLanding")
    assert.are.equal("landing", landing.descriptor.phase)
    assert.are.equal(10, landing.descriptor.x_m)
    assert.are.equal(10, landing.descriptor.radius_m)
    assert.are.equal("official://audio/10739", landing.descriptor.audio_id)

    assert.is_true(model:receive_message(snapshot_message(2, 21, {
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
    renderer:sync(model:descriptors())
    landing = factory:find_active("MudSwampLanding")
    assert.are.equal(50, landing.descriptor.entity_id)
    assert.are.equal(12, landing.descriptor.activation_ticks)

    assert.is_true(model:receive_message(snapshot_message(3, 33, {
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
    renderer:sync(model:descriptors())
    assert.is_true(factory.records[landing.id].destroyed)
    local pool = factory:find_active("MudSwampPool")
    assert.are.equal("active", pool.descriptor.phase)
    assert.are.equal(50, pool.descriptor.entity_id)
    assert.are.equal(888, pool.descriptor.remaining_ticks)

    assert.is_true(model:receive_message(event_message(4, {
      {
        event_type = Protocol.EVENT_TYPES.SKILL_EXPIRE,
        tick = 34,
        entity_id = 50,
        skill = Protocol.SKILLS.MUD_SWAMP,
        x_m = 10,
        y_m = 0,
      },
    })))
    renderer:sync(model:descriptors())
    assert.are.equal(0, factory.active_count)
    assert.is_true(factory.records[pool.id].destroyed)
  end)

  it("FireRing 瞬发扩散并随权威特效结束而消失", function()
    local model = VisualFeedback.Model.new()
    local factory = FakeVisualFactory.new()
    local renderer = VisualFeedback.Renderer.new(factory)

    assert.is_true(model:receive_message(event_message(1, {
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
    renderer:sync(model:descriptors())
    local ring = factory:find_active("FireRing")
    assert.are.equal("expanding", ring.descriptor.phase)
    assert.is_true(ring.descriptor.progress > 0)

    assert.is_true(model:receive_message(snapshot_message(2, 30, {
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
    renderer:sync(model:descriptors())
    ring = factory:find_active("FireRing")
    local first_radius = ring.descriptor.current_radius_m
    assert.are.equal(70, ring.descriptor.entity_id)

    assert.is_true(model:receive_message(snapshot_message(3, 34, {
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
    renderer:sync(model:descriptors())
    ring = factory:find_active("FireRing")
    assert.is_true(ring.descriptor.current_radius_m > first_radius)
    assert.are.equal(9, ring.descriptor.total_ticks)

    assert.is_true(model:receive_message(snapshot_message(4, 39)))
    renderer:sync(model:descriptors())
    assert.are.equal(0, factory.active_count)
    assert.is_true(factory.records[ring.id].destroyed)
  end)

  it("Scalpel 斩击轨迹按朝向居中显示并随效果结束销毁", function()
    local model = VisualFeedback.Model.new()
    local factory = FakeVisualFactory.new()
    local renderer = VisualFeedback.Renderer.new(factory)

    assert.is_true(model:receive_message(event_message(1, {
      {
        event_type = Protocol.EVENT_TYPES.SKILL_CAST,
        tick = 40,
        entity_id = 7,
        skill = Protocol.SKILLS.SCALPEL,
        x_m = 0,
        y_m = 0,
        heading_rad = 0,
        length_m = 10,
        width_m = 2,
        duration_ticks = 9,
      },
    })))
    renderer:sync(model:descriptors())
    local slash = factory:find_active("ScalpelSlash")
    assert.are.equal("trail", slash.descriptor.shape)
    assert.are.equal(5, slash.descriptor.x_m)
    assert.are.equal(0, slash.descriptor.y_m)
    assert.are.equal(10, slash.descriptor.length_m)
    assert.are.equal(2, slash.descriptor.width_m)
    assert.are.equal(0, slash.descriptor.origin_x_m)

    assert.is_true(model:receive_message(snapshot_message(2, 40, {
      effects = {
        {
          entity_id = 80,
          kind = Protocol.EFFECT_KINDS.SCALPEL_SLASH,
          owner_id = 7,
          x_m = 0,
          y_m = 0,
          heading_rad = 0,
          length_m = 10,
          width_m = 2,
          remaining_ticks = 9,
        },
      },
    })))
    renderer:sync(model:descriptors())
    slash = factory:find_active("ScalpelSlash")
    assert.are.equal(80, slash.descriptor.entity_id)
    assert.are.equal(10, slash.descriptor.target_x_m)

    assert.is_true(model:receive_message(snapshot_message(3, 49)))
    renderer:sync(model:descriptors())
    assert.are.equal(0, factory.active_count)
    assert.is_true(factory.records[slash.id].destroyed)
  end)

  it("AutoTurret 放置后按施放者配色显示，攻击连线随瞬时反馈结束销毁", function()
    local model = VisualFeedback.Model.new()
    local factory = FakeVisualFactory.new()
    local renderer = VisualFeedback.Renderer.new(factory)

    assert.is_true(model:receive_message(event_message(1, {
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
    renderer:sync(model:descriptors())
    assert.is_not_nil(factory:find_active("AutoTurret"))

    assert.is_true(model:receive_message(snapshot_message(2, 50, {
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
    renderer:sync(model:descriptors())
    local turret = factory:find_active("AutoTurret")
    assert.are.equal(90, turret.descriptor.entity_id)
    assert.are.equal(8, turret.descriptor.color_index)
    assert.are.same(VisualFeedback.Config.PALETTE[8].rgb, copy_table(turret.descriptor.color))
    local attack = factory:find_active("AutoTurretAttack")
    assert.are.equal("attacking", attack.descriptor.phase)
    assert.are.equal(2, attack.descriptor.origin_x_m)
    assert.are.equal(5, attack.descriptor.target_x_m)
    assert.are.equal(3, attack.descriptor.length_m)
    assert.are.equal("official://audio/5128", attack.descriptor.audio_id)

    assert.is_true(model:receive_message(snapshot_message(3, 55, {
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
    renderer:sync(model:descriptors())
    assert.is_true(factory.records[attack.id].active)
    assert.are.equal(1, factory.records[attack.id].descriptor.remaining_ticks)
    turret = factory:find_active("AutoTurret")
    assert.are.same(VisualFeedback.Config.PALETTE[12].rgb, copy_table(turret.descriptor.color))

    assert.is_true(model:receive_message(snapshot_message(4, 56, {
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
    renderer:sync(model:descriptors())
    assert.is_true(factory.records[attack.id].destroyed)
    assert.are.equal(1, factory.active_count)

    assert.is_true(model:receive_message(event_message(5, {
      {
        event_type = Protocol.EVENT_TYPES.SKILL_EXPIRE,
        tick = 57,
        entity_id = 90,
        skill = Protocol.SKILLS.AUTO_TURRET,
        x_m = 2,
        y_m = 3,
      },
    })))
    renderer:sync(model:descriptors())
    assert.are.equal(0, factory.active_count)
    assert.is_true(factory.records[turret.id].destroyed)
  end)

  it("GoldenBell 与出生保护护盾分别随状态开关创建和销毁", function()
    local model = VisualFeedback.Model.new()
    local factory = FakeVisualFactory.new()
    local renderer = VisualFeedback.Renderer.new(factory)

    assert.is_true(model:receive_message(event_message(1, {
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
    renderer:sync(model:descriptors())
    local golden = factory:find_active("GoldenBellShield")
    local protection = factory:find_active("SpawnProtectionShield")
    assert.are.equal(7, golden.descriptor.entity_id)
    assert.are.equal(7, protection.descriptor.entity_id)
    assert.are_not.same(copy_table(golden.descriptor.color), copy_table(protection.descriptor.color))

    assert.is_true(model:receive_message(snapshot_message(2, 60, {
      snakes = { snapshot_snake(7, 4, 5, 8, 300, 90) },
    })))
    renderer:sync(model:descriptors())
    assert.are.equal(2, factory.active_count)

    assert.is_true(model:receive_message(snapshot_message(3, 61, {
      snakes = { snapshot_snake(7, 4, 5, 8, 0, 80) },
    })))
    renderer:sync(model:descriptors())
    assert.is_true(factory.records[golden.id].destroyed)
    protection = factory:find_active("SpawnProtectionShield")
    assert.are.equal(80, protection.descriptor.remaining_ticks)
    assert.are.equal(1, factory.active_count)

    assert.is_true(model:receive_message(snapshot_message(4, 62, {
      snakes = { snapshot_snake(7, 4, 5, 8, 0, 0) },
    })))
    renderer:sync(model:descriptors())
    assert.are.equal(0, factory.active_count)
    assert.is_true(factory.records[protection.id].destroyed)
  end)

  it("DisguiseMine 的占位渲染外观与 Food5 完全一致并随快照消失", function()
    local model = VisualFeedback.Model.new()
    local factory = FakeVisualFactory.new()
    local renderer = VisualFeedback.Renderer.new(factory)
    local food5 = copy_table(model:appearance("Food5"))

    assert.is_true(model:receive_message(snapshot_message(1, 70, {
      placed = {
        {
          entity_id = 95,
          kind = Protocol.PLACED_KINDS.DISGUISE_MINE,
          owner_id = 7,
          color_index = 8,
          x_m = 6,
          y_m = 7,
          radius_m = 0,
          remaining_ticks = 1800,
          activation_ticks = 0,
          disguise_as = Protocol.PICKUP_KINDS.FOOD5,
        },
      },
    })))
    renderer:sync(model:descriptors())
    local mine = factory:find_active("DisguiseMine")
    assert.are.equal("Food5", mine.descriptor.appearance_key)
    assert.are.equal("Food5", mine.descriptor.disguised_as)
    assert.are.equal(food5.shape, mine.descriptor.shape)
    assert.are.equal(food5.mesh_id, mine.descriptor.mesh_id)
    assert.are.equal(food5.fallback_mesh_id, mine.descriptor.fallback_mesh_id)
    assert.are.equal(food5.material_key, mine.descriptor.material_key)
    assert.are.equal(food5.skin_mode, mine.descriptor.skin_mode)
    assert.are.equal(food5.alpha, mine.descriptor.alpha)
    assert.are.equal(food5.diameter_m, mine.descriptor.scale_x_m)
    assert.are.equal(food5.center_height_m, mine.descriptor.height_m)
    assert.are.same(copy_table(food5.color), copy_table(mine.descriptor.color))

    assert.is_true(model:receive_message(snapshot_message(2, 71)))
    renderer:sync(model:descriptors())
    assert.are.equal(0, factory.active_count)
    assert.is_true(factory.records[mine.id].destroyed)
  end)
end)

describe("client 双渲染流描述符隔离与生命周期回收", function()
  it("实体流与技能表现流分配相同描述符 ID 时可共用工厂同时显示并分别回收", function()
    local shared_factory = FakeVisualFactory.new()
    local entity_model = VisualFeedback.EntityModel.new()
    local entity_renderer = VisualFeedback.Renderer.new(shared_factory)
    local visual_model = VisualFeedback.Model.new()
    local visual_renderer = VisualFeedback.Renderer.new(shared_factory)

    local snake = snapshot_snake(7, 4, 5, 8, 300, 0)
    snake.segments = {}
    local snap1 = snapshot_message(1, 60, { snakes = { snake } })
    local entity_descriptors = entity_model:sync(snap1)
    assert.is_true(visual_model:receive_message(snap1))
    local visual_descriptors = visual_model:descriptors()
    assert.are.equal(1, #entity_descriptors)
    assert.are.equal(1, #visual_descriptors)
    assert.are.equal(1, entity_descriptors[1].id)
    assert.are.equal(1, visual_descriptors[1].id)

    entity_renderer:sync(entity_descriptors)
    visual_renderer:sync(visual_descriptors)
    assert.are.equal(1, entity_renderer:active_count())
    assert.are.equal(1, visual_renderer:active_count())
    assert.are.equal(2, shared_factory.active_count)
    local head = shared_factory:find_active("SnakeHead")
    local shield = shared_factory:find_active("GoldenBellShield")
    assert.are_not.equal(head, shield)
    assert.are.equal(head.id, shield.id)

    local moved_snake = snapshot_snake(7, 6, 5, 8, 0, 0)
    moved_snake.segments = {}
    local snap2 = snapshot_message(2, 63, { snakes = { moved_snake } })
    entity_renderer:sync(entity_model:sync(snap2))
    assert.is_true(visual_model:receive_message(snap2))
    visual_renderer:sync(visual_model:descriptors())
    assert.are.equal(1, entity_renderer:active_count())
    assert.are.equal(0, visual_renderer:active_count())
    assert.are.equal(1, shared_factory.active_count)
    assert.is_true(shield.destroyed)
    assert.is_false(head.destroyed)
    assert.is_true(head.active)
    assert.are.equal(6, head.descriptor.x_m)

    local factory2 = FakeVisualFactory.new()
    local entity_model2 = VisualFeedback.EntityModel.new()
    local entity_renderer2 = VisualFeedback.Renderer.new(factory2)
    local visual_model2 = VisualFeedback.Model.new()
    local visual_renderer2 = VisualFeedback.Renderer.new(factory2)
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
    local entity_desc2 = entity_model2:sync(both_snap)
    assert.is_true(visual_model2:receive_message(both_snap))
    local visual_desc2 = visual_model2:descriptors()
    assert.are.equal(1, entity_desc2[1].id)
    assert.are.equal(1, visual_desc2[1].id)
    entity_renderer2:sync(entity_desc2)
    visual_renderer2:sync(visual_desc2)
    assert.are.equal(2, factory2.active_count)
    local head2 = factory2:find_active("SnakeHead")
    local mine = factory2:find_active("DisguiseMine")

    local mine_only_snap = snapshot_message(2, 73, { placed = { mine_placed } })
    entity_renderer2:sync(entity_model2:sync(mine_only_snap))
    assert.is_true(visual_model2:receive_message(mine_only_snap))
    visual_renderer2:sync(visual_model2:descriptors())
    assert.are.equal(0, entity_renderer2:active_count())
    assert.are.equal(1, visual_renderer2:active_count())
    assert.are.equal(1, factory2.active_count)
    assert.is_true(head2.destroyed)
    assert.is_false(mine.destroyed)
    assert.is_true(mine.active)

    local empty_snap = snapshot_message(3, 76)
    assert.is_true(visual_model2:receive_message(empty_snap))
    visual_renderer2:sync(visual_model2:descriptors())
    assert.are.equal(0, visual_renderer2:active_count())
    assert.are.equal(0, factory2.active_count)
    assert.is_true(mine.destroyed)
    assert.are.equal(2, factory2.destroy_count)
  end)

  it("双渲染流共用工厂时分别 dispose 只释放各自句柄且不互相干扰", function()
    local shared_factory = FakeVisualFactory.new()
    local entity_model = VisualFeedback.EntityModel.new()
    local entity_renderer = VisualFeedback.Renderer.new(shared_factory)
    local visual_model = VisualFeedback.Model.new()
    local visual_renderer = VisualFeedback.Renderer.new(shared_factory)

    local snap1 = snapshot_message(1, 60, {
      snakes = { snapshot_snake(7, 4, 5, 8, 300, 90) },
    })
    entity_renderer:sync(entity_model:sync(snap1))
    assert.is_true(visual_model:receive_message(snap1))
    visual_renderer:sync(visual_model:descriptors())
    assert.are.equal(2, entity_renderer:active_count())
    assert.are.equal(2, visual_renderer:active_count())
    assert.are.equal(4, shared_factory.active_count)
    local head = shared_factory:find_active("SnakeHead")
    local segment = shared_factory:find_active("SnakeSegment")
    local golden = shared_factory:find_active("GoldenBellShield")
    local protection = shared_factory:find_active("SpawnProtectionShield")

    assert.is_true(entity_renderer:dispose())
    assert.are.equal(0, entity_renderer:active_count())
    assert.are.equal(2, visual_renderer:active_count())
    assert.are.equal(2, shared_factory.active_count)
    assert.are.equal(2, shared_factory.destroy_count)
    assert.is_true(head.destroyed)
    assert.is_true(segment.destroyed)
    assert.is_false(golden.destroyed)
    assert.is_false(protection.destroyed)

    local snap2 = snapshot_message(2, 63, {
      snakes = { snapshot_snake(7, 8, 5, 8, 297, 87) },
    })
    assert.is_true(visual_model:receive_message(snap2))
    visual_renderer:sync(visual_model:descriptors())
    assert.are.equal(8, golden.descriptor.x_m)
    assert.are.equal(2, shared_factory.active_count)

    assert.is_true(visual_renderer:dispose())
    assert.is_true(entity_renderer:dispose())
    assert.is_true(visual_renderer:dispose())
    assert.are.equal(0, visual_renderer:active_count())
    assert.are.equal(0, shared_factory.active_count)
    assert.are.equal(4, shared_factory.destroy_count)
    assert.is_true(golden.destroyed)
    assert.is_true(protection.destroyed)
  end)
end)

local function install_fake_world(fake)
  fake.enums.SkinSlotIndex = { ALL = 0, SLOT_1 = 1 }
  fake.enums.ModelColorIndex = { MODEL_COLOR_1 = 1 }
  local world = {
    created = {},
    destroy_count = 0,
    vector3_calls = 0,
    color3_calls = 0,
    cframe_lookalong_calls = 0,
    fail_meshes = {},
    camera = {
      Mode = nil,
      Pitch = 0,
      Distance = 0,
      Focus = nil,
      Position = nil,
      CFrame = nil,
    },
  }
  local previous_world = _G.World
  local previous_vector3 = _G.Vector3
  local previous_color3 = _G.Color3
  local previous_cframe = _G.CFrame
  _G.Vector3 = {
    New = function(x, y, z)
      world.vector3_calls = world.vector3_calls + 1
      return { x = x, y = y, z = z }
    end,
  }
  _G.Color3 = {
    FromRGB = function(r, g, b)
      world.color3_calls = world.color3_calls + 1
      return { r = r, g = g, b = b }
    end,
  }
  _G.CFrame = {
    LookAlong = function(position, direction, up)
      world.cframe_lookalong_calls = world.cframe_lookalong_calls + 1
      return { position = position, direction = direction, up = up }
    end,
  }
  _G.World = {
    CurrentCamera = world.camera,
    CreateUnit = function(_, unit_type, values)
      local unit = {
        unit_type = unit_type,
        values = values,
        mesh_attempts = {},
        mesh_id = nil,
        color_calls = {},
        destroyed = false,
        destroy_calls = 0,
        Position = values.Position,
        Scale = values.Scale,
        ModelVisible = values.ModelVisible,
        ModelAlpha = 1,
      }
      function unit:SetRenderMeshWithDefaultSkin(mesh_id)
        self.mesh_attempts[#self.mesh_attempts + 1] = mesh_id
        if world.fail_meshes[mesh_id] then
          error("missing mesh: " .. tostring(mesh_id))
        end
        self.mesh_id = mesh_id
      end
      function unit:SetSlotModelColor(slot, color_index, color)
        self.color_calls[#self.color_calls + 1] = {
          slot = slot,
          color_index = color_index,
          color = color,
        }
      end
      function unit:Destroy()
        self.destroy_calls = self.destroy_calls + 1
        if not self.destroyed then
          self.destroyed = true
          world.destroy_count = world.destroy_count + 1
        end
      end
      world.created[#world.created + 1] = unit
      return unit
    end,
  }
  local function restore()
    _G.World = previous_world
    _G.Vector3 = previous_vector3
    _G.Color3 = previous_color3
    _G.CFrame = previous_cframe
  end
  return world, restore
end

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
    world, restore_world = install_fake_world(fake)
    assert.is_true(ClientApp.Bootstrap.init())
    local factory = assert(ClientApp.Bootstrap.create_visual_factory({ meters_to_units = 2 }))
    assert.is_not_nil(ClientApp.Bootstrap.create_visual_renderer(factory))
    assert.is_not_nil(ClientApp.Bootstrap.visual_model())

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
    assert.are.same({ x = 20, y = 0.1, z = 20 }, warning_unit.Scale)
    assert.are.equal(1, #warning_unit.color_calls)
    assert.are.same({ r = 255, g = 72, b = 72 }, warning_unit.color_calls[1].color)
    assert.are.equal(0, warning_unit.color_calls[1].slot)
    assert.are.equal(1, warning_unit.color_calls[1].color_index)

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
    assert.are.equal("official://mesh/54670", world.created[3].mesh_id)

    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(assert(Protocol.encode(snapshot_message(4, 18))))
    assert.is_true(world.created[3].destroyed)
    assert.are.equal(3, world.destroy_count)
  end)

  it("缺失资源时宿主工厂回退到基础几何占位模型", function()
    local world
    world, restore_world = install_fake_world(fake)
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
    assert.is_not_nil(ClientApp.Bootstrap.create_visual_renderer(factory))

    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(assert(Protocol.encode(snapshot_message(1, 70, {
      placed = {
        {
          entity_id = 95,
          kind = Protocol.PLACED_KINDS.DISGUISE_MINE,
          owner_id = 7,
          color_index = 8,
          x_m = 6,
          y_m = 7,
          radius_m = 0,
          remaining_ticks = 1800,
          activation_ticks = 0,
          disguise_as = Protocol.PICKUP_KINDS.FOOD5,
        },
      },
    }))))
    assert.are.equal(1, #world.created)
    local unit = world.created[1]
    assert.are.same({ "custom://missing-food5", "official://mesh/54402" }, unit.mesh_attempts)
    assert.are.equal("official://mesh/54402", unit.mesh_id)
  end)

  it("缺少 World 时安全返回视觉工厂不可用", function()
    local previous_world = _G.World
    _G.World = nil
    local factory, err = ClientApp.Bootstrap.create_visual_factory()
    _G.World = previous_world
    assert.is_nil(factory)
    assert.are.equal("visual_unavailable", err)
  end)

  it("Bootstrap.dispose 销毁全部活跃占位渲染单位", function()
    local world
    world, restore_world = install_fake_world(fake)
    assert.is_true(ClientApp.Bootstrap.init())
    local factory = assert(ClientApp.Bootstrap.create_visual_factory())
    assert.is_not_nil(ClientApp.Bootstrap.create_visual_renderer(factory))
    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(assert(Protocol.encode(snapshot_message(1, 60, {
      snakes = { snapshot_snake(7, 4, 5, 8, 300, 90) },
    }))))
    assert.are.equal(2, #world.created)
    assert.is_true(ClientApp.Bootstrap.dispose())
    assert.are.equal(2, world.destroy_count)
    assert.is_true(world.created[1].destroyed)
    assert.is_true(world.created[2].destroyed)
  end)

  it("Bootstrap 双渲染流分配相同描述符 ID 时同时显示、分别回收，并保持相机同步", function()
    local world
    world, restore_world = install_fake_world(fake)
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
    assert.is_true(ClientApp.Bootstrap.advance(CLIENT_FRAME_DT_S))
    assert.is_not_nil(world.camera.CFrame)

    local visual_descriptors = ClientApp.Bootstrap.visual_model():descriptors()
    assert.are.equal(1, visual_descriptors[1].id)
    assert.are.equal(3, #world.created)
    assert.are.equal(0, world.destroy_count)

    local shield_mesh_id = VisualFeedback.Config.MODELS.GoldenBellShield
    local head_unit = nil
    local shield_unit = nil
    local mine_unit = nil
    for i = 1, #world.created do
      local unit = world.created[i]
      assert.is_false(unit.destroyed)
      if unit.mesh_id == shield_mesh_id then
        shield_unit = unit
      elseif unit.Position.x == 4 and unit.Position.z == 5 then
        head_unit = unit
      elseif unit.Position.x == 10 and unit.Position.z == 12 then
        mine_unit = unit
      end
    end
    assert.is_not_nil(head_unit)
    assert.is_not_nil(shield_unit)
    assert.is_not_nil(mine_unit)
    assert.are.same(VisualFeedback.Config.PALETTE[snake.color_index].rgb, head_unit.color_calls[1].color)
    assert.are.same(VisualFeedback.Config.APPEARANCE.GoldenBellShield.color, shield_unit.color_calls[1].color)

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
      assert.is_true(ClientApp.Bootstrap.advance(CLIENT_FRAME_DT_S))
    end
    assert.is_true(shield_unit.destroyed)
    assert.are.equal(1, shield_unit.destroy_calls)
    assert.is_false(head_unit.destroyed)
    assert.is_false(mine_unit.destroyed)
    assert.is_true(head_unit.Position.x > 4)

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

  it("Bootstrap.dispose 释放实体流与技能表现流全部句柄且互不干扰", function()
    local world
    world, restore_world = install_fake_world(fake)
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
    assert.is_true(ClientApp.Bootstrap.advance(1 / 60))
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

  it("稳态帧复用预分配 Vector3，仅按 SE API 限制保留 CFrame.LookAlong 构造", function()
    local world
    world, restore_world = install_fake_world(fake)
    local account_token = Kernel.AccountToken.encode("acc-7")
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-7" }))
    local factory = assert(ClientApp.Bootstrap.create_visual_factory())
    assert.is_not_nil(ClientApp.Bootstrap.create_visual_renderer(factory))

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
    assert.is_true(ClientApp.Bootstrap.advance(1 / 60))
    assert.is_not_nil(world.camera.CFrame)
    local vector_calls_before = world.vector3_calls
    local cframe_calls_before = world.cframe_lookalong_calls
    assert.is_true(vector_calls_before > 0)
    assert.are.equal(1, cframe_calls_before)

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
      assert.is_true(ClientApp.Bootstrap.advance(1 / 60))
    end
    assert.are.equal(vector_calls_before, world.vector3_calls)
    assert.are.equal(cframe_calls_before + 10, world.cframe_lookalong_calls)

    local file = assert(io.open("docs/evidence/final-review/README.md", "rb"))
    local evidence = file:read("*a")
    file:close()
    assert.is_truthy(evidence:find("CFrame.LookAlong", 1, true))
    assert.is_truthy(evidence:find("阻塞", 1, true))
  end)
end)
