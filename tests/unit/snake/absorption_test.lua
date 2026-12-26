local Core = require("tests.support.player_core")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local FakeRng = require("tests.support.fake_rng")
local H = require("tests.support.arena_test_helpers")

local Config, Formulas = Kernel.Config, Kernel.Formulas
local SKILLS, KINDS, EVENTS = Protocol.SKILLS, Protocol.PICKUP_KINDS, Protocol.EVENT_TYPES
local ROLLS, near, assert_fields = H.ROLLS, H.near, H.assert_fields

local SPAWN_TICK, NAT_INT, BASE_STEP_M = H.SPAWN_TICK, H.NATURAL_SPAWN_INTERVAL_TICKS, H.BASE_STEP_M
local EPSILON, COLLISION_OFFSET_M = H.EPSILON, 0.3

local function step_to(sim, tick)
  assert.are.equal(tick, H.step_to(sim, tick))
end

local function spawn_hero(sim, perm)
  H.spawn_all(sim, { { account_id = "acc-1", color_index = 5 } }, perm and { ["acc-1"] = perm } or nil)
  return sim:snapshot().snakes[1]
end

local function make_hero_sim(pickups, perm, rng_opts)
  local hero = { account_id = "acc-1", color_index = 5, x_m = 0, y_m = 0, heading_rad = 0 }
  local sim = Core.Simulation.new({ rng = H.build_rng({ hero }, pickups, rng_opts) })
  return sim, spawn_hero(sim, perm)
end

local function at_x(tick)
  return tick * BASE_STEP_M + COLLISION_OFFSET_M
end

local function project_straight(x0, y0, rad, moves)
  return x0 + math.cos(rad) * BASE_STEP_M * moves, y0 + math.sin(rad) * BASE_STEP_M * moves
end

local function project_by_speed(x0, y0, rad, speed_fn, target_tick)
  local x, y = x0, y0
  for tick = SPAWN_TICK + 1, target_tick do
    local s = speed_fn(tick) / Config.TICK_RATE
    x, y = x + math.cos(rad) * s, y + math.sin(rad) * s
  end
  return x, y
end

local function find_id_near(pickups, x_m, y_m, tol)
  local eps = tol or EPSILON
  for _, p in ipairs(pickups) do
    if math.abs(p.x_m - x_m) < eps and math.abs(p.y_m - y_m) < eps then return p.entity_id end
  end
  return nil
end

describe("server.arena 公开门面：吸附拾取与 Food 积分成长", function()
  it("初始 10 分且 R=0 时仅在蛇头碰撞范围内拾取 Food1 并从自然池移除", function()
    local px = NAT_INT * BASE_STEP_M + 1.3
    local sim, born = make_hero_sim({ { roll = ROLLS.FOOD1, x_m = px, y_m = 0 } })
    assert.is_true(born.score == Config.SCORE.INITIAL and #born.segments == Formulas.segmentsFromScore(born.score))
    step_to(sim, NAT_INT)
    assert_fields(sim:snapshot().pickups[1], { pickup_kind = KINDS.FOOD1, x_m = near(px) })
    step_to(sim, NAT_INT + 3)
    assert.is_true(#sim:snapshot().pickups == 1 and sim:snapshot().snakes[1].score == Config.SCORE.INITIAL)
    step_to(sim, NAT_INT + 4)
    local snap = sim:snapshot()
    assert.is_true(#snap.pickups == 0 and #snap.snakes[1].segments == 1)
    assert.are.equal(Config.SCORE.INITIAL + Config.FOOD.Food1.SCORE, snap.snakes[1].score)
  end)

  it("拾取 Food3/Food5 按配置增分，跨 10 分进位同步新增蛇身节并与快照一致", function()
    local sim = make_hero_sim({
      { roll = ROLLS.FOOD3, x_m = at_x(6), y_m = 0 },
      { roll = ROLLS.FOOD5, x_m = at_x(12), y_m = 0 },
      { roll = ROLLS.FOOD1, x_m = at_x(18), y_m = 0 },
      { roll = ROLLS.FOOD1, x_m = at_x(24), y_m = 0 },
    })
    for _, step_exp in ipairs({ { 7, 13, 1 }, { 13, 18, 1 }, { 19, 19, 1 }, { 25, 20, 2 } }) do
      step_to(sim, step_exp[1])
      local s = sim:snapshot().snakes[1]
      assert.is_true(s.score == step_exp[2] and #s.segments == step_exp[3])
      assert.are.equal(Formulas.segmentsFromScore(s.score), #s.segments)
    end
    local final = sim:snapshot()
    local snake, spacing = final.snakes[1], Formulas.effectiveFollowSpacingM(0, 0, false)
    for i, seg in ipairs(snake.segments) do
      assert_fields(seg, { x_m = near(snake.x_m - spacing * i, 1e-6), y_m = near(snake.y_m, 1e-6) })
    end
    assert.is_not_nil(H.round_trip_snapshot(final, 1))
  end)

  it("拾取产出协议对齐的 pickup 事件，非 Food 拾取物消耗后暂不改变积分", function()
    local sim, born = make_hero_sim({
      { roll = ROLLS.FOOD3, x_m = at_x(6), y_m = 0 },
      { roll = ROLLS.SPEED_PICKUP, x_m = at_x(12), y_m = 0 },
    })
    step_to(sim, 6)
    local food = sim:snapshot().pickups[1]
    step_to(sim, 7)
    local evs = sim:drain_events()
    assert.are.same({
      event_type = EVENTS.PICKUP, tick = 7, entity_id = born.entity_id, pickup_id = food.entity_id,
      pickup_kind = KINDS.FOOD3, x_m = food.x_m, y_m = food.y_m, score_delta = Config.FOOD.Food3.SCORE,
    }, evs[1])
    assert.are.same(evs, H.round_trip_events(evs, 1))
    step_to(sim, 12)
    local stat = sim:snapshot().pickups[1]
    step_to(sim, 13)
    assert.is_true(#sim:snapshot().pickups == 0 and sim:snapshot().snakes[1].score == Config.SCORE.INITIAL + 3)
    assert_fields(sim:drain_events()[1], {
      event_type = EVENTS.PICKUP, pickup_id = stat.entity_id, pickup_kind = KINDS.SPEED_PICKUP, score_delta = 0,
    })
  end)

  it("R>0 时有效半径按 Formulas 结算，仅覆盖前方 180° 半圆与半径边界", function()
    local absorb_step = Formulas.absorptionSpeedMps(10) / Config.TICK_RATE
    local bx, ox, oy = 5 * BASE_STEP_M - 1.2, 11 * BASE_STEP_M + 0.5, 3.5
    local fx, sx = 18 * BASE_STEP_M + 1.99, 23 * BASE_STEP_M + 1.0
    local sim = make_hero_sim({
      { roll = ROLLS.FOOD1, x_m = bx, y_m = 0 }, { roll = ROLLS.FOOD1, x_m = ox, y_m = oy },
      { roll = ROLLS.FOOD1, x_m = fx, y_m = 0 }, { roll = ROLLS.FOOD1, x_m = sx, y_m = 1.8 },
    }, { MAGNET = 4 })
    step_to(sim, 7)
    local behind_id = sim:snapshot().pickups[1].entity_id
    assert.is_near(bx, sim:snapshot().pickups[1].x_m, EPSILON)
    step_to(sim, 13)
    local outside_id = sim:snapshot().pickups[2].entity_id
    assert_fields(sim:snapshot().pickups[2], { x_m = near(ox), y_m = near(oy) })
    step_to(sim, 18)
    local front_id = sim:snapshot().pickups[3].entity_id
    step_to(sim, 19)
    local s19 = sim:snapshot()
    assert.is_near(bx, H.find_pickup(s19, behind_id).x_m, EPSILON)
    assert_fields(H.find_pickup(s19, outside_id), { x_m = near(ox), y_m = near(oy) })
    local front = H.find_pickup(s19, front_id)
    assert.is_near(fx - absorb_step, front.x_m, EPSILON)
    assert.is_true(math.abs(front.x_m - s19.snakes[1].x_m) < 1.99)
    step_to(sim, 24)
    local side_id = sim:snapshot().pickups[#sim:snapshot().pickups].entity_id
    step_to(sim, 25)
    local side = H.find_pickup(sim:snapshot(), side_id)
    assert.is_true(side ~= nil and side.y_m < 1.6)
  end)

  it("常规磁吸遵循等半径与正负侧轴闭边界，旋转朝向后前半圆随朝向同步切换", function()
    assert.is_near(1.0, Formulas.effectiveMagnetRadiusM(2, 0, false), EPSILON)
    local base_r = Config.SNAKE.BASE_COLLISION_RADIUS_M
    for _, c in ipairs({
      { 0.0, 1.0, 0.0, true, "+X 正前等半径" }, { 0.0, 0.0, 1.0, true, "+X +90度侧轴" },
      { 0.0, 0.0, -1.0, true, "+X -90度侧轴" }, { 0.0, 1.001, 0.0, false, "+X 超出半径外侧" },
      { 0.0, -0.75, 0.0, false, "+X 后半球排除" }, { math.pi / 2, 1.0, 0.0, true, "+Y 正前等半径" },
      { math.pi / 2, 0.0, 1.0, true, "+Y 侧轴闭边界" }, { math.pi / 2, -0.75, 0.0, false, "+Y 后半球 -Y 排除" },
    }) do
      local hx, hy = project_straight(-10.0, -10.0, c[1], NAT_INT)
      local ux, uy = math.cos(c[1]), math.sin(c[1])
      local px, py = hx + c[2] * ux - c[3] * uy, hy + c[2] * uy + c[3] * ux
      local sim = Core.Simulation.new({ rng = FakeRng.exact({ c[1], -10.0, -10.0, px, py }, { ROLLS.FOOD1 }) })
      spawn_hero(sim, { MAGNET = 2 })
      step_to(sim, NAT_INT)
      local item_id = sim:snapshot().pickups[1].entity_id
      sim:drain_events()
      assert.are.equal(NAT_INT + 1, sim:step())
      local after = sim:snapshot()
      assert.is_true(H.distance_between(px, py, after.snakes[1].x_m, after.snakes[1].y_m) > base_r, c[5])
      local tracked, picks = H.find_pickup(after, item_id), H.events_of_type(sim:drain_events(), EVENTS.PICKUP)
      if c[4] then
        assert.is_true(tracked == nil and #picks == 1 and picks[1].pickup_id == item_id, c[5])
      else
        assert_fields(tracked, { x_m = near(px), y_m = near(py) }, c[5])
        assert.are.equal(0, #picks, c[5])
      end
    end
  end)

  it("磁吸牵引速度随当前有效蛇速实时变化，覆盖速度档位、飞毛腿、敌泥坑与金钟罩免慢", function()
    local obs_tick, spawn_tick, mud_cast = 97, 96, 85
    local spawn_idx, mud_mps = spawn_tick / NAT_INT, Config.SPECIAL_OVERRIDES.ENEMY_MUD_SWAMP.SPEED_MPS
    local x0, y0, pull_d = -80.0, -20.0, 4.0
    for _, c in ipairs({
      { "基础蛇速 30 m/s", 0, false, false, false, 30 / Config.TICK_RATE },
      { "SPEED=20 对应 50 m/s", 20, false, false, false, 50 / Config.TICK_RATE },
      { "SPEED=30 对应 60 m/s", 30, false, false, false, 60 / Config.TICK_RATE },
      { "满速+飞毛腿 70 m/s", 30, true, false, false, 70 / Config.TICK_RATE },
      { "敌泥坑锁速回落 30 m/s", 30, true, true, false, 30 / Config.TICK_RATE },
      { "敌泥坑+金钟罩免慢 70 m/s", 30, true, true, true, 70 / Config.TICK_RATE },
    }) do
      local label, spd, boots, mud, bell, exp = c[1], c[2], c[3], c[4], c[5], c[6]
      local base_mps = Formulas.effectiveSpeedMps(spd, 0, false, false, false)
      local boots_mps = Formulas.effectiveSpeedMps(spd, 0, true, false, false)
      local function spd_fn(t)
        if boots and t >= 8 then return boots_mps end
        return base_mps
      end
      local bx, by = project_by_speed(x0, y0, 0, spd_fn, 7)
      local gx, gy = project_by_speed(x0, y0, 0, spd_fn, 13)
      local prev_x = project_by_speed(x0, y0, 0, spd_fn, obs_tick - 1)
      local obs_mps = (mud and not bell) and mud_mps or spd_fn(obs_tick)
      local px, py = prev_x + obs_mps / Config.TICK_RATE + pull_d, y0
      local cx, cy = prev_x, y0 - Config.SKILLS.MudSwamp.CAST_DISTANCE_M - (mud_cast - 2) * BASE_STEP_M
      local mx, my = project_straight(cx, cy, math.pi / 2, 18)
      local floats = mud and { 0.0, x0, y0, math.pi / 2, cx, cy } or { 0.0, x0, y0 }
      local sched = {
        [1] = boots and { ROLLS.SPEED_BOOTS, bx, by } or nil,
        [2] = bell and { ROLLS.GOLDEN_BELL, gx, gy } or nil,
        [3] = mud and { ROLLS.MUD_SWAMP, mx, my } or nil,
        [spawn_idx] = { ROLLS.FOOD1, px, py },
      }
      local ints = {}
      for idx = 1, spawn_idx do
        local e = sched[idx]
        ints[idx] = e and e[1] or ROLLS.FOOD1
        floats[#floats + 1], floats[#floats + 2] = e and e[2] or 70.0, e and e[3] or -80.0
      end
      local sim = Core.Simulation.new({ rng = FakeRng.exact(floats, ints) })
      local spawns = mud
        and { { account_id = "acc-target", color_index = 1 }, { account_id = "acc-caster", color_index = 2 } }
        or { { account_id = "acc-target", color_index = 1 } }
      H.spawn_all(sim, spawns, { ["acc-target"] = { SPEED = spd, MAGNET = 20 } })
      local target_id = nil
      for tick = SPAWN_TICK + 1, obs_tick do
        if boots and tick == 8 then assert.is_true(H.submit_cast(sim, "acc-target", 10, SKILLS.SPEED_BOOTS, tick)) end
        if bell and tick == 14 then assert.is_true(H.submit_cast(sim, "acc-target", 11, SKILLS.GOLDEN_BELL, tick)) end
        if mud and tick == mud_cast then
          assert.is_true(H.submit_cast(sim, "acc-caster", 12, SKILLS.MUD_SWAMP, tick))
        end
        assert.are.equal(tick, sim:step())
        if tick == spawn_tick then target_id = assert(find_id_near(sim:snapshot().pickups, px, py)) end
        if tick < obs_tick then sim:drain_events() end
      end
      local snap = sim:snapshot()
      local snake, tracked = H.find_snake(snap, "acc-target"), H.find_pickup(snap, target_id)
      assert.is_not_nil(tracked, label)
      assert.are.equal(0, #H.events_of_type(sim:drain_events(), EVENTS.PICKUP), label)
      assert.is_near(exp, H.distance_between(tracked.x_m, tracked.y_m, px, py), EPSILON, label)
      assert.is_near(pull_d - exp, H.distance_between(snake, tracked), EPSILON, label)
      if mud then assert.are.equal(not bell, snake.buffs.mud_slowed, label) end
    end
  end)

  it("磁吸牵引完成拾取阈值使用巨大化放大后的头半径，并对比未施放与外侧样本", function()
    local x0, y0, spawn_tick = -30.0, -20.0, 120
    local spawn_idx, obs_tick = spawn_tick / NAT_INT, spawn_tick + 1
    local gx, gy = project_straight(x0, y0, 0, 6)
    assert.is_near(1.0, Formulas.effectiveDiameterM(0, 0, true) / 2, EPSILON)
    for _, c in ipairs({
      { "巨大化 1.99 m 当拍吸到", true, 1.99, true },
      { "未施放对照 1.99 m 当拍不拾", false, 1.99, false },
      { "巨大化 2.01 m 外侧当拍不拾", true, 2.01, false },
    }) do
      local hx, hy = project_straight(x0, y0, 0, obs_tick - 1)
      local tx, ty = hx + c[3], hy
      local floats, ints = { 0.0, x0, y0, gx, gy }, { ROLLS.GIANTIZE }
      for idx = 2, spawn_idx do
        ints[idx] = ROLLS.FOOD1
        floats[#floats + 1], floats[#floats + 2] = idx == spawn_idx and tx or -50.0, idx == spawn_idx and ty or 60.0
      end
      local sim = Core.Simulation.new({ rng = FakeRng.exact(floats, ints) })
      spawn_hero(sim, { MAGNET = 10 })
      step_to(sim, 7)
      if c[2] then assert.is_true(H.submit_cast(sim, "acc-1", 3, SKILLS.GIANTIZE, 8)) end
      step_to(sim, spawn_tick)
      sim:drain_events()
      local target_id = assert(find_id_near(sim:snapshot().pickups, tx, ty))
      assert.are.equal(obs_tick, sim:step())
      local snap = sim:snapshot()
      local snake, tracked, matched = snap.snakes[1], H.find_pickup(snap, target_id), 0
      assert.are.equal(c[2], snake.buffs.giantize_ticks > 0, c[1])
      for _, ev in ipairs(H.events_of_type(sim:drain_events(), EVENTS.PICKUP)) do
        if ev.pickup_id == target_id then matched = matched + 1 end
      end
      if c[4] then
        assert.is_true(tracked == nil and matched == 1, c[1])
      else
        assert.is_true(tracked ~= nil and matched == 0, c[1])
        assert.is_near(c[3] - 1.0, H.distance_between(snake, tracked), EPSILON, c[1])
      end
    end
  end)

  it("固定 tick 下拾取序列、快照与事件完全可复现，拾取后自然刷新继续补充", function()
    local function run()
      local sim = make_hero_sim({
        { roll = ROLLS.FOOD3, x_m = at_x(6), y_m = 0 },
        { roll = ROLLS.FOOD5, x_m = at_x(12), y_m = 0 },
        { roll = ROLLS.SPEED_PICKUP, x_m = 50, y_m = 50 },
      })
      step_to(sim, 7)
      assert.are.equal(Config.SCORE.INITIAL + 3, sim:snapshot().snakes[1].score)
      step_to(sim, 13)
      assert.is_true(#sim:snapshot().pickups == 0 and sim:snapshot().snakes[1].score == Config.SCORE.INITIAL + 8)
      step_to(sim, 18)
      local snap = sim:snapshot()
      assert_fields(snap.pickups[1], {
        pickup_kind = KINDS.SPEED_PICKUP, pool = Protocol.PICKUP_POOLS.NATURAL, x_m = near(50), y_m = near(50),
      })
      assert.are.equal(Formulas.segmentsFromScore(snap.snakes[1].score), #snap.snakes[1].segments)
      return snap, sim:drain_events()
    end
    local snap_a, evs_a = run()
    local snap_b, evs_b = run()
    assert.are.same(snap_a, snap_b)
    assert.are.same(evs_a, evs_b)
    assert.are.equal(2, #evs_a)
    assert.is_not_nil(H.round_trip_snapshot(snap_a, 1))
    assert.are.same(evs_a, H.round_trip_events(evs_a, 1))
  end)

  it("直接接触同拍拾取两件 MagnetPickup 后，紧随的吸附阶段立即感知新磁场并拾取接触外 Food1", function()
    local hx, hy = project_straight(-20.0, 0.0, 0, 18)
    local sim = Core.Simulation.new({
      rng = FakeRng.exact(
        { 0.0, -20.0, 0.0, hx + 0.2, hy, hx + 0.2, hy, hx + 0.85, hy },
        { ROLLS.MAGNET_PICKUP, ROLLS.MAGNET_PICKUP, ROLLS.FOOD1 }
      ),
      npc_enabled = false,
    })
    spawn_hero(sim)
    step_to(sim, 18)
    assert.is_true(#sim:snapshot().pickups == 3 and sim:snapshot().snakes[1].stat_pickup_counts.magnet == 0)
    sim:drain_events()
    assert.are.equal(19, sim:step())
    local after = sim:snapshot()
    assert.is_true(after.snakes[1].stat_pickup_counts.magnet == 2 and #after.pickups == 0)
    assert.is_near(1.0, Formulas.effectiveMagnetRadiusM(0, 2, false), EPSILON)
    assert.are.equal(Config.SCORE.INITIAL + Config.FOOD.Food1.SCORE, after.snakes[1].score)
    assert.are.equal(3, #H.events_of_type(sim:drain_events(), EVENTS.PICKUP))
  end)

  it("Vacuum 到期后两件在途 MagnetPickup 同拍到达使半径从 0 升至 1.0 m，后续槽位 Food1 同拍被吸附得分 11", function()
    local x0, y0, loop_start, loop_end = -40.0, -40.0, 26, 865
    local h907, h909, h914 = -32.0 + 42 * BASE_STEP_M, -32.0 + 44 * BASE_STEP_M, -32.0 + 49 * BASE_STEP_M
    local magnet_x, food_x = h907 + 9.9, h914 + 0.85
    local floats = {
      0.0, x0, y0, x0 + 6 * BASE_STEP_M + 0.1, y0, magnet_x, y0, magnet_x, y0,
      x0 + 24 * BASE_STEP_M + 0.1, y0, h909, y0,
    }
    local ints = { ROLLS.VACUUM, ROLLS.MAGNET_PICKUP, ROLLS.MAGNET_PICKUP, ROLLS.GOLDEN_BELL, ROLLS.SPEED_BOOTS }
    for _ = 1, 97 do
      ints[#ints + 1], floats[#floats + 1], floats[#floats + 2] = ROLLS.FOOD1, 80.0, 80.0
    end
    ints[#ints + 1], floats[#floats + 1], floats[#floats + 2] = ROLLS.FOOD1, food_x, y0

    local sim = Core.Simulation.new({ rng = FakeRng.exact(floats, ints), npc_enabled = false })
    spawn_hero(sim)
    local dirs, seq, food_id, magnet_ids = { { 0, 1 }, { -1, 0 }, { 0, -1 }, { 1, 0 } }, 10, nil, {}
    for tick = SPAWN_TICK + 1, 913 do
      if tick == 8 then
        seq = seq + 1
        assert.is_true(H.submit_cast(sim, "acc-1", seq, SKILLS.VACUUM, tick))
      elseif tick >= loop_start and tick <= loop_end and (tick - loop_start) % 30 == 0 then
        local d = dirs[(math.floor((tick - loop_start) / 30) % 4) + 1]
        seq = seq + 1
        assert.is_true(sim:submit("acc-1", H.direction_message(seq, d[1], d[2]), tick))
      end
      assert.are.equal(tick, sim:step())
      sim:drain_events()
      local snap = sim:snapshot()
      if tick == 906 then
        assert.are.equal(100, #snap.pickups)
        for _, p in ipairs(snap.pickups) do
          if p.pickup_kind == KINDS.MAGNET_PICKUP then
            magnet_ids[#magnet_ids + 1] = p.entity_id
            assert.is_near(magnet_x, p.x_m, EPSILON)
          end
        end
        assert.are.equal(2, #magnet_ids)
      elseif tick == 907 or tick == 908 then
        assert.are.equal(tick == 907 and 1 or 0, snap.snakes[1].buffs.vacuum_ticks)
        for _, id in ipairs(magnet_ids) do
          assert.is_near(magnet_x - (tick == 907 and 1.0 or 2.0), H.find_pickup(snap, id).x_m, 1e-6)
        end
      elseif tick == 912 then
        food_id = assert(find_id_near(snap.pickups, food_x, y0, 1e-6))
      elseif tick == 913 then
        assert.is_true(snap.snakes[1].score == Config.SCORE.INITIAL and snap.snakes[1].stat_pickup_counts.magnet == 0)
        assert.is_near(food_x, H.find_pickup(snap, food_id).x_m, EPSILON)
        for _, id in ipairs(magnet_ids) do
          assert.is_true(H.find_pickup(snap, id).x_m - h914 > Config.SNAKE.BASE_COLLISION_RADIUS_M)
        end
      end
    end

    assert.are.equal(914, sim:step())
    local final = sim:snapshot()
    assert.is_near(h914, final.snakes[1].x_m, 1e-6)
    assert.is_true(final.snakes[1].stat_pickup_counts.magnet == 2 and final.snakes[1].score == 11)
    assert.is_nil(H.find_pickup(final, food_id))
    for _, id in ipairs(magnet_ids) do assert.is_nil(H.find_pickup(final, id)) end
  end)
end)

describe("R3地雷磁吸：自然刷新 DisguiseMine 技能道具与放置地雷豁免区分", function()
  local function run_natural_mine_magnet(magnet_level)
    local spawn = { account_id = "acc-mine-mag", x_m = -20, y_m = 30, heading_rad = 0 }
    local hx7, hy7 = project_straight(spawn.x_m, spawn.y_m, 0, 6)
    local px, py = hx7 + 4.0, hy7
    local pickups = { [1] = { roll = ROLLS.DISGUISE_MINE, x_m = px, y_m = py } }
    local sim = Core.Simulation.new({
      rng = H.build_rng({ spawn }, pickups, { unit_default = 0.0 }), npc_enabled = false,
    })
    H.spawn_all(sim, { spawn }, { ["acc-mine-mag"] = { MAGNET = magnet_level } })
    step_to(sim, NAT_INT + 1)
    local ps = sim:snapshot().pickups
    assert.are.equal(1, #ps)
    assert_fields(ps[1], { pickup_kind = SKILLS.DISGUISE_MINE, pool = Protocol.PICKUP_POOLS.NATURAL })
    if magnet_level == 0 then assert_fields(ps[1], { x_m = near(px, 1e-6), y_m = near(py, 1e-6) }) end
    step_to(sim, 10)
    local snap = sim:snapshot()
    return assert(H.find_snake(snap, "acc-mine-mag")), H.find_pickup(snap, ps[1].entity_id), px, py
  end

  it("R3地雷磁吸：无磁吸半径对照时自然地雷道具留在原地，有磁吸半径且未持技能时吸到头顶", function()
    assert.is_true(Formulas.effectiveMagnetRadiusM(20, 0, false) > 4.5)
    local hero0, ground0, px0, py0 = run_natural_mine_magnet(0)
    assert.is_nil(hero0.held_skill)
    assert_fields(ground0, { x_m = near(px0, 1e-6), y_m = near(py0, 1e-6) })
    local hero20, ground20 = run_natural_mine_magnet(20)
    assert.is_true(hero20.held_skill == SKILLS.DISGUISE_MINE and ground20 == nil)
  end)
end)
