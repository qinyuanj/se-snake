local Core = require("tests.support.player_core")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local H = require("tests.support.arena_test_helpers")

local Config = Kernel.Config
local SKILLS, KINDS, EVENTS = Protocol.SKILLS, Protocol.PICKUP_KINDS, Protocol.EVENT_TYPES
local DEATH_CAUSES, EFFECT_KINDS = Protocol.DEATH_CAUSES, Protocol.EFFECT_KINDS
local ROLLS, near, assert_fields = H.ROLLS, H.near, H.assert_fields

local SPAWN_TICK, PROTECTION = H.SPAWN_TICK, H.SPAWN_PROTECTION_TICKS
local NAT_INT, BASE_STEP_M = H.NATURAL_SPAWN_INTERVAL_TICKS, H.BASE_STEP_M
local SCALPEL_CFG = Config.SKILLS.Scalpel
local SLASH_TICKS = assert(math.tointeger(SCALPEL_CFG.SLASH_EFFECT_DURATION_S * Config.TICK_RATE))
local CASTER = { account_id = "acc-caster", x_m = -80, y_m = 0, heading_rad = 0 }

local function step_to(sim, tick)
  assert.are.equal(tick, H.step_to(sim, tick))
end

local function submit_cast(sim, acc, seq, skill, tick)
  assert.is_true(H.submit_cast(sim, acc, seq, skill, tick))
end

local function make_sim(spawns, pickups, perm_levels)
  local sim = Core.Simulation.new({ rng = H.build_rng(spawns, pickups) })
  H.spawn_all(sim, spawns, perm_levels)
  return sim
end

local function cast_scalpel_at(sim, cast_tick, seq)
  step_to(sim, cast_tick - 1)
  local pre = sim:snapshot()
  sim:drain_events()
  submit_cast(sim, "acc-caster", seq or 3, SKILLS.SCALPEL, cast_tick)
  assert.are.equal(cast_tick, sim:step())
  return pre, sim:snapshot(), sim:drain_events()
end

local function assert_kill_chain(evs, i, tick, killer_id, victim_id, vx, vy)
  assert.are.same({
    event_type = EVENTS.DEATH, tick = tick, entity_id = victim_id,
    cause = DEATH_CAUSES.SCALPEL, killer_id = killer_id, x_m = vx, y_m = vy,
  }, evs[i])
  assert.are.same({
    event_type = EVENTS.KILL, tick = tick, killer_id = killer_id,
    victim_id = victim_id, cause = DEATH_CAUSES.SCALPEL,
  }, evs[i + 1])
  assert.are.same({
    event_type = EVENTS.LEADERBOARD_DELTA, tick = tick,
    board = Protocol.LEADERBOARD_BOARDS.KILLS, account_id = "acc-caster", delta = 1,
  }, evs[i + 2])
end

local function run_immunity(mode)
  local is_bell, prot_spawn = mode == "golden_bell", SPAWN_TICK + 3
  local cast_tick = SPAWN_TICK + PROTECTION + 1
  local c_moves = cast_tick - SPAWN_TICK - 1
  local t_moves = is_bell and c_moves or (cast_tick - prot_spawn - 1)
  local cx = CASTER.x_m + BASE_STEP_M * c_moves
  local control = {
    account_id = "acc-control", x_m = cx + 1.5, y_m = -0.5 - BASE_STEP_M * c_moves, heading_rad = math.pi / 2,
  }
  local target = {
    account_id = "acc-target", x_m = is_bell and -73.5 or (cx + 6.5 - BASE_STEP_M * t_moves), y_m = 0, heading_rad = 0,
  }
  local body_guard = {
    account_id = "acc-body-guard", x_m = cx + 8.5, y_m = -2.5 + BASE_STEP_M * t_moves, heading_rad = -math.pi / 2,
  }
  local pickups = is_bell and {
    { roll = ROLLS.GOLDEN_BELL, at_spawn = target },
    { roll = ROLLS.SCALPEL, at_spawn = CASTER },
    { roll = ROLLS.GOLDEN_BELL, at_spawn = body_guard },
  } or { { roll = ROLLS.SCALPEL, at_spawn = CASTER } }
  local spawns = is_bell and { CASTER, target, body_guard, control } or { CASTER, control, target, body_guard }
  local sim = Core.Simulation.new({ rng = H.build_rng(spawns, pickups) })
  local perm = { ["acc-target"] = { SNAKE_BODY = 2 }, ["acc-body-guard"] = { SNAKE_BODY = 2 } }
  if is_bell then
    H.spawn_all(sim, spawns, perm)
    for _, sc in ipairs({ { "acc-target", 7, 8 }, { "acc-body-guard", 19, 20 } }) do
      step_to(sim, sc[2])
      submit_cast(sim, sc[1], 3, SKILLS.GOLDEN_BELL, sc[3])
      step_to(sim, sc[3])
    end
  else
    H.spawn_all(sim, { CASTER, control })
    H.submit_spawns(sim, { target, body_guard }, perm, prot_spawn)
  end

  local pre, snap, evs = cast_scalpel_at(sim, cast_tick)
  local c_pre, bg_pre = H.find_snake(pre, "acc-caster"), H.find_snake(pre, "acc-body-guard")
  local ctrl_pre = H.find_snake(pre, "acc-control")
  assert.is_true(math.abs(bg_pre.y_m - c_pre.y_m) > SCALPEL_CFG.WIDTH_M / 2)
  assert.is_true(math.abs(bg_pre.segments[3].y_m - c_pre.y_m) <= SCALPEL_CFG.WIDTH_M / 2)

  local t_post, bg_post = H.find_snake(snap, "acc-target"), H.find_snake(snap, "acc-body-guard")
  assert.is_not_nil(t_post)
  assert.is_not_nil(bg_post)
  assert.is_true(H.find_snake(snap, "acc-caster").held_skill == nil and H.find_snake(snap, "acc-control") == nil)
  assert.is_true(t_post.score == 30 and #t_post.segments == 3 and bg_post.score == 30 and #bg_post.segments == 3)
  if is_bell then
    assert.is_true(t_post.buffs.protection_ticks == 0 and t_post.buffs.golden_bell_ticks > 0)
  else
    assert.is_true(t_post.buffs.protection_ticks > 0)
  end
  assert.is_true(#H.drops_in_snapshot(snap) == 1 and #snap.effects == 1)
  assert.is_true(sim:snapshot("acc-target").local_player.revive == nil)
  assert.is_true(sim:snapshot("acc-body-guard").local_player.revive == nil)
  assert.is_not_nil(sim:snapshot("acc-control").local_player.revive)
  assert_fields(evs[2], { event_type = EVENTS.DEATH, entity_id = ctrl_pre.entity_id })
end

describe("server.arena 公开门面：Scalpel 手术刀", function()
  it("释放手术刀消耗头顶技能，生成 ScalpelSlash 几何快照与事件并按 tick 清理", function()
    local sim, ctx = H.stage_skill_cast(Core.Simulation.new, { spawns = { CASTER }, skill = SKILLS.SCALPEL })
    local pre, snap = ctx.holding, ctx.snapshot
    local caster, eff = H.find_snake(snap, "acc-caster"), snap.effects[1]
    assert.is_true(caster.held_skill == nil and math.type(eff.entity_id) == "integer")
    assert.are.equal("integer", math.type(eff.remaining_ticks))
    assert_fields(eff, {
      kind = EFFECT_KINDS.SCALPEL_SLASH, owner_id = caster.entity_id, x_m = near(pre.x_m), y_m = near(pre.y_m),
      heading_rad = near(pre.heading_rad), length_m = SCALPEL_CFG.LENGTH_M,
      width_m = SCALPEL_CFG.WIDTH_M, remaining_ticks = SLASH_TICKS,
    })
    assert.are.same({
      event_type = EVENTS.SKILL_CAST, tick = ctx.cast_tick, entity_id = caster.entity_id, skill = SKILLS.SCALPEL,
      x_m = pre.x_m, y_m = pre.y_m, heading_rad = pre.heading_rad,
      length_m = SCALPEL_CFG.LENGTH_M, width_m = SCALPEL_CFG.WIDTH_M, duration_ticks = SLASH_TICKS,
    }, ctx.events[1])
    assert.are.same(ctx.events, H.round_trip_events(ctx.events))
    assert_fields(H.round_trip_snapshot(snap, 1).effects[1], {
      kind = EFFECT_KINDS.SCALPEL_SLASH, remaining_ticks = SLASH_TICKS,
    })
    step_to(sim, ctx.cast_tick + SLASH_TICKS - 1)
    assert.are.equal(1, sim:snapshot().effects[1].remaining_ticks)
    step_to(sim, ctx.cast_tick + SLASH_TICKS)
    assert.are.equal(0, #sim:snapshot().effects)
    assert.are.equal(0, #sim:drain_events())
    submit_cast(sim, "acc-caster", 4, SKILLS.SCALPEL, ctx.cast_tick + SLASH_TICKS + 1)
    step_to(sim, ctx.cast_tick + SLASH_TICKS + 1)
    assert.are.equal(0, #sim:snapshot().effects)
    assert.are.equal(0, #sim:drain_events())
  end)

  it("斩中矩形内敌方蛇头直接击杀并归属释放者，不伤自身", function()
    local sim = make_sim(
      { CASTER, { account_id = "acc-target", x_m = -73.5, y_m = 0, heading_rad = 0 } },
      { { roll = ROLLS.SCALPEL, at_spawn = CASTER } }, { ["acc-target"] = { SNAKE_BODY = 2 } }
    )
    local cast_tick = SPAWN_TICK + PROTECTION
    local pre, snap, evs = cast_scalpel_at(sim, cast_tick)
    local t_pre, c_post = H.find_snake(pre, "acc-target"), H.find_snake(snap, "acc-caster")
    assert.is_true(c_post.held_skill == nil and c_post.score == 10 and #c_post.segments == 1)
    assert.is_nil(H.find_snake(snap, "acc-target"))
    local drops = H.drops_in_snapshot(snap)
    assert_fields(drops[1], {
      pickup_kind = KINDS.FOOD10, pool = Protocol.PICKUP_POOLS.DROP,
      x_m = near(t_pre.segments[1].x_m), y_m = near(t_pre.segments[1].y_m),
    })
    local tp = sim:snapshot("acc-target").local_player
    assert_fields(tp, { account_id = "acc-target", entity_id = t_pre.entity_id })
    assert.are.equal(Config.REVIVE.WAIT_BASE_S * Config.TICK_RATE, tp.revive.remaining_ticks)
    assert.are.equal(5, #evs)
    assert_fields(evs[1], { event_type = EVENTS.SKILL_CAST, skill = SKILLS.SCALPEL, duration_ticks = SLASH_TICKS })
    assert_kill_chain(evs, 2, cast_tick, c_post.entity_id, t_pre.entity_id, t_pre.x_m, t_pre.y_m)
    assert_fields(evs[5], {
      event_type = EVENTS.DROP, pickup_id = drops[1].entity_id, source_entity_id = t_pre.entity_id,
    })
    assert.are.same(evs, H.round_trip_events(evs))
    assert.are.equal(1, #H.round_trip_snapshot(snap, 1).effects)
  end)

  it("矩形外（超宽、超长、背后）的敌方蛇头不被斩中", function()
    local spawns = {
      CASTER,
      { account_id = "acc-wide", x_m = -73.5, y_m = 1.2, heading_rad = 0 },
      { account_id = "acc-far", x_m = -64, y_m = 0, heading_rad = 0 },
      { account_id = "acc-behind", x_m = -88, y_m = 0, heading_rad = 0 },
    }
    local sim = make_sim(spawns, { { roll = ROLLS.SCALPEL, at_spawn = CASTER } })
    local _, snap, evs = cast_scalpel_at(sim, SPAWN_TICK + PROTECTION)
    for _, s in ipairs(spawns) do
      assert.is_true(H.find_snake(snap, s.account_id) ~= nil and sim:snapshot(s.account_id).local_player.revive == nil)
    end
    assert.is_true(#H.drops_in_snapshot(snap) == 0 and #evs == 1 and evs[1].event_type == EVENTS.SKILL_CAST)
  end)

  it("仅命中敌方蛇身时自最靠前被斩节起爆出 Food10、扣分保留余数并缩短蛇身", function()
    local target = { account_id = "acc-target", x_m = -68.4, y_m = 0, heading_rad = 0 }
    local sim = make_sim(
      { CASTER, target },
      { { roll = ROLLS.FOOD1, at_spawn = target }, { roll = ROLLS.SCALPEL, at_spawn = CASTER } },
      { ["acc-target"] = { SNAKE_BODY = 2 } }
    )
    local cast_tick = SPAWN_TICK + PROTECTION
    local pre, snap, evs = cast_scalpel_at(sim, cast_tick)
    local c_pre, t_pre = H.find_snake(pre, "acc-caster"), H.find_snake(pre, "acc-target")
    assert.is_true(t_pre.score == 31 and t_pre.segments[1].x_m - c_pre.x_m > SCALPEL_CFG.LENGTH_M)
    local t_post = H.find_snake(snap, "acc-target")
    assert.is_true(t_post.score == 11 and #t_post.segments == 1)
    assert.is_nil(sim:snapshot("acc-target").local_player.revive)
    local drops = H.drops_in_snapshot(snap)
    assert.are.equal(2, #drops)
    assert_fields(drops[1], {
      pickup_kind = KINDS.FOOD10, pool = Protocol.PICKUP_POOLS.DROP,
      expires_in_ticks = Config.DROP_POOL.ITEM_LIFETIME_S * Config.TICK_RATE,
      cooldown_entity_id = H.NIL, cooldown_ticks = H.NIL,
      x_m = near(t_pre.segments[2].x_m), y_m = near(t_pre.segments[2].y_m),
    })
    assert_fields(drops[2], { x_m = near(t_pre.segments[3].x_m), y_m = near(t_pre.segments[3].y_m) })
    assert.are.equal(4, #evs)
    assert.are.same({
      event_type = EVENTS.SKILL_HIT, tick = cast_tick, entity_id = c_pre.entity_id,
      victim_id = t_pre.entity_id, skill = SKILLS.SCALPEL,
      x_m = t_pre.segments[2].x_m, y_m = t_pre.segments[2].y_m, score_delta = -20,
    }, evs[2])
    assert.are.same(evs, H.round_trip_events(evs))
    assert.are.equal(2, #H.drops_in_snapshot(H.round_trip_snapshot(snap, 1)))
  end)

  it("斩断第 1 节致积分 < 10 时立即走统一死亡结算", function()
    local target = { account_id = "acc-target", x_m = -69.5, y_m = 0, heading_rad = 0 }
    local sim = make_sim({ CASTER, target }, {
      { roll = ROLLS.FOOD1, at_spawn = target },
      { roll = ROLLS.SCALPEL, at_spawn = CASTER },
      { roll = ROLLS.GOLDEN_BELL, at_spawn = target },
    }, { ["acc-target"] = { SNAKE_BODY = 2 } })
    local cast_tick = SPAWN_TICK + PROTECTION
    local pre, snap, evs = cast_scalpel_at(sim, cast_tick)
    local c_pre, t_pre = H.find_snake(pre, "acc-caster"), H.find_snake(pre, "acc-target")
    assert.is_true(t_pre.held_skill == SKILLS.GOLDEN_BELL and t_pre.score == 31)
    assert.is_nil(H.find_snake(snap, "acc-target"))
    local wait_t = Config.REVIVE.WAIT_BASE_S * Config.TICK_RATE
    assert.are.equal(wait_t, sim:snapshot("acc-target").local_player.revive.remaining_ticks)
    local drops = H.drops_in_snapshot(snap)
    assert.are.equal(5, #drops)
    assert_fields(H.count_by_kind(drops), { [KINDS.FOOD10] = 4, [KINDS.GOLDEN_BELL] = 1 })
    for i, pt in ipairs({ t_pre.segments[1], t_pre.segments[2], t_pre.segments[3], t_pre, t_pre }) do
      assert_fields(drops[i], { x_m = near(pt.x_m), y_m = near(pt.y_m) })
    end
    assert.are.equal(10, #evs)
    assert.are.same({
      event_type = EVENTS.SKILL_HIT, tick = cast_tick, entity_id = c_pre.entity_id,
      victim_id = t_pre.entity_id, skill = SKILLS.SCALPEL,
      x_m = t_pre.segments[1].x_m, y_m = t_pre.segments[1].y_m, score_delta = -30,
    }, evs[2])
    assert_kill_chain(evs, 6, cast_tick, c_pre.entity_id, t_pre.entity_id, t_pre.x_m, t_pre.y_m)
    assert_fields(evs[9], { event_type = EVENTS.DROP, pickup_id = drops[4].entity_id, pickup_kind = KINDS.FOOD10 })
    assert_fields(evs[10], {
      event_type = EVENTS.DROP, pickup_id = drops[5].entity_id, pickup_kind = KINDS.GOLDEN_BELL,
    })
    assert.are.same(evs, H.round_trip_events(evs))
  end)

  for _, case in ipairs({
    { name = "GoldenBell 目标整次斩击无效：不击杀、不切段、不扣分、不掉落", mode = "golden_bell" },
    { name = "出生保护目标整次斩击无效：不击杀、不切段、不扣分、不掉落", mode = "protection" },
  }) do
    it(case.name, function()
      run_immunity(case.mode)
    end)
  end

  it("斩击几何随当前朝向旋转", function()
    local caster = { account_id = "acc-caster", x_m = -20, y_m = -40, heading_rad = 0 }
    local cast_tick = SPAWN_TICK + PROTECTION + 1
    local probe = make_sim({ caster }, { { roll = ROLLS.SCALPEL, at_spawn = caster } })
    step_to(probe, NAT_INT + 1)
    assert.is_true(probe:submit("acc-caster", H.direction_message(3, 0, 1), NAT_INT + 2))
    step_to(probe, cast_tick - 1)
    local ec, moves = H.find_snake(probe:snapshot(), "acc-caster"), cast_tick - SPAWN_TICK - 1
    assert.is_near(math.pi / 2, ec.heading_rad, H.EPSILON)

    local sim = make_sim({
      caster,
      { account_id = "acc-front", x_m = ec.x_m - BASE_STEP_M * moves, y_m = ec.y_m + 6.0, heading_rad = 0 },
      { account_id = "acc-old-front", x_m = ec.x_m + 6.0 + BASE_STEP_M * moves, y_m = ec.y_m, heading_rad = math.pi },
      {
        account_id = "acc-tight-side", x_m = ec.x_m + 1.05,
        y_m = ec.y_m + 6.0 + BASE_STEP_M * moves, heading_rad = -math.pi / 2,
      },
    }, { { roll = ROLLS.SCALPEL, at_spawn = caster } })
    step_to(sim, NAT_INT + 1)
    assert.is_true(sim:submit("acc-caster", H.direction_message(3, 0, 1), NAT_INT + 2))
    local pre, snap, evs = cast_scalpel_at(sim, cast_tick, 4)
    local c_pre, f_pre = H.find_snake(pre, "acc-caster"), H.find_snake(pre, "acc-front")
    assert.is_true(H.find_snake(snap, "acc-front") == nil and #H.drops_in_snapshot(snap) == 1)
    assert.is_true(H.find_snake(snap, "acc-old-front") ~= nil and H.find_snake(snap, "acc-tight-side") ~= nil)
    assert_fields(evs[1], { event_type = EVENTS.SKILL_CAST, heading_rad = near(math.pi / 2) })
    assert_fields(evs[2], {
      event_type = EVENTS.DEATH, entity_id = f_pre.entity_id, cause = DEATH_CAUSES.SCALPEL, killer_id = c_pre.entity_id,
    })
  end)

  it("矩形长宽边界按闭区间判定", function()
    local cast_tick, caster = SPAWN_TICK + PROTECTION, { account_id = "acc-caster", x_m = -4, y_m = 0, heading_rad = 0 }
    local probe_sim = make_sim({ caster }, { { roll = ROLLS.SCALPEL, at_spawn = caster } })
    step_to(probe_sim, cast_tick - 1)
    local cx = H.find_snake(probe_sim:snapshot(), "acc-caster").x_m
    for _, c in ipairs({
      { name = "起点上侧边", fwd = 0.0, lat = 0.5, hit = true, hdg = -math.pi / 2 },
      { name = "起点下侧边", fwd = 0.0, lat = -0.5, hit = true, hdg = math.pi / 2 },
      { name = "远端上角点", fwd = 10.0, lat = 1.0, hit = true, parallel = true },
      { name = "远端下角点", fwd = 10.0, lat = -1.0, hit = true, parallel = true },
      { name = "起点后外侧", fwd = -0.02, lat = 0.95, hit = false, hdg = math.pi / 6 },
      { name = "远端前外侧", fwd = 10.02, lat = 0.0, hit = false, hdg = math.pi },
      { name = "上侧边外侧", fwd = 7.0, lat = 1.02, hit = false, parallel = true },
      { name = "下侧边外侧", fwd = 7.0, lat = -1.02, hit = false, parallel = true },
    }) do
      local p_spawn = c.parallel
        and { account_id = "acc-probe", x_m = caster.x_m + c.fwd, y_m = c.lat, heading_rad = 0 }
        or H.spawn_for_position_at("acc-probe", cx + c.fwd, c.lat, c.hdg, cast_tick - 1)
      local ctrl_hdg = c.lat >= 0 and (math.pi / 2) or (-math.pi / 2)
      local ctrl = H.spawn_for_position_at("acc-control", cx + 3.0, 0, ctrl_hdg, cast_tick - 1)
      local sim = make_sim(c.hit and { caster, p_spawn } or { caster, p_spawn, ctrl }, {
        { roll = ROLLS.SCALPEL, at_spawn = caster },
      })
      local pre, after, evs = cast_scalpel_at(sim, cast_tick)
      local c_pre, p_pre = H.find_snake(pre, "acc-caster"), H.find_snake(pre, "acc-probe")
      assert.is_near(c.fwd, p_pre.x_m - c_pre.x_m, 1e-6, c.name)
      assert.is_near(c.lat, p_pre.y_m - c_pre.y_m, 1e-6, c.name)
      if c.hit then
        assert.is_nil(H.find_snake(after, "acc-probe"), c.name)
        assert_fields(evs[2], { event_type = EVENTS.DEATH, entity_id = p_pre.entity_id }, c.name)
      else
        assert.is_true(H.find_snake(after, "acc-probe") ~= nil and H.find_snake(after, "acc-control") == nil, c.name)
      end
    end
  end)

  it("单次斩击按每条受击蛇分别结算爆头击杀与切段", function()
    local sim = make_sim({
      CASTER,
      { account_id = "acc-headshot", x_m = -74.0, y_m = -0.99, heading_rad = 0 },
      { account_id = "acc-cut", x_m = -68.2, y_m = 0.99, heading_rad = 0 },
    }, { { roll = ROLLS.SCALPEL, at_spawn = CASTER } }, { ["acc-cut"] = { SNAKE_BODY = 1 } })
    local cast_tick = SPAWN_TICK + PROTECTION
    local pre, snap, evs = cast_scalpel_at(sim, cast_tick)
    local c_pre, h_pre = H.find_snake(pre, "acc-caster"), H.find_snake(pre, "acc-headshot")
    local cut_pre, cut_post = H.find_snake(pre, "acc-cut"), H.find_snake(snap, "acc-cut")
    assert.is_true(H.find_snake(snap, "acc-headshot") == nil and cut_post.score == 10 and #cut_post.segments == 1)
    local drops = H.drops_in_snapshot(snap)
    assert_fields(drops[1], { x_m = near(cut_pre.segments[2].x_m), y_m = near(cut_pre.segments[2].y_m) })
    assert_fields(drops[2], { x_m = near(h_pre.segments[1].x_m), y_m = near(h_pre.segments[1].y_m) })
    assert.are.equal(7, #evs)
    assert_fields(evs[2], { event_type = EVENTS.SKILL_HIT, victim_id = cut_pre.entity_id, score_delta = -10 })
    assert_kill_chain(evs, 4, cast_tick, c_pre.entity_id, h_pre.entity_id, h_pre.x_m, h_pre.y_m)
    assert.are.same(evs, H.round_trip_events(evs))
  end)
end)

describe("R1保级：手术刀切段致死的保级复活积分真源", function()
  it("R1保级：手术刀切断全部蛇节致死后保级复活恢复斩前积分与节数", function()
    local sim = make_sim(
      { CASTER, { account_id = "acc-target", x_m = -69.5, y_m = 0, heading_rad = 0 } },
      { { roll = ROLLS.SCALPEL, at_spawn = CASTER } }, { ["acc-target"] = { SNAKE_BODY = 2 } }
    )
    local price, cast_tick = Config.REVIVE.KEEP_REVIVE_PRICE_GOLD_BEANS, SPAWN_TICK + PROTECTION
    assert.is_true(sim:set_account_context("acc-target", { gold_beans = price }))
    local pre, snap = cast_scalpel_at(sim, cast_tick)
    assert.is_true(H.find_snake(pre, "acc-target").score == 30 and H.find_snake(snap, "acc-target") == nil)
    local rev_tick = cast_tick + 1
    assert.is_true(sim:submit(
      "acc-target", H.choose_revive_message(4, "target-keep-after-scalpel", Protocol.REVIVE_MODES.KEEP_REVIVE), rev_tick
    ))
    assert.are.equal(rev_tick, sim:step())
    local rev_snap = sim:snapshot("acc-target")
    local revived = H.find_snake(rev_snap, "acc-target")
    assert.is_true(revived.score == 30 and #revived.segments == 3 and revived.buffs.protection_ticks > 0)
    assert.are.equal(price, rev_snap.local_player.gold_beans)
  end)
end)
