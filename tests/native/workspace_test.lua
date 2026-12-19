local workspace = require("tools.eggy_workspace")

describe("eggy_workspace", function()
  local function resolve_with(env_val, file_body)
    return workspace.resolve({
      env = function() return env_val end,
      read_file = function() return file_body end,
    })
  end

  it("未设置环境变量且无本地配置时没有隐式宿主", function()
    local path, err = resolve_with(nil, nil)
    assert.is_nil(path)
    assert.matches("必须显式设置", err)
  end)

  it("空串与全空本地配置等同未设置", function()
    assert.is_nil(resolve_with("", nil))
    assert.is_nil(resolve_with("", "  \r\n# comment\n\n"))
  end)

  it("环境变量为相对路径时被拒绝", function()
    local path, err = resolve_with("relative/host", "D:/maps/fallback")
    assert.is_nil(path)
    assert.matches("绝对路径", err)
  end)

  it("接受 Windows 与 UNC 绝对路径并归一反斜杠", function()
    assert.are.equal("D:/maps/snake", resolve_with("D:\\maps\\snake", nil))
    assert.are.equal("//server/share/snake", resolve_with("//server/share/snake", nil))
  end)

  it("未设置环境变量时回退到 .eggy-workspace 并忽略注释与 BOM", function()
    local body = "\239\187\191\r\n# 本机编辑器宿主\r\n  C:\\Users\\demo\\LuaSource_百人贪吃蛇大战  \r\n"
    assert.are.equal("C:/Users/demo/LuaSource_百人贪吃蛇大战", resolve_with(nil, body))
    assert.are.equal("C:/Users/demo/LuaSource_百人贪吃蛇大战", resolve_with("", body))
  end)

  it("环境变量非空时优先于 .eggy-workspace", function()
    assert.are.equal("D:/maps/override", resolve_with("D:/maps/override", "C:/maps/local\n"))
  end)

  it(".eggy-workspace 为相对路径时报错不静默忽略", function()
    local path, err = resolve_with(nil, "relative/host\n")
    assert.is_nil(path)
    assert.matches("%.eggy%-workspace", err)
    assert.matches("绝对路径", err)
  end)
end)
