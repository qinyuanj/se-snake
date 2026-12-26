-- server.arena 掉落池单测：阵亡爆落内缩、永久属性豁免、软上限 300 与受击 Food10 冷却/磁吸。
local Core = require("tests.support.player_core")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local FakeRng = require("tests.support.fake_rng")
local H = require("tests.support.arena_test_helpers")

local Config, Formulas = Kernel.Config, Kernel.Formulas
local EPS, SPAWN_TICK, PROT_TICKS = H.EPSILON, H.SPAWN_TICK, H.SPAWN_PROTECTION_TICKS
local DROP_LIFE = Config.DROP_POOL.ITEM_LIFETIME_S * Config.TICK_RATE
local HALF_W, HALF_H = Config.ARENA.WIDTH_M / 2, Config.ARENA.HEIGHT_M / 2
local NAT_M, NAT_TICK, NAT_CAP = Config.NATURAL_SPAWN_POOL.BOUNDARY_MARGIN_M,
  H.NATURAL_SPAWN_INTERVAL_TICKS, Config.NATURAL_SPAWN_POOL.MAX_COUNT
local NAT_MIN_X, NAT_MAX_X, NAT_MIN_Y, NAT_MAX_Y = -HALF_W + NAT_M, HALF_W - NAT_M, -HALF_H + NAT_M, HALF_H - NAT_M
local VICTIM_CD = assert(math.tointeger(Config.SKILLS.AutoTurret.VICTIM_PICKUP_COOLDOWN_S * Config.TICK_RATE))
local PK, PL, EV = Protocol.PICKUP_KINDS, Protocol.PICKUP_POOLS, Protocol.EVENT_TYPES

local function assert_nat_bounds(p, check_arena)
  assert.is_true(p.x_m >= NAT_MIN_X - EPS and p.x_m <= NAT_MAX_X + EPS)
  assert.is_true(p.y_m >= NAT_MIN_Y - EPS and p.y_m <= NAT_MAX_Y + EPS)
  assert.is_true(not check_arena or (math.abs(p.x_m) < HALF_W and math.abs(p.y_m) < HALF_H))
end

local function spawn_fed_sim(sx, sy, acc, color, feed_list, opts)
  opts = opts or {}
  local perm_spd = (opts.levels and opts.levels[acc] and opts.levels[acc].SPEED) or 0
  local rng = FakeRng.scripted({ float_default = opts.float_default or 0.0, int_default = opts.int_default or 1 })
  rng:push_float(0.5):push_float(H.unit_for_spawn_x(sx)):push_float(H.unit_for_spawn_y(sy))
  local x_m, tier = sx, 0
  for _, entry in ipairs(feed_list) do
    local kind = type(entry) == "table" and entry[1] or entry
    local roll = type(entry) == "table" and entry[2] or H.roll_for_pickup(kind)
    x_m = x_m + NAT_TICK * Formulas.effectiveSpeedMps(perm_spd, tier, false, false, false) / Config.TICK_RATE
    rng:push_int(roll):push_float(H.unit_for_natural_x(x_m)):push_float(H.unit_for_natural_y(sy))
    if kind == PK.SPEED_PICKUP then tier = tier + 1 end
  end
  local sim = Core.Simulation.new({ rng = rng, npc_enabled = opts.npc_enabled })
  return sim, H.spawn_all(sim, { { account_id = acc, color_index = color } }, opts.levels).snakes[1], rng
end

local function wall_death_sim(acc)
  local sim = Core.Simulation.new({ rng = H.wall_spawn_rng() })
  H.spawn_at_wall(sim, acc)
  local dead, death_t = sim:snapshot().snakes[1], SPAWN_TICK + PROT_TICKS
  H.step_to(sim, death_t)
  return sim, dead, death_t
end

local function step_until_dead(sim, max_steps, drain_each)
  local segs = #sim:snapshot().snakes[1].segments
  for _ = 1, max_steps do
    sim:step()
    local evs, snakes = drain_each and sim:drain_events() or nil, sim:snapshot().snakes
    if #snakes == 0 then return sim:snapshot().tick, segs, evs end
    segs = #snakes[1].segments
  end
  error("测试蛇未在预期步数内死亡")
end

local function stage_turret_hit(opts)
  local cast_t, y0 = 104, opts.y0 or 0
  local idx = assert(math.tointeger((cast_t - 2) / NAT_TICK))
  local caster = opts.at_cast and H.spawn_for_position_at("acc-caster", 0, y0, 0, cast_t)
    or H.spawn_for_pickup_position("acc-caster", 0, -5, 0, cast_t - 2)
  local victim = H.spawn_for_position_at("acc-victim", 6, y0, math.pi, cast_t)
  local spawns = opts.bystander ~= nil and { caster, victim, opts.bystander } or { caster, victim }
  local pickups = {
    [idx] = { roll = H.ROLLS.AUTO_TURRET, x_m = opts.at_cast and -H.BASE_STEP_M or 0, y_m = opts.at_cast and y0 or -5 },
  }
  for k, v in pairs(opts.extra_pickups or {}) do pickups[k] = v end
  local sim = Core.Simulation.new({ rng = H.build_rng(spawns, pickups, { unit_default = 0.0 }), npc_enabled = false })
  H.spawn_all(sim, spawns, opts.levels)
  H.step_to(sim, cast_t - 1)
  sim:drain_events()
  assert.is_true(H.submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.AUTO_TURRET, cast_t))
  assert.are.equal(cast_t, sim:step())
  local snap = sim:snapshot()
  local drops = H.drops_in_snapshot(snap)
  assert.are.equal(1, #drops)
  assert.is_true(sim:leave("acc-caster"))
  sim:drain_events()
  return sim, drops[1], assert(H.find_snake(snap, "acc-victim")), cast_t
end

local function drive_victim_cooldown(sim, cast_t, drop_id, deltas, per_tick)
  for k = 1, VICTIM_CD do
    local tick = cast_t + k
    local th = H.find_snake(sim:snapshot(), "acc-victim").heading_rad + deltas[k]
    assert.is_true(sim:submit("acc-victim", H.direction_message(tick, math.cos(th), math.sin(th)), tick))
    assert.are.equal(tick, sim:step())
    local snap = sim:snapshot()
    per_tick(k, assert(H.find_snake(snap, "acc-victim")), assert(H.find_pickup(snap, drop_id)), sim:drain_events())
  end
  assert.are.equal(cast_t + VICTIM_CD + 1, sim:step())
  return sim:snapshot(), sim:drain_events()
end

local function assert_single_pickup(events, drop_id, expected)
  local matched = 0
  for _, ev in ipairs(H.events_of_type(events, EV.PICKUP)) do
    if ev.pickup_id == drop_id then
      matched = matched + 1
      H.assert_fields(ev, expected)
    end
  end
  assert.are.equal(1, matched)
end

local function assert_death_drops(sim, source_id, expected_counts, total, opts)
  opts = opts or {}
  local snap, evs = sim:snapshot(), sim:drain_events()
  local drops, devs = H.drops_in_snapshot(snap), H.events_of_type(evs, EV.DROP)
  assert.are.same({ total, total }, { #drops, #devs })
  H.assert_fields(H.count_by_kind(drops), expected_counts)
  local exp = { source_entity_id = source_id, pickup_kind = opts.kind, tick = opts.tick }
  for _, ev in ipairs(devs) do H.assert_fields(ev, exp) end
  return snap, drops, evs, devs
end

local function build_wall_victim()
  local sim, dead, rng = spawn_fed_sim(85, 50, "acc-wall-drop", 5, {
    PK.SPEED_PICKUP, PK.SPEED_PICKUP, PK.SPEED_PICKUP, PK.SPEED_PICKUP, PK.FOOD5,
  }, { float_default = 0.5, npc_enabled = false })
  H.step_to(sim, 25)
  local v25 = assert(H.find_snake(sim:snapshot(), "acc-wall-drop"))
  H.step_to(sim, 32)
  local v32 = assert(H.find_snake(sim:snapshot(), "acc-wall-drop"))
  assert.are.same({ 4, 4, v25.score + Config.FOOD.Food5.SCORE },
    { v25.stat_pickup_counts.speed, v32.stat_pickup_counts.speed, v32.score })
  sim:drain_events()
  local _, segs, events = step_until_dead(sim, 600, true)
  return {
    sim = sim, rng = rng, vid = dead.entity_id,
    death = H.events_of_type(events, EV.DEATH)[1], segs = segs, events = events,
  }
end

describe("server.arena 公开门面：DropPool 阵亡掉落与生命周期", function()
  it("撞墙死亡全部爆出物内缩到自然安全线且墙边属性道具先拾取不撞墙死", function()
    local c, by_id, devs = build_wall_victim(), {}, {}
    assert.are.equal("wall", assert(c.death).cause)
    for _, p in ipairs(H.drops_in_snapshot(c.sim:snapshot())) do
      by_id[p.entity_id] = p
      assert_nat_bounds(p, true)
    end
    local f10, spd = Formulas.deathFood10DropCount(c.segs, 0), Formulas.statPickupDropCount(4)
    local ga, r, idx = math.pi * (3 - math.sqrt(5)), Config.DROP_POOL.STAT_PICKUP_SCATTER_RADIUS_M, 0
    for _, ev in ipairs(H.events_of_type(c.events, EV.DROP)) do
      if ev.source_entity_id == c.vid then
        devs[#devs + 1] = ev
        H.assert_fields(ev, { x_m = assert(by_id[ev.pickup_id]).x_m, y_m = by_id[ev.pickup_id].y_m })
        if ev.pickup_kind == PK.SPEED_PICKUP then
          idx = idx + 1
          assert.is_near(H.clamp(c.death.x_m + math.cos(idx * ga) * r, NAT_MIN_X, NAT_MAX_X), ev.x_m, EPS)
          assert.is_near(c.death.y_m + math.sin(idx * ga) * r, ev.y_m, EPS)
        end
      end
    end
    assert.are.equal(f10 + spd, #devs)
    H.assert_fields(H.count_by_kind(devs), { [PK.FOOD10] = f10, [PK.SPEED_PICKUP] = spd })

    for _, pspd in ipairs({ 0, Config.ATTRIBUTES.SPEED.MAX_BASE_TIERS }) do
      local rc = build_wall_victim()
      local rsim, eid, target = rc.sim, "acc-eater-" .. tostring(pspd), nil
      for _, p in ipairs(H.drops_in_snapshot(rsim:snapshot())) do
        if p.pickup_kind == PK.SPEED_PICKUP and (target == nil or p.x_m < target.x_m) then target = p end
      end
      target = assert(target)
      local step_m = Formulas.effectiveSpeedMps(pspd, 0, false, false, false) / Config.TICK_RATE
      local moves = PROT_TICKS + 1 + math.ceil(10 / step_m)
      local ex, st, sw = target.x_m - moves * step_m, rsim:snapshot().tick + 1, HALF_W - Config.SPAWN.BOUNDARY_MARGIN_M
      assert.is_true(ex > -sw and ex < sw)
      rc.rng:push_float(0.5):push_float(H.unit_for_spawn_x(ex)):push_float(H.unit_for_spawn_y(target.y_m))
      local e0, picked = H.spawn_all(
        rsim, { { account_id = eid, color_index = 6 } }, { [eid] = { SPEED = pspd } }, st
      ).snakes[1], false
      for _ = 1, moves + 20 do
        rsim:step()
        local snap, evs = rsim:snapshot(), rsim:drain_events()
        assert.are.same({}, H.events_of_type(evs, EV.DEATH))
        if H.find_pickup(snap, target.entity_id) == nil then
          assert_single_pickup(evs, target.entity_id, { pickup_kind = PK.SPEED_PICKUP, entity_id = e0.entity_id })
          local ea = assert(H.find_snake(snap, eid))
          assert.are.same({ 0, 0, e0.stat_pickup_counts.speed + (pspd == 0 and 1 or 0) },
            { ea.buffs.protection_ticks, ea.stat_pickup_counts.magnet, ea.stat_pickup_counts.speed })
          picked = true
          break
        end
      end
      assert.is_true(picked)
    end
  end)

  it("最低配置阵亡立即产出 1 个 Food10，快照可观察所属池与完整过期 tick", function()
    local sim, dead, death_t = wall_death_sim("acc-drop-1")
    local snap, drops, _, devs = assert_death_drops(sim, dead.entity_id, { [PK.FOOD10] = 1 }, 1, {
      kind = PK.FOOD10, tick = death_t,
    })
    local d = drops[1]
    assert.are.same({}, snap.snakes)
    H.assert_fields(d, {
      pool = PL.DROP, expires_in_ticks = DROP_LIFE, cooldown_entity_id = H.NIL, cooldown_ticks = H.NIL,
    })
    assert.is_true(math.type(d.expires_in_ticks) == "integer" and math.abs(d.x_m - HALF_W) < 5 + EPS)
    assert.is_false(pcall(function() H.find_pickup(snap, d.entity_id).expires_in_ticks = 0 end))
    H.assert_fields(devs[1], { pickup_id = d.entity_id, x_m = d.x_m, y_m = d.y_m })
  end)

  it("蛇身掉落扣除永久蛇身等级，仅计本局成长节与基础节", function()
    local sim, dead = spawn_fed_sim(80, 0, "acc-grow", 4, { PK.FOOD5, PK.FOOD5, PK.FOOD5, PK.FOOD5 }, {
      levels = { ["acc-grow"] = { SNAKE_BODY = 2 } }, int_default = H.ROLLS.FOOD5, npc_enabled = false,
    })
    assert.are.same({ Config.SCORE.INITIAL + 20, 3 }, { dead.score, #dead.segments })
    H.step_to(sim, 25)
    local s25 = sim:snapshot().snakes[1]
    assert.are.same({ Config.SCORE.INITIAL + 20 + 4 * Config.FOOD.Food5.SCORE, 5 }, { s25.score, #s25.segments })
    sim:drain_events()
    local death_t = SPAWN_TICK + PROT_TICKS
    H.step_to(sim, death_t)
    local snap, drops = assert_death_drops(
      sim, dead.entity_id, { [PK.FOOD10] = 3 }, 3, { kind = PK.FOOD10, tick = death_t }
    )
    assert.are.same({}, snap.snakes)
    for _, d in ipairs(drops) do assert.is_true(math.abs(d.x_m - HALF_W) < 6 + EPS and math.abs(d.y_m) < 6 + EPS) end
  end)

  it("局内属性道具按 min(5, floor(n * 0.5)) 爆出同类，永久强化绝不爆出", function()
    local feed = {
      { PK.SPEED_PICKUP, 651 }, { PK.SPEED_PICKUP, 700 },
      PK.SIZE_PICKUP, PK.SIZE_PICKUP, PK.SIZE_PICKUP, PK.SIZE_PICKUP,
    }
    for _ = 1, 10 do feed[#feed + 1] = PK.MAGNET_PICKUP end
    local sim, dead = spawn_fed_sim(0, 0, "acc-stat", 6, feed, {
      levels = { ["acc-stat"] = { SPEED = 3, SIZE = 2, MAGNET = 1 } }, npc_enabled = false,
    })
    H.step_to(sim, 97)
    assert.are.same({ speed = 2, size = 4, magnet = 10 }, sim:snapshot().snakes[1].stat_pickup_counts)
    sim:drain_events()
    local death_t = step_until_dead(sim, 1000, false)
    assert.is_true(death_t > 97)
    local _, drops, evs = assert_death_drops(sim, dead.entity_id, {
      [PK.FOOD10] = 1, [PK.SPEED_PICKUP] = 1, [PK.SIZE_PICKUP] = 2, [PK.MAGNET_PICKUP] = 5,
    }, 9)
    local deaths = H.events_of_type(evs, EV.DEATH)
    assert.are.equal(1, #deaths)
    H.assert_fields(deaths[1], { tick = death_t, entity_id = dead.entity_id })
    for _, d in ipairs(drops) do
      H.assert_fields(d, { cooldown_entity_id = H.NIL, cooldown_ticks = H.NIL })
      assert_nat_bounds(d)
    end
  end)

  it("阵亡时头顶 SkillPickup 原地爆出 1 件并在压墙处内缩", function()
    local sim, dead = spawn_fed_sim(80, 0, "acc-skill", 9, { { PK.INK_BOMB, 810 } })
    H.step_to(sim, 7)
    assert.are.equal(PK.INK_BOMB, sim:snapshot().snakes[1].held_skill)
    sim:drain_events()
    H.step_to(sim, SPAWN_TICK + PROT_TICKS)
    local _, drops, evs = assert_death_drops(sim, dead.entity_id, { [PK.FOOD10] = 1, [PK.INK_BOMB] = 1 }, 2)
    local death = assert(H.events_of_type(evs, EV.DEATH)[1])
    local sdrop = drops[1].pickup_kind == PK.INK_BOMB and drops[1] or drops[2]
    H.assert_fields(sdrop, {
      x_m = H.clamp(death.x_m, NAT_MIN_X, NAT_MAX_X), y_m = H.clamp(death.y_m, NAT_MIN_Y, NAT_MAX_Y),
      expires_in_ticks = DROP_LIFE,
    })
  end)

  it("掉落物 1800 tick 后过期，且与 NaturalSpawnPool 计数和补充互不影响", function()
    local sim, _, dt = wall_death_sim("acc-expire")
    local snap = sim:snapshot()
    local drops, nats = H.drops_in_snapshot(snap), H.pickups_in_pool(snap, PL.NATURAL)
    assert.are.same({ 1, math.floor(dt / NAT_TICK), DROP_LIFE }, { #drops, #nats, drops[1].expires_in_ticks })
    local drop_id = drops[1].entity_id
    for _, p in ipairs(nats) do assert.is_true(p.pickup_kind ~= PK.FOOD10 and p.expires_in_ticks == nil) end
    sim:drain_events()
    assert.is_true(sim:leave("acc-expire"))
    H.step_to(sim, dt + DROP_LIFE - 1)
    local still = assert(H.find_pickup(sim:snapshot(), drop_id))
    assert.are.same({ 1, "integer", NAT_CAP, {} }, {
      still.expires_in_ticks, math.type(still.expires_in_ticks),
      #H.pickups_in_pool(sim:snapshot(), PL.NATURAL), sim:drain_events(),
    })
    for _, target in ipairs({ dt + DROP_LIFE, dt + DROP_LIFE + NAT_TICK }) do
      H.step_to(sim, target)
      assert.are.same({ 0, NAT_CAP },
        { #H.drops_in_snapshot(sim:snapshot()), #H.pickups_in_pool(sim:snapshot(), PL.NATURAL) })
    end
  end)

  for _, lc in ipairs({
    { "存活中主动退房立即清理蛇体与局内收获且不产生任何掉落", "acc-leave", 3,
      { { PK.SPEED_PICKUP, 651 }, { PK.SPEED_PICKUP, 651 }, { PK.INK_BOMB, 810 } },
      function(sim)
        H.step_to(sim, 19)
        local b = sim:snapshot()
        assert.are.same({ 2, PK.INK_BOMB, 0 },
          { b.snakes[1].stat_pickup_counts.speed, b.snakes[1].held_skill, #H.drops_in_snapshot(b) })
      end, true },
    { "存活中主动退房同时清理已放置的 MudSwamp 且不产生掉落", "acc-mud", 7, { { PK.MUD_SWAMP, 850 } },
      function(sim)
        H.step_to(sim, 7)
        assert.are.equal(Protocol.SKILLS.MUD_SWAMP, sim:snapshot().snakes[1].held_skill)
        assert.is_true(H.submit_cast(sim, "acc-mud", 3, Protocol.SKILLS.MUD_SWAMP, 8))
        H.step_to(sim, 8)
        local c = sim:snapshot()
        assert.are.same(
          { 1, Protocol.PLACED_KINDS.MUD_SWAMP, 0 }, { #c.placed, c.placed[1].kind, #H.drops_in_snapshot(c) }
        )
        assert.is_nil(c.snakes[1].held_skill)
      end, false },
  }) do
    it(lc[1], function()
      local sim = spawn_fed_sim(0, 0, lc[2], lc[3], lc[4])
      lc[5](sim)
      sim:drain_events()
      assert.is_true(sim:leave(lc[2]))
      local left = sim:snapshot(lc[2])
      H.assert_fields(left, { snakes = {}, placed = {}, local_player = H.NIL })
      assert.are.same({ 0, {} }, { #H.drops_in_snapshot(left), H.events_of_type(sim:drain_events(), EV.DROP) })
      if lc[6] then
        assert.is_false(sim:leave(lc[2]))
        H.step_many(sim, 2)
        assert.are.equal(0, #H.drops_in_snapshot(sim:snapshot()))
        assert.are.same({}, H.events_of_type(sim:drain_events(), EV.DROP))
      end
    end)
  end

  it("DropPool 软上限 300 淘汰最早生成项且与满额自然池计数隔离", function()
    local soft_cap = Config.DROP_POOL.SOFT_CAP
    local rng = FakeRng.scripted({ float_default = 0.03, int_default = 1 })
    local sim = Core.Simulation.new({ rng = rng, npc_enabled = false })
    H.step_many(sim, NAT_TICK * NAT_CAP)
    sim:drain_events()
    local init_set, spawned_ids, seen, overflow_checks = {}, {}, {}, 0
    for _, n in ipairs(H.pickups_in_pool(sim:snapshot(), PL.NATURAL)) do init_set[n.entity_id] = true end

    local function assert_nats_intact(snap, label, excl)
      local cur = H.pickups_in_pool(snap, PL.NATURAL)
      assert.are.equal(NAT_CAP, #cur, label)
      for _, n in ipairs(cur) do
        assert.is_true(init_set[n.entity_id] and (excl == nil or excl[n.entity_id] == nil), label)
      end
    end

    local function record(snap)
      local drops = H.drops_in_snapshot(snap)
      for _, p in ipairs(drops) do
        if not seen[p.entity_id] then seen[p.entity_id], spawned_ids[#spawned_ids + 1] = true, p.entity_id end
      end
      if #drops == soft_cap and #spawned_ids > soft_cap then
        overflow_checks = overflow_checks + 1
        assert_nats_intact(snap, "软上限溢出阶段")
      end
    end

    for w = 1, 6 do
      local specs, steps = {}, 0
      for i = 1, 60 do
        specs[i] = { account_id = string.format("drop-wave-%d-%d", w, i), color_index = (i % 12) + 1 }
        rng:push_float(1.0):push_float(H.unit_for_spawn_x(-88 + math.floor((i - 1) / 20) * 6))
          :push_float(H.unit_for_spawn_y(-76 + ((i - 1) % 20) * 8))
      end
      H.spawn_all(sim, specs, nil, sim:snapshot().tick + 1)
      assert.are.equal(0, #rng.floats)
      record(sim:snapshot())
      while #sim:snapshot().snakes > 0 and steps < 130 do
        steps = steps + 1
        sim:step()
        sim:drain_events()
        record(sim:snapshot())
      end
      assert.are.equal(0, #sim:snapshot().snakes)
      for _, sp in ipairs(specs) do assert.is_true(sim:leave(sp.account_id)) end
    end

    local final_snap = sim:snapshot()
    local drops, surviving = H.drops_in_snapshot(final_snap), {}
    assert.is_true(overflow_checks >= 1 and #drops == soft_cap and #spawned_ids >= 360)
    for _, d in ipairs(drops) do
      H.assert_fields(d, { pickup_kind = PK.FOOD10, pool = PL.DROP })
      surviving[d.entity_id] = true
    end
    assert_nats_intact(final_snap, "末次满池", surviving)
    table.sort(spawned_ids)
    for i = 1, #spawned_ids do assert.are.equal(i > #spawned_ids - soft_cap, surviving[spawned_ids[i]] == true) end
  end)

  it("受击 Food10 在冷却剩 1 拍且贴脸时不拾取，第 134 拍清零、第 135 拍立即拾取同一 ID", function()
    local sim, drop, victim, cast_t = stage_turret_hit({ levels = { ["acc-victim"] = { SNAKE_BODY = 3 } } })
    local drop_id, score0 = drop.entity_id, victim.score
    H.assert_fields(drop, { cooldown_ticks = VICTIM_CD, cooldown_entity_id = victim.entity_id })
    local deltas = {
      -0.0918841, 0.1717251, 0.0161167, 0.1197697, 0.3254873, 0.1670277, 0.2351870, 0.2288775, 0.2325129,
      0.2498938, 0.2112075, 0.2189324, 0.2231557, 0.2977206, 0.2196062, 0.2108614, 0.2406596, 0.2245993,
      0.3036315, 0.2394568, 0.2693330, 0.3073536, 0.2303449, 0.2675994, 0.1829677, 0.1381852, -0.0994778,
      0.1356001, -0.2248517, -0.2305517, -0.2456792,
    }
    local snap, evs = drive_victim_cooldown(sim, cast_t, drop_id, deltas, function(k, vn, fd, tevs)
      assert.are.equal(score0, vn.score)
      if k == VICTIM_CD - 1 then
        assert.is_true(fd.cooldown_ticks == 1 and H.distance_between(vn, fd) < 0.5)
      elseif k == VICTIM_CD then
        H.assert_fields(fd, { cooldown_ticks = H.NIL, cooldown_entity_id = H.NIL })
        assert.is_true(H.distance_between(vn, fd) < 0.5)
      else
        assert.are.equal(VICTIM_CD - k, fd.cooldown_ticks)
      end
      for _, ev in ipairs(H.events_of_type(tevs, EV.PICKUP)) do assert.are_not.equal(drop_id, ev.pickup_id) end
    end)

    assert.are.same({ 0, score0 + Config.FOOD.Food10.SCORE },
      { #H.drops_in_snapshot(snap), H.find_snake(snap, "acc-victim").score })
    assert_single_pickup(evs, drop_id, { tick = 135, entity_id = victim.entity_id, pickup_kind = PK.FOOD10 })
  end)

  it("Food10 冷却期内对受害者远程磁吸不牵引，冷却归零后从 >0.5 m 距离磁吸拾取", function()
    local vx7, vy7 = H.position_at_tick(H.spawn_for_position_at("acc-victim", 6, 0, math.pi, 104), 7)
    local sim, drop, _, cast_t = stage_turret_hit({
      levels = { ["acc-victim"] = { SNAKE_BODY = 3, MAGNET = 2 } },
      extra_pickups = { [1] = { roll = H.ROLLS.GOLDEN_BELL, x_m = vx7 - 0.2, y_m = vy7 } },
    })
    local drop_id, dx0, dy0, in_range = drop.entity_id, drop.x_m, drop.y_m, 0
    local mag_r = Formulas.effectiveMagnetRadiusM(2, 0, false)
    assert.is_true(drop.cooldown_ticks > 0)
    assert.is_near(1.0, mag_r, EPS)
    local deltas = {
      0.2542540, 0.2498304, -0.0636079, -0.1861405, -0.2749943, -0.1680086, -0.2458966, -0.2707333, -0.2802522,
      -0.2346396, -0.2249930, -0.2167963, -0.2736052, -0.2556244, -0.2307854, -0.2187671, -0.2272190, -0.2853631,
      -0.2174049, -0.2094076, -0.2307739, -0.2633758, -0.2682000, -0.2440638, -0.2389378, -0.1422676, -0.1276582,
      -0.2793551, -0.0493689, 0.1635411, 0.2291598,
    }
    local after, evs = drive_victim_cooldown(sim, cast_t, drop_id, deltas, function(k, vn, fd)
      assert.is_true(k < VICTIM_CD - 1 or vn.held_skill == Protocol.SKILLS.GOLDEN_BELL)
      H.assert_fields(fd, { x_m = H.near(dx0), y_m = H.near(dy0) })
      local dist = H.distance_between(vn, fd)
      local dot = (fd.x_m - vn.x_m) * math.cos(vn.heading_rad) + (fd.y_m - vn.y_m) * math.sin(vn.heading_rad)
      if dot >= -EPS and dist <= mag_r then
        in_range = in_range + 1
        assert.is_true(dist > 0.5)
      end
      if k == VICTIM_CD then
        assert.is_near(0.75, dist, 1e-3)
        assert.is_true(dot > 0)
      end
    end)
    local va = assert(H.find_snake(after, "acc-victim"))
    local d_origin = H.distance_between(va.x_m, va.y_m, dx0, dy0)
    assert.is_true(in_range >= 1 and va.held_skill == Protocol.SKILLS.GOLDEN_BELL)
    assert.is_true(d_origin > 0.5 and d_origin < mag_r)
    assert.is_nil(H.find_pickup(after, drop_id))
    assert_single_pickup(evs, drop_id, { tick = 135, pickup_kind = PK.FOOD10 })
  end)

  it("受击 Food10 在受害者冷却期内仍可被旁观蛇远程磁吸牵引并拾取", function()
    local lvls = { ["acc-victim"] = { SNAKE_BODY = 3 }, ["acc-bystander"] = { MAGNET = 8 } }
    local brad, pull_d = -math.pi / 2, 1.95
    local stage = function(x, y, rad)
      return stage_turret_hit({
        at_cast = true, y0 = -20, levels = lvls, bystander = H.spawn_for_position_at("acc-bystander", x, y, rad, 105),
      })
    end
    local _, cal = stage(80.0, 60.0, math.pi / 2)
    local dx0, dy0 = cal.x_m, cal.y_m
    local sim, drop, v0, cast_t = stage(dx0 - pull_d * math.cos(brad), dy0 - pull_d * math.sin(brad), brad)
    local b0 = assert(H.find_snake(sim:snapshot(), "acc-bystander"))
    H.assert_fields(drop, { cooldown_entity_id = v0.entity_id, cooldown_ticks = VICTIM_CD })

    assert.are.equal(cast_t + 1, sim:step())
    local s105 = sim:snapshot()
    local tracked = assert(H.find_pickup(s105, drop.entity_id))
    assert.is_true(tracked.cooldown_entity_id == v0.entity_id and tracked.cooldown_ticks > 0)
    assert.is_near(1.0, H.distance_between(tracked.x_m, tracked.y_m, dx0, dy0), EPS)
    assert.is_near(pull_d - 1.0, H.distance_between(H.find_snake(s105, "acc-bystander"), tracked), EPS)
    assert.are.same({ v0.score, 0 },
      { H.find_snake(s105, "acc-victim").score, #H.events_of_type(sim:drain_events(), EV.PICKUP) })

    assert.are.equal(cast_t + 2, sim:step())
    local s106 = sim:snapshot()
    assert.are.same({ 0, b0.score + Config.FOOD.Food10.SCORE, v0.score }, {
      #H.drops_in_snapshot(s106), H.find_snake(s106, "acc-bystander").score, H.find_snake(s106, "acc-victim").score,
    })
    assert_single_pickup(sim:drain_events(), drop.entity_id, { entity_id = b0.entity_id, pickup_kind = PK.FOOD10 })
  end)
end)
