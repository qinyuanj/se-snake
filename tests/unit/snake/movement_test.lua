local Core = require("tests.support.player_core")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local FakeHost = require("tests.support.fake_host")
local ClientApp = require("client.gate.api")
local ServerApp = require("server.gate.api")

local Config = Kernel.Config
local Formulas = Kernel.Formulas
local FIXED_SEED = 20261220
local EPSILON = 1e-9
local TWO_PI = math.pi * 2

local function normalize_angle(rad)
  local normalized = rad % TWO_PI
  if normalized > math.pi then
    normalized = normalized - TWO_PI
  end
  return normalized
end

local function direction_message(seq, direction_x, direction_y)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.DIRECTION_INPUT, seq, {
    direction_x = direction_x,
    direction_y = direction_y,
  })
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

local function spawn_snake(sim, account_id, color_index)
  assert.are.equal(true, sim:submit(account_id, enter_message(1, account_id .. ":enter"), 1))
  assert.are.equal(true, sim:submit(
    account_id,
    select_color_message(2, account_id .. ":color", color_index or 5),
    1
  ))
  assert.are.equal(1, sim:step())
  sim:drain_events()
  return sim:snapshot().snakes[1]
end

local function forward_point(x_m, y_m, heading_rad, distance_m)
  return x_m + math.cos(heading_rad) * distance_m,
    y_m + math.sin(heading_rad) * distance_m
end

local function point_along_history(path, distance_m)
  local remaining_m = distance_m
  for index = #path, 2, -1 do
    local to_point = path[index]
    local from_point = path[index - 1]
    local dx = from_point.x_m - to_point.x_m
    local dy = from_point.y_m - to_point.y_m
    local segment_length_m = math.sqrt(dx * dx + dy * dy)
    if remaining_m <= segment_length_m then
      local ratio = remaining_m / segment_length_m
      return to_point.x_m + dx * ratio, to_point.y_m + dy * ratio
    end
    remaining_m = remaining_m - segment_length_m
  end
  local oldest = path[1]
  return oldest.x_m, oldest.y_m
end

describe("蛇体移动与操控：公开快照行为", function()
  it("出生所在 tick 停留在出生点，此后无输入时按有效速度与固定步长直行且蛇身保持间距", function()
    local sim = Core.Simulation.new({ seed = FIXED_SEED })
    local born = spawn_snake(sim, "acc-1")

    local speed_mps = Formulas.effectiveSpeedMps(0, 0, false, false, false)
    local step_m = speed_mps / Config.TICK_RATE
    local spacing_m = Formulas.effectiveFollowSpacingM(0, 0, false)

    local x_m = born.x_m
    local y_m = born.y_m
    local heading_rad = born.heading_rad
    for _ = 1, 5 do
      sim:step()
      local snake = sim:snapshot().snakes[1]
      x_m, y_m = forward_point(x_m, y_m, heading_rad, step_m)
      assert.is_near(x_m, snake.x_m, EPSILON)
      assert.is_near(y_m, snake.y_m, EPSILON)
      assert.are.equal(heading_rad, snake.heading_rad)
      assert.are.equal(Formulas.segmentsFromScore(snake.score), #snake.segments)
      local segment_x_m, segment_y_m = forward_point(x_m, y_m, heading_rad, -spacing_m)
      assert.is_near(segment_x_m, snake.segments[1].x_m, EPSILON)
      assert.is_near(segment_y_m, snake.segments[1].y_m, EPSILON)
    end
  end)

  it("方向输入由服务端在 tick 内生效：每 tick 至多转 360°/s 并对准后沿目标方向直行", function()
    local sim = Core.Simulation.new({ seed = FIXED_SEED })
    local born = spawn_snake(sim, "acc-1")
    local before = sim:snapshot().snakes[1]

    local target_heading_rad = normalize_angle(born.heading_rad + math.pi / 2)
    assert.are.equal(true, sim:submit(
      "acc-1",
      direction_message(3, math.cos(target_heading_rad), math.sin(target_heading_rad)),
      2
    ))

    local unstepped = sim:snapshot().snakes[1]
    assert.are.equal(before.x_m, unstepped.x_m)
    assert.are.equal(before.heading_rad, unstepped.heading_rad)

    local max_turn_rad = math.rad(Config.MOVEMENT.TURN_RATE_DEG_PER_S) / Config.TICK_RATE
    local step_m = Formulas.effectiveSpeedMps(0, 0, false, false, false) / Config.TICK_RATE
    local previous = before
    local turned_fully = false
    for tick = 2, 14 do
      assert.are.equal(tick, sim:step())
      local current = sim:snapshot().snakes[1]
      local remaining_before = normalize_angle(target_heading_rad - previous.heading_rad)
      local expected_delta = remaining_before
      if remaining_before > max_turn_rad then
        expected_delta = max_turn_rad
      elseif remaining_before < -max_turn_rad then
        expected_delta = -max_turn_rad
      end
      local actual_delta = normalize_angle(current.heading_rad - previous.heading_rad)
      assert.is_near(expected_delta, actual_delta, EPSILON)
      assert.is_true(math.abs(actual_delta) <= max_turn_rad + EPSILON)

      assert.is_near(previous.x_m + math.cos(current.heading_rad) * step_m, current.x_m, EPSILON)
      assert.is_near(previous.y_m + math.sin(current.heading_rad) * step_m, current.y_m, EPSILON)

      if math.abs(normalize_angle(target_heading_rad - current.heading_rad)) <= EPSILON then
        turned_fully = true
      end
      if tick > 9 then
        assert.is_true(turned_fully)
        assert.is_near(target_heading_rad, current.heading_rad, EPSILON)
      end
      previous = current
    end
    assert.is_true(turned_fully)
  end)

  it("松开摇杆后保持当前朝向直行且不再继续转向", function()
    local sim = Core.Simulation.new({ seed = FIXED_SEED })
    local born = spawn_snake(sim, "acc-1")
    local target_heading_rad = normalize_angle(born.heading_rad + math.pi / 2)
    assert.are.equal(true, sim:submit(
      "acc-1",
      direction_message(3, math.cos(target_heading_rad), math.sin(target_heading_rad)),
      2
    ))
    for tick = 2, 4 do
      assert.are.equal(tick, sim:step())
    end
    local partial = sim:snapshot().snakes[1]
    assert.is_true(math.abs(normalize_angle(target_heading_rad - partial.heading_rad)) > EPSILON)

    local step_m = Formulas.effectiveSpeedMps(0, 0, false, false, false) / Config.TICK_RATE
    assert.are.equal(true, sim:submit("acc-1", direction_message(4, 0, 0), 5))
    assert.are.equal(5, sim:step())
    local released = sim:snapshot().snakes[1]
    assert.are.equal(partial.heading_rad, released.heading_rad)
    assert.is_near(partial.x_m + math.cos(released.heading_rad) * step_m, released.x_m, EPSILON)
    assert.is_near(partial.y_m + math.sin(released.heading_rad) * step_m, released.y_m, EPSILON)

    for _ = 1, 5 do
      local previous = released
      sim:step()
      released = sim:snapshot().snakes[1]
      assert.are.equal(previous.heading_rad, released.heading_rad)
      assert.is_near(previous.x_m + math.cos(previous.heading_rad) * step_m, released.x_m, EPSILON)
      assert.is_near(previous.y_m + math.sin(previous.heading_rad) * step_m, released.y_m, EPSILON)
    end
  end)

  it("同一 tick 内短促推杆后松手仍执行一次转向再保持新朝向", function()
    local sim = Core.Simulation.new({ seed = FIXED_SEED })
    local born = spawn_snake(sim, "acc-1")
    local initial_heading = born.heading_rad
    local target_heading = normalize_angle(initial_heading + math.pi / 2)
    local target_x = math.cos(target_heading)
    local target_y = math.sin(target_heading)

    assert.are.equal(true, sim:submit("acc-1", direction_message(3, target_x, target_y), 2))
    assert.are.equal(true, sim:submit("acc-1", direction_message(4, 0, 0), 2))

    local max_turn_rad = math.rad(Config.MOVEMENT.TURN_RATE_DEG_PER_S) / Config.TICK_RATE
    assert.are.equal(2, sim:step())
    local after_flick = sim:snapshot().snakes[1]
    assert.is_near(
      max_turn_rad,
      normalize_angle(after_flick.heading_rad - initial_heading),
      EPSILON,
      "同 tick 松手不得抵消本拍已到达的方向输入"
    )

    for _ = 1, 4 do
      local previous_heading = after_flick.heading_rad
      sim:step()
      after_flick = sim:snapshot().snakes[1]
      assert.is_near(0, normalize_angle(after_flick.heading_rad - previous_heading), EPSILON)
    end
  end)

  it("同 tick 方向突发只保留最终方向且不饿死中间夹带的其他指令", function()
    local sim = Core.Simulation.new({ seed = FIXED_SEED })
    spawn_snake(sim, "acc-1")
    local mid_revive = assert(Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 4, {
      request_id = "burst-mid-revive",
      mode = "free",
    }))
    local diagonal = math.sqrt(0.5)

    assert.is_true(sim:submit("acc-1", direction_message(3, diagonal, diagonal), 2))
    assert.is_true(sim:submit("acc-1", mid_revive, 2))
    assert.is_true(sim:submit("acc-1", direction_message(5, 0, 1), 2))
    assert.is_true(sim:submit("acc-1", direction_message(6, -1, 0), 2))

    assert.are.equal(2, sim:step())
    local results = sim:drain_command_results()
    assert.are.equal(1, #results)
    assert.are.equal("burst-mid-revive", results[1].request_id)

    for _ = 1, 30 do
      sim:step()
    end
    local after = sim:snapshot().snakes[1]
    assert.is_near(math.pi, normalize_angle(after.heading_rad), EPSILON)
  end)

  it("同 tick 连续拨杆后松手按最终拨杆方向转一次再直行", function()
    local sim = Core.Simulation.new({ seed = FIXED_SEED })
    local born = spawn_snake(sim, "acc-1")
    local diagonal = math.sqrt(0.5)
    local target_heading = math.pi

    assert.is_true(sim:submit("acc-1", direction_message(3, diagonal, diagonal), 2))
    assert.is_true(sim:submit("acc-1", direction_message(4, 0, 1), 2))
    assert.is_true(sim:submit("acc-1", direction_message(5, -1, 0), 2))
    assert.is_true(sim:submit("acc-1", direction_message(6, 0, 0), 2))

    local max_turn_rad = math.rad(Config.MOVEMENT.TURN_RATE_DEG_PER_S) / Config.TICK_RATE
    local turn_delta = normalize_angle(target_heading - born.heading_rad)
    local expected_first_turn = math.max(-max_turn_rad, math.min(max_turn_rad, turn_delta))
    assert.are.equal(2, sim:step())
    local after_burst = sim:snapshot().snakes[1]
    assert.is_near(expected_first_turn, normalize_angle(after_burst.heading_rad - born.heading_rad), EPSILON)

    for _ = 1, 5 do
      local previous_heading = after_burst.heading_rad
      sim:step()
      after_burst = sim:snapshot().snakes[1]
      assert.is_near(0, normalize_angle(after_burst.heading_rad - previous_heading), EPSILON)
    end
  end)

  it("同 tick 推杆松手后再次推杆取消松手并持续转向新方向", function()
    local sim = Core.Simulation.new({ seed = FIXED_SEED })
    local born = spawn_snake(sim, "acc-1")
    local target_heading = normalize_angle(born.heading_rad + math.pi / 2)

    assert.is_true(sim:submit("acc-1", direction_message(3, 0, -1), 2))
    assert.is_true(sim:submit("acc-1", direction_message(4, 0, 0), 2))
    assert.is_true(sim:submit(
      "acc-1",
      direction_message(5, math.cos(target_heading), math.sin(target_heading)),
      2
    ))

    for _ = 1, 15 do
      sim:step()
    end
    local after = sim:snapshot().snakes[1]
    assert.is_near(0, normalize_angle(after.heading_rad - target_heading), EPSILON)
  end)

  it("蛇身节沿蛇头历史路径按当前间距跟随而不抄近路", function()
    local sim = Core.Simulation.new({ seed = FIXED_SEED })
    local born = spawn_snake(sim, "acc-1")
    local spacing_m = Formulas.effectiveFollowSpacingM(0, 0, false)
    local history = { { x_m = born.x_m, y_m = born.y_m } }

    for _ = 1, 6 do
      sim:step()
      local snake = sim:snapshot().snakes[1]
      history[#history + 1] = { x_m = snake.x_m, y_m = snake.y_m }
    end

    local target_heading_rad = normalize_angle(born.heading_rad + math.pi / 2)
    assert.are.equal(true, sim:submit(
      "acc-1",
      direction_message(3, math.cos(target_heading_rad), math.sin(target_heading_rad)),
      8
    ))
    for tick = 8, 20 do
      assert.are.equal(tick, sim:step())
      local snake = sim:snapshot().snakes[1]
      history[#history + 1] = { x_m = snake.x_m, y_m = snake.y_m }
      local expected_x_m, expected_y_m = point_along_history(history, spacing_m)
      assert.is_near(expected_x_m, snake.segments[1].x_m, EPSILON)
      assert.is_near(expected_y_m, snake.segments[1].y_m, EPSILON)
      local straight_x_m, straight_y_m = forward_point(
        snake.x_m,
        snake.y_m,
        snake.heading_rad,
        -spacing_m
      )
      if tick >= 12 and tick <= 15 then
        assert.is_true(
          math.abs(straight_x_m - snake.segments[1].x_m) > 1e-3
            or math.abs(straight_y_m - snake.segments[1].y_m) > 1e-3
        )
      end
    end

    assert.are.equal(true, sim:submit("acc-1", direction_message(4, 0, 0), 21))
    for tick = 21, 26 do
      assert.are.equal(tick, sim:step())
      local snake = sim:snapshot().snakes[1]
      history[#history + 1] = { x_m = snake.x_m, y_m = snake.y_m }
      local expected_x_m, expected_y_m = point_along_history(history, spacing_m)
      assert.is_near(expected_x_m, snake.segments[1].x_m, EPSILON)
      assert.is_near(expected_y_m, snake.segments[1].y_m, EPSILON)
    end
  end)

  it("长时间直行经路径循环缓冲后仍保持固定步长与蛇身间距", function()
    local sim = Core.Simulation.new({ seed = FIXED_SEED })
    local born = spawn_snake(sim, "acc-1")
    local step_m = Formulas.effectiveSpeedMps(0, 0, false, false, false) / Config.TICK_RATE
    local spacing_m = Formulas.effectiveFollowSpacingM(0, 0, false)
    local x_m = born.x_m
    local y_m = born.y_m
    for tick = 2, 121 do
      assert.are.equal(tick, sim:step())
      local snake = sim:snapshot().snakes[1]
      x_m, y_m = forward_point(x_m, y_m, born.heading_rad, step_m)
      assert.is_near(x_m, snake.x_m, 1e-6)
      assert.is_near(y_m, snake.y_m, 1e-6)
      assert.are.equal(born.heading_rad, snake.heading_rad)
      local segment_x_m, segment_y_m = forward_point(
        snake.x_m,
        snake.y_m,
        born.heading_rad,
        -spacing_m
      )
      assert.is_near(segment_x_m, snake.segments[1].x_m, 1e-6)
      assert.is_near(segment_y_m, snake.segments[1].y_m, 1e-6)
    end
  end)

  it("等待选色期间的方向输入被安全忽略，出生后保持出生朝向移动", function()
    local sim = Core.Simulation.new({ seed = FIXED_SEED })
    assert.are.equal(true, sim:submit("acc-1", enter_message(1, "wait-enter"), 1))
    assert.are.equal(true, sim:submit("acc-1", direction_message(2, 1, 0), 1))
    assert.are.equal(1, sim:step())
    assert.are.equal(0, #sim:snapshot().snakes)

    assert.are.equal(true, sim:submit("acc-1", select_color_message(3, "wait-color", 4), 2))
    assert.are.equal(2, sim:step())
    local born = sim:snapshot().snakes[1]
    assert.are.equal(1, #sim:snapshot().snakes)
    assert.are.equal(4, born.color_index)

    local step_m = Formulas.effectiveSpeedMps(0, 0, false, false, false) / Config.TICK_RATE
    assert.are.equal(3, sim:step())
    local moving = sim:snapshot().snakes[1]
    assert.are.equal(born.heading_rad, moving.heading_rad)
    assert.is_near(born.x_m + math.cos(born.heading_rad) * step_m, moving.x_m, EPSILON)
    assert.is_near(born.y_m + math.sin(born.heading_rad) * step_m, moving.y_m, EPSILON)
  end)

  it("多蛇各自按本账号方向输入独立转向，同种子固定 tick 可复现且快照可经协议往返", function()
    local function run(seed)
      local sim = Core.Simulation.new({ seed = seed })
      assert.are.equal(true, sim:submit("acc-1", enter_message(1, "acc-1:enter"), 1))
      assert.are.equal(true, sim:submit("acc-1", select_color_message(2, "acc-1:color", 3), 1))
      assert.are.equal(true, sim:submit("acc-2", enter_message(1, "acc-2:enter"), 1))
      assert.are.equal(true, sim:submit("acc-2", select_color_message(2, "acc-2:color", 9), 1))
      assert.are.equal(1, sim:step())
      sim:drain_events()
      local initial = sim:snapshot()
      assert.are.equal(2, #initial.snakes)

      local first = initial.snakes[1]
      local second = initial.snakes[2]
      local first_target = normalize_angle(first.heading_rad + math.pi / 2)
      local second_target = normalize_angle(second.heading_rad - math.pi / 2)
      assert.are.equal(true, sim:submit(
        "acc-1",
        direction_message(3, math.cos(first_target), math.sin(first_target)),
        2
      ))
      assert.are.equal(true, sim:submit(
        "acc-2",
        direction_message(3, math.cos(second_target), math.sin(second_target)),
        2
      ))
      for _ = 2, 21 do
        sim:step()
      end
      local snapshot = sim:snapshot()
      assert.is_near(0, normalize_angle(first_target - snapshot.snakes[1].heading_rad), EPSILON)
      assert.is_near(0, normalize_angle(second_target - snapshot.snakes[2].heading_rad), EPSILON)
      return snapshot
    end

    local snap_a = run(FIXED_SEED)
    local snap_b = run(FIXED_SEED)
    assert.are.same(snap_a, snap_b)

    local message_a = Protocol.new_message(Protocol.MESSAGE_TYPES.SNAPSHOT, 1, snap_a)
    local message_b = Protocol.new_message(Protocol.MESSAGE_TYPES.SNAPSHOT, 1, snap_b)
    local wire_a = assert(Protocol.encode(message_a))
    local wire_b = assert(Protocol.encode(message_b))
    assert.are.equal(wire_a, wire_b)
    local decoded = assert(Protocol.decode(wire_a))
    assert.are.equal(2, #decoded.snakes)
    for index = 1, 2 do
      assert.is_near(snap_a.snakes[index].x_m, decoded.snakes[index].x_m, EPSILON)
      assert.is_near(snap_a.snakes[index].y_m, decoded.snakes[index].y_m, EPSILON)
      assert.is_near(snap_a.snakes[index].heading_rad, decoded.snakes[index].heading_rad, EPSILON)
      assert.is_near(
        snap_a.snakes[index].segments[1].x_m,
        decoded.snakes[index].segments[1].x_m,
        EPSILON
      )
      assert.is_near(
        snap_a.snakes[index].segments[1].y_m,
        decoded.snakes[index].segments[1].y_m,
        EPSILON
      )
    end

    local snap_other = run(FIXED_SEED + 1)
    local wire_other = assert(Protocol.encode(Protocol.new_message(
      Protocol.MESSAGE_TYPES.SNAPSHOT,
      1,
      snap_other
    )))
    assert.are_not.equal(wire_a, wire_other)
  end)
end)

describe("蛇体移动与操控：宿主适配链路", function()
  local fake

  before_each(function()
    fake = FakeHost.new()
    fake:install()
  end)

  after_each(function()
    ServerApp.Host.dispose()
    ClientApp.Bootstrap.dispose()
    fake:uninstall()
  end)

  it("客户端 direction_input 经服务端 tick 生效并在广播快照中可观察蛇头与蛇身", function()
    assert.is_true(ServerApp.Host.mount())
    assert.is_true(ClientApp.Bootstrap.init())
    local snapshots = {}
    ClientApp.Bootstrap.on_message(function(message)
      if message.type == Protocol.MESSAGE_TYPES.SNAPSHOT then
        snapshots[#snapshots + 1] = message
      end
    end)

    local fixed_step_s = 1 / Config.TICK_RATE
    local snapshot_step_s = fixed_step_s * Protocol.SNAPSHOT.INTERVAL_TICKS
    local snapshot_steps = Protocol.SNAPSHOT.INTERVAL_TICKS
    assert.is_true(ClientApp.Bootstrap.send(enter_message(1, "host-enter")))
    fake:advance_time(fixed_step_s)
    fake:advance_time(fixed_step_s)
    assert.is_true(ClientApp.Bootstrap.send(select_color_message(2, "host-color", 6)))
    fake:advance_time(fixed_step_s)
    assert.are.equal(1, #snapshots)
    assert.are.equal(3, snapshots[#snapshots].tick)
    local born = snapshots[#snapshots].snakes[1]

    local step_m = Formulas.effectiveSpeedMps(0, 0, false, false, false) / Config.TICK_RATE
    local spacing_m = Formulas.effectiveFollowSpacingM(0, 0, false)
    local wire_epsilon = 0.01
    fake:advance_time(snapshot_step_s)
    local straight = snapshots[#snapshots].snakes[1]
    assert.are.equal(6, snapshots[#snapshots].tick)
    assert.is_near(
      born.x_m + math.cos(born.heading_rad) * step_m * snapshot_steps,
      straight.x_m,
      wire_epsilon
    )
    assert.is_near(
      born.y_m + math.sin(born.heading_rad) * step_m * snapshot_steps,
      straight.y_m,
      wire_epsilon
    )
    assert.is_near(
      straight.x_m - math.cos(straight.heading_rad) * spacing_m,
      straight.segments[1].x_m,
      wire_epsilon
    )
    assert.is_near(
      straight.y_m - math.sin(straight.heading_rad) * spacing_m,
      straight.segments[1].y_m,
      wire_epsilon
    )

    local target_heading_rad = normalize_angle(born.heading_rad + math.pi / 2)
    assert.is_true(ClientApp.Bootstrap.send(direction_message(
      3,
      math.cos(target_heading_rad),
      math.sin(target_heading_rad)
    )))
    fake:advance_time(snapshot_step_s)
    local after_one_tick = snapshots[#snapshots].snakes[1]
    assert.are.equal(9, snapshots[#snapshots].tick)

    local max_turn_rad = math.rad(Config.MOVEMENT.TURN_RATE_DEG_PER_S) / Config.TICK_RATE
    assert.is_near(
      max_turn_rad * snapshot_steps,
      normalize_angle(after_one_tick.heading_rad - born.heading_rad),
      wire_epsilon
    )
    local expected_x_m = straight.x_m
    local expected_y_m = straight.y_m
    for turn_step = 1, snapshot_steps do
      local heading_rad = born.heading_rad + max_turn_rad * turn_step
      expected_x_m = expected_x_m + math.cos(heading_rad) * step_m
      expected_y_m = expected_y_m + math.sin(heading_rad) * step_m
    end
    assert.is_near(expected_x_m, after_one_tick.x_m, wire_epsilon)
    assert.is_near(expected_y_m, after_one_tick.y_m, wire_epsilon)
    assert.is_not_nil(after_one_tick.segments[1])

    local align_rounds = math.ceil(
      math.ceil((math.pi / 2) / max_turn_rad) / snapshot_steps
    )
    for _ = 1, align_rounds do
      fake:advance_time(snapshot_step_s)
    end
    local after_many_ticks = snapshots[#snapshots].snakes[1]
    assert.is_near(0, normalize_angle(target_heading_rad - after_many_ticks.heading_rad), wire_epsilon)
  end)

  it("宿主卡顿积攒三次拨杆后客户端按住最终方向不补发也能转到最终方向", function()
    local head_history = {}
    fake:remote(Protocol.CHANNELS.SNAPSHOT).OnClientEvent:Connect(function(wire)
      local message = assert(Protocol.decode(wire))
      for _, snake in ipairs(message.snakes or {}) do
        if snake.account_id == "acc-1" then
          head_history[#head_history + 1] = { x = snake.x_m, y = snake.y_m }
        end
      end
    end)
    assert.is_true(ServerApp.Host.mount())
    local command_remote = fake:remote(Protocol.CHANNELS.COMMAND)
    local input = ClientApp.Input.new({
      send = function(message)
        command_remote:FireServer(assert(Protocol.encode(message)))
        return true
      end,
    })
    local fixed_step_s = 1 / Config.TICK_RATE
    local function lockstep(ticks)
      for _ = 1, ticks do
        input:advance(fixed_step_s)
        fake:advance_time(fixed_step_s)
      end
    end

    assert.is_true(input:enter_room())
    lockstep(3)
    assert.is_true(input:select_color(7))
    lockstep(6)
    assert.is_true(input:set_direction(1, 0))
    lockstep(15)
    assert.is_true(#head_history >= 2)

    local diagonal = math.sqrt(0.5)
    local plan = { { diagonal, diagonal }, { 0, 1 }, { -1, 0 } }
    for _, dir in ipairs(plan) do
      input:advance(fixed_step_s)
      assert.is_true(input:set_direction(dir[1], dir[2]))
    end
    fake:advance_time(fixed_step_s * #plan)

    local before_hold = #head_history
    for _ = 1, 30 do
      input:advance(fixed_step_s)
      assert.is_false(input:set_direction(-1, 0))
      fake:advance_time(fixed_step_s)
    end
    assert.is_true(#head_history >= before_hold + 4)

    local last = head_history[#head_history]
    local previous = head_history[#head_history - 3]
    local dx = last.x - previous.x
    local dy = last.y - previous.y
    assert.is_true(math.sqrt(dx * dx + dy * dy) > 1)
    assert.is_near(math.pi, normalize_angle(math.atan(dy, dx)), 1e-6)
  end)
end)
