local Core = require("tests.support.player_core")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local H = require("tests.support.arena_test_helpers")

local Config, Formulas = Kernel.Config, Kernel.Formulas
local SKILLS, KINDS, EVENTS = Protocol.SKILLS, Protocol.PICKUP_KINDS, Protocol.EVENT_TYPES
local PLACED, DEATH_CAUSES = Protocol.PLACED_KINDS, Protocol.DEATH_CAUSES
local ROLLS, near, assert_fields = H.ROLLS, H.near, H.assert_fields

local SPAWN_TICK, NAT_INT, BASE_STEP_M = H.SPAWN_TICK, H.NATURAL_SPAWN_INTERVAL_TICKS, H.BASE_STEP_M
local PROTECTION, DURATION_TICKS, SCORE_DAMAGE, VICTIM_CD = H.SPAWN_PROTECTION_TICKS, 900, 10, 30
local MAX_ACTIVE, DROP_LIFETIME = 3, 1800
-- 30 Hz 下 0.25 s = 7.5 tick，炮台节拍以整数 8 / 7 tick 严格交替。
local LONG_CD, SHORT_CD = 8, 7
local INITIAL_SCORE, TWO_SEG_SCORE = Config.SCORE.INITIAL, Formulas.initialScore(1)
local CASTER65 = { account_id = "acc-caster", x_m = 65.0, y_m = 0, heading_rad = 0 }

local function step_to(sim, tick)
  assert.are.equal(tick, H.step_to(sim, tick))
end

local function cast_at(sim, acc, seq, skill, tick)
  sim:drain_events()
  assert.is_true(H.submit_cast(sim, acc, seq, skill, tick, acc .. ":cast:" .. tostring(tick)))
  step_to(sim, tick)
  return sim:snapshot(), sim:drain_events()
end

local function revive_at(sim, acc, seq, mode, tick)
  assert.is_true(sim:submit(acc, H.choose_revive_message(seq, acc .. ":revive", mode), tick))
  step_to(sim, tick)
  return sim:snapshot(acc)
end

local function steer_ticks(sim, acc, tx, ty, from_t, to_t, on_tick)
  for tick = from_t, to_t do
    if H.find_snake(sim:snapshot(), acc) ~= nil then
      H.steer_to(sim, acc, tx, ty, tick, tick * 10)
    end
    assert.are.equal(tick, sim:step())
    if on_tick(tick, sim:snapshot(), sim:drain_events()) == false then break end
  end
end

local function stage_turret(opts)
  opts = opts or {}
  local cast_tick = opts.cast_tick or 104
  local nat_tick = opts.natural_tick or (cast_tick - 2)
  local nat_idx = nat_tick / NAT_INT
  local caster = opts.caster or H.spawn_for_pickup_position("acc-caster", 0, 0, 0, nat_tick)
  local spawns, pickups = { caster }, {}
  for _, s in ipairs(opts.others or {}) do spawns[#spawns + 1] = s end
  for k, v in pairs(opts.pickups or {}) do pickups[k] = v end
  if pickups[nat_idx] == nil then
    local px, py = opts.pickup_x_m or 0, opts.pickup_y_m or 0
    if opts.caster ~= nil and opts.pickup_x_m == nil then px, py = H.position_at_tick(caster, nat_tick + 1) end
    pickups[nat_idx] = { roll = ROLLS.AUTO_TURRET, x_m = px, y_m = py }
  end
  local sim = Core.Simulation.new({ rng = H.build_rng(spawns, pickups) })
  for acc, ctx in pairs(opts.account_contexts or {}) do assert.is_true(sim:set_account_context(acc, ctx)) end
  H.spawn_all(sim, spawns, opts.permanent_levels)
  if opts.cast == false then return sim, cast_tick, nat_tick end
  step_to(sim, cast_tick - 1)
  assert.are.equal(SKILLS.AUTO_TURRET, H.find_snake(sim:snapshot(), "acc-caster").held_skill)
  sim:drain_events()
  assert.is_true(H.submit_cast(sim, "acc-caster", opts.cast_seq or 3, SKILLS.AUTO_TURRET, cast_tick))
  assert.are.equal(cast_tick, sim:step())
  return sim, cast_tick, nat_tick
end

local function assert_kill_evs(evs, idx, killer_id, victim_id)
  assert_fields(evs[idx], {
    event_type = EVENTS.DEATH, entity_id = victim_id, cause = DEATH_CAUSES.AUTO_TURRET, killer_id = killer_id,
  })
  assert_fields(evs[idx + 1], {
    event_type = EVENTS.KILL, killer_id = killer_id, victim_id = victim_id, cause = DEATH_CAUSES.AUTO_TURRET,
  })
  assert_fields(evs[idx + 2], {
    event_type = EVENTS.LEADERBOARD_DELTA, board = Protocol.LEADERBOARD_BOARDS.KILLS,
    account_id = "acc-caster", delta = 1,
  })
end

describe("server.arena 公开门面：AutoTurret 自动炮台", function()
  it("AutoTurret 释放在施放者脚下并同色，快照与协议可观察整数冷却", function()
    local sim, cast_tick = stage_turret()
    local snap = sim:snapshot()
    local caster, turret = H.find_snake(snap, "acc-caster"), snap.placed[1]
    assert.is_true(caster.held_skill == nil and math.type(turret.cooldown_ticks) == "integer")
    assert.is_true(turret.entity_id >= Protocol.LIMITS.MIN_ENTITY_ID and #H.drops_in_snapshot(snap) == 0)
    assert_fields(turret, {
      kind = PLACED.AUTO_TURRET, owner_id = caster.entity_id, color_index = caster.color_index,
      x_m = near(0), y_m = near(0), radius_m = Config.SKILLS.AutoTurret.ATTACK_RADIUS_M,
      remaining_ticks = DURATION_TICKS, activation_ticks = 0, cooldown_ticks = LONG_CD,
    })
    local evs = sim:drain_events()
    assert_fields(evs[1], {
      event_type = EVENTS.SKILL_CAST, tick = cast_tick, entity_id = caster.entity_id,
      skill = SKILLS.AUTO_TURRET, x_m = near(0), y_m = near(0), target_x_m = near(0), target_y_m = near(0),
      radius_m = Config.SKILLS.AutoTurret.ATTACK_RADIUS_M, duration_ticks = DURATION_TICKS,
    })
    assert.are.same(evs, H.round_trip_events(evs))
    assert_fields(H.round_trip_snapshot(snap, 1).placed[1], {
      kind = PLACED.AUTO_TURRET, entity_id = turret.entity_id,
      cooldown_ticks = turret.cooldown_ticks, remaining_ticks = turret.remaining_ticks, radius_m = turret.radius_m,
    })
  end)

  it("AutoTurret 剩余 900 tick 逐拍递减，到期移除并产出 skill_expire 事件", function()
    local sim, cast_tick = stage_turret({ cast_tick = NAT_INT + 2 })
    local turret_id = sim:snapshot().placed[1].entity_id
    assert_fields(sim:snapshot().placed[1], { remaining_ticks = DURATION_TICKS, cooldown_ticks = LONG_CD })
    step_to(sim, cast_tick + 1)
    assert_fields(sim:snapshot().placed[1], { remaining_ticks = DURATION_TICKS - 1, cooldown_ticks = SHORT_CD })
    step_to(sim, cast_tick + LONG_CD)
    assert_fields(sim:snapshot().placed[1], { remaining_ticks = DURATION_TICKS - LONG_CD, cooldown_ticks = SHORT_CD })
    step_to(sim, cast_tick + 899)
    assert.are.equal(1, sim:snapshot().placed[1].remaining_ticks)
    assert.are.same({}, H.events_of_type(sim:drain_events(), EVENTS.SKILL_EXPIRE))
    step_to(sim, cast_tick + DURATION_TICKS)
    assert.are.same({}, sim:snapshot().placed)
    local exp = H.events_of_type(sim:drain_events(), EVENTS.SKILL_EXPIRE)
    assert_fields(exp[1], {
      tick = cast_tick + DURATION_TICKS, entity_id = turret_id,
      skill = SKILLS.AUTO_TURRET, x_m = near(0), y_m = near(0),
    })
    assert.are.same(exp, H.round_trip_events(exp))
  end)

  for _, case in ipairs({
    {
      name = "优先锁定最近敌方 SnakeSegment 而非更近蛇头，命中扣 10 积分并生成带 30 tick 冷却的 Food10",
      others = { { "acc-head", -7.0, 0, 0 }, { "acc-seg", 1.0, 7.5, 0 } },
      victim = "acc-seg", untouched = "acc-head", hx = 0, hy = 7.5, check_next = true,
    },
    {
      name = "圈内无敌方蛇身节时回退锁定最近敌方 SnakeHead",
      others = { { "acc-head-only", -9.1, 2.0, 0 }, { "acc-far-head", 9.5, -2.5, math.pi } },
      victim = "acc-head-only", untouched = "acc-far-head", hx = -9.1, hy = 2.0, check_next = false,
    },
  }) do
    it(case.name, function()
      local others, perm = {}, {}
      for _, o in ipairs(case.others) do
        others[#others + 1] = H.spawn_for_position_at(o[1], o[2], o[3], o[4], 104)
        perm[o[1]] = { SNAKE_BODY = 1 }
      end
      local sim, cast_tick = stage_turret({ others = others, permanent_levels = perm })
      local snap = sim:snapshot()
      local v, o, turret = H.find_snake(snap, case.victim), H.find_snake(snap, case.untouched), snap.placed[1]
      assert.is_true(o.score == TWO_SEG_SCORE and #o.segments == 2 and v.score == INITIAL_SCORE and #v.segments == 1)
      local drops = H.drops_in_snapshot(snap)
      assert.are.equal("integer", math.type(drops[1].cooldown_ticks))
      assert_fields(drops[1], {
        pickup_kind = KINDS.FOOD10, x_m = near(case.hx), y_m = near(case.hy),
        cooldown_entity_id = v.entity_id, cooldown_ticks = VICTIM_CD, expires_in_ticks = DROP_LIFETIME,
      })
      local evs = sim:drain_events()
      assert.are.equal(3, #evs)
      assert_fields(evs[2], {
        event_type = EVENTS.SKILL_HIT, tick = cast_tick, entity_id = turret.entity_id, victim_id = v.entity_id,
        skill = SKILLS.AUTO_TURRET, x_m = near(case.hx), y_m = near(case.hy), score_delta = -SCORE_DAMAGE,
      })
      assert_fields(evs[3], {
        event_type = EVENTS.DROP, pickup_id = drops[1].entity_id, source_entity_id = v.entity_id,
      })
      assert.are.same(evs, H.round_trip_events(evs))
      if case.check_next then
        step_to(sim, cast_tick + 1)
        local ns = sim:snapshot()
        assert_fields(H.drops_in_snapshot(ns)[1], {
          cooldown_ticks = VICTIM_CD - 1, cooldown_entity_id = v.entity_id,
        })
        assert.are.equal(INITIAL_SCORE, H.find_snake(ns, case.victim).score)
        assert.is_not_nil(H.round_trip_snapshot(ns, 2))
      end
    end)
  end

  it("炮台在自身释放者处于半径内时也不攻击自身", function()
    local sim = stage_turret({
      others = { H.spawn_for_position_at("acc-enemy", 0, -6.0, math.pi / 2, 104) },
      permanent_levels = { ["acc-caster"] = { SNAKE_BODY = 1 }, ["acc-enemy"] = { SNAKE_BODY = 5 } },
    })
    local hits = H.events_of_type(sim:drain_events(), EVENTS.SKILL_HIT)
    for _ = 1, 24 do
      sim:step()
      for _, h in ipairs(H.events_of_type(sim:drain_events(), EVENTS.SKILL_HIT)) do hits[#hits + 1] = h end
    end
    local snap = sim:snapshot()
    local caster, enemy = H.find_snake(snap, "acc-caster"), H.find_snake(snap, "acc-enemy")
    assert.is_true(caster.score == TWO_SEG_SCORE and #caster.segments == 2 and #hits >= 3)
    for _, h in ipairs(hits) do assert.are.equal(enemy.entity_id, h.victim_id) end
    assert.are.equal(Formulas.initialScore(5) - #hits * SCORE_DAMAGE, enemy.score)
  end)

  it("按 0.25s 整数节拍交替 8/7 tick 连续攻击，并持续扣分与缩短蛇身", function()
    local sim, cast_tick = stage_turret({
      others = { H.spawn_for_position_at("acc-victim", 0, -6.0, math.pi / 2, 104) },
      permanent_levels = { ["acc-victim"] = { SNAKE_BODY = 10 } },
    })
    local exp_ticks, exp_cds, hit_ticks = { 104, 112, 119, 127, 134, 142, 149 }, { 8, 7, 8, 7, 8, 7, 8 }, {}
    local function collect(tick)
      local hits = H.events_of_type(sim:drain_events(), EVENTS.SKILL_HIT)
      if #hits > 0 then
        hit_ticks[#hit_ticks + 1] = tick
        assert_fields(hits[1], { skill = SKILLS.AUTO_TURRET, score_delta = -SCORE_DAMAGE })
        assert.are.equal(exp_cds[#hit_ticks], sim:snapshot().placed[1].cooldown_ticks)
      end
    end
    collect(cast_tick)
    for tick = cast_tick + 1, exp_ticks[#exp_ticks] do
      assert.are.equal(tick, sim:step())
      collect(tick)
    end
    assert.are.same(exp_ticks, hit_ticks)
    local snap = sim:snapshot()
    local victim, drops = H.find_snake(snap, "acc-victim"), H.drops_in_snapshot(snap)
    assert.is_true(victim.score == Formulas.initialScore(10) - 7 * SCORE_DAMAGE and #victim.segments == 4)
    assert.are.equal(7, #drops)
    for i = 1, 3 do assert.is_nil(drops[i].cooldown_entity_id) end
    for i, cd in ipairs({ VICTIM_CD - 22, VICTIM_CD - 15, VICTIM_CD - 7, VICTIM_CD }) do
      assert_fields(drops[i + 3], {
        pickup_kind = KINDS.FOOD10, cooldown_entity_id = victim.entity_id, cooldown_ticks = cd,
      })
    end
    assert.are.equal(DROP_LIFETIME, drops[7].expires_in_ticks)
  end)

  it("出生保护期间免疫扣分与掉落，保护结束后恢复命中", function()
    local cast_tick, unprot_tick = NAT_INT + 2, SPAWN_TICK + PROTECTION
    local sim = stage_turret({
      cast_tick = cast_tick,
      others = { H.spawn_for_position_at("acc-victim", 0, 3.0, -math.pi / 2, cast_tick) },
      permanent_levels = { ["acc-victim"] = { SNAKE_BODY = 1 } }, cast = false,
    })
    step_to(sim, NAT_INT + 1)
    H.steer_to(sim, "acc-victim", 0, 0, cast_tick, cast_tick * 10)
    local _, cast_evs = cast_at(sim, "acc-caster", 3, SKILLS.AUTO_TURRET, cast_tick)
    assert.are.equal(EVENTS.SKILL_CAST, cast_evs[1].event_type)

    local hits, drop_evs = {}, {}
    steer_ticks(sim, "acc-victim", 0, 0, cast_tick + 1, unprot_tick, function(tick, snap, evs)
      for _, h in ipairs(H.events_of_type(evs, EVENTS.SKILL_HIT)) do hits[#hits + 1] = h end
      for _, d in ipairs(H.events_of_type(evs, EVENTS.DROP)) do drop_evs[#drop_evs + 1] = d end
      local v = H.find_snake(snap, "acc-victim")
      if tick < unprot_tick then
        assert.is_true(v.buffs.protection_ticks > 0 and v.score == TWO_SEG_SCORE and #hits + #drop_evs == 0)
      else
        assert.are.equal(0, v.buffs.protection_ticks)
      end
    end)
    local v = H.find_snake(sim:snapshot(), "acc-victim")
    assert.is_true(v.score == INITIAL_SCORE and #v.segments == 1 and #drop_evs == 1)
    assert_fields(hits[1], { tick = unprot_tick, victim_id = v.entity_id })
    assert.are.equal(KINDS.FOOD10, H.drops_in_snapshot(sim:snapshot())[1].pickup_kind)
  end)

  it("金钟罩期间免疫 AutoTurret 扣分与掉落且节拍继续推进", function()
    local cast_tick, bell_tick = 104, 96
    local victim = H.spawn_for_position_at("acc-victim", 0, -3.0, math.pi / 2, cast_tick)
    local bx, by = H.position_at_tick(victim, bell_tick + 1)
    local sim = stage_turret({
      cast_tick = cast_tick, others = { victim },
      pickups = { [bell_tick / NAT_INT] = { roll = ROLLS.GOLDEN_BELL, x_m = bx, y_m = by } },
      permanent_levels = { ["acc-victim"] = { SNAKE_BODY = 1 } }, cast = false,
    })
    step_to(sim, bell_tick + 1)
    cast_at(sim, "acc-victim", 3, SKILLS.GOLDEN_BELL, bell_tick + 2)
    step_to(sim, cast_tick - 1)
    local s104, e104 = cast_at(sim, "acc-caster", 4, SKILLS.AUTO_TURRET, cast_tick)
    assert.is_true(e104[1].event_type == EVENTS.SKILL_CAST and s104.placed[1].cooldown_ticks == 8)

    local cycle = { 7, 6, 5, 4, 3, 2, 1, 7, 6, 5, 4, 3, 2, 1, 8 }
    steer_ticks(sim, "acc-victim", 0, 0, cast_tick + 1, cast_tick + 15, function(tick, snap, evs)
      local v, t = H.find_snake(snap, "acc-victim"), snap.placed[1]
      assert.is_true(v.buffs.golden_bell_ticks > 0 and H.distance_between(v, t) < 10.0 and v.score == TWO_SEG_SCORE)
      assert.is_true(t.cooldown_ticks == cycle[tick - cast_tick] and #H.events_of_type(evs, EVENTS.SKILL_HIT) == 0)
    end)
    assert.are.same({}, H.drops_in_snapshot(sim:snapshot()))

    local bell_expire, hit_after = bell_tick + 302, nil
    steer_ticks(sim, "acc-victim", 0, 0, cast_tick + 16, bell_expire + 10, function(tick, _, evs)
      local hits = H.events_of_type(evs, EVENTS.SKILL_HIT)
      if tick < bell_expire then
        assert.are.equal(0, #hits)
      elseif #hits > 0 then
        hit_after = hits[1]
        return false
      end
    end)
    local v_post = H.find_snake(sim:snapshot(), "acc-victim")
    assert.is_true(hit_after ~= nil and v_post.buffs.golden_bell_ticks == 0 and v_post.score == INITIAL_SCORE)
  end)

  it("命中扣至积分小于 10 立即死亡，走统一死亡、击杀归属与掉落结算", function()
    local sim = stage_turret({
      others = { H.spawn_for_position_at("acc-victim", -8.0, 3.0, 0, 104) }, cast = false,
    })
    step_to(sim, 103)
    local v_pre = H.find_snake(sim:snapshot(), "acc-victim")
    local snap, evs = cast_at(sim, "acc-caster", 3, SKILLS.AUTO_TURRET, 104)
    local caster, turret = H.find_snake(snap, "acc-caster"), snap.placed[1]
    assert.is_true(H.find_snake(snap, "acc-victim") == nil and sim:snapshot("acc-caster").local_player.revive == nil)
    assert.is_not_nil(sim:snapshot("acc-victim").local_player.revive)

    local drops = H.drops_in_snapshot(snap)
    local hit_drop = drops[1].cooldown_entity_id ~= nil and drops[1] or drops[2]
    local death_drop = hit_drop == drops[1] and drops[2] or drops[1]
    assert_fields(hit_drop, {
      pickup_kind = KINDS.FOOD10, x_m = near(-9.0), y_m = near(3.0),
      cooldown_entity_id = v_pre.entity_id, cooldown_ticks = VICTIM_CD,
    })
    assert_fields(death_drop, {
      pickup_kind = KINDS.FOOD10, x_m = near(-8.0), y_m = near(3.0), cooldown_entity_id = H.NIL,
    })
    assert.are.equal(7, #evs)
    assert_fields(evs[2], { event_type = EVENTS.SKILL_HIT, entity_id = turret.entity_id, victim_id = v_pre.entity_id })
    assert_fields(evs[3], { event_type = EVENTS.DROP, pickup_id = hit_drop.entity_id })
    assert_kill_evs(evs, 4, caster.entity_id, v_pre.entity_id)
    assert_fields(evs[4], { x_m = near(-8.0), y_m = near(3.0) })
    assert_fields(evs[7], { event_type = EVENTS.DROP, pickup_id = death_drop.entity_id })
    assert.are.same(evs, H.round_trip_events(evs))
  end)

  it("单人同时最多 3 座 AutoTurret，第 4 座替换最早一座且不产出到期事件", function()
    local caster, pickups, ids = { account_id = "acc-caster", x_m = -10, y_m = 0, heading_rad = 0 }, {}, {}
    for i = 1, 4 do
      local px, py = H.position_at_tick(caster, NAT_INT * i + 1)
      pickups[i] = { roll = ROLLS.AUTO_TURRET, x_m = px, y_m = py }
    end
    local sim = Core.Simulation.new({ rng = H.build_rng({ caster }, pickups) })
    H.spawn_all(sim, { caster })
    for i = 1, 4 do
      local ct = NAT_INT * i + 2
      step_to(sim, ct - 1)
      local snap, evs = cast_at(sim, "acc-caster", 10 + i, SKILLS.AUTO_TURRET, ct)
      assert.is_true(#evs == 1 and evs[1].event_type == EVENTS.SKILL_CAST and #snap.placed == math.min(i, MAX_ACTIVE))
      ids[i] = snap.placed[#snap.placed].entity_id
    end
    local p = sim:snapshot().placed
    assert.are.same({ ids[2], ids[3], ids[4] }, { p[1].entity_id, p[2].entity_id, p[3].entity_id })
  end)

  it("释放者阵亡后炮台留场至到期，期间命中致死仍归属原释放者", function()
    local sim, cast_tick = stage_turret({
      cast_tick = 104, natural_tick = NAT_INT * 2, caster = CASTER65,
      others = { H.spawn_for_position_at("acc-victim", 88.5, 2.0, 0, 104) }, cast = false,
    })
    step_to(sim, NAT_INT * 2 + 1)
    local c_pre, v_pre = H.find_snake(sim:snapshot(), "acc-caster"), H.find_snake(sim:snapshot(), "acc-victim")
    step_to(sim, cast_tick - 1)
    local turret_id = cast_at(sim, "acc-caster", 3, SKILLS.AUTO_TURRET, cast_tick).placed[1].entity_id

    step_to(sim, cast_tick + 1)
    assert.is_nil(H.find_snake(sim:snapshot(), "acc-caster"))
    assert_fields(sim:snapshot().placed[1], {
      entity_id = turret_id, owner_id = c_pre.entity_id,
      remaining_ticks = DURATION_TICKS - 1, cooldown_ticks = SHORT_CD,
    })
    assert_fields(sim:drain_events()[1], { event_type = EVENTS.DEATH, cause = DEATH_CAUSES.WALL })

    step_to(sim, cast_tick + LONG_CD)
    assert.is_nil(H.find_snake(sim:snapshot(), "acc-victim"))
    local evs = sim:drain_events()
    assert.are.equal(6, #evs)
    assert_fields(evs[1], { event_type = EVENTS.SKILL_HIT, entity_id = turret_id, victim_id = v_pre.entity_id })
    assert_kill_evs(evs, 3, c_pre.entity_id, v_pre.entity_id)
    assert.are.same(evs, H.round_trip_events(evs))

    step_to(sim, cast_tick + 899)
    assert.are.equal(1, sim:snapshot().placed[1].remaining_ticks)
    sim:drain_events()
    step_to(sim, cast_tick + DURATION_TICKS)
    assert.are.same({}, sim:snapshot().placed)
    assert_fields(H.events_of_type(sim:drain_events(), EVENTS.SKILL_EXPIRE)[1], {
      entity_id = turret_id, tick = cast_tick + DURATION_TICKS,
    })
  end)

  it("释放者存活或阵亡复活后离开房间均立即清理其 AutoTurret 且不产生掉落", function()
    local function assert_leave_clears(sim)
      sim:drain_events()
      assert.is_true(sim:leave("acc-caster"))
      assert.is_true(#sim:snapshot().snakes == 0 and #sim:snapshot().placed == 0)
      assert.are.same({}, H.events_of_type(sim:drain_events(), EVENTS.DROP))
    end
    assert_leave_clears(stage_turret({ cast_tick = NAT_INT + 2 }))

    local sim2, cast_tick = stage_turret({
      cast_tick = 104, natural_tick = NAT_INT * 2, caster = CASTER65,
      account_contexts = { ["acc-caster"] = { paradise_coins = Config.REVIVE.PARADISE_COIN_REVIVE_PRICE } },
    })
    local old_id = sim2:snapshot().placed[1].owner_id
    step_to(sim2, cast_tick + 1)
    revive_at(sim2, "acc-caster", 4, Protocol.REVIVE_MODES.PARADISE_COIN, cast_tick + 2)
    local revived = H.find_snake(sim2:snapshot(), "acc-caster")
    assert.is_true(revived ~= nil and old_id ~= revived.entity_id and sim2:snapshot().placed[1].owner_id == old_id)
    assert_leave_clears(sim2)
  end)

  it("受击 Food10 对受害者保持 30 tick 冷却：冷却期贴近不可拾、其他蛇可拾、到期后受害者可拾", function()
    local sim_a, cast_tick = stage_turret({
      others = { H.spawn_for_position_at("acc-victim", -8.5, 0, 0, 104) },
      permanent_levels = { ["acc-victim"] = { SNAKE_BODY = 1 } }, cast_seq = 4,
    })
    local victim, drop = H.find_snake(sim_a:snapshot(), "acc-victim"), H.drops_in_snapshot(sim_a:snapshot())[1]
    assert_fields(drop, { cooldown_entity_id = victim.entity_id, cooldown_ticks = VICTIM_CD })
    local dx, dy, blocked, picked_tick = drop.x_m, drop.y_m, 0, nil
    assert.is_true(sim_a:leave("acc-caster"))
    sim_a:drain_events()

    steer_ticks(sim_a, "acc-victim", dx, dy, cast_tick + 1, cast_tick + VICTIM_CD - 1, function(tick, snap)
      local v_now, d_now = H.find_snake(snap, "acc-victim"), H.drops_in_snapshot(snap)[1]
      assert.is_not_nil(d_now)
      assert.is_true(d_now.cooldown_ticks == cast_tick + VICTIM_CD - tick and v_now.score == INITIAL_SCORE)
      if H.distance_between(v_now, d_now) < 0.5 then blocked = blocked + 1 end
    end)
    assert.is_true(blocked > 0)

    steer_ticks(sim_a, "acc-victim", dx, dy, cast_tick + VICTIM_CD, cast_tick + VICTIM_CD + 45, function(tick, _, evs)
      local picks = H.events_of_type(evs, EVENTS.PICKUP)
      if #picks > 0 then
        picked_tick = tick
        assert_fields(picks[1], { entity_id = victim.entity_id, pickup_kind = KINDS.FOOD10 })
        return false
      end
    end)
    assert.is_true(picked_tick ~= nil and picked_tick >= cast_tick + VICTIM_CD)
    assert.is_true(H.find_snake(sim_a:snapshot(), "acc-victim").score == TWO_SEG_SCORE)
    assert.are.same({}, H.drops_in_snapshot(sim_a:snapshot()))

    -- 场景 B：冷却期内其他蛇可立即拾取该 Food10。
    local looter = H.spawn_for_position_at("acc-looter", -9.5, -0.45 - BASE_STEP_M, math.pi / 2, 104)
    local bx, by = H.position_at_tick(looter, 97)
    local sim_b = stage_turret({
      others = { H.spawn_for_position_at("acc-victim", -8.5, 0, 0, 104), looter },
      pickups = { [96 / NAT_INT] = { roll = ROLLS.GOLDEN_BELL, x_m = bx, y_m = by } },
      permanent_levels = { ["acc-victim"] = { SNAKE_BODY = 1 } }, cast = false,
    })
    step_to(sim_b, 97)
    cast_at(sim_b, "acc-looter", 3, SKILLS.GOLDEN_BELL, 98)
    step_to(sim_b, 103)
    cast_at(sim_b, "acc-caster", 4, SKILLS.AUTO_TURRET, 104)
    assert.are.equal(105, sim_b:step())
    local after = sim_b:snapshot()
    local looter_post = H.find_snake(after, "acc-looter")
    assert.is_true(H.find_snake(after, "acc-victim").score == INITIAL_SCORE and looter_post.score == TWO_SEG_SCORE)
    assert.are.same({}, H.drops_in_snapshot(after))
    assert_fields(sim_b:drain_events()[1], {
      event_type = EVENTS.PICKUP, entity_id = looter_post.entity_id,
      pickup_kind = KINDS.FOOD10, score_delta = Config.FOOD.Food10.SCORE,
    })
  end)
end)

describe("R1保级：技能扣减致死后的保级复活积分真源", function()
  it("R1保级：炮台扣掉最后一节致死后保级复活恢复攻击前积分与蛇身", function()
    local price = Config.REVIVE.KEEP_REVIVE_PRICE_GOLD_BEANS
    local sim, cast_tick = stage_turret({
      others = { H.spawn_for_position_at("acc-victim", -8.0, 3.0, 0, 104) },
      account_contexts = { ["acc-victim"] = { gold_beans = price } },
    })
    assert.is_nil(H.find_snake(sim:snapshot(), "acc-victim"))
    local snap = revive_at(sim, "acc-victim", 4, Protocol.REVIVE_MODES.KEEP_REVIVE, cast_tick + 1)
    local revived = H.find_snake(snap, "acc-victim")
    assert.is_true(snap.local_player.revive == nil and revived.score == INITIAL_SCORE)
    assert.is_true(#revived.segments == INITIAL_SCORE / 10 and revived.buffs.protection_ticks > 0)
    assert.are.equal(price, snap.local_player.gold_beans)
  end)
end)
