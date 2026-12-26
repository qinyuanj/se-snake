local Core = require("tests.support.player_core")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Helpers = require("tests.support.arena_test_helpers")

local Config = Kernel.Config
local Formulas = Kernel.Formulas

local EPSILON = Helpers.EPSILON
local SPAWN_TICK = Helpers.SPAWN_TICK
local NATURAL_SPAWN_INTERVAL_TICKS = Helpers.NATURAL_SPAWN_INTERVAL_TICKS
local BASE_STEP_M = Helpers.BASE_STEP_M
local DURATION_TICKS = 900
local SCORE_DAMAGE = 10
local VICTIM_COOLDOWN_TICKS = 30
local MAX_ACTIVE_COUNT = 3
local DROP_LIFETIME_TICKS = 1800
-- 30 Hz 下 0.25 s = 7.5 tick，炮台节拍以整数 8 / 7 tick 严格交替。
local LONG_INTERVAL_TICKS = 8
local SHORT_INTERVAL_TICKS = 7
local SPAWN_PROTECTION_TICKS = Helpers.SPAWN_PROTECTION_TICKS
local INITIAL_SCORE = Config.SCORE.INITIAL
local TWO_SEGMENT_SCORE = Formulas.initialScore(1)

local AUTO_TURRET_ROLL = 861
local GOLDEN_BELL_ROLL = 901

local build_rng = Helpers.build_rng
local find_snake = Helpers.find_snake
local drops_in_snapshot = Helpers.drops_in_snapshot
local events_of_type = Helpers.events_of_type
local round_trip_events = Helpers.round_trip_events
local round_trip_snapshot = Helpers.round_trip_snapshot
local position_at_tick = Helpers.position_at_tick
local spawn_for_pickup_position = Helpers.spawn_for_pickup_position
local spawn_for_position_at = Helpers.spawn_for_position_at
local distance_between = Helpers.distance_between

local function submit_spawns(sim, spawns, permanent_levels)
  Helpers.submit_spawns(sim, spawns, permanent_levels, SPAWN_TICK)
  assert.are.equal(SPAWN_TICK, sim:step())
  sim:drain_events()
  assert.are.equal(#spawns, #sim:snapshot().snakes)
end

local function step_to(sim, target_tick)
  assert.are.equal(target_tick, Helpers.step_to(sim, target_tick))
end

local function submit_cast(sim, account_id, seq, skill, tick)
  assert.are.equal(true, Helpers.submit_cast(
    sim,
    account_id,
    seq,
    skill,
    tick,
    account_id .. ":cast:" .. tostring(tick)
  ))
end

local function steer_to(sim, account_id, target_x_m, target_y_m, tick)
  local snake = find_snake(sim:snapshot(), account_id)
  if snake == nil then
    return
  end
  Helpers.steer_to(sim, account_id, target_x_m, target_y_m, tick, tick * 10)
end

describe("server.arena 公开门面：AutoTurret 自动炮台", function()
  it("AutoTurret 释放在施放者脚下并同色，快照与协议可观察整数冷却", function()
    local cast_tick = 104
    local natural_spawn_tick = cast_tick - 2
    local natural_index = natural_spawn_tick / NATURAL_SPAWN_INTERVAL_TICKS
    local turret_x_m = 0
    local turret_y_m = 0
    local caster_spawn = spawn_for_pickup_position(
      "acc-caster",
      turret_x_m,
      turret_y_m,
      0,
      natural_spawn_tick
    )
    local rng = build_rng({ caster_spawn }, {
      [natural_index] = {
        roll = AUTO_TURRET_ROLL,
        x_m = turret_x_m,
        y_m = turret_y_m,
      },
    })
    local sim = Core.Simulation.new({ rng = rng })
    submit_spawns(sim, { caster_spawn })

    step_to(sim, natural_spawn_tick + 1)
    local holding = find_snake(sim:snapshot(), "acc-caster")
    assert.are.equal(Protocol.SKILLS.AUTO_TURRET, holding.held_skill)
    sim:drain_events()

    submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.AUTO_TURRET, cast_tick)
    assert.are.equal(cast_tick, sim:step())

    local snapshot = sim:snapshot()
    local caster = find_snake(snapshot, "acc-caster")
    assert.is_nil(caster.held_skill)
    assert.are.equal(1, #snapshot.placed)
    local turret = snapshot.placed[1]
    local skill_config = Config.SKILLS.AutoTurret
    assert.are.equal(Protocol.PLACED_KINDS.AUTO_TURRET, turret.kind)
    assert.are.equal(caster.entity_id, turret.owner_id)
    assert.are.equal(caster.color_index, turret.color_index)
    assert.is_near(turret_x_m, turret.x_m, EPSILON)
    assert.is_near(turret_y_m, turret.y_m, EPSILON)
    assert.are.equal(skill_config.ATTACK_RADIUS_M, turret.radius_m)
    assert.are.equal(DURATION_TICKS, turret.remaining_ticks)
    assert.are.equal(0, turret.activation_ticks)
    assert.are.equal("integer", math.type(turret.cooldown_ticks))
    assert.are.equal(LONG_INTERVAL_TICKS, turret.cooldown_ticks)
    assert.is_true(turret.entity_id >= Protocol.LIMITS.MIN_ENTITY_ID)
    assert.are.same({}, drops_in_snapshot(snapshot))

    local events = sim:drain_events()
    assert.are.equal(1, #events)
    local cast_event = events[1]
    assert.are.equal(Protocol.EVENT_TYPES.SKILL_CAST, cast_event.event_type)
    assert.are.equal(cast_tick, cast_event.tick)
    assert.are.equal(caster.entity_id, cast_event.entity_id)
    assert.are.equal(Protocol.SKILLS.AUTO_TURRET, cast_event.skill)
    assert.is_near(turret_x_m, cast_event.x_m, EPSILON)
    assert.is_near(turret_y_m, cast_event.y_m, EPSILON)
    assert.is_near(turret_x_m, cast_event.target_x_m, EPSILON)
    assert.is_near(turret_y_m, cast_event.target_y_m, EPSILON)
    assert.are.equal(skill_config.ATTACK_RADIUS_M, cast_event.radius_m)
    assert.are.equal(DURATION_TICKS, cast_event.duration_ticks)
    assert.are.same(events, round_trip_events(events))

    local encoded_snapshot = round_trip_snapshot(snapshot, 1)
    assert.are.equal(1, #encoded_snapshot.placed)
    local encoded_turret = encoded_snapshot.placed[1]
    assert.are.equal(Protocol.PLACED_KINDS.AUTO_TURRET, encoded_turret.kind)
    assert.are.equal(turret.entity_id, encoded_turret.entity_id)
    assert.are.equal(turret.cooldown_ticks, encoded_turret.cooldown_ticks)
    assert.are.equal(turret.remaining_ticks, encoded_turret.remaining_ticks)
    assert.are.equal(turret.radius_m, encoded_turret.radius_m)
  end)

  it("AutoTurret 剩余 900 tick 逐拍递减，到期移除并产出 skill_expire 事件", function()
    local cast_tick = NATURAL_SPAWN_INTERVAL_TICKS + 2
    local natural_spawn_tick = NATURAL_SPAWN_INTERVAL_TICKS
    local turret_x_m = 0
    local turret_y_m = 0
    local caster_spawn = spawn_for_pickup_position(
      "acc-caster",
      turret_x_m,
      turret_y_m,
      0,
      natural_spawn_tick
    )
    local rng = build_rng({ caster_spawn }, {
      [1] = {
        roll = AUTO_TURRET_ROLL,
        x_m = turret_x_m,
        y_m = turret_y_m,
      },
    })
    local sim = Core.Simulation.new({ rng = rng })
    submit_spawns(sim, { caster_spawn })
    step_to(sim, natural_spawn_tick + 1)
    sim:drain_events()

    submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.AUTO_TURRET, cast_tick)
    assert.are.equal(cast_tick, sim:step())
    local cast_snapshot = sim:snapshot()
    local turret_id = cast_snapshot.placed[1].entity_id
    assert.are.equal(DURATION_TICKS, cast_snapshot.placed[1].remaining_ticks)
    assert.are.equal(LONG_INTERVAL_TICKS, cast_snapshot.placed[1].cooldown_ticks)
    sim:drain_events()

    step_to(sim, cast_tick + 1)
    local next_tick = sim:snapshot().placed[1]
    assert.are.equal(DURATION_TICKS - 1, next_tick.remaining_ticks)
    assert.are.equal(SHORT_INTERVAL_TICKS, next_tick.cooldown_ticks)

    step_to(sim, cast_tick + LONG_INTERVAL_TICKS)
    local second_cycle = sim:snapshot().placed[1]
    assert.are.equal(DURATION_TICKS - LONG_INTERVAL_TICKS, second_cycle.remaining_ticks)
    assert.are.equal(SHORT_INTERVAL_TICKS, second_cycle.cooldown_ticks)

    step_to(sim, cast_tick + 899)
    local last_tick = sim:snapshot()
    assert.are.equal(1, #last_tick.placed)
    assert.are.equal(1, last_tick.placed[1].remaining_ticks)
    assert.are.same({}, events_of_type(sim:drain_events(), Protocol.EVENT_TYPES.SKILL_EXPIRE))

    step_to(sim, cast_tick + DURATION_TICKS)
    assert.are.same({}, sim:snapshot().placed)
    local expire_events = events_of_type(
      sim:drain_events(),
      Protocol.EVENT_TYPES.SKILL_EXPIRE
    )
    assert.are.equal(1, #expire_events)
    local expire_event = expire_events[1]
    assert.are.equal(cast_tick + DURATION_TICKS, expire_event.tick)
    assert.are.equal(turret_id, expire_event.entity_id)
    assert.are.equal(Protocol.SKILLS.AUTO_TURRET, expire_event.skill)
    assert.is_near(turret_x_m, expire_event.x_m, EPSILON)
    assert.is_near(turret_y_m, expire_event.y_m, EPSILON)
    assert.are.same(expire_events, round_trip_events(expire_events))
  end)

  it("优先锁定最近敌方 SnakeSegment 而非更近蛇头，命中扣 10 积分并生成带 30 tick 冷却的 Food10", function()
    local cast_tick = 104
    local natural_spawn_tick = cast_tick - 2
    local natural_index = natural_spawn_tick / NATURAL_SPAWN_INTERVAL_TICKS
    local turret_x_m = 0
    local turret_y_m = 0
    local caster_spawn = spawn_for_pickup_position(
      "acc-caster",
      turret_x_m,
      turret_y_m,
      0,
      natural_spawn_tick
    )
    local head_enemy_spawn = spawn_for_position_at("acc-head", -7.0, 0, 0, cast_tick)
    local segment_enemy_spawn = spawn_for_position_at(
      "acc-seg",
      1.0,
      7.5,
      0,
      cast_tick
    )
    local spawns = { caster_spawn, head_enemy_spawn, segment_enemy_spawn }
    local rng = build_rng(spawns, {
      [natural_index] = {
        roll = AUTO_TURRET_ROLL,
        x_m = turret_x_m,
        y_m = turret_y_m,
      },
    })
    local sim = Core.Simulation.new({ rng = rng })
    submit_spawns(sim, spawns, {
      ["acc-head"] = { SNAKE_BODY = 1 },
      ["acc-seg"] = { SNAKE_BODY = 1 },
    })
    step_to(sim, natural_spawn_tick + 1)
    sim:drain_events()

    submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.AUTO_TURRET, cast_tick)
    assert.are.equal(cast_tick, sim:step())

    local snapshot = sim:snapshot()
    local head_enemy = find_snake(snapshot, "acc-head")
    local segment_enemy = find_snake(snapshot, "acc-seg")
    local turret = snapshot.placed[1]
    assert.is_not_nil(head_enemy)
    assert.is_not_nil(segment_enemy)
    assert.are.equal(TWO_SEGMENT_SCORE, head_enemy.score)
    assert.are.equal(2, #head_enemy.segments)
    assert.are.equal(INITIAL_SCORE, segment_enemy.score)
    assert.are.equal(1, #segment_enemy.segments)

    local drops = drops_in_snapshot(snapshot)
    assert.are.equal(1, #drops)
    local drop = drops[1]
    assert.are.equal(Protocol.PICKUP_KINDS.FOOD10, drop.pickup_kind)
    assert.is_near(0, drop.x_m, EPSILON)
    assert.is_near(7.5, drop.y_m, EPSILON)
    assert.are.equal(segment_enemy.entity_id, drop.cooldown_entity_id)
    assert.are.equal(VICTIM_COOLDOWN_TICKS, drop.cooldown_ticks)
    assert.are.equal("integer", math.type(drop.cooldown_ticks))
    assert.are.equal(DROP_LIFETIME_TICKS, drop.expires_in_ticks)

    local events = sim:drain_events()
    assert.are.equal(3, #events)
    assert.are.equal(Protocol.EVENT_TYPES.SKILL_CAST, events[1].event_type)
    local hit_event = events[2]
    assert.are.equal(Protocol.EVENT_TYPES.SKILL_HIT, hit_event.event_type)
    assert.are.equal(cast_tick, hit_event.tick)
    assert.are.equal(turret.entity_id, hit_event.entity_id)
    assert.are.equal(segment_enemy.entity_id, hit_event.victim_id)
    assert.are.equal(Protocol.SKILLS.AUTO_TURRET, hit_event.skill)
    assert.is_near(0, hit_event.x_m, EPSILON)
    assert.is_near(7.5, hit_event.y_m, EPSILON)
    assert.are.equal(-SCORE_DAMAGE, hit_event.score_delta)
    local drop_event = events[3]
    assert.are.equal(Protocol.EVENT_TYPES.DROP, drop_event.event_type)
    assert.are.equal(drop.entity_id, drop_event.pickup_id)
    assert.are.equal(Protocol.PICKUP_KINDS.FOOD10, drop_event.pickup_kind)
    assert.are.equal(segment_enemy.entity_id, drop_event.source_entity_id)
    assert.is_near(0, drop_event.x_m, EPSILON)
    assert.is_near(7.5, drop_event.y_m, EPSILON)
    assert.are.same(events, round_trip_events(events))

    step_to(sim, cast_tick + 1)
    local next_snapshot = sim:snapshot()
    local next_drops = drops_in_snapshot(next_snapshot)
    assert.are.equal(1, #next_drops)
    assert.are.equal(VICTIM_COOLDOWN_TICKS - 1, next_drops[1].cooldown_ticks)
    assert.are.equal(segment_enemy.entity_id, next_drops[1].cooldown_entity_id)
    assert.are.equal(INITIAL_SCORE, find_snake(next_snapshot, "acc-seg").score)
    assert.is_string(assert(Protocol.encode(Protocol.new_message(
      Protocol.MESSAGE_TYPES.SNAPSHOT,
      2,
      {
        tick = next_snapshot.tick,
        snakes = next_snapshot.snakes,
        pickups = next_snapshot.pickups,
        placed = next_snapshot.placed,
        projectiles = next_snapshot.projectiles,
        effects = next_snapshot.effects,
      }
    ))))
  end)

  it("圈内无敌方蛇身节时回退锁定最近敌方 SnakeHead", function()
    local cast_tick = 104
    local natural_spawn_tick = cast_tick - 2
    local natural_index = natural_spawn_tick / NATURAL_SPAWN_INTERVAL_TICKS
    local turret_x_m = 0
    local turret_y_m = 0
    local caster_spawn = spawn_for_pickup_position(
      "acc-caster",
      turret_x_m,
      turret_y_m,
      0,
      natural_spawn_tick
    )
    -- 两名敌方蛇均仅蛇头在 10 m 攻击圈内（各自蛇身节在 10 m 圈外），acc-head-only 更近（9.32 m < 9.82 m）。
    local enemy_spawn = spawn_for_position_at("acc-head-only", -9.1, 2.0, 0, cast_tick)
    local far_enemy_spawn = spawn_for_position_at("acc-far-head", 9.5, -2.5, math.pi, cast_tick)
    local spawns = { caster_spawn, enemy_spawn, far_enemy_spawn }
    local rng = build_rng(spawns, {
      [natural_index] = {
        roll = AUTO_TURRET_ROLL,
        x_m = turret_x_m,
        y_m = turret_y_m,
      },
    })
    local sim = Core.Simulation.new({ rng = rng })
    submit_spawns(sim, spawns, {
      ["acc-head-only"] = { SNAKE_BODY = 1 },
      ["acc-far-head"] = { SNAKE_BODY = 1 },
    })
    step_to(sim, natural_spawn_tick + 1)
    sim:drain_events()

    submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.AUTO_TURRET, cast_tick)
    assert.are.equal(cast_tick, sim:step())

    local snapshot = sim:snapshot()
    local enemy = find_snake(snapshot, "acc-head-only")
    local far_enemy = find_snake(snapshot, "acc-far-head")
    assert.is_not_nil(enemy)
    assert.is_not_nil(far_enemy)
    assert.are.equal(INITIAL_SCORE, enemy.score)
    assert.are.equal(1, #enemy.segments)
    assert.are.equal(TWO_SEGMENT_SCORE, far_enemy.score)
    assert.are.equal(2, #far_enemy.segments)
    local drops = drops_in_snapshot(snapshot)
    assert.are.equal(1, #drops)
    assert.are.equal(Protocol.PICKUP_KINDS.FOOD10, drops[1].pickup_kind)
    assert.is_near(-9.1, drops[1].x_m, EPSILON)
    assert.is_near(2.0, drops[1].y_m, EPSILON)
    assert.are.equal(enemy.entity_id, drops[1].cooldown_entity_id)

    local events = sim:drain_events()
    assert.are.equal(3, #events)
    local hit_event = events[2]
    assert.are.equal(Protocol.EVENT_TYPES.SKILL_HIT, hit_event.event_type)
    assert.are.equal(enemy.entity_id, hit_event.victim_id)
    assert.is_near(-9.1, hit_event.x_m, EPSILON)
    assert.is_near(2.0, hit_event.y_m, EPSILON)
    assert.are.equal(-SCORE_DAMAGE, hit_event.score_delta)
    assert.are.same(events, round_trip_events(events))
  end)

  it("炮台在自身释放者处于半径内时也不攻击自身", function()
    local cast_tick = 104
    local natural_spawn_tick = cast_tick - 2
    local natural_index = natural_spawn_tick / NATURAL_SPAWN_INTERVAL_TICKS
    local turret_x_m = 0
    local turret_y_m = 0
    local caster_spawn = spawn_for_pickup_position(
      "acc-caster",
      turret_x_m,
      turret_y_m,
      0,
      natural_spawn_tick
    )
    -- 同半径内加入更远敌方对照组，证明炮台真实开火且主动跳过距离更近的释放者自身。
    local enemy_spawn = spawn_for_position_at("acc-enemy", 0, -6.0, math.pi / 2, cast_tick)
    local spawns = { caster_spawn, enemy_spawn }
    local rng = build_rng(spawns, {
      [natural_index] = {
        roll = AUTO_TURRET_ROLL,
        x_m = turret_x_m,
        y_m = turret_y_m,
      },
    })
    local sim = Core.Simulation.new({ rng = rng })
    submit_spawns(sim, spawns, {
      ["acc-caster"] = { SNAKE_BODY = 1 },
      ["acc-enemy"] = { SNAKE_BODY = 5 },
    })
    step_to(sim, natural_spawn_tick + 1)
    sim:drain_events()

    submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.AUTO_TURRET, cast_tick)
    assert.are.equal(cast_tick, sim:step())
    local events = sim:drain_events()
    local tick = cast_tick
    while tick < cast_tick + 24 do
      tick = sim:step()
      local drained = sim:drain_events()
      for i = 1, #drained do
        events[#events + 1] = drained[i]
      end
    end
    local snapshot = sim:snapshot()
    local caster = find_snake(snapshot, "acc-caster")
    local enemy = find_snake(snapshot, "acc-enemy")
    assert.is_not_nil(caster)
    assert.is_not_nil(enemy)
    assert.are.equal(TWO_SEGMENT_SCORE, caster.score)
    assert.are.equal(2, #caster.segments)
    local hit_events = events_of_type(events, Protocol.EVENT_TYPES.SKILL_HIT)
    assert.is_true(#hit_events >= 3)
    for i = 1, #hit_events do
      assert.are.equal(enemy.entity_id, hit_events[i].victim_id)
    end
    assert.are.equal(Formulas.initialScore(5) - #hit_events * SCORE_DAMAGE, enemy.score)
  end)

  it("按 0.25s 整数节拍交替 8/7 tick 连续攻击，并持续扣分与缩短蛇身", function()
    local cast_tick = 104
    local natural_spawn_tick = cast_tick - 2
    local natural_index = natural_spawn_tick / NATURAL_SPAWN_INTERVAL_TICKS
    local turret_x_m = 0
    local turret_y_m = 0
    local caster_spawn = spawn_for_pickup_position(
      "acc-caster",
      turret_x_m,
      turret_y_m,
      0,
      natural_spawn_tick
    )
    local victim_spawn = spawn_for_position_at("acc-victim", 0, -6.0, math.pi / 2, cast_tick)
    local spawns = { caster_spawn, victim_spawn }
    local rng = build_rng(spawns, {
      [natural_index] = {
        roll = AUTO_TURRET_ROLL,
        x_m = turret_x_m,
        y_m = turret_y_m,
      },
    })
    local sim = Core.Simulation.new({ rng = rng })
    submit_spawns(sim, spawns, {
      ["acc-victim"] = { SNAKE_BODY = 10 },
    })
    step_to(sim, natural_spawn_tick + 1)
    local victim_before = find_snake(sim:snapshot(), "acc-victim")
    assert.are.equal(Formulas.initialScore(10), victim_before.score)
    assert.are.equal(11, #victim_before.segments)
    sim:drain_events()

    submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.AUTO_TURRET, cast_tick)
    assert.are.equal(cast_tick, sim:step())

    local hit_ticks = {}
    -- 显式字面量锁定 0.25 s 交替 8 / 7 tick 攻击节拍，不复刻配置公式自证。
    local expected_hit_ticks = { 104, 112, 119, 127, 134, 142, 149 }
    local expected_cooldowns = { 8, 7, 8, 7, 8, 7, 8 }
    local hit_count = 0

    local function collect(tick)
      local snapshot = sim:snapshot()
      local events = sim:drain_events()
      local hit_events = events_of_type(events, Protocol.EVENT_TYPES.SKILL_HIT)
      if #hit_events > 0 then
        hit_count = hit_count + 1
        hit_ticks[hit_count] = tick
        assert.are.equal(1, #hit_events)
        assert.are.equal(Protocol.SKILLS.AUTO_TURRET, hit_events[1].skill)
        assert.are.equal(-SCORE_DAMAGE, hit_events[1].score_delta)
        assert.are.equal(1, #snapshot.placed)
        assert.are.equal(expected_cooldowns[hit_count], snapshot.placed[1].cooldown_ticks)
      end
    end

    collect(cast_tick)
    for tick = cast_tick + 1, expected_hit_ticks[#expected_hit_ticks] do
      assert.are.equal(tick, sim:step())
      collect(tick)
    end

    assert.are.same(expected_hit_ticks, hit_ticks)
    local snapshot = sim:snapshot()
    local victim = find_snake(snapshot, "acc-victim")
    assert.is_not_nil(victim)
    assert.are.equal(Formulas.initialScore(10) - 7 * SCORE_DAMAGE, victim.score)
    assert.are.equal(4, #victim.segments)
    local drops = drops_in_snapshot(snapshot)
    assert.are.equal(7, #drops)
    local active_cooldown_count = 0
    for i = 1, #drops do
      assert.are.equal(Protocol.PICKUP_KINDS.FOOD10, drops[i].pickup_kind)
      if drops[i].cooldown_entity_id ~= nil then
        active_cooldown_count = active_cooldown_count + 1
        assert.are.equal(victim.entity_id, drops[i].cooldown_entity_id)
      end
    end
    assert.are.equal(4, active_cooldown_count)
    assert.is_nil(drops[1].cooldown_entity_id)
    assert.is_nil(drops[2].cooldown_entity_id)
    assert.is_nil(drops[3].cooldown_entity_id)
    assert.are.equal(VICTIM_COOLDOWN_TICKS - 22, drops[4].cooldown_ticks)
    assert.are.equal(VICTIM_COOLDOWN_TICKS - 15, drops[5].cooldown_ticks)
    assert.are.equal(VICTIM_COOLDOWN_TICKS - 7, drops[6].cooldown_ticks)
    assert.are.equal(VICTIM_COOLDOWN_TICKS, drops[7].cooldown_ticks)
    local latest = drops[#drops]
    assert.are.equal(VICTIM_COOLDOWN_TICKS, latest.cooldown_ticks)
    assert.are.equal(DROP_LIFETIME_TICKS, latest.expires_in_ticks)
  end)

  it("出生保护期间免疫扣分与掉落，保护结束后恢复命中", function()
    local cast_tick = NATURAL_SPAWN_INTERVAL_TICKS + 2
    local natural_spawn_tick = NATURAL_SPAWN_INTERVAL_TICKS
    local caster_spawn = spawn_for_pickup_position("acc-caster", 0, 0, 0, natural_spawn_tick)
    local victim_spawn = spawn_for_position_at("acc-victim", 0, 3.0, -math.pi / 2, cast_tick)
    local spawns = { caster_spawn, victim_spawn }
    local rng = build_rng(spawns, {
      [1] = { roll = AUTO_TURRET_ROLL, x_m = 0, y_m = 0 },
    })
    local sim = Core.Simulation.new({ rng = rng })
    submit_spawns(sim, spawns, {
      ["acc-victim"] = { SNAKE_BODY = 1 },
    })
    step_to(sim, natural_spawn_tick + 1)
    sim:drain_events()

    steer_to(sim, "acc-victim", 0, 0, cast_tick)
    submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.AUTO_TURRET, cast_tick)
    assert.are.equal(cast_tick, sim:step())
    local cast_events = sim:drain_events()
    assert.are.equal(1, #cast_events)
    assert.are.equal(Protocol.EVENT_TYPES.SKILL_CAST, cast_events[1].event_type)

    local unprotected_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS
    local hit_events = {}
    local drop_events = {}
    for tick = cast_tick + 1, unprotected_tick do
      steer_to(sim, "acc-victim", 0, 0, tick)
      assert.are.equal(tick, sim:step())
      local events = sim:drain_events()
      for i = 1, #events do
        if events[i].event_type == Protocol.EVENT_TYPES.SKILL_HIT then
          hit_events[#hit_events + 1] = events[i]
        elseif events[i].event_type == Protocol.EVENT_TYPES.DROP then
          drop_events[#drop_events + 1] = events[i]
        end
      end
      local snapshot = sim:snapshot()
      local victim = find_snake(snapshot, "acc-victim")
      if tick < unprotected_tick then
        assert.is_true(victim.buffs.protection_ticks > 0)
        assert.are.equal(TWO_SEGMENT_SCORE, victim.score)
        assert.are.equal(2, #victim.segments)
        assert.are.equal(0, #hit_events)
        assert.are.equal(0, #drop_events)
      elseif tick == unprotected_tick then
        assert.are.equal(0, victim.buffs.protection_ticks)
      end
    end

    local final_snapshot = sim:snapshot()
    local victim = find_snake(final_snapshot, "acc-victim")
    assert.are.equal(INITIAL_SCORE, victim.score)
    assert.are.equal(1, #victim.segments)
    assert.are.equal(1, #hit_events)
    assert.are.equal(unprotected_tick, hit_events[1].tick)
    assert.are.equal(victim.entity_id, hit_events[1].victim_id)
    assert.are.equal(1, #drop_events)
    local drops = drops_in_snapshot(final_snapshot)
    assert.are.equal(1, #drops)
    assert.are.equal(Protocol.PICKUP_KINDS.FOOD10, drops[1].pickup_kind)
  end)

  it("金钟罩期间免疫 AutoTurret 扣分与掉落且节拍继续推进", function()
    local turret_cast_tick = 104
    local auto_turret_spawn_index = (turret_cast_tick - 2) / NATURAL_SPAWN_INTERVAL_TICKS
    local golden_bell_spawn_tick = 96
    local golden_bell_spawn_index = golden_bell_spawn_tick / NATURAL_SPAWN_INTERVAL_TICKS
    local caster_spawn = spawn_for_pickup_position(
      "acc-caster",
      0,
      0,
      0,
      turret_cast_tick - 2
    )
    local victim_spawn = spawn_for_position_at("acc-victim", 0, -3.0, math.pi / 2, turret_cast_tick)
    local golden_bell_pickup_x_m, golden_bell_pickup_y_m = position_at_tick(
      victim_spawn,
      golden_bell_spawn_tick + 1
    )
    local spawns = { caster_spawn, victim_spawn }
    local rng = build_rng(spawns, {
      [golden_bell_spawn_index] = {
        roll = GOLDEN_BELL_ROLL,
        x_m = golden_bell_pickup_x_m,
        y_m = golden_bell_pickup_y_m,
      },
      [auto_turret_spawn_index] = {
        roll = AUTO_TURRET_ROLL,
        x_m = 0,
        y_m = 0,
      },
    })
    local sim = Core.Simulation.new({ rng = rng })
    submit_spawns(sim, spawns, {
      ["acc-victim"] = { SNAKE_BODY = 1 },
    })

    step_to(sim, golden_bell_spawn_tick + 1)
    assert.are.equal(
      Protocol.SKILLS.GOLDEN_BELL,
      find_snake(sim:snapshot(), "acc-victim").held_skill
    )
    sim:drain_events()
    submit_cast(sim, "acc-victim", 3, Protocol.SKILLS.GOLDEN_BELL, golden_bell_spawn_tick + 2)
    step_to(sim, golden_bell_spawn_tick + 2)
    assert.is_true(find_snake(sim:snapshot(), "acc-victim").buffs.golden_bell_ticks > 0)
    sim:drain_events()

    step_to(sim, turret_cast_tick - 1)
    assert.are.equal(
      Protocol.SKILLS.AUTO_TURRET,
      find_snake(sim:snapshot(), "acc-caster").held_skill
    )
    sim:drain_events()
    submit_cast(sim, "acc-caster", 4, Protocol.SKILLS.AUTO_TURRET, turret_cast_tick)
    -- 逐拍校验金钟罩目标留在 10 m 攻击圈内免疫扣分，同时炮台冷却按 8/7 节拍持续推进。
    local expected_cycle = {
      [104] = 8, [105] = 7, [106] = 6, [107] = 5, [108] = 4, [109] = 3, [110] = 2, [111] = 1,
      [112] = 7, [113] = 6, [114] = 5, [115] = 4, [116] = 3, [117] = 2, [118] = 1, [119] = 8,
    }
    for tick = turret_cast_tick, turret_cast_tick + 15 do
      if tick > turret_cast_tick then
        steer_to(sim, "acc-victim", 0, 0, tick)
      end
      assert.are.equal(tick, sim:step())
      local snap = sim:snapshot()
      local victim_now = find_snake(snap, "acc-victim")
      local turret_now = snap.placed[1]
      assert.is_not_nil(victim_now)
      assert.is_true(victim_now.buffs.golden_bell_ticks > 0)
      assert.is_true(distance_between(victim_now, turret_now) < 10.0)
      assert.are.equal(TWO_SEGMENT_SCORE, victim_now.score)
      assert.are.equal(2, #victim_now.segments)
      assert.are.equal(expected_cycle[tick], turret_now.cooldown_ticks)
      local drained = sim:drain_events()
      if tick == turret_cast_tick then
        assert.are.equal(1, #drained)
        assert.are.equal(Protocol.EVENT_TYPES.SKILL_CAST, drained[1].event_type)
      else
        assert.are.equal(0, #events_of_type(drained, Protocol.EVENT_TYPES.SKILL_HIT))
      end
    end
    assert.are.same({}, drops_in_snapshot(sim:snapshot()))

    -- 继续让目标留在圈内直至金钟罩到期（第 98 + 300 = 398 拍），验证到期后首个攻击节拍即恢复命中。
    local golden_bell_expire_tick = golden_bell_spawn_tick + 2 + 300
    local hit_after_expire = nil
    for tick = turret_cast_tick + 16, golden_bell_expire_tick + 10 do
      steer_to(sim, "acc-victim", 0, 0, tick)
      assert.are.equal(tick, sim:step())
      local drained = sim:drain_events()
      local hits = events_of_type(drained, Protocol.EVENT_TYPES.SKILL_HIT)
      if tick < golden_bell_expire_tick then
        assert.are.equal(0, #hits)
      elseif #hits > 0 then
        hit_after_expire = hits[1]
        break
      end
    end
    assert.is_not_nil(hit_after_expire, "金钟罩到期后炮台应立即恢复命中")
    local victim_after = find_snake(sim:snapshot(), "acc-victim")
    assert.are.equal(0, victim_after.buffs.golden_bell_ticks)
    assert.are.equal(INITIAL_SCORE, victim_after.score)
    assert.are.equal(1, #victim_after.segments)
  end)

  it("命中扣至积分小于 10 立即死亡，走统一死亡、击杀归属与掉落结算", function()
    local cast_tick = 104
    local natural_spawn_tick = cast_tick - 2
    local natural_index = natural_spawn_tick / NATURAL_SPAWN_INTERVAL_TICKS
    local caster_spawn = spawn_for_pickup_position(
      "acc-caster",
      0,
      0,
      0,
      natural_spawn_tick
    )
    local victim_spawn = spawn_for_position_at("acc-victim", -8.0, 3.0, 0, cast_tick)
    local spawns = { caster_spawn, victim_spawn }
    local rng = build_rng(spawns, {
      [natural_index] = {
        roll = AUTO_TURRET_ROLL,
        x_m = 0,
        y_m = 0,
      },
    })
    local sim = Core.Simulation.new({ rng = rng })
    submit_spawns(sim, spawns)
    step_to(sim, natural_spawn_tick + 1)
    local victim_before = find_snake(sim:snapshot(), "acc-victim")
    assert.are.equal(INITIAL_SCORE, victim_before.score)
    sim:drain_events()

    submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.AUTO_TURRET, cast_tick)
    assert.are.equal(cast_tick, sim:step())

    local snapshot = sim:snapshot()
    local caster = find_snake(snapshot, "acc-caster")
    assert.is_not_nil(caster)
    assert.is_nil(find_snake(snapshot, "acc-victim"))
    assert.is_nil(sim:snapshot("acc-caster").local_player.revive)
    assert.is_not_nil(sim:snapshot("acc-victim").local_player.revive)
    local turret = snapshot.placed[1]
    assert.is_not_nil(turret)

    local drops = drops_in_snapshot(snapshot)
    assert.are.equal(2, #drops)
    local hit_drop = nil
    local death_drop = nil
    for i = 1, #drops do
      local drop = drops[i]
      assert.are.equal(Protocol.PICKUP_KINDS.FOOD10, drop.pickup_kind)
      if drop.cooldown_entity_id ~= nil then
        hit_drop = drop
      else
        death_drop = drop
      end
    end
    assert.is_not_nil(hit_drop)
    assert.is_not_nil(death_drop)
    assert.is_near(-9.0, hit_drop.x_m, EPSILON)
    assert.is_near(3.0, hit_drop.y_m, EPSILON)
    assert.are.equal(victim_before.entity_id, hit_drop.cooldown_entity_id)
    assert.are.equal(VICTIM_COOLDOWN_TICKS, hit_drop.cooldown_ticks)
    assert.is_near(-8.0, death_drop.x_m, EPSILON)
    assert.is_near(3.0, death_drop.y_m, EPSILON)
    assert.is_nil(death_drop.cooldown_entity_id)

    local events = sim:drain_events()
    assert.are.equal(7, #events)
    assert.are.equal(Protocol.EVENT_TYPES.SKILL_CAST, events[1].event_type)
    assert.are.equal(Protocol.EVENT_TYPES.SKILL_HIT, events[2].event_type)
    assert.are.equal(turret.entity_id, events[2].entity_id)
    assert.are.equal(victim_before.entity_id, events[2].victim_id)
    assert.are.equal(Protocol.EVENT_TYPES.DROP, events[3].event_type)
    assert.are.equal(hit_drop.entity_id, events[3].pickup_id)
    assert.are.equal(Protocol.EVENT_TYPES.DEATH, events[4].event_type)
    assert.are.equal(victim_before.entity_id, events[4].entity_id)
    assert.are.equal(Protocol.DEATH_CAUSES.AUTO_TURRET, events[4].cause)
    assert.are.equal(caster.entity_id, events[4].killer_id)
    assert.is_near(-8.0, events[4].x_m, EPSILON)
    assert.is_near(3.0, events[4].y_m, EPSILON)
    assert.are.equal(Protocol.EVENT_TYPES.KILL, events[5].event_type)
    assert.are.equal(caster.entity_id, events[5].killer_id)
    assert.are.equal(victim_before.entity_id, events[5].victim_id)
    assert.are.equal(Protocol.DEATH_CAUSES.AUTO_TURRET, events[5].cause)
    assert.are.equal(Protocol.EVENT_TYPES.LEADERBOARD_DELTA, events[6].event_type)
    assert.are.equal(Protocol.LEADERBOARD_BOARDS.KILLS, events[6].board)
    assert.are.equal("acc-caster", events[6].account_id)
    assert.are.equal(1, events[6].delta)
    assert.are.equal(Protocol.EVENT_TYPES.DROP, events[7].event_type)
    assert.are.equal(death_drop.entity_id, events[7].pickup_id)
    assert.are.same(events, round_trip_events(events))
  end)

  it("单人同时最多 3 座 AutoTurret，第 4 座替换最早一座且不产出到期事件", function()
    local caster_spawn = {
      account_id = "acc-caster",
      x_m = -10,
      y_m = 0,
      heading_rad = 0,
    }
    local natural_pickups = {}
    local cast_ticks = {}
    for i = 1, 4 do
      local spawn_tick = NATURAL_SPAWN_INTERVAL_TICKS * i
      local pickup_x_m, pickup_y_m = position_at_tick(caster_spawn, spawn_tick + 1)
      natural_pickups[i] = {
        roll = AUTO_TURRET_ROLL,
        x_m = pickup_x_m,
        y_m = pickup_y_m,
      }
      cast_ticks[i] = spawn_tick + 2
    end
    local rng = build_rng({ caster_spawn }, natural_pickups)
    local sim = Core.Simulation.new({ rng = rng })
    submit_spawns(sim, { caster_spawn })

    local placed_ids = {}
    for i = 1, #cast_ticks do
      step_to(sim, cast_ticks[i] - 1)
      assert.are.equal(
        Protocol.SKILLS.AUTO_TURRET,
        find_snake(sim:snapshot(), "acc-caster").held_skill
      )
      sim:drain_events()
      submit_cast(sim, "acc-caster", 10 + i, Protocol.SKILLS.AUTO_TURRET, cast_ticks[i])
      assert.are.equal(cast_ticks[i], sim:step())
      local snapshot = sim:snapshot()
      local events = sim:drain_events()
      assert.are.equal(1, #events)
      assert.are.equal(Protocol.EVENT_TYPES.SKILL_CAST, events[1].event_type)
      assert.are.equal(math.min(i, MAX_ACTIVE_COUNT), #snapshot.placed)
      placed_ids[i] = snapshot.placed[#snapshot.placed].entity_id
      for j = 1, #snapshot.placed do
        assert.are.equal(Protocol.PLACED_KINDS.AUTO_TURRET, snapshot.placed[j].kind)
      end
    end

    local final_snapshot = sim:snapshot()
    assert.are.equal(MAX_ACTIVE_COUNT, #final_snapshot.placed)
    assert.are.equal(placed_ids[2], final_snapshot.placed[1].entity_id)
    assert.are.equal(placed_ids[3], final_snapshot.placed[2].entity_id)
    assert.are.equal(placed_ids[4], final_snapshot.placed[3].entity_id)
  end)

  it("释放者阵亡后炮台留场至到期，期间命中致死仍归属原释放者", function()
    local cast_tick = 104
    local auto_turret_spawn_index = 2
    local auto_turret_spawn_tick = NATURAL_SPAWN_INTERVAL_TICKS * auto_turret_spawn_index
    local caster_spawn = {
      account_id = "acc-caster",
      x_m = 65.0,
      y_m = 0,
      heading_rad = 0,
    }
    local auto_turret_x_m, auto_turret_y_m = position_at_tick(
      caster_spawn,
      auto_turret_spawn_tick + 1
    )
    local victim_spawn = spawn_for_position_at("acc-victim", 88.5, 2.0, 0, cast_tick)
    local spawns = { caster_spawn, victim_spawn }
    local rng = build_rng(spawns, {
      [auto_turret_spawn_index] = {
        roll = AUTO_TURRET_ROLL,
        x_m = auto_turret_x_m,
        y_m = auto_turret_y_m,
      },
    })
    local sim = Core.Simulation.new({ rng = rng })
    submit_spawns(sim, spawns)
    step_to(sim, auto_turret_spawn_tick + 1)
    local caster_before = find_snake(sim:snapshot(), "acc-caster")
    local victim_before = find_snake(sim:snapshot(), "acc-victim")
    assert.are.equal(Protocol.SKILLS.AUTO_TURRET, caster_before.held_skill)
    sim:drain_events()

    step_to(sim, cast_tick - 1)
    sim:drain_events()
    submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.AUTO_TURRET, cast_tick)
    assert.are.equal(cast_tick, sim:step())
    local cast_snapshot = sim:snapshot()
    local turret_id = cast_snapshot.placed[1].entity_id
    assert.are.equal(1, #cast_snapshot.placed)
    assert.is_nil(find_snake(cast_snapshot, "acc-victim").held_skill)
    sim:drain_events()

    Helpers.kill_at(sim, "acc-caster", cast_tick + 1)
    local after_owner_death = sim:snapshot()
    assert.is_nil(find_snake(after_owner_death, "acc-caster"))
    assert.are.equal(1, #after_owner_death.placed)
    assert.are.equal(turret_id, after_owner_death.placed[1].entity_id)
    assert.are.equal(caster_before.entity_id, after_owner_death.placed[1].owner_id)
    assert.are.equal(DURATION_TICKS - 1, after_owner_death.placed[1].remaining_ticks)
    assert.are.equal(SHORT_INTERVAL_TICKS, after_owner_death.placed[1].cooldown_ticks)
    local owner_death_events = sim:drain_events()
    assert.are.equal(3, #owner_death_events)
    assert.are.equal(Protocol.EVENT_TYPES.GM_INJECT, owner_death_events[1].event_type)
    assert.are.equal(Protocol.EVENT_TYPES.DEATH, owner_death_events[2].event_type)
    assert.are.equal(Protocol.DEATH_CAUSES.WALL, owner_death_events[2].cause)
    assert.are.equal(Protocol.EVENT_TYPES.DROP, owner_death_events[3].event_type)

    step_to(sim, cast_tick + LONG_INTERVAL_TICKS)
    local hit_snapshot = sim:snapshot()
    assert.is_nil(find_snake(hit_snapshot, "acc-victim"))
    assert.are.equal(1, #hit_snapshot.placed)
    assert.are.equal(turret_id, hit_snapshot.placed[1].entity_id)
    assert.are.equal(DURATION_TICKS - LONG_INTERVAL_TICKS, hit_snapshot.placed[1].remaining_ticks)
    local victim_drops = {}
    for i = 1, #hit_snapshot.pickups do
      local pickup = hit_snapshot.pickups[i]
      if pickup.pool == Protocol.PICKUP_POOLS.DROP
        and pickup.cooldown_entity_id == victim_before.entity_id
      then
        victim_drops[#victim_drops + 1] = pickup
      end
    end
    assert.are.equal(1, #victim_drops)
    assert.are.equal(VICTIM_COOLDOWN_TICKS, victim_drops[1].cooldown_ticks)

    local events = sim:drain_events()
    assert.are.equal(6, #events)
    assert.are.equal(Protocol.EVENT_TYPES.SKILL_HIT, events[1].event_type)
    assert.are.equal(turret_id, events[1].entity_id)
    assert.are.equal(victim_before.entity_id, events[1].victim_id)
    assert.are.equal(Protocol.EVENT_TYPES.DROP, events[2].event_type)
    assert.are.equal(Protocol.EVENT_TYPES.DEATH, events[3].event_type)
    assert.are.equal(victim_before.entity_id, events[3].entity_id)
    assert.are.equal(Protocol.DEATH_CAUSES.AUTO_TURRET, events[3].cause)
    assert.are.equal(caster_before.entity_id, events[3].killer_id)
    assert.are.equal(Protocol.EVENT_TYPES.KILL, events[4].event_type)
    assert.are.equal(caster_before.entity_id, events[4].killer_id)
    assert.are.equal(victim_before.entity_id, events[4].victim_id)
    assert.are.equal(Protocol.EVENT_TYPES.LEADERBOARD_DELTA, events[5].event_type)
    assert.are.equal("acc-caster", events[5].account_id)
    assert.are.equal(Protocol.EVENT_TYPES.DROP, events[6].event_type)
    assert.are.same(events, round_trip_events(events))

    step_to(sim, cast_tick + 899)
    local last_tick = sim:snapshot()
    assert.are.equal(1, #last_tick.placed)
    assert.are.equal(1, last_tick.placed[1].remaining_ticks)
    sim:drain_events()

    step_to(sim, cast_tick + DURATION_TICKS)
    assert.are.same({}, sim:snapshot().placed)
    local expire_events = events_of_type(
      sim:drain_events(),
      Protocol.EVENT_TYPES.SKILL_EXPIRE
    )
    assert.are.equal(1, #expire_events)
    assert.are.equal(turret_id, expire_events[1].entity_id)
    assert.are.equal(cast_tick + DURATION_TICKS, expire_events[1].tick)
  end)

  it("释放者存活时离开房间立即清理其 AutoTurret 且不产生掉落", function()
    local cast_tick = NATURAL_SPAWN_INTERVAL_TICKS + 2
    local natural_spawn_tick = NATURAL_SPAWN_INTERVAL_TICKS
    local caster_spawn = spawn_for_pickup_position("acc-caster", 0, 0, 0, natural_spawn_tick)
    local rng = build_rng({ caster_spawn }, {
      [1] = { roll = AUTO_TURRET_ROLL, x_m = 0, y_m = 0 },
    })
    local sim = Core.Simulation.new({ rng = rng })
    submit_spawns(sim, { caster_spawn })
    step_to(sim, natural_spawn_tick + 1)
    sim:drain_events()

    submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.AUTO_TURRET, cast_tick)
    assert.are.equal(cast_tick, sim:step())
    assert.are.equal(1, #sim:snapshot().placed)
    sim:drain_events()

    assert.is_true(sim:leave("acc-caster"))
    local snapshot = sim:snapshot()
    assert.are.same({}, snapshot.snakes)
    assert.are.same({}, snapshot.placed)
    assert.are.same({}, drops_in_snapshot(snapshot))
    assert.are.same({}, events_of_type(sim:drain_events(), Protocol.EVENT_TYPES.DROP))
  end)

  it("释放者阵亡复活后再离开房间仍清理其旧 AutoTurret", function()
    local cast_tick = 104
    local auto_turret_spawn_index = 2
    local auto_turret_spawn_tick = NATURAL_SPAWN_INTERVAL_TICKS * auto_turret_spawn_index
    local caster_spawn = {
      account_id = "acc-caster",
      x_m = 65.0,
      y_m = 0,
      heading_rad = 0,
    }
    local auto_turret_x_m, auto_turret_y_m = position_at_tick(
      caster_spawn,
      auto_turret_spawn_tick + 1
    )
    local rng = build_rng({ caster_spawn }, {
      [auto_turret_spawn_index] = {
        roll = AUTO_TURRET_ROLL,
        x_m = auto_turret_x_m,
        y_m = auto_turret_y_m,
      },
    })
    local sim = Core.Simulation.new({ rng = rng })
    assert.is_true(sim:set_account_context("acc-caster", {
      paradise_coins = Config.REVIVE.PARADISE_COIN_REVIVE_PRICE,
    }))
    submit_spawns(sim, { caster_spawn })
    step_to(sim, auto_turret_spawn_tick + 1)
    local old_caster = find_snake(sim:snapshot(), "acc-caster")
    sim:drain_events()
    step_to(sim, cast_tick - 1)
    sim:drain_events()
    submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.AUTO_TURRET, cast_tick)
    step_to(sim, cast_tick)
    local cast_snapshot = sim:snapshot()
    local turret = cast_snapshot.placed[1]
    assert.are.equal(old_caster.entity_id, turret.owner_id)
    sim:drain_events()

    Helpers.kill_at(sim, "acc-caster", cast_tick + 1)
    assert.is_nil(find_snake(sim:snapshot(), "acc-caster"))
    assert.are.equal(1, #sim:snapshot().placed)
    local revive_tick = cast_tick + 2
    assert.are.equal(true, sim:submit(
      "acc-caster",
      Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 4, {
        request_id = "acc-caster:revive",
        mode = Protocol.REVIVE_MODES.PARADISE_COIN,
      }),
      revive_tick
    ))
    step_to(sim, revive_tick)
    local revived_snapshot = sim:snapshot()
    local revived = find_snake(revived_snapshot, "acc-caster")
    assert.is_not_nil(revived)
    assert.is_true(old_caster.entity_id ~= revived.entity_id)
    assert.are.equal(1, #revived_snapshot.placed)
    assert.are.equal(old_caster.entity_id, revived_snapshot.placed[1].owner_id)
    sim:drain_events()

    assert.is_true(sim:leave("acc-caster"))
    local left_snapshot = sim:snapshot()
    assert.are.same({}, left_snapshot.snakes)
    assert.are.same({}, left_snapshot.placed)
    assert.are.same({}, events_of_type(sim:drain_events(), Protocol.EVENT_TYPES.DROP))
  end)

  it("受击 Food10 对受害者保持 30 tick 冷却：冷却期贴近不可拾、其他蛇可拾、到期后受害者可拾", function()
    local cast_tick = 104
    local auto_turret_spawn_index = (cast_tick - 2) / NATURAL_SPAWN_INTERVAL_TICKS
    local caster_spawn = spawn_for_pickup_position("acc-caster", 0, 0, 0, cast_tick - 2)
    -- 场景 A：受害者真实回到掉落物上验证 30 tick 冷却期不可拾取，冷却归零后立即拾取。
    do
      local victim_spawn = spawn_for_position_at("acc-victim", -8.5, 0, 0, cast_tick)
      local spawns = { caster_spawn, victim_spawn }
      local sim = Core.Simulation.new({
        rng = build_rng(spawns, {
          [auto_turret_spawn_index] = { roll = AUTO_TURRET_ROLL, x_m = 0, y_m = 0 },
        }),
      })
      submit_spawns(sim, spawns, { ["acc-victim"] = { SNAKE_BODY = 1 } })
      step_to(sim, cast_tick - 1)
      sim:drain_events()
      submit_cast(sim, "acc-caster", 4, Protocol.SKILLS.AUTO_TURRET, cast_tick)
      assert.are.equal(cast_tick, sim:step())

      local hit_snapshot = sim:snapshot()
      local victim = find_snake(hit_snapshot, "acc-victim")
      local hit_drops = drops_in_snapshot(hit_snapshot)
      assert.are.equal(1, #hit_drops)
      local drop_x_m, drop_y_m = hit_drops[1].x_m, hit_drops[1].y_m
      assert.are.equal(victim.entity_id, hit_drops[1].cooldown_entity_id)
      assert.are.equal(VICTIM_COOLDOWN_TICKS, hit_drops[1].cooldown_ticks)
      sim:drain_events()
      -- 释放者离房移除炮台，避免后续干扰对同一掉落物的冷却与拾取观察。
      assert.is_true(sim:leave("acc-caster"))
      sim:drain_events()

      local close_blocked_ticks = 0
      for tick = cast_tick + 1, cast_tick + VICTIM_COOLDOWN_TICKS - 1 do
        steer_to(sim, "acc-victim", drop_x_m, drop_y_m, tick)
        assert.are.equal(tick, sim:step())
        local snap = sim:snapshot()
        local victim_now = find_snake(snap, "acc-victim")
        local drops_now = drops_in_snapshot(snap)
        assert.are.equal(1, #drops_now)
        assert.are.equal(cast_tick + VICTIM_COOLDOWN_TICKS - tick, drops_now[1].cooldown_ticks)
        assert.are.equal(INITIAL_SCORE, victim_now.score)
        if distance_between(victim_now, drops_now[1]) < 0.5 then
          close_blocked_ticks = close_blocked_ticks + 1
        end
        sim:drain_events()
      end
      assert.is_true(close_blocked_ticks > 0, "冷却期内受害者应真实穿过掉落物且仍无法拾取")

      -- 冷却到期后受害者贴近掉落物立即拾取并恢复 20 分。
      local picked_tick = nil
      for tick = cast_tick + VICTIM_COOLDOWN_TICKS, cast_tick + VICTIM_COOLDOWN_TICKS + 45 do
        steer_to(sim, "acc-victim", drop_x_m, drop_y_m, tick)
        assert.are.equal(tick, sim:step())
        local events = sim:drain_events()
        local pickups = events_of_type(events, Protocol.EVENT_TYPES.PICKUP)
        if #pickups > 0 then
          picked_tick = tick
          assert.are.equal(victim.entity_id, pickups[1].entity_id)
          assert.are.equal(Protocol.PICKUP_KINDS.FOOD10, pickups[1].pickup_kind)
          break
        end
      end
      assert.is_not_nil(picked_tick, "冷却到期后受害者应可拾取该 Food10")
      assert.is_true(picked_tick >= cast_tick + VICTIM_COOLDOWN_TICKS)
      local after_pick = sim:snapshot()
      assert.are.equal(TWO_SEGMENT_SCORE, find_snake(after_pick, "acc-victim").score)
      assert.are.same({}, drops_in_snapshot(after_pick))
    end

    -- 场景 B：冷却期内其他蛇可立即拾取该 Food10。
    do
      local golden_bell_spawn_tick = 96
      local golden_bell_spawn_index = golden_bell_spawn_tick / NATURAL_SPAWN_INTERVAL_TICKS
      local victim_spawn = spawn_for_position_at("acc-victim", -8.5, 0, 0, cast_tick)
      local looter_tick104_y_m = -0.45 - BASE_STEP_M
      local looter_spawn = spawn_for_position_at(
        "acc-looter",
        -9.5,
        looter_tick104_y_m,
        math.pi / 2,
        cast_tick
      )
      local golden_bell_pickup_x_m, golden_bell_pickup_y_m = position_at_tick(
        looter_spawn,
        golden_bell_spawn_tick + 1
      )
      local spawns = { caster_spawn, victim_spawn, looter_spawn }
      local sim = Core.Simulation.new({
        rng = build_rng(spawns, {
          [golden_bell_spawn_index] = {
            roll = GOLDEN_BELL_ROLL,
            x_m = golden_bell_pickup_x_m,
            y_m = golden_bell_pickup_y_m,
          },
          [auto_turret_spawn_index] = { roll = AUTO_TURRET_ROLL, x_m = 0, y_m = 0 },
        }),
      })
      submit_spawns(sim, spawns, { ["acc-victim"] = { SNAKE_BODY = 1 } })
      step_to(sim, golden_bell_spawn_tick + 1)
      sim:drain_events()
      submit_cast(sim, "acc-looter", 3, Protocol.SKILLS.GOLDEN_BELL, golden_bell_spawn_tick + 2)
      step_to(sim, golden_bell_spawn_tick + 2)
      sim:drain_events()
      step_to(sim, cast_tick - 1)
      sim:drain_events()
      submit_cast(sim, "acc-caster", 4, Protocol.SKILLS.AUTO_TURRET, cast_tick)
      assert.are.equal(cast_tick, sim:step())
      sim:drain_events()

      assert.are.equal(cast_tick + 1, sim:step())
      local after = sim:snapshot()
      local victim_after = find_snake(after, "acc-victim")
      local looter_after = find_snake(after, "acc-looter")
      assert.are.equal(INITIAL_SCORE, victim_after.score)
      assert.are.equal(TWO_SEGMENT_SCORE, looter_after.score)
      assert.are.equal(2, #looter_after.segments)
      assert.are.same({}, drops_in_snapshot(after))
      local events = sim:drain_events()
      assert.are.equal(1, #events)
      assert.are.equal(Protocol.EVENT_TYPES.PICKUP, events[1].event_type)
      assert.are.equal(looter_after.entity_id, events[1].entity_id)
      assert.are.equal(Protocol.PICKUP_KINDS.FOOD10, events[1].pickup_kind)
      assert.are.equal(Config.FOOD.Food10.SCORE, events[1].score_delta)
    end
  end)
end)

describe("R1保级：技能扣减致死后的保级复活积分真源", function()
  it("R1保级：炮台扣掉最后一节致死后保级复活恢复攻击前积分与蛇身", function()
    local cast_tick = 104
    local natural_spawn_tick = cast_tick - 2
    local natural_index = natural_spawn_tick / NATURAL_SPAWN_INTERVAL_TICKS
    local caster_spawn = spawn_for_pickup_position("acc-caster", 0, 0, 0, natural_spawn_tick)
    local victim_spawn = spawn_for_position_at("acc-victim", -8.0, 3.0, 0, cast_tick)
    local rng = build_rng({ caster_spawn, victim_spawn }, {
      [natural_index] = { roll = AUTO_TURRET_ROLL, x_m = 0, y_m = 0 },
    })
    local sim = Core.Simulation.new({ rng = rng })
    submit_spawns(sim, { caster_spawn, victim_spawn })
    local price = Config.REVIVE.KEEP_REVIVE_PRICE_GOLD_BEANS
    assert.is_true(sim:set_account_context("acc-victim", { gold_beans = price }))
    step_to(sim, natural_spawn_tick + 1)
    local before_hit = find_snake(sim:snapshot(), "acc-victim")
    assert.are.equal(INITIAL_SCORE, before_hit.score)
    sim:drain_events()

    submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.AUTO_TURRET, cast_tick)
    step_to(sim, cast_tick)
    assert.is_nil(find_snake(sim:snapshot(), "acc-victim"))
    assert.is_not_nil(sim:snapshot("acc-victim").local_player.revive)
    sim:drain_events()

    local revive_tick = cast_tick + 1
    assert.is_true(sim:submit("acc-victim", Protocol.new_message(
      Protocol.MESSAGE_TYPES.CHOOSE_REVIVE,
      4,
      {
        request_id = "victim-keep-after-turret",
        mode = Protocol.REVIVE_MODES.KEEP_REVIVE,
      }
    ), revive_tick))
    assert.are.equal(revive_tick, sim:step())

    local snap = sim:snapshot("acc-victim")
    local revived = find_snake(snap, "acc-victim")
    assert.is_not_nil(revived, "保级复活后受害者应存活入场")
    assert.is_nil(snap.local_player.revive)
    assert.are.equal(INITIAL_SCORE, revived.score, "应恢复致死炮击前的积分而非扣后的 0 分")
    assert.are.equal(INITIAL_SCORE / 10, #revived.segments)
    assert.are.equal(price, snap.local_player.gold_beans)
    assert.is_true(revived.buffs.protection_ticks > 0)
  end)
end)
