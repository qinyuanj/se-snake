local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local FakeHost = require("tests.support.fake_host")
local ClientApp = require("client.gate.api")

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
    by_name = {},
  }
  local prev_world = _G.World
  local prev_vector2 = _G.Vector2
  _G.World = {
    CreateUnit = function(_, unit_type, values)
      local handlers = {}
      local node = {
        unit_type = unit_type,
        Name = values.Name,
        Parent = values.Parent,
        Anchor = values.Anchor,
        Text = values.Text,
        ButtonText = values.ButtonText,
        Image = values.Image,
        Color = values.Color,
        TextColor = values.TextColor,
        Visible = values.Visible,
        Disabled = values.Disabled,
        TouchEnabled = values.TouchEnabled,
        SwallowTouchEnabled = values.SwallowTouchEnabled,
        LocalZOrder = values.LocalZOrder,
        FontSize = values.FontSize,
        ButtonTextFontSize = values.ButtonTextFontSize,
        Position = values.Position,
        Size = values.Size,
        Enabled = values.Enabled,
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
        OnValueChanged = {
          Connect = function()
            return { Disconnect = function() end }
          end,
        },
        RemoveFromParent = function(self)
          self.removed_from_parent = true
        end,
        Destroy = function(self)
          self.destroyed = true
        end,
        fire_click = function()
          for i = 1, #handlers do
            if handlers[i] ~= nil then
              handlers[i]()
            end
          end
        end,
      }
      ui.created[#ui.created + 1] = node
      if values.Name ~= nil then
        ui.by_name[values.Name] = node
      end
      -- 按钮是「EUIImage 色块 + 子 EUITextLabel」，文案标签出现即登记其色块为按钮。
      if unit_type == "EUITextLabel"
        and type(values.Name) == "string"
        and values.Name:sub(-5) == "_text"
        and values.Parent ~= nil
        and values.Parent.Name == values.Name:sub(1, -6)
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
  return ui, function()
    _G.World = prev_world
    _G.Vector2 = prev_vector2
  end
end

local function effective_visible(node)
  local current = node
  while current ~= nil and current.kind ~= "EUIRootNode" do
    if current.Visible == false or current.removed_from_parent or current.destroyed then
      return false
    end
    current = current.Parent
  end
  return true
end

local function absolute_bottom_left(node)
  local x, y = 0, 0
  local current = node
  while current ~= nil and current.kind ~= "EUIRootNode" do
    if current.Position ~= nil then
      x = x + current.Position.x
      y = y + current.Position.y
    end
    current = current.Parent
  end
  return x, y
end

local function tap_engine_point(ui, px, py)
  local winner, winner_z, winner_index = nil, -math.huge, -1
  for index, node in ipairs(ui.created) do
    if node.TouchEnabled == true and effective_visible(node) then
      local x, y = absolute_bottom_left(node)
      local w = node.Size ~= nil and node.Size.x or 0
      local h = node.Size ~= nil and node.Size.y or 0
      if px >= x and px <= x + w and py >= y and py <= y + h then
        local z = node.LocalZOrder or 0
        if z > winner_z or (z == winner_z and index > winner_index) then
          winner, winner_z, winner_index = node, z, index
        end
      end
    end
  end
  assert.is_not_nil(winner, "点击位置应有可触控命中节点")
  winner.fire_click()
  return winner
end

local function tap_engine_node(ui, node)
  local x, y = absolute_bottom_left(node)
  return tap_engine_point(ui, x + node.Size.x * 0.5, y + node.Size.y * 0.5)
end

local function make_shop_item(product, level, unavailable)
  local spec = Config.PERMANENT_UPGRADES[product]
  local item = {
    level = level,
    max_level = spec.MAX_LEVELS,
    price_gold_beans = spec.PRICE_GOLD_BEANS,
    at_max_level = level >= spec.MAX_LEVELS,
  }
  if unavailable ~= nil then
    item.unavailable = unavailable
  end
  return item
end

local function make_alive_snapshot(seq, tick, options)
  options = options or {}
  local snake_body_level = options.snake_body_level or 0
  return Protocol.new_message(Protocol.MESSAGE_TYPES.SNAPSHOT, seq, {
    tick = tick,
    snakes = {
      {
        entity_id = 7,
        kind = Protocol.ENTITY_KINDS.PLAYER,
        account_id = "acc-1",
        color_index = 3,
        x_m = 0,
        y_m = 0,
        heading_rad = 0,
        score = 30,
        segments = {},
        attributes = { speed_tier = 0, size_tier = 0, magnet_tier = 0 },
        buffs = {
          speed_boots_ticks = 0,
          giantize_ticks = 0,
          vacuum_ticks = 0,
          golden_bell_ticks = options.golden_bell_ticks or 0,
          protection_ticks = options.protection_ticks or 0,
          mud_slowed = false,
        },
        leaving = false,
      },
    },
    pickups = {},
    placed = {},
    projectiles = {},
    effects = {},
    local_player = {
      entity_id = 7,
      account_id = "acc-1",
      gold_beans = options.gold_beans or 20,
      paradise_coins = options.paradise_coins or 100,
      lifetime_revive_count = options.lifetime_revive_count or 0,
      session_revive_count = options.session_revive_count or 0,
      upgrades = {
        SNAKE_BODY = snake_body_level,
        SPEED = 0,
        SIZE = 0,
        MAGNET = 0,
        REVIVE_TIME_CARD = 0,
      },
      shop = {
        SNAKE_BODY = make_shop_item("SNAKE_BODY", snake_body_level),
        SPEED = make_shop_item("SPEED", 0),
        SIZE = make_shop_item("SIZE", 0),
        MAGNET = make_shop_item("MAGNET", 0),
        REVIVE_TIME_CARD = make_shop_item("REVIVE_TIME_CARD", 0),
      },
    },
  })
end

local function make_waiting_snapshot(seq, tick, options)
  options = options or {}
  local remaining_ticks = options.remaining_ticks
  if remaining_ticks == nil then
    remaining_ticks = 180
  end
  local total_ticks = options.total_ticks or 240
  local snake_body_level = options.snake_body_level or 0
  local shop_unavailable = options.shop_unavailable or {}
  return Protocol.new_message(Protocol.MESSAGE_TYPES.SNAPSHOT, seq, {
    tick = tick,
    snakes = {},
    pickups = {},
    placed = {},
    projectiles = {},
    effects = {},
    local_player = {
      entity_id = 7,
      account_id = "acc-1",
      gold_beans = options.gold_beans or 20,
      paradise_coins = options.paradise_coins or 100,
      lifetime_revive_count = options.lifetime_revive_count or 0,
      session_revive_count = options.session_revive_count or 0,
      upgrades = {
        SNAKE_BODY = snake_body_level,
        SPEED = 0,
        SIZE = 0,
        MAGNET = 0,
        REVIVE_TIME_CARD = 0,
      },
      shop = {
        SNAKE_BODY = make_shop_item("SNAKE_BODY", snake_body_level, shop_unavailable.SNAKE_BODY),
        SPEED = make_shop_item("SPEED", 0, shop_unavailable.SPEED),
        SIZE = make_shop_item("SIZE", 0, shop_unavailable.SIZE),
        MAGNET = make_shop_item("MAGNET", 0, shop_unavailable.MAGNET),
        REVIVE_TIME_CARD = make_shop_item("REVIVE_TIME_CARD", 0, shop_unavailable.REVIVE_TIME_CARD),
      },
      revive = {
        death_x_m = options.death_x_m or 0,
        death_y_m = options.death_y_m or 0,
        remaining_ticks = remaining_ticks,
        total_ticks = total_ticks,
        available_modes = {
          Protocol.REVIVE_MODES.FREE,
          Protocol.REVIVE_MODES.PARADISE_COIN,
          Protocol.REVIVE_MODES.KEEP_REVIVE,
        },
      },
    },
  })
end

describe("client.gate Bootstrap 复活与商城面板宿主适配", function()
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

  it("create_ui_factory 支持创建色块按钮并适配文案子标签/禁用态/OnClicked", function()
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
    assert.are.equal("EUIImage", raw.unit_type)
    assert.are.equal(ui.root, raw.Parent)
    local label = ui.by_name["buy_text"]
    assert.is_not_nil(label, "按钮文案应由子标签承载")
    assert.are.equal("购买", label.Text)
    assert.are.equal(20, label.FontSize)
    assert.is_false(raw.TouchEnabled, "禁用按钮必须关闭触控")
    assert.is_true(raw.Visible)
    assert.are.same({ x = 100, y = 476 }, raw.Position)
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
    assert.are.equal(7, #ui.buttons)
    assert.are.equal(ui.by_name.revive_mode_paradise_coin_button, ui.buttons[1])
    assert.are.equal(ui.by_name.revive_mode_keep_revive_button, ui.buttons[2])
    assert.are.equal(ui.by_name.revive_shop_SNAKE_BODY_button, ui.buttons[3])
    assert.are.equal(ui.by_name.revive_shop_SIZE_button, ui.buttons[4])
    assert.are.equal(ui.by_name.revive_shop_SPEED_button, ui.buttons[5])
    assert.are.equal(ui.by_name.revive_shop_MAGNET_button, ui.buttons[6])
    assert.are.equal(ui.by_name.revive_shop_REVIVE_TIME_CARD_button, ui.buttons[7])
    assert.is_nil(ui.by_name.revive_mode_free_button)

    local snapshot_remote = fake:remote(Protocol.CHANNELS.SNAPSHOT)
    local shop_remote = fake:remote(Protocol.CHANNELS.SHOP)
    local revive_remote = fake:remote(Protocol.CHANNELS.REVIVE)
    local command_remote = fake:remote(Protocol.CHANNELS.COMMAND)
    local sent_to_server = {}
    command_remote.OnServerEvent:Connect(function(_, payload)
      sent_to_server[#sent_to_server + 1] = payload
    end)
    snapshot_remote.OnClientEvent:Fire(assert(Protocol.encode(make_waiting_snapshot(1, 100))))
    local mask = assert(ui.by_name.revive_modal_mask)
    assert.is_false(panel:view().visible)
    assert.is_false(effective_visible(mask))
    panel:Update(ClientApp.Bootstrap.view())
    assert.is_true(panel:view().visible)
    assert.is_true(effective_visible(mask))
    assert.are.equal("6.0s", panel:view().countdown_text)

    local time_card_button = ui.buttons[7]
    time_card_button.fire_click()
    assert.are.equal(1, #sent_to_server)
    local buy_msg = assert(Protocol.decode(sent_to_server[1]))
    assert.are.equal(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, buy_msg.type)
    assert.are.equal(Protocol.UPGRADES.REVIVE_TIME_CARD, buy_msg.product)
    assert.is_true(panel:view().shop_by_id.REVIVE_TIME_CARD.pending)
    assert.is_false(time_card_button.TouchEnabled, "购买中的按钮必须关闭触控")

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
    assert.is_nil(panel:view().gold_beans)
    assert.are.equal("1.0s", panel:view().countdown_text)

    local keep_button = ui.buttons[2]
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
    assert.is_false(effective_visible(mask))

    assert.is_true(ClientApp.Bootstrap.dispose())
    assert.are.equal(0, snapshot_remote.OnClientEvent:listener_count())
    assert.are.equal(0, shop_remote.OnClientEvent:listener_count())
    assert.are.equal(0, revive_remote.OnClientEvent:listener_count())
    snapshot_remote.OnClientEvent:Fire(assert(Protocol.encode(make_waiting_snapshot(2, 101))))
    assert.is_false(panel:view().visible)
    keep_button.fire_click()
    assert.are.equal(2, #sent_to_server)
  end)

  it("手动创建与自动挂载并存时，会话快照只驱动受管复活遮罩，手动实例由显式 Update 驱动", function()
    local ui
    ui, restore = install_fake_ui(fake, { x = 1280, y = 720 })
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1", auto_mount = true }))
    local color = assert(ui.by_name.color_modal_mask)
    local automatic = assert(ui.by_name.revive_modal_mask)
    local panel = assert(ClientApp.Bootstrap.create_revive_panel())
    local manual = assert(ui.by_name.revive_modal_mask)
    assert.are_not.equal(automatic, manual)
    assert.are.equal(ui.root, automatic.Parent.Parent)
    assert.are.equal(ui.root, manual.Parent.Parent)
    assert.is_true(effective_visible(color))
    assert.is_false(effective_visible(automatic))
    assert.is_false(effective_visible(manual))

    local masks = { color, automatic, manual }
    local peak = 1
    for _, node in ipairs({ color, automatic, automatic.Parent, manual, manual.Parent }) do
      local visible = node.Visible
      node.Visible = nil
      setmetatable(node, {
        __index = function(_, field)
          if field == "Visible" then return visible end
        end,
        __newindex = function(self, field, value)
          if field ~= "Visible" then
            rawset(self, field, value)
            return
          end
          visible = value
          local shown = 0
          for _, mask in ipairs(masks) do
            if effective_visible(mask) then shown = shown + 1 end
          end
          peak = math.max(peak, shown)
        end,
      })
    end

    local snapshots = fake:remote(Protocol.CHANNELS.SNAPSHOT).OnClientEvent
    local waiting = make_waiting_snapshot(1, 100)
    snapshots:Fire(assert(Protocol.encode(waiting)))
    assert.is_false(effective_visible(color))
    assert.is_true(effective_visible(automatic))
    assert.is_false(effective_visible(manual))
    assert.is_false(panel:view().visible)
    assert.are.equal(1, peak)

    snapshots:Fire(assert(Protocol.encode(make_alive_snapshot(2, 101))))
    assert.is_false(effective_visible(automatic))
    panel:Update(waiting)
    assert.is_true(effective_visible(manual))
    assert.are.equal("6.0s", panel:view().countdown_text)
    snapshots:Fire(assert(Protocol.encode(make_alive_snapshot(3, 102))))
    assert.is_true(effective_visible(manual))
    assert.are.equal(1, peak)
  end)

  it("等待事实不依赖槽位，冷却补挂直接投影最新等待和画幅", function()
    local resolution = { x = 1280, y = 720 }
    local ui
    ui, restore = install_fake_ui(fake, resolution)
    local create = _G.World.CreateUnit
    local revive_attempts = 0
    _G.World.CreateUnit = function(world, unit_type, values)
      if values.Name == "revive_modal_bg" then
        revive_attempts = revive_attempts + 1
        if revive_attempts == 1 then return nil end
      end
      return create(world, unit_type, values)
    end
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1", auto_mount = true }))
    local color = assert(ui.by_name.color_modal_mask)
    local hud = assert(ui.by_name.hud_card_bg)
    assert.is_true(color.Visible)
    assert.is_nil(ui.by_name.revive_modal_bg)
    assert.is_true(ui.by_name.revive_root.removed_from_parent)
    local snapshots = fake:remote(Protocol.CHANNELS.SNAPSHOT).OnClientEvent
    snapshots:Fire(assert(Protocol.encode(make_waiting_snapshot(1, 100))))
    assert.is_false(color.Visible)
    assert.is_false(hud.Visible)
    assert.is_nil(ui.by_name.gm_drawer)

    snapshots:Fire(assert(Protocol.encode(make_waiting_snapshot(2, 120, {
      remaining_ticks = 27, snake_body_level = 3, session_revive_count = 2,
    }))))
    resolution.x, resolution.y = 720, 1280
    fake:advance_frame(0.5)
    assert.are.equal(1, revive_attempts)
    fake:advance_frame(0.5)
    assert.are.equal(2, revive_attempts)
    local mask = assert(ui.by_name.revive_modal_mask)
    assert.is_true(effective_visible(mask))
    assert.are.same({ x = 720, y = 1280 }, mask.Size)
    assert.are.equal("0.9s", ui.by_name.revive_countdown_value.Text)
    assert.are.equal("3/99", ui.by_name.revive_shop_SNAKE_BODY_level.Text)
    assert.are.equal(color, ui.by_name.color_modal_mask)
    assert.are.equal(hud, ui.by_name.hud_card_bg)
  end)

  it("选色遮罩拒写时复活有序接管，同步回执后旧按钮不再发令", function()
    local ui
    ui, restore = install_fake_ui(fake, { x = 1280, y = 720 })
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1", auto_mount = true }))
    local snapshots = fake:remote(Protocol.CHANNELS.SNAPSHOT).OnClientEvent
    local receipts = fake:remote(Protocol.CHANNELS.REVIVE).OnClientEvent
    local commands = fake:remote(Protocol.CHANNELS.COMMAND).OnServerEvent
    local color = assert(ui.by_name.color_modal_mask)
    local revive = assert(ui.by_name.revive_modal_mask)
    local board = assert(ui.by_name.leaderboard_modal_mask)
    local hud = assert(ui.by_name.hud_card_bg)
    local keep = assert(ui.by_name.revive_mode_keep_revive_button)
    local entries = { color, revive, board, hud }
    local peak, hide_attempts = 0, 0
    local refuse_color_hide = true
    for _, node in ipairs(entries) do
      local visible = node.Visible
      node.Visible = nil
      setmetatable(node, {
        __index = function(_, key)
          if key == "Visible" then return visible end
        end,
        __newindex = function(self, key, value)
          if key ~= "Visible" then
            rawset(self, key, value)
            return
          end
          if self == color and not value then
            hide_attempts = hide_attempts + 1
            if refuse_color_hide then error("引擎拒绝隐藏选色") end
          end
          visible = value
          local shown = 0
          for _, entry in ipairs(entries) do
            if effective_visible(entry) then shown = shown + 1 end
          end
          peak = math.max(peak, shown)
        end,
      })
    end
    local requests = 0
    commands:Connect(function(_, payload)
      local message = assert(Protocol.decode(payload))
      if message.type ~= Protocol.MESSAGE_TYPES.CHOOSE_REVIVE then return end
      requests = requests + 1
      receipts:Fire(assert(Protocol.encode(Protocol.new_message(Protocol.MESSAGE_TYPES.REVIVE_RESULT, requests, {
        request_id = message.request_id, mode = message.mode, entity_id = 7, account_id = "acc-1", ok = true,
      }))))
    end)
    snapshots:Fire(assert(Protocol.encode(make_waiting_snapshot(1, 100))))
    assert.is_true(hide_attempts > 0)
    assert.is_true(color.Visible)
    assert.is_false(revive.Visible)
    keep.fire_click()
    assert.are.equal(0, requests)
    refuse_color_hide = false
    fake:advance_frame(1 / 60)
    assert.is_false(color.Visible)
    assert.is_true(effective_visible(revive))

    keep.fire_click()
    assert.are.equal(1, requests)
    assert.is_false(revive.Visible)
    assert.are.equal("复活成功", ui.by_name.revive_feedback_text.Text)
    snapshots:Fire(assert(Protocol.encode(make_waiting_snapshot(2, 100))))
    assert.is_false(revive.Visible)
    keep.fire_click()
    assert.are.equal(1, requests)
    snapshots:Fire(assert(Protocol.encode(make_alive_snapshot(3, 101))))
    assert.is_true(hud.Visible)
    ui.by_name.btn_toggle_leaderboard.fire_click()
    assert.is_true(board.Visible)
    snapshots:Fire(assert(Protocol.encode(make_waiting_snapshot(4, 120))))
    assert.is_false(board.Visible)
    assert.is_true(revive.Visible)
    assert.are.equal(1, peak)
  end)

  it("阵亡后隐藏的复活面板仍消费最新接受快照并在条件满足时显示", function()
    local ui
    ui, restore = install_fake_ui(fake, { x = 1280, y = 720 })
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1", auto_mount = true }))

    local snapshot_remote = fake:remote(Protocol.CHANNELS.SNAPSHOT)
    local revive_caption = assert(ui.by_name.revive_countdown_caption)
    local revive_countdown = assert(ui.by_name.revive_countdown_value)
    assert.is_nil(ui.by_name.revive_gold_beans_value)
    assert.is_nil(ui.by_name.revive_paradise_coins_value)
    local snake_body_level = assert(ui.by_name.revive_shop_SNAKE_BODY_level)
    assert.is_nil(ui.by_name.revive_mode_free_button, "免费复活不再显示为界面按钮")
    local coin_button = assert(ui.by_name.revive_mode_paradise_coin_button)
    local keep_button = assert(ui.by_name.revive_mode_keep_revive_button)
    local leaderboard_title = assert(ui.by_name.leaderboard_title)
    local leaderboard_toggle = assert(ui.by_name.btn_toggle_leaderboard)

    assert.is_false(revive_caption.Visible)
    assert.is_false(coin_button.Visible)
    assert.is_false(keep_button.Visible)

    snapshot_remote.OnClientEvent:Fire(assert(Protocol.encode(make_alive_snapshot(1, 100))))
    assert.is_false(revive_caption.Visible)
    assert.is_true(leaderboard_toggle.Visible)

    leaderboard_toggle.fire_click()
    assert.is_true(leaderboard_title.Visible)

    snapshot_remote.OnClientEvent:Fire(assert(Protocol.encode(make_waiting_snapshot(1, 99, {
      remaining_ticks = 180,
      gold_beans = 99,
    }))))
    assert.are.equal(100, ClientApp.Bootstrap.view().latest_tick)
    assert.is_false(revive_caption.Visible)
    assert.is_true(leaderboard_title.Visible)

    snapshot_remote.OnClientEvent:Fire(assert(Protocol.encode(make_waiting_snapshot(2, 110, {
      remaining_ticks = 180,
      gold_beans = 25,
      paradise_coins = 80,
      snake_body_level = 2,
    }))))
    assert.is_true(revive_caption.Visible)
    assert.is_true(revive_countdown.Visible)
    assert.are.equal("6.0s", revive_countdown.Text)
    assert.are.equal("2/99", snake_body_level.Text)
    assert.is_true(coin_button.Visible)
    assert.is_true(coin_button.TouchEnabled, "服务端允许的乐园币入口无需等待倒计时归零即可触控")
    assert.is_true(keep_button.Visible)
    assert.is_true(keep_button.TouchEnabled, "可用的复活入口必须保留触控")
    assert.is_false(leaderboard_title.Visible)
    assert.is_false(leaderboard_toggle.Visible)

    snapshot_remote.OnClientEvent:Fire(assert(Protocol.encode(make_waiting_snapshot(3, 290, {
      remaining_ticks = 0,
      gold_beans = 20,
      paradise_coins = 80,
      snake_body_level = 2,
    }))))
    assert.are.equal("0.0s", revive_countdown.Text)
    assert.is_true(coin_button.TouchEnabled, "复活条件满足后付费复活入口保持触控")

    snapshot_remote.OnClientEvent:Fire(assert(Protocol.encode(make_alive_snapshot(4, 300))))
    assert.is_false(revive_caption.Visible)
    assert.is_false(coin_button.Visible)
    assert.is_true(leaderboard_toggle.Visible)

    snapshot_remote.OnClientEvent:Fire(assert(Protocol.encode(make_waiting_snapshot(5, 330, {
      remaining_ticks = 150,
      gold_beans = 20,
      paradise_coins = 80,
      snake_body_level = 2,
    }))))
    assert.is_true(revive_caption.Visible)
    assert.are.equal("5.0s", revive_countdown.Text)
  end)

  it("榜单展开后经真实触控命中开关可关闭且不被遮罩吞掉点击", function()
    local ui
    ui, restore = install_fake_ui(fake, { x = 1280, y = 720 })
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1", auto_mount = true }))

    local snapshot_remote = fake:remote(Protocol.CHANNELS.SNAPSHOT)
    snapshot_remote.OnClientEvent:Fire(assert(Protocol.encode(make_alive_snapshot(1, 100))))

    local toggle = assert(ui.by_name.btn_toggle_leaderboard)
    local mask = assert(ui.by_name.leaderboard_modal_mask)
    local bg = assert(ui.by_name.leaderboard_modal_bg)
    assert.is_true(toggle.Visible)
    assert.is_false(bg.Visible)

    local open_hit = tap_engine_node(ui, toggle)
    assert.are.equal(toggle, open_hit, "关闭态点击开关应命中开关本身")
    assert.is_true(bg.Visible)
    assert.is_true(mask.Visible)

    local close_hit = tap_engine_node(ui, toggle)
    assert.are.equal(toggle, close_hit, "展开态点击关闭榜单仍应命中开关而非遮罩")
    assert.is_false(bg.Visible)
    assert.is_false(mask.Visible)
    assert.are.equal("榜单", ui.by_name.btn_toggle_leaderboard_text.Text)
  end)

  it("阵亡打开复活面板会收起榜单状态，复活后不自动重开榜单", function()
    local ui
    ui, restore = install_fake_ui(fake, { x = 1280, y = 720 })
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1", auto_mount = true }))

    local snapshot_remote = fake:remote(Protocol.CHANNELS.SNAPSHOT)
    snapshot_remote.OnClientEvent:Fire(assert(Protocol.encode(make_alive_snapshot(1, 100))))
    local toggle = assert(ui.by_name.btn_toggle_leaderboard)
    local bg = assert(ui.by_name.leaderboard_modal_bg)

    toggle.fire_click()
    assert.is_true(bg.Visible)

    snapshot_remote.OnClientEvent:Fire(assert(Protocol.encode(make_waiting_snapshot(2, 110, {
      remaining_ticks = 180,
      gold_beans = 20,
      paradise_coins = 0,
      snake_body_level = 0,
    }))))
    assert.is_false(bg.Visible)
    assert.is_false(toggle.Visible)

    snapshot_remote.OnClientEvent:Fire(assert(Protocol.encode(make_waiting_snapshot(3, 290, {
      remaining_ticks = 0,
      gold_beans = 20,
      paradise_coins = 0,
      snake_body_level = 0,
    }))))
    snapshot_remote.OnClientEvent:Fire(assert(Protocol.encode(make_alive_snapshot(4, 300))))
    assert.is_true(toggle.Visible)
    assert.is_false(bg.Visible, "复活后应直接回到可操作战场而不是重开榜单")
    assert.are.equal("榜单", ui.by_name.btn_toggle_leaderboard_text.Text)
  end)

  it("#101 复活首条入场快照即完整显示活跃状态行，无空底板中间态且零新建节点", function()
    local ui
    ui, restore = install_fake_ui(fake, { x = 1280, y = 720 })
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1", auto_mount = true }))

    local snapshot_remote = fake:remote(Protocol.CHANNELS.SNAPSHOT)
    snapshot_remote.OnClientEvent:Fire(assert(Protocol.encode(make_alive_snapshot(1, 100))))
    snapshot_remote.OnClientEvent:Fire(assert(Protocol.encode(make_waiting_snapshot(2, 110, {
      remaining_ticks = 0,
    }))))
    local status_bg = assert(ui.by_name.hud_status_bg)
    local hud_card = assert(ui.by_name.hud_card_bg)
    assert.is_false(effective_visible(hud_card), "阵亡等待态不应显示 HUD")
    local created_count = #ui.created

    snapshot_remote.OnClientEvent:Fire(assert(Protocol.encode(make_alive_snapshot(3, 120, {
      protection_ticks = Config.SPAWN.PROTECTION_S * Config.TICK_RATE,
      golden_bell_ticks = 150,
    }))))
    assert.is_true(effective_visible(status_bg), "复活入场应显示状态卡底板")
    for _, name in ipairs({
      "status_protection_name",
      "status_protection_time",
      "status_golden_bell_icon",
      "status_golden_bell_name",
      "status_golden_bell_time",
    }) do
      assert.is_true(effective_visible(assert(ui.by_name[name])), name .. " 应与底板同刻可见")
    end
    assert.are.equal("3.0s", ui.by_name.status_protection_time.Text)
    assert.is_false(effective_visible(assert(ui.by_name.status_vacuum_name)))
    assert.are.equal(created_count, #ui.created, "入场投影不应新建节点")
  end)

  it("服务端快照 shop.SPEED.unavailable 经真实 Bootstrap 下行链路驱动按钮禁用与恢复可用", function()
    local ui
    ui, restore = install_fake_ui(fake, { x = 1280, y = 720 })
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1", auto_mount = true }))

    local snapshot_remote = fake:remote(Protocol.CHANNELS.SNAPSHOT)
    local command_remote = fake:remote(Protocol.CHANNELS.COMMAND)
    local sent_to_server = {}
    command_remote.OnServerEvent:Connect(function(_, payload)
      sent_to_server[#sent_to_server + 1] = assert(Protocol.decode(payload))
    end)

    local speed_button = assert(ui.by_name.revive_shop_SPEED_button)
    local speed_button_text = assert(ui.by_name.revive_shop_SPEED_button_text)
    local body_button = assert(ui.by_name.revive_shop_SNAKE_BODY_button)
    local body_button_text = assert(ui.by_name.revive_shop_SNAKE_BODY_button_text)

    snapshot_remote.OnClientEvent:Fire(assert(Protocol.encode(make_waiting_snapshot(1, 100, {
      death_x_m = 6.5,
      death_y_m = -4.25,
      shop_unavailable = { SPEED = true },
    }))))
    fake:advance_frame(1 / 60)

    local view = assert(ClientApp.Bootstrap.view())
    assert.is_nil(view.revive_waiting)
    assert.are.equal(6.5, view.local_player.revive.death_x_m)
    assert.are.equal(-4.25, view.local_player.revive.death_y_m)
    assert.is_true(view.local_player.shop.SPEED.unavailable)
    assert.is_false(speed_button.TouchEnabled, "下架商品按钮必须禁用触控")
    assert.are.equal("不可用", speed_button_text.Text)
    assert.is_true(body_button.TouchEnabled)
    assert.are.equal("购买", body_button_text.Text)
    speed_button.fire_click()
    assert.are.equal(0, #sent_to_server)

    snapshot_remote.OnClientEvent:Fire(assert(Protocol.encode(make_waiting_snapshot(2, 103, {
      death_x_m = 6.5,
      death_y_m = -4.25,
      shop_unavailable = { SPEED = false },
    }))))
    fake:advance_frame(1 / 60)

    view = assert(ClientApp.Bootstrap.view())
    assert.is_false(view.local_player.shop.SPEED.unavailable)
    assert.is_true(speed_button.TouchEnabled, "商品恢复上架后按钮应恢复可触控")
    assert.are.equal("购买", speed_button_text.Text)
    speed_button.fire_click()
    assert.are.equal(1, #sent_to_server)
    assert.are.equal(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, sent_to_server[1].type)
    assert.are.equal(Protocol.UPGRADES.SPEED, sent_to_server[1].product)
  end)
end)
