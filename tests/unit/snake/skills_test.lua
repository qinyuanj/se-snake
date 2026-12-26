local Core = require("tests.support.player_core")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local H = require("tests.support.arena_test_helpers")

local Config, Formulas = Kernel.Config, Kernel.Formulas
local SKILLS, KINDS, EVENTS = Protocol.SKILLS, Protocol.PICKUP_KINDS, Protocol.EVENT_TYPES
local ROLLS, near, assert_fields = H.ROLLS, H.near, H.assert_fields

local SPAWN_TICK, NAT_INT, BASE_STEP_M = H.SPAWN_TICK, H.NATURAL_SPAWN_INTERVAL_TICKS, H.BASE_STEP_M
local EPSILON, COLLISION_OFFSET_M = H.EPSILON, 0.3

local function step_to(sim, tick)
  assert.are.equal(tick, H.step_to(sim, tick))
end

local function cast_at(sim, acc, seq, skill, tick)
  assert.is_true(H.submit_cast(sim, acc, seq, skill, tick))
  step_to(sim, tick)
end

local function pickup_by_kind(snap, kind)
  for _, p in ipairs(snap.pickups) do
    if p.pickup_kind == kind then return p end
  end
  return nil
end

local function make_hero_sim(pickups, perm, spawn_x, rng_opts)
  local hero = { account_id = "acc-1", color_index = 5, x_m = spawn_x or 0, y_m = 0, heading_rad = 0 }
  local sim = Core.Simulation.new({ rng = H.build_rng({ hero }, pickups, rng_opts or { unit_default = 0.5 }) })
  H.spawn_all(sim, { hero }, perm and { ["acc-1"] = perm } or nil)
  return sim
end

local function stage_buff(skill, buff_field, extra_pickups, perm, step_m)
  local px = NAT_INT * (step_m or BASE_STEP_M) + COLLISION_OFFSET_M
  local pickups = { { roll = H.roll_for_pickup(skill), x_m = px, y_m = 0 } }
  for i, p in ipairs(extra_pickups or {}) do pickups[i + 1] = p end
  local sim = make_hero_sim(pickups, perm)
  step_to(sim, NAT_INT + 1)
  local pre = sim:snapshot().snakes[1]
  assert.are.equal(skill, pre.held_skill)
  sim:drain_events()
  local cast_tick, full = NAT_INT + 2, assert(math.tointeger(Config.SKILLS[skill].DURATION_S * Config.TICK_RATE))
  local wire = assert(Protocol.encode(H.cast_skill_message(3, "acc-1:cast", skill)))
  assert.is_true(sim:submit("acc-1", assert(Protocol.decode(wire)), cast_tick))
  assert.are.equal(cast_tick, sim:step())
  local snake = sim:snapshot().snakes[1]
  assert.is_true(math.type(snake.buffs[buff_field]) == "integer" and snake.buffs[buff_field] == full)
  assert.is_nil(snake.held_skill)
  return sim, pre, snake, sim:drain_events(), full, cast_tick
end

local function assert_buff_refresh(sim, skill, buff_field, full)
  step_to(sim, NAT_INT * 2 + 1)
  local before = sim:snapshot().snakes[1]
  assert.are.equal(full - 5, before.buffs[buff_field])
  sim:drain_events()
  cast_at(sim, "acc-1", 4, skill, NAT_INT * 2 + 2)
  local after = sim:snapshot().snakes[1]
  assert.is_true(math.type(after.buffs[buff_field]) == "integer" and after.buffs[buff_field] == full)
  assert.is_nil(after.held_skill)
  return before, after, sim:drain_events()
end

local function make_giant30_sim(spawns, perm)
  local sim = Core.Simulation.new({
    rng = H.build_rng(spawns, {
      [1] = { roll = ROLLS.GIANTIZE, x_m = H.position_at_tick(spawns[1], 7) + 0.2, y_m = 0 },
    }, { unit_default = 0.0 }),
    npc_enabled = false,
  })
  H.spawn_all(sim, spawns, perm)
  return sim
end

local function loop_steer(sim, accounts, tick, stop_tick)
  local dx, dy
  if tick == stop_tick then
    dx, dy = 1, 0
  elseif tick < stop_tick and (tick == 2 or (tick - 2) % 80 == 0) then
    local a = (math.floor((tick - 2) / 80) % 4) * (math.pi / 2)
    dx, dy = math.cos(a), math.sin(a)
  end
  if dx == nil then return end
  for i, acc in ipairs(accounts) do
    assert.is_true(sim:submit(acc, H.direction_message(tick * 10 + i - 1, dx, dy), tick))
  end
end

describe("server.arena 公开门面：技能持有与自身 Buff", function()
  it("贴脸拾取新技能替换旧技能且旧技能直接消失不掉落", function()
    local sim = make_hero_sim({
      { roll = ROLLS.GOLDEN_BELL, x_m = NAT_INT * BASE_STEP_M + COLLISION_OFFSET_M, y_m = 0 },
      { roll = ROLLS.VACUUM, x_m = NAT_INT * 2 * BASE_STEP_M + COLLISION_OFFSET_M, y_m = 0 },
    })
    for i, c in ipairs({ { SKILLS.GOLDEN_BELL, KINDS.GOLDEN_BELL }, { SKILLS.VACUUM, KINDS.VACUUM } }) do
      step_to(sim, NAT_INT * i)
      assert.are.equal(c[2], sim:snapshot().pickups[1].pickup_kind)
      step_to(sim, NAT_INT * i + 1)
      assert_fields(sim:snapshot().snakes[1], { held_skill = c[1], score = Config.SCORE.INITIAL })
      assert.are.same({}, sim:snapshot().pickups)
      assert_fields(sim:drain_events()[1], { event_type = EVENTS.PICKUP, pickup_kind = c[2], score_delta = 0 })
    end
  end)

  it("已持有时远程吸附不吸技能道具，且食物仍可被吸附拾取", function()
    local sim = make_hero_sim({
      { roll = ROLLS.SPEED_BOOTS, x_m = 14.0, y_m = 0 },
      { roll = ROLLS.GOLDEN_BELL, x_m = NAT_INT * 2 * BASE_STEP_M + COLLISION_OFFSET_M, y_m = 0 },
      { roll = ROLLS.FOOD1, x_m = 9.0, y_m = 0 },
    }, { MAGNET = 30 })
    step_to(sim, NAT_INT * 2)
    assert.is_near(8.0, pickup_by_kind(sim:snapshot(), KINDS.SPEED_BOOTS).x_m, EPSILON)
    step_to(sim, NAT_INT * 2 + 1)
    assert.are.equal(SKILLS.GOLDEN_BELL, sim:snapshot().snakes[1].held_skill)
    assert.is_near(8.0, pickup_by_kind(sim:snapshot(), KINDS.SPEED_BOOTS).x_m, EPSILON)
    sim:drain_events()
    step_to(sim, NAT_INT * 3 + 3)
    local fin = sim:snapshot()
    assert_fields(fin.snakes[1], {
      held_skill = SKILLS.GOLDEN_BELL, score = Config.SCORE.INITIAL + Config.FOOD.Food1.SCORE,
    })
    assert.is_nil(pickup_by_kind(fin, KINDS.FOOD1))
    assert.is_near(8.0, pickup_by_kind(fin, KINDS.SPEED_BOOTS).x_m, EPSILON)
    assert_fields(sim:drain_events()[1], {
      event_type = EVENTS.PICKUP, pickup_kind = KINDS.FOOD1, score_delta = Config.FOOD.Food1.SCORE,
    })
  end)

  it("持有 GoldenBell 技能道具时三种 STAT_PICKUPS 仍可远程吸附拾取且不吸其他技能", function()
    local hero, pickups = { account_id = "acc-1", x_m = 0, y_m = 0, heading_rad = 0 }, {}
    for i, sp in ipairs({
      { ROLLS.GOLDEN_BELL, 7, 0.2, 0 }, { ROLLS.SPEED_PICKUP, 13, 3, 3 },
      { ROLLS.SIZE_PICKUP, 19, 3, 3 }, { ROLLS.MAGNET_PICKUP, 25, 3, 3 }, { ROLLS.INK_BOMB, 31, 4, 3 },
    }) do
      local x, y = H.position_at_tick(hero, sp[2])
      pickups[i] = { roll = sp[1], x_m = x + sp[3], y_m = y + sp[4] }
    end
    local sim = make_hero_sim(pickups, { MAGNET = 20 }, nil, { unit_default = 0.0 })
    step_to(sim, 50)
    local snap = sim:snapshot()
    assert.are.equal(SKILLS.GOLDEN_BELL, snap.snakes[1].held_skill)
    assert_fields(snap.snakes[1].stat_pickup_counts, { speed = 1, size = 1, magnet = 1 })
    assert.is_true(pickup_by_kind(snap, KINDS.SPEED_PICKUP) == nil and pickup_by_kind(snap, KINDS.SIZE_PICKUP) == nil)
    assert.is_nil(pickup_by_kind(snap, KINDS.MAGNET_PICKUP))
    assert_fields(pickup_by_kind(snap, KINDS.INK_BOMB), { x_m = near(pickups[5].x_m), y_m = near(pickups[5].y_m) })
  end)

  it("满档磁铁叠加吸尘器后 25 m 有效半径内 24.9 m 可吸而外 25.1 m 不动的内外对照", function()
    local hero = { account_id = "acc-v", x_m = 0, y_m = 0, heading_rad = 0 }
    local inner_x, outer_x = H.position_at_tick(hero, 13) + 24.9, H.position_at_tick(hero, 19) + 25.1
    local sim = Core.Simulation.new({
      rng = H.build_rng({ hero }, {
        [1] = { roll = ROLLS.VACUUM, x_m = H.position_at_tick(hero, 7) + 0.2, y_m = 0 },
        [2] = { roll = ROLLS.FOOD3, x_m = inner_x, y_m = 0 },
        [3] = { roll = ROLLS.FOOD5, x_m = outer_x, y_m = 0 },
      }, { unit_default = 0.0 }),
      npc_enabled = false,
    })
    H.spawn_all(sim, { hero }, { ["acc-v"] = { MAGNET = 30 } })
    assert.is_near(15.0, Formulas.effectiveMagnetRadiusM(30, 0, false), EPSILON)
    assert.is_near(25.0, Formulas.effectiveMagnetRadiusM(30, 0, true), EPSILON)
    step_to(sim, 7)
    cast_at(sim, "acc-v", 3, SKILLS.VACUUM, 8)
    step_to(sim, 12)
    local inner_id = pickup_by_kind(sim:snapshot(), KINDS.FOOD3).entity_id
    step_to(sim, 13)
    assert.is_true(H.find_pickup(sim:snapshot(), inner_id).x_m < inner_x - 0.1)
    step_to(sim, 18)
    local outer_id = pickup_by_kind(sim:snapshot(), KINDS.FOOD5).entity_id
    step_to(sim, 19)
    local snap19 = sim:snapshot()
    local outer19 = H.find_pickup(snap19, outer_id)
    assert.is_near(25.1, outer19.x_m - H.find_snake(snap19, "acc-v").x_m, EPSILON)
    assert.is_near(outer_x, outer19.x_m, EPSILON)
    step_to(sim, 20)
    assert.is_true(H.find_pickup(sim:snapshot(), outer_id).x_m < outer_x)
  end)

  it("释放金钟罩经协议命令路径结算并接入统一无敌矩阵", function()
    local sim, pre, snake, evs, full, cast_tick = stage_buff(SKILLS.GOLDEN_BELL, "golden_bell_ticks")
    assert_fields(snake.buffs, { speed_boots_ticks = 0, vacuum_ticks = 0, giantize_ticks = 0 })
    assert_fields(evs[1], {
      event_type = EVENTS.SKILL_CAST, tick = cast_tick, entity_id = snake.entity_id, skill = SKILLS.GOLDEN_BELL,
      duration_ticks = full, x_m = near(pre.x_m), y_m = near(pre.y_m), heading_rad = near(pre.heading_rad),
    })
    assert.are.same(evs, H.round_trip_events(evs, 1))
    local prot_end = SPAWN_TICK + H.SPAWN_PROTECTION_TICKS
    step_to(sim, prot_end)
    assert_fields(sim:snapshot().snakes[1].buffs, {
      protection_ticks = 0, golden_bell_ticks = full - (prot_end - cast_tick),
    })
    step_to(sim, cast_tick + full - 1)
    assert.is_true(sim:snapshot().snakes[1].x_m >= 99.0)
    assert_fields(sim:snapshot().snakes[1].buffs, { protection_ticks = 0, golden_bell_ticks = 1 })
    sim:drain_events()
    step_to(sim, cast_tick + full)
    assert.is_nil(sim:snapshot().snakes[1])
    assert_fields(H.events_of_type(sim:drain_events(), EVENTS.DEATH)[1], { cause = Protocol.DEATH_CAUSES.WALL })
  end)

  it("重复释放同种 Buff 只刷新满时长整数 tick 且不叠加", function()
    local sim, _, _, _, full = stage_buff(SKILLS.GOLDEN_BELL, "golden_bell_ticks", {
      { roll = ROLLS.GOLDEN_BELL, x_m = NAT_INT * 2 * BASE_STEP_M + COLLISION_OFFSET_M, y_m = 0 },
    })
    local _, _, evs = assert_buff_refresh(sim, SKILLS.GOLDEN_BELL, "golden_bell_ticks", full)
    assert_fields(evs[1], { event_type = EVENTS.SKILL_CAST, duration_ticks = full })
  end)

  it("释放飞毛腿获得 30 秒 +100% 速度并可突破基础上限至 50 m/s", function()
    local max_t = Config.ATTRIBUTES.SPEED.MAX_BASE_TIERS
    local base_step = Formulas.effectiveSpeedMps(max_t, 0, false, false, false) / Config.TICK_RATE
    local boost_mps = Formulas.effectiveSpeedMps(max_t, 0, true, false, false)
    local boost_step = boost_mps / Config.TICK_RATE
    local sim, pre, s1, _, full = stage_buff(
      SKILLS.SPEED_BOOTS, "speed_boots_ticks",
      { { roll = ROLLS.SPEED_BOOTS, x_m = NAT_INT * (base_step + boost_step) + COLLISION_OFFSET_M, y_m = 0 } },
      { SPEED = max_t }, base_step
    )
    assert.are.equal(50, boost_mps)
    assert.is_near(pre.x_m + boost_step, s1.x_m, EPSILON)
    local s2, s3 = assert_buff_refresh(sim, SKILLS.SPEED_BOOTS, "speed_boots_ticks", full)
    assert.is_near(s1.x_m + boost_step * 5, s2.x_m, EPSILON)
    assert.is_near(s2.x_m + boost_step, s3.x_m, EPSILON)
  end)

  it("释放巨大化同步放大体型、碰撞半径与跟随间距至 500%", function()
    local sim, pre, s1, evs, full, cast_tick = stage_buff(
      SKILLS.GIANTIZE, "giantize_ticks", nil, { SIZE = Config.ATTRIBUTES.SIZE.MAX_BASE_TIERS }
    )
    assert.is_near(pre.x_m - 4.0, pre.segments[1].x_m, EPSILON)
    assert_fields(s1.segments[1], { x_m = near(s1.x_m - 5.0), y_m = near(s1.y_m) })
    assert_fields(evs[1], { event_type = EVENTS.SKILL_CAST, skill = SKILLS.GIANTIZE, duration_ticks = full })
    step_to(sim, cast_tick + 1)
    local s2 = sim:snapshot().snakes[1]
    assert.are.equal(full - 1, s2.buffs.giantize_ticks)
    assert.is_near(s2.x_m - 5.0, s2.segments[1].x_m, EPSILON)
  end)

  it("释放吸尘器将前方吸附半径扩至 25 m，自然技能道具可吸且持有时防误顶", function()
    local sim, _, _, _, _, cast_tick = stage_buff(SKILLS.VACUUM, "vacuum_ticks", {
      { roll = ROLLS.GOLDEN_BELL, x_m = 24.0, y_m = 0 }, { roll = ROLLS.DISGUISE_MINE, x_m = 30.0, y_m = 0 },
    }, { MAGNET = Config.ATTRIBUTES.MAGNET.MAX_BASE_TIERS })
    step_to(sim, NAT_INT * 3 + 2)
    local mid = sim:snapshot()
    assert.is_near(16.0, pickup_by_kind(mid, KINDS.GOLDEN_BELL).x_m, EPSILON)
    assert_fields(pickup_by_kind(mid, KINDS.DISGUISE_MINE), { x_m = near(28.0), y_m = near(0) })
    assert.is_nil(mid.snakes[1].held_skill)
    sim:drain_events()
    step_to(sim, cast_tick + 19)
    local picked = sim:snapshot()
    assert.are.equal(SKILLS.GOLDEN_BELL, picked.snakes[1].held_skill)
    assert.is_nil(pickup_by_kind(picked, KINDS.GOLDEN_BELL))
    assert_fields(pickup_by_kind(picked, KINDS.DISGUISE_MINE), { x_m = near(22.0), y_m = near(0) })
    assert_fields(sim:drain_events()[1], { pickup_kind = KINDS.GOLDEN_BELL })
  end)

  it("满档体型巨大化直径 5 m：贴墙半径 2.5 m 与头身合半径 3 m 的实际碰撞/边界证明", function()
    local half_w = Config.ARENA.WIDTH_M / 2
    local wall_sim = make_giant30_sim(
      { { account_id = "acc-gw", x_m = 80, y_m = 0, heading_rad = 0 } }, { ["acc-gw"] = { SIZE = 30 } }
    )
    step_to(wall_sim, 7)
    cast_at(wall_sim, "acc-gw", 3, SKILLS.GIANTIZE, 8)
    step_to(wall_sim, 90)
    local at_90 = H.find_snake(wall_sim:snapshot(), "acc-gw")
    assert.is_true(at_90.buffs.protection_ticks == 1 and at_90.buffs.giantize_ticks > 0)
    assert.is_near(half_w - 2.5, at_90.x_m, EPSILON)
    assert.is_near(5.0, at_90.x_m - at_90.segments[1].x_m, EPSILON)
    wall_sim:drain_events()
    assert.are.equal(91, wall_sim:step())
    local wd = H.events_of_type(wall_sim:drain_events(), EVENTS.DEATH)[1]
    assert.are.equal(Protocol.DEATH_CAUSES.WALL, wd.cause)
    assert.is_true(wd.x_m >= half_w - 2.5 - EPSILON and wd.x_m <= half_w - 2.5 + BASE_STEP_M + EPSILON)

    local function run_body(dy, cast_giant)
      local sim = make_giant30_sim({
        { account_id = "acc-a", x_m = 0, y_m = 0, heading_rad = 0 },
        { account_id = "acc-b", x_m = 15, y_m = dy, heading_rad = 0 },
      }, { ["acc-a"] = { SIZE = 30 }, ["acc-b"] = { SNAKE_BODY = 20 } })
      step_to(sim, 90)
      sim:drain_events()
      if cast_giant then assert.is_true(H.submit_cast(sim, "acc-a", 3, SKILLS.GIANTIZE, 91)) end
      local min_d = math.huge
      for tick = 91, 115 do
        local pre = sim:snapshot()
        local a, b = H.find_snake(pre, "acc-a"), H.find_snake(pre, "acc-b")
        if a and b then
          for _, seg in ipairs(b.segments) do min_d = math.min(min_d, H.distance_between(a, seg)) end
        end
        assert.are.equal(tick, sim:step())
        for _, ev in ipairs(H.events_of_type(sim:drain_events(), EVENTS.DEATH)) do
          if ev.entity_id == a.entity_id then return { death = ev, min_seg = min_d, owner_id = b.entity_id } end
        end
      end
      return { death = nil, min_seg = min_d }
    end

    local inside, outside, ctrl = run_body(2.85, true), run_body(3.15, true), run_body(2.85, false)
    assert_fields(inside.death, { cause = Protocol.DEATH_CAUSES.SNAKE_BODY, killer_id = inside.owner_id })
    assert.is_true(inside.min_seg < 3.0 and inside.min_seg > 2.7)
    assert.is_true(outside.death == nil and outside.min_seg > 3.0 and outside.min_seg < 3.3)
    assert.is_true(ctrl.death == nil and ctrl.min_seg > 2.5 and ctrl.min_seg < 2.95)
  end)

  it("未持有、错配与未知技能释放均由服务端拒绝且不消耗", function()
    local sim = make_hero_sim({
      { roll = ROLLS.DISGUISE_MINE, x_m = NAT_INT * BASE_STEP_M + COLLISION_OFFSET_M, y_m = 0 },
    })
    cast_at(sim, "acc-1", 3, SKILLS.GOLDEN_BELL, 2)
    assert.are.same({}, sim:drain_events())
    assert.is_true(sim:snapshot().snakes[1].held_skill == nil and sim:snapshot().snakes[1].buffs.golden_bell_ticks == 0)
    step_to(sim, NAT_INT + 1)
    sim:drain_events()
    for _, c in ipairs({ { 4, SKILLS.GOLDEN_BELL, 8 }, { 6, "UnknownSkill", 10 } }) do
      cast_at(sim, "acc-1", c[1], c[2], c[3])
      assert.are.same({}, sim:drain_events())
      assert.are.equal(SKILLS.DISGUISE_MINE, sim:snapshot().snakes[1].held_skill)
      assert_fields(sim:snapshot().snakes[1].buffs, {
        golden_bell_ticks = 0, speed_boots_ticks = 0, giantize_ticks = 0, vacuum_ticks = 0,
      })
    end
  end)

  it("阵亡后释放技能被服务端拒绝且不产生事件", function()
    local sim = make_hero_sim(
      { { roll = ROLLS.GOLDEN_BELL, x_m = 88.0 + NAT_INT * BASE_STEP_M + COLLISION_OFFSET_M, y_m = 0 } }, nil, 88.0
    )
    local death_tick = SPAWN_TICK + H.SPAWN_PROTECTION_TICKS
    step_to(sim, death_tick)
    assert.are.same({}, sim:snapshot().snakes)
    sim:drain_events()
    cast_at(sim, "acc-1", 3, SKILLS.GOLDEN_BELL, death_tick + 1)
    assert.are.same({}, sim:snapshot().snakes)
    assert.are.same({}, sim:drain_events())
  end)
end)

describe("R3技能到期边界：Giantize 与 Vacuum 在 expires_tick 当拍停止生效", function()
  local function run_r3_expiry(spawns, skill, unit_def, on_before, on_after)
    local acc = spawns[1].account_id
    local sim = Core.Simulation.new({
      rng = H.build_rng(spawns, {}, { unit_default = unit_def }), npc_enabled = false,
    })
    local exp = 91 + assert(math.tointeger(Config.SKILLS[skill].DURATION_S * Config.TICK_RATE))
    H.with_gm_enabled(function()
      H.spawn_all(sim, spawns)
      for tick = 2, exp do
        if on_before ~= nil then on_before(sim, tick, exp) end
        if tick == 91 then
          assert.is_true(sim:submit_gm(acc, H.gm_message(tick, "r3-grant", "skill.grant", { skill = skill }), tick))
          assert.is_true(sim:submit(acc, H.cast_skill_message(tick * 10 + 2, "r3-cast", skill), tick))
        end
        assert.are.equal(tick, sim:step())
        on_after(tick, exp, sim)
        sim:drain_events()
      end
    end)
  end

  it("R3技能到期：Giantize 到期拍碰撞半径恢复基础值，无敌贴墙内缘同步放宽", function()
    local prev_x = 0
    run_r3_expiry(
      { { account_id = "acc-giant", x_m = 80.0, y_m = 0.0, heading_rad = 0 } }, SKILLS.GIANTIZE, 0.5,
      function(sim, tick)
        if tick == 50 then
          assert.is_true(sim:submit_gm("acc-giant", H.gm_message(tick, "r3-bell", "immortal.on", { value = 60 }), tick))
        end
      end,
      function(tick, exp, sim)
        if tick < exp - 1 then return end
        local s = assert(H.find_snake(sim:snapshot(), "acc-giant"))
        assert.is_true(s.buffs.golden_bell_ticks > 0)
        if tick == exp - 1 then
          assert.is_true(s.buffs.giantize_ticks == 1)
          assert.is_near(99.0, s.x_m, 1e-6)
          prev_x = s.x_m
        else
          assert.are.equal(0, s.buffs.giantize_ticks)
          assert.is_near(prev_x + BASE_STEP_M, s.x_m, 1e-6)
        end
      end
    )
  end)

  it("R3技能到期：Giantize 在 expires_tick 前一拍保持 2m 节距，到期拍恢复 1m 节距", function()
    run_r3_expiry(
      { { account_id = "acc-spacing", x_m = -20, y_m = -20, heading_rad = 0 } }, SKILLS.GIANTIZE, 0.0,
      function(sim, tick, exp) loop_steer(sim, { "acc-spacing" }, tick, exp - 30) end,
      function(tick, exp, sim)
        if tick < exp - 1 then return end
        local s = assert(H.find_snake(sim:snapshot(), "acc-spacing"))
        assert.is_near(0, s.heading_rad, EPSILON)
        assert.are.equal(tick == exp - 1 and 1 or 0, s.buffs.giantize_ticks)
        assert.is_near(tick == exp - 1 and 2.0 or 1.0, H.distance_between(s, s.segments[1]), 1e-6)
      end
    )
  end)

  local function run_vacuum_boundary(victim_offset_x, on_bound)
    local spawns = {
      { account_id = "acc-hero", x_m = -20, y_m = -20, heading_rad = 0 },
      { account_id = "acc-victim", x_m = -20 + victim_offset_x, y_m = -20, heading_rad = 0 },
    }
    run_r3_expiry(spawns, SKILLS.VACUUM, 0.0, function(sim, tick, exp)
      loop_steer(sim, { "acc-hero", "acc-victim" }, tick, exp - 51)
      if tick == exp - 2 then
        assert.is_true(sim:submit_gm("acc-victim", H.gm_message(tick, "r3-kill", "quick.kill"), tick))
      end
    end, function(tick, exp, sim)
      if tick < exp - 2 then return end
      local snap = sim:snapshot()
      local drops = H.drops_in_snapshot(snap)
      assert.is_true(#drops == 1 and drops[1].pickup_kind == KINDS.FOOD10)
      on_bound(tick, exp, assert(H.find_snake(snap, "acc-hero")), drops[1], snap)
    end)
  end

  it("R3技能到期：Vacuum 在 expires_tick 前一拍仍正常牵引掉落物", function()
    local px, py = 0, 0
    run_vacuum_boundary(8.0, function(tick, exp, hero, drop, snap)
      if tick == exp - 2 then
        assert.is_nil(H.find_snake(snap, "acc-victim"))
        assert.is_near(7.0, drop.x_m - hero.x_m, 1e-3)
        px, py = drop.x_m, drop.y_m
      elseif tick == exp - 1 then
        assert.is_true(hero.buffs.vacuum_ticks == 1 and H.distance_between(hero, drop) > 1.5)
        assert.is_near(1.0, H.distance_between(drop.x_m, drop.y_m, px, py), 1e-6)
      end
    end)
  end)

  it("R3技能到期：Vacuum 到期拍不牵引首次进入半径的未认领掉落物", function()
    local dx, dy = 0, 0
    run_vacuum_boundary(11.5, function(tick, exp, hero, drop)
      if tick == exp - 2 then
        assert.is_near(10.5, drop.x_m - hero.x_m, 1e-3)
        dx, dy = drop.x_m, drop.y_m
      else
        local is_pre = tick == exp - 1
        assert.are.equal(is_pre and 1 or 0, hero.buffs.vacuum_ticks)
        local dist = drop.x_m - hero.x_m
        if is_pre then
          assert.is_near(10.5 - BASE_STEP_M, dist, 1e-3)
          assert.is_true(dist > 10.0)
        else
          assert.is_true(dist < 10.0 and dist > 8.0)
        end
        assert_fields(drop, { x_m = near(dx), y_m = near(dy) })
      end
    end)
  end)
end)
