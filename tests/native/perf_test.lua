local dkjson = require("dkjson")
local perf = require("tools.perf")
local runner = require("tools.perf_runner")

local function sample_opts()
  return {
    action = "sample",
    timeout = 1,
    window = 0.1,
    layout_s = 0.001,
    tier = 1,
    roster = "npc",
    mode = "default",
    viewport = "1280x720",
    seed_color = 3,
    tag = "baseline",
    keep_open = false,
    no_final_screenshot = false,
  }
end

local function make_host(calls, failure)
  local state = { playing = false, stopped = false, tick_reads = 0 }
  local host = {}
  function host.query_status()
    calls[#calls + 1] = "status"
    if state.playing and not state.stopped then
      return { in_game_runtime = true, editor_state = "playing", edit_mode = false, play_session = "ps-1" }
    end
    return { in_game_runtime = false, editor_state = "idle", edit_mode = true, play_session = state.session or "ps-0" }
  end
  function host.call_cli(_, _, tail)
    calls[#calls + 1] = table.concat(tail, " ")
    if tail[1] == "play" and tail[2] == "start" then
      state.playing = true
      state.stopped = false
      state.session = "ps-1"
    end
    return 0, '{"ok":true}', ""
  end
  function host.is_outcome_unknown() return false end
  function host.wait_until_playing()
    calls[#calls + 1] = "wait_playing"
    return state.playing and "ps-1" or nil
  end
  function host.wait_until_mounted()
    calls[#calls + 1] = "mounted"
    return failure ~= "mount"
  end
  function host.sample_tick()
    state.tick_reads = state.tick_reads + 1
    calls[#calls + 1] = "tick"
    return 10 + state.tick_reads * 2
  end
  function host.exec_platform(_, _, platform, code, file_path)
    calls[#calls + 1] = "exec_file:" .. tostring(file_path)
    if platform == "editor" then
      calls[#calls + 1] = "viewport"
      assert.is_not_nil(code:find("SetViewSize(1280, 720)", 1, true))
      return "free|1280|720"
    end
    if code:find("select_color", 1, true) then
      calls[#calls + 1] = "prepare"
      return true
    end
    if code:find("configured_npc_target", 1, true) then
      calls[#calls + 1] = "scenario"
      return { actual_players = 1, configured_npc_target = 50, tick_rate = 30 }
    end
    if code:find("BEGIN", 1, true) then
      calls[#calls + 1] = platform .. "_start"
      return { ok = true, token = "perf-ps-1" }
    end
    if code:find("END", 1, true) then
      calls[#calls + 1] = platform .. "_stop"
      local result = {
        token = "perf-ps-1",
        samples = { 30, 32, 31 },
        elapsed_s = 0.093,
        invalid_count = 0,
        overflow = false,
        disconnected = true,
      }
      if platform == "server" then
        result.work = { player_start = 1, player_mid = 1, player_end = 1 }
        if failure == "probe" then result.probe_error = "server probe failed" end
      else
        result.work = {
          max_npcs = 50,
          local_observation_count = 4,
          local_seen_count = failure == "death" and 3 or 4,
          local_missing_count = 0,
          tick_first_half_advances = 1,
          tick_second_half_advances = 1,
        }
        if failure == "death" then
          result.work.local_missing_count = 1
          result.work.local_present = false
        end
      end
      return result
    end
    calls[#calls + 1] = platform .. "_cleanup"
    return true
  end
  function host.read_trace()
    calls[#calls + 1] = "trace"
    if failure == "logs" then
      return { errorCount = 1, warningCount = 0, errors = { { message = "boom" } }, warnings = {} }
    end
    return { errorCount = 0, warningCount = 0, errors = {}, warnings = {} }
  end
  function host.capture_screenshot(_, _, dir, _, report)
    calls[#calls + 1] = "screenshot"
    local path = dir .. "/final.png"
    report.screenshots[#report.screenshots + 1] = path
    return true, { path = path, width = 1280, height = 720, bytes = 100 }
  end
  function host.stop_play()
    calls[#calls + 1] = "stop"
    state.stopped = failure ~= "stop"
    return failure ~= "stop"
  end
  return host
end

local function make_deps(failure)
  local calls, files = {}, {}
  local deps = {
    host = make_host(calls, failure),
    calls = calls,
    files = files,
    locate = function()
      if failure == "locate" then return nil, "missing" end
      return "C:/fake/editor-cli.exe"
    end,
    sleep = function() end,
    log = function() end,
    now = function() return "20261225-230000" end,
    repo_root = "D:/fake/repo",
    ensure_dir = function() return true end,
    write_file = function(path, body) files[path] = body; return true end,
    read_file = function(path) return files[path] end,
    file_size = function() return nil end,
    path_exists = function() return false end,
  }
  return deps
end

local function decode_report(deps, path)
  local body = deps.files[path]
  assert.is_string(body)
  return dkjson.decode(body)
end

local function assert_order(calls, first, second)
  local first_index, second_index
  for i, value in ipairs(calls) do
    if value == first and first_index == nil then first_index = i end
    if value == second and second_index == nil then second_index = i end
  end
  assert.is_number(first_index, "缺少步骤 " .. first)
  assert.is_number(second_index, "缺少步骤 " .. second)
  assert.is_true(first_index < second_index, first .. " 应先于 " .. second)
end

local function valid_report(session, tag, p95)
  local function side(value)
    return {
      metric = "callback_interval_ms",
      disconnected = true,
      invalid_count = 0,
      overflow = false,
      interval = {
        n = 3, mean_ms = value, p50_ms = value, p95_ms = value,
        p99_ms = value, max_ms = value, long_count = 0, long_ratio = 0,
      },
    }
  end
  return {
    schema = "se-snake100.perf-run/v1",
    status = "valid",
    play_session = session,
    build = { commit = tag },
    env = { channel = "editor", machine = "test" },
    scenario = { humans = { target = 1, actual = 1 }, npcs = { target = 50, actual = 50 } },
    plan = { window_s = 30, viewport = "1280x720", tag = tag },
    runtime = { viewport = "1280x720", tick_rate = 30, tick_before = 1, tick_after = 900 },
    server = side(p95),
    client = side(p95),
  }
end

describe("tools.perf 参数边界", function()
  it("sample 默认值、显式参数与非法参数符合 CLI 契约", function()
    local defaults = perf.parse_args({ "sample" })
    assert.are.equal(60, defaults.window)
    assert.are.equal(1, defaults.tier)
    assert.are.equal("1280x720", defaults.viewport)
    local parsed = perf.parse_args({
      "sample", "--window", "30", "--tier", "49", "--roster", "human",
      "--mode", "blitz", "--viewport", "4x3", "--seed-color", "5", "--tag", "candidate",
    })
    assert.are.equal(30, parsed.window)
    assert.are.equal(49, parsed.tier)
    assert.are.equal("human", parsed.roster)
    assert.are.equal("blitz", parsed.mode)
    assert.are.equal("4x3", parsed.viewport)
    assert.are.equal(5, parsed.seed_color)
    assert.are.equal("candidate", parsed.tag)
    assert.is_nil(perf.parse_args({ "sample", "--unknown" }))
    assert.is_nil(perf.parse_args({ "sample", "--window", "0" }))
    assert.is_nil(perf.parse_args({ "sample", "--tier", "50" }))
    assert.is_nil(perf.parse_args({ "unknown" }))
  end)

  it("compare 支持重复与逗号列表且要求双侧输入", function()
    local parsed = perf.parse_args({
      "compare", "--baseline", "a.json,b.json", "--baseline", "c.json",
      "--candidate", "d.json,e.json", "--output", "out",
    })
    assert.are.same({ "a.json", "b.json", "c.json" }, parsed.baseline)
    assert.are.same({ "d.json", "e.json" }, parsed.candidate)
    assert.are.equal("out", parsed.output)
    assert.is_nil(perf.parse_args({ "compare", "--baseline", "a.json" }))
  end)

  it("sample 支持 --editor-instance 且为空时拒绝", function()
    local parsed = perf.parse_args({ "sample", "--editor-instance", "19859" })
    assert.are.equal("19859", parsed.editor_instance)
    assert.is_nil(perf.parse_args({ "sample", "--editor-instance", "" }))
    assert.is_nil(perf.parse_args({ "sample", "--editor-instance" }))
  end)
end)

describe("tools.perf_runner 目标实例定向", function()
  it("call_cli 仅在指定实例时前置 --editor-instance", function()
    local runner_host = require("tools.smoke").create_perf_host()
    local captured = {}
    local deps = {
      capture_split = function(spec)
        captured[#captured + 1] = spec.argv
        return 0, '{"ok":true}', ""
      end,
    }
    runner_host.call_cli(deps, "C:/fake/editor-cli.exe", { "--json", "status" })
    assert.are.same({ "C:/fake/editor-cli.exe", "--json", "status" }, captured[1])

    deps.editor_instance = "19859"
    runner_host.call_cli(deps, "C:/fake/editor-cli.exe", { "play", "start", "--json" })
    assert.are.same({
      "C:/fake/editor-cli.exe", "--editor-instance", "19859", "play", "start", "--json",
    }, captured[2])
  end)

  it("默认 perf 宿主的状态、执行、日志与截图命令均定向 --editor-instance", function()
    local runner_host = require("tools.smoke").create_perf_host()
    local argvs, written = {}, {}
    local deps = {
      editor_instance = "19859",
      file_size = function(path) return written[path] and 128 or nil end,
      sleep = function() end,
      capture_split = function(spec)
        argvs[#argvs + 1] = spec.argv
        local tail = table.concat(spec.argv, " ")
        local out_idx
        for i, v in ipairs(spec.argv) do
          if v == "--output" then out_idx = i + 1 end
        end
        if out_idx then written[spec.argv[out_idx]] = true end
        if tail:find("exec", 1, true) then
          return 0, '{"ok":true,"result":12}', ""
        end
        if tail:find("trace", 1, true) then
          return 0, '{"ok":true,"summary":{"errorCount":0,"warningCount":0},"errors":[],"warnings":[]}', ""
        end
        if tail:find("screenshot", 1, true) then
          return 0, '{"ok":true,"width":1280,"height":720}', ""
        end
        return 0, '{"ok":true,"in_game_runtime":true,"editor_state":"playing","play_session":"ps-1"}', ""
      end,
    }
    assert.is_nil(runner_host.wait_until_playing(deps, "editor-cli", 1, "ps-1"))
    assert.are.equal("ps-1", runner_host.wait_until_playing(deps, "editor-cli", 1, "ps-0"))
    assert.are.equal(12, runner_host.sample_tick(deps, "editor-cli"))
    assert.are.equal(0, runner_host.read_trace(deps, "editor-cli", "ps-1").errorCount)
    local rep = { screenshots = {} }
    local shot_ok, shot = runner_host.capture_screenshot(deps, "editor-cli", "D:/fake/ev", "final", rep)
    assert.is_true(shot_ok)
    assert.are.equal("D:/fake/ev/final.png", shot.path)
    assert.are.same({ shot.path }, rep.screenshots)
    assert.are.equal(1280, shot.width)
    assert.are.equal(720, shot.height)
    assert.are.equal(128, shot.bytes)
    for _, argv in ipairs(argvs) do
      assert.are.same({ "editor-cli", "--editor-instance", "19859" },
        { argv[1], argv[2], argv[3] })
    end
  end)
end)

describe("tools.perf_runner 实机编排离线替身", function()
  it("成功样本保存双端统计、工作证明、日志、截图与停玩闭环", function()
    local deps = make_deps()
    local code = runner.run_sample(deps, sample_opts(), {})
    assert.are.equal(0, code)
    local path = "D:/fake/repo/evidence/perf-20261225-230000/report.json"
    local report = decode_report(deps, path)
    assert.are.equal("valid", report.status)
    assert.are.equal("ps-1", report.play_session)
    assert.are.equal("callback_interval_ms", report.server.metric)
    assert.are.equal(3, report.server.interval.n)
    assert.are.equal(3, report.client.interval.n)
    assert.are.equal(1, report.scenario.humans.actual)
    assert.are.equal(50, report.scenario.npcs.configured_target)
    assert.are.equal(0, report.trace.summary.errorCount)
    assert.is_true(report.stop_ok)
    assert.is_true(report.idle_confirmed)
    assert.are.same({}, report.failures)
    assert_order(deps.calls, "viewport", "play start --json --timeout 30")
    assert_order(deps.calls, "prepare", "server_start")
    assert_order(deps.calls, "server_start", "client_start")
    assert_order(deps.calls, "client_stop", "client_cleanup")
    assert_order(deps.calls, "trace", "screenshot")
    assert_order(deps.calls, "screenshot", "stop")
    assert.is_string(deps.files["D:/fake/repo/evidence/perf-20261225-230000/scripts/viewport.lua"])
    assert.is_string(deps.files["D:/fake/repo/evidence/perf-20261225-230000/scripts/server_start.lua"])
    assert.is_string(deps.files["D:/fake/repo/evidence/perf-20261225-230000/scripts/client_start.lua"])
  end)

  it("探针错误与日志错误均判无效且仍执行清理和停玩", function()
    for _, failure in ipairs({ "probe", "logs" }) do
      local deps = make_deps(failure)
      assert.are.equal(1, runner.run_sample(deps, sample_opts(), {}))
      local report = decode_report(deps, "D:/fake/repo/evidence/perf-20261225-230000/report.json")
      assert.are.equal("invalid", report.status)
      assert.is_true(#report.failures > 0)
      assert_order(deps.calls, "server_stop", "server_cleanup")
      assert_order(deps.calls, "trace", "stop")
    end
  end)

  it("窗口内阵亡并自动复活仍保留有效样本，只在全程未见本地实体时判无效", function()
    local revived = make_deps("death")
    assert.are.equal(0, runner.run_sample(revived, sample_opts(), {}))
    local report = decode_report(revived, "D:/fake/repo/evidence/perf-20261225-230000/report.json")
    assert.are.equal("valid", report.status)
    assert.are.same({}, report.failures)
    assert.are.equal(3, report.client.work.local_seen_count)
    assert.are.equal(1, report.client.work.local_missing_count)
  end)

  it("停玩未确认空闲时返回 1 并保存真实状态", function()
    local deps = make_deps("stop")
    assert.are.equal(1, runner.run_sample(deps, sample_opts(), {}))
    local report = decode_report(deps, "D:/fake/repo/evidence/perf-20261225-230000/report.json")
    assert.is_false(report.stop_ok)
    assert.is_false(report.idle_confirmed)
    assert.are.equal("playing", report.runtime.stop_status.editor_state)
  end)

  it("editor-cli 不可用返回 3，不伪造采样报告", function()
    local deps = make_deps("locate")
    assert.are.equal(3, runner.run_sample(deps, sample_opts(), {}))
    assert.is_nil(next(deps.files))
  end)

  it("compare 不访问编辑器，slower 是有效结论且返回 0", function()
    local deps = make_deps()
    local baseline, candidate = {}, {}
    for i = 1, 5 do
      baseline[i] = valid_report("base-" .. i, "baseline", 20)
      candidate[i] = valid_report("cand-" .. i, "candidate", 30)
      deps.files["base-" .. i .. ".json"] = dkjson.encode(baseline[i])
      deps.files["cand-" .. i .. ".json"] = dkjson.encode(candidate[i])
    end
    local code = runner.run_compare(deps, {
      action = "compare",
      baseline = { "base-1.json", "base-2.json", "base-3.json", "base-4.json", "base-5.json" },
      candidate = { "cand-1.json", "cand-2.json", "cand-3.json", "cand-4.json", "cand-5.json" },
    }, {})
    assert.are.equal(0, code)
    local report = decode_report(deps, "D:/fake/repo/evidence/perf-compare-20261225-230000/report.json")
    assert.are.equal("slower", report.verdict)
    assert.is_true(report.compatibility.ok)
    assert.is_nil(next(deps.calls))
  end)

  it("compare 配置不符时 inconclusive，不把工具完成误报为性能通过", function()
    local deps = make_deps()
    local baseline, candidate = {}, {}
    for i = 1, 5 do
      baseline[i] = valid_report("base-" .. i, "baseline", 20)
      candidate[i] = valid_report("cand-" .. i, "candidate", 20)
      candidate[i].runtime.tick_rate = 60
      deps.files["base-" .. i .. ".json"] = dkjson.encode(baseline[i])
      deps.files["cand-" .. i .. ".json"] = dkjson.encode(candidate[i])
    end
    assert.are.equal(0, runner.run_compare(deps, {
      action = "compare",
      baseline = { "base-1.json", "base-2.json", "base-3.json", "base-4.json", "base-5.json" },
      candidate = { "cand-1.json", "cand-2.json", "cand-3.json", "cand-4.json", "cand-5.json" },
    }, {}))
    local report = decode_report(deps, "D:/fake/repo/evidence/perf-compare-20261225-230000/report.json")
    assert.are.equal("inconclusive", report.verdict)
    assert.is_false(report.compatibility.ok)
  end)
end)
