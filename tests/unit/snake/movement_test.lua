-- 蛇体移动与操控单测：公开快照转向/历史跟随行为与宿主适配链路联调。
local Core = require("tests.support.player_core")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local FakeHost = require("tests.support.fake_host")
local Helpers = require("tests.support.host_test_helpers")
local ClientApp = require("client.gate.api")
local ServerApp = require("server.gate.api")
local H = require("tests.support.arena_test_helpers")

local Config, Formulas, FIXED_SEED, EPS, STEP_M = Kernel.Config, Kernel.Formulas, 20261220, H.EPSILON, H.BASE_STEP_M
local DT, DIAG, SPACING_M = 1 / Config.TICK_RATE, math.sqrt(0.5), Formulas.effectiveFollowSpacingM(0, 0, false)
local MAX_TURN = math.rad(Config.MOVEMENT.TURN_RATE_DEG_PER_S) / Config.TICK_RATE

local function new_spawned(acc, color)
  local sim = Core.Simulation.new({ seed = FIXED_SEED })
  return sim, H.spawn_all(sim, { { account_id = acc or "acc-1", color_index = color or 5 } }).snakes[1]
end

local function forward(x_m, y_m, rad, dist_m)
  return x_m + math.cos(rad) * dist_m, y_m + math.sin(rad) * dist_m
end

local function submit_seq(sim, tick, items, acc, seq0)
  for i, item in ipairs(items) do
    local seq = (seq0 or 3) + i - 1
    local msg = type(item) == "number" and H.direction_message(seq, math.cos(item), math.sin(item))
      or (item.type ~= nil and item or H.direction_message(seq, item[1], item[2]))
    assert.is_true(sim:submit(acc or "acc-1", msg, tick))
  end
end

local function assert_pose(snake, x_m, y_m, heading, tol, check_seg)
  H.assert_fields(snake, { x_m = H.near(x_m, tol), y_m = H.near(y_m, tol) })
  if check_seg then
    local sx, sy = forward(snake.x_m, snake.y_m, heading, -SPACING_M)
    H.assert_fields(snake.segments[1], { x_m = H.near(sx, tol), y_m = H.near(sy, tol) })
  end
end

local function step_straight(sim, ticks, tol, check_seg, check_len)
  local prev = sim:snapshot().snakes[1]
  local x_m, y_m, h = prev.x_m, prev.y_m, prev.heading_rad
  for _ = 1, ticks do
    sim:step()
    local s = sim:snapshot().snakes[1]
    x_m, y_m = forward(x_m, y_m, h, STEP_M)
    assert.is_true(s.heading_rad == h and (not check_len or Formulas.segmentsFromScore(s.score) == #s.segments))
    assert_pose(s, x_m, y_m, h, tol or EPS, check_seg)
  end
end

local function sample_history(history, dist_m)
  for i = #history, 2, -1 do
    local dx, dy = history[i - 1].x_m - history[i].x_m, history[i - 1].y_m - history[i].y_m
    local len = math.sqrt(dx * dx + dy * dy)
    if dist_m <= len then return history[i].x_m + dx * (dist_m / len), history[i].y_m + dy * (dist_m / len) end
    dist_m = dist_m - len
  end
  return history[1].x_m, history[1].y_m
end

local function run_two_snakes(seed)
  local sim, targets = Core.Simulation.new({ seed = seed }), {}
  local init = H.spawn_all(sim, {
    { account_id = "acc-1", color_index = 3 }, { account_id = "acc-2", color_index = 9 },
  })
  for i, offset in ipairs({ math.pi / 2, -math.pi / 2 }) do
    targets[i] = H.normalize_angle(init.snakes[i].heading_rad + offset)
    submit_seq(sim, 2, { targets[i] }, init.snakes[i].account_id)
  end
  H.step_many(sim, 20)
  local snap = sim:snapshot()
  for i = 1, 2 do assert.is_near(0, H.normalize_angle(targets[i] - snap.snakes[i].heading_rad), EPS) end
  return snap, assert(Protocol.encode(Protocol.new_message(Protocol.MESSAGE_TYPES.SNAPSHOT, 1, snap)))
end

describe("蛇体移动与操控：公开快照行为", function()
  for _, sc in ipairs({
    { "出生所在 tick 停留在出生点，此后无输入时按有效速度与固定步长直行且蛇身保持间距", 5, EPS, true },
    { "长时间直行经路径循环缓冲后仍保持固定步长与蛇身间距", 120, 1e-6, false },
  }) do
    it(sc[1], function() step_straight(new_spawned(), sc[2], sc[3], true, sc[4]) end)
  end

  it("方向输入由服务端在 tick 内生效：每 tick 至多转 360°/s 并对准后沿目标方向直行", function()
    local sim, born = new_spawned()
    local target, prev, aligned = H.normalize_angle(born.heading_rad + math.pi / 2), born, false
    submit_seq(sim, 2, { target })
    H.assert_fields(sim:snapshot().snakes[1], { x_m = born.x_m, heading_rad = born.heading_rad })
    for tick = 2, 14 do
      assert.are.equal(tick, sim:step())
      local cur = sim:snapshot().snakes[1]
      local delta = H.normalize_angle(cur.heading_rad - prev.heading_rad)
      assert.is_near(H.clamp(H.normalize_angle(target - prev.heading_rad), -MAX_TURN, MAX_TURN), delta, EPS)
      assert.is_true(math.abs(delta) <= MAX_TURN + EPS)
      local nx, ny = forward(prev.x_m, prev.y_m, cur.heading_rad, STEP_M)
      assert_pose(cur, nx, ny, cur.heading_rad, EPS, false)
      aligned = aligned or math.abs(H.normalize_angle(target - cur.heading_rad)) <= EPS
      assert.is_true(tick <= 9 or (aligned and math.abs(target - cur.heading_rad) <= EPS))
      prev = cur
    end
    assert.is_true(aligned)
  end)

  it("松开摇杆后保持当前朝向直行且不再继续转向", function()
    local sim, born = new_spawned()
    local target = H.normalize_angle(born.heading_rad + math.pi / 2)
    submit_seq(sim, 2, { target })
    H.step_to(sim, 4)
    assert.is_true(math.abs(H.normalize_angle(target - sim:snapshot().snakes[1].heading_rad)) > EPS)
    submit_seq(sim, 5, { { 0, 0 } }, "acc-1", 4)
    step_straight(sim, 6, EPS, false, false)
  end)

  for _, c in ipairs({
    { "同一 tick 内短促推杆后松手仍执行一次转向再保持新朝向", 4, nil,
      function(r) return { r, { 0, 0 } }, MAX_TURN end },
    { "同 tick 连续拨杆后松手按最终拨杆方向转一次再直行", 5, nil, function(_, h)
      return { { DIAG, DIAG }, { 0, 1 }, { -1, 0 }, { 0, 0 } },
        H.clamp(H.normalize_angle(math.pi - h), -MAX_TURN, MAX_TURN)
    end },
    { "同 tick 方向突发只保留最终方向且不饿死中间夹带的其他指令", 30, "burst-mid-revive", function()
      return { { DIAG, DIAG }, H.choose_revive_message(4, "burst-mid-revive"), { 0, 1 }, { -1, 0 } }, math.pi
    end },
    { "同 tick 推杆松手后再次推杆取消松手并持续转向新方向", 15, false,
      function(r) return { { 0, -1 }, { 0, 0 }, r }, r end },
  }) do
    it(c[1], function()
      local sim, born = new_spawned()
      local items, exp = c[4](H.normalize_angle(born.heading_rad + math.pi / 2), born.heading_rad)
      submit_seq(sim, 2, items)
      if c[3] == nil then
        assert.are.equal(2, sim:step())
        assert.is_near(exp, H.normalize_angle(sim:snapshot().snakes[1].heading_rad - born.heading_rad), EPS)
        step_straight(sim, c[2], EPS, false, false)
      else
        if c[3] then
          assert.are.equal(2, sim:step())
          local res = sim:drain_command_results()
          assert.are.same({ 1, c[3] }, { #res, res[1].request_id })
        end
        H.step_many(sim, c[2])
        assert.is_near(0, H.normalize_angle(sim:snapshot().snakes[1].heading_rad - exp), EPS)
      end
    end)
  end

  it("蛇身节沿蛇头历史路径按当前间距跟随而不抄近路", function()
    local sim, born = new_spawned()
    local history = { { x_m = born.x_m, y_m = born.y_m } }
    local cmds = { [8] = { { H.normalize_angle(born.heading_rad + math.pi / 2) }, 3 }, [21] = { { { 0, 0 } }, 4 } }
    for tick = 2, 26 do
      if cmds[tick] ~= nil then submit_seq(sim, tick, cmds[tick][1], "acc-1", cmds[tick][2]) end
      assert.are.equal(tick, sim:step())
      local s = sim:snapshot().snakes[1]
      history[#history + 1] = { x_m = s.x_m, y_m = s.y_m }
      if tick >= 8 then
        local ex, ey = sample_history(history, SPACING_M)
        H.assert_fields(s.segments[1], { x_m = H.near(ex), y_m = H.near(ey) })
      end
      if tick >= 12 and tick <= 15 then
        local sx, sy = forward(s.x_m, s.y_m, s.heading_rad, -SPACING_M)
        assert.is_true(math.abs(sx - s.segments[1].x_m) > 1e-3 or math.abs(sy - s.segments[1].y_m) > 1e-3)
      end
    end
  end)

  it("等待选色期间的方向输入被安全忽略，出生后保持出生朝向移动", function()
    local sim = Core.Simulation.new({ seed = FIXED_SEED })
    submit_seq(sim, 1, { H.enter_message(1, "wait-enter"), { 1, 0 } }, "acc-1", 1)
    assert.are.same({ 1, 0 }, { sim:step(), #sim:snapshot().snakes })
    submit_seq(sim, 2, { H.select_color_message(3, "wait-color", 4) })
    assert.are.same({ 2, 4 }, { sim:step(), sim:snapshot().snakes[1].color_index })
    step_straight(sim, 1, EPS, false, false)
  end)

  it("多蛇各自按本账号方向输入独立转向，同种子固定 tick 可复现且快照可经协议往返", function()
    local sa, wire_a = run_two_snakes(FIXED_SEED)
    local sb, wire_b = run_two_snakes(FIXED_SEED)
    assert.are.same(sa, sb)
    assert.is_true(wire_a == wire_b and wire_a ~= select(2, run_two_snakes(FIXED_SEED + 1)))
    local dec = assert(Protocol.decode(wire_a))
    assert.are.equal(2, #dec.snakes)
    for i = 1, 2 do
      local a, d = sa.snakes[i], dec.snakes[i]
      H.assert_fields(d, { x_m = H.near(a.x_m), y_m = H.near(a.y_m), heading_rad = H.near(a.heading_rad) })
      H.assert_fields(d.segments[1], { x_m = H.near(a.segments[1].x_m), y_m = H.near(a.segments[1].y_m) })
    end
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
    local snaps, steps, weps, send = {}, Protocol.SNAPSHOT.INTERVAL_TICKS, 0.01, ClientApp.Bootstrap.send
    ClientApp.Bootstrap.on_message(function(msg)
      if msg.type == Protocol.MESSAGE_TYPES.SNAPSHOT then snaps[#snaps + 1] = msg end
    end)
    assert.is_true(send(H.enter_message(1, "host-enter")))
    fake:advance_time(DT * 2)
    assert.is_true(send(H.select_color_message(2, "host-color", 6)))
    fake:advance_time(DT)
    assert.are.same({ 1, 3 }, { #snaps, snaps[1].tick })
    local born = snaps[1].snakes[1]
    Helpers.advance_snapshots(fake, 1)
    local straight, target = snaps[#snaps].snakes[1], H.normalize_angle(born.heading_rad + math.pi / 2)
    assert.are.equal(6, snaps[#snaps].tick)
    local sx, sy = forward(born.x_m, born.y_m, born.heading_rad, STEP_M * steps)
    assert_pose(straight, sx, sy, straight.heading_rad, weps, true)
    assert.is_true(send(H.direction_message(3, math.cos(target), math.sin(target))))
    Helpers.advance_snapshots(fake, 1)
    local turned, ex, ey = snaps[#snaps].snakes[1], straight.x_m, straight.y_m
    assert.are.same({ 9, true }, { snaps[#snaps].tick, turned.segments[1] ~= nil })
    assert.is_near(MAX_TURN * steps, H.normalize_angle(turned.heading_rad - born.heading_rad), weps)
    for k = 1, steps do ex, ey = forward(ex, ey, born.heading_rad + MAX_TURN * k, STEP_M) end
    assert_pose(turned, ex, ey, turned.heading_rad, weps, false)
    Helpers.advance_snapshots(fake, math.ceil(math.ceil((math.pi / 2) / MAX_TURN) / steps))
    assert.is_near(0, H.normalize_angle(target - snaps[#snaps].snakes[1].heading_rad), weps)
  end)

  it("宿主卡顿积攒三次拨杆后客户端按住最终方向不补发也能转到最终方向", function()
    local history = Helpers.observe_signal(fake:remote(Protocol.CHANNELS.SNAPSHOT).OnClientEvent, {
      transform = function(wire) return H.find_snake(assert(Protocol.decode(wire)), "acc-1") end,
    })
    assert.is_true(ServerApp.Host.mount())
    local input = ClientApp.Input.new({
      send = function(msg)
        Helpers.send_command(fake, msg)
        return true
      end,
    })

    local function drive(n, hold)
      for _ = 1, n do
        input:advance(DT)
        if hold then assert.is_false(input:set_direction(-1, 0)) end
        fake:advance_time(DT)
      end
    end

    assert.is_true(input:enter_room())
    drive(3)
    assert.is_true(input:select_color(7))
    drive(6)
    assert.is_true(input:set_direction(1, 0))
    drive(15)
    assert.is_true(#history >= 2)
    for _, dir in ipairs({ { DIAG, DIAG }, { 0, 1 }, { -1, 0 } }) do
      input:advance(DT)
      assert.is_true(input:set_direction(dir[1], dir[2]))
    end
    fake:advance_time(DT * 3)
    local before = #history
    drive(30, true)
    assert.is_true(#history >= before + 4)
    local dx, dy = history[#history].x_m - history[#history - 3].x_m, history[#history].y_m - history[#history - 3].y_m
    assert.is_true(math.sqrt(dx * dx + dy * dy) > 1)
    assert.is_near(math.pi, H.normalize_angle(math.atan(dy, dx)), 1e-6)
  end)
end)
