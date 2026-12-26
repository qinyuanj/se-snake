-- server.arena 公开门面：NPC 六档人数、待退场与补位、确定性轨迹与放置物/即用技能生命周期。
local Core = require("server.arena.api")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local FakeRng = require("tests.support.fake_rng")
local H = require("tests.support.arena_test_helpers")

local Config, EV, KIND, SK = Kernel.Config, Protocol.EVENT_TYPES, Protocol.ENTITY_KINDS, Protocol.SKILLS
local FIXED_SEED, PROT_TICKS, CLEARANCE_M = 20261220, H.SPAWN_PROTECTION_TICKS, Config.SPAWN.SNAKE_CLEARANCE_M

local function scan_match(list, pat)
  local first, n = nil, 0
  for _, row in ipairs(list) do
    local ok = true
    for k, v in pairs(pat) do
      if row[k] ~= v then
        ok = false
        break
      end
    end
    if ok then first, n = first or row, n + 1 end
  end
  return first, n
end

local function find_match(list, pat)
  return (scan_match(list, pat))
end

local function count_match(list, pat)
  return select(2, scan_match(list, pat))
end

local function join_step(sim, prefix, start_i, count, tick)
  for i = start_i, start_i + count - 1 do
    local acc = prefix .. i
    assert.is_true(sim:submit(acc, H.enter_message(1, acc .. ":enter"), tick))
    assert.is_true(sim:submit(acc, H.select_color_message(2, acc .. ":color", 1), tick))
  end
  assert.are.equal(tick, sim:step())
  return sim:snapshot()
end

local function npc_part(snap)
  local a, l = count_match(snap.snakes, { kind = KIND.NPC, leaving = false }),
    count_match(snap.snakes, { kind = KIND.NPC, leaving = true })
  return a + l, a, l
end

local function npc_id_map(snap)
  local m = {}
  for _, s in ipairs(snap.snakes) do
    if s.kind == KIND.NPC then m[s.entity_id] = s end
  end
  return m
end

local function count_deaths_in(evs, id_map)
  local n = 0
  for _, ev in ipairs(evs) do
    if ev.event_type == EV.DEATH and id_map[ev.entity_id] ~= nil then n = n + 1 end
  end
  return n
end

describe("server.arena 公开门面：NPC 数量档位与生命周期", function()
  it("无人时不生成 NPC，有真人与离场跌档时按目标档位安全补足 NPC", function()
    local idle = Core.Simulation.new({ seed = FIXED_SEED })
    H.step_many(idle, 5)
    assert.are.same({}, idle:snapshot().snakes)

    for _, c in ipairs({ { "solo-", 1, 50 }, { "edge-", 49, 50 }, { "full-", 100, 0 } }) do
      local sim = Core.Simulation.new({ seed = FIXED_SEED })
      local snap = join_step(sim, c[1], 1, c[2], 1)
      assert.are.same({ c[2], c[3] }, {
        count_match(snap.snakes, { kind = KIND.PLAYER }), count_match(snap.snakes, { kind = KIND.NPC }),
      })
      if c[2] == 1 then
        for _, s in ipairs(snap.snakes) do
          if s.kind == KIND.NPC then
            H.assert_fields(s, {
              account_id = H.NIL, leaving = false, score = Config.SCORE.INITIAL, held_skill = H.NIL,
              attributes = { speed_tier = 0, size_tier = 0, magnet_tier = 0 },
            })
            assert.are.equal(PROT_TICKS, s.buffs.protection_ticks)
          end
        end
      end
    end

    local tier = Core.Simulation.new({ seed = FIXED_SEED })
    assert.are.equal(0, count_match(join_step(tier, "tier-", 1, 90, 1).snakes, { kind = KIND.NPC }))
    for i = 81, 90 do assert.is_true(tier:leave("tier-" .. i)) end
    assert.are.equal(2, tier:step())
    local tsnap = tier:snapshot()
    assert.are.equal(80, count_match(tsnap.snakes, { kind = KIND.PLAYER }))
    assert.are.same({ 10, 10, 0 }, { npc_part(tsnap) })
  end)

  it("真人增加跨档时把多余 NPC 标记为待退场，覆盖 49/50 至 89/90 全部边界", function()
    local sim, added = Core.Simulation.new({ seed = FIXED_SEED }), 49
    assert.are.same({ 50, 50, 0 }, { npc_part(join_step(sim, "edge-", 1, 49, 1)) })
    for _, st in ipairs({ { 1, 40, 10 }, { 10, 30, 20 }, { 10, 20, 30 }, { 10, 10, 40 }, { 10, 0, 50 } }) do
      local tick = sim:snapshot().tick + 1
      assert.are.same({ 50, st[2], st[3] }, { npc_part(join_step(sim, "edge-", added + 1, st[1], tick)) })
      added = added + st[1]
    end
    for idx, b in ipairs({ { 59, 40, 10 }, { 69, 30, 20 }, { 79, 20, 30 }, { 89, 10, 40 } }) do
      local fresh = Core.Simulation.new({ seed = FIXED_SEED })
      join_step(fresh, "ub-" .. idx .. "-a-", 1, 49, 1)
      assert.are.same({ 50, b[2], b[3] }, { npc_part(join_step(fresh, "ub-" .. idx .. "-b-", 1, b[1] - 49, 2)) })
    end
  end)

  it("12 色调色板随机分配可复现，固定种子首屏 50 NPC 覆盖全部 12 色", function()
    local function collect_colors()
      local colors = {}
      for _, s in ipairs(join_step(Core.Simulation.new({ seed = FIXED_SEED }), "color-", 1, 1, 1).snakes) do
        if s.kind == KIND.NPC then colors[#colors + 1] = s.color_index end
      end
      return colors
    end
    local first, second = collect_colors(), collect_colors()
    assert.are.same(first, second)
    assert.are.equal(50, #first)
    local seen, distinct = {}, 0
    for _, c in ipairs(first) do
      assert.is_true(c >= Protocol.LIMITS.MIN_COLOR_INDEX and c <= Config.PALETTE.COLOR_COUNT)
      if not seen[c] then seen[c], distinct = true, distinct + 1 end
    end
    assert.are.equal(Config.PALETTE.COLOR_COUNT, distinct)
  end)

  it("NPC 满足安全出生边界、与真人净空、3 秒保护且可正常移动", function()
    local sim = Core.Simulation.new({ seed = FIXED_SEED })
    local snap = join_step(sim, "safe-", 1, 1, 1)
    local player, init_pos, npc_cnt = assert(find_match(snap.snakes, { kind = KIND.PLAYER })), {}, 0
    for _, s in ipairs(snap.snakes) do
      if s.kind == KIND.NPC then
        npc_cnt = npc_cnt + 1
        assert.is_true(H.boundary_dist(s) >= Config.SPAWN.BOUNDARY_MARGIN_M)
        assert.is_true(H.distance_between(s, player) >= CLEARANCE_M)
        for _, seg in ipairs(player.segments) do assert.is_true(H.distance_between(s, seg) >= CLEARANCE_M) end
        init_pos[s.entity_id] = { x_m = s.x_m, y_m = s.y_m }
      end
    end
    assert.are.equal(50, npc_cnt)
    assert.are.equal(2, sim:step())
    for _, s in ipairs(sim:snapshot().snakes) do
      if s.kind == KIND.NPC then assert.is_true(H.distance_between(s, init_pos[s.entity_id]) > 0) end
    end
    sim:drain_events()
    for tick = 3, PROT_TICKS do
      assert.are.equal(tick, sim:step())
      assert.is_nil(find_match(sim:drain_events(), { event_type = EV.DEATH }))
    end
  end)

  it("NPC 自然阵亡按 DropPool 掉落且不触发复活与榜单意图，待退场 NPC 阵亡后不再复活", function()
    local sim = Core.Simulation.new({ seed = FIXED_SEED })
    join_step(sim, "drop-", 1, 1, 1)
    sim:drain_events()
    local first_death, kills = nil, 0
    for tick = 2, PROT_TICKS + 25 do
      assert.are.equal(tick, sim:step())
      local evs = sim:drain_events()
      assert.is_true(find_match(evs, { event_type = EV.REVIVE }) == nil
        and find_match(evs, { event_type = EV.LEADERBOARD_DELTA }) == nil)
      first_death = first_death or find_match(evs, { event_type = EV.DEATH })
      kills = kills + count_match(evs, { event_type = EV.KILL })
    end
    assert.is_true(first_death ~= nil and kills > 0)

    local snap, found_drop = sim:snapshot(), false
    assert.are.equal(50, count_match(snap.snakes, { kind = KIND.NPC }))
    for _, p in ipairs(H.drops_in_snapshot(snap)) do
      if p.pickup_kind == Protocol.PICKUP_KINDS.FOOD10 and H.distance_between(p, first_death) <= 3.0 then
        found_drop = true
        break
      end
    end
    assert.is_true(found_drop)

    local pre_map, leave_tick = npc_id_map(snap), snap.tick + 1
    assert.is_true(sim:leave("drop-1"))
    assert.are.equal(leave_tick, sim:step())
    local leave_deaths, after = count_deaths_in(sim:drain_events(), pre_map), sim:snapshot()
    local alive_a, active_a, leaving_a = npc_part(after)
    assert.is_true(alive_a + leave_deaths == 50 and alive_a > 0 and active_a == 0 and alive_a == leaving_a)
    local leaving_map, died = npc_id_map(after), 0
    for tick = leave_tick + 1, leave_tick + 80 do
      assert.are.equal(tick, sim:step())
      died = died + count_deaths_in(sim:drain_events(), leaving_map)
      if died > 0 then break end
    end
    assert.is_true(died > 0 and count_match(sim:snapshot().snakes, { kind = KIND.NPC }) == alive_a - died)
  end)

  it("真人击杀 NPC 产生 KILL 归属与真人 KILLS leaderboard_delta 意图", function()
    local rng = FakeRng.scripted({ float_default = 0.5, int_default = 1, clamp_int = true })
    local sim = Core.Simulation.new({ seed = FIXED_SEED, rng = rng })
    join_step(sim, "observer-", 1, 1, 1)
    H.step_to(sim, PROT_TICKS + 1)
    local target = assert(H.find_snake_by_id(sim:snapshot(), 51))
    assert.are.equal(KIND.NPC, target.kind)
    rng:push_float(H.clamp(H.unit_for_heading(H.normalize_angle(target.heading_rad + math.pi)), 0, 1))
    rng:push_float(H.clamp(H.unit_for_spawn_x(target.x_m + math.cos(target.heading_rad) * 6.0), 0, 1))
    rng:push_float(H.clamp(H.unit_for_spawn_y(target.y_m + math.sin(target.heading_rad) * 6.0), 0, 1))
    local jt = PROT_TICKS + 2
    local killer_id = assert(H.find_snake(join_step(sim, "killer", 1, 1, jt), "killer1")).entity_id

    H.with_gm_enabled(function()
      assert.is_true(sim:submit_gm("killer1", H.gm_message(1, "grant-scalpel", "skill.grant", {
        skill = SK.SCALPEL,
      }), jt + 1))
      assert.is_true(H.submit_cast(sim, "killer1", 3, SK.SCALPEL, jt + 2, "cast-scalpel"))
      local saw_kill, saw_delta = false, false
      local kp = { event_type = EV.KILL, killer_id = killer_id, victim_id = target.entity_id }
      local dp = {
        event_type = EV.LEADERBOARD_DELTA, board = Protocol.LEADERBOARD_BOARDS.KILLS,
        account_id = "killer1", delta = 1,
      }
      sim:drain_events()
      for tick = jt + 1, jt + 40 do
        assert.are.equal(tick, sim:step())
        local evs = sim:drain_events()
        saw_kill = saw_kill or find_match(evs, kp) ~= nil
        saw_delta = saw_delta or find_match(evs, dp) ~= nil
        if saw_kill and saw_delta then break end
      end
      assert.is_true(saw_kill and saw_delta)
    end)
  end)

  it("空场、选色入场、首次补位、阵亡回补、离场退场与重进全过程的 NPC 行为与随机轨迹保持确定性一致", function()
    local function run_lifecycle()
      local sim, enc = Core.Simulation.new({ seed = FIXED_SEED }), Protocol.SnapshotEncoder.new()
      local wires, evs_all, cp, refill_d, leave_d = {}, {}, {}, 0, 0
      local function run_range(a, b, obs)
        for t = a, b do
          assert.are.equal(t, sim:step())
          wires[t] = assert(sim:write_snapshot_wire(t, obs, enc))
          local evs = sim:drain_events()
          evs_all[t] = evs
          for _, ev in ipairs(evs) do
            if ev.event_type == EV.DEATH and ev.account_id == nil then
              if t >= 8 and t <= 130 then refill_d = refill_d + 1 end
              if t >= 131 and t <= 190 then leave_d = leave_d + 1 end
            end
          end
        end
        return sim:snapshot()
      end
      assert.are.equal(0, #run_range(1, 5, nil).snakes)
      assert.is_true(sim:submit("cycle-p1", H.enter_message(1, "cycle-p1:enter"), 6))
      assert.are.same({ 0, 0, 0 }, { npc_part(run_range(6, 6, "cycle-p1")) })
      assert.is_true(sim:submit("cycle-p1", H.select_color_message(2, "cycle-p1:color", 3), 7))
      assert.are.same({ 50, 50, 0 }, { npc_part(run_range(7, 7, "cycle-p1")) })
      cp.t130 = { npc_part(run_range(8, 130, "cycle-p1")) }
      assert.is_true(sim:leave("cycle-p1"))
      cp.t190 = { npc_part(run_range(131, 190, nil)) }
      assert.is_true(sim:submit("cycle-p1", H.enter_message(3, "cycle-p1:reenter"), 191))
      assert.is_true(sim:submit("cycle-p1", H.select_color_message(4, "cycle-p1:recolor", 7), 191))
      local s220, first_npc, last_npc = run_range(191, 220, "cycle-p1"), nil, nil
      cp.t220 = { npc_part(s220) }
      for _, s in ipairs(s220.snakes) do
        if s.kind == KIND.NPC then first_npc, last_npc = first_npc or s, s end
      end
      return {
        wires = wires, events = evs_all, refill_deaths = refill_d, leaving_deaths = leave_d,
        cp = cp, first_npc = first_npc, last_npc = last_npc,
      }
    end
    local a, b = run_lifecycle(), run_lifecycle()
    assert.are.same({ a.wires, a.events, a.cp }, { b.wires, b.events, {
      t130 = { 50, 50, 0 }, t190 = { 40, 0, 40 }, t220 = { 50, 18, 32 },
    } })
    H.assert_fields(a, { refill_deaths = 4, leaving_deaths = 10 })
    H.assert_fields(a.first_npc, {
      entity_id = 52, color_index = 3, score = 15, leaving = true,
      x_m = H.near(57.171893, 1e-5), y_m = H.near(-9.561399, 1e-5), heading_rad = H.near(-0.649932, 1e-5),
    })
    H.assert_fields(a.last_npc, {
      entity_id = 77, color_index = 10, score = 13, leaving = true,
      x_m = H.near(49.856516, 1e-5), y_m = H.near(90.309915, 1e-5), heading_rad = H.near(-0.976621, 1e-5),
    })
  end)
end)

describe("server.arena.collision：放置物随阵亡与离房的生命周期", function()
  it("活跃与待退场 NPC 阵亡后其放置物均留场，只有离开房间才按所有者清理", function()
    for _, want_leaving in ipairs({ false, true }) do
      local sim, pfx = Core.Simulation.new({ seed = FIXED_SEED }), want_leaving and "leave-solo-" or "keep-"
      join_step(sim, pfx, 1, 1, 1)
      H.step_many(sim, 600)
      sim:drain_events()
      if want_leaving then
        assert.is_true(sim:leave(pfx .. "1"))
        assert.are.equal(602, sim:step())
        local _, active_a, leaving_a = npc_part(sim:snapshot())
        assert.is_true(leaving_a > 0 and active_a == 0)
      else
        join_step(sim, "keep-extra-", 1, 49, 602)
      end
      sim:drain_events()

      local observed = 0
      for tick = 603, 2000 do
        local before, owned_by = sim:snapshot(), {}
        local npc_by_id = npc_id_map(before)
        for _, p in ipairs(before.placed) do
          if (p.remaining_ticks or 0) > 5 and p.kind ~= Protocol.PLACED_KINDS.DISGUISE_MINE then
            local list = owned_by[p.owner_id] or {}
            list[#list + 1], owned_by[p.owner_id] = p.entity_id, list
          end
        end
        assert.are.equal(tick, sim:step())
        local after = sim:snapshot()
        for _, ev in ipairs(H.events_of_type(sim:drain_events(), EV.DEATH)) do
          local npc, owned = npc_by_id[ev.entity_id], owned_by[ev.entity_id]
          if npc ~= nil and npc.leaving == want_leaving and owned ~= nil then
            for _, pid in ipairs(owned) do assert.is_not_nil(H.find_placed(after, pid)) end
            observed = observed + 1
          end
        end
        if want_leaving and observed >= 1 then break end
      end
      assert.is_true(observed >= 1)
    end
  end)

  it("待退场 NPC 合法拾取即用技能后在存活期间不得施放，而活跃对照同拍立即施放", function()
    for _, c in ipairs({ { SK.DISGUISE_MINE, 990 }, { SK.GOLDEN_BELL, H.ROLLS.GOLDEN_BELL } }) do
      for _, make_leaving in ipairs({ false, true }) do
        local skill, rng = c[1], FakeRng.scripted()
        local sim = Core.Simulation.new({ seed = FIXED_SEED, rng = rng })
        join_step(sim, "solo-", 1, 1, 1)
        H.step_many(sim, 4)
        sim:drain_events()
        local snap5, a5, best_min = sim:snapshot(), nil, -1
        for _, s in ipairs(snap5.snakes) do
          if s.kind == KIND.NPC and H.boundary_dist(s) >= 20 then
            local md = math.huge
            for _, o in ipairs(snap5.snakes) do
              if o.entity_id ~= s.entity_id then md = math.min(md, H.distance_between(s, o)) end
            end
            if md >= 20 and md > best_min then a5, best_min = s, md end
          end
        end
        local id = assert(a5).entity_id
        rng:push_int(c[2])
        rng:push_float(H.clamp(H.unit_for_natural_x(a5.x_m + math.cos(a5.heading_rad) * H.BASE_STEP_M), 0, 1))
        rng:push_float(H.clamp(H.unit_for_natural_y(a5.y_m + math.sin(a5.heading_rad) * H.BASE_STEP_M), 0, 1))
        sim:step()
        sim:drain_events()
        if make_leaving then assert.is_true(sim:leave("solo-1")) end
        assert.are.equal(7, sim:step())
        local ev7, snap7 = sim:drain_events(), sim:snapshot()
        local a7 = assert(H.find_snake_by_id(snap7, id))
        local saw_c = find_match(ev7, { event_type = EV.SKILL_CAST, entity_id = id, skill = skill }) ~= nil
        local owned = count_match(snap7.placed, { owner_id = id })
        assert.is_not_nil(find_match(ev7, { event_type = EV.PICKUP, entity_id = id, pickup_kind = skill }))
        if make_leaving then
          H.assert_fields(a7, { leaving = true, held_skill = skill })
          assert.is_true(not saw_c and owned == 0 and (skill ~= SK.GOLDEN_BELL or a7.buffs.golden_bell_ticks == 0))
          assert.are.equal(8, sim:step())
          assert.is_nil(find_match(sim:drain_events(), { event_type = EV.SKILL_CAST, entity_id = id }))
          H.assert_fields(assert(H.find_snake_by_id(sim:snapshot(), id)), { leaving = true, held_skill = skill })
        else
          H.assert_fields(a7, { leaving = false, held_skill = H.NIL })
          assert.is_true(saw_c)
          if skill == SK.DISGUISE_MINE then
            assert.are.equal(1, owned)
          else
            assert.is_true(a7.buffs.golden_bell_ticks > 0)
          end
        end
      end
    end
  end)
end)
