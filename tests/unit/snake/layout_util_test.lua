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

  it("scaled_font 的最小字号钳制、四舍五入与上下缩放输出符合独立字面期望", function()
    local cases = {
      { base = 16, scale = 0.55, min_size = 12, expected = 12 },
      { base = 16, scale = 0.5, min_size = 12, expected = 12 },
      { base = 16, scale = 1, min_size = 12, expected = 16 },
      { base = 16, scale = 2 / 3, min_size = 12, expected = 12 },
      { base = 20, scale = 2 / 3, min_size = 12, expected = 13 },
      { base = 24, scale = 1.25, min_size = 12, expected = 30 },
      { base = 24, scale = 1.35, min_size = 12, expected = 32 },
      { base = 20, scale = 0.6, min_size = 14, expected = 14 },
    }
    for _, case in ipairs(cases) do
      assert.are.equal(
        case.expected,
        LayoutUtil.scaled_font(case.base, case.scale, case.min_size)
      )
    end
  end)

  it("面板、共享布局与 bootstrap 复用布局工具，复活面板仅投影共享布局", function()
    local consumers = {
      "client/arena_panels/color_panel.lua",
      "client/arena_panels/hud_panel.lua",
      "client/arena_panels/leaderboard_panel.lua",
      "client/arena_panels/revive_panel.lua",
      "client/arena_panels/ui_layout.lua",
      "client/gate/bootstrap.lua",
    }
    for _, path in ipairs(consumers) do
      local source = read_source(path)
      if path == "client/arena_panels/revive_panel.lua" then
        assert.is_truthy(source:find("Layout.compute_revive_into(", 1, true), path)
        assert.is_nil(source:find("LayoutUtil", 1, true), path)
      else
        assert.is_truthy(source:find("LayoutUtil", 1, true), path)
      end
      assert.is_nil(source:find("local function valid_resolution", 1, true), path)
      assert.is_nil(source:find("local function round", 1, true), path)
      assert.is_nil(source:find("local function scaled_font", 1, true), path)
    end
  end)
end)
