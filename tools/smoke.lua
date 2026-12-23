local editor = require("tools.editor")
local editor_cli = require("tools.editor_cli")
local seam = require("tools.seam")

local M = {}

M.POLL_INTERVAL_MS = 1000
M.MOUNT_POLL_INTERVAL_MS = 500
M.TICK_INTERVAL_MS = 1000
M.PLAY_COMMAND_TIMEOUT_MIN_S = 30

local MOUNT_CODE = "local B = require('client.gate.api').Bootstrap; return B.view() ~= nil and B.input() ~= nil"
local TICK_CODE = "local v = require('client.gate.api').Bootstrap.view(); return v and v.latest_tick or nil"

function M.usage()
  return table.concat({
    "用法: lua tools/cli.lua smoke [--no-restart] [--timeout <秒>]",
    "",
    "  --no-restart    已在游戏运行时中则不重启，否则执行 play start；缺省在试玩中执行 play restart，未试玩执行 play start",
    "  --timeout <秒>  等待进入 playing 与客户端挂载的单阶段超时时间，默认 120 秒",
    "",
    "检查项：客户端 Bootstrap.view/input 已挂载、latest_tick 持续增长、log trace 零错误。",
    "退出码：0 通过 / 1 检查失败 / 2 用法错误 / 3 editor-cli 不可用",
  }, "\n") .. "\n"
end

function M.parse_args(args)
  local opts = { timeout = 120, no_restart = false }
  local i = 1
  while i <= #args do
    local arg_value = args[i]
    if arg_value == "--help" or arg_value == "-h" then
      opts.help = true
    elseif arg_value == "--no-restart" then
      opts.no_restart = true
    elseif arg_value == "--timeout" then
      i = i + 1
      local seconds = tonumber(args[i])
      if not seconds or seconds <= 0 or seconds == math.huge then
        return nil, "--timeout 必须是有限正数（秒）"
      end
      opts.timeout = seconds
    else
      return nil, "未知参数 " .. tostring(arg_value)
    end
    i = i + 1
  end
  return opts
end

local function make_deps(overrides)
  overrides = overrides or {}
  local deps = {
    locate = overrides.locate or function() return editor_cli.locate() end,
    sleep = overrides.sleep or function(ms) seam.sleep(ms) end,
    log = overrides.log or function(message) print("smoke: " .. message) end,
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
  for _, value in ipairs(tail) do argv[#argv + 1] = value end
  local code, stdout, stderr = deps.capture_split({ argv = argv })
  return code, stdout or "", stderr or ""
end

local function decode_json(stdout)
  local value, err = editor.parse_json(stdout)
  if not value then return nil, err end
  if type(value.data) == "table" and value.ok ~= nil and value.in_game_runtime == nil then
    return value.data
  end
  return value
end

local function failure_detail(code, stdout, stderr, json_err)
  local detail = (stderr or ""):gsub("%s+$", "")
  if detail == "" then detail = (stdout or ""):gsub("%s+$", "") end
  if #detail > 300 then detail = detail:sub(1, 300) .. "..." end
  return string.format("退出码 %s%s%s", tostring(code),
    detail ~= "" and ("，输出 " .. detail) or "",
    json_err and ("，" .. json_err) or "")
end

local function query_status(deps, exe)
  local code, stdout, stderr = call_cli(deps, exe, { "--json", "status" })
  local status, json_err = decode_json(stdout)
  if code ~= 0 or not status or status.success == false then
    return nil, "status 查询失败：" .. failure_detail(code, stdout, stderr, json_err)
  end
  return status
end

local function status_label(status)
  return string.format("in_game_runtime=%s, editor_state=%s",
    tostring(status.in_game_runtime), tostring(status.editor_state))
end

local function wait_until_playing(deps, exe, timeout_seconds, previous_session)
  local interval_ms = M.POLL_INTERVAL_MS
  local max_attempts = math.max(1, math.ceil(timeout_seconds * 1000 / interval_ms))
  local require_transition = type(previous_session) == "string" and previous_session ~= ""
  local saw_transition = not require_transition
  local last_detail = "尚未查询到状态"
  for attempt = 1, max_attempts do
    local status, err = query_status(deps, exe)
    if status then
      last_detail = status_label(status)
      if not saw_transition then
        if not (status.in_game_runtime == true and status.editor_state == "playing")
          or (status.play_session ~= nil and status.play_session ~= previous_session)
        then
          saw_transition = true
        else
          last_detail = status_label(status) .. "（仍在旧会话）"
        end
      end
      if saw_transition and status.in_game_runtime == true and status.editor_state == "playing" then
        deps.log("试玩已进入 playing 状态")
        return true
      end
    else
      last_detail = err
    end
    if attempt < max_attempts then
      deps.sleep(interval_ms)
    end
  end
  deps.log(string.format("失败：等待 %g 秒仍未进入 playing（最后状态：%s）", timeout_seconds, last_detail))
  return false
end

local function exec_client(deps, exe, code_text)
  local code, stdout, stderr = call_cli(deps, exe,
    { "exec", "--json", "--platform", "client", code_text })
  local result, json_err = decode_json(stdout)
  if code ~= 0 or not result or result.success == false or result.error ~= nil then
    return nil, "客户端 exec 失败：" .. failure_detail(code, stdout, stderr, json_err)
  end
  if result.execution_mode ~= nil and result.execution_mode ~= "sync_eval" then
    return nil, "客户端 exec 未同步求值（execution_mode=" .. tostring(result.execution_mode) .. "）"
  end
  return result.result
end

local function wait_until_mounted(deps, exe, timeout_seconds)
  local interval_ms = M.MOUNT_POLL_INTERVAL_MS
  local max_attempts = math.max(1, math.ceil(timeout_seconds * 1000 / interval_ms))
  local last_err
  for attempt = 1, max_attempts do
    local mounted, mount_err = exec_client(deps, exe, MOUNT_CODE)
    if mounted == true then
      deps.log("客户端挂载检查通过（view 与 input 均非 nil）")
      return true
    end
    last_err = mount_err or mounted
    if attempt < max_attempts then
      deps.sleep(interval_ms)
    end
  end
  deps.log(string.format("失败：客户端未挂载（Bootstrap.view 或 Bootstrap.input 为 nil，等待 %g 秒后仍不可用）：%s",
    timeout_seconds, tostring(last_err or false)))
  return false
end

local function sample_tick(deps, exe)
  local tick, err = exec_client(deps, exe, TICK_CODE)
  if tick == nil and err then return nil, err end
  if type(tick) ~= "number" then
    return nil, "客户端 latest_tick 不是数字（实际为 " .. type(tick) .. "）"
  end
  return tick
end

local function check_logs(deps, exe)
  local code, stdout, stderr = call_cli(deps, exe, { "--json", "log", "trace" })
  local trace, json_err = decode_json(stdout)
  if code ~= 0 or not trace or trace.success == false then
    deps.log("失败：log trace 查询失败：" .. failure_detail(code, stdout, stderr, json_err))
    return false
  end
  local count = trace.summary and trace.summary.errorCount
  local clean
  if type(count) == "number" then
    clean = count == 0
    count = tostring(count)
  elseif type(trace.errors) == "table" then
    clean = #trace.errors == 0
    count = tostring(#trace.errors)
  end
  if not clean then
    deps.log("失败：log trace 存在错误或结果不可确认（errorCount=" .. count .. "）")
    return false
  end
  deps.log("log trace 检查通过（errorCount=0）")
  return true
end

function M.run(deps, opts)
  deps = make_deps(deps)
  opts = opts or {}
  local timeout_seconds = tonumber(opts.timeout) or 120
  local ok_locate, exe, locate_err = pcall(deps.locate)
  if not ok_locate or type(exe) ~= "string" or exe == "" then
    deps.log("失败：找不到 editor-cli（" .. tostring(ok_locate and locate_err or exe) .. "）")
    return 3
  end

  local initial, status_err = query_status(deps, exe)
  if not initial then
    deps.log("失败：" .. status_err)
    return 1
  end

  local in_runtime = initial.in_game_runtime == true
  if opts.no_restart and in_runtime then
    deps.log("--no-restart：当前已在游戏运行时中，跳过重启（" .. status_label(initial) .. "）")
    if not wait_until_playing(deps, exe, timeout_seconds, nil) then return 1 end
  else
    local action = in_runtime and "restart" or "start"
    local play_timeout = math.max(M.PLAY_COMMAND_TIMEOUT_MIN_S, math.ceil(timeout_seconds))
    local code, stdout, stderr = call_cli(deps, exe,
      { "play", action, "--json", "--timeout", tostring(play_timeout) })
    if code ~= 0 then
      local decoded = decode_json(stdout)
      local is_unknown = type(decoded) == "table" and (
        decoded.outcome_certainty == "indeterminate"
        or (type(decoded.error) == "table" and decoded.error.code == "OUTCOME_UNKNOWN")
      )
      if not is_unknown then
        deps.log(string.format("失败：play %s 命令失败：%s", action,
          failure_detail(code, stdout, stderr)))
        return 1
      end
      deps.log("play " .. action .. " 返回 OUTCOME_UNKNOWN，改为轮询状态核实实际结果")
    end
    deps.log("已执行 play " .. action)
    if not wait_until_playing(deps, exe, timeout_seconds, in_runtime and initial.play_session or nil) then
      return 1
    end
  end

  if not wait_until_mounted(deps, exe, timeout_seconds) then return 1 end

  local first_tick, first_err = sample_tick(deps, exe)
  if not first_tick then
    deps.log("失败：首次采样 latest_tick 失败：" .. tostring(first_err))
    return 1
  end
  deps.sleep(M.TICK_INTERVAL_MS)
  local second_tick, second_err = sample_tick(deps, exe)
  if not second_tick then
    deps.log("失败：第二次采样 latest_tick 失败：" .. tostring(second_err))
    return 1
  end
  if second_tick <= first_tick then
    deps.log(string.format("失败：latest_tick 未增长（%s -> %s），服务端模拟或快照下行链路异常",
      tostring(first_tick), tostring(second_tick)))
    return 1
  end
  deps.log(string.format("服务端模拟与快照下行正常（latest_tick %s -> %s）",
    tostring(first_tick), tostring(second_tick)))

  if not check_logs(deps, exe) then return 1 end
  deps.log("实机试玩冒烟通过")
  return 0
end

function M.main(args, _)
  local opts, err = M.parse_args(args or {})
  if not opts then
    io.stderr:write("smoke: " .. err .. "\n" .. M.usage())
    return 2
  end
  if opts.help then
    io.write(M.usage())
    return 0
  end
  return M.run(nil, opts)
end

return M
