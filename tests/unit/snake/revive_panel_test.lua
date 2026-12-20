local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local UiKit = require("client.arena_panels.api")
local FakeUiFactory = require("tests.support.fake_ui_factory")

local Config = Kernel.Config
local EXPECTED_PENALTY_TEXT = "免费复活或乐园币复活将重置本局成长属性，仅保留商城永久强化；保级复活可保留阵亡前全部状态。"

local function make_shop(overrides)
  overrides = overrides or {}
  local function item(product, level)
    local spec = Config.PERMANENT_UPGRADES[product]
    local lv = level or 0
    return {
      level = lv,
      max_level = spec.MAX_LEVELS,
      price_gold_beans = spec.PRICE_GOLD_BEANS,
      at_max_level = lv >= spec.MAX_LEVELS,
    }
  end
  return {
    SNAKE_BODY = overrides.SNAKE_BODY or item("SNAKE_BODY", 0),
    SPEED = overrides.SPEED or item("SPEED", 0),
    SIZE = overrides.SIZE or item("SIZE", 0),
    MAGNET = overrides.MAGNET or item("MAGNET", 0),
    REVIVE_TIME_CARD = overrides.REVIVE_TIME_CARD or item("REVIVE_TIME_CARD", 0),
  }
end

local function make_snapshot(opts)
  opts = opts or {}
  return {
    latest_tick = opts.tick or 100,
    local_player = {
      entity_id = 7,
      account_id = "acc-1",
      gold_beans = opts.gold_beans or 0,
      paradise_coins = opts.paradise_coins or 0,
      lifetime_revive_count = 0,
      session_revive_count = 0,
      upgrades = {
        SNAKE_BODY = 0,
        SPEED = 0,
        SIZE = 0,
        MAGNET = 0,
        REVIVE_TIME_CARD = 0,
      },
      shop = opts.shop or make_shop(),
      revive = opts.revive,
    },
  }
end

describe("client.arena_panels RevivePanel 复活等待与商城面板", function()
  it("Init 经注入工厂创建并缓存全部节点句柄，重复 Init 不重复创建", function()
    assert.is_not_nil(UiKit.RevivePanel, "client.arena_panels.api 应公开 RevivePanel")
    local factory = FakeUiFactory.new()
    local panel = UiKit.RevivePanel.new(factory)
    panel:Init()
    local first_count = factory.create_count
    assert.is_true(first_count >= 40, "复活与商城面板应创建全部节点，实际: " .. tostring(first_count))
    for _, node in ipairs(factory.order) do
      assert.is_false(node.Visible, node.name .. " 初始应隐藏")
    end

    panel:Init()
    assert.are.equal(first_count, factory.create_count)
    assert.has_error(function()
      UiKit.RevivePanel.new(nil)
    end)
  end)

  it("Update 原地刷新倒计时、惩罚文案、三种复活入口、商城满级置灰与 pending/回执反馈", function()
    local requested_revives = {}
    local requested_purchases = {}
    local factory = FakeUiFactory.new()
    local panel = UiKit.RevivePanel.new(factory, {
      on_revive = function(mode)
        requested_revives[#requested_revives + 1] = mode
      end,
      on_purchase = function(product)
        requested_purchases[#requested_purchases + 1] = product
      end,
    })
    panel:Init()
    local initial_count = factory.create_count
    local countdown_node = factory.nodes.revive_countdown_value
    local card_button = factory.nodes.revive_shop_REVIVE_TIME_CARD_button
    local body_button = factory.nodes.revive_shop_SNAKE_BODY_button

    panel:Update(make_snapshot({
      tick = 100,
      gold_beans = 20,
      paradise_coins = 80,
      shop = make_shop({
        SNAKE_BODY = { level = 20, max_level = 20, price_gold_beans = 5, at_max_level = true },
        SPEED = { level = 2, max_level = 30, price_gold_beans = 15, at_max_level = false },
      }),
      revive = {
        remaining_ticks = 180,
        total_ticks = 240,
        available_modes = { Protocol.REVIVE_MODES.FREE, Protocol.REVIVE_MODES.KEEP_REVIVE },
      },
    }))

    assert.is_true(countdown_node.Visible)
    assert.are.equal("6.0s", countdown_node.Text)
    assert.are.equal(EXPECTED_PENALTY_TEXT, factory.nodes.revive_penalty_text.Text)
    assert.are.equal("20", factory.nodes.revive_gold_beans_value.Text)
    assert.are.equal("80", factory.nodes.revive_paradise_coins_value.Text)

    assert.is_true(factory.nodes.revive_mode_free_button.Disabled)
    assert.are.equal("等待中", factory.nodes.revive_mode_free_status.Text)
    assert.is_true(factory.nodes.revive_mode_paradise_coin_button.Disabled)
    assert.are.equal("不可用", factory.nodes.revive_mode_paradise_coin_status.Text)
    assert.is_false(factory.nodes.revive_mode_keep_revive_button.Disabled)
    assert.are.equal("可复活", factory.nodes.revive_mode_keep_revive_status.Text)

    assert.are.equal("永久蛇身", factory.nodes.revive_shop_SNAKE_BODY_name.Text)
    assert.are.equal("5 金豆", factory.nodes.revive_shop_SNAKE_BODY_price.Text)
    assert.are.equal("20/20", factory.nodes.revive_shop_SNAKE_BODY_level.Text)
    assert.are.equal("已满级", factory.nodes.revive_shop_SNAKE_BODY_status.Text)
    assert.are.equal("已满级", body_button.ButtonText)
    assert.is_true(body_button.Disabled)
    assert.is_false(body_button:simulate_click())

    assert.are.equal("2/30", factory.nodes.revive_shop_SPEED_level.Text)
    assert.are.equal("15 金豆", factory.nodes.revive_shop_SPEED_price.Text)
    assert.is_false(factory.nodes.revive_shop_SPEED_button.Disabled)

    assert.is_true(card_button:simulate_click())
    assert.are.same({ Protocol.UPGRADES.REVIVE_TIME_CARD }, requested_purchases)
    assert.is_true(panel:begin_purchase(Protocol.UPGRADES.REVIVE_TIME_CARD, "buy-card-1"))
    assert.is_true(card_button.Disabled)
    assert.are.equal("待确认", factory.nodes.revive_shop_REVIVE_TIME_CARD_status.Text)
    assert.are.equal("待确认", card_button.ButtonText)
    assert.are.equal("6.0s", countdown_node.Text)
    assert.are.equal("20", factory.nodes.revive_gold_beans_value.Text)

    assert.is_true(panel:apply_receipt({
      type = Protocol.MESSAGE_TYPES.PURCHASE_RESULT,
      request_id = "buy-card-1",
      product = Protocol.UPGRADES.REVIVE_TIME_CARD,
      ok = true,
      level = 1,
      max_level = 12,
      cost = 5,
      currency = Protocol.CURRENCIES.GOLD_BEANS,
      balance = 15,
      revive_remaining_ticks = 30,
    }))
    assert.is_false(card_button.Disabled)
    assert.are.equal("1/12", factory.nodes.revive_shop_REVIVE_TIME_CARD_level.Text)
    assert.are.equal("15", factory.nodes.revive_gold_beans_value.Text)
    assert.are.equal("1.0s", countdown_node.Text)
    assert.are.equal("购买成功", factory.nodes.revive_feedback_text.Text)

    assert.is_true(panel:begin_purchase(Protocol.UPGRADES.SPEED, "buy-speed-fail"))
    assert.is_true(panel:apply_receipt({
      type = Protocol.MESSAGE_TYPES.PURCHASE_RESULT,
      request_id = "buy-speed-fail",
      product = Protocol.UPGRADES.SPEED,
      ok = false,
      reason = Protocol.REJECTION_REASONS.INSUFFICIENT_FUNDS,
      level = 2,
      max_level = 30,
      currency = Protocol.CURRENCIES.GOLD_BEANS,
      balance = 15,
    }))
    assert.are.equal("2/30", factory.nodes.revive_shop_SPEED_level.Text)
    assert.are.equal("15", factory.nodes.revive_gold_beans_value.Text)
    assert.are.equal("购买失败: 余额不足", factory.nodes.revive_feedback_text.Text)

    assert.is_true(factory.nodes.revive_mode_keep_revive_button:simulate_click())
    assert.are.same({ Protocol.REVIVE_MODES.KEEP_REVIVE }, requested_revives)
    assert.is_true(panel:begin_revive(Protocol.REVIVE_MODES.KEEP_REVIVE, "rev-1"))
    assert.is_true(factory.nodes.revive_mode_keep_revive_button.Disabled)
    assert.are.equal("待确认", factory.nodes.revive_mode_keep_revive_status.Text)

    assert.is_true(panel:apply_receipt({
      type = Protocol.MESSAGE_TYPES.REVIVE_RESULT,
      request_id = "rev-1",
      mode = Protocol.REVIVE_MODES.KEEP_REVIVE,
      ok = true,
    }))
    assert.is_false(countdown_node.Visible)
    assert.is_false(factory.nodes.revive_penalty_text.Visible)
    assert.is_false(card_button.Visible)
    assert.are.equal(initial_count, factory.create_count)
    assert.are.equal(countdown_node, factory.nodes.revive_countdown_value)
  end)

  it("Relayout 在 1920x1080、1280x720 与 2560x1440 原地更新位置、尺寸与字号且零新建节点", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.RevivePanel.new(factory)
    assert.has_error(function()
      panel:Relayout(1920, 1080)
    end)
    panel:Init()
    local initial_count = factory.create_count
    local title_node = factory.nodes.revive_countdown_caption
    local buy_button = factory.nodes.revive_shop_SNAKE_BODY_button

    assert.is_true(panel:Relayout(1920, 1080))
    assert.are.same({ x = 560, y = 120 }, title_node.Position)
    assert.are.same({ width = 180, height = 36 }, title_node.Size)
    assert.are.equal(24, title_node.FontSize)
    local button_width_1080 = buy_button.Size.width
    local button_font_1080 = buy_button.ButtonTextFontSize
    assert.is_true(button_width_1080 > 0)
    assert.is_true(button_font_1080 >= 10)

    assert.is_true(panel:Relayout(1280, 720))
    assert.are.same({ x = 373, y = 80 }, title_node.Position)
    assert.are.same({ width = 120, height = 24 }, title_node.Size)
    assert.are.equal(16, title_node.FontSize)
    assert.is_true(buy_button.Size.width < button_width_1080)
    assert.is_true(buy_button.ButtonTextFontSize < button_font_1080)

    assert.is_true(panel:Relayout(2560, 1440))
    assert.are.same({ x = 747, y = 160 }, title_node.Position)
    assert.are.same({ width = 240, height = 48 }, title_node.Size)
    assert.are.equal(32, title_node.FontSize)
    assert.is_true(buy_button.Size.width > button_width_1080)

    assert.is_false(panel:Relayout(0, 720))
    assert.is_false(panel:Relayout(1280, -1))
    assert.are.same({ x = 747, y = 160 }, title_node.Position)
    assert.are.equal(initial_count, factory.create_count)
  end)
end)
