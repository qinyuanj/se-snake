local Core = require("tests.support.player_core")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local H = require("tests.support.arena_test_helpers")

local Config, Formulas = Kernel.Config, Kernel.Formulas
local SKILLS, KINDS, EVENTS = Protocol.SKILLS, Protocol.PICKUP_KINDS, Protocol.EVENT_TYPES
local PLACED, ROLLS, near, assert_fields = Protocol.PLACED_KINDS, H.ROLLS, H.near, H.assert_fields

local TICK_RATE, NAT_INT, BASE_STEP_M = H.TICK_RATE, H.NATURAL_SPAWN_INTERVAL_TICKS, H.BASE_STEP_M
local HALF_W, HALF_H = Config.ARENA.WIDTH_M / 2, Config.ARENA.HEIGHT_M / 2
local SAFE_MAX_X, SAFE_MAX_Y = HALF_W - Config.SPAWN.BOUNDARY_MARGIN_M, HALF_H - Config.SPAWN.BOUNDARY_MARGIN_M
local MUD_CFG = Config.SKILLS.MudSwamp
local LANDING_TICKS = assert(math.tointeger(MUD_CFG.LANDING_S * TICK_RATE))
local DURATION_TICKS = assert(math.tointeger(MUD_CFG.DURATION_S * TICK_RATE))
local MUD_STEP_M = Config.SPECIAL_OVERRIDES.ENEMY_MUD_SWAMP.SPEED_MPS / TICK_RATE
local COLLISION_OFFSET_M = 0.3

local function step_to(sim, tick)
  assert.are.equal(tick, H.step_to(sim, tick))
end

local function submit_cast(sim, acc, seq, skill, tick)
  assert.is_true(H.submit_cast(sim, acc, seq, skill, tick))
end

local function assert_mud_state(snap, acc, inside, slowed, prev, step_m)
  local s = H.find_snake(snap, acc)
  assert.are.equal(inside, H.distance_between(s, snap.placed[1]) <= snap.placed[1].radius_m)
  assert.are.equal(slowed, s.buffs.mud_slowed)
  if prev ~= nil then assert.is_near(step_m, H.distance_between(prev, s), 1e-6) end
  return s
end

local function stage_pair(pickups)
  local spawns = {
    { account_id = "acc-a", color_index = 3, x_m = 0, y_m = 0, heading_rad = 0 },
    { account_id = "acc-b", color_index = 8, x_m = 8, y_m = 0, heading_rad = 0 },
  }
  local sim = Core.Simulation.new({ rng = H.build_rng(spawns, pickups, { unit_default = 0.5 }) })
  H.spawn_all(sim, spawns)
  return sim
end

local function orbit_to_tick(sim, acc, target_tick, cx, cy, on_before_step)
  local tick = sim:snapshot().tick
  while tick < target_tick do
    local s = H.find_snake(sim:snapshot(), acc)
    if H.distance_between(s.x_m, s.y_m, cx, cy) > 1e-9 then
      H.steer_to(sim, acc, cx, cy, tick + 1, (tick + 1) * 10)
    end
    if on_before_step ~= nil then on_before_step(tick + 1) end
    tick = sim:step()
  end
  assert.are.equal(target_tick, tick)
end

describe("server.arena 公开门面：MudSwamp 控场与减速优先级", function()
  it("释放泥巴沼泽在前进方向 10 m 生成落点，12 tick 落地、900 tick 后消失并产出领域事件", function()
    local spawn = { account_id = "acc-1", color_index = 5, x_m = 0, y_m = 0, heading_rad = 0 }
    local sim = Core.Simulation.new({
      rng = H.build_rng({ spawn }, {
        [1] = { roll = ROLLS.MUD_SWAMP, x_m = NAT_INT * BASE_STEP_M + COLLISION_OFFSET_M, y_m = 0 },
      }, { unit_default = 0.5 }),
    })
    H.spawn_all(sim, { spawn })
    step_to(sim, NAT_INT)
    assert.are.equal(KINDS.MUD_SWAMP, sim:snapshot().pickups[1].pickup_kind)
    step_to(sim, NAT_INT + 1)
    local caster = sim:snapshot().snakes[1]
    assert_fields(caster, { held_skill = SKILLS.MUD_SWAMP, score = Config.SCORE.INITIAL })
    sim:drain_events()

    local cast_tick = NAT_INT + 2
    local wire = assert(Protocol.encode(H.cast_skill_message(3, "acc-1:cast-mud", SKILLS.MUD_SWAMP)))
    assert.is_true(sim:submit("acc-1", assert(Protocol.decode(wire)), cast_tick))
    assert.are.equal(cast_tick, sim:step())
    assert.is_true(LANDING_TICKS == 12 and DURATION_TICKS == 900)
    local snap = sim:snapshot()
    local snake, placed = snap.snakes[1], snap.placed[1]
    assert.is_true(snake.held_skill == nil and placed.entity_id >= Protocol.LIMITS.MIN_ENTITY_ID)
    assert.is_true(math.type(placed.remaining_ticks) == "integer" and math.type(placed.activation_ticks) == "integer")
    assert_fields(placed, {
      kind = PLACED.MUD_SWAMP, owner_id = snake.entity_id, color_index = snake.color_index,
      x_m = near(caster.x_m + math.cos(caster.heading_rad) * MUD_CFG.CAST_DISTANCE_M),
      y_m = near(caster.y_m + math.sin(caster.heading_rad) * MUD_CFG.CAST_DISTANCE_M),
      radius_m = MUD_CFG.RADIUS_M, remaining_ticks = DURATION_TICKS, activation_ticks = LANDING_TICKS,
    })
    local evs = sim:drain_events()
    assert_fields(evs[1], {
      event_type = EVENTS.SKILL_CAST, tick = cast_tick, entity_id = snake.entity_id, skill = SKILLS.MUD_SWAMP,
      x_m = near(caster.x_m), y_m = near(caster.y_m), heading_rad = near(caster.heading_rad),
      target_x_m = near(placed.x_m), target_y_m = near(placed.y_m),
      radius_m = MUD_CFG.RADIUS_M, duration_ticks = DURATION_TICKS,
    })
    assert_fields(H.round_trip_snapshot(snap, 1).placed[1], {
      kind = PLACED.MUD_SWAMP, remaining_ticks = DURATION_TICKS, activation_ticks = LANDING_TICKS,
    })
    assert.are.same(evs, H.round_trip_events(evs, 2))

    step_to(sim, cast_tick + LANDING_TICKS - 1)
    assert_fields(sim:snapshot().placed[1], { activation_ticks = 1, remaining_ticks = DURATION_TICKS })
    step_to(sim, cast_tick + LANDING_TICKS)
    assert_fields(sim:snapshot().placed[1], { activation_ticks = 0, remaining_ticks = DURATION_TICKS })
    assert.are.equal(0, #sim:drain_events())
    step_to(sim, cast_tick + LANDING_TICKS + DURATION_TICKS - 1)
    assert.is_true(sim:snapshot().placed[1].remaining_ticks == 1 and #sim:snapshot().snakes == 0)
    sim:drain_events()
    step_to(sim, cast_tick + LANDING_TICKS + DURATION_TICKS)
    assert.are.equal(0, #sim:snapshot().placed)
    local exp_evs = sim:drain_events()
    assert_fields(exp_evs[1], {
      event_type = EVENTS.SKILL_EXPIRE, tick = cast_tick + LANDING_TICKS + DURATION_TICKS,
      entity_id = placed.entity_id, skill = SKILLS.MUD_SWAMP, x_m = near(placed.x_m), y_m = near(placed.y_m),
    })
    assert.are.same(exp_evs, H.round_trip_events(exp_evs, 3))
  end)

  it("落点超出战场边界时钳制到边界内", function()
    for _, c in ipairs({
      { x = SAFE_MAX_X, y = 0, hdg = 0, px = SAFE_MAX_X + 2.3, py = 0, ex = HALF_W, ey = 0 },
      { x = 0, y = SAFE_MAX_Y, hdg = math.pi / 2, px = 0, py = SAFE_MAX_Y + 2.3, ex = 0, ey = HALF_H },
    }) do
      local _, ctx = H.stage_skill_cast(Core.Simulation.new, {
        spawns = { { account_id = "acc-1", color_index = 5, x_m = c.x, y_m = c.y, heading_rad = c.hdg } },
        skill = SKILLS.MUD_SWAMP,
        pickups = { [1] = { roll = ROLLS.MUD_SWAMP, x_m = c.px, y_m = c.py } },
        rng_options = { unit_default = 0.5 },
      })
      assert_fields(ctx.snapshot.placed[1], { x_m = near(c.ex), y_m = near(c.ey) })
      assert_fields(ctx.events[1], { target_x_m = near(c.ex), target_y_m = near(c.ey) })
      assert.is_not_nil(H.round_trip_snapshot(ctx.snapshot, 1))
    end
  end)

  it("敌方蛇头在有效泥坑内锁速 5 m/s：出生保护与释放者免疫，免疫解除后恢复，SpeedBoots 不能覆盖，离开后恢复", function()
    local boots_tick = NAT_INT * 12
    local sim = stage_pair({
      [1] = { roll = ROLLS.MUD_SWAMP, x_m = NAT_INT * BASE_STEP_M + COLLISION_OFFSET_M, y_m = 0 },
      [12] = { roll = ROLLS.SPEED_BOOTS, x_m = 8.0 + boots_tick * BASE_STEP_M + COLLISION_OFFSET_M, y_m = 0 },
    })
    step_to(sim, 57)
    local caster_pre = H.find_snake(sim:snapshot(), "acc-a")
    submit_cast(sim, "acc-a", 3, SKILLS.MUD_SWAMP, 58)
    step_to(sim, 58)
    assert.is_near(caster_pre.x_m + MUD_CFG.CAST_DISTANCE_M, sim:snapshot().placed[1].x_m, H.EPSILON)
    step_to(sim, 69)
    assert.are.equal(1, sim:snapshot().placed[1].activation_ticks)
    local b69 = assert_mud_state(sim:snapshot(), "acc-b", true, false)
    assert.is_true(b69.buffs.protection_ticks > 0)
    step_to(sim, 70)
    assert.are.equal(0, sim:snapshot().placed[1].activation_ticks)
    assert_mud_state(sim:snapshot(), "acc-a", true, false)
    assert_mud_state(sim:snapshot(), "acc-b", true, false, b69, BASE_STEP_M)
    step_to(sim, boots_tick + 1)
    assert.are.equal(SKILLS.SPEED_BOOTS, H.find_snake(sim:snapshot(), "acc-b").held_skill)
    step_to(sim, 90)
    local a90, b90 = H.find_snake(sim:snapshot(), "acc-a"), assert_mud_state(sim:snapshot(), "acc-b", true, false)
    assert.are.equal(1, b90.buffs.protection_ticks)
    step_to(sim, 91)
    local a91 = assert_mud_state(sim:snapshot(), "acc-a", true, false, a90, BASE_STEP_M)
    local b91 = assert_mud_state(sim:snapshot(), "acc-b", true, true, b90, MUD_STEP_M)
    assert.are.equal(0, b91.buffs.protection_ticks)
    sim:drain_events()

    submit_cast(sim, "acc-b", 4, SKILLS.SPEED_BOOTS, 92)
    step_to(sim, 92)
    local full_boots = assert(math.tointeger(Config.SKILLS.SpeedBoots.DURATION_S * TICK_RATE))
    assert_mud_state(sim:snapshot(), "acc-a", true, false, a91, BASE_STEP_M)
    local b92 = assert_mud_state(sim:snapshot(), "acc-b", true, true, b91, MUD_STEP_M)
    assert.are.equal(full_boots, b92.buffs.speed_boots_ticks)
    assert.are.equal(20, Formulas.effectiveSpeedMps(0, 0, true, false, false))
    assert_fields(sim:drain_events()[1], { event_type = EVENTS.SKILL_CAST, skill = SKILLS.SPEED_BOOTS })
    step_to(sim, 102)
    local a102, b102 = H.find_snake(sim:snapshot(), "acc-a"), H.find_snake(sim:snapshot(), "acc-b")
    step_to(sim, 103)
    assert_mud_state(sim:snapshot(), "acc-b", false, false, b102, 20 / TICK_RATE)
    assert_mud_state(sim:snapshot(), "acc-a", true, false, a102, BASE_STEP_M)
  end)

  it("GoldenBell 与出生保护期间免疫泥坑减速，免疫解除后若仍在坑内则恢复锁速", function()
    local sim = stage_pair({
      [1] = { roll = ROLLS.GOLDEN_BELL, x_m = 8.0 + NAT_INT * BASE_STEP_M + COLLISION_OFFSET_M, y_m = 0 },
      [2] = { roll = ROLLS.MUD_SWAMP, x_m = NAT_INT * 2 * BASE_STEP_M + COLLISION_OFFSET_M, y_m = 0 },
    })
    step_to(sim, NAT_INT * 2 + 1)
    local mud_x = H.find_snake(sim:snapshot(), "acc-a").x_m + MUD_CFG.CAST_DISTANCE_M
    submit_cast(sim, "acc-a", 3, SKILLS.MUD_SWAMP, 14)
    step_to(sim, 14)
    assert.is_true(sim:submit("acc-a", H.direction_message(1500, 0, -1), 15))
    orbit_to_tick(sim, "acc-b", 26, mud_x, 0)
    assert.is_true(assert_mud_state(sim:snapshot(), "acc-b", true, false).buffs.protection_ticks > 0)
    orbit_to_tick(sim, "acc-b", 90, mud_x, 0)
    local b90 = assert_mud_state(sim:snapshot(), "acc-b", true, false)
    assert.are.equal(1, b90.buffs.protection_ticks)
    orbit_to_tick(sim, "acc-b", 91, mud_x, 0)
    local b91 = assert_mud_state(sim:snapshot(), "acc-b", true, true, b90, MUD_STEP_M)
    sim:drain_events()

    orbit_to_tick(sim, "acc-b", 92, mud_x, 0, function(t)
      if t == 92 then submit_cast(sim, "acc-b", 925, SKILLS.GOLDEN_BELL, 92) end
    end)
    local full_bell = assert(math.tointeger(Config.SKILLS.GoldenBell.DURATION_S * TICK_RATE))
    local b92 = assert_mud_state(sim:snapshot(), "acc-b", true, false, b91, BASE_STEP_M)
    assert.are.equal(full_bell, b92.buffs.golden_bell_ticks)
    assert_fields(sim:drain_events()[1], {
      event_type = EVENTS.SKILL_CAST, skill = SKILLS.GOLDEN_BELL, duration_ticks = full_bell,
    })
    orbit_to_tick(sim, "acc-b", 390, mud_x, 0)
    local b390 = H.find_snake(sim:snapshot(), "acc-b")
    orbit_to_tick(sim, "acc-b", 391, mud_x, 0)
    local b391 = assert_mud_state(sim:snapshot(), "acc-b", true, false, b390, BASE_STEP_M)
    assert.are.equal(1, b391.buffs.golden_bell_ticks)
    orbit_to_tick(sim, "acc-b", 392, mud_x, 0)
    assert.are.equal(0, assert_mud_state(sim:snapshot(), "acc-b", true, true, b391, MUD_STEP_M).buffs.golden_bell_ticks)
  end)

  it("泥坑落地前不减速，到达落地 tick 后才对坑内无保护敌方生效", function()
    local sim = stage_pair({
      [1] = { roll = ROLLS.MUD_SWAMP, x_m = NAT_INT * BASE_STEP_M + COLLISION_OFFSET_M, y_m = 0 },
    })
    step_to(sim, 91)
    local b91 = H.find_snake(sim:snapshot(), "acc-b")
    assert.is_true(b91.buffs.protection_ticks == 0 and not b91.buffs.mud_slowed)
    submit_cast(sim, "acc-a", 3, SKILLS.MUD_SWAMP, 92)
    step_to(sim, 92)
    assert.are.equal(12, sim:snapshot().placed[1].activation_ticks)
    assert_mud_state(sim:snapshot(), "acc-b", true, false, b91, BASE_STEP_M)
    step_to(sim, 102)
    local b102 = H.find_snake(sim:snapshot(), "acc-b")
    step_to(sim, 103)
    assert.are.equal(1, sim:snapshot().placed[1].activation_ticks)
    local b103 = assert_mud_state(sim:snapshot(), "acc-b", true, false, b102, BASE_STEP_M)
    step_to(sim, 104)
    assert.are.equal(0, sim:snapshot().placed[1].activation_ticks)
    assert_mud_state(sim:snapshot(), "acc-b", true, true, b103, MUD_STEP_M)
  end)

  it("释放者离房时清理其留在场上的泥巴沼泽", function()
    local sim = H.stage_skill_cast(Core.Simulation.new, {
      spawns = { { account_id = "acc-1", color_index = 5, x_m = 0, y_m = 0, heading_rad = 0 } },
      skill = SKILLS.MUD_SWAMP, rng_options = { unit_default = 0.5 },
    })
    assert.are.equal(1, #sim:snapshot().placed)
    assert.is_true(sim:leave("acc-1"))
    assert.are.equal(0, #sim:snapshot().snakes + #sim:snapshot().placed)
    assert.is_false(sim:leave("acc-1"))
  end)

  it("放置物记录 owner_account_id，同账号复活后的新实体 ID 不被自己旧泥坑减速", function()
    local sim, ctx = H.stage_skill_cast(Core.Simulation.new, {
      spawns = {
        { account_id = "acc-owner", x_m = 82, y_m = 0, heading_rad = 0 },
        { account_id = "acc-enemy", x_m = 60, y_m = 0, heading_rad = 0 },
      },
      skill = SKILLS.MUD_SWAMP, caster_account = "acc-owner",
    })
    local old_id, mud = ctx.holding.entity_id, ctx.snapshot.placed[1]
    assert.is_true(sim:set_account_context("acc-owner", { paradise_coins = 1000 }))
    local mx, my, death_tick, tick = mud.x_m, mud.y_m, 1 + H.SPAWN_PROTECTION_TICKS, sim:snapshot().tick
    while tick < death_tick do
      local e = H.find_snake(sim:snapshot(), "acc-enemy")
      if e ~= nil and H.distance_between(e.x_m, e.y_m, mx, my) > 1.0 then
        H.steer_to(sim, "acc-enemy", mx, my, tick + 1, 100 + tick)
      end
      tick = sim:step()
    end
    assert.is_nil(H.find_snake(sim:snapshot(), "acc-owner"))
    local rev_tick = death_tick + 1
    assert.is_true(sim:submit(
      "acc-owner", H.choose_revive_message(4, "owner-revive", Protocol.REVIVE_MODES.PARADISE_COIN), rev_tick
    ))
    step_to(sim, rev_tick)
    local revived = H.find_snake(sim:snapshot(), "acc-owner")
    assert.is_true(revived ~= nil and revived.entity_id ~= old_id)

    local otx, oty, etx, ety = mx - 2.0, my + 2.0, mx - 2.0, my - 2.0
    tick = rev_tick
    while tick < rev_tick + 360 do
      local snap = sim:snapshot()
      local o, e = H.find_snake(snap, "acc-owner"), H.find_snake(snap, "acc-enemy")
      if o ~= nil and e ~= nil and o.buffs.protection_ticks == 0 and e.buffs.protection_ticks == 0
        and H.distance_between(o.x_m, o.y_m, otx, oty) < 1.0
        and H.distance_between(e.x_m, e.y_m, etx, ety) < 1.0
      then
        break
      end
      H.steer_to(sim, "acc-owner", otx, oty, tick + 1, 2000 + tick)
      H.steer_to(sim, "acc-enemy", etx, ety, tick + 1, 3000 + tick)
      tick = sim:step()
    end
    local pre = sim:snapshot()
    local o_pre, e_pre = H.find_snake(pre, "acc-owner"), H.find_snake(pre, "acc-enemy")
    H.steer_to(sim, "acc-owner", otx - 10, oty, tick + 1, 4001)
    H.steer_to(sim, "acc-enemy", etx - 10, ety, tick + 1, 4002)
    step_to(sim, tick + 1)
    assert_mud_state(sim:snapshot(), "acc-owner", true, false, o_pre, BASE_STEP_M)
    assert_mud_state(sim:snapshot(), "acc-enemy", true, true, e_pre, MUD_STEP_M)
  end)
end)
