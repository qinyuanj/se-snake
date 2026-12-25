local Core = require("tests.support.player_core")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local FakeRng = require("tests.support.fake_rng")
local Helpers = require("tests.support.arena_test_helpers")

local Config = Kernel.Config
local Formulas = Kernel.Formulas
local SPAWN_TICK = 1
local SPAWN_PROTECTION_TICKS = Config.SPAWN.PROTECTION_S * Config.TICK_RATE
local DROP_LIFETIME_TICKS = Config.DROP_POOL.ITEM_LIFETIME_S * Config.TICK_RATE
local HALF_WIDTH_M = Config.ARENA.WIDTH_M / 2
local HALF_HEIGHT_M = Config.ARENA.HEIGHT_M / 2
local NATURAL_MARGIN_M = Config.NATURAL_SPAWN_POOL.BOUNDARY_MARGIN_M
local NATURAL_MIN_X_M = -HALF_WIDTH_M + NATURAL_MARGIN_M
local NATURAL_MAX_X_M = HALF_WIDTH_M - NATURAL_MARGIN_M
local NATURAL_MIN_Y_M = -HALF_HEIGHT_M + NATURAL_MARGIN_M
local NATURAL_MAX_Y_M = HALF_HEIGHT_M - NATURAL_MARGIN_M
local FOOD5_ROLL = 600
local TICKS_PER_NATURAL_SPAWN = Config.TICK_RATE / Config.NATURAL_SPAWN_POOL.RATE_PER_S
local EPSILON = 1e-9
local AUTO_TURRET_ROLL = 861
local VICTIM_COOLDOWN_TICKS = assert(math.tointeger(
  Config.SKILLS.AutoTurret.VICTIM_PICKUP_COOLDOWN_S * Config.TICK_RATE
))

local function enter_message(seq, request_id)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, seq, {
    request_id = request_id,
  })
end

local function select_color_message(seq, request_id, color_index)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, seq, {
    request_id = request_id,
    color_index = color_index,
  })
end

local function cast_skill_message(seq, request_id, skill)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.CAST_SKILL, seq, {
    request_id = request_id,
    skill = skill,
  })
end

local function wall_spawn_rng()
  return FakeRng.new({
    unit_values = { 0.5, 1.0, 0.5 },
    unit_default = 0.5,
    int_default = 1,
  })
end

local function unit_for_safe_x(x_m)
  local min_x_m = -HALF_WIDTH_M + Config.SPAWN.BOUNDARY_MARGIN_M
  local max_x_m = HALF_WIDTH_M - Config.SPAWN.BOUNDARY_MARGIN_M
  return (x_m - min_x_m) / (max_x_m - min_x_m)
end

local function unit_for_safe_y(y_m)
  local min_y_m = -HALF_HEIGHT_M + Config.SPAWN.BOUNDARY_MARGIN_M
  local max_y_m = HALF_HEIGHT_M - Config.SPAWN.BOUNDARY_MARGIN_M
  return (y_m - min_y_m) / (max_y_m - min_y_m)
end

local function unit_for_natural_x(x_m)
  return (x_m - NATURAL_MIN_X_M) / (NATURAL_MAX_X_M - NATURAL_MIN_X_M)
end

local function unit_for_natural_y(y_m)
  return (y_m - NATURAL_MIN_Y_M) / (NATURAL_MAX_Y_M - NATURAL_MIN_Y_M)
end

local function spawn_at_wall(sim, account_id)
  assert.are.equal(true, sim:submit(account_id, enter_message(1, account_id .. ":enter"), SPAWN_TICK))
  assert.are.equal(true, sim:submit(
    account_id,
    select_color_message(2, account_id .. ":color", 5),
    SPAWN_TICK
  ))
  assert.are.equal(SPAWN_TICK, sim:step())
  sim:drain_events()
end

local function step_until_tick(sim, target_tick)
  while sim:snapshot().tick < target_tick do
    sim:step()
  end
end

local function pickups_in_pool(snapshot, pool)
  local result = {}
  for _, pickup in ipairs(snapshot.pickups) do
    if pickup.pool == pool then
      result[#result + 1] = pickup
    end
  end
  return result
end

local function events_of_type(events, event_type)
  local result = {}
  for _, event in ipairs(events) do
    if event.event_type == event_type then
      result[#result + 1] = event
    end
  end
  return result
end

local function count_drops_by_kind(drops)
  local counts = {}
  for _, drop in ipairs(drops) do
    counts[drop.pickup_kind] = (counts[drop.pickup_kind] or 0) + 1
  end
  return counts
end

local function build_natural_feed_rng(
  spawn_x_m,
  permanent_speed_levels,
  feed_by_tick,
  roll_by_tick,
  max_feed_tick
)
  local units = {
    0.5,
    unit_for_safe_x(spawn_x_m),
    unit_for_safe_y(0),
  }
  local int_values = {}
  local target_x_by_tick = {}
  local x_m = spawn_x_m
  local speed_tier = 0
  for tick = 2, max_feed_tick + 1 do
    x_m = x_m + Formulas.effectiveSpeedMps(
      permanent_speed_levels,
      speed_tier,
      false,
      false,
      false
    ) / Config.TICK_RATE
    local spawn_tick = tick - 1
    if feed_by_tick[spawn_tick] ~= nil then
      target_x_by_tick[spawn_tick] = x_m
    end
    local picked = feed_by_tick[tick]
    if picked ~= nil and picked == Protocol.PICKUP_KINDS.SPEED_PICKUP then
      speed_tier = speed_tier + 1
    end
  end
  for spawn_tick = 6, max_feed_tick, 6 do
    int_values[#int_values + 1] = roll_by_tick[spawn_tick] or 1
    if target_x_by_tick[spawn_tick] ~= nil then
      units[#units + 1] = unit_for_natural_x(target_x_by_tick[spawn_tick])
      units[#units + 1] = unit_for_natural_y(0)
    else
      units[#units + 1] = 0.0
      units[#units + 1] = 0.0
    end
  end
  return FakeRng.new({
    int_values = int_values,
    int_default = 1,
    unit_values = units,
    unit_default = 0.0,
  })
end

describe("server.arena 公开门面：DropPool 阵亡掉落与生命周期", function()
  local function push_all(target, values)
    for _, value in ipairs(values or {}) do
      target[#target + 1] = value
    end
  end

  local function scripted_rng()
    local floats = {}
    local ints = {}
    local rng = {}
    function rng:range_float(min_value, max_value)
      local value = table.remove(floats, 1)
      if value == nil then
        return (min_value + max_value) * 0.5
      end
      assert.is_true(value >= min_value - EPSILON and value <= max_value + EPSILON)
      return value
    end
    function rng:range_int(min_value, max_value)
      local value = table.remove(ints, 1)
      if value == nil then
        return min_value
      end
      assert.is_true(value >= min_value and value <= max_value)
      return value
    end
    return rng, function(new_floats, new_ints)
      push_all(floats, new_floats)
      push_all(ints, new_ints)
    end
  end

  local function find_account_snake(snapshot, account_id)
    for _, snake in ipairs(snapshot.snakes) do
      if snake.account_id == account_id then
        return snake
      end
    end
    return nil
  end

  local function build_right_wall_victim()
    local account_id = "acc-wall-drop"
    local spawn_x_m = 85
    local spawn_y_m = 50
    local rng, enqueue = scripted_rng()
    enqueue({ 0, spawn_x_m, spawn_y_m }, nil)
    local sim = Core.Simulation.new({ rng = rng, npc_enabled = false })
    assert.is_true(sim:submit(account_id, enter_message(1, account_id .. ":enter"), SPAWN_TICK))
    assert.is_true(sim:submit(
      account_id,
      select_color_message(2, account_id .. ":color", 5),
      SPAWN_TICK
    ))
    assert.are.equal(SPAWN_TICK, sim:step())
    sim:drain_events()
    local victim = assert(find_account_snake(sim:snapshot(), account_id))
    local victim_id = victim.entity_id

    local positions = { [1] = spawn_x_m }
    local pickup_kind_by_tick = {
      [7] = Protocol.PICKUP_KINDS.SPEED_PICKUP,
      [13] = Protocol.PICKUP_KINDS.SPEED_PICKUP,
      [19] = Protocol.PICKUP_KINDS.SPEED_PICKUP,
      [25] = Protocol.PICKUP_KINDS.SPEED_PICKUP,
      [31] = Protocol.PICKUP_KINDS.FOOD5,
    }
    local speed_tier = 0
    for tick = 2, 32 do
      positions[tick] = positions[tick - 1] + Formulas.effectiveSpeedMps(
        0, speed_tier, false, false, false
      ) / Config.TICK_RATE
      if pickup_kind_by_tick[tick] == Protocol.PICKUP_KINDS.SPEED_PICKUP then
        speed_tier = speed_tier + 1
      end
    end
    local natural_by_spawn_tick = {
      [6] = { roll = 651, x_m = positions[7] },
      [12] = { roll = 651, x_m = positions[13] },
      [18] = { roll = 651, x_m = positions[19] },
      [24] = { roll = 651, x_m = positions[25] },
      [30] = { roll = FOOD5_ROLL, x_m = positions[31] },
    }

    local score_at_25
    local last_segment_count = 1
    for _ = 1, 600 do
      local next_tick = sim:snapshot().tick + 1
      local feed = natural_by_spawn_tick[next_tick]
      if feed ~= nil then
        enqueue({ feed.x_m, spawn_y_m }, { feed.roll })
      end
      sim:step()
      local snapshot = sim:snapshot()
      local events = sim:drain_events()
      victim = find_account_snake(snapshot, account_id)
      if victim == nil then
        local death_event
        for _, event in ipairs(events) do
          if event.event_type == Protocol.EVENT_TYPES.DEATH and event.entity_id == victim_id then
            death_event = event
          end
        end
        return {
          sim = sim,
          victim_id = victim_id,
          death_event = death_event,
          segment_count = last_segment_count,
          death_tick_events = events,
          enqueue = enqueue,
        }
      end
      last_segment_count = #victim.segments
      if next_tick == 25 then
        assert.are.equal(4, victim.stat_pickup_counts.speed)
        score_at_25 = victim.score
      elseif next_tick == 32 then
        assert.are.equal(4, victim.stat_pickup_counts.speed)
        assert.are.equal(score_at_25 + Config.FOOD.Food5.SCORE, victim.score)
      end
    end
    error("撞墙测试蛇未在预期时间内死亡")
  end

  it("撞墙死亡全部爆出物内缩到自然安全线且墙边属性道具先拾取不撞墙死", function()
    local case = build_right_wall_victim()
    local sim = case.sim
    assert.is_not_nil(case.death_event)
    assert.are.equal("wall", case.death_event.cause)
    local min_x = -HALF_WIDTH_M + NATURAL_MARGIN_M
    local max_x = HALF_WIDTH_M - NATURAL_MARGIN_M
    local min_y = -HALF_HEIGHT_M + NATURAL_MARGIN_M
    local max_y = HALF_HEIGHT_M - NATURAL_MARGIN_M
    local snapshot = sim:snapshot()
    local snapshot_drops = {}
    for _, pickup in ipairs(pickups_in_pool(snapshot, Protocol.PICKUP_POOLS.DROP)) do
      snapshot_drops[pickup.entity_id] = pickup
      assert.is_true(pickup.x_m >= min_x - EPSILON and pickup.x_m <= max_x + EPSILON)
      assert.is_true(pickup.y_m >= min_y - EPSILON and pickup.y_m <= max_y + EPSILON)
      assert.is_true(math.abs(pickup.x_m) < HALF_WIDTH_M and math.abs(pickup.y_m) < HALF_HEIGHT_M)
    end
    local drop_events = {}
    for _, event in ipairs(case.death_tick_events) do
      if event.event_type == Protocol.EVENT_TYPES.DROP and event.source_entity_id == case.victim_id then
        drop_events[#drop_events + 1] = event
      end
    end
    for _, event in ipairs(drop_events) do
      local item = assert(snapshot_drops[event.pickup_id])
      assert.are.equal(item.x_m, event.x_m)
      assert.are.equal(item.y_m, event.y_m)
    end
    local counts = count_drops_by_kind(drop_events)
    local food10_count = Formulas.deathFood10DropCount(case.segment_count, 0)
    local speed_drop_count = Formulas.statPickupDropCount(4)
    assert.are.equal(food10_count + speed_drop_count, #drop_events)
    assert.are.equal(food10_count, counts[Protocol.PICKUP_KINDS.FOOD10])
    assert.are.equal(speed_drop_count, counts[Protocol.PICKUP_KINDS.SPEED_PICKUP])

    local golden_angle = math.pi * (3 - math.sqrt(5))
    local radius = Config.DROP_POOL.STAT_PICKUP_SCATTER_RADIUS_M
    local speed_index = 0
    for _, event in ipairs(drop_events) do
      if event.pickup_kind == Protocol.PICKUP_KINDS.SPEED_PICKUP then
        speed_index = speed_index + 1
        local raw_x = case.death_event.x_m + math.cos(speed_index * golden_angle) * radius
        local raw_y = case.death_event.y_m + math.sin(speed_index * golden_angle) * radius
        local expected_x = math.max(min_x, math.min(max_x, raw_x))
        assert.is_true(math.abs(event.x_m - expected_x) < EPSILON)
        assert.is_true(math.abs(event.y_m - raw_y) < EPSILON, "安全方向上的散落偏移不应改变")
      end
    end

    for _, permanent_speed in ipairs({ 0, Config.ATTRIBUTES.SPEED.MAX_BASE_TIERS }) do
      local run_case = build_right_wall_victim()
      local run_sim = run_case.sim
      local eater_id = "acc-eater-" .. tostring(permanent_speed)
      assert.is_true(run_sim:set_account_context(eater_id, {
        permanent_levels = { SPEED = permanent_speed },
      }))
      local run_target
      for _, pickup in ipairs(pickups_in_pool(run_sim:snapshot(), Protocol.PICKUP_POOLS.DROP)) do
        if pickup.pickup_kind == Protocol.PICKUP_KINDS.SPEED_PICKUP
          and (run_target == nil or pickup.x_m < run_target.x_m)
        then
          run_target = pickup
        end
      end
      run_target = assert(run_target)
      local speed_step_m = Formulas.effectiveSpeedMps(permanent_speed, 0, false, false, false)
        / Config.TICK_RATE
      local moves_to_target = SPAWN_PROTECTION_TICKS + 1 + math.ceil(10 / speed_step_m)
      local eater_spawn_x = run_target.x_m - moves_to_target * speed_step_m
      local spawn_tick = run_sim:snapshot().tick + 1
      assert.is_true(eater_spawn_x > -HALF_WIDTH_M + Config.SPAWN.BOUNDARY_MARGIN_M)
      assert.is_true(eater_spawn_x < HALF_WIDTH_M - Config.SPAWN.BOUNDARY_MARGIN_M)
      run_case.enqueue({ 0, eater_spawn_x, run_target.y_m }, nil)
      assert.is_true(run_sim:submit(eater_id, enter_message(1, eater_id .. ":enter"), spawn_tick))
      assert.is_true(run_sim:submit(
        eater_id,
        select_color_message(2, eater_id .. ":color", 6),
        spawn_tick
      ))
      assert.are.equal(spawn_tick, run_sim:step())
      run_sim:drain_events()
      local eater_before_run = assert(find_account_snake(run_sim:snapshot(), eater_id))
      local speed_count_before = eater_before_run.stat_pickup_counts.speed

      local picked = false
      local eater_died = false
      local failure_detail = ""
      for _ = 1, moves_to_target + 20 do
        run_sim:step()
        local after = run_sim:snapshot()
        local events = run_sim:drain_events()
        local target_still_present = false
        for _, pickup in ipairs(pickups_in_pool(after, Protocol.PICKUP_POOLS.DROP)) do
          if pickup.entity_id == run_target.entity_id then
            target_still_present = true
          end
        end
        local matching_pickup_event = false
        for _, event in ipairs(events) do
          if event.event_type == Protocol.EVENT_TYPES.DEATH and event.entity_id == eater_before_run.entity_id then
            eater_died = true
            failure_detail = string.format(
              "cause=%s death_x=%.3f target_x=%.3f target_y=%.3f tick=%d",
              tostring(event.cause), event.x_m or -1, run_target.x_m, run_target.y_m, after.tick
            )
          end
          if event.event_type == Protocol.EVENT_TYPES.PICKUP
            and event.pickup_id == run_target.entity_id
            and event.pickup_kind == Protocol.PICKUP_KINDS.SPEED_PICKUP
            and event.entity_id == eater_before_run.entity_id
          then
            matching_pickup_event = true
          end
        end
        local eater_after = find_account_snake(after, eater_id)
        if not target_still_present then
          assert.is_true(matching_pickup_event, "目标掉落消失必须由观察者拾取事件解释")
          assert.is_not_nil(eater_after, "吃到目标道具的同一拍观察者必须存活")
          assert.is_false(eater_died, "永久速度档 " .. tostring(permanent_speed) .. " 拾取前不应死亡")
          assert.are.equal(0, eater_after.buffs.protection_ticks, "拾取时必须已无出生保护")
          assert.are.equal(0, eater_after.stat_pickup_counts.magnet, "测试蛇不得依赖吸力")
          local expected_gain = permanent_speed == 0 and 1 or 0
          assert.are.equal(speed_count_before + expected_gain, eater_after.stat_pickup_counts.speed)
          picked = true
          break
        end
        assert.is_false(
          eater_died,
          "永久速度档 " .. tostring(permanent_speed) .. " 观察者不应撞墙死亡 " .. failure_detail
        )
      end
      assert.is_true(picked, "永久速度档 " .. tostring(permanent_speed) .. " 观察者未吃到墙边属性道具")
    end
  end)

  it("最低配置阵亡立即产出 1 个 Food10，快照可观察所属池与完整过期 tick", function()
    local sim = Core.Simulation.new({ rng = wall_spawn_rng() })
    spawn_at_wall(sim, "acc-drop-1")
    local dead = sim:snapshot().snakes[1]
    local death_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS
    step_until_tick(sim, death_tick)

    local snapshot = sim:snapshot()
    assert.are.same({}, snapshot.snakes)
    local drops = pickups_in_pool(snapshot, Protocol.PICKUP_POOLS.DROP)
    assert.are.equal(1, #drops)
    local drop = drops[1]
    assert.are.equal(Protocol.PICKUP_KINDS.FOOD10, drop.pickup_kind)
    assert.are.equal(Protocol.PICKUP_POOLS.DROP, drop.pool)
    assert.are.equal(DROP_LIFETIME_TICKS, drop.expires_in_ticks)
    assert.are.equal("integer", math.type(drop.expires_in_ticks))
    assert.is_nil(drop.cooldown_entity_id)
    assert.is_nil(drop.cooldown_ticks)
    assert.is_true(math.abs(drop.x_m - HALF_WIDTH_M) < 5 + EPSILON)
    for i, pickup in ipairs(snapshot.pickups) do
      if pickup.entity_id == drop.entity_id then
        assert.is_false(pcall(function()
          snapshot.pickups[i].expires_in_ticks = 0
        end))
        break
      end
    end

    local events = sim:drain_events()
    local drop_events = events_of_type(events, Protocol.EVENT_TYPES.DROP)
    assert.are.equal(1, #drop_events)
    local drop_event = drop_events[1]
    assert.are.equal(death_tick, drop_event.tick)
    assert.are.equal(drop.entity_id, drop_event.pickup_id)
    assert.are.equal(Protocol.PICKUP_KINDS.FOOD10, drop_event.pickup_kind)
    assert.are.equal(dead.entity_id, drop_event.source_entity_id)
    assert.are.equal(drop.x_m, drop_event.x_m)
    assert.are.equal(drop.y_m, drop_event.y_m)
  end)

  it("蛇身掉落扣除永久蛇身等级，仅计本局成长节与基础节", function()
    local spawn_x_m = 80
    local step_m = Config.MOVEMENT.BASE_SPEED_MPS / Config.TICK_RATE
    local feed_ticks = { 6, 12, 18, 24 }
    local units = {
      0.5,
      unit_for_safe_x(spawn_x_m),
      unit_for_safe_y(0),
    }
    for _, tick in ipairs(feed_ticks) do
      local pickup_x_m = spawn_x_m + tick * step_m
      units[#units + 1] = unit_for_natural_x(pickup_x_m)
      units[#units + 1] = unit_for_natural_y(0)
    end
    local rng = FakeRng.new({
      unit_values = units,
      unit_default = 0.0,
      int_default = FOOD5_ROLL,
    })
    local sim = Core.Simulation.new({ rng = rng, npc_enabled = false })
    assert.is_true(sim:set_account_context("acc-grow", {
      permanent_levels = { SNAKE_BODY = 2 },
    }))
    assert.are.equal(true, sim:submit(
      "acc-grow",
      enter_message(1, "acc-grow:enter"),
      SPAWN_TICK
    ))
    assert.are.equal(true, sim:submit(
      "acc-grow",
      select_color_message(2, "acc-grow:color", 4),
      SPAWN_TICK
    ))
    assert.are.equal(SPAWN_TICK, sim:step())
    sim:drain_events()
    local dead = sim:snapshot().snakes[1]
    assert.are.equal(Config.SCORE.INITIAL + 2 * Config.SCORE.PER_SEGMENT, dead.score)
    assert.are.equal(3, #dead.segments)

    step_until_tick(sim, feed_ticks[#feed_ticks] + 1)
    local grown = sim:snapshot().snakes[1]
    assert.are.equal(
      Config.SCORE.INITIAL + 2 * Config.SCORE.PER_SEGMENT
        + #feed_ticks * Config.FOOD.Food5.SCORE,
      grown.score
    )
    assert.are.equal(5, #grown.segments)
    sim:drain_events()

    local death_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS
    step_until_tick(sim, death_tick)
    local snapshot = sim:snapshot()
    assert.are.same({}, snapshot.snakes)
    local drops = pickups_in_pool(snapshot, Protocol.PICKUP_POOLS.DROP)
    local expected_food10 = 3
    assert.are.equal(expected_food10, #drops)
    for _, drop in ipairs(drops) do
      assert.are.equal(Protocol.PICKUP_KINDS.FOOD10, drop.pickup_kind)
      assert.is_true(math.abs(drop.x_m - HALF_WIDTH_M) < 6 + EPSILON)
      assert.is_true(math.abs(drop.y_m) < 6 + EPSILON)
    end
    local drop_events = events_of_type(sim:drain_events(), Protocol.EVENT_TYPES.DROP)
    assert.are.equal(expected_food10, #drop_events)
    for _, event in ipairs(drop_events) do
      assert.are.equal(Protocol.PICKUP_KINDS.FOOD10, event.pickup_kind)
      assert.are.equal(dead.entity_id, event.source_entity_id)
      assert.are.equal(death_tick, event.tick)
    end
  end)

  it("局内属性道具按 min(5, floor(n * 0.5)) 爆出同类，永久强化绝不爆出", function()
    local feed_by_tick = {}
    local rolls = {}
    local function schedule(tick, kind, roll)
      feed_by_tick[tick] = kind
      rolls[tick] = roll
    end
    schedule(6, Protocol.PICKUP_KINDS.SPEED_PICKUP, 651)
    schedule(12, Protocol.PICKUP_KINDS.SPEED_PICKUP, 700)
    for i = 0, 3 do
      schedule(18 + i * 6, Protocol.PICKUP_KINDS.SIZE_PICKUP, 701)
    end
    for i = 0, 9 do
      schedule(42 + i * 6, Protocol.PICKUP_KINDS.MAGNET_PICKUP, 751)
    end
    local rng = build_natural_feed_rng(0, 3, feed_by_tick, rolls, 96)
    local sim = Core.Simulation.new({ rng = rng, npc_enabled = false })
    assert.is_true(sim:set_account_context("acc-stat", {
      permanent_levels = { SPEED = 3, SIZE = 2, MAGNET = 1 },
    }))
    assert.are.equal(true, sim:submit("acc-stat", enter_message(1, "acc-stat:enter"), SPAWN_TICK))
    assert.are.equal(true, sim:submit(
      "acc-stat",
      select_color_message(2, "acc-stat:color", 6),
      SPAWN_TICK
    ))
    assert.are.equal(SPAWN_TICK, sim:step())
    local dead = sim:snapshot().snakes[1]
    sim:drain_events()

    step_until_tick(sim, 97)
    local grown = sim:snapshot().snakes[1]
    assert.is_not_nil(grown)
    assert.are.same({
      speed = 2,
      size = 4,
      magnet = 10,
    }, grown.stat_pickup_counts)
    sim:drain_events()

    local death_tick = nil
    for _ = 1, 1000 do
      sim:step()
      local snap = sim:snapshot()
      if #snap.snakes == 0 then
        death_tick = snap.tick
        break
      end
    end
    assert.is_not_nil(death_tick)
    assert.is_true(death_tick > 97)

    local snapshot = sim:snapshot()
    local drops = pickups_in_pool(snapshot, Protocol.PICKUP_POOLS.DROP)
    local counts = count_drops_by_kind(drops)
    assert.are.equal(1, counts[Protocol.PICKUP_KINDS.FOOD10])
    assert.are.equal(1, counts[Protocol.PICKUP_KINDS.SPEED_PICKUP])
    assert.are.equal(2, counts[Protocol.PICKUP_KINDS.SIZE_PICKUP])
    assert.are.equal(5, counts[Protocol.PICKUP_KINDS.MAGNET_PICKUP])
    assert.are.equal(9, #drops)

    local events = sim:drain_events()
    local death_events = events_of_type(events, Protocol.EVENT_TYPES.DEATH)
    assert.are.equal(1, #death_events)
    local death = death_events[1]
    assert.are.equal(death_tick, death.tick)
    assert.are.equal(dead.entity_id, death.entity_id)
    for _, drop in ipairs(drops) do
      assert.is_nil(drop.cooldown_entity_id)
      assert.is_nil(drop.cooldown_ticks)
      assert.is_true(drop.x_m >= NATURAL_MIN_X_M - EPSILON and drop.x_m <= NATURAL_MAX_X_M + EPSILON)
      assert.is_true(drop.y_m >= NATURAL_MIN_Y_M - EPSILON and drop.y_m <= NATURAL_MAX_Y_M + EPSILON)
    end
    local drop_events = events_of_type(events, Protocol.EVENT_TYPES.DROP)
    assert.are.equal(#drops, #drop_events)
    for _, event in ipairs(drop_events) do
      assert.are.equal(dead.entity_id, event.source_entity_id)
    end
  end)

  it("阵亡时头顶 SkillPickup 原地爆出 1 件并在压墙处内缩", function()
    local feed_by_tick = {
      [6] = Protocol.PICKUP_KINDS.INK_BOMB,
    }
    local roll_by_tick = {
      [6] = 810,
    }
    local rng = build_natural_feed_rng(80, 0, feed_by_tick, roll_by_tick, 6)
    local sim = Core.Simulation.new({ rng = rng })
    assert.are.equal(true, sim:submit("acc-skill", enter_message(1, "acc-skill:enter"), SPAWN_TICK))
    assert.are.equal(true, sim:submit(
      "acc-skill",
      select_color_message(2, "acc-skill:color", 9),
      SPAWN_TICK
    ))
    assert.are.equal(SPAWN_TICK, sim:step())
    local dead = sim:snapshot().snakes[1]
    sim:drain_events()

    step_until_tick(sim, 7)
    local holding = sim:snapshot().snakes[1]
    assert.are.equal(Protocol.PICKUP_KINDS.INK_BOMB, holding.held_skill)
    sim:drain_events()

    local death_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS
    step_until_tick(sim, death_tick)
    local snapshot = sim:snapshot()
    local drops = pickups_in_pool(snapshot, Protocol.PICKUP_POOLS.DROP)
    local counts = count_drops_by_kind(drops)
    assert.are.equal(1, counts[Protocol.PICKUP_KINDS.FOOD10])
    assert.are.equal(1, counts[Protocol.PICKUP_KINDS.INK_BOMB])
    assert.are.equal(2, #drops)

    local events = sim:drain_events()
    local death = assert(events_of_type(events, Protocol.EVENT_TYPES.DEATH)[1])
    local skill_drop = nil
    for _, drop in ipairs(drops) do
      if drop.pickup_kind == Protocol.PICKUP_KINDS.INK_BOMB then
        skill_drop = drop
      end
    end
    assert.is_not_nil(skill_drop)
    local safe_max_x = HALF_WIDTH_M - NATURAL_MARGIN_M
    local safe_max_y = HALF_HEIGHT_M - NATURAL_MARGIN_M
    local expected_x = math.max(-safe_max_x, math.min(safe_max_x, death.x_m))
    local expected_y = math.max(-safe_max_y, math.min(safe_max_y, death.y_m))
    assert.are.equal(expected_x, skill_drop.x_m)
    assert.are.equal(expected_y, skill_drop.y_m)
    assert.are.equal(DROP_LIFETIME_TICKS, skill_drop.expires_in_ticks)
    local drop_events = events_of_type(events, Protocol.EVENT_TYPES.DROP)
    assert.are.equal(2, #drop_events)
    for _, event in ipairs(drop_events) do
      assert.are.equal(dead.entity_id, event.source_entity_id)
    end
  end)

  it("掉落物 1800 tick 后过期，且与 NaturalSpawnPool 计数和补充互不影响", function()
    local sim = Core.Simulation.new({ rng = wall_spawn_rng() })
    spawn_at_wall(sim, "acc-expire")
    local death_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS
    step_until_tick(sim, death_tick)
    local snapshot = sim:snapshot()
    local drops = pickups_in_pool(snapshot, Protocol.PICKUP_POOLS.DROP)
    local naturals = pickups_in_pool(snapshot, Protocol.PICKUP_POOLS.NATURAL)
    assert.are.equal(1, #drops)
    assert.are.equal(math.floor(death_tick / TICKS_PER_NATURAL_SPAWN), #naturals)
    local drop_id = drops[1].entity_id
    assert.are.equal(DROP_LIFETIME_TICKS, drops[1].expires_in_ticks)
    for _, pickup in ipairs(naturals) do
      assert.are_not.equal(Protocol.PICKUP_KINDS.FOOD10, pickup.pickup_kind)
      assert.is_nil(pickup.expires_in_ticks)
    end
    sim:drain_events()
    -- 玩家阵亡后离开房间（公开接缝），已掉落物留在场地按原时钟过期，不被自动复活后的蛇拾取干扰。
    assert.is_true(sim:leave("acc-expire"))

    step_until_tick(sim, death_tick + DROP_LIFETIME_TICKS - 1)
    local before_expiry = sim:snapshot()
    local still_there = nil
    for _, pickup in ipairs(before_expiry.pickups) do
      if pickup.entity_id == drop_id then
        still_there = pickup
      end
    end
    assert.is_not_nil(still_there)
    assert.are.equal(1, still_there.expires_in_ticks)
    assert.are.equal("integer", math.type(still_there.expires_in_ticks))
    assert.are.equal(
      Config.NATURAL_SPAWN_POOL.MAX_COUNT,
      #pickups_in_pool(before_expiry, Protocol.PICKUP_POOLS.NATURAL)
    )
    assert.are.same({}, sim:drain_events())

    step_until_tick(sim, death_tick + DROP_LIFETIME_TICKS)
    local expired = sim:snapshot()
    assert.are.equal(0, #pickups_in_pool(expired, Protocol.PICKUP_POOLS.DROP))
    local full_naturals = pickups_in_pool(expired, Protocol.PICKUP_POOLS.NATURAL)
    assert.are.equal(Config.NATURAL_SPAWN_POOL.MAX_COUNT, #full_naturals)
    step_until_tick(sim, expired.tick + TICKS_PER_NATURAL_SPAWN)
    local refilled = sim:snapshot()
    assert.are.equal(0, #pickups_in_pool(refilled, Protocol.PICKUP_POOLS.DROP))
    assert.are.equal(
      Config.NATURAL_SPAWN_POOL.MAX_COUNT,
      #pickups_in_pool(refilled, Protocol.PICKUP_POOLS.NATURAL)
    )
  end)

  it("存活中主动退房立即清理蛇体与局内收获且不产生任何掉落", function()
    local feed_by_tick = {
      [6] = Protocol.PICKUP_KINDS.SPEED_PICKUP,
      [12] = Protocol.PICKUP_KINDS.SPEED_PICKUP,
      [18] = Protocol.PICKUP_KINDS.INK_BOMB,
    }
    local roll_by_tick = {
      [6] = 651,
      [12] = 651,
      [18] = 810,
    }
    local rng = build_natural_feed_rng(0, 0, feed_by_tick, roll_by_tick, 18)
    local sim = Core.Simulation.new({ rng = rng })
    assert.are.equal(true, sim:submit("acc-leave", enter_message(1, "acc-leave:enter"), SPAWN_TICK))
    assert.are.equal(true, sim:submit(
      "acc-leave",
      select_color_message(2, "acc-leave:color", 3),
      SPAWN_TICK
    ))
    assert.are.equal(SPAWN_TICK, sim:step())
    sim:drain_events()

    step_until_tick(sim, 19)
    local before_leave = sim:snapshot()
    assert.are.equal(1, #before_leave.snakes)
    assert.are.equal(2, before_leave.snakes[1].stat_pickup_counts.speed)
    assert.are.equal(Protocol.PICKUP_KINDS.INK_BOMB, before_leave.snakes[1].held_skill)
    assert.are.equal(0, #pickups_in_pool(before_leave, Protocol.PICKUP_POOLS.DROP))
    sim:drain_events()

    assert.is_true(sim:leave("acc-leave"))
    assert.is_false(sim:leave("acc-leave"))
    local left = sim:snapshot("acc-leave")
    assert.are.same({}, left.snakes)
    assert.are.same({}, left.revive_waiting)
    assert.is_nil(left.local_player)
    assert.are.equal(0, #pickups_in_pool(left, Protocol.PICKUP_POOLS.DROP))
    assert.are.same({}, events_of_type(sim:drain_events(), Protocol.EVENT_TYPES.DROP))

    step_until_tick(sim, left.tick + 2)
    assert.are.equal(0, #pickups_in_pool(sim:snapshot(), Protocol.PICKUP_POOLS.DROP))
    assert.are.same({}, events_of_type(sim:drain_events(), Protocol.EVENT_TYPES.DROP))
  end)

  it("存活中主动退房同时清理已放置的 MudSwamp 且不产生掉落", function()
    local feed_by_tick = {
      [6] = Protocol.PICKUP_KINDS.MUD_SWAMP,
    }
    local roll_by_tick = {
      [6] = 850,
    }
    local rng = build_natural_feed_rng(0, 0, feed_by_tick, roll_by_tick, 6)
    local sim = Core.Simulation.new({ rng = rng })
    assert.are.equal(true, sim:submit("acc-mud", enter_message(1, "acc-mud:enter"), SPAWN_TICK))
    assert.are.equal(true, sim:submit(
      "acc-mud",
      select_color_message(2, "acc-mud:color", 7),
      SPAWN_TICK
    ))
    assert.are.equal(SPAWN_TICK, sim:step())
    sim:drain_events()

    step_until_tick(sim, 7)
    assert.are.equal(Protocol.SKILLS.MUD_SWAMP, sim:snapshot().snakes[1].held_skill)
    assert.are.equal(true, sim:submit(
      "acc-mud",
      cast_skill_message(3, "acc-mud:cast", Protocol.SKILLS.MUD_SWAMP),
      8
    ))
    step_until_tick(sim, 8)
    local cast_snapshot = sim:snapshot()
    assert.are.equal(1, #cast_snapshot.placed)
    assert.are.equal(Protocol.PLACED_KINDS.MUD_SWAMP, cast_snapshot.placed[1].kind)
    assert.is_nil(cast_snapshot.snakes[1].held_skill)
    assert.are.equal(0, #pickups_in_pool(cast_snapshot, Protocol.PICKUP_POOLS.DROP))
    sim:drain_events()

    assert.is_true(sim:leave("acc-mud"))
    local left = sim:snapshot("acc-mud")
    assert.are.same({}, left.snakes)
    assert.are.same({}, left.placed)
    assert.are.same({}, left.revive_waiting)
    assert.are.equal(0, #pickups_in_pool(left, Protocol.PICKUP_POOLS.DROP))
    assert.are.same({}, events_of_type(sim:drain_events(), Protocol.EVENT_TYPES.DROP))
  end)

  it("DropPool 软上限 300 淘汰最早生成项且与满额自然池计数隔离", function()
    local soft_cap = Config.DROP_POOL.SOFT_CAP
    local natural_cap = Config.NATURAL_SPAWN_POOL.MAX_COUNT
    local safe_min_x = -HALF_WIDTH_M + Config.SPAWN.BOUNDARY_MARGIN_M
    local safe_max_x = HALF_WIDTH_M - Config.SPAWN.BOUNDARY_MARGIN_M
    local safe_min_y = -HALF_HEIGHT_M + Config.SPAWN.BOUNDARY_MARGIN_M
    local safe_max_y = HALF_HEIGHT_M - Config.SPAWN.BOUNDARY_MARGIN_M
    local pending_units = {}
    local rng = {
      range_float = function(_, min_value, max_value)
        local fn = table.remove(pending_units, 1)
        local unit = fn and fn() or 0.03
        return min_value + (max_value - min_value) * unit
      end,
      range_int = function(_, a, _b)
        return a
      end,
    }
    local sim = Core.Simulation.new({ rng = rng, npc_enabled = false })

    -- 公开 Simulation 自然刷新将自然池补满 100（软上限生效前自然池已达上限）。
    while true do
      sim:step()
      sim:drain_events()
      local naturals = pickups_in_pool(sim:snapshot(), Protocol.PICKUP_POOLS.NATURAL)
      if #naturals >= natural_cap then
        break
      end
    end
    local initial_naturals = pickups_in_pool(sim:snapshot(), Protocol.PICKUP_POOLS.NATURAL)
    assert.are.equal(natural_cap, #initial_naturals)
    local initial_natural_ids = {}
    local initial_natural_set = {}
    for _, natural in ipairs(initial_naturals) do
      initial_natural_ids[#initial_natural_ids + 1] = natural.entity_id
      initial_natural_set[natural.entity_id] = true
    end
    local function assert_original_naturals_preserved(snapshot, stage_label)
      local current_naturals = pickups_in_pool(snapshot, Protocol.PICKUP_POOLS.NATURAL)
      assert.are.equal(natural_cap, #current_naturals, stage_label .. " 自然池总数应维持满额")
      local current_set = {}
      for _, natural in ipairs(current_naturals) do
        current_set[natural.entity_id] = true
      end
      for _, natural_id in ipairs(initial_natural_ids) do
        assert.is_true(
          current_set[natural_id],
          stage_label .. " 原有自然物 ID 不应被掉落软上限淘汰: " .. tostring(natural_id)
        )
      end
    end

    local per_wave = 60
    local wave_count = 6
    local total_spawned_drops = per_wave * wave_count
    assert.are.equal(360, total_spawned_drops)
    assert.are.equal(60, total_spawned_drops - soft_cap)

    local spawned_drop_ids = {}
    local seen_drop_ids = {}
    local overflow_check_count = 0
    local function record_snapshot_drops(snapshot)
      local current_drop_count = 0
      for _, pickup in ipairs(snapshot.pickups) do
        if pickup.pool == Protocol.PICKUP_POOLS.DROP then
          current_drop_count = current_drop_count + 1
          if not seen_drop_ids[pickup.entity_id] then
            seen_drop_ids[pickup.entity_id] = true
            spawned_drop_ids[#spawned_drop_ids + 1] = pickup.entity_id
          end
        end
      end
      if current_drop_count == soft_cap and #spawned_drop_ids > soft_cap then
        overflow_check_count = overflow_check_count + 1
        assert_original_naturals_preserved(snapshot, "软上限溢出阶段")
      end
    end
    for w = 1, wave_count do
      local accounts = {}
      pending_units = {}
      for i = 1, per_wave do
        local account_id = string.format("drop-wave-%d-%d", w, i)
        accounts[i] = account_id
        local row = (i - 1) % 20
        local col = math.floor((i - 1) / 20)
        local tx = -88 + col * 6
        local ty = -76 + row * 8
        local ux = (tx - safe_min_x) / (safe_max_x - safe_min_x)
        local uy = (ty - safe_min_y) / (safe_max_y - safe_min_y)
        pending_units[#pending_units + 1] = function() return 1.0 end
        pending_units[#pending_units + 1] = function() return ux end
        pending_units[#pending_units + 1] = function() return uy end
      end
      local submit_tick = sim:snapshot().tick + 1
      for i = 1, per_wave do
        assert.is_true(sim:submit(
          accounts[i],
          enter_message(1, accounts[i] .. ":enter"),
          submit_tick
        ))
        assert.is_true(sim:submit(
          accounts[i],
          select_color_message(2, accounts[i] .. ":color", (i % 12) + 1),
          submit_tick
        ))
      end
      assert.are.equal(submit_tick, sim:step())
      assert.are.equal(0, #pending_units, "蛇出生应在本拍阶段①消耗全部预定随机数")
      sim:drain_events()
      assert.are.equal(per_wave, #sim:snapshot().snakes)
      record_snapshot_drops(sim:snapshot())

      for _ = 1, 130 do
        sim:step()
        sim:drain_events()
        record_snapshot_drops(sim:snapshot())
        if #sim:snapshot().snakes == 0 then
          break
        end
      end
      assert.are.equal(0, #sim:snapshot().snakes)
      for _, account_id in ipairs(accounts) do
        assert.is_true(sim:leave(account_id))
      end
    end

    local final_snapshot = sim:snapshot()
    sim:drain_events()
    assert.is_true(overflow_check_count >= 1, "多波死亡应覆盖掉落软上限溢出拍点")
    assert_original_naturals_preserved(final_snapshot, "末次满池")
    local drops = pickups_in_pool(final_snapshot, Protocol.PICKUP_POOLS.DROP)
    local naturals = pickups_in_pool(final_snapshot, Protocol.PICKUP_POOLS.NATURAL)
    assert.are.equal(soft_cap, #drops)
    assert.are.equal(natural_cap, #naturals)
    -- 掉落 ID 单调递增即生成顺序：全部出现过的掉落中，除最新 soft_cap 个外均应被淘汰。
    table.sort(spawned_drop_ids)
    assert.is_true(#spawned_drop_ids >= total_spawned_drops)

    local surviving = {}
    for _, drop in ipairs(drops) do
      assert.are.equal(Protocol.PICKUP_KINDS.FOOD10, drop.pickup_kind)
      assert.are.equal(Protocol.PICKUP_POOLS.DROP, drop.pool)
      surviving[drop.entity_id] = true
    end
    for _, natural in ipairs(naturals) do
      assert.is_nil(surviving[natural.entity_id])
      assert.is_true(initial_natural_set[natural.entity_id])
    end
    for i = 1, #spawned_drop_ids - soft_cap do
      assert.is_nil(surviving[spawned_drop_ids[i]], "最早溢出的掉落 ID 应被淘汰: " .. tostring(i))
    end
    for i = #spawned_drop_ids - soft_cap + 1, #spawned_drop_ids do
      assert.is_true(surviving[spawned_drop_ids[i]], "最新 300 个掉落 ID 应保留: " .. tostring(i))
    end
  end)

  it("受击 Food10 在冷却剩 1 拍且贴脸时不拾取，第 134 拍清零、第 135 拍立即拾取同一 ID", function()
    local CAST_TICK = 104
    local spawn_index = (CAST_TICK - 2) / Helpers.NATURAL_SPAWN_INTERVAL_TICKS
    local caster_spawn = Helpers.spawn_for_pickup_position("acc-caster", 0, -5, 0, CAST_TICK - 2)
    local victim_spawn = Helpers.spawn_for_position_at("acc-victim", 6, 0, math.pi, CAST_TICK)
    local sim = Core.Simulation.new({
      rng = Helpers.build_rng(
        { caster_spawn, victim_spawn },
        { [spawn_index] = { roll = AUTO_TURRET_ROLL, x_m = 0, y_m = -5 } },
        { unit_default = 0.0 }
      ),
      npc_enabled = false,
    })
    Helpers.submit_spawns(sim, { caster_spawn, victim_spawn }, {
      ["acc-victim"] = { SNAKE_BODY = 3 },
    })
    assert.are.equal(1, sim:step())
    Helpers.step_to(sim, CAST_TICK - 1)
    sim:drain_events()
    assert.is_true(Helpers.submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.AUTO_TURRET, CAST_TICK))
    assert.are.equal(CAST_TICK, sim:step())

    local hit_snapshot = sim:snapshot()
    local drops0 = Helpers.drops_in_snapshot(hit_snapshot)
    assert.are.equal(1, #drops0)
    local drop = drops0[1]
    local drop_id = drop.entity_id
    local victim = Helpers.find_snake(hit_snapshot, "acc-victim")
    assert.are.equal(VICTIM_COOLDOWN_TICKS, drop.cooldown_ticks)
    assert.are.equal(victim.entity_id, drop.cooldown_entity_id)
    local score_after_hit = victim.score

    assert.is_true(sim:leave("acc-caster"))
    sim:drain_events()

    -- 转向角增量表：使受害者在第 133 拍距掉落物约 0.41 m（< 0.5 m 接触半径）、第 134 拍约 0.08 m，
    -- 但因冷却最后 1 拍仍在第③阶段生效而不可拾，第 135 拍第一个冷却归零后吸收拍立即拾取。
    local turn_deltas = {
      -0.0918841, 0.1717251, 0.0161167, 0.1197697, 0.3254873, 0.1670277,
      0.2351870, 0.2288775, 0.2325129, 0.2498938, 0.2112075, 0.2189324,
      0.2231557, 0.2977206, 0.2196062, 0.2108614, 0.2406596, 0.2245993,
      0.3036315, 0.2394568, 0.2693330, 0.3073536, 0.2303449, 0.2675994,
      0.1829677, 0.1381852, -0.0994778, 0.1356001, -0.2248517, -0.2305517,
      -0.2456792,
    }
    for k = 1, VICTIM_COOLDOWN_TICKS do
      local tick = CAST_TICK + k
      local before_victim = Helpers.find_snake(sim:snapshot(), "acc-victim")
      local target_h = before_victim.heading_rad + turn_deltas[k]
      assert.is_true(sim:submit(
        "acc-victim",
        Protocol.new_message(Protocol.MESSAGE_TYPES.DIRECTION_INPUT, tick, {
          direction_x = math.cos(target_h),
          direction_y = math.sin(target_h),
        }),
        tick
      ))
      assert.are.equal(tick, sim:step())
      local snap = sim:snapshot()
      local victim_now = Helpers.find_snake(snap, "acc-victim")
      local found_drop = nil
      for _, pickup in ipairs(snap.pickups) do
        if pickup.entity_id == drop_id then
          found_drop = pickup
        end
      end
      assert.is_not_nil(found_drop, "冷却期及第 134 拍均不应拾取该 Food10")
      assert.are.equal(score_after_hit, victim_now.score)
      local distance_m = Helpers.distance_between(victim_now, found_drop)
      if k == VICTIM_COOLDOWN_TICKS - 1 then
        assert.are.equal(1, found_drop.cooldown_ticks)
        assert.is_true(distance_m < 0.5, "倒数第 2 拍受害者应真实贴脸但仍被冷却拦截")
      elseif k == VICTIM_COOLDOWN_TICKS then
        assert.is_nil(found_drop.cooldown_ticks, "第 134 拍末冷却清零且仍保留掉落物")
        assert.is_nil(found_drop.cooldown_entity_id)
        assert.is_true(distance_m < 0.5, "第 134 拍受害者距掉落物 < 0.5 m，证明拦截非距离过远")
      else
        assert.are.equal(VICTIM_COOLDOWN_TICKS - k, found_drop.cooldown_ticks)
      end
      local pickups_events = Helpers.events_of_type(sim:drain_events(), Protocol.EVENT_TYPES.PICKUP)
      for _, event in ipairs(pickups_events) do
        assert.are_not.equal(drop_id, event.pickup_id)
      end
    end

    assert.are.equal(CAST_TICK + VICTIM_COOLDOWN_TICKS + 1, 135)
    local pickup_tick = 135
    assert.are.equal(pickup_tick, sim:step())
    local after_pick = sim:snapshot()
    assert.are.equal(0, #Helpers.drops_in_snapshot(after_pick))
    local victim_after = Helpers.find_snake(after_pick, "acc-victim")
    assert.are.equal(score_after_hit + Config.FOOD.Food10.SCORE, victim_after.score)
    local pickup_events = Helpers.events_of_type(sim:drain_events(), Protocol.EVENT_TYPES.PICKUP)
    local matched = 0
    for _, event in ipairs(pickup_events) do
      if event.pickup_id == drop_id then
        matched = matched + 1
        assert.are.equal(pickup_tick, event.tick)
        assert.are.equal(victim.entity_id, event.entity_id)
        assert.are.equal(Protocol.PICKUP_KINDS.FOOD10, event.pickup_kind)
      end
    end
    assert.are.equal(1, matched, "第 135 拍应精确产生 1 条同一掉落 ID 的 PICKUP 事件")
  end)

  it("Food10 冷却期内对受害者远程磁吸不牵引，冷却归零后从 >0.5 m 距离磁吸拾取", function()
    local CAST_TICK = 104
    local spawn_index = (CAST_TICK - 2) / Helpers.NATURAL_SPAWN_INTERVAL_TICKS
    local caster_spawn = Helpers.spawn_for_pickup_position("acc-caster", 0, -5, 0, CAST_TICK - 2)
    local victim_spawn = Helpers.spawn_for_position_at("acc-victim", 6, 0, math.pi, CAST_TICK)
    local vx7, vy7 = Helpers.position_at_tick(victim_spawn, 7)
    local sim = Core.Simulation.new({
      rng = Helpers.build_rng(
        { caster_spawn, victim_spawn },
        {
          [1] = { roll = 901, x_m = vx7 - 0.2, y_m = vy7 }, -- 让受害者持有 GoldenBell 技能道具
          [spawn_index] = { roll = AUTO_TURRET_ROLL, x_m = 0, y_m = -5 },
        },
        { unit_default = 0.0 }
      ),
      npc_enabled = false,
    })
    Helpers.submit_spawns(sim, { caster_spawn, victim_spawn }, {
      ["acc-victim"] = { SNAKE_BODY = 3, MAGNET = 2 },
    })
    assert.are.equal(1, sim:step())
    Helpers.step_to(sim, CAST_TICK - 1)
    sim:drain_events()
    assert.is_true(Helpers.submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.AUTO_TURRET, CAST_TICK))
    assert.are.equal(CAST_TICK, sim:step())

    local hit_snapshot = sim:snapshot()
    local drops0 = Helpers.drops_in_snapshot(hit_snapshot)
    assert.are.equal(1, #drops0)
    local drop = drops0[1]
    local drop_id, drop_x, drop_y = drop.entity_id, drop.x_m, drop.y_m
    assert.is_true(drop.cooldown_ticks > 0)
    assert.is_true(sim:leave("acc-caster"))
    sim:drain_events()

    local turn_deltas = {
      0.2542540, 0.2498304, -0.0636079, -0.1861405, -0.2749943, -0.1680086,
      -0.2458966, -0.2707333, -0.2802522, -0.2346396, -0.2249930, -0.2167963,
      -0.2736052, -0.2556244, -0.2307854, -0.2187671, -0.2272190, -0.2853631,
      -0.2174049, -0.2094076, -0.2307739, -0.2633758, -0.2682000, -0.2440638,
      -0.2389378, -0.1422676, -0.1276582, -0.2793551, -0.0493689, 0.1635411,
      0.2291598,
    }
    -- MAGNET=2 时有效磁吸半径为 1.0 m（> 0.75 m 且 > 0.5 m 接触半径）。
    local magnet_radius_m = Formulas.effectiveMagnetRadiusM(2, 0, false)
    assert.is_near(1.0, magnet_radius_m, 1e-9)

    local semicircle_in_range_ticks = 0
    local last_cooldown_distance_m = nil
    for k = 1, VICTIM_COOLDOWN_TICKS do
      local tick = CAST_TICK + k
      local before_victim = Helpers.find_snake(sim:snapshot(), "acc-victim")
      local target_h = before_victim.heading_rad + turn_deltas[k]
      assert.is_true(sim:submit(
        "acc-victim",
        Protocol.new_message(Protocol.MESSAGE_TYPES.DIRECTION_INPUT, tick, {
          direction_x = math.cos(target_h),
          direction_y = math.sin(target_h),
        }),
        tick
      ))
      assert.are.equal(tick, sim:step())
      local snap = sim:snapshot()
      local victim_now = Helpers.find_snake(snap, "acc-victim")
      local found_drop = nil
      for _, pickup in ipairs(snap.pickups) do
        if pickup.entity_id == drop_id then
          found_drop = pickup
        end
      end
      assert.is_not_nil(found_drop)
      if k >= VICTIM_COOLDOWN_TICKS - 1 then
        assert.are.equal(Protocol.SKILLS.GOLDEN_BELL, victim_now.held_skill, "受害者持技能道具时 Food10 仍走食物拾取")
      end
      assert.is_near(drop_x, found_drop.x_m, EPSILON, "冷却期内食物位置不应被磁吸牵引")
      assert.is_near(drop_y, found_drop.y_m, EPSILON)
      local distance_m = Helpers.distance_between(victim_now, found_drop)
      local dx, dy = found_drop.x_m - victim_now.x_m, found_drop.y_m - victim_now.y_m
      local forward_dot = dx * math.cos(victim_now.heading_rad) + dy * math.sin(victim_now.heading_rad)
      if forward_dot >= -1e-9 and distance_m <= magnet_radius_m then
        semicircle_in_range_ticks = semicircle_in_range_ticks + 1
        assert.is_true(distance_m > 0.5, "磁吸内对照样本应处于接触半径之外")
      end
      if k == VICTIM_COOLDOWN_TICKS then
        last_cooldown_distance_m = distance_m
        assert.is_near(0.75, distance_m, 1e-3, "冷却最后 1 拍受害者应在 0.75 m 处")
        assert.is_true(forward_dot > 0, "0.75 m 掉落物应处于受害者正前方半圆内")
      end
      sim:drain_events()
    end
    assert.is_true(semicircle_in_range_ticks >= 1, "冷却期内应有至少一拍进入磁吸半圆与半径内作为非空转对照")

    -- 第 135 拍（冷却归零后的首个吸收拍）：受害者位于掉落物约 0.59 m 处（> 0.5 m 接触半径、< 1.0 m 磁吸半径），
    -- 若非远程磁吸牵引则不可能在该拍直接碰拾。
    local pickup_tick = 135
    assert.are.equal(pickup_tick, sim:step())
    local after_pick = sim:snapshot()
    local victim_after = Helpers.find_snake(after_pick, "acc-victim")
    assert.are.equal(Protocol.SKILLS.GOLDEN_BELL, victim_after.held_skill)
    local origin_distance = math.sqrt((victim_after.x_m - drop_x)^2 + (victim_after.y_m - drop_y)^2)
    assert.is_true(origin_distance > 0.5 and origin_distance < magnet_radius_m)
    local found_after = nil
    for _, pickup in ipairs(after_pick.pickups) do
      if pickup.entity_id == drop_id then
        found_after = pickup
      end
    end
    assert.is_nil(found_after)
    local matched = 0
    for _, event in ipairs(Helpers.events_of_type(sim:drain_events(), Protocol.EVENT_TYPES.PICKUP)) do
      if event.pickup_id == drop_id then
        matched = matched + 1
        assert.are.equal(pickup_tick, event.tick)
        assert.are.equal(Protocol.PICKUP_KINDS.FOOD10, event.pickup_kind)
      end
    end
    assert.are.equal(1, matched)
    assert.is_not_nil(last_cooldown_distance_m)
  end)

  it("受击 Food10 在受害者冷却期内仍可被旁观蛇远程磁吸牵引并拾取", function()
    local cast_tick = 104
    local turret_spawn_index = assert(math.tointeger((cast_tick - 2) / TICKS_PER_NATURAL_SPAWN))
    local step_m = Formulas.effectiveSpeedMps(0, 0, false, false, false) / Config.TICK_RATE

    local function back_project(target_x_m, target_y_m, heading_rad, moves)
      local current_x_m = target_x_m
      local current_y_m = target_y_m
      for _ = 1, moves do
        current_x_m = current_x_m - math.cos(heading_rad) * step_m
        current_y_m = current_y_m - math.sin(heading_rad) * step_m
      end
      return current_x_m, current_y_m
    end

    local build_exact_rng = FakeRng.exact

    local function run_turret_drop(bystander_x_at_105, bystander_y_at_105, bystander_heading_rad)
      local caster_x_m, caster_y_m = back_project(0.0, -20.0, 0.0, cast_tick - 1)
      local victim_x_m, victim_y_m = back_project(6.0, -20.0, math.pi, cast_tick - 1)
      local bystander_x_m, bystander_y_m = back_project(
        bystander_x_at_105,
        bystander_y_at_105,
        bystander_heading_rad,
        cast_tick
      )
      local turret_item_x_m, turret_item_y_m = back_project(0.0, -20.0, 0.0, 1)
      local float_values = {
        0.0,
        caster_x_m,
        caster_y_m,
        math.pi,
        victim_x_m,
        victim_y_m,
        bystander_heading_rad,
        bystander_x_m,
        bystander_y_m,
      }
      local int_values = {}
      for index = 1, turret_spawn_index do
        int_values[index] = (index == turret_spawn_index) and AUTO_TURRET_ROLL or 1
        if index == turret_spawn_index then
          float_values[#float_values + 1] = turret_item_x_m
          float_values[#float_values + 1] = turret_item_y_m
        else
          float_values[#float_values + 1] = -60.0
          float_values[#float_values + 1] = 60.0
        end
      end
      local sim = Core.Simulation.new({
        rng = build_exact_rng(float_values, int_values),
        npc_enabled = false,
      })
      Helpers.submit_spawns(sim, {
        { account_id = "acc-caster", color_index = 1 },
        { account_id = "acc-victim", color_index = 2 },
        { account_id = "acc-bystander", color_index = 3 },
      }, {
        ["acc-victim"] = { SNAKE_BODY = 3 },
        ["acc-bystander"] = { MAGNET = 8 },
      })
      assert.are.equal(SPAWN_TICK, sim:step())
      Helpers.step_to(sim, cast_tick - 1)
      sim:drain_events()
      assert.is_true(Helpers.submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.AUTO_TURRET, cast_tick))
      assert.are.equal(cast_tick, sim:step())
      return sim, Helpers.drops_in_snapshot(sim:snapshot())
    end

    -- 先用远离炮台的旁观者校准受击 Food10 的真实落点，再令旁观蛇在自身前半圆 >0.5 m 处实施远程磁吸。
    local _, calibrated_drops = run_turret_drop(80.0, 60.0, math.pi / 2)
    assert.are.equal(1, #calibrated_drops)
    local drop_x_m = calibrated_drops[1].x_m
    local drop_y_m = calibrated_drops[1].y_m
    local bystander_heading_rad = -math.pi / 2
    local pull_start_distance_m = 1.95
    local bystander_target_x_m = drop_x_m - pull_start_distance_m * math.cos(bystander_heading_rad)
    local bystander_target_y_m = drop_y_m - pull_start_distance_m * math.sin(bystander_heading_rad)

    local sim, drops = run_turret_drop(bystander_target_x_m, bystander_target_y_m, bystander_heading_rad)
    assert.are.equal(1, #drops)
    local drop = drops[1]
    local drop_id = drop.entity_id
    local victim_at_hit = Helpers.find_snake(sim:snapshot(), "acc-victim")
    local bystander_at_hit = Helpers.find_snake(sim:snapshot(), "acc-bystander")
    assert.is_not_nil(victim_at_hit)
    assert.is_not_nil(bystander_at_hit)
    local victim_id = victim_at_hit.entity_id
    local victim_score_before = victim_at_hit.score
    local bystander_id = bystander_at_hit.entity_id
    local bystander_score_before = bystander_at_hit.score
    assert.are.equal(victim_id, drop.cooldown_entity_id)
    assert.are.equal(VICTIM_COOLDOWN_TICKS, drop.cooldown_ticks)

    assert.is_true(sim:leave("acc-caster"))
    sim:drain_events()

    -- 第 105 拍：冷却仍归属受害者且 >0，旁观蛇从 1.95 m（>0.5 m 直接碰撞半径）远程牵引 1.0 m。
    assert.are.equal(cast_tick + 1, sim:step())
    local snap_105 = sim:snapshot()
    local bystander_105 = Helpers.find_snake(snap_105, "acc-bystander")
    local victim_105 = Helpers.find_snake(snap_105, "acc-victim")
    local tracked_drop = nil
    for _, pickup in ipairs(snap_105.pickups) do
      if pickup.entity_id == drop_id then
        tracked_drop = pickup
      end
    end
    assert.is_not_nil(tracked_drop)
    assert.are.equal(victim_id, tracked_drop.cooldown_entity_id)
    assert.is_true(tracked_drop.cooldown_ticks > 0)
    local pulled_distance_m = math.sqrt((tracked_drop.x_m - drop_x_m) ^ 2 + (tracked_drop.y_m - drop_y_m) ^ 2)
    assert.is_near(1.0, pulled_distance_m, EPSILON)
    assert.is_near(pull_start_distance_m - 1.0, Helpers.distance_between(bystander_105, tracked_drop), EPSILON)
    assert.are.equal(victim_score_before, victim_105.score)
    assert.are.equal(0, #Helpers.events_of_type(sim:drain_events(), Protocol.EVENT_TYPES.PICKUP))

    -- 第 106 拍：旁观蛇继续远程牵引并完成拾取同一 ID，得分归属旁观蛇且受害者积分不变。
    assert.are.equal(cast_tick + 2, sim:step())
    local snap_106 = sim:snapshot()
    local bystander_106 = Helpers.find_snake(snap_106, "acc-bystander")
    local victim_106 = Helpers.find_snake(snap_106, "acc-victim")
    assert.are.equal(0, #Helpers.drops_in_snapshot(snap_106))
    assert.are.equal(bystander_score_before + Config.FOOD.Food10.SCORE, bystander_106.score)
    assert.are.equal(victim_score_before, victim_106.score)
    local matched_pickups = 0
    for _, event in ipairs(Helpers.events_of_type(sim:drain_events(), Protocol.EVENT_TYPES.PICKUP)) do
      if event.pickup_id == drop_id then
        matched_pickups = matched_pickups + 1
        assert.are.equal(bystander_id, event.entity_id)
        assert.are.equal(Protocol.PICKUP_KINDS.FOOD10, event.pickup_kind)
      end
    end
    assert.are.equal(1, matched_pickups)
  end)
end)
