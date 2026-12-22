local Core = require("tests.support.player_core")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local FakeRng = require("tests.support.fake_rng")
local Helpers = require("tests.support.arena_test_helpers")

local Config = Kernel.Config
local Formulas = Kernel.Formulas
local EPSILON = 1e-9
local SPAWN_TICK = 1
local SPAWN_PROTECTION_TICKS = Config.SPAWN.PROTECTION_S * Config.TICK_RATE
local HALF_WIDTH_M = Config.ARENA.WIDTH_M / 2
local HALF_HEIGHT_M = Config.ARENA.HEIGHT_M / 2
local TWO_PI = math.pi * 2
local GIANTIZE_ROLL = 961

local function normalize_angle(rad)
  local normalized = rad % TWO_PI
  if normalized > math.pi then
    normalized = normalized - TWO_PI
  end
  return normalized
end

local function unit_for_heading(heading_rad)
  return (heading_rad + math.pi) / (math.pi * 2)
end

local function unit_for_safe_x(x_m)
  local margin_m = Config.SPAWN.BOUNDARY_MARGIN_M
  local min_x_m = -HALF_WIDTH_M + margin_m
  local max_x_m = HALF_WIDTH_M - margin_m
  return (x_m - min_x_m) / (max_x_m - min_x_m)
end

local function unit_for_safe_y(y_m)
  local margin_m = Config.SPAWN.BOUNDARY_MARGIN_M
  local min_y_m = -HALF_HEIGHT_M + margin_m
  local max_y_m = HALF_HEIGHT_M - margin_m
  return (y_m - min_y_m) / (max_y_m - min_y_m)
end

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

local function direction_message(seq, direction_x, direction_y)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.DIRECTION_INPUT, seq, {
    direction_x = direction_x,
    direction_y = direction_y,
  })
end

local function choose_revive_message(seq, request_id)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, seq, {
    request_id = request_id,
    mode = Protocol.REVIVE_MODES.FREE,
  })
end

local function free_revive(sim, account_id, request_id)
  local waiting = nil
  for _, entry in ipairs(sim:snapshot().revive_waiting) do
    if entry.account_id == account_id then
      waiting = entry
      break
    end
  end
  assert.is_not_nil(waiting)
  for _ = 1, waiting.remaining_ticks do
    sim:step()
  end
  local ready_tick = sim:snapshot().tick
  assert.are.equal(true, sim:submit(
    account_id,
    choose_revive_message(3, request_id),
    ready_tick + 1
  ))
  assert.are.equal(ready_tick + 1, sim:step())
end

local function spawn_snake(sim, account_id, color_index, tick)
  local target_tick = tick or SPAWN_TICK
  assert.are.equal(true, sim:submit(
    account_id,
    enter_message(1, account_id .. ":enter"),
    target_tick
  ))
  assert.are.equal(true, sim:submit(
    account_id,
    select_color_message(2, account_id .. ":color", color_index),
    target_tick
  ))
end

local function append_spawn_units(units, spawn)
  units[#units + 1] = unit_for_heading(spawn.heading_rad)
  units[#units + 1] = unit_for_safe_x(spawn.x_m)
  units[#units + 1] = unit_for_safe_y(spawn.y_m)
end

local function spawn_rng(spawns)
  local units = {}
  for _, spawn in ipairs(spawns) do
    append_spawn_units(units, spawn)
  end
  return FakeRng.new({
    unit_values = units,
    unit_default = 0.0,
    int_default = 1,
  })
end

local function events_of_type(events, event_type)
  local matched = {}
  for _, event in ipairs(events) do
    if event.event_type == event_type then
      matched[#matched + 1] = event
    end
  end
  return matched
end

describe("server.arena 公开门面：碰撞、边界与击杀归属", function()
  it("出生保护期间贴墙滑行不越界不死，保护到期后撞墙自尽且无击杀归属", function()
    local heading_rad = math.pi / 4
    local spawn = { x_m = 80, y_m = 0, heading_rad = heading_rad }
    local sim = Core.Simulation.new({ rng = spawn_rng({ spawn }) })
    spawn_snake(sim, "acc-wall", 5)
    assert.are.equal(SPAWN_TICK, sim:step())
    sim:drain_events()

    local max_center_x_m = HALF_WIDTH_M - Config.SNAKE.BASE_COLLISION_RADIUS_M
    local touching_tick = nil
    local touching_y_m = nil
    for tick = SPAWN_TICK + 1, SPAWN_PROTECTION_TICKS do
      assert.are.equal(tick, sim:step())
      local snap = sim:snapshot()
      assert.are.equal(1, #snap.snakes)
      local snake = snap.snakes[1]
      assert.is_true(snake.x_m <= max_center_x_m + EPSILON)
      if snake.x_m >= max_center_x_m - EPSILON then
        if touching_tick == nil then
          touching_tick = tick
          touching_y_m = snake.y_m
        elseif tick == touching_tick + 1 then
          assert.is_near(max_center_x_m, snake.x_m, EPSILON)
          assert.is_true(snake.y_m > touching_y_m + EPSILON)
        end
      end
    end
    assert.is_not_nil(touching_tick)
    assert.is_true(touching_tick < SPAWN_PROTECTION_TICKS)
    assert.is_true(sim:snapshot().snakes[1].buffs.protection_ticks > 0)
    assert.are.same({}, sim:drain_events())

    local before_expiry = sim:snapshot().snakes[1]
    local speed_mps = Formulas.effectiveSpeedMps(0, 0, false, false, false)
    local axis_step_m = speed_mps / Config.TICK_RATE * math.cos(heading_rad)
    local expected_x_m = before_expiry.x_m + axis_step_m
    local expected_y_m = before_expiry.y_m + axis_step_m

    assert.are.equal(SPAWN_PROTECTION_TICKS + 1, sim:step())
    assert.are.same({}, sim:snapshot().snakes)
    local events = sim:drain_events()
    assert.are.equal(2, #events)
    local death = events[1]
    assert.are.equal(Protocol.EVENT_TYPES.DEATH, death.event_type)
    assert.are.equal(SPAWN_PROTECTION_TICKS + 1, death.tick)
    assert.are.equal(before_expiry.entity_id, death.entity_id)
    assert.are.equal(Protocol.DEATH_CAUSES.WALL, death.cause)
    assert.is_nil(death.killer_id)
    assert.is_near(expected_x_m, death.x_m, EPSILON)
    assert.is_near(expected_y_m, death.y_m, EPSILON)
    assert.are.same({}, events_of_type(events, Protocol.EVENT_TYPES.KILL))
    assert.are.same({}, events_of_type(events, Protocol.EVENT_TYPES.LEADERBOARD_DELTA))
    local drop_event = events[2]
    assert.are.equal(Protocol.EVENT_TYPES.DROP, drop_event.event_type)
    assert.are.equal(Protocol.PICKUP_KINDS.FOOD10, drop_event.pickup_kind)
    assert.are.equal(before_expiry.entity_id, drop_event.source_entity_id)

    free_revive(sim, "acc-wall", "free-wall")
    local revived = sim:snapshot().snakes[1]
    assert.is_not_nil(revived)
    assert.are.equal(5, revived.color_index)
    assert.are.equal(SPAWN_PROTECTION_TICKS, revived.buffs.protection_ticks)
  end)

  it("保护期可穿过他人蛇身，保护到期后撞蛇身死亡并归属蛇身所有者", function()
    local owner_spawn = { x_m = -60, y_m = 0, heading_rad = 0 }
    local attacker_spawn = { x_m = -31.5, y_m = 30, heading_rad = -math.pi / 2 }
    local sim = Core.Simulation.new({
      rng = spawn_rng({ owner_spawn, attacker_spawn }),
    })
    spawn_snake(sim, "acc-owner", 2)
    spawn_snake(sim, "acc-attacker", 6)
    assert.are.equal(SPAWN_TICK, sim:step())
    sim:drain_events()

    for tick = SPAWN_TICK + 1, SPAWN_PROTECTION_TICKS do
      assert.are.equal(tick, sim:step())
    end
    local before_expiry = sim:snapshot()
    assert.are.equal(2, #before_expiry.snakes)
    assert.are.equal(1, before_expiry.snakes[1].buffs.protection_ticks)
    assert.are.same({}, sim:drain_events())

    assert.are.equal(SPAWN_PROTECTION_TICKS + 1, sim:step())
    local snap = sim:snapshot()
    assert.are.equal(1, #snap.snakes)
    local survivor = snap.snakes[1]
    assert.are.equal(before_expiry.snakes[1].entity_id, survivor.entity_id)
    assert.are.equal("acc-owner", survivor.account_id)

    local events = sim:drain_events()
    assert.are.equal(4, #events)
    local death = events[1]
    assert.are.equal(Protocol.EVENT_TYPES.DEATH, death.event_type)
    assert.are.equal(SPAWN_PROTECTION_TICKS + 1, death.tick)
    assert.are.equal(before_expiry.snakes[2].entity_id, death.entity_id)
    assert.are.equal(Protocol.DEATH_CAUSES.SNAKE_BODY, death.cause)
    assert.are.equal(before_expiry.snakes[1].entity_id, death.killer_id)
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.KILL,
      tick = SPAWN_PROTECTION_TICKS + 1,
      killer_id = before_expiry.snakes[1].entity_id,
      victim_id = before_expiry.snakes[2].entity_id,
      cause = Protocol.DEATH_CAUSES.SNAKE_BODY,
    }, events[2])
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.LEADERBOARD_DELTA,
      tick = SPAWN_PROTECTION_TICKS + 1,
      board = Protocol.LEADERBOARD_BOARDS.KILLS,
      account_id = "acc-owner",
      delta = 1,
    }, events[3])
    assert.are.equal(Protocol.EVENT_TYPES.DROP, events[4].event_type)
    assert.are.equal(Protocol.PICKUP_KINDS.FOOD10, events[4].pickup_kind)
    assert.are.equal(before_expiry.snakes[2].entity_id, events[4].source_entity_id)

    free_revive(sim, "acc-attacker", "free-attacker")
    assert.are.equal(2, #sim:snapshot().snakes)
  end)

  it("双方无无敌的蛇头对撞同归于尽，双方各计 1 杀与榜单增量", function()
    local first_spawn = { x_m = -31, y_m = 0, heading_rad = 0 }
    local second_spawn = { x_m = 31, y_m = 0, heading_rad = math.pi }
    local sim = Core.Simulation.new({
      rng = spawn_rng({ first_spawn, second_spawn }),
    })
    spawn_snake(sim, "acc-first", 3)
    spawn_snake(sim, "acc-second", 7)
    assert.are.equal(SPAWN_TICK, sim:step())
    local spawned = sim:snapshot().snakes
    local first_id = spawned[1].entity_id
    local second_id = spawned[2].entity_id
    sim:drain_events()

    local step_m = Formulas.effectiveSpeedMps(0, 0, false, false, false) / Config.TICK_RATE
    local collision_radius_sum_m = Config.SNAKE.BASE_COLLISION_RADIUS_M * 2
    local initial_head_gap_m = second_spawn.x_m - first_spawn.x_m
    local expected_moves = math.ceil((initial_head_gap_m - collision_radius_sum_m) / (step_m * 2))
    local expected_collision_tick = SPAWN_TICK + expected_moves
    local collision_tick = nil
    local events = nil
    for tick = SPAWN_TICK + 1, expected_collision_tick do
      assert.are.equal(tick, sim:step())
      local tick_events = sim:drain_events()
      if #tick_events > 0 then
        collision_tick = tick
        events = tick_events
        break
      end
    end
    assert.are.equal(expected_collision_tick, collision_tick)
    assert.are.same({}, sim:snapshot().snakes)

    local moves_through_collision = collision_tick - SPAWN_TICK
    local first_x_m = first_spawn.x_m + moves_through_collision * step_m
    local second_x_m = second_spawn.x_m - moves_through_collision * step_m
    local expected_events = {
      {
        event_type = Protocol.EVENT_TYPES.DEATH,
        tick = collision_tick,
        entity_id = first_id,
        cause = Protocol.DEATH_CAUSES.HEAD_ON_HEAD,
        killer_id = second_id,
        x_m = first_x_m,
        y_m = 0,
      },
      {
        event_type = Protocol.EVENT_TYPES.KILL,
        tick = collision_tick,
        killer_id = second_id,
        victim_id = first_id,
        cause = Protocol.DEATH_CAUSES.HEAD_ON_HEAD,
      },
      {
        event_type = Protocol.EVENT_TYPES.LEADERBOARD_DELTA,
        tick = collision_tick,
        board = Protocol.LEADERBOARD_BOARDS.KILLS,
        account_id = "acc-second",
        delta = 1,
      },
      {
        event_type = Protocol.EVENT_TYPES.DEATH,
        tick = collision_tick,
        entity_id = second_id,
        cause = Protocol.DEATH_CAUSES.HEAD_ON_HEAD,
        killer_id = first_id,
        x_m = second_x_m,
        y_m = 0,
      },
      {
        event_type = Protocol.EVENT_TYPES.KILL,
        tick = collision_tick,
        killer_id = first_id,
        victim_id = second_id,
        cause = Protocol.DEATH_CAUSES.HEAD_ON_HEAD,
      },
      {
        event_type = Protocol.EVENT_TYPES.LEADERBOARD_DELTA,
        tick = collision_tick,
        board = Protocol.LEADERBOARD_BOARDS.KILLS,
        account_id = "acc-first",
        delta = 1,
      },
    }
    local drop_events = events_of_type(events, Protocol.EVENT_TYPES.DROP)
    assert.are.equal(2, #drop_events)
    assert.are.equal(first_id, drop_events[1].source_entity_id)
    assert.are.equal(second_id, drop_events[2].source_entity_id)
    local combat_events = {}
    for _, event in ipairs(events) do
      if event.event_type ~= Protocol.EVENT_TYPES.DROP then
        combat_events[#combat_events + 1] = event
      end
    end
    assert.are.equal(#expected_events, #combat_events)
    for i = 1, #expected_events do
      local expected = expected_events[i]
      local actual = combat_events[i]
      assert.are.equal(expected.event_type, actual.event_type)
      assert.are.equal(expected.tick, actual.tick)
      if expected.event_type == Protocol.EVENT_TYPES.DEATH then
        assert.are.equal(expected.entity_id, actual.entity_id)
        assert.are.equal(expected.cause, actual.cause)
        assert.are.equal(expected.killer_id, actual.killer_id)
        assert.is_near(expected.x_m, actual.x_m, EPSILON)
        assert.is_near(expected.y_m, actual.y_m, EPSILON)
      elseif expected.event_type == Protocol.EVENT_TYPES.KILL then
        assert.are.equal(expected.killer_id, actual.killer_id)
        assert.are.equal(expected.victim_id, actual.victim_id)
        assert.are.equal(expected.cause, actual.cause)
      else
        assert.are.equal(expected.board, actual.board)
        assert.are.equal(expected.account_id, actual.account_id)
        assert.are.equal(expected.delta, actual.delta)
      end
    end
    local wire, encode_err = Protocol.encode(Protocol.new_message(
      Protocol.MESSAGE_TYPES.EVENT,
      1,
      { events = events }
    ))
    assert.is_string(wire, tostring(encode_err))

    free_revive(sim, "acc-first", "free-first")
    free_revive(sim, "acc-second", "free-second")
    assert.are.equal(2, #sim:snapshot().snakes)
  end)

  it("单方出生保护的双蛇头对撞按穿过处理，双方存活且无击杀事件", function()
    local step_m = Formulas.effectiveSpeedMps(0, 0, false, false, false) / Config.TICK_RATE
    local join_tick = SPAWN_PROTECTION_TICKS + 3
    local vulnerable_spawn = { x_m = 0, y_m = 0, heading_rad = 0 }
    -- B 于 tick 93 在 A 正前方 7 m 处以 heading=π 迎面出生（避开 5 m 出生净空），A 已无出生保护、B 满出生保护。
    local vulnerable_x_at_92 = (92 - 1) * step_m
    local protector_x_at_93 = vulnerable_x_at_92 + 7
    local protector_spawn = { x_m = protector_x_at_93, y_m = 0, heading_rad = math.pi }
    local unit_values = {
      unit_for_heading(vulnerable_spawn.heading_rad),
      unit_for_safe_x(vulnerable_spawn.x_m),
      unit_for_safe_y(vulnerable_spawn.y_m),
    }
    for _ = 1, 15 do
      unit_values[#unit_values + 1] = 0.0
      unit_values[#unit_values + 1] = 0.0
    end
    unit_values[#unit_values + 1] = unit_for_heading(protector_spawn.heading_rad)
    unit_values[#unit_values + 1] = unit_for_safe_x(protector_spawn.x_m)
    unit_values[#unit_values + 1] = unit_for_safe_y(protector_spawn.y_m)

    local sim = Core.Simulation.new({
      rng = FakeRng.new({
        unit_values = unit_values,
        unit_default = 0.0,
        int_default = 1,
      }),
      npc_enabled = false,
    })
    spawn_snake(sim, "acc-vulnerable", 1)
    assert.are.equal(SPAWN_TICK, sim:step())
    sim:drain_events()
    for tick = SPAWN_TICK + 1, SPAWN_PROTECTION_TICKS + 2 do
      assert.are.equal(tick, sim:step())
    end
    sim:drain_events()
    local before_join = sim:snapshot()
    assert.are.equal(1, #before_join.snakes)
    assert.are.equal(0, before_join.snakes[1].buffs.protection_ticks)

    spawn_snake(sim, "acc-protector", 2, join_tick)
    assert.are.equal(join_tick, sim:step())
    sim:drain_events()

    local joined = sim:snapshot()
    assert.are.equal(2, #joined.snakes)
    local vulnerable = Helpers.find_snake(joined, "acc-vulnerable")
    local protector = Helpers.find_snake(joined, "acc-protector")
    assert.is_not_nil(vulnerable)
    assert.is_not_nil(protector)
    assert.are.equal(0, vulnerable.buffs.protection_ticks)
    assert.are.equal(SPAWN_PROTECTION_TICKS, protector.buffs.protection_ticks)
    assert.is_near(protector_x_at_93, protector.x_m, 1e-6)
    assert.is_near(0, protector.y_m, 1e-6)

    -- 逐拍推进至首次双头接触（距离 < 1.0 m）拍：该拍双方蛇身尚未碰撞，单方保护使双头对撞互不判死。
    local reached_head_overlap = false
    for tick = join_tick + 1, join_tick + 30 do
      assert.are.equal(tick, sim:step())
      local snap = sim:snapshot()
      assert.are.equal(2, #snap.snakes)
      local distance_m = Helpers.distance_between(
        Helpers.find_snake(snap, "acc-vulnerable"),
        Helpers.find_snake(snap, "acc-protector")
      )
      assert.are.same({}, sim:drain_events())
      if distance_m < Config.SNAKE.BASE_COLLISION_RADIUS_M * 2 then
        reached_head_overlap = true
        assert.is_true(distance_m < Config.SNAKE.BASE_COLLISION_RADIUS_M * 2)
        break
      end
    end
    assert.is_true(reached_head_overlap, "应真实进入双头碰撞半径且未被无保护方撞死")
  end)

  it("公开碰撞几何随体型与巨大化缩放，自身蛇身不参与判定", function()
    local function run_wall_death_x(size_level, cast_giantize)
      local spawn = { account_id = "acc-wall", x_m = 80, y_m = 0, heading_rad = 0 }
      local pickups = cast_giantize
        and { [1] = { roll = GIANTIZE_ROLL, at_spawn = spawn } }
        or nil
      local sim = Core.Simulation.new({
        rng = Helpers.build_rng({ spawn }, pickups, { unit_default = 0.0 }),
        npc_enabled = false,
      })
      local permanent_levels = size_level > 0
        and { ["acc-wall"] = { SIZE = size_level } }
        or nil
      Helpers.submit_spawns(sim, { spawn }, permanent_levels)
      assert.are.equal(SPAWN_TICK, sim:step())
      sim:drain_events()

      for tick = SPAWN_TICK + 1, 180 do
        if cast_giantize and tick == SPAWN_PROTECTION_TICKS then
          assert.are.equal(Protocol.SKILLS.GIANTIZE, sim:snapshot().snakes[1].held_skill)
          assert.is_true(Helpers.submit_cast(sim, "acc-wall", 3, Protocol.SKILLS.GIANTIZE, tick))
        end
        assert.are.equal(tick, sim:step())
        local events = sim:drain_events()
        for _, event in ipairs(events) do
          if event.event_type == Protocol.EVENT_TYPES.DEATH then
            assert.are.equal(Protocol.DEATH_CAUSES.WALL, event.cause)
            return event.x_m
          end
        end
        local snake = sim:snapshot().snakes[1]
        assert.is_not_nil(snake)
      end
      error("未在预期步数内发生撞墙死亡")
    end

    -- 1. 撞墙半径随体型等级与巨大化叠加缩放（基础 0.5m / SIZE=10 1.0m / SIZE=10+巨大化 1.5m）。
    local step_m = Formulas.effectiveSpeedMps(0, 0, false, false, false) / Config.TICK_RATE
    local base_death_x = run_wall_death_x(0, false)
    local large_death_x = run_wall_death_x(10, false)
    local giant_death_x = run_wall_death_x(10, true)
    assert.is_true(base_death_x >= HALF_WIDTH_M - 0.5 - EPSILON)
    assert.is_true(base_death_x < HALF_WIDTH_M - 0.5 + step_m + EPSILON)
    assert.is_true(large_death_x >= HALF_WIDTH_M - 1.0 - EPSILON and large_death_x < HALF_WIDTH_M - 0.5)
    assert.is_true(giant_death_x >= HALF_WIDTH_M - 1.5 - EPSILON and giant_death_x < HALF_WIDTH_M - 1.0)

    -- 2. 平行相向距离 1.25m：基础 vs 基础（半径和 1.0m）安全错身；SIZE=10 vs 基础（半径和 1.5m）双亡。
    local function run_parallel_pass(first_size_level)
      local first_spawn = { account_id = "acc-a", x_m = -32, y_m = 0, heading_rad = 0 }
      local second_spawn = { account_id = "acc-b", x_m = 32, y_m = 1.25, heading_rad = math.pi }
      local sim = Core.Simulation.new({
        rng = Helpers.build_rng({ first_spawn, second_spawn }, nil, { unit_default = 0.0 }),
        npc_enabled = false,
      })
      local levels = first_size_level > 0
        and { ["acc-a"] = { SIZE = first_size_level } }
        or nil
      Helpers.submit_spawns(sim, { first_spawn, second_spawn }, levels)
      assert.are.equal(SPAWN_TICK, sim:step())
      sim:drain_events()
      local deaths = 0
      for tick = SPAWN_TICK + 1, 150 do
        assert.are.equal(tick, sim:step())
        for _, event in ipairs(sim:drain_events()) do
          if event.event_type == Protocol.EVENT_TYPES.DEATH then
            deaths = deaths + 1
          end
        end
      end
      return deaths, #sim:snapshot().snakes
    end

    local base_deaths, base_alive = run_parallel_pass(0)
    assert.are.equal(0, base_deaths)
    assert.are.equal(2, base_alive)
    local scaled_deaths, scaled_alive = run_parallel_pass(10)
    assert.are.equal(2, scaled_deaths)
    assert.are.equal(0, scaled_alive)
  end)

  it("蛇头绕圈穿过自身蛇身不死亡", function()
    local spawn = { x_m = 0, y_m = 0, heading_rad = 0 }
    local sim = Core.Simulation.new({ rng = spawn_rng({ spawn }) })
    spawn_snake(sim, "acc-loop", 5)
    assert.are.equal(SPAWN_TICK, sim:step())
    sim:drain_events()

    for tick = SPAWN_TICK + 1, SPAWN_PROTECTION_TICKS + 1 do
      assert.are.equal(tick, sim:step())
    end
    assert.are.equal(1, #sim:snapshot().snakes)
    assert.are.same({}, sim:drain_events())

    local self_contact_distance_m = Config.SNAKE.BASE_COLLISION_RADIUS_M * 2
    local min_self_distance_m = math.huge
    local circle_observation_ticks = 40
    for tick = SPAWN_PROTECTION_TICKS + 2,
      SPAWN_PROTECTION_TICKS + 1 + circle_observation_ticks do
      local before = sim:snapshot()
      assert.are.equal(1, #before.snakes)
      local heading_rad = before.snakes[1].heading_rad
      local target_heading_rad = normalize_angle(heading_rad + math.pi / 2)
      assert.are.equal(true, sim:submit(
        "acc-loop",
        direction_message(tick, math.cos(target_heading_rad), math.sin(target_heading_rad)),
        tick
      ))
      assert.are.equal(tick, sim:step())
      local snake = sim:snapshot().snakes[1]
      assert.is_not_nil(snake)
      local segment = snake.segments[1]
      local dx_m = snake.x_m - segment.x_m
      local dy_m = snake.y_m - segment.y_m
      local distance_m = math.sqrt(dx_m * dx_m + dy_m * dy_m)
      if distance_m < min_self_distance_m then
        min_self_distance_m = distance_m
      end
    end
    assert.is_true(min_self_distance_m < self_contact_distance_m - 1e-4)
    assert.are.equal(1, #sim:snapshot().snakes)
    assert.are.same({}, sim:drain_events())
  end)

  it("统一无敌矩阵覆盖金钟罩与出生保护，双方均无敌时双头安全穿过", function()
    -- 1. 出生保护期内贴墙不死亡，保护到期立即撞墙阵亡。
    local wall_sim = Core.Simulation.new({
      rng = spawn_rng({ { x_m = HALF_WIDTH_M - Config.SPAWN.BOUNDARY_MARGIN_M, y_m = 0, heading_rad = 0 } }),
    })
    spawn_snake(wall_sim, "acc-wall-protect", 1)
    assert.are.equal(SPAWN_TICK, wall_sim:step())
    wall_sim:drain_events()
    for tick = SPAWN_TICK + 1, SPAWN_PROTECTION_TICKS do
      assert.are.equal(tick, wall_sim:step())
      assert.are.equal(1, #wall_sim:snapshot().snakes)
    end
    assert.is_true(wall_sim:snapshot().snakes[1].x_m >= HALF_WIDTH_M - Config.SNAKE.BASE_COLLISION_RADIUS_M - EPSILON)
    assert.are.same({}, wall_sim:drain_events())
    assert.are.equal(SPAWN_PROTECTION_TICKS + 1, wall_sim:step())
    local wall_deaths = Helpers.events_of_type(wall_sim:drain_events(), Protocol.EVENT_TYPES.DEATH)
    assert.are.equal(1, #wall_deaths)
    assert.are.equal(Protocol.DEATH_CAUSES.WALL, wall_deaths[1].cause)

    -- 2. 双方均处于出生保护时迎面对撞安全穿过。
    local first_spawn = { x_m = -4, y_m = 0, heading_rad = 0 }
    local second_spawn = { x_m = 4, y_m = 0, heading_rad = math.pi }
    local sim = Core.Simulation.new({
      rng = spawn_rng({ first_spawn, second_spawn }),
    })
    spawn_snake(sim, "acc-pass-first", 3)
    spawn_snake(sim, "acc-pass-second", 9)
    assert.are.equal(SPAWN_TICK, sim:step())
    sim:drain_events()

    local step_m = Formulas.effectiveSpeedMps(0, 0, false, false, false) / Config.TICK_RATE
    local collision_radius_sum_m = Config.SNAKE.BASE_COLLISION_RADIUS_M * 2
    local expected_moves = math.ceil(
      ((second_spawn.x_m - first_spawn.x_m) - collision_radius_sum_m) / (step_m * 2)
    )
    local pass_observation_end_tick = SPAWN_TICK + expected_moves + 8
    local min_distance_m = math.huge
    for tick = SPAWN_TICK + 1, pass_observation_end_tick do
      assert.are.equal(tick, sim:step())
      local snap = sim:snapshot()
      assert.are.equal(2, #snap.snakes)
      local dx_m = snap.snakes[1].x_m - snap.snakes[2].x_m
      local dy_m = snap.snakes[1].y_m - snap.snakes[2].y_m
      local distance_m = math.sqrt(dx_m * dx_m + dy_m * dy_m)
      if distance_m < min_distance_m then
        min_distance_m = distance_m
      end
    end
    assert.is_true(min_distance_m < Config.SNAKE.BASE_COLLISION_RADIUS_M * 2)
    assert.are.same({}, sim:drain_events())
  end)
end)
