local editor = require("tools.editor")
local seam = require("tools.seam")

local function with_seam(stubs, fn)
  local saved = {}
  for k, v in pairs(stubs) do
    saved[k] = seam[k]
    seam[k] = v
  end
  local ok, err = pcall(fn)
  for k, v in pairs(saved) do seam[k] = v end
  assert.is_true(ok, tostring(err))
end

describe("editor code-diff / code-push 工作区命令", function()
  it("显式 --workspace 优先于 EGGY_WORKSPACE，code-push 不带 --delete 并透传退出码", function()
    local calls = {}
    with_seam({
      editor_cli = function() return "C:/tools/editor-cli.exe" end,
      windows_env = function() return "D:/env-ws" end,
      exists = function(path) return path == "D:/override-ws/eggy.json" end,
      is_dir = function() return false end,
      capture_split = function(spec)
        calls[#calls + 1] = spec.argv
        return 6, '{"ok":true}', ""
      end,
    }, function()
      local code = editor.main({ "code-push", "--workspace", "D:\\override-ws" }, { repo_root = "D:/repo" })
      assert.are.equal(6, code)
    end)
    assert.are.same({ { "C:/tools/editor-cli.exe", "--json", "code", "push", "--workspace", "D:/override-ws" } }, calls)
    for _, arg in ipairs(calls[1]) do assert.are_not.equal("--delete", arg) end
  end)

  it("code-diff 优先读 EGGY_WORKSPACE，再回退仓库根 .eggy-workspace", function()
    local argvs, read_paths = {}, {}
    local env_val = "D:/env-ws"
    with_seam({
      editor_cli = function() return "editor-cli" end,
      windows_env = function(name) if name == "EGGY_WORKSPACE" then return env_val end return nil end,
      read_file = function(path)
        read_paths[#read_paths + 1] = path
        return "  D:\\config-ws  \n# 注释\n"
      end,
      exists = function(path) return path == "D:/env-ws/eggy.json" or path == "D:/config-ws/eggy.json" end,
      is_dir = function() return false end,
      capture_split = function(spec)
        argvs[#argvs + 1] = spec.argv
        return 0, '{"ok":true,"data":{}}', ""
      end,
    }, function()
      local code1 = editor.main({ "code-diff" }, { repo_root = "D:/repo" })
      assert.are.equal(0, code1)
      env_val = nil
      local code2 = editor.main({ "code-diff" }, { repo_root = "D:/repo" })
      assert.are.equal(0, code2)
    end)
    assert.are.same({ "editor-cli", "--json", "code", "diff", "--workspace", "D:/env-ws" }, argvs[1])
    assert.are.same({ "editor-cli", "--json", "code", "diff", "--workspace", "D:/config-ws" }, argvs[2])
    assert.are.same({ "D:/repo/.eggy-workspace" }, read_paths)
  end)

  it("相对路径、缺 eggy.json 或缺 --workspace 参数值时拒绝执行 CLI", function()
    local spawn_count = 0
    with_seam({
      editor_cli = function() return "editor-cli" end,
      exists = function(path) return path ~= "D:/missing/eggy.json" end,
      is_dir = function() return false end,
      capture_split = function() spawn_count = spawn_count + 1 return 0, "", "" end,
    }, function()
      for _, args in ipairs({
        { "code-diff", "--workspace", "relative/ws" },
        { "code-push", "--workspace", "D:/missing" },
        { "code-push", "--workspace", "   " },
        { "code-push", "--workspace" },
      }) do
        local code = editor.main(args, { repo_root = "D:/repo" })
        assert.is_true(code ~= 0)
      end
    end)
    assert.are.equal(0, spawn_count)
    assert.matches("code-push", editor.usage(), 1, true)
    assert.matches("code-diff", editor.usage(), 1, true)
  end)
end)
