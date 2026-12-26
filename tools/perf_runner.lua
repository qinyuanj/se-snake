local dkjson = require("dkjson")
local editor_cli = require("tools.editor_cli")
local seam = require("tools.seam")
local playtest_runner = require("tools.playtest_runner")
local playtest_matrix = require("tools.playtest_matrix")
local perf_probes = require("tools.perf_probes")
local perf_report = require("tools.perf_report")

local M = {}

local LONG_FRAME_MS = 1000 / 30

local function sanitize_name(value)
  return tostring(value):gsub("[^%w_.-]", "-")
end

local function make_deps(overrides, env)
  overrides = overrides or {}
  local deps = {
    locate = overrides.locate or function() return editor_cli.locate() end,
    sleep = overrides.sleep or function(ms) seam.sleep(ms) end,
    log = overrides.log or function(message) print("perf: " .. message) end,
    now = overrides.now or function() return os.date("!%Y%m%d-%H%M%S") end,
    ensure_dir = overrides.ensure_dir or function(path) return seam.ensure_dir(path) end,
    write_file = overrides.write_file or function(path, body) return seam.write_file(path, body) end,
    read_file = overrides.read_file or function(path) return seam.read_file(path) end,
    file_size = overrides.file_size or function(path) return seam.size(path) end,
    path_exists = overrides.path_exists or function(path) return seam.exists(path) end,
    repo_root = overrides.repo_root or (env and env.repo_root) or seam.absolute("."),
    editor_instance = overrides.editor_instance,
    host = overrides.host,
    build = overrides.build,
  }
  if overrides.capture_split then
    deps.capture_split = overrides.capture_split
  elseif overrides.capture then
    deps.capture_split = function(spec)
      local code, out = overrides.capture(spec)
      return code, out, ""
    end
  else
    deps.capture_split = function(spec) return seam.capture_split(spec) end
  end
  return deps
end

local function evidence_dir(deps, opts, prefix)
  local root = tostring(deps.repo_root or "."):gsub("\\", "/"):gsub("/+$", "")
  if opts.output then return opts.output end
  local base = root .. "/evidence/" .. prefix .. sanitize_name(deps.now())
  local candidate = base
  local suffix = 1
  while deps.path_exists(candidate) or deps.file_size(candidate .. "/report.json") ~= nil do
    suffix = suffix + 1
    candidate = base .. "-" .. tostring(suffix)
  end
  return candidate
end

local function write_json(deps, path, value)
  deps.ensure_dir(path:match("^(.*)/[^/]+$"))
  return deps.write_file(path, dkjson.encode(value))
end

local function scenario_code()
  return table.concat({
    "local Config = require('common.arena_rules.api').Config",
    "local list = game:GetService('Players'):GetPlayers()",
    "local count = 0",
    "if type(list) == 'table' then for _ in pairs(list) do count = count + 1 end end",
    "local target = 0",
    "for i = 1, #Config.NPC.TIERS do",
    "  local tier = Config.NPC.TIERS[i]",
    "  if count >= tier.MIN_REAL_PLAYERS and count <= tier.MAX_REAL_PLAYERS then",
    "    target = tier.TARGET_COUNT",
    "    break",
    "  end",
    "end",
    "return { actual_players = count, configured_npc_target = target, tick_rate = Config.TICK_RATE }",
  }, "\n")
end

local function viewport_code(spec)
  local lines = {
    "local ok_g, s = pcall(function() return editor:GetService('GameViewService') end)",
    "if not ok_g or s == nil then s = game:GetService('GameViewService') end",
  }
  if spec.ratio == "Ratio4X3" then
    lines[#lines + 1] = "s:SetViewRatio(Enums.GameViewRatio.Ratio4X3)"
  else
    lines[#lines + 1] = "s:SetViewRatio(Enums.GameViewRatio.Free)"
    lines[#lines + 1] = string.format("s:SetViewSize(%d, %d)", spec.width, spec.height)
  end
  lines[#lines + 1] = "local z = s:GetViewSize()"
  lines[#lines + 1] = "local w = z.Width or z.width or z.x"
  lines[#lines + 1] = "local h = z.Height or z.height or z.y"
  lines[#lines + 1] = "return tostring(s:GetViewRatio()) .. '|' .. tostring(w) .. '|' .. tostring(h)"
  return table.concat(lines, "\n")
end

local function parse_viewport_result(result)
  if type(result) ~= "string" then return nil end
  local ratio, width, height = result:match("^([^|]*)|([^|]*)|([^|]*)$")
  local w, h = tonumber(width), tonumber(height)
  if not w or not h then return nil end
  return { ratio = ratio, width = w, height = h }
end

local function expected_scenario(opts)
  local humans = opts.tier
  local npcs = 50
  if opts.roster == "human" then
    humans, npcs = 50, 40
  end
  return humans, npcs
end

local function add_failure(deps, report, message)
  report.failures[#report.failures + 1] = tostring(message)
  deps.log("失败：" .. tostring(message))
end

local function exec_script(deps, host, exe, dir, platform, name, code, report)
  local script_dir = dir .. "/scripts"
  local path = script_dir .. "/" .. name .. ".lua"
  deps.ensure_dir(script_dir)
  local ok, err = deps.write_file(path, code)
  if ok ~= true then
    add_failure(deps, report, "写入探针脚本失败：" .. tostring(err or path))
    return nil, nil
  end
  return host.exec_platform(deps, exe, platform, code, path)
end

local function start_play(deps, host, exe, opts, report)
  local timeout = math.max(playtest_runner.PLAY_COMMAND_TIMEOUT_MIN_S, math.ceil(opts.timeout))
  local code, stdout, stderr = host.call_cli(deps, exe,
    { "play", "start", "--json", "--timeout", tostring(timeout) })
  if code ~= 0 and not host.is_outcome_unknown(stdout) then
    add_failure(deps, report, "play start 失败：" .. tostring(stderr ~= "" and stderr or stdout))
    return nil
  end
  local session = host.wait_until_playing(deps, exe, opts.timeout, report.runtime.initial_status.play_session)
  if not session then
    add_failure(deps, report, "play start 后未进入新的 playing 会话")
    return nil
  end
  report.runtime.start_ok = true
  report.play_session = session
  return session
end

local function check_viewport(deps, host, exe, opts, report, dir)
  local parsed, parse_err = playtest_matrix.parse_viewports({ opts.viewport })
  if not parsed then
    add_failure(deps, report, parse_err)
    return false
  end
  local spec = parsed[1]
  local result, err = exec_script(deps, host, exe, dir, "editor", "viewport", viewport_code(spec), report)
  if err == nil and result == nil then return false end
  local size = parse_viewport_result(result)
  report.runtime.editor_view_size = size or result
  if err or not size then
    add_failure(deps, report, "画幅设置失败：" .. tostring(err or "无效返回"))
    return false
  end
  local ratio_lower = tostring(size.ratio or ""):lower()
  local size_ok = size.width > 0 and size.height > 0
  if size_ok and spec.ratio == "Free" then
    size_ok = math.abs(size.width - spec.width) <= 1 and math.abs(size.height - spec.height) <= 1
  elseif size_ok and spec.ratio == "Ratio4X3" then
    local aspect = size.width / size.height
    size_ok = ratio_lower:find("4x3", 1, true) ~= nil or math.abs(aspect - 4 / 3) <= 0.02
  end
  if not size_ok then
    add_failure(deps, report, string.format("画幅实测与请求不符：请求 %s，实测 ratio=%s %sx%s",
      spec.label, tostring(size.ratio), tostring(size.width), tostring(size.height)))
    return false
  end
  return true
end

local function prepare_workload(deps, host, exe, opts, report, dir)
  local prepared, prepare_err = exec_script(deps, host, exe, dir, "client", "prepare_client",
    perf_probes.prepare_client_code(opts.seed_color), report)
  report.runtime.prepare_result = prepared
  if prepare_err or prepared ~= true then
    add_failure(deps, report, "客户端选色准备失败：" .. tostring(prepare_err or prepared))
    return false
  end
  local observed, observe_err = exec_script(deps, host, exe, dir, "server", "scenario", scenario_code(), report)
  if observe_err or type(observed) ~= "table" or type(observed.actual_players) ~= "number" then
    add_failure(deps, report, "服务端负载读取失败：" .. tostring(observe_err or "无效返回"))
    return false
  end
  report.runtime.tick_rate = observed.tick_rate or 30
  report.runtime.snapshot_hz = 10
  report.runtime.npc_target = observed.configured_npc_target
  report.scenario.humans.actual = observed.actual_players
  report.scenario.npcs.configured_target = observed.configured_npc_target
  report.scenario.npcs.actual = observed.configured_npc_target
  report.scenario.npcs.actual_kind = "configured_target"
  return true
end

local function start_probe(deps, host, exe, platform, token, window_s, report, dir)
  local result, err = exec_script(deps, host, exe, dir, platform, platform .. "_start",
    perf_probes.start_code(platform, token, window_s), report)
  if err or type(result) ~= "table" or result.ok ~= true or result.token ~= token then
    add_failure(deps, report, platform .. " 探针启动失败：" .. tostring(err or "token 或返回值不匹配"))
    return false
  end
  return true
end

local function stop_probe(deps, host, exe, platform, token, window_s, report, dir)
  local side = report[platform]
  local result, err = exec_script(deps, host, exe, dir, platform, platform .. "_stop",
    perf_probes.stop_code(platform, token), report)
  if type(result) ~= "table" then result = {} end
  side.window_s = window_s
  side.elapsed_s = tonumber(result.elapsed_s) or 0
  side.probe_token = token
  side.probe_error = err or result.probe_error
  side.invalid_count = tonumber(result.invalid_count) or 0
  side.overflow = result.overflow == true
  side.disconnected = result.disconnected == true
  side.token_mismatch = result.token_mismatch == true
  side.samples = type(result.samples) == "table" and result.samples or {}
  side.work = type(result.work) == "table" and result.work or {}
  local stats, stats_err = perf_report.summarize(side.samples, LONG_FRAME_MS)
  side.interval = stats
  side.stats = stats
  if err or side.probe_error or side.token_mismatch or not side.disconnected then
    add_failure(deps, report, platform .. " 探针停止异常：" .. tostring(side.probe_error or "未确认断开"))
  end
  if side.invalid_count ~= 0 or side.overflow then
    add_failure(deps, report, platform .. " 采样无效或容量溢出")
  end
  if not stats then
    add_failure(deps, report, platform .. " 样本统计失败：" .. tostring(stats_err))
  end
  return result
end

local function cleanup_probe(deps, host, exe, platform, token, report, dir)
  local result, err = exec_script(deps, host, exe, dir, platform, platform .. "_cleanup",
    perf_probes.cleanup_code(platform, token), report)
  report[platform].cleanup = err == nil and result == true
  if not report[platform].cleanup then
    add_failure(deps, report, platform .. " 探针清理失败：" .. tostring(err or result))
  end
end

local function validate_workload(deps, report)
  local server_work = report.server.work
  local client_work = report.client.work
  if type(server_work.player_end) == "number" then
    report.scenario.humans.actual = server_work.player_end
  end
  report.scenario.npcs.visible_max = tonumber(client_work.max_npcs) or 0
  report.scenario.complete = report.scenario.humans.actual == report.scenario.humans.target
    and report.scenario.npcs.configured_target == report.scenario.npcs.target
  if not report.scenario.complete then
    add_failure(deps, report, string.format("实际负载未达到计划：真人 %s/%s，NPC 配置目标 %s/%s",
      tostring(report.scenario.humans.actual), tostring(report.scenario.humans.target),
      tostring(report.scenario.npcs.configured_target), tostring(report.scenario.npcs.target)))
  end
  if (tonumber(client_work.local_observation_count) or 0) <= 0
    or (tonumber(client_work.local_seen_count) or 0) <= 0 then
    add_failure(deps, report, "客户端全程未观察到本地实体")
  end
  if (tonumber(client_work.tick_first_half_advances) or 0) <= 0
    or (tonumber(client_work.tick_second_half_advances) or 0) <= 0 then
    add_failure(deps, report, "客户端 latest_tick 未在采样窗口两半持续推进")
  end
end

function M.run_sample(overrides, opts, env)
  local deps = make_deps(overrides, env)
  deps.editor_instance = opts.editor_instance
  local host = deps.host or playtest_runner.create_perf_host()
  local dir = evidence_dir(deps, opts, "perf-")
  local human_target, npc_target = expected_scenario(opts)
  local report = {
    schema = "se-snake100.perf-run/v1",
    status = "invalid",
    ok = false,
    build = deps.build or { commit = os.getenv("GITHUB_SHA") or "unavailable", deployed_by_tool = false },
    env = {
      channel = "editor",
      machine = os.getenv("COMPUTERNAME") or "unknown",
      protocol = "arena_messages/v1",
    },
    scenario = {
      humans = { target = human_target, actual = 0 },
      npcs = { target = npc_target, actual = 0, configured_target = 0 },
      complete = false,
    },
    plan = {
      window_s = opts.window,
      layout_s = opts.layout_s,
      viewport = opts.viewport,
      seed_color = opts.seed_color,
      tag = opts.tag,
      mode = opts.mode,
      roster = opts.roster,
      tier = opts.tier,
      long_frame_ms = LONG_FRAME_MS,
      keep_open = opts.keep_open == true,
    },
    runtime = {
      start_ok = false,
      mount_ok = false,
      viewport = opts.viewport,
      editor_instance = opts.editor_instance or "default",
      tick_rate = 30,
      snapshot_hz = 10,
      npc_target = npc_target,
    },
    play_session = "unavailable",
    status_detail = {},
    server = { metric = "callback_interval_ms", samples = {}, work = {} },
    client = { metric = "callback_interval_ms", samples = {}, work = {} },
    trace = { summary = { errorCount = 0, warningCount = 0 }, errors = {}, warnings = {} },
    stop_ok = false,
    idle_confirmed = false,
    failures = {},
    screenshots = {},
    evidence_boundary = {
      "仅证明当前编辑器实例、地图与协议下的实机回调间隔和已记录工作证明。",
      "不证明网络、包体、发布配置或真实多端负载。",
      "callback_interval_ms 不等于内部 CPU 成本，33.333ms 长帧阈值不是内部 CPU 预算。",
      "单次样本不能证明稳定差异；比较至少需要五对兼容的独立会话。",
    },
  }
  local function finish(code)
    if #report.failures > 0 and code == 0 then code = 1 end
    report.exit_code = code
    report.status = code == 0 and "valid" or "invalid"
    report.ok = code == 0
    local path = dir .. "/report.json"
    local ok, err = write_json(deps, path, report)
    if ok ~= true then
      deps.log("失败：报告写入失败：" .. tostring(err))
      report.status = "invalid"
      report.ok = false
      return 1
    end
    report.report_path = path
    deps.log(string.format("报告：%s（status=%s，failures=%d）", path, report.status, #report.failures))
    return code
  end

  local ok_locate, exe, locate_err = pcall(deps.locate)
  if not ok_locate or type(exe) ~= "string" or exe == "" then
    deps.log("失败：找不到 editor-cli（" .. tostring(ok_locate and locate_err or exe) .. "）")
    return 3
  end
  report.env.editor_cli = exe
  local initial, status_err = host.query_status(deps, exe)
  if not initial then
    add_failure(deps, report, status_err)
    return finish(1)
  end
  report.runtime.initial_status = initial
  if initial.in_game_runtime == true then
    if not host.stop_play(deps, exe, opts.timeout) then
      add_failure(deps, report, "既有试玩未能停止，拒绝在不明确会话上采样")
      return finish(1)
    end
  end
  if not check_viewport(deps, host, exe, opts, report, dir) then return finish(1) end

  local started = true
  local session = start_play(deps, host, exe, opts, report)
  local server_attempted, client_attempted = false, false
  local token = "perf-" .. tostring(session or deps.now())

  if session then
    report.runtime.mount_ok = host.wait_until_mounted(deps, exe, opts.timeout) == true
    if not report.runtime.mount_ok then add_failure(deps, report, "客户端未挂载") end
    local first_tick, first_err = host.sample_tick(deps, exe)
    report.runtime.tick_before = first_tick
    if not first_tick then add_failure(deps, report, "首次 latest_tick 读取失败：" .. tostring(first_err)) end
    deps.sleep(playtest_runner.TICK_INTERVAL_MS)
    local second_tick, second_err = host.sample_tick(deps, exe)
    report.runtime.tick_after = second_tick
    if not second_tick then
      add_failure(deps, report, "第二次 latest_tick 读取失败：" .. tostring(second_err))
    elseif first_tick and second_tick <= first_tick then
      add_failure(deps, report, "latest_tick 未增长")
    end
    if report.runtime.mount_ok and first_tick and second_tick and second_tick > first_tick then
      if prepare_workload(deps, host, exe, opts, report, dir) then
        deps.sleep(opts.layout_s * 1000)
        server_attempted = true
        local server_started = start_probe(deps, host, exe, "server", token, opts.window, report, dir)
        client_attempted = true
        local client_started = start_probe(deps, host, exe, "client", token, opts.window, report, dir)
        deps.sleep(opts.window * 1000 + 250)
        if server_attempted then stop_probe(deps, host, exe, "server", token, opts.window, report, dir) end
        if client_attempted then stop_probe(deps, host, exe, "client", token, opts.window, report, dir) end
        if server_started and client_started then validate_workload(deps, report) end
      end
    end
  end

  if server_attempted then cleanup_probe(deps, host, exe, "server", token, report, dir) end
  if client_attempted then cleanup_probe(deps, host, exe, "client", token, report, dir) end
  if session then
    local trace, trace_err = host.read_trace(deps, exe, session)
    if trace then
      report.trace = {
        summary = { errorCount = trace.errorCount, warningCount = trace.warningCount },
        errors = trace.errors,
        warnings = trace.warnings,
      }
      if trace.error_unknown or trace.errorCount > 0 or trace.warningCount > 0 then
        add_failure(deps, report, string.format("日志不洁净：errorCount=%s warningCount=%s",
          tostring(trace.errorCount), tostring(trace.warningCount)))
      end
    else
      add_failure(deps, report, trace_err)
    end
    if not opts.no_final_screenshot then
      local shot_ok, shot = host.capture_screenshot(deps, exe, dir, "final", report)
      report.final_screenshot = shot
      if not shot_ok then add_failure(deps, report, "最终截图失败") end
    end
    report.runtime.status_after = host.query_status(deps, exe)
  end

  if opts.keep_open then
    report.stop_ok = "skipped"
    report.idle_confirmed = false
    report.stop_note = "用户显式指定 --keep-open；本轮不停止试玩，后续复用前必须人工确认会话。"
  elseif started then
    report.stop_ok = host.stop_play(deps, exe, opts.timeout) == true
    report.runtime.stop_status = host.query_status(deps, exe)
    local stopped = report.runtime.stop_status
    report.idle_confirmed = report.stop_ok and type(stopped) == "table"
      and stopped.edit_mode == true and stopped.in_game_runtime == false and stopped.editor_state == "idle"
    if not report.stop_ok or not report.idle_confirmed then
      add_failure(deps, report, "play stop 后未确认编辑态空闲")
    end
  end
  return finish(0)
end

local function read_reports(deps, paths, label)
  local reports = {}
  for i, path in ipairs(paths) do
    local body, read_err = deps.read_file(path)
    if type(body) ~= "string" then return nil, label .. " 读取失败：" .. tostring(read_err or path) end
    local value, _, decode_err = dkjson.decode(body)
    if type(value) ~= "table" then return nil, label .. " JSON 解析失败：" .. tostring(decode_err or path) end
    reports[i] = value
  end
  return reports
end

function M.run_compare(overrides, opts, env)
  local deps = make_deps(overrides, env)
  local baseline, baseline_err = read_reports(deps, opts.baseline, "baseline")
  if not baseline then deps.log("失败：" .. baseline_err); return 1 end
  local candidate, candidate_err = read_reports(deps, opts.candidate, "candidate")
  if not candidate then deps.log("失败：" .. candidate_err); return 1 end
  local result = perf_report.compare(baseline, candidate)
  result.baseline_paths = opts.baseline
  result.candidate_paths = opts.candidate
  result.ok = true
  local dir = evidence_dir(deps, opts, "perf-compare-")
  local path = dir .. "/report.json"
  local ok, err = write_json(deps, path, result)
  if ok ~= true then deps.log("失败：比较报告写入失败：" .. tostring(err)); return 1 end
  deps.log(string.format("比较报告：%s（verdict=%s，pairs=%d/%d）",
    path, result.verdict, #opts.baseline, #opts.candidate))
  return 0
end

function M.run(deps, opts, env)
  if opts.action == "sample" then return M.run_sample(deps, opts, env) end
  if opts.action == "compare" then return M.run_compare(deps, opts, env) end
  return 2
end

return M
