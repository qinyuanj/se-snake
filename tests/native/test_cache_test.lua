local fs = require("tests.support.fs_fixture")
local interpreter = require("tests.support.interpreter")
local seam = require("tools.seam")
local test_cache = require("tools.test").cache

local REPO = fs.repo_root()
local SANDBOX = REPO .. "/tmp/test-cache-unit"

local function seed_core(root)
  for _, rel in ipairs({
    ".busted",
    "tests/native/helper.lua",
    "tools/fast_runner.lua",
    "tools/seam.lua",
    "tools/test.lua",
  }) do
    fs.write_file(root .. "/" .. rel, "-- core: " .. rel .. "\n")
  end
end

describe("tools.test_cache 依赖指纹与失效契约", function()
  before_each(function()
    fs.rmrf(SANDBOX)
    fs.mkdirp(SANDBOX)
    seed_core(SANDBOX)
  end)

  after_each(function()
    fs.rmrf(SANDBOX)
  end)

  it("依赖文件与扫描目录未变时命中缓存，任一文件变更或目录增删文件立即失效", function()
    fs.write_file(SANDBOX .. "/common/mod_a.lua", "return 1\n")
    fs.write_file(SANDBOX .. "/tests/sample_test.lua", "assert(true)\n")

    local cache = test_cache.load(SANDBOX)
    test_cache.update_from_report(SANDBOX, cache, {
      {
        file = "tests/sample_test.lua",
        successes = 4,
        failures = 0,
        errors = 0,
        pending = 0,
        ms = 123.5,
        uncacheable = false,
        deps = { "tests/sample_test.lua", "common/mod_a.lua" },
        scan_dirs = { "common" },
      },
    })
    test_cache.save(SANDBOX, cache)

    local reloaded = test_cache.load(SANDBOX)
    local hit = test_cache.check_hit(SANDBOX, reloaded, "tests/sample_test.lua", {}, {})
    assert.is_not_nil(hit)
    assert.are.equal(4, hit.successes)

    fs.write_file(SANDBOX .. "/common/mod_a.lua", "return 12345\n")
    assert.is_nil(test_cache.check_hit(SANDBOX, reloaded, "tests/sample_test.lua", {}, {}))

    test_cache.update_from_report(SANDBOX, reloaded, {
      {
        file = "tests/sample_test.lua",
        successes = 4,
        failures = 0,
        errors = 0,
        pending = 0,
        ms = 90.0,
        uncacheable = false,
        deps = { "tests/sample_test.lua", "common/mod_a.lua" },
        scan_dirs = { "common" },
      },
    })
    assert.is_not_nil(test_cache.check_hit(SANDBOX, reloaded, "tests/sample_test.lua", {}, {}))

    fs.write_file(SANDBOX .. "/common/new_file.lua", "return 2\n")
    assert.is_nil(test_cache.check_hit(SANDBOX, reloaded, "tests/sample_test.lua", {}, {}))
  end)

  it("失败或 uncacheable 测试绝不命中缓存，且失败会清除旧通过记录并保留耗时权重", function()
    fs.write_file(SANDBOX .. "/tests/flaky_test.lua", "assert(true)\n")

    local cache = test_cache.load(SANDBOX)
    test_cache.update_from_report(SANDBOX, cache, {
      {
        file = "tests/flaky_test.lua",
        successes = 2,
        failures = 0,
        errors = 0,
        pending = 0,
        ms = 55.0,
        uncacheable = false,
        deps = { "tests/flaky_test.lua" },
        scan_dirs = {},
      },
    })
    assert.is_not_nil(test_cache.check_hit(SANDBOX, cache, "tests/flaky_test.lua", {}, {}))

    test_cache.update_from_report(SANDBOX, cache, {
      {
        file = "tests/flaky_test.lua",
        successes = 1,
        failures = 1,
        errors = 0,
        pending = 0,
        ms = 77.0,
        uncacheable = false,
        deps = { "tests/flaky_test.lua" },
        scan_dirs = {},
      },
    })
    assert.is_nil(test_cache.check_hit(SANDBOX, cache, "tests/flaky_test.lua", {}, {}))
    assert.are.equal(77.0, cache.files["tests/flaky_test.lua"].ms)

    test_cache.update_from_report(SANDBOX, cache, {
      {
        file = "tests/flaky_test.lua",
        successes = 2,
        failures = 0,
        errors = 0,
        pending = 0,
        ms = 88.0,
        uncacheable = true,
        deps = { "tests/flaky_test.lua" },
        scan_dirs = {},
      },
    })
    assert.is_nil(test_cache.check_hit(SANDBOX, cache, "tests/flaky_test.lua", {}, {}))
  end)

  it("核心 runner 文件改动导致全局 meta 失效时清空所有命中但保留耗时权重", function()
    fs.write_file(SANDBOX .. "/tests/a_test.lua", "assert(true)\n")
    local cache = test_cache.load(SANDBOX)
    test_cache.update_from_report(SANDBOX, cache, {
      {
        file = "tests/a_test.lua",
        successes = 3,
        failures = 0,
        errors = 0,
        pending = 0,
        ms = 210.0,
        uncacheable = false,
        deps = { "tests/a_test.lua" },
        scan_dirs = {},
      },
    })
    test_cache.save(SANDBOX, cache)

    fs.write_file(SANDBOX .. "/tools/fast_runner.lua", "-- changed runner content\n")
    local reloaded = test_cache.load(SANDBOX)
    assert.is_false(reloaded.meta_valid)
    assert.is_nil(test_cache.check_hit(SANDBOX, reloaded, "tests/a_test.lua", {}, {}))
    assert.are.equal(210.0, reloaded.files["tests/a_test.lua"].ms)
  end)

  it("同秒等长修改通过 racy-git 内容哈希立即失效，不产生假绿", function()
    fs.write_file(SANDBOX .. "/common/val.lua", "return 10\n")
    fs.write_file(SANDBOX .. "/tests/racy_test.lua", "assert(true)\n")

    local now = os.time()
    local cache = test_cache.load(SANDBOX)
    test_cache.update_from_report(SANDBOX, cache, {
      {
        file = "tests/racy_test.lua",
        successes = 1,
        failures = 0,
        errors = 0,
        pending = 0,
        ms = 12.0,
        uncacheable = false,
        deps = { "tests/racy_test.lua", "common/val.lua" },
        scan_dirs = {},
      },
    }, now)
    test_cache.save(SANDBOX, cache)

    local reloaded = test_cache.load(SANDBOX)
    assert.is_not_nil(test_cache.check_hit(SANDBOX, reloaded, "tests/racy_test.lua", {}, {}))

    fs.write_file(SANDBOX .. "/common/val.lua", "return 20\n")
    assert.is_nil(test_cache.check_hit(SANDBOX, reloaded, "tests/racy_test.lua", {}, {}))
  end)

  it("fast_runner 动态追踪：非 cli --help 的 os.execute 不崩溃且标不可缓存，共享模块顶层读取传递归属到后续测试", function()
    fs.write_file(SANDBOX .. "/.busted", 'return { _all = { pattern = "_test", recursive = false }, fast = { ROOT = { "tests" } } }\n')
    fs.write_file(SANDBOX .. "/data_blob.txt", "hello\n")
    fs.write_file(SANDBOX .. "/shared_mod.lua", [[
local f = assert(io.open("data_blob.txt", "rb"))
local text = f:read("a")
f:close()
return { text = text }
]])
    fs.write_file(SANDBOX .. "/tests/first_test.lua", [[
local m = require("shared_mod")
describe("first", function()
  it("reads shared", function() assert.are.equal("hello\n", m.text) end)
end)
]])
    fs.write_file(SANDBOX .. "/tests/second_test.lua", [[
local m = require("shared_mod")
describe("second", function()
  it("also depends on data_blob", function() assert.are.equal("hello\n", m.text) end)
end)
]])
    fs.write_file(SANDBOX .. "/tests/exec_test.lua", [[
describe("exec", function()
  it("runs external shell", function()
    local is_posix = package.config:sub(1, 1) == "/"
    local ok = os.execute(is_posix and "echo hi > /dev/null" or "@echo hi > nul")
    assert.is_truthy(ok)
  end)
end)
]])

    local report_path = SANDBOX .. "/report.lua"
    local code, out = seam.capture({
      argv = {
        interpreter.path(),
        REPO .. "/tools/fast_runner.lua",
        "--run=fast",
        "--report-out=" .. report_path,
        "tests/first_test.lua",
        "tests/second_test.lua",
        "tests/exec_test.lua",
      },
      cwd = SANDBOX,
      tmp_dir = SANDBOX,
    })
    assert.are.equal(0, code, out)
    local reports = assert(dofile(report_path))
    local by_file = {}
    for _, r in ipairs(reports) do by_file[r.file] = r end

    assert.is_true(by_file["tests/exec_test.lua"].uncacheable)
    assert.is_false(by_file["tests/second_test.lua"].uncacheable)
    local has_blob = false
    for _, dep in ipairs(by_file["tests/second_test.lua"].deps) do
      if dep == "data_blob.txt" then has_blob = true end
    end
    assert.is_true(has_blob, "共享模块顶层读取的 data_blob.txt 必须传递归属到同分片后续测试")
  end)
end)
