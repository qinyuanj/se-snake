-- R5 技能与放置物节拍边界回归：炮台/地雷到期拍、待退场 NPC 触雷与阶段⑧金钟罩时长。
local Core = require("server.arena.api")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local FakeRng = require("tests.support.fake_rng")
local H = require("tests.support.arena_test_helpers")

local Config, DevConfig, EV, SK = Kernel.Config, Kernel.DevConfig, Protocol.EVENT_TYPES, Protocol.SKILLS
local FIXED_SEED, TICK_RATE, BASE_STEP_M = 20261220, Config.TICK_RATE, H.BASE_STEP_M
local MAX_TURN_RAD = math.rad(Config.MOVEMENT.TURN_RATE_DEG_PER_S) / TICK_RATE
local BASE_RADIUS_M, PLACE_BEHIND_M = Config.SNAKE.BASE_COLLISION_RADIUS_M, Config.SKILLS.DisguiseMine.PLACE_BEHIND_M
local HALF_W, HALF_H, dist = Config.ARENA.WIDTH_M / 2, Config.ARENA.HEIGHT_M / 2, H.distance_between
local MINE_TICKS = assert(math.tointeger(Config.SKILLS.DisguiseMine.DURATION_S * TICK_RATE))
local TURRET_TICKS = assert(math.tointeger(Config.SKILLS.AutoTurret.DURATION_S * TICK_RATE))
local GB_TICKS = assert(math.tointeger(Config.SKILLS.GoldenBell.DURATION_S * TICK_RATE))

local function make_driver(npc_enabled)
  local rng = FakeRng.scripted()
  return H.new_driver(Core.Simulation.new({ seed = FIXED_SEED, rng = rng, npc_enabled = npc_enabled }), rng)
end

local function step_one(drv)
  assert.are.equal(drv.tick + 1, drv:step())
  return drv.sim:snapshot(), drv.sim:drain_events()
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

local function homing_steps(x, y, h, mx, my)
  for n = 1, 300 do
    h = H.normalize_angle(h + H.clamp(H.normalize_angle(math.atan(my - y, mx - x) - h), -MAX_TURN_RAD, MAX_TURN_RAD))
    x, y = x + math.cos(h) * BASE_STEP_M, y + math.sin(h) * BASE_STEP_M
    if dist(x, y, mx, my) <= BASE_RADIUS_M then return n end
  end
  return 999
end

local function is_clean(s, min_b)
  local b = s.buffs
  return s.in_use ~= false and b.protection_ticks == 0 and b.golden_bell_ticks == 0 and b.speed_boots_ticks == 0
    and b.giantize_ticks == 0 and b.mud_slowed == false and s.attributes.size_tier == 0
    and (min_b == nil or H.boundary_dist(s) >= min_b)
end

local function min_dist_in(list, snake, skip_id)
  local best = math.huge
  for _, item in ipairs(list) do
    if item.entity_id ~= skip_id then best = math.min(best, dist(item, snake)) end
  end
  return best
end

local function find_isolated_npc(snap, min_b, min_sep, ref, filter_fn)
  local best, best_sc = nil, ref ~= nil and math.huge or -1
  for _, s in ipairs(snap.snakes) do
    if s.kind == Protocol.ENTITY_KINDS.NPC and H.boundary_dist(s) >= min_b and (filter_fn == nil or filter_fn(s)) then
      local sep = min_dist_in(snap.snakes, s, s.entity_id)
      if sep >= min_sep and (ref == nil or min_dist_in(snap.pickups, s) >= min_sep) then
        local sc = ref ~= nil and dist(ref, s) or sep
        if (ref ~= nil and sc < best_sc) or (ref == nil and sc > best_sc) then best, best_sc = s, sc end
      end
    end
  end
  return best
end

local function spawn_pair(ca, va, cx, cy, ch, vx, vy, vh, skill)
  local drv = make_driver(false)
  drv:push_spawn(cx, cy, ch)
  drv:push_spawn(vx, vy, vh)
  drv:spawn(ca, 1, 1)
  drv:spawn(va, 2, 1)
  local snap1 = step_one(drv)
  drv:gm(ca, "immortal.on", { value = 300 }, 2)
  drv:gm(ca, "skill.grant", { skill = skill }, 2)
  return drv, snap1, H.find_snake(snap1, ca).entity_id, H.find_snake(snap1, va).entity_id
end

describe("R5技能与放置物节拍边界", function()
  local original_flag

  before_each(function()
    original_flag = DevConfig.GM_ENABLED
    DevConfig.GM_ENABLED = true
  end)

  after_each(function()
    DevConfig.GM_ENABLED = original_flag
  end)

  it("R5炮台到期边界：AutoTurret 第 899 拍后到期拍不再打出第 121 枪并按时移除", function()
    local drv, prev, cid, vid = spawn_pair("r5-turret-caster", "r5-turret-victim", 0, 0, 0, 8, 0, 0, SK.AUTO_TURRET)
    drv:gm("r5-turret-victim", "score.set", { value = 300 }, 2)
    drv:cast("r5-turret-caster", SK.AUTO_TURRET, 3)

    local exp_t, tid, tx0, ty0 = 3 + TURRET_TICKS, nil, nil, nil
    local hits, last_hit, last_cd, last_rem, exp_hits, exp_evs, removed = 0, nil, nil, nil, 0, {}, false
    for t = 2, exp_t do
      if t > 3 and t % 60 == 0 and t < exp_t then drv:gm("r5-turret-victim", "score.set", { value = 300 }, t) end
      local v, c = H.find_snake_by_id(prev, vid), H.find_snake_by_id(prev, cid)
      if t <= 3 and v ~= nil then
        drv:dir("r5-turret-victim", -1, 0, t)
      elseif v ~= nil and tx0 ~= nil then
        local ang = math.atan(v.y_m - ty0, v.x_m - tx0) + 0.85
        drv:dir("r5-turret-victim", tx0 + 2.5 * math.cos(ang) - v.x_m, ty0 + 2.5 * math.sin(ang) - v.y_m, t)
      end
      if c ~= nil and t > 3 then drv:dir("r5-turret-caster", -1, -1, t) end
      local snap, evs = step_one(drv)
      if t == 3 then
        assert.are.equal(1, #snap.placed)
        tid, tx0, ty0 = snap.placed[1].entity_id, snap.placed[1].x_m, snap.placed[1].y_m
      end
      if find_match(evs, { event_type = EV.SKILL_HIT, skill = SK.AUTO_TURRET, victim_id = vid }) then
        if t == exp_t then
          exp_hits = exp_hits + 1
        elseif t > 3 then
          hits, last_hit = hits + 1, t
        end
      end
      local eev = t == exp_t and find_match(evs, { event_type = EV.SKILL_EXPIRE }) or nil
      if eev ~= nil then exp_evs[#exp_evs + 1] = eev end
      if t == exp_t - 1 then
        assert.are.equal(1, #snap.placed)
        last_cd, last_rem = snap.placed[1].cooldown_ticks, snap.placed[1].remaining_ticks
      elseif t == exp_t then
        removed = #snap.placed == 0
      end
      prev = snap
    end

    assert.is_true(last_cd ~= nil and last_cd <= 1 and last_rem == 1 and removed)
    assert.is_true(hits >= 80 and last_hit ~= nil and exp_t - last_hit <= 8)
    assert.is_true(exp_hits == 0 and #exp_evs == 1 and exp_evs[1].entity_id == tid)
  end)

  local function run_mine_touch(target_tick)
    local first_run = nil
    for _, radius in ipairs({ 24, 30, 20, 36 }) do
      for _, gain in ipairs({ 0.6, 0.5, 0.7, 0.4, 0.8, 0.9, 0.3 }) do
        local drv, prev, cid, vid = spawn_pair(
          "r5-mine-caster", "r5-mine-victim", -40, -40, 0, 40, 40, math.pi, SK.DISGUISE_MINE
        )
        local mine_id, mx, my, death_ev, final_dist, touch_t = nil, nil, nil, nil, nil, nil
        local mine_hits, exp_ticks, clean, alive_end, committed = {}, {}, true, false, false
        for t = 2, target_tick do
          local c, v = H.find_snake_by_id(prev, cid), H.find_snake_by_id(prev, vid)
          if c ~= nil then
            drv:dir("r5-mine-caster", t <= 20 and 1 or -1, t <= 20 and 0 or -1, t)
            if t == 20 then drv:cast("r5-mine-caster", SK.DISGUISE_MINE, t) end
          end
          if v ~= nil and t > 20 and mx ~= nil then
            if t > 100 and not is_clean(v) then clean = false end
            local dx, dy
            if committed or prev.tick + homing_steps(v.x_m, v.y_m, v.heading_rad, mx, my) >= target_tick then
              committed, dx, dy = true, mx - v.x_m, my - v.y_m
            else
              local ang = math.atan(v.y_m - my, v.x_m - mx) + gain
              dx, dy = mx + radius * math.cos(ang) - v.x_m, my + radius * math.sin(ang) - v.y_m
            end
            drv:dir("r5-mine-victim", dx, dy, t)
          end
          local snap, evs = step_one(drv)
          if t == 20 then
            assert.are.equal(1, #snap.placed)
            mine_id, mx, my = snap.placed[1].entity_id, snap.placed[1].x_m, snap.placed[1].y_m
          end
          local va = H.find_snake_by_id(snap, vid)
          if touch_t == nil and t > 20 and mx ~= nil and va ~= nil
            and dist(va.x_m, va.y_m, mx, my) <= BASE_RADIUS_M
          then
            touch_t = t
          end
          local hit = find_match(evs, { event_type = EV.SKILL_HIT, skill = SK.DISGUISE_MINE, victim_id = vid })
          if hit ~= nil then mine_hits[#mine_hits + 1], touch_t = hit.tick, touch_t or hit.tick end
          local dev = find_match(evs, { event_type = EV.DEATH, entity_id = vid })
          if dev ~= nil then death_ev = { tick = dev.tick, cause = dev.cause } end
          local exp = find_match(evs, { event_type = EV.SKILL_EXPIRE, entity_id = mine_id })
          if exp ~= nil then exp_ticks[#exp_ticks + 1] = exp.tick end
          if t == target_tick then
            alive_end, final_dist = va ~= nil, va ~= nil and dist(va.x_m, va.y_m, mx, my) or nil
          end
          prev = snap
        end
        local run = {
          touch_tick = touch_t, mine_hits = mine_hits, death_event = death_ev,
          expire_ticks = exp_ticks, clean = clean, alive_end = alive_end, final_dist = final_dist,
        }
        first_run = first_run or run
        if run.touch_tick == target_tick and run.clean then return run end
      end
    end
    error("地雷夹具未触达 target=" .. tostring(target_tick) .. " observed=" .. tostring(first_run.touch_tick))
  end

  it("R5地雷到期边界：60s 最后一有效拍触雷仍引爆，第 1800 拍到期拍触雷不再引爆且按时到期", function()
    local last_v, exp_t = 20 + MINE_TICKS - 1, 20 + MINE_TICKS
    H.assert_fields(run_mine_touch(last_v), {
      clean = true, mine_hits = { last_v }, alive_end = false, expire_ticks = {},
      death_event = { tick = last_v, cause = Protocol.DEATH_CAUSES.DISGUISE_MINE },
    }, "最后有效拍触雷对照")
    local b = run_mine_touch(exp_t)
    H.assert_fields(b, { clean = true, mine_hits = {}, alive_end = true, expire_ticks = { exp_t } }, "到期拍触雷边界")
    assert.is_true(b.final_dist ~= nil and b.final_dist <= BASE_RADIUS_M + 1e-6)
  end)

  local function try_mine_on_leaving(drv, acc, cid, want_leaving, max_ticks)
    local attempts, min_dist, snap = 0, math.huge, drv.sim:snapshot()
    while drv.tick < max_ticks and attempts < 8 do
      local caster = assert(H.find_snake_by_id(snap, cid))
      local target = find_isolated_npc(snap, 12, 6, caster, function(s)
        return s.leaving == want_leaving and is_clean(s, 12)
      end)
      if target == nil then
        drv:dir(acc, -caster.x_m, -caster.y_m, drv.tick + 1)
        snap = step_one(drv)
      else
        attempts = attempts + 1
        local tid, mine_id, cast_done = target.entity_id, nil, false
        for t = drv.tick + 1, math.min(max_ticks, drv.tick + 80) do
          local cn, tn = H.find_snake_by_id(snap, cid), H.find_snake_by_id(snap, tid)
          if cn == nil or tn == nil then break end
          if not cast_done then
            local lx, ly = tn.x_m + math.cos(tn.heading_rad) * 1.5, tn.y_m + math.sin(tn.heading_rad) * 1.5
            drv:dir(acc, lx - cn.x_m, ly - cn.y_m, t)
            local mx = H.clamp(cn.x_m - math.cos(cn.heading_rad) * PLACE_BEHIND_M, -HALF_W, HALF_W)
            local my = H.clamp(cn.y_m - math.sin(cn.heading_rad) * PLACE_BEHIND_M, -HALF_H, HALF_H)
            if dist(mx, my, tn.x_m, tn.y_m) <= 2.5 then
              drv:gm(acc, "skill.grant", { skill = SK.DISGUISE_MINE }, t)
              drv:cast(acc, SK.DISGUISE_MINE, t)
              cast_done = true
            end
          else
            drv:dir(acc, -cn.x_m, -cn.y_m, t)
          end
          local after, evs = step_one(drv)
          snap = after
          local ta, mp = H.find_snake_by_id(after, tid), find_match(after.placed, {
            kind = Protocol.PLACED_KINDS.DISGUISE_MINE, owner_id = cid,
          })
          if cast_done and ta ~= nil and mp ~= nil then min_dist = math.min(min_dist, dist(mp, ta)) end
          local cast_ev = find_match(evs, { event_type = EV.SKILL_CAST, entity_id = cid, skill = SK.DISGUISE_MINE })
          if cast_ev ~= nil and mp ~= nil then mine_id = mp.entity_id end
          if find_match(evs, { event_type = EV.SKILL_HIT, skill = SK.DISGUISE_MINE, victim_id = tid }) then
            assert.is_nil(H.find_snake_by_id(after, tid))
            return true, 0
          end
          if (not is_clean(tn, 12) and not tn.leaving)
            or (cast_done and mine_id ~= nil and H.find_placed(after, mine_id) == nil)
          then
            break
          end
        end
      end
    end
    return false, min_dist
  end

  it("R5地雷与待退场 NPC：敌方待退场 NPC 触碰伪装地雷同样引爆击杀，不享触雷豁免", function()
    local drv = make_driver(true)
    drv:push_spawn(0, 0, 0)
    drv:spawn("r5-leave-caster", 1, 1)
    local snap = step_one(drv)
    local cid = H.find_snake(snap, "r5-leave-caster").entity_id
    drv:gm("r5-leave-caster", "immortal.on", { value = 300 }, 2)
    drv:gm("r5-leave-caster", "attr.speed.max", {}, 2)
    for t = 2, 95 do
      local c = H.find_snake_by_id(snap, cid)
      if c ~= nil then
        local ang = math.atan(c.y_m, c.x_m) + 0.35
        drv:dir("r5-leave-caster", math.cos(ang) * 20 - c.x_m, math.sin(ang) * 20 - c.y_m, t)
      end
      snap = step_one(drv)
    end
    local ok_ctrl, dist_ctrl = try_mine_on_leaving(drv, "r5-leave-caster", cid, false, 260)
    assert.is_true(ok_ctrl and dist_ctrl <= BASE_RADIUS_M)
    for i = 2, 50 do drv:spawn("r5-extra-player-" .. i, (i % 12) + 1, drv.tick + 1) end
    local after_add = step_one(drv)
    assert.is_not_nil(find_match(after_add.snakes, { kind = Protocol.ENTITY_KINDS.NPC, leaving = true }))
    local ok_lv, dist_lv = try_mine_on_leaving(drv, "r5-leave-caster", cid, true, after_add.tick + 900)
    assert.is_true(ok_lv and dist_lv <= BASE_RADIUS_M)
  end)

  it("R5 NPC 金钟罩时长：阶段⑧拾取即放的 10s 金钟罩在第 300 拍仍免伤、第 301 拍解除", function()
    local drivers, fire_r = {}, Config.SKILLS.FireRing.RADIUS_M
    for i = 1, 3 do
      local drv = make_driver(true)
      drv:spawn("r5-gb-caster", 3, 1)
      step_one(drv)
      drv:gm("r5-gb-caster", "immortal.on", { value = 300 }, 2)
      drv:gm("r5-gb-caster", "attr.speed.max", {}, 2)
      for _ = 2, 5 do step_one(drv) end
      drivers[i] = drv
    end
    local best = assert(find_isolated_npc(drivers[1].sim:snapshot(), 20, 20))
    local npc_id, tx, ty = best.entity_id, best.x_m + math.cos(best.heading_rad) * BASE_STEP_M,
      best.y_m + math.sin(best.heading_rad) * BASE_STEP_M
    for _, drv in ipairs(drivers) do
      drv:push_natural(tx, ty, H.ROLLS.GOLDEN_BELL)
      step_one(drv)
      local _, ev7 = step_one(drv)
      local p_ev = find_match(ev7, { event_type = EV.PICKUP, entity_id = npc_id, pickup_kind = SK.GOLDEN_BELL })
      local c_ev = find_match(ev7, { event_type = EV.SKILL_CAST, entity_id = npc_id, skill = SK.GOLDEN_BELL })
      assert.is_true(p_ev ~= nil and c_ev ~= nil)
    end

    for _, c in ipairs({ { 1, 7 + GB_TICKS - 1, false }, { 2, 7 + GB_TICKS, false }, { 3, 7 + GB_TICKS + 1, true } }) do
      local drv = drivers[c[1]]
      local before = drv.sim:snapshot()
      local cid, npc_death, cast_tick, d = H.find_snake(before, "r5-gb-caster").entity_id, nil, nil, nil
      for t = 8, c[2] do
        local npc, caster = H.find_snake_by_id(before, npc_id), H.find_snake(before, "r5-gb-caster")
        if t == c[2] then d = dist(assert(caster), assert(npc)) end
        if npc ~= nil and caster ~= nil then drv:dir("r5-gb-caster", npc.x_m - caster.x_m, npc.y_m - caster.y_m, t) end
        if t == c[2] - 1 then drv:gm("r5-gb-caster", "skill.grant", { skill = SK.FIRE_RING }, t) end
        if t == c[2] then drv:cast("r5-gb-caster", SK.FIRE_RING, t) end
        local after, evs = step_one(drv)
        before = after
        local cev = find_match(evs, { event_type = EV.SKILL_CAST, entity_id = cid, skill = SK.FIRE_RING })
        if cev ~= nil then cast_tick = cev.tick end
        local dev = find_match(evs, { event_type = EV.DEATH, entity_id = npc_id })
        if dev ~= nil then npc_death = { tick = dev.tick, cause = dev.cause } end
      end
      local alive = H.find_snake_by_id(drv.sim:snapshot(), npc_id) ~= nil
      assert.is_true(cast_tick == c[2] and d <= fire_r - 0.5 and alive == (not c[3]))
      if c[3] then
        assert.are.same({ tick = c[2], cause = Protocol.DEATH_CAUSES.FIRE_RING }, npc_death)
      else
        assert.is_nil(npc_death)
      end
    end
  end)
end)
