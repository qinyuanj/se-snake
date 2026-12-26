-- 客户端 UI 布局公共工具测试：跨面板复用共享 LayoutUtil 的单一真源契约。
local LayoutUtil = require("client.arena_panels.api").LayoutUtil

local function read_source(path)
  local file = assert(io.open(path, "rb"))
  local content = file:read("*a")
  file:close()
  return content
end

describe("client.arena_panels 布局公共工具", function()
  it("分辨率校验接受小于 1 的有限正数且拒绝数字字符串", function()
    for _, c in ipairs({ { 0.5, true }, { "1920", false } }) do
      assert.are.equal(c[2], LayoutUtil.valid_resolution(c[1]))
    end
  end)

  it("scaled_font 的最小字号钳制、四舍五入与上下缩放输出符合独立字面期望", function()
    local cases = {
      { 16, 0.55, 12, 12 }, { 16, 0.5, 12, 12 }, { 16, 1, 12, 16 }, { 16, 2 / 3, 12, 12 },
      { 20, 2 / 3, 12, 13 }, { 24, 1.25, 12, 30 }, { 24, 1.35, 12, 32 }, { 20, 0.6, 14, 14 },
    }
    for _, c in ipairs(cases) do
      assert.are.equal(c[4], LayoutUtil.scaled_font(c[1], c[2], c[3]))
    end
  end)

  it("四个面板与 bootstrap 均复用共享 LayoutUtil，不再复制本地 helper 定义", function()
    local consumers = {
      { "client/arena_panels/color_panel.lua", "Layout.Util" },
      { "client/arena_panels/hud_panel.lua", "Layout.Util" },
      { "client/arena_panels/leaderboard_panel.lua", "Layout.Util" },
      { "client/arena_panels/revive_panel.lua", "Layout.Util" },
      { "client/gate/bootstrap.lua", "LayoutUtil" },
    }
    for _, consumer in ipairs(consumers) do
      local path, source = consumer[1], read_source(consumer[1])
      assert.is_truthy(source:find(consumer[2], 1, true), path)
      for _, fn in ipairs({ "valid_resolution", "round", "scaled_font" }) do
        assert.is_nil(source:find("local function " .. fn, 1, true), path)
      end
    end
  end)
end)
