local lfs = require("lfs")

local M = {}

local BACKSLASH = string.char(92)
local DQUOTE = string.char(34)

local EDITOR_CLI_ENV = "EGGITOR_CLI"
local EDITOR_CLI_REL = ".eggitor/cli/editor-cli.exe"
local EDITOR_CLI_HINT = "启动一次蛋仔 PC 编辑器以准备 CLI，或设置环境变量 " .. EDITOR_CLI_ENV
  .. " 指向 editor-cli.exe"

local CMD_LINE_LIMIT = 8191
-- Windows 上编辑器或杀软会短暂持有文件句柄，写入与删除遇锁时按此退避重试。
local RETRY_TIMES = 5
local RETRY_MS = 50
-- 短于等于 20ms 的临界区保留自旋精度；更长的等待必须让出 CPU。
local SHORT_SLEEP_MS = 20
local POLL_SLICE_MS = 50

local native_sleep_cache = nil
local function native_sleep_fn()
  if native_sleep_cache == nil then
    local ok, sys = pcall(require, "system")
    if ok and type(sys) == "table" and type(sys.sleep) == "function" then
      native_sleep_cache = sys.sleep
    else
      native_sleep_cache = false
    end
  end
  return native_sleep_cache or nil
end

-- 单调墙钟（秒）：优先 luasystem system.monotime()，缺失时回退 os.time() 墙钟秒；用于超时预算。
local monotime_fn_cache = nil
local function wall_time()
  if monotime_fn_cache == nil then
    local ok, sys = pcall(require, "system")
    if ok and type(sys) == "table" and type(sys.monotime) == "function" then
      monotime_fn_cache = sys.monotime
    else
      monotime_fn_cache = false
    end
  end
  if monotime_fn_cache then
    local ok, now = pcall(monotime_fn_cache)
    if ok and type(now) == "number" then return now end
  end
  return os.time()
end
M.wall_time = wall_time

local ps_exe_cache = nil
local function powershell_exe()
  if ps_exe_cache == nil then
    local found = M.find_on_path({ "powershell.exe", "pwsh.exe" })
    ps_exe_cache = found[1] or false
  end
  return ps_exe_cache or nil
end

function M.normalize(path)
  if path == nil then return nil end
  return (tostring(path):gsub(BACKSLASH, "/"))
end

function M.is_absolute(path)
  if path == nil then return false end
  local p = M.normalize(path)
  return p:match("^%a:/") ~= nil or p:sub(1, 2) == "//"
end

local function collapse(path)
  local unc = path:sub(1, 2) == "//"
  local leading = path:sub(1, 1) == "/"
  local segs = {}
  for seg in path:gmatch("[^/]+") do
    if seg == ".." then
      if #segs > 0 and segs[#segs] ~= ".." then
        segs[#segs] = nil
      elseif not leading then
        segs[#segs + 1] = ".."
      end
    elseif seg ~= "." then
      segs[#segs + 1] = seg
    end
  end
  local body = table.concat(segs, "/")
  if unc then return "//" .. body end
  -- 盘符根的尾斜杠不能丢：Windows 上 "C:" 是「该盘的当前目录」，不是根。
  if body:match("^%a:$") then return body .. "/" end
  return body
end

function M.absolute(path)
  if path == nil then return nil, "路径为空" end
  local p = M.normalize(tostring(path))
  if p == "" then return nil, "路径为空" end
  if not M.is_absolute(p) then
    local cwd = lfs.currentdir()
    if not cwd then return nil, "无法读取当前工作目录" end
    p = M.normalize(cwd) .. "/" .. p
  end
  return collapse(p)
end

function M.strip_utf8_bom(text)
  if type(text) ~= "string" then return text end
  return (text:gsub("^\239\187\191", ""))
end

function M.exists(path)
  if path == nil then return false end
  return lfs.attributes(tostring(path)) ~= nil
end

function M.is_dir(path)
  if path == nil then return false end
  return lfs.attributes(tostring(path), "mode") == "directory"
end

local function is_file(path)
  return lfs.attributes(tostring(path), "mode") == "file"
end

function M.size(path)
  if path == nil then return nil end
  return lfs.attributes(tostring(path), "size")
end

function M.mtime(path)
  if path == nil then return nil end
  return lfs.attributes(tostring(path), "modification")
end

local function open_dir(path)
  local ok, iter, state, ctrl = pcall(lfs.dir, path)
  if not ok then
    error(string.format("seam: 读取目录失败 %s（lfs.dir 报错：%s）",
      tostring(path), tostring(iter)), 0)
  end
  return iter, state, ctrl
end

function M.list_entries(dir)
  local out = {}
  if not M.is_dir(dir) then return out end
  local iter, state, ctrl = open_dir(dir)
  for name in iter, state, ctrl do
    if name ~= "." and name ~= ".." then
      out[#out + 1] = { name = name, dir = M.is_dir(dir .. "/" .. name) }
    end
  end
  table.sort(out, function(a, b) return a.name < b.name end)
  return out
end

local function walk_files(dir, prefix, acc)
  local iter, state, ctrl = open_dir(dir)
  for name in iter, state, ctrl do
    if name ~= "." and name ~= ".." then
      local full = dir .. "/" .. name
      local mode = lfs.attributes(full, "mode")
      if mode == "directory" then
        walk_files(full, prefix .. name .. "/", acc)
      elseif mode == "file" then
        acc[#acc + 1] = prefix .. name
      end
    end
  end
end

function M.list_files(dir)
  if not M.is_dir(dir) then return nil end
  local acc = {}
  walk_files(tostring(dir), "", acc)
  table.sort(acc)
  return acc
end

function M.ensure_dir(path)
  path = M.normalize(path)
  if path == "" then return end
  if M.is_dir(path) then return end
  if path:match("^%a:/?$") then return end
  local parent = path:match("^(.*)/[^/]*$")
  if parent and parent ~= "" and parent ~= path then
    M.ensure_dir(parent)
  end
  lfs.mkdir(path)
end

function M.read_file(path)
  if path == nil then return nil, "路径为空" end
  local file, err = io.open(tostring(path), "rb")
  if not file then return nil, err end
  local body = file:read("a") or ""
  file:close()
  return body
end

local function try_write(path, body)
  local file, err = io.open(path, "wb")
  if not file then return nil, err end
  local ok, write_err = file:write(body)
  local closed, close_err = file:close()
  if not ok then return nil, write_err end
  if not closed then return nil, close_err end
  return true
end

function M.write_file(path, body, opts)
  if path == nil or path == "" then return nil, "路径为空" end
  path = M.normalize(path)
  local dir = path:match("^(.*)/[^/]*$")
  if dir and dir ~= "" then M.ensure_dir(dir) end
  local tries = (opts and opts.retries) or RETRY_TIMES
  local err
  for i = 1, tries do
    local ok
    ok, err = try_write(path, body)
    if ok then return true end
    if i < tries then M.sleep(RETRY_MS) end
  end
  return nil, string.format("写入 %s 失败（已试 %d 次）：%s", path, tries, tostring(err))
end

local function remove_file(path)
  for i = 1, RETRY_TIMES do
    if os.remove(path) or not M.exists(path) then return end
    if i < RETRY_TIMES then M.sleep(RETRY_MS) end
  end
end

-- 符号链接只删链接本身不进目录；symlinkattributes 在部分 Windows lfs 构建上对目录会抛错，回退到 attributes。
local function path_mode(path)
  local ok, mode = pcall(lfs.symlinkattributes, path, "mode")
  if ok and mode ~= nil then return mode end
  return lfs.attributes(path, "mode")
end

local function rmrf(path)
  local mode = path_mode(path)
  if mode == nil then return end
  if mode == "directory" then
    local names = {}
    local ok, iter, state, ctrl = pcall(lfs.dir, path)
    if ok then
      for name in iter, state, ctrl do
        if name ~= "." and name ~= ".." then names[#names + 1] = name end
      end
    end
    for _, name in ipairs(names) do rmrf(path .. "/" .. name) end
    lfs.rmdir(path)
  else
    remove_file(path)
  end
end

function M.remove(path)
  if type(path) == "table" then path = path.dst end
  if type(path) ~= "string" or path == "" then return true end
  path = M.normalize(path)
  rmrf(path)
  if M.exists(path) then return nil, "删不掉: " .. path end
  return true
end

function M.rmdir(path)
  if path == nil or path == "" then return nil, "路径为空" end
  return lfs.rmdir(M.normalize(path))
end

function M.find_on_path(names, env_fn, exists_fn)
  if type(names) == "string" then names = { names } end
  local env = env_fn or os.getenv
  local exists = exists_fn or is_file
  local result = {}
  local raw = env("PATH") or ""
  for entry in (raw .. ";"):gmatch("([^;]*);") do
    entry = entry:gsub("^" .. DQUOTE, ""):gsub(DQUOTE .. "$", "")
    if entry ~= "" then
      local dir = M.normalize(entry):gsub("/+$", "")
      for _, name in ipairs(names) do
        local full = dir .. "/" .. name
        if exists(full) then result[#result + 1] = full end
      end
    end
  end
  return result
end

-- 对尾随反斜杠加倍：CRT 会把引号前的反斜杠当转义，尾随反斜杠跟着闭合引号会被吃掉。
local function double_trailing_backslashes(s)
  local n = #s
  local i = n
  while i >= 1 and s:sub(i, i) == BACKSLASH do i = i - 1 end
  local trailing = n - i
  if trailing > 0 then return s .. string.rep(BACKSLASH, trailing) end
  return s
end

-- cmd 语法引用：整段双引号包裹，内部引号双写成 ""（cmd + CRT 两层都能还原）。
-- 始终加引号还能让 & | < > ( ) 等 cmd 元字符在引号内保持字面。
local function quote(value)
  local s = tostring(value)
  s = s:gsub(DQUOTE, DQUOTE .. DQUOTE)
  s = double_trailing_backslashes(s)
  return DQUOTE .. s .. DQUOTE
end
local dir_counter = 0

local function unique_dir(base, prefix, label)
  for _ = 1, 1000 do
    dir_counter = dir_counter + 1
    local dir = string.format("%s/%s-%d-%06d", base, prefix, os.time(), dir_counter)
    if lfs.mkdir(dir) then return dir end
  end
  error(string.format("%s: 无法在 %s 下创建临时目录", label, base), 0)
end

local function capture_dir(spec, label)
  assert(type(spec) == "table", label .. " 需要一个 table 参数")
  local base, base_err = M.absolute(spec.tmp_dir or "tmp")
  assert(base, label .. ".tmp_dir 无效: " .. tostring(base_err))
  M.ensure_dir(base)
  return unique_dir(base, "seam-capture", label)
end

function M.capture(spec)
  local dir = capture_dir(spec, "seam.capture")
  local out = dir .. "/out.log"
  local code = M.spawn({ argv = spec.argv, cwd = spec.cwd, env = spec.env, stdout = out, stderr = out })
  local body = M.read_file(out) or ""
  M.remove(dir)
  return code, body
end

function M.capture_split(spec)
  local dir = capture_dir(spec, "seam.capture_split")
  local out, err = dir .. "/out.log", dir .. "/err.log"
  local code = M.spawn({ argv = spec.argv, cwd = spec.cwd, env = spec.env, stdout = out, stderr = err })
  local stdout, stderr = M.read_file(out) or "", M.read_file(err) or ""
  M.remove(dir)
  return code, stdout, stderr
end

local function has_output(text)
  return (text:gsub("%s", "")) ~= ""
end

-- 一次真实调用验证：--version 有非空输出且退 0；Lua 5.4 只认 -v，故回退 -v。
-- 两者都不满足即判不可用（防止 0 字节假壳 python3）。
local function version_ok(exe)
  local code, out = M.capture({ argv = { exe, "--version" } })
  if code == 0 and has_output(out) then return true end
  code, out = M.capture({ argv = { exe, "-v" } })
  return code == 0 and has_output(out)
end

local which_cache = {}

function M.which(name)
  local cache_key = tostring(name) .. "\0" .. (os.getenv("PATH") or "")
  local cached = which_cache[cache_key]
  if cached ~= nil and M.exists(cached) then return cached end
  local names
  if name:match("%.[%a]+$") then
    names = { name }
  else
    names = { name .. ".exe", name .. ".bat" }
  end
  for _, exe in ipairs(M.find_on_path(names, nil, M.exists)) do
    if version_ok(exe) then
      which_cache[cache_key] = exe
      return exe
    end
  end
  return nil
end

local function env_assignments(env)
  local parts = {}
  if not env then return parts end
  local keys = {}
  for k in pairs(env) do keys[#keys + 1] = k end
  table.sort(keys)
  for _, k in ipairs(keys) do
    parts[#parts + 1] = "set " .. quote(tostring(k) .. "=" .. tostring(env[k]))
  end
  return parts
end

local function render_argv(argv)
  local rendered = {}
  for i = 1, #argv do rendered[i] = quote(argv[i]) end
  return table.concat(rendered, " ")
end

local function assert_line_limit(text, label)
  if #text > CMD_LINE_LIMIT then
    error(string.format("%s：命令行超过 cmd %d 字符上限（实际 %d 字符）：%s...",
      label, CMD_LINE_LIMIT, #text, text:sub(1, 160)), 0)
  end
end

local function resolve_redirect_path(path, label)
  if not path then return nil end
  local abs_path, err = M.absolute(path)
  if not abs_path then error(label .. " 无效: " .. tostring(err), 0) end
  return abs_path
end

function M.spawn(spec)
  assert(type(spec) == "table", "spawn 需要一个 table 参数")
  local argv = spec.argv
  assert(type(argv) == "table" and #argv > 0, "spawn.argv 必须是非空字符串数组")

  local stdout_path = resolve_redirect_path(spec.stdout, "spawn.stdout")
  local stderr_path = resolve_redirect_path(spec.stderr, "spawn.stderr")

  local parts = {}
  if spec.cwd then
    parts[#parts + 1] = "cd /d " .. quote(spec.cwd) .. " &&"
  end
  for _, assign in ipairs(env_assignments(spec.env)) do parts[#parts + 1] = assign .. " &&" end

  local command = render_argv(argv)

  if stdout_path and stderr_path and stdout_path == stderr_path then
    command = command .. " > " .. quote(stdout_path) .. " 2>&1"
  else
    if stdout_path then command = command .. " > " .. quote(stdout_path) end
    if stderr_path then command = command .. " 2> " .. quote(stderr_path) end
  end
  parts[#parts + 1] = command

  local line = "@" .. table.concat(parts, " ")
  assert_line_limit(line, "seam.spawn")
  local _, _, code = os.execute(line)
  return tonumber(code) or 1
end

-- 目标是不是「cmd 会把控制权交给它」的那种：批处理要 call，否则 run.cmd 后面的退出码与
-- 完成标记一行都不会执行；没有扩展名的命令同样要 call（PATH 上命中的往往正是 .bat）。
local function needs_call(cmd)
  if cmd:match("%.[Bb][Aa][Tt]$") or cmd:match("%.[Cc][Mm][Dd]$") then return true end
  return not cmd:match("%.[%w]+$")
end

local function prepare_bg_handle(spec)
  assert(type(spec) == "table", "spawn_bg 需要一个 table 参数")
  local argv = spec.argv
  assert(type(argv) == "table" and #argv > 0, "spawn_bg.argv 必须是非空字符串数组")

  -- Windows cmd 的 start 传相对路径不会查当前目录而会静默退 0，且 run.cmd 会先 cd /d spec.cwd，故临时目录须先绝对化。
  local base, base_err = M.absolute(spec.tmp_dir or "tmp")
  assert(base, "spawn_bg.tmp_dir 无效: " .. tostring(base_err))
  M.ensure_dir(base)
  local dir = unique_dir(base, "seam-bg", "seam.spawn_bg")

  local handle = {
    dir = dir,
    cmd = dir .. "/run.cmd",
    out = dir .. "/out.log",
    code = dir .. "/code.txt",
    done = dir .. "/done.txt",
    pid_file = dir .. "/pid.txt",
  }

  local command = render_argv(argv)

  local lines = { "@echo off" }
  for _, assign in ipairs(env_assignments(spec.env)) do lines[#lines + 1] = assign end
  local lead = needs_call(argv[1]) and "call " or ""
  local prefix = ""
  if spec.cwd then prefix = "cd /d " .. quote(spec.cwd) .. " && " end
  lines[#lines + 1] = prefix .. lead .. command .. " > " .. quote(handle.out) .. " 2>&1"
  lines[#lines + 1] = ">" .. quote(handle.code) .. " echo %ERRORLEVEL%"
  lines[#lines + 1] = ">" .. quote(handle.done) .. " echo ok"
  lines[#lines + 1] = "exit"

  local longest = ""
  for _, text in ipairs(lines) do
    if #text > #longest then longest = text end
  end
  if #longest > CMD_LINE_LIMIT then
    rmrf(dir)
    assert_line_limit(longest, "seam.spawn_bg")
  end

  local file = assert(io.open(handle.cmd, "wb"), handle.cmd .. " 建不出来")
  file:write(table.concat(lines, "\r\n") .. "\r\n")
  file:close()
  return handle, base
end

local function ps_single_quote(s)
  return "'" .. tostring(s):gsub("'", "''") .. "'"
end

-- 批量启动后台子进程：单个短命 PowerShell 启动器一次性发射全部 cmd，记录 PID 后立即退出，
-- 避免多路分片串行冷启动多个常驻 PowerShell。
function M.spawn_bg_batch(specs)
  assert(type(specs) == "table", "spawn_bg_batch 需要一个 spec 数组")
  if #specs == 0 then return {} end

  local handles = {}
  local first_base = nil
  local ok_prep, prep_err = pcall(function()
    for i = 1, #specs do
      local h, base = prepare_bg_handle(specs[i])
      handles[i] = h
      if not first_base then first_base = base end
    end
  end)
  if not ok_prep then
    for i = 1, #handles do rmrf(handles[i].dir) end
    error(prep_err, 0)
  end

  local exe = powershell_exe()
  if exe then
    dir_counter = dir_counter + 1
    local ps_path = string.format("%s/seam-launch-batch-%d-%06d.ps1", first_base, os.time(), dir_counter)
    local ps_lines = {
      "$comspec = $env:ComSpec",
      "if (-not $comspec) { $comspec = 'cmd.exe' }",
    }
    for i = 1, #handles do
      local h = handles[i]
      local cmd_win = M.normalize(h.cmd):gsub("/", BACKSLASH)
      local pid_win = M.normalize(h.pid_file):gsub("/", BACKSLASH)
      ps_lines[#ps_lines + 1] = "$psi = [System.Diagnostics.ProcessStartInfo]::new()"
      ps_lines[#ps_lines + 1] = "$psi.FileName = $comspec"
      ps_lines[#ps_lines + 1] = "$psi.Arguments = '/d /c \"' + " .. ps_single_quote(cmd_win) .. " + '\"'"
      ps_lines[#ps_lines + 1] = "$psi.UseShellExecute = $false"
      ps_lines[#ps_lines + 1] = "$psi.CreateNoWindow = $true"
      ps_lines[#ps_lines + 1] = "$p = [System.Diagnostics.Process]::Start($psi)"
      ps_lines[#ps_lines + 1] = "[System.IO.File]::WriteAllText(" .. ps_single_quote(pid_win) .. ", [string]$p.Id)"
      ps_lines[#ps_lines + 1] = "$p.Dispose()"
    end
    local ok_w, err_w = M.write_file(ps_path, table.concat(ps_lines, "\n") .. "\n")
    if not ok_w then
      for i = 1, #handles do rmrf(handles[i].dir) end
      error("写 spawn_bg_batch 启动脚本失败: " .. tostring(err_w), 0)
    end
    -- 重定向到 nul 防止子进程继承外层管道句柄导致 capture 阻塞。
    local _, _, lcode = os.execute("@" .. quote(exe)
      .. " -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "
      .. quote(ps_path) .. " > nul 2>&1")
    M.remove(ps_path)
    if lcode ~= 0 then
      local details = {}
      for i = 1, #handles do
        details[#details + 1] = handles[i].cmd .. "\n" .. (M.read_file(handles[i].out) or "")
        rmrf(handles[i].dir)
      end
      error(string.format("seam.spawn_bg: 子进程启动失败（退出码 %s）: %s",
        tostring(lcode), table.concat(details, "\n")), 0)
    end
  else
    for i = 1, #handles do
      local h = handles[i]
      local _, _, code = os.execute("@start /B " .. quote("") .. " cmd /c " .. quote(h.cmd) .. " > nul 2>&1")
      if code ~= 0 then
        local output = M.read_file(h.out) or ""
        for j = 1, #handles do rmrf(handles[j].dir) end
        error(string.format("seam.spawn_bg: 子进程启动失败: %s\n%s", h.cmd, output), 0)
      end
    end
  end

  local BG_LAUNCH_POLL_MAX_ATTEMPTS = 2000
  local BG_LAUNCH_POLL_INTERVAL_MS = 25
  local BG_LAUNCH_TIMEOUT_MS = BG_LAUNCH_POLL_MAX_ATTEMPTS * BG_LAUNCH_POLL_INTERVAL_MS
  -- start 找不到目标时退出码仍是 0（静默什么都不做），所以还要求证据：子进程一启动就建 out.log
  -- （重定向在命令跑之前就建好）。窗口给到 50 秒：多路同起、叠上杀软扫描时宁可多等也别误判成没起来。
  local started = {}
  local ready_count = 0
  for _ = 1, BG_LAUNCH_POLL_MAX_ATTEMPTS do
    for i = 1, #handles do
      if not started[i] then
        local h = handles[i]
        if M.exists(h.out) or M.exists(h.done) then
          started[i] = true
          ready_count = ready_count + 1
        end
      end
    end
    if ready_count == #handles then return handles end
    M.sleep(BG_LAUNCH_POLL_INTERVAL_MS)
  end
  for i = 1, #handles do
    if not started[i] then
      local h = handles[i]
      error(string.format("seam.spawn_bg: start 之后 %g 秒内没有生成 %s，子进程没起来：%s",
        BG_LAUNCH_TIMEOUT_MS / 1000, h.out, h.cmd), 0)
    end
  end
  return handles
end

function M.spawn_bg(spec)
  return M.spawn_bg_batch({ spec })[1]
end

function M.bg_done(handle)
  assert(type(handle) == "table" and handle.done, "bg_done 需要一个 spawn_bg 返回的句柄")
  if not M.exists(handle.done) then return nil end
  return tonumber(((M.read_file(handle.code) or ""):gsub("%s", ""))) or 1
end

function M.bg_output(handle)
  assert(type(handle) == "table" and handle.out, "bg_output 需要一个 spawn_bg 返回的句柄")
  return M.read_file(handle.out) or ""
end

-- 终止后台分片的整棵子进程树（保留日志目录与 out.log 供超时诊断）。
function M.kill_bg(handle)
  if type(handle) ~= "table" or type(handle.dir) ~= "string" then return false end
  local pid_path = handle.pid_file or (handle.dir .. "/pid.txt")
  local pid = nil
  for _ = 1, 10 do
    pid = tonumber((M.read_file(pid_path) or ""):match("%d+"))
    if pid or not M.exists(handle.out) then break end
    M.sleep(20)
  end
  if pid and pid > 0 then
    local log_path = handle.dir .. "/kill.log"
    M.spawn({
      argv = { "taskkill", "/PID", tostring(math.floor(pid)), "/T", "/F" },
      stdout = log_path, stderr = log_path,
    })
  end
  return true
end

-- 不能只删一次：完成标记由子进程最后一行写，我们读到时它往往还没退出，句柄没关，
-- 这时 lfs.dir 或 os.remove 会撞上共享冲突、整轮什么都没删掉（实测留下过完整的 run.cmd/out.log）。
-- 所以中间退避再试。
function M.bg_close(handle)
  if type(handle) ~= "table" or not handle.dir then return true end
  for _ = 1, 10 do
    rmrf(handle.dir)
    if not M.exists(handle.dir) then return true end
    M.sleep(50)
  end
  return false
end

-- 分级睡眠：<=20ms 短临界区保留低延迟自旋；更长等待优先用 luasystem 原生 system.sleep，
-- 无 luasystem 时用 PowerShell [Thread]::Sleep 真睡眠兜底（严禁 timeout.exe / ping 回退与长自旋）。
function M.sleep(ms)
  local duration = tonumber(ms) or 0
  if duration <= 0 then return end
  if duration <= SHORT_SLEEP_MS then
    local deadline = os.clock() + duration / 1000
    while os.clock() < deadline do end
    return
  end
  local n_sleep = native_sleep_fn()
  if n_sleep and pcall(n_sleep, duration / 1000) then return end
  local exe = powershell_exe()
  if exe then
    local code = M.spawn({
      argv = { exe, "-NoProfile", "-NonInteractive", "-Command",
        "[System.Threading.Thread]::Sleep(" .. math.floor(duration) .. ")" },
    })
    if code == 0 then return end
  end
  -- 极端无原生 sleep 且无 PowerShell 环境：短分片轮转到单调墙钟截止时间，避免 CPU 时钟冻结导致死循环。
  local deadline = wall_time() + duration / 1000
  while wall_time() < deadline do end
end

-- 阻塞等待任一后台分片句柄的 done 标记出现，最多等 max_ms 毫秒；有标记立即返回，等待期间不烧 CPU。
function M.wait_any_bg(handles, max_ms)
  assert(type(handles) == "table", "wait_any_bg 需要句柄数组")
  local limit = tonumber(max_ms) or 0
  if limit <= 0 then return end
  local paths = {}
  for _, h in ipairs(handles) do
    local p = (type(h) == "table") and h.done or h
    if type(p) == "string" and p ~= "" then paths[#paths + 1] = p end
  end
  local function any_done()
    for _, p in ipairs(paths) do
      if M.exists(p) then return true end
    end
    return false
  end

  if any_done() then return end

  local n_sleep = native_sleep_fn()
  if n_sleep or #paths == 0 then
    local deadline = wall_time() + limit / 1000
    while not any_done() do
      local remain = (deadline - wall_time()) * 1000
      if remain <= 0 then break end
      if n_sleep then
        n_sleep(math.min(POLL_SLICE_MS, remain) / 1000)
      else
        M.sleep(math.min(POLL_SLICE_MS, remain))
      end
    end
    return
  end

  -- 无 luasystem 时用单个 PowerShell 进程内部循环睡眠并轮询标记集合，只在有分片完成或超时时返回。
  local exe = powershell_exe()
  if exe then
    local quoted = {}
    for i, p in ipairs(paths) do
      quoted[i] = "'" .. M.normalize(p):gsub("'", "''") .. "'"
    end
    local ms = math.max(1, math.floor(limit))
    local script = "try { $end = [DateTime]::UtcNow.AddMilliseconds(" .. ms .. "); "
      .. "$paths = @(" .. table.concat(quoted, ",") .. "); "
      .. "while ([DateTime]::UtcNow -lt $end) { foreach ($p in $paths) { "
      .. "if ([System.IO.File]::Exists($p)) { exit 0 } }; "
      .. "[System.Threading.Thread]::Sleep(25) } } catch { }"
    local code = M.spawn({ argv = { exe, "-NoProfile", "-NonInteractive", "-Command", script } })
    if code == 0 then return end
  end
  local deadline = wall_time() + limit / 1000
  while not any_done() and wall_time() < deadline do
    M.sleep(math.min(POLL_SLICE_MS, (deadline - wall_time()) * 1000))
  end
end

-- 子进程采样优先用 PowerShell 7（pwsh.exe）避免 Windows PowerShell 5.1 的环境键大小写兼容问题；
-- 参数经换行文件传入并由脚本内 CRT 引号规则拼接，规避 -ArgumentList 空格/引号拆坏。
local measure_ps_cache = nil
local function measure_powershell_exe()
  if measure_ps_cache == nil then
    local pwsh = M.find_on_path({ "pwsh.exe" })[1]
    measure_ps_cache = pwsh or powershell_exe() or false
  end
  return measure_ps_cache or nil
end

local MEASURE_CHILD_PS = [=[
param([string]$SpecFile, [int]$SampleMs, [string]$WorkDir, [string]$ReadyFile = "")

function ConvertTo-CrtArg([string]$s) {
  if ($s.Length -gt 0 -and $s -notmatch '[\s"]') { return $s }
  $e = [System.Text.RegularExpressions.Regex]::Replace($s, '(\\*)"', '$1$1\"')
  $e = [System.Text.RegularExpressions.Regex]::Replace($e, '(\\+)$', '$1$1')
  return '"' + $e + '"'
}

$lines = [System.IO.File]::ReadAllLines($SpecFile)
$exe = $lines[0]
$argList = @()
for ($i = 1; $i -lt $lines.Length; $i++) {
  $argList += (ConvertTo-CrtArg $lines[$i])
}
$argString = $argList -join ' '

$sw = [System.Diagnostics.Stopwatch]::StartNew()
if ($argList.Count -gt 0) {
  $p = Start-Process -FilePath $exe -ArgumentList $argString -WorkingDirectory $WorkDir -WindowStyle Hidden -PassThru
} else {
  $p = Start-Process -FilePath $exe -WorkingDirectory $WorkDir -WindowStyle Hidden -PassThru
}
$baseCpuMs = 0.0
if (-not [string]::IsNullOrEmpty($ReadyFile)) {
  $waitSw = [System.Diagnostics.Stopwatch]::StartNew()
  while (-not [System.IO.File]::Exists($ReadyFile) -and -not $p.HasExited -and $waitSw.ElapsedMilliseconds -lt 10000) {
    Start-Sleep -Milliseconds 10
  }
  try { $baseCpuMs = (Get-Process -Id $p.Id -ErrorAction Stop).CPU * 1000.0 } catch { $baseCpuMs = 0.0 }
  $sw.Restart()
}
Start-Sleep -Milliseconds $SampleMs
$cpuMs = -1.0
try {
  $curCpuMs = (Get-Process -Id $p.Id -ErrorAction Stop).CPU * 1000.0
  $cpuMs = [Math]::Max(0.0, $curCpuMs - $baseCpuMs)
} catch {}
$p.WaitForExit()
$sw.Stop()
$inv = [System.Globalization.CultureInfo]::InvariantCulture
$out = "cpu_ms=" + [string]::Format($inv, "{0:F1}", $cpuMs) + ";wall_ms=" + [string]::Format($inv, "{0}", $sw.ElapsedMilliseconds) + ";exit=" + [string]::Format($inv, "{0}", $p.ExitCode)
Write-Output $out
]=]

-- 以隐藏窗口启动子进程并在 sample_ms 时采样累计 CPU 毫秒数，随后等待子进程退出。
-- 实测约束（Issue #136）：Start-Process 不带 -WindowStyle Hidden 会经 ShellExecute 触发 Windows Terminal
-- 可见窗口委派；不用 -RedirectStandardOutput 是因为 NO_PROXY/no_proxy 并存时 ShellExecute 重定向抛异常，
-- 且 stdout/stderr 继承句柄不跨 ShellExecute 可靠传递。子进程输出由调用方自行落盘或外层 seam.capture 处理。
function M.measure_child(spec)
  assert(type(spec) == "table", "measure_child 需要一个 table 参数")
  local argv = spec.argv
  assert(type(argv) == "table" and #argv > 0, "measure_child.argv 必须是非空字符串数组")
  for _, arg in ipairs(argv) do
    assert(type(arg) == "string", "measure_child.argv 元素必须是字符串")
    assert(arg:find("[\r\n]") == nil, "measure_child.argv 元素不得包含换行符")
  end
  local sample_ms = tonumber(spec.sample_ms)
  assert(sample_ms ~= nil and sample_ms > 0, "measure_child.sample_ms 必须是正数毫秒")

  local ps_exe = measure_powershell_exe()
  assert(ps_exe, "measure_child: 找不到 PowerShell（pwsh.exe 或 powershell.exe）")

  local work_dir = assert(M.absolute(spec.cwd or "."))
  local base = assert(M.absolute(spec.tmp_dir or "tmp"))
  M.ensure_dir(base)
  local dir = unique_dir(base, "seam-measure", "seam.measure_child")

  local spec_path = dir .. "/args.txt"
  local ps_path = dir .. "/measure.ps1"
  local ok_write, err_write = M.write_file(spec_path, table.concat(argv, "\n") .. "\n")
  if not ok_write then
    rmrf(dir)
    return nil, err_write
  end
  ok_write, err_write = M.write_file(ps_path, MEASURE_CHILD_PS .. "\n")
  if not ok_write then
    rmrf(dir)
    return nil, err_write
  end

  local ready_file = ""
  if type(spec.ready_file) == "string" and spec.ready_file ~= "" then
    ready_file = assert(M.absolute(spec.ready_file))
  end
  local ok, code, out = pcall(M.capture, {
    argv = {
      ps_exe, "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
      "-File", ps_path, spec_path, tostring(math.floor(sample_ms)), work_dir, ready_file,
    },
    cwd = work_dir,
    tmp_dir = dir,
  })
  rmrf(dir)

  if not ok then return nil, tostring(code) end
  if code ~= 0 then
    return nil, string.format("seam.measure_child PowerShell 采样失败（退出码 %s）: %s",
      tostring(code), tostring(out))
  end

  out = tostring(out or "")
  local cpu_ms = tonumber(out:match("cpu_ms=([%-%d%.]+)"))
  local wall_ms = tonumber(out:match("wall_ms=(%d+)"))
  local exit_code = tonumber(out:match("exit=(%-?%d+)"))
  if not cpu_ms or not wall_ms or not exit_code then
    return nil, "seam.measure_child 输出解析失败: " .. out
  end
  return { cpu_ms = cpu_ms, wall_ms = wall_ms, exit_code = exit_code }
end

function M.windows_env(name)
  local value = os.getenv(name)
  if value == nil then return nil end
  return M.normalize(value)
end

-- editor-cli 可执行文件解析顺序：环境变量 EGGITOR_CLI（存在且是文件）→
-- <USERPROFILE>/.eggitor/cli/editor-cli.exe → PATH 上的 editor-cli.exe / editor-cli。
-- 都找不到时返回 nil 与可操作原因。
function M.editor_cli()
  local env = os.getenv
  local exists = is_file

  local explicit = env(EDITOR_CLI_ENV)
  if explicit and explicit ~= "" then
    explicit = M.normalize(explicit)
    if exists(explicit) then return explicit end
  end

  local home = env("USERPROFILE") or env("HOME")
  local default
  if home and home ~= "" then
    default = M.normalize(home) .. "/" .. EDITOR_CLI_REL
    if exists(default) then return default end
  end

  local found = M.find_on_path({ "editor-cli.exe", "editor-cli" }, env, exists)[1]
  if found then return found end

  return nil, string.format(
    "找不到 editor-cli（已查 EGGITOR_CLI、默认路径 %s、PATH）：%s",
    default or "（USERPROFILE 未设置）", EDITOR_CLI_HINT)
end

return M
