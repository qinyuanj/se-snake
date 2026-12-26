-- server.arena 自然刷新池单测：刷新速率、16 种权重、100 硬上限相位与只读快照。
local Core = require("server.arena.api")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local FakeRng = require("tests.support.fake_rng")
local H = require("tests.support.arena_test_helpers")

local Config = Kernel.Config
local POOL, FIXED_SEED, TPS = Config.NATURAL_SPAWN_POOL, 20261220, H.NATURAL_SPAWN_INTERVAL_TICKS
local HALF_W, HALF_H = Config.ARENA.WIDTH_M / 2, Config.ARENA.HEIGHT_M / 2
local MIN_X, MAX_X = -HALF_W + POOL.BOUNDARY_MARGIN_M, HALF_W - POOL.BOUNDARY_MARGIN_M
local MIN_Y, MAX_Y = -HALF_H + POOL.BOUNDARY_MARGIN_M, HALF_H - POOL.BOUNDARY_MARGIN_M

local function assert_absent(snap, ids)
  for _, id in ipairs(ids) do assert.is_nil(H.find_pickup(snap, id)) end
end

local function assert_pool_rng(sim, rng, pickups, ints, floats)
  assert.are.same({ pickups, ints, floats }, { #sim:snapshot().pickups, #rng.int_calls, #rng.float_calls })
end

local function pool_coords(def, spots, tail)
  local out = {}
  for i = 1, POOL.MAX_COUNT do
    local p = spots[i]
    out[#out + 1], out[#out + 2] = p and p[1] or def, p and p[2] or def
  end
  for _, v in ipairs(tail) do out[#out + 1] = v end
  return out
end

local function eat_on_spawn(sim, acc, color, eat_tick, n_eaten)
  H.submit_spawns(sim, { { account_id = acc, color_index = color } }, nil, eat_tick)
  assert.are.equal(eat_tick, sim:step())
  local ev, ids = H.events_of_type(sim:drain_events(), Protocol.EVENT_TYPES.PICKUP), {}
  assert.are.equal(n_eaten, #ev)
  assert.is_true(sim:leave(acc))
  for i = 1, #ev do ids[i] = ev[i].pickup_id end
  return ids
end

local function consume_pickups(sim, target)
  local tick, eaten, seq, steps = sim:snapshot().tick + 1, {}, 10, 0
  H.spawn_all(sim, { { account_id = "acc-eater", color_index = 1 } }, nil, tick)
  local snap = sim:snapshot()
  while POOL.MAX_COUNT - #snap.pickups ~= target and #eaten < target and steps < 600 do
    local snake, nearest, best = assert(H.find_snake(snap, "acc-eater")), snap.pickups[1], math.huge
    for _, p in ipairs(snap.pickups) do
      local d = H.distance_between(snake, p)
      if d < best then best, nearest = d, p end
    end
    seq, steps = seq + 1, steps + 1
    H.steer_to(sim, "acc-eater", nearest.x_m, nearest.y_m, tick + 1, seq)
    tick, snap = sim:step(), sim:snapshot()
    for _, ev in ipairs(H.events_of_type(sim:drain_events(), Protocol.EVENT_TYPES.PICKUP)) do
      eaten[#eaten + 1] = ev.pickup_id
    end
  end
  assert.is_true(sim:leave("acc-eater"))
  sim:drain_events()
  return eaten
end

describe("server.arena 公开门面：NaturalSpawnPool / 自然刷新池", function()
  it("按 tick 精确折算每秒 5 个：每 6 tick 新增 1 个，30 tick 共 5 个", function()
    local sim = Core.Simulation.new({ seed = FIXED_SEED })
    for _, row in ipairs({ { TPS - 1, 0 }, { 1, 1 }, { Config.TICK_RATE - TPS, POOL.RATE_PER_S } }) do
      H.step_many(sim, row[1])
      assert.are.equal(row[2], #sim:snapshot().pickups)
    end
  end)

  it("总权重 1000 的固定区间覆盖 16 种拾取物，且 Food10 不在自然池", function()
    local weights = {
      { "Food1", 350 }, { "Food3", 200 }, { "Food5", 100 }, { "SpeedPickup", 50 }, { "SizePickup", 50 },
      { "MagnetPickup", 50 }, { "InkBomb", 20 }, { "FireRing", 20 }, { "MudSwamp", 20 }, { "AutoTurret", 20 },
      { "Scalpel", 20 }, { "GoldenBell", 20 }, { "Vacuum", 20 }, { "SpeedBoots", 20 }, { "Giantize", 20 },
      { "DisguiseMine", 20 },
    }
    local rolls, expected, acc = {}, {}, 0
    for _, row in ipairs(weights) do
      rolls[#rolls + 1], expected[#expected + 1] = acc + 1, row[1]
      acc = acc + row[2]
      rolls[#rolls + 1], expected[#expected + 1] = acc, row[1]
    end
    local rng = FakeRng.new({ int_values = rolls })
    local sim = Core.Simulation.new({ rng = rng })
    H.step_many(sim, TPS * #rolls)
    local pickups = sim:snapshot().pickups
    assert.are.same({ POOL.TOTAL_WEIGHT, #rolls }, { acc, #pickups })
    for i = 1, #rolls do
      assert.is_true(pickups[i].pickup_kind == expected[i] and pickups[i].pickup_kind ~= "Food10")
      H.assert_fields(rng.int_calls[i], { min_value = 1, max_value = acc })
    end
  end)

  it("达到 100 硬上限停止新增，物品永不过期，移除空位后按刷新节奏继续补充", function()
    local sim = Core.Simulation.new({ seed = FIXED_SEED, npc_enabled = false })
    H.step_many(sim, Config.TICK_RATE * (POOL.MAX_COUNT / POOL.RATE_PER_S))
    local first_id = sim:snapshot().pickups[1].entity_id
    assert.are.equal(POOL.MAX_COUNT, #sim:snapshot().pickups)
    H.step_many(sim, Config.TICK_RATE * 10)
    assert.are.same({ POOL.MAX_COUNT, first_id }, { #sim:snapshot().pickups, sim:snapshot().pickups[1].entity_id })
    assert.is_nil(sim:snapshot().pickups[1].expires_in_ticks)
    for _, count in ipairs({ 1, 2 }) do
      local eaten = consume_pickups(sim, count)
      assert.is_true(#eaten >= count and #sim:snapshot().pickups < POOL.MAX_COUNT)
      assert_absent(sim:snapshot(), eaten)
      H.step_many(sim, TPS * 10)
      sim:drain_events()
      assert.are.equal(POOL.MAX_COUNT, #sim:snapshot().pickups)
      assert_absent(sim:snapshot(), eaten)
    end
  end)

  it("满池期间保持全局刷新相位，单空位按相位回填，双并存空位按 98→99→100 逐拍回填且旧 ID 不复活", function()
    local floats = pool_coords(-90.0, { { 0.0, 0.0 }, { 20.0, 0.0 }, { 20.0, 0.1 } }, {
      0.0, 0.0, 0.0, -90.0, -90.0, 0.0, 20.0, 0.0, -90.0, -90.0, -90.0, -90.0,
    })
    local sim = Core.Simulation.new({ rng = FakeRng.exact(floats), npc_enabled = false })
    for _, phase in ipairs({
      { "acc-phase-1", 1, 903, 1, { { 904, 905, 99 }, { 906, 906, 100 } } },
      { "acc-phase-2", 2, 909, 2, { { 910, 911, 98 }, { 912, 917, 99 }, { 918, 918, 100 } } },
    }) do
      H.step_to(sim, phase[3] - 1)
      assert.are.equal(POOL.MAX_COUNT, #sim:snapshot().pickups)
      sim:drain_events()
      local ids = eat_on_spawn(sim, phase[1], phase[2], phase[3], phase[4])
      assert.is_true((phase[4] == 1 or ids[1] ~= ids[2]) and #sim:snapshot().pickups == POOL.MAX_COUNT - phase[4])
      assert_absent(sim:snapshot(), ids)
      for _, seg in ipairs(phase[5]) do
        for t = seg[1], seg[2] do
          assert.are.same({ t, seg[3] }, { sim:step(), #sim:snapshot().pickups })
          assert_absent(sim:snapshot(), ids)
        end
      end
    end
  end)

  it("坐标按距边界 3 m 的区间均匀映射，快照可观察类型、位置与所属池", function()
    local rng = FakeRng.new({ int_default = 1, unit_values = { 0, 1, 0.25, 0.75 } })
    local sim = Core.Simulation.new({ rng = rng })
    H.step_many(sim, TPS * 2)
    local snap = sim:snapshot()
    assert.are.same({ 2, 4 }, { #snap.pickups, #rng.float_calls })
    for i, row in ipairs({
      { MIN_X, MAX_Y }, { MIN_X + (MAX_X - MIN_X) * 0.25, MIN_Y + (MAX_Y - MIN_Y) * 0.75 },
    }) do
      H.assert_fields(rng.float_calls[i * 2 - 1], { min_value = MIN_X, max_value = MAX_X })
      H.assert_fields(rng.float_calls[i * 2], { min_value = MIN_Y, max_value = MAX_Y })
      H.assert_fields(snap.pickups[i], {
        pickup_kind = Protocol.PICKUP_KINDS.FOOD1, x_m = row[1], y_m = row[2],
        pool = Protocol.PICKUP_POOLS.NATURAL, expires_in_ticks = H.NIL,
      })
    end
    assert.is_string(assert(Protocol.encode(Protocol.new_message(Protocol.MESSAGE_TYPES.SNAPSHOT, 1, snap))))
  end)

  it("固定种子复现完全一致的自然刷新序列与坐标，且全部位于距边界 3 m 内", function()
    local snaps, ticks = {}, Config.TICK_RATE * 2
    for i, seed in ipairs({ FIXED_SEED, FIXED_SEED, FIXED_SEED + 1 }) do
      local sim = Core.Simulation.new({ seed = seed })
      H.step_many(sim, ticks)
      snaps[i] = sim:snapshot().pickups
    end
    assert.are.same(snaps[1], snaps[2])
    assert.are_not.same(snaps[1], snaps[3])
    assert.are.equal(ticks / TPS, #snaps[1])
    for _, p in ipairs(snaps[1]) do
      H.assert_fields(p, { pool = Protocol.PICKUP_POOLS.NATURAL, expires_in_ticks = H.NIL })
      assert.is_true(p.x_m >= MIN_X and p.x_m <= MAX_X and p.y_m >= MIN_Y and p.y_m <= MAX_Y)
    end
  end)

  it("拾取物快照为递归只读副本，外部修改不污染内部自然池", function()
    local sim = Core.Simulation.new({ seed = FIXED_SEED })
    H.step_many(sim, TPS)
    local orig = sim:snapshot().pickups[1]
    for _, mut in ipairs({
      { "pickup_kind", Protocol.PICKUP_KINDS.FOOD10 }, { "x_m", 0 }, { "pool", Protocol.PICKUP_POOLS.DROP },
    }) do
      assert.is_false(pcall(function() orig[mut[1]] = mut[2] end))
    end
    H.assert_fields(sim:snapshot().pickups[1], {
      entity_id = orig.entity_id, pickup_kind = orig.pickup_kind, x_m = orig.x_m, pool = Protocol.PICKUP_POOLS.NATURAL,
    })
  end)

  it("满池（100）封顶期间不消费随机数流，消耗空位后仅在下一个刷新相位重新消费", function()
    local units = pool_coords(0.0, { { 0.5, 0.5 } }, { 0.5, 0.5, 0.5 })
    local rng = FakeRng.new({ int_default = 1, unit_values = units, unit_default = 0.0 })
    local sim = Core.Simulation.new({ rng = rng, npc_enabled = false })
    for _, steps in ipairs({ TPS * POOL.MAX_COUNT, TPS * 5 }) do
      H.step_many(sim, steps)
      assert_pool_rng(sim, rng, POOL.MAX_COUNT, POOL.MAX_COUNT, POOL.MAX_COUNT * 2)
    end
    sim:drain_events()
    assert.are.equal(631, sim:snapshot().tick + 1)
    eat_on_spawn(sim, "acc-cap-rng", 1, 631, 1)
    local ic, fc = #rng.int_calls, #rng.float_calls
    for _, seg in ipairs({ { 632, 635, POOL.MAX_COUNT - 1, 0, 0 }, { 636, 636, POOL.MAX_COUNT, 1, 2 } }) do
      for tick = seg[1], seg[2] do
        assert.are.equal(tick, sim:step())
        assert_pool_rng(sim, rng, seg[3], ic + seg[4], fc + seg[5])
      end
    end
    H.step_many(sim, TPS * 2)
    assert_pool_rng(sim, rng, POOL.MAX_COUNT, ic + 1, fc + 2)
  end)
end)
