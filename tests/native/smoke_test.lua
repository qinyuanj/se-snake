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
  local calls = { argv = {}, sleeps = {}, logs = {}, ticks = 0, status = 0 }
  local ticks = state.ticks or { 10, 12 }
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
        local value = state.statuses and state.statuses[calls.status]
        value = value or state.ready_status
          or { in_game_runtime = true, editor_state = "playing" }
        if calls.status == 1 and state.initial_status then value = state.initial_status end
        return 0, encode(value), ""
      end
      if has_arg(argv, "play") then
        return state.play_exit or 0, encode({ ok = state.play_exit == nil }), ""
      end
      if has_arg(argv, "exec") then
        local code_text = argv[#argv]
        if code_text:find("input()", 1, true) then
          local mounted = state.mount_ok
          if mounted == nil then mounted = true end
          return 0, encode({ success = true, execution_mode = "sync_eval", result = mounted }), ""
        end
        calls.ticks = calls.ticks + 1
        local tick = ticks[calls.ticks] or ticks[#ticks]
        return 0, encode({ success = true, execution_mode = "sync_eval", result = tick }), ""
      end
      if has_arg(argv, "trace") then
        local count = state.error_count or 0
        return 0, encode({ success = true, summary = { errorCount = count },
          errors = count == 0 and {} or { { message = "boom" } } }), ""
      end
      error("未预期的命令：" .. table.concat(argv, " "))
    end,
  }
  return deps, calls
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

  it("客户端未挂载时退出 1", function()
    local deps = make_fake({ mount_ok = false })
    assert.are.equal(1, smoke.run(deps, { timeout = 2 }))
  end)

  it("latest_tick 不增长时退出 1", function()
    local deps = make_fake({ ticks = { 42, 42 } })
    assert.are.equal(1, smoke.run(deps, { timeout = 2 }))
  end)

  it("log trace 有错误时退出 1", function()
    local deps = make_fake({ error_count = 2 })
    assert.are.equal(1, smoke.run(deps, { timeout = 2 }))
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
end)
