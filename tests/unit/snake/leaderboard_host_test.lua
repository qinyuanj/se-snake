local Protocol = require("common.arena_messages.api").Protocol
local FakeHost = require("tests.support.fake_host")
local Signal = require("tests.support.fake_services").Signal
local ClientApp = require("client.gate.api")

local function install_fake_ui(fake, resolution)
  local root = { kind = "EUIRootNode" }
  local eui_manager = {
    GetRootNode = function()
      return root
    end,
    GetDeviceResolution = function()
      return resolution
    end,
  }
  fake.services.Players = {
    LocalPlayer = {
      UserId = "acc-1",
      PlayerGui = {
        EuiManager = eui_manager,
      },
    },
  }

  local ui = {
    root = root,
    created = {},
  }
  local prev_world = _G.World
  local prev_vector2 = _G.Vector2
  _G.World = {
    CreateUnit = function(_, unit_type, values)
      local node = {
        unit_type = unit_type,
        Parent = values.Parent,
        Text = values.Text,
        Visible = values.Visible,
        FontSize = values.FontSize,
        Position = values.Position,
        Size = values.Size,
        OnClicked = Signal.new(),
      }
      ui.created[#ui.created + 1] = node
      return node
    end,
  }
  _G.Vector2 = {
    New = function(x, y)
      return { x = x, y = y }
    end,
  }
  return ui, function()
    _G.World = prev_world
    _G.Vector2 = prev_vector2
  end
end

local function leaderboard_message(seq, board, data_version, entries)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.LEADERBOARD, seq, {
    board = board,
    data_version = data_version,
    entries = entries,
  })
end

describe("client.gate Bootstrap 榜单面板宿主适配", function()
  local fake
  local restore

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
    ui, restore = install_fake_ui(fake, { x = 1280, y = 720 })
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1" }))
    local panel = assert(ClientApp.Bootstrap.create_leaderboard_panel())
    assert.is_not_nil(panel)
    assert.is_true(#ui.created >= 77)
    assert.is_false(ui.created[1].Visible)

    local leaderboard_remote = fake:remote(Protocol.CHANNELS.LEADERBOARD)
    leaderboard_remote.OnClientEvent:Fire(assert(Protocol.encode(leaderboard_message(
      1,
      Protocol.LEADERBOARD_BOARDS.KILLS,
      5,
      {
        { rank = 1, account_id = "acc-7", value = 21 },
        { rank = 2, account_id = "acc-2", value = 13 },
      }
    ))))
    assert.are.equal(2, #panel:view().boards_by_id.kills.entries)
    assert.are.equal("21", panel:view().boards_by_id.kills.entries[1].value_text)
    local kills_view = panel:view().boards_by_id.kills
    assert.are.equal("acc-7", kills_view.entries[1].account_id)
    assert.is_false(ui.created[1].Visible)

    leaderboard_remote.OnClientEvent:Fire(assert(Protocol.encode(leaderboard_message(
      2,
      Protocol.LEADERBOARD_BOARDS.REVIVES,
      2,
      {
        { rank = 1, account_id = "acc-9", value = 8 },
      }
    ))))
    assert.are.equal("acc-9", panel:view().boards_by_id.revives.entries[1].account_id)

    leaderboard_remote.OnClientEvent:Fire(assert(Protocol.encode(leaderboard_message(
      3,
      Protocol.LEADERBOARD_BOARDS.KILLS,
      4,
      {
        { rank = 1, account_id = "stale-player", value = 1 },
      }
    ))))
    assert.are.equal("acc-7", panel:view().boards_by_id.kills.entries[1].account_id)

    assert.is_true(ClientApp.Bootstrap.dispose())
    leaderboard_remote.OnClientEvent:Fire(assert(Protocol.encode(leaderboard_message(
      4,
      Protocol.LEADERBOARD_BOARDS.KILLS,
      9,
      {
        { rank = 1, account_id = "after-dispose", value = 99 },
      }
    ))))
    assert.are.equal("acc-7", panel:view().boards_by_id.kills.entries[1].account_id)
  end)
end)
