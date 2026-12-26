local M = {}

local SCHEMA_RUN = "se-snake100.perf-run/v1"
local SCHEMA_COMPARE = "se-snake100.perf-compare/v1"
local MIN_PAIRS = 5
local INTERVAL_FIELDS = {
  "n", "mean_ms", "p50_ms", "p95_ms", "p99_ms", "max_ms", "long_count", "long_ratio",
}
local COMPARE_SPECS = {
  { key = "p95_ms", floor = 0.5 },
  { key = "p99_ms", floor = 0.5 },
  { key = "long_ratio", floor = 0.01 },
}
local SIDES = { "server", "client" }
local RUNTIME_CONFIG_FIELDS = {
  "viewport", "gm_enabled", "tick_rate", "snapshot_hz", "npc_target",
}

local function is_finite_number(value)
  return type(value) == "number" and value == value
    and value ~= math.huge and value ~= -math.huge
end

local function deep_equal(a, b)
  if type(a) ~= type(b) then
    return false
  end
  if type(a) ~= "table" then
    return a == b
  end
  for k, v in pairs(a) do
    if not deep_equal(v, b[k]) then
      return false
    end
  end
  for k in pairs(b) do
    if a[k] == nil then
      return false
    end
  end
  return true
end

local function percentile(sorted, q)
  return sorted[math.ceil(q * #sorted)]
end

local function median(values)
  local sorted = {}
  for i = 1, #values do
    sorted[i] = values[i]
  end
  table.sort(sorted)
  local n = #sorted
  if n == 0 then
    return nil
  end
  if n % 2 == 1 then
    return sorted[(n + 1) // 2]
  end
  return (sorted[n // 2] + sorted[n // 2 + 1]) / 2
end

local function value_range(values)
  local lo, hi = math.huge, -math.huge
  for i = 1, #values do
    if values[i] < lo then lo = values[i] end
    if values[i] > hi then hi = values[i] end
  end
  return { min = lo, max = hi, span = hi - lo }
end

function M.summarize(samples, long_frame_ms)
  if type(samples) ~= "table" or #samples == 0 then
    return nil, "samples 必须是非空数值数组"
  end
  if not is_finite_number(long_frame_ms) or long_frame_ms <= 0 then
    return nil, "long_frame_ms 必须是有限正数"
  end
  local n = #samples
  local sorted = {}
  local sum = 0
  for i = 1, n do
    local v = samples[i]
    if not is_finite_number(v) or v <= 0 then
      return nil, "samples 元素必须是有限正数"
    end
    sorted[i] = v
    sum = sum + v
  end
  for k in pairs(samples) do
    if type(k) ~= "number" or k < 1 or k > n or k % 1 ~= 0 then
      return nil, "samples 必须是连续数值数组"
    end
  end
  table.sort(sorted)
  local long_count = 0
  for i = 1, n do
    if sorted[i] > long_frame_ms then
      long_count = long_count + 1
    end
  end
  return {
    n = n,
    mean_ms = sum / n,
    p50_ms = percentile(sorted, 0.5),
    p95_ms = percentile(sorted, 0.95),
    p99_ms = percentile(sorted, 0.99),
    max_ms = sorted[n],
    long_count = long_count,
    long_ratio = long_count / n,
  }
end

local function validate_side(side, label, side_name, reasons)
  local ok = true
  local function fail(msg)
    ok = false
    reasons[#reasons + 1] = label .. " " .. msg
  end
  if type(side) ~= "table" or type(side.interval) ~= "table" then
    fail(side_name .. " 缺少有效 interval 样本")
    return false
  end
  if side.metric ~= "callback_interval_ms" then
    fail(side_name .. " metric 不是 callback_interval_ms")
  end
  if side.invalid_count ~= nil and side.invalid_count ~= 0 then
    fail(side_name .. " 存在无效采样")
  end
  if side.overflow == true then
    fail(side_name .. " 样本容量溢出")
  end
  if side.probe_error ~= nil then
    fail(side_name .. " 探针报告错误")
  end
  if side.disconnected ~= nil and side.disconnected ~= true then
    fail(side_name .. " 探针未确认断开")
  end
  local interval = side.interval
  for _, field in ipairs(INTERVAL_FIELDS) do
    if not is_finite_number(interval[field]) then
      fail(side_name .. " interval." .. field .. " 非有限数值")
    end
  end
  if is_finite_number(interval.n) and interval.n <= 0 then
    fail(side_name .. " interval.n 必须为正数")
  end
  if side.samples ~= nil then
    if type(side.samples) ~= "table" or not is_finite_number(interval.n) or #side.samples ~= interval.n then
      fail(side_name .. " samples 数量与 interval.n 不一致")
    end
  end
  return ok
end

local function validate_report(report, label, seen_sessions, reasons)
  local ok = true
  local function fail(msg)
    ok = false
    reasons[#reasons + 1] = label .. " " .. msg
  end
  if type(report) ~= "table" then
    fail("报告不是 table")
    return false
  end
  if report.schema ~= SCHEMA_RUN then
    fail("schema 不匹配")
  end
  if report.status ~= "valid" then
    fail("status 不是 valid")
  end
  if type(report.play_session) ~= "string" or report.play_session == "" then
    fail("缺少有效 play_session")
  elseif seen_sessions[report.play_session] then
    fail("重复 play_session: " .. report.play_session)
  else
    seen_sessions[report.play_session] = true
  end
  if report.build == nil then
    fail("缺少 build")
  end
  if report.env == nil then
    fail("缺少 env")
  end
  if report.scenario == nil then
    fail("缺少 scenario")
  end
  if type(report.plan) ~= "table" then
    fail("缺少有效 plan")
  end
  if type(report.runtime) ~= "table" then
    fail("缺少有效 runtime")
  end
  local server_ok = validate_side(report.server, label, "server", reasons)
  local client_ok = validate_side(report.client, label, "client", reasons)
  return ok and server_ok and client_ok
end

local function list_length(list)
  if type(list) ~= "table" then
    return 0
  end
  return #list
end

local function plan_config(plan)
  if type(plan) ~= "table" then return plan end
  local config = {}
  for key, value in pairs(plan) do
    if key ~= "tag" then config[key] = value end
  end
  return config
end

local function runtime_config(runtime)
  if type(runtime) ~= "table" then return runtime end
  if type(runtime.compatibility) == "table" then return runtime.compatibility end
  local config = {}
  for _, key in ipairs(RUNTIME_CONFIG_FIELDS) do
    config[key] = runtime[key]
  end
  return config
end

-- visible_max 是客户端裁剪后的动态观测峰值，不属于可复现的负载配置。
local function scenario_config(scenario)
  if type(scenario) ~= "table" then return scenario end
  local config = {}
  for key, value in pairs(scenario) do
    if key == "npcs" and type(value) == "table" then
      local npcs = {}
      for npc_key, npc_value in pairs(value) do
        if npc_key ~= "visible_max" then
          npcs[npc_key] = npc_value
        end
      end
      config[key] = npcs
    else
      config[key] = value
    end
  end
  return config
end

local function compute_metrics(baseline, candidate, pair_count)
  local metrics = {}
  for _, side in ipairs(SIDES) do
    metrics[side] = {}
    for _, spec in ipairs(COMPARE_SPECS) do
      local base_vals, cand_vals, diffs = {}, {}, {}
      for i = 1, pair_count do
        local b = baseline[i][side].interval[spec.key]
        local c = candidate[i][side].interval[spec.key]
        base_vals[i] = b
        cand_vals[i] = c
        diffs[i] = c - b
      end
      local base_range = value_range(base_vals)
      local cand_range = value_range(cand_vals)
      metrics[side][spec.key] = {
        baseline = {
          median = median(base_vals),
          min = base_range.min,
          max = base_range.max,
          range = base_range.span,
        },
        candidate = {
          median = median(cand_vals),
          min = cand_range.min,
          max = cand_range.max,
          range = cand_range.span,
        },
        diffs = diffs,
        delta = median(cand_vals) - median(base_vals),
        noise_floor = math.max(base_range.span, cand_range.span, spec.floor),
      }
    end
  end
  return metrics
end

local function run_compare(baseline_reports, candidate_reports, out)
  local reasons = out.reasons
  local compatible = true
  local nb, nc = list_length(baseline_reports), list_length(candidate_reports)
  if type(baseline_reports) ~= "table" or type(candidate_reports) ~= "table" then
    reasons[#reasons + 1] = "baseline_reports 与 candidate_reports 必须是数组"
    return out
  end
  if nb == 0 or nc == 0 then
    reasons[#reasons + 1] = "baseline_reports 与 candidate_reports 均不能为空"
    return out
  end

  local seen_sessions = {}
  local structurally_ok = true
  for i = 1, nb do
    if not validate_report(baseline_reports[i], "baseline[" .. i .. "]", seen_sessions, reasons) then
      structurally_ok = false
    end
  end
  for i = 1, nc do
    if not validate_report(candidate_reports[i], "candidate[" .. i .. "]", seen_sessions, reasons) then
      structurally_ok = false
    end
  end

  local ref = nil
  if nb > 0 and type(baseline_reports[1]) == "table" then
    ref = baseline_reports[1]
  elseif nc > 0 and type(candidate_reports[1]) == "table" then
    ref = candidate_reports[1]
  end
  if structurally_ok and ref ~= nil then
    for i = 1, nb do
      local r = baseline_reports[i]
      for _, field in ipairs({ "env", "scenario" }) do
        local left = field == "scenario" and scenario_config(r[field]) or r[field]
        local right = field == "scenario" and scenario_config(ref[field]) or ref[field]
        if not deep_equal(left, right) then
          compatible = false
          reasons[#reasons + 1] = "baseline[" .. i .. "] " .. field .. " 与基准配置不一致"
        end
      end
      if not deep_equal(plan_config(r.plan), plan_config(ref.plan)) then
        compatible = false
        reasons[#reasons + 1] = "baseline[" .. i .. "] plan 与基准配置不一致"
      end
      if not deep_equal(runtime_config(r.runtime), runtime_config(ref.runtime)) then
        compatible = false
        reasons[#reasons + 1] = "baseline[" .. i .. "] runtime 与基准配置不一致"
      end
    end
    for i = 1, nc do
      local r = candidate_reports[i]
      for _, field in ipairs({ "env", "scenario" }) do
        local left = field == "scenario" and scenario_config(r[field]) or r[field]
        local right = field == "scenario" and scenario_config(ref[field]) or ref[field]
        if not deep_equal(left, right) then
          compatible = false
          reasons[#reasons + 1] = "candidate[" .. i .. "] " .. field .. " 与基准配置不一致"
        end
      end
      if not deep_equal(plan_config(r.plan), plan_config(ref.plan)) then
        compatible = false
        reasons[#reasons + 1] = "candidate[" .. i .. "] plan 与基准配置不一致"
      end
      if not deep_equal(runtime_config(r.runtime), runtime_config(ref.runtime)) then
        compatible = false
        reasons[#reasons + 1] = "candidate[" .. i .. "] runtime 与基准配置不一致"
      end
    end
  else
    compatible = false
  end

  out.compatibility = { ok = compatible }
  if not compatible then
    return out
  end

  local pair_count = math.min(nb, nc)
  out.metrics = compute_metrics(baseline_reports, candidate_reports, pair_count)
  if pair_count < MIN_PAIRS then
    reasons[#reasons + 1] = string.format("有效配对数 %d 少于最小要求 %d 对", pair_count, MIN_PAIRS)
    return out
  end
  if nb ~= nc then
    reasons[#reasons + 1] = string.format("两侧报告数不等（%d 与 %d），不能形成完整配对", nb, nc)
    return out
  end

  local has_faster, has_slower = false, false
  for _, side in ipairs(SIDES) do
    for _, spec in ipairs(COMPARE_SPECS) do
      local entry = out.metrics[side][spec.key]
      if entry.delta < -entry.noise_floor then
        has_faster = true
      elseif entry.delta > entry.noise_floor then
        has_slower = true
      end
    end
  end

  if not has_faster and not has_slower then
    out.verdict = "no_measurable_difference"
    reasons[#reasons + 1] = "全部指标的中位数差值均处于噪声范围内"
  elseif has_faster and not has_slower then
    out.verdict = "faster"
    reasons[#reasons + 1] = "显著中位数差值同向：candidate 回调间隔与长帧占比降低"
  elseif has_slower and not has_faster then
    out.verdict = "slower"
    reasons[#reasons + 1] = "显著中位数差值同向：candidate 回调间隔或长帧占比升高"
  else
    reasons[#reasons + 1] = "显著差值方向冲突，无法给出单一性能结论"
  end
  return out
end

function M.compare(baseline_reports, candidate_reports)
  local out = {
    schema = SCHEMA_COMPARE,
    inputs = {
      baseline = list_length(baseline_reports),
      candidate = list_length(candidate_reports),
    },
    pairing = "input_order",
    compatibility = { ok = false },
    metrics = {},
    verdict = "inconclusive",
    reasons = {},
  }
  local ok, err = pcall(run_compare, baseline_reports, candidate_reports, out)
  if not ok then
    out.verdict = "inconclusive"
    out.compatibility = { ok = false }
    out.reasons[#out.reasons + 1] = "报告校验或统计异常: " .. tostring(err)
  end
  return out
end

return M
