local fs = require("tests.support.fs_fixture")
local interpreter = require("tests.support.interpreter")
local seam = require("tools.seam")
local test = require("tools.test")
local test_weights = require("tools.test_weights")

local REPO = fs.repo_root()
local SANDBOX = REPO .. "/tmp/shard-runner-test"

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
    assert.are.equal(15922, test_weights["tests/unit/snake/host_purchase_timeout_test.lua"])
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
    local saved = package.loaded["tools.test_weights"]
    package.loaded["tools.test_weights"] = "损坏的基线"
    local ok, res = pcall(test.shard_files, SANDBOX, { f }, 1, nil)
    package.loaded["tools.test_weights"] = saved
    assert.is_true(ok)
    assert.are.equal(5, res[1].weight)
  end)
end)

local function run_cli(args)
  local argv = { interpreter.path(), REPO .. "/tools/cli.lua", "test" }
  for _, a in ipairs(args) do argv[#argv + 1] = a end
  return seam.capture({ argv = argv, cwd = REPO, tmp_dir = REPO .. "/tmp" })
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

local function summary_line(out)
  return out:match("(%d+ succ[^ /]+ / %d+ fail[^ /]+ / %d+ err[^ /]+ / %d+ pending)")
end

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

    -- 跨进程多次运行结果一致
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
    -- LPT 均衡：最慢的两个文件绝不能挤进同一个桶（若被字节数或毒化缓存误导则会挤在一起）
    local bucket_of = {}
    for k = 1, 2 do
      for _, f in ipairs(a[k].files) do bucket_of[f] = k end
    end
    assert.are_not.equal(bucket_of[slow[1]], bucket_of[slow[2]])
  end)

  it("非法 --shard 参数与显式路径混用均返回退出码 2 和清晰中文错误", function()
    local cases = {
      { args = { "--shard", "0/4" }, text = "--shard" },
      { args = { "--shard", "5/4" }, text = "越界" },
      { args = { "--shard", "a/4" }, text = "格式" },
      { args = { "--shard", "1.5/4" }, text = "格式" },
      { args = { "--shard", "1/0" }, text = "越界" },
      { args = { "--shard", "1/2/3" }, text = "格式" },
      { args = { "--shard" }, text = "--shard" },
      { args = { "--shard=" }, text = "--shard" },
      { args = { "--shard=0/2" }, text = "越界" },
      { args = { "--shard", "1/2", "--shard", "2/2" }, text = "重复" },
      { args = { "--shard=1/2", "--shard", "2/2" }, text = "重复" },
      { args = { "--shard", "1/2", "--", "tests/unit/snake/collision_test.lua" }, text = "混用" },
      { args = { "--shard", "1/2", "--", "tests/unit/snake" }, text = "混用" },
      { args = { "--shard", "1/2", "--engine", "busted", "--", "tests/unit/snake/collision_test.lua" }, text = "混用" },
      { args = { "--shard", "1/2", "--", "--filter", "归一化", "tests/unit/snake/collision_test.lua" }, text = "混用" },
    }
    for _, case in ipairs(cases) do
      local args = { "fast" }
      for _, a in ipairs(case.args) do args[#args + 1] = a end
      local code, out = run_cli(args)
      assert.are.equal(2, code, "应退 2 的参数: " .. table.concat(args, " ") .. "\n" .. out)
      assert.matches("--shard", out)
      assert.is_not_nil(out:find(case.text, 1, true), "缺少错误提示「" .. case.text .. "」: " .. out)
    end
    local hcode, hout = run_cli({ "--help" })
    assert.are.equal(0, hcode)
    assert.matches("--shard", hout)
  end)

  it("空桶优雅返回 0 成功且不污染缓存，可与纯过滤器参数和常用开关组合", function()
    local cache_file = REPO .. "/.toolcache/test-cache.lua"
    local before_cache = seam.read_file(cache_file)
    for _, extra_args in ipairs({
      { "--shard", "200/200", "--engine", "fast" },
      { "--shard=200/200", "--engine", "fast" },
      { "--shard", "200/200", "--engine", "busted" },
    }) do
      local args = { "fast", "--jobs", "2", "--no-cache", "--compact", "--shard-timeout", "30" }
      for _, a in ipairs(extra_args) do args[#args + 1] = a end
      args[#args + 1] = "--"
      if extra_args[4] == "busted" then
        args[#args + 1] = "--filter"
        args[#args + 1] = "归一化"
      else
        args[#args + 1] = "--filter=归一化"
      end
      local code, out = run_cli(args)
      assert.are.equal(0, code, out)
      assert.are.equal("0 successes / 0 failures / 0 errors / 0 pending", summary_line(out), out)
    end
    assert.are.equal(before_cache, seam.read_file(cache_file))
  end)

  it("fast 引擎 --shard 1/2 + 2/2 冷跑总 successes 与全量冷跑完全一致且跨进程可复现", function()
    local cache_file = REPO .. "/.toolcache/test-cache.lua"
    local before_cache = seam.read_file(cache_file)
    local code_all, out_all = run_cli({ "fast", "--jobs", "4", "--no-cache", "--compact", "--", "--filter=归一化" })
    assert.are.equal(0, code_all, out_all)
    local all_success = tonumber(out_all:match("(%d+) successes /"))
    assert.is_true(all_success and all_success > 0, out_all)

    local total = 0
    local first_summary = nil
    for _, extra in ipairs({ { "--shard", "1/2" }, { "--shard=2/2" } }) do
      local args = { "fast" }
      for _, a in ipairs(extra) do args[#args + 1] = a end
      for _, a in ipairs({ "--jobs", "2", "--no-cache", "--compact", "--", "--filter=归一化" }) do
        args[#args + 1] = a
      end
      local code, out = run_cli(args)
      assert.are.equal(0, code, out)
      local suc, fail, err = out:match("(%d+) successes / (%d+) failures / (%d+) errors")
      assert.are.equal("0", fail)
      assert.are.equal("0", err)
      total = total + tonumber(suc)
      if extra[1] == "--shard" then
        first_summary = summary_line(out)
      end
    end
    assert.are.equal(all_success, total, "两个分片 successes 之和必须等于全量冷跑")

    local _, repeat_out = run_cli({ "fast", "--shard", "1/2", "--jobs", "2", "--no-cache", "--compact", "--", "--filter=归一化" })
    assert.are.equal(first_summary, summary_line(repeat_out))
    assert.are.equal(before_cache, seam.read_file(cache_file))
  end)

  it("CLI --shard 1/4 到 4/4 四路冷跑 successes 之和同样等于全量且无失败错误", function()
    local _, out_all = run_cli({ "fast", "--jobs", "4", "--no-cache", "--compact", "--", "--filter=归一化" })
    local all_success = tonumber(out_all:match("(%d+) successes /"))
    assert.is_true(all_success and all_success > 0, out_all)
    local total = 0
    for k = 1, 4 do
      local code, out = run_cli({
        "fast", "--shard", tostring(k) .. "/4", "--jobs", "2", "--no-cache", "--compact", "--", "--filter=归一化",
      })
      assert.are.equal(0, code, out)
      local sum = assert(summary_line(out), out)
      local suc, fail, err = sum:match("(%d+) succ[^ /]+ / (%d+) fail[^ /]+ / (%d+) err[^ /]+")
      assert.are.equal("0", fail)
      assert.are.equal("0", err)
      total = total + tonumber(suc)
    end
    assert.are.equal(all_success, total)
  end)

  it("busted 引擎 --shard 桶内 --jobs 1 与 --jobs 2 执行结果一致且支持非空子集", function()
    local function busted_run(jobs)
      local args = { "fast", "--engine", "busted", "--no-cache", "--compact", "--shard", "1/2", "--jobs", tostring(jobs), "--", "--filter=退出码" }
      local code, out = run_cli(args)
      assert.are.equal(0, code, out)
      local sum = summary_line(out)
      assert.is_not_nil(sum, out)
      return sum
    end
    assert.are.equal(busted_run(1), busted_run(2))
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

  -- 在子进程仍存活时采样其累计 CPU 毫秒数，避免进程退出后句柄信息缓存失真。
  local function measure_child_cpu(script_path, sample_ms, args)
    local ps1 = SANDBOX .. "/measure_cpu.ps1"
    fs.write_file(ps1, [=[
param([string]$lua, [string]$script, [int]$sampleMs, [string]$extraArg)
$sw = [System.Diagnostics.Stopwatch]::StartNew()
if ($extraArg -ne "") {
  $p = Start-Process -FilePath $lua -ArgumentList @($script, $extraArg) -PassThru
} else {
  $p = Start-Process -FilePath $lua -ArgumentList $script -PassThru
}
Start-Sleep -Milliseconds $sampleMs
$cpuMs = -1.0
try { $cpuMs = (Get-Process -Id $p.Id -ErrorAction Stop).CPU * 1000.0 } catch {}
$p.WaitForExit()
$sw.Stop()
Write-Output ("cpu_ms=" + [math]::Round($cpuMs, 1) + ";wall_ms=" + $sw.ElapsedMilliseconds + ";exit=" + $p.ExitCode)
]=] .. "\n")
    local argv = {
      "powershell", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
      "-File", ps1, interpreter.path(), script_path, tostring(sample_ms), args or "",
    }
    local code, out = seam.capture({ argv = argv, cwd = REPO, tmp_dir = SANDBOX })
    assert.are.equal(0, code, out)
    local cpu = tonumber(out:match("cpu_ms=([%d%.]+)"))
    local wall = tonumber(out:match("wall_ms=(%d+)"))
    local exit_code_num = tonumber(out:match("exit=(%d+)"))
    return cpu, wall, exit_code_num, out
  end

  it("seam.sleep 超过 20ms 使用真睡眠：原生与禁用 luasystem 回退都不占满单核", function()
    local variants = {
      { name = "native", prelude = "" },
      { name = "fallback", prelude = "package.preload[\"system\"] = function() error(\"no luasystem\") end; package.loaded[\"system\"] = nil\n" },
    }
    for _, v in ipairs(variants) do
      local script = SANDBOX .. "/sleep_" .. v.name .. ".lua"
      fs.write_file(script,
        "package.path = " .. string.format("%q", REPO .. "/?.lua;") .. " .. package.path\n"
        .. v.prelude
        .. "local seam = require(\"tools.seam\")\nseam.sleep(1500)\n")
      local cpu_ms, wall_ms, child_exit = measure_child_cpu(script, 900)
      assert.are.equal(0, child_exit, v.name)
      assert.is_true(wall_ms >= 1200, v.name .. " 睡眠时长不足 wall_ms=" .. tostring(wall_ms))
      assert.is_true(cpu_ms >= 0 and cpu_ms < 250,
        v.name .. " 睡眠期间 CPU 占用过高（疑似忙等）: cpu_ms=" .. tostring(cpu_ms))
    end
  end)

  it("seam.sleep 保留 <=20ms 短临界区低延迟语义，seam.wait_any_bg 有文件即醒、无文件按时睡足", function()
    local t0 = os.clock()
    seam.sleep(5)
    local dt_ms = (os.clock() - t0) * 1000
    assert.is_true(dt_ms >= 3 and dt_ms < 150, "5ms 短睡眠耗时不正常: " .. tostring(dt_ms))

    local done_path = SANDBOX .. "/done-marker.txt"
    fs.write_file(done_path, "ok\n")
    local t1 = os.clock()
    seam.wait_any_bg({ { done = done_path } }, 5000)
    assert.is_true((os.clock() - t1) < 0.5, "已完成标记应立即唤醒")

    local missing = SANDBOX .. "/never-done.txt"
    local t2 = os.clock()
    seam.wait_any_bg({ { done = missing } }, 300)
    local wait_s = os.clock() - t2
    assert.is_true(wait_s >= 0.25 and wait_s < 2.0, "无完成标记时应按时长等待: " .. tostring(wait_s))
  end)

  it("wait_any_bg 在无 luasystem 回退下按时长阻塞且已有标记立即返回", function()
    local done_path = SANDBOX .. "/fallback-done.txt"
    fs.write_file(done_path, "ok\n")
    local script = SANDBOX .. "/wait_fallback.lua"
    fs.write_file(script, table.concat({
      "package.path = " .. string.format("%q", REPO .. "/?.lua;") .. " .. package.path",
      "package.preload[\"system\"] = function() error(\"no luasystem\") end",
      "package.loaded[\"system\"] = nil",
      "local seam = require(\"tools.seam\")",
      "local t1 = os.clock()",
      "seam.wait_any_bg({ { done = " .. string.format("%q", done_path) .. " } }, 3000)",
      "local fast_s = os.clock() - t1",
      "local t2 = os.clock()",
      "seam.wait_any_bg({ { done = " .. string.format("%q", SANDBOX .. "/missing-done.txt") .. " } }, 400)",
      "local slow_s = os.clock() - t2",
      "print(string.format(\"%.3f,%.3f\", fast_s, slow_s))",
    }, "\n") .. "\n")
    local code, out = seam.capture({ argv = { interpreter.path(), script }, cwd = REPO, tmp_dir = SANDBOX })
    assert.are.equal(0, code, out)
    local fast_s, slow_s = out:match("([%d%.]+),([%d%.]+)")
    assert.is_true(tonumber(fast_s) < 0.2, "回退下已有标记应立即返回: " .. out)
    assert.is_true(tonumber(slow_s) >= 0.35 and tonumber(slow_s) < 3.0, "回退下应按 400ms 等待: " .. out)
  end)

  it("run_shards 超时判崩溃、保留日志目录，且空闲轮询父进程 CPU 不烧满单核", function()
    local rt = SANDBOX .. "/rt"
    fs.write_file(rt .. "/.busted", table.concat({
      "return {",
      "  _all = { pattern = \"_test\", recursive = false, output = \"plainTerminal\" },",
      "  fast = { ROOT = { \"tests\" } },",
      "  other = { ROOT = { \"tests/native/slow\" } },",
      "}",
    }, "\n") .. "\n")
    local pad = string.rep("-- 填充字节让后台慢文件权重更大\n", 120)
    fs.write_file(rt .. "/tests/a_hang_test.lua", pad .. table.concat({
      "package.path = " .. string.format("%q", REPO .. "/?.lua;") .. " .. package.path",
      "local seam = require(\"tools.seam\")",
      "describe(\"hang\", function()",
      "  it(\"sleeps\", function() seam.sleep(7000); assert.is_true(true) end)",
      "end)",
    }, "\n") .. "\n")
    fs.write_file(rt .. "/tests/z_ok_test.lua", table.concat({
      "describe(\"ok\", function()",
      "  it(\"passes\", function() assert.is_true(true) end)",
      "end)",
    }, "\n") .. "\n")

    local log_file = SANDBOX .. "/parent_stdout.log"
    local code_file = SANDBOX .. "/parent_code.txt"
    local entry = SANDBOX .. "/run_timeout_case.lua"
    fs.write_file(entry, table.concat({
      "package.path = " .. string.format("%q", REPO .. "/?.lua;") .. " .. package.path",
      "local test = require(\"tools.test\")",
      "local log = assert(io.open(" .. string.format("%q", log_file) .. ", \"wb\"))",
      "local sink = { write = function(self, s) log:write(tostring(s)); return self end }",
      "io.stdout = sink; io.stderr = sink",
      "local code = test.main({ \"fast\", \"--engine\", \"busted\", \"--jobs\", \"2\", \"--shard-timeout\", \"4\", \"--compact\" }, { repo_root = "
        .. string.format("%q", rt) .. " })",
      "log:close()",
      "local f = assert(io.open(" .. string.format("%q", code_file) .. ", \"wb\"))",
      "f:write(tostring(code)); f:close()",
      "os.exit(0)",
    }, "\n") .. "\n")

    local ps1 = SANDBOX .. "/measure_parent.ps1"
    fs.write_file(ps1, [=[
param([string]$lua, [string]$script)
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$p = Start-Process -FilePath $lua -ArgumentList $script -PassThru
Start-Sleep -Milliseconds 2500
$cpuMs = -1.0
try { $cpuMs = (Get-Process -Id $p.Id -ErrorAction Stop).CPU * 1000.0 } catch {}
$p.WaitForExit()
$sw.Stop()
Write-Output ("cpu_ms=" + [math]::Round($cpuMs, 1) + ";wall_ms=" + $sw.ElapsedMilliseconds)
]=] .. "\n")
    local mcode, mout = seam.capture({
      argv = {
        "powershell", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
        "-File", ps1, interpreter.path(), entry,
      },
      cwd = REPO, tmp_dir = SANDBOX,
    })
    assert.are.equal(0, mcode, mout)
    local cpu_ms = tonumber(mout:match("cpu_ms=([%d%.]+)"))
    local wall_ms = tonumber(mout:match("wall_ms=(%d+)"))
    local parent_exit = tonumber(fs.slurp(code_file))
    local out = fs.slurp(log_file) or ""

    assert.are.equal(1, parent_exit, "超时判崩溃应返回失败退出码: " .. out)
    assert.is_true(wall_ms >= 3500 and wall_ms < 12000, "超时时长异常: " .. tostring(wall_ms) .. "\n" .. out)
    assert.is_true(cpu_ms >= 0 and cpu_ms < 800,
      "轮询父进程 CPU 过高（忙等未消除）: cpu_ms=" .. tostring(cpu_ms))
    assert.is_not_nil(out:find("超过 4 秒没有完成，按崩溃计", 1, true), out)
    assert.is_not_nil(out:find("日志目录", 1, true), out)
    assert.is_not_nil(out:find("1 successes / 0 failures / 1 errors / 0 pending", 1, true), out)

    local log_dir = out:match("日志目录 ([^%s\r\n]+)")
    assert.is_not_nil(log_dir, out)
    assert.is_true(seam.is_dir(log_dir), "超时后日志目录必须保留")
    assert.is_true(seam.exists(log_dir .. "/out.log"), "超时后日志文件必须保留")

    -- 等后台慢分片自然收尾写 done.txt 后再清理沙箱，避免残留子进程句柄占用。
    local deadline = os.clock() + 10
    while not seam.exists(log_dir .. "/done.txt") and os.clock() < deadline do
      seam.sleep(100)
    end
  end)
end)

describe("native 与 unit 专用测试车道分片契约", function()
  it("native 与 unit 文件清单互不重叠，并集精确等于 full 文件全集", function()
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

  it("CLI 支持 native 与 unit 车道，unit 4 路 --shard successes 之和等于本车道全量且不跑 native", function()
    local hcode, hout = run_cli({ "--help" })
    assert.are.equal(0, hcode, hout)
    assert.matches("native", hout)
    assert.matches("unit", hout)

    -- 「缓存」同时命中 native 与 unit 的用例名，用于交叉验证两条车道互不串台。
    local filter_args = { "--jobs", "2", "--no-cache", "--compact", "--", "--filter=缓存" }
    local function run_filtered(lane, extra)
      local args = { lane }
      for _, a in ipairs(extra or {}) do args[#args + 1] = a end
      for _, a in ipairs(filter_args) do args[#args + 1] = a end
      local code, out = run_cli(args)
      assert.are.equal(0, code, out)
      local sum = summary_line(out)
      assert.is_not_nil(sum, out)
      local suc, fail, err, pend = sum:match("(%d+) succ[^ /]+ / (%d+) fail[^ /]+ / (%d+) err[^ /]+ / (%d+) pend[^ ]+")
      assert.are.equal("0", fail)
      assert.are.equal("0", err)
      assert.are.equal("0", pend)
      return tonumber(suc)
    end

    local unit_all = run_filtered("unit")
    local native_all = run_filtered("native")
    local fast_all = run_filtered("fast")
    assert.is_true(unit_all > 0 and native_all > 0)
    assert.is_true(native_all < fast_all, "native 车道不得混入 unit 用例")
    assert.is_true(unit_all < fast_all, "unit 车道不得混入 native 用例")

    local unit_shards_sum = 0
    for k = 1, 4 do
      unit_shards_sum = unit_shards_sum + run_filtered("unit", { "--shard", tostring(k) .. "/4" })
    end
    assert.are.equal(unit_all, unit_shards_sum)
  end)
end)
