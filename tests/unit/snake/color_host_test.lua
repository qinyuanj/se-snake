local Protocol = require("common.arena_messages.api").Protocol
local FakeHost = require("tests.support.fake_host")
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
    buttons = {},
  }
  local prev_world = _G.World
  local prev_vector2 = _G.Vector2
  local prev_color = _G.Color
  _G.World = {
    CreateUnit = function(_, unit_type, values)
      local handlers = {}
      local node = {
        unit_type = unit_type,
        Parent = values.Parent,
        Text = values.Text,
        ButtonText = values.ButtonText,
        Image = values.Image,
        Color = values.Color,
        Visible = values.Visible,
        TouchEnabled = values.TouchEnabled,
        Disabled = values.Disabled,
        FontSize = values.FontSize,
        ButtonTextFontSize = values.ButtonTextFontSize,
        Position = values.Position,
        Size = values.Size,
        OnClicked = {
          Connect = function(_, callback)
            handlers[#handlers + 1] = callback
            return {
              Disconnect = function()
                for i = 1, #handlers do
                  if handlers[i] == callback then
                    handlers[i] = nil
                  end
                end
              end,
            }
          end,
        },
        fire_click = function()
          for i = 1, #handlers do
            if handlers[i] ~= nil then
              handlers[i]()
            end
          end
        end,
      }
      ui.created[#ui.created + 1] = node
      -- 按钮是「EUIImage 色块 + 子 EUITextLabel」，文案标签出现即登记其色块为按钮。
      if unit_type == "EUITextLabel"
        and type(values.Name) == "string"
        and values.Name:sub(-5) == "_text"
        and values.Parent ~= nil
      then
        ui.buttons[#ui.buttons + 1] = values.Parent
      end
      return node
    end,
  }
  _G.Vector2 = {
    New = function(x, y)
      return { x = x, y = y }
    end,
  }
  _G.Color = {
    New = function(r, g, b, a)
      return { r = r, g = g, b = b, a = a }
    end,
  }
  return ui, function()
    _G.World = prev_world
    _G.Vector2 = prev_vector2
    _G.Color = prev_color
  end
end

local function make_snapshot(seq, tick, color_index)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.SNAPSHOT, seq, {
    tick = tick,
    snakes = {
      {
        entity_id = 7,
        kind = Protocol.ENTITY_KINDS.PLAYER,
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
      },
    },
    pickups = {},
    placed = {},
    projectiles = {},
    effects = {},
    revive_waiting = {},
  })
end

describe("client.gate Bootstrap 选色面板宿主适配", function()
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

  it("create_color_panel 无需会话且显式重排与选色立即更新节点", function()
    local ui
    ui, restore = install_fake_ui(fake, { x = 1280, y = 720 })
    local parent = {}
    local panel = assert(ClientApp.Bootstrap.create_color_panel(parent))
    assert.is_nil(ClientApp.Bootstrap.view())
    assert.are.equal(12, #ui.buttons)
    local mask = ui.created[1]
    assert.is_true(parent == mask.Parent)
    assert.are.same({ x = 1280, y = 720 }, mask.Size)
    assert.is_false(mask.Visible)
    assert.is_true(panel:Relayout(720, 1280))
    assert.are.same({ x = 720, y = 1280 }, mask.Size)
    assert.is_false(mask.Visible)
    panel:Update({ snakes = {} })
    assert.is_true(mask.Visible)
    assert.is_true(panel:begin_select(4, "color-4"))
    assert.are.equal("已提交配色，等待服务端确认", ui.created[5].Text)
    assert.is_false(ui.buttons[4].TouchEnabled)
    local snapshot = make_snapshot(1, 10, 4)
    panel:Update({ local_entity_id = 7, snakes = snapshot.snakes })
    assert.is_false(mask.Visible)
  end)

  it("create_color_panel 经宿主节点创建 12 色并在点击时发送协议 select_color 指令", function()
    local ui
    ui, restore = install_fake_ui(fake, { x = 1280, y = 720 })
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1" }))
    local panel = assert(ClientApp.Bootstrap.create_color_panel())
    assert.are.equal(12, #ui.buttons)
    assert.is_not_nil(ui.created[1].Position)

    local sent = {}
    fake:remote(Protocol.CHANNELS.COMMAND).OnServerEvent:Connect(function(_, wire)
      sent[#sent + 1] = assert(Protocol.decode(wire))
    end)

    assert.is_true(ui.buttons[4].Visible)
    ui.buttons[4].fire_click()
    assert.are.equal(1, #sent)
    assert.are.equal(Protocol.MESSAGE_TYPES.SELECT_COLOR, sent[1].type)
    assert.are.equal(Protocol.CHANNELS.COMMAND, sent[1].channel)
    assert.are.equal(4, sent[1].color_index)
    assert.is_true(type(sent[1].request_id) == "string" and #sent[1].request_id > 0)

    local view = assert(ClientApp.Bootstrap.view())
    assert.are.equal(0, #view.snakes)
    assert.are.equal(4, panel:view().pending_color_index)
    assert.is_nil(panel:view().confirmed_color_index)
    assert.is_true(panel:view().visible)

    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(
      assert(Protocol.encode(make_snapshot(1, 10, 4)))
    )
    panel:Update(view)
    assert.are.equal(4, panel:view().confirmed_color_index)
    assert.is_nil(panel:view().pending_color_index)
    assert.is_false(panel:view().visible)
  end)
end)
