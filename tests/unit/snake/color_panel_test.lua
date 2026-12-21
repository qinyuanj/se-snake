local Kernel = require("common.arena_rules.api")
local UiKit = require("client.arena_panels.api")
local VisualFeedback = require("client.arena_view.api")
local FakeUiFactory = require("tests.support.fake_ui_factory")

local COLOR_COUNT = Kernel.Config.PALETTE.COLOR_COUNT

local function make_snake(color_index)
  return {
    entity_id = 7,
    kind = "player",
    account_id = "acc-1",
    color_index = color_index,
    x_m = 0,
    y_m = 0,
    heading_rad = 0,
    score = 10,
    segments = {},
    attributes = { speed_tier = 0, size_tier = 0, magnet_tier = 0 },
    buffs = {
      speed_boots_ticks = 0,
      giantize_ticks = 0,
      vacuum_ticks = 0,
      golden_bell_ticks = 0,
      protection_ticks = 0,
      mud_slowed = false,
    },
    leaving = false,
  }
end

local function make_view(color_index)
  if color_index == nil then
    return { local_entity_id = 7, snakes = {} }
  end
  return { local_entity_id = 7, snakes = { make_snake(color_index) } }
end

local function assert_node_inside_screen(node, sw, sh)
  assert.is_true(node.Position.x >= 0, node.name .. " 横坐标越界")
  assert.is_true(node.Position.y >= 0, node.name .. " 纵坐标越界")
  assert.is_true(node.Position.x + node.Size.width <= sw + 1, node.name .. " 右侧越界")
  assert.is_true(node.Position.y + node.Size.height <= sh + 1, node.name .. " 底部越界")
  assert.is_true(node.Size.width > 0, node.name .. " 宽度应为正数")
  assert.is_true(node.Size.height > 0, node.name .. " 高度应为正数")
end

describe("client.arena_panels ColorPanel 进房选色面板", function()
  it("Init 经注入工厂创建并缓存 12 色可区分选项，重复 Init 不重复创建", function()
    assert.is_not_nil(UiKit.ColorPanel, "client.arena_panels.api 应公开 ColorPanel")
    local factory = FakeUiFactory.new()
    local panel = UiKit.ColorPanel.new(factory)
    panel:Init()
    local first_count = factory.create_count
    assert.are.equal(COLOR_COUNT * 2 + 3, first_count)
    for _, node in ipairs(factory.order) do
      assert.is_false(node.Visible, node.name .. " 初始应隐藏")
    end

    panel:Update(nil)
    local view = panel:view()
    assert.are.equal(COLOR_COUNT, #view.colors)
    local shared_palette = VisualFeedback.Config.PALETTE
    assert.are.equal(COLOR_COUNT, #shared_palette)
    local seen_rgb = {}
    for i = 1, COLOR_COUNT do
      local color = view.colors[i]
      assert.are.equal(i, color.index)
      assert.is_true(#color.label > 0, "配色名称不能为空")
      assert.are.equal(shared_palette[i].name, color.label)
      assert.are.equal(shared_palette[i].rgb.r, color.r)
      assert.are.equal(shared_palette[i].rgb.g, color.g)
      assert.are.equal(shared_palette[i].rgb.b, color.b)
      local swatch = factory.nodes["color_" .. tostring(i) .. "_swatch"]
      local button = factory.nodes["color_" .. tostring(i) .. "_button"]
      assert.is_not_nil(swatch)
      assert.is_not_nil(button)
      assert.are.equal(color.label, button.ButtonText)
      assert.are.equal(color.r, swatch.Color.r)
      assert.are.equal(color.g, swatch.Color.g)
      assert.are.equal(color.b, swatch.Color.b)
      local rgb_key = tostring(color.r) .. "," .. tostring(color.g) .. "," .. tostring(color.b)
      assert.is_nil(seen_rgb[rgb_key], "12 种配色必须彼此可区分")
      seen_rgb[rgb_key] = true
    end

    panel:Init()
    assert.are.equal(first_count, factory.create_count)
    assert.are.equal(first_count, #factory.order)
    assert.has_error(function()
      UiKit.ColorPanel.new(nil)
    end)
  end)

  it("Update 展示选色状态且不本地判定出生，点击 12 色均提交对应合法编号", function()
    local requested = {}
    local factory = FakeUiFactory.new()
    local panel = UiKit.ColorPanel.new(factory, {
      on_select = function(color_index)
        requested[#requested + 1] = color_index
      end,
    })
    panel:Init()
    local initial_count = factory.create_count
    panel:Update(make_view(nil))
    assert.is_true(panel:view().visible)
    assert.are.equal("请选择蛇体配色", panel:view().status_text)

    for i = 1, COLOR_COUNT do
      local button = factory.nodes["color_" .. tostring(i) .. "_button"]
      assert.is_false(button.Disabled)
      assert.is_true(button:simulate_click())
      assert.are.equal(i, requested[i])
    end
    assert.are.same({ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 }, requested)
    assert.is_true(panel:view().visible)
    assert.is_nil(panel:view().confirmed_color_index)

    assert.is_true(panel:begin_select(5, "color-req-5"))
    assert.are.equal(5, panel:view().pending_color_index)
    assert.is_nil(panel:view().confirmed_color_index)
    assert.is_true(panel:view().visible)
    assert.are.equal("已提交配色，等待服务端确认", panel:view().status_text)
    assert.is_true(factory.nodes.color_5_button.Disabled)
    assert.is_false(factory.nodes.color_5_button:simulate_click())
    assert.is_false(factory.nodes.color_7_button:simulate_click())
    assert.are.equal(COLOR_COUNT, #requested)
    assert.is_false(panel:begin_select(0, "bad-index"))
    assert.is_false(panel:begin_select(5, ""))

    local server_view = make_view(5)
    panel:Update(server_view)
    assert.are.equal(5, panel:view().confirmed_color_index)
    assert.is_nil(panel:view().pending_color_index)
    assert.are.equal(5, panel:view().selected_color_index)
    assert.is_false(panel:view().visible)
    assert.is_true(panel:view().status_text:find(panel:view().colors[5].label, 1, true) ~= nil)
    assert.are.equal(5, server_view.snakes[1].color_index)

    panel:Update(make_view(9))
    assert.are.equal(9, panel:view().confirmed_color_index)
    assert.is_false(panel:view().visible)
    assert.are.equal(initial_count, factory.create_count)
  end)

  it("Relayout 在多分辨率与竖屏下原地重排 12 色，零新建零查找且保持可读", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.ColorPanel.new(factory)
    assert.has_error(function()
      panel:Relayout(1920, 1080)
    end)
    panel:Init()
    panel:Update(nil)
    local initial_count = factory.create_count
    local title = factory.nodes.color_title
    local first_button = factory.nodes.color_1_button

    local resolutions = {
      { 1920, 1080, 4 },
      { 1280, 720, 4 },
      { 2560, 1440, 4 },
      { 720, 1280, 3 },
    }
    local title_font_by_width = {}
    for _, resolution in ipairs(resolutions) do
      local sw = resolution[1]
      local sh = resolution[2]
      local expected_columns = resolution[3]
      assert.is_true(panel:Relayout(sw, sh))
      assert_node_inside_screen(title, sw, sh)
      assert.is_true(title.FontSize >= 12)
      assert.is_true(first_button.FontSize >= 12)
      local columns_by_x = {}
      local column_count = 0
      for i = 1, COLOR_COUNT do
        local swatch = factory.nodes["color_" .. tostring(i) .. "_swatch"]
        local button = factory.nodes["color_" .. tostring(i) .. "_button"]
        assert_node_inside_screen(swatch, sw, sh)
        assert_node_inside_screen(button, sw, sh)
        assert.is_true(button.FontSize >= 12)
        if not columns_by_x[swatch.Position.x] then
          columns_by_x[swatch.Position.x] = true
          column_count = column_count + 1
        end
      end
      assert.are.equal(expected_columns, column_count, "颜色网格列数应适配横竖屏")
      title_font_by_width[sw] = title.FontSize
      assert.are.equal(initial_count, factory.create_count)
    end
    assert.is_true(title_font_by_width[1280] < title_font_by_width[1920])
    assert.is_true(title_font_by_width[1920] < title_font_by_width[2560])

    local last_position = { x = title.Position.x, y = title.Position.y }
    assert.is_false(panel:Relayout(0, 1080))
    assert.is_false(panel:Relayout(1920, -1))
    assert.is_false(panel:Relayout(0 / 0, 1080))
    assert.are.same(last_position, title.Position)
    assert.are.equal(initial_count, factory.create_count)
  end)
end)
