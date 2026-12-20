local Core = require("tests.support.player_core")
local Kernel = require("common.kernel.api")
local Protocol = require("common.protocol.api").Protocol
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

local function find_revive_waiting(snapshot, account_id)
  for _, entry in ipairs(snapshot.revive_waiting) do
    if entry.account_id == account_id then
      return entry
    end
  end
  return nil
end

local function step_until_revive_ready(sim, account_id)
  local snapshot = sim:snapshot()
  local waiting = find_revive_waiting(snapshot, account_id)
  assert.is_not_nil(waiting)
  step_many(sim, waiting.remaining_ticks)
  snapshot = sim:snapshot()
  waiting = find_revive_waiting(snapshot, account_id)
  assert.is_not_nil(waiting)
  assert.are.equal(0, waiting.remaining_ticks)
  return snapshot.tick
end

local function distance_between(ax, ay, bx, by)
  local dx = ax - bx
  local dy = ay - by
  return math.sqrt(dx * dx + dy * dy)
end

describe("server.core 公开门面：阵亡与免费复活", function()
  it("阵亡后立即移除蛇体并进入等待态，快照保留死亡坐标与公式倒计时", function()
    local sim = Core.Simulation.new({ rng = wall_spawn_rng() })
    spawn_at_wall(sim, "acc-1")
    local spawned = sim:snapshot().snakes[1]

    local death_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS
    step_until_tick(sim, death_tick)

    local snapshot = sim:snapshot()
    assert.are.same({}, snapshot.snakes)
    assert.are.equal(1, #snapshot.revive_waiting)
    local waiting = find_revive_waiting(snapshot, "acc-1")
    assert.is_not_nil(waiting)
    assert.are.equal(spawned.entity_id, waiting.entity_id)
    assert.are.equal(0, waiting.session_revive_count)

    local expected_total_ticks = Config.REVIVE.WAIT_BASE_S * Config.TICK_RATE
    assert.are.equal(expected_total_ticks, waiting.total_ticks)
    assert.are.equal(expected_total_ticks, waiting.remaining_ticks)
    assert.are.equal("integer", math.type(waiting.remaining_ticks))

    local step_m = Formulas.effectiveSpeedMps(0, 0, false, false, false) / Config.TICK_RATE
    local expected_death_x_m = HALF_WIDTH_M - BASE_COLLISION_RADIUS_M + step_m
    assert.is_near(expected_death_x_m, waiting.death_x_m, EPSILON)
    assert.is_near(0, waiting.death_y_m, EPSILON)
  end)

  it("倒计时按整数 tick 递减到 0，归零前 choose_revive 不复活且不会自动复活", function()
    local sim = Core.Simulation.new({ rng = wall_spawn_rng() })
    spawn_at_wall(sim, "acc-1")
    local death_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS
    step_until_tick(sim, death_tick)

    local total_ticks = Config.REVIVE.WAIT_BASE_S * Config.TICK_RATE
    assert.are.equal(total_ticks, find_revive_waiting(sim:snapshot(), "acc-1").remaining_ticks)

    assert.are.equal(true, sim:submit(
      "acc-1",
      choose_revive_message(3, "revive-too-early"),
      death_tick + 1
    ))
    assert.are.equal(death_tick + 1, sim:step())
    local early = sim:snapshot()
    assert.are.same({}, early.snakes)
    assert.are.equal(total_ticks - 1, find_revive_waiting(early, "acc-1").remaining_ticks)
    assert.are.equal("integer", math.type(find_revive_waiting(early, "acc-1").remaining_ticks))

    step_until_tick(sim, death_tick + total_ticks - 1)
    assert.are.equal(1, find_revive_waiting(sim:snapshot(), "acc-1").remaining_ticks)

    assert.are.equal(death_tick + total_ticks, sim:step())
    local ready = sim:snapshot()
    assert.are.same({}, ready.snakes)
    local waiting = find_revive_waiting(ready, "acc-1")
    assert.is_not_nil(waiting)
    assert.are.equal(0, waiting.remaining_ticks)
    assert.are.equal("integer", math.type(waiting.remaining_ticks))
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
    step_until_tick(sim, death_tick)
    sim:drain_events()
    local old_entity_id = grown.entity_id

    local ready_tick = step_until_revive_ready(sim, "acc-1")
    assert.are.equal(true, sim:submit(
      "acc-1",
      choose_revive_message(3, "free-revive-1"),
      ready_tick + 1
    ))
    assert.are.equal(ready_tick + 1, sim:step())

    local snapshot = sim:snapshot()
    assert.are.equal(1, #snapshot.snakes)
    assert.are.same({}, snapshot.revive_waiting)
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
    assert.are.equal(1, #events)
    local expected_event = {
      event_type = Protocol.EVENT_TYPES.REVIVE,
      tick = ready_tick + 1,
      entity_id = revived.entity_id,
      account_id = "acc-1",
      mode = Protocol.REVIVE_MODES.FREE,
      x_m = revived.x_m,
      y_m = revived.y_m,
      heading_rad = revived.heading_rad,
      protection_ticks = revived.buffs.protection_ticks,
      score = revived.score,
      session_revive_count = 1,
      lifetime_revive_count = 0,
    }
    assert.are.same(expected_event, events[1])
    local wire, encode_err = Protocol.encode(Protocol.new_message(
      Protocol.MESSAGE_TYPES.EVENT,
      1,
      { events = events }
    ))
    assert.is_string(wire, tostring(encode_err))
  end)

  it("等待态快照通过 local_player.revive 暴露倒计时，并可与 revive_waiting 一起编解码", function()
    local sim = Core.Simulation.new({ rng = wall_spawn_rng() })
    spawn_at_wall(sim, "acc-1")
    local dead_entity_id = sim:snapshot().snakes[1].entity_id
    local death_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS
    step_until_tick(sim, death_tick)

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
    assert.are.same({ Protocol.REVIVE_MODES.FREE }, player.revive.available_modes)

    local wire, encode_err = Protocol.encode(Protocol.new_message(
      Protocol.MESSAGE_TYPES.SNAPSHOT,
      1,
      snapshot
    ))
    assert.is_string(wire, tostring(encode_err))
    local decoded = assert(Protocol.decode(wire))
    assert.are.same(snapshot.revive_waiting, decoded.revive_waiting)
    assert.are.same(player.revive, decoded.local_player.revive)
    assert.are.same(player.upgrades, decoded.local_player.upgrades)

    local ready_tick = step_until_revive_ready(sim, "acc-1")
    local ready = sim:snapshot("acc-1").local_player
    assert.are.equal(0, ready.revive.remaining_ticks)
    assert.are.equal(expected_total_ticks, ready.revive.total_ticks)

    assert.are.equal(true, sim:submit(
      "acc-1",
      choose_revive_message(3, "free-revive-local"),
      ready_tick + 1
    ))
    assert.are.equal(ready_tick + 1, sim:step())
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
      permanent_upgrades = { ["acc-1"] = upgrades },
    })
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
    step_until_tick(sim, death_tick)
    sim:drain_events()
    local waiting = find_revive_waiting(sim:snapshot(), "acc-1")
    assert.are.equal(Config.REVIVE.WAIT_MIN_S * Config.TICK_RATE, waiting.total_ticks)

    local ready_tick = step_until_revive_ready(sim, "acc-1")
    assert.are.equal(true, sim:submit(
      "acc-1",
      choose_revive_message(3, "free-revive-upgrades"),
      ready_tick + 1
    ))
    assert.are.equal(ready_tick + 1, sim:step())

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

    step_many(sim, death_delay_ticks)
    local first_waiting = find_revive_waiting(sim:snapshot(), "acc-1")
    assert.are.equal(0, first_waiting.session_revive_count)
    assert.are.equal(Config.REVIVE.WAIT_BASE_S * Config.TICK_RATE, first_waiting.total_ticks)

    step_many(sim, first_waiting.total_ticks)
    assert.are.equal(true, sim:submit(
      "acc-1",
      choose_revive_message(3, "free-revive-growth-0")
    ))
    sim:step()
    assert.are.equal(1, sim:snapshot("acc-1").local_player.session_revive_count)
    sim:drain_events()

    step_many(sim, death_delay_ticks)
    local second_waiting = find_revive_waiting(sim:snapshot(), "acc-1")
    assert.is_not_nil(second_waiting)
    assert.are.equal(1, second_waiting.session_revive_count)
    assert.are.equal(
      Config.REVIVE.WAIT_BASE_S * Config.TICK_RATE
        + Config.REVIVE.WAIT_PER_SESSION_REVIVE_S * Config.TICK_RATE,
      second_waiting.total_ticks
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
      permanent_upgrades = { ["acc-1"] = upgrades },
    })
    spawn_at_wall(sim, "acc-1")
    local death_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS
    step_until_tick(sim, death_tick)
    sim:drain_events()
    local waiting = find_revive_waiting(sim:snapshot(), "acc-1")
    step_many(sim, waiting.total_ticks)
    assert.are.equal(true, sim:submit(
      "acc-1",
      choose_revive_message(3, "free-revive-before-leave")
    ))
    sim:step()
    assert.are.equal(1, sim:snapshot("acc-1").local_player.session_revive_count)
    sim:drain_events()

    assert.is_true(sim:leave("acc-1"))
    assert.is_false(sim:leave("acc-1"))
    local left = sim:snapshot("acc-1")
    assert.are.same({}, left.snakes)
    assert.are.same({}, left.revive_waiting)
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
    step_many(sim, SPAWN_PROTECTION_TICKS)
    local next_waiting = find_revive_waiting(sim:snapshot(), "acc-1")
    assert.is_not_nil(next_waiting)
    assert.are.equal(0, next_waiting.session_revive_count)
    assert.are.equal(Config.REVIVE.WAIT_MIN_S * Config.TICK_RATE, next_waiting.total_ticks)
  end)

  it("存活中与非 free 模式不会绕过等待或消耗复活次数", function()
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
    step_until_tick(sim, death_tick)
    sim:drain_events()
    local waiting = find_revive_waiting(sim:snapshot(), "acc-1")
    step_many(sim, waiting.total_ticks)

    assert.are.equal(true, sim:submit(
      "acc-1",
      choose_revive_message(4, "keep-revive-unsupported", Protocol.REVIVE_MODES.KEEP_REVIVE)
    ))
    sim:step()
    local still_waiting = sim:snapshot("acc-1")
    assert.are.same({}, still_waiting.snakes)
    assert.are.equal(1, #still_waiting.revive_waiting)
    assert.are.equal(0, still_waiting.local_player.session_revive_count)
    assert.are.same({}, sim:drain_events())

    assert.are.equal(true, sim:submit(
      "acc-1",
      choose_revive_message(5, "free-revive-after-reject")
    ))
    sim:step()
    local revived = sim:snapshot("acc-1")
    assert.are.equal(1, #revived.snakes)
    assert.are.equal(1, revived.local_player.session_revive_count)
    assert.are.equal(1, #sim:drain_events())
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
    step_until_tick(sim, death_tick)
    sim:drain_events()
    local waiting = find_revive_waiting(sim:snapshot(), "acc-1")
    step_many(sim, waiting.total_ticks)
    assert.are.equal(true, sim:submit("acc-1", choose_revive_message(3, "free-revive-safe")))
    sim:step()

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
end)
