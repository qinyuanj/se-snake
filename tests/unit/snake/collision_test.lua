local Core = require("tests.support.player_core")
local Kernel = require("common.kernel.api")
local Protocol = require("common.protocol.api").Protocol
local FakeRng = require("tests.support.fake_rng")

local Config = Kernel.Config
local Formulas = Kernel.Formulas
local EPSILON = 1e-9
local SPAWN_TICK = 1
local SPAWN_PROTECTION_TICKS = Config.SPAWN.PROTECTION_S * Config.TICK_RATE
local HALF_WIDTH_M = Config.ARENA.WIDTH_M / 2
local HALF_HEIGHT_M = Config.ARENA.HEIGHT_M / 2
local TWO_PI = math.pi * 2
local NATURAL_SPAWN_INTERVAL_TICKS = Config.TICK_RATE / Config.NATURAL_SPAWN_POOL.RATE_PER_S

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

describe("server.core 公开门面：碰撞、边界与击杀归属", function()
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

  it("单方无敌的双蛇头对撞仅无无敌方死亡并归属存活方", function()
    local vulnerable_spawn = { x_m = -31, y_m = 0, heading_rad = 0 }
    local protector_spawn = { x_m = 32, y_m = 0, heading_rad = math.pi }
    local units = {}
    append_spawn_units(units, vulnerable_spawn)
    local protector_spawn_tick = 60
    local natural_spawns_before_protector = math.floor(
      (protector_spawn_tick - 1) / NATURAL_SPAWN_INTERVAL_TICKS
    )
    for _ = 1, natural_spawns_before_protector do
      units[#units + 1] = 0.0
      units[#units + 1] = 0.0
    end
    append_spawn_units(units, protector_spawn)
    local rng = FakeRng.new({
      unit_values = units,
      unit_default = 0.0,
      int_default = 1,
    })
    local sim = Core.Simulation.new({ rng = rng })
    spawn_snake(sim, "acc-vulnerable", 4)
    assert.are.equal(SPAWN_TICK, sim:step())
    local vulnerable_id = sim:snapshot().snakes[1].entity_id
    sim:drain_events()

    for tick = SPAWN_TICK + 1, protector_spawn_tick - 1 do
      assert.are.equal(tick, sim:step())
    end
    spawn_snake(sim, "acc-protector", 8, protector_spawn_tick)
    assert.are.equal(protector_spawn_tick, sim:step())
    local protector_id = sim:snapshot().snakes[2].entity_id
    sim:drain_events()

    local step_m = Formulas.effectiveSpeedMps(0, 0, false, false, false) / Config.TICK_RATE
    local collision_radius_sum_m = Config.SNAKE.BASE_COLLISION_RADIUS_M * 2
    local vulnerable_x_at_protector_spawn_m = vulnerable_spawn.x_m
      + (protector_spawn_tick - SPAWN_TICK) * step_m
    local head_gap_at_protector_spawn_m = protector_spawn.x_m
      - vulnerable_x_at_protector_spawn_m
    local moves_after_protector_spawn = math.ceil(
      (head_gap_at_protector_spawn_m - collision_radius_sum_m) / (step_m * 2)
    )
    local expected_collision_tick = protector_spawn_tick + moves_after_protector_spawn
    local expected_death_x_m = vulnerable_spawn.x_m
      + (expected_collision_tick - SPAWN_TICK) * step_m
    local collision_tick = nil
    local events = nil
    for tick = protector_spawn_tick + 1, expected_collision_tick do
      assert.are.equal(tick, sim:step())
      local tick_events = sim:drain_events()
      if #tick_events > 0 then
        collision_tick = tick
        events = tick_events
        break
      end
    end
    assert.are.equal(expected_collision_tick, collision_tick)
    local snap = sim:snapshot()
    assert.are.equal(1, #snap.snakes)
    assert.are.equal(protector_id, snap.snakes[1].entity_id)
    assert.are.equal("acc-protector", snap.snakes[1].account_id)
    assert.is_true(snap.snakes[1].buffs.protection_ticks > 0)

    assert.are.equal(4, #events)
    assert.are.equal(Protocol.EVENT_TYPES.DEATH, events[1].event_type)
    assert.are.equal(collision_tick, events[1].tick)
    assert.are.equal(vulnerable_id, events[1].entity_id)
    assert.are.equal(Protocol.DEATH_CAUSES.HEAD_ON_HEAD, events[1].cause)
    assert.are.equal(protector_id, events[1].killer_id)
    assert.is_near(expected_death_x_m, events[1].x_m, EPSILON)
    assert.is_near(0, events[1].y_m, EPSILON)
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.KILL,
      tick = collision_tick,
      killer_id = protector_id,
      victim_id = vulnerable_id,
      cause = Protocol.DEATH_CAUSES.HEAD_ON_HEAD,
    }, events[2])
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.LEADERBOARD_DELTA,
      tick = collision_tick,
      board = Protocol.LEADERBOARD_BOARDS.KILLS,
      account_id = "acc-protector",
      delta = 1,
    }, events[3])
    assert.are.equal(Protocol.EVENT_TYPES.DROP, events[4].event_type)
    assert.are.equal(Protocol.PICKUP_KINDS.FOOD10, events[4].pickup_kind)
    assert.are.equal(vulnerable_id, events[4].source_entity_id)

    free_revive(sim, "acc-vulnerable", "free-vulnerable")
    assert.are.equal(2, #sim:snapshot().snakes)
  end)

  it("公开碰撞几何随体型与巨大化缩放，自身蛇身不参与判定", function()
    assert.is_near(0.5, Core.Collision.effective_radius_m({
      size_tier = 0,
      giantize_ticks = 0,
    }), EPSILON)
    assert.is_near(1.0, Core.Collision.effective_radius_m({
      size_tier = 10,
      giantize_ticks = 0,
    }), EPSILON)
    assert.is_near(1.0, Core.Collision.effective_radius_m({
      size_tier = 0,
      giantize_ticks = 1,
    }), EPSILON)
    assert.is_near(1.5, Core.Collision.effective_radius_m({
      attributes = { size_tier = 10 },
      buffs = { giantize_ticks = 1 },
    }), EPSILON)

    local base_head = {
      entity_id = 1,
      x_m = 0,
      y_m = 0,
      attributes = { size_tier = 0 },
      buffs = { giantize_ticks = 0 },
    }
    local base_owner = {
      entity_id = 2,
      attributes = { size_tier = 0 },
      buffs = { giantize_ticks = 0 },
      segments = { { x_m = 1.0, y_m = 0 } },
    }
    assert.is_true(Core.Collision.head_on_body_contact(base_head, base_owner))
    assert.is_false(Core.Collision.head_on_body_contact(base_head, {
      entity_id = 2,
      attributes = { size_tier = 0 },
      buffs = { giantize_ticks = 0 },
      segments = { { x_m = 1.01, y_m = 0 } },
    }))
    local large_owner_close = {
      entity_id = 3,
      attributes = { size_tier = 10 },
      buffs = { giantize_ticks = 0 },
      segments = { { x_m = 1.4, y_m = 0 } },
    }
    local large_owner_far = {
      entity_id = 3,
      attributes = { size_tier = 10 },
      buffs = { giantize_ticks = 0 },
      segments = { { x_m = 1.51, y_m = 0 } },
    }
    assert.is_true(Core.Collision.head_on_body_contact(base_head, large_owner_close))
    assert.is_false(Core.Collision.head_on_body_contact(base_head, large_owner_far))
    assert.is_false(Core.Collision.head_on_body_contact(base_owner, base_owner))

    local large_head = {
      entity_id = 4,
      x_m = 0,
      y_m = 0,
      attributes = { size_tier = 10 },
      buffs = { giantize_ticks = 0 },
    }
    local base_other = {
      entity_id = 5,
      x_m = 1.5,
      y_m = 0,
      attributes = { size_tier = 0 },
      buffs = { giantize_ticks = 0 },
    }
    assert.is_true(Core.Collision.head_on_head_contact(large_head, base_other))
    base_other.x_m = 1.51
    assert.is_false(Core.Collision.head_on_head_contact(large_head, base_other))
    assert.is_false(Core.Collision.head_on_head_contact(large_head, large_head))

    assert.is_true(Core.Collision.is_wall_contact({
      x_m = 99.5,
      y_m = 0,
      size_tier = 0,
      giantize_ticks = 0,
    }))
    assert.is_false(Core.Collision.is_wall_contact({
      x_m = 99.49,
      y_m = 0,
      size_tier = 0,
      giantize_ticks = 0,
    }))
    assert.is_true(Core.Collision.is_wall_contact({
      x_m = 99.0,
      y_m = 0,
      size_tier = 10,
      giantize_ticks = 0,
    }))
    assert.is_false(Core.Collision.is_wall_contact({
      x_m = 98.99,
      y_m = 0,
      size_tier = 10,
      giantize_ticks = 0,
    }))
    assert.is_true(Core.Collision.is_wall_contact({
      x_m = 0,
      y_m = -99.0,
      attributes = { size_tier = 10 },
      buffs = { giantize_ticks = 0 },
    }))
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
    local wall_snake = {
      x_m = 99.5,
      y_m = 0,
      size_tier = 0,
      giantize_ticks = 0,
    }
    wall_snake.protection_ticks = SPAWN_PROTECTION_TICKS
    wall_snake.golden_bell_ticks = 0
    assert.is_true(Core.Collision.is_wall_contact(wall_snake))
    assert.is_false(Core.Collision.is_wall_lethal(wall_snake))
    wall_snake.protection_ticks = 0
    wall_snake.golden_bell_ticks = Config.SKILLS.GoldenBell.DURATION_S * Config.TICK_RATE
    assert.is_true(Core.Collision.is_wall_contact(wall_snake))
    assert.is_false(Core.Collision.is_wall_lethal(wall_snake))
    wall_snake.golden_bell_ticks = 0
    assert.is_true(Core.Collision.is_wall_lethal(wall_snake))

    local snapshot_golden = {
      x_m = 99.5,
      y_m = 0,
      attributes = { size_tier = 0 },
      buffs = { protection_ticks = 0, golden_bell_ticks = 1, giantize_ticks = 0 },
    }
    assert.is_true(Core.Collision.is_invulnerable(snapshot_golden))
    assert.is_true(Core.Spawn.is_invulnerable(snapshot_golden))
    assert.is_false(Core.Collision.is_wall_lethal(snapshot_golden))
    assert.is_false(Core.Collision.is_wall_lethal({
      x_m = 0,
      y_m = 0,
      protection_ticks = 0,
      golden_bell_ticks = 0,
      size_tier = 0,
      giantize_ticks = 0,
    }))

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
