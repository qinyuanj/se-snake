local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local UiKit = require("client.arena_panels.api")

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
  local local_player = {
    entity_id = opts.entity_id or 7,
    account_id = opts.account_id or "acc-1",
    gold_beans = opts.gold_beans or 0,
    paradise_coins = opts.paradise_coins or 0,
    lifetime_revive_count = opts.lifetime_revive_count or 0,
    session_revive_count = opts.session_revive_count or 0,
    upgrades = opts.upgrades or {
      SNAKE_BODY = 0,
      SPEED = 0,
      SIZE = 0,
      MAGNET = 0,
      REVIVE_TIME_CARD = 0,
    },
    shop = opts.shop or make_shop(),
    revive = opts.revive,
  }
  return {
    latest_tick = opts.tick or 100,
    local_player = local_player,
  }
end

describe("client.arena_panels ReviveModel 复活与商城视图模型", function()
  it("阵亡等待时原样消费服务端倒计时、惩罚文案、余额与三种入口可用状态", function()
    assert.is_not_nil(UiKit.ReviveModel, "client.arena_panels.api 应公开 ReviveModel")
    local model = UiKit.ReviveModel.new()

    local view = model:update(make_snapshot({
      gold_beans = 12,
      paradise_coins = 80,
      revive = {
        remaining_ticks = 240,
        total_ticks = 240,
        available_modes = { Protocol.REVIVE_MODES.FREE, Protocol.REVIVE_MODES.KEEP_REVIVE },
      },
    }))

    assert.is_true(view.visible)
    assert.are.equal(240, view.remaining_ticks)
    assert.are.equal(240, view.total_ticks)
    assert.are.equal("8.0s", view.countdown_text)
    assert.are.equal(EXPECTED_PENALTY_TEXT, view.penalty_text)
    assert.are.equal(12, view.gold_beans)
    assert.are.equal("12", view.gold_beans_text)
    assert.are.equal(80, view.paradise_coins)
    assert.are.equal("80", view.paradise_coins_text)

    assert.are.equal(3, #view.modes)
    local free_mode = view.modes_by_id.free
    local coin_mode = view.modes_by_id.paradise_coin
    local keep_mode = view.modes_by_id.keep_revive
    assert.are.equal("免费复活", free_mode.label)
    assert.are.equal("免费", free_mode.price_text)
    assert.is_false(free_mode.available)
    assert.is_false(free_mode.enabled)
    assert.are.equal("等待中", free_mode.status_text)

    assert.are.equal("乐园币复活", coin_mode.label)
    assert.are.equal("100 乐园币", coin_mode.price_text)
    assert.is_false(coin_mode.available)
    assert.is_false(coin_mode.enabled)
    assert.are.equal("不可用", coin_mode.status_text)

    assert.are.equal("保级复活", keep_mode.label)
    assert.are.equal("5 金豆", keep_mode.price_text)
    assert.is_true(keep_mode.available)
    assert.is_true(keep_mode.enabled)
    assert.are.equal("可复活", keep_mode.status_text)

    assert.has_error(function()
      view.remaining_ticks = 0
    end)
    assert.has_error(function()
      free_mode.enabled = true
    end)

    view = model:update(make_snapshot({
      tick = 340,
      gold_beans = 0,
      paradise_coins = 100,
      revive = {
        remaining_ticks = 0,
        total_ticks = 240,
        available_modes = { Protocol.REVIVE_MODES.FREE, Protocol.REVIVE_MODES.PARADISE_COIN },
      },
    }))
    assert.are.equal("0.0s", view.countdown_text)
    assert.is_true(view.modes_by_id.free.enabled)
    assert.are.equal("可复活", view.modes_by_id.free.status_text)
    assert.is_true(view.modes_by_id.paradise_coin.enabled)
    assert.is_false(view.modes_by_id.keep_revive.enabled)

    view = model:update(make_snapshot({ tick = 341, revive = nil }))
    assert.is_false(view.visible)
  end)

  it("ReviveShop 展示五种永久强化售价、等级、限购与已满级置灰", function()
    local model = UiKit.ReviveModel.new()
    local view = model:update(make_snapshot({
      gold_beans = 50,
      shop = make_shop({
        SNAKE_BODY = { level = 20, max_level = 20, price_gold_beans = 5, at_max_level = true },
        SPEED = { level = 3, max_level = 30, price_gold_beans = 15, at_max_level = false },
        SIZE = { level = 30, max_level = 30, price_gold_beans = 10, at_max_level = true },
        MAGNET = { level = 1, max_level = 30, price_gold_beans = 20, at_max_level = false },
        REVIVE_TIME_CARD = { level = 2, max_level = 12, price_gold_beans = 5, at_max_level = false },
      }),
      revive = {
        remaining_ticks = 180,
        total_ticks = 240,
        available_modes = { Protocol.REVIVE_MODES.FREE },
      },
    }))

    assert.are.equal(5, #view.shop)
    assert.are.equal("SNAKE_BODY", view.shop[1].id)
    assert.are.equal("永久蛇身", view.shop[1].label)
    assert.are.equal("5 金豆", view.shop[1].price_text)
    assert.are.equal("20/20", view.shop[1].level_text)
    assert.is_true(view.shop[1].at_max_level)
    assert.is_true(view.shop[1].grayed)
    assert.is_false(view.shop[1].enabled)
    assert.are.equal("已满级", view.shop[1].status_text)

    assert.are.equal("SPEED", view.shop[2].id)
    assert.are.equal("15 金豆", view.shop[2].price_text)
    assert.are.equal("3/30", view.shop[2].level_text)
    assert.is_false(view.shop[2].grayed)
    assert.is_true(view.shop[2].enabled)
    assert.are.equal("购买", view.shop[2].status_text)

    assert.are.equal("SIZE", view.shop[3].id)
    assert.is_true(view.shop[3].at_max_level)
    assert.is_true(view.shop[3].grayed)
    assert.are.equal("已满级", view.shop[3].status_text)

    assert.are.equal("MAGNET", view.shop[4].id)
    assert.are.equal("20 金豆", view.shop[4].price_text)
    assert.are.equal("1/30", view.shop[4].level_text)

    assert.are.equal("REVIVE_TIME_CARD", view.shop[5].id)
    assert.are.equal("减时卡", view.shop[5].label)
    assert.are.equal("5 金豆", view.shop[5].price_text)
    assert.are.equal("2/12", view.shop[5].level_text)

    assert.is_false(model:begin_purchase(Protocol.UPGRADES.SNAKE_BODY, "req-max"))
  end)

  it("购买请求进入 pending 后仅接受匹配 request_id 回执，失败不虚假到账且减时卡成功立即刷新倒计时", function()
    local model = UiKit.ReviveModel.new()
    local view = model:update(make_snapshot({
      tick = 100,
      gold_beans = 20,
      paradise_coins = 100,
      revive = {
        remaining_ticks = 180,
        total_ticks = 240,
        available_modes = {
          Protocol.REVIVE_MODES.FREE,
          Protocol.REVIVE_MODES.PARADISE_COIN,
          Protocol.REVIVE_MODES.KEEP_REVIVE,
        },
      },
    }))

    assert.is_true(model:begin_purchase(Protocol.UPGRADES.SPEED, "buy-speed-1"))
    assert.is_true(view.shop_by_id.SPEED.pending)
    assert.is_false(view.shop_by_id.SPEED.enabled)
    assert.are.equal("待确认", view.shop_by_id.SPEED.status_text)
    assert.are.equal(0, view.shop_by_id.SPEED.level)
    assert.are.equal(20, view.gold_beans)

    assert.is_false(model:apply_purchase_result({
      request_id = "wrong-req",
      product = Protocol.UPGRADES.SPEED,
      ok = true,
      level = 9,
      max_level = 30,
      currency = Protocol.CURRENCIES.GOLD_BEANS,
      balance = 5,
    }))
    assert.is_true(view.shop_by_id.SPEED.pending)
    assert.are.equal(0, view.shop_by_id.SPEED.level)
    assert.are.equal(20, view.gold_beans)

    assert.is_true(model:apply_purchase_result({
      request_id = "buy-speed-1",
      product = Protocol.UPGRADES.SPEED,
      ok = false,
      reason = Protocol.REJECTION_REASONS.INSUFFICIENT_FUNDS,
      level = 0,
      max_level = 30,
      currency = Protocol.CURRENCIES.GOLD_BEANS,
      balance = 20,
    }))
    assert.is_false(view.shop_by_id.SPEED.pending)
    assert.is_true(view.shop_by_id.SPEED.enabled)
    assert.are.equal(0, view.shop_by_id.SPEED.level)
    assert.are.equal(20, view.gold_beans)
    assert.are.equal("购买失败: 余额不足", view.feedback_text)

    assert.is_true(model:begin_purchase(Protocol.UPGRADES.REVIVE_TIME_CARD, "buy-card-1"))
    assert.is_true(view.shop_by_id.REVIVE_TIME_CARD.pending)
    assert.are.equal(180, view.remaining_ticks)

    assert.is_true(model:apply_purchase_result({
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
    assert.is_false(view.shop_by_id.REVIVE_TIME_CARD.pending)
    assert.are.equal(1, view.shop_by_id.REVIVE_TIME_CARD.level)
    assert.are.equal("1/12", view.shop_by_id.REVIVE_TIME_CARD.level_text)
    assert.are.equal(15, view.gold_beans)
    assert.are.equal("15", view.gold_beans_text)
    assert.are.equal(0, view.remaining_ticks)
    assert.are.equal("0.0s", view.countdown_text)
    assert.is_true(view.modes_by_id.free.enabled)
    assert.are.equal("可复活", view.modes_by_id.free.status_text)

    model:update(make_snapshot({
      tick = 100,
      gold_beans = 20,
      revive = {
        remaining_ticks = 180,
        total_ticks = 240,
        available_modes = { Protocol.REVIVE_MODES.FREE },
      },
    }))
    assert.are.equal(15, view.gold_beans)
    assert.are.equal(1, view.shop_by_id.REVIVE_TIME_CARD.level)
    assert.are.equal(0, view.remaining_ticks)

    model:update(make_snapshot({
      tick = 101,
      gold_beans = 15,
      shop = make_shop({
        REVIVE_TIME_CARD = { level = 1, max_level = 12, price_gold_beans = 5, at_max_level = false },
      }),
      revive = {
        remaining_ticks = 0,
        total_ticks = 90,
        available_modes = { Protocol.REVIVE_MODES.FREE },
      },
    }))
    assert.are.equal(15, view.gold_beans)
    assert.are.equal(1, view.shop_by_id.REVIVE_TIME_CARD.level)
    assert.are.equal(0, view.remaining_ticks)
  end)

  it("复活请求进入 pending 后失败不虚假复活，匹配成功回执才关闭等待态", function()
    local model = UiKit.ReviveModel.new()
    local view = model:update(make_snapshot({
      tick = 200,
      gold_beans = 5,
      paradise_coins = 100,
      revive = {
        remaining_ticks = 90,
        total_ticks = 240,
        available_modes = {
          Protocol.REVIVE_MODES.FREE,
          Protocol.REVIVE_MODES.PARADISE_COIN,
          Protocol.REVIVE_MODES.KEEP_REVIVE,
        },
      },
    }))

    assert.is_true(model:begin_revive(Protocol.REVIVE_MODES.KEEP_REVIVE, "rev-1"))
    assert.is_true(view.modes_by_id.keep_revive.pending)
    assert.are.equal("待确认", view.modes_by_id.keep_revive.status_text)
    assert.is_false(view.modes_by_id.keep_revive.enabled)
    assert.is_false(view.modes_by_id.paradise_coin.enabled)
    assert.is_true(view.visible)

    assert.is_false(model:apply_revive_result({
      request_id = "rev-other",
      mode = Protocol.REVIVE_MODES.KEEP_REVIVE,
      ok = true,
    }))
    assert.is_true(view.visible)
    assert.is_true(view.modes_by_id.keep_revive.pending)

    assert.is_true(model:apply_revive_result({
      request_id = "rev-1",
      mode = Protocol.REVIVE_MODES.KEEP_REVIVE,
      ok = false,
      reason = Protocol.REJECTION_REASONS.INSUFFICIENT_FUNDS,
    }))
    assert.is_true(view.visible)
    assert.is_false(view.modes_by_id.keep_revive.pending)
    assert.is_true(view.modes_by_id.keep_revive.enabled)
    assert.are.equal("复活失败: 余额不足", view.feedback_text)

    assert.is_true(model:begin_revive(Protocol.REVIVE_MODES.PARADISE_COIN, "rev-2"))
    assert.is_true(model:apply_receipt({
      type = Protocol.MESSAGE_TYPES.REVIVE_RESULT,
      request_id = "rev-2",
      mode = Protocol.REVIVE_MODES.PARADISE_COIN,
      ok = true,
    }))
    assert.is_false(view.visible)
    assert.is_false(view.modes_by_id.paradise_coin.pending)
    assert.are.equal("复活成功", view.feedback_text)

    model:update(make_snapshot({
      tick = 200,
      revive = {
        remaining_ticks = 90,
        total_ticks = 240,
        available_modes = { Protocol.REVIVE_MODES.FREE },
      },
    }))
    assert.is_false(view.visible)

    model:update(make_snapshot({
      tick = 201,
      revive = {
        remaining_ticks = 240,
        total_ticks = 240,
        available_modes = { Protocol.REVIVE_MODES.FREE },
      },
    }))
    assert.is_true(view.visible)
  end)
end)
