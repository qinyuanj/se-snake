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

describe("editor status / open 多实例定向", function()
  local AMBIGUOUS = '{"ok":false,"error":{"code":"INSTANCE_AMBIGUOUS",'
    .. '"message":"3 editor instances are running","hint":"Specify --editor-instance"}}'
  local READY = '{"ok":true,"running":true,"ready":true,"role":"editor","map_name":"百人贪吃蛇大战",'
    .. '"editor_mode":"se","map_id":"6b25ec3e50507692e8741006"}'

  it("实例歧义时 status 返回 1 并输出错误，不误报没有实例", function()
    local argvs = {}
    with_seam({
      editor_cli = function() return "C:/tools/editor-cli.exe" end,
      capture = function(spec)
        argvs[#argvs + 1] = spec.argv
        return 0, AMBIGUOUS
      end,
    }, function()
      assert.are.equal(1, editor.main({ "status" }, {}))
      local status, err = editor.status()
      assert.is_nil(status)
      assert.matches("INSTANCE_AMBIGUOUS", err, 1, true)
    end)
    assert.are.same({ "C:/tools/editor-cli.exe", "--json", "status" }, argvs[1])
  end)

  it("--editor-instance 透传到 status，并打开目标实例地图", function()
    local argvs = {}
    with_seam({
      editor_cli = function() return "C:/tools/editor-cli.exe" end,
      capture = function(spec)
        argvs[#argvs + 1] = spec.argv
        return 0, READY
      end,
    }, function()
      assert.are.equal(0, editor.main({ "status", "--editor-instance", "19859" }, {}))
      assert.are.equal(0, editor.main({ "open", "--editor-instance", "19859" }, {}))
    end)
    assert.are.same({
      "C:/tools/editor-cli.exe", "--json", "--editor-instance", "19859", "status",
    }, argvs[1])
    assert.are.equal(2, #argvs)
    for _, argv in ipairs(argvs) do
      for _, arg in ipairs(argv) do
        assert.are_not.equal("start", arg)
      end
    end
  end)

  it("实例歧义时 open 直接失败，不再启动新的编辑器进程", function()
    local argvs = {}
    with_seam({
      editor_cli = function() return "C:/tools/editor-cli.exe" end,
      capture = function(spec)
        argvs[#argvs + 1] = spec.argv
        return 0, AMBIGUOUS
      end,
    }, function()
      assert.are.equal(1, editor.main({ "open" }, {}))
    end)
    assert.are.equal(1, #argvs)
    assert.are.same({ "C:/tools/editor-cli.exe", "--json", "status" }, argvs[1])
  end)

  it("目标实例未进图时 open 的 start 与复查 status 都定向同一实例", function()
    local argvs, calls = {}, 0
    local not_open = '{"ok":true,"running":true,"ready":false,"role":"editor"}'
    with_seam({
      editor_cli = function() return "C:/tools/editor-cli.exe" end,
      capture = function(spec)
        calls = calls + 1
        argvs[#argvs + 1] = spec.argv
        if calls == 1 then return 0, not_open end
        if calls == 2 then return 0, '{"ok":true,"map_id":"m1"}' end
        return 0, READY
      end,
    }, function()
      assert.are.equal(0, editor.main({ "open", "--map", "m1", "--editor-instance", "19859" }, {}))
    end)
    assert.are.equal(3, #argvs)
    assert.are.same({
      "C:/tools/editor-cli.exe", "--json", "--editor-instance", "19859",
      "start", "--map", "m1", "--wait-timeout", "120", "--keep-on-timeout",
    }, argvs[2])
    assert.are.same({
      "C:/tools/editor-cli.exe", "--json", "--editor-instance", "19859", "status",
    }, argvs[3])
  end)

  it("--editor-instance 缺值时返回用法错误且不调用 CLI", function()
    local calls = 0
    with_seam({
      editor_cli = function() return "C:/tools/editor-cli.exe" end,
      capture = function() calls = calls + 1 return 0, READY end,
    }, function()
      assert.are.equal(2, editor.main({ "status", "--editor-instance" }, {}))
      assert.are.equal(2, editor.main({ "status", "--editor-instance", "" }, {}))
    end)
    assert.are.equal(0, calls)
  end)
end)
