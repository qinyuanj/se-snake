local Protocol = require("common.arena_messages.api").Protocol
local FakeHost = require("tests.support.fake_host")
local FakeWorld = require("tests.support.fake_world")
local ClientApp = require("client.gate.api")

local function fire_board(remote, seq, board, data_version, entries)
  local msg = Protocol.new_message(Protocol.MESSAGE_TYPES.LEADERBOARD, seq, {
    board = board,
    data_version = data_version,
    entries = entries,
  })
  remote.OnClientEvent:Fire(assert(Protocol.encode(msg)))
end

describe("client.gate Bootstrap 榜单面板宿主适配", function()
  local fake, restore

  before_each(function()
    ClientApp.Bootstrap.dispose()
    fake = FakeHost.new()
    fake:install()
  end)

  after_each(function()
    ClientApp.Bootstrap.dispose()
    if restore ~= nil then
      restore()
      restore = nil
    end
    fake:uninstall()
  end)

  it("create_leaderboard_panel 自动消费 leaderboard 消息并在 dispose 后停止响应", function()
    local ui
    ui, restore = FakeWorld.install_ui(
      fake,
      { resolution = { x = 1280, y = 720 }, track_writes = false, with_enums = false }
    )
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1" }))
    local panel = assert(ClientApp.Bootstrap.create_leaderboard_panel())
    assert.is_not_nil(panel)
    assert.is_true(#ui.created >= 77)
    assert.is_false(ui.created[1].Visible)

    local remote = fake:remote(Protocol.CHANNELS.LEADERBOARD)
    local BOARDS = Protocol.LEADERBOARD_BOARDS
    fire_board(remote, 1, BOARDS.KILLS, 5, {
      { rank = 1, account_id = "acc-7", value = 21 },
      { rank = 2, account_id = "acc-2", value = 13 },
    })
    local kills = panel:view().boards_by_id.kills
    assert.are.equal(2, #kills.entries)
    assert.are.equal("21", kills.entries[1].value_text)
    assert.are.equal("acc-7", kills.entries[1].account_id)
    assert.is_false(ui.created[1].Visible)

    fire_board(remote, 2, BOARDS.REVIVES, 2, { { rank = 1, account_id = "acc-9", value = 8 } })
    assert.are.equal("acc-9", panel:view().boards_by_id.revives.entries[1].account_id)

    fire_board(remote, 3, BOARDS.KILLS, 4, { { rank = 1, account_id = "stale-player", value = 1 } })
    assert.are.equal("acc-7", panel:view().boards_by_id.kills.entries[1].account_id)

    assert.is_true(ClientApp.Bootstrap.dispose())
    fire_board(remote, 4, BOARDS.KILLS, 9, { { rank = 1, account_id = "after-dispose", value = 99 } })
    assert.are.equal("acc-7", panel:view().boards_by_id.kills.entries[1].account_id)
  end)
end)
