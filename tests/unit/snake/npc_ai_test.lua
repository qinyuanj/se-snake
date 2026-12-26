-- server.arena 公开门面：NPC AI 四面边界回场、漫游、目标选择、拾取即用与攻击技能几何边界。
local Core = require("server.arena.api")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local FakeRng = require("tests.support.fake_rng")
local H = require("tests.support.arena_test_helpers")

local Config, EV, SK = Kernel.Config, Protocol.EVENT_TYPES, Protocol.SKILLS
local TICK_RATE, FIXED_SEED, BASE_STEP_M = Config.TICK_RATE, 20261220, H.BASE_STEP_M
local HALF_W, HALF_H, FOOD1_ROLL = Config.ARENA.WIDTH_M / 2, Config.ARENA.HEIGHT_M / 2, H.FOOD1_ROLL
local SAFE_MIN_X, SAFE_MAX_X = -HALF_W + Config.SPAWN.BOUNDARY_MARGIN_M, HALF_W - Config.SPAWN.BOUNDARY_MARGIN_M
local SAFE_MIN_Y, SAFE_MAX_Y = -HALF_H + Config.SPAWN.BOUNDARY_MARGIN_M, HALF_H - Config.SPAWN.BOUNDARY_MARGIN_M
local dist, find_p = H.distance_between, H.find_pickup

local function aim_err(s, tx, ty)
  return math.abs(H.normalize_angle(math.atan(ty - s.y_m, tx - s.x_m) - s.heading_rad))
end

local function snk(sim, id)
  return assert(H.find_snake_by_id(sim:snapshot(), id))
end

local function psnk(sim, acc)
  return snk(sim, assert(sim:snapshot(acc).local_player).entity_id)
end

local function step_evs(sim, tick)
  assert.are.equal(tick, sim:step())
  return sim:drain_events()
end

local function goto_tick(sim, tick)
  H.step_to(sim, tick)
  sim:drain_events()
end

local function find_match(list, pat)
  for _, row in ipairs(list) do
    local ok = true
    for k, v in pairs(pat) do
      if row[k] ~= v then
        ok = false
        break
      end
    end
    if ok then return row end
  end
  return nil
end

local function is_decision_tick(tick)
  local cur, phase = 1, 0
  while cur < tick do cur, phase = cur + (phase == 0 and 8 or 7), (phase + 1) % 2 end
  return cur == tick
end

local function spawn_player_at(sim, rng, acc, tick, x_m, y_m, heading_rad)
  rng:push_float(H.unit_for_heading(math.atan(math.sin(heading_rad), math.cos(heading_rad))))
  rng:push_float(H.unit_for_spawn_x(x_m))
  rng:push_float(H.unit_for_spawn_y(y_m))
  assert.is_true(sim:submit(acc, H.enter_message(1, acc .. ":enter"), tick))
  assert.is_true(sim:submit(acc, H.select_color_message(2, acc .. ":color", 1), tick))
end

local function spawn_nat(sim, rng, roll, x_m, y_m, tick)
  rng:push_int(roll)
  rng:push_float(H.unit_for_natural_x(x_m))
  rng:push_float(H.unit_for_natural_y(y_m))
  assert.are.equal(tick, sim:step())
  for _, p in ipairs(sim:snapshot().pickups) do
    if math.abs(p.x_m - x_m) < 1e-6 and math.abs(p.y_m - y_m) < 1e-6 then return p end
  end
  assert(false, "未在目标坐标找到自然刷新物")
end

local function spawn_rel(sim, rng, id, roll, d, ang_off, tick)
  local s = snk(sim, id)
  local a = s.heading_rad + ang_off
  return spawn_nat(sim, rng, roll, s.x_m + math.cos(a) * d, s.y_m + math.sin(a) * d, tick)
end

local function point_clearance(snap, x_m, y_m, skip_id)
  local min_d = math.huge
  for _, s in ipairs(snap.snakes) do
    if s.entity_id ~= skip_id then
      min_d = math.min(min_d, dist(s.x_m, s.y_m, x_m, y_m))
      for _, seg in ipairs(s.segments) do min_d = math.min(min_d, dist(seg.x_m, seg.y_m, x_m, y_m)) end
    end
  end
  return min_d
end

local function setup_sim(seed, min_c, min_b, int_def, feed_roll)
  local rng = FakeRng.scripted({ int_default = int_def or FOOD1_ROLL })
  local sim = Core.Simulation.new({ seed = seed or FIXED_SEED, rng = rng })
  spawn_player_at(sim, rng, "observer", 1, -89, -89, 0)
  step_evs(sim, 1)
  if min_c == nil then return sim, rng end
  H.step_to(sim, 5)
  local snap, best, best_c = sim:snapshot(), nil, -1
  for _, s in ipairs(snap.snakes) do
    if s.kind == Protocol.ENTITY_KINDS.NPC and H.boundary_dist(s) >= min_b then
      local c = point_clearance(snap, s.x_m, s.y_m, s.entity_id)
      if c >= min_c and (c > best_c or (c == best_c and (best == nil or s.entity_id < best.entity_id))) then
        best, best_c = s, c
      end
    end
  end
  local npc = assert(best)
  if feed_roll == nil then return sim, rng, npc end
  local pickup = spawn_rel(sim, rng, npc.entity_id, feed_roll, BASE_STEP_M, 0, 6)
  assert.are.equal(7, sim:step())
  return sim, rng, npc, pickup
end

local function mk_spawn(acc, tx, ty, h, moves, body)
  moves = moves or 0
  return {
    acc = acc, tick = 24 - moves, heading = h, body = body,
    sx = tx - math.cos(h) * BASE_STEP_M * moves, sy = ty - math.sin(h) * BASE_STEP_M * moves,
  }
end

local function stage_decision_24(group, label, build_spawns)
  local sim, rng, npc = setup_sim(group.seed, 25, 25, 830, group.roll)
  local pickup_evs = sim:drain_events()
  H.step_to(sim, 17)
  local actor = snk(sim, npc.entity_id)
  assert.are.equal(group.skill, actor.held_skill, label)
  local dx, dy = math.cos(actor.heading_rad), math.sin(actor.heading_rad)
  local ax, ay = actor.x_m + dx * BASE_STEP_M * 7, actor.y_m + dy * BASE_STEP_M * 7
  local spawns = build_spawns(actor, ax, ay, dx, dy)
  if spawns[1].tick <= 17 then sim, rng = setup_sim(group.seed, 25, 25, 830, group.roll) end
  for _, sp in ipairs(spawns) do
    if sp.body then assert.is_true(sim:set_account_context(sp.acc, { permanent_levels = { SNAKE_BODY = 10 } })) end
    if sp.tick < 24 then
      goto_tick(sim, sp.tick - 1)
      spawn_player_at(sim, rng, sp.acc, sp.tick, sp.sx, sp.sy, sp.heading)
    end
  end
  goto_tick(sim, 22)
  assert.is_nil(find_match(step_evs(sim, 23), { event_type = EV.SKILL_CAST, entity_id = npc.entity_id }), label)
  local snap23 = sim:snapshot()
  for _, sp in ipairs(spawns) do
    if sp.tick == 24 then spawn_player_at(sim, rng, sp.acc, 24, sp.sx, sp.sy, sp.heading) end
  end
  local ev24, snap24 = step_evs(sim, 24), sim:snapshot()
  local caster = assert(H.find_snake_by_id(snap24, npc.entity_id))
  H.assert_fields(caster, { x_m = H.near(ax, 1e-8), y_m = H.near(ay, 1e-8) }, label)
  return {
    sim = sim, snap23 = snap23, snap24 = snap24, ev24 = ev24, pickup_evs = pickup_evs,
    caster = caster, actor = actor, ax = ax, ay = ay, dx = dx, dy = dy,
  }
end

describe("server.arena 公开门面：NPC AI 边界回场", function()
  local WALL_FACES = {
    { name = "+X", seed = 20261222, npc_id = 15, ox = 1, oy = 0, edge_tick = 36, offset = -3.1592269617335589 },
    { name = "-X", seed = 20261222, npc_id = 29, ox = -1, oy = 0, edge_tick = 19, offset = 3.3898616304225015 },
    { name = "+Y", seed = FIXED_SEED, npc_id = 45, ox = 0, oy = 1, edge_tick = 24, offset = 1.7575414730345074 },
    { name = "-Y", seed = 20261223, npc_id = 25, ox = 0, oy = -1, edge_tick = 21, offset = 2.4149001978317619 },
  }

  local function wdist(s, ox, oy)
    if ox ~= 0 then return HALF_W - ox * s.x_m end
    return HALF_H - oy * s.y_m
  end

  local function wdot(s, ox, oy)
    return math.cos(s.heading_rad) * ox + math.sin(s.heading_rad) * oy
  end

  local function edge_lure(face, offset)
    local sim, rng = setup_sim(face.seed)
    assert.are.equal(Protocol.ENTITY_KINDS.NPC, snk(sim, face.npc_id).kind)
    H.step_to(sim, 5)
    local a, m = snk(sim, face.npc_id), Config.NATURAL_SPAWN_POOL.BOUNDARY_MARGIN_M
    assert.is_true(H.boundary_dist(a) < 15 and wdist(a, face.ox, face.oy) == H.boundary_dist(a))
    local lx = face.ox ~= 0 and face.ox * (HALF_W - m) or (a.x_m + offset)
    local ly = face.ox ~= 0 and (a.y_m + offset) or face.oy * (HALF_H - m)
    local lure = spawn_nat(sim, rng, FOOD1_ROLL, lx, ly, 6)
    sim:drain_events()
    return sim, face.npc_id, face.ox, face.oy, lure.entity_id
  end

  for _, face in ipairs(WALL_FACES) do
    it("固定种子脚本化：" .. face.name .. " 边界 5 m 外仍追诱饵，进入后强制朝场内转向且不撞墙", function()
      local sim, id, ox, oy, lure_id = edge_lure(face, 0)
      local wall_pat = { event_type = EV.DEATH, entity_id = id, cause = Protocol.DEATH_CAUSES.WALL }
      local enter_t, enter_d, enter_h = nil, nil, nil
      for tick = 7, 130 do
        assert.is_nil(find_match(step_evs(sim, tick), wall_pat))
        local now = snk(sim, id)
        local d = wdist(now, ox, oy)
        if d < 5 then
          assert.is_true(d == H.boundary_dist(now) and wdot(now, ox, oy) > 0.85)
          enter_t, enter_d, enter_h = tick, d, now.heading_rad
          break
        end
      end
      local min_dot, max_d = math.huge, assert(enter_d)
      for tick = assert(enter_t) + 1, enter_t + 20 do
        assert.is_nil(find_match(step_evs(sim, tick), wall_pat))
        local now = snk(sim, id)
        if tick == enter_t + 1 then
          assert.is_near(math.rad(12), math.abs(H.normalize_angle(now.heading_rad - enter_h)), 1e-6)
        end
        min_dot, max_d = math.min(min_dot, wdot(now, ox, oy)), math.max(max_d, wdist(now, ox, oy))
      end
      assert.is_true(find_p(sim:snapshot(), lure_id) ~= nil and min_dot < -0.5 and max_d > 5 and max_d > enter_d)

      local sim2 = edge_lure(face, face.offset)
      H.step_to(sim2, face.edge_tick)
      local edge = snk(sim2, id)
      assert.is_true(wdist(edge, ox, oy) == 5 and H.boundary_dist(edge) == 5 and wdot(edge, ox, oy) > 0.85)
      H.step_to(sim2, face.edge_tick + 1)
      local inside = snk(sim2, id)
      assert.is_near(0, H.normalize_angle(inside.heading_rad - edge.heading_rad), 1e-9)
      assert.is_true(wdist(inside, ox, oy) < 5 and H.boundary_dist(inside) < 5)
      H.step_to(sim2, face.edge_tick + 2)
      assert.is_near(math.rad(12), math.abs(H.normalize_angle(snk(sim2, id).heading_rad - inside.heading_rad)), 1e-9)
    end)
  end

  it("固定种子无目标时持续前进、逐 tick 受限转向且同种子完全可复现", function()
    local function run_wander()
      local sim, _, npc = setup_sim(FIXED_SEED, 25, 25, 830, 830)
      local hist = {}
      for i = 1, 40 do
        local snap, now = sim:snapshot(), snk(sim, npc.entity_id)
        assert.is_true(now.held_skill == SK.FIRE_RING and H.boundary_dist(now) >= 5)
        for _, p in ipairs(snap.pickups) do assert.are.equal(SK.FIRE_RING, p.pickup_kind) end
        hist[i] = { x_m = now.x_m, y_m = now.y_m, heading_rad = now.heading_rad }
        sim:drain_events()
        if i < 40 then sim:step() end
      end
      return npc.entity_id, hist
    end
    local max_turn, id1, h1 = math.rad(Config.MOVEMENT.TURN_RATE_DEG_PER_S) / TICK_RATE, run_wander()
    local id2, h2 = run_wander()
    assert.are.same({ id1, h1 }, { id2, h2 })
    local changed, max_d = 0, 0
    for i = 2, #h1 do
      assert.is_near(BASE_STEP_M, dist(h1[i - 1], h1[i]), 1e-9)
      local d = math.abs(H.normalize_angle(h1[i].heading_rad - h1[i - 1].heading_rad))
      assert.is_true(d <= max_turn + 1e-9)
      if d > 1e-6 then changed = changed + 1 end
      max_d = math.max(max_d, d)
    end
    assert.is_true(changed >= 5 and max_d > 0.05)
  end)

  it("固定种子脚本化：决策拍重选最近目标，拾取当前目标后立即重选", function()
    local sim, rng, npc = setup_sim(FIXED_SEED, 20, 25)
    local id = npc.entity_id
    local ta = spawn_rel(sim, rng, id, FOOD1_ROLL, 12, 0, 6)
    goto_tick(sim, 9)
    assert.is_true(aim_err(snk(sim, id), ta.x_m, ta.y_m) < 1.2)
    goto_tick(sim, 17)
    local n17 = snk(sim, id)
    local ang = math.atan(ta.y_m - n17.y_m, ta.x_m - n17.x_m)
    local px, py = -math.sin(ang), math.cos(ang)
    local tb = spawn_nat(sim, rng, FOOD1_ROLL, n17.x_m + px * 4, n17.y_m + py * 4, 18)
    goto_tick(sim, 23)
    local n23 = snk(sim, id)
    assert.is_true(aim_err(n23, ta.x_m, ta.y_m) < 0.35 and aim_err(n23, tb.x_m, tb.y_m) > 0.9)
    local tc = spawn_nat(sim, rng, FOOD1_ROLL, n23.x_m - px * 7, n23.y_m - py * 7, 24)
    sim:drain_events()
    local n24, pt = snk(sim, id), nil
    step_evs(sim, 25)
    assert.is_true(is_decision_tick(24) and aim_err(snk(sim, id), tb.x_m, tb.y_m) < aim_err(n24, tb.x_m, tb.y_m))
    for tick = 26, 60 do
      if find_match(step_evs(sim, tick), { event_type = EV.PICKUP, entity_id = id, pickup_id = tb.entity_id }) then
        pt = tick
        break
      end
    end
    local err_b = aim_err(snk(sim, id), tc.x_m, tc.y_m)
    assert.is_true(pt ~= nil and not is_decision_tick(pt + 1) and err_b > 0.5)
    assert.is_not_nil(find_p(sim:snapshot(), tc.entity_id))
    step_evs(sim, pt + 1)
    assert.is_true(aim_err(snk(sim, id), tc.x_m, tc.y_m) < err_b)
  end)
  local C30, C45 = math.cos(math.rad(30)), math.cos(math.rad(45))
  local GEOM_OK = {
    [SK.INK_BOMB] = function(fwd, _, d) return d >= 15 - 1e-6 and d <= 25 + 1e-6 and fwd + 1e-6 >= d * C30 end,
    [SK.MUD_SWAMP] = function(fwd, _, d) return d >= 5 - 1e-6 and d <= 15 + 1e-6 and fwd + 1e-6 >= d * C45 end,
    [SK.FIRE_RING] = function(_, _, d) return d <= 5 + 1e-6 end,
    [SK.SCALPEL] = function(fwd, lat) return fwd >= -1e-6 and fwd <= 10 + 1e-6 and math.abs(lat) <= 1 + 1e-6 end,
  }

  local function assert_in_geom(skill, c, e, label)
    local dx, dy = e.x_m - c.x_m, e.y_m - c.y_m
    local fwd = dx * math.cos(c.heading_rad) + dy * math.sin(c.heading_rad)
    local lat = -dx * math.sin(c.heading_rad) + dy * math.cos(c.heading_rad)
    assert.is_true(GEOM_OK[skill](fwd, lat, math.sqrt(dx * dx + dy * dy)), label)
  end

  for _, c in ipairs({
    { skill = SK.INK_BOMB, roll = 810, seed = 20261229, fwd = 20, h_off = 0, moves = 1,
      list = "projectiles", kind = Protocol.PROJECTILE_KINDS.INK_BOMB },
    { skill = SK.MUD_SWAMP, roll = 850, seed = FIXED_SEED, fwd = 10, h_off = 0, moves = 1,
      list = "placed", kind = Protocol.PLACED_KINDS.MUD_SWAMP },
    { skill = SK.FIRE_RING, roll = 830, seed = FIXED_SEED, fwd = 4.2, h_off = math.pi, moves = 4,
      list = "effects", kind = Protocol.EFFECT_KINDS.FIRE_RING },
    { skill = SK.SCALPEL, roll = 890, seed = FIXED_SEED, fwd = 8, h_off = 0, moves = 1,
      list = "effects", kind = Protocol.EFFECT_KINDS.SCALPEL_SLASH },
  }) do
    it("固定种子脚本化：持 " .. c.skill .. " 时仅在决策拍且几何命中时释放", function()
      local ctx = stage_decision_24(c, c.skill, function(a, ax, ay, dx, dy)
        return { mk_spawn("enemy", ax + dx * c.fwd, ay + dy * c.fwd, a.heading_rad + c.h_off, c.moves) }
      end)
      local id, eid = ctx.caster.entity_id, assert(ctx.sim:snapshot("enemy").local_player).entity_id
      local p_evs, c23 = H.events_of_type(ctx.pickup_evs, EV.PICKUP), assert(H.find_snake_by_id(ctx.snap23, id))
      assert.are.equal(1, #p_evs)
      H.assert_fields(p_evs[1], { entity_id = id, pickup_kind = c.skill })
      assert.is_true(not is_decision_tick(23) and is_decision_tick(24) and c23.held_skill == c.skill)
      assert_in_geom(c.skill, c23, assert(H.find_snake_by_id(ctx.snap23, eid)), c.skill .. " 非决策拍")
      assert_in_geom(c.skill, ctx.caster, assert(H.find_snake_by_id(ctx.snap24, eid)), c.skill .. " 决策拍")
      local cast = assert(find_match(ctx.ev24, { event_type = EV.SKILL_CAST, entity_id = id, skill = c.skill }))
      assert.is_true(cast.tick == 24 and ctx.caster.held_skill == nil
        and find_match(ctx.snap24[c.list], { kind = c.kind, owner_id = id }) ~= nil)
    end)
  end

  it("固定种子脚本化：当前目标被移除后在非决策拍立即重选最近目标", function()
    for _, side in ipairs({ 1, -1 }) do
      local sim, rng, npc = setup_sim(FIXED_SEED, 20, 25)
      local id = npc.entity_id
      local ta = spawn_rel(sim, rng, id, FOOD1_ROLL, 10, 0, 6)
      goto_tick(sim, 11)
      local n11 = snk(sim, id)
      local ang = math.atan(ta.y_m - n11.y_m, ta.x_m - n11.x_m)
      local tb = spawn_nat(sim, rng, FOOD1_ROLL, n11.x_m - math.sin(ang) * 4 * side,
        n11.y_m + math.cos(ang) * 4 * side, 12)
      goto_tick(sim, 13)
      assert.is_not_nil(find_p(sim:snapshot(), ta.entity_id))
      spawn_player_at(sim, rng, "collector", 14, ta.x_m, ta.y_m, ang)
      local ev14, col_id = step_evs(sim, 14), assert(sim:snapshot("collector").local_player).entity_id
      assert.is_not_nil(find_match(ev14, { event_type = EV.PICKUP, pickup_id = ta.entity_id, entity_id = col_id }))
      local n14 = snk(sim, id)
      local desired = H.normalize_angle(math.atan(tb.y_m - n14.y_m, tb.x_m - n14.x_m) - n14.heading_rad)
      step_evs(sim, 15)
      assert.is_true(not is_decision_tick(15) and math.abs(desired) > math.rad(12))
      local n15 = snk(sim, id)
      local exp_t = desired > 0 and math.rad(12) or -math.rad(12)
      assert.is_near(exp_t, H.normalize_angle(n15.heading_rad - n14.heading_rad), 1e-9)
      assert.is_true(aim_err(n15, tb.x_m, tb.y_m) < math.abs(desired) and find_p(sim:snapshot(), tb.entity_id) ~= nil)
    end
  end)

  it("固定种子脚本化：持有技能时跳过更近的 SkillPickup，改选合法目标", function()
    for _, row in ipairs({
      { FOOD1_ROLL, Protocol.PICKUP_KINDS.FOOD1 }, { 550, Protocol.PICKUP_KINDS.FOOD3 },
      { 650, Protocol.PICKUP_KINDS.FOOD5 }, { 700, Protocol.PICKUP_KINDS.SPEED_PICKUP },
      { 750, Protocol.PICKUP_KINDS.SIZE_PICKUP }, { 800, Protocol.PICKUP_KINDS.MAGNET_PICKUP },
    }) do
      local sim, rng, npc = setup_sim(FIXED_SEED, 25, 25, FOOD1_ROLL, 830)
      local id, p_evs = npc.entity_id, H.events_of_type(sim:drain_events(), EV.PICKUP)
      assert.are.equal(1, #p_evs)
      H.assert_fields(p_evs[1], { entity_id = id, pickup_kind = SK.FIRE_RING })
      H.step_to(sim, 11)
      local gold = spawn_rel(sim, rng, id, H.ROLLS.GOLDEN_BELL, 3, -math.pi / 2, 12)
      goto_tick(sim, 17)
      local food = spawn_rel(sim, rng, id, row[1], 10, math.pi / 2, 18)
      assert.are.equal(row[2], food.pickup_kind)
      goto_tick(sim, 23)
      local n23 = snk(sim, id)
      assert.is_true(n23.held_skill == SK.FIRE_RING and dist(n23, gold) < dist(n23, food))
      step_evs(sim, 24)
      local n24 = snk(sim, id)
      assert.is_true(is_decision_tick(24)
        and H.normalize_angle(math.atan(food.y_m - n24.y_m, food.x_m - n24.x_m) - n24.heading_rad) > 0
        and H.normalize_angle(math.atan(gold.y_m - n24.y_m, gold.x_m - n24.x_m) - n24.heading_rad) < 0)
      step_evs(sim, 25)
      local n25 = snk(sim, id)
      assert.is_true(aim_err(n25, food.x_m, food.y_m) < aim_err(n24, food.x_m, food.y_m))
      assert.is_true(n25.held_skill == SK.FIRE_RING and find_p(sim:snapshot(), gold.entity_id) ~= nil
        and find_p(sim:snapshot(), food.entity_id) ~= nil)
    end
  end)

  it("固定种子脚本化：其他 NPC 将敌方 DisguiseMine 当作可追逐目标", function()
    local sim, _, placer = setup_sim(FIXED_SEED, 20, 25, FOOD1_ROLL, 990)
    local pid = placer.entity_id
    assert.are.equal(1, #H.events_of_type(sim:drain_events(), EV.PICKUP))
    local snap7 = sim:snapshot()
    local mine = assert(find_match(snap7.placed, { kind = Protocol.PLACED_KINDS.DISGUISE_MINE, owner_id = pid }))
    assert.are.equal(Protocol.PICKUP_KINDS.FOOD5, mine.disguise_as)
    local chaser, best_b = nil, -1
    for _, s in ipairs(snap7.snakes) do
      if s.kind == Protocol.ENTITY_KINDS.NPC and s.entity_id ~= pid and H.boundary_dist(s) > best_b then
        chaser, best_b = s, H.boundary_dist(s)
      end
    end
    local cid = assert(chaser).entity_id
    goto_tick(sim, 9)
    local c9 = snk(sim, cid)
    step_evs(sim, 10)
    assert.is_true(aim_err(snk(sim, cid), mine.x_m, mine.y_m) < aim_err(c9, mine.x_m, mine.y_m))
    H.step_to(sim, 15)
    local ctrl, _, ctrl_npc = setup_sim(FIXED_SEED, 20, 25, FOOD1_ROLL, 870)
    assert.are.equal(Protocol.PLACED_KINDS.AUTO_TURRET, ctrl:snapshot().placed[1].kind)
    H.step_to(ctrl, 15)
    local co = snk(ctrl, ctrl_npc.entity_id)
    H.assert_fields(snk(sim, pid), { heading_rad = H.near(co.heading_rad), x_m = H.near(co.x_m), y_m = H.near(co.y_m) })
    assert.is_not_nil(H.find_placed(sim:snapshot(), mine.entity_id))
  end)

  it("炮台受击的 NPC 拒追自己的冷却 Food10，而持攻击技能的非受害者 NPC 在决策拍转向同一 Food10", function()
    local sim, rng, npc = setup_sim(FIXED_SEED, 25, 25, 830, 830)
    local peer_id = 43
    for _, f in ipairs({ { 18, 650, npc.entity_id, 1 }, { 24, 650, npc.entity_id, 1 }, { 84, 890, peer_id, 2 } }) do
      H.step_to(sim, f[1] - 1)
      spawn_rel(sim, rng, f[3], f[2], BASE_STEP_M * f[4], 0, f[1])
      assert.are.equal(f[1] + 1, sim:step())
    end
    assert.are.equal(SK.SCALPEL, snk(sim, peer_id).held_skill)
    H.step_to(sim, 89)
    local p89 = snk(sim, peer_id)
    local rival = spawn_nat(sim, rng, FOOD1_ROLL, p89.x_m - 12, p89.y_m + 2, 90)
    goto_tick(sim, 91)
    local before = snk(sim, npc.entity_id)
    assert.are.equal(20, before.score)
    spawn_player_at(sim, rng, "turret_owner", 92, before.x_m + 7, before.y_m, math.pi)
    H.step_to(sim, 95)
    spawn_nat(sim, rng, 870, before.x_m + 7 - BASE_STEP_M * 5, before.y_m, 96)
    assert.are.equal(97, sim:step())
    assert.are.equal(SK.AUTO_TURRET, psnk(sim, "turret_owner").held_skill)
    assert.is_true(H.submit_cast(sim, "turret_owner", 3, SK.AUTO_TURRET, 98, "turret_owner:cast"))
    H.step_to(sim, 99)

    local snap99, victim, peer = sim:snapshot(), snk(sim, npc.entity_id), snk(sim, peer_id)
    local drop = assert(find_match(snap99.pickups, { cooldown_entity_id = npc.entity_id }))
    assert.is_true(victim.score == 10 and peer.held_skill == SK.SCALPEL)
    H.assert_fields(drop, { pickup_kind = Protocol.PICKUP_KINDS.FOOD10, cooldown_ticks = 29 })
    local vd, pd, err99 = dist(drop, victim), dist(drop, peer), aim_err(peer, drop.x_m, drop.y_m)
    assert.is_true(pd < dist(rival, peer) and err99 > math.rad(170))
    for _, p in ipairs(snap99.pickups) do
      if p.entity_id ~= drop.entity_id then assert.is_true(dist(p, victim) > vd and dist(p, peer) > pd) end
    end
    assert.is_near(0, aim_err(peer, rival.x_m, rival.y_m), 1e-6)
    assert.are.equal(100, sim:step())
    local v100, p100 = snk(sim, npc.entity_id), snk(sim, peer_id)
    assert.is_near(0, math.abs(H.normalize_angle(v100.heading_rad - victim.heading_rad)), 1e-6)
    assert.is_near(math.rad(12), math.abs(H.normalize_angle(p100.heading_rad - peer.heading_rad)), 1e-6)
    assert.is_true(aim_err(v100, drop.x_m, drop.y_m) > math.rad(170) and p100.held_skill == SK.SCALPEL)
    assert.is_true(aim_err(p100, drop.x_m, drop.y_m) < err99 - math.rad(10)
      and aim_err(p100, rival.x_m, rival.y_m) > math.rad(10))
    assert.are.equal(28, assert(find_p(sim:snapshot(), drop.entity_id)).cooldown_ticks)
  end)

  it("固定种子脚本化：蛇身横在路径上时 NPC 仍保持直线追逐目标", function()
    local sim, rng, npc = setup_sim(FIXED_SEED, 20, 25)
    local id = npc.entity_id
    local target = spawn_rel(sim, rng, id, FOOD1_ROLL, 15, 0, 6)
    local tx, ty, spawn_tick = target.x_m, target.y_m, nil
    goto_tick(sim, 9)
    local prev = snk(sim, id)
    for tick = 10, 50 do
      step_evs(sim, tick)
      local snap, a = sim:snapshot(), snk(sim, id)
      if aim_err(a, tx, ty) < 0.05 and math.abs(H.normalize_angle(a.heading_rad - prev.heading_rad)) < 1e-9
        and dist(a, target) > 6
      then
        local px, py = math.cos(a.heading_rad + math.pi / 2), math.sin(a.heading_rad + math.pi / 2)
        local hx, hy = a.x_m + math.cos(a.heading_rad) * 6 + px * 3, a.y_m + math.sin(a.heading_rad) * 6 + py * 3
        local ch, sp = math.atan(py, px), Config.SNAKE.BASE_FOLLOW_SPACING_M
        if hx >= SAFE_MIN_X and hx <= SAFE_MAX_X and hy >= SAFE_MIN_Y and hy <= SAFE_MAX_Y
          and point_clearance(snap, hx, hy) >= 5.01
          and point_clearance(snap, hx - math.cos(ch) * sp, hy - math.sin(ch) * sp) >= 5.01
        then
          assert.is_true(sim:set_account_context("enemy", { permanent_levels = { SNAKE_BODY = 10 } }))
          spawn_player_at(sim, rng, "enemy", tick + 1, hx, hy, ch)
          spawn_tick = tick + 1
          break
        end
      end
      prev = a
    end
    step_evs(sim, assert(spawn_tick))
    local a0, e0 = snk(sim, id), assert(H.find_snake(sim:snapshot(), "enemy"))
    local pdx, pdy, crosses = math.cos(a0.heading_rad), math.sin(a0.heading_rad), false
    for _, seg in ipairs(e0.segments) do
      local dx, dy = seg.x_m - a0.x_m, seg.y_m - a0.y_m
      if dx * pdx + dy * pdy > 0 and math.abs(dy * pdx - dx * pdy) <= 0.5 then
        crosses = true
        break
      end
    end
    assert.is_true(#e0.segments == 11 and crosses)
    local prev_h = a0.heading_rad
    for i = 1, 8 do
      step_evs(sim, spawn_tick + i)
      local a = snk(sim, id)
      assert.is_true(aim_err(a, tx, ty) < 0.06 and math.abs(H.normalize_angle(a.heading_rad - prev_h)) < 1e-9)
      prev_h = a.heading_rad
    end
    assert.is_not_nil(find_p(sim:snapshot(), target.entity_id))
  end)

  for _, c in ipairs({
    { SK.GOLDEN_BELL, 901, "golden_bell_ticks" }, { SK.VACUUM, 921, "vacuum_ticks" },
    { SK.SPEED_BOOTS, 941, "speed_boots_ticks" }, { SK.GIANTIZE, 961, "giantize_ticks" },
    { SK.AUTO_TURRET, 870, nil, Protocol.PLACED_KINDS.AUTO_TURRET },
    { SK.DISGUISE_MINE, 990, nil, Protocol.PLACED_KINDS.DISGUISE_MINE },
  }) do
    it("拾取 " .. c[1] .. " 当 tick 立即释放并消耗头顶技能", function()
      local sim, _, npc, pickup = setup_sim(FIXED_SEED, 6, 15, FOOD1_ROLL, c[2])
      local evs = sim:drain_events()
      local p_evs, c_evs = H.events_of_type(evs, EV.PICKUP), H.events_of_type(evs, EV.SKILL_CAST)
      assert.is_true(pickup.pickup_kind == c[1] and #p_evs == 1 and #c_evs == 1)
      H.assert_fields(p_evs[1], { entity_id = npc.entity_id, pickup_id = pickup.entity_id })
      H.assert_fields(c_evs[1], { entity_id = npc.entity_id, skill = c[1], tick = 7 })
      local snap7, actor = sim:snapshot(), snk(sim, npc.entity_id)
      assert.is_nil(actor.held_skill)
      if c[3] ~= nil then
        assert.is_true(actor.buffs[c[3]] == Config.SKILLS[c[1]].DURATION_S * TICK_RATE and #snap7.placed == 0)
      else
        local p1 = snap7.placed[1]
        assert.are.equal(1, #snap7.placed)
        H.assert_fields(p1, { kind = c[4], owner_id = npc.entity_id })
        if c[1] == SK.DISGUISE_MINE then assert.are.equal(Protocol.PICKUP_KINDS.FOOD5, p1.disguise_as) end
      end
    end)
  end

  local function grid_cell(x_m, y_m)
    return math.floor((y_m + HALF_H) / 10) + 1, math.floor((x_m + HALF_W) / 10) + 1
  end

  local function verify_cast_24(ctx, group, expected, label)
    local cast = find_match(ctx.ev24, { event_type = EV.SKILL_CAST, entity_id = ctx.caster.entity_id })
    assert.are.equal(expected, cast ~= nil, label)
    if expected then
      H.assert_fields(cast, { skill = group.skill, tick = 24 }, label)
      assert.is_nil(ctx.caster.held_skill, label)
    else
      assert.are.equal(group.skill, ctx.caster.held_skill, label)
    end
  end

  local function run_boundary(group, label, fwd, lat, expected, opts)
    opts = opts or {}
    local tx, ty
    local ctx = stage_decision_24(group, label, function(a, x0, y0, ux, uy)
      tx, ty = x0 + ux * fwd - uy * lat, y0 + uy * fwd + ux * lat
      return { mk_spawn("target", tx, ty, a.heading_rad + (opts.heading_offset or 0), opts.moves, opts.body) }
    end)
    local enemy = psnk(ctx.sim, "target")
    assert.is_near(0, H.normalize_angle(ctx.caster.heading_rad - ctx.actor.heading_rad), 1e-8, label)
    H.assert_fields(enemy, { x_m = H.near(tx, 1e-8), y_m = H.near(ty, 1e-8) }, label)
    local rdx, rdy = enemy.x_m - ctx.caster.x_m, enemy.y_m - ctx.caster.y_m
    assert.is_near(fwd, rdx * ctx.dx + rdy * ctx.dy, 1e-8, label)
    assert.is_near(lat, -rdx * ctx.dy + rdy * ctx.dx, 1e-8, label)
    if opts.body then
      local tail = enemy.segments[#enemy.segments]
      assert.is_true(#enemy.segments == 11 and (tail.x_m - ctx.ax) * ctx.dx + (tail.y_m - ctx.ay) * ctx.dy < opts.body)
    end
    verify_cast_24(ctx, group, expected, label)
  end

  local function run_skip_first_mismatch(group, label, hit_sp, miss_sp)
    local hx, hy, mx, my
    local ctx = stage_decision_24(group, label, function(a, x0, y0, ux, uy)
      local function res(sp)
        if sp.world_dx ~= nil then return x0 + sp.world_dx, y0 + sp.world_dy end
        return x0 + ux * sp.forward_m - uy * sp.lateral_m, y0 + uy * sp.forward_m + ux * sp.lateral_m
      end
      hx, hy = res(hit_sp)
      mx, my = res(miss_sp)
      local hm, mm = hit_sp.moves or 0, miss_sp.moves or 0
      assert.is_true(24 - hm <= 24 - mm)
      return {
        mk_spawn("target_hit", hx, hy, a.heading_rad + (hit_sp.heading_offset or 0), hm),
        mk_spawn("target_miss", mx, my, a.heading_rad + (miss_sp.heading_offset or 0), mm),
      }
    end)
    local hit_e, miss_e = psnk(ctx.sim, "target_hit"), psnk(ctx.sim, "target_miss")
    H.assert_fields(hit_e, { x_m = H.near(hx, 1e-8), y_m = H.near(hy, 1e-8) }, label)
    H.assert_fields(miss_e, { x_m = H.near(mx, 1e-8), y_m = H.near(my, 1e-8) }, label)
    local r0, c0 = grid_cell(ctx.ax - group.query_radius, ctx.ay - group.query_radius)
    local r1, c1 = grid_cell(ctx.ax + group.query_radius, ctx.ay + group.query_radius)
    local mr, mc = grid_cell(miss_e.x_m, miss_e.y_m)
    local hr, hc = grid_cell(hit_e.x_m, hit_e.y_m)
    assert.is_true(mr >= r0 and mr <= r1 and mc >= c0 and mc <= c1
      and (mr < hr or (mr == hr and mc < hc) or (mr == hr and mc == hc and miss_e.entity_id > hit_e.entity_id)), label)
    local md = dist(miss_e, ctx.caster)
    if group.skill == SK.FIRE_RING then
      assert.is_true(md > 5 + 1e-6 and dist(hit_e, ctx.caster) <= 5 + 1e-6, label)
    else
      local mf = (miss_e.x_m - ctx.caster.x_m) * ctx.dx + (miss_e.y_m - ctx.caster.y_m) * ctx.dy
      assert.is_true(md < 5 - 1e-6 or md > 15 + 1e-6 or mf + 1e-6 < md * math.cos(math.rad(45)), label)
    end
    verify_cast_24(ctx, group, true, label)
  end

  for _, g in ipairs({
    { skill = SK.INK_BOMB, roll = 810, seed = 20261229, near = 15, far = 25, angle = 30, center = 20 },
    { skill = SK.MUD_SWAMP, roll = 850, near = 5, far = 15, angle = 45, center = 10 },
  }) do
    it(g.skill .. " 扇形内外长宽边界由决策拍施放验证", function()
      for _, row in ipairs({
        { g.near, 0, true, { heading_offset = math.pi } }, { g.far, 0, true },
        { g.near - 0.05, 0, false, { heading_offset = math.pi, moves = 3 } }, { g.far + 0.05, 0, false },
        { g.center, g.angle, true }, { g.center, -g.angle, true },
        { g.near, g.angle, true, { heading_offset = math.pi, moves = 3 } },
        { g.center, g.angle + 0.5, false }, { g.center, -g.angle - 0.5, false }, { g.center, 150, false },
      }) do
        local rad = math.rad(row[2])
        local fwd, lat = row[1] * math.cos(rad), row[1] * math.sin(rad)
        if row[1] == g.near and row[2] == g.angle then assert.is_true(fwd < g.near) end
        run_boundary(g, row[1] .. " m / " .. row[2] .. "°", fwd, lat, row[3], row[4])
      end
      run_boundary({ skill = g.skill, roll = g.roll, seed = 20261229 }, "仅蛇身进入扇形",
        g.far + 1, 0, false, { body = g.far })
    end)
  end

  it("MudSwamp 与 FireRing 网格扫描先遇查询格内非法候选时跳过并命中后续合法蛇头", function()
    for _, c in ipairs({
      { { skill = SK.MUD_SWAMP, roll = 850, query_radius = 15 }, "MudSwamp 跳过首个扇形外候选",
        { forward_m = 10, lateral_m = 0 }, { world_dx = -10, world_dy = -10 } },
      { { skill = SK.FIRE_RING, roll = 830, query_radius = 5 }, "FireRing 跳过首个圈外候选",
        { world_dx = 3.5, world_dy = 3.5, heading_offset = math.pi, moves = 2 }, { world_dx = -4.5, world_dy = -4.5 } },
    }) do
      run_skip_first_mismatch(c[1], c[2], c[3], c[4])
    end
  end)

  it("FireRing 闭圆与 Scalpel 闭矩形边界（含单独入界蛇身）均由决策拍验证", function()
    for _, blk in ipairs({
      { { skill = SK.FIRE_RING, roll = 830 }, {
        { "正前方 5 m", 5, 0, true, { heading_offset = math.pi } },
        { "侧方 5 m", 3, 4, true, { heading_offset = math.pi, moves = 3 } },
        { "圈外 5.05 m", 5.05, 0, false, { heading_offset = math.pi } },
        { "仅蛇身入圈", 6, 0, false, { body = 5 } },
      } },
      { { skill = SK.SCALPEL, roll = 890 }, {
        { "端点与侧边 -1", 10, -1, true }, { "侧边外 -1", 10, -1.05, false },
        { "端点与侧边 1", 10, 1, true }, { "侧边外 1", 10, 1.05, false },
        { "仅蛇身入界", 11.5, 0, true, { body = 10 } }, { "蛇头蛇身均在侧边外", 11.5, 1.05, false, { body = 10 } },
        { "矩形后端闭边界", 0, 1, true, { heading_offset = -math.pi / 2, moves = 15 } },
        { "矩形后端外", -0.05, 1, false, { heading_offset = -math.pi / 2, moves = 15 } },
        { "矩形前端外", 10.05, 0, false, { heading_offset = math.pi } },
      } },
    }) do
      for _, r in ipairs(blk[2]) do run_boundary(blk[1], r[1], r[2], r[3], r[4], r[5]) end
    end
  end)
end)
