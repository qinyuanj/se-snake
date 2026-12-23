local Kernel = require("common.arena_rules.api")
local UiKit = require("client.arena_panels.api")
local ArenaViewApi = require("client.arena_view.api")
local FakeUiFactory = require("tests.support.fake_ui_factory")
local Spoke = require("common.packages.spoke.api")

local COLOR_COUNT = Kernel.Config.PALETTE.COLOR_COUNT
local MIN_FONT_SIZE = 12
local TEXT_KINDS = { EUITextLabel = true, EUIButton = true }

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

local function rects_overlap(a, b)
  return a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h
end

local function assert_rect_inside(inner, outer, label)
  assert.is_true(inner.w > 0, label .. " 宽度应为正数")
  assert.is_true(inner.h > 0, label .. " 高度应为正数")
  assert.is_true(inner.x >= outer.x - 1, label .. " 左侧越界")
  assert.is_true(inner.y >= outer.y - 1, label .. " 顶部越界")
  assert.is_true(inner.x + inner.w <= outer.x + outer.w + 1, label .. " 右侧越界")
  assert.is_true(inner.y + inner.h <= outer.y + outer.h + 1, label .. " 底部越界")
end

local function assert_visible_geometry(factory, sw, sh)
  local viewport = { x = 0, y = 0, w = sw, h = sh }
  for _, node in ipairs(factory.order) do
    if node:is_effectively_visible() then
      local rect = node:world_rect()
      assert_rect_inside(rect, viewport, node.name)
      if TEXT_KINDS[node.kind] then
        assert.is_true(node.FontSize >= MIN_FONT_SIZE, node.name .. " 字号应不小于 12")
        assert.is_true(rect.h >= node.FontSize, node.name .. " 文本高度应容纳字号")
      end
    end
  end
end

local function snapshot_geometry(factory)
  local snapshot = {}
  for i, node in ipairs(factory.order) do
    local rect = node:world_rect()
    snapshot[i] = {
      name = node.name,
      x = rect.x,
      y = rect.y,
      w = rect.w,
      h = rect.h,
      font_size = node.FontSize,
      visible = node:is_effectively_visible(),
    }
  end
  return snapshot
end

local function count_subtree(node)
  local total = 1
  for _, child in ipairs(node.children) do
    total = total + count_subtree(child)
  end
  return total
end

local function mount_panel(panel)
  return Spoke.SpokeTree.spawn_manual(Spoke.LambdaEpoch.new(function(builder)
    panel:attach_spoke(builder)
  end))
end

describe("client.arena_panels ColorPanel 进房选色面板", function()
  it("原生选色构造链同步写入遮罩与提交反馈，释放后停止投影", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.ColorPanel.new(factory):Init()
    local mask = factory.nodes.color_modal_mask
    local button = factory.nodes.color_5_button
    assert.is_true(panel:Relayout(1280, 720))
    assert.are.same({ width = 1280, height = 720 }, mask.Size)
    panel:Update(make_view(nil))
    assert.is_true(mask.Visible)
    assert.is_false(button.Disabled)
    assert.is_true(panel:begin_select(5, "color-5"))
    assert.is_true(button.Disabled)
    assert.are.equal("已提交配色，等待服务端确认", factory.nodes.color_status.Text)
    panel:dispose()
    local layout_writes, visibility_writes = mask.set_size_calls, mask.set_visible_calls
    panel:Relayout(720, 1280)
    panel:Update(make_view(5))
    panel:set_visible(false)
    assert.is_false(panel:begin_select(6, "color-6"))
    assert.are.equal(layout_writes, mask.set_size_calls)
    assert.are.equal(visibility_writes, mask.set_visible_calls)
  end)

  it("手动树冲刷选色提交、确认与画幅，同值跳过 setter", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.ColorPanel.new(factory):Init()
    local tree = mount_panel(panel)
    local status = factory.nodes.color_status
    local card = factory.nodes.color_5_card
    local button = factory.nodes.color_5_button
    panel:Update(make_view(nil))
    panel:Relayout(1920, 1080)
    assert.is_false(card.Visible)
    tree:flush()
    assert.is_true(card.Visible)
    local text_writes, color_writes = status.set_text_calls, card.set_color_calls
    local layout_writes, touch_writes = card.set_position_calls, button.set_disabled_calls
    panel:Update(make_view(nil))
    panel:Relayout(1920, 1080)
    tree:flush()
    assert.are.equal(text_writes, status.set_text_calls)
    assert.are.equal(color_writes, card.set_color_calls)
    assert.are.equal(layout_writes, card.set_position_calls)
    assert.are.equal(touch_writes, button.set_disabled_calls)
    assert.is_true(panel:begin_select(5, "color-5"))
    assert.is_false(button.Disabled)
    tree:flush()
    assert.is_true(button.Disabled)
    assert.are.equal(text_writes + 1, status.set_text_calls)
    assert.are.equal(color_writes + 1, card.set_color_calls)
    assert.are.equal(touch_writes + 1, button.set_disabled_calls)
    panel:Update(make_view(5))
    panel:Relayout(720, 1280)
    tree:flush()
    assert.is_false(card.Visible)
    assert.are.equal(5, panel:view().confirmed_color_index)
    assert.is_true(card.set_position_calls > layout_writes)
    assert.are.equal(color_writes + 1, card.set_color_calls)
    assert.is_nil(tree.fault)
    tree:dispose()
  end)

  it("Init 经注入工厂创建并缓存 12 色可区分选项，重复 Init 不重复创建", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.ColorPanel.new(factory)
    panel:Init()
    local tree = mount_panel(panel)
    local first_count = factory.create_count
    local mask = factory.nodes.color_modal_mask
    local bg = factory.nodes.color_modal_bg
    assert.is_not_nil(mask)
    assert.is_not_nil(bg)
    assert.is_nil(mask.parent, "全屏遮罩应为顶层节点")
    assert.is_nil(bg.parent, "弹窗底板应为顶层节点")
    assert.are.equal(COLOR_COUNT + 3, #bg.children, "底板应恰好包含标题、提示、状态与 12 张色卡")
    assert.are.equal(#factory.order, 1 + count_subtree(bg), "不应创建游离或多余的节点")
    for i = 1, COLOR_COUNT do
      local prefix = "color_" .. tostring(i)
      local card = factory.nodes[prefix .. "_card"]
      local swatch = factory.nodes[prefix .. "_swatch"]
      local button = factory.nodes[prefix .. "_button"]
      assert.is_not_nil(card, prefix .. " 应有色卡节点")
      assert.is_not_nil(swatch, prefix .. " 应有色块节点")
      assert.is_not_nil(button, prefix .. " 应有按钮节点")
      assert.are.equal(bg, card.parent, "色卡应挂在弹窗底板内")
      assert.are.equal(card, swatch.parent, "色块应挂在色卡容器内")
      assert.are.equal(card, button.parent, "按钮应挂在色卡容器内")
      assert.are.equal(2, #card.children, "每张色卡应恰好含 1 个色块与 1 个按钮")
    end
    for _, node in ipairs(factory.order) do
      assert.is_false(node.Visible, node.name .. " 初始应隐藏")
    end

    panel:Update(nil)
    tree:flush()
    local view = panel:view()
    assert.are.equal(COLOR_COUNT, #view.colors)
    local shared_palette = ArenaViewApi.Config.PALETTE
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
      local button_label = factory.nodes["color_" .. tostring(i) .. "_button_text"]
      assert.is_not_nil(swatch)
      assert.is_not_nil(button)
      assert.is_not_nil(button_label, "按钮文案应由子标签承载")
      assert.are.equal(button, button_label.parent, "按钮文案标签应挂在按钮色块内")
      assert.are.equal(color.label, button_label.Text)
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
    tree:dispose()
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
    local tree = mount_panel(panel)
    local initial_count = factory.create_count
    panel:Update(make_view(nil))
    tree:flush()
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
    tree:flush()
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
    tree:flush()
    assert.are.equal(5, panel:view().confirmed_color_index)
    assert.is_nil(panel:view().pending_color_index)
    assert.are.equal(5, panel:view().selected_color_index)
    assert.is_false(panel:view().visible)
    assert.is_true(panel:view().status_text:find(panel:view().colors[5].label, 1, true) ~= nil)
    assert.are.equal(5, server_view.snakes[1].color_index)

    panel:Update(make_view(9))
    tree:flush()
    assert.are.equal(9, panel:view().confirmed_color_index)
    assert.is_false(panel:view().visible)
    assert.are.equal(initial_count, factory.create_count)
    tree:dispose()
  end)

  it("Relayout 在多分辨率与竖屏下原地重排 12 色，零新建零查找且保持可读", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.ColorPanel.new(factory)
    assert.has_error(function()
      panel:Relayout(1920, 1080)
    end)
    panel:Init()
    local tree = mount_panel(panel)
    panel:Update(nil)
    tree:flush()
    local initial_count = factory.create_count
    local title = factory.nodes.color_title
    local bg = factory.nodes.color_modal_bg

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
      tree:flush()
      assert_visible_geometry(factory, sw, sh)
      local bg_rect = bg:world_rect()
      local columns_by_swatch_x = {}
      local rows_by_swatch_y = {}
      local column_count = 0
      local row_count = 0
      local cards = {}
      for i = 1, COLOR_COUNT do
        local prefix = "color_" .. tostring(i)
        local card = factory.nodes[prefix .. "_card"]
        local swatch = factory.nodes[prefix .. "_swatch"]
        local button = factory.nodes[prefix .. "_button"]
        assert.is_true(card:is_effectively_visible(), card.name .. " 应可见")
        assert.is_true(swatch:is_effectively_visible(), swatch.name .. " 应可见")
        assert.is_true(button:is_effectively_visible(), button.name .. " 应可见")
        local card_rect = card:world_rect()
        local swatch_rect = swatch:world_rect()
        local button_rect = button:world_rect()
        assert_rect_inside(card_rect, bg_rect, card.name)
        assert_rect_inside(swatch_rect, card_rect, swatch.name)
        assert_rect_inside(button_rect, card_rect, button.name)
        assert.is_false(rects_overlap(swatch_rect, button_rect), card.name .. " 色块与按钮不应重叠")
        cards[#cards + 1] = card_rect
        if columns_by_swatch_x[swatch_rect.x] == nil then
          columns_by_swatch_x[swatch_rect.x] = 0
          column_count = column_count + 1
        end
        columns_by_swatch_x[swatch_rect.x] = columns_by_swatch_x[swatch_rect.x] + 1
        if rows_by_swatch_y[swatch_rect.y] == nil then
          rows_by_swatch_y[swatch_rect.y] = true
          row_count = row_count + 1
        end
      end
      for i = 1, #cards do
        for j = i + 1, #cards do
          assert.is_false(rects_overlap(cards[i], cards[j]), "同一行/列的色卡不应重叠")
        end
      end
      assert.are.equal(expected_columns, column_count, "颜色网格列数应适配横竖屏")
      assert.are.equal(math.ceil(COLOR_COUNT / expected_columns), row_count, "颜色网格行数应随列数变化")
      for _, count in pairs(columns_by_swatch_x) do
        assert.are.equal(COLOR_COUNT / expected_columns, count, "每列色块数量应均匀")
      end
      title_font_by_width[sw] = title.FontSize
      assert.are.equal(initial_count, factory.create_count)
    end
    assert.is_true(title_font_by_width[1280] < title_font_by_width[1920])
    assert.is_true(title_font_by_width[1920] < title_font_by_width[2560])

    assert.is_true(panel:Relayout(1920, 1080))
    tree:flush()
    local snapshot = snapshot_geometry(factory)
    local layout_width = factory.layout_width
    local layout_height = factory.layout_height
    assert.is_false(panel:Relayout(0, 1080))
    assert.is_false(panel:Relayout(1920, -1))
    assert.is_false(panel:Relayout(0 / 0, 1080))
    assert.is_false(panel:Relayout(1920, 0 / 0))
    assert.is_false(panel:Relayout(-1, 1080))
    assert.is_false(panel:Relayout(math.huge, 1080))
    assert.is_false(panel:Relayout(nil, 1080))
    assert.is_false(panel:Relayout(1920, nil))
    assert.are.same(snapshot, snapshot_geometry(factory), "无效分辨率不得改动现有几何")
    assert.are.equal(layout_width, factory.layout_width)
    assert.are.equal(layout_height, factory.layout_height)
    assert.are.equal(initial_count, factory.create_count)
    tree:dispose()
  end)
end)
