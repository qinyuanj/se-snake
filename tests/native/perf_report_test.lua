local perf_report = require("tools.perf_report")

local function make_interval(p95_ms, long_ratio)
  local lr = long_ratio or 0.1
  return {
    n = 100,
    mean_ms = p95_ms - 5,
    p50_ms = p95_ms - 8,
    p95_ms = p95_ms,
    p99_ms = p95_ms + 5,
    max_ms = p95_ms + 20,
    long_count = math.floor(lr * 100 + 0.5),
    long_ratio = lr,
  }
end

local function make_report(play_session, opts)
  opts = opts or {}
  local server_p95 = opts.server_p95 or 20
  local client_p95 = opts.client_p95 or 16
  local server_lr = opts.server_lr or 0.1
  local client_lr = opts.client_lr or 0.08
  return {
    schema = "se-snake100.perf-run/v1",
    build = opts.build or { commit = "base-commit" },
    env = opts.env or { channel = "se-cn", machine = "bench-1" },
    scenario = opts.scenario or { name = "arena-100", players = 100 },
    plan = opts.plan or { warmup_s = 10, window_s = 30, long_frame_ms = 50 },
    runtime = opts.runtime or {
      viewport = "1280x720",
      gm_enabled = false,
      tick_rate = 30,
      snapshot_hz = 10,
      npc_target = 200,
    },
    play_session = play_session,
    status = opts.status or "valid",
    server = {
      metric = "callback_interval_ms",
      interval = make_interval(server_p95, server_lr),
      work = { tick_ms = 3 },
    },
    client = {
      metric = "callback_interval_ms",
      interval = make_interval(client_p95, client_lr),
      work = { frame_ms = 4 },
    },
  }
end

local function make_set(prefix, count, opts_fn)
  local out = {}
  for i = 1, count do
    out[i] = make_report(prefix .. "-" .. i, opts_fn and opts_fn(i) or nil)
  end
  return out
end

local function assert_inconclusive(result)
  assert.is_table(result)
  assert.are.equal("se-snake100.perf-compare/v1", result.schema)
  assert.are.equal("input_order", result.pairing)
  assert.are.equal("inconclusive", result.verdict)
  assert.is_table(result.reasons)
  assert.is_true(#result.reasons > 0)
end

describe("tools.perf_report 纯统计与对照", function()
  it("summarize 对 [10,20,30,40] 计算均值与升序 ceil 分位数且不修改入参", function()
    local input = { 40, 10, 30, 20 }
    local s = perf_report.summarize(input, 25)
    assert.is_table(s)
    assert.are.equal(4, s.n)
    assert.are.equal(25, s.mean_ms)
    assert.are.equal(20, s.p50_ms)
    assert.are.equal(40, s.p95_ms)
    assert.are.equal(40, s.p99_ms)
    assert.are.equal(40, s.max_ms)
    assert.are.equal(2, s.long_count)
    assert.are.equal(0.5, s.long_ratio)
    assert.are.same({ 40, 10, 30, 20 }, input)
  end)

  it("summarize 拒绝空数组、非正数、非有限数、非数值与非法阈值", function()
    local bad_samples = {
      {},
      { 10, 0 },
      { -1, 20 },
      { 10, 0 / 0 },
      { math.huge, 10 },
      { 10, -math.huge },
      { 10, "20" },
      nil,
      "not-array",
    }
    for i, samples in ipairs(bad_samples) do
      local s, err = perf_report.summarize(samples, 50)
      assert.is_nil(s, "第 " .. i .. " 组非法输入应被拒绝")
      assert.is_string(err)
    end
    assert.is_nil(perf_report.summarize({ 10, 20 }, 0))
    assert.is_nil(perf_report.summarize({ 10, 20 }, nil))
  end)

  it("A/A 至少 5 对且噪声内波动时输出 no_measurable_difference，并允许 build 不同", function()
    local baseline = make_set("aa-b", 5, function()
      return { build = { commit = "base" }, server_p95 = 20, client_p95 = 16 }
    end)
    local offsets = { 0.3, -0.2, 0.1, -0.1, 0.05 }
    local candidate = make_set("aa-c", 5, function(i)
      return {
        build = { commit = "candidate-build" },
        server_p95 = 20 + offsets[i],
        client_p95 = 16 - offsets[i],
      }
    end)
    local r = perf_report.compare(baseline, candidate)
    assert.are.equal("se-snake100.perf-compare/v1", r.schema)
    assert.are.equal("input_order", r.pairing)
    assert.are.same({ baseline = 5, candidate = 5 }, r.inputs)
    assert.is_true(r.compatibility.ok)
    assert.are.equal("no_measurable_difference", r.verdict)
    assert.is_true(#r.reasons > 0)
    local p95 = r.metrics.server.p95_ms
    assert.are.equal(20, p95.baseline.median)
    assert.are.equal(20, p95.baseline.min)
    assert.are.equal(20, p95.baseline.max)
    assert.are.equal(0, p95.baseline.range)
    assert.are.equal(0.5, p95.noise_floor)
    assert.is_true(math.abs(p95.candidate.median - 20.05) < 1e-9)
    assert.is_true(math.abs(p95.delta - 0.05) < 1e-9)
    assert.are.equal(5, #p95.diffs)
  end)

  it("candidate 双端指标显著降低时判定 faster，且逐对差值按 candidate 减 baseline", function()
    local baseline = make_set("f-b", 5, function(i)
      return { server_p95 = 20 + i * 0.1, client_p95 = 16 + i * 0.1 }
    end)
    local candidate = make_set("f-c", 5, function(i)
      return { server_p95 = 12 + i * 0.1, client_p95 = 10 + i * 0.1, server_lr = 0.04, client_lr = 0.03 }
    end)
    local r = perf_report.compare(baseline, candidate)
    assert.is_true(r.compatibility.ok)
    assert.are.equal("faster", r.verdict)
    assert.is_true(math.abs(r.metrics.server.p95_ms.candidate.median - 12.3) < 1e-9)
    assert.is_true(math.abs(r.metrics.server.p95_ms.baseline.median - 20.3) < 1e-9)
    for i = 1, 5 do
      local diff = r.metrics.server.p95_ms.diffs[i]
      assert.is_true(math.abs(diff - (-8)) < 1e-9, "第 " .. i .. " 对差值应为 -8，实际 " .. tostring(diff))
    end
  end)

  it("candidate 双端指标显著升高时判定 slower", function()
    local baseline = make_set("s-b", 5)
    local candidate = make_set("s-c", 5, function()
      return { server_p95 = 30, client_p95 = 26, server_lr = 0.2, client_lr = 0.18 }
    end)
    local r = perf_report.compare(baseline, candidate)
    assert.is_true(r.compatibility.ok)
    assert.are.equal("slower", r.verdict)
  end)

  it("server 变快而 client 变慢的方向冲突时判定 inconclusive", function()
    local baseline = make_set("m-b", 5)
    local candidate = make_set("m-c", 5, function()
      return { server_p95 = 10, server_lr = 0.03, client_p95 = 26, client_lr = 0.2 }
    end)
    local r = perf_report.compare(baseline, candidate)
    assert.is_true(r.compatibility.ok)
    assert.are.equal("inconclusive", r.verdict)
  end)

  it("配对少于 5 对时即使有显著差异也判定 inconclusive", function()
    local baseline = make_set("few-b", 4)
    local candidate = make_set("few-c", 4, function()
      return { server_p95 = 5, client_p95 = 5, server_lr = 0.01, client_lr = 0.01 }
    end)
    local r = perf_report.compare(baseline, candidate)
    assert_inconclusive(r)
    assert.is_true(r.compatibility.ok)
    assert.is_table(r.metrics.server.p95_ms)
    assert.are.equal(4, #r.metrics.server.p95_ms.diffs)
  end)

  it("两侧报告数不等时保留描述统计但拒绝形成性能结论", function()
    local baseline = make_set("uneven-b", 6)
    local candidate = make_set("uneven-c", 5, function()
      return { server_p95 = 5, client_p95 = 5, server_lr = 0.01, client_lr = 0.01 }
    end)
    local r = perf_report.compare(baseline, candidate)
    assert_inconclusive(r)
    assert.are.equal(5, #r.metrics.server.p95_ms.diffs)
    assert.matches("不能形成完整配对", table.concat(r.reasons, "\n"))
  end)

  it("env/scenario/plan/runtime 任一配置不匹配时返回 inconclusive 与原因", function()
    local mutations = {
      function(rep) rep.env = { channel = "other", machine = "bench-1" } end,
      function(rep) rep.scenario = { name = "other-scene", players = 100 } end,
      function(rep) rep.plan.warmup_s = 20 end,
      function(rep) rep.plan.long_frame_ms = 80 end,
      function(rep) rep.runtime.viewport = "1920x1080" end,
      function(rep) rep.runtime.tick_rate = 60 end,
      function(rep) rep.runtime.gm_enabled = true end,
    }
    for idx, mutate in ipairs(mutations) do
      local baseline = make_set("cfg-b", 5)
      local candidate = make_set("cfg-c", 5)
      mutate(candidate[3])
      local r = perf_report.compare(baseline, candidate)
      assert_inconclusive(r)
      assert.is_false(r.compatibility.ok, "第 " .. idx .. " 个配置变异应判不兼容")
    end
  end)

  it("允许 baseline/candidate 标签与动态运行状态不同，但拒绝探针污染样本", function()
    local baseline = make_set("stable-b", 5, function(i)
      local report = {
        build = { commit = "base" },
        plan = { window_s = 30, long_frame_ms = 1000 / 30, tag = "baseline" },
        runtime = {
          viewport = "1280x720", tick_rate = 30, tick_before = i, tick_after = i + 900,
          initial_status = { editor_state = "idle" },
        },
      }
      return report
    end)
    local candidate = make_set("stable-c", 5, function(i)
      return {
        build = { commit = "candidate" },
        plan = { window_s = 30, long_frame_ms = 1000 / 30, tag = "candidate" },
        runtime = {
          viewport = "1280x720", tick_rate = 30, tick_before = i + 100, tick_after = i + 1000,
          initial_status = { editor_state = "playing" },
        },
      }
    end)
    local compatible = perf_report.compare(baseline, candidate)
    assert.is_true(compatible.compatibility.ok)
    assert.are.equal("no_measurable_difference", compatible.verdict)

    candidate[1].server.invalid_count = 1
    local invalid = perf_report.compare(baseline, candidate)
    assert_inconclusive(invalid)
    assert.is_false(invalid.compatibility.ok)
  end)

  it("同侧或跨侧重复 play_session 均返回 inconclusive", function()
    local baseline = make_set("dup-b", 5)
    baseline[3].play_session = baseline[1].play_session
    assert_inconclusive(perf_report.compare(baseline, make_set("dup-c", 5)))

    local b2 = make_set("same", 5)
    local c2 = make_set("same", 5)
    assert_inconclusive(perf_report.compare(b2, c2))
  end)

  it("schema/status/双端样本损坏或空列表输入均返回结构化 inconclusive 而不抛异常", function()
    local corruptors = {
      function(rep) rep.schema = "se-snake100.perf-run/v0" end,
      function(rep) rep.status = "aborted" end,
      function(rep) rep.server = nil end,
      function(rep) rep.client.interval.p95_ms = nil end,
      function(rep) rep.client.interval.p99_ms = 0 / 0 end,
      function(rep) rep.server.interval.long_ratio = math.huge end,
      function(rep) rep.play_session = nil end,
      function(rep) rep.plan = nil end,
    }
    for idx, corrupt in ipairs(corruptors) do
      local baseline = make_set("bad-b", 5)
      corrupt(baseline[2])
      local r = perf_report.compare(baseline, make_set("bad-c", 5))
      assert_inconclusive(r)
      assert.is_false(r.compatibility.ok, "第 " .. idx .. " 个损坏样本应判不兼容")
    end

    assert_inconclusive(perf_report.compare(nil, nil))
    assert_inconclusive(perf_report.compare("bad", {}))
    assert_inconclusive(perf_report.compare({}, {}))
    assert_inconclusive(perf_report.compare({ false, 1, 2 }, make_set("x", 5)))
  end)

  it("scenario.npcs.visible_max 是动态观测值，不影响配置兼容性", function()
    local baseline = make_set("vis-b", 5, function(i)
      return {
        scenario = {
          humans = { target = 1, actual = 1 },
          npcs = { target = 50, actual = 50, configured_target = 50, visible_max = 10 + i },
          complete = true,
        },
      }
    end)
    local candidate = make_set("vis-c", 5, function(i)
      return {
        scenario = {
          humans = { target = 1, actual = 1 },
          npcs = { target = 50, actual = 50, configured_target = 50, visible_max = 30 + i },
          complete = true,
        },
      }
    end)
    local r = perf_report.compare(baseline, candidate)
    assert.is_true(r.compatibility.ok)
    assert.are.equal("no_measurable_difference", r.verdict)

    candidate[2].scenario.npcs.configured_target = 40
    local incompatible = perf_report.compare(baseline, candidate)
    assert.is_false(incompatible.compatibility.ok)
    assert_inconclusive(incompatible)
  end)
end)
