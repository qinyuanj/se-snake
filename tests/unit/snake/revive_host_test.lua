local Kernel = require("common.kernel.api")
local Protocol = require("common.protocol.api").Protocol
local FakeHost = require("tests.support.fake_host")
local ClientApp = require("client.app.api")

local Config = Kernel.Config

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
  _G.World = {
    CreateUnit = function(_, unit_type, values)
      local handlers = {}
      local node = {
        unit_type = unit_type,
        Parent = values.Parent,
        Text = values.Text,
        ButtonText = values.ButtonText,
        Image = values.Image,
        Visible = values.Visible,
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
      if unit_type == "EUIButton" then
        ui.buttons[#ui.buttons + 1] = node
      end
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

local function make_waiting_snapshot(seq, tick)
  local function shop_item(product, level)
    local spec = Config.PERMANENT_UPGRADES[product]
    return {
      level = level,
      max_level = spec.MAX_LEVELS,
      price_gold_beans = spec.PRICE_GOLD_BEANS,
      at_max_level = level >= spec.MAX_LEVELS,
    }
  end
  return Protocol.new_message(Protocol.MESSAGE_TYPES.SNAPSHOT, seq, {
    tick = tick,
    snakes = {},
    pickups = {},
    placed = {},
    projectiles = {},
    effects = {},
    revive_waiting = {
      {
        entity_id = 7,
        account_id = "acc-1",
        remaining_ticks = 180,
        total_ticks = 240,
        session_revive_count = 0,
        death_x_m = 0,
        death_y_m = 0,
      },
    },
    local_player = {
      entity_id = 7,
      account_id = "acc-1",
      gold_beans = 20,
      paradise_coins = 100,
      lifetime_revive_count = 0,
      session_revive_count = 0,
      upgrades = {
        SNAKE_BODY = 0,
        SPEED = 0,
        SIZE = 0,
        MAGNET = 0,
        REVIVE_TIME_CARD = 0,
      },
      shop = {
        SNAKE_BODY = shop_item("SNAKE_BODY", 0),
        SPEED = shop_item("SPEED", 0),
        SIZE = shop_item("SIZE", 0),
        MAGNET = shop_item("MAGNET", 0),
        REVIVE_TIME_CARD = shop_item("REVIVE_TIME_CARD", 0),
      },
      revive = {
        remaining_ticks = 180,
        total_ticks = 240,
        available_modes = {
          Protocol.REVIVE_MODES.FREE,
          Protocol.REVIVE_MODES.PARADISE_COIN,
          Protocol.REVIVE_MODES.KEEP_REVIVE,
        },
      },
    },
  })
end

describe("client.app Bootstrap 复活与商城面板宿主适配", function()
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

  it("create_ui_factory 支持创建 EUIButton 并适配 ButtonText/Disabled/OnClicked", function()
    local ui
    ui, restore = install_fake_ui(fake, { x = 1280, y = 720 })
    local factory = assert(ClientApp.Bootstrap.create_ui_factory())
    assert.is_not_nil(factory.create_button)
    local button = assert(factory:create_button("buy"))
    local clicked = 0
    button:on_click(function()
      clicked = clicked + 1
    end)
    button:set_text("购买")
    button:set_font_size(20)
    button:set_disabled(true)
    button:set_visible(true)
    button:set_position(100, 200)
    button:set_size(120, 44)

    local raw = ui.created[1]
    assert.are.equal("EUIButton", raw.unit_type)
    assert.are.equal(ui.root, raw.Parent)
    assert.are.equal("购买", raw.ButtonText)
    assert.are.equal(20, raw.ButtonTextFontSize)
    assert.is_true(raw.Disabled)
    assert.is_true(raw.Visible)
    assert.are.same({ x = 100, y = 200 }, raw.Position)
    assert.are.same({ x = 120, y = 44 }, raw.Size)

    raw.fire_click()
    assert.are.equal(1, clicked)
  end)

  it("create_revive_panel 接线命令发送、pending 锁定与服务端回执刷新，并在 dispose 后停用", function()
    local ui
    ui, restore = install_fake_ui(fake, { x = 1280, y = 720 })
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1" }))
    assert.is_not_nil(ClientApp.Bootstrap.create_revive_panel)
    local panel = assert(ClientApp.Bootstrap.create_revive_panel())
    assert.is_not_nil(panel)
    assert.are.equal(8, #ui.buttons)

    local snapshot_remote = fake:remote(Protocol.CHANNELS.SNAPSHOT)
    local shop_remote = fake:remote(Protocol.CHANNELS.SHOP)
    local revive_remote = fake:remote(Protocol.CHANNELS.REVIVE)
    local command_remote = fake:remote(Protocol.CHANNELS.COMMAND)
    local sent_to_server = {}
    command_remote.OnServerEvent:Connect(function(_, payload)
      sent_to_server[#sent_to_server + 1] = payload
    end)
    snapshot_remote.OnClientEvent:Fire(assert(Protocol.encode(make_waiting_snapshot(1, 100))))
    panel:Update(ClientApp.Bootstrap.projection():view())
    assert.is_true(panel:view().visible)
    assert.are.equal("6.0s", panel:view().countdown_text)

    local time_card_button = ui.buttons[8]
    time_card_button.fire_click()
    assert.are.equal(1, #sent_to_server)
    local buy_msg = assert(Protocol.decode(sent_to_server[1]))
    assert.are.equal(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, buy_msg.type)
    assert.are.equal(Protocol.UPGRADES.REVIVE_TIME_CARD, buy_msg.product)
    assert.is_true(panel:view().shop_by_id.REVIVE_TIME_CARD.pending)
    assert.is_true(time_card_button.Disabled)

    shop_remote.OnClientEvent:Fire(assert(Protocol.encode(Protocol.new_message(
      Protocol.MESSAGE_TYPES.PURCHASE_RESULT,
      1,
      {
        request_id = buy_msg.request_id,
        entity_id = 7,
        account_id = "acc-1",
        product = Protocol.UPGRADES.REVIVE_TIME_CARD,
        ok = true,
        level = 1,
        max_level = 12,
        cost = 5,
        currency = Protocol.CURRENCIES.GOLD_BEANS,
        balance = 15,
        revive_remaining_ticks = 30,
      }
    ))))
    assert.is_false(panel:view().shop_by_id.REVIVE_TIME_CARD.pending)
    assert.are.equal(15, panel:view().gold_beans)
    assert.are.equal("1.0s", panel:view().countdown_text)

    local keep_button = ui.buttons[3]
    keep_button.fire_click()
    assert.are.equal(2, #sent_to_server)
    local revive_msg = assert(Protocol.decode(sent_to_server[2]))
    assert.are.equal(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, revive_msg.type)
    assert.are.equal(Protocol.REVIVE_MODES.KEEP_REVIVE, revive_msg.mode)
    assert.is_true(panel:view().modes_by_id.keep_revive.pending)

    revive_remote.OnClientEvent:Fire(assert(Protocol.encode(Protocol.new_message(
      Protocol.MESSAGE_TYPES.REVIVE_RESULT,
      1,
      {
        request_id = revive_msg.request_id,
        entity_id = 7,
        account_id = "acc-1",
        mode = Protocol.REVIVE_MODES.KEEP_REVIVE,
        ok = true,
      }
    ))))
    assert.is_false(panel:view().visible)

    assert.is_true(ClientApp.Bootstrap.dispose())
    keep_button.fire_click()
    assert.are.equal(2, #sent_to_server)
  end)
end)
