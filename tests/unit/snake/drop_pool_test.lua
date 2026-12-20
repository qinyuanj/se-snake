local Core = require("tests.support.player_core")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local FakeRng = require("tests.support.fake_rng")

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
  it("公开 DropPool 规则门面暴露掉落数量、生命周期与冷却判定", function()
    assert.are.equal(DROP_LIFETIME_TICKS, Core.DropPool.lifetime_ticks())
    assert.are.equal(3, Core.DropPool.food10_drop_count(5, 2))
    assert.are.equal(5, Core.DropPool.stat_pickup_drop_count(12))
    assert.is_true(Core.DropPool.is_in_cooldown({
      cooldown_entity_id = 7,
      cooldown_ticks = 1,
    }, 7))
    assert.is_false(Core.DropPool.is_in_cooldown({
      cooldown_entity_id = 7,
      cooldown_ticks = 0,
    }, 7))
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
    local sim = Core.Simulation.new({
      rng = rng,
      permanent_upgrades = {
        ["acc-grow"] = { SNAKE_BODY = 2 },
      },
    })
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
    local sim = Core.Simulation.new({
      rng = rng,
      permanent_upgrades = {
        ["acc-stat"] = {
          SPEED = 3,
          SIZE = 2,
          MAGNET = 1,
        },
      },
    })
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
    local scatter_radius_m = Config.DROP_POOL.STAT_PICKUP_SCATTER_RADIUS_M
    for _, drop in ipairs(drops) do
      assert.is_nil(drop.cooldown_entity_id)
      assert.is_nil(drop.cooldown_ticks)
      if drop.pickup_kind ~= Protocol.PICKUP_KINDS.FOOD10 then
        local dx_m = drop.x_m - death.x_m
        local dy_m = drop.y_m - death.y_m
        local distance_m = math.sqrt(dx_m * dx_m + dy_m * dy_m)
        assert.is_true(distance_m <= scatter_radius_m + EPSILON)
      end
    end
    local drop_events = events_of_type(events, Protocol.EVENT_TYPES.DROP)
    assert.are.equal(#drops, #drop_events)
    for _, event in ipairs(drop_events) do
      assert.are.equal(dead.entity_id, event.source_entity_id)
    end
  end)

  it("阵亡时头顶 SkillPickup 在蛇头位置原地爆出 1 件", function()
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
    assert.are.equal(death.x_m, skill_drop.x_m)
    assert.are.equal(death.y_m, skill_drop.y_m)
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

    assert.is_true(sim:remove_pickup(full_naturals[1].entity_id))
    assert.are.equal(
      Config.NATURAL_SPAWN_POOL.MAX_COUNT - 1,
      #pickups_in_pool(sim:snapshot(), Protocol.PICKUP_POOLS.NATURAL)
    )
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
    local State = require("server.arena.state")
    local DropPool = require("server.arena.drop_pool")
    local state = State.new({ seed = 12345 })
    local natural_cap = Config.NATURAL_SPAWN_POOL.MAX_COUNT
    while state.pickups.natural_count < natural_cap do
      state.natural_spawn:step(state)
    end
    local natural_ids = {}
    for _, pickup in ipairs(state.pickups:snapshot()) do
      assert.are.equal(Protocol.PICKUP_POOLS.NATURAL, pickup.pool)
      natural_ids[pickup.entity_id] = true
    end
    assert.are.equal(natural_cap, #state.pickups:snapshot())

    local spawned_drop_ids = {}
    for _ = 1, Config.DROP_POOL.SOFT_CAP + 5 do
      local id = DropPool.spawn_food10(state, nil, 0, 0, 0, 0, 0)
      assert.is_not_nil(id)
      spawned_drop_ids[#spawned_drop_ids + 1] = id
    end
    assert.are.equal(Config.DROP_POOL.SOFT_CAP, state.pickups.drop_count)
    assert.are.equal(natural_cap, state.pickups.natural_count)

    local snapshot = state.pickups:snapshot()
    assert.are.equal(natural_cap + Config.DROP_POOL.SOFT_CAP, #snapshot)
    local present = {}
    local drop_seen = 0
    for _, pickup in ipairs(snapshot) do
      present[pickup.entity_id] = pickup
      if pickup.pool == Protocol.PICKUP_POOLS.DROP then
        drop_seen = drop_seen + 1
        assert.are.equal(Protocol.PICKUP_KINDS.FOOD10, pickup.pickup_kind)
      else
        assert.are.equal(Protocol.PICKUP_POOLS.NATURAL, pickup.pool)
      end
    end
    assert.are.equal(Config.DROP_POOL.SOFT_CAP, drop_seen)
    for id in pairs(natural_ids) do
      assert.is_not_nil(present[id])
    end
    for i = 1, 5 do
      assert.is_nil(present[spawned_drop_ids[i]])
    end
    for i = 6, #spawned_drop_ids do
      assert.is_not_nil(present[spawned_drop_ids[i]])
    end

    local next_id = DropPool.spawn_food10(state, nil, 0, 0, 0, 0, 0)
    assert.is_not_nil(next_id)
    local after = {}
    for _, pickup in ipairs(state.pickups:snapshot()) do
      after[pickup.entity_id] = pickup
    end
    assert.is_nil(after[spawned_drop_ids[6]])
    assert.is_not_nil(after[next_id])
    assert.are.equal(natural_cap, state.pickups.natural_count)
    assert.are.equal(Config.DROP_POOL.SOFT_CAP, state.pickups.drop_count)
  end)

  it("受害者冷却在快照可观察并阻止直接拾取与吸附，归零后恢复", function()
    local State = require("server.arena.state")
    local DropPool = require("server.arena.drop_pool")
    local Absorption = require("server.arena.absorption")
    local Events = require("server.arena.events")
    local queue = Events.new_queue()

    local state = State.new({ seed = 1 })
    local snake = assert(state:allocate_snake())
    snake.x_m = 0
    snake.y_m = 0
    snake.heading_rad = 0
    snake.score = Config.SCORE.INITIAL
    snake.segment_count = 1
    snake.segment_x_m = {}
    snake.segment_y_m = {}
    local pickup_id = assert(DropPool.spawn_food10(
      state,
      nil,
      0,
      0,
      0,
      snake.entity_id,
      30
    ))
    local snap = state.pickups:snapshot()
    assert.are.equal(1, #snap)
    assert.are.equal(pickup_id, snap[1].entity_id)
    assert.are.equal(DROP_LIFETIME_TICKS, snap[1].expires_in_ticks)
    assert.are.equal(snake.entity_id, snap[1].cooldown_entity_id)
    assert.are.equal(30, snap[1].cooldown_ticks)

    Absorption.step(state, queue)
    assert.are.equal(1, state.pickups.drop_count)
    assert.are.equal(Config.SCORE.INITIAL, snake.score)
    for _ = 1, 29 do
      DropPool.advance_timers(state)
    end
    snap = state.pickups:snapshot()
    assert.are.equal(1, snap[1].cooldown_ticks)
    assert.are.equal(DROP_LIFETIME_TICKS - 29, snap[1].expires_in_ticks)
    Absorption.step(state, queue)
    assert.are.equal(1, state.pickups.drop_count)

    DropPool.advance_timers(state)
    snap = state.pickups:snapshot()
    assert.is_nil(snap[1].cooldown_entity_id)
    assert.is_nil(snap[1].cooldown_ticks)
    Absorption.step(state, queue)
    assert.are.equal(0, state.pickups.drop_count)
    assert.are.equal(
      Config.SCORE.INITIAL + Config.FOOD.Food10.SCORE,
      snake.score
    )
    assert.are.equal(2, snake.segment_count)
    assert.are.same({}, state.pickups:snapshot())

    local absorb_state = State.new({ seed = 2 })
    local magnet_snake = assert(absorb_state:allocate_snake())
    magnet_snake.x_m = 0
    magnet_snake.y_m = 0
    magnet_snake.heading_rad = 0
    magnet_snake.score = Config.SCORE.INITIAL
    magnet_snake.segment_count = 1
    magnet_snake.segment_x_m = {}
    magnet_snake.segment_y_m = {}
    magnet_snake.magnet_pickup_count = 2
    assert.is_not_nil(DropPool.spawn_food10(
      absorb_state,
      nil,
      0.75,
      0,
      0,
      magnet_snake.entity_id,
      30
    ))
    Absorption.step(absorb_state, queue)
    local blocked = absorb_state.pickups:snapshot()
    assert.are.equal(1, #blocked)
    assert.are.equal(0.75, blocked[1].x_m)
    for _ = 1, 30 do
      DropPool.advance_timers(absorb_state)
    end
    Absorption.step(absorb_state, queue)
    assert.are.same({}, absorb_state.pickups:snapshot())
    assert.are.equal(
      Config.SCORE.INITIAL + Config.FOOD.Food10.SCORE,
      magnet_snake.score
    )

    local write_state = State.new({ seed = 3 })
    local write_id = assert(DropPool.spawn_food10(write_state, nil, 1, 1, 0, 0, 0))
    assert.is_true(DropPool.set_pickup_cooldown(write_state, write_id, 42, 15))
    local written = write_state.pickups:snapshot()
    assert.are.equal(42, written[1].cooldown_entity_id)
    assert.are.equal(15, written[1].cooldown_ticks)
    assert.is_false(DropPool.set_pickup_cooldown(write_state, write_id + 100, 42, 15))
    assert.is_true(DropPool.set_pickup_cooldown(write_state, write_id, 42, 0))
    local cleared = write_state.pickups:snapshot()
    assert.is_nil(cleared[1].cooldown_entity_id)
    assert.is_nil(cleared[1].cooldown_ticks)
  end)
end)
