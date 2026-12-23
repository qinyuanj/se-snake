local dkjson = require("dkjson")
local smoke = require("tools.smoke")

local function encode(value)
  return dkjson.encode(value)
end

local function has_arg(argv, expected)
  for _, value in ipairs(argv) do
    if value == expected then return true end
  end
  return false
end

local function make_fake(state)
  state = state or {}
  local calls = { argv = {}, exec = {}, sleeps = {}, logs = {}, status = 0, trace_count = 0 }
  local ticks = state.ticks or { 10, 12 }
  local tick_reads = 0
  local view_node = setmetatable({}, {
    __index = function(_, key)
      if key == "latest_tick" then
        tick_reads = tick_reads + 1
        return ticks[math.min(tick_reads, #ticks)]
      end
      return nil
    end,
  })
  local view_calls = 0
  local input_node = {}
  local bootstrap = {
    view = function()
      view_calls = view_calls + 1
      if state.view_missing then return nil end
      if view_calls <= (state.mount_failures or 0) then return nil end
      return view_node
    end,
    input = function()
      if view_calls <= (state.mount_failures or 0) then return nil end
      if state.input_missing then return nil end
      return input_node
    end,
  }
  local deps = {
    locate = function()
      if state.locate_missing then return nil, "找不到 editor-cli" end
      return "C:/fake/editor-cli.exe"
    end,
    sleep = function(ms) calls.sleeps[#calls.sleeps + 1] = ms end,
    log = function(message) calls.logs[#calls.logs + 1] = message end,
    capture_split = function(spec)
      local argv = spec.argv
      calls.argv[#calls.argv + 1] = argv
      if has_arg(argv, "status") then
        calls.status = calls.status + 1
        local status_index = calls.status - (state.initial_status and 1 or 0)
        local value = state.statuses and state.statuses[status_index]
        value = value or state.ready_status
          or { in_game_runtime = true, editor_state = "playing" }
        if calls.status == 1 and state.initial_status then value = state.initial_status end
        return 0, encode(value), ""
      end
      if has_arg(argv, "play") then
        calls.play_argv = argv
        if state.play_unknown then
          return 1, encode({
            ok = false,
            outcome_certainty = "indeterminate",
            error = { code = "OUTCOME_UNKNOWN", message = "Timeout waiting for response to get_status after 5s" },
          }), ""
        end
        return state.play_exit or 0, encode({ ok = state.play_exit == nil }), ""
      end
      if has_arg(argv, "exec") then
        local code_text = argv[#argv]
        local platform
        for index, value in ipairs(argv) do
          if value == "--platform" then platform = argv[index + 1] end
        end
        calls.exec[#calls.exec + 1] = { argv = argv, platform = platform }
        if platform ~= "client" then
          return 1, encode({ success = false, error = "非客户端平台" }), ""
        end
        local chunk, load_err = load(code_text, "smoke_client_probe", "t", {
          require = function(module_name)
            if module_name ~= "client.gate.api" then
              error("探针意外 require: " .. tostring(module_name))
            end
            return { Bootstrap = bootstrap }
          end,
        })
        if not chunk then
          return 0, encode({ success = false, error = tostring(load_err) }), ""
        end
        local ok, result = pcall(chunk)
        if not ok then
          return 0, encode({ success = false, error = tostring(result) }), ""
        end
        return 0, encode({ success = true, execution_mode = "sync_eval", result = result }), ""
      end
      if has_arg(argv, "trace") then
        calls.trace_count = calls.trace_count + 1
        local count = state.error_count or 0
        return 0, encode({ success = true, summary = { errorCount = count },
          errors = count == 0 and {} or { { message = "boom" } } }), ""
      end
      error("未预期的命令：" .. table.concat(argv, " "))
    end,
  }
  return deps, calls
end

local function assert_client_execs(calls, expected_count)
  assert.are.equal(expected_count, #calls.exec)
  for _, entry in ipairs(calls.exec) do
    assert.are.equal("client", entry.platform, "客户端探针必须传 --platform client")
    assert.is_true(has_arg(entry.argv, "--json"))
  end
end

local function called_play(calls, action)
  for _, argv in ipairs(calls.argv) do
    if has_arg(argv, "play") and has_arg(argv, action) then return true end
  end
  return false
end

describe("实机试玩冒烟 smoke", function()
  it("帮助退出 0，非法参数与缺失超时值退出 2", function()
    assert.are.equal(0, smoke.main({ "--help" }, {}))
    assert.are.equal(0, smoke.main({ "-h" }, {}))
    assert.are.equal(2, smoke.main({ "--unknown" }, {}))
    assert.are.equal(2, smoke.main({ "--timeout" }, {}))
    assert.are.equal(2, smoke.main({ "--timeout", "0" }, {}))
    assert.are.equal(2, smoke.main({ "--timeout", "abc" }, {}))
  end)

  it("editor-cli 定位失败时退出 3", function()
    local deps = make_fake({ locate_missing = true })
    assert.are.equal(3, smoke.run(deps, { timeout = 2 }))
  end)

  it("默认重启进行中的试玩，双端就绪、tick 增长且日志零错误时退出 0", function()
    local deps, calls = make_fake({
      initial_status = { in_game_runtime = true, editor_state = "playing" },
      ticks = { 100, 105 },
    })
    assert.are.equal(0, smoke.run(deps, { timeout = 5 }))
    assert.is_true(called_play(calls, "restart"))
    assert.is_false(called_play(calls, "start"))
    assert.are.same({ 1000 }, calls.sleeps)
    assert_client_execs(calls, 3)
    assert.are.equal(1, calls.trace_count)
    local logs = table.concat(calls.logs, "\n")
    assert.is_truthy(logs:find("客户端挂载检查通过", 1, true), logs)
    assert.is_truthy(logs:find("实机试玩冒烟通过", 1, true), logs)
  end)

  it("--no-restart 在运行中不重启、未运行时改为 play start", function()
    local running_deps, running_calls = make_fake({
      initial_status = { in_game_runtime = true, editor_state = "playing" },
    })
    local code = smoke.run(running_deps, smoke.parse_args({ "--no-restart", "--timeout", "5" }))
    assert.are.equal(0, code)
    assert.is_false(called_play(running_calls, "restart"))
    assert.is_false(called_play(running_calls, "start"))

    local idle_deps, idle_calls = make_fake({
      initial_status = { in_game_runtime = false, editor_state = "idle" },
    })
    assert.are.equal(0, smoke.run(idle_deps, smoke.parse_args({ "--no-restart" })))
    assert.is_true(called_play(idle_calls, "start"))
  end)

  it("客户端 view 或 input 任一未挂载时退出 1 且不进入 tick 与日志检查", function()
    for _, state in ipairs({ { view_missing = true }, { input_missing = true } }) do
      local deps, calls = make_fake(state)
      assert.are.equal(1, smoke.run(deps, { timeout = 2 }))
      assert_client_execs(calls, 4)
      assert.are.equal(0, calls.trace_count)
      assert.are.same({ 500, 500, 500 }, calls.sleeps)
      local logs = table.concat(calls.logs, "\n")
      assert.is_truthy(logs:find("客户端未挂载", 1, true), logs)
      assert.is_nil(logs:find("latest_tick", 1, true), logs)
      assert.is_nil(logs:find("log trace 检查通过", 1, true), logs)
    end
  end)

  it("进入 playing 后客户端延迟挂载时轮询等待至挂载完成再通过", function()
    local deps, calls = make_fake({ mount_failures = 3, ticks = { 100, 130 } })
    assert.are.equal(0, smoke.run(deps, { timeout = 5 }))
    assert_client_execs(calls, 6)
    assert.are.same({ 500, 500, 500, 1000 }, calls.sleeps)
    assert.are.equal(1, calls.trace_count)
    local logs = table.concat(calls.logs, "\n")
    assert.is_truthy(logs:find("客户端挂载检查通过", 1, true), logs)
    assert.is_truthy(logs:find("实机试玩冒烟通过", 1, true), logs)
  end)

  it("latest_tick 不增长时退出 1", function()
    local deps, calls = make_fake({ ticks = { 42, 42 } })
    assert.are.equal(1, smoke.run(deps, { timeout = 2 }))
    assert_client_execs(calls, 3)
    assert.are.equal(0, calls.trace_count)
    local logs = table.concat(calls.logs, "\n")
    assert.is_truthy(logs:find("latest_tick 未增长", 1, true), logs)
    assert.is_nil(logs:find("log trace 检查通过", 1, true), logs)
  end)

  it("log trace 有错误时退出 1", function()
    local deps, calls = make_fake({ error_count = 2 })
    assert.are.equal(1, smoke.run(deps, { timeout = 2 }))
    assert_client_execs(calls, 3)
    assert.are.equal(1, calls.trace_count)
    local logs = table.concat(calls.logs, "\n")
    assert.is_truthy(logs:find("log trace 存在错误", 1, true), logs)
  end)

  it("超时未进入 playing 时退出 1", function()
    local deps = make_fake({
      statuses = {
        { in_game_runtime = false, editor_state = "idle" },
        { in_game_runtime = true, editor_state = "loading" },
        { in_game_runtime = true, editor_state = "loading" },
        { in_game_runtime = true, editor_state = "loading" },
      },
      ready_status = { in_game_runtime = true, editor_state = "loading" },
    })
    assert.are.equal(1, smoke.run(deps, { timeout = 2 }))
  end)

  it("play restart 命令显式携带足够的 --timeout 预算", function()
    local deps, calls = make_fake({})
    assert.are.equal(0, smoke.run(deps, { timeout = 5 }))
    assert.is_true(called_play(calls, "restart"))
    assert.is_true(has_arg(calls.play_argv, "--timeout"))
    local value
    for i, v in ipairs(calls.play_argv) do
      if v == "--timeout" then value = tonumber(calls.play_argv[i + 1]) end
    end
    assert.is_truthy(value and value >= 30, "play --timeout 应至少覆盖 15 秒 stop 预算")
  end)

  it("play restart 返回 OUTCOME_UNKNOWN 时轮询确认状态切换与新会话", function()
    local deps, calls = make_fake({
      initial_status = { in_game_runtime = true, editor_state = "playing", play_session = "old" },
      play_unknown = true,
      statuses = {
        { in_game_runtime = true, editor_state = "playing", play_session = "old" },
        { in_game_runtime = false, editor_state = "idle", play_session = "old" },
        { in_game_runtime = true, editor_state = "playing", play_session = "new" },
      },
      ready_status = { in_game_runtime = true, editor_state = "playing", play_session = "new" },
      ticks = { 10, 40 },
    })
    assert.are.equal(0, smoke.run(deps, { timeout = 5 }))
    assert.are.equal(4, calls.status, "应依次观察到初始旧会话、轮询旧会话、idle、新会话")
    local logs = table.concat(calls.logs, "\n")
    assert.is_truthy(logs:find("实机试玩冒烟通过", 1, true), logs)
  end)

  it("play restart 返回 OUTCOME_UNKNOWN 且一直停在旧会话时退出 1", function()
    local deps, calls = make_fake({
      initial_status = { in_game_runtime = true, editor_state = "playing", play_session = "old" },
      play_unknown = true,
      ready_status = { in_game_runtime = true, editor_state = "playing", play_session = "old" },
      ticks = { 10, 40 },
    })
    assert.are.equal(1, smoke.run(deps, { timeout = 3 }))
    assert.are.equal(4, calls.status)
    assert.are.equal(0, #calls.exec)
    assert.are.equal(0, calls.trace_count)
    local logs = table.concat(calls.logs, "\n")
    assert.is_truthy(logs:find("仍在旧会话", 1, true), logs)
  end)

  it("play 命令确定性失败时直接退出 1", function()
    local deps, calls = make_fake({ play_exit = 1 })
    assert.are.equal(1, smoke.run(deps, { timeout = 5 }))
    assert.are.equal(0, #calls.exec)
    assert.are.equal(0, calls.trace_count)
  end)
end)
