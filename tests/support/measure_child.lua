-- 隐藏窗口子进程采样辅助：供原生测试测量子进程 CPU 增量、墙钟耗时与退出码。
-- Windows 经 PowerShell Start-Process -WindowStyle Hidden 采样，POSIX 经 /proc/<pid>/stat 采样。
local lfs = require("lfs")
local seam = require("tools.seam")

local M = {}

local IS_POSIX = package.config:sub(1, 1) == "/"
local dir_counter, measure_ps_cache, native_sleep_cache, clk_tck_cache = 0, nil, nil, nil

local function sh_quote(value)
  return "'" .. tostring(value):gsub("'", "'\\''") .. "'"
end

local function posix_poll_sleep(dir)
  if not seam.exists(dir) then error("seam.measure_child: 临时目录已消失", 0) end
  if native_sleep_cache == nil then
    local ok, sys = pcall(require, "system")
    native_sleep_cache = (ok and type(sys) == "table" and type(sys.sleep) == "function") and sys.sleep or false
  end
  if native_sleep_cache and pcall(native_sleep_cache, 0.01) then return end
  seam.sleep(25)
end

-- 实测约束（Issue #136）：Start-Process 必须显式带 -WindowStyle Hidden 防触发可见 Windows Terminal。
local MEASURE_CHILD_PS = [=[
param([string]$SpecFile, [int]$SampleMs, [string]$WorkDir, [string]$ReadyFile = "")
function ConvertTo-CrtArg([string]$s) {
  if ($s.Length -gt 0 -and $s -notmatch '[\s"]') { return $s }
  return '"' + [regex]::Replace([regex]::Replace($s, '(\\*)"', '$1$1\"'), '(\\+)$', '$1$1') + '"'
}
$lines = [IO.File]::ReadAllLines($SpecFile)
$argList = @(); for ($i = 1; $i -lt $lines.Length; $i++) { $argList += (ConvertTo-CrtArg $lines[$i]) }
$sw = [Diagnostics.Stopwatch]::StartNew()
if ($argList.Count -gt 0) {
  $p = Start-Process -FilePath $lines[0] -ArgumentList ($argList -join ' ') `
    -WorkingDirectory $WorkDir -WindowStyle Hidden -PassThru
} else {
  $p = Start-Process -FilePath $lines[0] -WorkingDirectory $WorkDir -WindowStyle Hidden -PassThru
}
$baseCpuMs = 0.0
if (-not [string]::IsNullOrEmpty($ReadyFile)) {
  $w = [Diagnostics.Stopwatch]::StartNew()
  while (-not [IO.File]::Exists($ReadyFile) -and -not $p.HasExited -and $w.ElapsedMilliseconds -lt 10000) {
    Start-Sleep -Milliseconds 10
  }
  try { $baseCpuMs = (Get-Process -Id $p.Id -ErrorAction Stop).CPU * 1000.0 } catch { $baseCpuMs = 0.0 }
  $sw.Restart()
}
Start-Sleep -Milliseconds $SampleMs
$cpuMs = -1.0
try { $cpuMs = [Math]::Max(0.0, (Get-Process -Id $p.Id -ErrorAction Stop).CPU * 1000.0 - $baseCpuMs) } catch {}
$p.WaitForExit(); $sw.Stop()
$c = [string]::Format([Globalization.CultureInfo]::InvariantCulture, "{0:F1}", $cpuMs)
Write-Output ("cpu_ms=" + $c + ";wall_ms=" + $sw.ElapsedMilliseconds + ";exit=" + $p.ExitCode)
]=]

local function read_proc_cpu_ms(pid)
  if not pid or pid <= 0 then return nil end
  local content = seam.read_file("/proc/" .. tostring(math.floor(pid)) .. "/stat")
  local rest = content and content:match(".*%)%s+(.+)") or nil
  if not rest then return nil end
  local fields = {}
  for token in rest:gmatch("%S+") do
    fields[#fields + 1] = token
    if #fields >= 13 then break end
  end
  if #fields < 13 or fields[1] == "Z" then return nil end
  local utime, stime = tonumber(fields[12]), tonumber(fields[13])
  if not utime or not stime then return nil end
  if clk_tck_cache == nil then
    local pipe = io.popen("getconf CLK_TCK 2>/dev/null", "r")
    local raw = pipe and pipe:read("a") or nil
    if pipe then pipe:close() end
    local val = tonumber(raw and raw:match("%d+"))
    clk_tck_cache = (val and val > 0) and val or 100
  end
  return ((utime + stime) / clk_tck_cache) * 1000.0
end

local function measure_child_posix(spec, argv, sample_ms, work_dir, dir, ready_file)
  local script_p, pid_p, code_p, done_p =
    dir .. "/measure.sh", dir .. "/pid.txt", dir .. "/code.txt", dir .. "/done.txt"
  local ok_run, res, err_msg = pcall(function()
    local lines, rendered = { "#!/bin/sh" }, {}
    if spec.env then
      local keys = {}
      for k in pairs(spec.env) do keys[#keys + 1] = k end
      table.sort(keys)
      for _, k in ipairs(keys) do
        local key = tostring(k)
        assert(key:match("^[%a_][%w_]*$") ~= nil, "measure_child: 非法环境变量名: " .. key)
        lines[#lines + 1] = "export " .. key .. "=" .. sh_quote(spec.env[k])
      end
    end
    for i = 1, #argv do rendered[i] = sh_quote(argv[i]) end
    lines[#lines + 1] = "if cd " .. sh_quote(work_dir) .. "; then"
    lines[#lines + 1] = "  " .. table.concat(rendered, " ") .. " </dev/null >/dev/null 2>&1 &"
    lines[#lines + 1] = "  child=$!; printf '%s\\n' \"$child\" > " .. sh_quote(pid_p) .. "; wait \"$child\"; rc=$?"
    lines[#lines + 1] = "else rc=127; fi"
    lines[#lines + 1] = "printf '%s\\n' \"$rc\" > " .. sh_quote(code_p)
    lines[#lines + 1] = "printf 'ok\\n' > " .. sh_quote(done_p) .. "; exit 0"
    local ok_w, err_w = seam.write_file(script_p, table.concat(lines, "\n") .. "\n")
    if not ok_w then return nil, err_w end
    local t0 = seam.wall_time()
    local _, _, lcode = os.execute("sh " .. sh_quote(script_p) .. " </dev/null >/dev/null 2>&1 &")
    if lcode ~= 0 then return nil, "seam.measure_child POSIX 启动失败（退出码 " .. tostring(lcode) .. "）" end

    local pid, pid_deadline = nil, seam.wall_time() + 10
    while not seam.exists(done_p) do
      if not seam.exists(dir) then error("seam.measure_child: 临时目录已消失", 0) end
      pid = tonumber((seam.read_file(pid_p) or ""):match("%d+"))
      if (pid and pid > 0) or seam.wall_time() >= pid_deadline then break end
      posix_poll_sleep(dir)
    end
    local base_cpu_ms = 0.0
    if ready_file ~= "" then
      local wd = seam.wall_time() + 10
      while not seam.exists(ready_file) and not seam.exists(done_p) and seam.wall_time() < wd do
        posix_poll_sleep(dir)
      end
      base_cpu_ms, t0 = read_proc_cpu_ms(pid) or 0.0, seam.wall_time()
    end
    seam.sleep(sample_ms)
    local cpu_ms = -1.0
    if not seam.exists(done_p) then
      local cur = read_proc_cpu_ms(pid)
      if cur ~= nil then cpu_ms = math.max(0.0, cur - base_cpu_ms) end
    end
    while not seam.exists(done_p) do posix_poll_sleep(dir) end
    local wall_ms = math.max(0, math.floor((seam.wall_time() - t0) * 1000 + 0.5))
    local exit_code = tonumber(((seam.read_file(code_p) or ""):gsub("%s", "")))
    if not exit_code then return nil, "seam.measure_child POSIX 退出码读取失败" end
    return { cpu_ms = cpu_ms, wall_ms = wall_ms, exit_code = exit_code }
  end)

  for _ = 1, 5 do
    seam.remove(dir)
    if not seam.exists(dir) then break end
    seam.sleep(20)
  end
  if not ok_run then return nil, tostring(res) end
  return res, err_msg
end

function M.measure_child(spec)
  assert(type(spec) == "table" and type(spec.argv) == "table" and #spec.argv > 0, "measure_child.argv 必须是非空数组")
  for _, arg in ipairs(spec.argv) do
    assert(type(arg) == "string" and arg:find("[\r\n]") == nil, "measure_child.argv 元素必须是不含换行的字符串")
  end
  local sample_ms = tonumber(spec.sample_ms)
  assert(sample_ms ~= nil and sample_ms > 0, "measure_child.sample_ms 必须是正数毫秒")

  local work_dir, base = assert(seam.absolute(spec.cwd or ".")), assert(seam.absolute(spec.tmp_dir or "tmp"))
  local ready = ""
  if type(spec.ready_file) == "string" and spec.ready_file ~= "" then
    ready = assert(seam.absolute(spec.ready_file))
  end
  seam.ensure_dir(base)
  local dir
  for _ = 1, 1000 do
    dir_counter = dir_counter + 1
    local cand = string.format("%s/seam-measure-%d-%06d", base, os.time(), dir_counter)
    if lfs.mkdir(cand) then
      dir = cand
      break
    end
  end
  assert(dir, "seam.measure_child: 无法在 " .. base .. " 下创建临时目录")
  if IS_POSIX then return measure_child_posix(spec, spec.argv, sample_ms, work_dir, dir, ready) end

  if measure_ps_cache == nil then
    measure_ps_cache = seam.find_on_path({ "pwsh.exe", "powershell.exe" })[1] or false
  end
  local ps_exe = assert(measure_ps_cache or nil, "measure_child: 找不到 PowerShell（pwsh.exe 或 powershell.exe）")
  local spec_p, ps_p = dir .. "/args.txt", dir .. "/measure.ps1"
  local ok_w, err_w = seam.write_file(spec_p, table.concat(spec.argv, "\n") .. "\n")
  if ok_w then ok_w, err_w = seam.write_file(ps_p, MEASURE_CHILD_PS .. "\n") end
  if not ok_w then
    seam.remove(dir)
    return nil, err_w
  end
  local ok, code, out = pcall(seam.capture, {
    argv = {
      ps_exe, "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
      "-File", ps_p, spec_p, tostring(math.floor(sample_ms)), work_dir, ready,
    },
    cwd = work_dir, tmp_dir = dir,
  })
  seam.remove(dir)
  if not ok then return nil, tostring(code) end
  if code ~= 0 then return nil, "seam.measure_child PowerShell 采样失败（" .. tostring(code) .. "）: " .. tostring(out) end
  out = tostring(out or "")
  local cpu_ms = tonumber(out:match("cpu_ms=([%-%d%.]+)"))
  local wall_ms, exit_code = tonumber(out:match("wall_ms=(%d+)")), tonumber(out:match("exit=(%-?%d+)"))
  if not cpu_ms or not wall_ms or not exit_code then return nil, "seam.measure_child 输出解析失败: " .. out end
  return { cpu_ms = cpu_ms, wall_ms = wall_ms, exit_code = exit_code }
end

return M
