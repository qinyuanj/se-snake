local Core = require("server.arena.api")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local FakeRng = require("tests.support.fake_rng")

local Config = Kernel.Config
local FIXED_SEED = 20261220
local TICKS_PER_SPAWN = Config.TICK_RATE / Config.NATURAL_SPAWN_POOL.RATE_PER_S

local function stepFor(sim, ticks)
  for _ = 1, ticks do
    sim:step()
  end
end

local function findPickup(pickups, entity_id)
  for _, pickup in ipairs(pickups) do
    if pickup.entity_id == entity_id then
      return pickup
    end
  end
  return nil
end

describe("server.arena 公开门面：NaturalSpawnPool / 自然刷新池", function()
  it("按 tick 精确折算每秒 5 个：每 6 tick 新增 1 个，30 tick 共 5 个", function()
    local sim = Core.Simulation.new({ seed = FIXED_SEED })

    stepFor(sim, TICKS_PER_SPAWN - 1)
    assert.are.equal(0, #sim:snapshot().pickups)

    stepFor(sim, 1)
    assert.are.equal(1, #sim:snapshot().pickups)

    stepFor(sim, Config.TICK_RATE - TICKS_PER_SPAWN)
    assert.are.equal(Config.NATURAL_SPAWN_POOL.RATE_PER_S, #sim:snapshot().pickups)
  end)

  it("总权重 1000 的固定区间覆盖 16 种拾取物，且 Food10 不在自然池", function()
    local expected_weights = {
      { "Food1", 350 },
      { "Food3", 200 },
      { "Food5", 100 },
      { "SpeedPickup", 50 },
      { "SizePickup", 50 },
      { "MagnetPickup", 50 },
      { "InkBomb", 20 },
      { "FireRing", 20 },
      { "MudSwamp", 20 },
      { "AutoTurret", 20 },
      { "Scalpel", 20 },
      { "GoldenBell", 20 },
      { "Vacuum", 20 },
      { "SpeedBoots", 20 },
      { "Giantize", 20 },
      { "DisguiseMine", 20 },
    }

    local rolls = {}
    local expected_kinds = {}
    local cumulative = 0
    for _, entry in ipairs(expected_weights) do
      local kind, weight = entry[1], entry[2]
      rolls[#rolls + 1] = cumulative + 1
      expected_kinds[#expected_kinds + 1] = kind
      cumulative = cumulative + weight
      rolls[#rolls + 1] = cumulative
      expected_kinds[#expected_kinds + 1] = kind
    end
    assert.are.equal(Config.NATURAL_SPAWN_POOL.TOTAL_WEIGHT, cumulative)

    local rng = FakeRng.new({ int_values = rolls })
    local sim = Core.Simulation.new({ rng = rng })
    stepFor(sim, TICKS_PER_SPAWN * #rolls)
    local pickups = sim:snapshot().pickups

    assert.are.equal(#rolls, #pickups)
    for i = 1, #rolls do
      assert.are.equal(expected_kinds[i], pickups[i].pickup_kind)
      assert.are_not.equal("Food10", pickups[i].pickup_kind)
      assert.are.equal(1, rng.int_calls[i].min_value)
      assert.are.equal(cumulative, rng.int_calls[i].max_value)
    end
  end)

  it("达到 100 硬上限停止新增，物品永不过期，移除空位后按刷新节奏继续补充", function()
    local pool = Config.NATURAL_SPAWN_POOL
    local Helpers = require("tests.support.arena_test_helpers")
    local sim = Core.Simulation.new({ seed = FIXED_SEED, npc_enabled = false })

    stepFor(sim, Config.TICK_RATE * (pool.MAX_COUNT / pool.RATE_PER_S))
    local full = sim:snapshot().pickups
    assert.are.equal(pool.MAX_COUNT, #full)

    stepFor(sim, Config.TICK_RATE * 10)
    local still_full = sim:snapshot().pickups
    assert.are.equal(pool.MAX_COUNT, #still_full)
    assert.are.equal(full[1].entity_id, still_full[1].entity_id)
    assert.is_nil(still_full[1].expires_in_ticks)

    -- 通过公开 Simulation 进房并引导玩家蛇真实吃掉自然池物品后离房，验证满池空出空位后按刷新节奏补满。
    local function consume_natural_pickups(target_count)
      local tick = sim:snapshot().tick
      local enter_tick = tick + 1
      assert.is_true(sim:submit("acc-eater", Helpers.enter_message(1, "eat-enter-" .. tick), enter_tick))
      assert.is_true(sim:submit("acc-eater", Helpers.select_color_message(2, "eat-color-" .. tick, 1), enter_tick))
      tick = sim:step()
      sim:drain_events()
      local eaten_ids = {}
      local seq = 10
      for _ = 1, 600 do
        local snap = sim:snapshot()
        local snake = Helpers.find_snake(snap, "acc-eater")
        assert.is_not_nil(snake)
        if pool.MAX_COUNT - #snap.pickups == target_count then
          break
        end
        local nearest = nil
        local best_dist = math.huge
        for i = 1, #snap.pickups do
          local d = Helpers.distance_between(snake, snap.pickups[i])
          if d < best_dist then
            best_dist = d
            nearest = snap.pickups[i]
          end
        end
        assert.is_not_nil(nearest)
        seq = seq + 1
        Helpers.steer_to(sim, "acc-eater", nearest.x_m, nearest.y_m, tick + 1, seq)
        tick = sim:step()
        local events = sim:drain_events()
        for i = 1, #events do
          if events[i].event_type == Protocol.EVENT_TYPES.PICKUP then
            eaten_ids[#eaten_ids + 1] = events[i].pickup_id
          end
        end
        if #eaten_ids >= target_count then
          break
        end
      end
      assert.is_true(sim:leave("acc-eater"))
      sim:drain_events()
      return eaten_ids
    end
    local function step_until_full(max_ticks)
      for _ = 1, max_ticks do
        if #sim:snapshot().pickups == pool.MAX_COUNT then
          return
        end
        sim:step()
        sim:drain_events()
      end
    end

    local first_eaten = consume_natural_pickups(1)
    assert.is_true(#first_eaten >= 1)
    local removed_id = first_eaten[1]
    local count_after_eat = #sim:snapshot().pickups
    assert.is_true(count_after_eat < pool.MAX_COUNT)
    assert.is_nil(findPickup(sim:snapshot().pickups, removed_id))

    -- 玩家蛇已离房不再消耗，自然池按每 6 tick 补充 1 个的节奏逐步回填至满池。
    step_until_full(TICKS_PER_SPAWN * 10)
    local refilled = sim:snapshot().pickups
    assert.are.equal(pool.MAX_COUNT, #refilled)
    assert.is_nil(findPickup(refilled, removed_id))

    local second_eaten = consume_natural_pickups(2)
    assert.is_true(#second_eaten >= 2)
    assert.is_true(#sim:snapshot().pickups < pool.MAX_COUNT)
    step_until_full(TICKS_PER_SPAWN * 10)
    local final_pickups = sim:snapshot().pickups
    assert.are.equal(pool.MAX_COUNT, #final_pickups)
    assert.is_nil(findPickup(final_pickups, second_eaten[1]))
    assert.is_nil(findPickup(final_pickups, second_eaten[2]))
  end)

  it("满池期间保持全局刷新相位，单空位按相位回填，双并存空位按 98→99→100 逐拍回填且旧 ID 不复活", function()
    local pool = Config.NATURAL_SPAWN_POOL
    local Helpers = require("tests.support.arena_test_helpers")
    local epsilon = 1e-9
    local float_values = {}
    local int_values = {}
    for index = 1, pool.MAX_COUNT do
      int_values[index] = 1
      if index == 1 then
        float_values[#float_values + 1] = 0.0
        float_values[#float_values + 1] = 0.0
      elseif index == 2 then
        float_values[#float_values + 1] = 20.0
        float_values[#float_values + 1] = 0.0
      elseif index == 3 then
        float_values[#float_values + 1] = 20.0
        float_values[#float_values + 1] = 0.1
      else
        float_values[#float_values + 1] = -90.0
        float_values[#float_values + 1] = -90.0
      end
    end
    -- 依次提供：第 903 拍吃 1 号的蛇出生、第 906 拍回填坐标、第 909 拍同拍吃 2/3 号的蛇出生、第 912/918 拍回填坐标。
    float_values[#float_values + 1] = 0.0
    float_values[#float_values + 1] = 0.0
    float_values[#float_values + 1] = 0.0
    float_values[#float_values + 1] = -90.0
    float_values[#float_values + 1] = -90.0
    float_values[#float_values + 1] = 0.0
    float_values[#float_values + 1] = 20.0
    float_values[#float_values + 1] = 0.0
    float_values[#float_values + 1] = -90.0
    float_values[#float_values + 1] = -90.0
    float_values[#float_values + 1] = -90.0
    float_values[#float_values + 1] = -90.0

    local float_index = 0
    local int_index = 0
    local exact_rng = {
      range_float = function(_, min_value, max_value)
        float_index = float_index + 1
        local value = float_values[float_index]
        if value == nil then
          value = (min_value + max_value) / 2
        end
        assert.is_true(value >= min_value - epsilon and value <= max_value + epsilon)
        return value
      end,
      range_int = function(_, min_value, max_value)
        int_index = int_index + 1
        local value = int_values[int_index] or min_value
        assert.is_true(value >= min_value and value <= max_value)
        return value
      end,
    }

    local sim = Core.Simulation.new({ rng = exact_rng, npc_enabled = false })
    stepFor(sim, TICKS_PER_SPAWN * pool.MAX_COUNT)
    assert.are.equal(pool.MAX_COUNT, #sim:snapshot().pickups)
    stepFor(sim, 302)
    assert.are.equal(902, sim:snapshot().tick)
    assert.are.equal(pool.MAX_COUNT, #sim:snapshot().pickups)
    sim:drain_events()

    -- 非 6 倍数拍（tick 903）吃掉 1 个自然物后离房，满池相位未冻结，因此 904/905 保持 99、906 精确补满 100。
    Helpers.submit_spawns(sim, { { account_id = "acc-phase-1", color_index = 1 } }, nil, 903)
    assert.are.equal(903, sim:step())
    local single_events = Helpers.events_of_type(sim:drain_events(), Protocol.EVENT_TYPES.PICKUP)
    assert.are.equal(1, #single_events)
    local single_removed_id = single_events[1].pickup_id
    assert.is_true(sim:leave("acc-phase-1"))
    assert.are.equal(99, #sim:snapshot().pickups)
    assert.is_nil(findPickup(sim:snapshot().pickups, single_removed_id))

    for tick = 904, 905 do
      assert.are.equal(tick, sim:step())
      assert.are.equal(99, #sim:snapshot().pickups)
    end
    assert.are.equal(906, sim:step())
    local refilled_single = sim:snapshot().pickups
    assert.are.equal(100, #refilled_single)
    assert.is_nil(findPickup(refilled_single, single_removed_id))

    -- 非 6 倍数拍（tick 909）同拍吃掉 2 个相邻自然物后离房，制造两个并存空位（98），随后 912 补至 99、918 补至 100。
    stepFor(sim, 2)
    assert.are.equal(908, sim:snapshot().tick)
    sim:drain_events()
    Helpers.submit_spawns(sim, { { account_id = "acc-phase-2", color_index = 2 } }, nil, 909)
    assert.are.equal(909, sim:step())
    local double_events = Helpers.events_of_type(sim:drain_events(), Protocol.EVENT_TYPES.PICKUP)
    assert.are.equal(2, #double_events)
    local removed_a = double_events[1].pickup_id
    local removed_b = double_events[2].pickup_id
    assert.are_not.equal(removed_a, removed_b)
    assert.is_true(sim:leave("acc-phase-2"))
    local at_98 = sim:snapshot().pickups
    assert.are.equal(98, #at_98)
    assert.is_nil(findPickup(at_98, removed_a))
    assert.is_nil(findPickup(at_98, removed_b))

    for tick = 910, 911 do
      assert.are.equal(tick, sim:step())
      assert.are.equal(98, #sim:snapshot().pickups)
    end
    assert.are.equal(912, sim:step())
    local at_99 = sim:snapshot().pickups
    assert.are.equal(99, #at_99)
    assert.is_nil(findPickup(at_99, removed_a))
    assert.is_nil(findPickup(at_99, removed_b))

    for tick = 913, 917 do
      assert.are.equal(tick, sim:step())
      assert.are.equal(99, #sim:snapshot().pickups)
    end
    assert.are.equal(918, sim:step())
    local at_100 = sim:snapshot().pickups
    assert.are.equal(100, #at_100)
    assert.is_nil(findPickup(at_100, removed_a))
    assert.is_nil(findPickup(at_100, removed_b))
  end)

  it("坐标按距边界 3 m 的区间均匀映射，快照可观察类型、位置与所属池", function()
    local pool = Config.NATURAL_SPAWN_POOL
    local half_width_m = Config.ARENA.WIDTH_M / 2
    local half_height_m = Config.ARENA.HEIGHT_M / 2
    local min_x_m = -half_width_m + pool.BOUNDARY_MARGIN_M
    local max_x_m = half_width_m - pool.BOUNDARY_MARGIN_M
    local min_y_m = -half_height_m + pool.BOUNDARY_MARGIN_M
    local max_y_m = half_height_m - pool.BOUNDARY_MARGIN_M
    local rng = FakeRng.new({
      int_default = 1,
      unit_values = { 0, 1, 0.25, 0.75 },
    })
    local sim = Core.Simulation.new({ rng = rng })

    stepFor(sim, TICKS_PER_SPAWN * 2)
    local snapshot = sim:snapshot()
    local pickups = snapshot.pickups
    assert.are.equal(2, #pickups)

    assert.are.equal(4, #rng.float_calls)
    for i = 1, #rng.float_calls do
      local call = rng.float_calls[i]
      if i % 2 == 1 then
        assert.are.equal(min_x_m, call.min_value)
        assert.are.equal(max_x_m, call.max_value)
      else
        assert.are.equal(min_y_m, call.min_value)
        assert.are.equal(max_y_m, call.max_value)
      end
    end

    assert.are.equal(Protocol.PICKUP_KINDS.FOOD1, pickups[1].pickup_kind)
    assert.are.equal(min_x_m, pickups[1].x_m)
    assert.are.equal(max_y_m, pickups[1].y_m)
    assert.are.equal(Protocol.PICKUP_POOLS.NATURAL, pickups[1].pool)
    assert.is_nil(pickups[1].expires_in_ticks)

    assert.are.equal(Protocol.PICKUP_KINDS.FOOD1, pickups[2].pickup_kind)
    assert.are.equal(min_x_m + (max_x_m - min_x_m) * 0.25, pickups[2].x_m)
    assert.are.equal(min_y_m + (max_y_m - min_y_m) * 0.75, pickups[2].y_m)
    assert.are.equal(Protocol.PICKUP_POOLS.NATURAL, pickups[2].pool)
    assert.is_nil(pickups[2].expires_in_ticks)

    local encoded = assert(Protocol.encode(Protocol.new_message(
      Protocol.MESSAGE_TYPES.SNAPSHOT,
      1,
      snapshot
    )))
    assert.is_string(encoded)
  end)

  it("固定种子复现完全一致的自然刷新序列与坐标，且全部位于距边界 3 m 内", function()
    local pool = Config.NATURAL_SPAWN_POOL
    local half_width_m = Config.ARENA.WIDTH_M / 2
    local half_height_m = Config.ARENA.HEIGHT_M / 2
    local min_x_m = -half_width_m + pool.BOUNDARY_MARGIN_M
    local max_x_m = half_width_m - pool.BOUNDARY_MARGIN_M
    local min_y_m = -half_height_m + pool.BOUNDARY_MARGIN_M
    local max_y_m = half_height_m - pool.BOUNDARY_MARGIN_M

    local function run(seed)
      local sim = Core.Simulation.new({ seed = seed })
      stepFor(sim, Config.TICK_RATE * 2)
      -- luassert 的深比较按 next 读原始键，只读代理表本体为空表；
      -- 展开为普通表，确保相同/不同断言比较真实字段而非恒等的空外壳。
      local proxies = sim:snapshot().pickups
      local items = {}
      for i = 1, #proxies do
        local item = {}
        for k, v in pairs(proxies[i]) do item[k] = v end
        items[i] = item
      end
      return items
    end

    local first = run(FIXED_SEED)
    local repeat_run = run(FIXED_SEED)
    local other_seed = run(FIXED_SEED + 1)
    assert.are.same(first, repeat_run)
    assert.are_not.same(first, other_seed)
    assert.are.equal(Config.TICK_RATE * 2 / TICKS_PER_SPAWN, #first)

    for _, pickup in ipairs(first) do
      assert.are.equal(Protocol.PICKUP_POOLS.NATURAL, pickup.pool)
      assert.is_nil(pickup.expires_in_ticks)
      assert.is_true(pickup.x_m >= min_x_m and pickup.x_m <= max_x_m)
      assert.is_true(pickup.y_m >= min_y_m and pickup.y_m <= max_y_m)
    end
  end)

  it("拾取物快照为递归只读副本，外部修改不污染内部自然池", function()
    local sim = Core.Simulation.new({ seed = FIXED_SEED })
    stepFor(sim, TICKS_PER_SPAWN)
    local snapshot = sim:snapshot()
    local original = snapshot.pickups[1]

    local mutations = {
      function() snapshot.pickups[1].pickup_kind = Protocol.PICKUP_KINDS.FOOD10 end,
      function() snapshot.pickups[1].x_m = 0 end,
      function() snapshot.pickups[1].pool = Protocol.PICKUP_POOLS.DROP end,
    }
    for _, mutate in ipairs(mutations) do
      local ok = pcall(mutate)
      assert.is_false(ok)
    end

    local fresh = sim:snapshot().pickups[1]
    assert.are.equal(original.entity_id, fresh.entity_id)
    assert.are.equal(original.pickup_kind, fresh.pickup_kind)
    assert.are.equal(original.x_m, fresh.x_m)
    assert.are.equal(original.pool, Protocol.PICKUP_POOLS.NATURAL)
  end)

  it("满池（100）封顶期间不消费随机数流，消耗空位后仅在下一个刷新相位重新消费", function()
    local pool = Config.NATURAL_SPAWN_POOL
    local Helpers = require("tests.support.arena_test_helpers")
    local unit_values = { 0.5, 0.5 }
    for _ = 2, pool.MAX_COUNT do
      unit_values[#unit_values + 1] = 0.0
      unit_values[#unit_values + 1] = 0.0
    end
    -- 玩家蛇出生：heading_unit=0.5, x_unit=0.5(0m), y_unit=0.5(0m) 精准吃掉第 1 个自然物。
    unit_values[#unit_values + 1] = 0.5
    unit_values[#unit_values + 1] = 0.5
    unit_values[#unit_values + 1] = 0.5
    local rng = FakeRng.new({
      int_default = 1,
      unit_values = unit_values,
      unit_default = 0.0,
    })
    local sim = Core.Simulation.new({ rng = rng, npc_enabled = false })

    stepFor(sim, TICKS_PER_SPAWN * pool.MAX_COUNT)
    assert.are.equal(pool.MAX_COUNT, #sim:snapshot().pickups)
    assert.are.equal(pool.MAX_COUNT, #rng.int_calls)
    assert.are.equal(pool.MAX_COUNT * 2, #rng.float_calls)

    -- 满池下继续推进 5 个刷新周期（30 tick），不产生新拾取物且严格不消费随机数流。
    stepFor(sim, TICKS_PER_SPAWN * 5)
    assert.are.equal(pool.MAX_COUNT, #sim:snapshot().pickups)
    assert.are.equal(pool.MAX_COUNT, #rng.int_calls)
    assert.are.equal(pool.MAX_COUNT * 2, #rng.float_calls)
    sim:drain_events()

    -- 第 631 拍（非 6 倍数拍）进房吃掉 1 个自然物后离房，产生 1 个空位。
    local eat_tick = sim:snapshot().tick + 1
    assert.are.equal(631, eat_tick)
    Helpers.submit_spawns(sim, { { account_id = "acc-cap-rng", color_index = 1 } }, nil, eat_tick)
    assert.are.equal(eat_tick, sim:step())
    local pickup_events = Helpers.events_of_type(sim:drain_events(), Protocol.EVENT_TYPES.PICKUP)
    assert.are.equal(1, #pickup_events)
    assert.is_true(sim:leave("acc-cap-rng"))
    assert.are.equal(pool.MAX_COUNT - 1, #sim:snapshot().pickups)

    local int_after_leave = #rng.int_calls
    local float_after_leave = #rng.float_calls

    -- 非刷新相位（632..635）不补位也不消费随机数流。
    for tick = 632, 635 do
      assert.are.equal(tick, sim:step())
      assert.are.equal(pool.MAX_COUNT - 1, #sim:snapshot().pickups)
      assert.are.equal(int_after_leave, #rng.int_calls)
      assert.are.equal(float_after_leave, #rng.float_calls)
    end

    -- 到达下一个 6 拍相位（636）精确补回 1 个并消费 1 次类型随机 + 2 次坐标随机。
    assert.are.equal(636, sim:step())
    assert.are.equal(pool.MAX_COUNT, #sim:snapshot().pickups)
    assert.are.equal(int_after_leave + 1, #rng.int_calls)
    assert.are.equal(float_after_leave + 2, #rng.float_calls)

    -- 再次满池后推进 2 个刷新周期（637..648），随机数消费计数继续保持不变。
    stepFor(sim, TICKS_PER_SPAWN * 2)
    assert.are.equal(pool.MAX_COUNT, #sim:snapshot().pickups)
    assert.are.equal(int_after_leave + 1, #rng.int_calls)
    assert.are.equal(float_after_leave + 2, #rng.float_calls)
  end)
end)
