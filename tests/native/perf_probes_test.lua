local perf_probes = require("tools.perf_probes")

local DT = 0.03125
local PROBE_GLOBAL = "__se_snake100_perf_probe_v1"

local function new_signal(break_disconnect)
  local signal = { connections = {}, break_disconnect = break_disconnect }
  function signal:Connect(fn)
    local conn = { fn = fn, disconnected = false }
    conn.Disconnect = function()
      if conn.disconnected then return end
      conn.disconnected = true
      if signal.break_disconnect then error("disconnect failed") end
    end
    self.connections[#self.connections + 1] = conn
    return conn
  end
  function signal:fire(dt)
    for i = 1, #self.connections do
      local conn = self.connections[i]
      if not conn.disconnected then
        conn.fn(dt)
      end
    end
  end
  function signal:active_count()
    local count = 0
    for i = 1, #self.connections do
      if not self.connections[i].disconnected then
        count = count + 1
      end
    end
    return count
  end
  return signal
end

local function make_players(count)
  local list = {}
  for i = 1, count do
    list[i] = { Name = "player-" .. i }
  end
  return list
end

local function new_harness(opts)
  opts = opts or {}
  local h = {
    logs = {},
    heartbeat = new_signal(opts.break_disconnect),
    frame_update = new_signal(opts.break_disconnect),
    run_service = nil,
    player_list = make_players(2),
    players_fail = false,
    view = nil,
    view_error = false,
    has_input = true,
    input_calls = {},
    direction_calls = {},
    input_results = { true, "accepted" },
    listeners = {},
    listener_count = 0,
    next_listener_id = 0,
    dispose_calls = 0,
    break_dispose = opts.break_dispose,
  }
  h.run_service = { Heartbeat = h.heartbeat, FrameUpdate = h.frame_update }

  local players_service = {}
  function players_service:GetPlayers()
    if h.players_fail then error("players unavailable") end
    return h.player_list
  end

  local game = {}
  function game:GetService(name)
    if name == "RunService" then return h.run_service end
    if name == "Players" then return players_service end
    return nil
  end

  local input_obj = {}
  function input_obj:select_color(color_index)
    h.input_calls[#h.input_calls + 1] = color_index
    return h.input_results[1], h.input_results[2]
  end
  function input_obj:set_direction(direction_x, direction_y)
    h.direction_calls[#h.direction_calls + 1] = { direction_x, direction_y }
    return true
  end

  local Bootstrap = {}
  function Bootstrap.view()
    if h.view_error then error("view failed") end
    return h.view
  end
  function Bootstrap.input()
    if not h.has_input then return nil end
    return input_obj
  end
  function Bootstrap.on_message(fn)
    h.next_listener_id = h.next_listener_id + 1
    local id = h.next_listener_id
    h.listeners[id] = fn
    h.listener_count = h.listener_count + 1
    local disposed = false
    local handle = {}
    function handle:dispose()
      if disposed then return end
      disposed = true
      h.listeners[id] = nil
      h.listener_count = h.listener_count - 1
      h.dispose_calls = h.dispose_calls + 1
      if h.break_dispose then error("dispose failed") end
    end
    return handle
  end

  function h:emit(msg)
    for id = 1, self.next_listener_id do
      local fn = self.listeners[id]
      if fn ~= nil then fn(msg) end
    end
  end

  local env = {
    game = game,
    require = function(name)
      if name == "client.gate.api" then
        return { Bootstrap = Bootstrap }
      end
      error("unexpected require: " .. tostring(name))
    end,
    print = function(msg)
      h.logs[#h.logs + 1] = tostring(msg)
    end,
    math = math,
    type = type,
    tostring = tostring,
    pcall = pcall,
    pairs = pairs,
  }
  env._G = env
  h.env = env
  h.Bootstrap = Bootstrap
  return h
end

local function run_src(h, src)
  for _, name in ipairs({ "os", "io", "package", "debug" }) do
    assert.is_nil(h.env[name])
    assert.is_nil(src:find("%f[%a]" .. name .. "%f[%A]"), "生成源码不得引用受限全局 " .. name)
  end
  local fn, err = load(src, "perf_probe_chunk", "t", h.env)
  assert.is_not_nil(fn, err)
  return fn()
end

local function assert_markers(h, expected_begin, expected_end)
  local begin_count, end_count, total = 0, 0, 0
  for i = 1, #h.logs do
    local line = h.logs[i]
    if line:find("[SNAKE_PERF_V1]", 1, true) == 1 then
      total = total + 1
      if line:find("BEGIN", 1, true) then
        begin_count = begin_count + 1
      elseif line:find("END", 1, true) then
        end_count = end_count + 1
      end
    end
  end
  assert.are.equal(expected_begin, begin_count, "BEGIN 标记次数不符")
  assert.are.equal(expected_end, end_count, "END 标记次数不符")
  assert.are.equal(total, #h.logs, "探针不得输出额外日志")
end

local function module_key_count(tbl)
  local count = 0
  for _ in pairs(tbl) do
    count = count + 1
  end
  return count
end

describe("tools.perf_probes 双端一次性性能探针", function()
  it("prepare_client_code 仅调用一次公开 select_color 并返回单值受理结果", function()
    local h = new_harness()
    local src = perf_probes.prepare_client_code(3)
    local result = run_src(h, src)
    assert.is_true(result)
    assert.are.same({ 3 }, h.input_calls)

    h.input_results = { false, "rate_limited" }
    local err2 = run_src(h, perf_probes.prepare_client_code(5))
    assert.are.equal("rate_limited", err2)
    assert.are.same({ 3, 5 }, h.input_calls)

    h.has_input = false
    local err3 = run_src(h, perf_probes.prepare_client_code(5))
    assert.are.equal("no_input", err3)
    assert.are.same({ 3, 5 }, h.input_calls)
    assert_markers(h, 0, 0)
  end)

  it("prepare_client_code 选色成功后启动轨道保活并在 cleanup 断开", function()
    local h = new_harness()
    h.view = {
      local_entity_id = 7,
      snakes = { { entity_id = 7, kind = "player", x_m = 30, y_m = 0, heading_rad = 0 } },
    }
    assert.is_true(run_src(h, perf_probes.prepare_client_code(3)))
    assert.are.equal(1, h.frame_update:active_count())
    for _ = 1, 3 do h.frame_update:fire(DT) end
    assert.are.equal(0, #h.direction_calls)
    h.frame_update:fire(DT)
    assert.are.equal(1, #h.direction_calls)
    local dx, dy = h.direction_calls[1][1], h.direction_calls[1][2]
    assert.is_true(math.abs(dx) < 1e-6)
    assert.is_true(dy > 0.9)
    assert.is_true(run_src(h, perf_probes.cleanup_code("client", "token-x")))
    assert.are.equal(0, h.frame_update:active_count())
    assert.is_nil(h.env.__se_snake100_perf_keepalive_v1)
  end)

  it("client 探针按间隔调用 set_direction 保活并在 Stop 断开", function()
    local h = new_harness()
    h.view = {
      latest_tick = 1,
      render_tick = 1,
      local_entity_id = 5,
      snakes = { { entity_id = 5, kind = "player", x_m = 0, y_m = 30, heading_rad = 0 } },
      pickups = {},
    }
    run_src(h, perf_probes.start_code("client", "cli-keep", 10))
    for _ = 1, 8 do h.frame_update:fire(DT) end
    assert.are.equal(2, #h.direction_calls)
    local res = run_src(h, perf_probes.stop_code("client", "cli-keep"))
    assert.are.equal(2, res.work.keepalive_calls)
    assert.are.equal(0, h.frame_update:active_count())
    assert.is_nil(h.env.__se_snake100_perf_keepalive_v1)
    assert_markers(h, 1, 1)
  end)

  it("参数校验拒绝非 server/client 平台与非法窗口、颜色、token", function()
    assert.has_error(function() perf_probes.start_code("editor", "t", 1) end)
    assert.has_error(function() perf_probes.stop_code("bogus", "t") end)
    assert.has_error(function() perf_probes.cleanup_code("bogus", "t") end)
    assert.has_error(function() perf_probes.start_code("server", "t", 0) end)
    assert.has_error(function() perf_probes.start_code("server", "t", -1) end)
    assert.has_error(function() perf_probes.start_code("server", "t", 0 / 0) end)
    assert.has_error(function() perf_probes.start_code("server", {}, 1) end)
    assert.has_error(function() perf_probes.prepare_client_code(0 / 0) end)
  end)

  it("server 正常采样 Heartbeat 间隔并记录起中末真人数量", function()
    local h = new_harness()
    local token = 'srv-"1"'
    local started = run_src(h, perf_probes.start_code("server", token, 2))
    assert.is_true(started.ok)
    assert.are.equal(token, started.token)
    assert.is_table(h.env[PROBE_GLOBAL])
    assert.are.equal(token, h.env[PROBE_GLOBAL].token)
    assert.are.equal(1, h.heartbeat:active_count())
    assert_markers(h, 1, 0)

    h.heartbeat:fire(DT)
    h.player_list = make_players(5)
    for _ = 2, 32 do
      h.heartbeat:fire(DT)
    end
    h.player_list = make_players(7)
    for _ = 33, 35 do
      h.heartbeat:fire(DT)
    end
    assert_markers(h, 1, 0)

    local res = run_src(h, perf_probes.stop_code("server", token))
    assert.is_table(res)
    assert.are.equal(token, res.token)
    assert.are.equal(35, #res.samples)
    assert.are.equal(31.25, res.samples[1])
    assert.are.equal(31.25, res.samples[35])
    assert.are.equal(35 * DT, res.elapsed_s)
    assert.is_table(res.work)
    assert.are.equal(2, res.work.player_start)
    assert.are.equal(5, res.work.player_mid)
    assert.are.equal(7, res.work.player_end)
    assert.are.equal(0, res.invalid_count)
    assert.is_false(res.overflow)
    assert.is_nil(res.probe_error)
    assert.is_true(res.disconnected)
    assert.is_nil(h.env[PROBE_GLOBAL])
    assert.are.equal(0, h.heartbeat:active_count())
    assert_markers(h, 1, 1)

    h.heartbeat:fire(DT)
    assert.is_nil(h.env[PROBE_GLOBAL])
  end)

  it("server 达到 window_s 自动 Disconnect 并冻结样本且停止期不打印 END", function()
    local h = new_harness()
    run_src(h, perf_probes.start_code("server", "srv-auto", 0.125))
    for _ = 1, 3 do
      h.heartbeat:fire(DT)
    end
    assert.are.equal(1, h.heartbeat:active_count())

    h.heartbeat:fire(DT)
    assert.are.equal(0, h.heartbeat:active_count())
    for _ = 1, 5 do
      h.heartbeat:fire(DT)
    end
    assert_markers(h, 1, 0)

    local res = run_src(h, perf_probes.stop_code("server", "srv-auto"))
    assert.are.equal(4, #res.samples)
    assert.are.equal(0.125, res.elapsed_s)
    assert.is_true(res.disconnected)
    assert.is_false(res.overflow)
    assert.is_nil(h.env[PROBE_GLOBAL])
    assert_markers(h, 1, 1)
  end)

  it("server 兼容字典玩家列表且 Stop/Cleanup 必须匹配 token", function()
    local h = new_harness()
    h.player_list = { alpha = {}, beta = {}, gamma = {} }
    run_src(h, perf_probes.start_code("server", "srv-token", 1))

    local wrong = run_src(h, perf_probes.stop_code("server", "other-token"))
    assert.are.equal("other-token", wrong.token)
    assert.are.same({}, wrong.samples)
    assert.are.equal("srv-token", h.env[PROBE_GLOBAL].token)
    assert.are.equal(1, h.heartbeat:active_count())
    assert.is_true(run_src(h, perf_probes.cleanup_code("server", "other-token")))
    assert.are.equal("srv-token", h.env[PROBE_GLOBAL].token)

    h.heartbeat:fire(DT)
    local res = run_src(h, perf_probes.stop_code("server", "srv-token"))
    assert.are.equal(3, res.work.player_start)
    assert.are.equal(3, res.work.player_end)
    assert.are.same({ 31.25 }, res.samples)
    assert.are.equal(0, h.heartbeat:active_count())
    assert_markers(h, 1, 1)
  end)

  it("server 非法 dt 计数忽略且宿主读取异常记入 probe_error", function()
    local h = new_harness()
    run_src(h, perf_probes.start_code("server", "srv-bad-dt", 10))
    local invalid_dts = { 0, -0.5, 0 / 0, math.huge, -math.huge, "0.5", true }
    for i = 1, #invalid_dts do
      h.heartbeat:fire(invalid_dts[i])
    end
    h.heartbeat:fire(nil)

    h.players_fail = true
    h.heartbeat:fire(0.0625)
    h.players_fail = false
    h.heartbeat:fire(0.0625)

    local res = run_src(h, perf_probes.stop_code("server", "srv-bad-dt"))
    assert.are.same({ 62.5, 62.5 }, res.samples)
    assert.are.equal(8, res.invalid_count)
    assert.are.equal(0.125, res.elapsed_s)
    assert.is_string(res.probe_error)
    assert.is_not_nil(res.probe_error:find("players unavailable", 1, true))
    assert.is_true(res.disconnected)
    assert.is_nil(h.env[PROBE_GLOBAL])
    assert_markers(h, 1, 1)
  end)

  it("server 样本达到 16384 容量后超出帧触发 overflow 并自动断开", function()
    local h = new_harness()
    run_src(h, perf_probes.start_code("server", "srv-cap", 10000))
    for _ = 1, 16384 do
      h.heartbeat:fire(DT)
    end
    assert.are.equal(1, h.heartbeat:active_count())

    h.heartbeat:fire(DT)
    assert.are.equal(0, h.heartbeat:active_count())

    local res = run_src(h, perf_probes.stop_code("server", "srv-cap"))
    assert.are.equal(16384, #res.samples)
    assert.are.equal(31.25, res.samples[16384])
    assert.are.equal(512, res.elapsed_s)
    assert.is_true(res.overflow)
    assert.is_true(res.disconnected)
    assert.is_nil(res.probe_error)
    assert.is_nil(h.env[PROBE_GLOBAL])
  end)

  it("client 正常采样记录起中末、两半推进、插值、可见最大值、本地存在与自然位移", function()
    local h = new_harness()
    h.view = {
      latest_tick = 10,
      render_tick = 10,
      local_entity_id = 1,
      snakes = {
        { entity_id = 1, kind = "player", x_m = 0, y_m = 0 },
        { entity_id = 2, kind = "npc", x_m = 5, y_m = 5 },
      },
      pickups = { { entity_id = 101 }, { entity_id = 102 } },
    }
    local bootstrap_keys = module_key_count(h.Bootstrap)
    run_src(h, perf_probes.start_code("client", "cli-work", 1.8))
    assert.are.equal(1, h.frame_update:active_count())
    assert.are.equal(1, h.listener_count)

    h:emit({ channel = "snake:snapshot", type = "snapshot" })
    h:emit({ channel = "snake:snapshot", type = "snapshot" })
    h:emit({ channel = "snake:event", type = "event" })

    for _ = 1, 15 do h.frame_update:fire(DT) end
    h.view.render_tick = 10.5
    h.view.snakes = {
      { entity_id = 1, kind = "player", x_m = 3, y_m = 4 },
      { entity_id = 2, kind = "npc", x_m = 5, y_m = 5 },
      { entity_id = 3, kind = "player", x_m = 8, y_m = 8 },
      { entity_id = 4, kind = "npc", x_m = 9, y_m = 9 },
    }
    h.view.pickups = { { entity_id = 101 }, { entity_id = 102 }, { entity_id = 103 } }

    for _ = 16, 20 do h.frame_update:fire(DT) end
    h:emit({ type = "snapshot" })
    h:emit({ channel = "snake:snapshot" })
    for _ = 21, 30 do h.frame_update:fire(DT) end

    h.view.latest_tick = 11
    h.view.render_tick = 11.25
    h.view.snakes = {
      { entity_id = 1, kind = "player", x_m = 6, y_m = 8 },
      { entity_id = 2, kind = "npc", x_m = 5, y_m = 5 },
    }
    h.view.pickups = { { entity_id = 101 } }
    for _ = 31, 45 do h.frame_update:fire(DT) end

    h.view.render_tick = 11.5
    h.frame_update:fire(DT)
    assert.are.equal(1, h.frame_update:active_count())

    local res = run_src(h, perf_probes.stop_code("client", "cli-work"))
    assert.are.equal("cli-work", res.token)
    assert.are.equal(46, #res.samples)
    assert.are.equal(31.25, res.samples[46])
    assert.are.equal(46 * DT, res.elapsed_s)
    assert.are.equal(0, res.invalid_count)
    assert.is_false(res.overflow)
    assert.is_nil(res.probe_error)
    assert.is_true(res.disconnected)

    local w = res.work
    assert.is_table(w)
    assert.are.equal(10, w.tick_start)
    assert.are.equal(11, w.tick_mid)
    assert.are.equal(11, w.tick_end)
    assert.are.equal(10, w.render_start)
    assert.are.equal(11.25, w.render_mid)
    assert.are.equal(11.5, w.render_end)
    assert.are.equal(0, w.tick_first_half_advances)
    assert.are.equal(1, w.tick_second_half_advances)
    assert.are.equal(1, w.render_first_half_advances)
    assert.are.equal(2, w.render_second_half_advances)
    assert.are.equal(2, w.interpolation_count)
    assert.are.equal(4, w.snapshot_count)
    assert.are.equal(4, w.max_snakes)
    assert.are.equal(2, w.max_npcs)
    assert.are.equal(3, w.max_pickups)
    assert.is_true(w.local_present)
    assert.are.equal(4, w.local_seen_count)
    assert.are.equal(0, w.local_missing_count)
    assert.are.equal(4, w.local_observation_count)
    assert.are.equal(10, w.move_distance)

    assert.is_nil(h.env[PROBE_GLOBAL])
    assert.are.equal(0, h.frame_update:active_count())
    assert.are.equal(0, h.listener_count)
    assert.are.equal(bootstrap_keys, module_key_count(h.Bootstrap))
    assert_markers(h, 1, 1)
  end)

  it("client 记录本地实体缺失观察数且缺失跳变不计入自然位移", function()
    local h = new_harness()
    h.view = {
      latest_tick = 1,
      render_tick = 1,
      local_entity_id = 99,
      snakes = {},
      pickups = {},
    }
    run_src(h, perf_probes.start_code("client", "cli-missing", 10))
    for _ = 1, 16 do h.frame_update:fire(DT) end

    h.view.snakes = { { entity_id = 99, kind = "player", x_m = 100, y_m = 100 } }
    for _ = 17, 31 do h.frame_update:fire(DT) end

    h.view = nil
    for _ = 32, 46 do h.frame_update:fire(DT) end

    local res = run_src(h, perf_probes.stop_code("client", "cli-missing"))
    local w = res.work
    assert.are.equal(4, w.local_observation_count)
    assert.are.equal(3, w.local_missing_count)
    assert.are.equal(1, w.local_seen_count)
    assert.is_false(w.local_present)
    assert.are.equal(0, w.move_distance)
    assert.is_nil(h.env[PROBE_GLOBAL])
    assert_markers(h, 1, 1)
  end)

  it("client 非法 dt 忽略并在窗口结束时自动断开 FrameUpdate、Stop 释放 listener", function()
    local h = new_harness()
    run_src(h, perf_probes.start_code("client", "cli-auto", 0.0625))
    h.frame_update:fire(0)
    h.frame_update:fire(-1)
    h.frame_update:fire(DT)
    assert.are.equal(1, h.frame_update:active_count())

    h.frame_update:fire(DT)
    assert.are.equal(0, h.frame_update:active_count())
    assert.are.equal(1, h.listener_count)
    for _ = 1, 10 do h.frame_update:fire(DT) end

    local res = run_src(h, perf_probes.stop_code("client", "cli-auto"))
    assert.are.same({ 31.25, 31.25 }, res.samples)
    assert.are.equal(0.0625, res.elapsed_s)
    assert.are.equal(2, res.invalid_count)
    assert.is_true(res.disconnected)
    assert.are.equal(0, h.listener_count)
    assert.are.equal(1, h.dispose_calls)
    assert.is_nil(h.env[PROBE_GLOBAL])
    assert_markers(h, 1, 1)
  end)

  it("同名残留与抛错的 Disconnect/dispose 均被保护且 Cleanup 幂等", function()
    local h = new_harness({ break_disconnect = true, break_dispose = true })
    run_src(h, perf_probes.start_code("client", "first", 10))
    run_src(h, perf_probes.start_code("client", "second", 10))
    assert.are.equal("second", h.env[PROBE_GLOBAL].token)
    assert.are.equal(1, h.frame_update:active_count())
    assert.are.equal(1, h.listener_count)

    h.view_error = true
    h.frame_update:fire(DT)
    local res = run_src(h, perf_probes.stop_code("client", "second"))
    assert.is_table(res)
    assert.is_string(res.probe_error)
    assert.is_true(res.disconnected)
    assert.is_nil(h.env[PROBE_GLOBAL])

    run_src(h, perf_probes.start_code("client", "third", 10))
    for _ = 1, 3 do
      assert.is_true(run_src(h, perf_probes.cleanup_code("client", "third")))
      assert.is_nil(h.env[PROBE_GLOBAL])
    end
    assert.are.equal(0, h.frame_update:active_count())
    assert.are.equal(0, h.listener_count)

    run_src(h, perf_probes.cleanup_code("server", "never-started"))
    local empty_res = run_src(h, perf_probes.stop_code("server", "never-started"))
    assert.are.equal("never-started", empty_res.token)
    assert.are.same({}, empty_res.samples)
    assert.are.equal(0, empty_res.elapsed_s)
    assert.is_table(empty_res.work)
    assert.is_true(empty_res.disconnected)
    assert.is_false(empty_res.overflow)
    assert.is_nil(h.env[PROBE_GLOBAL])
  end)
end)
