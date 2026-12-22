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
  it("顶层帮助列出全部命令，缺省与 -h 都退出 0", function()
    for _, args in ipairs({ {}, { "--help" }, { "-h" } }) do
      local code, out = run_cli(args)
      assert.are.equal(0, code, out)
      assert.matches("用法", out)
      local names = {}
      local in_commands = false
      for line in out:gmatch("[^\n]+") do
        if line:find("子命令：", 1, true) then
          in_commands = true
        elseif in_commands then
          local name = line:match("^  ([%w%-]+)%s+%S")
          if name then
            names[#names + 1] = name
          elseif #names > 0 then
            break
          end
        end
      end
      assert.are.same(EXPECTED_COMMANDS, names)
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
