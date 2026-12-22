local cli = require("tools.cli")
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

describe("CLI", function()
  it("公开命令封闭为有序 10 个子命令且每项都有模块与摘要", function()
    local names = {}
    for _, command in ipairs(cli.commands) do
      names[#names + 1] = command.name
      assert.is_string(command.mod)
      assert.is_string(command.summary)
    end
    assert.are.equal(10, #names)
    assert.are.same(EXPECTED_COMMANDS, names)
  end)

  it("顶层帮助列出全部命令，缺省与 -h 都退出 0", function()
    for _, args in ipairs({ {}, { "--help" }, { "-h" } }) do
      local code, out = run_cli(args)
      assert.are.equal(0, code, out)
      assert.matches("用法", out)
      for _, name in ipairs(EXPECTED_COMMANDS) do
        assert.is_truthy(out:find(name, 1, true), "顶层帮助缺少 " .. name)
      end
    end
  end)

  it("十个子命令 --help 都从真实入口退出 0 并打印用法", function()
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
