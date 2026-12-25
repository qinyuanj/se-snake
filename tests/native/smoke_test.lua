local dkjson = require("dkjson")
local smoke = require("tools.smoke")
local fake = require("tests.native.playtest_fake")

local has_arg = fake.has_arg
local arg_value = fake.arg_value

local function called_play(calls, action)
  for _, argv in ipairs(calls.argv) do
    if has_arg(argv, "play") and has_arg(argv, action) then return true end
  end
  return false
end

local function count_exec(calls, platform)
  local n = 0
  for _, entry in ipairs(calls.exec) do
    if entry.platform == platform and entry.file == nil then n = n + 1 end
  end
  return n
end

local function all_logs(calls)
  return table.concat(calls.logs, "\n")
end

local function report_of(calls)
  local body = calls.files["D:/fake/repo/evidence/playtest-20261224-160000/report.json"]
  assert.is_string(body, "应落盘结构化 JSON 报告")
  local value = dkjson.decode(body)
  assert.is_table(value)
  return value
end

describe("实机试玩冒烟 smoke 快速门禁", function()
  it("帮助退出 0 含用法与新参数说明，非法参数与互斥冲突退出 2", function()
    assert.are.equal(0, smoke.main({ "--help" }, {}))
    assert.are.equal(0, smoke.main({ "-h" }, {}))
    assert.matches("用法", smoke.usage())
    assert.matches("--allow%-warnings", smoke.usage())
    assert.matches("--expect%-mode", smoke.usage())
    assert.matches("--release%-check", smoke.usage())
    assert.matches("--tier", smoke.usage())
    for _, args in ipairs({
      { "--unknown" }, { "--timeout" }, { "--timeout", "0" }, { "--timeout", "-2" },
      { "--timeout", "abc" }, { "--timeout", "inf" }, { "--timeout", "nan" },
      { "--tier", "unsupported-tier" }, { "--tier" }, { "--expect-mode", "staging" }, { "--expect-mode" },
      { "--tier", "core", "--expect-mode", "prod" },
      { "--tier", "quick", "--tier", "core" }, { "--expect-mode", "dev", "--expect-mode", "prod" },
    }) do
      local opts, err = smoke.parse_args(args)
      assert.is_nil(opts, "非法参数不应解析成功: " .. table.concat(args, " "))
      assert.is_string(err)
      assert.are.equal(2, smoke.main(args, {}))
    end
    local defaults = smoke.parse_args({})
    assert.are.equal(120, defaults.timeout)
    assert.is_false(defaults.no_restart)
    assert.is_false(defaults.allow_warnings)
    assert.is_false(defaults.release_check)
    assert.are.equal("quick", defaults.tier)
    assert.is_nil(defaults.expect_mode)
    local core_dev = smoke.parse_args({ "--tier", "core", "--expect-mode", "dev", "--release-check" })
    assert.is_table(core_dev)
    assert.are.equal("core", core_dev.tier)
    assert.is_true(core_dev.release_check)
  end)

  it("editor-cli 定位失败时退出 3", function()
    local deps = fake.make({ locate_missing = true })
    assert.are.equal(3, smoke.run(deps, { timeout = 2 }))
  end)

  it("默认重启进行中试玩，挂载、tick 增长、双端模式一致与错误告警双零时退出 0 并写报告", function()
    local deps, calls = fake.make({
      initial_status = { in_game_runtime = true, editor_state = "playing", play_session = "old-s" },
      ready_status = { in_game_runtime = true, editor_state = "playing", play_session = "new-s" },
      ticks = { 100, 105 },
    })
    assert.are.equal(0, smoke.run(deps, { timeout = 5 }))
    assert.is_true(called_play(calls, "restart"))
    assert.is_false(called_play(calls, "start"))
    assert.are.same({ 1000 }, calls.sleeps)
    assert.are.equal(4, count_exec(calls, "client"))
    assert.are.equal(1, count_exec(calls, "server"))
    assert.are.equal(1, #calls.traces)
    assert.are.equal("new-s", arg_value(calls.traces[1], "--play-session"))
    assert.are.equal(0, calls.stops, "默认 quick 档位向后兼容基线契约：只检不停")
    local logs = all_logs(calls)
    assert.is_truthy(logs:find("客户端挂载检查通过", 1, true), logs)
    assert.is_truthy(logs:find("实机试玩冒烟通过", 1, true), logs)
    local report = report_of(calls)
    assert.are.equal("se-snake100.smoke-report/v1", report.schema)
    assert.are.equal("quick", report.tier)
    assert.are.equal("new-s", report.play_session)
    assert.is_true(report.ok)
    assert.are.equal(0, report.summary.errorCount)
    assert.are.equal(0, report.summary.warningCount)
    assert.is_true(report.mode.server_gm_enabled)
    assert.is_true(report.mode.client_gm_enabled)
  end)

  it("默认 quick 始终只检不停：复用会话与本轮启动会话均不自动 play stop", function()
    local running_deps, running_calls = fake.make({
      initial_status = { in_game_runtime = true, editor_state = "playing", play_session = "reuse-s" },
    })
    assert.are.equal(0, smoke.run(running_deps, smoke.parse_args({ "--no-restart", "--timeout", "5" })))
    assert.is_false(called_play(running_calls, "restart"))
    assert.is_false(called_play(running_calls, "start"))
    assert.are.equal(0, running_calls.stops)
    assert.are.equal("reuse-s", arg_value(running_calls.traces[1], "--play-session"))

    local idle_deps, idle_calls = fake.make({
      initial_status = { in_game_runtime = false, editor_state = "idle", play_session = "stale-s" },
    })
    assert.are.equal(0, smoke.run(idle_deps, smoke.parse_args({ "--no-restart" })))
    assert.is_true(called_play(idle_calls, "start"))
    assert.are.equal(0, idle_calls.stops, "quick 档即使由本轮启动也不在结束时自动停止")

    local quick_deps, quick_calls = fake.make({})
    assert.are.equal(0, smoke.run(quick_deps, smoke.parse_args({ "--tier", "quick", "--timeout", "5" })))
    assert.are.equal(0, quick_calls.stops)
  end)

  it("客户端 view 或 input 任一未挂载时退出 1 且不进入 tick、模式与日志检查", function()
    for _, state in ipairs({ { view_missing = true }, { input_missing = true } }) do
      local deps, calls = fake.make(state)
      assert.are.equal(1, smoke.run(deps, { timeout = 2 }))
      assert.are.equal(4, count_exec(calls, "client"))
      assert.are.equal(0, count_exec(calls, "server"))
      assert.are.equal(0, #calls.traces)
      assert.are.same({ 500, 500, 500 }, calls.sleeps)
      local logs = all_logs(calls)
      assert.is_truthy(logs:find("客户端未挂载", 1, true), logs)
      assert.is_nil(logs:find("latest_tick", 1, true), logs)
    end
  end)

  it("进入 playing 后客户端延迟挂载时轮询至挂载完成再通过", function()
    local deps, calls = fake.make({ mount_failures = 3, ticks = { 100, 130 } })
    assert.are.equal(0, smoke.run(deps, { timeout = 5 }))
    assert.are.equal(7, count_exec(calls, "client"))
    assert.are.same({ 500, 500, 500, 1000 }, calls.sleeps)
  end)

  it("latest_tick 不增长时退出 1", function()
    local deps, calls = fake.make({ ticks = { 42, 42 } })
    assert.are.equal(1, smoke.run(deps, { timeout = 2 }))
    assert.are.equal(0, #calls.traces)
    assert.are.equal(0, calls.stops)
  end)

  it("log trace 错误非零或查询非零退出码时退出 1", function()
    local deps, calls = fake.make({ error_count = 2 })
    assert.are.equal(1, smoke.run(deps, { timeout = 2 }))
    assert.is_truthy(all_logs(calls):find("log trace 存在错误", 1, true))
    local trace_fail_deps = fake.make({ trace_exit = 4 })
    assert.are.equal(1, smoke.run(trace_fail_deps, { timeout = 2 }))
  end)

  it("告警非零默认失败且 exit 1，--allow-warnings 放行但打印告警条数与每条明细，错误仍零容忍", function()
    local warns = {
      { message = "皮肤回退告警", rule = "skin_fallback" },
      { message = "外部音频降级", code = "W42" },
    }
    local default_deps, default_calls = fake.make({ warning_count = 2, warnings = warns })
    assert.are.equal(1, smoke.run(default_deps, { timeout = 5 }))
    assert.is_truthy(all_logs(default_calls):find("告警", 1, true))

    local allow_opts = assert(smoke.parse_args({ "--allow-warnings", "--timeout", "5" }))
    local allow_deps, allow_calls = fake.make({ warning_count = 2, warnings = warns })
    assert.are.equal(0, smoke.run(allow_deps, allow_opts))
    local logs = all_logs(allow_calls)
    assert.is_truthy(logs:find("皮肤回退告警", 1, true), logs)
    assert.is_truthy(logs:find("外部音频降级", 1, true), logs)
    assert.is_truthy(logs:find("2", 1, true), logs)
    local report = report_of(allow_calls)
    assert.are.equal(2, report.summary.warningCount)

    local both_deps = fake.make({ warning_count = 2, warnings = warns, error_count = 1 })
    assert.are.equal(1, smoke.run(both_deps, allow_opts))
  end)

  it("log trace 缺少 warningCount 时失败关闭而非默认零告警", function()
    local deps, calls = fake.make({})
    local base_capture = deps.capture_split
    deps.capture_split = function(spec)
      local code, out, err = base_capture(spec)
      if has_arg(spec.argv, "trace") and code == 0 then
        return 0, dkjson.encode({ success = true, summary = { errorCount = 0 }, errors = {} }), ""
      end
      return code, out, err
    end
    assert.are.equal(1, smoke.run(deps, { timeout = 2 }))
    assert.is_truthy(all_logs(calls):find("warningCount", 1, true))
  end)

  it("双端 GM_ENABLED 不一致、非布尔返回或不符合 --expect-mode 时退出 1", function()
    for _, pair in ipairs({ { true, false }, { false, true } }) do
      local deps = fake.make({ server_gm = pair[1], client_gm = pair[2] })
      assert.are.equal(1, smoke.run(deps, { timeout = 5 }))
    end
    local non_bool_deps = fake.make({
      exec_hook = function(code, platform)
        if code:find("DevConfig", 1, true) and code:find("GM_ENABLED", 1, true) and platform == "server" then
          return true, 0, dkjson.encode({ success = true, execution_mode = "sync_eval", result = "true" })
        end
        return false
      end,
    })
    assert.are.equal(1, smoke.run(non_bool_deps, { timeout = 5 }))

    local expect_dev_deps = fake.make({ server_gm = true, client_gm = true })
    assert.are.equal(0, smoke.run(expect_dev_deps, smoke.parse_args({ "--expect-mode", "dev", "--timeout", "5" })))
    local expect_dev_mismatch = fake.make({ server_gm = true, client_gm = true })
    assert.are.equal(1, smoke.run(expect_dev_mismatch, { timeout = 5, expect_mode = "prod" }))
  end)

  it("quick 超时未进入 playing 时退出 1 且不自动 play stop（与基线一致）", function()
    local deps, calls = fake.make({
      initial_status = { in_game_runtime = false, editor_state = "idle", play_session = "old" },
      ready_status = { in_game_runtime = true, editor_state = "loading", play_session = "new" },
    })
    assert.are.equal(1, smoke.run(deps, { timeout = 2 }))
    assert.are.equal(0, calls.stops)
    assert.are.equal(0, #calls.traces)
  end)

  it("stop_play 闭环核实 idle/edit_mode：OUTCOME_UNKNOWN 后轮询确认，未真正退出则判失败", function()
    local pass_pages = { {
      matches = { "[TEST:BEGIN] core_live_playtest", "[TEST:END] core_live_playtest | passed=4 failed=0" },
      cursor = { fileIdentity = "f", offset = 10 },
    } }
    local ok_unknown, ok_unknown_calls = fake.make({
      stop_unknown = true, stop_unknown_completes = true, grep_pages = pass_pages,
    })
    assert.are.equal(0, smoke.run(ok_unknown, smoke.parse_args({ "--tier", "core", "--timeout", "5" })))
    assert.are.equal(1, ok_unknown_calls.stops)
    assert.is_true(report_of(ok_unknown_calls).stop_ok)

    local stuck_unknown, stuck_unknown_calls = fake.make({
      stop_unknown = true, grep_pages = pass_pages,
    })
    assert.are.equal(1, smoke.run(stuck_unknown, smoke.parse_args({ "--tier", "core", "--timeout", "2" })))
    assert.is_false(report_of(stuck_unknown_calls).stop_ok)

    local stuck_exit0, stuck_exit0_calls = fake.make({
      stop_stuck_in_game = true, grep_pages = pass_pages,
    })
    assert.are.equal(1, smoke.run(stuck_exit0, smoke.parse_args({ "--tier", "core", "--timeout", "2" })))
    assert.is_false(report_of(stuck_exit0_calls).stop_ok)
  end)

  it("play restart 命令显式携带至少 30 秒的 --timeout 预算", function()
    local deps, calls = fake.make({})
    assert.are.equal(0, smoke.run(deps, { timeout = 5 }))
    local timeout_value = tonumber(arg_value(calls.play_argv, "--timeout"))
    assert.is_true(timeout_value ~= nil and timeout_value >= 30)
  end)

  it("play restart 返回 OUTCOME_UNKNOWN 时轮询确认新会话，一直停在旧会话则失败", function()
    local deps, calls = fake.make({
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
    assert.are.equal("new", arg_value(calls.traces[1], "--play-session"))

    local stuck_deps, stuck_calls = fake.make({
      initial_status = { in_game_runtime = true, editor_state = "playing", play_session = "old" },
      play_unknown = true,
      ready_status = { in_game_runtime = true, editor_state = "playing", play_session = "old" },
    })
    assert.are.equal(1, smoke.run(stuck_deps, { timeout = 3 }))
    assert.are.equal(0, #stuck_calls.exec)
    assert.is_truthy(all_logs(stuck_calls):find("仍在旧会话", 1, true))
  end)

  it("play 命令确定性失败时直接退出 1", function()
    local deps, calls = fake.make({ play_exit = 1 })
    assert.are.equal(1, smoke.run(deps, { timeout = 5 }))
    assert.are.equal(0, #calls.exec)
    assert.are.equal(0, #calls.traces)
  end)

  it("quick --screenshot 在停止试玩前抓图并校验 PNG 落盘，抓图失败返回 1", function()
    local deps, calls = fake.make({})
    assert.are.equal(0, smoke.run(deps, { timeout = 5, screenshot = true }))
    assert.are.equal(1, #calls.screenshots)
    local shot_argv = calls.screenshots[1]
    assert.is_true(has_arg(shot_argv, "--raw"))
    assert.is_true(has_arg(shot_argv, "--json"))
    assert.are.equal("30", arg_value(shot_argv, "--timeout"))
    local report = report_of(calls)
    assert.are.equal(1, #report.screenshots)

    local fail_deps = fake.make({ shot_fail_times = 5 })
    assert.are.equal(1, smoke.run(fail_deps, { timeout = 5, screenshot = true }))
    local missing_deps = fake.make({ shot_no_file = true })
    assert.are.equal(1, smoke.run(missing_deps, { timeout = 5, screenshot = true }))
  end)
end)
