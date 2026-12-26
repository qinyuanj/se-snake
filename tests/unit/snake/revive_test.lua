local Helpers = require("tests.support.arena_test_helpers")
local Core = require("tests.support.player_core")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local FakeRng = require("tests.support.fake_rng")

local Config = Kernel.Config
local Formulas = Kernel.Formulas
local SPAWN_TICK = 1
local SPAWN_PROTECTION_TICKS = Config.SPAWN.PROTECTION_S * Config.TICK_RATE
local HALF_WIDTH_M = Config.ARENA.WIDTH_M / 2
local BASE_COLLISION_RADIUS_M = Config.SNAKE.BASE_COLLISION_RADIUS_M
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

local function choose_revive_message(seq, request_id, mode)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, seq, {
    request_id = request_id,
    mode = mode or Protocol.REVIVE_MODES.FREE,
  })
end

local function wall_spawn_rng()
  return FakeRng.new({
    unit_values = { 0.5, 1.0, 0.5 },
    unit_default = 0.0,
    int_default = 1,
  })
end

local function wall_spawn_with_food_rng()
  local step_m = Formulas.effectiveSpeedMps(0, 0, false, false, false) / Config.TICK_RATE
  local natural_min_x_m = -HALF_WIDTH_M + Config.NATURAL_SPAWN_POOL.BOUNDARY_MARGIN_M
  local natural_max_x_m = HALF_WIDTH_M - Config.NATURAL_SPAWN_POOL.BOUNDARY_MARGIN_M
  local pickup_x_m = HALF_WIDTH_M - Config.SPAWN.BOUNDARY_MARGIN_M + 5 * step_m
  local pickup_x_unit = (pickup_x_m - natural_min_x_m) / (natural_max_x_m - natural_min_x_m)
  return FakeRng.new({
    unit_values = { 0.5, 1.0, 0.5, pickup_x_unit, 0.5 },
    unit_default = 0.0,
    int_default = 1,
  })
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

local function step_many(sim, count)
  for _ = 1, count do
    sim:step()
  end
end

local function get_local_revive(sim, account_id)
  local player = sim:snapshot(account_id).local_player
  return player ~= nil and player.revive or nil
end

local function step_until_auto_revive(sim, account_id)
  local waiting = get_local_revive(sim, account_id)
  assert.is_not_nil(waiting)
  local revive_tick = sim:snapshot().tick + waiting.remaining_ticks
  step_many(sim, waiting.remaining_ticks)
  local snapshot = sim:snapshot(account_id)
  assert.is_not_nil(snapshot.local_player)
  assert.is_nil(snapshot.local_player.revive)
  return revive_tick
end

local function distance_between(ax, ay, bx, by)
  local dx = ax - bx
  local dy = ay - by
  return math.sqrt(dx * dx + dy * dy)
end

describe("server.arena 公开门面：阵亡与免费复活", function()
  it("阵亡后立即移除蛇体并进入等待态，快照保留死亡坐标与公式倒计时", function()
    local sim = Core.Simulation.new({ rng = wall_spawn_rng() })
    spawn_at_wall(sim, "acc-1")
    local spawned = sim:snapshot().snakes[1]

    local death_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS
    Helpers.kill_at(sim, "acc-1", death_tick)

    local snapshot = sim:snapshot("acc-1")
    assert.are.same({}, snapshot.snakes)
    local player = snapshot.local_player
    assert.is_not_nil(player)
    assert.are.equal(spawned.entity_id, player.entity_id)
    assert.are.equal(0, player.session_revive_count)
    local waiting = player.revive
    assert.is_not_nil(waiting)

    local expected_total_ticks = Config.REVIVE.WAIT_BASE_S * Config.TICK_RATE
    assert.are.equal(expected_total_ticks, waiting.total_ticks)
    assert.are.equal(expected_total_ticks, waiting.remaining_ticks)
    assert.are.equal("integer", math.type(waiting.remaining_ticks))

    local step_m = Formulas.effectiveSpeedMps(0, 0, false, false, false) / Config.TICK_RATE
    local expected_death_x_m = HALF_WIDTH_M - BASE_COLLISION_RADIUS_M
    assert.is_near(expected_death_x_m, waiting.death_x_m, EPSILON)
    assert.is_near(9.5 - SPAWN_PROTECTION_TICKS * step_m, waiting.death_y_m, EPSILON)
  end)

  it("倒计时按整数 tick 递减，归零前 choose_revive 不复活且归零拍自动触发免费复活", function()
    local sim = Core.Simulation.new({ rng = wall_spawn_rng() })
    spawn_at_wall(sim, "acc-1")
    local death_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS
    Helpers.kill_at(sim, "acc-1", death_tick)

    local total_ticks = Config.REVIVE.WAIT_BASE_S * Config.TICK_RATE
    assert.are.equal(total_ticks, get_local_revive(sim, "acc-1").remaining_ticks)

    assert.are.equal(true, sim:submit(
      "acc-1",
      choose_revive_message(3, "revive-too-early"),
      death_tick + 1
    ))
    assert.are.equal(death_tick + 1, sim:step())
    local early = sim:snapshot("acc-1")
    assert.are.same({}, early.snakes)
    assert.are.equal(total_ticks - 1, early.local_player.revive.remaining_ticks)
    assert.are.equal("integer", math.type(early.local_player.revive.remaining_ticks))

    step_until_tick(sim, death_tick + total_ticks - 1)
    assert.are.equal(1, get_local_revive(sim, "acc-1").remaining_ticks)
    sim:drain_events()

    assert.are.equal(death_tick + total_ticks, sim:step())
    local revived = sim:snapshot("acc-1")
    assert.are.equal(1, #revived.snakes)
    assert.is_nil(revived.local_player.revive)
    assert.are.equal(1, revived.local_player.session_revive_count)
    local events = sim:drain_events()
    assert.are.equal(2, #events)
    assert.are.equal(Protocol.EVENT_TYPES.REVIVE, events[1].event_type)
    assert.are.equal(Protocol.REVIVE_MODES.FREE, events[1].mode)
    assert.are.equal(death_tick + total_ticks, events[1].tick)
    assert.are.equal(Protocol.EVENT_TYPES.LEADERBOARD_DELTA, events[2].event_type)
  end)

  it("归零后 free 复活重置局内 Score 与临时状态，给予 3 秒保护并递增会话复活次数", function()
    local sim = Core.Simulation.new({ rng = wall_spawn_with_food_rng() })
    spawn_at_wall(sim, "acc-1")

    for _ = 2, 7 do
      sim:step()
    end
    local grown = sim:snapshot().snakes[1]
    assert.are.equal(Config.SCORE.INITIAL + Config.FOOD.Food1.SCORE, grown.score)

    local death_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS
    Helpers.kill_at(sim, "acc-1", death_tick)
    sim:drain_events()
    local old_entity_id = grown.entity_id

    local revive_tick = step_until_auto_revive(sim, "acc-1")

    local snapshot = sim:snapshot("acc-1")
    assert.are.equal(1, #snapshot.snakes)
    assert.is_nil(snapshot.local_player.revive)
    local revived = snapshot.snakes[1]
    assert.are.equal("acc-1", revived.account_id)
    assert.are.equal(5, revived.color_index)
    assert.are_not.equal(old_entity_id, revived.entity_id)
    assert.are.equal(Config.SCORE.INITIAL, revived.score)
    assert.are.equal(1, #revived.segments)
    assert.are.equal(
      Config.SPAWN.PROTECTION_S * Config.TICK_RATE,
      revived.buffs.protection_ticks
    )
    assert.are.equal(0, revived.buffs.speed_boots_ticks)
    assert.are.equal(0, revived.buffs.giantize_ticks)
    assert.are.equal(0, revived.buffs.vacuum_ticks)
    assert.are.equal(0, revived.buffs.golden_bell_ticks)
    assert.is_nil(revived.held_skill)

    local events = sim:drain_events()
    assert.are.equal(2, #events)
    local expected_event = {
      event_type = Protocol.EVENT_TYPES.REVIVE,
      tick = revive_tick,
      entity_id = revived.entity_id,
      account_id = "acc-1",
      mode = Protocol.REVIVE_MODES.FREE,
      x_m = revived.x_m,
      y_m = revived.y_m,
      heading_rad = revived.heading_rad,
      protection_ticks = revived.buffs.protection_ticks,
      score = revived.score,
      session_revive_count = 1,
      lifetime_revive_count = 1,
    }
    assert.are.same(expected_event, events[1])
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.LEADERBOARD_DELTA,
      tick = revive_tick,
      board = Protocol.LEADERBOARD_BOARDS.REVIVES,
      account_id = "acc-1",
      delta = 1,
    }, events[2])
    local wire, encode_err = Protocol.encode(Protocol.new_message(
      Protocol.MESSAGE_TYPES.EVENT,
      1,
      { events = events }
    ))
    assert.is_string(wire, tostring(encode_err))
  end)

  it("等待态快照通过 local_player.revive 暴露倒计时与死亡坐标并可编解码", function()
    local sim = Core.Simulation.new({ rng = wall_spawn_rng() })
    spawn_at_wall(sim, "acc-1")
    local dead_entity_id = sim:snapshot().snakes[1].entity_id
    local death_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS
    Helpers.kill_at(sim, "acc-1", death_tick)

    local snapshot = sim:snapshot("acc-1")
    local player = snapshot.local_player
    assert.is_not_nil(player)
    assert.are.equal(dead_entity_id, player.entity_id)
    assert.are.equal("acc-1", player.account_id)
    assert.are.equal(0, player.gold_beans)
    assert.are.equal(0, player.paradise_coins)
    assert.are.equal(0, player.lifetime_revive_count)
    assert.are.equal(0, player.session_revive_count)
    assert.are.same({
      SNAKE_BODY = 0,
      SPEED = 0,
      SIZE = 0,
      MAGNET = 0,
      REVIVE_TIME_CARD = 0,
    }, player.upgrades)
    local expected_total_ticks = Config.REVIVE.WAIT_BASE_S * Config.TICK_RATE
    assert.are.equal(expected_total_ticks, player.revive.remaining_ticks)
    assert.are.equal(expected_total_ticks, player.revive.total_ticks)
    local step_m = Formulas.effectiveSpeedMps(0, 0, false, false, false) / Config.TICK_RATE
    local expected_death_x_m = HALF_WIDTH_M - BASE_COLLISION_RADIUS_M
    assert.is_near(expected_death_x_m, player.revive.death_x_m, EPSILON)
    assert.is_near(9.5 - SPAWN_PROTECTION_TICKS * step_m, player.revive.death_y_m, EPSILON)
    assert.are.same({ Protocol.REVIVE_MODES.FREE, Protocol.REVIVE_MODES.PARADISE_COIN, Protocol.REVIVE_MODES.KEEP_REVIVE }, player.revive.available_modes)

    local wire, encode_err = Protocol.encode(Protocol.new_message(
      Protocol.MESSAGE_TYPES.SNAPSHOT,
      1,
      snapshot
    ))
    assert.is_string(wire, tostring(encode_err))
    local decoded = assert(Protocol.decode(wire))
    assert.are.same(player.revive, decoded.local_player.revive)
    assert.are.same(player.upgrades, decoded.local_player.upgrades)

    step_until_auto_revive(sim, "acc-1")
    local active = sim:snapshot("acc-1").local_player
    assert.are.equal(1, active.session_revive_count)
    assert.is_nil(active.revive)
    assert.are_not.equal(dead_entity_id, active.entity_id)
    assert.is_nil(sim:snapshot().local_player)
  end)

  it("永久强化在出生时生效、免费复活后保留，并重置局内成长与属性道具计数", function()
    local upgrades = {
      SNAKE_BODY = 2,
      SPEED = 1,
      SIZE = 2,
      MAGNET = 3,
      REVIVE_TIME_CARD = 2,
    }
    local step_m = Formulas.effectiveSpeedMps(upgrades.SPEED, 0, false, false, false)
      / Config.TICK_RATE
    local natural_min_x_m = -HALF_WIDTH_M + Config.NATURAL_SPAWN_POOL.BOUNDARY_MARGIN_M
    local natural_max_x_m = HALF_WIDTH_M - Config.NATURAL_SPAWN_POOL.BOUNDARY_MARGIN_M
    local pickup_x_m = HALF_WIDTH_M - Config.SPAWN.BOUNDARY_MARGIN_M + 5 * step_m
    local pickup_x_unit = (pickup_x_m - natural_min_x_m) / (natural_max_x_m - natural_min_x_m)
    local rng = FakeRng.new({
      unit_values = { 0.5, 1.0, 0.5, pickup_x_unit, 0.5 },
      unit_default = 0.0,
      int_default = 1,
    })
    local sim = Core.Simulation.new({
      rng = rng,
    })
    assert.is_true(sim:set_account_context("acc-1", { permanent_levels = upgrades }))
    spawn_at_wall(sim, "acc-1")

    local initial = sim:snapshot("acc-1")
    local initial_snake = initial.snakes[1]
    assert.are.equal(Formulas.initialScore(upgrades.SNAKE_BODY), initial_snake.score)
    assert.are.equal(Formulas.segmentsFromScore(initial_snake.score), #initial_snake.segments)
    assert.are.equal(upgrades.SPEED, initial_snake.attributes.speed_tier)
    assert.are.equal(upgrades.SIZE, initial_snake.attributes.size_tier)
    assert.are.equal(upgrades.MAGNET, initial_snake.attributes.magnet_tier)
    assert.are.same(upgrades, initial.local_player.upgrades)

    for _ = 2, 7 do
      sim:step()
    end
    local grown = sim:snapshot().snakes[1]
    assert.are.equal(Formulas.initialScore(upgrades.SNAKE_BODY) + Config.FOOD.Food1.SCORE, grown.score)

    local death_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS
    Helpers.kill_at(sim, "acc-1", death_tick)
    sim:drain_events()
    local waiting = get_local_revive(sim, "acc-1")
    assert.are.equal(Config.REVIVE.WAIT_MIN_S * Config.TICK_RATE, waiting.total_ticks)

    step_until_auto_revive(sim, "acc-1")

    local revived_snapshot = sim:snapshot("acc-1")
    local revived = revived_snapshot.snakes[1]
    assert.are.equal(Formulas.initialScore(upgrades.SNAKE_BODY), revived.score)
    assert.are.equal(Formulas.segmentsFromScore(revived.score), #revived.segments)
    assert.are.equal(upgrades.SPEED, revived.attributes.speed_tier)
    assert.are.equal(upgrades.SIZE, revived.attributes.size_tier)
    assert.are.equal(upgrades.MAGNET, revived.attributes.magnet_tier)
    assert.are.same(upgrades, revived_snapshot.local_player.upgrades)
    assert.are.equal(1, revived_snapshot.local_player.session_revive_count)
  end)

  it("每次复活递增 SessionReviveCount，下一次等待时长按次数增长", function()
    local rng = FakeRng.new({
      unit_values = { 0.5, 1.0, 0.5 },
      unit_default = 0.0,
      int_default = 1,
    })
    local sim = Core.Simulation.new({ rng = rng })
    spawn_at_wall(sim, "acc-1")
    local death_delay_ticks = SPAWN_PROTECTION_TICKS

    Helpers.kill_at(sim, "acc-1", sim:snapshot().tick + death_delay_ticks)
    local first_player = sim:snapshot("acc-1").local_player
    assert.are.equal(0, first_player.session_revive_count)
    assert.are.equal(Config.REVIVE.WAIT_BASE_S * Config.TICK_RATE, first_player.revive.total_ticks)

    step_until_auto_revive(sim, "acc-1")
    assert.are.equal(1, sim:snapshot("acc-1").local_player.session_revive_count)
    sim:drain_events()

    Helpers.kill_at(sim, "acc-1", sim:snapshot().tick + death_delay_ticks)
    local second_player = sim:snapshot("acc-1").local_player
    assert.is_not_nil(second_player.revive)
    assert.are.equal(1, second_player.session_revive_count)
    assert.are.equal(
      Config.REVIVE.WAIT_BASE_S * Config.TICK_RATE
        + Config.REVIVE.WAIT_PER_SESSION_REVIVE_S * Config.TICK_RATE,
      second_player.revive.total_ticks
    )
  end)

  it("退出重进清空等待态与会话复活次数，账号永久强化保持生效", function()
    local upgrades = {
      SNAKE_BODY = 1,
      SPEED = 0,
      SIZE = 0,
      MAGNET = 0,
      REVIVE_TIME_CARD = 2,
    }
    local rng = FakeRng.new({
      unit_values = { 0.5, 1.0, 0.5 },
      unit_default = 0.0,
      int_default = 1,
    })
    local sim = Core.Simulation.new({
      rng = rng,
    })
    assert.is_true(sim:set_account_context("acc-1", { permanent_levels = upgrades }))
    spawn_at_wall(sim, "acc-1")
    local death_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS
    Helpers.kill_at(sim, "acc-1", death_tick)
    sim:drain_events()
    step_until_auto_revive(sim, "acc-1")
    assert.are.equal(1, sim:snapshot("acc-1").local_player.session_revive_count)
    sim:drain_events()

    assert.is_true(sim:leave("acc-1"))
    assert.is_false(sim:leave("acc-1"))
    local left = sim:snapshot("acc-1")
    assert.are.same({}, left.snakes)
    assert.is_nil(left.local_player)

    assert.are.equal(true, sim:submit("acc-1", enter_message(1, "enter-again"), sim:snapshot().tick + 1))
    assert.are.equal(true, sim:submit(
      "acc-1",
      select_color_message(2, "color-again", 7),
      sim:snapshot().tick + 1
    ))
    sim:step()
    local rejoined = sim:snapshot("acc-1")
    assert.are.equal(1, #rejoined.snakes)
    assert.are.equal(7, rejoined.snakes[1].color_index)
    assert.are.equal(Formulas.initialScore(upgrades.SNAKE_BODY), rejoined.snakes[1].score)
    assert.are.equal(0, rejoined.local_player.session_revive_count)
    assert.are.same(upgrades, rejoined.local_player.upgrades)

    sim:drain_events()
    Helpers.kill_at(sim, "acc-1", sim:snapshot().tick + SPAWN_PROTECTION_TICKS)
    local next_player = sim:snapshot("acc-1").local_player
    assert.is_not_nil(next_player.revive)
    assert.are.equal(0, next_player.session_revive_count)
    assert.are.equal(Config.REVIVE.WAIT_MIN_S * Config.TICK_RATE, next_player.revive.total_ticks)
  end)

  it("存活时复活请求被拒绝，倒计时归零自动免费复活", function()
    local sim = Core.Simulation.new({ rng = wall_spawn_rng() })
    spawn_at_wall(sim, "acc-1")
    local initial = sim:snapshot().snakes[1]
    sim:drain_events()

    assert.are.equal(true, sim:submit("acc-1", choose_revive_message(3, "revive-while-alive")))
    sim:step()
    local alive = sim:snapshot()
    assert.are.equal(1, #alive.snakes)
    assert.are.equal(initial.entity_id, alive.snakes[1].entity_id)
    assert.are.equal(initial.score, alive.snakes[1].score)
    assert.are.same({}, sim:drain_events())

    local death_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS
    Helpers.kill_at(sim, "acc-1", death_tick)
    sim:drain_events()
    local waiting = get_local_revive(sim, "acc-1")
    assert.is_not_nil(waiting)
    step_until_auto_revive(sim, "acc-1")
    local revived = sim:snapshot("acc-1")
    assert.are.equal(1, #revived.snakes)
    assert.are.equal(1, revived.local_player.session_revive_count)
    assert.are.equal(2, #sim:drain_events())
  end)

  it("免费复活重新选择安全出生点，避开边界与存活蛇头蛇身", function()
    local safe_min_x_m = -HALF_WIDTH_M + Config.SPAWN.BOUNDARY_MARGIN_M
    local safe_max_x_m = HALF_WIDTH_M - Config.SPAWN.BOUNDARY_MARGIN_M
    local second_spawn_x_unit = (-60 - safe_min_x_m) / (safe_max_x_m - safe_min_x_m)
    local rng = FakeRng.new({
      unit_values = {
        0.5, 1.0, 0.5,
        0.5, second_spawn_x_unit, 0.5,
      },
      unit_default = 0.0,
      int_default = 1,
    })
    local sim = Core.Simulation.new({ rng = rng })
    assert.are.equal(true, sim:submit("acc-1", enter_message(1, "enter-1"), SPAWN_TICK))
    assert.are.equal(true, sim:submit("acc-1", select_color_message(2, "color-1", 8), SPAWN_TICK))
    assert.are.equal(true, sim:submit("acc-2", enter_message(1, "enter-2"), SPAWN_TICK))
    assert.are.equal(true, sim:submit("acc-2", select_color_message(2, "color-2", 3), SPAWN_TICK))
    assert.are.equal(SPAWN_TICK, sim:step())
    local old_entity_id = sim:snapshot().snakes[1].entity_id

    local death_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS
    Helpers.kill_at(sim, "acc-1", death_tick)
    sim:drain_events()
    local waiting = get_local_revive(sim, "acc-1")
    assert.is_not_nil(waiting)
    step_until_auto_revive(sim, "acc-1")

    local snapshot = sim:snapshot()
    assert.are.equal(2, #snapshot.snakes)
    local revived = snapshot.snakes[1]
    local other = snapshot.snakes[2]
    assert.are_not.equal(old_entity_id, revived.entity_id)
    assert.are.equal(8, revived.color_index)
    assert.are.equal(Config.SPAWN.PROTECTION_S * Config.TICK_RATE, revived.buffs.protection_ticks)
    assert.is_true(revived.x_m >= -HALF_WIDTH_M + Config.SPAWN.BOUNDARY_MARGIN_M)
    assert.is_true(revived.x_m <= HALF_WIDTH_M - Config.SPAWN.BOUNDARY_MARGIN_M)
    assert.is_true(revived.y_m >= -HALF_WIDTH_M + Config.SPAWN.BOUNDARY_MARGIN_M)
    assert.is_true(revived.y_m <= HALF_WIDTH_M - Config.SPAWN.BOUNDARY_MARGIN_M)
    local clearance_m = Config.SPAWN.SNAKE_CLEARANCE_M
    assert.is_true(distance_between(revived.x_m, revived.y_m, other.x_m, other.y_m) >= clearance_m - EPSILON)
    for _, segment in ipairs(other.segments) do
      assert.is_true(distance_between(revived.x_m, revived.y_m, segment.x_m, segment.y_m) >= clearance_m - EPSILON)
    end
  end)

  it("账号上下文可注入余额、累计复活次数与永久等级并回传 local_player", function()
    local sim = Core.Simulation.new({ rng = wall_spawn_rng() })
    assert.is_true(sim:set_account_context("acc-1", {
      gold_beans = 5,
      paradise_coins = 100,
      lifetime_revive_count = 7,
      permanent_levels = {
        SNAKE_BODY = 1,
        SPEED = 0,
        SIZE = 2,
        MAGNET = 3,
        REVIVE_TIME_CARD = 0,
      },
    }))
    spawn_at_wall(sim, "acc-1")
    Helpers.kill_at(sim, "acc-1", SPAWN_TICK + SPAWN_PROTECTION_TICKS)

    local snapshot = sim:snapshot("acc-1")
    local player = snapshot.local_player
    assert.are.equal(5, player.gold_beans)
    assert.are.equal(100, player.paradise_coins)
    assert.are.equal(7, player.lifetime_revive_count)
    assert.are.same({
      SNAKE_BODY = 1,
      SPEED = 0,
      SIZE = 2,
      MAGNET = 3,
      REVIVE_TIME_CARD = 0,
    }, player.upgrades)
    assert.are.same({
      Protocol.REVIVE_MODES.FREE,
      Protocol.REVIVE_MODES.PARADISE_COIN,
      Protocol.REVIVE_MODES.KEEP_REVIVE,
    }, player.revive.available_modes)

    local wire = assert(Protocol.encode(Protocol.new_message(
      Protocol.MESSAGE_TYPES.SNAPSHOT,
      1,
      snapshot
    )))
    local decoded = assert(Protocol.decode(wire))
    assert.are.same(player.revive.available_modes, decoded.local_player.revive.available_modes)
  end)

  it("历史余额不影响复活方式", function()
    local sim = Core.Simulation.new({ rng = wall_spawn_rng() })
    spawn_at_wall(sim, "acc-1")
    Helpers.kill_at(sim, "acc-1", SPAWN_TICK + SPAWN_PROTECTION_TICKS)
    assert.are.same({ Protocol.REVIVE_MODES.FREE, Protocol.REVIVE_MODES.PARADISE_COIN, Protocol.REVIVE_MODES.KEEP_REVIVE }, sim:snapshot("acc-1").local_player.revive.available_modes)
  end)

  it("账号上下文注入拒绝非法字段与非法值且不产生部分写入", function()
    local sim = Core.Simulation.new({ rng = wall_spawn_rng() })
    assert.is_true(sim:set_account_context("acc-1", {
      gold_beans = 9,
      paradise_coins = 120,
      lifetime_revive_count = 3,
    }))
    local invalid_contexts = {
      { "", { gold_beans = 1 } },
      { "acc-1", "not-a-table" },
      { "acc-1", { unknown = 1 } },
      { "acc-1", { gold_beans = -1 } },
      { "acc-1", { gold_beans = 1.5 } },
      { "acc-1", { gold_beans = Protocol.LIMITS.MAX_SCORE + 1 } },
      { "acc-1", { paradise_coins = "100" } },
      { "acc-1", { lifetime_revive_count = math.huge } },
      { "acc-1", { gold_beans = 50, permanent_levels = { UNKNOWN = 1 } } },
      {
        "acc-1",
        {
          gold_beans = 50,
          permanent_levels = { SPEED = Config.ATTRIBUTES.SPEED.MAX_BASE_TIERS + 1 },
        },
      },
    }
    for _, case in ipairs(invalid_contexts) do
      local ok, err = sim:set_account_context(case[1], case[2])
      assert.is_false(ok)
      assert.is_string(err)
    end
    spawn_at_wall(sim, "acc-1")
    Helpers.kill_at(sim, "acc-1", SPAWN_TICK + SPAWN_PROTECTION_TICKS)
    local player = sim:snapshot("acc-1").local_player
    assert.are.equal(9, player.gold_beans)
    assert.are.equal(120, player.paradise_coins)
    assert.are.equal(3, player.lifetime_revive_count)
    assert.is_true(sim:set_account_context("acc-1", { permanent_levels = { SPEED = 2 } }))
    assert.is_true(sim:set_account_context("acc-1", { gold_beans = 10 }))
    local updated = sim:snapshot("acc-1").local_player
    assert.are.equal(10, updated.gold_beans)
    assert.are.equal(2, updated.upgrades.SPEED)
  end)

  it("账号余额与累计复活次数跨退出重进保留，会话复活次数归零", function()
    local sim = Core.Simulation.new({ rng = wall_spawn_rng() })
    assert.is_true(sim:set_account_context("acc-1", {
      gold_beans = 12,
      paradise_coins = 130,
      lifetime_revive_count = 4,
      permanent_levels = { SNAKE_BODY = 1 },
    }))
    spawn_at_wall(sim, "acc-1")
    assert.is_true(sim:leave("acc-1"))
    local next_tick = sim:snapshot().tick + 1
    assert.are.equal(true, sim:submit("acc-1", enter_message(1, "enter-again"), next_tick))
    assert.are.equal(true, sim:submit(
      "acc-1",
      select_color_message(2, "color-again", 6),
      next_tick
    ))
    assert.are.equal(next_tick, sim:step())
    local player = sim:snapshot("acc-1").local_player
    assert.are.equal(12, player.gold_beans)
    assert.are.equal(130, player.paradise_coins)
    assert.are.equal(4, player.lifetime_revive_count)
    assert.are.equal(0, player.session_revive_count)
    assert.are.equal(1, player.upgrades.SNAKE_BODY)
  end)

  it("乐园币复活跳过倒计时立即完成并按免费规则重置，同时产出复活榜增量意图", function()
    local upgrades = { SNAKE_BODY = 1, SIZE = 2 }
    local sim = Core.Simulation.new({ rng = wall_spawn_with_food_rng() })
    assert.is_true(sim:set_account_context("acc-1", {
      gold_beans = 8,
      paradise_coins = Config.REVIVE.PARADISE_COIN_REVIVE_PRICE + 30,
      lifetime_revive_count = 6,
      permanent_levels = upgrades,
    }))
    spawn_at_wall(sim, "acc-1")
    step_until_tick(sim, 7)
    local grown = sim:snapshot().snakes[1]
    assert.are.equal(
      Formulas.initialScore(upgrades.SNAKE_BODY) + Config.FOOD.Food1.SCORE,
      grown.score
    )

    local death_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS
    Helpers.kill_at(sim, "acc-1", death_tick)
    sim:drain_events()
    local waiting = get_local_revive(sim, "acc-1")
    assert.is_not_nil(waiting)
    assert.is_true(waiting.remaining_ticks > 0)

    local revive_tick = death_tick + 1
    assert.are.equal(true, sim:submit(
      "acc-1",
      choose_revive_message(3, "paradise-revive-1", Protocol.REVIVE_MODES.PARADISE_COIN),
      revive_tick
    ))
    assert.are.equal(revive_tick, sim:step())

    local snapshot = sim:snapshot("acc-1")
    assert.are.equal(1, #snapshot.snakes)
    assert.is_nil(snapshot.local_player.revive)
    local revived = snapshot.snakes[1]
    assert.are_not.equal(grown.entity_id, revived.entity_id)
    assert.are.equal(5, revived.color_index)
    assert.are.equal(Formulas.initialScore(upgrades.SNAKE_BODY), revived.score)
    assert.are.equal(Formulas.segmentsFromScore(revived.score), #revived.segments)
    assert.are.same({ speed = 0, size = 0, magnet = 0 }, revived.stat_pickup_counts)
    assert.are.equal(Config.SPAWN.PROTECTION_S * Config.TICK_RATE, revived.buffs.protection_ticks)
    assert.are.equal(0, revived.buffs.speed_boots_ticks)
    assert.are.equal(0, revived.buffs.giantize_ticks)
    assert.are.equal(0, revived.buffs.vacuum_ticks)
    assert.are.equal(0, revived.buffs.golden_bell_ticks)
    assert.is_nil(revived.held_skill)

    local player = snapshot.local_player
    assert.are.equal(8, player.gold_beans)
    assert.are.equal(Config.REVIVE.PARADISE_COIN_REVIVE_PRICE + 30, player.paradise_coins)
    assert.are.equal(1, player.session_revive_count)
    assert.are.equal(7, player.lifetime_revive_count)
    assert.is_nil(player.revive)

    local events = sim:drain_events()
    assert.are.equal(2, #events)
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.REVIVE,
      tick = revive_tick,
      entity_id = revived.entity_id,
      account_id = "acc-1",
      mode = Protocol.REVIVE_MODES.PARADISE_COIN,
      x_m = revived.x_m,
      y_m = revived.y_m,
      heading_rad = revived.heading_rad,
      protection_ticks = revived.buffs.protection_ticks,
      score = revived.score,
      session_revive_count = 1,
      lifetime_revive_count = 7,
    }, events[1])
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.LEADERBOARD_DELTA,
      tick = revive_tick,
      board = Protocol.LEADERBOARD_BOARDS.REVIVES,
      account_id = "acc-1",
      delta = 1,
    }, events[2])
    local wire, encode_err = Protocol.encode(Protocol.new_message(
      Protocol.MESSAGE_TYPES.EVENT,
      1,
      { events = events }
    ))
    assert.is_string(wire, tostring(encode_err))
  end)

  it("KeepRevive 立即复活并完整保留积分、蛇身长度、属性道具计数与头顶技能，不保留残余 Buff", function()
    local UNIT_CENTER = 0.5
    local PICKUP_AHEAD_OFFSET_M = 0.3
    local SPAWN_HEAD_X_M = 80
    local step_m = Formulas.effectiveSpeedMps(0, 0, false, false, false) / Config.TICK_RATE
    local spawn_min_x_m = -HALF_WIDTH_M + Config.SPAWN.BOUNDARY_MARGIN_M
    local spawn_max_x_m = HALF_WIDTH_M - Config.SPAWN.BOUNDARY_MARGIN_M
    local natural_min_x_m = -HALF_WIDTH_M + Config.NATURAL_SPAWN_POOL.BOUNDARY_MARGIN_M
    local natural_max_x_m = HALF_WIDTH_M - Config.NATURAL_SPAWN_POOL.BOUNDARY_MARGIN_M
    local NATURAL_WEIGHT_ORDER = {
      Protocol.PICKUP_KINDS.FOOD1,
      Protocol.PICKUP_KINDS.FOOD3,
      Protocol.PICKUP_KINDS.FOOD5,
      Protocol.PICKUP_KINDS.SPEED_PICKUP,
      Protocol.PICKUP_KINDS.SIZE_PICKUP,
      Protocol.PICKUP_KINDS.MAGNET_PICKUP,
      Protocol.PICKUP_KINDS.INK_BOMB,
      Protocol.PICKUP_KINDS.FIRE_RING,
      Protocol.PICKUP_KINDS.MUD_SWAMP,
      Protocol.PICKUP_KINDS.AUTO_TURRET,
      Protocol.PICKUP_KINDS.SCALPEL,
      Protocol.PICKUP_KINDS.GOLDEN_BELL,
      Protocol.PICKUP_KINDS.VACUUM,
      Protocol.PICKUP_KINDS.SPEED_BOOTS,
      Protocol.PICKUP_KINDS.GIANTIZE,
      Protocol.PICKUP_KINDS.DISGUISE_MINE,
    }
    local function first_weight_roll(pickup_kind)
      local cumulative = 0
      for i = 1, #NATURAL_WEIGHT_ORDER do
        local kind = NATURAL_WEIGHT_ORDER[i]
        if kind == pickup_kind then
          return cumulative + 1
        end
        cumulative = cumulative + Config.NATURAL_SPAWN_POOL.WEIGHTS[kind]
      end
      error("未知自然刷新拾取物: " .. tostring(pickup_kind))
    end
    local function natural_unit_for_x(x_m)
      return (x_m - natural_min_x_m) / (natural_max_x_m - natural_min_x_m)
    end
    local function pickup_x_at_spawn_tick(tick)
      return SPAWN_HEAD_X_M + (tick - 1) * step_m + PICKUP_AHEAD_OFFSET_M
    end
    local pickups = {
      { tick = 6, kind = Protocol.PICKUP_KINDS.FOOD5 },
      { tick = 12, kind = Protocol.PICKUP_KINDS.FOOD5 },
      { tick = 18, kind = Protocol.PICKUP_KINDS.SIZE_PICKUP },
      { tick = 24, kind = Protocol.PICKUP_KINDS.GIANTIZE },
      { tick = 30, kind = Protocol.PICKUP_KINDS.INK_BOMB },
    }
    local int_values = {}
    local unit_values = {
      UNIT_CENTER,
      (SPAWN_HEAD_X_M - spawn_min_x_m) / (spawn_max_x_m - spawn_min_x_m),
      UNIT_CENTER,
    }
    for i = 1, #pickups do
      local pickup = pickups[i]
      int_values[i] = first_weight_roll(pickup.kind)
      unit_values[#unit_values + 1] = natural_unit_for_x(pickup_x_at_spawn_tick(pickup.tick))
      unit_values[#unit_values + 1] = UNIT_CENTER
    end
    local rng = FakeRng.new({
      int_values = int_values,
      int_default = first_weight_roll(Protocol.PICKUP_KINDS.FOOD1),
      unit_values = unit_values,
      unit_default = 0.0,
    })
    local sim = Core.Simulation.new({ rng = rng })
    assert.is_true(sim:set_account_context("acc-1", {
      gold_beans = 12,
      paradise_coins = 20,
      lifetime_revive_count = 7,
      permanent_levels = { SIZE = 2, MAGNET = 3 },
    }))
    spawn_at_wall(sim, "acc-1")

    step_until_tick(sim, 25)
    assert.are.equal(
      Protocol.SKILLS.GIANTIZE,
      sim:snapshot().snakes[1].held_skill
    )
    assert.is_true(sim:submit(
      "acc-1",
      Protocol.new_message(Protocol.MESSAGE_TYPES.CAST_SKILL, 3, {
        request_id = "cast-giantize",
        skill = Protocol.SKILLS.GIANTIZE,
      }),
      26
    ))
    assert.are.equal(26, sim:step())
    step_until_tick(sim, 31)

    local before_death = sim:snapshot().snakes[1]
    local dead_entity_id = before_death.entity_id
    assert.are.equal(Config.SCORE.INITIAL + 2 * Config.FOOD.Food5.SCORE, before_death.score)
    assert.are.equal(2, #before_death.segments)
    assert.are.same({ speed = 0, size = 1, magnet = 0 }, before_death.stat_pickup_counts)
    assert.are.same({
      speed_tier = 0,
      size_tier = 3,
      magnet_tier = 3,
    }, before_death.attributes)
    assert.are.equal(Protocol.SKILLS.INK_BOMB, before_death.held_skill)
    assert.is_true(before_death.buffs.giantize_ticks > 0)

    local death_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS
    Helpers.kill_at(sim, "acc-1", death_tick)
    assert.are.same({}, sim:snapshot().snakes)
    sim:drain_events()
    assert.are.same({
      Protocol.REVIVE_MODES.FREE,
      Protocol.REVIVE_MODES.PARADISE_COIN,
      Protocol.REVIVE_MODES.KEEP_REVIVE,
    }, sim:snapshot("acc-1").local_player.revive.available_modes)

    local revive_tick = death_tick + 1
    assert.are.equal(true, sim:submit(
      "acc-1",
      choose_revive_message(4, "keep-revive-1", Protocol.REVIVE_MODES.KEEP_REVIVE),
      revive_tick
    ))
    assert.are.equal(revive_tick, sim:step())

    local snapshot = sim:snapshot("acc-1")
    assert.are.equal(1, #snapshot.snakes)
    assert.is_nil(snapshot.local_player.revive)
    local revived = snapshot.snakes[1]
    assert.are_not.equal(dead_entity_id, revived.entity_id)
    assert.are.equal(5, revived.color_index)
    assert.are.equal(Config.SCORE.INITIAL + 2 * Config.FOOD.Food5.SCORE, revived.score)
    assert.are.equal(2, #revived.segments)
    assert.are.same({ speed = 0, size = 1, magnet = 0 }, revived.stat_pickup_counts)
    assert.are.same({
      speed_tier = 0,
      size_tier = 3,
      magnet_tier = 3,
    }, revived.attributes)
    assert.are.equal(Protocol.SKILLS.INK_BOMB, revived.held_skill)
    assert.are.equal(Config.SPAWN.PROTECTION_S * Config.TICK_RATE, revived.buffs.protection_ticks)
    assert.are.equal(0, revived.buffs.giantize_ticks)
    assert.are.equal(0, revived.buffs.speed_boots_ticks)
    assert.are.equal(0, revived.buffs.vacuum_ticks)
    assert.are.equal(0, revived.buffs.golden_bell_ticks)
    assert.is_false(revived.buffs.mud_slowed)
    local expected_spacing_m = Formulas.effectiveFollowSpacingM(2, 1, false)
    assert.is_near(
      expected_spacing_m,
      distance_between(revived.x_m, revived.y_m, revived.segments[1].x_m, revived.segments[1].y_m),
      EPSILON
    )

    local player = snapshot.local_player
    assert.are.equal(12, player.gold_beans)
    assert.are.equal(20, player.paradise_coins)
    assert.are.equal(1, player.session_revive_count)
    assert.are.equal(8, player.lifetime_revive_count)
    assert.are.same({
      SNAKE_BODY = 0,
      SPEED = 0,
      SIZE = 2,
      MAGNET = 3,
      REVIVE_TIME_CARD = 0,
    }, player.upgrades)

    local events = sim:drain_events()
    assert.are.equal(2, #events)
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.REVIVE,
      tick = revive_tick,
      entity_id = revived.entity_id,
      account_id = "acc-1",
      mode = Protocol.REVIVE_MODES.KEEP_REVIVE,
      x_m = revived.x_m,
      y_m = revived.y_m,
      heading_rad = revived.heading_rad,
      protection_ticks = revived.buffs.protection_ticks,
      score = revived.score,
      session_revive_count = 1,
      lifetime_revive_count = 8,
    }, events[1])
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.LEADERBOARD_DELTA,
      tick = revive_tick,
      board = Protocol.LEADERBOARD_BOARDS.REVIVES,
      account_id = "acc-1",
      delta = 1,
    }, events[2])
    local wire, encode_err = Protocol.encode(Protocol.new_message(
      Protocol.MESSAGE_TYPES.EVENT,
      1,
      { events = events }
    ))
    assert.is_string(wire, tostring(encode_err))
  end)

  it("存活中、非法模式与无效请求均被拒绝且不产生副作用", function()
    local alive_sim = Core.Simulation.new({ rng = wall_spawn_rng() })
    assert.is_true(alive_sim:set_account_context("acc-1", {
      gold_beans = Config.REVIVE.KEEP_REVIVE_PRICE_GOLD_BEANS,
      paradise_coins = Config.REVIVE.PARADISE_COIN_REVIVE_PRICE,
      lifetime_revive_count = 1,
    }))
    spawn_at_wall(alive_sim, "acc-1")
    local alive_before = alive_sim:snapshot("acc-1")
    assert.are.equal(true, alive_sim:submit(
      "acc-1",
      choose_revive_message(3, "alive-paradise", Protocol.REVIVE_MODES.PARADISE_COIN),
      2
    ))
    assert.are.equal(true, alive_sim:submit(
      "acc-1",
      choose_revive_message(4, "alive-keep", Protocol.REVIVE_MODES.KEEP_REVIVE),
      2
    ))
    assert.are.equal(2, alive_sim:step())
    local alive_after = alive_sim:snapshot("acc-1")
    assert.are.equal(1, #alive_after.snakes)
    assert.are.equal(alive_before.snakes[1].entity_id, alive_after.snakes[1].entity_id)
    assert.are.equal(alive_before.snakes[1].score, alive_after.snakes[1].score)
    assert.are.equal(Config.REVIVE.KEEP_REVIVE_PRICE_GOLD_BEANS, alive_after.local_player.gold_beans)
    assert.are.equal(Config.REVIVE.PARADISE_COIN_REVIVE_PRICE, alive_after.local_player.paradise_coins)
    assert.are.equal(1, alive_after.local_player.lifetime_revive_count)
    assert.are.equal(0, alive_after.local_player.session_revive_count)
    assert.are.same({}, alive_sim:drain_events())

    local sim = Core.Simulation.new({ rng = wall_spawn_rng() })
    assert.is_true(sim:set_account_context("acc-1", {
      gold_beans = Config.REVIVE.KEEP_REVIVE_PRICE_GOLD_BEANS,
      paradise_coins = Config.REVIVE.PARADISE_COIN_REVIVE_PRICE,
    }))
    spawn_at_wall(sim, "acc-1")
    local death_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS
    Helpers.kill_at(sim, "acc-1", death_tick)
    sim:drain_events()
    local waiting_before = get_local_revive(sim, "acc-1")

    assert.are.equal(true, sim:submit(
      "acc-1",
      choose_revive_message(3, "bad-mode", "resurrect"),
      death_tick + 1
    ))
    assert.are.equal(true, sim:submit(
      "acc-1",
      choose_revive_message(4, "free-too-early"),
      death_tick + 1
    ))
    assert.are.equal(true, sim:submit(
      "acc-1",
      Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 5, {
        mode = Protocol.REVIVE_MODES.PARADISE_COIN,
      }),
      death_tick + 1
    ))
    assert.are.equal(death_tick + 1, sim:step())

    local rejected = sim:snapshot("acc-1")
    assert.are.same({}, rejected.snakes)
    local waiting_after = rejected.local_player.revive
    assert.are.equal(waiting_before.remaining_ticks - 1, waiting_after.remaining_ticks)
    assert.are.equal(Config.REVIVE.KEEP_REVIVE_PRICE_GOLD_BEANS, rejected.local_player.gold_beans)
    assert.are.equal(Config.REVIVE.PARADISE_COIN_REVIVE_PRICE, rejected.local_player.paradise_coins)
    assert.are.equal(0, rejected.local_player.lifetime_revive_count)
    assert.are.equal(0, rejected.local_player.session_revive_count)
    assert.are.same({}, sim:drain_events())
  end)

  it("同一 request_id 的复活请求幂等，不重复扣费、计数或产出榜单增量", function()
    local sim = Core.Simulation.new({ rng = wall_spawn_rng() })
    assert.is_true(sim:set_account_context("acc-1", {
      gold_beans = Config.REVIVE.KEEP_REVIVE_PRICE_GOLD_BEANS + 7,
      lifetime_revive_count = 5,
    }))
    spawn_at_wall(sim, "acc-1")
    local death_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS
    Helpers.kill_at(sim, "acc-1", death_tick)
    sim:drain_events()

    local revive_tick = death_tick + 1
    assert.are.equal(true, sim:submit(
      "acc-1",
      choose_revive_message(3, "keep-duplicate", Protocol.REVIVE_MODES.KEEP_REVIVE),
      revive_tick
    ))
    assert.are.equal(true, sim:submit(
      "acc-1",
      choose_revive_message(4, "keep-duplicate", Protocol.REVIVE_MODES.KEEP_REVIVE),
      revive_tick
    ))
    assert.are.equal(revive_tick, sim:step())

    local revived = sim:snapshot("acc-1")
    assert.are.equal(1, #revived.snakes)
    assert.are.equal(Config.REVIVE.KEEP_REVIVE_PRICE_GOLD_BEANS + 7, revived.local_player.gold_beans)
    assert.are.equal(1, revived.local_player.session_revive_count)
    assert.are.equal(6, revived.local_player.lifetime_revive_count)
    local events = sim:drain_events()
    assert.are.equal(2, #events)
    assert.are.equal(Protocol.EVENT_TYPES.REVIVE, events[1].event_type)
    assert.are.equal(Protocol.EVENT_TYPES.LEADERBOARD_DELTA, events[2].event_type)
    local entity_id = revived.snakes[1].entity_id

    assert.are.equal(true, sim:submit(
      "acc-1",
      choose_revive_message(5, "keep-duplicate", Protocol.REVIVE_MODES.KEEP_REVIVE),
      revive_tick + 1
    ))
    assert.are.equal(revive_tick + 1, sim:step())
    local replayed = sim:snapshot("acc-1")
    assert.are.equal(1, #replayed.snakes)
    assert.are.equal(entity_id, replayed.snakes[1].entity_id)
    assert.are.equal(Config.REVIVE.KEEP_REVIVE_PRICE_GOLD_BEANS + 7, replayed.local_player.gold_beans)
    assert.are.equal(1, replayed.local_player.session_revive_count)
    assert.are.equal(6, replayed.local_player.lifetime_revive_count)
    assert.are.same({}, sim:drain_events())
  end)

  it("三种复活依次使用均递增会话与累计复活次数，且历史余额恒定", function()
    local sim = Core.Simulation.new({ rng = wall_spawn_rng() })
    assert.is_true(sim:set_account_context("acc-1", {
      gold_beans = Config.REVIVE.KEEP_REVIVE_PRICE_GOLD_BEANS,
      paradise_coins = Config.REVIVE.PARADISE_COIN_REVIVE_PRICE,
    }))
    spawn_at_wall(sim, "acc-1")

    local first_death_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS
    Helpers.kill_at(sim, "acc-1", first_death_tick)
    sim:drain_events()
    assert.are.same({
      Protocol.REVIVE_MODES.FREE,
      Protocol.REVIVE_MODES.PARADISE_COIN,
      Protocol.REVIVE_MODES.KEEP_REVIVE,
    }, sim:snapshot("acc-1").local_player.revive.available_modes)
    assert.are.equal(true, sim:submit(
      "acc-1",
      choose_revive_message(3, "three-keep", Protocol.REVIVE_MODES.KEEP_REVIVE),
      first_death_tick + 1
    ))
    assert.are.equal(first_death_tick + 1, sim:step())
    sim:drain_events()

    local second_death_tick = first_death_tick + 1 + SPAWN_PROTECTION_TICKS
    Helpers.kill_at(sim, "acc-1", second_death_tick)
    sim:drain_events()
    local second_waiting = sim:snapshot("acc-1")
    assert.are.equal(Config.REVIVE.KEEP_REVIVE_PRICE_GOLD_BEANS, second_waiting.local_player.gold_beans)
    assert.are.same({
      Protocol.REVIVE_MODES.FREE,
      Protocol.REVIVE_MODES.PARADISE_COIN,
      Protocol.REVIVE_MODES.KEEP_REVIVE,
    }, second_waiting.local_player.revive.available_modes)
    assert.are.equal(true, sim:submit(
      "acc-1",
      choose_revive_message(4, "three-paradise", Protocol.REVIVE_MODES.PARADISE_COIN),
      second_death_tick + 1
    ))
    assert.are.equal(second_death_tick + 1, sim:step())
    sim:drain_events()

    local third_death_tick = second_death_tick + 1 + SPAWN_PROTECTION_TICKS
    Helpers.kill_at(sim, "acc-1", third_death_tick)
    sim:drain_events()
    local third_waiting = sim:snapshot("acc-1")
    assert.are.equal(Config.REVIVE.PARADISE_COIN_REVIVE_PRICE, third_waiting.local_player.paradise_coins)
    assert.are.same({
      Protocol.REVIVE_MODES.FREE,
      Protocol.REVIVE_MODES.PARADISE_COIN,
      Protocol.REVIVE_MODES.KEEP_REVIVE,
    }, third_waiting.local_player.revive.available_modes)
    assert.are.equal(2, third_waiting.local_player.session_revive_count)
    assert.are.equal(2, third_waiting.local_player.lifetime_revive_count)

    step_until_auto_revive(sim, "acc-1")
    local final_player = sim:snapshot("acc-1").local_player
    assert.are.equal(3, final_player.session_revive_count)
    assert.are.equal(3, final_player.lifetime_revive_count)
    local events = sim:drain_events()
    assert.are.equal(2, #events)
    assert.are.equal(Protocol.REVIVE_MODES.FREE, events[1].mode)
    assert.are.equal(3, events[1].session_revive_count)
    assert.are.equal(3, events[1].lifetime_revive_count)
    assert.are.equal(Protocol.LEADERBOARD_BOARDS.REVIVES, events[2].board)
  end)

  it("账号档案重载更新减时卡等级后实时重算倒计时，流式快照线格式与选色边界保持一致", function()
    local sim = Core.Simulation.new({ rng = wall_spawn_rng() })
    assert.is_true(sim:submit("acc-1", enter_message(1, "enter-1"), SPAWN_TICK))
    assert.are.equal(SPAWN_TICK, sim:step())
    -- 选色等待态重载档案不会伪造等待态，且不能在未选色时复活。
    assert.is_true(sim:set_account_context("acc-1", { permanent_levels = { REVIVE_TIME_CARD = 0 } }))
    assert.is_nil(sim:snapshot("acc-1").local_player)
    assert.is_true(sim:submit("acc-1", choose_revive_message(2, "revive-before-color", Protocol.REVIVE_MODES.KEEP_REVIVE), 2))
    assert.are.equal(2, sim:step())
    local pre_color_results = sim:drain_command_results()
    assert.are.equal(1, #pre_color_results)
    assert.is_false(pre_color_results[1].ok)
    assert.are.equal(Protocol.REJECTION_REASONS.INVALID_STATE, pre_color_results[1].reason)

    -- 首次选色入场后，存活期重复选色必须被拒绝。
    assert.is_true(sim:submit("acc-1", select_color_message(3, "color-1", 5), 3))
    assert.are.equal(3, sim:step())
    local spawned = sim:snapshot("acc-1").snakes[1]
    assert.are.equal(5, spawned.color_index)
    assert.is_true(sim:submit("acc-1", select_color_message(4, "color-alive-dup", 9), 4))
    assert.are.equal(4, sim:step())
    assert.are.equal(5, sim:snapshot("acc-1").snakes[1].color_index)
    assert.are.equal(spawned.entity_id, sim:snapshot("acc-1").snakes[1].entity_id)

    -- 阵亡进入第一次 ReviveWaiting（8 秒 = 240 拍），等待期重复选色同样被拒绝。
    local death_tick = 3 + SPAWN_PROTECTION_TICKS
    Helpers.kill_at(sim, "acc-1", death_tick)
    sim:drain_events()
    local initial_waiting = get_local_revive(sim, "acc-1")
    assert.is_not_nil(initial_waiting)
    assert.are.equal(240, initial_waiting.total_ticks)
    assert.are.equal(240, initial_waiting.remaining_ticks)

    step_many(sim, 60)
    assert.is_true(sim:submit("acc-1", select_color_message(5, "color-waiting-dup", 11), death_tick + 61))
    assert.are.equal(death_tick + 61, sim:step())
    assert.are.same({}, sim:snapshot("acc-1").snakes)
    assert.are.equal(179, get_local_revive(sim, "acc-1").remaining_ticks)

    -- 重载账号档案将减时卡提升至 1 张：总等待由 240 拍变为 90 拍，已过 61 拍，剩余 29 拍。
    assert.is_true(sim:set_account_context("acc-1", { permanent_levels = { REVIVE_TIME_CARD = 1 } }))
    local reloaded = sim:snapshot("acc-1")
    assert.are.equal(90, reloaded.local_player.revive.total_ticks)
    assert.are.equal(29, reloaded.local_player.revive.remaining_ticks)

    -- 校验流式快照线格式与公开只读快照完全一致。
    local encoder = Protocol.SnapshotEncoder.new()
    local wire = sim:write_snapshot_wire(1, "acc-1", encoder)
    local decoded = assert(Protocol.decode(wire))
    assert.are.equal(spawned.entity_id, decoded.local_player.entity_id)
    assert.are.equal(90, decoded.local_player.revive.total_ticks)
    assert.are.equal(29, decoded.local_player.revive.remaining_ticks)
    assert.are.same(reloaded.local_player.revive.available_modes, decoded.local_player.revive.available_modes)

    -- 剩余 1 拍时提前免费复活被拒绝，归零拍自动免费复活。
    step_many(sim, 27)
    assert.is_true(sim:submit("acc-1", choose_revive_message(6, "free-early-after-reload", Protocol.REVIVE_MODES.FREE), death_tick + 89))
    assert.are.equal(death_tick + 89, sim:step())
    assert.are.equal(1, get_local_revive(sim, "acc-1").remaining_ticks)
    assert.are.same({}, sim:snapshot("acc-1").snakes)
    sim:drain_command_results()

    assert.are.equal(death_tick + 90, sim:step())
    local revived_first = sim:snapshot("acc-1")
    assert.are.equal(1, #revived_first.snakes)
    assert.are.equal(5, revived_first.snakes[1].color_index)
    assert.is_nil(revived_first.local_player.revive)
    assert.are.equal(1, revived_first.local_player.session_revive_count)
    sim:drain_events()

    -- 第二次阵亡（会话复活次数 1，1 张卡 → (8+2-5)*30 = 150 拍），过 30 拍后重载为 2 张卡（保底 30 拍）剩余立即归零，下拍自动复活。
    local second_death_tick = death_tick + 90 + SPAWN_PROTECTION_TICKS
    Helpers.kill_at(sim, "acc-1", second_death_tick)
    sim:drain_events()
    assert.are.equal(150, get_local_revive(sim, "acc-1").total_ticks)
    step_many(sim, 30)
    assert.are.equal(120, get_local_revive(sim, "acc-1").remaining_ticks)

    assert.is_true(sim:set_account_context("acc-1", { permanent_levels = { REVIVE_TIME_CARD = 2 } }))
    local compressed = get_local_revive(sim, "acc-1")
    assert.are.equal(30, compressed.total_ticks)
    assert.are.equal(0, compressed.remaining_ticks)

    assert.are.equal(second_death_tick + 31, sim:step())
    local revived_second = sim:snapshot("acc-1")
    assert.are.equal(1, #revived_second.snakes)
    assert.is_nil(revived_second.local_player.revive)
    assert.are.equal(2, revived_second.local_player.session_revive_count)
  end)
end)
