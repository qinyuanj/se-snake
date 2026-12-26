-- R7 阶段⑧首效拍与计时边界：NPC 出生保护、金钟罩、自动炮台与伪装地雷计时起点。
local Core = require("server.arena.api")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local FakeRng = require("tests.support.fake_rng")
local H = require("tests.support.arena_test_helpers")

local Config, DevConfig, EV, SK = Kernel.Config, Kernel.DevConfig, Protocol.EVENT_TYPES, Protocol.SKILLS
local FIXED_SEED, TICK_RATE, BASE_STEP_M = 20261220, Config.TICK_RATE, H.BASE_STEP_M
local HALF_W, HALF_H, dist = Config.ARENA.WIDTH_M / 2, Config.ARENA.HEIGHT_M / 2, H.distance_between
local SAFE_MIN_X, NAT_M = -HALF_W + Config.SPAWN.BOUNDARY_MARGIN_M, Config.NATURAL_SPAWN_POOL.BOUNDARY_MARGIN_M
local GB_TICKS = assert(math.tointeger(Config.SKILLS.GoldenBell.DURATION_S * TICK_RATE))
local TURRET_TICKS = assert(math.tointeger(Config.SKILLS.AutoTurret.DURATION_S * TICK_RATE))
local MINE_TICKS = assert(math.tointeger(Config.SKILLS.DisguiseMine.DURATION_S * TICK_RATE))
local INK_FLIGHT_TICKS = assert(math.tointeger(Config.SKILLS.InkBomb.FLIGHT_S * TICK_RATE))
local INK_CAST_DIST_M, INK_RADIUS_M = Config.SKILLS.InkBomb.CAST_DISTANCE_M, Config.SKILLS.InkBomb.RADIUS_M

local function step_evs(drv)
  assert.are.equal(drv.tick + 1, drv:step())
  return drv.sim:drain_events()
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

local function new_phase8_world(roll)
  local rng = FakeRng.scripted()
  local drv = H.new_driver(Core.Simulation.new({ seed = FIXED_SEED, rng = rng, npc_enabled = true }), rng)
  drv:push_spawn(-80, -80, 0)
  drv:spawn("r7-world-anchor", 1, 1)
  step_evs(drv)
  local snap1 = drv.sim:snapshot()
  for _ = 2, 5 do step_evs(drv) end
  local snap5, best, best_d = drv.sim:snapshot(), nil, -1
  for _, s in ipairs(snap5.snakes) do
    if s.kind == Protocol.ENTITY_KINDS.NPC and H.boundary_dist(s) >= 20 then
      local min_d = math.huge
      for _, o in ipairs(snap5.snakes) do
        if o.entity_id ~= s.entity_id then min_d = math.min(min_d, dist(s, o)) end
      end
      if min_d >= 20 and min_d > best_d then best, best_d = s, min_d end
    end
  end
  local npc_id = assert(best).entity_id
  assert.is_not_nil(H.find_snake_by_id(snap1, npc_id))
  if roll ~= nil then
    local dx = H.clamp(best.x_m + math.cos(best.heading_rad) * BASE_STEP_M, -HALF_W + NAT_M, HALF_W - NAT_M)
    local dy = H.clamp(best.y_m + math.sin(best.heading_rad) * BASE_STEP_M, -HALF_H + NAT_M, HALF_H - NAT_M)
    drv:push_natural(dx, dy, roll)
  end
  return drv, npc_id
end

local function probe_npc(roll, ticks, skill_filter)
  local drv, npc_id = new_phase8_world(roll)
  local pos, wanted, cast_tick = {}, { [ticks[1]] = true, [ticks[2]] = true }, nil
  while drv.tick < ticks[2] do
    local evs = step_evs(drv)
    local cev = skill_filter ~= nil and find_match(evs, {
      event_type = EV.SKILL_CAST, entity_id = npc_id, skill = skill_filter,
    }) or nil
    if cev ~= nil then cast_tick = cev.tick end
    if wanted[drv.tick] then
      local npc = assert(H.find_snake_by_id(drv.sim:snapshot(), npc_id))
      pos[drv.tick] = { x = npc.x_m, y = npc.y_m }
    end
  end
  return npc_id, pos, cast_tick
end

local function run_ink_on_npc(roll, buff_key, settle_tick, probe_pos)
  local drv, npc_id = new_phase8_world(roll)
  local cast_tick, cid, saw_cast, pre_ticks, before_pos = settle_tick - INK_FLIGHT_TICKS, nil, false, nil, nil
  local tx, ty, proj_rem, death = nil, nil, nil, nil
  for t = drv.tick + 1, settle_tick do
    if t == cast_tick - 1 then
      local sx, heading = probe_pos.x - INK_CAST_DIST_M - BASE_STEP_M, 0
      if sx < SAFE_MIN_X + 1 then sx, heading = probe_pos.x + INK_CAST_DIST_M + BASE_STEP_M, math.pi end
      drv:push_spawn(sx, probe_pos.y, heading)
      drv:spawn("r7-ink-caster", 3, t)
      drv:gm("r7-ink-caster", "skill.grant", { skill = SK.INK_BOMB }, t)
    elseif t == cast_tick then
      drv:cast("r7-ink-caster", SK.INK_BOMB, t)
    end
    local evs = step_evs(drv)
    if t == cast_tick - 1 then cid = assert(H.find_snake(drv.sim:snapshot(), "r7-ink-caster")).entity_id end
    if find_match(evs, { event_type = EV.SKILL_CAST, skill = SK.INK_BOMB, entity_id = cid }) then saw_cast = true end
    if t == settle_tick - 1 then
      local snap = drv.sim:snapshot()
      local npc = assert(H.find_snake_by_id(snap, npc_id))
      local proj = assert(find_match(snap.projectiles, { kind = Protocol.PROJECTILE_KINDS.INK_BOMB, owner_id = cid }))
      pre_ticks, before_pos = npc.buffs[buff_key], { x = npc.x_m, y = npc.y_m }
      tx, ty, proj_rem = proj.target_x_m, proj.target_y_m, proj.remaining_ticks
    elseif t == settle_tick then
      death = find_match(evs, { event_type = EV.DEATH, entity_id = npc_id, killer_id = cid })
    end
  end
  local snap = drv.sim:snapshot()
  local npc_after = H.find_snake_by_id(snap, npc_id)
  return {
    npc_id = npc_id, saw_cast = saw_cast, pre_ticks = pre_ticks, alive_after = npc_after ~= nil,
    npc_after = npc_after, death = death, proj_rem = proj_rem, tx = tx, ty = ty, before_pos = before_pos,
    bomb_present = find_match(snap.projectiles, { kind = Protocol.PROJECTILE_KINDS.INK_BOMB, owner_id = cid }) ~= nil,
  }
end

local function assert_ink_boundary(inside, outside, buff_key)
  H.assert_fields(inside, {
    saw_cast = true, pre_ticks = 2, proj_rem = 1, bomb_present = false, alive_after = true, death = H.NIL,
  }, "有效末拍免疫")
  assert.is_true(dist(inside.npc_after.x_m, inside.npc_after.y_m, inside.tx, inside.ty) <= INK_RADIUS_M - 0.5)
  if buff_key == "golden_bell_ticks" then assert.are.equal(1, inside.npc_after.buffs.golden_bell_ticks) end
  H.assert_fields(outside, {
    saw_cast = true, pre_ticks = 1, proj_rem = 1, bomb_present = false, alive_after = false,
  }, "失效首拍解除")
  assert.are.equal(Protocol.DEATH_CAUSES.INK_BOMB, assert(outside.death).cause)
  if buff_key == "golden_bell_ticks" then
    assert.is_true(dist(outside.before_pos.x, outside.before_pos.y, outside.tx, outside.ty) <= INK_RADIUS_M)
  end
end

local function track_phase8_placed(roll, skill, kind, end_tick, on_tick)
  local drv, npc_id = new_phase8_world(roll)
  local cast_tick, placed_id, expires = nil, nil, {}
  for t = 6, end_tick do
    local evs = step_evs(drv)
    local cev = find_match(evs, { event_type = EV.SKILL_CAST, entity_id = npc_id, skill = skill })
    if cev ~= nil then cast_tick = cev.tick end
    if placed_id ~= nil then
      local eev = find_match(evs, { event_type = EV.SKILL_EXPIRE, entity_id = placed_id })
      if eev ~= nil then expires[#expires + 1] = eev.tick end
    end
    if t == 7 then
      assert.are.equal(7, cast_tick)
      placed_id = assert(find_match(drv.sim:snapshot().placed, { owner_id = npc_id, kind = kind })).entity_id
    end
    on_tick(t, drv.sim:snapshot(), placed_id, expires)
  end
end

describe("R7 阶段⑧首效拍与计时边界", function()
  local original_gm

  before_each(function()
    original_gm = DevConfig.GM_ENABLED
    DevConfig.GM_ENABLED = true
  end)

  after_each(function()
    DevConfig.GM_ENABLED = original_gm
  end)

  it("NPC 第 1 拍阶段⑧出生的 3 秒出生保护覆盖第 2～91 拍并在第 92 拍解除", function()
    local last_t = 1 + H.SPAWN_PROTECTION_TICKS
    local _, pos = probe_npc(nil, { last_t, last_t + 1 }, nil)
    assert_ink_boundary(run_ink_on_npc(nil, "protection_ticks", last_t, pos[last_t]),
      run_ink_on_npc(nil, "protection_ticks", last_t + 1, pos[last_t + 1]), "protection_ticks")
  end)

  it("NPC 阶段⑧释放的金钟罩在第 300 拍免疫阶段⑨墨汁炸弹并在第 301 拍解除", function()
    local last_t = 7 + GB_TICKS
    local npc_id, pos, cast_tick = probe_npc(H.ROLLS.GOLDEN_BELL, { last_t, last_t + 1 }, SK.GOLDEN_BELL)
    assert.are.equal(7, cast_tick)
    local inside = run_ink_on_npc(H.ROLLS.GOLDEN_BELL, "golden_bell_ticks", last_t, pos[last_t])
    assert.are.equal(npc_id, inside.npc_id)
    assert_ink_boundary(inside, run_ink_on_npc(H.ROLLS.GOLDEN_BELL, "golden_bell_ticks", last_t + 1, pos[last_t + 1]),
      "golden_bell_ticks")
  end)

  it("NPC 阶段⑧放置的自动炮台拥有完整 900 个有效拍寿命并在首个失效拍移除", function()
    local last_a, first_in = 7 + TURRET_TICKS, 8 + TURRET_TICKS
    track_phase8_placed(H.ROLLS.AUTO_TURRET, SK.AUTO_TURRET, Protocol.PLACED_KINDS.AUTO_TURRET, first_in,
      function(t, snap, id, expires)
        if t == 7 or t == 8 then
          local p = assert(H.find_placed(snap, id))
          H.assert_fields(p, { remaining_ticks = TURRET_TICKS, cooldown_ticks = t == 7 and 0 or 8 })
        elseif t == last_a then
          assert.is_true(assert(H.find_placed(snap, id)).remaining_ticks == 1 and #expires == 0)
        elseif t == first_in then
          assert.is_nil(H.find_placed(snap, id))
          assert.are.same({ first_in }, expires)
        end
      end
    )
  end)

  it("NPC 阶段⑧放置的伪装地雷计时从首个有效拍起推进", function()
    track_phase8_placed(H.ROLLS.DISGUISE_MINE, SK.DISGUISE_MINE, Protocol.PLACED_KINDS.DISGUISE_MINE, 9,
      function(t, snap, id, expires)
        assert.are.same({}, expires)
        if t == 7 or t == 8 then assert.are.equal(MINE_TICKS, assert(H.find_placed(snap, id)).remaining_ticks) end
        if t == 9 then assert.are.equal(MINE_TICKS - 1, assert(H.find_placed(snap, id)).remaining_ticks) end
      end
    )
  end)
end)
