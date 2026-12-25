local Core = require("tests.support.player_core")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Helpers = require("tests.support.arena_test_helpers")

local Config = Kernel.Config

local EPSILON = Helpers.EPSILON
local SPAWN_TICK = Helpers.SPAWN_TICK
local SPAWN_PROTECTION_TICKS = Helpers.SPAWN_PROTECTION_TICKS
local NATURAL_SPAWN_INTERVAL_TICKS = Helpers.NATURAL_SPAWN_INTERVAL_TICKS
local BASE_STEP_M = Helpers.BASE_STEP_M
local SLASH_EFFECT_TICKS = assert(math.tointeger(
  Config.SKILLS.Scalpel.SLASH_EFFECT_DURATION_S * Config.TICK_RATE
))

local SCALPEL_ROLL = 881
local GOLDEN_BELL_ROLL = 901
local FOOD1_ROLL = Helpers.FOOD1_ROLL

local build_rng = Helpers.build_rng
local step_to = Helpers.step_to
local find_snake = Helpers.find_snake
local drop_pickups = Helpers.drops_in_snapshot
local submit_cast = Helpers.submit_cast
local round_trip_events = Helpers.round_trip_events
local round_trip_snapshot = Helpers.round_trip_snapshot

local function submit_spawns(sim, accounts, permanent_levels)
  Helpers.submit_spawns(sim, accounts, permanent_levels, SPAWN_TICK)
  assert.are.equal(SPAWN_TICK, sim:step())
  sim:drain_events()
end

describe("server.arena 公开门面：Scalpel 手术刀", function()
  it("释放手术刀消耗头顶技能，生成 ScalpelSlash 几何快照与事件并按 tick 清理", function()
    local caster_spawn = { x_m = -80, y_m = 0, heading_rad = 0 }
    local rng = build_rng({ caster_spawn }, {
      { roll = SCALPEL_ROLL, at_spawn = caster_spawn },
    })
    local sim = Core.Simulation.new({ rng = rng })
    local accounts = { "acc-caster" }
    submit_spawns(sim, accounts)

    step_to(sim, NATURAL_SPAWN_INTERVAL_TICKS + 1)
    local holding = find_snake(sim:snapshot(), "acc-caster")
    assert.are.equal(Protocol.SKILLS.SCALPEL, holding.held_skill)
    sim:drain_events()

    local cast_tick = NATURAL_SPAWN_INTERVAL_TICKS + 2
    local caster_before = find_snake(sim:snapshot(), "acc-caster")
    submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.SCALPEL, cast_tick)
    assert.are.equal(cast_tick, sim:step())

    local snapshot = sim:snapshot()
    local caster = find_snake(snapshot, "acc-caster")
    assert.is_not_nil(caster)
    assert.is_nil(caster.held_skill)
    assert.are.equal(1, #snapshot.effects)
    local effect = snapshot.effects[1]
    assert.are.equal("integer", math.type(effect.entity_id))
    assert.are.equal(Protocol.EFFECT_KINDS.SCALPEL_SLASH, effect.kind)
    assert.are.equal(caster.entity_id, effect.owner_id)
    assert.is_near(caster_before.x_m, effect.x_m, EPSILON)
    assert.is_near(caster_before.y_m, effect.y_m, EPSILON)
    assert.is_near(caster_before.heading_rad, effect.heading_rad, EPSILON)
    assert.are.equal(Config.SKILLS.Scalpel.LENGTH_M, effect.length_m)
    assert.are.equal(Config.SKILLS.Scalpel.WIDTH_M, effect.width_m)
    assert.are.equal(SLASH_EFFECT_TICKS, effect.remaining_ticks)
    assert.are.equal("integer", math.type(effect.remaining_ticks))

    local events = sim:drain_events()
    assert.are.equal(1, #events)
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.SKILL_CAST,
      tick = cast_tick,
      entity_id = caster.entity_id,
      skill = Protocol.SKILLS.SCALPEL,
      x_m = caster_before.x_m,
      y_m = caster_before.y_m,
      heading_rad = caster_before.heading_rad,
      length_m = Config.SKILLS.Scalpel.LENGTH_M,
      width_m = Config.SKILLS.Scalpel.WIDTH_M,
      duration_ticks = SLASH_EFFECT_TICKS,
    }, events[1])
    assert.are.same(events, round_trip_events(events))

    local encoded_snapshot = round_trip_snapshot(snapshot, 1)
    assert.are.equal(1, #encoded_snapshot.effects)
    assert.are.equal(Protocol.EFFECT_KINDS.SCALPEL_SLASH, encoded_snapshot.effects[1].kind)
    assert.are.equal(SLASH_EFFECT_TICKS, encoded_snapshot.effects[1].remaining_ticks)

    step_to(sim, cast_tick + SLASH_EFFECT_TICKS - 1)
    local ticking = sim:snapshot()
    assert.are.equal(1, #ticking.effects)
    assert.are.equal(1, ticking.effects[1].remaining_ticks)
    assert.are.same({}, sim:drain_events())

    step_to(sim, cast_tick + SLASH_EFFECT_TICKS)
    local finished = sim:snapshot()
    assert.are.same({}, finished.effects)
    assert.are.same({}, sim:drain_events())

    local recast_tick = cast_tick + SLASH_EFFECT_TICKS + 1
    submit_cast(sim, "acc-caster", 4, Protocol.SKILLS.SCALPEL, recast_tick)
    step_to(sim, recast_tick)
    assert.are.same({}, sim:snapshot().effects)
    assert.are.same({}, sim:drain_events())
  end)

  it("斩中矩形内敌方蛇头直接击杀并归属释放者，不伤自身", function()
    local caster_spawn = { x_m = -80, y_m = 0, heading_rad = 0 }
    local target_spawn = { x_m = -73.5, y_m = 0, heading_rad = 0 }
    local rng = build_rng({ caster_spawn, target_spawn }, {
      { roll = SCALPEL_ROLL, at_spawn = caster_spawn },
    })
    local sim = Core.Simulation.new({ rng = rng })
    local accounts = { "acc-caster", "acc-target" }
    submit_spawns(sim, accounts, {
      ["acc-target"] = { SNAKE_BODY = 2 },
    })

    local cast_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS
    step_to(sim, cast_tick - 1)
    local before = sim:snapshot()
    local caster_before = find_snake(before, "acc-caster")
    local target_before = find_snake(before, "acc-target")
    assert.are.equal(Protocol.SKILLS.SCALPEL, caster_before.held_skill)
    assert.are.equal(1, caster_before.buffs.protection_ticks)
    assert.are.equal(1, target_before.buffs.protection_ticks)
    assert.are.equal(3, #target_before.segments)
    assert.are.equal(30, target_before.score)
    sim:drain_events()

    submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.SCALPEL, cast_tick)
    assert.are.equal(cast_tick, sim:step())

    local snapshot = sim:snapshot()
    local caster = find_snake(snapshot, "acc-caster")
    assert.is_not_nil(caster)
    assert.is_nil(caster.held_skill)
    assert.are.equal(10, caster.score)
    assert.are.equal(1, #caster.segments)
    assert.is_nil(find_snake(snapshot, "acc-target"))
    assert.are.equal(1, #snapshot.effects)
    local drops = drop_pickups(snapshot)
    assert.are.equal(1, #drops)
    local drop = drops[1]
    assert.are.equal(Protocol.PICKUP_KINDS.FOOD10, drop.pickup_kind)
    assert.are.equal(Protocol.PICKUP_POOLS.DROP, drop.pool)
    assert.is_near(target_before.segments[1].x_m, drop.x_m, EPSILON)
    assert.is_near(target_before.segments[1].y_m, drop.y_m, EPSILON)
    local target_player = sim:snapshot("acc-target").local_player
    assert.is_not_nil(target_player)
    assert.are.equal("acc-target", target_player.account_id)
    assert.are.equal(target_before.entity_id, target_player.entity_id)
    assert.is_not_nil(target_player.revive)
    assert.are.equal(
      Config.REVIVE.WAIT_BASE_S * Config.TICK_RATE,
      target_player.revive.remaining_ticks
    )

    local events = sim:drain_events()
    assert.are.equal(5, #events)
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.SKILL_CAST,
      tick = cast_tick,
      entity_id = caster.entity_id,
      skill = Protocol.SKILLS.SCALPEL,
      x_m = caster_before.x_m,
      y_m = caster_before.y_m,
      heading_rad = caster_before.heading_rad,
      length_m = Config.SKILLS.Scalpel.LENGTH_M,
      width_m = Config.SKILLS.Scalpel.WIDTH_M,
      duration_ticks = SLASH_EFFECT_TICKS,
    }, events[1])
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.DEATH,
      tick = cast_tick,
      entity_id = target_before.entity_id,
      cause = Protocol.DEATH_CAUSES.SCALPEL,
      killer_id = caster.entity_id,
      x_m = target_before.x_m,
      y_m = target_before.y_m,
    }, events[2])
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.KILL,
      tick = cast_tick,
      killer_id = caster.entity_id,
      victim_id = target_before.entity_id,
      cause = Protocol.DEATH_CAUSES.SCALPEL,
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
      pickup_id = drop.entity_id,
      pickup_kind = Protocol.PICKUP_KINDS.FOOD10,
      source_entity_id = target_before.entity_id,
      x_m = drop.x_m,
      y_m = drop.y_m,
    }, events[5])
    assert.are.same(events, round_trip_events(events))
    assert.are.equal(1, #round_trip_snapshot(snapshot, 1).effects)
  end)

  it("矩形外（超宽、超长、背后）的敌方蛇头不被斩中", function()
    local caster_spawn = { x_m = -80, y_m = 0, heading_rad = 0 }
    local wide_spawn = { x_m = -73.5, y_m = 1.2, heading_rad = 0 }
    local far_spawn = { x_m = -64, y_m = 0, heading_rad = 0 }
    local behind_spawn = { x_m = -88, y_m = 0, heading_rad = 0 }
    local rng = build_rng(
      { caster_spawn, wide_spawn, far_spawn, behind_spawn },
      { { roll = SCALPEL_ROLL, at_spawn = caster_spawn } }
    )
    local sim = Core.Simulation.new({ rng = rng })
    local accounts = { "acc-caster", "acc-wide", "acc-far", "acc-behind" }
    submit_spawns(sim, accounts)

    local cast_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS
    step_to(sim, cast_tick - 1)
    assert.are.equal(Protocol.SKILLS.SCALPEL, find_snake(sim:snapshot(), "acc-caster").held_skill)
    sim:drain_events()

    submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.SCALPEL, cast_tick)
    assert.are.equal(cast_tick, sim:step())

    local snapshot = sim:snapshot()
    assert.is_not_nil(find_snake(snapshot, "acc-caster"))
    assert.is_not_nil(find_snake(snapshot, "acc-wide"))
    assert.is_not_nil(find_snake(snapshot, "acc-far"))
    assert.is_not_nil(find_snake(snapshot, "acc-behind"))
    assert.are.same({}, drop_pickups(snapshot))
    assert.are.equal(1, #snapshot.effects)
    assert.is_nil(sim:snapshot("acc-caster").local_player.revive)
    assert.is_nil(sim:snapshot("acc-wide").local_player.revive)
    assert.is_nil(sim:snapshot("acc-far").local_player.revive)
    assert.is_nil(sim:snapshot("acc-behind").local_player.revive)
    local events = sim:drain_events()
    assert.are.equal(1, #events)
    assert.are.equal(Protocol.EVENT_TYPES.SKILL_CAST, events[1].event_type)
  end)

  it("仅命中敌方蛇身时自最靠前被斩节起爆出 Food10、扣分保留余数并缩短蛇身", function()
    local caster_spawn = { x_m = -80, y_m = 0, heading_rad = 0 }
    local target_spawn = { x_m = -68.4, y_m = 0, heading_rad = 0 }
    local rng = build_rng({ caster_spawn, target_spawn }, {
      { roll = FOOD1_ROLL, at_spawn = target_spawn },
      { roll = SCALPEL_ROLL, at_spawn = caster_spawn },
    })
    local sim = Core.Simulation.new({ rng = rng })
    local accounts = { "acc-caster", "acc-target" }
    submit_spawns(sim, accounts, {
      ["acc-target"] = { SNAKE_BODY = 2 },
    })

    local cast_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS
    step_to(sim, cast_tick - 1)
    local before = sim:snapshot()
    local caster_before = find_snake(before, "acc-caster")
    local target_before = find_snake(before, "acc-target")
    assert.are.equal(Protocol.SKILLS.SCALPEL, caster_before.held_skill)
    assert.are.equal(31, target_before.score)
    assert.are.equal(3, #target_before.segments)
    assert.is_true(target_before.segments[1].x_m - caster_before.x_m > Config.SKILLS.Scalpel.LENGTH_M)
    assert.is_true(target_before.segments[2].x_m - caster_before.x_m <= Config.SKILLS.Scalpel.LENGTH_M)
    assert.is_true(target_before.segments[3].x_m - caster_before.x_m <= Config.SKILLS.Scalpel.LENGTH_M)
    sim:drain_events()

    submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.SCALPEL, cast_tick)
    assert.are.equal(cast_tick, sim:step())

    local snapshot = sim:snapshot()
    local caster = find_snake(snapshot, "acc-caster")
    local target = find_snake(snapshot, "acc-target")
    assert.is_not_nil(caster)
    assert.is_not_nil(target)
    assert.is_nil(caster.held_skill)
    assert.is_nil(target.held_skill)
    assert.are.equal(11, target.score)
    assert.are.equal(1, #target.segments)
    assert.is_nil(sim:snapshot("acc-caster").local_player.revive)
    assert.is_nil(sim:snapshot("acc-target").local_player.revive)

    local drops = drop_pickups(snapshot)
    assert.are.equal(2, #drops)
    assert.are.equal(Protocol.PICKUP_KINDS.FOOD10, drops[1].pickup_kind)
    assert.are.equal(Protocol.PICKUP_KINDS.FOOD10, drops[2].pickup_kind)
    assert.are.equal(Protocol.PICKUP_POOLS.DROP, drops[1].pool)
    assert.are.equal(Protocol.PICKUP_POOLS.DROP, drops[2].pool)
    assert.are.equal(
      Config.DROP_POOL.ITEM_LIFETIME_S * Config.TICK_RATE,
      drops[1].expires_in_ticks
    )
    assert.is_nil(drops[1].cooldown_entity_id)
    assert.is_nil(drops[1].cooldown_ticks)
    assert.is_near(target_before.segments[2].x_m, drops[1].x_m, EPSILON)
    assert.is_near(target_before.segments[2].y_m, drops[1].y_m, EPSILON)
    assert.is_near(target_before.segments[3].x_m, drops[2].x_m, EPSILON)
    assert.is_near(target_before.segments[3].y_m, drops[2].y_m, EPSILON)

    local events = sim:drain_events()
    assert.are.equal(4, #events)
    assert.are.equal(Protocol.EVENT_TYPES.SKILL_CAST, events[1].event_type)
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.SKILL_HIT,
      tick = cast_tick,
      entity_id = caster.entity_id,
      victim_id = target_before.entity_id,
      skill = Protocol.SKILLS.SCALPEL,
      x_m = target_before.segments[2].x_m,
      y_m = target_before.segments[2].y_m,
      score_delta = -20,
    }, events[2])
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.DROP,
      tick = cast_tick,
      pickup_id = drops[1].entity_id,
      pickup_kind = Protocol.PICKUP_KINDS.FOOD10,
      source_entity_id = target_before.entity_id,
      x_m = drops[1].x_m,
      y_m = drops[1].y_m,
    }, events[3])
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.DROP,
      tick = cast_tick,
      pickup_id = drops[2].entity_id,
      pickup_kind = Protocol.PICKUP_KINDS.FOOD10,
      source_entity_id = target_before.entity_id,
      x_m = drops[2].x_m,
      y_m = drops[2].y_m,
    }, events[4])
    assert.are.same(events, round_trip_events(events))
    local encoded = round_trip_snapshot(snapshot, 1)
    assert.are.equal(2, #drop_pickups(encoded))
  end)

  it("斩断第 1 节致积分 < 10 时立即走统一死亡结算", function()
    local caster_spawn = { x_m = -80, y_m = 0, heading_rad = 0 }
    local target_spawn = { x_m = -69.5, y_m = 0, heading_rad = 0 }
    local rng = build_rng({ caster_spawn, target_spawn }, {
      { roll = FOOD1_ROLL, at_spawn = target_spawn },
      { roll = SCALPEL_ROLL, at_spawn = caster_spawn },
      { roll = GOLDEN_BELL_ROLL, at_spawn = target_spawn },
    })
    local sim = Core.Simulation.new({ rng = rng })
    local accounts = { "acc-caster", "acc-target" }
    submit_spawns(sim, accounts, {
      ["acc-target"] = { SNAKE_BODY = 2 },
    })

    local cast_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS
    step_to(sim, cast_tick - 1)
    local before = sim:snapshot()
    local caster_before = find_snake(before, "acc-caster")
    local target_before = find_snake(before, "acc-target")
    assert.are.equal(Protocol.SKILLS.SCALPEL, caster_before.held_skill)
    assert.are.equal(Protocol.SKILLS.GOLDEN_BELL, target_before.held_skill)
    assert.are.equal(31, target_before.score)
    assert.are.equal(3, #target_before.segments)
    assert.is_true(target_before.x_m - caster_before.x_m > Config.SKILLS.Scalpel.LENGTH_M)
    assert.is_true(target_before.segments[1].x_m - caster_before.x_m <= Config.SKILLS.Scalpel.LENGTH_M)
    sim:drain_events()

    submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.SCALPEL, cast_tick)
    assert.are.equal(cast_tick, sim:step())

    local snapshot = sim:snapshot()
    assert.is_not_nil(find_snake(snapshot, "acc-caster"))
    assert.is_nil(find_snake(snapshot, "acc-target"))
    local target_player = sim:snapshot("acc-target").local_player
    assert.is_not_nil(target_player)
    assert.are.equal("acc-target", target_player.account_id)
    assert.is_not_nil(target_player.revive)
    assert.are.equal(
      Config.REVIVE.WAIT_BASE_S * Config.TICK_RATE,
      target_player.revive.remaining_ticks
    )

    local drops = drop_pickups(snapshot)
    assert.are.equal(5, #drops)
    local food10_count = 0
    local golden_bell_count = 0
    for i = 1, #drops do
      if drops[i].pickup_kind == Protocol.PICKUP_KINDS.FOOD10 then
        food10_count = food10_count + 1
      elseif drops[i].pickup_kind == Protocol.PICKUP_KINDS.GOLDEN_BELL then
        golden_bell_count = golden_bell_count + 1
      end
    end
    assert.are.equal(4, food10_count)
    assert.are.equal(1, golden_bell_count)
    assert.is_near(target_before.segments[1].x_m, drops[1].x_m, EPSILON)
    assert.is_near(target_before.segments[1].y_m, drops[1].y_m, EPSILON)
    assert.is_near(target_before.segments[2].x_m, drops[2].x_m, EPSILON)
    assert.is_near(target_before.segments[2].y_m, drops[2].y_m, EPSILON)
    assert.is_near(target_before.segments[3].x_m, drops[3].x_m, EPSILON)
    assert.is_near(target_before.segments[3].y_m, drops[3].y_m, EPSILON)
    assert.is_near(target_before.x_m, drops[4].x_m, EPSILON)
    assert.is_near(target_before.y_m, drops[4].y_m, EPSILON)
    assert.is_near(target_before.x_m, drops[5].x_m, EPSILON)
    assert.is_near(target_before.y_m, drops[5].y_m, EPSILON)

    local events = sim:drain_events()
    assert.are.equal(10, #events)
    assert.are.equal(Protocol.EVENT_TYPES.SKILL_CAST, events[1].event_type)
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.SKILL_HIT,
      tick = cast_tick,
      entity_id = caster_before.entity_id,
      victim_id = target_before.entity_id,
      skill = Protocol.SKILLS.SCALPEL,
      x_m = target_before.segments[1].x_m,
      y_m = target_before.segments[1].y_m,
      score_delta = -30,
    }, events[2])
    assert.are.equal(Protocol.EVENT_TYPES.DROP, events[3].event_type)
    assert.are.equal(Protocol.EVENT_TYPES.DROP, events[4].event_type)
    assert.are.equal(Protocol.EVENT_TYPES.DROP, events[5].event_type)
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.DEATH,
      tick = cast_tick,
      entity_id = target_before.entity_id,
      cause = Protocol.DEATH_CAUSES.SCALPEL,
      killer_id = caster_before.entity_id,
      x_m = target_before.x_m,
      y_m = target_before.y_m,
    }, events[6])
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.KILL,
      tick = cast_tick,
      killer_id = caster_before.entity_id,
      victim_id = target_before.entity_id,
      cause = Protocol.DEATH_CAUSES.SCALPEL,
    }, events[7])
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.LEADERBOARD_DELTA,
      tick = cast_tick,
      board = Protocol.LEADERBOARD_BOARDS.KILLS,
      account_id = "acc-caster",
      delta = 1,
    }, events[8])
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.DROP,
      tick = cast_tick,
      pickup_id = drops[4].entity_id,
      pickup_kind = Protocol.PICKUP_KINDS.FOOD10,
      source_entity_id = target_before.entity_id,
      x_m = drops[4].x_m,
      y_m = drops[4].y_m,
    }, events[9])
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.DROP,
      tick = cast_tick,
      pickup_id = drops[5].entity_id,
      pickup_kind = Protocol.PICKUP_KINDS.GOLDEN_BELL,
      source_entity_id = target_before.entity_id,
      x_m = drops[5].x_m,
      y_m = drops[5].y_m,
    }, events[10])
    assert.are.same(events, round_trip_events(events))
  end)

  it("GoldenBell 目标整次斩击无效：不击杀、不切段、不扣分、不掉落", function()
    local cast_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS + 1
    local moves_before_cast = cast_tick - SPAWN_TICK - 1
    local caster_spawn = { x_m = -80, y_m = 0, heading_rad = 0 }
    local caster_at_cast_x = caster_spawn.x_m + BASE_STEP_M * moves_before_cast
    local target_spawn = { x_m = -73.5, y_m = 0, heading_rad = 0 }
    -- 仅蛇身入矩形的金钟罩目标：从 +Y 向下进场，cast_tick-1 时蛇头到 y=-2.5（矩形外），第 2/3 节位于 y=-0.5/+0.5（矩形内）。
    local body_guard_spawn = {
      x_m = caster_at_cast_x + 8.5,
      y_m = -2.5 + BASE_STEP_M * moves_before_cast,
      heading_rad = -math.pi / 2,
    }
    -- 同矩形内无保护敌方对照组，证明本次斩击真实有效且致命。
    local control_spawn = {
      x_m = caster_at_cast_x + 1.5,
      y_m = -0.5 - BASE_STEP_M * moves_before_cast,
      heading_rad = math.pi / 2,
    }
    local rng = build_rng({ caster_spawn, target_spawn, body_guard_spawn, control_spawn }, {
      { roll = GOLDEN_BELL_ROLL, at_spawn = target_spawn },
      { roll = SCALPEL_ROLL, at_spawn = caster_spawn },
      { roll = GOLDEN_BELL_ROLL, at_spawn = body_guard_spawn },
    })
    local sim = Core.Simulation.new({ rng = rng })
    local accounts = { "acc-caster", "acc-target", "acc-body-guard", "acc-control" }
    submit_spawns(sim, accounts, {
      ["acc-target"] = { SNAKE_BODY = 2 },
      ["acc-body-guard"] = { SNAKE_BODY = 2 },
    })

    step_to(sim, 7)
    assert.are.equal(
      Protocol.SKILLS.GOLDEN_BELL,
      find_snake(sim:snapshot(), "acc-target").held_skill
    )
    sim:drain_events()
    submit_cast(sim, "acc-target", 3, Protocol.SKILLS.GOLDEN_BELL, 8)
    step_to(sim, 8)
    assert.is_true(
      find_snake(sim:snapshot(), "acc-target").buffs.golden_bell_ticks > 0
    )
    sim:drain_events()

    step_to(sim, 19)
    assert.are.equal(
      Protocol.SKILLS.GOLDEN_BELL,
      find_snake(sim:snapshot(), "acc-body-guard").held_skill
    )
    sim:drain_events()
    submit_cast(sim, "acc-body-guard", 3, Protocol.SKILLS.GOLDEN_BELL, 20)
    step_to(sim, 20)
    assert.is_true(
      find_snake(sim:snapshot(), "acc-body-guard").buffs.golden_bell_ticks > 0
    )
    sim:drain_events()

    step_to(sim, cast_tick - 1)
    local before = sim:snapshot()
    local caster_before = find_snake(before, "acc-caster")
    local target_before = find_snake(before, "acc-target")
    local body_guard_before = find_snake(before, "acc-body-guard")
    local control_before = find_snake(before, "acc-control")
    assert.are.equal(Protocol.SKILLS.SCALPEL, caster_before.held_skill)
    assert.are.equal(30, target_before.score)
    assert.are.equal(3, #target_before.segments)
    assert.is_true(target_before.buffs.golden_bell_ticks > 0)
    assert.is_true(target_before.x_m - caster_before.x_m < Config.SKILLS.Scalpel.LENGTH_M)
    assert.is_true(body_guard_before.buffs.golden_bell_ticks > 0)
    assert.is_true(math.abs(body_guard_before.y_m - caster_before.y_m) > Config.SKILLS.Scalpel.WIDTH_M / 2)
    assert.is_true(math.abs(body_guard_before.segments[3].y_m - caster_before.y_m) <= Config.SKILLS.Scalpel.WIDTH_M / 2)
    assert.are.equal(0, control_before.buffs.protection_ticks)
    assert.are.equal(0, control_before.buffs.golden_bell_ticks)
    sim:drain_events()

    submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.SCALPEL, cast_tick)
    assert.are.equal(cast_tick, sim:step())

    local snapshot = sim:snapshot()
    local caster = find_snake(snapshot, "acc-caster")
    local target = find_snake(snapshot, "acc-target")
    local body_guard = find_snake(snapshot, "acc-body-guard")
    assert.is_not_nil(caster)
    assert.is_not_nil(target)
    assert.is_not_nil(body_guard)
    assert.is_nil(find_snake(snapshot, "acc-control"))
    assert.is_nil(caster.held_skill)
    assert.are.equal(0, target.buffs.protection_ticks)
    assert.is_true(target.buffs.golden_bell_ticks > 0)
    assert.are.equal(30, target.score)
    assert.are.equal(3, #target.segments)
    assert.are.equal(30, body_guard.score)
    assert.are.equal(3, #body_guard.segments)
    assert.are.equal(1, #drop_pickups(snapshot))
    assert.is_nil(sim:snapshot("acc-target").local_player.revive)
    assert.is_nil(sim:snapshot("acc-body-guard").local_player.revive)
    assert.is_not_nil(sim:snapshot("acc-control").local_player.revive)
    assert.are.equal(1, #snapshot.effects)

    local events = sim:drain_events()
    assert.are.equal(Protocol.EVENT_TYPES.SKILL_CAST, events[1].event_type)
    assert.are.equal(Protocol.EVENT_TYPES.DEATH, events[2].event_type)
    assert.are.equal(control_before.entity_id, events[2].entity_id)
  end)

  it("出生保护目标整次斩击无效：不击杀、不切段、不扣分、不掉落", function()
    local protected_spawn_tick = SPAWN_TICK + 3
    local cast_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS + 1
    local caster_moves = cast_tick - SPAWN_TICK - 1
    local prot_moves = cast_tick - protected_spawn_tick - 1
    local caster_spawn = { x_m = -80, y_m = 0, heading_rad = 0 }
    local caster_at_cast_x = caster_spawn.x_m + BASE_STEP_M * caster_moves
    local control_spawn = {
      x_m = caster_at_cast_x + 1.5,
      y_m = -0.5 - BASE_STEP_M * caster_moves,
      heading_rad = math.pi / 2,
    }
    local target_spawn = {
      x_m = caster_at_cast_x + 6.5 - BASE_STEP_M * prot_moves,
      y_m = 0,
      heading_rad = 0,
    }
    -- 仅蛇身入矩形的保护目标：从 +Y 向下进场，cast_tick-1 时蛇头到 y=-2.5（矩形外），第 2/3 节位于 y=-0.5/+0.5（矩形内）。
    local body_prot_spawn = {
      x_m = caster_at_cast_x + 8.5,
      y_m = -2.5 + BASE_STEP_M * prot_moves,
      heading_rad = -math.pi / 2,
    }
    local rng = build_rng({ caster_spawn, control_spawn, target_spawn, body_prot_spawn }, {
      { roll = SCALPEL_ROLL, at_spawn = caster_spawn },
    })
    local sim = Core.Simulation.new({ rng = rng })
    submit_spawns(sim, { "acc-caster", "acc-control" })
    Helpers.submit_spawns(sim, { "acc-target", "acc-body-prot" }, {
      ["acc-target"] = { SNAKE_BODY = 2 },
      ["acc-body-prot"] = { SNAKE_BODY = 2 },
    }, protected_spawn_tick)

    step_to(sim, cast_tick - 1)
    local before = sim:snapshot()
    local caster_before = find_snake(before, "acc-caster")
    local target_before = find_snake(before, "acc-target")
    local body_prot_before = find_snake(before, "acc-body-prot")
    local control_before = find_snake(before, "acc-control")
    assert.are.equal(Protocol.SKILLS.SCALPEL, caster_before.held_skill)
    assert.are.equal(30, target_before.score)
    assert.are.equal(3, #target_before.segments)
    assert.is_true(target_before.buffs.protection_ticks > 0)
    assert.is_true(target_before.x_m - caster_before.x_m < Config.SKILLS.Scalpel.LENGTH_M)
    assert.is_true(body_prot_before.buffs.protection_ticks > 0)
    assert.is_true(math.abs(body_prot_before.y_m - caster_before.y_m) > Config.SKILLS.Scalpel.WIDTH_M / 2)
    assert.is_true(math.abs(body_prot_before.segments[3].y_m - caster_before.y_m) <= Config.SKILLS.Scalpel.WIDTH_M / 2)
    assert.are.equal(0, control_before.buffs.protection_ticks)
    sim:drain_events()

    submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.SCALPEL, cast_tick)
    assert.are.equal(cast_tick, sim:step())

    local snapshot = sim:snapshot()
    local caster = find_snake(snapshot, "acc-caster")
    local target = find_snake(snapshot, "acc-target")
    local body_prot = find_snake(snapshot, "acc-body-prot")
    assert.is_not_nil(caster)
    assert.is_not_nil(target)
    assert.is_not_nil(body_prot)
    assert.is_nil(find_snake(snapshot, "acc-control"))
    assert.is_nil(caster.held_skill)
    assert.are.equal(30, target.score)
    assert.are.equal(3, #target.segments)
    assert.are.equal(30, body_prot.score)
    assert.are.equal(3, #body_prot.segments)
    assert.is_true(target.buffs.protection_ticks > 0)
    assert.are.equal(1, #drop_pickups(snapshot))
    assert.is_nil(sim:snapshot("acc-target").local_player.revive)
    assert.is_nil(sim:snapshot("acc-body-prot").local_player.revive)
    assert.is_not_nil(sim:snapshot("acc-control").local_player.revive)
    assert.are.equal(1, #snapshot.effects)

    local events = sim:drain_events()
    assert.are.equal(Protocol.EVENT_TYPES.SKILL_CAST, events[1].event_type)
    assert.are.equal(Protocol.EVENT_TYPES.DEATH, events[2].event_type)
    assert.are.equal(control_before.entity_id, events[2].entity_id)
  end)

  it("斩击几何随当前朝向旋转", function()
    -- 释放者出生朝向为 0（+X），拾取手术刀后经 direction_input 动态转向至 +Y 再施放。
    local caster_spawn = { x_m = -20, y_m = -40, heading_rad = 0 }
    local cast_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS + 1
    -- 先用同一出生与转向序列预算出释放前第 cast_tick-1 拍释放者的精确坐标与朝向。
    local probe = Core.Simulation.new({
      rng = build_rng({ caster_spawn }, { { roll = SCALPEL_ROLL, at_spawn = caster_spawn } }),
    })
    submit_spawns(probe, { "acc-caster" })
    step_to(probe, NATURAL_SPAWN_INTERVAL_TICKS + 1)
    assert.is_true(probe:submit("acc-caster", Helpers.direction_message(3, 0, 1), NATURAL_SPAWN_INTERVAL_TICKS + 2))
    step_to(probe, cast_tick - 1)
    local expected_caster = find_snake(probe:snapshot(), "acc-caster")
    assert.is_near(math.pi / 2, expected_caster.heading_rad, EPSILON)

    local moves_before_cast = cast_tick - SPAWN_TICK - 1
    -- 新朝向 +Y 正前方 6 m（应被斩杀）、原出生朝向 +X 正前方 6 m（应存活）、紧贴新矩形侧边外 1.05 m（应存活）。
    local front_spawn = {
      x_m = expected_caster.x_m - BASE_STEP_M * moves_before_cast,
      y_m = expected_caster.y_m + 6.0,
      heading_rad = 0,
    }
    local old_front_spawn = {
      x_m = expected_caster.x_m + 6.0 + BASE_STEP_M * moves_before_cast,
      y_m = expected_caster.y_m,
      heading_rad = math.pi,
    }
    local tight_side_spawn = {
      x_m = expected_caster.x_m + 1.05,
      y_m = expected_caster.y_m + 6.0 + BASE_STEP_M * moves_before_cast,
      heading_rad = -math.pi / 2,
    }
    local rng = build_rng(
      { caster_spawn, front_spawn, old_front_spawn, tight_side_spawn },
      { { roll = SCALPEL_ROLL, at_spawn = caster_spawn } }
    )
    local sim = Core.Simulation.new({ rng = rng })
    local accounts = { "acc-caster", "acc-front", "acc-old-front", "acc-tight-side" }
    submit_spawns(sim, accounts)

    step_to(sim, NATURAL_SPAWN_INTERVAL_TICKS + 1)
    assert.is_true(sim:submit("acc-caster", Helpers.direction_message(3, 0, 1), NATURAL_SPAWN_INTERVAL_TICKS + 2))
    step_to(sim, cast_tick - 1)
    local before = sim:snapshot()
    local caster_before = find_snake(before, "acc-caster")
    local front_before = find_snake(before, "acc-front")
    local old_front_before = find_snake(before, "acc-old-front")
    local tight_side_before = find_snake(before, "acc-tight-side")
    assert.are.equal(Protocol.SKILLS.SCALPEL, caster_before.held_skill)
    assert.is_near(math.pi / 2, caster_before.heading_rad, EPSILON)
    assert.is_near(6.0, front_before.y_m - caster_before.y_m, EPSILON)
    assert.is_near(0, front_before.x_m - caster_before.x_m, EPSILON)
    assert.is_near(6.0, old_front_before.x_m - caster_before.x_m, EPSILON)
    assert.is_near(1.05, tight_side_before.x_m - caster_before.x_m, EPSILON)
    sim:drain_events()

    submit_cast(sim, "acc-caster", 4, Protocol.SKILLS.SCALPEL, cast_tick)
    assert.are.equal(cast_tick, sim:step())

    local snapshot = sim:snapshot()
    assert.is_not_nil(find_snake(snapshot, "acc-caster"))
    assert.is_nil(find_snake(snapshot, "acc-front"))
    assert.is_not_nil(find_snake(snapshot, "acc-old-front"))
    assert.is_not_nil(find_snake(snapshot, "acc-tight-side"))
    assert.are.equal(1, #drop_pickups(snapshot))
    local events = sim:drain_events()
    assert.are.equal(5, #events)
    assert.are.equal(Protocol.EVENT_TYPES.SKILL_CAST, events[1].event_type)
    assert.is_near(math.pi / 2, events[1].heading_rad, EPSILON)
    assert.are.equal(Protocol.EVENT_TYPES.DEATH, events[2].event_type)
    assert.are.equal(front_before.entity_id, events[2].entity_id)
    assert.are.equal(Protocol.DEATH_CAUSES.SCALPEL, events[2].cause)
    assert.are.equal(caster_before.entity_id, events[2].killer_id)
  end)

  it("矩形长宽边界按闭区间判定", function()
    -- 逐边界验证闭区间 [0, 10.0] × [-1.0, +1.0] 精确端点命中及紧贴外侧未命中（附正控与死亡归因防空转）。
    -- 在出生保护于前一拍 timers 阶段归零后的首拍立即施放，避免起点边界点在前一拍发生头碰头碰撞。
    local cast_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS
    local moves_before_cast = cast_tick - SPAWN_TICK - 1
    local caster_spawn = { x_m = -4, y_m = 0, heading_rad = 0 }
    -- 实测释放者前 moves_before_cast 步后的精确浮点坐标，避免 1/3 累加漂移将 10.0 推到 10.0 + 1e-14。
    local probe_sim = Core.Simulation.new({
      rng = build_rng({ caster_spawn }, { { roll = SCALPEL_ROLL, at_spawn = caster_spawn } }),
    })
    submit_spawns(probe_sim, { "acc-caster" })
    step_to(probe_sim, cast_tick - 1)
    local caster_at_cast_x = find_snake(probe_sim:snapshot(), "acc-caster").x_m
    local cases = {
      { name = "起点上侧边", forward = 0.0, lateral = 0.5, hit = true, heading_rad = -math.pi / 2 },
      { name = "起点下侧边", forward = 0.0, lateral = -0.5, hit = true, heading_rad = math.pi / 2 },
      { name = "远端上角点", forward = 10.0, lateral = 1.0, hit = true, parallel = true },
      { name = "远端下角点", forward = 10.0, lateral = -1.0, hit = true, parallel = true },
      { name = "起点后外侧", forward = -0.02, lateral = 0.95, hit = false, heading_rad = math.pi / 6 },
      { name = "远端前外侧", forward = 10.02, lateral = 0.0, hit = false, heading_rad = math.pi },
      { name = "上侧边外侧", forward = 7.0, lateral = 1.02, hit = false, parallel = true },
      { name = "下侧边外侧", forward = 7.0, lateral = -1.02, hit = false, parallel = true },
    }
    for _, case in ipairs(cases) do
      local probe_spawn
      if case.parallel then
        probe_spawn = {
          x_m = caster_spawn.x_m + case.forward,
          y_m = case.lateral,
          heading_rad = 0,
        }
      else
        local heading_rad = case.heading_rad
        probe_spawn = {
          x_m = caster_at_cast_x + case.forward - math.cos(heading_rad) * BASE_STEP_M * moves_before_cast,
          y_m = case.lateral - math.sin(heading_rad) * BASE_STEP_M * moves_before_cast,
          heading_rad = heading_rad,
        }
      end
      local control_heading = case.lateral >= 0 and math.pi / 2 or -math.pi / 2
      local control_spawn = {
        x_m = caster_at_cast_x + 3.0,
        y_m = 0 - math.sin(control_heading) * BASE_STEP_M * moves_before_cast,
        heading_rad = control_heading,
      }
      local spawns = case.hit and { caster_spawn, probe_spawn } or { caster_spawn, probe_spawn, control_spawn }
      local accounts = case.hit and { "acc-caster", "acc-probe" } or { "acc-caster", "acc-probe", "acc-control" }
      local sim = Core.Simulation.new({
        rng = build_rng(spawns, { { roll = SCALPEL_ROLL, at_spawn = caster_spawn } }),
      })
      submit_spawns(sim, accounts)
      step_to(sim, cast_tick - 1)
      local before = sim:snapshot()
      local caster_before = find_snake(before, "acc-caster")
      local probe_before = find_snake(before, "acc-probe")
      assert.is_near(case.forward, probe_before.x_m - caster_before.x_m, 1e-6, case.name)
      assert.is_near(case.lateral, probe_before.y_m - caster_before.y_m, 1e-6, case.name)
      sim:drain_events()

      submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.SCALPEL, cast_tick)
      assert.are.equal(cast_tick, sim:step())
      local after = sim:snapshot()
      local events = sim:drain_events()
      assert.is_not_nil(find_snake(after, "acc-caster"), case.name .. " 释放者应存活")
      if case.hit then
        assert.is_nil(find_snake(after, "acc-probe"), case.name .. " 应命中")
        assert.are.equal(Protocol.EVENT_TYPES.DEATH, events[2].event_type, case.name .. " 应由手术刀斩杀")
        assert.are.equal(probe_before.entity_id, events[2].entity_id, case.name)
      else
        assert.is_not_nil(find_snake(after, "acc-probe"), case.name .. " 不应命中")
        assert.is_nil(find_snake(after, "acc-control"), case.name .. " 正控目标应被斩杀")
      end
    end
  end)

  it("单次斩击按每条受击蛇分别结算爆头击杀与切段", function()
    local caster_spawn = { x_m = -80, y_m = 0, heading_rad = 0 }
    local headshot_spawn = { x_m = -74.0, y_m = -0.99, heading_rad = 0 }
    local cut_spawn = { x_m = -68.2, y_m = 0.99, heading_rad = 0 }
    local rng = build_rng({ caster_spawn, headshot_spawn, cut_spawn }, {
      { roll = SCALPEL_ROLL, at_spawn = caster_spawn },
    })
    local sim = Core.Simulation.new({ rng = rng })
    local accounts = { "acc-caster", "acc-headshot", "acc-cut" }
    submit_spawns(sim, accounts, {
      ["acc-cut"] = { SNAKE_BODY = 1 },
    })

    local cast_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS
    step_to(sim, cast_tick - 1)
    local before = sim:snapshot()
    local caster_before = find_snake(before, "acc-caster")
    local headshot_before = find_snake(before, "acc-headshot")
    local cut_before = find_snake(before, "acc-cut")
    assert.are.equal(Protocol.SKILLS.SCALPEL, caster_before.held_skill)
    assert.are.equal(20, cut_before.score)
    assert.are.equal(2, #cut_before.segments)
    assert.is_true(cut_before.segments[1].x_m - caster_before.x_m > Config.SKILLS.Scalpel.LENGTH_M)
    assert.is_true(cut_before.segments[2].x_m - caster_before.x_m <= Config.SKILLS.Scalpel.LENGTH_M)
    sim:drain_events()

    submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.SCALPEL, cast_tick)
    assert.are.equal(cast_tick, sim:step())

    local snapshot = sim:snapshot()
    local cut_after = find_snake(snapshot, "acc-cut")
    assert.is_nil(find_snake(snapshot, "acc-headshot"))
    assert.is_not_nil(cut_after)
    assert.are.equal(10, cut_after.score)
    assert.are.equal(1, #cut_after.segments)
    local drops = drop_pickups(snapshot)
    assert.are.equal(2, #drops)
    assert.is_near(cut_before.segments[2].x_m, drops[1].x_m, EPSILON)
    assert.is_near(cut_before.segments[2].y_m, drops[1].y_m, EPSILON)
    assert.is_near(headshot_before.segments[1].x_m, drops[2].x_m, EPSILON)
    assert.is_near(headshot_before.segments[1].y_m, drops[2].y_m, EPSILON)

    local events = sim:drain_events()
    assert.are.equal(7, #events)
    assert.are.equal(Protocol.EVENT_TYPES.SKILL_CAST, events[1].event_type)
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.SKILL_HIT,
      tick = cast_tick,
      entity_id = caster_before.entity_id,
      victim_id = cut_before.entity_id,
      skill = Protocol.SKILLS.SCALPEL,
      x_m = cut_before.segments[2].x_m,
      y_m = cut_before.segments[2].y_m,
      score_delta = -10,
    }, events[2])
    assert.are.equal(Protocol.EVENT_TYPES.DROP, events[3].event_type)
    assert.are.equal(cut_before.entity_id, events[3].source_entity_id)
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.DEATH,
      tick = cast_tick,
      entity_id = headshot_before.entity_id,
      cause = Protocol.DEATH_CAUSES.SCALPEL,
      killer_id = caster_before.entity_id,
      x_m = headshot_before.x_m,
      y_m = headshot_before.y_m,
    }, events[4])
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.KILL,
      tick = cast_tick,
      killer_id = caster_before.entity_id,
      victim_id = headshot_before.entity_id,
      cause = Protocol.DEATH_CAUSES.SCALPEL,
    }, events[5])
    assert.are.equal(Protocol.EVENT_TYPES.LEADERBOARD_DELTA, events[6].event_type)
    assert.are.equal(Protocol.EVENT_TYPES.DROP, events[7].event_type)
    assert.are.equal(headshot_before.entity_id, events[7].source_entity_id)
    assert.are.same(events, round_trip_events(events))
  end)
end)

describe("R1保级：手术刀切段致死的保级复活积分真源", function()
  it("R1保级：手术刀切断全部蛇节致死后保级复活恢复斩前积分与节数", function()
    local caster_spawn = { x_m = -80, y_m = 0, heading_rad = 0 }
    local target_spawn = { x_m = -69.5, y_m = 0, heading_rad = 0 }
    local rng = build_rng({ caster_spawn, target_spawn }, {
      { roll = SCALPEL_ROLL, at_spawn = caster_spawn },
    })
    local sim = Core.Simulation.new({ rng = rng })
    submit_spawns(sim, { "acc-caster", "acc-target" }, {
      ["acc-target"] = { SNAKE_BODY = 2 },
    })

    local price = Config.REVIVE.KEEP_REVIVE_PRICE_GOLD_BEANS
    assert.is_true(sim:set_account_context("acc-target", { gold_beans = price }))
    local cast_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS
    step_to(sim, cast_tick - 1)
    local before = sim:snapshot()
    local target_before = find_snake(before, "acc-target")
    assert.are.equal(Protocol.SKILLS.SCALPEL, find_snake(before, "acc-caster").held_skill)
    assert.are.equal(30, target_before.score)
    assert.are.equal(3, #target_before.segments)
    assert.is_true(target_before.x_m - find_snake(before, "acc-caster").x_m > Config.SKILLS.Scalpel.LENGTH_M)
    sim:drain_events()

    submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.SCALPEL, cast_tick)
    assert.are.equal(cast_tick, sim:step())
    assert.is_nil(find_snake(sim:snapshot(), "acc-target"))
    assert.is_not_nil(sim:snapshot("acc-target").local_player.revive)
    sim:drain_events()

    local revive_tick = cast_tick + 1
    assert.is_true(sim:submit("acc-target", Protocol.new_message(
      Protocol.MESSAGE_TYPES.CHOOSE_REVIVE,
      4,
      {
        request_id = "target-keep-after-scalpel",
        mode = Protocol.REVIVE_MODES.KEEP_REVIVE,
      }
    ), revive_tick))
    assert.are.equal(revive_tick, sim:step())

    local snap = sim:snapshot("acc-target")
    local revived = find_snake(snap, "acc-target")
    assert.is_not_nil(revived)
    assert.are.equal(30, revived.score)
    assert.are.equal(3, #revived.segments)
    assert.are.equal(price, snap.local_player.gold_beans)
    assert.is_true(revived.buffs.protection_ticks > 0)
  end)
end)
