local fs = require("tests.support.fs_fixture")
local interpreter = require("tests.support.interpreter")
local seam = require("tools.seam")

-- 公开命令是封闭集合：路由表、顶层帮助与真实入口三者必须一致。
local EXPECTED_COMMANDS = {
  "test",
  "deploy",
  "sync",
  "docs",
  "editor",
  "smoke",
  "perf",
  "screenshot",
  "emmylua",
  "git-hook-init",
  "worktree-init",
}

local function run_cli(args)
  local argv = { interpreter.path(), fs.repo_root() .. "/tools/cli.lua" }
  for _, arg in ipairs(args) do argv[#argv + 1] = arg end
  return seam.capture({ argv = argv, cwd = fs.repo_root(), tmp_dir = fs.repo_root() .. "/tmp" })
end

-- 进程级唯一沙箱标签：避免并行分片同时运行时互相清理沙箱目录。
local PROC_TAG = tostring({}):gsub("[^%w]", "")
  .. "-" .. tostring(os.getenv("SE_TEST_PROCESS") or "solo"):gsub("[^%w%-]", "_")
local SANDBOX = fs.repo_root() .. "/tmp/cli-zero-case-test-" .. PROC_TAG
local NO_MATCH_FILTER = "__audit_no_case_matches__"
local ZERO_CASES_NOTE = "一条用例都没有跑到"

-- 沙箱仓库根：只写 .busted 车道、一个哨兵测试文件与执行器副本，不复制任何生产源码。
local function write_sandbox_repo()
  fs.write_file(SANDBOX .. "/.busted", [[
return {
  _all = { pattern = "_test", recursive = false, output = "plainTerminal" },
  fast = { ROOT = { "tests/native" } },
  slow = { ROOT = { "tests/native/slow" } },
}
]])
  fs.mkdirp(SANDBOX .. "/tools")
  fs.write_file(SANDBOX .. "/tools/fast_runner.lua",
    assert(seam.read_file(fs.repo_root() .. "/tools/fast_runner.lua")))
  fs.write_file(SANDBOX .. "/tests/native/probe_test.lua", table.concat({
    'describe("sandbox probe", function()',
    '  it("matched case", function() assert.is_true(true) end)',
    "end)",
  }, "\n") .. "\n")
end

-- 子进程驱动：在沙箱仓库根上调用公开入口 tools.test.main，退出码即 main 的返回值。
local function run_sandbox_main(args)
  local rendered = {}
  for i, arg in ipairs(args) do rendered[i] = string.format("%q", arg) end
  local driver = SANDBOX .. "/driver.lua"
  fs.write_file(driver, table.concat({
    "package.path = " .. string.format("%q", fs.repo_root() .. "/?.lua;" .. fs.repo_root() .. "/?/init.lua;")
      .. " .. package.path",
    'local test = require("tools.test")',
    "local code = test.main({ " .. table.concat(rendered, ", ") .. " }, { repo_root = "
      .. string.format("%q", SANDBOX) .. " })",
    "os.exit(type(code) == 'number' and code or 0)",
  }, "\n") .. "\n")
  return seam.capture({ argv = { interpreter.path(), driver }, cwd = SANDBOX, tmp_dir = SANDBOX .. "/tmp" })
end

local function parse_summary(out)
  local successes, failures, errors, pending =
    out:match("(%d+) successe?s? / (%d+) failures? / (%d+) errors? / (%d+) pending")
  return {
    successes = tonumber(successes),
    failures = tonumber(failures),
    errors = tonumber(errors),
    pending = tonumber(pending),
  }
end

describe("CLI", function()
  it("顶层帮助列出全部命令，缺省与 -h 都退出 0", function()
    for _, args in ipairs({ {}, { "--help" }, { "-h" } }) do
      local code, out = run_cli(args)
      assert.are.equal(0, code, out)
      assert.matches("用法", out)
      assert.is_not_nil(
        out:find("必须在 se-snake100 仓库根运行。", 1, true),
        "顶层帮助必须提示在 se-snake100 仓库根运行"
      )
      local names = {}
      local command_lines = {}
      local in_commands = false
      local saw_exit_header = false
      for line in out:gmatch("[^\n]+") do
        if line:find("子命令：", 1, true) then
          in_commands = true
        elseif in_commands and line:match("^退出码[:：]") then
          saw_exit_header = true
          break
        elseif in_commands then
          command_lines[#command_lines + 1] = line
        end
      end
      assert.is_true(saw_exit_header, "帮助缺少「退出码」章节头")
      while #command_lines > 0 and command_lines[#command_lines]:match("^%s*$") do
        table.remove(command_lines)
      end
      for _, line in ipairs(command_lines) do
        local name, summary = line:match("^  ([%w%-]+)%s+(%S.*)$")
        assert.is_not_nil(name, "子命令章节存在无法解析的行: " .. line)
        assert.is_not_nil(summary, "子命令摘要为空: " .. line)
        names[#names + 1] = name
      end
      assert.are.same(EXPECTED_COMMANDS, names)
    end
  end)

  it("全部子命令 --help 都从真实入口退出 0 并打印用法", function()
    for _, name in ipairs(EXPECTED_COMMANDS) do
      local code, out = run_cli({ name, "--help" })
      assert.are.equal(0, code, name .. ": " .. out)
      assert.matches("用法", out)
    end
  end)

  it("未知子命令退出 2 并报未知子命令", function()
    local code, out = run_cli({ "not-a-command" })
    assert.are.equal(2, code)
    assert.matches("未知子命令", out)
    assert.matches("not%-a%-command", out)
  end)
end)

describe("test 子命令 0 用例 Fail-Closed", function()
  before_each(function()
    fs.rmrf(SANDBOX)
    fs.mkdirp(SANDBOX)
    write_sandbox_repo()
  end)

  after_each(function()
    fs.rmrf(SANDBOX)
  end)

  -- 样本 1：显式文件 + 不匹配 filter，0 用例必须退非 0。
  it("显式文件加不匹配 filter 的 0 用例退出非 0", function()
    local code, out = run_sandbox_main({
      "fast", "--no-cache", "--compact",
      "--", "tests/native/probe_test.lua", "--filter=" .. NO_MATCH_FILTER,
    })
    assert.are.equal(1, code, out)
    local sum = parse_summary(out)
    assert.are.equal(0, sum.successes, out)
    assert.are.equal(0, sum.failures, out)
    assert.are.equal(0, sum.errors, out)
    assert.is_not_nil(out:find(ZERO_CASES_NOTE, 1, true), out)
  end)

  -- 样本 2：整车道 --filter 不匹配，0 用例必须退非 0。
  it("整车道不匹配 filter 的 0 用例退出非 0", function()
    local code, out = run_sandbox_main({
      "fast", "--no-cache", "--compact", "--jobs", "1",
      "--", "--filter=" .. NO_MATCH_FILTER,
    })
    assert.are.equal(1, code, out)
    local sum = parse_summary(out)
    assert.are.equal(0, sum.successes, out)
    assert.is_not_nil(out:find(ZERO_CASES_NOTE, 1, true), out)
  end)

  -- 样本 3：同一批参数下至少 1 条匹配，必须正常退 0 且不打印 0 用例提示。
  it("filter 至少匹配 1 条用例时正常退出 0", function()
    local code, out = run_sandbox_main({
      "fast", "--no-cache", "--compact",
      "--", "tests/native/probe_test.lua", "--filter=matched case",
    })
    assert.are.equal(0, code, out)
    local sum = parse_summary(out)
    assert.are.equal(1, sum.successes, out)
    assert.are.equal(0, sum.failures, out)
    assert.are.equal(0, sum.errors, out)
    assert.are.equal(0, sum.pending, out)
    assert.is_nil(out:find(ZERO_CASES_NOTE, 1, true), out)
  end)

  -- 样本 4：无 --shard 的正常非空测试保持退 0。
  it("无 --shard 的正常非空测试保持退出 0", function()
    local code, out = run_sandbox_main({ "fast", "--no-cache", "--compact", "--jobs", "1" })
    assert.are.equal(0, code, out)
    local sum = parse_summary(out)
    assert.are.equal(1, sum.successes, out)
    assert.are.equal(0, sum.failures, out)
    assert.are.equal(0, sum.errors, out)
    assert.is_nil(out:find(ZERO_CASES_NOTE, 1, true), out)
  end)

  -- 样本 5：合法 --shard k/N 的空桶（桶内没有文件）继续退 0。
  it("合法 --shard 的空桶继续退出 0", function()
    local code, out = run_sandbox_main({
      "fast", "--no-cache", "--compact", "--jobs", "1", "--shard", "200/200",
    })
    assert.are.equal(0, code, out)
    assert.is_not_nil(out:find("0 successes / 0 failures / 0 errors / 0 pending", 1, true), out)
  end)
end)
