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
      assert.is_not_nil(out:find("se-snake100", 1, true), "顶层帮助必须提示在 se-snake100 仓库根运行")
      local stripped = out:gsub("se%-snake100", "")
      assert.is_nil(stripped:find("se%-snake"), "顶层帮助不得残留旧工程代号")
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
