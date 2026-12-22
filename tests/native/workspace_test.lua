local workspace = require("tools.eggy_workspace")

describe("eggy_workspace", function()
  local function resolve_with(env_val, file_body)
    return workspace.resolve({
      env = function() return env_val end,
      read_file = function() return file_body end,
    })
  end

  it("未设置或空配置时无隐式宿主，回退本地配置并忽略注释与 BOM", function()
    local path, err = resolve_with(nil, nil)
    assert.is_nil(path)
    assert.matches("必须显式设置", err)
    assert.is_nil(resolve_with("", nil))
    assert.is_nil(resolve_with("", "  \r\n# comment\n\n"))
    local body = "\239\187\191\r\n# 本机编辑器宿主\r\n  C:\\Users\\demo\\LuaSource_百人贪吃蛇大战  \r\n"
    assert.are.equal("C:/Users/demo/LuaSource_百人贪吃蛇大战", resolve_with(nil, body))
    assert.are.equal("C:/Users/demo/LuaSource_百人贪吃蛇大战", resolve_with("", body))
  end)

  it("接受 Windows 与 UNC 绝对路径并归一，非空环境变量优先于本地配置", function()
    assert.are.equal("D:/maps/snake", resolve_with("D:\\maps\\snake", nil))
    assert.are.equal("//server/share/snake", resolve_with("//server/share/snake", nil))
    assert.are.equal("D:/maps/override", resolve_with("D:/maps/override", "C:/maps/local\n"))
  end)

  it("环境变量或本地配置为相对路径时均明确报错", function()
    local path, err = resolve_with("relative/host", "D:/maps/fallback")
    assert.is_nil(path)
    assert.matches("绝对路径", err)

    path, err = resolve_with(nil, "relative/host\n")
    assert.is_nil(path)
    assert.matches("%.eggy%-workspace", err)
    assert.matches("绝对路径", err)
  end)
end)
