local json = require("dkjson")
local fs = require("tests.support.fs_fixture")
local interpreter = require("tests.support.interpreter")
local seam = require("tools.seam")
local test = require("tools.test")
local test_weights = test.WEIGHTS

local REPO = fs.repo_root()
-- 进程级唯一沙箱标签：避免嵌套测试进程或并行分片同时运行时互相清理沙箱目录。
local PROC_TAG = tostring({}):gsub("[^%w]", "") .. "-" .. tostring(os.getenv("SE_TEST_PROCESS") or "solo"):gsub("[^%w%-]", "_")
local SANDBOX = REPO .. "/tmp/shard-runner-test-" .. PROC_TAG
local ASYNC_SANDBOX = REPO .. "/tmp/shard-runner-async-" .. PROC_TAG
local cached_async_probes = nil

-- 将 4 个彼此独立的重型子进程探测合并为单次 spawn_bg_batch 并发执行，
-- 结果读入内存后立即清理 ASYNC_SANDBOX，避免串行冷启动累加及临时目录残留。
local function ensure_async_probes()
  if cached_async_probes then return cached_async_probes end
  fs.rmrf(ASYNC_SANDBOX)
  fs.mkdirp(ASYNC_SANDBOX)

  local wrap_header = "package.path = " .. string.format("%q", REPO .. "/?.lua;" .. REPO .. "/?/init.lua;") .. " .. package.path\n"
    .. "local json = require('dkjson')\n"
    .. "local fs = require('tests.support.fs_fixture')\n"
    .. "local interpreter = require('tests.support.interpreter')\n"
    .. "local seam = require('tools.seam')\n"
    .. "local child_meter = require('tests.support.measure_child')\n"
    .. "local REPO = " .. string.format("%q", REPO) .. "\n"

  -- 1. multi_lane 子驱动
  local ml_dir = ASYNC_SANDBOX .. "/multi-lane-wrap"
  local rt = ml_dir .. "/multi-lane"
  fs.write_file(rt .. "/.busted", [[
return {
  _all = { pattern = "_test", recursive = false, output = "plainTerminal" },
  native = { ROOT = { "tests/native", "tests/native/slow" } },
  unit = { ROOT = { "tests/unit/snake" } },
  fast = { ROOT = { "tests/native", "tests/unit/snake" } },
  full = { ROOT = { "tests/native", "tests/native/slow", "tests/unit/snake" } },
}
]])
  fs.mkdirp(rt .. "/tools")
  fs.write_file(rt .. "/tools/fast_runner.lua", assert(seam.read_file(REPO .. "/tools/fast_runner.lua")))
  local spec_files = {
    { path = "tests/native/n1_test.lua", cases = { "n1_a", "n1_b" } },
    { path = "tests/native/n2_test.lua", cases = { "n2_a" } },
    { path = "tests/native/slow/s1_test.lua", cases = { "s1_a", "s1_b" } },
    { path = "tests/native/slow/s2_test.lua", cases = { "s2_a" } },
    { path = "tests/unit/snake/u1_test.lua", cases = { "u1_a", "u1_b" }, pad = 400 },
    { path = "tests/unit/snake/u2_test.lua", cases = { "u2_a", "u2_b" }, pad = 350 },
    { path = "tests/unit/snake/u3_test.lua", cases = { "u3_a" }, pad = 300 },
    { path = "tests/unit/snake/u4_test.lua", cases = { "u4_a", "u4_b" }, pad = 250 },
    { path = "tests/unit/snake/u5_test.lua", cases = { "u5_a" }, pad = 200 },
    { path = "tests/unit/snake/u6_test.lua", cases = { "u6_a" }, pad = 150 },
    { path = "tests/unit/snake/u7_test.lua", cases = { "u7_a" }, pad = 100 },
    { path = "tests/unit/snake/u8_test.lua", cases = { "u8_a" }, pad = 50 },
  }
  local all_case_ids, native_case_ids, unit_case_ids = {}, {}, {}
  for _, sf in ipairs(spec_files) do
    local lines = { "describe(" .. string.format("%q", sf.path) .. ", function()" }
    for _, cid in ipairs(sf.cases) do
      local marker = rt .. "/ran-" .. cid .. ".txt"
      lines[#lines + 1] = "  it(" .. string.format("%q", cid) .. ", function()"
      lines[#lines + 1] = "    local f = assert(io.open(" .. string.format("%q", marker) .. ", 'ab'))"
      lines[#lines + 1] = "    f:write('x'); f:close()"
      lines[#lines + 1] = "    assert.is_true(true)"
      lines[#lines + 1] = "  end)"
      all_case_ids[#all_case_ids + 1] = cid
      if sf.path:sub(1, 13) == "tests/native/" then
        native_case_ids[#native_case_ids + 1] = cid
      else
        unit_case_ids[#unit_case_ids + 1] = cid
      end
    end
    lines[#lines + 1] = "end)"
    if sf.pad then lines[#lines + 1] = "-- " .. string.rep("p", sf.pad) end
    fs.write_file(rt .. "/" .. sf.path, table.concat(lines, "\n") .. "\n")
  end
  table.sort(all_case_ids)
  table.sort(native_case_ids)
  table.sort(unit_case_ids)

  local ml_out = ml_dir .. "/result.json"
  local ml_driver = ml_dir .. "/driver.lua"
  fs.write_file(ml_driver, wrap_header .. [[
local test = require("tools.test")
local rt = ]] .. string.format("%q", rt) .. [[
local all_ids = assert(json.decode(]] .. string.format("%q", json.encode(all_case_ids)) .. [[))
local function run_and_collect(args)
  for _, cid in ipairs(all_ids) do os.remove(rt .. "/ran-" .. cid .. ".txt") end
  local chunks = {}
  local sink = { write = function(self, s) chunks[#chunks + 1] = tostring(s); return self end }
  local o1, o2 = io.stdout, io.stderr
  io.stdout, io.stderr = sink, sink
  local ok, code = pcall(test.main, args, { repo_root = rt })
  io.stdout, io.stderr = o1, o2
  if not ok then error(tostring(code)) end
  local out = table.concat(chunks)
  local counts = {}
  for _, cid in ipairs(all_ids) do
    local f = io.open(rt .. "/ran-" .. cid .. ".txt", "rb")
    if f then
      counts[cid] = #(f:read("*a") or "")
      f:close()
    end
  end
  local suc, fail, err, pend = out:match("(%d+) succ[^ /]+ / (%d+) fail[^ /]+ / (%d+) err[^ /]+ / (%d+) pend")
  return { code = code, out = out, counts = counts, suc = tonumber(suc), fail = tonumber(fail), err = tonumber(err), pend = tonumber(pend) }
end
local res = {}
res.full = run_and_collect({ "full", "--engine", "fast", "--jobs", "1", "--no-cache", "--compact" })
res.native = run_and_collect({ "native", "--engine", "fast", "--jobs", "1", "--no-cache", "--compact" })
res.unit_shards = {}
for k = 1, 4 do
  res.unit_shards[k] = run_and_collect({ "unit", "--engine", "fast", "--shard", k .. "/4", "--jobs", "1", "--no-cache", "--compact" })
end
res.empty_fast = run_and_collect({ "unit", "--engine", "fast", "--shard", "200/200", "--jobs", "1", "--no-cache", "--compact" })
res.empty_busted = run_and_collect({ "unit", "--engine", "busted", "--shard=200/200", "--jobs", "1", "--no-cache", "--compact" })
res.busted_j1 = run_and_collect({ "unit", "--engine", "busted", "--shard", "1/2", "--jobs", "1", "--no-cache", "--compact" })
res.busted_j2 = run_and_collect({ "unit", "--engine", "busted", "--shard", "1/2", "--jobs", "2", "--no-cache", "--compact" })
res.cache_exists = fs.exists(rt .. "/.toolcache/test-cache.lua")
fs.write_file(]] .. string.format("%q", ml_out) .. [[, json.encode(res))
]])

  -- 2. sleep_measure 子驱动
  local sl_dir = ASYNC_SANDBOX .. "/sleep-wrap"
  fs.mkdirp(sl_dir)
  local sl_ready = sl_dir .. "/sleep-ready.txt"
  local sl_probe = sl_dir .. "/sleep_probe.lua"
  local sl_out = sl_dir .. "/result.json"
  local sl_driver = sl_dir .. "/driver.lua"
  fs.write_file(sl_probe, table.concat({
    "package.path = " .. string.format("%q", REPO .. "/?.lua;") .. " .. package.path",
    "local seam = require(\"tools.seam\")",
    "local f = assert(io.open(" .. string.format("%q", sl_ready) .. ", \"wb\")); f:write(\"1\"); f:close()",
    "seam.sleep(550)",
  }, "\n") .. "\n")
  fs.write_file(sl_driver, wrap_header .. [[
local m = assert(child_meter.measure_child({
  argv = { interpreter.path(), ]] .. string.format("%q", sl_probe) .. [[ },
  sample_ms = 350,
  ready_file = ]] .. string.format("%q", sl_ready) .. [[,
  cwd = REPO,
  tmp_dir = ]] .. string.format("%q", sl_dir) .. [[,
}))
fs.write_file(]] .. string.format("%q", sl_out) .. [[, json.encode(m))
]])

  -- 3. wait_fallback 子驱动
  local wf_dir = ASYNC_SANDBOX .. "/wait-wrap"
  fs.mkdirp(wf_dir)
  local wf_done = wf_dir .. "/done-marker.txt"
  local wf_missing = wf_dir .. "/never-done.txt"
  fs.write_file(wf_done, "ok\n")
  local wf_probe = wf_dir .. "/wait_fallback.lua"
  local wf_out = wf_dir .. "/result.json"
  local wf_driver = wf_dir .. "/driver.lua"
  fs.write_file(wf_probe, table.concat({
    "package.path = " .. string.format("%q", REPO .. "/?.lua;") .. " .. package.path",
    -- 先取出毫秒级单调时钟作为观测秒表，再屏蔽 luasystem 验证 wait_any_bg 的真回退路径，避免 os.time 整秒量化把 150ms 测成 0.000。
    "local ok_sys, sys = pcall(require, \"system\")",
    "local obs_time = (ok_sys and type(sys) == \"table\" and type(sys.monotime) == \"function\") and sys.monotime or os.time",
    "package.preload[\"system\"] = function() error(\"no luasystem\") end",
    "package.loaded[\"system\"] = nil",
    "assert(not pcall(require, \"system\"))",
    "local seam = require(\"tools.seam\")",
    "local ps_spawns = 0",
    "local raw_spawn = seam.spawn",
    "seam.spawn = function(spec)",
    "  local exe = tostring(spec and spec.argv and spec.argv[1] or \"\"):lower()",
    "  if exe:find(\"powershell\", 1, true) or exe:find(\"pwsh\", 1, true) then ps_spawns = ps_spawns + 1 end",
    "  return raw_spawn(spec)",
    "end",
    "local t1 = obs_time()",
    "local fast_ps_before = ps_spawns",
    "seam.wait_any_bg({ { done = " .. string.format("%q", wf_done) .. " } }, 3000)",
    "local fast_ps = ps_spawns - fast_ps_before",
    "local fast_s = obs_time() - t1",
    "local t2 = obs_time()",
    "local slow_ps_before = ps_spawns",
    "seam.wait_any_bg({ { done = " .. string.format("%q", wf_missing) .. " } }, 150)",
    "local slow_ps = ps_spawns - slow_ps_before",
    "local slow_s = obs_time() - t2",
    "print(string.format(\"%.3f,%.3f,%d,%d\", fast_s, slow_s, fast_ps, slow_ps))",
  }, "\n") .. "\n")
  fs.write_file(wf_driver, wrap_header .. [[
local code, out = seam.capture({ argv = { interpreter.path(), ]] .. string.format("%q", wf_probe) .. [[ }, cwd = REPO, tmp_dir = ]] .. string.format("%q", wf_dir) .. [[ })
local fast_s, slow_s, fast_ps, slow_ps = out:match("([%d%.]+),([%d%.]+),(%d+),(%d+)")
fs.write_file(]] .. string.format("%q", wf_out) .. [[, json.encode({
  code = code, out = out, fast_s = tonumber(fast_s), slow_s = tonumber(slow_s),
  fast_ps = tonumber(fast_ps), slow_ps = tonumber(slow_ps),
}))
]])

  -- 4. timeout_measure 子驱动
  local to_dir = ASYNC_SANDBOX .. "/timeout-wrap"
  local to_rt = to_dir .. "/rt-timeout"
  fs.write_file(to_rt .. "/.busted", [[
return {
  _all = { pattern = "_test", recursive = false, output = "plainTerminal" },
  fast = { ROOT = { "tests" } },
  other = { ROOT = { "tests/native/slow" } },
}
]])
  fs.mkdirp(to_rt .. "/tools")
  fs.write_file(to_rt .. "/tools/fast_runner.lua", assert(seam.read_file(REPO .. "/tools/fast_runner.lua")))
  local pad = string.rep("-- 填充让通过文件权重更大，使挂起文件落在最后桶\n", 140)
  fs.write_file(to_rt .. "/tests/a_ok_heavy_test.lua", pad .. table.concat({
    "describe(\"ok\", function()",
    "  it(\"passes\", function() assert.is_true(true) end)",
    "end)",
  }, "\n") .. "\n")
  local after_kill_marker = to_dir .. "/hung-finished-unexpectedly.txt"
  fs.write_file(to_rt .. "/tests/z_hang_last_test.lua", table.concat({
    "package.path = " .. string.format("%q", REPO .. "/?.lua;") .. " .. package.path",
    "local seam = require(\"tools.seam\")",
    "describe(\"hang\", function()",
    "  it(\"sleeps\", function()",
    "    for _ = 1, 60 do seam.sleep(250) end",
    "    local f = io.open(" .. string.format("%q", after_kill_marker) .. ", \"wb\")",
    "    if f then f:write(\"alive\"); f:close() end",
    "    assert.is_true(true)",
    "  end)",
    "end)",
  }, "\n") .. "\n")
  local to_log = to_dir .. "/parent_stdout.log"
  local to_code = to_dir .. "/parent_code.txt"
  local to_ready = to_dir .. "/parent_ready.txt"
  local to_ms = to_dir .. "/parent_timeout_ms.txt"
  local to_entry = to_dir .. "/run_timeout_case.lua"
  local to_out = to_dir .. "/result.json"
  local to_driver = to_dir .. "/driver.lua"
  fs.write_file(to_entry, table.concat({
    "package.path = " .. string.format("%q", REPO .. "/?.lua;") .. " .. package.path",
    "local test = require(\"tools.test\")",
    "local seam = require(\"tools.seam\")",
    "local spawned_at, killed_at = nil, nil",
    "local raw_spawn_bg, raw_spawn_bg_batch, raw_kill_bg = seam.spawn_bg, seam.spawn_bg_batch, seam.kill_bg",
    "seam.spawn_bg = function(spec) local h = raw_spawn_bg(spec); spawned_at = seam.wall_time(); return h end",
    "seam.spawn_bg_batch = function(specs) local hs = raw_spawn_bg_batch(specs); spawned_at = seam.wall_time(); return hs end",
    "seam.kill_bg = function(handle) if not killed_at then killed_at = seam.wall_time() end return raw_kill_bg(handle) end",
    "local ready_written = false",
    "local raw_wait_any_bg = seam.wait_any_bg",
    "seam.wait_any_bg = function(handles, max_ms)",
    "  if not ready_written then",
    "    ready_written = true",
    "    local rf = assert(io.open(" .. string.format("%q", to_ready) .. ", \"wb\")); rf:write(\"1\"); rf:close()",
    "  end",
    "  return raw_wait_any_bg(handles, max_ms)",
    "end",
    "local log = assert(io.open(" .. string.format("%q", to_log) .. ", \"wb\"))",
    "local sink = { write = function(self, s) log:write(tostring(s)); return self end }",
    "io.stdout = sink; io.stderr = sink",
    "local code = test.main({ \"fast\", \"--engine\", \"fast\", \"--jobs\", \"2\", \"--shard-timeout\", \"1\", \"--no-cache\", \"--compact\" }, { repo_root = "
      .. string.format("%q", to_rt) .. " })",
    "log:close()",
    "local f = assert(io.open(" .. string.format("%q", to_code) .. ", \"wb\"))",
    "f:write(tostring(code)); f:close()",
    "local timeout_ms = (spawned_at and killed_at) and (killed_at - spawned_at) * 1000 or nil",
    "local ef = assert(io.open(" .. string.format("%q", to_ms) .. ", \"wb\"))",
    "ef:write(tostring(timeout_ms)); ef:close()",
    "os.exit(0)",
  }, "\n") .. "\n")
  fs.write_file(to_driver, wrap_header .. [[
local m = assert(child_meter.measure_child({
  argv = { interpreter.path(), ]] .. string.format("%q", to_entry) .. [[ },
  sample_ms = 600,
  ready_file = ]] .. string.format("%q", to_ready) .. [[,
  cwd = REPO,
  tmp_dir = ]] .. string.format("%q", to_dir) .. [[,
}))
local parent_exit = tonumber(fs.slurp(]] .. string.format("%q", to_code) .. [[))
local timeout_ms = tonumber(fs.slurp(]] .. string.format("%q", to_ms) .. [[))
local out = fs.slurp(]] .. string.format("%q", to_log) .. [[) or ""
local log_dir = out:match("日志目录 ([^%s\r\n]+)")
local log_dir_exists = (log_dir ~= nil) and seam.is_dir(log_dir) or false
local out_log_exists = (log_dir ~= nil) and seam.exists(log_dir .. "/out.log") or false
local pid = log_dir and tonumber((seam.read_file(log_dir .. "/pid.txt") or ""):match("%d+")) or nil
local is_posix = package.config:sub(1, 1) == "/"
local alive_code, alive_has_pid, alive_out = nil, nil, ""
if pid and pid > 0 then
  for attempt = 1, 7 do
    if is_posix then
      alive_code, alive_out = seam.capture({
        argv = {
          "sh", "-c",
          "st=$(ps -p " .. tostring(pid) .. " -o stat= 2>/dev/null); case \"$st\" in ''|Z*) ;; *) echo " .. tostring(pid) .. " ;; esac",
        },
        cwd = REPO, tmp_dir = ]] .. string.format("%q", to_dir) .. [[,
      })
    else
      alive_code, alive_out = seam.capture({
        argv = { "tasklist", "/FI", "PID eq " .. tostring(pid), "/NH" },
        cwd = REPO, tmp_dir = ]] .. string.format("%q", to_dir) .. [[,
      })
    end
    alive_has_pid = (alive_out or ""):find(tostring(pid), 1, true) ~= nil
    if alive_code ~= 0 or not alive_has_pid or attempt == 7 then break end
    seam.sleep(50)
  end
end
fs.write_file(]] .. string.format("%q", to_out) .. [[, json.encode({
  parent_exit = parent_exit,
  timeout_ms = timeout_ms,
  cpu_ms = m.cpu_ms,
  out = out,
  log_dir = log_dir,
  log_dir_exists = log_dir_exists,
  out_log_exists = out_log_exists,
  pid = pid,
  alive_code = alive_code,
  alive_has_pid = alive_has_pid,
  alive_out = alive_out,
  after_kill_exists = fs.exists(]] .. string.format("%q", after_kill_marker) .. [[),
}))
]])

  local interp = interpreter.path()
  local specs = {
    { argv = { interp, ml_driver }, cwd = REPO, tmp_dir = ASYNC_SANDBOX },
    { argv = { interp, sl_driver }, cwd = REPO, tmp_dir = ASYNC_SANDBOX },
    { argv = { interp, wf_driver }, cwd = REPO, tmp_dir = ASYNC_SANDBOX },
    { argv = { interp, to_driver }, cwd = REPO, tmp_dir = ASYNC_SANDBOX },
  }
  local handles = seam.spawn_bg_batch(specs)
  local deadline = seam.wall_time() + 60
  local done_map = {}
  local finished = 0
  while finished < #handles do
    local pending = {}
    for i = 1, #handles do
      if not done_map[i] then
        local code = seam.bg_done(handles[i])
        if code ~= nil then
          done_map[i] = { code = code, out = seam.bg_output(handles[i]) }
          finished = finished + 1
        else
          pending[#pending + 1] = handles[i]
        end
      end
    end
    if finished >= #handles then break end
    local remain_ms = math.floor((deadline - seam.wall_time()) * 1000)
    if remain_ms <= 0 then
      for i = 1, #handles do
        if not done_map[i] then seam.kill_bg(handles[i]) end
      end
      for i = 1, #handles do seam.bg_close(handles[i]) end
      fs.rmrf(ASYNC_SANDBOX)
      error("shard_runner 异步探测批量超时（60s）")
    end
    seam.wait_any_bg(pending, math.min(200, remain_ms))
  end
  for i = 1, #handles do seam.bg_close(handles[i]) end

  local labels = { "multi_lane", "sleep_measure", "wait_fallback", "timeout_measure" }
  local out_paths = { ml_out, sl_out, wf_out, to_out }
  local results = {
    all_case_ids = all_case_ids,
    native_case_ids = native_case_ids,
    unit_case_ids = unit_case_ids,
  }
  local decode_err = nil
  for i = 1, #labels do
    if done_map[i].code ~= 0 then
      decode_err = labels[i] .. " 子驱动失败（退出码 " .. tostring(done_map[i].code) .. "）: " .. tostring(done_map[i].out)
      break
    end
    local raw = fs.slurp(out_paths[i])
    local decoded = raw and json.decode(raw) or nil
    if not decoded then
      decode_err = labels[i] .. " JSON 解析失败: " .. tostring(raw)
      break
    end
    results[labels[i]] = decoded
  end
  fs.rmrf(ASYNC_SANDBOX)
  assert.is_nil(decode_err, decode_err)
  cached_async_probes = results
  return results
end

local function run_cli(args)
  local argv = { interpreter.path(), REPO .. "/tools/cli.lua", "test" }
  for _, a in ipairs(args) do argv[#argv + 1] = a end
  return seam.capture({ argv = argv, cwd = REPO, tmp_dir = SANDBOX })
end

local function run_driver_json(dir, tag, body)
  local driver = dir .. "/driver_" .. tag .. ".lua"
  local src = "package.path = " .. string.format("%q", REPO .. "/?.lua;" .. REPO .. "/?/init.lua;") .. " .. package.path\n"
    .. "local json = require('dkjson')\n" .. body
  fs.write_file(driver, src)
  local code, out = seam.capture({ argv = { interpreter.path(), driver }, cwd = REPO, tmp_dir = dir })
  assert.are.equal(0, code, "子驱动执行失败: " .. tostring(out))
  return assert(json.decode(out), "JSON 解析失败: " .. tostring(out))
end

-- 独立于执行器内部发现逻辑的测试侧全量清单（按 .busted 车道 ROOT 与 pattern 直读目录）。
local function lane_file_oracle(lane)
  local cfg = dofile(REPO .. "/.busted")
  local task = cfg[lane]
  local pattern = (task.pattern or cfg._all.pattern)
  local set = {}
  for _, dir in ipairs(task.ROOT) do
    for _, entry in ipairs(seam.list_entries(REPO .. "/" .. dir)) do
      if not entry.dir and entry.name:find(pattern) and entry.name:match("%.lua$") then
        set[dir .. "/" .. entry.name] = true
      end
    end
  end
  local list = {}
  for path in pairs(set) do list[#list + 1] = path end
  table.sort(list)
  return list, set
end

describe("tools.test 历史耗时权重基线与本地分桶", function()
  before_each(function()
    fs.rmrf(SANDBOX)
    fs.mkdirp(SANDBOX)
  end)

  after_each(function()
    fs.rmrf(SANDBOX)
  end)

  it("基线表收录 30 个以上慢测试文件的 POSIX 路径与正数毫秒耗时", function()
    local count = 0
    for path, ms in pairs(test_weights) do
      assert.matches("^tests/.+%.lua$", path)
      assert.are.equal("number", type(ms))
      assert.is_true(ms > 0)
      count = count + 1
    end
    assert.is_true(count >= 30, "基线慢文件数量不足 30: " .. tostring(count))
    assert.is_nil(test_weights["tests/unit/snake/host_persistence_test.lua"])
    for _, path in ipairs({
      "tests/unit/snake/host_persistence_queue_test.lua",
      "tests/unit/snake/host_purchase_receipt_test.lua",
      "tests/unit/snake/host_purchase_timeout_test.lua",
    }) do
      local ms = test_weights[path]
      assert.is_true(type(ms) == "number" and ms > 0, "缺少拆分后的基线权重: " .. path)
    end
  end)

  it("本地分桶权重优先取缓存有效 ms（含 timings_only），缺失时回退基线再回退字节数", function()
    local slow = "tests/unit/snake/host_purchase_timeout_test.lua"
    fs.write_file(SANDBOX .. "/" .. slow, "-- 仅十个字节左右\n")
    local baseline_ms = test_weights[slow]

    local cold = test.shard_files(SANDBOX, { slow }, 1, { files = {} })
    assert.are.equal(baseline_ms, cold[1].weight)

    local timings_only = test.shard_files(SANDBOX, { slow }, 1, {
      files = { [slow] = { ms = 1234 } },
      meta_valid = false,
    })
    assert.are.equal(1234, timings_only[1].weight)

    local valid_cache = test.shard_files(SANDBOX, { slow }, 1, {
      files = { [slow] = { ms = 5678 } },
      meta_valid = true,
    })
    assert.are.equal(5678, valid_cache[1].weight)

    local fresh = "tests/unit/snake/unlisted_new_test.lua"
    fs.write_file(SANDBOX .. "/" .. fresh, string.rep("x", 2500))
    local bench = "tests/ai_perf_bench_legacy_test.lua"
    fs.write_file(SANDBOX .. "/" .. bench, string.rep("y", 1000))
    local fallback = test.shard_files(SANDBOX, { fresh, bench }, 1, { files = {} })
    assert.are.equal(25 + 10, fallback[1].weight)
  end)

  it("基线模块加载结果损坏时静默回退字节数估算且不报错", function()
    local f = "tests/baseline_corrupt_probe_test.lua"
    fs.write_file(SANDBOX .. "/" .. f, string.rep("z", 500))
    local saved = test.WEIGHTS
    test.WEIGHTS = "损坏的基线"
    local ok, res = pcall(test.shard_files, SANDBOX, { f }, 1, nil)
    test.WEIGHTS = saved
    assert.is_true(ok)
    assert.are.equal(5, res[1].weight)
  end)
end)

describe("tools.test 跨机确定性 --shard 分桶与公开 CLI", function()
  before_each(function()
    fs.rmrf(SANDBOX)
    fs.mkdirp(SANDBOX)
  end)

  after_each(function()
    fs.rmrf(SANDBOX)
  end)

  it("--shard 1/4 到 4/4 两两不交、并集等于全量且跨进程确定一致", function()
    local files, expected_set = lane_file_oracle("fast")
    assert.is_true(#files > 20, "fast 车道文件数异常偏少")
    local buckets = test.plan_global_shards(REPO, files, 4)
    assert.are.equal(4, #buckets)
    local seen = {}
    local union = {}
    local lists = {}
    for k = 1, 4 do
      local bucket_files = buckets[k].files
      lists[k] = table.concat(bucket_files, "\n")
      for _, f in ipairs(bucket_files) do
        assert.is_nil(seen[f], "文件重复进入多个分片: " .. f)
        seen[f] = true
        union[#union + 1] = f
      end
    end
    table.sort(union)
    assert.are.same(files, union)
    for path in pairs(expected_set) do assert.is_true(seen[path] == true) end

    -- 输入乱序不影响输出（先按字典序归一再 LPT）
    local reversed = {}
    for i = #files, 1, -1 do reversed[#reversed + 1] = files[i] end
    local re = test.plan_global_shards(REPO, reversed, 4)
    for k = 1, 4 do assert.are.equal(lists[k], table.concat(re[k].files, "\n")) end

    -- 跨进程两次独立运行结果一致
    local script = SANDBOX .. "/shard_probe.lua"
    fs.write_file(script, table.concat({
      "package.path = " .. string.format("%q", REPO .. "/?.lua;") .. " .. package.path",
      "local t = require(\"tools.test\")",
      "local files = {}",
      "for f in (" .. string.format("%q", table.concat(files, ",")) .. "):gmatch(\"[^,]+\") do files[#files + 1] = f end",
      "local bs = t.plan_global_shards(" .. string.format("%q", REPO) .. ", files, 4)",
      "local out = {}",
      "for k = 1, 4 do out[k] = table.concat(bs[k].files, \";\") end",
      "print(table.concat(out, \"|\"))",
    }, "\n") .. "\n")
    local c1, out1 = seam.capture({ argv = { interpreter.path(), script }, cwd = REPO, tmp_dir = SANDBOX })
    local c2, out2 = seam.capture({ argv = { interpreter.path(), script }, cwd = REPO, tmp_dir = SANDBOX, env = { SE_SHARD_NOISE = "1" } })
    assert.are.equal(0, c1, out1)
    assert.are.equal(0, c2, out2)
    assert.are.equal(out1, out2)
  end)

  it("无缓存且有干扰 .toolcache 时仍用基线均衡慢文件并忽略缓存权重", function()
    local dir_a = SANDBOX .. "/no-cache"
    local dir_b = SANDBOX .. "/poisoned-cache"
    local slow = {
      "tests/unit/snake/purchase_interleaving_test.lua",
      "tests/unit/snake/npc_test.lua",
      "tests/unit/snake/host_purchase_timeout_test.lua",
      "tests/unit/snake/host_persistence_queue_test.lua",
    }
    local files = {}
    for _, f in ipairs(slow) do
      files[#files + 1] = f
      fs.write_file(dir_a .. "/" .. f, "return 1\n")
      fs.write_file(dir_b .. "/" .. f, "return 1\n")
    end
    fs.write_file(dir_b .. "/.toolcache/test-cache.lua", [[
return { files = {
  ["tests/unit/snake/purchase_interleaving_test.lua"] = { ms = 1 },
  ["tests/unit/snake/npc_test.lua"] = { ms = 999999 },
  ["tests/unit/snake/host_purchase_timeout_test.lua"] = { ms = 1 },
  ["tests/unit/snake/host_persistence_queue_test.lua"] = { ms = 1 },
} }
]] .. "\n")
    local a = test.plan_global_shards(dir_a, files, 2)
    local b = test.plan_global_shards(dir_b, files, 2)
    assert.are.equal(table.concat(a[1].files, ","), table.concat(b[1].files, ","))
    assert.are.equal(table.concat(a[2].files, ","), table.concat(b[2].files, ","))
    -- LPT 均衡：最慢的两个文件绝不能挤进同一个桶
    local bucket_of = {}
    for k = 1, 2 do
      for _, f in ipairs(a[k].files) do bucket_of[f] = k end
    end
    assert.are_not.equal(bucket_of[slow[1]], bucket_of[slow[2]])
  end)

  it("非法 --shard 参数与显式路径混用由进程内循环检验退 2，并保留真实 CLI 冒烟", function()
    local body = [[
local test = require("tools.test")
local repo = ]] .. string.format("%q", REPO) .. [[
local cases = {
  { args = { "--shard", "0/4" }, text = "--shard" },
  { args = { "--shard", "5/4" }, text = "越界" },
  { args = { "--shard", "a/4" }, text = "格式" },
  { args = { "--shard", "1.5/4" }, text = "格式" },
  { args = { "--shard", "1/0" }, text = "越界" },
  { args = { "--shard", "1/2/3" }, text = "格式" },
  { args = { "--shard", "1/10001" }, text = "越界" },
  { args = { "--shard", "1/99999999999999999999999999" }, text = "越界" },
  { args = { "--shard" }, text = "--shard" },
  { args = { "--shard=" }, text = "--shard" },
  { args = { "--shard=0/2" }, text = "越界" },
  { args = { "--shard", "1/2", "--shard", "2/2" }, text = "重复" },
  { args = { "--shard=1/2", "--shard", "2/2" }, text = "重复" },
  { args = { "--shard", "1/2", "--", "tests/unit/snake/collision_test.lua" }, text = "混用" },
  { args = { "--shard", "1/2", "--", "tests/unit/snake" }, text = "混用" },
  { args = { "--shard", "1/2", "--", "tests/unit/snake/no_such_file_xyz_test.lua" }, text = "混用" },
  { args = { "--shard", "1/2", "--engine", "busted", "--", "tests/unit/snake/collision_test.lua" }, text = "混用" },
  { args = { "--shard", "1/2", "--", "--filter", "foo", "tests/unit/snake/collision_test.lua" }, text = "混用" },
}
local results = {}
for i, c in ipairs(cases) do
  local args = { "fast" }
  for _, a in ipairs(c.args) do args[#args + 1] = a end
  local chunks = {}
  local sink = { write = function(self, s) chunks[#chunks + 1] = tostring(s); return self end }
  local o1, o2 = io.stdout, io.stderr
  io.stdout, io.stderr = sink, sink
  local ok, code = pcall(test.main, args, { repo_root = repo })
  io.stdout, io.stderr = o1, o2
  if not ok then error(tostring(code)) end
  results[i] = { code = code, out = table.concat(chunks), text = c.text }
end
io.stdout:write(json.encode(results))
]]
    local res = run_driver_json(SANDBOX, "bad_args", body)
    assert.are.equal(18, #res)
    for i, r in ipairs(res) do
      assert.are.equal(2, r.code, "case " .. i .. " 应退 2: " .. r.out)
      assert.is_not_nil(r.out:find("--shard", 1, true), r.out)
      assert.is_not_nil(r.out:find(r.text, 1, true), "case " .. i .. " 缺少提示 " .. r.text .. ": " .. r.out)
    end

    -- 保留 1 个真实 CLI 冒烟验证参数转发与帮助文本。
    local c_bad, out_bad = run_cli({ "fast", "--shard", "0/4" })
    assert.are.equal(2, c_bad, out_bad)
    assert.is_not_nil(out_bad:find("--shard", 1, true), out_bad)
    local hcode, hout = run_cli({ "--help" })
    assert.are.equal(0, hcode, hout)
    assert.is_not_nil(hout:find("--shard", 1, true), hout)
    assert.is_not_nil(hout:find("native", 1, true), hout)
    assert.is_not_nil(hout:find("unit", 1, true), hout)
  end)

  it("微型多车道沙箱按用例身份验证 1/4..4/4、native+4*unit==full 不重不漏，且空桶不写缓存", function()
    local probes = ensure_async_probes()
    local all_case_ids = probes.all_case_ids
    local native_case_ids = probes.native_case_ids
    local unit_case_ids = probes.unit_case_ids
    local res = probes.multi_lane

    assert.are.equal(0, res.full.code, res.full.out)
    assert.are.equal(#all_case_ids, res.full.suc, res.full.out)
    assert.are.equal(0, res.full.fail)
    assert.are.equal(0, res.full.err)
    assert.are.equal(0, res.full.pend)

    assert.are.equal(0, res.native.code, res.native.out)
    assert.are.equal(#native_case_ids, res.native.suc, res.native.out)

    -- 验证 4 路 unit 分片两两不交、每条 unit 用例恰好执行一次且绝不混入 native 用例。
    local seen_unit, unit_suc_sum = {}, 0
    for k = 1, 4 do
      local sh = res.unit_shards[k]
      assert.are.equal(0, sh.code, "unit shard " .. k .. ": " .. sh.out)
      assert.are.equal(0, sh.fail)
      assert.are.equal(0, sh.err)
      assert.are.equal(0, sh.pend)
      unit_suc_sum = unit_suc_sum + sh.suc
      for cid, n in pairs(sh.counts) do
        assert.are.equal(1, n, "同分片内用例重复执行: " .. cid)
        assert.is_nil(seen_unit[cid], "跨分片重复执行用例: " .. cid)
        assert.is_nil(res.native.counts[cid], "unit 分片混入 native 用例: " .. cid)
        seen_unit[cid] = true
      end
    end
    local got_unit, got_union = {}, {}
    for cid in pairs(seen_unit) do
      got_unit[#got_unit + 1] = cid
      got_union[#got_union + 1] = cid
    end
    for cid, n in pairs(res.native.counts) do
      assert.are.equal(1, n, "native 用例重复执行: " .. cid)
      got_union[#got_union + 1] = cid
    end
    table.sort(got_unit)
    table.sort(got_union)
    assert.are.same(unit_case_ids, got_unit)
    assert.are.same(all_case_ids, got_union)
    assert.are.equal(res.full.suc, res.native.suc + unit_suc_sum)

    -- 空桶优雅退 0 且沙箱缓存未被创建。
    for _, empty_res in ipairs({ res.empty_fast, res.empty_busted }) do
      assert.are.equal(0, empty_res.code, empty_res.out)
      assert.are.equal(0, empty_res.suc)
      assert.are.equal(0, empty_res.fail)
      assert.are.equal(0, empty_res.err)
      assert.are.equal(0, empty_res.pend)
    end
    assert.is_false(res.cache_exists, "分片与 --no-cache 不得写沙箱缓存")

    -- busted 引擎同分片桶内 --jobs 1 与 --jobs 2 执行的用例身份与计数完全一致。
    assert.are.equal(0, res.busted_j1.code, res.busted_j1.out)
    assert.are.equal(0, res.busted_j2.code, res.busted_j2.out)
    assert.are.equal(res.busted_j1.suc, res.busted_j2.suc)
    assert.are.same(res.busted_j1.counts, res.busted_j2.counts)
  end)
end)

describe("分片轮询非忙等睡眠与超时清理", function()
  before_each(function()
    fs.rmrf(SANDBOX)
    fs.mkdirp(SANDBOX)
  end)

  after_each(function()
    fs.rmrf(SANDBOX)
  end)

  it("seam.sleep 按 20ms 阈值精确分支：<=20ms 短自旋，>20ms 调用真睡眠；ready_file 采样验证无忙等", function()
    -- 1. 精确分支单测（注入假 system.sleep，不依赖机器抖动）
    local calls = {}
    local saved_sys = package.loaded["system"]
    local saved_seam = package.loaded["tools.seam"]
    package.loaded["system"] = {
      sleep = function(sec) calls[#calls + 1] = sec end,
      monotime = function() return os.time() end,
    }
    package.loaded["tools.seam"] = nil
    local ok_branch, err_branch = pcall(function()
      local s = require("tools.seam")
      s.sleep(5)
      s.sleep(20)
      assert.are.equal(0, #calls, "<=20ms 不应走外部睡眠")
      s.sleep(21)
      s.sleep(150)
      assert.are.equal(2, #calls)
      assert.is_true(math.abs(calls[1] - 0.021) < 1e-6)
      assert.is_true(math.abs(calls[2] - 0.150) < 1e-6)
    end)
    package.loaded["system"] = saved_sys
    package.loaded["tools.seam"] = saved_seam
    assert.is_true(ok_branch, tostring(err_branch))

    -- 2. 并发采集的真实子进程采样结果（ready_file 排除启动与杀软扫描窗口，只测睡眠段 CPU 增量）
    local m = ensure_async_probes().sleep_measure
    assert.are.equal(0, m.exit_code)
    assert.is_true(m.wall_ms >= 420, "睡眠时长不足 wall_ms=" .. tostring(m.wall_ms))
    assert.is_true(m.cpu_ms >= 0 and m.cpu_ms < 150,
      "睡眠区间 CPU 增量过高（疑似忙等）: cpu_ms=" .. tostring(m.cpu_ms))
  end)

  it("seam.wait_any_bg 有完成标记立即唤醒、无标记按墙钟睡足，含无 luasystem 回退", function()
    local done_path = SANDBOX .. "/done-marker.txt"
    fs.write_file(done_path, "ok\n")
    local t1 = seam.wall_time()
    seam.wait_any_bg({ { done = done_path } }, 3000)
    assert.is_true((seam.wall_time() - t1) < 0.5, "已完成标记应立即唤醒")

    local missing = SANDBOX .. "/never-done.txt"
    local t2 = seam.wall_time()
    seam.wait_any_bg({ { done = missing } }, 150)
    local wait_s = seam.wall_time() - t2
    assert.is_true(wait_s >= 0.1 and wait_s < 2.0, "无完成标记时应按墙钟等待: " .. tostring(wait_s))

    local wf = ensure_async_probes().wait_fallback
    assert.are.equal(0, wf.code, wf.out)
    assert.is_true(type(wf.fast_s) == "number" and wf.fast_s < 0.5, "回退下已有标记应立即返回: " .. wf.out)
    assert.is_true(type(wf.slow_s) == "number" and wf.slow_s >= 0.1 and wf.slow_s < 6.0, "回退下应按墙钟等待: " .. wf.out)
    assert.are.equal(0, wf.fast_ps, "已有完成标记不得派生 PowerShell: " .. wf.out)
    assert.is_true(type(wf.slow_ps) == "number" and wf.slow_ps <= 1,
      "无 luasystem 回退不得每 50ms 重复派生 PowerShell: " .. wf.out)
  end)

  it("无 luasystem 的 wait_any_bg 按实际墙钟截止，不累计请求睡眠时长", function()
    local missing = SANDBOX .. "/never-done-deadline.txt"
    local body = [[
package.preload["system"] = function() error("no luasystem") end
package.loaded["system"] = nil
local seam = require("tools.seam")
local now = 1000
local sleeps = {}
seam.find_on_path = function() return {} end
seam.wall_time = function() return now end
seam.sleep = function(ms)
  sleeps[#sleeps + 1] = ms
  now = now + 0.4
end
seam.wait_any_bg({ { done = ]] .. string.format("%q", missing) .. [[ } }, 150)
io.stdout:write(json.encode({ sleeps = #sleeps, first_ms = sleeps[1], elapsed_s = now - 1000 }))
]]
    local res = run_driver_json(SANDBOX, "wait_deadline", body)
    assert.are.equal(1, res.sleeps)
    assert.are.equal(50, res.first_ms)
    assert.is_true(math.abs(res.elapsed_s - 0.4) < 1e-6, tostring(res.elapsed_s))
  end)

  it("run_shards 超时覆盖含最后分片在内的全部桶、终止子进程树、保留日志目录且父进程不忙等", function()
    local tm = ensure_async_probes().timeout_measure
    local out = tm.out or ""

    assert.are.equal(1, tm.parent_exit, "超时判崩溃应返回失败退出码: " .. out)
    assert.is_not_nil(tm.timeout_ms, "没有观察到超时终止（超时判据未触发或未终止子进程树）: " .. out)
    assert.is_true(tm.timeout_ms >= 900 and tm.timeout_ms < 10000,
      "应等满 1 秒超时预算后才终止分片，实测 " .. tostring(tm.timeout_ms) .. "ms\n" .. out)
    -- 采样窗口已对准超时轮询段：正常等待接近 0ms，把 wait_any_bg 换成自旋会打满采样窗口。
    assert.is_true(tm.cpu_ms >= 0, "父进程 CPU 采样失败（进程可能在采样窗口内提前退出）: cpu_ms=" .. tostring(tm.cpu_ms))
    assert.is_true(tm.cpu_ms < 250, "超时轮询期间父进程 CPU 过高（疑似忙等）: cpu_ms=" .. tostring(tm.cpu_ms))
    assert.is_not_nil(out:find("超过 1 秒没有完成，按崩溃计", 1, true), out)
    assert.is_not_nil(out:find("日志目录", 1, true), out)
    assert.is_not_nil(out:find("1 successes / 0 failures / 1 errors / 0 pending", 1, true), out)

    assert.is_not_nil(tm.log_dir, out)
    assert.is_true(tm.log_dir_exists, "超时后日志目录必须保留")
    assert.is_true(tm.out_log_exists, "超时后日志文件必须保留")
    assert.is_true(tm.pid ~= nil and tm.pid > 0, "spawn_bg 必须记录子进程 PID")
    assert.are.equal(0, tm.alive_code, tm.alive_out)
    assert.is_false(tm.alive_has_pid, "超时子进程残留未终止: " .. tostring(tm.alive_out))
    assert.is_false(tm.after_kill_exists, "被终止的子进程不得继续跑完测试")
  end)
end)

describe("native 与 unit 专用测试车道文件集合契约", function()
  it("native 与 unit 文件清单互不重叠，并集精确等于 full 文件全集且各自 4 路分桶无遗漏", function()
    local native_files, native_set = lane_file_oracle("native")
    local unit_files, unit_set = lane_file_oracle("unit")
    local full_files = lane_file_oracle("full")
    assert.is_true(#native_files > 10 and #unit_files > 20)
    for path in pairs(native_set) do
      assert.is_nil(unit_set[path], "文件同时落入 native 与 unit: " .. path)
      assert.is_nil(path:match("^tests/unit/snake/"), "native 混入单元测试: " .. path)
    end
    for path in pairs(unit_set) do
      assert.matches("^tests/unit/snake/", path)
    end
    local union = {}
    for _, f in ipairs(native_files) do union[#union + 1] = f end
    for _, f in ipairs(unit_files) do union[#union + 1] = f end
    table.sort(union)
    assert.are.same(full_files, union)

    for _, lane_files in ipairs({ native_files, unit_files }) do
      local buckets = test.plan_global_shards(REPO, lane_files, 4)
      local seen, bucket_union = {}, {}
      for k = 1, 4 do
        for _, f in ipairs(buckets[k].files) do
          assert.is_nil(seen[f], "分桶重复包含文件: " .. f)
          seen[f] = true
          bucket_union[#bucket_union + 1] = f
        end
      end
      table.sort(bucket_union)
      assert.are.same(lane_files, bucket_union)
    end
  end)
end)
