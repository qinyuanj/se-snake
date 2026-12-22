local luassert = require("luassert")
local fs = require("tests.support.fs_fixture")
local interpreter = require("tests.support.interpreter")
local seam = require("tools.seam")

describe("测试执行器与 luassert 语义契约", function()
  it("测试文件全局 assert 与 require 模块全局 _G.assert 都是同一 luassert 实例", function()
    assert.is_table(luassert)
    assert.are.equal(luassert, assert)
    assert.are.equal(luassert, _G.assert)
    -- 与 require 加载的 support 模块一样，以 _G 作为 _ENV 查找 assert。
    local module_env_assert = assert(load("return assert", "module_env_probe", "t", _G))()
    assert.are.equal(luassert, module_env_assert)
  end)

  it("原生风格 assert 成功时返回首参数，失败时抛 failure 对象", function()
    assert.are.equal(42, assert(42, "应透传"))
    local ok, err = pcall(function() assert(false, "原生断言哨兵") end)
    assert.is_false(ok)
    assert.is_table(err)
    local mt = getmetatable(err)
    assert.is_table(mt)
    assert.are.equal("failure", mt.__type)
    assert.is_truthy(tostring(err):find("原生断言哨兵", 1, true))
  end)

  it("深比较与引用相等区分：同构独立表 only same 可通过", function()
    local first = { b = 3, a = { 1, 2 } }
    local second = { a = { 1, 2 }, b = 3 }
    assert.are.same(first, second)
    assert.are_not.same({ 1, 2 }, { 2, 1 })
    local equal_ok, err = pcall(function() assert.are.equal(first, second) end)
    assert.is_false(equal_ok)
    assert.is_table(err)
  end)

  it("环引用与 __eq 元表不会掩盖 same 比较中的结构差异", function()
    local cycle_a = { v = 1 }
    cycle_a.self = cycle_a
    local cycle_b = { v = 1 }
    cycle_b.self = cycle_b
    assert.are.same(cycle_a, cycle_b)

    local cycle_other = { v = 2 }
    cycle_other.self = cycle_other
    assert.are_not.same(cycle_a, cycle_other)
    assert.is_false(pcall(function() assert.are.same(cycle_a, cycle_other) end))

    local eq_mt = { __eq = function() return true end }
    local meta_a = setmetatable({ v = 1 }, eq_mt)
    local meta_b = setmetatable({ v = 2 }, eq_mt)
    assert.is_true(meta_a == meta_b, "控制条件：__eq 必须让 == 成立")
    assert.are.equal(meta_a, meta_b)
    assert.is_false(pcall(function() assert.are.same(meta_a, meta_b) end))
  end)

  it("失败断言确实抛错，且 has_error 按 luassert 精确匹配而非子串匹配", function()
    local ok, err = pcall(function() assert.are.equal("左值", "右值") end)
    assert.is_false(ok)
    assert.is_table(err)
    local mt = getmetatable(err)
    assert.is_table(mt)
    assert.are.equal("failure", mt.__type)

    assert.has_error(function() error("expected", 0) end, "expected")
    local substring_ok = pcall(function()
      assert.has_error(function() error("expected_suffix", 0) end, "expected")
    end)
    assert.is_false(substring_ok, "错误消息仅子串包含时不应通过 has_error 精确匹配")
  end)

  it("只读快照代理（__metatable=false 且无原始键）的 same 比较不被当成空表", function()
    local function make_proxy(backing)
      return setmetatable({}, {
        __index = backing,
        __len = function() return #backing end,
        __pairs = function()
          local closure_backing = backing
          return function(_, key)
            return next(closure_backing, key)
          end, nil, nil
        end,
        __metatable = false,
      })
    end
    local one_item = make_proxy({ { id = 1, kind = "Food10" } })
    local two_items = make_proxy({ { id = 1, kind = "Food10" }, { id = 2, kind = "Food3" } })
    local one_copy = make_proxy({ { id = 1, kind = "Food10" } })

    assert.is_false(pcall(function() assert.are.same({}, one_item) end))
    assert.is_false(pcall(function() assert.are.same(one_item, two_items) end))
    assert.are.same(one_item, one_copy)
    assert.are.same({}, make_proxy({}))
  end)

  it("fast_runner 子进程为断言失败、运行时错误与钩子错误保留分类和调用栈", function()
    local repo_root = fs.repo_root()
    local sandbox = repo_root .. "/tmp/runner-stack-contract"
    fs.rmrf(sandbox)
    fs.mkdirp(sandbox .. "/tests")
    fs.write_file(sandbox .. "/.busted",
      'return { _all = { pattern = "_test", recursive = false }, fast = { ROOT = { "tests" } } }\n')
    fs.write_file(sandbox .. "/tests/stack_probe_test.lua", table.concat({
      "local function stack_sentinel_deep_assert()",
      '  assert.are.equal("expected-value-sentinel", "actual-value-sentinel")',
      "end",
      "local function stack_sentinel_runtime_error()",
      '  error("runtime-error-sentinel")',
      "end",
      "local function stack_sentinel_before_hook()",
      '  error("before-hook-error-sentinel")',
      "end",
      'describe("runner failures", function()',
      '  it("deep assert case", function()',
      "    stack_sentinel_deep_assert()",
      "  end)",
      '  it("runtime error case", function()',
      "    stack_sentinel_runtime_error()",
      "  end)",
      "end)",
      'describe("runner hook failure", function()',
      "  before_each(stack_sentinel_before_hook)",
      '  it("body sentinel case", function()',
      '    error("body-after-hook-should-not-run")',
      "  end)",
      "end)",
      "",
    }, "\n"))

    local code, out = seam.capture({
      argv = {
        interpreter.path(),
        repo_root .. "/tools/fast_runner.lua",
        "--run=fast",
        "tests/stack_probe_test.lua",
      },
      cwd = sandbox,
      tmp_dir = sandbox,
    })
    fs.rmrf(sandbox)

    assert.are.equal(1, code, out)
    assert.is_truthy(out:find("0 successes / 1 failures / 2 errors / 0 pending", 1, true), out)
    assert.is_nil(out:find("body-after-hook-should-not-run", 1, true), out)

    local failure_start = out:find("Failure -> ", 1, true)
    local error_start = failure_start and out:find("Error -> ", failure_start, true)
    assert.is_not_nil(failure_start, out)
    assert.is_not_nil(error_start, out)
    local failure_report = out:sub(failure_start, error_start - 1)
    assert.is_truthy(failure_report:find("stack traceback:", 1, true), failure_report)
    assert.is_truthy(failure_report:find("stack_sentinel_deep_assert", 1, true), failure_report)
    assert.is_truthy(failure_report:find("stack_probe_test.lua", 1, true), failure_report)
    assert.is_nil(failure_report:find("stack_sentinel_runtime_error", 1, true), failure_report)

    local error_reports = out:sub(error_start)
    local trace_count = 0
    for _ in error_reports:gmatch("stack traceback:") do
      trace_count = trace_count + 1
    end
    assert.are.equal(2, trace_count, error_reports)

    local second_error_start = out:find("Error -> ", error_start + 1, true)
    assert.is_not_nil(second_error_start, error_reports)
    local runtime_error_report = out:sub(error_start, second_error_start - 1)
    local hook_error_report = out:sub(second_error_start)
    for _, sentinel in ipairs({ "runtime-error-sentinel", "stack_sentinel_runtime_error" }) do
      assert.is_truthy(runtime_error_report:find(sentinel, 1, true), sentinel .. "\n" .. runtime_error_report)
    end
    assert.is_truthy(hook_error_report:find("before-hook-error-sentinel", 1, true), hook_error_report)
    assert.is_truthy(hook_error_report:find("stack_probe_test.lua", 1, true), hook_error_report)
    assert.is_not_nil(hook_error_report:match("stack_probe_test%.lua:%d+: in"), hook_error_report)
  end)

  it("fast_runner 子进程与 Busted 一致分离 after_each 计数并给钩子 table 断言失败保留栈", function()
    local repo_root = fs.repo_root()
    local sandbox = repo_root .. "/tmp/runner-hook-count-contract"
    fs.rmrf(sandbox)
    fs.mkdirp(sandbox .. "/tests")
    fs.write_file(sandbox .. "/.busted",
      'return { _all = { pattern = "_test", recursive = false }, fast = { ROOT = { "tests" } } }\n')
    fs.write_file(sandbox .. "/tests/hook_probe_test.lua", table.concat({
      "local function stack_sentinel_body_both()",
      '  assert.are.equal("body-both-expected-sentinel", "body-both-actual-sentinel")',
      "end",
      "local function stack_sentinel_after_both()",
      '  assert.are.equal("after-both-expected-sentinel", "after-both-actual-sentinel")',
      "end",
      "local function stack_sentinel_after_only()",
      '  assert.are.equal("after-only-expected-sentinel", "after-only-actual-sentinel")',
      "end",
      "local function stack_sentinel_setup_table()",
      '  assert.are.equal("setup-table-expected-sentinel", "setup-table-actual-sentinel")',
      "end",
      "local function stack_sentinel_teardown_table()",
      '  assert.are.equal("teardown-table-expected-sentinel", "teardown-table-actual-sentinel")',
      "end",
      'describe("body and after both fail", function()',
      "  after_each(function() stack_sentinel_after_both() end)",
      '  it("body fails first", function() stack_sentinel_body_both() end)',
      "end)",
      'describe("after only fails", function()',
      "  after_each(function() stack_sentinel_after_only() end)",
      '  it("body passes", function() assert.is_true(true) end)',
      "end)",
      'describe("setup and teardown table failure", function()',
      "  setup(function() stack_sentinel_setup_table() end)",
      "  teardown(function() stack_sentinel_teardown_table() end)",
      '  it("skipped body", function() error("setup-body-should-not-run") end)',
      "end)",
      "",
    }, "\n"))

    local code, out = seam.capture({
      argv = {
        interpreter.path(),
        repo_root .. "/tools/fast_runner.lua",
        "--run=fast",
        "tests/hook_probe_test.lua",
      },
      cwd = sandbox,
      tmp_dir = sandbox,
    })
    fs.rmrf(sandbox)

    assert.are.equal(1, code, out)
    assert.is_truthy(out:find("1 successes / 1 failures / 4 errors / 0 pending", 1, true), out)
    assert.is_nil(out:find("setup-body-should-not-run", 1, true), out)

    local _, failure_count = out:gsub("Failure %-> ", "")
    local _, error_count = out:gsub("Error %-> ", "")
    local _, trace_count = out:gsub("stack traceback:", "")
    assert.are.equal(1, failure_count, out)
    assert.are.equal(4, error_count, out)
    assert.are.equal(5, trace_count, out)

    local failure_start = assert(out:find("Failure -> ", 1, true))
    local next_error_start = assert(out:find("Error -> ", failure_start, true))
    local body_failure_report = out:sub(failure_start, next_error_start - 1)
    assert.is_truthy(body_failure_report:find("body-both-expected-sentinel", 1, true))
    assert.is_truthy(body_failure_report:find("stack_sentinel_body_both", 1, true))
    assert.is_nil(body_failure_report:find("stack_sentinel_after_both", 1, true))

    local error_starts = {}
    local search_pos = 1
    while true do
      local found_at = out:find("Error -> ", search_pos, true)
      if found_at == nil then
        break
      end
      error_starts[#error_starts + 1] = found_at
      search_pos = found_at + 1
    end
    local expectations = {
      { sentinel = "stack_sentinel_after_both", message = "after-both-expected-sentinel", label = "(after_each)" },
      { sentinel = "stack_sentinel_after_only", message = "after-only-expected-sentinel", label = "(after_each)" },
      { sentinel = "stack_sentinel_setup_table", message = "setup-table-expected-sentinel", label = "(setup)" },
      { sentinel = "stack_sentinel_teardown_table", message = "teardown-table-expected-sentinel", label = "(teardown)" },
    }
    for _, expected in ipairs(expectations) do
      local found_report = false
      for index, start_at in ipairs(error_starts) do
        local end_at = error_starts[index + 1] or (#out + 1)
        local report = out:sub(start_at, end_at - 1)
        if report:find(expected.sentinel, 1, true) then
          found_report = true
          assert.is_truthy(report:find(expected.message, 1, true), report)
          assert.is_truthy(report:find(expected.label, 1, true), report)
          assert.is_truthy(report:find("stack traceback:", 1, true), report)
        end
      end
      assert.is_true(found_report, expected.sentinel .. " 缺少独立错误报告\n" .. out)
    end
  end)
end)
