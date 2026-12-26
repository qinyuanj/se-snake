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
local SIZE_PICKUP_ROLL = 701

local build_exact_rng = FakeRng.exact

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

local function free_revive(sim, account_id)
  local player = sim:snapshot(account_id).local_player
  local waiting = player ~= nil and player.revive or nil
  assert.is_not_nil(waiting)
  for _ = 1, waiting.remaining_ticks do
    sim:step()
  end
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
  it("普通蛇斜向触及四边时顺着切线全速前进，松手后保持朝向", function()
    for _, face in ipairs({
      { x = 75.5, y = 0, angle = 45, turn = 90, end_x = 99.5, end_y = 25 },
      { x = 0, y = -75.5, angle = -45, turn = 0, end_x = 25, end_y = -99.5 },
      { x = -75.5, y = 0, angle = -135, turn = -90, end_x = -99.5, end_y = -25 },
      { x = 0, y = 75.5, angle = 135, turn = 180, end_x = -25, end_y = 99.5 },
    }) do
      local angle = math.rad(face.angle)
      local spawn = { x_m = face.x, y_m = face.y, heading_rad = angle }
      local sim = Core.Simulation.new({ rng = spawn_rng({ spawn }) })
      spawn_snake(sim, "acc-wall", 5)
      assert(sim:submit("acc-wall", direction_message(3, math.cos(angle), math.sin(angle)), 2))
      Helpers.step_to(sim, 104)
      assert(sim:submit("acc-wall", direction_message(4, 0, 0), 105))
      Helpers.step_to(sim, 107)
      local snake = assert(sim:snapshot().snakes[1])
      assert.is_near(math.rad(face.turn), snake.heading_rad, EPSILON)
      local extra_m = 106 / 3 - 24 * math.sqrt(2) - 1
      assert.is_near(face.end_x + math.cos(math.rad(face.turn)) * extra_m, snake.x_m, EPSILON)
      assert.is_near(face.end_y + math.sin(math.rad(face.turn)) * extra_m, snake.y_m, EPSILON)
    end
  end)

  it("斜向外推跨越四个墙角后连续多拍沿相邻边全速推进，蛇身节走过拐点", function()
    for _, face in ipairs({
      { x = 80, y = 75, angle = 45, turn = 180, dx = -1, dy = 0 },
      { x = -75, y = 80, angle = 135, turn = -90, dx = 0, dy = -1 },
      { x = -80, y = -75, angle = -135, turn = 0, dx = 1, dy = 0 },
      { x = 75, y = -80, angle = -45, turn = 90, dx = 0, dy = 1 },
    }) do
      local angle = math.rad(face.angle)
      local spawn = { x_m = face.x, y_m = face.y, heading_rad = angle }
      local sim = Core.Simulation.new({ rng = spawn_rng({ spawn }) })
      spawn_snake(sim, "acc-wall", 5)
      assert(sim:submit("acc-wall", direction_message(3, math.cos(angle), math.sin(angle)), 2))
      Helpers.step_to(sim, 98)
      local corner_x = face.x > 0 and 99.5 or -99.5
      local corner_y = face.y > 0 and 99.5 or -99.5
      for tick = 99, 138 do
        local dx, dy = math.cos(angle), math.sin(angle)
        if tick > 118 then
          dx = (face.x > 0 and 1 or -1) * (tick % 2 == 0 and 0.70 or 0.71)
          dy = face.y > 0 and 0.70 or -0.70
        end
        assert(sim:submit("acc-wall", direction_message(tick, dx, dy), tick))
        assert.are.equal(tick, sim:step())
        local snake = assert(sim:snapshot().snakes[1])
        local past_m = (tick - 1) / 3 - 19.5 * math.sqrt(2) - 5
        assert.is_near(math.rad(face.turn), snake.heading_rad, EPSILON)
        assert.is_near(corner_x + face.dx * past_m, snake.x_m, EPSILON)
        assert.is_near(corner_y + face.dy * past_m, snake.y_m, EPSILON)
        local segment = assert(snake.segments[1])
        local after_m = math.max(0, past_m - 1)
        local before_m = math.max(0, 1 - past_m)
        assert.is_near(corner_x + face.dx * after_m - face.dy * before_m, segment.x_m, EPSILON)
        assert.is_near(corner_y + face.dy * after_m + face.dx * before_m, segment.y_m, EPSILON)
      end
    end
  end)

  it("斜向同时触及两边时沿竖边离开角点，持续外推不折返", function()
    local spawn = { x_m = 70, y_m = 70, heading_rad = math.pi / 4 }
    local sim = Core.Simulation.new({ rng = spawn_rng({ spawn }) })
    spawn_snake(sim, "acc-wall", 5)
    assert(sim:submit("acc-wall", direction_message(3, 0.7, 0.7), 2))
    Helpers.step_to(sim, 126)
    for tick = 127, 146 do
      assert(sim:submit("acc-wall", direction_message(tick, 0.7, 0.7), tick))
      sim:step()
      local snake = assert(sim:snapshot().snakes[1])
      assert.is_near(-math.pi / 2, snake.heading_rad, EPSILON)
      assert.is_near(99.5, snake.x_m, EPSILON)
      assert.is_near(99.5 - ((tick - 1) / 3 - 29.5 * math.sqrt(2)), snake.y_m, EPSILON)
    end
  end)

  it("首次斜撞先顺入射切线，持续反向外推后改沿输入切线前进", function()
    local spawn = { x_m = 60, y_m = 0, heading_rad = math.rad(-30) }
    local sim = Core.Simulation.new({ rng = spawn_rng({ spawn }) })
    spawn_snake(sim, "acc-wall", 5)
    Helpers.step_to(sim, 137)
    assert(sim:submit("acc-wall", direction_message(3, 0.6, 0.8), 138))
    sim:step()
    local hit = assert(sim:snapshot().snakes[1])
    assert.is_near(99.5, hit.x_m, EPSILON)
    assert.is_near(-math.pi / 2, hit.heading_rad, EPSILON)
    Helpers.step_to(sim, 170)
    local after = assert(sim:snapshot().snakes[1])
    assert.is_near(math.pi / 2, after.heading_rad, EPSILON)
    assert.is_near(99.5, after.x_m, EPSILON)
    assert.is_true(after.y_m > hit.y_m)
  end)

  it("沿东墙向南时快拨东北并同拍松手，只向场内转 12 度再直行", function()
    local sim = Core.Simulation.new({ rng = spawn_rng({ { x_m = 60, y_m = 0, heading_rad = 0 } }) })
    spawn_snake(sim, "acc-wall", 5)
    Helpers.step_to(sim, 130)
    local before = assert(sim:snapshot().snakes[1])
    assert.is_near(-math.pi / 2, before.heading_rad, EPSILON)
    assert(sim:submit("acc-wall", direction_message(3, 0.6, 0.8), 131))
    assert(sim:submit("acc-wall", direction_message(4, 0, 0), 131))
    for tick = 131, 135 do
      assert.are.equal(tick, sim:step())
      local snake = assert(sim:snapshot().snakes[1])
      assert.is_near(math.rad(-102), snake.heading_rad, EPSILON)
      assert.is_near((tick - 130) / 3, Helpers.distance_between(snake, before), EPSILON)
    end
  end)

  it("沿墙反向在场内全速掉头，蛇身节不重叠，重新贴墙后正推与松手均保持新方向", function()
    local sim = Core.Simulation.new({ rng = spawn_rng({ { x_m = 60, y_m = 0, heading_rad = 0 } }) })
    Helpers.submit_spawns(sim, { "acc-wall" }, { ["acc-wall"] = { SNAKE_BODY = 2 } })
    assert(sim:submit("acc-wall", direction_message(3, 1, 0), 2))
    Helpers.step_to(sim, 129)
    local before = assert(sim:snapshot().snakes[1])
    assert.are.equal(3, #before.segments)
    assert.is_near(-math.pi / 2, before.heading_rad, EPSILON)
    assert.is_near(99.5, before.x_m, EPSILON)
    assert(sim:submit("acc-wall", direction_message(4, 0.6, 0.8), 130))
    local prior = before
    for tick = 130, 161 do
      assert.are.equal(tick, sim:step())
      local snake = assert(sim:snapshot().snakes[1])
      local segments = snake.segments
      assert.is_true(Helpers.distance_between(segments[1], segments[3]) > 1)
      for i = 1, 3 do
        local ahead = i == 1 and snake or segments[i - 1]
        local separation = Helpers.distance_between(ahead, segments[i])
        assert.is_true(separation > 0.9 and separation <= 1 + EPSILON)
      end
      assert.is_true(math.abs(normalize_angle(snake.heading_rad - prior.heading_rad)) <= math.rad(12) + EPSILON)
      local step_m = Helpers.distance_between(snake, prior)
      if prior.x_m < 99.5 and snake.x_m == 99.5 then
        local to_wall_m = (99.5 - prior.x_m) / math.cos(prior.heading_rad)
        step_m = to_wall_m + snake.y_m - prior.y_m - to_wall_m * math.sin(prior.heading_rad)
      end
      assert.is_near(1 / 3, step_m, EPSILON)
      prior = snake
    end
    assert.is_near(math.pi / 2, prior.heading_rad, EPSILON)
    assert.is_near(99.5, prior.x_m, EPSILON)
    assert.is_true(prior.y_m > before.y_m)
    assert(sim:submit("acc-wall", direction_message(5, 1, 0), 162))
    assert(sim:submit("acc-wall", direction_message(6, 0, 0), 164))
    for tick = 162, 171 do
      assert.are.equal(tick, sim:step())
      local snake = assert(sim:snapshot().snakes[1])
      assert.is_near(math.pi / 2, snake.heading_rad, EPSILON)
      assert.is_near(99.5, snake.x_m, EPSILON)
      assert.is_near(prior.y_m + (tick - 161) / 3, snake.y_m, EPSILON)
    end
  end)

  it("沿墙掉头期间改推场内，当拍停止掉头并按新方向转向", function()
    local sim = Core.Simulation.new({ rng = spawn_rng({ { x_m = 60, y_m = 0, heading_rad = 0 } }) })
    spawn_snake(sim, "acc-wall", 5)
    Helpers.step_to(sim, 129)
    assert(sim:submit("acc-wall", direction_message(3, 0.6, 0.8), 130))
    Helpers.step_to(sim, 134)
    local prior = assert(sim:snapshot().snakes[1])
    assert.is_near(math.rad(-150), prior.heading_rad, EPSILON)
    assert(sim:submit("acc-wall", direction_message(4, -0.7, -0.7), 135))
    for tick = 135, 142 do
      assert.are.equal(tick, sim:step())
      local snake = assert(sim:snapshot().snakes[1])
      assert.is_near(math.rad(tick == 135 and -138 or -135), snake.heading_rad, EPSILON)
      assert.is_true(snake.x_m < prior.x_m)
      assert.is_near(1 / 3, Helpers.distance_between(snake, prior), EPSILON)
      prior = snake
    end
  end)

  it("逆时针沿墙后持续正推外侧，过角后即使输入恰好反向也不向场内偏航", function()
    local spawn = { x_m = 80, y_m = 75, heading_rad = math.pi / 4 }
    local sim = Core.Simulation.new({ rng = spawn_rng({ spawn }) })
    spawn_snake(sim, "acc-wall", 5)
    Helpers.step_to(sim, 85)
    assert(sim:submit("acc-wall", direction_message(3, 1, 0), 86))
    Helpers.step_to(sim, 110)
    local snake = assert(sim:snapshot().snakes[1])
    assert.is_near(99.5, snake.y_m, EPSILON)
    assert.is_near(math.pi, snake.heading_rad, EPSILON)
    assert.is_near(99.5 - (109 / 3 - 19.5 * math.sqrt(2) - 5), snake.x_m, EPSILON)
  end)

  it("持续正向外推过角不掉头，改向场内后每拍转 12 度脱离", function()
    local spawn = { x_m = 80, y_m = -80, heading_rad = 0 }
    local sim = Core.Simulation.new({ rng = spawn_rng({ spawn }) })
    spawn_snake(sim, "acc-wall", 5)
    assert(sim:submit("acc-wall", direction_message(3, 1, 0), 2))
    Helpers.step_to(sim, 117)
    for tick = 118, 130 do
      sim:step()
      local snake = assert(sim:snapshot().snakes[1])
      assert.is_near(-99.5, snake.y_m, EPSILON)
      assert.is_near(99.5 - (tick - 118) / 3, snake.x_m, EPSILON)
      assert.is_near(math.pi, snake.heading_rad, EPSILON)
    end
    assert(sim:submit("acc-wall", direction_message(4, 0.8, 0.6), 131))
    local prior = sim:snapshot().snakes[1]
    for turn = 1, 13 do
      sim:step()
      local snake = assert(sim:snapshot().snakes[1])
      assert.is_near(math.max(math.rad(180 - 12 * turn), math.atan(0.6, 0.8)), snake.heading_rad, EPSILON)
      assert.is_true(snake.y_m > prior.y_m)
      assert.is_near(1 / 3, Helpers.distance_between(snake, prior), EPSILON)
      prior = snake
    end
  end)

  it("贴墙吸入体型道具的当拍即内缩至新半径，并继续全速跟随", function()
    local spawn = { account_id = "acc-wall", x_m = 90, y_m = 0, heading_rad = 0 }
    local sim = Core.Simulation.new({
      rng = Helpers.build_rng({ spawn }, {
        [10] = { roll = SIZE_PICKUP_ROLL, x_m = 97, y_m = -14 },
      }, { unit_default = 0 }),
    })
    Helpers.submit_spawns(sim, { spawn }, { ["acc-wall"] = { MAGNET = 12 } })
    Helpers.step_to(sim, 60)
    for _ = 1, 10 do
      sim:step()
      local snake = assert(sim:snapshot().snakes[1])
      if snake.attributes.size_tier == 1 then
        assert.is_near(99.45, snake.x_m, EPSILON)
        Helpers.step_to(sim, 80)
        local later = assert(sim:snapshot().snakes[1])
        assert.is_near(99.45, later.x_m, EPSILON)
        assert.is_near(1.1, later.segments[1].y_m - later.y_m, EPSILON)
        return
      end
    end
    error("未吸入体型道具")
  end)

  it("普通蛇正面触及四边时向右拐，余程与后续各拍全速沿墙推进", function()
    for _, face in ipairs({
      { x = 60, y = 0, angle = 0, turn = -90, end_x = 99.5, end_y = -0.5 },
      { x = 0, y = -60, angle = -90, turn = 180, end_x = -0.5, end_y = -99.5 },
      { x = -60, y = 0, angle = 180, turn = 90, end_x = -99.5, end_y = 0.5 },
      { x = 0, y = 60, angle = 90, turn = 0, end_x = 0.5, end_y = 99.5 },
    }) do
      local spawn = { x_m = face.x, y_m = face.y, heading_rad = math.rad(face.angle) }
      local sim = Core.Simulation.new({ rng = spawn_rng({ spawn }) })
      spawn_snake(sim, "acc-wall", 5)
      sim:step()
      sim:drain_events()
      Helpers.step_to(sim, 121) -- 120 拍行进 40 m，触边后余下 0.5 m。
      local snake = assert(sim:snapshot().snakes[1])
      assert.are.equal(0, snake.buffs.protection_ticks)
      assert.is_near(math.rad(face.turn), snake.heading_rad, EPSILON)
      assert.is_near(face.end_x, snake.x_m, EPSILON)
      assert.is_near(face.end_y, snake.y_m, EPSILON)
      assert.are.same({}, sim:drain_events())
    end
  end)

  it("沿墙蛇在保护期结束当拍仍参与双头相撞与蛇身击杀", function()
    for _, offset_m in ipairs({ 0, 1.5 }) do
      local spawns = {
        { account_id = "runner", x_m = 80, y_m = 0, heading_rad = 0 },
        { account_id = "other", x_m = 69.5, y_m = -10.5 + offset_m, heading_rad = 0 },
      }
      local sim = Core.Simulation.new({ rng = spawn_rng(spawns) })
      Helpers.submit_spawns(sim, spawns)
      Helpers.step_to(sim, 90)
      local runner = assert(Helpers.find_snake(sim:snapshot(), "runner"))
      assert.is_near(99.5, runner.x_m, EPSILON)
      assert.are.equal(1, runner.buffs.protection_ticks)
      sim:drain_events()
      sim:step()
      local deaths = events_of_type(sim:drain_events(), Protocol.EVENT_TYPES.DEATH)
      if offset_m == 0 then
        assert.are.equal(2, #deaths)
        assert.are.equal(Protocol.DEATH_CAUSES.HEAD_ON_HEAD, deaths[1].cause)
        assert.are.equal(Protocol.DEATH_CAUSES.HEAD_ON_HEAD, deaths[2].cause)
      else
        assert.are.equal(1, #deaths)
        assert.are.equal(Protocol.DEATH_CAUSES.SNAKE_BODY, deaths[1].cause)
        assert.are.equal(runner.entity_id, deaths[1].killer_id)
      end
    end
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

    free_revive(sim, "acc-attacker")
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

    -- 同拍阵亡双方倒计时相同，到期同拍自动免费复活。
    free_revive(sim, "acc-first")
    assert.is_not_nil(sim:snapshot("acc-second").local_player.entity_id)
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
    local function run_wall_x(size_level, cast_giantize)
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
        local snake = assert(sim:snapshot().snakes[1])
        if tick == SPAWN_PROTECTION_TICKS and cast_giantize then
          assert.is_near(98.5, snake.x_m, EPSILON)
          assert.is_true(snake.buffs.giantize_ticks > 0)
        end
      end
      assert.are.same({}, events_of_type(sim:drain_events(), Protocol.EVENT_TYPES.DEATH))
      return sim:snapshot().snakes[1].x_m
    end

    -- 内缘按基础、10 档体型与贴边后巨大化的有效半径内缩。
    assert.is_near(99.5, run_wall_x(0, false), EPSILON)
    assert.is_near(99.0, run_wall_x(10, false), EPSILON)
    assert.is_near(98.5, run_wall_x(10, true), EPSILON)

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

  it("头身接触计入被撞蛇身所属方的永久与拾取体型并遵循闭边界，且排除头头相交", function()
    local target_tick = 96
    local owner_start_x_m = 0.0
    local cases = {
      { label = "基础 1.00 m 闭边界命中", owner_size = 0, pickup_size = false, offset_y_m = 1.0, expect_hit = true, exact_eq = true },
      { label = "基础 1.01 m 略外安全穿过", owner_size = 0, pickup_size = false, offset_y_m = 1.01, expect_hit = false },
      { label = "被撞方 SIZE=5+1 拾取 1.30 m 闭边界命中", owner_size = 5, pickup_size = true, offset_y_m = 1.3, expect_hit = true, exact_eq = true },
      { label = "被撞方 SIZE=5+1 拾取 1.25 m 内侧命中", owner_size = 5, pickup_size = true, offset_y_m = 1.25, expect_hit = true },
      { label = "被撞方 SIZE=5+1 拾取 1.35 m 外侧安全穿过", owner_size = 5, pickup_size = true, offset_y_m = 1.35, expect_hit = false },
    }

    local function calibrate_owner_tail_x(owner_size, pickup_size)
      local float_values = { 0.0, owner_start_x_m, 0.0 }
      local int_values = { pickup_size and SIZE_PICKUP_ROLL or 1 }
      if pickup_size then
        float_values[#float_values + 1] = owner_start_x_m + 6 * 0.5
        float_values[#float_values + 1] = 0.0
      else
        float_values[#float_values + 1] = -80.0
        float_values[#float_values + 1] = -80.0
      end
      for _ = 2, 25 do
        float_values[#float_values + 1] = -80.0
        float_values[#float_values + 1] = -80.0
      end
      local ref_sim = Core.Simulation.new({ rng = build_exact_rng(float_values, int_values) })
      Helpers.submit_spawns(ref_sim, { { account_id = "acc-owner", color_index = 2 } }, {
        ["acc-owner"] = { SPEED = 5, SIZE = owner_size, SNAKE_BODY = 5 },
      })
      assert.are.equal(SPAWN_TICK, ref_sim:step())
      Helpers.step_to(ref_sim, target_tick)
      local ref_owner = Helpers.find_snake(ref_sim:snapshot(), "acc-owner")
      assert.is_not_nil(ref_owner)
      return ref_owner.segments[#ref_owner.segments].x_m
    end

    for _, case in ipairs(cases) do
      local tail_x_m = calibrate_owner_tail_x(case.owner_size, case.pickup_size)
      local attacker_start_x_m = tail_x_m - (target_tick - 1) * 1.0
      local float_values = { 0.0, owner_start_x_m, 0.0, 0.0, attacker_start_x_m, case.offset_y_m }
      local int_values = { case.pickup_size and SIZE_PICKUP_ROLL or 1 }
      if case.pickup_size then
        float_values[#float_values + 1] = owner_start_x_m + 6 * 0.5
        float_values[#float_values + 1] = 0.0
      else
        float_values[#float_values + 1] = -80.0
        float_values[#float_values + 1] = -80.0
      end
      for _ = 2, 30 do
        float_values[#float_values + 1] = -80.0
        float_values[#float_values + 1] = -80.0
      end

      local sim = Core.Simulation.new({ rng = build_exact_rng(float_values, int_values) })
      Helpers.submit_spawns(sim, {
        { account_id = "acc-owner", color_index = 2 },
        { account_id = "acc-attacker", color_index = 6 },
      }, {
        ["acc-owner"] = { SPEED = 5, SIZE = case.owner_size, SNAKE_BODY = 5 },
        ["acc-attacker"] = { SPEED = 20 },
      })
      assert.are.equal(SPAWN_TICK, sim:step())
      Helpers.step_to(sim, target_tick - 1)
      sim:drain_events()

      local before = sim:snapshot()
      local owner_before = Helpers.find_snake(before, "acc-owner")
      local attacker_before = Helpers.find_snake(before, "acc-attacker")
      assert.is_not_nil(owner_before, case.label)
      assert.is_not_nil(attacker_before, case.label)
      assert.are.equal(0, owner_before.buffs.protection_ticks, case.label)
      assert.are.equal(0, attacker_before.buffs.protection_ticks, case.label)
      local expected_tier = case.owner_size + (case.pickup_size and 1 or 0)
      assert.are.equal(expected_tier, owner_before.attributes.size_tier, case.label)
      local owner_id = owner_before.entity_id
      local attacker_id = attacker_before.entity_id
      local threshold_m = Config.SNAKE.BASE_COLLISION_RADIUS_M
        + Formulas.effectiveDiameterM(case.owner_size, case.pickup_size and 1 or 0, false) / 2

      assert.are.equal(target_tick, sim:step())
      local death_events = Helpers.events_of_type(sim:drain_events(), Protocol.EVENT_TYPES.DEATH)
      if case.expect_hit then
        local after = sim:snapshot()
        local owner_after = Helpers.find_snake(after, "acc-owner")
        local attacker_after = Helpers.find_snake(after, "acc-attacker")
        assert.is_not_nil(owner_after, case.label)
        assert.is_nil(attacker_after, case.label)
        assert.are.equal(1, #death_events, case.label)
        assert.are.equal(Protocol.DEATH_CAUSES.SNAKE_BODY, death_events[1].cause, case.label)
        assert.are.equal(attacker_id, death_events[1].entity_id, case.label)
        assert.are.equal(owner_id, death_events[1].killer_id, case.label)
        local hit_tail = owner_after.segments[#owner_after.segments]
        local seg_dist_m = Helpers.distance_between(death_events[1], hit_tail)
        local head_dist_m = Helpers.distance_between(death_events[1], owner_after)
        assert.is_true(head_dist_m > threshold_m + 1.0, case.label .. " 应排除双头相交")
        assert.is_near(case.offset_y_m, seg_dist_m, EPSILON, case.label)
        if case.exact_eq then
          local dx_m = hit_tail.x_m - death_events[1].x_m
          local dy_m = hit_tail.y_m - death_events[1].y_m
          assert.are.equal(threshold_m * threshold_m, dx_m * dx_m + dy_m * dy_m, case.label)
        end
      else
        assert.are.equal(0, #death_events, case.label)
        local overtook = false
        for tick = target_tick + 1, 130 do
          assert.are.equal(tick, sim:step())
          assert.are.equal(0, #Helpers.events_of_type(sim:drain_events(), Protocol.EVENT_TYPES.DEATH), case.label)
          local snap = sim:snapshot()
          local owner_now = Helpers.find_snake(snap, "acc-owner")
          local attacker_now = Helpers.find_snake(snap, "acc-attacker")
          if attacker_now.x_m > owner_now.x_m + 3.0 then
            overtook = true
            break
          end
        end
        assert.is_true(overtook, case.label .. " 攻击蛇应完整超车穿过且零死亡")
      end
    end
  end)

  it("双头缩放接触遵循精确等号闭边界与外侧负控，命中时仅触发 HEAD_ON_HEAD 并相互归因", function()
    local target_tick = 96
    local first_start_x_m = -47.5
    local cases = {
      {
        label = "SIZE=10 对基础 1.50 m 精确接触",
        first_size = 10,
        pickup_size = false,
        sep_x_m = 1.5,
        offset_y_m = 0.0,
        expect_hit = true,
        exact_eq = true,
      },
      {
        label = "SIZE=10 对基础 1.51 m 外侧安全交错",
        first_size = 10,
        pickup_size = false,
        sep_x_m = 0.0,
        offset_y_m = 1.51,
        expect_hit = false,
      },
      {
        label = "SIZE=5+1 拾取对基础 1.25 m 内侧接触",
        first_size = 5,
        pickup_size = true,
        sep_x_m = 0.0,
        offset_y_m = 1.25,
        expect_hit = true,
      },
      {
        label = "SIZE=5+1 拾取对基础 1.35 m 外侧安全交错",
        first_size = 5,
        pickup_size = true,
        sep_x_m = 0.0,
        offset_y_m = 1.35,
        expect_hit = false,
      },
    }

    for _, case in ipairs(cases) do
      local second_start_x_m = 47.5 + case.sep_x_m
      local float_values = { 0.0, first_start_x_m, 0.0, math.pi, second_start_x_m, case.offset_y_m }
      local int_values = { case.pickup_size and SIZE_PICKUP_ROLL or 1 }
      if case.pickup_size then
        float_values[#float_values + 1] = first_start_x_m + 6 * 0.5
        float_values[#float_values + 1] = 0.0
      else
        float_values[#float_values + 1] = -80.0
        float_values[#float_values + 1] = -80.0
      end
      for _ = 2, 30 do
        float_values[#float_values + 1] = -80.0
        float_values[#float_values + 1] = -80.0
      end

      local sim = Core.Simulation.new({ rng = build_exact_rng(float_values, int_values) })
      Helpers.submit_spawns(sim, {
        { account_id = "acc-first", color_index = 1 },
        { account_id = "acc-second", color_index = 2 },
      }, {
        ["acc-first"] = { SPEED = 5, SIZE = case.first_size },
        ["acc-second"] = { SPEED = 5 },
      })
      assert.are.equal(SPAWN_TICK, sim:step())
      Helpers.step_to(sim, target_tick - 1)
      sim:drain_events()

      local before = sim:snapshot()
      local first_before = Helpers.find_snake(before, "acc-first")
      local second_before = Helpers.find_snake(before, "acc-second")
      assert.is_not_nil(first_before, case.label)
      assert.is_not_nil(second_before, case.label)
      assert.are.equal(0, first_before.buffs.protection_ticks, case.label)
      assert.are.equal(0, second_before.buffs.protection_ticks, case.label)
      local expected_tier = case.first_size + (case.pickup_size and 1 or 0)
      assert.are.equal(expected_tier, first_before.attributes.size_tier, case.label)
      local first_id = first_before.entity_id
      local second_id = second_before.entity_id
      local threshold_m = Formulas.effectiveDiameterM(case.first_size, case.pickup_size and 1 or 0, false) / 2
        + Config.SNAKE.BASE_COLLISION_RADIUS_M

      assert.are.equal(target_tick, sim:step())
      local death_events = Helpers.events_of_type(sim:drain_events(), Protocol.EVENT_TYPES.DEATH)
      if case.expect_hit then
        assert.are.equal(0, #sim:snapshot().snakes, case.label)
        assert.are.equal(2, #death_events, case.label)
        local by_entity = {}
        for _, event in ipairs(death_events) do
          assert.are.equal(Protocol.DEATH_CAUSES.HEAD_ON_HEAD, event.cause, case.label)
          by_entity[event.entity_id] = event
        end
        assert.are.equal(second_id, by_entity[first_id].killer_id, case.label)
        assert.are.equal(first_id, by_entity[second_id].killer_id, case.label)
        if case.exact_eq then
          local dx_m = by_entity[first_id].x_m - by_entity[second_id].x_m
          local dy_m = by_entity[first_id].y_m - by_entity[second_id].y_m
          assert.are.equal(threshold_m * threshold_m, dx_m * dx_m + dy_m * dy_m, case.label)
        end
      else
        assert.are.equal(0, #death_events, case.label)
        local crossed = false
        for tick = target_tick + 1, 120 do
          assert.are.equal(tick, sim:step())
          assert.are.equal(0, #Helpers.events_of_type(sim:drain_events(), Protocol.EVENT_TYPES.DEATH), case.label)
          local snap = sim:snapshot()
          local first_now = Helpers.find_snake(snap, "acc-first")
          local second_now = Helpers.find_snake(snap, "acc-second")
          if first_now.x_m > second_now.x_m + 3.0 then
            crossed = true
            break
          end
        end
        assert.is_true(crossed, case.label .. " 双方应真实交错且零死亡")
      end
    end
  end)

  it("无保护时触及内缘当拍转向与距内缘 1 cm 直行，并覆盖正 X 与负 Y 轴体型缩放", function()
    local observe_tick = 95
    local travel_m = (observe_tick - 1) * 0.5
    local cases = {
      { label = "基础东墙 99.50 触边转向", axis = "+X", size = 0, target = 99.5, touching = true },
      { label = "基础东墙 99.49 内侧存活", axis = "+X", size = 0, target = 99.49, touching = false },
      { label = "SIZE=10 东墙 99.00 触边转向", axis = "+X", size = 10, target = 99.0, touching = true },
      { label = "SIZE=10 东墙 98.99 内侧存活", axis = "+X", size = 10, target = 98.99, touching = false },
      { label = "SIZE=10 南墙 -99.00 触边转向", axis = "-Y", size = 10, target = -99.0, touching = true },
      { label = "SIZE=10 南墙 -98.99 内侧存活", axis = "-Y", size = 10, target = -98.99, touching = false },
    }

    for _, case in ipairs(cases) do
      local heading_rad = case.axis == "+X" and 0.0 or (-math.pi / 2)
      local start_x_m = case.axis == "+X" and (case.target - travel_m) or 0.0
      local start_y_m = case.axis == "-Y" and (case.target + travel_m) or 0.0
      local float_values = { heading_rad, start_x_m, start_y_m }
      for _ = 1, 25 do
        float_values[#float_values + 1] = -80.0
        float_values[#float_values + 1] = 80.0
      end
      local sim = Core.Simulation.new({ rng = build_exact_rng(float_values, {}) })
      Helpers.submit_spawns(sim, { { account_id = "acc-wall", color_index = 1 } }, {
        ["acc-wall"] = { SPEED = 5, SIZE = case.size },
      })
      assert.are.equal(SPAWN_TICK, sim:step())
      Helpers.step_to(sim, observe_tick - 1)
      sim:drain_events()

      local prev_snake = Helpers.find_snake(sim:snapshot(), "acc-wall")
      assert.is_not_nil(prev_snake, case.label .. " 前一拍应存活")
      assert.are.equal(0, prev_snake.buffs.protection_ticks, case.label .. " 应处于无保护状态")

      assert.are.equal(observe_tick, sim:step())
      local death_events = Helpers.events_of_type(sim:drain_events(), Protocol.EVENT_TYPES.DEATH)
      local snake_at_observe = Helpers.find_snake(sim:snapshot(), "acc-wall")
      assert.are.same({}, death_events, case.label)
      assert.is_not_nil(snake_at_observe, case.label)
      local coord = case.axis == "+X" and snake_at_observe.x_m or snake_at_observe.y_m
      local turned = case.axis == "+X" and -math.pi / 2 or math.pi
      assert.is_near(case.target, coord, EPSILON, case.label)
      assert.is_near(case.touching and turned or heading_rad, snake_at_observe.heading_rad, EPSILON)
      sim:step()
      local next_snake = assert(sim:snapshot().snakes[1])
      assert.is_near(turned, next_snake.heading_rad, EPSILON)
      local tangent = case.axis == "+X" and next_snake.y_m or next_snake.x_m
      assert.is_near(case.touching and -0.5 or -0.49, tangent, EPSILON)
    end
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
    -- 1. 出生保护结束前后都沿墙全速推进。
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
    local unprotected = assert(wall_sim:snapshot().snakes[1])
    assert.are.equal(0, unprotected.buffs.protection_ticks)
    assert.is_near(-20.5, unprotected.y_m, EPSILON)
    assert.are.same({}, wall_sim:drain_events())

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

describe("R1碰撞：无敌蛇身穿透与多候选双头判定回归", function()
  local function with_dev_gm(fn)
    local prev = Kernel.DevConfig.GM_ENABLED
    Kernel.DevConfig.GM_ENABLED = true
    local ok, err = pcall(fn)
    Kernel.DevConfig.GM_ENABLED = prev
    if not ok then
      error(err, 2)
    end
  end

  local function immortal_on_message(seq, request_id)
    return Protocol.new_message(Protocol.MESSAGE_TYPES.GM_COMMAND, seq, {
      request_id = request_id,
      action = "immortal.on",
      value = 10,
    })
  end

  local function run_body_overlap_case(owner_invulnerable)
    local target_tick = 100
    local head_a = Helpers.spawn_for_position_at("acc-a", -0.6, 0.2, -math.pi / 2, target_tick)
    local head_b = Helpers.spawn_for_position_at("acc-b", -2.0, 0, math.pi, target_tick)
    local sim = Core.Simulation.new({
      rng = spawn_rng({ head_a, head_b }),
      npc_enabled = false,
    })
    spawn_snake(sim, "acc-a", 1)
    spawn_snake(sim, "acc-b", 2)
    assert.are.equal(SPAWN_TICK, sim:step())
    sim:drain_events()

    local last_tick = owner_invulnerable and 105 or target_tick
    for tick = SPAWN_TICK + 1, last_tick do
      if owner_invulnerable and tick == 92 then
        assert.is_true(sim:submit_gm(
          "acc-b",
          immortal_on_message(90, "gm-body-b"),
          tick
        ))
      end
      assert.are.equal(tick, sim:step())
      local events = sim:drain_events()
      local deaths = events_of_type(events, Protocol.EVENT_TYPES.DEATH)
      if owner_invulnerable then
        assert.are.equal(0, #deaths, "无敌方蛇身不得撞死普通蛇头，tick=" .. tostring(tick))
        assert.are.equal(2, #sim:snapshot().snakes)
      elseif #deaths > 0 then
        local snap = sim:snapshot()
        local b_snake = Helpers.find_snake(snap, "acc-b")
        assert.is_not_nil(b_snake, "击杀方 B 应存活")
        assert.is_nil(Helpers.find_snake(snap, "acc-a"), "普通蛇头 A 撞非无敌蛇身应死亡")
        assert.are.equal(Protocol.DEATH_CAUSES.SNAKE_BODY, deaths[1].cause)
        assert.are.equal(b_snake.entity_id, deaths[1].killer_id)
        assert.are.equal(1, #events_of_type(events, Protocol.EVENT_TYPES.KILL))
        local deltas = events_of_type(events, Protocol.EVENT_TYPES.LEADERBOARD_DELTA)
        assert.are.equal(1, #deltas)
        assert.are.equal(Protocol.LEADERBOARD_BOARDS.KILLS, deltas[1].board)
        assert.are.equal("acc-b", deltas[1].account_id)
        assert.is_not_nil(sim:snapshot("acc-a").local_player.revive)
        assert.is_nil(sim:snapshot("acc-b").local_player.revive)
        return
      end
    end
    assert.is_true(owner_invulnerable, "非无敌对照组中 A 应撞到 B 蛇身死亡")
  end

  local HEAD_CLUSTER_TICK = 95
  local DOUBLE_CONTACT_SPECS = {
    ["acc-a"] = { 0, 0, 0 },
    ["acc-b"] = { 0.3, 0.8, -math.pi / 2 },
    ["acc-c"] = { -0.1, -0.8, math.pi / 2 },
  }
  local TIED_CONTACT_SPECS = {
    ["acc-a"] = { 0, 0, 0 },
    ["acc-b"] = { 0.5, 0.8, -math.pi / 2 },
    ["acc-c"] = { 0.5, -0.8, math.pi / 2 },
  }

  local function run_head_cluster(specs, order, immortal_account)
    local spawns = {}
    for index, account_id in ipairs(order) do
      local spec = specs[account_id]
      spawns[index] = Helpers.spawn_for_position_at(account_id, spec[1], spec[2], spec[3], HEAD_CLUSTER_TICK)
    end
    local sim = Core.Simulation.new({
      rng = spawn_rng(spawns),
      npc_enabled = false,
    })
    for index, account_id in ipairs(order) do
      spawn_snake(sim, account_id, index)
    end
    assert.are.equal(SPAWN_TICK, sim:step())
    local account_of = {}
    local entity_of = {}
    for _, snake in ipairs(sim:snapshot().snakes) do
      account_of[snake.entity_id] = snake.account_id
      entity_of[snake.account_id] = snake.entity_id
    end
    sim:drain_events()

    for tick = SPAWN_TICK + 1, HEAD_CLUSTER_TICK - 1 do
      if immortal_account ~= nil and tick == 92 then
        assert.is_true(sim:submit_gm(
          immortal_account,
          immortal_on_message(91, "gm-cluster-" .. immortal_account),
          tick
        ))
      end
      assert.are.equal(tick, sim:step())
      local early = events_of_type(sim:drain_events(), Protocol.EVENT_TYPES.DEATH)
      assert.are.equal(0, #early, "提前碰撞 tick=" .. tostring(tick))
    end
    assert.are.equal(HEAD_CLUSTER_TICK, sim:step())
    return sim, sim:drain_events(), account_of, entity_of
  end

  local function settlement_of(events, account_of)
    local killer_by_victim = {}
    local death_positions = {}
    local deaths = events_of_type(events, Protocol.EVENT_TYPES.DEATH)
    for _, death in ipairs(deaths) do
      local victim = account_of[death.entity_id]
      assert.is_nil(killer_by_victim[victim], "每个死者只允许一次 DEATH")
      assert.are.equal(Protocol.DEATH_CAUSES.HEAD_ON_HEAD, death.cause)
      killer_by_victim[victim] = account_of[death.killer_id]
      death_positions[victim] = death
    end
    local kills = events_of_type(events, Protocol.EVENT_TYPES.KILL)
    assert.are.equal(#deaths, #kills)
    for _, kill in ipairs(kills) do
      assert.are.equal(Protocol.DEATH_CAUSES.HEAD_ON_HEAD, kill.cause)
      assert.are.equal(killer_by_victim[account_of[kill.victim_id]], account_of[kill.killer_id])
    end
    local delta_by_account = {}
    local delta_total = 0
    for _, delta in ipairs(events_of_type(events, Protocol.EVENT_TYPES.LEADERBOARD_DELTA)) do
      assert.are.equal(Protocol.LEADERBOARD_BOARDS.KILLS, delta.board)
      delta_by_account[delta.account_id] = (delta_by_account[delta.account_id] or 0) + delta.delta
      delta_total = delta_total + delta.delta
    end
    assert.are.equal(#deaths, delta_total)
    return killer_by_victim, delta_by_account, death_positions
  end

  local function assert_no_repeat_settlement(sim)
    assert.are.equal(HEAD_CLUSTER_TICK + 1, sim:step())
    local repeated = sim:drain_events()
    assert.are.equal(0, #events_of_type(repeated, Protocol.EVENT_TYPES.DEATH))
    assert.are.equal(0, #events_of_type(repeated, Protocol.EVENT_TYPES.KILL))
    assert.are.equal(0, #events_of_type(repeated, Protocol.EVENT_TYPES.LEADERBOARD_DELTA))
  end

  local function run_three_snake_case(immortal_account)
    local sim, events, account_of = run_head_cluster(
      DOUBLE_CONTACT_SPECS,
      { "acc-a", "acc-b", "acc-c" },
      immortal_account
    )
    local snap = sim:snapshot()
    local killer_by_victim, delta_by_account = settlement_of(events, account_of)
    if immortal_account == "acc-b" then
      assert.is_not_nil(Helpers.find_snake(snap, "acc-b"), "无敌 B 应存活")
      assert.are.same({ ["acc-a"] = "acc-c", ["acc-c"] = "acc-a" }, killer_by_victim)
      assert.are.same({ ["acc-a"] = 1, ["acc-c"] = 1 }, delta_by_account)
    elseif immortal_account == "acc-c" then
      assert.is_not_nil(Helpers.find_snake(snap, "acc-c"), "无敌 C 虽距 A 最近也不得成为击杀来源")
      assert.are.same({ ["acc-a"] = "acc-b", ["acc-b"] = "acc-a" }, killer_by_victim)
      assert.are.same({ ["acc-a"] = 1, ["acc-b"] = 1 }, delta_by_account)
    else
      assert.are.same({}, snap.snakes, "所有实际互撞的非无敌蛇头均应死亡")
      assert.are.same({ ["acc-a"] = "acc-c", ["acc-b"] = "acc-a", ["acc-c"] = "acc-a" }, killer_by_victim)
      assert.are.same({ ["acc-a"] = 2, ["acc-c"] = 1 }, delta_by_account)
    end
    local expected_deaths = immortal_account == nil and 3 or 2
    local waiting_count = 0
    for _, account_id in ipairs({ "acc-a", "acc-b", "acc-c" }) do
      if sim:snapshot(account_id).local_player.revive ~= nil then
        waiting_count = waiting_count + 1
      end
    end
    assert.are.equal(expected_deaths, waiting_count)
    assert_no_repeat_settlement(sim)
  end

  it("R1碰撞：蛇头撞无敌方蛇身安全穿过且零击杀，非无敌对照正常归属击杀", function()
    run_body_overlap_case(false)
    with_dev_gm(function()
      run_body_overlap_case(true)
    end)
  end)

  it("R1碰撞：候选中的无敌蛇不阻断普通蛇与后续候选的双头互杀", function()
    run_three_snake_case(nil)
    with_dev_gm(function()
      run_three_snake_case("acc-b")
      run_three_snake_case("acc-c")
    end)
  end)

  it("三头同拍双接触：交换入房顺序后死亡集合、击杀归属与榜单增量完全一致", function()
    local orders = {
      { "acc-a", "acc-b", "acc-c" },
      { "acc-c", "acc-b", "acc-a" },
      { "acc-b", "acc-a", "acc-c" },
      { "acc-c", "acc-a", "acc-b" },
    }
    for _, order in ipairs(orders) do
      local label = table.concat(order, ",")
      local sim, events, account_of = run_head_cluster(DOUBLE_CONTACT_SPECS, order, nil)
      local killer_by_victim, delta_by_account = settlement_of(events, account_of)
      assert.are.same({}, sim:snapshot().snakes, label)
      assert.are.same({ ["acc-a"] = "acc-c", ["acc-b"] = "acc-a", ["acc-c"] = "acc-a" }, killer_by_victim, label)
      assert.are.same({ ["acc-a"] = 2, ["acc-c"] = 1 }, delta_by_account, label)
      assert.are.equal(3, #events_of_type(events, Protocol.EVENT_TYPES.DROP), label)
      assert_no_repeat_settlement(sim)
    end
  end)

  it("多来源致死平距时击杀归属较低实体 ID 的敌方蛇头，且死亡与击杀守恒", function()
    for _, order in ipairs({ { "acc-a", "acc-b", "acc-c" }, { "acc-a", "acc-c", "acc-b" } }) do
      local label = table.concat(order, ",")
      local sim, events, account_of, entity_of = run_head_cluster(TIED_CONTACT_SPECS, order, nil)
      local killer_by_victim, delta_by_account, positions = settlement_of(events, account_of)
      local head_a = positions["acc-a"]
      local head_b = positions["acc-b"]
      local head_c = positions["acc-c"]
      assert.is_not_nil(head_b, label)
      assert.is_not_nil(head_c, label)
      local ab_sq = (head_a.x_m - head_b.x_m) ^ 2 + (head_a.y_m - head_b.y_m) ^ 2
      local ac_sq = (head_a.x_m - head_c.x_m) ^ 2 + (head_a.y_m - head_c.y_m) ^ 2
      assert.is_true(math.abs(ab_sq - ac_sq) < 1e-12, "平距浮点噪声前置条件 " .. label)
      local lower_id_account = entity_of["acc-b"] < entity_of["acc-c"] and "acc-b" or "acc-c"
      assert.are.equal(order[2], lower_id_account, label)
      assert.are.same({
        ["acc-a"] = lower_id_account,
        ["acc-b"] = "acc-a",
        ["acc-c"] = "acc-a",
      }, killer_by_victim, label)
      assert.are.same({ ["acc-a"] = 2, [lower_id_account] = 1 }, delta_by_account, label)
      assert_no_repeat_settlement(sim)
    end
  end)

  it("多来源距离仅差 1e-10 时不算平距，严格更近者压过更低实体 ID", function()
    local near_tie_specs = {
      ["acc-a"] = { 0, 0, 0 },
      ["acc-b"] = { 0.5, 0.8, -math.pi / 2 },
      ["acc-c"] = { 0.5, -(0.8 + 1e-10), math.pi / 2 },
    }
    local sim, events, account_of, entity_of = run_head_cluster(
      near_tie_specs,
      { "acc-c", "acc-a", "acc-b" },
      nil
    )
    local killer_by_victim, delta_by_account, positions = settlement_of(events, account_of)
    local head_a = positions["acc-a"]
    local ab_sq = (head_a.x_m - positions["acc-b"].x_m) ^ 2 + (head_a.y_m - positions["acc-b"].y_m) ^ 2
    local ac_sq = (head_a.x_m - positions["acc-c"].x_m) ^ 2 + (head_a.y_m - positions["acc-c"].y_m) ^ 2
    assert.is_true(ac_sq - ab_sq > 1e-12, "B 与 C 的距离差必须超出浮点噪声带")
    assert.is_true(entity_of["acc-c"] < entity_of["acc-b"], "C 必须持有更低实体 ID")
    assert.are.same({
      ["acc-a"] = "acc-b",
      ["acc-b"] = "acc-a",
      ["acc-c"] = "acc-a",
    }, killer_by_victim)
    assert.are.same({ ["acc-a"] = 2, ["acc-b"] = 1 }, delta_by_account)
    assert_no_repeat_settlement(sim)
  end)

  it("链式近容差归属锚定最小距离且不随槽位顺序改变", function()
    local target_tick = 110
    local angle = math.rad(72)
    local radius = 0.91
    local step_m = Formulas.effectiveSpeedMps(0, 0, false, false, false) / Config.TICK_RATE
    local function radial(r, rad, spawn_tick)
      local heading = rad > 0 and rad - math.pi or rad + math.pi
      return { r * math.cos(rad), r * math.sin(rad), heading, spawn_tick or 1 }
    end
    local specs = {
      ["acc-a"] = { 0, 0, 0, 1 },
      ["acc-b"] = radial(radius, 0, 2),
      ["acc-c"] = radial(radius + 4e-13, angle),
      ["acc-d"] = radial(radius + 8e-13, -angle),
      ["acc-x"] = { 35, 35, 0, 1 },
    }
    local function run(leave_before)
      local values = {}
      local function reserve(account)
        local spec = specs[account]
        local moved = (target_tick - spec[4]) * step_m
        values[#values + 1] = spec[3]
        values[#values + 1] = spec[1] - math.cos(spec[3]) * moved
        values[#values + 1] = spec[2] - math.sin(spec[3]) * moved
      end
      local join_order = { "acc-x", "acc-d", "acc-c", "acc-a" }
      for _, account in ipairs(join_order) do
        reserve(account)
      end
      reserve("acc-b")
      local index = 0
      local rng = {
        range_float = function(_, min_value, max_value)
          index = index + 1
          local value = values[index] or min_value
          assert(value >= min_value and value <= max_value)
          return value
        end,
        range_int = function(_, min_value)
          return min_value
        end,
      }
      local sim = Core.Simulation.new({ rng = rng, npc_enabled = false })
      for i, account in ipairs(join_order) do
        spawn_snake(sim, account, i)
      end
      assert.are.equal(SPAWN_TICK, sim:step())
      sim:drain_events()
      if leave_before then
        assert.is_true(sim:leave("acc-x"))
      end
      spawn_snake(sim, "acc-b", 5, SPAWN_TICK + 1)
      assert.are.equal(SPAWN_TICK + 1, sim:step())
      sim:drain_events()
      if not leave_before then
        assert.is_true(sim:leave("acc-x"))
      end
      for tick = SPAWN_TICK + 2, target_tick - 1 do
        assert.are.equal(tick, sim:step())
        assert.are.equal(0, #events_of_type(sim:drain_events(), Protocol.EVENT_TYPES.DEATH))
      end
      local entity_of, account_of = {}, {}
      for _, snake in ipairs(sim:snapshot().snakes) do
        account_of[snake.entity_id] = snake.account_id
        entity_of[snake.account_id] = snake.entity_id
      end
      assert.is_true(entity_of["acc-d"] < entity_of["acc-c"] and entity_of["acc-c"] < entity_of["acc-b"])
      assert.are.equal(target_tick, sim:step())
      local killer_by_victim, _, after = settlement_of(sim:drain_events(), account_of)
      assert.are.equal(target_tick + 1, sim:step())
      assert.are.equal(0, #events_of_type(sim:drain_events(), Protocol.EVENT_TYPES.DEATH))
      return killer_by_victim, entity_of, after
    end
    local first, ids_first, pos_first = run(false)
    local second, ids_second, pos_second = run(true)
    assert.are.same(ids_first, ids_second)
    assert.are.same(first, second)
    for _, account in ipairs({ "acc-a", "acc-b", "acc-c", "acc-d" }) do
      assert.are.equal(pos_first[account].x_m, pos_second[account].x_m)
      assert.are.equal(pos_first[account].y_m, pos_second[account].y_m)
    end
    local function dist_sq(other)
      local dx = pos_first["acc-a"].x_m - pos_first[other].x_m
      local dy = pos_first["acc-a"].y_m - pos_first[other].y_m
      return dx * dx + dy * dy
    end
    local ab_sq, ac_sq, ad_sq = dist_sq("acc-b"), dist_sq("acc-c"), dist_sq("acc-d")
    assert.is_true(ac_sq > ab_sq and ad_sq > ac_sq)
    assert.is_true(ac_sq - ab_sq < 1e-12 and ad_sq - ac_sq < 1e-12 and ad_sq - ab_sq > 1e-12)
    assert.are.same({
      ["acc-a"] = "acc-c",
      ["acc-b"] = "acc-a",
      ["acc-c"] = "acc-a",
      ["acc-d"] = "acc-a",
    }, first)
  end)
end)
