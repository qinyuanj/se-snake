local Protocol = require("common.arena_messages.api").Protocol
local ArenaHelpers = require("tests.support.arena_test_helpers")
local FakeHost = require("tests.support.fake_host")
local FakeWorld = require("tests.support.fake_world")
local ClientApp = require("client.gate.api")

local BS, fields, NIL = ClientApp.Bootstrap, ArenaHelpers.assert_fields, ArenaHelpers.NIL

local function make_snap(seq, tick, color_index)
  return ArenaHelpers.make_snapshot({
    seq = seq, tick = tick, snakes = { ArenaHelpers.make_snake({ entity_id = 7, color_index = color_index }) },
  })
end

describe("client.gate Bootstrap 选色面板宿主适配", function()
  local fake, restore

  local function mount_ui()
    local ui
    ui, restore = FakeWorld.install_ui(
      fake, { resolution = { x = 1280, y = 720 }, track_writes = false, with_enums = false }
    )
    return ui
  end

  before_each(function()
    BS.dispose()
    fake = FakeHost.new()
    fake:install()
  end)

  after_each(function()
    BS.dispose()
    if restore ~= nil then
      restore()
      restore = nil
    end
    fake:uninstall()
  end)

  it("create_color_panel 无需会话且显式重排与选色立即更新节点", function()
    local ui, parent = mount_ui(), {}
    local panel = assert(BS.create_color_panel(parent))
    local mask = ui.created[1]
    assert.is_true(BS.view() == nil and #ui.buttons == 12 and parent == mask.Parent)
    fields(mask, { Size = { x = 1280, y = 720 }, Visible = false })
    assert.is_true(panel:Relayout(720, 1280))
    fields(mask, { Size = { x = 720, y = 1280 }, Visible = false })
    panel:Update({ snakes = {} })
    assert.is_true(mask.Visible)
    assert.is_true(panel:begin_select(4, "color-4"))
    assert.is_true(ui.created[5].Text == "已提交配色，等待服务端确认" and not ui.buttons[4].TouchEnabled)
    panel:Update({ local_entity_id = 7, snakes = make_snap(1, 10, 4).snakes })
    assert.is_false(mask.Visible)
  end)

  it("create_color_panel 经宿主节点创建 12 色并在点击时发送协议 select_color 指令", function()
    local ui, sent = mount_ui(), {}
    assert.is_true(BS.init({ local_account_id = "acc-1" }))
    local panel = assert(BS.create_color_panel())
    assert.is_true(#ui.buttons == 12 and ui.created[1].Position ~= nil and ui.buttons[4].Visible)
    fake:remote(Protocol.CHANNELS.COMMAND).OnServerEvent:Connect(function(_, w)
      sent[#sent + 1] = assert(Protocol.decode(w))
    end)
    ui.buttons[4].fire_click()
    assert.is_true(#sent == 1 and type(sent[1].request_id) == "string" and #sent[1].request_id > 0)
    fields(sent[1], {
      type = Protocol.MESSAGE_TYPES.SELECT_COLOR, channel = Protocol.CHANNELS.COMMAND, color_index = 4,
    })
    local view = assert(BS.view())
    assert.are.equal(0, #view.snakes)
    fields(panel:view(), { pending_color_index = 4, confirmed_color_index = NIL, visible = true })
    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(assert(Protocol.encode(make_snap(1, 10, 4))))
    panel:Update(view)
    fields(panel:view(), { confirmed_color_index = 4, pending_color_index = NIL, visible = false })
  end)
end)
