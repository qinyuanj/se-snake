-- 客户端 UI 布局公共工具测试：跨面板复用共享 LayoutUtil 的单一真源契约。

local UiKit = require("client.arena_panels.api")
local LayoutUtil = UiKit.LayoutUtil

local function read_source(path)
  local file = assert(io.open(path, "rb"))
  local content = file:read("*a")
  file:close()
  return content
end

describe("client.arena_panels 布局公共工具", function()
  it("分辨率校验接受小于 1 的有限正数且拒绝数字字符串", function()
    local cases = {
      { value = 0.5, expected = true },
      { value = "1920", expected = false },
    }
    for _, case in ipairs(cases) do
      assert.are.equal(case.expected, LayoutUtil.valid_resolution(case.value))
    end
  end)

  it("四个面板与 bootstrap 均复用共享 LayoutUtil，不再复制本地 helper 定义", function()
    local consumers = {
      "client/arena_panels/color_panel.lua",
      "client/arena_panels/hud_panel.lua",
      "client/arena_panels/leaderboard_panel.lua",
      "client/arena_panels/revive_panel.lua",
      "client/gate/bootstrap.lua",
    }
    for _, path in ipairs(consumers) do
      local source = read_source(path)
      assert.is_truthy(source:find("LayoutUtil", 1, true), path)
      assert.is_nil(source:find("local function valid_resolution", 1, true), path)
      assert.is_nil(source:find("local function round", 1, true), path)
      assert.is_nil(source:find("local function scaled_font", 1, true), path)
    end
  end)
end)
