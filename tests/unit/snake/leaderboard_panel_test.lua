local Protocol = require("common.arena_messages.api").Protocol
local UiKit = require("client.arena_panels.api")
local FakeUiFactory = require("tests.support.fake_ui_factory")

local MAX_VISIBLE_ENTRIES = 10

local function leaderboard_message(seq, board, data_version, entries)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.LEADERBOARD, seq, {
    board = board,
    data_version = data_version,
    entries = entries,
  })
end

local function assert_node_inside_screen(node, sw, sh)
  assert.is_true(node.Position.x >= 0, node.name .. " 横坐标越界")
  assert.is_true(node.Position.y >= 0, node.name .. " 纵坐标越界")
  assert.is_true(node.Position.x + node.Size.width <= sw + 1, node.name .. " 右侧越界")
  assert.is_true(node.Position.y + node.Size.height <= sh + 1, node.name .. " 底部越界")
  assert.is_true(node.Size.width > 0, node.name .. " 宽度应为正数")
  assert.is_true(node.Size.height > 0, node.name .. " 高度应为正数")
end

describe("client.arena_panels LeaderboardPanel 榜单面板", function()
  it("Init 经注入工厂创建并缓存两块榜单行与平台展示区，重复 Init 不重复创建", function()
    assert.is_not_nil(UiKit.LeaderboardPanel, "client.arena_panels.api 应公开 LeaderboardPanel")
    local factory = FakeUiFactory.new()
    local panel = UiKit.LeaderboardPanel.new(factory)
    panel:Init()
    local first_count = factory.create_count
    assert.is_true(first_count >= 77, "榜单面板应一次建齐标题、榜单行与平台展示节点")
    for _, node in ipairs(factory.order) do
      assert.is_false(node.Visible, node.name .. " 初始应隐藏")
    end
    for _, board_id in ipairs({ "kills", "revives" }) do
      assert.is_not_nil(factory.nodes["leaderboard_" .. board_id .. "_title"])
      assert.is_not_nil(factory.nodes["leaderboard_" .. board_id .. "_rank_caption"])
      assert.is_not_nil(factory.nodes["leaderboard_" .. board_id .. "_player_caption"])
      assert.is_not_nil(factory.nodes["leaderboard_" .. board_id .. "_value_caption"])
      assert.is_not_nil(factory.nodes["leaderboard_" .. board_id .. "_empty"])
      for row = 1, MAX_VISIBLE_ENTRIES do
        local prefix = "leaderboard_" .. board_id .. "_row_" .. tostring(row)
        assert.is_not_nil(factory.nodes[prefix .. "_rank"])
        assert.is_not_nil(factory.nodes[prefix .. "_player"])
        assert.is_not_nil(factory.nodes[prefix .. "_value"])
      end
      assert.is_nil(factory.nodes["leaderboard_" .. board_id .. "_row_11_rank"])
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
    assert.is_true(factory.nodes.leaderboard_platform_contribution_title.Visible)
    assert.are.equal("贡献榜", factory.nodes.leaderboard_platform_contribution_title.Text)
    assert.is_true(factory.nodes.leaderboard_platform_contribution_source.Text:find("平台默认", 1, true) ~= nil)
    assert.is_true(factory.nodes.leaderboard_platform_coins_title.Visible)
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
    assert.are.equal("复活", factory.nodes.leaderboard_revives_value_caption.Text)
    assert.are.equal("1", factory.nodes.leaderboard_revives_row_1_rank.Text)
    assert.are.equal("acc-9", factory.nodes.leaderboard_revives_row_1_player.Text)
    assert.are.equal("12", factory.nodes.leaderboard_revives_row_1_value.Text)
    assert.are.equal("acc-2", factory.nodes.leaderboard_kills_row_1_player.Text)
    assert.are.equal(2, #panel:view().boards_by_id.kills.entries)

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

  it("Relayout 在横屏与竖屏下原地重排两块榜单和平台展示区，零新建零查找", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.LeaderboardPanel.new(factory)
    assert.has_error(function()
      panel:Relayout(1920, 1080)
    end)
    panel:Init()
    panel:Update(nil)
    local initial_count = factory.create_count
    local title = factory.nodes.leaderboard_title
    local kills_title = factory.nodes.leaderboard_kills_title
    local revives_title = factory.nodes.leaderboard_revives_title
    local first_row = factory.nodes.leaderboard_kills_row_1_rank
    local last_row = factory.nodes.leaderboard_kills_row_10_rank
    local platform_title = factory.nodes.leaderboard_platform_title

    local resolutions = {
      { 1920, 1080, false },
      { 1280, 720, false },
      { 2560, 1440, false },
      { 720, 1280, true },
      { 844, 390, false },
    }
    local title_font_by_width = {}
    for _, resolution in ipairs(resolutions) do
      local sw = resolution[1]
      local sh = resolution[2]
      local portrait = resolution[3]
      assert.is_true(panel:Relayout(sw, sh))
      assert_node_inside_screen(title, sw, sh)
      assert_node_inside_screen(kills_title, sw, sh)
      assert_node_inside_screen(revives_title, sw, sh)
      assert_node_inside_screen(first_row, sw, sh)
      assert_node_inside_screen(last_row, sw, sh)
      assert_node_inside_screen(platform_title, sw, sh)
      assert_node_inside_screen(factory.nodes.leaderboard_platform_contribution_title, sw, sh)
      assert_node_inside_screen(factory.nodes.leaderboard_platform_coins_source, sw, sh)
      assert.is_true(title.FontSize >= 12)
      assert.is_true(first_row.FontSize >= 12)
      assert.is_true(first_row.Size.height >= first_row.FontSize)
      assert.are.equal(initial_count, factory.create_count)
      if portrait then
        assert.are.equal(kills_title.Position.x, revives_title.Position.x)
        assert.is_true(kills_title.Position.y < revives_title.Position.y)
      else
        assert.are.equal(kills_title.Position.y, revives_title.Position.y)
        assert.is_true(kills_title.Position.x < revives_title.Position.x)
      end
      title_font_by_width[sw] = title.FontSize
    end
    assert.is_true(title_font_by_width[1280] < title_font_by_width[1920])
    assert.is_true(title_font_by_width[1920] < title_font_by_width[2560])

    assert.is_true(panel:Relayout(1920, 1080))
    local last_position = { x = title.Position.x, y = title.Position.y }
    assert.is_false(panel:Relayout(0, 1080))
    assert.is_false(panel:Relayout(1920, 0))
    assert.is_false(panel:Relayout(-1, 1080))
    assert.are.same(last_position, title.Position)
    assert.are.equal(initial_count, factory.create_count)
  end)
end)
