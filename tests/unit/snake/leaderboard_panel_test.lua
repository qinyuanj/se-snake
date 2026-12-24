local Protocol = require("common.arena_messages.api").Protocol
local UiKit = require("client.arena_panels.api")
local FakeUiFactory = require("tests.support.fake_ui_factory")
local Spoke = require("common.packages.spoke.api")

local MAX_VISIBLE_ENTRIES = 10
local MIN_FONT_SIZE = 12
local TEXT_KINDS = { EUITextLabel = true, EUIButton = true }

local function leaderboard_message(seq, board, data_version, entries)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.LEADERBOARD, seq, {
    board = board,
    data_version = data_version,
    entries = entries,
  })
end

local function full_entries(prefix, count)
  local entries = {}
  for i = 1, count do
    entries[i] = { rank = i, account_id = prefix .. "-" .. tostring(i), value = 100 - i }
  end
  return entries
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

describe("client.arena_panels LeaderboardPanel 榜单面板", function()
  it("Init 经注入工厂创建并缓存两块榜单行与平台展示区，重复 Init 不重复创建", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.LeaderboardPanel.new(factory)
    panel:Init()
    local first_count = factory.create_count
    local mask = factory.nodes.leaderboard_modal_mask
    local bg = factory.nodes.leaderboard_modal_bg
    assert.is_not_nil(mask)
    assert.is_not_nil(bg)
    assert.is_nil(mask.parent, "全屏遮罩应为顶层节点")
    assert.is_nil(bg.parent, "弹窗底板应为顶层节点")
    assert.are.equal(#factory.order, 1 + count_subtree(bg), "不应创建游离或多余的节点")
    local expected_direct = {
      "leaderboard_title",
      "leaderboard_subtitle",
      "leaderboard_tab_kills",
      "leaderboard_tab_revives",
      "leaderboard_tab_contribution",
      "leaderboard_tab_coins",
      "leaderboard_kills_card",
      "leaderboard_revives_card",
      "leaderboard_platform_title",
      "leaderboard_platform_contribution_card",
      "leaderboard_platform_coins_card",
    }
    assert.are.equal(#expected_direct, #bg.children, "底板直接子节点应恰好为标题、副标题、两块榜单卡与平台展示节点")
    local direct_children = {}
    for _, child in ipairs(bg.children) do
      direct_children[child.name] = child
    end
    for _, node in ipairs(factory.order) do
      assert.is_false(node.Visible, node.name .. " 初始应隐藏")
    end
    for _, board_id in ipairs({ "kills", "revives" }) do
      local prefix = "leaderboard_" .. board_id
      local card = direct_children[prefix .. "_card"]
      assert.is_not_nil(card, prefix .. " 应有独立子卡")
      local expected_children = {
        prefix .. "_title",
        prefix .. "_rank_caption",
        prefix .. "_player_caption",
        prefix .. "_value_caption",
        prefix .. "_empty",
      }
      for row = 1, MAX_VISIBLE_ENTRIES do
        local row_prefix = prefix .. "_row_" .. tostring(row)
        expected_children[#expected_children + 1] = row_prefix .. "_rank"
        expected_children[#expected_children + 1] = row_prefix .. "_player"
        expected_children[#expected_children + 1] = row_prefix .. "_value"
      end
      assert.are.equal(#expected_children, #card.children, prefix .. " 子卡应恰好含标题、表头、空态与 10 行节点")
      local children_by_name = {}
      for _, child in ipairs(card.children) do
        children_by_name[child.name] = child
      end
      for _, name in ipairs(expected_children) do
        local node = children_by_name[name]
        assert.is_not_nil(node, name .. " 应挂在榜单子卡内")
        assert.are.equal(card, node.parent, name .. " 的父节点应为榜单子卡")
      end
      assert.is_nil(factory.nodes[prefix .. "_row_11_rank"])
    end
    for _, platform_id in ipairs({ "contribution", "coins" }) do
      local prefix = "leaderboard_platform_" .. platform_id
      local card = direct_children[prefix .. "_card"]
      assert.is_not_nil(card, prefix .. " 应有独立子卡")
      assert.are.equal(2, #card.children, prefix .. " 子卡应恰好含名称与来源两个文本节点")
      for _, suffix in ipairs({ "_title", "_source" }) do
        local node = factory.nodes[prefix .. suffix]
        assert.is_not_nil(node, prefix .. suffix .. " 应存在")
        assert.are.equal(card, node.parent, prefix .. suffix .. " 的父节点应为平台子卡")
      end
    end
    assert.are.equal("贡献榜", factory.nodes.leaderboard_platform_contribution_title.Text)
    assert.are.equal("投币榜", factory.nodes.leaderboard_platform_coins_title.Text)

    panel:Init()
    assert.are.equal(first_count, factory.create_count)
    assert.are.equal(first_count, #factory.order)
    assert.has_error(function()
      UiKit.LeaderboardPanel.new(nil)
    end)
  end)

  it("Update 与 apply_message 原样投影服务端人屠榜/复活榜排名与数值，并只保留真人", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.LeaderboardPanel.new(factory)
    panel:Init()
    local initial_count = factory.create_count

    panel:Update(nil)
    assert.is_true(factory.nodes.leaderboard_kills_title.Visible)
    assert.are.equal("人屠榜", factory.nodes.leaderboard_kills_title.Text)
    assert.are.equal("复活榜", factory.nodes.leaderboard_revives_title.Text)
    assert.is_true(factory.nodes.leaderboard_kills_empty.Visible)
    assert.are.equal("暂无上榜数据", factory.nodes.leaderboard_kills_empty.Text)
    assert.is_false(factory.nodes.leaderboard_platform_contribution_title.Visible)
    assert.are.equal("贡献榜", factory.nodes.leaderboard_platform_contribution_title.Text)
    assert.is_true(factory.nodes.leaderboard_platform_contribution_source.Text:find("平台默认", 1, true) ~= nil)
    assert.is_false(factory.nodes.leaderboard_platform_coins_title.Visible)
    assert.are.equal("投币榜", factory.nodes.leaderboard_platform_coins_title.Text)
    assert.is_true(factory.nodes.leaderboard_platform_coins_source.Text:find("不自建", 1, true) ~= nil)

    local platform = panel:view().platform_boards
    assert.are.equal(2, #platform)
    assert.are.equal(Protocol.PLATFORM_LEADERBOARD_BOARDS.CONTRIBUTION.id, platform[1].id)
    assert.are.equal("platform_default", platform[1].source)
    assert.is_false(platform[1].self_hosted)
    assert.are.equal("贡献榜", platform[1].title)
    assert.are.equal(Protocol.PLATFORM_LEADERBOARD_BOARDS.COINS.id, platform[2].id)
    assert.are.equal("platform_default", platform[2].source)
    assert.is_false(platform[2].self_hosted)
    assert.are.equal("投币榜", platform[2].title)

    local kills = leaderboard_message(20, Protocol.LEADERBOARD_BOARDS.KILLS, 3, {
      { rank = 2, account_id = "acc-2", value = 9 },
      { rank = 5, account_id = "acc-1", value = 4 },
    })
    panel:Update(kills)
    local kills_view = panel:view().boards_by_id.kills
    assert.is_true(kills_view.has_data)
    assert.are.equal(3, kills_view.data_version)
    assert.are.equal(2, #kills_view.entries)
    assert.are.equal(2, kills_view.entries[1].rank)
    assert.are.equal("acc-2", kills_view.entries[1].account_id)
    assert.are.equal(9, kills_view.entries[1].value)
    assert.are.equal(5, kills_view.entries[2].rank)
    assert.are.equal("acc-1", kills_view.entries[2].account_id)
    assert.are.equal(4, kills_view.entries[2].value)

    assert.are.equal("排名", factory.nodes.leaderboard_kills_rank_caption.Text)
    assert.are.equal("玩家", factory.nodes.leaderboard_kills_player_caption.Text)
    assert.are.equal("击杀", factory.nodes.leaderboard_kills_value_caption.Text)
    assert.is_false(factory.nodes.leaderboard_kills_empty.Visible)
    assert.is_true(factory.nodes.leaderboard_kills_row_1_rank.Visible)
    assert.are.equal("2", factory.nodes.leaderboard_kills_row_1_rank.Text)
    assert.are.equal("acc-2", factory.nodes.leaderboard_kills_row_1_player.Text)
    assert.are.equal("9", factory.nodes.leaderboard_kills_row_1_value.Text)
    assert.are.equal("5", factory.nodes.leaderboard_kills_row_2_rank.Text)
    assert.are.equal("acc-1", factory.nodes.leaderboard_kills_row_2_player.Text)
    assert.are.equal("4", factory.nodes.leaderboard_kills_row_2_value.Text)
    assert.is_false(factory.nodes.leaderboard_kills_row_3_rank.Visible)

    local revives = leaderboard_message(21, Protocol.LEADERBOARD_BOARDS.REVIVES, 2, {
      { rank = 1, account_id = "acc-9", value = 12 },
    })
    assert.is_true(panel:apply_message(revives))
    assert.is_true(factory.nodes.leaderboard_tab_revives:simulate_click())
    assert.is_false(factory.nodes.leaderboard_kills_card.Visible)
    assert.is_true(factory.nodes.leaderboard_revives_card.Visible)
    assert.are.equal("复活", factory.nodes.leaderboard_revives_value_caption.Text)
    assert.are.equal("1", factory.nodes.leaderboard_revives_row_1_rank.Text)
    assert.are.equal("acc-9", factory.nodes.leaderboard_revives_row_1_player.Text)
    assert.are.equal("12", factory.nodes.leaderboard_revives_row_1_value.Text)
    assert.are.equal("acc-2", factory.nodes.leaderboard_kills_row_1_player.Text)
    assert.are.equal(2, #panel:view().boards_by_id.kills.entries)

    assert.is_true(factory.nodes.leaderboard_tab_kills:simulate_click())
    local mixed = leaderboard_message(22, Protocol.LEADERBOARD_BOARDS.KILLS, 4, {
      { rank = 1, account_id = "acc-real", value = 8 },
      { rank = 2, account_id = "npc-1", value = 99, kind = Protocol.ENTITY_KINDS.NPC },
      { rank = 3, account_id = "acc-real-2", value = 2 },
    })
    assert.is_true(panel:apply_message(mixed))
    local real_view = panel:view().boards_by_id.kills
    assert.are.equal(2, #real_view.entries)
    assert.are.equal(1, real_view.entries[1].rank)
    assert.are.equal("acc-real", real_view.entries[1].account_id)
    assert.are.equal(3, real_view.entries[2].rank)
    assert.are.equal("acc-real-2", real_view.entries[2].account_id)
    assert.are.equal("acc-real", factory.nodes.leaderboard_kills_row_1_player.Text)
    assert.are.equal("acc-real-2", factory.nodes.leaderboard_kills_row_2_player.Text)
    assert.is_false(factory.nodes.leaderboard_kills_row_3_rank.Visible)

    local stale = leaderboard_message(23, Protocol.LEADERBOARD_BOARDS.KILLS, 3, {
      { rank = 1, account_id = "stale", value = 1 },
    })
    assert.is_false(panel:apply_message(stale))
    assert.are.equal("acc-real", factory.nodes.leaderboard_kills_row_1_player.Text)
    local unknown_board = leaderboard_message(24, "contribution", 1, {})
    assert.is_false(panel:apply_message(unknown_board))
    assert.are.equal(initial_count, factory.create_count)
  end)

  it("外部 Manual 树在冲刷前零写，同版回放立即拷贝且等值不穿透", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.LeaderboardPanel.new(factory):Init()
    local tree = Spoke.SpokeTree.spawn_manual(Spoke.LambdaEpoch.new(function(builder) panel:attach_spoke(builder) end))
    local row = factory.nodes.leaderboard_kills_row_1_value
    local writes = row.set_text_calls
    local message = leaderboard_message(1, "kills", 1, { { rank = 1, account_id = "acc-1", value = 5 } })
    panel:Relayout(1920, 1080)
    assert.is_true(panel:apply_message(message))
    message.entries[1].value = 8
    assert.are.equal(writes, row.set_text_calls)
    tree:flush()
    assert.are.equal("5", row.Text)
    assert.is_true(row.Visible)
    assert.is_true(panel:apply_message(message))
    assert.are.equal("5", row.Text)
    tree:flush()
    assert.are.equal("8", row.Text)
    writes = row.set_text_calls
    assert.is_true(panel:apply_message(message))
    tree:flush()
    assert.are.equal(writes, row.set_text_calls)
    assert.is_nil(tree.fault)
    panel:dispose()
    tree:dispose()
    factory:dispose()
  end)

  it("Relayout 在横屏与竖屏下原地重排两块榜单和平台展示区，零新建零查找", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.LeaderboardPanel.new(factory)
    assert.has_error(function()
      panel:Relayout(1920, 1080)
    end)
    panel:Init()
    panel:Update(nil)
    assert.is_true(panel:apply_message(leaderboard_message(
      30,
      Protocol.LEADERBOARD_BOARDS.KILLS,
      1,
      full_entries("kills", MAX_VISIBLE_ENTRIES)
    )))
    assert.is_true(panel:apply_message(leaderboard_message(
      31,
      Protocol.LEADERBOARD_BOARDS.REVIVES,
      1,
      full_entries("revives", MAX_VISIBLE_ENTRIES)
    )))
    local initial_count = factory.create_count
    local title = factory.nodes.leaderboard_title
    local kills_title = factory.nodes.leaderboard_kills_title
    local revives_title = factory.nodes.leaderboard_revives_title
    local platform_title = factory.nodes.leaderboard_platform_title

    local resolutions = {
      { 1920, 1080, false },
      { 1280, 720, false },
      { 2560, 1440, false },
      { 720, 1280, true },
      { 1024, 600, false },
      { 844, 390, false },
    }
    local title_font_by_width = {}
    for _, resolution in ipairs(resolutions) do
      local sw = resolution[1]
      local sh = resolution[2]
      local portrait = resolution[3]
      assert.is_true(panel:Relayout(sw, sh))
      assert_visible_geometry(factory, sw, sh)
      local bg_rect = factory.nodes.leaderboard_modal_bg:world_rect()
      local stretch = assert(factory.nodes.leaderboard_modal_bg.StretchArea)
      local safe_bg_rect = {
        x = bg_rect.x + stretch.left,
        y = bg_rect.y + stretch.top,
        w = bg_rect.w - stretch.left - stretch.right,
        h = bg_rect.h - stretch.top - stretch.bottom,
      }
      local kills_card = factory.nodes.leaderboard_kills_card
      local revives_card = factory.nodes.leaderboard_revives_card
      local kills_card_rect = kills_card:world_rect()
      local revives_card_rect = revives_card:world_rect()
      local kills_title_rect = kills_title:world_rect()
      local revives_title_rect = revives_title:world_rect()
      assert.is_true(title:is_effectively_visible())
      assert.is_true(factory.nodes.leaderboard_tab_kills:simulate_click())
      assert.is_false(platform_title:is_effectively_visible())
      assert_rect_inside(kills_card_rect, safe_bg_rect, kills_card.name .. " 九宫格边框")
      assert_rect_inside(revives_card_rect, safe_bg_rect, revives_card.name .. " 九宫格边框")
      assert_rect_inside(title:world_rect(), safe_bg_rect, "leaderboard_title 九宫格边框")
      assert_rect_inside(factory.nodes.leaderboard_subtitle:world_rect(), safe_bg_rect, "leaderboard_subtitle 九宫格边框")
      assert_rect_inside(platform_title:world_rect(), safe_bg_rect, "leaderboard_platform_title 九宫格边框")
      assert.is_false(rects_overlap(kills_card_rect, revives_card_rect), "两块榜单卡不应重叠")
      if portrait then
        assert.are.equal(kills_card_rect.x, revives_card_rect.x, "竖屏双榜应同列")
        assert.is_true(kills_card_rect.y + kills_card_rect.h <= revives_card_rect.y + 1, "竖屏双榜应上下排列")
        assert.are.equal(kills_title_rect.x, revives_title_rect.x)
        assert.is_true(kills_title_rect.y < revives_title_rect.y)
      else
        assert.are.equal(kills_card_rect.y, revives_card_rect.y, "横屏双榜应同行")
        assert.is_true(kills_card_rect.x + kills_card_rect.w <= revives_card_rect.x + 1, "横屏双榜应并排排列")
        assert.are.equal(kills_title_rect.y, revives_title_rect.y)
        assert.is_true(kills_title_rect.x < revives_title_rect.x)
      end
      for _, board_id in ipairs({ "kills", "revives" }) do
        assert.is_true(factory.nodes["leaderboard_tab_" .. board_id]:simulate_click())
        local prefix = "leaderboard_" .. board_id
        local card = factory.nodes[prefix .. "_card"]
        local card_rect = card:world_rect()
        for _, suffix in ipairs({ "_title", "_rank_caption", "_player_caption", "_value_caption" }) do
          local node = factory.nodes[prefix .. suffix]
          assert.is_true(node:is_effectively_visible(), node.name .. " 应可见")
          assert_rect_inside(node:world_rect(), card_rect, node.name)
        end
        local previous_row_rect = nil
        -- 844×390 的安全高度只能容纳 1 行，其余画幅可容纳全部 10 行。
        local visible_row_count = sh == 390 and 1 or MAX_VISIBLE_ENTRIES
        for row = 1, MAX_VISIBLE_ENTRIES do
          local row_prefix = prefix .. "_row_" .. tostring(row)
          local rank = factory.nodes[row_prefix .. "_rank"]
          local player = factory.nodes[row_prefix .. "_player"]
          local value = factory.nodes[row_prefix .. "_value"]
          local should_be_visible = row <= visible_row_count
          for _, node in ipairs({ rank, player, value }) do
            assert.are.equal(
              should_be_visible,
              node:is_effectively_visible(),
              node.name .. " 可见性应与可见行数一致"
            )
            assert_rect_inside(node:world_rect(), card_rect, node.name)
          end
          if should_be_visible then
            local rank_rect = rank:world_rect()
            local player_rect = player:world_rect()
            local value_rect = value:world_rect()
            assert.are.equal(rank_rect.y, player_rect.y, row_prefix .. " 同行应共基线")
            assert.are.equal(player_rect.y, value_rect.y, row_prefix .. " 同行应共基线")
            assert.is_true(rank_rect.x + rank_rect.w <= player_rect.x + 1, row_prefix .. " 排名与玩家列不应重叠")
            assert.is_true(player_rect.x + player_rect.w <= value_rect.x + 1, row_prefix .. " 玩家与数值列不应重叠")
            local row_rect = {
              x = rank_rect.x,
              y = rank_rect.y,
              w = value_rect.x + value_rect.w - rank_rect.x,
              h = rank_rect.h,
            }
            if previous_row_rect ~= nil then
              assert.is_true(previous_row_rect.y + previous_row_rect.h <= row_rect.y + 1, "榜单行不应垂直重叠")
              assert.is_false(rects_overlap(previous_row_rect, row_rect), "相邻榜单行不应重叠")
            end
            previous_row_rect = row_rect
          else
            previous_row_rect = nil
          end
        end
      end
      local platform_cards = {}
      for _, platform_id in ipairs({ "contribution", "coins" }) do
        assert.is_true(factory.nodes["leaderboard_tab_" .. platform_id]:simulate_click())
        assert_visible_geometry(factory, sw, sh)
        assert.is_true(platform_title:is_effectively_visible())
        assert.is_false(kills_card.Visible)
        assert.is_false(revives_card.Visible)
        local prefix = "leaderboard_platform_" .. platform_id
        local card = factory.nodes[prefix .. "_card"]
        local card_rect = card:world_rect()
        assert.is_true(card:is_effectively_visible(), card.name .. " 应可见")
        local other = platform_id == "contribution" and "coins" or "contribution"
        assert.is_false(factory.nodes["leaderboard_platform_" .. other .. "_card"].Visible)
        assert.are.equal(platform_id, panel:view().selected_board)
        local color = factory.nodes["leaderboard_tab_" .. platform_id].Color
        assert.are.same({ r = 255, g = 224, b = 130, a = 255 }, color)
        assert_rect_inside(card_rect, safe_bg_rect, card.name .. " 九宫格边框")
        local title_node = factory.nodes[prefix .. "_title"]
        local source_node = factory.nodes[prefix .. "_source"]
        assert_rect_inside(title_node:world_rect(), card_rect, title_node.name)
        assert_rect_inside(source_node:world_rect(), card_rect, source_node.name)
        assert.is_false(rects_overlap(title_node:world_rect(), source_node:world_rect()), "平台名称与来源不应重叠")
        platform_cards[#platform_cards + 1] = card_rect
      end
      assert.is_false(rects_overlap(platform_cards[1], platform_cards[2]), "平台展示卡不应重叠")
      assert.are.equal(initial_count, factory.create_count)
      title_font_by_width[sw] = title.FontSize
    end
    assert.is_true(title_font_by_width[1280] < title_font_by_width[1920])
    assert.is_true(title_font_by_width[1920] < title_font_by_width[2560])

    assert.is_true(factory.nodes.leaderboard_tab_kills:simulate_click())
    assert.is_true(panel:Relayout(1920, 1080))
    assert.is_true(factory.nodes.leaderboard_kills_row_10_rank.Visible)
    local snapshot = snapshot_geometry(factory)
    local layout_width = factory.layout_width
    local layout_height = factory.layout_height
    assert.is_false(panel:Relayout(0, 1080))
    assert.is_false(panel:Relayout(1920, 0))
    assert.is_false(panel:Relayout(-1, 1080))
    assert.is_false(panel:Relayout(0 / 0, 1080))
    assert.is_false(panel:Relayout(1920, 0 / 0))
    assert.is_false(panel:Relayout(math.huge, 1080))
    assert.is_false(panel:Relayout(nil, 1080))
    assert.is_false(panel:Relayout(1920, nil))
    assert.are.same(snapshot, snapshot_geometry(factory), "无效分辨率不得改动现有几何")
    assert.are.equal(layout_width, factory.layout_width)
    assert.are.equal(layout_height, factory.layout_height)
    assert.are.equal(initial_count, factory.create_count)
  end)
end)

describe("R4榜单昵称：LeaderboardPanel 玩家列展示 display_name 并回退令牌", function()
  it("R4榜单昵称：有 display_name 显示昵称，无 display_name 回退 account_id，切换消息不残留旧昵称且拒绝非法昵称", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.LeaderboardPanel.new(factory)
    panel:Init()

    local first = leaderboard_message(1, Protocol.LEADERBOARD_BOARDS.KILLS, 1, {
      { rank = 1, account_id = "_b64_abc", value = 12, display_name = "一只小飘飘," },
      { rank = 2, account_id = "_b64_def", value = 5 },
    })
    assert.is_true(panel:apply_message(first))
    local encoded = assert(Protocol.encode(first))
    local wire_message = assert(Protocol.decode(encoded))
    assert.is_true(panel:Update(wire_message) ~= nil)
    assert.are.equal("一只小飘飘,", factory.nodes.leaderboard_kills_row_1_player.Text)
    assert.are.equal("_b64_def", factory.nodes.leaderboard_kills_row_2_player.Text)
    assert.are.equal("一只小飘飘,", panel:view().boards_by_id.kills.entries[1].display_text)
    assert.are.equal("_b64_abc", panel:view().boards_by_id.kills.entries[1].account_id)

    assert.is_true(panel:apply_message(leaderboard_message(
      2,
      Protocol.LEADERBOARD_BOARDS.KILLS,
      2,
      { { rank = 1, account_id = "_b64_abc", value = 13 } }
    )))
    assert.are.equal("_b64_abc", factory.nodes.leaderboard_kills_row_1_player.Text, "后续无昵称消息须清掉池槽旧昵称")
    assert.is_false(factory.nodes.leaderboard_kills_row_2_rank.Visible)
    assert.are.equal("", factory.nodes.leaderboard_kills_row_2_player.Text)
    panel:set_visible(false)
    assert.is_true(panel:apply_message(leaderboard_message(3, "kills", 2, {
      { rank = 1, account_id = "_b64_abc", value = 14 },
    })))
    assert.is_false(factory.nodes.leaderboard_kills_row_1_rank.Visible)
    panel:set_visible(true)
    assert.are.equal("14", factory.nodes.leaderboard_kills_row_1_value.Text)

    local invalid_cases = {
      "",
      string.rep("a", 65),
      123,
      false,
    }
    for _, bad in ipairs(invalid_cases) do
      local ok, err = panel:apply_message({
        type = Protocol.MESSAGE_TYPES.LEADERBOARD,
        channel = Protocol.CHANNELS.LEADERBOARD,
        board = Protocol.LEADERBOARD_BOARDS.KILLS,
        data_version = 3,
        entries = { { rank = 1, account_id = "acc-x", value = 1, display_name = bad } },
      })
      assert.is_false(ok, "非法 display_name 应被拒绝: " .. tostring(bad))
      assert.is_not_nil(err)
    end
    assert.are.equal("_b64_abc", factory.nodes.leaderboard_kills_row_1_player.Text, "拒绝非法消息不得污染现有行")
  end)
end)
