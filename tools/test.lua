local seam = require("tools.seam")
local exit_code = require("tools.exit_code")
local test_cache = require("tools.test_cache")
local ci_scope = require("tools.ci_scope")

local M = {}

local VALID_SCOPES = {}
for _, scope_name in ipairs(ci_scope.SCOPES) do VALID_SCOPES[scope_name] = true end

M.LANES = {
  { name = "fast", summary = "离线单元与 CLI 测试：tests/native 与 tests/unit/snake" },
  { name = "full", summary = "完整车道：fast 加 tests/native/slow 的临时目录 transport 测试" },
  { name = "native", summary = "原生门禁车道：tests/native 与 tests/native/slow，不含玩法单元测试" },
  { name = "unit", summary = "玩法单元车道：仅 tests/unit/snake，供跨 VM 分片矩阵使用" },
}
M.DEFAULT_LANE = "fast"
M.DEFAULT_JOBS = 1
M.DEFAULT_SHARD_TIMEOUT = 120
M.MAX_JOBS = 12

M.SERIAL_ROOTS = {
  ["tests/native/slow"] = "使用固定路径 tmp/sync-transport-test 与 tmp/deploy-transport-test",
}

local function lane_names()
  local names = {}
  for i, l in ipairs(M.LANES) do names[i] = l.name end
  return table.concat(names, ", ")
end

local function detect_auto_jobs()
  local raw = os.getenv("NUMBER_OF_PROCESSORS")
  local n = tonumber(raw)
  if not n or n < 1 then return 4 end
  n = math.floor(n)
  if n >= 12 then return 8 end
  if n > M.MAX_JOBS then n = M.MAX_JOBS end
  return n
end

local function current_lua_exe()
  if type(arg) == "table" then
    for idx = -1, -8, -1 do
      local v = arg[idx]
      if type(v) == "string" and v ~= "" and not v:match("^%-") and seam.exists(v) then
        return v
      end
    end
  end
  local found = seam.find_on_path({ "lua.exe", "lua54.exe" })
  if found and found[1] then
    return found[1]
  end
  return "lua"
end

function M.usage()
  local lines = {
    "用法: lua tools/cli.lua test [fast|full|native|unit] [--jobs N] [--shard k/N] [--scope " .. ci_scope.scope_list_pattern() .. "] [--engine auto|fast|busted] [--no-cache|--fresh] [--shard-timeout SEC] [--compact] [-- <参数>...]",
    "",
    "在仓库根按测试车道运行测试，通过退出码 0、有失败或错误 1。缺省车道 " .. M.DEFAULT_LANE .. "。",
    "",
    "车道（与 .busted 任务同名）：",
  }
  for _, l in ipairs(M.LANES) do
    lines[#lines + 1] = string.format("  %-6s %s", l.name, l.summary)
  end
  lines[#lines + 1] = ""
  lines[#lines + 1] = "--engine auto|fast|busted  执行引擎（缺省 auto：自动使用轻量 Lua 5.4 执行器与多核分片，遇到高级 busted 选项自动回退 busted）。"
  lines[#lines + 1] = string.format("--jobs N   并发分片进程数（1..%d）；fast 引擎缺省按 CPU 核数自动并行（上限 %d），busted 引擎缺省 %d。",
    M.MAX_JOBS, M.MAX_JOBS, M.DEFAULT_JOBS)
  lines[#lines + 1] = "--shard k/N   跨机确定性全局分片（1 <= k <= N 正整数，支持 --shard=k/N）：仅用历史耗时基线做全局 LPT 分桶并执行第 k 桶，与 -- 后显式文件/目录路径互斥。"
  lines[#lines + 1] = "--scope 名称   依赖闭包作用域（" .. ci_scope.scope_list_pattern() .. "，支持 --scope=名称）：发现车道文件后按静态闭包先缩全集再分桶，动态依赖 Fail-Closed 选入。"
  lines[#lines + 1] = "--no-cache / --fresh  忽略增量依赖缓存，强制全量冷跑并刷新缓存。"
  lines[#lines + 1] = string.format("--shard-timeout SEC  并行模式下单段墙钟上限（正整数秒，缺省 %d）。",
    M.DEFAULT_SHARD_TIMEOUT)
  lines[#lines + 1] = "--compact  紧凑输出模式：通过时只输出末行汇总统计，失败/报错时完整输出失败详情与汇总。"
  lines[#lines + 1] = "-- 之后的参数原样追加给测试执行器，例如: lua tools/cli.lua test fast -- --filter=<用例名>"
  lines[#lines + 1] = "使用 busted 引擎且 busted 不在 PATH 上时退出码 3。"
  return table.concat(lines, "\n") .. "\n"
end

local function is_lane(name)
  for _, l in ipairs(M.LANES) do
    if l.name == name then return true end
  end
  return false
end

local function repo_root(env)
  local root = env and env.repo_root
  if root and seam.is_absolute(root) then return root end
  return assert(seam.absolute("."))
end

local function parse(args)
  local opts = {
    lane = M.DEFAULT_LANE,
    rest = {},
    jobs = nil,
    shard_timeout = tostring(M.DEFAULT_SHARD_TIMEOUT),
    compact = false,
    engine = "auto",
    no_cache = false,
    shard = nil,
    scope = "full",
  }
  local seen_lane = false
  local seen_shard = false
  local seen_scope = false
  local i = 1
  while i <= #args do
    local a = args[i]
    if a == "--" then
      for j = i + 1, #args do opts.rest[#opts.rest + 1] = args[j] end
      break
    elseif a == "--help" or a == "-h" then
      opts.help = true
    elseif a == "--compact" then
      opts.compact = true
    elseif a == "--no-cache" or a == "--fresh" then
      opts.no_cache = true
    elseif a == "--engine" then
      if args[i + 1] == nil then return nil, "--engine 后面要跟 auto|fast|busted" end
      opts.engine, i = args[i + 1], i + 1
    elseif a:sub(1, 9) == "--engine=" then
      opts.engine = a:sub(10)
    elseif a == "--jobs" then
      if args[i + 1] == nil then return nil, "--jobs 后面要跟并发数" end
      opts.jobs, i = args[i + 1], i + 1
    elseif a:sub(1, 7) == "--jobs=" then
      opts.jobs = a:sub(8)
    elseif a == "--shard-timeout" then
      if args[i + 1] == nil then return nil, "--shard-timeout 后面要跟超时秒数" end
      opts.shard_timeout, i = args[i + 1], i + 1
    elseif a:sub(1, 16) == "--shard-timeout=" then
      opts.shard_timeout = a:sub(17)
    elseif a == "--shard" then
      if seen_shard then return nil, "重复指定 --shard（只能指定一次 k/N）" end
      seen_shard = true
      local value = args[i + 1]
      if value == nil or value:sub(1, 1) == "-" then
        return nil, "--shard 后面要跟 k/N 格式的分片参数"
      end
      opts.shard, i = value, i + 1
    elseif a:sub(1, 8) == "--shard=" then
      if seen_shard then return nil, "重复指定 --shard（只能指定一次 k/N）" end
      seen_shard = true
      opts.shard = a:sub(9)
    elseif a == "--scope" then
      if seen_scope then return nil, "重复指定 --scope（只能指定一次作用域）" end
      seen_scope = true
      local value = args[i + 1]
      if value == nil or value:sub(1, 1) == "-" then
        return nil, "--scope 后面要跟作用域名（" .. ci_scope.scope_list_pattern() .. "）"
      end
      opts.scope, i = value, i + 1
    elseif a:sub(1, 8) == "--scope=" then
      if seen_scope then return nil, "重复指定 --scope（只能指定一次作用域）" end
      seen_scope = true
      opts.scope = a:sub(9)
    elseif a:sub(1, 1) == "-" then
      return nil, "未知参数: " .. a .. "（runner 参数写在 -- 之后）"
    elseif seen_lane then
      return nil, "只能指定一个车道（已有 " .. opts.lane .. "）: " .. a
    elseif not is_lane(a) then
      return nil, "未知车道: " .. a .. "（可用车道: " .. lane_names() .. "）"
    else
      opts.lane, seen_lane = a, true
    end
    i = i + 1
  end
  if not VALID_SCOPES[opts.scope] then
    return nil, "未知 --scope 作用域: " .. tostring(opts.scope) .. "（可用作用域: " .. ci_scope.scope_list_csv() .. "）"
  end
  if opts.engine ~= "auto" and opts.engine ~= "fast" and opts.engine ~= "busted" then
    return nil, "--engine 只支持 auto、fast 或 busted（给了 " .. tostring(opts.engine) .. "）"
  end
  if opts.jobs ~= nil then
    local jobs = tonumber(opts.jobs)
    if jobs == nil or jobs ~= math.floor(jobs) or jobs < 1 or jobs > M.MAX_JOBS then
      return nil, string.format("--jobs 要 1 到 %d 的整数（给了 %s）", M.MAX_JOBS, tostring(opts.jobs))
    end
    opts.jobs = math.floor(jobs)
  end
  local timeout = tonumber(opts.shard_timeout)
  if timeout == nil or timeout ~= math.floor(timeout) or timeout < 1 then
    return nil, string.format("--shard-timeout 要正整数秒（给了 %s）", tostring(opts.shard_timeout))
  end
  opts.shard_timeout = math.floor(timeout)
  if opts.shard ~= nil then
    local ks, ns = tostring(opts.shard):match("^(%d+)/(%d+)$")
    if not ks then
      return nil, string.format("--shard 格式错误：需为 k/N 形式的正整数（给了 %s）", tostring(opts.shard))
    end
    if #ks > 12 or #ns > 12 then
      return nil, string.format("--shard 分片取值越界：需满足 1 <= k <= N <= 10000（给了 %s）", tostring(opts.shard))
    end
    local k, n = tonumber(ks), tonumber(ns)
    if type(k) ~= "number" or type(n) ~= "number" or math.type(k) ~= "integer" or math.type(n) ~= "integer"
      or k < 1 or n < 1 or k > n or n > 10000 then
      return nil, string.format("--shard 分片取值越界：需满足 1 <= k <= N <= 10000（给了 %s）", tostring(opts.shard))
    end
    opts.shard = { k = k, n = n }
  end
  return opts
end

local function load_config(root)
  local path = root .. "/.busted"
  local ok, cfg = pcall(dofile, path)
  if not ok then return nil, "读取 " .. path .. " 失败: " .. tostring(cfg) end
  if type(cfg) ~= "table" then return nil, path .. " 没有返回配置表" end
  return cfg
end

local function segments_of(task)
  local segments = {}
  for _, dir in ipairs(task.ROOT) do
    local blocked = M.SERIAL_ROOTS[dir]
    local last = segments[#segments]
    if last and last.blocked == blocked then
      last.roots[#last.roots + 1] = dir
    else
      segments[#segments + 1] = { blocked = blocked, roots = { dir } }
    end
  end
  return segments
end

local function stale_serial_roots(cfg)
  local seen = {}
  for _, task in pairs(cfg) do
    if type(task) == "table" and type(task.ROOT) == "table" then
      for _, dir in ipairs(task.ROOT) do seen[dir] = true end
    end
  end
  local stale = {}
  for dir in pairs(M.SERIAL_ROOTS) do
    if not seen[dir] then stale[#stale + 1] = dir end
  end
  table.sort(stale)
  return stale
end

local function lane_setting(task, all, key, default)
  local value = task[key]
  if value == nil then value = all[key] end
  if value == nil then return default end
  return value
end

-- 发现口径对齐 busted 2.3.0 的 test_file_loader：recursive=false 只看一级文件，
-- basename 命中 pattern 才算（busted 是 basename:find(pattern)，不是整条路径），再由 lua 加载器认 .lua。
local function root_files(root, dir, recursive, pattern)
  local abs = dir:match("^%a:/") and dir or (root .. "/" .. dir)
  local names = {}
  if seam.is_dir(abs) then
    if recursive then
      names = seam.list_files(abs) or {}
    else
      for _, entry in ipairs(seam.list_entries(abs)) do
        if not entry.dir then names[#names + 1] = entry.name end
      end
    end
  elseif seam.exists(abs) then
    return { dir }
  else
    return nil, "找不到车道目录: " .. dir
  end
  local matched = {}
  for _, name in ipairs(names) do
    local base = name:match("[^/]*$")
    if base:find(pattern) and base:match("%.lua$") then matched[#matched + 1] = name end
  end
  table.sort(matched)
  local files = {}
  for _, name in ipairs(matched) do files[#files + 1] = dir .. "/" .. name end
  return files
end

-- 收集整个车道全部 ROOT 下的测试文件并去重排序，供跨机全局分桶使用。
local function lane_all_files(root, task, all)
  local recursive = lane_setting(task, all, "recursive", false) == true
  local pattern = lane_setting(task, all, "pattern", "_test")
  local seen = {}
  local files = {}
  for _, dir in ipairs(task.ROOT) do
    local found, find_err = root_files(root, dir, recursive, pattern)
    if not found then return nil, find_err end
    for _, file in ipairs(found) do
      if not seen[file] then
        seen[file] = true
        files[#files + 1] = file
      end
    end
  end
  table.sort(files)
  return files
end

-- 跳过 --filter/--filter-out 的取值与选项本身，只把显式存在的非选项文件或目录判为路径冲突。
local REST_VALUE_OPTIONS = {
  ["--filter"] = true, ["--filter-out"] = true, ["--output"] = true, ["--helper"] = true,
  ["--lua"] = true, ["--lpath"] = true, ["--cpath"] = true, ["--pattern"] = true,
  ["--tag"] = true, ["--tags"] = true, ["--exclude-tag"] = true, ["--exclude-tags"] = true,
  ["--seed"] = true, ["--name"] = true, ["-o"] = true, ["-t"] = true, ["-k"] = true,
}

-- 跳过已知带值选项后，-- 之后剩余的任何非选项位置参数都是显式测试路径/目录（不要求当前磁盘存在）。
local function rest_explicit_path(_root, rest)
  local i = 1
  while i <= #rest do
    local a = rest[i]
    if REST_VALUE_OPTIONS[a] then
      i = i + 2
    elseif a:sub(1, 1) == "-" then
      i = i + 1
    else
      return a
    end
  end
  return nil
end
local DEFAULT_BYTES_PER_MS = 100.0

local function load_weight_baseline()
  local ok, weights = pcall(require, "tools.test_weights")
  if ok and type(weights) == "table" then return weights end
  return nil
end

local function by_weight_desc(a, b)
  if a.weight == b.weight then return a.file < b.file end
  return a.weight > b.weight
end

local function lpt_assign(weighted, bucket_count)
  local buckets = {}
  for i = 1, bucket_count do buckets[i] = { weight = 0, files = {} } end
  for _, item in ipairs(weighted) do
    local lightest = buckets[1]
    for i = 2, #buckets do
      if buckets[i].weight < lightest.weight then lightest = buckets[i] end
    end
    lightest.weight = lightest.weight + item.weight
    lightest.files[#lightest.files + 1] = item.file
  end
  for _, bucket in ipairs(buckets) do table.sort(bucket.files) end
  return buckets
end

local function shard_files(root, files, jobs, cache)
  local weighted = {}
  local cache_files = cache and cache.files or nil
  local baseline = load_weight_baseline()
  for _, file in ipairs(files) do
    local cached = cache_files and cache_files[file]
    local w
    if type(cached) == "table" and type(cached.ms) == "number" and cached.ms > 0 then
      w = cached.ms
    else
      local ref_ms = baseline and baseline[file]
      if type(ref_ms) == "number" and ref_ms > 0 then
        w = ref_ms
      else
        w = (seam.size(root .. "/" .. file) or 0) / DEFAULT_BYTES_PER_MS
      end
    end
    weighted[#weighted + 1] = { file = file, weight = w }
  end
  table.sort(weighted, by_weight_desc)
  return lpt_assign(weighted, math.min(jobs, #weighted))
end

-- 公开纯函数：按缓存耗时 > 历史耗时基线 > 字节数估算的优先级计算权重并做 LPT 分桶。
M.shard_files = shard_files

-- 公开纯函数：跨机确定性全局 LPT 分桶，固定返回 n 个桶（允许空桶）；
-- 只用历史基线与字节数权重、不用本机缓存，输入先按字典序归一，同权重按路径字典序打破平局。
function M.plan_global_shards(root, files, n)
  local seen = {}
  local sorted = {}
  for _, file in ipairs(files) do
    if not seen[file] then
      seen[file] = true
      sorted[#sorted + 1] = file
    end
  end
  table.sort(sorted)
  local baseline = load_weight_baseline()
  local weighted = {}
  for _, file in ipairs(sorted) do
    local ref_ms = baseline and baseline[file]
    local w = (type(ref_ms) == "number" and ref_ms > 0)
      and ref_ms or ((seam.size(root .. "/" .. file) or 0) / DEFAULT_BYTES_PER_MS)
    weighted[#weighted + 1] = { file = file, weight = w }
  end
  table.sort(weighted, by_weight_desc)
  return lpt_assign(weighted, n)
end

local SHARD_POLL_INTERVAL_MS = 200
local SUMMARY = "(%d+) successe?s? / (%d+) failures? / (%d+) errors? / (%d+) pending : ([%d%.]+) second"

local function summary_of(text)
  local found
  for successes, failures, errors, pending in text:gmatch(SUMMARY) do
    found = {
      successes = tonumber(successes),
      failures = tonumber(failures),
      errors = tonumber(errors),
      pending = tonumber(pending),
    }
  end
  return found
end

local function print_block(header, output)
  if header ~= "" then io.stdout:write(header .. "\n") end
  if output == nil or output == "" then return end
  io.stdout:write(output)
  if output:sub(-1) ~= "\n" then io.stdout:write("\n") end
end

local function is_clean_pass(code, output)
  if code ~= 0 then return false end
  local sum = summary_of(output or "")
  return sum ~= nil and sum.failures == 0 and sum.errors == 0
end

-- Fail-Closed 判定：真正执行过测试之后 0 successes 一律判失败（--filter 写错、车道里没有可跑用例都算），
-- 只有 --shard 分到的桶本身为空（没有任何文件可跑）才优雅退 0。
local ZERO_CASES_NOTE = "test: 这次一条用例都没有跑到（--filter 是否写错？），0 成功不等于通过\n"

local function no_cases_ran(sum)
  return type(sum) == "table" and (sum.successes or 0) == 0
end

local function run_shards(root, tmp_dir, plans, compact, shard_timeout)
  local timeout = shard_timeout or M.DEFAULT_SHARD_TIMEOUT
  local specs = {}
  for i, plan in ipairs(plans) do
    specs[i] = { argv = plan.argv, cwd = root, tmp_dir = tmp_dir, env = plan.env }
  end
  local handles = seam.spawn_bg_batch(specs)
  local items = {}
  for i, plan in ipairs(plans) do
    items[i] = {
      index = i,
      count = #plan.files,
      files = plan.files,
      report_path = plan.report_path,
      handle = handles[i],
    }
  end

  local total_count = #items
  local finished = 0
  local started = seam.wall_time()
  while finished < total_count do
    for i = 1, total_count do
      local item = items[i]
      if not item.reported then
        local code = seam.bg_done(item.handle)
        if code ~= nil then
          item.reported = true
          item.code = code
          item.output = seam.bg_output(item.handle)
          finished = finished + 1
          local clean = is_clean_pass(code, item.output)
          local header = string.format("--- 分片 %d/%d（%d 个文件）退出码 %d ---", i, total_count, item.count, code)
          if code ~= 0 then
            header = header .. "\n--- 日志目录 " .. item.handle.dir .. " ---"
          else
            seam.bg_close(item.handle)
          end
          if not compact or not clean then
            print_block(header, item.output)
          end
        end
      end
    end
    if finished >= total_count then break end

    local elapsed = seam.wall_time() - started
    if elapsed > timeout then
      local timed_out = {}
      for i = 1, total_count do
        local item = items[i]
        if not item.reported then timed_out[#timed_out + 1] = item end
      end
      for _, item in ipairs(timed_out) do seam.kill_bg(item.handle) end
      seam.sleep(50)
      for _, item in ipairs(timed_out) do
        item.reported = true
        item.code = nil
        item.output = seam.bg_output(item.handle)
        finished = finished + 1
        print_block(string.format(
          "--- 分片 %d/%d（%d 个文件）超过 %d 秒没有完成，按崩溃计 ---\n--- 日志目录 %s ---\n--- 文件清单: %s ---",
          item.index, total_count, item.count, timeout, item.handle.dir, table.concat(item.files, ", ")), item.output)
      end
      break
    end

    local pending = {}
    for i = 1, total_count do
      local item = items[i]
      if not item.reported then pending[#pending + 1] = item.handle end
    end
    local remain_ms = math.max(1, math.floor((timeout - elapsed) * 1000))
    seam.wait_any_bg(pending, math.min(SHARD_POLL_INTERVAL_MS, remain_ms))
  end
  return items
end

local function new_totals()
  return { successes = 0, failures = 0, errors = 0, pending = 0, crashed = 0 }
end

local function account_shard(totals, code, output)
  local sum = (code ~= nil) and summary_of(output or "") or nil
  if sum then
    totals.successes = totals.successes + sum.successes
    totals.failures = totals.failures + sum.failures
    totals.errors = totals.errors + sum.errors
    totals.pending = totals.pending + sum.pending
  else
    totals.crashed = totals.crashed + 1
    totals.errors = totals.errors + 1
  end
  return code ~= 0
end

local function print_crashed_note(totals)
  if totals.crashed > 0 then
    io.stdout:write(string.format("test: %d 个分片没有输出汇总行（没跑完或超时），已计入 errors\n", totals.crashed))
  end
end

local function fast_runner_supports_rest(root, rest)
  local i = 1
  while i <= #rest do
    local a = rest[i]
    if a == "--filter" or a == "--filter-out" then
      if rest[i + 1] == nil then return false end
      i = i + 2
    elseif a:sub(1, 9) == "--filter=" or a:sub(1, 13) == "--filter-out=" or a == "--profile" or a == "--compact" then
      i = i + 1
    elseif a:sub(1, 1) == "-" then
      return false
    elseif seam.exists(root .. "/" .. a) or seam.exists(a) then
      i = i + 1
    else
      return false
    end
  end
  return true
end

local function load_report_entries(path)
  if not path or not seam.exists(path) then return nil end
  local ok, data = pcall(dofile, path)
  seam.remove(path)
  if ok and type(data) == "table" then return data end
  return nil
end

local function run_fast_engine(root, opts, _cfg, task, all, child_env, only_files)
  local lua_exe = current_lua_exe()
  local runner = root .. "/tools/fast_runner.lua"
  if not seam.exists(runner) then
    io.stderr:write("test: 找不到轻量执行器 " .. runner .. "\n")
    return exit_code.FAILURE
  end

  local tmp_dir = root .. "/tmp"
  local started = seam.wall_time()
  local run_started_sec = os.time()
  local has_rest = #opts.rest > 0
  local has_filter = false
  local explicit_target = false
  local ri = 1
  while ri <= #opts.rest do
    local a = opts.rest[ri]
    if a == "--filter" or a == "--filter-out" then
      if a == "--filter" then has_filter = true end
      ri = ri + 2
    elseif a:sub(1, 9) == "--filter=" then
      has_filter = true
      ri = ri + 1
    elseif a:sub(1, 13) == "--filter-out=" or a:sub(1, 1) == "-" then
      ri = ri + 1
    else
      if seam.exists(root .. "/" .. a) or seam.exists(a) then
        explicit_target = true
      end
      ri = ri + 1
    end
  end
  local jobs = opts.jobs or (has_filter and 1 or detect_auto_jobs())
  local is_full_scope = (opts.scope == nil or opts.scope == "full")
  local use_cache = is_full_scope and (not opts.no_cache) and (not has_rest) and (not opts.shard)

  if explicit_target then
    local argv = { lua_exe, runner, "--run=" .. opts.lane }
    if opts.compact then argv[#argv + 1] = "--compact" end
    for _, r in ipairs(opts.rest) do argv[#argv + 1] = r end
    local code, output = seam.capture({ argv = argv, cwd = root, tmp_dir = tmp_dir, env = child_env() })
    local sum = summary_of(output or "")
    local failed = code ~= 0 or not sum or sum.failures > 0 or sum.errors > 0
    local zero_cases = not failed and no_cases_ran(sum)
    if zero_cases then
      failed = true
      io.stdout:write(ZERO_CASES_NOTE)
    end
    if failed or not opts.compact then
      print_block("", output)
    else
      io.stdout:write(string.format("%d successes / %d failures / %d errors / %d pending : %.2f seconds\n",
        sum.successes, sum.failures, sum.errors, sum.pending, seam.wall_time() - started))
    end
    return failed and exit_code.FAILURE or exit_code.OK
  end

  local cache = test_cache.load(root)
  local stat_memo, dir_memo = {}, {}
  local totals = new_totals()
  local cached_files_count = 0
  local ran_files_count
  local all_reports = {}
  local failed = false

  local function account(code, output)
    if account_shard(totals, code, output) then failed = true end
  end

  local recursive = lane_setting(task, all, "recursive", false) == true
  local pattern = lane_setting(task, all, "pattern", "_test")
  local report_seq = 0
  local report_base = string.format("%s/fast-reports-%d-%d", tmp_dir, os.time(), math.floor(started * 1000 + 0.5))
  local need_report_dir = false

  local function next_report_path()
    if not need_report_dir then
      seam.ensure_dir(report_base)
      need_report_dir = true
    end
    report_seq = report_seq + 1
    return string.format("%s/shard-%d.lua", report_base, report_seq)
  end

  local all_files = {}
  if only_files then
    for _, file in ipairs(only_files) do all_files[#all_files + 1] = file end
  else
    for _, dir in ipairs(task.ROOT) do
      local found, find_err = root_files(root, dir, recursive, pattern)
      if not found then
        io.stderr:write("test: " .. find_err .. "\n")
        return exit_code.FAILURE
      end
      for _, file in ipairs(found) do all_files[#all_files + 1] = file end
    end
  end

  local to_run = {}
  for _, file in ipairs(all_files) do
    local hit = use_cache and test_cache.check_hit(root, cache, file, stat_memo, dir_memo) or nil
    if hit then
      cached_files_count = cached_files_count + 1
      totals.successes = totals.successes + (hit.successes or 0)
      totals.pending = totals.pending + (hit.pending or 0)
    else
      to_run[#to_run + 1] = file
    end
  end

  ran_files_count = #to_run

  if #to_run > 0 then
    local seg_jobs = math.min(jobs, #to_run)
    if seg_jobs > 1 and #to_run <= 2 then
      local est_ms = 0
      for _, f in ipairs(to_run) do
        local ce = cache.files[f]
        est_ms = est_ms + ((type(ce) == "table" and type(ce.ms) == "number") and ce.ms or 200)
      end
      if est_ms < 300 then seg_jobs = 1 end
    end

    if seg_jobs <= 1 then
      local rep_path = (is_full_scope and not has_rest and not opts.shard) and next_report_path() or nil
      local argv = { lua_exe, runner, "--run=" .. opts.lane }
      if opts.compact then argv[#argv + 1] = "--compact" end
      if rep_path then argv[#argv + 1] = "--report-out=" .. rep_path end
      for _, a in ipairs(opts.rest) do argv[#argv + 1] = a end
      for _, file in ipairs(to_run) do argv[#argv + 1] = file end
      local code, output = seam.capture({ argv = argv, cwd = root, tmp_dir = tmp_dir, env = child_env() })
      if not opts.compact or not is_clean_pass(code, output) then
        print_block("", output)
      end
      account(code, output)
      local reps = load_report_entries(rep_path)
      if reps then
        for _, r in ipairs(reps) do all_reports[#all_reports + 1] = r end
      end
    else
      local plans = {}
      for idx, bucket in ipairs(shard_files(root, to_run, seg_jobs, cache)) do
        local rep_path = (is_full_scope and not has_rest and not opts.shard) and next_report_path() or nil
        local argv = { lua_exe, runner, "--run=" .. opts.lane }
        if opts.compact then argv[#argv + 1] = "--compact" end
        if rep_path then argv[#argv + 1] = "--report-out=" .. rep_path end
        for _, a in ipairs(opts.rest) do argv[#argv + 1] = a end
        for _, file in ipairs(bucket.files) do argv[#argv + 1] = file end
        plans[#plans + 1] = {
          argv = argv,
          files = bucket.files,
          report_path = rep_path,
          env = child_env(tostring(idx)),
        }
      end
      if not opts.compact then
        io.stdout:write(string.format("--- 并行段 %s：%d 个待跑文件分 %d 片（缓存命中 %d 个文件）---\n",
          table.concat(task.ROOT, ", "), #to_run, #plans, cached_files_count))
      end
      for _, item in ipairs(run_shards(root, tmp_dir, plans, opts.compact, opts.shard_timeout)) do
        account(item.code, item.output)
        local reps = load_report_entries(item.report_path)
        if reps then
          for _, r in ipairs(reps) do all_reports[#all_reports + 1] = r end
        end
      end
    end
  end

  if need_report_dir then
    seam.remove(report_base)
  end

  if #all_reports > 0 and is_full_scope and not has_rest and not opts.shard then
    test_cache.update_from_report(root, cache, all_reports, run_started_sec)
    test_cache.save(root, cache)
  end

  print_crashed_note(totals)
  local zero_cases = not failed and no_cases_ran(totals)
  if zero_cases then
    failed = true
    io.stdout:write(ZERO_CASES_NOTE)
  end
  local cache_note = ""
  if cached_files_count > 0 then
    cache_note = string.format(" (ran %d files, cached %d files)", ran_files_count, cached_files_count)
  end
  io.stdout:write(string.format("%d successes / %d failures / %d errors / %d pending : %.2f seconds%s\n",
    totals.successes, totals.failures, totals.errors, totals.pending, seam.wall_time() - started, cache_note))
  if failed or totals.failures + totals.errors > 0 then return exit_code.FAILURE end
  return exit_code.OK
end

-- 跨机 --shard 的 busted 执行路径：只把选中的第 k 桶文件交给 busted，桶内再按 --jobs 并行。
local function run_busted_global_shard(root, opts, bucket_files, jobs, base_argv, child_env)
  local tmp_dir = root .. "/tmp"
  local started = seam.wall_time()
  local seg_jobs = math.min(jobs, #bucket_files)
  local plans = {}
  local function make_argv(files)
    local argv = {}
    for _, a in ipairs(base_argv) do argv[#argv + 1] = a end
    for _, f in ipairs(files) do argv[#argv + 1] = f end
    return argv
  end
  local totals = new_totals()
  local failed = false
  if seg_jobs <= 1 then
    local code, output = seam.capture({ argv = make_argv(bucket_files), cwd = root, tmp_dir = tmp_dir, env = child_env("1") })
    if not opts.compact or not is_clean_pass(code, output) then
      print_block("", output)
    end
    if account_shard(totals, code, output) then failed = true end
  else
    local cache = test_cache.load(root)
    for idx, bucket in ipairs(shard_files(root, bucket_files, seg_jobs, cache)) do
      plans[#plans + 1] = {
        argv = make_argv(bucket.files),
        files = bucket.files,
        env = child_env(tostring(idx)),
      }
    end
    for _, item in ipairs(run_shards(root, tmp_dir, plans, opts.compact, opts.shard_timeout)) do
      if account_shard(totals, item.code, item.output) then failed = true end
    end
  end
  print_crashed_note(totals)
  if not failed and no_cases_ran(totals) then
    failed = true
    io.stdout:write(ZERO_CASES_NOTE)
  end
  io.stdout:write(string.format("%d successes / %d failures / %d errors / %d pending : %.2f seconds\n",
    totals.successes, totals.failures, totals.errors, totals.pending, seam.wall_time() - started))
  if failed or totals.failures + totals.errors > 0 then return exit_code.FAILURE end
  return exit_code.OK
end

function M.main(args, env)
  local opts, err = parse(args or {})
  if not opts then
    io.stderr:write("test: " .. err .. "\n\n" .. M.usage())
    return 2
  end
  if opts.help then
    io.stdout:write(M.usage())
    return 0
  end

  local root = repo_root(env)
  if opts.shard or opts.scope ~= "full" then
    local bad = rest_explicit_path(root, opts.rest)
    if bad then
      local flag = opts.shard and "--shard" or "--scope"
      io.stderr:write("test: " .. flag .. " 不能与 -- 之后显式指定的测试文件或目录参数混用（冲突参数: " .. bad .. "）\n")
      return exit_code.USAGE
    end
  end
  local cfg, cfg_err = load_config(root)
  if not cfg then
    io.stderr:write("test: " .. cfg_err .. "\n")
    return exit_code.FAILURE
  end
  local task = cfg[opts.lane] or cfg.default
  local all = cfg._all or {}
  if type(task) ~= "table" or type(task.ROOT) ~= "table" or #task.ROOT == 0 then
    io.stderr:write("test: .busted 的车道 " .. opts.lane .. " 没有 ROOT，无法运行\n")
    return exit_code.FAILURE
  end

  local stale = stale_serial_roots(cfg)
  if #stale > 0 then
    io.stderr:write("test: SERIAL_ROOTS 里有 .busted 已经不用的 ROOT（改车道时漏了同步）："
      .. table.concat(stale, ", ") .. "\n")
    return exit_code.FAILURE
  end

  -- 子进程身份：夹具要一个「同一次跑批里每个分片都不同」的标记。时钟给不了这个保证
  -- （MSVC 的 clock() 只有毫秒粒度，并起的进程会撞在同一毫秒），所以由跑批的人显式发号。
  local run_token = string.format("%d-%d", os.time(), math.floor(os.clock() * 1000 + 0.5))
  local function child_env(shard)
    return { SE_TEST_PROCESS = shard and (run_token .. "-" .. shard) or run_token }
  end

  local use_fast = (opts.engine == "fast")
    or (opts.engine == "auto" and fast_runner_supports_rest(root, opts.rest))
  local only_files = nil
  if opts.shard or opts.scope ~= "full" then
    local files, find_err = lane_all_files(root, task, all)
    if not files then
      io.stderr:write("test: " .. tostring(find_err) .. "\n")
      return exit_code.FAILURE
    end
    if opts.scope ~= "full" then
      local filtered, filter_err = ci_scope.filter_files(files, opts.scope, { root = root })
      if not filtered then
        io.stderr:write("test: --scope 过滤失败: " .. tostring(filter_err) .. "\n")
        return exit_code.FAILURE
      end
      if #filtered == 0 then
        io.stderr:write("test: --scope " .. opts.scope .. " 在车道 " .. opts.lane
          .. " 过滤后命中 0 个测试文件，Fail-Closed 拒绝以 0 successes 退出 0\n")
        return exit_code.FAILURE
      end
      files = filtered
    end
    if opts.shard then
      local buckets = M.plan_global_shards(root, files, opts.shard.n)
      local bucket = buckets[opts.shard.k]
      only_files = (bucket and bucket.files) or {}
    else
      only_files = files
    end
    if #only_files == 0 then
      io.stdout:write("0 successes / 0 failures / 0 errors / 0 pending : 0.00 seconds\n")
      return exit_code.OK
    end
  end
  if use_fast then
    return run_fast_engine(root, opts, cfg, task, all, child_env, only_files)
  end

  local busted = seam.which("busted")
  if not busted then
    io.stderr:write("test: 找不到 busted。按固定版本用 luarocks 安装（luarocks --local install busted），"
      .. "并确认 %APPDATA%\\luarocks\\bin 在 PATH 中\n")
    return exit_code.UNAVAILABLE
  end

  local jobs = opts.jobs or M.DEFAULT_JOBS
  local base_argv = { busted, "--run=" .. opts.lane }
  for _, a in ipairs(opts.rest) do base_argv[#base_argv + 1] = a end

  if opts.shard or opts.scope ~= "full" then
    return run_busted_global_shard(root, opts, only_files, jobs, base_argv, child_env)
  end

  if jobs <= 1 then
    -- 非 compact 也捕获输出：直连终端时父进程读不到汇总行，0 用例的假绿无从判定。
    local started = seam.wall_time()
    local code, output = seam.capture({ argv = base_argv, cwd = root, tmp_dir = root .. "/tmp", env = child_env() })
    local sum = summary_of(output or "")
    local failed = code ~= 0 or not sum or sum.failures > 0 or sum.errors > 0
    local zero_cases = not failed and no_cases_ran(sum)
    if failed or zero_cases or not opts.compact then
      print_block("", output)
    end
    if failed then
      if not sum then
        io.stdout:write("test: 没有输出汇总行（没跑完或超时），已计入 errors\n")
        io.stdout:write(string.format("0 successes / 0 failures / 1 errors / 0 pending : %.2f seconds\n", seam.wall_time() - started))
      end
      return exit_code.FAILURE
    end
    if zero_cases then
      io.stdout:write(ZERO_CASES_NOTE)
      return exit_code.FAILURE
    end
    io.stdout:write(string.format("%d successes / %d failures / %d errors / %d pending : %.2f seconds\n",
      sum.successes, sum.failures, sum.errors, sum.pending, seam.wall_time() - started))
    return exit_code.OK
  end

  -- 只拦「确实是路径」的参数：busted 还有空格取值的写法（如 `--filter pat`），值不以 - 开头，
  -- 按「不以 - 开头就是 ROOT」判会把人引到错误的改法上。
  for _, a in ipairs(opts.rest) do
    if seam.is_dir(root .. "/" .. a) or seam.is_dir(a) then
      io.stderr:write("test: -- 之后的 " .. a .. " 是 busted 的 ROOT 参数，与 --jobs 分片冲突；"
        .. "去掉 --jobs，或去掉这个参数\n")
      return 2
    end
  end

  local tmp_dir = root .. "/tmp"
  local started = seam.wall_time()
  local totals = new_totals()
  local failed = false

  local function account(code, output)
    if account_shard(totals, code, output) then failed = true end
  end

  for _, segment in ipairs(segments_of(task)) do
    local dirs = table.concat(segment.roots, ", ")
    if segment.blocked then
      if not opts.compact then
        io.stdout:write(string.format("--- 串行段 %s（%s）---\n", dirs, segment.blocked))
      end
      local argv = { busted, "--run=" .. opts.lane }
      for _, a in ipairs(opts.rest) do argv[#argv + 1] = a end
      for _, dir in ipairs(segment.roots) do argv[#argv + 1] = dir end
      local code, output = seam.capture({ argv = argv, cwd = root, tmp_dir = tmp_dir, env = child_env() })
      if not opts.compact then
        print_block("", output)
      elseif not is_clean_pass(code, output) then
        print_block(string.format("--- 串行段 %s（%s）退出码 %s ---", dirs, segment.blocked, tostring(code)), output)
      end
      account(code, output)
    else
      local files = {}
      local recursive = lane_setting(task, all, "recursive", false) == true
      local pattern = lane_setting(task, all, "pattern", "_spec")
      for _, dir in ipairs(segment.roots) do
        local found, find_err = root_files(root, dir, recursive, pattern)
        if not found then
          io.stderr:write("test: " .. find_err .. "\n")
          return exit_code.FAILURE
        end
        for _, file in ipairs(found) do files[#files + 1] = file end
      end
      if #files == 0 then
        io.stderr:write("test: 并行段 " .. dirs .. " 没有找到任何测试文件\n")
        return exit_code.FAILURE
      end
      local plans = {}
      local cache = test_cache.load(root)
      for _, bucket in ipairs(shard_files(root, files, jobs, cache)) do
        local argv = { busted, "--run=" .. opts.lane }
        for _, a in ipairs(opts.rest) do argv[#argv + 1] = a end
        for _, file in ipairs(bucket.files) do argv[#argv + 1] = file end
        plans[#plans + 1] = { argv = argv, files = bucket.files, env = child_env(tostring(#plans + 1)) }
      end
      if not opts.compact then
        io.stdout:write(string.format("--- 并行段 %s：%d 个文件分 %d 片 ---\n", dirs, #files, #plans))
      end
      for _, item in ipairs(run_shards(root, tmp_dir, plans, opts.compact, opts.shard_timeout)) do
        account(item.code, item.output)
      end
    end
  end

  print_crashed_note(totals)
  if not failed and no_cases_ran(totals) then
    failed = true
    io.stdout:write(ZERO_CASES_NOTE)
  end
  io.stdout:write(string.format("%d successes / %d failures / %d errors / %d pending : %.2f seconds\n",
    totals.successes, totals.failures, totals.errors, totals.pending, seam.wall_time() - started))
  if failed or totals.failures + totals.errors > 0 then return exit_code.FAILURE end
  return exit_code.OK
end

return M
