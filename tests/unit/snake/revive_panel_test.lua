local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local UiKit = require("client.arena_panels.api")
local ArenaViewApi = require("client.arena_view.api")
local Spoke = require("common.packages.spoke.api")
local LayoutUtil = UiKit.LayoutUtil
local Tokens = UiKit.Tokens
local FakeUiFactory = require("tests.support.fake_ui_factory")

local Config = Kernel.Config
local EXPECTED_COUNTDOWN_EFFECT_TEXT = "倒计时结束自动复活，重置本局成长属性，仅保留商城永久强化"
local EXPECTED_COIN_EFFECT_TEXT = "立即复活，重置本局成长属性，仅保留商城永久强化"
local EXPECTED_KEEP_EFFECT_TEXT = "跳过倒计时立即复活，保留阵亡前全部状态"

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

local function assert_color(node, token, label)
  assert.is_not_nil(node.Color, label .. " 缺少染色")
  assert.are.equal(token[1], node.Color.r, label .. " R")
  assert.are.equal(token[2], node.Color.g, label .. " G")
  assert.are.equal(token[3], node.Color.b, label .. " B")
  assert.are.equal(token[4], node.Color.a, label .. " A")
end

local function assert_button_state(node, enabled, normal_token, label)
  assert.are.equal(enabled, node.TouchEnabled, label .. " TouchEnabled")
  assert_color(node, enabled and normal_token or Tokens.COLOR.BTN_DISABLED, label)
end

local function assert_text_color(node, token, label)
  assert.is_not_nil(node.TextColor, label .. " 缺少字色")
  assert.are.equal(token[1], node.TextColor[1], label .. " R")
  assert.are.equal(token[2], node.TextColor[2], label .. " G")
  assert.are.equal(token[3], node.TextColor[3], label .. " B")
  assert.are.equal(token[4], node.TextColor[4], label .. " A")
end

local function assert_asset_registered(node, expected, label)
  assert.are.equal(expected, node.Image, label .. " 贴图")
  assert.is_not_nil(Tokens.ASSET_META[node.Image], label .. " 资产未登记")
end

---按钮文案由挂在色块下的子 EUITextLabel 承载。
local function button_label(node)
  return node ~= nil and node._label or nil
end

local function assert_stretch_valid(node, label)
  assert.is_not_nil(node.StretchArea, label .. " 应有安全九宫格")
  assert.is_true(node.Size.width > 0 and node.Size.height > 0, label .. " 应有正尺寸")
  assert.is_true(
    node.StretchArea.top + node.StretchArea.bottom < node.Size.height,
    label .. " 纵向九宫格折叠"
  )
  assert.is_true(
    node.StretchArea.left + node.StretchArea.right < node.Size.width,
    label .. " 横向九宫格折叠"
  )
end

local function rect_inside(inner, outer)
  local epsilon = 0.001
  return inner.x >= outer.x - epsilon
    and inner.y >= outer.y - epsilon
    and inner.x + inner.w <= outer.x + outer.w + epsilon
    and inner.y + inner.h <= outer.y + outer.h + epsilon
end

local function rects_overlap(a, b)
  return a.x < b.x + b.w
    and b.x < a.x + a.w
    and a.y < b.y + b.h
    and b.y < a.y + a.h
end

local function waiting_snapshot()
  return make_snapshot({
    tick = 100,
    gold_beans = 20,
    paradise_coins = 80,
    shop = make_shop({
      SNAKE_BODY = { level = 99, max_level = 99, price_gold_beans = 5, at_max_level = true },
      SPEED = { level = 2, max_level = 30, price_gold_beans = 15, at_max_level = false },
    }),
    revive = {
      death_x_m = 4.5,
      death_y_m = -3.25,
      remaining_ticks = 180,
      total_ticks = 240,
      available_modes = { Protocol.REVIVE_MODES.FREE, Protocol.REVIVE_MODES.KEEP_REVIVE },
    },
  })
end

describe("client.arena_panels RevivePanel 复活等待与商城面板", function()
  it("标量 Memo 只写变化倒计时、单行报价与触控、真实画幅变化", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.RevivePanel.new(factory)
    panel:Init()
    local tree = Spoke.SpokeTree.spawn_manual(Spoke.LambdaEpoch.new(function(builder)
      panel:attach_spoke(builder)
    end))
    local function flush()
      tree:flush()
      assert.is_nil(tree.fault)
    end
    local function snapshot(ticks)
      return make_snapshot({
        revive = { remaining_ticks = ticks, total_ticks = 240, available_modes = { Protocol.REVIVE_MODES.FREE } },
      })
    end
    local function setter_counts()
      local counts = {}
      for name, node in pairs(factory.nodes) do
        counts[name] = {
          node.set_text_calls, node.set_disabled_calls, node.set_visible_calls,
          node.set_position_calls, node.set_size_calls, node.set_font_size_calls, node.set_color_calls,
        }
      end
      return counts
    end
    flush()
    assert.is_true(panel:Relayout(1920, 1080))
    local view = panel:Update(snapshot(30))
    local countdown, root = factory.nodes.revive_countdown_value, factory.nodes.revive_root
    assert.are.equal("1.0s", view.countdown_text)
    assert.is_false(root.Visible)
    flush()
    assert.are.equal("1.0s", countdown.Text)
    assert.is_true(root.Visible)
    local product = Protocol.UPGRADES.SPEED
    local baseline, created = setter_counts(), factory.create_count

    panel:Init()
    panel:Update(snapshot(30))
    local current = snapshot(30)
    current.local_player.gold_beans = 999
    current.local_player.paradise_coins = 123
    panel:Update(current)
    current.local_player.revive.remaining_ticks = 29
    panel:Update(current)
    assert.is_true(panel:Relayout(1920, 1080))
    assert.is_false(panel:apply_purchase_result({ product = product, request_id = "unknown", ok = true, level = 3 }))
    flush()
    assert.are.same(baseline, setter_counts())

    current.local_player.revive.remaining_ticks = 27
    panel:Update(current)
    flush()
    assert.are.equal("0.9s", countdown.Text)
    baseline.revive_countdown_value[1] = baseline.revive_countdown_value[1] + 1
    assert.are.same(baseline, setter_counts())

    local item = current.local_player.shop.SPEED
    item.level, item.price_gold_beans = 2, 42.0
    panel:Update(current)
    flush()
    assert.are.equal("2/30", factory.nodes.revive_shop_SPEED_level.Text)
    assert.are.equal("42", factory.nodes.revive_shop_SPEED_price.Text)
    baseline.revive_shop_SPEED_level[1] = baseline.revive_shop_SPEED_level[1] + 1
    baseline.revive_shop_SPEED_price[1] = baseline.revive_shop_SPEED_price[1] + 1
    assert.are.same(baseline, setter_counts())

    local button = factory.nodes.revive_shop_SPEED_button
    item.unavailable = true
    panel:Update(current)
    flush()
    assert_button_state(button, false, Tokens.COLOR.BTN_BLUE, "未上架")
    assert.are.equal("不可用", button_label(button).Text)
    baseline.revive_shop_SPEED_button[1] = baseline.revive_shop_SPEED_button[1] + 1
    baseline.revive_shop_SPEED_button[2] = baseline.revive_shop_SPEED_button[2] + 1
    baseline.revive_shop_SPEED_button_text[1] = baseline.revive_shop_SPEED_button_text[1] + 1
    assert.are.same(baseline, setter_counts())

    item.unavailable = false
    panel:Update(current)
    flush()
    baseline = setter_counts()
    assert.is_true(panel:begin_purchase(product, "speed-1"))
    flush()
    assert_button_state(button, false, Tokens.COLOR.BTN_BLUE, "待确认")
    assert.are.equal("待确认", button_label(button).Text)
    baseline.revive_shop_SPEED_button[1] = baseline.revive_shop_SPEED_button[1] + 1
    baseline.revive_shop_SPEED_button[2] = baseline.revive_shop_SPEED_button[2] + 1
    baseline.revive_shop_SPEED_button_text[1] = baseline.revive_shop_SPEED_button_text[1] + 1
    assert.are.same(baseline, setter_counts())

    local receipt = { product = product, request_id = "speed-1", ok = false, reason = Protocol.REJECTION_REASONS.NOT_FOR_SALE }
    assert.is_true(panel:apply_purchase_result(receipt))
    flush()
    assert.are.equal("购买失败: 商品未在售", factory.nodes.revive_feedback_text.Text)
    baseline = setter_counts()
    assert.is_false(panel:apply_purchase_result(receipt))
    flush()
    assert.are.same(baseline, setter_counts())

    assert.is_true(panel:Relayout(720, 1280))
    flush()
    assert.is_true(root.set_size_calls > baseline.revive_root[5])
    assert.are.equal(720, root.Size.width)
    assert.are.equal(1280, root.Size.height)
    for name, counts in pairs(setter_counts()) do
      for _, index in ipairs({ 1, 2, 3, 7 }) do
        assert.are.equal(baseline[name][index], counts[index], name)
      end
    end
    assert.are.equal(created, factory.create_count)
    assert.are.equal(root, factory.nodes.revive_root)
    panel:dispose()
    tree:dispose()
  end)

  it("只读复活视图枚举不泄漏底表", function()
    local panel = UiKit.RevivePanel.new(FakeUiFactory.new())
    panel:Init()
    local view = panel:Update(waiting_snapshot())
    for _, proxy in ipairs({ view, view.shop_by_id.SPEED, view.modes_by_id.paradise_coin }) do
      local _, state = pairs(proxy)
      if type(state) == "table" then
        pcall(function() state.unexpected = true end)
        assert.is_nil(state.unexpected)
      end
      local keys = 0
      for key in pairs(proxy) do
        assert.are_not.equal("unexpected", key)
        keys = keys + 1
      end
      assert.is_true(keys > 0)
      assert.is_nil(proxy.unexpected)
    end
    panel:dispose()
  end)

  it("Init 在真实父子容器内创建全量节点并登记 14588/31003/11081 资产与 Token", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.RevivePanel.new(factory)
    panel:Init()
    local first_count = factory.create_count
    assert.is_true(first_count >= 50, "复活与商城面板应创建全部容器与节点，实际: " .. tostring(first_count))
    for _, node in ipairs(factory.order) do
      assert.is_false(node.Visible, node.name .. " 初始应隐藏")
      assert.is_false(node:is_effectively_visible(), node.name .. " 初始不应有效可见")
    end

    local root = factory.nodes.revive_root
    local mask = factory.nodes.revive_modal_mask
    local bg = factory.nodes.revive_modal_bg
    assert.are.equal("EUILayout", root.kind)
    assert.is_nil(root.parent)
    assert.are.equal(root, mask.parent)
    assert.are.equal(root, bg.parent)

    assert_asset_registered(mask, Tokens.ASSET.MODAL_MASK, "遮罩")
    assert.are.equal("official://image/14588", mask.Image)
    assert.are.equal(Tokens.OPACITY.MODAL_MASK, mask.Opacity)
    assert.are.equal(Tokens.Z.MODAL_MASK, mask.LocalZOrder)
    assert.is_true(mask.TouchEnabled)
    assert.is_true(mask.SwallowTouchEnabled)

    assert_asset_registered(bg, Tokens.ASSET.MODAL_PANEL, "底板")
    assert.are.equal("official://image/31003", bg.Image)
    assert.are.equal(Tokens.Z.MODAL_PANEL, bg.LocalZOrder)
    assert.are.same(Tokens.STRETCH.MODAL_PANEL, bg._raw_stretch)

    local cards = {
      factory.nodes.revive_countdown_card,
      factory.nodes.revive_mode_paradise_coin_card,
      factory.nodes.revive_mode_keep_revive_card,
      factory.nodes.revive_shop_card,
    }
    for _, card in ipairs(cards) do
      assert.are.equal("EUIImage", card.kind)
      assert.are.equal(bg, card.parent, card.name .. " 应挂在底板容器内")
      assert_asset_registered(card, Tokens.ASSET.ROUND_RECT, card.name)
      assert.are.equal("official://image/11081", card.Image)
      assert_color(card, Tokens.COLOR.CARD_CREAM, card.name)
      assert.are.equal(Tokens.Z.MODAL_CARD, card.LocalZOrder)
      assert.are.same(Tokens.STRETCH.SUB_CARD, card._raw_stretch)
    end

    assert.is_nil(factory.nodes.revive_penalty_card, "合并惩罚卡已拆分为各区域效果说明")
    assert.is_nil(factory.nodes.revive_penalty_text)
    assert.is_nil(factory.nodes.revive_mode_free_card, "免费复活不再作为选项卡显示")
    assert.is_nil(factory.nodes.revive_mode_free_button)
    assert.are.equal(factory.nodes.revive_countdown_card, factory.nodes.revive_countdown_caption.parent)
    assert.are.equal(factory.nodes.revive_countdown_card, factory.nodes.revive_countdown_value.parent)
    assert.are.equal(factory.nodes.revive_countdown_card, factory.nodes.revive_countdown_effect.parent)
    assert.are.equal(factory.nodes.revive_mode_paradise_coin_card, factory.nodes.revive_mode_paradise_coin_effect.parent)
    assert.are.equal(factory.nodes.revive_mode_keep_revive_card, factory.nodes.revive_mode_keep_revive_effect.parent)
    assert.are.equal(factory.nodes.revive_shop_card, factory.nodes.revive_shop_SNAKE_BODY_name.parent)
    assert.are.equal(factory.nodes.revive_shop_card, factory.nodes.revive_shop_SNAKE_BODY_button.parent)
    assert.are.equal(bg, factory.nodes.revive_shop_title.parent)
    assert.are.equal(bg, factory.nodes.revive_feedback_text.parent)

    local button_count = 0
    for _, node in ipairs(factory.order) do
      if node.is_button == true then
        button_count = button_count + 1
        assert.are.equal("official://image/11081", node.Image, node.name .. " 应统一使用 11081")
        assert.are_not.equal("official://image/10049", node.Image)
        assert.are_not.equal("official://image/10047", node.Image)
        assert.are.same(Tokens.STRETCH.BUTTON, node._raw_stretch)
        assert.are.equal(Tokens.Z.MODAL_CONTENT, node.LocalZOrder)
        local label = button_label(node)
        assert.is_not_nil(label, node.name .. " 应带文案子标签")
        assert.are.equal(node, label.parent, node.name .. " 文案标签应挂在按钮内")
      end
    end
    assert.are.equal(7, button_count, "两种付费复活入口与五种商城商品共 7 个按钮")
    assert_button_state(factory.nodes.revive_mode_paradise_coin_button, false, Tokens.COLOR.BTN_GOLD, "复活按钮")
    assert_text_color(button_label(factory.nodes.revive_mode_paradise_coin_button), Tokens.COLOR.BTN_GOLD_TEXT, "复活按钮字色")
    assert_button_state(factory.nodes.revive_shop_SNAKE_BODY_button, false, Tokens.COLOR.BTN_BLUE, "商城按钮")
    assert_text_color(button_label(factory.nodes.revive_shop_SNAKE_BODY_button), Tokens.COLOR.BTN_BLUE_TEXT, "商城按钮字色")

    panel:Init()
    assert.are.equal(first_count, factory.create_count)
    assert.has_error(function()
      UiKit.RevivePanel.new(nil)
    end)
    assert.has_error(function()
      UiKit.RevivePanel.new({ create_label = function() end, create_button = function() end })
    end)
  end)

  it("两张付费复活卡以原色货币图标和配置金额展示价格", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.RevivePanel.new(factory)
    panel:Init()
    panel:Update(waiting_snapshot())
    for _, expected in ipairs({
      { mode = "paradise_coin", image = "official://image/15056", amount = "100" },
      { mode = "keep_revive", image = "official://image/15055", amount = "5" },
    }) do
      local prefix = "revive_mode_" .. expected.mode
      local icon = assert(factory.nodes[prefix .. "_price_icon"], prefix)
      assert_asset_registered(icon, expected.image, prefix)
      assert.are.same({ w = 156, h = 156, icon = true }, Tokens.ASSET_META[expected.image])
      assert_color(icon, Tokens.COLOR.TINT_WHITE, prefix)
      assert.are.equal(factory.nodes[prefix .. "_card"], icon.parent)
      assert.is_true(icon:is_effectively_visible())
      assert.is_false(icon.TouchEnabled)
      assert.are.equal(expected.amount, factory.nodes[prefix .. "_price"].Text)
    end
  end)

  it("Update 原地刷新文案、有效可见性、触控状态与基于 model enabled 的点击 gate", function()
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
    local coin_button = factory.nodes.revive_mode_paradise_coin_button
    local keep_button = factory.nodes.revive_mode_keep_revive_button

    panel:Update(waiting_snapshot())
    for _, node in ipairs(factory.order) do
      assert.is_true(node:is_effectively_visible(), node.name .. " 等待态应有效可见")
    end
    local waiting_view = panel:view()
    assert.are.equal(180, waiting_view.remaining_ticks)
    assert.are.equal(240, waiting_view.total_ticks)
    assert.are.equal(2, #waiting_view.modes)
    assert.are.equal("paradise_coin", waiting_view.modes[1].id)
    assert.are.equal("keep_revive", waiting_view.modes[2].id)
    assert.has_error(function()
      waiting_view.modes[1].enabled = true
    end)
    local expected_shop_ids = { "SNAKE_BODY", "SIZE", "SPEED", "MAGNET", "REVIVE_TIME_CARD" }
    assert.are.equal(#expected_shop_ids, #waiting_view.shop)
    for i, product_id in ipairs(expected_shop_ids) do
      assert.are.equal(product_id, waiting_view.shop[i].id)
    end

    assert.is_true(factory.nodes.revive_modal_mask.TouchEnabled)
    assert.is_true(factory.nodes.revive_modal_mask.SwallowTouchEnabled)
    assert.is_false(factory.nodes.revive_countdown_caption.TouchEnabled)

    assert.are.equal("6.0s", countdown_node.Text)
    assert.is_nil(factory.nodes.revive_gold_beans_value)
    assert.is_nil(factory.nodes.revive_paradise_coins_value)
    assert.are.equal("复活倒计时", factory.nodes.revive_countdown_caption.Text)
    assert.are.equal(EXPECTED_COUNTDOWN_EFFECT_TEXT, factory.nodes.revive_countdown_effect.Text)
    assert.are.equal(EXPECTED_COIN_EFFECT_TEXT, factory.nodes.revive_mode_paradise_coin_effect.Text)
    assert.are.equal(EXPECTED_KEEP_EFFECT_TEXT, factory.nodes.revive_mode_keep_revive_effect.Text)

    assert_button_state(
      factory.nodes.revive_mode_paradise_coin_button,
      false,
      Tokens.COLOR.BTN_GOLD,
      "乐园币复活按钮"
    )
    assert.are.equal("不可用", factory.nodes.revive_mode_paradise_coin_status.Text)
    assert_button_state(keep_button, true, Tokens.COLOR.BTN_GOLD, "保级复活按钮")
    assert.are.equal("", factory.nodes.revive_mode_keep_revive_status.Text)
    assert.are.equal("100", factory.nodes.revive_mode_paradise_coin_price.Text)
    assert.are.equal("5", factory.nodes.revive_mode_keep_revive_price.Text)
    assert.are.equal("乐园币复活", button_label(coin_button).Text)
    assert.are.equal("保级复活", button_label(keep_button).Text)

    assert.are.equal("永久蛇身", factory.nodes.revive_shop_SNAKE_BODY_name.Text)
    assert.are.equal("5", factory.nodes.revive_shop_SNAKE_BODY_price.Text)
    assert.are.equal("99/99", factory.nodes.revive_shop_SNAKE_BODY_level.Text)
    assert.are.equal("出生蛇身 +1 节", factory.nodes.revive_shop_SNAKE_BODY_status.Text)
    assert.are.equal("已满级", button_label(body_button).Text)
    assert_button_state(body_button, false, Tokens.COLOR.BTN_BLUE, "蛇身商品按钮")
    assert.is_false(body_button:simulate_click())

    assert.are.equal("2/30", factory.nodes.revive_shop_SPEED_level.Text)
    assert.are.equal("15", factory.nodes.revive_shop_SPEED_price.Text)
    assert.are.equal("出生速度 +10%", factory.nodes.revive_shop_SPEED_status.Text)
    assert.are.equal("购买", button_label(factory.nodes.revive_shop_SPEED_button).Text)
    assert_button_state(
      factory.nodes.revive_shop_SPEED_button,
      true,
      Tokens.COLOR.BTN_BLUE,
      "加速商品按钮"
    )

    assert.is_true(card_button:simulate_click())
    assert.are.same({ Protocol.UPGRADES.REVIVE_TIME_CARD }, requested_purchases)
    assert.is_true(panel:begin_purchase(Protocol.UPGRADES.REVIVE_TIME_CARD, "buy-card-1"))
    assert_button_state(card_button, false, Tokens.COLOR.BTN_BLUE, "减时卡按钮")
    assert.is_false(card_button:simulate_click())
    assert.are.equal("复活等待 -5s", factory.nodes.revive_shop_REVIVE_TIME_CARD_status.Text)
    assert.are.equal("待确认", button_label(card_button).Text)
    assert.are.equal("6.0s", countdown_node.Text)

    assert.is_false(panel:apply_receipt({
      type = Protocol.MESSAGE_TYPES.PURCHASE_RESULT,
      request_id = "wrong-buy-req",
      product = Protocol.UPGRADES.REVIVE_TIME_CARD,
      ok = true,
      level = 9,
      max_level = 12,
      currency = Protocol.CURRENCIES.GOLD_BEANS,
      balance = 1,
      revive_remaining_ticks = 0,
    }))
    assert_button_state(card_button, false, Tokens.COLOR.BTN_BLUE, "减时卡按钮")
    assert.are.equal("0/12", factory.nodes.revive_shop_REVIVE_TIME_CARD_level.Text)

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
      revive_remaining_ticks = 0,
    }))
    assert_button_state(card_button, true, Tokens.COLOR.BTN_BLUE, "减时卡按钮")
    assert.are.equal("1/12", factory.nodes.revive_shop_REVIVE_TIME_CARD_level.Text)
    assert.are.equal("0.0s", countdown_node.Text)
    assert_button_state(coin_button, false, Tokens.COLOR.BTN_GOLD, "乐园币复活按钮")
    assert.are.equal("不可用", factory.nodes.revive_mode_paradise_coin_status.Text)
    assert.are.equal("购买成功", factory.nodes.revive_feedback_text.Text)

    panel:Update(make_snapshot({
      tick = 100,
      gold_beans = 20,
      paradise_coins = 80,
      shop = make_shop({
        SPEED = { level = 2, max_level = 30, price_gold_beans = 15, at_max_level = false },
      }),
      revive = {
        remaining_ticks = 180,
        total_ticks = 240,
        available_modes = { Protocol.REVIVE_MODES.FREE, Protocol.REVIVE_MODES.KEEP_REVIVE },
      },
    }))
    assert.are.equal("1/12", factory.nodes.revive_shop_REVIVE_TIME_CARD_level.Text)
    assert.are.equal("0.0s", countdown_node.Text)
    assert_button_state(coin_button, false, Tokens.COLOR.BTN_GOLD, "乐园币复活按钮")

    assert.is_true(panel:begin_purchase(Protocol.UPGRADES.SPEED, "buy-speed-fail"))
    assert.is_true(panel:apply_receipt({
      type = Protocol.MESSAGE_TYPES.PURCHASE_RESULT,
      request_id = "buy-speed-fail",
      product = Protocol.UPGRADES.SPEED,
      ok = false,
      reason = Protocol.REJECTION_REASONS.INSUFFICIENT_FUNDS,
      level = 9,
      max_level = 30,
      currency = Protocol.CURRENCIES.GOLD_BEANS,
      balance = 77,
    }))
    assert.are.equal("2/30", factory.nodes.revive_shop_SPEED_level.Text)
    assert.are.equal("购买失败: 余额不足", factory.nodes.revive_feedback_text.Text)
    local speed_button = factory.nodes.revive_shop_SPEED_button
    assert.is_false(panel:view().shop_by_id.SPEED.pending)
    assert_button_state(speed_button, true, Tokens.COLOR.BTN_BLUE, "加速商品按钮")
    assert.is_true(panel:begin_purchase(Protocol.UPGRADES.SPEED, "buy-speed-retry"))
    assert_button_state(speed_button, false, Tokens.COLOR.BTN_BLUE, "加速商品按钮")
    assert.is_true(panel:apply_receipt({
      type = Protocol.MESSAGE_TYPES.PURCHASE_RESULT,
      request_id = "buy-speed-retry",
      product = Protocol.UPGRADES.SPEED,
      ok = false,
      reason = Protocol.REJECTION_REASONS.INSUFFICIENT_FUNDS,
    }))
    assert_button_state(speed_button, true, Tokens.COLOR.BTN_BLUE, "加速商品按钮")

    assert.is_true(keep_button:simulate_click())
    assert.are.same({ Protocol.REVIVE_MODES.KEEP_REVIVE }, requested_revives)
    assert.is_true(panel:begin_revive(Protocol.REVIVE_MODES.KEEP_REVIVE, "rev-1"))
    assert_button_state(keep_button, false, Tokens.COLOR.BTN_GOLD, "保级复活按钮")
    assert.is_false(keep_button:simulate_click())
    assert.are.equal("待确认", factory.nodes.revive_mode_keep_revive_status.Text)

    assert.is_false(panel:apply_receipt({
      type = Protocol.MESSAGE_TYPES.REVIVE_RESULT,
      request_id = "rev-other",
      mode = Protocol.REVIVE_MODES.KEEP_REVIVE,
      ok = true,
    }))
    assert.is_true(panel:view().visible)
    assert_button_state(keep_button, false, Tokens.COLOR.BTN_GOLD, "保级复活按钮")
    assert.is_false(keep_button:simulate_click())
    assert.are.equal("待确认", factory.nodes.revive_mode_keep_revive_status.Text)

    assert.is_true(panel:apply_receipt({
      type = Protocol.MESSAGE_TYPES.REVIVE_RESULT,
      request_id = "rev-1",
      mode = Protocol.REVIVE_MODES.KEEP_REVIVE,
      ok = false,
      reason = Protocol.REJECTION_REASONS.INSUFFICIENT_FUNDS,
    }))
    assert.is_true(panel:view().visible)
    assert_button_state(keep_button, true, Tokens.COLOR.BTN_GOLD, "保级复活按钮")
    assert.are.equal("复活失败: 余额不足", factory.nodes.revive_feedback_text.Text)

    assert.is_true(panel:begin_revive(Protocol.REVIVE_MODES.KEEP_REVIVE, "rev-1b"))
    assert.is_false(keep_button.TouchEnabled)
    assert.is_true(panel:apply_receipt({
      type = Protocol.MESSAGE_TYPES.REVIVE_RESULT,
      request_id = "rev-1b",
      mode = Protocol.REVIVE_MODES.KEEP_REVIVE,
      ok = true,
    }))
    assert.is_false(countdown_node.Visible)
    assert.is_false(factory.nodes.revive_countdown_card.Visible)
    assert.is_false(factory.nodes.revive_countdown_effect.Visible)
    assert.is_false(card_button.Visible)
    for _, node in ipairs(factory.order) do
      assert.is_false(node:is_effectively_visible(), node.name .. " 复活成功后应整体隐藏")
    end
    assert.are.equal(initial_count, factory.create_count)
    assert.are.equal(countdown_node, factory.nodes.revive_countdown_value)

    -- 复活成功后可由后续等待快照重新展开；乐园币入口按服务端 allowed 可用，免费复活改为倒计时自动触发。
    local ready_view = panel:Update(make_snapshot({
      tick = 340,
      gold_beans = 50,
      paradise_coins = 100,
      shop = make_shop({
        SNAKE_BODY = { level = 99, max_level = 99, price_gold_beans = 5, at_max_level = true },
        SPEED = { level = 3, max_level = 30, price_gold_beans = 15, at_max_level = false },
        SIZE = { level = 30, max_level = 30, price_gold_beans = 10, at_max_level = true },
        MAGNET = { level = 1, max_level = 30, price_gold_beans = 20, at_max_level = false, unavailable = true },
        REVIVE_TIME_CARD = { level = 2, max_level = 12, price_gold_beans = 5, at_max_level = false },
      }),
      revive = {
        remaining_ticks = 0,
        total_ticks = 240,
        available_modes = { Protocol.REVIVE_MODES.FREE, Protocol.REVIVE_MODES.PARADISE_COIN },
      },
    }))
    assert.is_true(factory.nodes.revive_countdown_value:is_effectively_visible())
    assert.are.equal("0.0s", countdown_node.Text)
    coin_button = factory.nodes.revive_mode_paradise_coin_button
    assert_button_state(coin_button, true, Tokens.COLOR.BTN_GOLD, "乐园币复活按钮")
    assert.are.equal("乐园币复活", button_label(coin_button).Text)
    assert.are.equal("100", factory.nodes.revive_mode_paradise_coin_price.Text)
    assert.are.equal("", factory.nodes.revive_mode_paradise_coin_status.Text)
    assert_button_state(keep_button, false, Tokens.COLOR.BTN_GOLD, "保级复活按钮")
    assert.are.equal("不可用", factory.nodes.revive_mode_keep_revive_status.Text)

    local shop_expectations = {
      { id = "SNAKE_BODY", label = "永久蛇身", price = "5", level = "99/99", effect = "出生蛇身 +1 节", status = "已满级", disabled = true },
      { id = "SIZE", label = "永久变大", price = "10", level = "30/30", effect = "体型间距 +10%", status = "已满级", disabled = true },
      { id = "SPEED", label = "永久加速", price = "15", level = "3/30", effect = "出生速度 +10%", status = "购买", disabled = false },
      { id = "MAGNET", label = "永久吸力", price = "20", level = "1/30", effect = "吸收半径 +0.5m", status = "不可用", disabled = true },
      { id = "REVIVE_TIME_CARD", label = "减时卡", price = "5", level = "2/12", effect = "复活等待 -5s", status = "购买", disabled = false },
    }
    for i, expected in ipairs(shop_expectations) do
      assert.are.equal(expected.id, ready_view.shop[i].id)
      local prefix = "revive_shop_" .. expected.id
      assert.are.equal(expected.label, factory.nodes[prefix .. "_name"].Text)
      local icon = assert(factory.nodes[prefix .. "_price_icon"], prefix)
      assert_asset_registered(icon, "official://image/15055", prefix)
      assert_color(icon, Tokens.COLOR.TINT_WHITE, prefix)
      assert.are.equal(factory.nodes.revive_shop_card, icon.parent)
      assert.is_true(icon:is_effectively_visible())
      assert.is_false(icon.TouchEnabled)
      assert.are.equal(expected.price, factory.nodes[prefix .. "_price"].Text)
      assert.are.equal(expected.level, factory.nodes[prefix .. "_level"].Text)
      assert.are.equal(expected.effect, factory.nodes[prefix .. "_status"].Text, expected.label .. " 状态列展示效果说明")
      local button = factory.nodes[prefix .. "_button"]
      assert_button_state(button, not expected.disabled, Tokens.COLOR.BTN_BLUE, expected.label)
      assert.are.equal(expected.status, button_label(button).Text, expected.label .. " 按钮展示操作状态")
    end
    assert.is_false(panel:begin_purchase(Protocol.UPGRADES.SNAKE_BODY, "req-max"))
    assert.has_error(function()
      ready_view.remaining_ticks = 1
    end)
    assert.has_error(function()
      ready_view.shop_by_id.SPEED.enabled = false
    end)
    assert.are.equal(initial_count, factory.create_count)
  end)

  it("乐园币成功回执立即关窗清 pending 且不被同 tick 等待快照重开", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.RevivePanel.new(factory)
    panel:Init()
    local coin_button = factory.nodes.revive_mode_paradise_coin_button
    panel:Update(make_snapshot({
      tick = 200,
      gold_beans = 5,
      paradise_coins = 100,
      revive = {
        remaining_ticks = 90,
        total_ticks = 240,
        available_modes = { Protocol.REVIVE_MODES.PARADISE_COIN },
      },
    }))
    assert_button_state(coin_button, true, Tokens.COLOR.BTN_GOLD, "乐园币复活按钮")
    assert.is_true(panel:begin_revive(Protocol.REVIVE_MODES.PARADISE_COIN, "coin-rev-1"))
    assert_button_state(coin_button, false, Tokens.COLOR.BTN_GOLD, "乐园币复活按钮")

    assert.is_true(panel:apply_receipt({
      type = Protocol.MESSAGE_TYPES.REVIVE_RESULT,
      request_id = "coin-rev-1",
      mode = Protocol.REVIVE_MODES.PARADISE_COIN,
      ok = true,
    }))
    assert.is_false(panel:view().visible)
    assert.is_false(factory.nodes.revive_root:is_effectively_visible())
    assert.is_false(panel:view().modes_by_id.paradise_coin.pending)
    assert.is_false(coin_button.TouchEnabled)
    assert.are.equal("复活成功", panel:view().feedback_text)
    assert.are.equal("复活成功", factory.nodes.revive_feedback_text.Text)

    panel:Update(make_snapshot({
      tick = 200,
      gold_beans = 0,
      paradise_coins = 0,
      revive = {
        remaining_ticks = 90,
        total_ticks = 240,
        available_modes = { Protocol.REVIVE_MODES.PARADISE_COIN },
      },
    }))
    assert.is_false(panel:view().visible)
    assert.is_false(factory.nodes.revive_root:is_effectively_visible())

    panel:Update(make_snapshot({
      tick = 201,
      gold_beans = 0,
      paradise_coins = 100,
      revive = {
        remaining_ticks = 90,
        total_ticks = 240,
        available_modes = { Protocol.REVIVE_MODES.PARADISE_COIN },
      },
    }))
    assert.is_true(panel:view().visible)
    assert.is_true(factory.nodes.revive_root:is_effectively_visible())
    assert.are.equal("", panel:view().feedback_text, "下一次进入复活等待不得残留上一次复活成功提示")
    assert.are.equal("", factory.nodes.revive_feedback_text.Text)
  end)

  it("购买失败反馈在本次打开期间保留并在关窗重开后清空", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.RevivePanel.new(factory)
    panel:Init()
    local revive_fields = {
      remaining_ticks = 180,
      total_ticks = 240,
      available_modes = { Protocol.REVIVE_MODES.FREE },
    }
    panel:Update(make_snapshot({ tick = 100, revive = revive_fields }))
    assert.is_true(panel:begin_purchase(Protocol.UPGRADES.SPEED, "buy-insufficient"))
    assert.is_true(panel:apply_receipt({
      type = Protocol.MESSAGE_TYPES.PURCHASE_RESULT,
      request_id = "buy-insufficient",
      product = Protocol.UPGRADES.SPEED,
      ok = false,
      reason = Protocol.REJECTION_REASONS.INSUFFICIENT_FUNDS,
    }))
    assert.are.equal("购买失败: 余额不足", factory.nodes.revive_feedback_text.Text)

    panel:Update(make_snapshot({ tick = 101, revive = revive_fields }))
    assert.are.equal("购买失败: 余额不足", factory.nodes.revive_feedback_text.Text, "同次打开收到后续快照不应清掉错误反馈")

    panel:Update(make_snapshot({ tick = 102, revive = nil }))
    assert.is_false(panel:view().visible)
    panel:Update(make_snapshot({ tick = 103, revive = revive_fields }))
    assert.is_true(panel:view().visible)
    assert.are.equal("", factory.nodes.revive_feedback_text.Text, "再次阵亡重开面板不得残留上次购买失败文案")
  end)

  it("超时后旧单成功回执只消费一次并保留新单等待状态", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.RevivePanel.new(factory)
    panel:Init()
    local speed = Protocol.UPGRADES.SPEED
    local keep = Protocol.REVIVE_MODES.KEEP_REVIVE
    local speed_button = factory.nodes.revive_shop_SPEED_button
    local keep_button = factory.nodes.revive_mode_keep_revive_button
    panel:Update(waiting_snapshot())

    assert.is_true(panel:begin_purchase(speed, "speed-old"))
    assert.is_true(panel:apply_receipt({
      type = Protocol.MESSAGE_TYPES.PURCHASE_RESULT, product = speed, request_id = "speed-old",
      ok = false, reason = Protocol.REJECTION_REASONS.PURCHASE_TIMEOUT,
    }))
    assert.is_true(speed_button.TouchEnabled)
    assert.is_true(panel:begin_purchase(speed, "speed-new"))
    local old_purchase = {
      type = Protocol.MESSAGE_TYPES.PURCHASE_RESULT, product = speed, request_id = "speed-old",
      ok = true, level = 3, max_level = 30,
    }
    assert.is_true(panel:apply_receipt(old_purchase))
    assert.are.equal(3, panel:view().shop_by_id[speed].level)
    assert.are.equal("购买成功", factory.nodes.revive_feedback_text.Text)
    assert.is_true(panel:view().shop_by_id[speed].pending)
    assert.is_false(speed_button.TouchEnabled)
    assert.is_false(panel:apply_receipt(old_purchase))
    assert.is_true(panel:apply_receipt({
      type = Protocol.MESSAGE_TYPES.PURCHASE_RESULT, product = speed, request_id = "speed-new",
      ok = false, reason = Protocol.REJECTION_REASONS.CONFLICT,
    }))
    assert.is_true(speed_button.TouchEnabled)

    assert.is_true(panel:begin_revive(keep, "keep-old"))
    assert.is_true(panel:apply_receipt({
      type = Protocol.MESSAGE_TYPES.REVIVE_RESULT, mode = keep, request_id = "keep-old",
      ok = false, reason = Protocol.REJECTION_REASONS.PURCHASE_TIMEOUT,
    }))
    assert.is_true(keep_button.TouchEnabled)
    assert.is_true(panel:begin_revive(keep, "keep-new"))
    local old_revive = {
      type = Protocol.MESSAGE_TYPES.REVIVE_RESULT, mode = keep, request_id = "keep-old", ok = true,
    }
    assert.is_true(panel:apply_receipt(old_revive))
    assert.is_false(panel:view().visible)
    assert.is_true(panel:view().modes_by_id[keep].pending)
    assert.is_false(panel:apply_receipt(old_revive))
    assert.is_true(panel:apply_receipt({
      type = Protocol.MESSAGE_TYPES.REVIVE_RESULT, mode = keep, request_id = "keep-new",
      ok = false, reason = Protocol.REJECTION_REASONS.CONFLICT,
    }))
    assert.is_false(panel:view().modes_by_id[keep].pending)
  end)

  for _, confirmation in ipairs({ "成功回执", "权威快照" }) do
    it("乱序回执保留" .. confirmation .. "确认的满级和倒计时", function()
      local factory = FakeUiFactory.new()
      local panel = UiKit.RevivePanel.new(factory)
      panel:Init()
      local product = Protocol.UPGRADES.REVIVE_TIME_CARD
      local button = factory.nodes.revive_shop_REVIVE_TIME_CARD_button
      local level_text = factory.nodes.revive_shop_REVIVE_TIME_CARD_level
      local countdown = factory.nodes.revive_countdown_value
      local function snapshot(tick, level, remaining_ticks)
        return make_snapshot({
          tick = tick,
          shop = make_shop({
            [product] = { level = level, max_level = 12, at_max_level = level == 12 },
          }),
          revive = {
            remaining_ticks = remaining_ticks,
            total_ticks = 180,
            available_modes = { Protocol.REVIVE_MODES.FREE },
          },
        })
      end
      panel:Update(snapshot(100, 10, 180))
      assert.is_true(panel:begin_purchase(product, "card-old"))
      assert.is_true(panel:apply_receipt({
        type = Protocol.MESSAGE_TYPES.PURCHASE_RESULT, product = product, request_id = "card-old",
        ok = false, reason = Protocol.REJECTION_REASONS.PURCHASE_TIMEOUT,
      }))
      assert.is_true(button.TouchEnabled)
      assert.is_true(panel:begin_purchase(product, "card-new"))
      local new_receipt = {
        type = Protocol.MESSAGE_TYPES.PURCHASE_RESULT, product = product, request_id = "card-new",
        entity_id = 7, ok = true, level = 12, max_level = 12, revive_remaining_ticks = 0,
      }
      if confirmation == "权威快照" then
        panel:Update(snapshot(101, 12, 0))
      else
        assert.is_true(panel:apply_receipt(new_receipt))
        panel:Update(snapshot(100, 10, 180))
      end
      assert.are.equal("12/12", level_text.Text)
      assert.are.equal("0.0s", countdown.Text)
      assert.is_false(button.TouchEnabled)

      local old_receipt = {
        type = Protocol.MESSAGE_TYPES.PURCHASE_RESULT, product = product, request_id = "card-old",
        entity_id = 7, ok = true, level = 11, max_level = 12, revive_remaining_ticks = 30,
      }
      assert.is_true(panel:apply_receipt(old_receipt))
      assert.are.equal("12/12", level_text.Text)
      assert.are.equal("0.0s", countdown.Text)
      assert.is_false(button.TouchEnabled)
      assert.is_false(panel:apply_receipt(old_receipt))
      if confirmation == "权威快照" then
        assert.is_true(panel:view().shop_by_id[product].pending)
        assert.is_true(panel:apply_receipt(new_receipt))
      end
      assert.is_false(panel:view().shop_by_id[product].pending)
      assert.is_false(panel:begin_purchase(product, "card-at-max"))
    end)
  end

  it("迟到复活成功回执保留下一次阵亡的等待倒计时", function()
    local panel = UiKit.RevivePanel.new(FakeUiFactory.new())
    panel:Init()
    local mode = Protocol.REVIVE_MODES.KEEP_REVIVE
    panel:Update(waiting_snapshot())
    assert.is_true(panel:begin_revive(mode, "revive-old"))
    assert.is_true(panel:apply_receipt({
      type = Protocol.MESSAGE_TYPES.REVIVE_RESULT, mode = mode, request_id = "revive-old",
      ok = false, reason = Protocol.REJECTION_REASONS.PURCHASE_TIMEOUT,
    }))
    local next_death = waiting_snapshot()
    next_death.latest_tick = 101
    next_death.local_player.session_revive_count = 1
    panel:Update(next_death)
    local receipt = {
      type = Protocol.MESSAGE_TYPES.REVIVE_RESULT, mode = mode, request_id = "revive-old",
      entity_id = 7, ok = true,
    }
    assert.is_true(panel:apply_receipt(receipt))
    assert.is_true(panel:view().visible)
    assert.are.equal(180, panel:view().remaining_ticks)
    assert.is_false(panel:apply_receipt(receipt))
  end)

  it("旧世代减时卡回执不修改新一轮等待的倒计时", function()
    local panel = UiKit.RevivePanel.new(FakeUiFactory.new())
    panel:Init()
    local product = Protocol.UPGRADES.REVIVE_TIME_CARD
    panel:Update(waiting_snapshot())
    assert.is_true(panel:begin_purchase(product, "old-card"))
    assert.is_true(panel:apply_receipt({
      type = Protocol.MESSAGE_TYPES.PURCHASE_RESULT, product = product, request_id = "old-card",
      ok = false, reason = Protocol.REJECTION_REASONS.PURCHASE_TIMEOUT,
    }))
    panel:Update(make_snapshot({ tick = 101 }))
    local next_waiting = waiting_snapshot()
    next_waiting.latest_tick = 102
    panel:Update(next_waiting)
    assert.is_true(panel:begin_purchase(product, "new-card"))
    assert.is_true(panel:apply_receipt({
      type = Protocol.MESSAGE_TYPES.PURCHASE_RESULT, product = product, request_id = "old-card",
      entity_id = 7, ok = true, level = 2, max_level = 12, revive_remaining_ticks = 0,
    }))
    assert.are.equal(2, panel:view().shop_by_id[product].level)
    assert.are.equal(next_waiting.local_player.revive.remaining_ticks, panel:view().remaining_ticks)
    assert.is_true(panel:view().shop_by_id[product].pending)
    assert.is_false(panel:view().modes_by_id[Protocol.REVIVE_MODES.PARADISE_COIN].enabled)
  end)

  it("复活反馈文案在全屏底板安全留白内居中且不压底边", function()
    local viewports = {
      { 1920, 1080 },
      { 720, 1280 },
      { 2402, 1080 },
      { 1920, 1440 },
    }
    for _, viewport in ipairs(viewports) do
      local sw, sh = viewport[1], viewport[2]
      local factory = FakeUiFactory.new()
      local panel = UiKit.RevivePanel.new(factory)
      panel:Init()
      assert.is_true(panel:Relayout(sw, sh))
      panel:Update(waiting_snapshot())
      local frame = UiKit.Layout.new_frame()
      assert.is_true(UiKit.Layout.compute_into(sw, sh, frame))
      local bg_rect = factory.nodes.revive_modal_bg:world_rect()
      local fb_node = factory.nodes.revive_feedback_text
      local fb_rect = fb_node:world_rect()
      local shop_rect = factory.nodes.revive_shop_card:world_rect()
      local bottom_gap = bg_rect.y + bg_rect.h - (fb_rect.y + fb_rect.h)
      assert.are.same({ x = 0, y = 0, w = sw, h = sh }, bg_rect, "复活底板须铺满全屏")
      assert.is_true(fb_rect.y >= frame.modal_top - 0.001, "反馈文案须位于顶部安全区内侧")
      assert.is_true(rect_inside(fb_rect, bg_rect), sw .. "x" .. sh .. " 反馈文案不得越出底板")
      assert.is_true(
        bottom_gap >= LayoutUtil.round4(40 * frame.scale) - 0.001,
        sw .. "x" .. sh .. " 反馈文案底边须避开底板下边框（实测间距 " .. tostring(bottom_gap) .. "）"
      )
      assert.are.equal("center", fb_node.TextHorizontalAlignment, "反馈文案水平居中避开两侧圆角")
      assert.is_false(rects_overlap(fb_rect, shop_rect), "反馈文案不得与商城卡片重叠")
      assert.is_false(rects_overlap(fb_rect, factory.nodes.revive_countdown_card:world_rect()), "反馈文案不得与倒计时卡重叠")
      assert.is_false(rects_overlap(fb_rect, factory.nodes.revive_mode_keep_revive_card:world_rect()), "反馈文案不得与复活卡重叠")
    end
  end)

  it("复活 pending 锁住原本可用的其它方式并在失败后恢复", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.RevivePanel.new(factory)
    panel:Init()
    local keep_button = factory.nodes.revive_mode_keep_revive_button
    local coin_button = factory.nodes.revive_mode_paradise_coin_button
    panel:Update(make_snapshot({
      tick = 100,
      gold_beans = 100,
      paradise_coins = 100,
      revive = {
        remaining_ticks = 180,
        total_ticks = 240,
        available_modes = { Protocol.REVIVE_MODES.PARADISE_COIN, Protocol.REVIVE_MODES.KEEP_REVIVE },
      },
    }))
    assert_button_state(keep_button, true, Tokens.COLOR.BTN_GOLD, "保级复活按钮")
    assert_button_state(coin_button, true, Tokens.COLOR.BTN_GOLD, "乐园币复活按钮")

    assert.are.equal("", factory.nodes.revive_mode_keep_revive_status.Text)
    assert.are.equal("", factory.nodes.revive_mode_paradise_coin_status.Text)
    assert.is_true(panel:begin_revive(Protocol.REVIVE_MODES.KEEP_REVIVE, "keep-lock-1"))
    assert.are.equal("待确认", factory.nodes.revive_mode_keep_revive_status.Text)
    assert_button_state(keep_button, false, Tokens.COLOR.BTN_GOLD, "保级复活按钮")
    assert_button_state(coin_button, false, Tokens.COLOR.BTN_GOLD, "乐园币复活按钮")
    assert.is_false(coin_button:simulate_click())
    assert.is_false(panel:begin_revive(Protocol.REVIVE_MODES.PARADISE_COIN, "coin-lock-2"))

    assert.is_true(panel:apply_receipt({
      type = Protocol.MESSAGE_TYPES.REVIVE_RESULT,
      request_id = "keep-lock-1",
      mode = Protocol.REVIVE_MODES.KEEP_REVIVE,
      ok = false,
      reason = Protocol.REJECTION_REASONS.INSUFFICIENT_FUNDS,
    }))
    assert_button_state(coin_button, true, Tokens.COLOR.BTN_GOLD, "乐园币复活按钮")
    assert_button_state(keep_button, true, Tokens.COLOR.BTN_GOLD, "保级复活按钮")
  end)

  it("1920x1080、720x1280、2402x1080 多画幅几何、父子局部坐标、引擎左下换算、字号与资产均正确", function()
    local viewports = {
      { 1920, 1080 },
      { 720, 1280 },
      { 2402, 1080 },
    }
    local measured = {}
    local frame = UiKit.Layout.new_frame()
    for _, viewport in ipairs(viewports) do
      local sw, sh = viewport[1], viewport[2]
      local factory = FakeUiFactory.new()
      local panel = UiKit.RevivePanel.new(factory)
      panel:Init()
      assert.is_true(panel:Relayout(sw, sh))
      panel:Update(waiting_snapshot())

      assert.is_true(UiKit.Layout.compute_into(sw, sh, frame))
      assert.are.equal(sw == 720 and 0.55 or 1, frame.scale, "布局缩放偏离基准规格")
      local scale = frame.scale
      local root = factory.nodes.revive_root
      local mask = factory.nodes.revive_modal_mask
      local bg = factory.nodes.revive_modal_bg
      local root_rect = root:world_rect()
      local mask_rect = mask:world_rect()
      local bg_rect = bg:world_rect()
      assert.are.same({ x = 0, y = 0, w = sw, h = sh }, root_rect)
      assert.are.same({ x = 0, y = 0, w = sw, h = sh }, mask_rect)
      assert.are.same({ x = 0, y = 0, w = sw, h = sh }, bg_rect, "复活界面底板须全屏铺满")
      assert.are_not.equal(LayoutUtil.round4(720 * scale), bg_rect.h, "禁止 720*scale 硬写底板高")
      assert_stretch_valid(bg, "底板")

      local mask_engine = mask:engine_rect(sh)
      assert.are.same({ x = 0, y = 0, w = sw, h = sh }, {
        x = mask_engine.x,
        y = mask_engine.y,
        w = mask_engine.w,
        h = mask_engine.h,
      })
      local bg_engine = bg:engine_rect(sh)
      assert.are.equal(0, bg_engine.x)
      assert.are.equal(0, bg_engine.y)

      local cards = {
        factory.nodes.revive_countdown_card,
        factory.nodes.revive_mode_paradise_coin_card,
        factory.nodes.revive_mode_keep_revive_card,
        factory.nodes.revive_shop_card,
      }
      local card_rects = {}
      for _, card in ipairs(cards) do
        assert.is_true(card:is_effectively_visible(), card.name .. " 应有效可见")
        local card_rect = card:world_rect()
        assert.is_true(card_rect.w > 0 and card_rect.h > 0, card.name .. " 应有正尺寸")
        assert.is_true(rect_inside(card_rect, bg_rect), card.name .. " 应位于底板内")
        assert_stretch_valid(card, card.name)
        local engine = card:engine_rect(sh)
        assert.are.equal(card_rect.x, engine.x, card.name .. " 引擎 X")
        assert.are.equal(sh - card_rect.y - card_rect.h, engine.y, card.name .. " 引擎 Y")
        for j = 1, #card_rects do
          assert.is_false(
            rects_overlap(card_rect, card_rects[j].rect),
            card.name .. " 与 " .. card_rects[j].name .. " 不应重叠"
          )
        end
        card_rects[#card_rects + 1] = { name = card.name, rect = card_rect }
      end

      local shop_title_rect = factory.nodes.revive_shop_title:world_rect()
      local shop_card_rect = factory.nodes.revive_shop_card:world_rect()
      local countdown_card_rect = factory.nodes.revive_countdown_card:world_rect()
      local coin_card_rect = factory.nodes.revive_mode_paradise_coin_card:world_rect()
      local keep_card_rect = factory.nodes.revive_mode_keep_revive_card:world_rect()
      assert.is_true(countdown_card_rect.y + countdown_card_rect.h < shop_title_rect.y, "倒计时须在商城标题上方")
      assert.is_true(shop_title_rect.y + shop_title_rect.h < shop_card_rect.y, "商城标题须在商品上方")
      assert.is_true(shop_card_rect.y + shop_card_rect.h < coin_card_rect.y, "商城须在付费复活区上方")
      assert.are.equal(coin_card_rect.y, keep_card_rect.y, "两张付费复活卡应同排")
      assert.is_true(coin_card_rect.x + coin_card_rect.w < keep_card_rect.x, "乐园币卡须在保级复活卡左侧")
      assert.is_true(factory.nodes.revive_shop_SIZE_name:world_rect().y < factory.nodes.revive_shop_SPEED_name:world_rect().y, "永久变大须在永久加速上方")
      assert.is_true(factory.nodes.revive_shop_SPEED_name:world_rect().y < factory.nodes.revive_shop_MAGNET_name:world_rect().y, "永久加速须在永久吸力上方")

      local expected_fonts = ({
        ["1920x1080"] = { title = 32, body = 28, button = 28, caption = 24 },
        ["720x1280"] = { title = 18, body = 15, button = 15, caption = 13 },
        ["2402x1080"] = { title = 32, body = 28, button = 28, caption = 24 },
      })[sw .. "x" .. sh]
      assert.is_not_nil(expected_fonts)
      local title_font = expected_fonts.title
      local body_font = expected_fonts.body
      local button_font = expected_fonts.button
      local caption_font = expected_fonts.caption
      assert.are.equal(title_font, factory.nodes.revive_countdown_caption.FontSize)
      assert.are.equal(title_font, factory.nodes.revive_shop_title.FontSize)
      assert.are.equal(caption_font, factory.nodes.revive_countdown_effect.FontSize)
      assert.are.equal(caption_font, factory.nodes.revive_mode_paradise_coin_effect.FontSize)
      assert.are.equal(caption_font, factory.nodes.revive_mode_keep_revive_effect.FontSize)
      assert.are.equal(body_font, factory.nodes.revive_shop_SNAKE_BODY_name.FontSize)
      assert.are.equal(button_font, button_label(factory.nodes.revive_shop_SNAKE_BODY_button).FontSize)
      assert.is_true(title_font >= 12 and body_font >= 12 and button_font >= 12 and caption_font >= 12)

      local text_nodes = {}
      for _, node in ipairs(factory.order) do
        if node.kind == "EUITextLabel" then
          assert.is_true(node:is_effectively_visible(), node.name .. " 应有效可见")
          local rect = node:world_rect()
          assert.is_true(rect.w > 0 and rect.h > 0, node.name .. " 应有正尺寸")
          assert.is_true(rect.x >= 0 and rect.y >= 0 and rect.x + rect.w <= sw and rect.y + rect.h <= sh,
            node.name .. " 越出屏幕")
          assert.is_true(rect_inside(rect, bg_rect), node.name .. " 越出底板")
          assert.is_true(rect_inside(rect, node.parent:world_rect()), node.name .. " 越出父容器")
          local engine = node:engine_rect(sh)
          assert.are.equal(rect.x, engine.x, node.name .. " 引擎 X 换算")
          assert.are.equal(sh - rect.y - rect.h, engine.y, node.name .. " 引擎 Y 换算")
          if node.kind == "EUITextLabel" then
            assert.is_true(node.FontSize >= 12, node.name .. " 字号过小")
            assert.is_false(node.TouchEnabled, node.name .. " 文本不应拦截触控")
          end
          if node.is_button == true then
            assert.is_true(node.SwallowTouchEnabled, node.name .. " 按钮应吞并触控")
            assert.is_true(
              node.StretchArea.top + node.StretchArea.bottom < rect.h
                and node.StretchArea.left + node.StretchArea.right < rect.w,
              node.name .. " 按钮九宫格折叠"
            )
          end
          for j = 1, #text_nodes do
            assert.is_false(
              rects_overlap(rect, text_nodes[j].rect),
              node.name .. " 与 " .. text_nodes[j].name .. " 文本/按钮重叠"
            )
          end
          text_nodes[#text_nodes + 1] = { name = node.name, rect = rect }
        end
      end
      assert.is_true(#text_nodes >= 40, "应检查全部可见文本与按钮")

      measured[sw] = {
        bg_w = bg_rect.w,
        bg_h = bg_rect.h,
        title_font = factory.nodes.revive_countdown_caption.FontSize,
        button_font = button_label(factory.nodes.revive_shop_SNAKE_BODY_button).FontSize,
      }
    end
    assert.are.equal(1920, measured[1920].bg_w)
    assert.are.equal(720, measured[720].bg_w)
    assert.are.equal(2402, measured[2402].bg_w)
    assert.is_true(measured[720].title_font < measured[1920].title_font)
    assert.is_true(measured[720].button_font < measured[1920].button_font)
    assert.are.equal(measured[1920].title_font, measured[2402].title_font)
  end)

  it("Relayout 非法分辨率回退且跨画幅零新建节点，未 Init 时报错", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.RevivePanel.new(factory)
    assert.has_error(function()
      panel:Relayout(1920, 1080)
    end)
    panel:Init()
    local initial_count = factory.create_count
    panel:Relayout(1920, 1080)
    local bg = factory.nodes.revive_modal_bg
    local before = bg:world_rect()
    assert.is_false(panel:Relayout(0, 720))
    assert.is_false(panel:Relayout(1280, -1))
    assert.is_false(panel:Relayout(math.huge, 720))
    assert.are.same(before, bg:world_rect())
    panel:Relayout(720, 1280)
    panel:Relayout(2402, 1080)
    assert.are.equal(initial_count, factory.create_count)
    assert.are.equal(bg, factory.nodes.revive_modal_bg)
  end)

  it("经 ArenaView 投影与插值推进传递 shop.unavailable 并驱动商城按钮禁用与恢复", function()
    local arena_view = ArenaViewApi.ArenaView.new({ local_account_id = "acc-1" })
    local factory = FakeUiFactory.new()
    local panel = UiKit.RevivePanel.new(factory)
    panel:Init()

    local unavailable_shop = make_shop()
    unavailable_shop.SPEED.unavailable = true
    assert.is_true(arena_view:receive_message(Protocol.new_message(Protocol.MESSAGE_TYPES.SNAPSHOT, 1, {
      tick = 100,
      snakes = {},
      pickups = {},
      placed = {},
      projectiles = {},
      effects = {},
      local_player = {
        entity_id = 7,
        account_id = "acc-1",
        gold_beans = 50,
        paradise_coins = 0,
        lifetime_revive_count = 0,
        session_revive_count = 0,
        upgrades = { SNAKE_BODY = 0, SPEED = 0, SIZE = 0, MAGNET = 0, REVIVE_TIME_CARD = 0 },
        shop = unavailable_shop,
        revive = {
          death_x_m = 3,
          death_y_m = -4,
          remaining_ticks = 180,
          total_ticks = 240,
          available_modes = { Protocol.REVIVE_MODES.FREE },
        },
      },
    })))
    arena_view:advance(1 / Kernel.Config.TICK_RATE)
    panel:Update(arena_view:view())
    local speed_button = factory.nodes.revive_shop_SPEED_button
    assert_button_state(speed_button, false, Tokens.COLOR.BTN_BLUE, "下架加速按钮")
    assert.are.equal("不可用", button_label(speed_button).Text)
    assert.is_false(panel:begin_purchase(Protocol.UPGRADES.SPEED, "req-speed-off"))

    local restored_shop = make_shop()
    restored_shop.SPEED.unavailable = false
    assert.is_true(arena_view:receive_message(Protocol.new_message(Protocol.MESSAGE_TYPES.SNAPSHOT, 2, {
      tick = 103,
      snakes = {},
      pickups = {},
      placed = {},
      projectiles = {},
      effects = {},
      local_player = {
        entity_id = 7,
        account_id = "acc-1",
        gold_beans = 50,
        paradise_coins = 0,
        lifetime_revive_count = 0,
        session_revive_count = 0,
        upgrades = { SNAKE_BODY = 0, SPEED = 0, SIZE = 0, MAGNET = 0, REVIVE_TIME_CARD = 0 },
        shop = restored_shop,
        revive = {
          death_x_m = 3,
          death_y_m = -4,
          remaining_ticks = 177,
          total_ticks = 240,
          available_modes = { Protocol.REVIVE_MODES.FREE },
        },
      },
    })))
    arena_view:advance(1 / Kernel.Config.TICK_RATE)
    panel:Update(arena_view:view())
    assert_button_state(speed_button, true, Tokens.COLOR.BTN_BLUE, "恢复上架加速按钮")
    assert.are.equal("购买", button_label(speed_button).Text)
  end)
end)
