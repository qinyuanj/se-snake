-- 实机冒烟与深检统一编排模块：封装会话隔离、外部 exec、日志游标、截图与证据报告。
local dkjson = require("dkjson")
local editor = require("tools.editor")
local editor_cli = require("tools.editor_cli")
local seam = require("tools.seam")
local probes = require("tools.playtest_probes")
local matrix = require("tools.playtest_matrix")
local pointer = require("tools.playtest_pointer")

local M = {}

M.POLL_INTERVAL_MS = 1000
M.MOUNT_POLL_INTERVAL_MS = 500
M.TICK_INTERVAL_MS = 1000
M.LOG_POLL_INTERVAL_MS = 1000
M.PLAY_COMMAND_TIMEOUT_MIN_S = 30
M.SCREENSHOT_RETRIES = 3
M.PROD_FORGE_SETTLE_MS = 1200
M.PROD_TURN_SETTLE_MS = 350
M.MARKER_PATTERN = "\\[TEST:"
M.END_PATTERN = "\\[TEST:END\\]"

local TIERS = { quick = true, core = true, matrix = true, pointer = true }
local EXPECT_MODES = { dev = true, prod = true }

function M.usage()
  return table.concat({
    "用法: lua tools/cli.lua smoke [--no-restart] [--timeout <秒>] [--allow-warnings]",
    "      [--expect-mode <dev|prod>] [--release-check] [--tier <quick|core|matrix|pointer>] [--screenshot]",
    "      [--pointer-check]",
    "      [--scenes <csv>] [--viewports <csv>]",
    "      lua tools/cli.lua smoke --clean-evidence <YYYYMMDD-HHMMSS[-序号]>",
    "",
    "  --no-restart       已在游戏运行时中则复用当前会话不重启；否则启动/重启；仅 core 档在本轮启动时结束时 play stop，quick 默认只检不停；matrix 档不可用",
    "  --timeout <秒>     进入 playing、客户端挂载及深检/矩阵单轮结束标记的单阶段超时秒数，默认 120（核心深检建议显式传 180~300）",
    "  --allow-warnings   排障时显式放宽告警检查：warningCount 非零不判失败，但打印告警条数与每条明细；错误仍零容忍",
    "  --expect-mode <模式>  要求双端 DevConfig.GM_ENABLED 与期望一致：dev=true、prod=false；默认仅核对双端布尔值完全一致",
    "  --release-check    追加发布复核：7 项正式商品只读 GetGoodsInfo 可售性检查（零扣费、绝不唤起支付面板）；可与 quick/core 组合，不能与 matrix 同用",
    "  --tier <档位>      quick（默认，向后兼容只检不停）日常快速门禁；core 为单轮 Studio 核心深检（本轮启动结束时 play stop）；matrix 为多画幅 5 组界面视觉矩阵（内置每轮截图与清理）",
    "  --screenshot       quick 档位结束时额外采集一张游戏截图；core/matrix 档位按截图检查点与结束标记自动采集；matrix 不能与 --screenshot 同用",
    "  --scenes <csv>     仅 --tier matrix 可用：逗号分隔子集，默认 color,hud,gm,leaderboard,revive，未知或空场景返回 2；含 gm/revive 时需开发构建且不能与 --expect-mode prod 同用",
    "  --viewports <csv>  仅 --tier matrix 可用：预设 4x3（GameViewService Ratio4X3）或 WxH 如 1280x720/1920x1080（Free + SetViewSize），默认 4x3,1280x720",
    "  --clean-evidence <时间戳>  显式清理 evidence/playtest-<时间戳[-序号]>（须目录内存在 report.json，拒绝路径穿越及与 --pointer-check 等运行参数混用）",
    "  --pointer-check    --tier pointer 的别名（不可重复传入）：按需桌面真实指针抽检，不挤入默认 quick 冒烟，要求开发构建与可见桌面窗口",
    "  pointer 抽检说明：桌面 Win32 鼠标为单指针，外部 pwsh + SendInput 完成选色点击、摇杆两正交拖拽与松手归零；",
    "                    并验证「阵亡隐藏摇杆释放捕获 + 复活后另一落点重新拖拽立即转向」（非多指 TouchID 硬件测试），绝不回退 OnClicked 或信号直调；",
    "                    仅无窗口/最小化/隔离桌面/虚拟屏无表面等环境白名单原因报告 status=skipped（退出码 0），脚本错误/崩溃一律失败退出 1。",
    "",
    "参数组合与生产边界：",
    "  - quick/core 在实测双端 GM_ENABLED=false（生产构建）时自动追加生产 GM 边界复核；--release-check 与 --expect-mode dev|prod 可与 quick/core 自由组合。",
    "  - --tier core 隐含要求开发构建（双端 GM_ENABLED=true）；可搭配 --expect-mode dev 或 --release-check，与 --expect-mode prod 互斥（用法错误退出 2）。",
    "  - --tier matrix 按 画幅外循环 × 场景内循环 逐轮执行：先 play stop 回编辑态空闲 -> GameViewService 切画幅 -> play start 新会话 -> 挂载/启动日志洁净/UI 根就绪 -> 只读分辨率与画幅核对 -> --file 注入 -> 精确套件游标轮询与截图 -> 终态日志 -> play stop 核实空闲。",
    "  - matrix 内置每轮截图，不能与 --screenshot 或 --release-check 同用（发布复核请用 quick 或 core --release-check）；matrix 含 gm/revive 场景时不能与 --expect-mode prod 同用。",
    "  - --scenes/--viewports 在非 matrix 档传入、或 matrix 与 --no-restart 同用均返回退出码 2；部分场景失败仍完成其余轮次与报告并返回 1。未知档位返回 2。",
    "",
    "检查项：Bootstrap.view/input 挂载、latest_tick 严格递增、双端 GM 开关一致、log trace 按当前 play_session 检查错误与告警双零。",
    "证据包：evidence/playtest-<时间戳>/（同名已存在时自动追加 -2/-3）下保存 report.json 与截图 PNG，绝不自动删除；确认审查完毕后可显式执行 --clean-evidence <时间戳[-序号]> 或手工删除对应目录。",
    "退出码：0 成功（含环境白名单 skipped）/ 1 检查失败 / 2 用法错误 / 3 editor-cli 不可用",
  }, "\n") .. "\n"
end

local function is_valid_evidence_stamp(stamp)
  if type(stamp) ~= "string" then return false end
  return stamp:match("^%d%d%d%d%d%d%d%d%-%d%d%d%d%d%d$") ~= nil
    or stamp:match("^%d%d%d%d%d%d%d%d%-%d%d%d%d%d%d%-%d+$") ~= nil
end

local function has_scene(list, target)
  for _, name in ipairs(list or {}) do
    if name == target then return true end
  end
  return false
end

function M.parse_args(args)
  local opts = {
    timeout = 120, no_restart = false, tier = "quick",
    allow_warnings = false, release_check = false, screenshot = false,
  }
  local scenes_set, viewports_set, pointer_check_flag = false, false, false
  local pointer_check_count = 0
  local i = 1
  while i <= #args do
    local a = args[i]
    if a == "--help" or a == "-h" then
      opts.help = true
    elseif a == "--no-restart" then
      opts.no_restart = true
    elseif a == "--pointer-check" then
      pointer_check_flag = true
      pointer_check_count = pointer_check_count + 1
    elseif a == "--allow-warnings" then
      opts.allow_warnings = true
    elseif a == "--release-check" then
      opts.release_check = true
    elseif a == "--screenshot" then
      opts.screenshot = true
    elseif a == "--timeout" then
      i = i + 1
      local seconds = tonumber(args[i])
      if not seconds or seconds <= 0 or seconds == math.huge or seconds ~= seconds then
        return nil, "--timeout 必须是有限正数（秒）"
      end
      opts.timeout = seconds
    elseif a == "--tier" then
      i = i + 1
      local tier = args[i]
      if tier == nil or not TIERS[tier] then
        return nil, "--tier 仅支持 quick、core、matrix 或 pointer（收到 " .. tostring(tier) .. "）"
      end
      if opts.tier_explicit ~= nil and opts.tier_explicit ~= tier then
        return nil, "--tier 档位参数冲突"
      end
      opts.tier_explicit = tier
      opts.tier = tier
    elseif a == "--expect-mode" then
      i = i + 1
      local mode = args[i]
      if mode == nil or not EXPECT_MODES[mode] then
        return nil, "--expect-mode 仅支持 dev 或 prod（收到 " .. tostring(mode) .. "）"
      end
      if opts.expect_mode ~= nil and opts.expect_mode ~= mode then
        return nil, "--expect-mode 模式参数冲突"
      end
      opts.expect_mode = mode
    elseif a == "--scenes" then
      i = i + 1
      if args[i] == nil then return nil, "--scenes 缺少参数值" end
      local list, list_err = matrix.parse_scenes(args[i])
      if not list then return nil, tostring(list_err) end
      opts.scenes, scenes_set = list, true
    elseif a == "--viewports" then
      i = i + 1
      if args[i] == nil then return nil, "--viewports 缺少参数值" end
      local list, list_err = matrix.parse_viewports(args[i])
      if not list then return nil, tostring(list_err) end
      opts.viewports, viewports_set = list, true
    elseif a == "--clean-evidence" then
      i = i + 1
      local stamp = args[i]
      if not is_valid_evidence_stamp(stamp) then
        return nil, "--clean-evidence 必须指定精确时间戳 YYYYMMDD-HHMMSS（可带 -序号 后缀）"
      end
      opts.clean_evidence = stamp
    else
      return nil, "未知参数 " .. tostring(a)
    end
    i = i + 1
  end
  if not opts.help and opts.tier == "core" and opts.expect_mode == "prod" then
    return nil, "--tier core 需要开发构建 DevGM，不能与 --expect-mode prod 同用"
  end
  if not opts.help and (scenes_set or viewports_set) and opts.tier ~= "matrix" then
    return nil, "--scenes/--viewports 仅在 --tier matrix 下允许使用"
  end
  if not opts.help and pointer_check_flag then
    if opts.tier_explicit ~= nil and opts.tier_explicit ~= "pointer" then
      return nil, "--pointer-check 与 --tier " .. tostring(opts.tier_explicit) .. " 冲突"
    end
    opts.tier = "pointer"
  end
  if not opts.help and opts.tier == "pointer" and opts.expect_mode == "prod" then
    return nil, "--tier pointer 需要开发构建 GM quick.kill，不能与 --expect-mode prod 同用"
  end
  if not opts.help and pointer_check_count > 1 then
    return nil, "--pointer-check 不可重复传入"
  end
  if not opts.help and opts.tier == "matrix" then
    if opts.no_restart then return nil, "--tier matrix 需要逐轮重启试玩，不能与 --no-restart 同用" end
    opts.scenes = opts.scenes or assert(matrix.parse_scenes(nil))
    opts.viewports = opts.viewports or assert(matrix.parse_viewports(nil))
    if opts.release_check then return nil, "--tier matrix 已内置每轮截图与独立流程，不能与 --release-check 同用（发布复核请用 quick 或 core --release-check）" end
    if opts.screenshot then return nil, "--tier matrix 已内置每轮截图，不能与 --screenshot 同用" end
    if opts.expect_mode == "prod" and (has_scene(opts.scenes, "gm") or has_scene(opts.scenes, "revive")) then
      return nil, "--tier matrix 含 gm/revive 场景，需要开发构建，不能与 --expect-mode prod 同用"
    end
  end
  if not opts.help and opts.clean_evidence then
    if opts.tier_explicit ~= nil or scenes_set or viewports_set or opts.no_restart or opts.release_check
      or opts.screenshot or opts.expect_mode ~= nil or opts.allow_warnings or pointer_check_flag then
      return nil, "--clean-evidence 是独立清理动作，不能与冒烟运行参数或 --pointer-check 混用"
    end
  end
  opts.tier_explicit = nil
  return opts
end

local function make_deps(overrides, env)
  overrides = overrides or {}
  local deps = {
    locate = overrides.locate or function() return editor_cli.locate() end,
    sleep = overrides.sleep or function(ms) seam.sleep(ms) end,
    log = overrides.log or function(message) print("smoke: " .. message) end,
    now = overrides.now or function() return os.date("%Y%m%d-%H%M%S") end,
    ensure_dir = overrides.ensure_dir or function(path) return seam.ensure_dir(path) end,
    write_file = overrides.write_file or function(path, body) return seam.write_file(path, body) end,
    read_file = overrides.read_file or function(path) return seam.read_file(path) end,
    file_size = overrides.file_size or function(path) return seam.size(path) end,
    path_exists = overrides.path_exists or function(path) return seam.exists(path) end,
    remove = overrides.remove or function(path) return seam.remove(path) end,
    locate_pwsh = overrides.locate_pwsh or function() return seam.which("pwsh") end,
    repo_root = overrides.repo_root or (env and env.repo_root) or seam.absolute("."),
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

local function call_cli(deps, exe, tail)
  local argv = { exe }
  if deps.editor_instance ~= nil and deps.editor_instance ~= "" then
    argv[#argv + 1] = "--editor-instance"
    argv[#argv + 1] = tostring(deps.editor_instance)
  end
  for _, value in ipairs(tail) do argv[#argv + 1] = value end
  local code, stdout, stderr = deps.capture_split({ argv = argv })
  return code, stdout or "", stderr or ""
end

local function decode_json(stdout)
  local value, err = editor.parse_json(stdout)
  if not value then return nil, err end
  if type(value) ~= "table" then return nil, "JSON 顶层不是对象" end
  if type(value.data) == "table" and value.ok ~= nil and value.in_game_runtime == nil and value.success == nil then
    return value.data
  end
  return value
end

local function failure_detail(code, stdout, stderr, json_err)
  local detail = tostring(stderr or ""):gsub("%s+$", "")
  if detail == "" then detail = tostring(stdout or ""):gsub("%s+$", "") end
  if #detail > 300 then detail = detail:sub(1, 300) .. "..." end
  return string.format("退出码 %s%s%s", tostring(code),
    detail ~= "" and ("，输出 " .. detail) or "",
    json_err and ("，" .. tostring(json_err)) or "")
end

local function query_status(deps, exe)
  local code, stdout, stderr = call_cli(deps, exe, { "--json", "status" })
  local status, json_err = decode_json(stdout)
  if code ~= 0 or not status or status.success == false or status.ok == false then
    return nil, "status 查询失败：" .. failure_detail(code, stdout, stderr, json_err)
  end
  return status
end

local function status_label(status)
  return string.format("in_game_runtime=%s, editor_state=%s, play_session=%s",
    tostring(status.in_game_runtime), tostring(status.editor_state), tostring(status.play_session))
end

local function non_empty_string(value)
  return type(value) == "string" and value ~= ""
end

-- 统一判定 editor-cli JSON 输出是否为 OUTCOME_UNKNOWN（indeterminate），供 play start/stop 与 matrix/pointer 共用。
local function is_outcome_unknown(decoded)
  if type(decoded) == "string" then decoded = decode_json(decoded) end
  return type(decoded) == "table" and (
    decoded.outcome_certainty == "indeterminate"
    or (type(decoded.error) == "table" and decoded.error.code == "OUTCOME_UNKNOWN"))
end

local function wait_until_playing(deps, exe, timeout_seconds, previous_session)
  local interval_ms = M.POLL_INTERVAL_MS
  local max_attempts = math.max(1, math.ceil(timeout_seconds * 1000 / interval_ms))
  local require_transition = non_empty_string(previous_session)
  local saw_transition = not require_transition
  local last_detail = "尚未查询到状态"
  for attempt = 1, max_attempts do
    local status, err = query_status(deps, exe)
    if status then
      local playing = status.in_game_runtime == true and status.editor_state == "playing"
      local valid_session = non_empty_string(status.play_session)
      last_detail = status_label(status)
      if not saw_transition then
        if not playing or (valid_session and status.play_session ~= previous_session) then
          saw_transition = true
        else
          last_detail = last_detail .. "（仍在旧会话）"
        end
      end
      if saw_transition and playing and valid_session
        and (not require_transition or status.play_session ~= previous_session) then
        deps.log("试玩已进入 playing 状态（play_session=" .. status.play_session .. "）")
        return status.play_session
      end
    else
      last_detail = err
    end
    if attempt < max_attempts then deps.sleep(interval_ms) end
  end
  deps.log(string.format("失败：等待 %g 秒仍未进入新 playing 会话（最后状态：%s）", timeout_seconds, last_detail))
  return nil
end

local function exec_platform(deps, exe, platform, code_text, file_path)
  local tail = { "exec", "--json", "--platform", platform }
  if file_path then
    tail[#tail + 1] = "--file"
    tail[#tail + 1] = file_path
  else
    tail[#tail + 1] = code_text
  end
  local code, stdout, stderr = call_cli(deps, exe, tail)
  local result, json_err = decode_json(stdout)
  if code ~= 0 or not result or result.success == false or result.ok == false or result.error ~= nil then
    return nil, platform .. " exec 失败：" .. failure_detail(code, stdout, stderr, json_err)
  end
  if result.execution_mode ~= nil and result.execution_mode ~= "sync_eval" then
    return nil, platform .. " exec 未同步求值（execution_mode=" .. tostring(result.execution_mode) .. "）"
  end
  return result.result, nil
end

local function exec_client(deps, exe, code_text)
  local value, err = exec_platform(deps, exe, "client", code_text)
  if value == nil and err ~= nil then return nil, err end
  return value, nil
end

local function wait_until_mounted(deps, exe, timeout_seconds)
  local interval_ms = M.MOUNT_POLL_INTERVAL_MS
  local max_attempts = math.max(1, math.ceil(timeout_seconds * 1000 / interval_ms))
  local last_err
  for attempt = 1, max_attempts do
    local mounted, mount_err = exec_client(deps, exe, probes.MOUNT_CODE)
    if mounted == true then
      deps.log("客户端挂载检查通过（view 与 input 均非 nil）")
      return true
    end
    last_err = mount_err or mounted
    if attempt < max_attempts then deps.sleep(interval_ms) end
  end
  deps.log(string.format("失败：客户端未挂载（Bootstrap.view 或 Bootstrap.input 为 nil，等待 %g 秒后仍不可用）：%s",
    timeout_seconds, tostring(last_err or false)))
  return false
end

local function sample_tick(deps, exe)
  local tick, err = exec_client(deps, exe, probes.TICK_CODE)
  if tick == nil and err then return nil, err end
  if type(tick) ~= "number" then
    return nil, "客户端 latest_tick 不是数字（实际为 " .. type(tick) .. "）"
  end
  return tick
end

local function format_warning(warning)
  if type(warning) ~= "table" then return tostring(warning) end
  local parts = {}
  for key, value in pairs(warning) do
    if type(value) ~= "table" then
      parts[#parts + 1] = tostring(key) .. "=" .. tostring(value)
    end
  end
  table.sort(parts)
  if #parts == 0 then return dkjson.encode(warning) end
  return table.concat(parts, ", ")
end

local function read_trace(deps, exe, play_session)
  local tail = { "--json", "log", "trace" }
  if non_empty_string(play_session) then
    tail[#tail + 1] = "--play-session"
    tail[#tail + 1] = play_session
  end
  local code, stdout, stderr = call_cli(deps, exe, tail)
  local trace, json_err = decode_json(stdout)
  if code ~= 0 or not trace or trace.success == false or trace.ok == false then
    return nil, "log trace 查询失败：" .. failure_detail(code, stdout, stderr, json_err)
  end
  local summary = type(trace.summary) == "table" and trace.summary or {}
  local errors = type(trace.errors) == "table" and trace.errors or nil
  local warnings = type(trace.warnings) == "table" and trace.warnings or nil
  local error_count = type(summary.errorCount) == "number" and summary.errorCount
    or (errors and #errors or nil)
  local warning_count = type(summary.warningCount) == "number" and summary.warningCount
    or (warnings and #warnings or nil)
  if warning_count == nil then
    return nil, "log trace 缺少可确认的 summary.warningCount 与 warnings 列表"
  end
  local error_total = math.max(error_count or 0, errors and #errors or 0)
  local warning_total = math.max(warning_count, warnings and #warnings or 0)
  return {
    errorCount = error_total, warningCount = warning_total,
    errors = errors or {}, warnings = warnings or {},
    error_unknown = error_count == nil,
  }, nil
end

local function log_trace_issue_details(deps, info)
  for i, entry in ipairs(info.errors) do
    deps.log("  错误明细 [" .. i .. "] " .. format_warning(entry))
  end
  for i, entry in ipairs(info.warnings) do
    deps.log("  告警明细 [" .. i .. "] " .. format_warning(entry))
  end
end

local function check_logs(deps, exe, play_session, allow_warnings, report)
  local info, err = read_trace(deps, exe, play_session)
  if not info then
    deps.log("失败：" .. tostring(err))
    return false
  end
  if report then
    report.summary.errorCount = info.errorCount
    report.summary.warningCount = info.warningCount
    report.errors = info.errors
    report.warnings = info.warnings
  end
  if info.error_unknown or info.errorCount > 0 then
    deps.log("失败：log trace 存在错误或结果不可确认（errorCount=" .. tostring(info.errorCount) .. "）")
    log_trace_issue_details(deps, info)
    return false
  end
  if info.warningCount > 0 then
    if allow_warnings then
      deps.log("log trace 错误为 0；--allow-warnings 放行告警（warningCount=" .. info.warningCount .. " 条）")
      log_trace_issue_details(deps, info)
      return true
    end
    deps.log("失败：log trace 存在告警（warningCount=" .. info.warningCount .. "）")
    log_trace_issue_details(deps, info)
    return false
  end
  deps.log("log trace 检查通过（errorCount=0，warningCount=0）")
  return true
end

local function check_build_mode(deps, exe, opts, report)
  local server_value, server_err = exec_platform(deps, exe, "server", probes.BUILD_MODE_CODE)
  if server_err ~= nil or type(server_value) ~= "boolean" then
    deps.log("失败：服务端 GM_ENABLED 探针异常（须返回布尔值）：" .. tostring(server_err or type(server_value)))
    return false
  end
  local client_value, client_err = exec_platform(deps, exe, "client", probes.BUILD_MODE_CODE)
  if client_err ~= nil or type(client_value) ~= "boolean" then
    deps.log("失败：客户端 GM_ENABLED 探针异常（须返回布尔值）：" .. tostring(client_err or type(client_value)))
    return false
  end
  report.mode = { server_gm_enabled = server_value, client_gm_enabled = client_value }
  if server_value ~= client_value then
    deps.log(string.format("失败：双端构建开关不一致（server GM_ENABLED=%s, client GM_ENABLED=%s）",
      tostring(server_value), tostring(client_value)))
    return false
  end
  local expected = opts.expect_mode
  if expected == nil and opts.tier == "core" then expected = "dev" end
  if expected ~= nil then
    local want_dev = expected == "dev"
    if server_value ~= want_dev then
      deps.log(string.format("失败：构建模式与 --expect-mode 不符（期望 %s，实测 GM_ENABLED=%s）",
        expected, tostring(server_value)))
      return false
    end
  end
  deps.log("双端构建模式一致：GM_ENABLED=" .. tostring(server_value))
  return true, server_value
end

local function check_goods(deps, exe, report)
  local value, err = exec_platform(deps, exe, "server", probes.GOODS_CODE)
  if err ~= nil or type(value) ~= "table" then
    deps.log("失败：服务端商品只读探针失败：" .. tostring(err))
    return false
  end
  local items = type(value.items) == "table" and value.items or {}
  local all_ok = value.ok == true and #items == 7
  for _, item in ipairs(items) do
    if type(item) ~= "table" or item.ok ~= true then all_ok = false end
  end
  report.goods = { ok = all_ok, total = #items, items = items }
  if not all_ok then
    if #items ~= 7 then
      deps.log("失败：商品探针返回条目数不是 7（实际 " .. tostring(#items) .. "）")
    end
    for _, item in ipairs(items) do
      if type(item) ~= "table" or item.ok ~= true then
        local product = type(item) == "table" and tostring(item.product) or "unknown"
        local raw_id = type(item) == "table" and tostring(item.raw_id) or "?"
        local reason = type(item) == "table" and tostring(item.reason or "未知原因") or "条目格式非法"
        deps.log("失败：商品 " .. product .. "（RawId=" .. raw_id .. "）只读复核未通过：" .. reason)
      end
    end
    return false
  end
  deps.log("7 项正式商品只读可达性与可售状态全部通过（GetGoodsInfo，零扣费）")
  return true
end

local function check_prod_boundary(deps, exe, timeout_seconds, report)
  local server_info, server_err = exec_platform(deps, exe, "server", probes.PROD_SERVER_CODE)
  if server_err ~= nil or type(server_info) ~= "table" or server_info.gm_enabled ~= false
    or server_info.dev_channel_in_protocol_channels == true then
    deps.log("失败：生产服务端 GM 开关/通道复核失败：" .. tostring(server_err or "开发开关或通道状态异常"))
    return false
  end
  if server_info.dev_channel_node_found == true then
    deps.log("失败：生产服务端运行容器存在开发专用 GM 通道同名子节点（snake_gm_dev / GM_CHANNEL=" .. tostring(server_info.gm_channel)
      .. "，父容器=" .. table.concat(server_info.dev_channel_node_parents or {}, ",") .. "）")
    return false
  end

  local enter_max = math.max(1, math.min(60, math.ceil(math.min(timeout_seconds, 30) * 1000 / 500)))
  local entered = false
  for attempt = 1, enter_max do
    local enter_info = exec_client(deps, exe, probes.PROD_ENTER_CODE)
    if type(enter_info) == "table" and enter_info.has_snake == true then
      entered = true
      break
    end
    if attempt < enter_max then deps.sleep(500) end
  end
  if not entered then
    deps.log("失败：生产边界复核前本地蛇未进入场景，无法核对 score 与正常转向")
    return false
  end

  local pre = exec_client(deps, exe, probes.PROD_PRECHECK_CODE)
  if type(pre) ~= "table" then
    deps.log("失败：生产客户端边界预检探针执行失败：" .. tostring(pre))
    return false
  end
  if pre.gm_enabled ~= false then
    deps.log("失败：生产客户端预检读到 GM_ENABLED=true")
    return false
  end
  if pre.gm_node_count ~= 0 then
    deps.log("失败：生产构建客户端存在 gm_ 节点（数量=" .. tostring(pre.gm_node_count)
      .. "，示例=" .. table.concat(pre.gm_names or {}, ",") .. "），并非仅隐藏）")
    return false
  end
  if pre.send_gm_ok ~= false then
    deps.log("失败：生产构建 Bootstrap.send_gm 未被拒绝（期望返回 false）")
    return false
  end
  if pre.has_snake ~= true or type(pre.score) ~= "number" or type(pre.heading_rad) ~= "number" then
    deps.log("失败：生产客户端预检缺少本地蛇 score/heading 快照")
    return false
  end

  local function cleanup_forge_listener()
    pcall(function() exec_client(deps, exe, probes.PROD_FORGE_CLEANUP_CODE) end)
  end
  local function fail_forge(message)
    cleanup_forge_listener()
    deps.log("失败：" .. message)
    return false
  end

  -- 双路伪造使用 host.lua 契约合法 GM_COMMAND 信封（score.add +5000）；主通道必须成功发出。
  local forge = exec_client(deps, exe, probes.build_prod_forge_code())
  if type(forge) ~= "table" or forge.fired_main ~= true then
    return fail_forge("生产主通道伪造 GM 探针执行失败或未成功发出 FireServer（" .. tostring(type(forge) == "table" and forge.err_main) .. "），不能判边界通过")
  end
  if forge.fired_dev ~= true then
    if forge.dev_unavailable ~= true then
      return fail_forge("开发专用 GM 通道伪造发送异常且非明确未注册/不可用错误（err=" .. tostring(forge.err_dev) .. "）")
    end
    deps.log("补充佐证：开发专用 GM 通道明确未注册/不可用（" .. tostring(forge.err_dev) .. "），记录通道不存在证据")
  end
  deps.sleep(M.PROD_FORGE_SETTLE_MS)

  local turn = exec_client(deps, exe, probes.build_prod_turn_code(pre.score))
  if type(turn) ~= "table" then
    return fail_forge("伪造后 score/GM_INJECT 复核与正常转向探针执行失败")
  end
  if turn.gm_inject_count ~= 0 or type(turn.score_delta) ~= "number" or turn.score_delta >= 5000 then
    return fail_forge("伪造 gm_command 触发 GM_INJECT 或改写本地 score（gm_inject_count=" .. tostring(turn.gm_inject_count)
      .. " score_delta=" .. tostring(turn.score_delta) .. "，before=" .. tostring(pre.score) .. " after=" .. tostring(turn.score)
      .. "），score 或伪造边界失守")
  end
  if turn.turn_sent ~= true or type(turn.heading_at_turn) ~= "number" then
    return fail_forge("伪造包之后经 Bootstrap.input():set_direction 发送正常转向失败（"
      .. tostring(turn.turn_err) .. "），正常指令流可能被伪造包破坏")
  end
  deps.sleep(M.PROD_TURN_SETTLE_MS)

  local verify = exec_client(deps, exe,
    probes.build_prod_verify_code(pre.score, turn.heading_at_turn, turn.target_heading))
  if type(verify) ~= "table" then
    return fail_forge("正常转向效果与恢复朝向探针执行失败")
  end
  if verify.score_delta == nil or verify.score_delta >= 5000 or verify.gm_inject_count ~= 0 then
    return fail_forge("观察窗口内 score 发生伪造跳变或收到 GM_INJECT（score_delta=" .. tostring(verify.score_delta) .. "）")
  end
  if verify.has_snake ~= true or verify.heading_converged ~= true then
    return fail_forge("正常转向后本地蛇未存活或朝向未显著朝目标收敛（朝向幅度=" .. tostring(verify.heading_turn_rad)
      .. " err_before=" .. tostring(verify.heading_err_before) .. " err_after=" .. tostring(verify.heading_err_after) .. "）")
  end
  if verify.restored_sent ~= true then
    deps.log("失败：生产边界复核结束恢复原始朝向失败（" .. tostring(verify.restore_err) .. "）")
    return false
  end
  local boundary_report = {
    ok = true, gm_node_count = 0, gm_inject_count = 0,
    score_before = pre.score, score_after_forge = turn.score, score_delta = turn.score_delta,
    heading_before_turn = turn.heading_at_turn, target_heading = turn.target_heading, heading_after_turn = verify.heading_now,
    restored_sent = true, forged_fired_main = forge.fired_main == true, forged_fired_dev = forge.fired_dev == true,
    dev_channel_unavailable_evidence = forge.fired_dev ~= true and forge.dev_unavailable == true or nil,
    server_gm_channel = server_info.gm_channel,
  }
  report.prod_boundary = boundary_report
  report.prod_gm_boundary = boundary_report
  deps.log("生产 GM 边界复核通过（零 gm_ 节点与同名通道节点、send_gm 拒绝、双路伪造被拒且 score_delta<5000 与 GM_INJECT=0、正常转向显著收敛并已恢复朝向）")
  return true
end

-- FNV-1a 32 位哈希：为含非 ASCII 或被清洗改写的标签提供稳定短哈希后缀，避免中文标签坍缩同名覆盖。
local function fnv32_hex(text)
  local hash = 2166136261
  for i = 1, #text do
    hash = (hash ~ text:byte(i)) & 0xffffffff
    hash = (hash * 16777619) & 0xffffffff
  end
  return string.format("%08x", hash)
end

local function sanitize_name(value)
  local raw = tostring(value or "shot")
  local clean = raw:gsub("[^%w%-_]", "-"):gsub("%-+", "-"):gsub("^%-", ""):gsub("%-$", "")
  local altered = clean == "" or clean ~= raw
  if clean == "" then clean = "shot" end
  if raw:find("[\128-\255]") ~= nil or altered then
    clean = clean .. "-" .. fnv32_hex(raw)
  end
  return clean
end

local function path_in_list(list, target)
  for _, item in ipairs(list or {}) do
    if item == target then return true end
  end
  return false
end

local function capture_screenshot(deps, exe, evidence_dir, label, report)
  local stem = sanitize_name(label)
  local suffix = 0
  local path
  repeat
    suffix = suffix + 1
    local file_name = suffix == 1 and (stem .. ".png") or (stem .. "-" .. tostring(suffix) .. ".png")
    path = evidence_dir .. "/" .. file_name
  until deps.file_size(path) == nil and not path_in_list(report.screenshots, path)
  local tail = { "screenshot", "game", "--output", path, "--raw", "--timeout", "30", "--json" }
  for attempt = 1, M.SCREENSHOT_RETRIES do
    local code, stdout, stderr = call_cli(deps, exe, tail)
    local size = code == 0 and deps.file_size(path) or nil
    if code == 0 and type(size) == "number" and size > 0 then
      local exists_already = false
      for _, existing in ipairs(report.screenshots) do
        if existing == path then exists_already = true end
      end
      if not exists_already then report.screenshots[#report.screenshots + 1] = path end
      deps.log("截图已落盘：" .. path)
      local decoded = decode_json(stdout)
      local inner = type(decoded) == "table" and (type(decoded.data) == "table" and decoded.data or decoded) or {}
      return true, { path = path, width = tonumber(inner.width), height = tonumber(inner.height), bytes = size }
    end
    deps.log(string.format("截图失败（第 %d/%d 次，%s）：%s", attempt, M.SCREENSHOT_RETRIES, label,
      failure_detail(code, stdout, stderr)))
    if attempt < M.SCREENSHOT_RETRIES then deps.sleep(500) end
  end
  return false
end

local function query_log_markers(deps, exe, play_session, cursor)
  local tail
  if cursor == nil then
    tail = { "--json", "log", "grep", M.MARKER_PATTERN, "--play-session", play_session, "--context", "0" }
  else
    local cursor_text = tostring(cursor.fileIdentity) .. "@" .. tostring(cursor.offset)
    tail = { "--json", "log", "--cursor", cursor_text, "--pattern", M.MARKER_PATTERN, "--context", "0" }
  end
  local code, stdout, stderr = call_cli(deps, exe, tail)
  local body, json_err = decode_json(stdout)
  if code ~= 0 or not body or body.success == false or body.ok == false then
    local detail = failure_detail(code, stdout, stderr, json_err)
    deps.log("失败：log 游标/检索查询失败：" .. detail)
    return nil, detail
  end
  local next_cursor = body.cursor
  if type(next_cursor) ~= "table" or not non_empty_string(next_cursor.fileIdentity)
    or tonumber(next_cursor.offset) == nil then
    deps.log("失败：log 响应缺少有效游标 cursor.fileIdentity 与 offset")
    return nil, "missing cursor"
  end
  local lines = {}
  local matches = type(body.matches) == "table" and body.matches or {}
  for _, entry in ipairs(matches) do
    if type(entry) == "table" and type(entry.text) == "string" then
      lines[#lines + 1] = entry.text
    elseif type(entry) == "string" then
      lines[#lines + 1] = entry
    end
  end
  local summary = type(body.summary) == "table" and body.summary or {}
  local match_count = type(summary.matchCount) == "number" and summary.matchCount or #matches
  return { lines = lines, cursor = next_cursor, match_count = match_count }, nil
end

-- S1/H2/C11 共享试玩脚本执行器：脚本注入 + 会话隔离日志游标轮询 + 精确 expected_suite 匹配 + 截图去重落盘。
-- params: script_path, session_id, expected_suite, timeout_seconds, allow_warnings, report, evidence_dir,
--         fallback_end_label, fallback_timeout_label, skip_final_logs（matrix 自行统一做终态日志检查）。
-- 返回 ok, info（info.shots 为本函数采集的截图尺寸与路径，供矩阵核对 PNG 像素尺寸）。
local function run_playtest_script(deps, exe, params)
  local report = params.report
  local evidence_dir = params.evidence_dir
  local expected_suite = params.expected_suite
  local session_id = params.session_id
  local timeout_seconds = tonumber(params.timeout_seconds) or 120
  local skip_final_logs = params.skip_final_logs == true
  local fallback_end_label = params.fallback_end_label or "core_end"
  local fallback_timeout_label = params.fallback_timeout_label or "core_timeout"
  report.summary = report.summary or { errorCount = 0, warningCount = 0 }
  report.screenshots = report.screenshots or {}
  report.geom = report.geom or {}
  local info = { shots = {}, end_seen = false, end_passed = 0, end_failed = 0 }

  local function fail(message, failed_count)
    info.failure_reason = tostring(message)
    deps.log("失败：" .. info.failure_reason)
    report.failed = math.max(report.failed or 0, tonumber(failed_count) or 1)
    return false, info
  end

  if type(expected_suite) ~= "string" or expected_suite == "" then
    return fail("run_playtest_script 缺少精确 expected_suite", 1)
  end
  local _, inject_err = exec_platform(deps, exe, "client", nil, params.script_path)
  if inject_err ~= nil then
    return fail("注入试玩脚本失败（--file " .. tostring(params.script_path) .. "）：" .. tostring(inject_err), 1)
  end
  deps.log("试玩脚本已注入（expected_suite=" .. expected_suite .. "），开始按会话游标轮询 [TEST:*] 标记")

  local cursor = nil
  local begun = false
  local end_seen = false
  local end_passed, end_failed = 0, 0
  local fail_markers = 0
  local scenes = {}
  local captured_labels = {}
  local ignored_wrong_begin_logged = false
  local ignored_other_end_logged = false
  report.scenes = scenes

  local function take_shot(label)
    local ok_shot, meta = capture_screenshot(deps, exe, evidence_dir, label, report)
    if not ok_shot then return false end
    if type(meta) == "table" and type(meta.path) == "string" then
      info.shots[#info.shots + 1] = { path = meta.path, width = meta.width, height = meta.height }
    end
    return true
  end

  local interval_ms = M.LOG_POLL_INTERVAL_MS
  local max_attempts = math.max(1, math.ceil(timeout_seconds * 1000 / interval_ms))
  for attempt = 1, max_attempts do
    local page = query_log_markers(deps, exe, session_id, cursor)
    if not page then
      return fail("log 游标/检索查询失败（会话 " .. tostring(session_id) .. "）", 1)
    end
    cursor = page.cursor
    report.log_match_count = (report.log_match_count or 0) + (page.match_count or #page.lines)
    for _, line in ipairs(page.lines) do
      if line:find("[TEST:BEGIN]", 1, true) then
        local begin_suite = line:match("%[TEST:BEGIN%]%s*([^%s]+)")
        if not begun and begin_suite == expected_suite then
          begun = true
        elseif begin_suite ~= expected_suite and not ignored_wrong_begin_logged then
          ignored_wrong_begin_logged = true
          deps.log("已忽略非期望套件的 [TEST:BEGIN] 标记（期望 " .. expected_suite .. "，实际 " .. tostring(begin_suite) .. "）")
        end
      elseif begun and line:find("[TEST:SCENE]", 1, true) then
        local scene_text = line:gsub("^%s*", ""):gsub("%[TEST:SCENE%]%s*", ""):gsub("^=+%s*", ""):gsub("%s*=+$", "")
        scenes[#scenes + 1] = scene_text
      elseif begun and line:find("[TEST:GEOM]", 1, true) then
        report.geom[#report.geom + 1] = line
      elseif begun and line:find("[TEST:FAIL]", 1, true) then
        fail_markers = fail_markers + 1
      elseif begun and line:find("[TEST:SCREENSHOT_REQUEST]", 1, true) then
        local label = line:match("%[TEST:SCREENSHOT_REQUEST%]%s*(.-)%s*$") or "checkpoint"
        if label == "" then label = "checkpoint" end
        if not captured_labels[label] then
          captured_labels[label] = true
          if not take_shot(label) then
            return fail("检查点截图采集失败（label=" .. label .. "）", 1)
          end
        end
      elseif line:find("[TEST:END]", 1, true) then
        local end_suite, p_text, f_text = line:match("%[TEST:END%]%s*([^%s]+)%s*|%s*passed=(%d+)%s+failed=(%d+)")
        if begun and end_suite == expected_suite and not end_seen then
          end_seen = true
          end_passed = tonumber(p_text) or 0
          end_failed = tonumber(f_text) or 1
          -- C11：遇到匹配的 END 立即 break，同页后续无关 FAIL/GEOM/截图请求绝不污染本轮。
          break
        elseif end_suite ~= expected_suite and not ignored_other_end_logged then
          ignored_other_end_logged = true
          deps.log("已忽略非期望套件的 [TEST:END] 标记：" .. tostring(end_suite))
        end
      end
    end

    if end_seen then
      info.end_seen, info.end_passed, info.end_failed = true, end_passed, end_failed
      report.passed = end_passed
      report.suite_passed = end_passed
      report.checks_passed = (report.checks_passed or 0) + end_passed
      local logs_ok = true
      if not skip_final_logs then
        logs_ok = check_logs(deps, exe, session_id, params.allow_warnings == true, report)
      end
      local count_ok = end_passed > 0 and end_failed == 0 and fail_markers == 0
      report.failed = math.max(end_failed, fail_markers, end_passed > 0 and 0 or 1, logs_ok and 0 or 1)
      if #report.screenshots == 0 then
        if not take_shot(fallback_end_label) then
          return fail("试玩结束兜底截图未落盘", 1)
        end
      end
      if not logs_ok or not count_ok or report.failed > 0 then
        local reason = string.format("套件未通过（suite=%s，END passed=%d failed=%d，FAIL 标记=%d，日志检查=%s；要求 passed>0）",
          expected_suite, end_passed, end_failed, fail_markers, tostring(logs_ok))
        info.failure_reason = reason
        deps.log("失败：" .. reason)
        return false, info
      end
      deps.log(string.format("试玩脚本通过（suite=%s，passed=%d failed=0，截图=%d）", expected_suite, end_passed, #report.screenshots))
      return true, info
    end

    local trace_info, trace_err = read_trace(deps, exe, session_id)
    if not trace_info then
      return fail("轮询期 log trace 查询失败：" .. tostring(trace_err), 1)
    end
    report.summary.errorCount = trace_info.errorCount
    report.summary.warningCount = trace_info.warningCount
    if trace_info.error_unknown or trace_info.errorCount > 0 then
      report.errors = trace_info.errors
      report.warnings = trace_info.warnings
      log_trace_issue_details(deps, trace_info)
      return fail("运行期出现错误日志（errorCount=" .. trace_info.errorCount .. "），早退失败", math.max(trace_info.errorCount, 1))
    end
    if attempt < max_attempts then deps.sleep(interval_ms) end
  end

  take_shot(fallback_timeout_label)
  return fail("等待 " .. tostring(timeout_seconds) .. " 秒未收到期望套件 " .. expected_suite .. " 的 [TEST:END]，超时失败", 1)
end

local function run_core_suite(deps, exe, timeout_seconds, opts, report, session_id, evidence_dir)
  local root_path = tostring(deps.repo_root or "."):gsub("\\", "/"):gsub("/+$", "")
  local script_path = root_path .. "/client/test/ui/core_live_playtest.lua"
  return run_playtest_script(deps, exe, {
    script_path = script_path,
    session_id = session_id,
    expected_suite = "core_live_playtest",
    timeout_seconds = timeout_seconds,
    allow_warnings = opts and opts.allow_warnings == true,
    report = report,
    evidence_dir = evidence_dir,
    fallback_end_label = "core_end",
    fallback_timeout_label = "core_timeout",
    skip_final_logs = false,
  })
end

-- 停止后闭环核实编辑态空闲：必须 edit_mode == true、in_game_runtime == false 且 editor_state == 'idle'。
local function wait_until_idle(deps, exe, timeout_seconds)
  local interval_ms = M.MOUNT_POLL_INTERVAL_MS
  local max_attempts = math.max(1, math.ceil((tonumber(timeout_seconds) or 120) * 1000 / interval_ms))
  local last_status
  for attempt = 1, max_attempts do
    local status = query_status(deps, exe)
    if status then
      last_status = status
      if status.edit_mode == true and status.in_game_runtime == false and status.editor_state == "idle" then
        return true
      end
    end
    if attempt < max_attempts then deps.sleep(interval_ms) end
  end
  deps.log("失败：play stop 后等待编辑态空闲超时（最后状态：" .. status_label(last_status or {}) .. "）")
  return false
end

local function stop_play(deps, exe, timeout_seconds)
  local stop_timeout = math.max(M.PLAY_COMMAND_TIMEOUT_MIN_S, math.ceil(timeout_seconds))
  local code, stdout, stderr = call_cli(deps, exe,
    { "play", "stop", "--json", "--timeout", tostring(stop_timeout) })
  if code ~= 0 and not is_outcome_unknown(stdout) then
    deps.log("失败：停止本轮试玩 play stop 失败：" .. failure_detail(code, stdout, stderr))
    return false
  end
  if code ~= 0 then
    deps.log("play stop 返回 OUTCOME_UNKNOWN，继续轮询 status 核实真实编辑态")
  end
  if not wait_until_idle(deps, exe, timeout_seconds) then
    return false
  end
  deps.log("已执行 play stop 并确认回到编辑态空闲（edit_mode=true, editor_state=idle）")
  return true
end

function M.create_perf_host()
  return {
    query_status = query_status, wait_until_playing = wait_until_playing, wait_until_mounted = wait_until_mounted,
    exec_platform = exec_platform, exec_client = exec_client, check_logs = check_logs, check_build_mode = check_build_mode,
    read_trace = read_trace, query_log_markers = query_log_markers, capture_screenshot = capture_screenshot,
    sample_tick = sample_tick,
    stop_play = stop_play, wait_until_idle = wait_until_idle, is_outcome_unknown = is_outcome_unknown,
    run_playtest_script = run_playtest_script,
    call_cli = call_cli, decode_json = decode_json, resolution_code = probes.RESOLUTION_CODE,
    log_poll_interval_ms = M.LOG_POLL_INTERVAL_MS,
  }
end

function M.run(deps, opts, env)
  opts = opts or {}
  local timeout_seconds = tonumber(opts.timeout) or 120
  deps = make_deps(deps, env)
  local evidence_root = tostring(deps.repo_root or "."):gsub("\\", "/"):gsub("/+$", "")
  if opts.clean_evidence ~= nil then
    local stamp = opts.clean_evidence
    if not is_valid_evidence_stamp(stamp) then
      deps.log("失败：--clean-evidence 时间戳格式非法")
      return 2
    end
    local target_dir = evidence_root .. "/evidence/playtest-" .. stamp
    local report_body = deps.read_file(target_dir .. "/report.json")
    if type(report_body) ~= "string" or report_body == "" then
      deps.log("失败：目标目录内不存在 report.json，拒绝按本工具证据目录删除：" .. target_dir)
      return 1
    end
    local ok_remove, remove_err = deps.remove(target_dir)
    if ok_remove ~= true then
      deps.log("失败：清理证据目录失败（" .. target_dir .. "）：" .. tostring(remove_err))
      return 1
    end
    deps.log("已显式清理证据目录：" .. target_dir)
    return 0
  end
  local evidence_base = evidence_root .. "/evidence/playtest-" .. sanitize_name(deps.now())
  local evidence_dir = evidence_base
  local dir_suffix = 1
  while deps.path_exists(evidence_dir) or deps.file_size(evidence_dir .. "/report.json") ~= nil do
    dir_suffix = dir_suffix + 1
    evidence_dir = evidence_base .. "-" .. tostring(dir_suffix)
  end
  deps.ensure_dir(evidence_dir)
  local report = {
    schema = "se-snake100.smoke-report/v1",
    tier = opts.tier or "quick",
    release_check = opts.release_check == true,
    expect_mode = opts.expect_mode,
    allow_warnings = opts.allow_warnings == true,
    no_restart = opts.no_restart == true,
    timeout_seconds = timeout_seconds,
    scene = opts.tier == "core" and "core_live_playtest" or "quick_gate",
    ok = false, passed = 0, failed = 0, log_match_count = 0,
    geom = {}, screenshots = {}, errors = {}, warnings = {},
    summary = { errorCount = 0, warningCount = 0 },
  }
  local function mark(ok_flag)
    if ok_flag then report.passed = report.passed + 1 else report.failed = report.failed + 1 end
  end
  local function finish(code)
    report.exit_code = code
    if report.status ~= "skipped" then report.status = code == 0 and "passed" or "failed" end
    report.ok = code == 0 and report.status ~= "skipped"
    report.assertions = { passed = report.passed, failed = report.failed }
    deps.ensure_dir(evidence_dir)
    local report_path = evidence_dir .. "/report.json"
    local ok_write, write_err = deps.write_file(report_path, dkjson.encode(report))
    if ok_write ~= true then
      deps.log("失败：写入结构化报告失败：" .. tostring(write_err or report_path))
      if code == 0 then code = 1 end
      report.exit_code = code
      report.ok = false
    else
      report.report_path = report_path
      deps.log(string.format("结构化报告：%s（passed=%d failed=%d errorCount=%d warningCount=%d 截图=%d）",
        report_path, report.passed, report.failed, report.summary.errorCount, report.summary.warningCount, #report.screenshots))
    end
    return code
  end

  local ok_locate, exe, locate_err = pcall(deps.locate)
  if not ok_locate or type(exe) ~= "string" or exe == "" then
    deps.log("失败：找不到 editor-cli（" .. tostring(ok_locate and locate_err or exe) .. "）")
    return 3
  end

  local initial, status_err = query_status(deps, exe)
  if not initial then
    deps.log("失败：" .. status_err)
    return finish(1)
  end

  local in_runtime = initial.in_game_runtime == true
  local started_by_run = false
  local session_id = nil

  local function build_host()
    return M.create_perf_host()
  end
  local function execute()
    if opts.tier == "pointer" then
      return pointer.run(deps, opts, build_host(), { report = report, evidence_dir = evidence_dir, timeout = timeout_seconds, exe = exe })
    end
    if opts.tier == "matrix" then
      return matrix.run(deps, opts, build_host(), { report = report, evidence_dir = evidence_dir, timeout = timeout_seconds, exe = exe })
    end
    if opts.no_restart and in_runtime then
      deps.log("--no-restart：当前已在游戏运行时中，复用当前会话（" .. status_label(initial) .. "）")
      session_id = wait_until_playing(deps, exe, timeout_seconds, nil)
      if not session_id then mark(false); return 1 end
    else
      local action = in_runtime and "restart" or "start"
      local play_timeout = math.max(M.PLAY_COMMAND_TIMEOUT_MIN_S, math.ceil(timeout_seconds))
      local code, stdout, stderr = call_cli(deps, exe,
        { "play", action, "--json", "--timeout", tostring(play_timeout) })
      if code ~= 0 then
        if not is_outcome_unknown(stdout) then
          deps.log(string.format("失败：play %s 命令失败：%s", action, failure_detail(code, stdout, stderr)))
          mark(false)
          return 1
        end
        deps.log("play " .. action .. " 返回 OUTCOME_UNKNOWN，改为轮询状态核实实际结果")
      end
      started_by_run = true
      deps.log("已执行 play " .. action)
      session_id = wait_until_playing(deps, exe, timeout_seconds, initial.play_session)
      if not session_id then mark(false); return 1 end
    end
    report.play_session = session_id

    if not wait_until_mounted(deps, exe, timeout_seconds) then mark(false); return 1 end
    mark(true)

    local first_tick, first_err = sample_tick(deps, exe)
    if not first_tick then
      deps.log("失败：首次采样 latest_tick 失败：" .. tostring(first_err))
      mark(false)
      return 1
    end
    deps.sleep(M.TICK_INTERVAL_MS)
    local second_tick, second_err = sample_tick(deps, exe)
    if not second_tick then
      deps.log("失败：第二次采样 latest_tick 失败：" .. tostring(second_err))
      mark(false)
      return 1
    end
    if second_tick <= first_tick then
      deps.log(string.format("失败：latest_tick 未增长（%s -> %s），服务端模拟或快照下行链路异常",
        tostring(first_tick), tostring(second_tick)))
      mark(false)
      return 1
    end
    deps.log(string.format("服务端模拟与快照下行正常（latest_tick %s -> %s）",
      tostring(first_tick), tostring(second_tick)))
    report.geom[#report.geom + 1] = "latest_tick " .. tostring(first_tick) .. " -> " .. tostring(second_tick)
    mark(true)

    local mode_ok, server_gm = check_build_mode(deps, exe, opts, report)
    mark(mode_ok)
    if not mode_ok then return 1 end

    if server_gm == false then
      local prod_ok = check_prod_boundary(deps, exe, timeout_seconds, report)
      mark(prod_ok)
      if not prod_ok then return 1 end
    end

    if opts.release_check then
      local goods_ok = check_goods(deps, exe, report)
      mark(goods_ok)
      if not goods_ok then return 1 end
    end

    if opts.tier == "core" then
      local core_ok = run_core_suite(deps, exe, timeout_seconds, opts, report, session_id, evidence_dir)
      if not core_ok then return 1 end
      deps.log("核心实机深检通过")
      return 0
    end

    if opts.screenshot then
      local shot_ok = capture_screenshot(deps, exe, evidence_dir, "quick_gate", report)
      mark(shot_ok)
      if not shot_ok then return 1 end
    end

    local logs_ok = check_logs(deps, exe, session_id, opts.allow_warnings == true, report)
    mark(logs_ok)
    if not logs_ok then return 1 end
    deps.log("实机试玩冒烟通过")
    return 0
  end

  local code = execute()
  -- B1 向后兼容：quick 默认只检不停（含失败路径）；core/matrix/pointer 按各自流程在由本轮启动时停止并核实空闲。
  if opts.tier == "core" and started_by_run then
    local stopped = stop_play(deps, exe, timeout_seconds)
    report.stop_ok = stopped
    if not stopped and code == 0 then code = 1 end
  end
  return finish(code)
end

function M.main(args, env)
  local opts, err = M.parse_args(args or {})
  if not opts then
    io.stderr:write("smoke: " .. tostring(err) .. "\n" .. M.usage())
    return 2
  end
  if opts.help then
    io.write(M.usage())
    return 0
  end
  return M.run(nil, opts, env)
end

return M
