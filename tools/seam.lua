-- 工具层唯一平台接缝：路径归一、文件系统、进程执行、睡眠/等待、工作区解析与统一退出码。
local lfs = require("lfs")

local M = {
  EDITOR_CLI_ENV = "EGGITOR_CLI", EDITOR_CLI_REL = ".eggitor/cli/editor-cli.exe",
  WORKSPACE_CONFIG = ".eggy-workspace",
}
M.EDITOR_CLI_HINT = "启动一次蛋仔 PC 编辑器以准备 CLI，或设置环境变量 " .. M.EDITOR_CLI_ENV .. " 指向 editor-cli.exe"

local IS_POSIX = package.config:sub(1, 1) == "/"
local BACKSLASH, DQUOTE = string.char(92), string.char(34)
local CMD_LINE_LIMIT, RETRY_TIMES, RETRY_MS, SHORT_SLEEP_MS, POLL_SLICE_MS = 8191, 5, 50, 20, 50
local sys_cache, ps_cache, dir_counter, which_cache = nil, nil, 0, {}

local exit_code = { OK = 0, FAILURE = 1, USAGE = 2, UNAVAILABLE = 3 }
function exit_code.unavailable(msg) error({ code = exit_code.UNAVAILABLE, msg = msg }, 0) end
function exit_code.protect(fn, ...)
  local ok, res = pcall(fn, ...)
  if not ok then
    local u = type(res) == "table" and res.code == exit_code.UNAVAILABLE
    io.stderr:write(tostring(u and res.msg or res) .. "\n")
    return u and exit_code.UNAVAILABLE or exit_code.FAILURE
  end
  return type(res) == "number" and res or exit_code.OK
end
M.exit_code = exit_code

local function load_system()
  if sys_cache == nil then
    local ok, s = pcall(require, "system")
    sys_cache = (ok and type(s) == "table") and s or false
  end
  return sys_cache or nil
end

local function attr(p, f) return p ~= nil and lfs.attributes(tostring(p), f) or nil end
local function is_file(p) return attr(p, "mode") == "file" end
local function sh_bin() return is_file("/bin/sh") and "/bin/sh" or "sh" end

local function ps_exe()
  if ps_cache == nil then
    ps_cache = M.find_on_path(IS_POSIX and { "pwsh" } or { "powershell.exe", "pwsh.exe" })[1] or false
  end
  return ps_cache or nil
end

local function run_ps(extra)
  local exe = ps_exe()
  if not exe then return nil end
  local argv = { exe, "-NoProfile", "-NonInteractive" }
  for _, a in ipairs(extra) do argv[#argv + 1] = a end
  return M.spawn({ argv = argv })
end

function M.wall_time()
  local s, ok, now = load_system(), false, nil
  if s and type(s.monotime) == "function" then ok, now = pcall(s.monotime) end
  return (ok and type(now) == "number") and now or os.time()
end

function M.normalize(p) return p ~= nil and (tostring(p):gsub(BACKSLASH, "/")) or nil end
function M.strip_utf8_bom(t) return type(t) == "string" and (t:gsub("^\239\187\191", "")) or t end
function M.exists(p) return attr(p) ~= nil end
function M.is_dir(p) return attr(p, "mode") == "directory" end
function M.size(p) return attr(p, "size") end
function M.mtime(p) return attr(p, "modification") end
function M.windows_env(n) return M.normalize(os.getenv(n)) end

function M.is_absolute(p)
  p = p ~= nil and M.normalize(p) or nil
  return p ~= nil and (p:match("^%a:/") ~= nil or (IS_POSIX and p:sub(1, 1) == "/")
    or (not IS_POSIX and p:sub(1, 2) == "//"))
end

function M.absolute(path)
  local p = path ~= nil and M.normalize(tostring(path)) or ""
  if p == "" then return nil, "路径为空" end
  if not M.is_absolute(p) then
    local cwd = lfs.currentdir()
    if not cwd then return nil, "无法读取当前工作目录" end
    p = M.normalize(cwd) .. "/" .. p
  end
  local unc, lead, segs = p:sub(1, 2) == "//", p:sub(1, 1) == "/", {}
  for seg in p:gmatch("[^/]+") do
    if seg == ".." and #segs > 0 and segs[#segs] ~= ".." then segs[#segs] = nil
    elseif seg ~= "." and not (seg == ".." and lead) then segs[#segs + 1] = seg end
  end
  local body = table.concat(segs, "/")
  if unc then return "//" .. body end
  return (IS_POSIX and lead) and ("/" .. body) or (body:match("^%a:$") and (body .. "/") or body)
end

local function dir_names(path, strict)
  local ok, iter, st, ctrl = pcall(lfs.dir, path)
  if not ok then
    if strict then error("seam: 读取目录失败 " .. tostring(path) .. "（" .. tostring(iter) .. "）", 0) end
    return {}
  end
  local names = {}
  for n in iter, st, ctrl do
    if n ~= "." and n ~= ".." then names[#names + 1] = n end
  end
  return names
end

function M.list_entries(dir)
  if not M.is_dir(dir) then return {} end
  local out = {}
  for _, n in ipairs(dir_names(dir, true)) do out[#out + 1] = { name = n, dir = M.is_dir(dir .. "/" .. n) } end
  table.sort(out, function(a, b) return a.name < b.name end)
  return out
end

function M.list_files(dir)
  if not M.is_dir(dir) then return nil end
  local acc = {}
  local function walk(cur, pfx)
    for _, n in ipairs(dir_names(cur, true)) do
      local full, mode = cur .. "/" .. n, lfs.attributes(cur .. "/" .. n, "mode")
      if mode == "directory" then walk(full, pfx .. n .. "/")
      elseif mode == "file" then acc[#acc + 1] = pfx .. n end
    end
  end
  walk(tostring(dir), "")
  table.sort(acc)
  return acc
end

function M.ensure_dir(path)
  path = M.normalize(path)
  if path == "" or M.is_dir(path) or path:match("^%a:/?$") then return end
  local parent = path:match("^(.*)/[^/]*$")
  if parent and parent ~= "" and parent ~= path then M.ensure_dir(parent) end
  lfs.mkdir(path)
end

function M.read_file(path)
  if path == nil then return nil, "路径为空" end
  local f, err = io.open(tostring(path), "rb")
  if not f then return nil, err end
  local body = f:read("a") or ""
  f:close()
  return body
end

local function retry(times, delay_ms, fn)
  local ok, err
  for i = 1, times do
    ok, err = fn()
    if ok then return true end
    if i < times then M.sleep(delay_ms) end
  end
  return false, err
end

function M.write_file(path, body, opts)
  if path == nil or path == "" then return nil, "路径为空" end
  path = M.normalize(path)
  local dir = path:match("^(.*)/[^/]*$")
  if dir and dir ~= "" then M.ensure_dir(dir) end
  local tries = (opts and opts.retries) or RETRY_TIMES
  local ok, err = retry(tries, RETRY_MS, function()
    local f, oerr = io.open(path, "wb")
    if not f then return nil, oerr end
    local wok, werr = f:write(body)
    local cok, cerr = f:close()
    return (wok and cok) or nil, wok and cerr or werr
  end)
  if ok then return true end
  return nil, string.format("写入 %s 失败（已试 %d 次）：%s", path, tries, tostring(err))
end

local function rmrf(path)
  local ok_s, mode = pcall(lfs.symlinkattributes, path, "mode")
  if not ok_s or mode == nil then mode = lfs.attributes(path, "mode") end
  if mode == "directory" then
    for _, n in ipairs(dir_names(path, false)) do rmrf(path .. "/" .. n) end
    lfs.rmdir(path)
  elseif mode ~= nil then
    retry(RETRY_TIMES, RETRY_MS, function() return os.remove(path) or not M.exists(path) end)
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
  names = type(names) == "string" and { names } or names
  local env, exists, res = env_fn or os.getenv, exists_fn or is_file, {}
  local raw = env("PATH") or ""
  local is_win = raw:match('^;*"?%a:[\\/]') ~= nil or raw:match(';"?%a:\\') ~= nil
    or (env_fn ~= nil and not raw:match("^/") and raw:find(";", 1, true) ~= nil and raw:find(":", 1, true) == nil)
  local sep = (IS_POSIX and not is_win) and ":" or ";"
  for entry in (raw .. sep):gmatch("([^" .. sep .. "]*)" .. sep) do
    local dir = M.normalize(entry:gsub("^" .. DQUOTE, ""):gsub(DQUOTE .. "$", "")):gsub("/+$", "")
    for _, name in ipairs(dir ~= "" and names or {}) do
      if exists(dir .. "/" .. name) then res[#res + 1] = dir .. "/" .. name end
    end
  end
  return res
end

-- POSIX sh 单引号转义；Windows cmd 双引号 + 尾随反斜杠加倍（规避 CRT 引号吞尾杠）。
local function quote_arg(value)
  if IS_POSIX then return "'" .. tostring(value):gsub("'", "'\\''") .. "'" end
  local s = tostring(value):gsub(DQUOTE, DQUOTE .. DQUOTE)
  local tail = s:match(BACKSLASH .. "+$")
  return DQUOTE .. (tail and (s .. tail) or s) .. DQUOTE
end

local function cd_cmd(cwd) return (IS_POSIX and "cd " or "cd /d ") .. quote_arg(cwd) end

local function env_assignments(env)
  local parts, keys = {}, {}
  for k in pairs(env or {}) do keys[#keys + 1] = k end
  table.sort(keys)
  for _, k in ipairs(keys) do
    local key = tostring(k)
    if IS_POSIX then
      assert(key:match("^[%a_][%w_]*$") ~= nil, "seam: 非法环境变量名: " .. key)
      parts[#parts + 1] = "export " .. key .. "=" .. quote_arg(env[k])
    else
      parts[#parts + 1] = "set " .. quote_arg(key .. "=" .. tostring(env[k]))
    end
  end
  return parts
end

local function render_argv(argv)
  local out = {}
  for i = 1, #argv do out[i] = quote_arg(argv[i]) end
  return table.concat(out, " ")
end

local function unique_dir(base, prefix, label)
  for _ = 1, 1000 do
    dir_counter = dir_counter + 1
    local dir = string.format("%s/%s-%d-%06d", base, prefix, os.time(), dir_counter)
    if lfs.mkdir(dir) then return dir end
  end
  error(label .. ": 无法在 " .. base .. " 下创建临时目录", 0)
end

local function capture_impl(spec, split)
  local label = split and "seam.capture_split" or "seam.capture"
  assert(type(spec) == "table", label .. " 需要一个 table 参数")
  local base, berr = M.absolute(spec.tmp_dir or "tmp")
  assert(base, label .. ".tmp_dir 无效: " .. tostring(berr))
  M.ensure_dir(base)
  local dir = unique_dir(base, "seam-capture", label)
  local out, err_p = dir .. "/out.log", split and (dir .. "/err.log") or (dir .. "/out.log")
  local ok, res = pcall(M.spawn, { argv = spec.argv, cwd = spec.cwd, env = spec.env, stdout = out, stderr = err_p })
  local so, se = ok and (M.read_file(out) or "") or nil, (ok and split) and (M.read_file(err_p) or "") or nil
  M.remove(dir)
  if not ok then error(res, 0) end
  if split then return res, so, se end
  return res, so
end

function M.capture(spec) return capture_impl(spec, false) end
function M.capture_split(spec) return capture_impl(spec, true) end

function M.which(name)
  local key = tostring(name) .. "\0" .. (os.getenv("PATH") or "")
  if which_cache[key] and M.exists(which_cache[key]) then return which_cache[key] end
  local names = (IS_POSIX or name:match("%.[%a]+$")) and { name } or { name .. ".exe", name .. ".bat" }
  for _, exe in ipairs(M.find_on_path(names, nil, M.exists)) do
    for _, flag in ipairs({ "--version", "-v" }) do
      local code, out = M.capture({ argv = { exe, flag } })
      if code == 0 and (out:gsub("%s", "")) ~= "" then
        which_cache[key] = exe
        return exe
      end
    end
  end
end

local function assert_line_limit(text, label)
  if #text > CMD_LINE_LIMIT then
    error(string.format("%s：命令行超过 cmd %d 字符上限（实际 %d）：%s...",
      label, CMD_LINE_LIMIT, #text, text:sub(1, 160)), 0)
  end
end

function M.spawn(spec)
  assert(type(spec) == "table" and type(spec.argv) == "table" and #spec.argv > 0, "spawn.argv 必须是非空字符串数组")
  local redir, parts = {}, {}
  for _, k in ipairs({ "stdout", "stderr" }) do
    if spec[k] then
      local p, err = M.absolute(spec[k])
      if not p then error("spawn." .. k .. " 无效: " .. tostring(err), 0) end
      redir[k] = p
    end
  end
  if spec.cwd then parts[#parts + 1] = cd_cmd(spec.cwd) .. " &&" end
  for _, a in ipairs(env_assignments(spec.env)) do parts[#parts + 1] = a .. " &&" end
  local cmd, so, se = render_argv(spec.argv), redir.stdout, redir.stderr
  if so and so == se then cmd = cmd .. " > " .. quote_arg(so) .. " 2>&1"
  else
    if so then cmd = cmd .. " > " .. quote_arg(so) end
    if se then cmd = cmd .. " 2> " .. quote_arg(se) end
  end
  parts[#parts + 1] = cmd
  local line = (IS_POSIX and "" or "@") .. table.concat(parts, " ")
  if not IS_POSIX then assert_line_limit(line, "seam.spawn") end
  return tonumber(select(3, os.execute(line))) or 1
end

local function prepare_bg_handle(spec)
  assert(type(spec) == "table" and type(spec.argv) == "table" and #spec.argv > 0, "spawn_bg.argv 必须是非空字符串数组")
  local envs, base, berr = env_assignments(spec.env), M.absolute(spec.tmp_dir or "tmp")
  assert(base, "spawn_bg.tmp_dir 无效: " .. tostring(berr))
  M.ensure_dir(base)
  local dir = unique_dir(base, "seam-bg", "seam.spawn_bg")
  local h = { dir = dir, cmd = dir .. (IS_POSIX and "/run.sh" or "/run.cmd"),
    out = dir .. "/out.log", code = dir .. "/code.txt", done = dir .. "/done.txt", pid_file = dir .. "/pid.txt" }
  local cmd, eol = render_argv(spec.argv), IS_POSIX and "\n" or "\r\n"
  local lines = IS_POSIX and { "#!/bin/sh", "printf '%s\\n' \"$$\" > " .. quote_arg(h.pid_file) } or { "@echo off" }
  for _, a in ipairs(envs) do lines[#lines + 1] = a end
  local tail
  if IS_POSIX then
    local body = spec.cwd and (cd_cmd(spec.cwd) .. " || exit 127; " .. cmd) or cmd
    tail = { "(" .. body .. ") > " .. quote_arg(h.out) .. " 2>&1",
      "rc=$?; printf '%s\\n' \"$rc\" > " .. quote_arg(h.code),
      "printf 'ok\\n' > " .. quote_arg(h.done) .. "; exit 0" }
  else
    local hd, pfx = spec.argv[1], spec.cwd and (cd_cmd(spec.cwd) .. " && ") or ""
    local call_s = (hd:match("%.[Bb][Aa][Tt]$") or hd:match("%.[Cc][Mm][Dd]$") or not hd:match("%.[%w]+$"))
      and "call " or ""
    tail = { pfx .. call_s .. cmd .. " > " .. quote_arg(h.out) .. " 2>&1",
      ">" .. quote_arg(h.code) .. " echo %ERRORLEVEL%", ">" .. quote_arg(h.done) .. " echo ok", "exit" }
  end
  for _, l in ipairs(tail) do lines[#lines + 1] = l end
  for _, t in ipairs(not IS_POSIX and lines or {}) do
    if #t > CMD_LINE_LIMIT then
      rmrf(dir)
      assert_line_limit(t, "seam.spawn_bg")
    end
  end
  if not M.write_file(h.cmd, table.concat(lines, eol) .. eol, { retries = 1 }) then
    rmrf(dir)
    error(h.cmd .. " 建不出来", 0)
  end
  return h
end

-- 批量启动后台子进程：POSIX 优先 setsid 建独立进程组，Windows 用单次短命 PowerShell 启动器发射。
function M.spawn_bg_batch(specs)
  assert(type(specs) == "table", "spawn_bg_batch 需要一个 spec 数组")
  if #specs == 0 then return {} end
  local handles = {}
  local function fail_clean(msg)
    for i = 1, #handles do rmrf(handles[i].dir) end
    error(msg, 0)
  end
  for i = 1, #specs do
    local ok_p, h = pcall(prepare_bg_handle, specs[i])
    if not ok_p then fail_clean(h) end
    handles[i] = h
  end
  if IS_POSIX then
    local sid = M.find_on_path({ "setsid" })[1]
    local pfx, parts = (sid and (quote_arg(sid) .. " ") or "") .. quote_arg(sh_bin()) .. " ", {}
    for i, h in ipairs(handles) do parts[i] = pfx .. quote_arg(h.cmd) .. " </dev/null >/dev/null 2>&1 &" end
    local lcode = select(3, os.execute(table.concat(parts, " ")))
    if lcode ~= 0 then fail_clean("seam.spawn_bg: POSIX 启动失败（退出码 " .. tostring(lcode) .. "）") end
  else
    local ps = {}
    for i, h in ipairs(handles) do
      local cw = M.normalize(h.cmd):gsub("/", BACKSLASH):gsub("'", "''")
      local pw = M.normalize(h.pid_file):gsub("/", BACKSLASH):gsub("'", "''")
      ps[i] = "@('" .. cw .. "','" .. pw .. "')"
    end
    local sc = "$c=if($env:ComSpec){$env:ComSpec}else{'cmd.exe'};foreach($x in @(" .. table.concat(ps, ",")
      .. ")){$i=[Diagnostics.ProcessStartInfo]::new($c,'/d /c \"'+$x[0]+'\"');$i.UseShellExecute=$false;"
      .. "$i.CreateNoWindow=$true;$p=[Diagnostics.Process]::Start($i);"
      .. "[IO.File]::WriteAllText($x[1],[string]$p.Id);$p.Dispose()}"
    local lcode = run_ps({ "-WindowStyle", "Hidden", "-Command", sc })
    if lcode ~= 0 then fail_clean("seam.spawn_bg: 子进程启动失败（退出码 " .. tostring(lcode) .. "）") end
  end
  local missing
  local ready = retry(2000, 25, function()
    missing = nil
    for _, h in ipairs(handles) do
      if not M.exists(h.out) and not M.exists(h.done) then missing = h end
      if missing then return false end
    end
    return true
  end)
  if ready then return handles end
  error("seam.spawn_bg: 50 秒内未生成 " .. missing.out .. "：" .. missing.cmd, 0)
end

function M.spawn_bg(spec) return M.spawn_bg_batch({ spec })[1] end

function M.bg_done(h)
  assert(type(h) == "table" and h.done, "bg_done 需要一个 spawn_bg 返回的句柄")
  return M.exists(h.done) and (tonumber(((M.read_file(h.code) or ""):gsub("%s", ""))) or 1) or nil
end

function M.bg_output(h)
  assert(type(h) == "table" and h.out, "bg_output 需要一个 spawn_bg 返回的句柄")
  return M.read_file(h.out) or ""
end

local POSIX_KILL_SCRIPT = [=[
set -f; root=$1; kill -STOP "$root" 2>/dev/null || true
ps_bin=$(command -v ps 2>/dev/null || { [ -x /usr/bin/ps ] && echo /usr/bin/ps; } || true)
desc=''; if [ -n "$ps_bin" ]; then
  tbl=$("$ps_bin" -eo pid=,ppid= 2>/dev/null); q="$root"; nl='
'
  while [ -n "$q" ]; do nx=''; for c in $q; do o=$IFS; IFS=$nl
    for l in $tbl; do IFS=$o; set -- $l
      [ "$2" = "$c" ] && [ -n "$1" ] && [ "$1" != "$$" ] && [ "$1" != "$root" ] && { desc="$1 $desc"; nx="$nx $1"; }
    done; IFS=$o; done; q=$nx; done
fi
kill -KILL -"$root" 2>/dev/null || true; for p in $desc; do kill -KILL "$p" 2>/dev/null || true; done
kill -KILL "$root" 2>/dev/null || true; true
]=]

-- 终止后台分片的整棵子进程树（保留日志目录与 out.log 供超时诊断）。
function M.kill_bg(h)
  if type(h) ~= "table" or type(h.dir) ~= "string" then return false end
  local pid_p, pid = h.pid_file or (h.dir .. "/pid.txt"), nil
  retry(10, 20, function()
    pid = tonumber((M.read_file(pid_p) or ""):match("%d+"))
    return pid ~= nil or not M.exists(h.out)
  end)
  if pid and pid > 0 then
    local log_p, ps = h.dir .. "/kill.log", tostring(math.floor(pid))
    local argv = IS_POSIX and { sh_bin(), "-c", POSIX_KILL_SCRIPT, "_", ps } or { "taskkill", "/PID", ps, "/T", "/F" }
    M.spawn({ argv = argv, stdout = log_p, stderr = log_p })
  end
  return true
end

function M.bg_close(h)
  if type(h) ~= "table" or not h.dir then return true end
  return (retry(10, 50, function()
    rmrf(h.dir)
    return not M.exists(h.dir)
  end))
end

-- 分级睡眠：<=20ms 低延迟自旋；更长等待优先 luasystem，缺失时走 POSIX sleep 或 PowerShell 真睡眠。
function M.sleep(ms)
  local d = tonumber(ms) or 0
  if d <= 0 then return end
  local sys = d > SHORT_SLEEP_MS and load_system() or nil
  if sys and type(sys.sleep) == "function" and pcall(sys.sleep, d / 1000) then return end
  if d > SHORT_SLEEP_MS then
    if IS_POSIX and M.spawn({ argv = { "sleep", string.format("%.3f", d / 1000) } }) == 0 then return end
    if run_ps({ "-Command", "[Threading.Thread]::Sleep(" .. math.floor(d) .. ")" }) == 0 then return end
  end
  local clk = d <= SHORT_SLEEP_MS and os.clock or M.wall_time
  local dl = clk() + d / 1000
  while clk() < dl do end
end

-- 阻塞等待任一后台分片句柄的 done 标记出现，最多等 max_ms 毫秒；等待期间不烧 CPU。
function M.wait_any_bg(handles, max_ms)
  assert(type(handles) == "table", "wait_any_bg 需要句柄数组")
  local limit, paths = tonumber(max_ms) or 0, {}
  if limit <= 0 then return end
  for _, h in ipairs(handles) do
    local p = type(h) == "table" and h.done or h
    if type(p) == "string" and p ~= "" then paths[#paths + 1] = p end
  end
  if #paths == 0 then return M.sleep(limit) end
  local function any_done()
    for _, p in ipairs(paths) do
      if M.exists(p) then return true end
    end
    return false
  end
  if any_done() then return end
  local sys = load_system()
  local native = sys and type(sys.sleep) == "function"
  local deadline = M.wall_time() + limit / 1000
  if not native and not IS_POSIX and ps_exe() then
    local quoted = {}
    for i, p in ipairs(paths) do
      quoted[i] = "'" .. M.normalize(p):gsub("'", "''") .. "'"
    end
    local ms = math.max(1, math.ceil(limit))
    local script = "$sw=[Diagnostics.Stopwatch]::StartNew();$paths=@(" .. table.concat(quoted, ",") .. ");"
      .. "while($true){foreach($p in $paths){if([IO.File]::Exists($p)){exit 0}};"
      .. "$left=" .. ms .. "-$sw.ElapsedMilliseconds;if($left -le 0){exit 0};"
      .. "[Threading.Thread]::Sleep([int][Math]::Min(25,$left))}"
    if run_ps({ "-Command", script }) == 0 then return end
  end
  while not any_done() do
    local rem = (deadline - M.wall_time()) * 1000
    if rem <= 0 then return end
    local slice = math.min(POLL_SLICE_MS, rem)
    if native then sys.sleep(slice / 1000) else M.sleep(slice) end
  end
end

-- 宿主路径解析：EGGY_WORKSPACE 环境变量 > .eggy-workspace，必须为绝对路径。
function M.resolve_workspace(deps)
  deps = deps or {}
  local env, rd = deps.env or M.windows_env, deps.read_file or M.read_file
  local cfg, src, cand = deps.config_path or M.WORKSPACE_CONFIG, "EGGY_WORKSPACE", env("EGGY_WORKSPACE")
  if not cand or cand == "" then
    cand, src = nil, cfg
    for line in ((M.strip_utf8_bom(rd(cfg) or "")) .. "\n"):gmatch("(.-)\n") do
      local t = line:match("^%s*(.-)%s*$")
      if t ~= "" and t:sub(1, 1) ~= "#" then cand = t end
      if cand then break end
    end
  end
  if not cand then return nil, "必须显式设置 EGGY_WORKSPACE 或在仓库根配置 " .. cfg .. " 为绝对路径" end
  cand = M.normalize(cand)
  if not M.is_absolute(cand) then return nil, src .. " 必须是绝对路径: " .. tostring(cand) end
  return cand
end

-- editor-cli 定位：EGGITOR_CLI > <USERPROFILE|HOME>/.eggitor/cli/editor-cli.exe > PATH。
function M.editor_cli(deps)
  deps = deps or {}
  local env, exists = deps.env or os.getenv, deps.exists or is_file
  local exp, home = env(M.EDITOR_CLI_ENV), env("USERPROFILE") or env("HOME")
  if exp and exp ~= "" and exists(M.normalize(exp)) then return M.normalize(exp) end
  local def = (home and home ~= "") and (M.normalize(home):gsub("/+$", "") .. "/" .. M.EDITOR_CLI_REL) or nil
  if def and exists(def) then return def end
  local found = M.find_on_path({ "editor-cli.exe", "editor-cli" }, env, exists)[1]
  if found then return found end
  return nil, string.format("找不到 editor-cli（已查 %s、默认路径 %s、PATH）：%s",
    M.EDITOR_CLI_ENV, def or "（USERPROFILE 未设置）", M.EDITOR_CLI_HINT)
end

return M
