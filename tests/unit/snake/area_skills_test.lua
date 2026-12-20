local Core = require("tests.support.player_core")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local FakeRng = require("tests.support.fake_rng")

local Config = Kernel.Config
local Formulas = Kernel.Formulas

local EPSILON = 1e-9
local SPAWN_TICK = 1
local NATURAL_SPAWN_INTERVAL_TICKS = assert(math.tointeger(
  Config.TICK_RATE / Config.NATURAL_SPAWN_POOL.RATE_PER_S
))
local BASE_STEP_M = Formulas.effectiveSpeedMps(0, 0, false, false, false) / Config.TICK_RATE
local SPAWN_PROTECTION_TICKS = Config.SPAWN.PROTECTION_S * Config.TICK_RATE
local HALF_WIDTH_M = Config.ARENA.WIDTH_M / 2
local HALF_HEIGHT_M = Config.ARENA.HEIGHT_M / 2
local SPAWN_MARGIN_M = Config.SPAWN.BOUNDARY_MARGIN_M
local SPAWN_MIN_X_M = -HALF_WIDTH_M + SPAWN_MARGIN_M
local SPAWN_MAX_X_M = HALF_WIDTH_M - SPAWN_MARGIN_M
local SPAWN_MIN_Y_M = -HALF_HEIGHT_M + SPAWN_MARGIN_M
local SPAWN_MAX_Y_M = HALF_HEIGHT_M - SPAWN_MARGIN_M
local NATURAL_MARGIN_M = Config.NATURAL_SPAWN_POOL.BOUNDARY_MARGIN_M
local NATURAL_MIN_X_M = -HALF_WIDTH_M + NATURAL_MARGIN_M
local NATURAL_MAX_X_M = HALF_WIDTH_M - NATURAL_MARGIN_M
local NATURAL_MIN_Y_M = -HALF_HEIGHT_M + NATURAL_MARGIN_M
local NATURAL_MAX_Y_M = HALF_HEIGHT_M - NATURAL_MARGIN_M

local FOOD1_ROLL = 1
local INK_BOMB_ROLL = 801
local FIRE_RING_ROLL = 821
local GOLDEN_BELL_ROLL = 901

local function unit_for_heading(heading_rad)
  return (heading_rad + math.pi) / (math.pi * 2)
end

local function unit_for_spawn_x(x_m)
  return (x_m - SPAWN_MIN_X_M) / (SPAWN_MAX_X_M - SPAWN_MIN_X_M)
end

local function unit_for_spawn_y(y_m)
  return (y_m - SPAWN_MIN_Y_M) / (SPAWN_MAX_Y_M - SPAWN_MIN_Y_M)
end

local function unit_for_natural_x(x_m)
  return (x_m - NATURAL_MIN_X_M) / (NATURAL_MAX_X_M - NATURAL_MIN_X_M)
end

local function unit_for_natural_y(y_m)
  return (y_m - NATURAL_MIN_Y_M) / (NATURAL_MAX_Y_M - NATURAL_MIN_Y_M)
end

local function build_rng(spawns, natural_pickups)
  local unit_values = {}
  for i = 1, #spawns do
    local spawn = spawns[i]
    local base = (i - 1) * 3
    unit_values[base + 1] = unit_for_heading(spawn.heading_rad)
    unit_values[base + 2] = unit_for_spawn_x(spawn.x_m)
    unit_values[base + 3] = unit_for_spawn_y(spawn.y_m)
  end
  local int_values = {}
  for natural_index, pickup in pairs(natural_pickups) do
    int_values[natural_index] = pickup.roll or FOOD1_ROLL
    local base = #spawns * 3 + (natural_index - 1) * 2
    unit_values[base + 1] = unit_for_natural_x(pickup.x_m)
    unit_values[base + 2] = unit_for_natural_y(pickup.y_m)
  end
  return FakeRng.new({
    int_values = int_values,
    int_default = FOOD1_ROLL,
    unit_values = unit_values,
    unit_default = 0.99,
  })
end

local function submit_spawns(sim, accounts, spawns)
  for i = 1, #accounts do
    local account_id = accounts[i]
    assert.are.equal(true, sim:submit(
      account_id,
      Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
        request_id = account_id .. ":enter",
      }),
      SPAWN_TICK
    ))
    assert.are.equal(true, sim:submit(
      account_id,
      Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
        request_id = account_id .. ":color",
        color_index = i + 1,
      }),
      SPAWN_TICK
    ))
  end
  assert.are.equal(SPAWN_TICK, sim:step())
  sim:drain_events()
  assert.are.equal(#spawns, #sim:snapshot().snakes)
end

local function step_to(sim, target_tick)
  local tick = sim:snapshot().tick
  while tick < target_tick do
    tick = sim:step()
  end
end

local function submit_cast(sim, account_id, seq, skill, tick)
  assert.are.equal(true, sim:submit(
    account_id,
    Protocol.new_message(Protocol.MESSAGE_TYPES.CAST_SKILL, seq, {
      request_id = account_id .. ":cast:" .. tostring(tick),
      skill = skill,
    }),
    tick
  ))
end

local function snake_position_after_moves(spawn, moves)
  return spawn.x_m + math.cos(spawn.heading_rad) * BASE_STEP_M * moves,
    spawn.y_m + math.sin(spawn.heading_rad) * BASE_STEP_M * moves
end

local function find_snake(snapshot, account_id)
  for i = 1, #snapshot.snakes do
    if snapshot.snakes[i].account_id == account_id then
      return snapshot.snakes[i]
    end
  end
  return nil
end

local function encode_events(events)
  local message = Protocol.new_message(Protocol.MESSAGE_TYPES.EVENT, 1, {
    events = events,
  })
  local wire, encode_err = Protocol.encode(message)
  assert.is_string(wire, tostring(encode_err))
  local decoded, decode_err = Protocol.decode(wire)
  assert.is_nil(decode_err, tostring(decode_err))
  return decoded.events
end

local function encode_snapshot(snapshot, seq)
  local message = Protocol.new_message(Protocol.MESSAGE_TYPES.SNAPSHOT, seq, {
    tick = snapshot.tick,
    snakes = snapshot.snakes,
    pickups = snapshot.pickups,
    placed = snapshot.placed,
    projectiles = snapshot.projectiles,
    effects = snapshot.effects,
    revive_waiting = snapshot.revive_waiting,
  })
  local wire, encode_err = Protocol.encode(message)
  assert.is_string(wire, tostring(encode_err))
  local decoded, decode_err = Protocol.decode(wire)
  assert.is_nil(decode_err, tostring(decode_err))
  return decoded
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
    assert.are.same(events, encode_events(events))

    local encoded_snapshot = encode_snapshot(snapshot, 1)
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
    local caster_spawn = { x_m = 0, y_m = 0, heading_rad = 0 }
    local inside_spawn = { x_m = 10, y_m = 0, heading_rad = 0 }
    local body_only_spawn = { x_m = 19.3, y_m = 0, heading_rad = 0 }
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

    local cast_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS
    local caster_moves_at_cast = (cast_tick - 1) - SPAWN_TICK
    local launch_x_m, launch_y_m = snake_position_after_moves(caster_spawn, caster_moves_at_cast)
    local distance_m = Config.SKILLS.InkBomb.CAST_DISTANCE_M
    local target_x_m = launch_x_m + math.cos(caster_spawn.heading_rad) * distance_m
    local target_y_m = launch_y_m + math.sin(caster_spawn.heading_rad) * distance_m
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

    local explosion_tick = cast_tick + 18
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
    assert.is_near(4, math.abs(inside_before.x_m - target_x_m), EPSILON)
    assert.is_near(5.3, math.abs(body_only_before.x_m - target_x_m), EPSILON)
    assert.is_near(4.3, math.abs(body_only_before.segments[1].x_m - target_x_m), EPSILON)
    assert.are.same({}, sim:drain_events())

    assert.are.equal(explosion_tick, sim:step())
    local snapshot_after = sim:snapshot()
    assert.are.same({}, snapshot_after.projectiles)
    assert.is_not_nil(find_snake(snapshot_after, "acc-caster"))
    assert.is_nil(find_snake(snapshot_after, "acc-inside"))
    assert.is_not_nil(find_snake(snapshot_after, "acc-body-only"))

    local events = sim:drain_events()
    assert.are.equal(4, #events)
    local death_x_m = inside_before.x_m + BASE_STEP_M
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.DEATH,
      tick = explosion_tick,
      entity_id = inside_before.entity_id,
      cause = Protocol.DEATH_CAUSES.INK_BOMB,
      killer_id = caster_before.entity_id,
      x_m = death_x_m,
      y_m = inside_before.y_m,
    }, events[1])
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
    assert.are.same(events, encode_events(events))
    assert.are.equal(target_y_m, inside_before.y_m)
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
    assert.are.same(events, encode_events(events))

    local encoded_snapshot = encode_snapshot(snapshot, 1)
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
    local caster_spawn = { x_m = 0, y_m = 0, heading_rad = 0 }
    local fire_ring_enemy_spawn = { x_m = 0, y_m = 5.5, heading_rad = -math.pi / 2 }
    local fire_ring_pickup_x_m, fire_ring_pickup_y_m = snake_position_after_moves(
      caster_spawn,
      NATURAL_SPAWN_INTERVAL_TICKS
    )
    local fire_ring_sim = Core.Simulation.new({
      rng = build_rng(
        { caster_spawn, fire_ring_enemy_spawn },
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
      { "acc-caster", "acc-enemy" },
      { caster_spawn, fire_ring_enemy_spawn }
    )
    step_to(fire_ring_sim, NATURAL_SPAWN_INTERVAL_TICKS + 1)
    assert.are.equal(
      Protocol.SKILLS.FIRE_RING,
      find_snake(fire_ring_sim:snapshot(), "acc-caster").held_skill
    )
    fire_ring_sim:drain_events()

    local fire_ring_cast_tick = NATURAL_SPAWN_INTERVAL_TICKS + 2
    submit_cast(
      fire_ring_sim,
      "acc-caster",
      3,
      Protocol.SKILLS.FIRE_RING,
      fire_ring_cast_tick
    )
    step_to(fire_ring_sim, fire_ring_cast_tick)
    local fire_ring_snapshot = fire_ring_sim:snapshot()
    local caster = find_snake(fire_ring_snapshot, "acc-caster")
    local enemy = find_snake(fire_ring_snapshot, "acc-enemy")
    assert.is_not_nil(caster)
    assert.is_not_nil(enemy)
    assert.is_true(enemy.buffs.protection_ticks > 0)
    assert.are.equal(1, #fire_ring_snapshot.effects)
    local fire_ring_events = fire_ring_sim:drain_events()
    assert.are.equal(1, #fire_ring_events)
    assert.are.equal(Protocol.EVENT_TYPES.SKILL_CAST, fire_ring_events[1].event_type)

    local ink_bomb_enemy_spawn = { x_m = 18, y_m = 0, heading_rad = 0 }
    local ink_bomb_pickup_x_m, ink_bomb_pickup_y_m = snake_position_after_moves(
      caster_spawn,
      NATURAL_SPAWN_INTERVAL_TICKS
    )
    local ink_bomb_sim = Core.Simulation.new({
      rng = build_rng(
        { caster_spawn, ink_bomb_enemy_spawn },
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
      { "acc-caster", "acc-enemy" },
      { caster_spawn, ink_bomb_enemy_spawn }
    )
    step_to(ink_bomb_sim, NATURAL_SPAWN_INTERVAL_TICKS + 1)
    assert.are.equal(
      Protocol.SKILLS.INK_BOMB,
      find_snake(ink_bomb_sim:snapshot(), "acc-caster").held_skill
    )
    ink_bomb_sim:drain_events()

    local ink_bomb_cast_tick = NATURAL_SPAWN_INTERVAL_TICKS + 2
    submit_cast(
      ink_bomb_sim,
      "acc-caster",
      3,
      Protocol.SKILLS.INK_BOMB,
      ink_bomb_cast_tick
    )
    step_to(ink_bomb_sim, ink_bomb_cast_tick)
    ink_bomb_sim:drain_events()
    local explosion_tick = ink_bomb_cast_tick + 18
    step_to(ink_bomb_sim, explosion_tick)
    local ink_bomb_snapshot = ink_bomb_sim:snapshot()
    assert.is_not_nil(find_snake(ink_bomb_snapshot, "acc-caster"))
    local surviving_enemy = find_snake(ink_bomb_snapshot, "acc-enemy")
    assert.is_not_nil(surviving_enemy)
    assert.is_true(surviving_enemy.buffs.protection_ticks > 0)
    assert.are.same({}, ink_bomb_snapshot.projectiles)
    assert.are.same({}, ink_bomb_sim:drain_events())
  end)

  it("金钟罩期间 InkBomb 与 FireRing 均不造成击杀", function()
    local caster_spawn = { x_m = 0, y_m = 0, heading_rad = 0 }
    local fire_ring_enemy_spawn = { x_m = 0, y_m = 5.5, heading_rad = -0.05 }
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
        { caster_spawn, fire_ring_enemy_spawn },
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
      { "acc-caster", "acc-enemy" },
      { caster_spawn, fire_ring_enemy_spawn }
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
    fire_ring_sim:drain_events()
    local fire_ring_cast_tick = SPAWN_PROTECTION_TICKS + 3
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
    local fire_ring_enemy = find_snake(fire_ring_snapshot, "acc-enemy")
    assert.is_not_nil(fire_ring_enemy)
    assert.are.equal(0, fire_ring_enemy.buffs.protection_ticks)
    assert.is_true(fire_ring_enemy.buffs.golden_bell_ticks > 0)
    local fire_ring_events = fire_ring_sim:drain_events()
    assert.are.equal(1, #fire_ring_events)
    assert.are.equal(Protocol.EVENT_TYPES.SKILL_CAST, fire_ring_events[1].event_type)

    local ink_bomb_enemy_spawn = { x_m = 18, y_m = 0, heading_rad = 0 }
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
        { caster_spawn, ink_bomb_enemy_spawn },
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
      { "acc-caster", "acc-enemy" },
      { caster_spawn, ink_bomb_enemy_spawn }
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
    ink_bomb_sim:drain_events()
    local ink_bomb_cast_tick = SPAWN_PROTECTION_TICKS + 3
    submit_cast(
      ink_bomb_sim,
      "acc-caster",
      5,
      Protocol.SKILLS.INK_BOMB,
      ink_bomb_cast_tick
    )
    step_to(ink_bomb_sim, ink_bomb_cast_tick)
    ink_bomb_sim:drain_events()
    step_to(ink_bomb_sim, ink_bomb_cast_tick + 18)
    local ink_bomb_snapshot = ink_bomb_sim:snapshot()
    assert.is_not_nil(find_snake(ink_bomb_snapshot, "acc-caster"))
    local ink_bomb_enemy = find_snake(ink_bomb_snapshot, "acc-enemy")
    assert.is_not_nil(ink_bomb_enemy)
    assert.are.equal(0, ink_bomb_enemy.buffs.protection_ticks)
    assert.is_true(ink_bomb_enemy.buffs.golden_bell_ticks > 0)
    assert.are.same({}, ink_bomb_snapshot.projectiles)
    assert.are.same({}, ink_bomb_sim:drain_events())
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

    for _, skill in ipairs({ Protocol.SKILLS.INK_BOMB, Protocol.SKILLS.FIRE_RING }) do
      assert.is_true(Core.Skills.can_cast({ in_use = true, held_skill = skill }, skill))
      assert.is_false(Core.Skills.can_cast({ in_use = false, held_skill = skill }, skill))
      assert.is_false(Core.Skills.can_cast({
        in_use = true,
        leaving = true,
        held_skill = skill,
      }, skill))
      assert.is_false(Core.Skills.can_cast({
        in_use = true,
        pending_death_cause = Protocol.DEATH_CAUSES.WALL,
        held_skill = skill,
      }, skill))
      assert.is_false(Core.Skills.can_cast({
        in_use = true,
        held_skill = skill,
      }, Protocol.SKILLS.MUD_SWAMP))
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
    step_to(sim, death_tick)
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
