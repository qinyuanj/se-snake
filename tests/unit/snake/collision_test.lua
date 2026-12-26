-- server.arena 碰撞与击杀归属单测：撞墙/头身/双头闭边界缩放、无敌矩阵与 R1 多候选回归。
local Core = require("tests.support.player_core")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local FakeRng = require("tests.support.fake_rng")
local H = require("tests.support.arena_test_helpers")

local Config, Formulas = Kernel.Config, Kernel.Formulas
local EPS, SPAWN_TICK, PROT_TICKS = H.EPSILON, H.SPAWN_TICK, H.SPAWN_PROTECTION_TICKS
local HALF_W, STEP_M, BASE_R = Config.ARENA.WIDTH_M / 2, H.BASE_STEP_M, Config.SNAKE.BASE_COLLISION_RADIUS_M
local EV, CAUSES = Protocol.EVENT_TYPES, Protocol.DEATH_CAUSES

local function new_sim(spawns, opts)
  opts = opts or {}
  local sim = Core.Simulation.new({
    rng = opts.rng or H.build_rng(spawns, opts.pickups, { unit_default = 0.0 }), npc_enabled = opts.npc_enabled,
  })
  return sim, H.spawn_all(sim, spawns, opts.levels)
end

local function make_exact_rng(floats, px, count)
  floats[#floats + 1], floats[#floats + 2] = px ~= nil and px or -80.0, px ~= nil and 0.0 or -80.0
  for _ = 2, count do floats[#floats + 1], floats[#floats + 2] = -80.0, -80.0 end
  return FakeRng.exact(floats, { px ~= nil and H.ROLLS.SIZE_PICKUP or 1 })
end

local function assert_combat(events, specs)
  local combat = {}
  for _, ev in ipairs(events) do
    if ev.event_type ~= EV.DROP then combat[#combat + 1] = ev end
  end
  assert.are.equal(#specs * 3, #combat)
  for i, s in ipairs(specs) do
    local b = (i - 1) * 3
    H.assert_fields(combat[b + 1], {
      event_type = EV.DEATH, tick = s[1], entity_id = s[3], cause = s[5], killer_id = s[2],
      x_m = s[6] ~= nil and H.near(s[6]) or nil, y_m = s[7] ~= nil and H.near(s[7]) or nil,
    })
    H.assert_fields(combat[b + 2], {
      event_type = EV.KILL, tick = s[1], killer_id = s[2], victim_id = s[3], cause = s[5],
    })
    H.assert_fields(combat[b + 3], {
      event_type = EV.LEADERBOARD_DELTA, tick = s[1], board = Protocol.LEADERBOARD_BOARDS.KILLS,
      account_id = s[4], delta = 1,
    })
  end
end

local function step_no_death(sim, from_t, to_t, on_tick, require_hit, label)
  local hit = false
  for tick = from_t, to_t do
    assert.are.equal(tick, sim:step())
    assert.are.equal(0, #H.events_of_type(sim:drain_events(), EV.DEATH), label)
    if on_tick ~= nil and on_tick(tick, sim:snapshot()) then
      hit = true
      break
    end
  end
  assert.is_true(not require_hit or hit, label)
end

local function stage_exact_contact(floats, px, spawns, levels, target_t, check_acc, exp_tier, lbl)
  local sim = new_sim(spawns, { rng = make_exact_rng(floats, px, 30), levels = levels })
  H.step_to(sim, target_t - 1)
  sim:drain_events()
  local snap = sim:snapshot()
  local s1, s2 = assert(H.find_snake(snap, spawns[1].account_id)),
    spawns[2] and assert(H.find_snake(snap, spawns[2].account_id)) or nil
  assert.is_true(s1.buffs.protection_ticks == 0 and (s2 == nil or s2.buffs.protection_ticks == 0), lbl)
  assert.is_true(exp_tier == nil or assert(H.find_snake(snap, check_acc)).attributes.size_tier == exp_tier, lbl)
  assert.are.equal(target_t, sim:step())
  return sim, s1, s2, H.events_of_type(sim:drain_events(), EV.DEATH)
end

local function assert_overtake(sim, deaths, from_t, to_t, fast_acc, slow_acc, lbl)
  assert.are.equal(0, #deaths, lbl)
  step_no_death(sim, from_t, to_t, function(_, sn)
    return H.find_snake(sn, fast_acc).x_m > H.find_snake(sn, slow_acc).x_m + 3.0
  end, true, lbl)
end

local function index_snakes(snap)
  local acc_of, id_of = {}, {}
  for _, s in ipairs(snap.snakes) do acc_of[s.entity_id], id_of[s.account_id] = s.account_id, s.entity_id end
  return acc_of, id_of
end

local function dist_sq(p1, p2) return (p1.x_m - p2.x_m) ^ 2 + (p1.y_m - p2.y_m) ^ 2 end

local function assert_wall_after_protection(sp, track_slide)
  local sim, max_x, touch_t, touch_y = new_sim({ sp }), HALF_W - BASE_R, nil, nil
  step_no_death(sim, 2, PROT_TICKS, function(tick, snap)
    local s = snap.snakes[1]
    assert.is_true(s ~= nil and s.x_m <= max_x + EPS)
    if track_slide and s.x_m >= max_x - EPS then
      if touch_t == nil then
        touch_t, touch_y = tick, s.y_m
      elseif tick == touch_t + 1 then
        assert.is_true(math.abs(s.x_m - max_x) <= EPS and s.y_m > touch_y + EPS)
      end
    end
  end, false)
  local before = sim:snapshot().snakes[1]
  assert.is_true((not track_slide or (touch_t ~= nil and touch_t < PROT_TICKS)) and before.buffs.protection_ticks > 0
    and (track_slide or before.x_m >= max_x - EPS))
  assert.are.equal(PROT_TICKS + 1, sim:step())
  return sim, before, sim:drain_events()
end

local function wall_death_x(size_lvl, giant)
  local sp = { account_id = "acc-wall", x_m = 80, y_m = 0, heading_rad = 0 }
  local sim = new_sim({ sp }, {
    pickups = giant and { [1] = { roll = H.ROLLS.GIANTIZE, at_spawn = sp } } or nil,
    levels = size_lvl > 0 and { ["acc-wall"] = { SIZE = size_lvl } } or nil, npc_enabled = false,
  })
  H.step_to(sim, PROT_TICKS - 1)
  if giant then
    assert.are.equal(Protocol.SKILLS.GIANTIZE, sim:snapshot().snakes[1].held_skill)
    assert.is_true(H.submit_cast(sim, "acc-wall", 3, Protocol.SKILLS.GIANTIZE, PROT_TICKS))
  end
  H.step_to(sim, PROT_TICKS)
  sim:drain_events()
  assert.are.equal(PROT_TICKS + 1, sim:step())
  local d = assert(H.events_of_type(sim:drain_events(), EV.DEATH)[1])
  assert.are.equal(CAUSES.WALL, d.cause)
  return d.x_m
end

describe("server.arena 公开门面：碰撞、边界与击杀归属", function()
  it("出生保护期间贴墙滑行不越界不死，保护到期后撞墙自尽且无击杀归属", function()
    local sp = { account_id = "acc-wall", color_index = 5, x_m = 80, y_m = 0, heading_rad = math.pi / 4 }
    local sim, before, ev = assert_wall_after_protection(sp, true)
    local step = STEP_M * math.cos(math.pi / 4)
    assert.are.same({ {}, 2, {}, {} }, {
      sim:snapshot().snakes, #ev, H.events_of_type(ev, EV.KILL), H.events_of_type(ev, EV.LEADERBOARD_DELTA),
    })
    H.assert_fields(ev[1], {
      event_type = EV.DEATH, tick = PROT_TICKS + 1, entity_id = before.entity_id, cause = CAUSES.WALL,
      killer_id = H.NIL, x_m = H.near(before.x_m + step), y_m = H.near(before.y_m + step),
    })
    H.assert_fields(ev[2], {
      event_type = EV.DROP, pickup_kind = Protocol.PICKUP_KINDS.FOOD10, source_entity_id = before.entity_id,
    })
    H.step_until_revive(sim, "acc-wall")
    local rev = sim:snapshot().snakes[1]
    assert.are.same({ 5, PROT_TICKS }, { rev.color_index, rev.buffs.protection_ticks })
  end)

  it("保护期可穿过他人蛇身，保护到期后撞蛇身死亡并归属蛇身所有者", function()
    local sim = new_sim({
      { account_id = "acc-owner", color_index = 2, x_m = -60, y_m = 0, heading_rad = 0 },
      { account_id = "acc-attacker", color_index = 6, x_m = -31.5, y_m = 30, heading_rad = -math.pi / 2 },
    })
    H.step_to(sim, PROT_TICKS)
    local before = sim:snapshot()
    assert.are.same({ 2, 1, {}, PROT_TICKS + 1 }, {
      #before.snakes, before.snakes[1].buffs.protection_ticks, sim:drain_events(), sim:step(),
    })
    local oid, aid, ev = before.snakes[1].entity_id, before.snakes[2].entity_id, sim:drain_events()
    assert.are.same({ 1, 4, oid, "acc-owner" },
      { #sim:snapshot().snakes, #ev, sim:snapshot().snakes[1].entity_id, sim:snapshot().snakes[1].account_id })
    assert_combat(ev, { { PROT_TICKS + 1, oid, aid, "acc-owner", CAUSES.SNAKE_BODY } })
    H.assert_fields(ev[4], { event_type = EV.DROP, pickup_kind = Protocol.PICKUP_KINDS.FOOD10, source_entity_id = aid })
    H.step_until_revive(sim, "acc-attacker")
    assert.are.equal(2, #sim:snapshot().snakes)
  end)

  it("双方无无敌的蛇头对撞同归于尽，双方各计 1 杀与榜单增量", function()
    local sim, sp = new_sim({
      { account_id = "acc-first", color_index = 3, x_m = -31, y_m = 0, heading_rad = 0 },
      { account_id = "acc-second", color_index = 7, x_m = 31, y_m = 0, heading_rad = math.pi },
    })
    local id1, id2 = sp.snakes[1].entity_id, sp.snakes[2].entity_id
    local exp_t = SPAWN_TICK + math.ceil((62 - BASE_R * 2) / (STEP_M * 2))
    H.step_to(sim, exp_t - 1)
    assert.are.same({ {}, exp_t }, { sim:drain_events(), sim:step() })
    local events, moves = sim:drain_events(), exp_t - SPAWN_TICK
    local drops = H.events_of_type(events, EV.DROP)
    assert.are.same({ {}, 2, id1, id2 },
      { sim:snapshot().snakes, #drops, drops[1].source_entity_id, drops[2].source_entity_id })
    assert_combat(events, {
      { exp_t, id2, id1, "acc-second", CAUSES.HEAD_ON_HEAD, -31 + moves * STEP_M, 0 },
      { exp_t, id1, id2, "acc-first", CAUSES.HEAD_ON_HEAD, 31 - moves * STEP_M, 0 },
    })
    H.round_trip_events(events, 1)
    H.step_until_revive(sim, "acc-first")
    assert.is_true(sim:snapshot("acc-second").local_player.entity_id ~= nil and #sim:snapshot().snakes == 2)
  end)

  it("单方出生保护的双蛇头对撞按穿过处理，双方存活且无击杀事件", function()
    local join_t, prot_x = PROT_TICKS + 3, 91 * STEP_M + 7
    local rng = FakeRng.scripted({ float_default = 0.0, int_default = 1 })
    rng:push_float(H.unit_for_heading(0)):push_float(H.unit_for_spawn_x(0)):push_float(H.unit_for_spawn_y(0))
    local sim = new_sim({ { account_id = "acc-vulnerable", color_index = 1 } }, { rng = rng, npc_enabled = false })
    H.step_to(sim, PROT_TICKS + 2)
    sim:drain_events()
    assert.are.equal(0, sim:snapshot().snakes[1].buffs.protection_ticks)
    rng:push_float(H.unit_for_heading(math.pi)):push_float(H.unit_for_spawn_x(prot_x)):push_float(H.unit_for_spawn_y(0))
    H.submit_spawns(sim, { { account_id = "acc-protector", color_index = 2 } }, nil, join_t)
    assert.are.equal(join_t, sim:step())
    sim:drain_events()
    local snap0 = sim:snapshot()
    local prot = assert(H.find_snake(snap0, "acc-protector"))
    assert.are.same({ 0, PROT_TICKS },
      { assert(H.find_snake(snap0, "acc-vulnerable")).buffs.protection_ticks, prot.buffs.protection_ticks })
    H.assert_fields(prot, { x_m = H.near(prot_x, 1e-6), y_m = H.near(0, 1e-6) })
    step_no_death(sim, join_t + 1, join_t + 30, function(_, snap)
      assert.are.equal(2, #snap.snakes)
      return H.distance_between(H.find_snake(snap, "acc-vulnerable"), H.find_snake(snap, "acc-protector")) < BASE_R * 2
    end, true, "应真实进入双头碰撞半径且未被无保护方撞死")
  end)

  it("公开碰撞几何随体型与巨大化缩放，自身蛇身不参与判定", function()
    local bx, lx, gx = wall_death_x(0, false), wall_death_x(10, false), wall_death_x(10, true)
    assert.is_true(bx >= HALF_W - 0.5 - EPS and bx < HALF_W - 0.5 + STEP_M + EPS)
    assert.is_true(lx >= HALF_W - 1.0 - EPS and lx < HALF_W - 0.5 and gx >= HALF_W - 1.5 - EPS and gx < HALF_W - 1.0)
    for _, row in ipairs({ { 0, 0, 2 }, { 10, 2, 0 } }) do
      local sim = new_sim({
        { account_id = "acc-a", x_m = -32, y_m = 0, heading_rad = 0 },
        { account_id = "acc-b", x_m = 32, y_m = 1.25, heading_rad = math.pi },
      }, { levels = row[1] > 0 and { ["acc-a"] = { SIZE = row[1] } } or nil, npc_enabled = false })
      H.step_to(sim, 150)
      assert.are.same({ row[2], row[3] }, { #H.events_of_type(sim:drain_events(), EV.DEATH), #sim:snapshot().snakes })
    end
  end)

  it("头身接触计入被撞蛇身所属方的永久与拾取体型并遵循闭边界，且排除头头相交", function()
    local spawns = { { account_id = "acc-owner", color_index = 2 }, { account_id = "acc-attacker", color_index = 6 } }
    for _, c in ipairs({
      { "基础 1.00 m 闭边界命中", 0, false, 1.0, true, true }, { "基础 1.01 m 略外安全穿过", 0, false, 1.01, false },
      { "被撞方 SIZE=5+1 拾取 1.30 m 闭边界命中", 5, true, 1.3, true, true },
      { "被撞方 SIZE=5+1 拾取 1.25 m 内侧命中", 5, true, 1.25, true, false },
      { "被撞方 SIZE=5+1 拾取 1.35 m 外侧安全穿过", 5, true, 1.35, false },
    }) do
      local px, gain, o_lvl = c[3] and 3.0 or nil, c[3] and 1 or 0, { SPEED = 5, SIZE = c[2], SNAKE_BODY = 5 }
      local ref = new_sim({ spawns[1] }, {
        rng = make_exact_rng({ 0.0, 0.0, 0.0 }, px, 25), levels = { ["acc-owner"] = o_lvl },
      })
      H.step_to(ref, 96)
      local rsegs = assert(H.find_snake(ref:snapshot(), "acc-owner")).segments
      local sim, ob, ab, deaths = stage_exact_contact(
        { 0.0, 0.0, 0.0, 0.0, rsegs[#rsegs].x_m - 95, c[4] }, px, spawns,
        { ["acc-owner"] = o_lvl, ["acc-attacker"] = { SPEED = 20 } }, 96, "acc-owner", c[2] + gain, c[1]
      )
      local thr = BASE_R + Formulas.effectiveDiameterM(c[2], gain, false) / 2
      if c[5] then
        local oa = assert(H.find_snake(sim:snapshot(), "acc-owner"))
        local tail = oa.segments[#oa.segments]
        assert.is_true(H.find_snake(sim:snapshot(), "acc-attacker") == nil and #deaths == 1
          and H.distance_between(deaths[1], oa) > thr + 1.0
          and (not c[6] or dist_sq(tail, deaths[1]) == thr * thr), c[1])
        H.assert_fields(deaths[1], {
          cause = CAUSES.SNAKE_BODY, entity_id = ab.entity_id, killer_id = ob.entity_id,
        }, c[1])
        assert.is_near(c[4], H.distance_between(deaths[1], tail), EPS, c[1])
      else
        assert_overtake(sim, deaths, 97, 130, "acc-attacker", "acc-owner", c[1])
      end
    end
  end)

  it("双头缩放接触遵循精确等号闭边界与外侧负控，命中时仅触发 HEAD_ON_HEAD 并相互归因", function()
    local spawns = { { account_id = "acc-first", color_index = 1 }, { account_id = "acc-second", color_index = 2 } }
    for _, c in ipairs({
      { "SIZE=10 对基础 1.50 m 精确接触", 10, false, 1.5, 0.0, true, true },
      { "SIZE=10 对基础 1.51 m 外侧安全交错", 10, false, 0.0, 1.51, false },
      { "SIZE=5+1 拾取对基础 1.25 m 内侧接触", 5, true, 0.0, 1.25, true, false },
      { "SIZE=5+1 拾取对基础 1.35 m 外侧安全交错", 5, true, 0.0, 1.35, false },
    }) do
      local gain = c[3] and 1 or 0
      local sim, fb, sb, deaths = stage_exact_contact(
        { 0.0, -47.5, 0.0, math.pi, 47.5 + c[4], c[5] }, c[3] and -44.5 or nil, spawns,
        { ["acc-first"] = { SPEED = 5, SIZE = c[2] }, ["acc-second"] = { SPEED = 5 } },
        96, "acc-first", c[2] + gain, c[1]
      )
      local thr = Formulas.effectiveDiameterM(c[2], gain, false) / 2 + BASE_R
      if c[6] then
        local by_id = {}
        assert.are.same({ 0, 2 }, { #sim:snapshot().snakes, #deaths }, c[1])
        for _, d in ipairs(deaths) do
          assert.are.equal(CAUSES.HEAD_ON_HEAD, d.cause, c[1])
          by_id[d.entity_id] = d
        end
        assert.is_true(by_id[fb.entity_id].killer_id == sb.entity_id and by_id[sb.entity_id].killer_id == fb.entity_id
          and (not c[7] or dist_sq(by_id[fb.entity_id], by_id[sb.entity_id]) == thr * thr), c[1])
      else
        assert_overtake(sim, deaths, 97, 120, "acc-first", "acc-second", c[1])
      end
    end
  end)

  it("无保护判墙遵循等边界致死与近内缘存活，并覆盖正 X 与负 Y 轴体型缩放", function()
    local travel = 94 * 0.5
    for _, c in ipairs({
      { "基础东墙 99.50", true, 0, 99.5, true }, { "基础东墙 99.49", true, 0, 99.49, false },
      { "SIZE=10 东墙 99.00", true, 10, 99.0, true }, { "SIZE=10 东墙 98.99", true, 10, 98.99, false },
      { "SIZE=10 南墙 -99.00", false, 10, -99.0, true }, { "SIZE=10 南墙 -98.99", false, 10, -98.99, false },
    }) do
      local sim, _, _, deaths = stage_exact_contact({
        c[2] and 0.0 or (-math.pi / 2), c[2] and (c[4] - travel) or 0.0, c[2] and 0.0 or (c[4] + travel),
      }, nil, { { account_id = "acc-wall", color_index = 1 } }, { ["acc-wall"] = { SPEED = 5, SIZE = c[3] } },
        95, nil, nil, c[1])
      local cur = H.find_snake(sim:snapshot(), "acc-wall")
      if c[5] then
        assert.is_true(cur == nil and #deaths == 1 and (c[2] and deaths[1].x_m or deaths[1].y_m) == c[4], c[1])
        H.assert_fields(deaths[1], { cause = CAUSES.WALL, killer_id = H.NIL }, c[1])
      else
        assert.is_true(cur ~= nil and #deaths == 0 and math.abs((c[2] and cur.x_m or cur.y_m) - c[4]) <= EPS, c[1])
        assert.are.equal(96, sim:step())
        local nd = H.events_of_type(sim:drain_events(), EV.DEATH)
        assert.are.same({ 1, CAUSES.WALL }, { #nd, nd[1].cause }, c[1])
      end
    end
  end)

  it("蛇头绕圈穿过自身蛇身不死亡", function()
    local sim, min_d = new_sim({ { account_id = "acc-loop", color_index = 5, x_m = 0, y_m = 0, heading_rad = 0 } }),
      math.huge
    H.step_to(sim, PROT_TICKS + 1)
    assert.are.same({}, sim:drain_events())
    for tick = PROT_TICKS + 2, PROT_TICKS + 41 do
      local th = H.normalize_angle(sim:snapshot().snakes[1].heading_rad + math.pi / 2)
      assert.is_true(sim:submit("acc-loop", H.direction_message(tick, math.cos(th), math.sin(th)), tick))
      assert.are.equal(tick, sim:step())
      local s = assert(sim:snapshot().snakes[1])
      min_d = math.min(min_d, H.distance_between(s, s.segments[1]))
    end
    assert.is_true(min_d < BASE_R * 2 - 1e-4 and #sim:snapshot().snakes == 1)
    assert.are.same({}, sim:drain_events())
  end)

  it("统一无敌矩阵覆盖金钟罩与出生保护，双方均无敌时双头安全穿过", function()
    local sp = {
      account_id = "acc-wall-protect", color_index = 1,
      x_m = HALF_W - Config.SPAWN.BOUNDARY_MARGIN_M, y_m = 0, heading_rad = 0,
    }
    local _, _, wev = assert_wall_after_protection(sp, false)
    local wd = H.events_of_type(wev, EV.DEATH)
    assert.are.same({ 1, CAUSES.WALL }, { #wd, wd[1].cause })
    local sim, min_d = new_sim({
      { account_id = "acc-pass-first", color_index = 3, x_m = -4, y_m = 0, heading_rad = 0 },
      { account_id = "acc-pass-second", color_index = 9, x_m = 4, y_m = 0, heading_rad = math.pi },
    }), math.huge
    step_no_death(sim, 2, SPAWN_TICK + math.ceil((8 - BASE_R * 2) / (STEP_M * 2)) + 8, function(_, sn)
      assert.are.equal(2, #sn.snakes)
      min_d = math.min(min_d, H.distance_between(sn.snakes[1], sn.snakes[2]))
    end, false)
    assert.is_true(min_d < BASE_R * 2)
  end)
end)

describe("R1碰撞：无敌蛇身穿透与多候选双头判定回归", function()
  local CLUSTER_T = 95
  local DOUBLE_SPECS = {
    ["acc-a"] = { 0, 0, 0 }, ["acc-b"] = { 0.3, 0.8, -math.pi / 2 }, ["acc-c"] = { -0.1, -0.8, math.pi / 2 },
  }
  local TIED_SPECS = {
    ["acc-a"] = { 0, 0, 0 }, ["acc-b"] = { 0.5, 0.8, -math.pi / 2 }, ["acc-c"] = { 0.5, -0.8, math.pi / 2 },
  }

  local function verify_cluster(sim, events, acc_of, exp_k, exp_d, next_t, lbl)
    local killers, pos, deltas, dtotal = {}, {}, {}, 0
    local deaths, kills = H.events_of_type(events, EV.DEATH), H.events_of_type(events, EV.KILL)
    assert.are.equal(#deaths, #kills, lbl)
    for _, d in ipairs(deaths) do
      local v = acc_of[d.entity_id]
      assert.is_true(killers[v] == nil and d.cause == CAUSES.HEAD_ON_HEAD, lbl)
      killers[v], pos[v] = acc_of[d.killer_id], d
    end
    for _, k in ipairs(kills) do
      assert.is_true(k.cause == CAUSES.HEAD_ON_HEAD and killers[acc_of[k.victim_id]] == acc_of[k.killer_id], lbl)
    end
    for _, dl in ipairs(H.events_of_type(events, EV.LEADERBOARD_DELTA)) do
      assert.are.equal(Protocol.LEADERBOARD_BOARDS.KILLS, dl.board, lbl)
      deltas[dl.account_id], dtotal = (deltas[dl.account_id] or 0) + dl.delta, dtotal + dl.delta
    end
    assert.are.equal(#deaths, dtotal, lbl)
    if exp_k ~= nil then assert.are.same({ exp_k, exp_d }, { killers, deltas }, lbl) end
    assert.are.equal(next_t or (CLUSTER_T + 1), sim:step())
    local rep = sim:drain_events()
    for _, k in ipairs({ EV.DEATH, EV.KILL, EV.LEADERBOARD_DELTA }) do assert.are.same({}, H.events_of_type(rep, k)) end
    return killers, pos
  end

  local function run_cluster(specs, order, immortal_acc, exp_k, exp_d, lbl)
    local spawns = {}
    for i, acc in ipairs(order) do
      local sp = specs[acc]
      spawns[i] = H.spawn_for_position_at(acc, sp[1], sp[2], sp[3], CLUSTER_T)
      spawns[i].color_index = i
    end
    local sim, snap0 = new_sim(spawns, { npc_enabled = false })
    local acc_of, id_of = index_snakes(snap0)
    step_no_death(sim, 2, CLUSTER_T - 1, function(tick)
      if immortal_acc ~= nil and tick == 91 then
        local msg = H.gm_message(91, "gm-" .. immortal_acc, "immortal.on", { value = 10 })
        assert.is_true(sim:submit_gm(immortal_acc, msg, 92))
      end
    end, false)
    assert.are.equal(CLUSTER_T, sim:step())
    local ev = sim:drain_events()
    if exp_k == nil then return sim, ev, acc_of, id_of end
    local killers, pos = verify_cluster(sim, ev, acc_of, exp_k, exp_d, CLUSTER_T + 1, lbl)
    return sim, ev, killers, pos, id_of
  end

  local function run_body_inv(inv)
    local ha, hb = H.spawn_for_position_at("acc-a", -0.6, 0.2, -math.pi / 2, 100),
      H.spawn_for_position_at("acc-b", -2.0, 0, math.pi, 100)
    ha.color_index, hb.color_index = 1, 2
    local sim, imm = new_sim({ ha, hb }, { npc_enabled = false }),
      H.gm_message(90, "gm-body-b", "immortal.on", { value = 10 })
    for tick = 2, inv and 105 or 100 do
      if inv and tick == 92 then assert.is_true(sim:submit_gm("acc-b", imm, tick)) end
      assert.are.equal(tick, sim:step())
      local ev = sim:drain_events()
      local d = H.events_of_type(ev, EV.DEATH)[1]
      if inv then
        assert.is_true(d == nil and #sim:snapshot().snakes == 2)
      elseif d ~= nil then
        local bs = assert(H.find_snake(sim:snapshot(), "acc-b"))
        assert_combat(ev, { { tick, bs.entity_id, d.entity_id, "acc-b", CAUSES.SNAKE_BODY } })
        assert.is_true(H.find_snake(sim:snapshot(), "acc-a") == nil
          and sim:snapshot("acc-a").local_player.revive ~= nil and sim:snapshot("acc-b").local_player.revive == nil)
        return
      end
    end
    assert.is_true(inv)
  end

  local function run_chain_case(specs, target_t, leave_before)
    local vals = {}
    for _, acc in ipairs({ "acc-x", "acc-d", "acc-c", "acc-a", "acc-b" }) do
      local sp, moved = specs[acc], (target_t - specs[acc][4]) * STEP_M
      vals[#vals + 1], vals[#vals + 2], vals[#vals + 3] =
        sp[3], sp[1] - math.cos(sp[3]) * moved, sp[2] - math.sin(sp[3]) * moved
    end
    local sim = new_sim({ "acc-x", "acc-d", "acc-c", "acc-a" }, { rng = FakeRng.exact(vals, {}), npc_enabled = false })
    if leave_before then assert.is_true(sim:leave("acc-x")) end
    H.submit_spawns(sim, { { account_id = "acc-b", color_index = 5 } }, nil, 2)
    assert.are.equal(2, sim:step())
    sim:drain_events()
    if not leave_before then assert.is_true(sim:leave("acc-x")) end
    step_no_death(sim, 3, target_t - 1, nil, false)
    local acc_of, id_of = index_snakes(sim:snapshot())
    assert.is_true(id_of["acc-d"] < id_of["acc-c"] and id_of["acc-c"] < id_of["acc-b"])
    assert.are.equal(target_t, sim:step())
    local killers, pos = verify_cluster(sim, sim:drain_events(), acc_of, nil, nil, target_t + 1)
    return killers, id_of, pos
  end

  it("R1碰撞：蛇头撞无敌方蛇身安全穿过且零击杀，非无敌对照正常归属击杀", function()
    run_body_inv(false)
    H.with_gm_enabled(function() run_body_inv(true) end)
  end)

  it("R1碰撞：候选中的无敌蛇不阻断普通蛇与后续候选的双头互杀", function()
    local check = function(imm, exp_k, exp_d, wait_n)
      local sim, ev, acc_of = run_cluster(DOUBLE_SPECS, { "acc-a", "acc-b", "acc-c" }, imm)
      local w = 0
      for _, a in ipairs({ "acc-a", "acc-b", "acc-c" }) do w = w + (sim:snapshot(a).local_player.revive and 1 or 0) end
      if imm ~= nil then
        assert.is_not_nil(H.find_snake(sim:snapshot(), imm))
      else
        assert.are.equal(0, #sim:snapshot().snakes)
      end
      assert.are.equal(wait_n, w)
      verify_cluster(sim, ev, acc_of, exp_k, exp_d, CLUSTER_T + 1)
    end
    check(nil, { ["acc-a"] = "acc-c", ["acc-b"] = "acc-a", ["acc-c"] = "acc-a" }, { ["acc-a"] = 2, ["acc-c"] = 1 }, 3)
    H.with_gm_enabled(function()
      check("acc-b", { ["acc-a"] = "acc-c", ["acc-c"] = "acc-a" }, { ["acc-a"] = 1, ["acc-c"] = 1 }, 2)
      check("acc-c", { ["acc-a"] = "acc-b", ["acc-b"] = "acc-a" }, { ["acc-a"] = 1, ["acc-b"] = 1 }, 2)
    end)
  end)

  it("三头同拍双接触：交换入房顺序后死亡集合、击杀归属与榜单增量完全一致", function()
    local exp_k = { ["acc-a"] = "acc-c", ["acc-b"] = "acc-a", ["acc-c"] = "acc-a" }
    for _, order in ipairs({
      { "acc-a", "acc-b", "acc-c" }, { "acc-c", "acc-b", "acc-a" },
      { "acc-b", "acc-a", "acc-c" }, { "acc-c", "acc-a", "acc-b" },
    }) do
      local lbl = table.concat(order, ",")
      local sim, ev = run_cluster(DOUBLE_SPECS, order, nil, exp_k, { ["acc-a"] = 2, ["acc-c"] = 1 }, lbl)
      assert.are.same({ {}, 3 }, { sim:snapshot().snakes, #H.events_of_type(ev, EV.DROP) }, lbl)
    end
  end)

  it("多来源致死平距时击杀归属较低实体 ID 的敌方蛇头，且死亡与击杀守恒", function()
    for _, order in ipairs({ { "acc-a", "acc-b", "acc-c" }, { "acc-a", "acc-c", "acc-b" } }) do
      local lbl = table.concat(order, ",")
      local sim, ev, acc_of, id_of = run_cluster(TIED_SPECS, order, nil)
      local low = id_of["acc-b"] < id_of["acc-c"] and "acc-b" or "acc-c"
      assert.are.equal(order[2], low, lbl)
      local _, pos = verify_cluster(sim, ev, acc_of,
        { ["acc-a"] = low, ["acc-b"] = "acc-a", ["acc-c"] = "acc-a" }, { ["acc-a"] = 2, [low] = 1 }, CLUSTER_T + 1, lbl)
      assert.is_true(math.abs(dist_sq(pos["acc-a"], pos["acc-b"]) - dist_sq(pos["acc-a"], pos["acc-c"])) < 1e-12, lbl)
    end
  end)

  it("多来源距离仅差 1e-10 时不算平距，严格更近者压过更低实体 ID", function()
    local specs = {
      ["acc-a"] = { 0, 0, 0 }, ["acc-b"] = { 0.5, 0.8, -math.pi / 2 },
      ["acc-c"] = { 0.5, -(0.8 + 1e-10), math.pi / 2 },
    }
    local _, _, _, pos, id_of = run_cluster(specs, { "acc-c", "acc-a", "acc-b" }, nil,
      { ["acc-a"] = "acc-b", ["acc-b"] = "acc-a", ["acc-c"] = "acc-a" }, { ["acc-a"] = 2, ["acc-b"] = 1 })
    assert.is_true(dist_sq(pos["acc-a"], pos["acc-c"]) - dist_sq(pos["acc-a"], pos["acc-b"]) > 1e-12
      and id_of["acc-c"] < id_of["acc-b"])
  end)

  it("链式近容差归属锚定最小距离且不随槽位顺序改变", function()
    local angle, radius = math.rad(72), 0.91
    local rad = function(r, a, st)
      return { r * math.cos(a), r * math.sin(a), a > 0 and a - math.pi or a + math.pi, st or 1 }
    end
    local specs = {
      ["acc-a"] = { 0, 0, 0, 1 }, ["acc-b"] = rad(radius, 0, 2), ["acc-x"] = { 35, 35, 0, 1 },
      ["acc-c"] = rad(radius + 4e-13, angle), ["acc-d"] = rad(radius + 8e-13, -angle),
    }
    local k1, id1, p1 = run_chain_case(specs, 110, false)
    local k2, id2, p2 = run_chain_case(specs, 110, true)
    assert.are.same({ id1, k1 }, { id2, k2 })
    for _, acc in ipairs({ "acc-a", "acc-b", "acc-c", "acc-d" }) do
      assert.are.same({ p1[acc].x_m, p1[acc].y_m }, { p2[acc].x_m, p2[acc].y_m })
    end
    local a = p1["acc-a"]
    local ab, ac, ad = dist_sq(a, p1["acc-b"]), dist_sq(a, p1["acc-c"]), dist_sq(a, p1["acc-d"])
    assert.is_true(ac > ab and ad > ac and ac - ab < 1e-12 and ad - ac < 1e-12 and ad - ab > 1e-12)
    assert.are.same({ ["acc-a"] = "acc-c", ["acc-b"] = "acc-a", ["acc-c"] = "acc-a", ["acc-d"] = "acc-a" }, k1)
  end)
end)
