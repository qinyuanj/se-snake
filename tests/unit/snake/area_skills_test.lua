local Core = require("tests.support.player_core")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Helpers = require("tests.support.arena_test_helpers")

local Config = Kernel.Config

local EPSILON = Helpers.EPSILON
local SPAWN_TICK = Helpers.SPAWN_TICK
local NATURAL_SPAWN_INTERVAL_TICKS = Helpers.NATURAL_SPAWN_INTERVAL_TICKS
local BASE_STEP_M = Helpers.BASE_STEP_M
local SPAWN_PROTECTION_TICKS = Helpers.SPAWN_PROTECTION_TICKS
local HALF_WIDTH_M = Config.ARENA.WIDTH_M / 2
local HALF_HEIGHT_M = Config.ARENA.HEIGHT_M / 2

local INK_BOMB_ROLL = 801
local FIRE_RING_ROLL = 821
local GOLDEN_BELL_ROLL = 901

local build_rng = Helpers.build_rng
local step_to = Helpers.step_to
local submit_cast = Helpers.submit_cast
local snake_position_after_moves = Helpers.snake_position_after_moves
local find_snake = Helpers.find_snake
local round_trip_events = Helpers.round_trip_events
local round_trip_snapshot = Helpers.round_trip_snapshot
local distance_between = Helpers.distance_between

local function submit_spawns(sim, accounts, spawns)
  Helpers.submit_spawns(sim, accounts, nil, SPAWN_TICK)
  assert.are.equal(SPAWN_TICK, sim:step())
  sim:drain_events()
  assert.are.equal(#spawns, #sim:snapshot().snakes)
end

describe("server.arena 公开门面：InkBomb 与 FireRing", function()
  it("InkBomb 落点按前方 20 m 钳制在战场内，预警事件与 18 tick 飞行快照可观察", function()
    local heading_rad = math.pi / 4
    local caster_spawn = { x_m = 88, y_m = 88, heading_rad = heading_rad }
    local pickup_x_m, pickup_y_m = snake_position_after_moves(caster_spawn, NATURAL_SPAWN_INTERVAL_TICKS)
    local rng = build_rng({ caster_spawn }, {
      [1] = { roll = INK_BOMB_ROLL, x_m = pickup_x_m, y_m = pickup_y_m },
    })
    local sim = Core.Simulation.new({ rng = rng })
    submit_spawns(sim, { "acc-caster" }, { caster_spawn })

    step_to(sim, NATURAL_SPAWN_INTERVAL_TICKS + 1)
    local holding = find_snake(sim:snapshot(), "acc-caster")
    assert.are.equal(Protocol.SKILLS.INK_BOMB, holding.held_skill)
    sim:drain_events()

    local cast_tick = NATURAL_SPAWN_INTERVAL_TICKS + 2
    local launch_x_m = holding.x_m
    local launch_y_m = holding.y_m
    submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.INK_BOMB, cast_tick)
    assert.are.equal(cast_tick, sim:step())

    local snapshot = sim:snapshot()
    local caster = find_snake(snapshot, "acc-caster")
    assert.are.equal(holding.entity_id, caster.entity_id)
    assert.is_nil(caster.held_skill)
    assert.are.equal(1, #snapshot.projectiles)
    local projectile = snapshot.projectiles[1]
    assert.are.equal("integer", math.type(projectile.entity_id))
    assert.are.equal(Protocol.PROJECTILE_KINDS.INK_BOMB, projectile.kind)
    assert.are.equal(caster.entity_id, projectile.owner_id)
    assert.is_near(launch_x_m, projectile.x_m, EPSILON)
    assert.is_near(launch_y_m, projectile.y_m, EPSILON)
    assert.are.equal(HALF_WIDTH_M, projectile.target_x_m)
    assert.are.equal(HALF_HEIGHT_M, projectile.target_y_m)
    assert.are.equal(Config.SKILLS.InkBomb.RADIUS_M, projectile.radius_m)
    assert.are.equal(18, projectile.remaining_ticks)
    assert.are.equal("integer", math.type(projectile.remaining_ticks))

    local events = sim:drain_events()
    assert.are.equal(1, #events)
    local cast_event = events[1]
    assert.are.equal(Protocol.EVENT_TYPES.SKILL_CAST, cast_event.event_type)
    assert.are.equal(cast_tick, cast_event.tick)
    assert.are.equal(caster.entity_id, cast_event.entity_id)
    assert.are.equal(Protocol.SKILLS.INK_BOMB, cast_event.skill)
    assert.is_near(launch_x_m, cast_event.x_m, EPSILON)
    assert.is_near(launch_y_m, cast_event.y_m, EPSILON)
    assert.is_near(heading_rad, cast_event.heading_rad, EPSILON)
    assert.are.equal(HALF_WIDTH_M, cast_event.target_x_m)
    assert.are.equal(HALF_HEIGHT_M, cast_event.target_y_m)
    assert.are.equal(Config.SKILLS.InkBomb.RADIUS_M, cast_event.radius_m)
    assert.are.equal(18, cast_event.duration_ticks)
    assert.are.same(events, round_trip_events(events))

    local encoded_snapshot = round_trip_snapshot(snapshot, 1)
    assert.are.equal(1, #encoded_snapshot.projectiles)
    assert.are.equal(Protocol.PROJECTILE_KINDS.INK_BOMB, encoded_snapshot.projectiles[1].kind)
    assert.are.equal(HALF_WIDTH_M, encoded_snapshot.projectiles[1].target_x_m)
    assert.are.equal(HALF_HEIGHT_M, encoded_snapshot.projectiles[1].target_y_m)

    step_to(sim, cast_tick + 17)
    local in_flight = sim:snapshot()
    assert.are.equal(1, #in_flight.projectiles)
    assert.are.equal(1, in_flight.projectiles[1].remaining_ticks)
    assert.is_near(HALF_WIDTH_M, in_flight.projectiles[1].target_x_m, EPSILON)
    assert.is_near(HALF_HEIGHT_M, in_flight.projectiles[1].target_y_m, EPSILON)
    assert.are.same({}, sim:drain_events())

    step_to(sim, cast_tick + 18)
    local exploded = sim:snapshot()
    assert.are.same({}, exploded.projectiles)
    assert.are.same({}, exploded.effects)
    assert.are.same({}, sim:drain_events())
    assert.is_not_nil(find_snake(exploded, "acc-caster"))
  end)

  it("InkBomb 爆炸击杀 5 m 内敌方蛇头并归属释放者，不伤自身与仅蛇身入圈者", function()
    -- 释放者贴边界钳制落点至 (100, 0)，爆炸时自身处于 5 m 半径内以真实验证不伤自身。
    local cast_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS
    local explosion_tick = cast_tick + 18
    local moves_at_explosion = explosion_tick - SPAWN_TICK
    local caster_spawn = { x_m = 63, y_m = 0, heading_rad = 0 }
    local inside_heading = -math.pi / 3
    local inside_spawn = {
      x_m = 96 - math.cos(inside_heading) * BASE_STEP_M * moves_at_explosion,
      y_m = 0 - math.sin(inside_heading) * BASE_STEP_M * moves_at_explosion,
      heading_rad = inside_heading,
    }
    local body_only_heading = math.pi / 2 - 0.35
    local body_only_spawn = {
      x_m = 99.0 - math.cos(body_only_heading) * BASE_STEP_M * moves_at_explosion,
      y_m = 5.3 - math.sin(body_only_heading) * BASE_STEP_M * moves_at_explosion,
      heading_rad = body_only_heading,
    }
    local pickup_x_m, pickup_y_m = snake_position_after_moves(caster_spawn, NATURAL_SPAWN_INTERVAL_TICKS)
    local rng = build_rng(
      { caster_spawn, inside_spawn, body_only_spawn },
      {
        [1] = { roll = INK_BOMB_ROLL, x_m = pickup_x_m, y_m = pickup_y_m },
      }
    )
    local sim = Core.Simulation.new({ rng = rng })
    submit_spawns(
      sim,
      { "acc-caster", "acc-inside", "acc-body-only" },
      { caster_spawn, inside_spawn, body_only_spawn }
    )

    step_to(sim, NATURAL_SPAWN_INTERVAL_TICKS + 1)
    local holding = find_snake(sim:snapshot(), "acc-caster")
    assert.are.equal(Protocol.SKILLS.INK_BOMB, holding.held_skill)
    sim:drain_events()

    local caster_moves_at_cast = (cast_tick - 1) - SPAWN_TICK
    local launch_x_m, launch_y_m = snake_position_after_moves(caster_spawn, caster_moves_at_cast)
    local distance_m = Config.SKILLS.InkBomb.CAST_DISTANCE_M
    local target_x_m = math.min(HALF_WIDTH_M, launch_x_m + math.cos(caster_spawn.heading_rad) * distance_m)
    local target_y_m = launch_y_m + math.sin(caster_spawn.heading_rad) * distance_m
    assert.is_near(HALF_WIDTH_M, target_x_m, EPSILON)
    submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.INK_BOMB, cast_tick)
    step_to(sim, cast_tick)
    local cast_snapshot = sim:snapshot()
    assert.are.equal(1, #cast_snapshot.projectiles)
    assert.is_near(target_x_m, cast_snapshot.projectiles[1].target_x_m, EPSILON)
    assert.is_near(target_y_m, cast_snapshot.projectiles[1].target_y_m, EPSILON)
    local cast_events = sim:drain_events()
    assert.are.equal(1, #cast_events)
    assert.are.equal(Protocol.EVENT_TYPES.SKILL_CAST, cast_events[1].event_type)
    assert.is_near(target_x_m, cast_events[1].target_x_m, EPSILON)
    assert.is_near(target_y_m, cast_events[1].target_y_m, EPSILON)

    step_to(sim, explosion_tick - 1)
    local snapshot_before = sim:snapshot()
    local caster_before = find_snake(snapshot_before, "acc-caster")
    local inside_before = find_snake(snapshot_before, "acc-inside")
    local body_only_before = find_snake(snapshot_before, "acc-body-only")
    assert.is_not_nil(caster_before)
    assert.is_not_nil(inside_before)
    assert.is_not_nil(body_only_before)
    assert.are.equal(0, caster_before.buffs.protection_ticks)
    assert.are.equal(0, inside_before.buffs.protection_ticks)
    assert.are.equal(0, body_only_before.buffs.protection_ticks)
    assert.are.equal(1, #snapshot_before.projectiles)
    assert.are.same({}, sim:drain_events())

    assert.are.equal(explosion_tick, sim:step())
    local snapshot_after = sim:snapshot()
    assert.are.same({}, snapshot_after.projectiles)
    local caster_after = find_snake(snapshot_after, "acc-caster")
    local body_only_after = find_snake(snapshot_after, "acc-body-only")
    assert.is_not_nil(caster_after)
    assert.is_true(
      distance_between(caster_after, { x_m = target_x_m, y_m = target_y_m }) < Config.SKILLS.InkBomb.RADIUS_M,
      "释放者自身必须位于 5 m 爆炸圈内以验证不伤自身"
    )
    assert.is_nil(find_snake(snapshot_after, "acc-inside"))
    assert.is_not_nil(body_only_after)
    assert.is_true(
      distance_between(body_only_after, { x_m = target_x_m, y_m = target_y_m }) > Config.SKILLS.InkBomb.RADIUS_M
    )
    assert.is_true(
      distance_between(body_only_after.segments[1], { x_m = target_x_m, y_m = target_y_m })
        < Config.SKILLS.InkBomb.RADIUS_M
    )

    local events = sim:drain_events()
    assert.are.equal(4, #events)
    local death_x_m = inside_before.x_m + math.cos(inside_heading) * BASE_STEP_M
    local death_y_m = inside_before.y_m + math.sin(inside_heading) * BASE_STEP_M
    assert.are.equal(Protocol.EVENT_TYPES.DEATH, events[1].event_type)
    assert.are.equal(explosion_tick, events[1].tick)
    assert.are.equal(inside_before.entity_id, events[1].entity_id)
    assert.are.equal(Protocol.DEATH_CAUSES.INK_BOMB, events[1].cause)
    assert.are.equal(caster_before.entity_id, events[1].killer_id)
    assert.is_near(death_x_m, events[1].x_m, EPSILON)
    assert.is_near(death_y_m, events[1].y_m, EPSILON)
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.KILL,
      tick = explosion_tick,
      killer_id = caster_before.entity_id,
      victim_id = inside_before.entity_id,
      cause = Protocol.DEATH_CAUSES.INK_BOMB,
    }, events[2])
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.LEADERBOARD_DELTA,
      tick = explosion_tick,
      board = Protocol.LEADERBOARD_BOARDS.KILLS,
      account_id = "acc-caster",
      delta = 1,
    }, events[3])
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.DROP,
      tick = explosion_tick,
      pickup_kind = Protocol.PICKUP_KINDS.FOOD10,
      source_entity_id = inside_before.entity_id,
      pickup_id = events[4].pickup_id,
      x_m = events[4].x_m,
      y_m = events[4].y_m,
    }, events[4])
    assert.are.same(events, round_trip_events(events))
    assert.is_near(target_y_m, death_y_m, EPSILON)
  end)

  it("FireRing 释放瞬间击杀 5 m 内敌方蛇头并归属释放者，产出 9 tick 扩散 effect 与事件", function()
    local caster_spawn = { x_m = 0, y_m = 0, heading_rad = 0 }
    local inside_spawn = { x_m = 0, y_m = 5.5, heading_rad = -0.05 }
    local cast_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS
    local moves_before_cast = (cast_tick - 1) - SPAWN_TICK
    local caster_x_at_cast_m = caster_spawn.x_m
      + math.cos(caster_spawn.heading_rad) * BASE_STEP_M * moves_before_cast
    local body_only_heading_rad = math.pi / 2
    local body_only_head_outside_m = Config.SKILLS.FireRing.RADIUS_M + 0.3
    local body_only_spawn = {
      x_m = caster_x_at_cast_m - math.cos(body_only_heading_rad) * BASE_STEP_M * moves_before_cast,
      y_m = body_only_head_outside_m - math.sin(body_only_heading_rad) * BASE_STEP_M * moves_before_cast,
      heading_rad = body_only_heading_rad,
    }
    local pickup_x_m, pickup_y_m = snake_position_after_moves(caster_spawn, NATURAL_SPAWN_INTERVAL_TICKS)
    local rng = build_rng(
      { caster_spawn, inside_spawn, body_only_spawn },
      {
        [1] = { roll = FIRE_RING_ROLL, x_m = pickup_x_m, y_m = pickup_y_m },
      }
    )
    local sim = Core.Simulation.new({ rng = rng })
    submit_spawns(
      sim,
      { "acc-caster", "acc-inside", "acc-body-only" },
      { caster_spawn, inside_spawn, body_only_spawn }
    )

    step_to(sim, NATURAL_SPAWN_INTERVAL_TICKS + 1)
    local holding = find_snake(sim:snapshot(), "acc-caster")
    assert.are.equal(Protocol.SKILLS.FIRE_RING, holding.held_skill)
    sim:drain_events()

    step_to(sim, cast_tick - 1)
    local before_cast = sim:snapshot()
    local caster_before = find_snake(before_cast, "acc-caster")
    local inside_before = find_snake(before_cast, "acc-inside")
    local body_only_before = find_snake(before_cast, "acc-body-only")
    assert.are.equal(1, caster_before.buffs.protection_ticks)
    assert.is_not_nil(inside_before)
    assert.is_not_nil(body_only_before)
    local inside_distance_m = math.sqrt(
      (inside_before.x_m - caster_before.x_m) ^ 2 + (inside_before.y_m - caster_before.y_m) ^ 2
    )
    local head_distance_m = math.sqrt(
      (body_only_before.x_m - caster_before.x_m) ^ 2
        + (body_only_before.y_m - caster_before.y_m) ^ 2
    )
    local segment_distance_m = math.sqrt(
      (body_only_before.segments[1].x_m - caster_before.x_m) ^ 2
        + (body_only_before.segments[1].y_m - caster_before.y_m) ^ 2
    )
    assert.is_true(inside_distance_m < Config.SKILLS.FireRing.RADIUS_M)
    assert.is_true(head_distance_m > Config.SKILLS.FireRing.RADIUS_M)
    assert.is_true(segment_distance_m < Config.SKILLS.FireRing.RADIUS_M)
    sim:drain_events()

    submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.FIRE_RING, cast_tick)
    assert.are.equal(cast_tick, sim:step())

    local snapshot = sim:snapshot()
    local caster = find_snake(snapshot, "acc-caster")
    assert.is_not_nil(caster)
    assert.is_nil(caster.held_skill)
    assert.is_not_nil(find_snake(snapshot, "acc-body-only"))
    assert.is_nil(find_snake(snapshot, "acc-inside"))
    assert.are.same({}, snapshot.projectiles)
    assert.are.equal(1, #snapshot.effects)
    local effect = snapshot.effects[1]
    assert.are.equal("integer", math.type(effect.entity_id))
    assert.are.equal(Protocol.EFFECT_KINDS.FIRE_RING, effect.kind)
    assert.are.equal(caster.entity_id, effect.owner_id)
    assert.is_near(caster_before.x_m, effect.x_m, EPSILON)
    assert.is_near(caster_before.y_m, effect.y_m, EPSILON)
    assert.are.equal(Config.SKILLS.FireRing.RADIUS_M, effect.radius_m)
    assert.are.equal(9, effect.remaining_ticks)
    assert.are.equal("integer", math.type(effect.remaining_ticks))

    local events = sim:drain_events()
    assert.are.equal(5, #events)
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.SKILL_CAST,
      tick = cast_tick,
      entity_id = caster.entity_id,
      skill = Protocol.SKILLS.FIRE_RING,
      x_m = caster_before.x_m,
      y_m = caster_before.y_m,
      heading_rad = caster_before.heading_rad,
      radius_m = Config.SKILLS.FireRing.RADIUS_M,
      duration_ticks = 9,
    }, events[1])
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.DEATH,
      tick = cast_tick,
      entity_id = inside_before.entity_id,
      cause = Protocol.DEATH_CAUSES.FIRE_RING,
      killer_id = caster.entity_id,
      x_m = inside_before.x_m,
      y_m = inside_before.y_m,
    }, events[2])
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.KILL,
      tick = cast_tick,
      killer_id = caster.entity_id,
      victim_id = inside_before.entity_id,
      cause = Protocol.DEATH_CAUSES.FIRE_RING,
    }, events[3])
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.LEADERBOARD_DELTA,
      tick = cast_tick,
      board = Protocol.LEADERBOARD_BOARDS.KILLS,
      account_id = "acc-caster",
      delta = 1,
    }, events[4])
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.DROP,
      tick = cast_tick,
      pickup_kind = Protocol.PICKUP_KINDS.FOOD10,
      source_entity_id = inside_before.entity_id,
      pickup_id = events[5].pickup_id,
      x_m = events[5].x_m,
      y_m = events[5].y_m,
    }, events[5])
    assert.are.same(events, round_trip_events(events))

    local encoded_snapshot = round_trip_snapshot(snapshot, 1)
    assert.are.equal(1, #encoded_snapshot.effects)
    assert.are.equal(Protocol.EFFECT_KINDS.FIRE_RING, encoded_snapshot.effects[1].kind)
    assert.are.equal(9, encoded_snapshot.effects[1].remaining_ticks)

    step_to(sim, cast_tick + 8)
    local expanding = sim:snapshot()
    assert.are.equal(1, #expanding.effects)
    assert.are.equal(1, expanding.effects[1].remaining_ticks)
    assert.are.same({}, sim:drain_events())

    step_to(sim, cast_tick + 9)
    local finished = sim:snapshot()
    assert.are.same({}, finished.effects)
    assert.are.same({}, sim:drain_events())
  end)

  it("出生保护期间 InkBomb 与 FireRing 均不造成击杀", function()
    local radius_m = Config.SKILLS.FireRing.RADIUS_M
    -- acc-protected 在第 3 拍出生（早于第 6 拍自然刷新），第 91/92 拍时仍受保护而对照组已失保护。
    local protected_spawn_tick = SPAWN_TICK + 3
    local fire_cast_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS + 1
    local caster_spawn = { x_m = -40, y_m = 0, heading_rad = 0 }
    local caster_at_fire_x, caster_at_fire_y = snake_position_after_moves(caster_spawn, fire_cast_tick - SPAWN_TICK - 1)
    -- 同圈放置无保护对照组与受出生保护敌方，避免免疫断言空转。
    local unprotected_fire_spawn = {
      x_m = caster_at_fire_x,
      y_m = caster_at_fire_y + 3.0 + BASE_STEP_M * (fire_cast_tick - SPAWN_TICK - 1),
      heading_rad = -math.pi / 2,
    }
    local protected_fire_spawn = {
      x_m = caster_at_fire_x,
      y_m = caster_at_fire_y - 3.0 - BASE_STEP_M * (fire_cast_tick - protected_spawn_tick - 1),
      heading_rad = math.pi / 2,
    }
    local fire_ring_pickup_x_m, fire_ring_pickup_y_m = snake_position_after_moves(
      caster_spawn,
      NATURAL_SPAWN_INTERVAL_TICKS
    )
    local fire_ring_sim = Core.Simulation.new({
      rng = build_rng(
        { caster_spawn, unprotected_fire_spawn, protected_fire_spawn },
        {
          [1] = {
            roll = FIRE_RING_ROLL,
            x_m = fire_ring_pickup_x_m,
            y_m = fire_ring_pickup_y_m,
          },
        }
      ),
    })
    submit_spawns(
      fire_ring_sim,
      { "acc-caster", "acc-unprotected" },
      { caster_spawn, unprotected_fire_spawn }
    )
    Helpers.submit_spawns(
      fire_ring_sim,
      { "acc-protected" },
      nil,
      protected_spawn_tick
    )
    step_to(fire_ring_sim, NATURAL_SPAWN_INTERVAL_TICKS + 1)
    assert.are.equal(
      Protocol.SKILLS.FIRE_RING,
      find_snake(fire_ring_sim:snapshot(), "acc-caster").held_skill
    )
    fire_ring_sim:drain_events()

    step_to(fire_ring_sim, fire_cast_tick - 1)
    local fire_before = fire_ring_sim:snapshot()
    local fire_caster_before = find_snake(fire_before, "acc-caster")
    local fire_unprot_before = find_snake(fire_before, "acc-unprotected")
    local fire_prot_before = find_snake(fire_before, "acc-protected")
    assert.are.equal(0, fire_unprot_before.buffs.protection_ticks)
    assert.is_true(fire_prot_before.buffs.protection_ticks > 0)
    assert.is_true(distance_between(fire_caster_before, fire_unprot_before) < radius_m)
    assert.is_true(distance_between(fire_caster_before, fire_prot_before) < radius_m)
    fire_ring_sim:drain_events()

    submit_cast(
      fire_ring_sim,
      "acc-caster",
      3,
      Protocol.SKILLS.FIRE_RING,
      fire_cast_tick
    )
    step_to(fire_ring_sim, fire_cast_tick)
    local fire_ring_snapshot = fire_ring_sim:snapshot()
    local caster = find_snake(fire_ring_snapshot, "acc-caster")
    local protected_enemy = find_snake(fire_ring_snapshot, "acc-protected")
    assert.is_not_nil(caster)
    assert.is_nil(find_snake(fire_ring_snapshot, "acc-unprotected"))
    assert.is_not_nil(protected_enemy)
    assert.is_true(protected_enemy.buffs.protection_ticks > 0)
    assert.are.equal(1, #fire_ring_snapshot.effects)
    local fire_ring_events = fire_ring_sim:drain_events()
    assert.are.equal(Protocol.EVENT_TYPES.SKILL_CAST, fire_ring_events[1].event_type)
    assert.are.equal(Protocol.EVENT_TYPES.DEATH, fire_ring_events[2].event_type)
    assert.are.equal(fire_unprot_before.entity_id, fire_ring_events[2].entity_id)

    -- InkBomb 同样在同 5 m 圈内放置无保护对照组与受保护目标。
    local ink_explosion_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS + 1
    local ink_cast_tick = ink_explosion_tick - 18
    local caster_at_ink_cast_x = snake_position_after_moves(caster_spawn, ink_cast_tick - SPAWN_TICK - 1)
    local ink_target_x = caster_at_ink_cast_x + Config.SKILLS.InkBomb.CAST_DISTANCE_M
    local ink_unprot_spawn = {
      x_m = ink_target_x,
      y_m = 2.0 + BASE_STEP_M * (ink_explosion_tick - SPAWN_TICK),
      heading_rad = -math.pi / 2,
    }
    local ink_prot_spawn = {
      x_m = ink_target_x,
      y_m = -2.0 - BASE_STEP_M * (ink_explosion_tick - protected_spawn_tick),
      heading_rad = math.pi / 2,
    }
    local ink_bomb_pickup_x_m, ink_bomb_pickup_y_m = snake_position_after_moves(
      caster_spawn,
      NATURAL_SPAWN_INTERVAL_TICKS
    )
    local ink_bomb_sim = Core.Simulation.new({
      rng = build_rng(
        { caster_spawn, ink_unprot_spawn, ink_prot_spawn },
        {
          [1] = {
            roll = INK_BOMB_ROLL,
            x_m = ink_bomb_pickup_x_m,
            y_m = ink_bomb_pickup_y_m,
          },
        }
      ),
    })
    submit_spawns(
      ink_bomb_sim,
      { "acc-caster", "acc-unprotected" },
      { caster_spawn, ink_unprot_spawn }
    )
    Helpers.submit_spawns(
      ink_bomb_sim,
      { "acc-protected" },
      nil,
      protected_spawn_tick
    )
    step_to(ink_bomb_sim, NATURAL_SPAWN_INTERVAL_TICKS + 1)
    assert.are.equal(
      Protocol.SKILLS.INK_BOMB,
      find_snake(ink_bomb_sim:snapshot(), "acc-caster").held_skill
    )
    ink_bomb_sim:drain_events()

    submit_cast(
      ink_bomb_sim,
      "acc-caster",
      3,
      Protocol.SKILLS.INK_BOMB,
      ink_cast_tick
    )
    step_to(ink_bomb_sim, ink_cast_tick)
    ink_bomb_sim:drain_events()
    step_to(ink_bomb_sim, ink_explosion_tick - 1)
    local ink_before = ink_bomb_sim:snapshot()
    local ink_unprot_before = find_snake(ink_before, "acc-unprotected")
    local ink_prot_before = find_snake(ink_before, "acc-protected")
    assert.are.equal(0, ink_unprot_before.buffs.protection_ticks)
    assert.is_true(ink_prot_before.buffs.protection_ticks > 0)
    ink_bomb_sim:drain_events()

    step_to(ink_bomb_sim, ink_explosion_tick)
    local ink_bomb_snapshot = ink_bomb_sim:snapshot()
    assert.is_not_nil(find_snake(ink_bomb_snapshot, "acc-caster"))
    assert.is_nil(find_snake(ink_bomb_snapshot, "acc-unprotected"))
    local surviving_enemy = find_snake(ink_bomb_snapshot, "acc-protected")
    assert.is_not_nil(surviving_enemy)
    assert.is_true(
      distance_between(surviving_enemy, { x_m = ink_target_x, y_m = 0 }) < Config.SKILLS.InkBomb.RADIUS_M
    )
    assert.is_true(surviving_enemy.buffs.protection_ticks > 0)
    assert.are.same({}, ink_bomb_snapshot.projectiles)
    local ink_events = ink_bomb_sim:drain_events()
    assert.are.equal(Protocol.EVENT_TYPES.DEATH, ink_events[1].event_type)
    assert.are.equal(ink_unprot_before.entity_id, ink_events[1].entity_id)
  end)

  it("金钟罩期间 InkBomb 与 FireRing 均不造成击杀", function()
    local fire_ring_cast_tick = SPAWN_PROTECTION_TICKS + 3
    local caster_spawn = { x_m = -40, y_m = 0, heading_rad = 0 }
    local caster_at_cast_x = snake_position_after_moves(caster_spawn, fire_ring_cast_tick - SPAWN_TICK - 1)
    local fire_ring_enemy_spawn = {
      x_m = caster_at_cast_x,
      y_m = 2.0 + BASE_STEP_M * (fire_ring_cast_tick - SPAWN_TICK - 1),
      heading_rad = -math.pi / 2,
    }
    local fire_ring_unprot_spawn = {
      x_m = caster_at_cast_x,
      y_m = -2.0 - BASE_STEP_M * (fire_ring_cast_tick - SPAWN_TICK - 1),
      heading_rad = math.pi / 2,
    }
    local fire_ring_pickup_x_m, fire_ring_pickup_y_m = snake_position_after_moves(
      caster_spawn,
      NATURAL_SPAWN_INTERVAL_TICKS
    )
    local golden_bell_spawn_index = SPAWN_PROTECTION_TICKS / NATURAL_SPAWN_INTERVAL_TICKS
    local fire_ring_enemy_pickup_x_m, fire_ring_enemy_pickup_y_m = snake_position_after_moves(
      fire_ring_enemy_spawn,
      SPAWN_PROTECTION_TICKS
    )
    local fire_ring_sim = Core.Simulation.new({
      rng = build_rng(
        { caster_spawn, fire_ring_enemy_spawn, fire_ring_unprot_spawn },
        {
          [1] = {
            roll = FIRE_RING_ROLL,
            x_m = fire_ring_pickup_x_m,
            y_m = fire_ring_pickup_y_m,
          },
          [golden_bell_spawn_index] = {
            roll = GOLDEN_BELL_ROLL,
            x_m = fire_ring_enemy_pickup_x_m,
            y_m = fire_ring_enemy_pickup_y_m,
          },
        }
      ),
    })
    submit_spawns(
      fire_ring_sim,
      { "acc-caster", "acc-enemy", "acc-unprotected" },
      { caster_spawn, fire_ring_enemy_spawn, fire_ring_unprot_spawn }
    )
    step_to(fire_ring_sim, NATURAL_SPAWN_INTERVAL_TICKS + 1)
    assert.are.equal(
      Protocol.SKILLS.FIRE_RING,
      find_snake(fire_ring_sim:snapshot(), "acc-caster").held_skill
    )
    fire_ring_sim:drain_events()
    step_to(fire_ring_sim, SPAWN_PROTECTION_TICKS + 1)
    assert.are.equal(
      Protocol.SKILLS.GOLDEN_BELL,
      find_snake(fire_ring_sim:snapshot(), "acc-enemy").held_skill
    )
    fire_ring_sim:drain_events()
    submit_cast(
      fire_ring_sim,
      "acc-enemy",
      4,
      Protocol.SKILLS.GOLDEN_BELL,
      SPAWN_PROTECTION_TICKS + 2
    )
    step_to(fire_ring_sim, SPAWN_PROTECTION_TICKS + 2)
    local fire_before_cast = fire_ring_sim:snapshot()
    local fire_unprot_id = find_snake(fire_before_cast, "acc-unprotected").entity_id
    assert.is_true(
      distance_between(find_snake(fire_before_cast, "acc-caster"), find_snake(fire_before_cast, "acc-enemy"))
        < Config.SKILLS.FireRing.RADIUS_M
    )
    fire_ring_sim:drain_events()
    submit_cast(
      fire_ring_sim,
      "acc-caster",
      5,
      Protocol.SKILLS.FIRE_RING,
      fire_ring_cast_tick
    )
    step_to(fire_ring_sim, fire_ring_cast_tick)
    local fire_ring_snapshot = fire_ring_sim:snapshot()
    assert.is_not_nil(find_snake(fire_ring_snapshot, "acc-caster"))
    assert.is_nil(find_snake(fire_ring_snapshot, "acc-unprotected"))
    local fire_ring_enemy = find_snake(fire_ring_snapshot, "acc-enemy")
    assert.is_not_nil(fire_ring_enemy)
    assert.are.equal(0, fire_ring_enemy.buffs.protection_ticks)
    assert.is_true(fire_ring_enemy.buffs.golden_bell_ticks > 0)
    local fire_ring_events = fire_ring_sim:drain_events()
    assert.are.equal(Protocol.EVENT_TYPES.SKILL_CAST, fire_ring_events[1].event_type)
    assert.are.equal(Protocol.EVENT_TYPES.DEATH, fire_ring_events[2].event_type)
    assert.are.equal(fire_unprot_id, fire_ring_events[2].entity_id)

    local ink_bomb_cast_tick = SPAWN_PROTECTION_TICKS + 3
    local ink_explosion_tick = ink_bomb_cast_tick + 18
    local ink_target_x = caster_at_cast_x + Config.SKILLS.InkBomb.CAST_DISTANCE_M
    local ink_bomb_enemy_spawn = {
      x_m = ink_target_x,
      y_m = 2.0 + BASE_STEP_M * (ink_explosion_tick - SPAWN_TICK),
      heading_rad = -math.pi / 2,
    }
    local ink_bomb_unprot_spawn = {
      x_m = ink_target_x,
      y_m = -2.0 - BASE_STEP_M * (ink_explosion_tick - SPAWN_TICK),
      heading_rad = math.pi / 2,
    }
    local ink_bomb_pickup_x_m, ink_bomb_pickup_y_m = snake_position_after_moves(
      caster_spawn,
      NATURAL_SPAWN_INTERVAL_TICKS
    )
    local ink_bomb_enemy_pickup_x_m, ink_bomb_enemy_pickup_y_m = snake_position_after_moves(
      ink_bomb_enemy_spawn,
      SPAWN_PROTECTION_TICKS
    )
    local ink_bomb_sim = Core.Simulation.new({
      rng = build_rng(
        { caster_spawn, ink_bomb_enemy_spawn, ink_bomb_unprot_spawn },
        {
          [1] = {
            roll = INK_BOMB_ROLL,
            x_m = ink_bomb_pickup_x_m,
            y_m = ink_bomb_pickup_y_m,
          },
          [golden_bell_spawn_index] = {
            roll = GOLDEN_BELL_ROLL,
            x_m = ink_bomb_enemy_pickup_x_m,
            y_m = ink_bomb_enemy_pickup_y_m,
          },
        }
      ),
    })
    submit_spawns(
      ink_bomb_sim,
      { "acc-caster", "acc-enemy", "acc-unprotected" },
      { caster_spawn, ink_bomb_enemy_spawn, ink_bomb_unprot_spawn }
    )
    step_to(ink_bomb_sim, NATURAL_SPAWN_INTERVAL_TICKS + 1)
    assert.are.equal(
      Protocol.SKILLS.INK_BOMB,
      find_snake(ink_bomb_sim:snapshot(), "acc-caster").held_skill
    )
    ink_bomb_sim:drain_events()
    step_to(ink_bomb_sim, SPAWN_PROTECTION_TICKS + 1)
    assert.are.equal(
      Protocol.SKILLS.GOLDEN_BELL,
      find_snake(ink_bomb_sim:snapshot(), "acc-enemy").held_skill
    )
    ink_bomb_sim:drain_events()
    submit_cast(
      ink_bomb_sim,
      "acc-enemy",
      4,
      Protocol.SKILLS.GOLDEN_BELL,
      SPAWN_PROTECTION_TICKS + 2
    )
    step_to(ink_bomb_sim, SPAWN_PROTECTION_TICKS + 2)
    local ink_unprot_id = find_snake(ink_bomb_sim:snapshot(), "acc-unprotected").entity_id
    ink_bomb_sim:drain_events()
    submit_cast(
      ink_bomb_sim,
      "acc-caster",
      5,
      Protocol.SKILLS.INK_BOMB,
      ink_bomb_cast_tick
    )
    step_to(ink_bomb_sim, ink_bomb_cast_tick)
    ink_bomb_sim:drain_events()
    step_to(ink_bomb_sim, ink_explosion_tick)
    local ink_bomb_snapshot = ink_bomb_sim:snapshot()
    assert.is_not_nil(find_snake(ink_bomb_snapshot, "acc-caster"))
    assert.is_nil(find_snake(ink_bomb_snapshot, "acc-unprotected"))
    local ink_bomb_enemy = find_snake(ink_bomb_snapshot, "acc-enemy")
    assert.is_not_nil(ink_bomb_enemy)
    assert.is_true(
      distance_between(ink_bomb_enemy, { x_m = ink_target_x, y_m = 0 }) < Config.SKILLS.InkBomb.RADIUS_M
    )
    assert.are.equal(0, ink_bomb_enemy.buffs.protection_ticks)
    assert.is_true(ink_bomb_enemy.buffs.golden_bell_ticks > 0)
    assert.are.same({}, ink_bomb_snapshot.projectiles)
    local ink_events = ink_bomb_sim:drain_events()
    assert.are.equal(Protocol.EVENT_TYPES.DEATH, ink_events[1].event_type)
    assert.are.equal(ink_unprot_id, ink_events[1].entity_id)
  end)

  it("InkBomb 与 FireRing 无技能、错配、未知与重复释放均被拒绝且不消耗无残留", function()
    local caster_spawn = { x_m = 0, y_m = 0, heading_rad = 0 }
    local pickup_x_m, pickup_y_m = snake_position_after_moves(caster_spawn, NATURAL_SPAWN_INTERVAL_TICKS)
    local rng = build_rng({ caster_spawn }, {
      [1] = { roll = INK_BOMB_ROLL, x_m = pickup_x_m, y_m = pickup_y_m },
    })
    local sim = Core.Simulation.new({ rng = rng })
    submit_spawns(sim, { "acc-caster" }, { caster_spawn })

    submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.INK_BOMB, 2)
    step_to(sim, 2)
    assert.are.same({}, sim:snapshot().projectiles)
    assert.are.same({}, sim:snapshot().effects)
    assert.are.same({}, sim:drain_events())

    step_to(sim, NATURAL_SPAWN_INTERVAL_TICKS + 1)
    assert.are.equal(
      Protocol.SKILLS.INK_BOMB,
      find_snake(sim:snapshot(), "acc-caster").held_skill
    )
    sim:drain_events()

    submit_cast(sim, "acc-caster", 4, Protocol.SKILLS.FIRE_RING, 8)
    step_to(sim, 8)
    assert.are.same({}, sim:snapshot().projectiles)
    assert.are.same({}, sim:snapshot().effects)
    assert.are.same({}, sim:drain_events())
    assert.are.equal(
      Protocol.SKILLS.INK_BOMB,
      find_snake(sim:snapshot(), "acc-caster").held_skill
    )

    submit_cast(sim, "acc-caster", 5, "UnknownSkill", 9)
    step_to(sim, 9)
    assert.are.same({}, sim:drain_events())
    assert.are.equal(
      Protocol.SKILLS.INK_BOMB,
      find_snake(sim:snapshot(), "acc-caster").held_skill
    )

    submit_cast(sim, "acc-caster", 6, Protocol.SKILLS.INK_BOMB, 10)
    step_to(sim, 10)
    local casted = sim:snapshot()
    assert.is_nil(find_snake(casted, "acc-caster").held_skill)
    assert.are.equal(1, #casted.projectiles)
    local projectile_id = casted.projectiles[1].entity_id
    local cast_events = sim:drain_events()
    assert.are.equal(1, #cast_events)
    assert.are.equal(Protocol.EVENT_TYPES.SKILL_CAST, cast_events[1].event_type)

    submit_cast(sim, "acc-caster", 7, Protocol.SKILLS.INK_BOMB, 17)
    step_to(sim, 17)
    local recast = sim:snapshot()
    assert.are.equal(1, #recast.projectiles)
    assert.are.equal(projectile_id, recast.projectiles[1].entity_id)
    assert.are.same({}, recast.effects)
    assert.are.same({}, sim:drain_events())
  end)

  it("火环命中沿墙蛇时普通蛇阵亡，金钟罩蛇免伤并继续前进", function()
    for _, guarded in ipairs({ false, true }) do
      local runner = { account_id = "runner", x_m = 80, y_m = 0, heading_rad = 0 }
      local caster = { account_id = "caster", x_m = 65.5, y_m = -10.5, heading_rad = 0 }
      local spawns = { runner, caster }
      local sim = Core.Simulation.new({
        rng = build_rng(spawns, {
          [1] = { roll = FIRE_RING_ROLL, at_spawn = caster },
          [2] = { roll = GOLDEN_BELL_ROLL, at_spawn = runner },
        }),
      })
      Helpers.submit_spawns(sim, spawns)
      if guarded then
        assert(submit_cast(sim, "runner", 3, Protocol.SKILLS.GOLDEN_BELL, 14))
      end
      step_to(sim, 90)
      local before = assert(find_snake(sim:snapshot(), "runner"))
      assert.is_near(99.5, before.x_m, EPSILON)
      assert.is_near(-math.pi / 2, before.heading_rad, EPSILON)
      sim:drain_events()
      assert(submit_cast(sim, "caster", 3, Protocol.SKILLS.FIRE_RING, 91))
      sim:step()
      local events = sim:drain_events()
      assert.are.equal(Protocol.SKILLS.FIRE_RING, events[1].skill)
      local deaths = Helpers.events_of_type(events, Protocol.EVENT_TYPES.DEATH)
      local after = find_snake(sim:snapshot(), "runner")
      if guarded then
        assert.are.same({}, deaths)
        assert.is_near(-10.5, after.y_m, EPSILON)
      else
        assert.is_nil(after)
        assert.are.equal(Protocol.DEATH_CAUSES.FIRE_RING, deaths[1].cause)
        assert.are.equal(before.entity_id, deaths[1].entity_id)
      end
    end
  end)

  it("阵亡后 InkBomb 与 FireRing 释放均被服务端拒绝且无残留", function()
    local caster_spawn = { x_m = 88, y_m = 0, heading_rad = 0 }
    local pickup_x_m, pickup_y_m = snake_position_after_moves(caster_spawn, NATURAL_SPAWN_INTERVAL_TICKS)
    local rng = build_rng({ caster_spawn }, {
      [1] = { roll = INK_BOMB_ROLL, x_m = pickup_x_m, y_m = pickup_y_m },
    })
    local sim = Core.Simulation.new({ rng = rng })
    submit_spawns(sim, { "acc-caster" }, { caster_spawn })
    step_to(sim, NATURAL_SPAWN_INTERVAL_TICKS + 1)
    assert.are.equal(
      Protocol.SKILLS.INK_BOMB,
      find_snake(sim:snapshot(), "acc-caster").held_skill
    )
    sim:drain_events()

    local death_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS
    Helpers.kill_at(sim, "acc-caster", death_tick)
    assert.are.same({}, sim:snapshot().snakes)
    sim:drain_events()

    submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.INK_BOMB, death_tick + 1)
    step_to(sim, death_tick + 1)
    assert.are.same({}, sim:snapshot().snakes)
    assert.are.same({}, sim:snapshot().projectiles)
    assert.are.same({}, sim:snapshot().effects)
    assert.are.same({}, sim:drain_events())

    submit_cast(sim, "acc-caster", 4, Protocol.SKILLS.FIRE_RING, death_tick + 8)
    step_to(sim, death_tick + 8)
    assert.are.same({}, sim:snapshot().snakes)
    assert.are.same({}, sim:drain_events())
  end)
end)
