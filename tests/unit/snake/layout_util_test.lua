-- 客户端 UI 布局公共工具测试：分辨率校验、取整、缩放字号与跨面板复用契约。
local UiKit = require("client.arena_panels.api")
local LayoutUtil = require("client.arena_panels.layout_util")

local function read_source(path)
  local file = assert(io.open(path, "rb"))
  local content = file:read("*a")
  file:close()
  return content
end

describe("client.arena_panels 布局公共工具", function()
  it("通过 UiKit 门面导出并可正确执行分辨率校验、取整与缩放字号", function()
    assert.are.equal(LayoutUtil, UiKit.LayoutUtil)

    assert.is_true(LayoutUtil.valid_resolution(1920))
    assert.is_true(LayoutUtil.valid_resolution(0.5))
    assert.is_false(LayoutUtil.valid_resolution(nil))
    assert.is_false(LayoutUtil.valid_resolution("1920"))
    assert.is_false(LayoutUtil.valid_resolution(0))
    assert.is_false(LayoutUtil.valid_resolution(-1))
    assert.is_false(LayoutUtil.valid_resolution(math.huge))
    assert.is_false(LayoutUtil.valid_resolution(0 / 0))

    assert.are.equal(1, LayoutUtil.round(0.5))
    assert.are.equal(2, LayoutUtil.round(1.5))
    assert.are.equal(0, LayoutUtil.round(0.49))

    assert.are.equal(12, LayoutUtil.scaled_font(16, 0.5, 12))
    assert.are.equal(16, LayoutUtil.scaled_font(32, 0.5, 12))
    assert.are.equal(36, LayoutUtil.scaled_font(24, 1.5, 12))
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
