-- R6 阶段边界与生命周期行为：炮台压缩不漏开火、伪装地雷阶段④炸死后蛇身同拍立即失效。
local Core = require("server.arena.api")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local FakeRng = require("tests.support.fake_rng")
local H = require("tests.support.arena_test_helpers")

local Config, DevConfig, EV, dist = Kernel.Config, Kernel.DevConfig, Protocol.EVENT_TYPES, H.distance_between
local FIXED_SEED, MINE_TICK_TARGET = 20261220, 116
local MINE_Q_X0 = -40 + (MINE_TICK_TARGET - 1) * H.BASE_STEP_M + 0.25 + Config.SKILLS.DisguiseMine.PLACE_BEHIND_M

-- 固化 C 航向末段 25 拍（tick 92..116）；前 90 拍为匀速直线逼近段（精度 < 3e-13）。
local MINE_C_TAIL = {
  0.87435688667779954, 0.48528345811402401, 0.75435398658659358, 0.65646786891737008,
  0.60833146444809749, 0.79368307866706667, 0.53684254133810583, 0.84368245555401011,
  0.70052268962922037, 0.71363012920885216, 0.83358663490272278, 0.55238874183997888,
  0.93021884423850987, 0.36700531579742957, 0.98471351790381589, 0.17418176614528627,
  0.9994095904566529, -0.034357975831897689, 0.97042666820724477, -0.24139610939736789,
  0.89903144393338186, -0.43788407463512363, 0.89903144393338186, -0.43788407463512363,
  0.78834423152812783, -0.6152344046104099, 0.81443005031767579, -0.58026174536974962,
  0.91727600028043588, -0.39825210521669024, 0.98003258745234423, -0.1988369370400358,
  0.99999985320154006, 0.00054184582524746195, 0.99137399075889177, 0.13106338331810602,
  0.99137399075889177, 0.13106338331810602, 0.94246048086074441, 0.33431757658809136,
  0.85235692552184017, 0.52296048752745772, 0.75435398658659358, 0.65646786891737008,
  0.60833146444809749, 0.79368307866706667, 0.43002197154167437, 0.90281842249225919,
  0.23291845500452174, 0.97249626905109854,
}

local function mine_c_dir(step_idx)
  if step_idx == 1 then
    return 30.833333333333336, 10
  elseif step_idx <= 90 then
    local k = step_idx - 2
    return 30.507284133088731 - 0.31696297903773285 * k, 9.9306961030607468 - 0.10317742500488514 * k
  end
  local i = (step_idx - 90) * 2
  return MINE_C_TAIL[i - 1], MINE_C_TAIL[i]
end

local function min_snake_dist(snap, x, y, skip_id)
  local best = math.huge
  for _, s in ipairs(snap.snakes) do
    if s.entity_id ~= skip_id then
      best = math.min(best, dist(s.x_m, s.y_m, x, y))
      for _, seg in ipairs(s.segments) do best = math.min(best, dist(seg.x_m, seg.y_m, x, y)) end
    end
  end
  return best
end

local function find_safe_near(snap, cx, cy, r_min, r_max, extra_ok)
  for r = r_min, r_max, 0.25 do
    for deg = 0, 359, 5 do
      local rad = math.rad(deg)
      local x, y = cx + math.cos(rad) * r, cy + math.sin(rad) * r
      if math.abs(x) < 88 and math.abs(y) < 88 and min_snake_dist(snap, x, y) >= 6.0
        and (extra_ok == nil or extra_ok(x, y))
      then
        return x, y
      end
    end
  end
  return nil, nil
end

local function run_turret_compaction_case()
  local rng = FakeRng.scripted({ float_default = 0.5, int_default = 1, clamp_int = true })
  local drv = H.new_driver(Core.Simulation.new({ seed = FIXED_SEED, rng = rng, npc_enabled = true }), rng)
  local tk = Protocol.PLACED_KINDS.AUTO_TURRET
  drv:spawn("solo", 1, 1)
  drv:push_spawn(-80, -80, 0)
  assert.are.equal(1, drv:step())
  drv.sim:drain_events()
  local feed_ids = {}
  for _, s in ipairs(drv.sim:snapshot().snakes) do
    if s.kind == Protocol.ENTITY_KINDS.NPC then feed_ids[#feed_ids + 1] = s.entity_id end
  end

  local cast_t, vid, pv_id, t1_id, t2_id, i_pv, i_t2 = nil, nil, nil, nil, nil, nil, nil
  local violations, ready_checks, died_t, died_by_t, pv_kept = {}, 0, nil, false, false
  for tick = 2, 220 do
    local before = drv.sim:snapshot()
    if tick % 6 == 0 and tick <= 60 then
      local s = H.find_snake_by_id(before, feed_ids[tick // 6])
      if s ~= nil then drv:push_natural(s.x_m, s.y_m, H.ROLLS.AUTO_TURRET) end
    end
    if tick == 61 then
      for i = 1, 49 do drv:spawn("extra-" .. i, (i % 12) + 1, tick) end
    elseif tick == 63 then
      local owned, cands = {}, {}
      for _, p in ipairs(before.placed) do
        if p.kind == tk then owned[p.owner_id] = p.entity_id end
      end
      for _, s in ipairs(before.snakes) do
        if s.kind == Protocol.ENTITY_KINDS.NPC and s.leaving and owned[s.entity_id] then cands[#cands + 1] = s end
      end
      table.sort(cands, function(a, b)
        if a.score ~= b.score then return a.score < b.score end
        return a.entity_id < b.entity_id
      end)
      local v = assert(cands[1])
      vid, pv_id = v.entity_id, owned[v.entity_id]
      local xa, ya = find_safe_near(before, v.x_m, v.y_m, 6, 7, function(x, y)
        return min_snake_dist(before, x, y, vid) >= 9.0
      end)
      local xb, yb = find_safe_near(before, 70, 70, 0, 30)
      drv:push_spawn(assert(xa), ya, 0)
      drv:push_spawn(assert(xb), yb, 0)
      drv:spawn("turret-a", 2, tick)
      drv:spawn("turret-b", 3, tick)
      cast_t = tick
    elseif cast_t ~= nil and tick == cast_t + 1 then
      for _, acc in ipairs({ "turret-a", "turret-b" }) do
        drv:gm(acc, "skill.grant", { skill = Protocol.SKILLS.AUTO_TURRET }, tick)
        drv:cast(acc, Protocol.SKILLS.AUTO_TURRET, tick)
      end
    end

    assert.are.equal(tick, drv:step())
    local after, events = drv.sim:snapshot(), drv.sim:drain_events()
    if cast_t ~= nil and tick == cast_t + 1 then
      local sa, sb = H.find_snake(after, "turret-a"), H.find_snake(after, "turret-b")
      for idx, p in ipairs(after.placed) do
        if p.kind == tk and sa ~= nil and p.owner_id == sa.entity_id then t1_id = p.entity_id end
        if p.kind == tk and sb ~= nil and p.owner_id == sb.entity_id then t2_id, i_t2 = p.entity_id, idx end
      end
      for idx, p in ipairs(before.placed) do
        if p.entity_id == pv_id then i_pv = idx end
      end
    elseif cast_t ~= nil and tick > cast_t + 1 then
      for _, p in ipairs(before.placed) do
        if p.kind == tk and (p.cooldown_ticks or 0) <= 1 and p.remaining_ticks > 1 then
          local ap = H.find_placed(after, p.entity_id)
          if ap ~= nil then
            ready_checks = ready_checks + 1
            if (ap.cooldown_ticks or 0) < 2 then violations[#violations + 1] = { tick = tick, id = p.entity_id } end
          end
        end
      end
    end
    if vid ~= nil and died_t == nil then
      for _, e in ipairs(events) do
        if e.event_type == EV.DEATH and e.entity_id == vid then
          died_t, died_by_t = tick, e.cause == Protocol.DEATH_CAUSES.AUTO_TURRET
          pv_kept = H.find_placed(after, pv_id) ~= nil and H.find_placed(after, t2_id) ~= nil
        end
      end
    end
    if died_t ~= nil and tick >= died_t + 2 then break end
  end

  return {
    t1_id = t1_id, t2_id = t2_id, i_pv = i_pv, i_t2 = i_t2, victim_died_tick = died_t,
    victim_died_by_turret = died_by_t, pv_kept_on_death_tick = pv_kept,
    violations = violations, ready_checks = ready_checks,
  }
end

local function run_mine_same_tick_case(with_mine)
  local rng = FakeRng.scripted({ float_default = 0.5, int_default = 1, clamp_int = true })
  local drv = H.new_driver(Core.Simulation.new({ seed = FIXED_SEED, rng = rng, npc_enabled = false }), rng)
  for _, sp in ipairs({ { -40, 0 }, { -38, -12 }, { MINE_Q_X0, 0 } }) do drv:push_spawn(sp[1], sp[2], 0) end
  assert.is_true(drv.sim:set_account_context("acc-m", { permanent_levels = { SNAKE_BODY = 5 } }))
  for _, acc in ipairs({ "acc-m", "acc-c", "acc-q" }) do drv:spawn(acc, 1, 1) end
  assert.are.equal(1, drv:step())
  drv.sim:drain_events()
  local s1 = drv.sim:snapshot()
  local m_id, c_id, q_id = H.find_snake(s1, "acc-m").entity_id, H.find_snake(s1, "acc-c").entity_id,
    H.find_snake(s1, "acc-q").entity_id
  drv:gm("acc-q", "skill.grant", { skill = Protocol.SKILLS.DISGUISE_MINE }, 2)

  local res = { m_id = m_id, c_id = c_id, q_id = q_id, m_kill_deltas = 0, q_kill_deltas = 0 }
  for t = 2, MINE_TICK_TARGET do
    if t == 2 and with_mine then drv:cast("acc-q", Protocol.SKILLS.DISGUISE_MINE, t) end
    drv:dir("acc-m", 1, 0, t)
    drv:dir("acc-q", 1, 0, t)
    if H.find_snake(drv.sim:snapshot(), "acc-c") ~= nil then
      local dx, dy = mine_c_dir(t - 1)
      drv:send("acc-c", Protocol.MESSAGE_TYPES.DIRECTION_INPUT, { direction_x = dx, direction_y = dy }, t)
    end
    assert.are.equal(t, drv:step())
    local after, events = drv.sim:snapshot(), drv.sim:drain_events()
    for _, e in ipairs(events) do
      if e.event_type == EV.DEATH then
        local rec = { tick = e.tick, cause = e.cause, killer_id = e.killer_id }
        if e.entity_id == c_id then res.c_death = rec end
        if e.entity_id == m_id then res.m_death = rec end
      elseif e.event_type == EV.LEADERBOARD_DELTA and e.board == Protocol.LEADERBOARD_BOARDS.KILLS then
        if e.account_id == "acc-m" then res.m_kill_deltas = res.m_kill_deltas + e.delta end
        if e.account_id == "acc-q" then res.q_kill_deltas = res.q_kill_deltas + e.delta end
      end
    end
    if t == MINE_TICK_TARGET - 1 then
      local m, c = assert(H.find_snake(after, "acc-m")), assert(H.find_snake(after, "acc-c"))
      local b = c.buffs
      res.m_prev_x, res.m_prev_y, res.c_prev_x, res.c_prev_y = m.x_m, m.y_m, c.x_m, c.y_m
      res.c_buffs_clean = b.speed_boots_ticks == 0 and b.giantize_ticks == 0
        and b.mud_slowed == false and b.protection_ticks == 0
      res.c_min_body_dist = min_snake_dist(after, c.x_m, c.y_m, c_id)
      for _, p in ipairs(after.placed) do
        if p.kind == Protocol.PLACED_KINDS.DISGUISE_MINE then res.c_mine_dist = dist(c, p) end
      end
    elseif t == MINE_TICK_TARGET then
      res.m_alive_end, res.c_alive_end, res.q_alive_end = H.find_snake(after, "acc-m") ~= nil,
        H.find_snake(after, "acc-c") ~= nil, H.find_snake(after, "acc-q") ~= nil
    end
  end
  return res
end

describe("R6阶段边界与生命周期行为", function()
  local original_flag

  before_each(function()
    original_flag = DevConfig.GM_ENABLED
    DevConfig.GM_ENABLED = true
  end)

  after_each(function()
    DevConfig.GM_ENABLED = original_flag
  end)

  it("AutoTurret 击杀待退场属主后其炮台留场且后续已就绪炮台不漏开火", function()
    local r = run_turret_compaction_case()
    assert.is_true(r.t1_id ~= nil and r.t2_id ~= nil and r.i_pv ~= nil and r.i_t2 ~= nil and r.i_pv < r.i_t2)
    H.assert_fields(r, {
      victim_died_tick = 94, victim_died_by_turret = true, pv_kept_on_death_tick = true, violations = {},
    }, "R6 炮台压缩不变量")
    assert.is_true(r.ready_checks >= 20)
  end)

  it("伪装地雷阶段④炸死蛇后其蛇身立即失效，同拍不再撞死他人或记击杀", function()
    local ctrl = run_mine_same_tick_case(false)
    assert.is_true(ctrl.c_min_body_dist > 1.0 and ctrl.c_min_body_dist < 1.5)
    H.assert_fields(ctrl, {
      c_buffs_clean = true, m_alive_end = true, c_alive_end = false, m_kill_deltas = 1,
      c_death = { tick = MINE_TICK_TARGET, cause = Protocol.DEATH_CAUSES.SNAKE_BODY, killer_id = ctrl.m_id },
    }, "无雷对照组")
    local treated = run_mine_same_tick_case(true)
    H.assert_fields(treated, {
      c_buffs_clean = true, m_prev_x = H.near(ctrl.m_prev_x), m_prev_y = H.near(ctrl.m_prev_y),
      c_prev_x = H.near(ctrl.c_prev_x), c_prev_y = H.near(ctrl.c_prev_y),
      c_min_body_dist = H.near(ctrl.c_min_body_dist), m_alive_end = false, c_alive_end = true,
      q_alive_end = true, m_kill_deltas = 0, q_kill_deltas = 1, c_death = H.NIL,
      m_death = { tick = MINE_TICK_TARGET, cause = Protocol.DEATH_CAUSES.DISGUISE_MINE, killer_id = treated.q_id },
    }, "有雷处理组")
    assert.is_true(treated.c_min_body_dist > 1.0 and treated.c_mine_dist ~= nil
      and treated.c_mine_dist > Config.SNAKE.BASE_COLLISION_RADIUS_M + 0.5)
  end)
end)
