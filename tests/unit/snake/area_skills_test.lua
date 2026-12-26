local Core = require("tests.support.player_core")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local H = require("tests.support.arena_test_helpers")

local Config = Kernel.Config
local SKILLS, EVENTS, DEATH_CAUSES = Protocol.SKILLS, Protocol.EVENT_TYPES, Protocol.DEATH_CAUSES
local PROJ_KINDS, EFFECT_KINDS = Protocol.PROJECTILE_KINDS, Protocol.EFFECT_KINDS
local ROLLS, near, assert_fields = H.ROLLS, H.near, H.assert_fields

local SPAWN_TICK, NAT_INT, BASE_STEP_M = H.SPAWN_TICK, H.NATURAL_SPAWN_INTERVAL_TICKS, H.BASE_STEP_M
local PROTECTION = H.SPAWN_PROTECTION_TICKS
local HALF_W, HALF_H = Config.ARENA.WIDTH_M / 2, Config.ARENA.HEIGHT_M / 2
local INK_CFG, FIRE_CFG = Config.SKILLS.InkBomb, Config.SKILLS.FireRing

local function step_to(sim, tick)
  assert.are.equal(tick, H.step_to(sim, tick))
end

local function submit_cast(sim, acc, seq, skill, tick)
  assert.is_true(H.submit_cast(sim, acc, seq, skill, tick))
end

local function stage_area(skill, spawns, opts)
  opts = opts or {}
  return H.stage_skill_cast(Core.Simulation.new, {
    spawns = spawns, skill = skill, caster_account = "acc-caster",
    pickups = opts.pickups, cast = opts.cast, cast_tick = opts.cast_tick,
  })
end

local function assert_kill_chain(evs, i, tick, killer_id, victim_id, cause, x_m, y_m)
  assert_fields(evs[i], {
    event_type = EVENTS.DEATH, tick = tick, entity_id = victim_id,
    cause = cause, killer_id = killer_id, x_m = near(x_m), y_m = near(y_m),
  })
  assert.are.same({
    event_type = EVENTS.KILL, tick = tick, killer_id = killer_id, victim_id = victim_id, cause = cause,
  }, evs[i + 1])
  assert.are.same({
    event_type = EVENTS.LEADERBOARD_DELTA, tick = tick,
    board = Protocol.LEADERBOARD_BOARDS.KILLS, account_id = "acc-caster", delta = 1,
  }, evs[i + 2])
  assert_fields(evs[i + 3], {
    event_type = EVENTS.DROP, tick = tick,
    pickup_kind = Protocol.PICKUP_KINDS.FOOD10, source_entity_id = victim_id,
  })
end

local function assert_empty_cast(sim)
  local snap = sim:snapshot()
  assert.is_true(#snap.projectiles == 0 and #snap.effects == 0)
  assert.are.same({}, sim:drain_events())
end

local function run_immunity_case(case)
  local is_ink, is_prot = case.skill == SKILLS.INK_BOMB, case.mode == "protection"
  local caster = { account_id = "acc-caster", x_m = -40, y_m = 0, heading_rad = 0 }
  local cast_tick = is_prot and (is_ink and (SPAWN_TICK + PROTECTION - 17) or (SPAWN_TICK + PROTECTION + 1))
    or (PROTECTION + 3)
  local resolve_tick = is_ink and (cast_tick + 18) or cast_tick
  local target_x = H.snake_position_after_moves(caster, cast_tick - SPAWN_TICK - 1)
    + (is_ink and INK_CFG.CAST_DISTANCE_M or 0)
  local move_end = is_ink and resolve_tick or (cast_tick - 1)
  local g_spawn_t, dy = is_prot and (SPAWN_TICK + 3) or SPAWN_TICK, (is_prot and not is_ink) and 3.0 or 2.0
  local unprot = {
    account_id = "acc-unprotected", x_m = target_x,
    y_m = dy + BASE_STEP_M * (move_end - SPAWN_TICK), heading_rad = -math.pi / 2,
  }
  local guarded = {
    account_id = "acc-guarded", x_m = target_x,
    y_m = -dy - BASE_STEP_M * (move_end - g_spawn_t), heading_rad = math.pi / 2,
  }
  local px, py = H.snake_position_after_moves(caster, NAT_INT)
  local pickups = { [1] = { roll = H.roll_for_pickup(case.skill), x_m = px, y_m = py } }
  if not is_prot then
    local gx, gy = H.snake_position_after_moves(guarded, PROTECTION)
    pickups[PROTECTION / NAT_INT] = { roll = ROLLS.GOLDEN_BELL, x_m = gx, y_m = gy }
  end
  local sim = Core.Simulation.new({ rng = H.build_rng({ caster, unprot, guarded }, pickups) })
  if is_prot then
    H.spawn_all(sim, { caster, unprot })
    H.submit_spawns(sim, { guarded }, nil, g_spawn_t)
  else
    H.spawn_all(sim, { caster, unprot, guarded })
    step_to(sim, PROTECTION + 1)
    submit_cast(sim, "acc-guarded", 4, SKILLS.GOLDEN_BELL, PROTECTION + 2)
  end

  step_to(sim, cast_tick - 1)
  local pre = sim:snapshot()
  local u_pre, g_pre = H.find_snake(pre, "acc-unprotected"), H.find_snake(pre, "acc-guarded")
  if not is_ink then
    local c_pre = H.find_snake(pre, "acc-caster")
    assert.is_true(H.distance_between(c_pre, u_pre) < FIRE_CFG.RADIUS_M)
    assert.is_true(H.distance_between(c_pre, g_pre) < FIRE_CFG.RADIUS_M)
  end
  sim:drain_events()
  submit_cast(sim, "acc-caster", 5, case.skill, cast_tick)
  step_to(sim, cast_tick)
  if is_ink then
    step_to(sim, resolve_tick - 1)
    if is_prot then
      assert.is_true(H.find_snake(sim:snapshot(), "acc-unprotected").buffs.protection_ticks == 0)
      assert.is_true(H.find_snake(sim:snapshot(), "acc-guarded").buffs.protection_ticks > 0)
    end
    sim:drain_events()
    step_to(sim, resolve_tick)
  end

  local snap = sim:snapshot()
  local surv = H.find_snake(snap, "acc-guarded")
  assert.is_not_nil(surv)
  assert.is_true(H.find_snake(snap, "acc-caster") ~= nil and H.find_snake(snap, "acc-unprotected") == nil)
  if is_prot then
    assert.is_true(surv.buffs.protection_ticks > 0)
  else
    assert.is_true(surv.buffs.protection_ticks == 0 and surv.buffs.golden_bell_ticks > 0)
  end
  if is_ink then
    assert.is_true(H.distance_between(surv.x_m, surv.y_m, target_x, 0) < INK_CFG.RADIUS_M and #snap.projectiles == 0)
  else
    assert.are.equal(1, #snap.effects)
  end
  local deaths = H.events_of_type(sim:drain_events(), EVENTS.DEATH)
  assert.is_true(#deaths == 1 and deaths[1].entity_id == u_pre.entity_id)
end

describe("server.arena 公开门面：InkBomb 与 FireRing", function()
  it("InkBomb 落点按前方 20 m 钳制在战场内，预警事件与 18 tick 飞行快照可观察", function()
    local heading = math.pi / 4
    local sim, ctx = stage_area(SKILLS.INK_BOMB, {
      { account_id = "acc-caster", x_m = 88, y_m = 88, heading_rad = heading },
    })
    local hold, snap = ctx.holding, ctx.snapshot
    local caster, proj = H.find_snake(snap, "acc-caster"), snap.projectiles[1]
    assert.is_true(caster.entity_id == hold.entity_id and caster.held_skill == nil)
    assert.is_true(math.type(proj.entity_id) == "integer" and math.type(proj.remaining_ticks) == "integer")
    assert_fields(proj, {
      kind = PROJ_KINDS.INK_BOMB, owner_id = caster.entity_id, x_m = near(hold.x_m), y_m = near(hold.y_m),
      target_x_m = HALF_W, target_y_m = HALF_H, radius_m = INK_CFG.RADIUS_M, remaining_ticks = 18,
    })
    assert_fields(ctx.events[1], {
      event_type = EVENTS.SKILL_CAST, tick = ctx.cast_tick, entity_id = caster.entity_id,
      skill = SKILLS.INK_BOMB, x_m = near(hold.x_m), y_m = near(hold.y_m), heading_rad = near(heading),
      target_x_m = HALF_W, target_y_m = HALF_H, radius_m = INK_CFG.RADIUS_M, duration_ticks = 18,
    })
    assert.are.same(ctx.events, H.round_trip_events(ctx.events))
    assert_fields(H.round_trip_snapshot(snap, 1).projectiles[1], {
      kind = PROJ_KINDS.INK_BOMB, target_x_m = HALF_W, target_y_m = HALF_H,
    })
    step_to(sim, ctx.cast_tick + 17)
    assert_fields(sim:snapshot().projectiles[1], {
      remaining_ticks = 1, target_x_m = near(HALF_W), target_y_m = near(HALF_H),
    })
    assert.are.same({}, sim:drain_events())
    step_to(sim, ctx.cast_tick + 18)
    assert_empty_cast(sim)
    assert.is_not_nil(H.find_snake(sim:snapshot(), "acc-caster"))
  end)

  it("InkBomb 爆炸击杀 5 m 内敌方蛇头并归属释放者，不伤自身与仅蛇身入圈者", function()
    local cast_tick, explode_tick, inside_hdg = SPAWN_TICK + PROTECTION, SPAWN_TICK + PROTECTION + 18, -math.pi / 3
    local sim = stage_area(SKILLS.INK_BOMB, {
      { account_id = "acc-caster", x_m = 63, y_m = 0, heading_rad = 0 },
      H.spawn_for_position_at("acc-inside", 96, 0, inside_hdg, explode_tick),
      H.spawn_for_position_at("acc-body-only", 99.0, 5.3, math.pi / 2 - 0.35, explode_tick),
    }, { cast = false })
    submit_cast(sim, "acc-caster", 3, SKILLS.INK_BOMB, cast_tick)
    step_to(sim, cast_tick)
    assert_fields(sim:snapshot().projectiles[1], { target_x_m = near(HALF_W), target_y_m = near(0) })
    assert_fields(sim:drain_events()[1], {
      event_type = EVENTS.SKILL_CAST, target_x_m = near(HALF_W), target_y_m = near(0),
    })
    step_to(sim, explode_tick - 1)
    local pre = sim:snapshot()
    local c_pre, i_pre = H.find_snake(pre, "acc-caster"), H.find_snake(pre, "acc-inside")
    local b_pre = H.find_snake(pre, "acc-body-only")
    assert.are.equal(0, c_pre.buffs.protection_ticks + i_pre.buffs.protection_ticks + b_pre.buffs.protection_ticks)
    assert.are.same({}, sim:drain_events())

    assert.are.equal(explode_tick, sim:step())
    local after = sim:snapshot()
    local c_post, b_post = H.find_snake(after, "acc-caster"), H.find_snake(after, "acc-body-only")
    assert.is_true(#after.projectiles == 0 and H.find_snake(after, "acc-inside") == nil)
    assert.is_true(H.distance_between(c_post.x_m, c_post.y_m, HALF_W, 0) < INK_CFG.RADIUS_M)
    assert.is_true(H.distance_between(b_post.x_m, b_post.y_m, HALF_W, 0) > INK_CFG.RADIUS_M)
    assert.is_true(H.distance_between(b_post.segments[1].x_m, b_post.segments[1].y_m, HALF_W, 0) < INK_CFG.RADIUS_M)

    local evs = sim:drain_events()
    local dx, dy = i_pre.x_m + math.cos(inside_hdg) * BASE_STEP_M, i_pre.y_m + math.sin(inside_hdg) * BASE_STEP_M
    assert.are.equal(4, #evs)
    assert_kill_chain(evs, 1, explode_tick, c_pre.entity_id, i_pre.entity_id, DEATH_CAUSES.INK_BOMB, dx, dy)
    assert.are.same(evs, H.round_trip_events(evs))
    assert.is_near(0, dy, H.EPSILON)
  end)

  it("FireRing 释放瞬间击杀 5 m 内敌方蛇头并归属释放者，产出 9 tick 扩散 effect 与事件", function()
    local cast_tick = SPAWN_TICK + PROTECTION
    local caster_spawn = { account_id = "acc-caster", x_m = 0, y_m = 0, heading_rad = 0 }
    local cx = H.snake_position_after_moves(caster_spawn, cast_tick - 1 - SPAWN_TICK)
    local sim = stage_area(SKILLS.FIRE_RING, {
      caster_spawn,
      { account_id = "acc-inside", x_m = 0, y_m = 5.5, heading_rad = -0.05 },
      H.spawn_for_position_at("acc-body-only", cx, FIRE_CFG.RADIUS_M + 0.3, math.pi / 2, cast_tick - 1),
    }, { cast = false })
    step_to(sim, cast_tick - 1)
    local pre = sim:snapshot()
    local c_pre, i_pre = H.find_snake(pre, "acc-caster"), H.find_snake(pre, "acc-inside")
    local b_pre = H.find_snake(pre, "acc-body-only")
    assert.is_true(c_pre.buffs.protection_ticks == 1 and H.distance_between(i_pre, c_pre) < FIRE_CFG.RADIUS_M)
    assert.is_true(H.distance_between(b_pre, c_pre) > FIRE_CFG.RADIUS_M)
    assert.is_true(H.distance_between(b_pre.segments[1], c_pre) < FIRE_CFG.RADIUS_M)
    sim:drain_events()

    submit_cast(sim, "acc-caster", 3, SKILLS.FIRE_RING, cast_tick)
    assert.are.equal(cast_tick, sim:step())
    local snap = sim:snapshot()
    local caster, eff = H.find_snake(snap, "acc-caster"), snap.effects[1]
    assert.is_true(caster.held_skill == nil and H.find_snake(snap, "acc-body-only") ~= nil)
    assert.is_true(H.find_snake(snap, "acc-inside") == nil and #snap.projectiles == 0)
    assert.is_true(math.type(eff.entity_id) == "integer" and math.type(eff.remaining_ticks) == "integer")
    assert_fields(eff, {
      kind = EFFECT_KINDS.FIRE_RING, owner_id = caster.entity_id,
      x_m = near(c_pre.x_m), y_m = near(c_pre.y_m), radius_m = FIRE_CFG.RADIUS_M, remaining_ticks = 9,
    })
    local evs = sim:drain_events()
    assert.are.equal(5, #evs)
    assert.are.same({
      event_type = EVENTS.SKILL_CAST, tick = cast_tick, entity_id = caster.entity_id, skill = SKILLS.FIRE_RING,
      x_m = c_pre.x_m, y_m = c_pre.y_m, heading_rad = c_pre.heading_rad,
      radius_m = FIRE_CFG.RADIUS_M, duration_ticks = 9,
    }, evs[1])
    local dc = DEATH_CAUSES.FIRE_RING
    assert_kill_chain(evs, 2, cast_tick, caster.entity_id, i_pre.entity_id, dc, i_pre.x_m, i_pre.y_m)
    assert.are.same(evs, H.round_trip_events(evs))
    assert_fields(H.round_trip_snapshot(snap, 1).effects[1], { kind = EFFECT_KINDS.FIRE_RING, remaining_ticks = 9 })
    step_to(sim, cast_tick + 8)
    assert.are.equal(1, sim:snapshot().effects[1].remaining_ticks)
    assert.are.same({}, sim:drain_events())
    step_to(sim, cast_tick + 9)
    assert_empty_cast(sim)
  end)

  for _, case in ipairs({
    { name = "出生保护期间 FireRing 不造成击杀", skill = SKILLS.FIRE_RING, mode = "protection" },
    { name = "出生保护期间 InkBomb 不造成击杀", skill = SKILLS.INK_BOMB, mode = "protection" },
    { name = "金钟罩期间 FireRing 不造成击杀", skill = SKILLS.FIRE_RING, mode = "golden_bell" },
    { name = "金钟罩期间 InkBomb 不造成击杀", skill = SKILLS.INK_BOMB, mode = "golden_bell" },
  }) do
    it(case.name, function()
      run_immunity_case(case)
    end)
  end

  it("InkBomb 与 FireRing 无技能、错配、未知与重复释放均被拒绝且不消耗无残留", function()
    local caster = { account_id = "acc-caster", x_m = 0, y_m = 0, heading_rad = 0 }
    local px, py = H.snake_position_after_moves(caster, NAT_INT)
    local sim = Core.Simulation.new({
      rng = H.build_rng({ caster }, { [1] = { roll = ROLLS.INK_BOMB, x_m = px, y_m = py } }),
    })
    H.spawn_all(sim, { caster })
    submit_cast(sim, "acc-caster", 3, SKILLS.INK_BOMB, 2)
    step_to(sim, 2)
    assert_empty_cast(sim)
    step_to(sim, NAT_INT + 1)
    sim:drain_events()
    for _, c in ipairs({ { 4, SKILLS.FIRE_RING, 8 }, { 5, "UnknownSkill", 9 } }) do
      submit_cast(sim, "acc-caster", c[1], c[2], c[3])
      step_to(sim, c[3])
      assert_empty_cast(sim)
      assert.are.equal(SKILLS.INK_BOMB, H.find_snake(sim:snapshot(), "acc-caster").held_skill)
    end
    submit_cast(sim, "acc-caster", 6, SKILLS.INK_BOMB, 10)
    step_to(sim, 10)
    local pid = sim:snapshot().projectiles[1].entity_id
    assert.is_nil(H.find_snake(sim:snapshot(), "acc-caster").held_skill)
    assert.are.equal(EVENTS.SKILL_CAST, sim:drain_events()[1].event_type)
    submit_cast(sim, "acc-caster", 7, SKILLS.INK_BOMB, 17)
    step_to(sim, 17)
    assert.is_true(sim:snapshot().projectiles[1].entity_id == pid and #sim:snapshot().effects == 0)
    assert.are.same({}, sim:drain_events())
  end)

  it("阵亡后 InkBomb 与 FireRing 释放均被服务端拒绝且无残留", function()
    local sim = stage_area(SKILLS.INK_BOMB, {
      { account_id = "acc-caster", x_m = 88, y_m = 0, heading_rad = 0 },
    }, { cast = false })
    local death_tick = SPAWN_TICK + PROTECTION
    step_to(sim, death_tick)
    assert.are.same({}, sim:snapshot().snakes)
    sim:drain_events()
    for _, c in ipairs({ { 3, SKILLS.INK_BOMB, death_tick + 1 }, { 4, SKILLS.FIRE_RING, death_tick + 8 } }) do
      submit_cast(sim, "acc-caster", c[1], c[2], c[3])
      step_to(sim, c[3])
      assert.are.same({}, sim:snapshot().snakes)
      assert_empty_cast(sim)
    end
  end)
end)
