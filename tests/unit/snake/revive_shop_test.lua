local Helpers = require("tests.support.arena_test_helpers")
local Core = require("tests.support.player_core")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local FakeRng = require("tests.support.fake_rng")

local Config = Kernel.Config
local Formulas = Kernel.Formulas
local SPAWN_TICK = 1
local SPAWN_PROTECTION_TICKS = Config.SPAWN.PROTECTION_S * Config.TICK_RATE

local function enter_message(seq, request_id)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, seq, {
    request_id = request_id,
  })
end

local function select_color_message(seq, request_id, color_index)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, seq, {
    request_id = request_id,
    color_index = color_index,
  })
end

local function choose_revive_message(seq, request_id, mode)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, seq, {
    request_id = request_id,
    mode = mode or Protocol.REVIVE_MODES.FREE,
  })
end

local function purchase_message(seq, request_id, product)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, seq, {
    request_id = request_id,
    product = product,
  })
end

local function wall_spawn_rng()
  return FakeRng.new({
    unit_values = { 0.5, 1.0, 0.5 },
    unit_default = 0.0,
    int_default = 1,
  })
end

local function spawn_at_wall(sim, account_id)
  assert.are.equal(true, sim:submit(account_id, enter_message(1, account_id .. ":enter"), SPAWN_TICK))
  assert.are.equal(true, sim:submit(
    account_id,
    select_color_message(2, account_id .. ":color", 5),
    SPAWN_TICK
  ))
  assert.are.equal(SPAWN_TICK, sim:step())
  sim:drain_events()
end

local function step_until_tick(sim, target_tick)
  while sim:snapshot().tick < target_tick do
    sim:step()
  end
end

local function step_many(sim, count)
  for _ = 1, count do
    sim:step()
  end
end

local function get_local_revive(sim, account_id)
  local player = sim:snapshot(account_id).local_player
  return player ~= nil and player.revive or nil
end

local function step_until_revive_ready(sim, account_id)
  local waiting = get_local_revive(sim, account_id)
  assert.is_not_nil(waiting)
  step_many(sim, waiting.remaining_ticks)
  local snapshot = sim:snapshot(account_id)
  assert.is_nil(snapshot.local_player.revive)
  return snapshot.tick
end

local function spawn_and_kill(sim, account_id)
  spawn_at_wall(sim, account_id)
  local dead_entity_id = sim:snapshot().snakes[1].entity_id
  local death_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS
  Helpers.kill_at(sim, account_id, death_tick)
  sim:drain_events()
  local waiting = get_local_revive(sim, account_id)
  assert.is_not_nil(waiting)
  return death_tick, dead_entity_id, waiting
end

describe("server.arena 公开门面：ReviveShop 永久强化与购买校验", function()
  it("阵亡等待期间购买永久蛇身会扣费升级，并在本次复活出生时生效", function()
    local sim = Core.Simulation.new({ rng = wall_spawn_rng() })
    assert.is_true(sim:set_account_context("acc-1", { gold_beans = 20 }))
    local death_tick, dead_entity_id = spawn_and_kill(sim, "acc-1")

    local purchase_tick = death_tick + 1
    assert.are.equal(true, sim:submit(
      "acc-1",
      purchase_message(3, "buy-body-1", Protocol.UPGRADES.SNAKE_BODY),
      purchase_tick
    ))
    assert.are.equal(purchase_tick, sim:step())

    local waiting_snapshot = sim:snapshot("acc-1")
    local player = waiting_snapshot.local_player
    assert.are.equal(20, player.gold_beans)
    assert.are.equal(1, player.upgrades.SNAKE_BODY)
    assert.are.equal(
      Config.REVIVE.WAIT_BASE_S * Config.TICK_RATE - 1,
      player.revive.remaining_ticks
    )

    local events = sim:drain_events()
    assert.are.equal(1, #events)
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.PURCHASE_RESULT,
      tick = purchase_tick,
      entity_id = dead_entity_id,
      account_id = "acc-1",
      request_id = "buy-body-1",
      product = Protocol.UPGRADES.SNAKE_BODY,
      ok = true,
      level = 1,
      max_level = Config.PERMANENT_UPGRADES.SNAKE_BODY.MAX_LEVELS,
    }, events[1])

    local wire, encode_err = Protocol.encode(Protocol.new_message(
      Protocol.MESSAGE_TYPES.EVENT,
      1,
      { events = events }
    ))
    assert.is_string(wire, tostring(encode_err))

    step_until_revive_ready(sim, "acc-1")

    local revived = sim:snapshot("acc-1").snakes[1]
    assert.are.equal(Config.SCORE.INITIAL + Config.PERMANENT_UPGRADES.SNAKE_BODY.SCORE_PER_LEVEL, revived.score)
    assert.are.equal(2, #revived.segments)
  end)

  it("达到限购后拒绝发放并暴露已满级状态，快照可通过协议往返", function()
    local max_body = Config.PERMANENT_UPGRADES.SNAKE_BODY.MAX_LEVELS
    local price = Config.PERMANENT_UPGRADES.SNAKE_BODY.PRICE_GOLD_BEANS
    local sim = Core.Simulation.new({ rng = wall_spawn_rng() })
    assert.is_true(sim:set_account_context("acc-1", {
      gold_beans = price * 3,
      permanent_levels = { SNAKE_BODY = max_body - 1 },
    }))
    local death_tick, dead_entity_id = spawn_and_kill(sim, "acc-1")

    local before = sim:snapshot("acc-1").local_player.shop
    assert.are.same({
      level = max_body - 1,
      max_level = max_body,
      price_gold_beans = price,
      at_max_level = false,
    }, before.SNAKE_BODY)
    assert.is_false(before.SPEED.at_max_level)

    local purchase_tick = death_tick + 1
    assert.are.equal(true, sim:submit(
      "acc-1",
      purchase_message(3, "buy-body-to-max", Protocol.UPGRADES.SNAKE_BODY),
      purchase_tick
    ))
    assert.are.equal(purchase_tick, sim:step())
    sim:drain_events()

    local maxed_snapshot = sim:snapshot("acc-1")
    local maxed_player = maxed_snapshot.local_player
    assert.are.equal(max_body, maxed_player.upgrades.SNAKE_BODY)
    assert.are.equal(price * 3, maxed_player.gold_beans)
    assert.are.same({
      level = max_body,
      max_level = max_body,
      price_gold_beans = price,
      at_max_level = true,
    }, maxed_player.shop.SNAKE_BODY)

    assert.are.equal(true, sim:submit(
      "acc-1",
      purchase_message(4, "buy-body-over-max", Protocol.UPGRADES.SNAKE_BODY),
      purchase_tick + 1
    ))
    assert.are.equal(purchase_tick + 1, sim:step())

    local rejected_snapshot = sim:snapshot("acc-1")
    assert.are.equal(max_body, rejected_snapshot.local_player.upgrades.SNAKE_BODY)
    assert.are.equal(price * 3, rejected_snapshot.local_player.gold_beans)
    assert.is_true(rejected_snapshot.local_player.shop.SNAKE_BODY.at_max_level)
    local events = sim:drain_events()
    assert.are.same({
      {
        event_type = Protocol.EVENT_TYPES.PURCHASE_RESULT,
        tick = purchase_tick + 1,
        entity_id = dead_entity_id,
        account_id = "acc-1",
        request_id = "buy-body-over-max",
        product = Protocol.UPGRADES.SNAKE_BODY,
        ok = false,
        reason = Protocol.REJECTION_REASONS.MAX_LEVEL,
        level = max_body,
        max_level = max_body,
      },
    }, events)

    local wire, encode_err = Protocol.encode(Protocol.new_message(
      Protocol.MESSAGE_TYPES.SNAPSHOT,
      1,
      rejected_snapshot
    ))
    assert.is_string(wire, tostring(encode_err))
    local decoded = assert(Protocol.decode(wire))
    assert.are.same(rejected_snapshot.local_player.shop, decoded.local_player.shop)
  end)

  it("购买减时卡立即重算总时长并把当前剩余倒计时减少 5 秒，后续复活沿用新公式", function()
    local card_price = Config.PERMANENT_UPGRADES.REVIVE_TIME_CARD.PRICE_GOLD_BEANS
    local reduction_ticks = Config.PERMANENT_UPGRADES.REVIVE_TIME_CARD.WAIT_REDUCTION_S_PER_LEVEL
      * Config.TICK_RATE
    local sim = Core.Simulation.new({ rng = wall_spawn_rng() })
    assert.is_true(sim:set_account_context("acc-1", { gold_beans = card_price * 3 }))
    local death_tick, dead_entity_id, initial_waiting = spawn_and_kill(sim, "acc-1")
    assert.are.equal(Config.REVIVE.WAIT_BASE_S * Config.TICK_RATE, initial_waiting.total_ticks)

    step_many(sim, 60)
    local purchase_tick = death_tick + 61
    local remaining_before_purchase = initial_waiting.remaining_ticks - 61
    assert.are.equal(true, sim:submit(
      "acc-1",
      purchase_message(3, "buy-time-card-1", Protocol.UPGRADES.REVIVE_TIME_CARD),
      purchase_tick
    ))
    assert.are.equal(purchase_tick, sim:step())

    local expected_total_ticks = (Config.REVIVE.WAIT_BASE_S
      - Config.PERMANENT_UPGRADES.REVIVE_TIME_CARD.WAIT_REDUCTION_S_PER_LEVEL) * Config.TICK_RATE
    local snapshot = sim:snapshot("acc-1")
    local player = snapshot.local_player
    assert.are.equal(card_price * 3, player.gold_beans)
    assert.are.equal(1, player.upgrades.REVIVE_TIME_CARD)
    assert.are.equal(expected_total_ticks, player.revive.total_ticks)
    assert.are.equal(remaining_before_purchase - reduction_ticks, player.revive.remaining_ticks)
    assert.are.same({
      {
        event_type = Protocol.EVENT_TYPES.PURCHASE_RESULT,
        tick = purchase_tick,
        entity_id = dead_entity_id,
        account_id = "acc-1",
        request_id = "buy-time-card-1",
        product = Protocol.UPGRADES.REVIVE_TIME_CARD,
        ok = true,
        level = 1,
        max_level = Config.PERMANENT_UPGRADES.REVIVE_TIME_CARD.MAX_LEVELS,
      },
    }, sim:drain_events())

    local revive_tick = step_until_revive_ready(sim, "acc-1")
    sim:drain_events()

    local next_death_tick = revive_tick + SPAWN_PROTECTION_TICKS
    Helpers.kill_at(sim, "acc-1", next_death_tick)
    local next_waiting = get_local_revive(sim, "acc-1")
    assert.is_not_nil(next_waiting)
    assert.are.equal(
      Config.REVIVE.WAIT_BASE_S * Config.TICK_RATE
        + Config.REVIVE.WAIT_PER_SESSION_REVIVE_S * Config.TICK_RATE
        - Config.REVIVE.WAIT_REDUCTION_PER_CARD_S * Config.TICK_RATE,
      next_waiting.total_ticks
    )
  end)

  it("减时卡把当前剩余倒计时压到 0 后同拍自动免费复活", function()
    local card_price = Config.PERMANENT_UPGRADES.REVIVE_TIME_CARD.PRICE_GOLD_BEANS
    local sim = Core.Simulation.new({ rng = wall_spawn_rng() })
    assert.is_true(sim:set_account_context("acc-1", { gold_beans = card_price }))
    local death_tick, _, initial_waiting = spawn_and_kill(sim, "acc-1")

    local remaining_before_buy = 30
    step_many(sim, initial_waiting.remaining_ticks - remaining_before_buy)
    local purchase_tick = death_tick + initial_waiting.remaining_ticks - remaining_before_buy + 1
    assert.are.equal(true, sim:submit(
      "acc-1",
      purchase_message(3, "buy-time-card-floor", Protocol.UPGRADES.REVIVE_TIME_CARD),
      purchase_tick
    ))
    assert.are.equal(purchase_tick, sim:step())

    local snapshot = sim:snapshot("acc-1")
    assert.is_nil(snapshot.local_player.revive)
    assert.are.equal(1, #snapshot.snakes)
    assert.are.equal(1, snapshot.local_player.session_revive_count)
    local events = sim:drain_events()
    assert.are.equal(3, #events)
    assert.are.equal(Protocol.EVENT_TYPES.PURCHASE_RESULT, events[1].event_type)
    assert.are.equal(Protocol.EVENT_TYPES.REVIVE, events[2].event_type)
    assert.are.equal(Protocol.REVIVE_MODES.FREE, events[2].mode)
    assert.are.equal(Protocol.EVENT_TYPES.LEADERBOARD_DELTA, events[3].event_type)
  end)

  it("减时卡按总时长的实际减少量刷新剩余倒计时并遵守 1 秒保底总时长", function()
    local card_price = Config.PERMANENT_UPGRADES.REVIVE_TIME_CARD.PRICE_GOLD_BEANS
    local sim = Core.Simulation.new({ rng = wall_spawn_rng() })
    assert.is_true(sim:set_account_context("acc-1", { gold_beans = card_price * 2 }))
    local death_tick = spawn_and_kill(sim, "acc-1")

    assert.is_true(sim:submit("acc-1", purchase_message(3, "card-partial-1", Protocol.UPGRADES.REVIVE_TIME_CARD), death_tick + 1))
    assert.are.equal(death_tick + 1, sim:step())
    local after_first = sim:snapshot("acc-1").local_player.revive
    assert.are.equal(Formulas.reviveWaitTicks(0, 1), after_first.total_ticks)

    local remaining_before_second = after_first.remaining_ticks - 1
    assert.is_true(sim:submit("acc-1", purchase_message(4, "card-partial-2", Protocol.UPGRADES.REVIVE_TIME_CARD), death_tick + 2))
    assert.are.equal(death_tick + 2, sim:step())

    local expected_total = Formulas.reviveWaitTicks(0, 2)
    local total_reduction = after_first.total_ticks - expected_total
    local full_card_reduction = Config.PERMANENT_UPGRADES.REVIVE_TIME_CARD.WAIT_REDUCTION_S_PER_LEVEL * Config.TICK_RATE
    assert.is_true(total_reduction < full_card_reduction, "第二张卡受 1 秒保底限制，实际减免必须小于 5 秒")
    local expected_remaining = math.max(0, remaining_before_second - total_reduction)
    local player = sim:snapshot("acc-1").local_player
    assert.are.equal(2, player.upgrades.REVIVE_TIME_CARD)
    assert.are.equal(expected_total, player.revive.total_ticks)
    assert.are.equal(expected_remaining, player.revive.remaining_ticks)
    assert.is_true(expected_remaining > 0, "第二张卡只减少 2 秒总时长，本例剩余倒计时不得被误压到 0")

    local purchase_tick = death_tick + 2
    local ready_tick = purchase_tick + expected_remaining
    assert.is_true(sim:submit("acc-1", choose_revive_message(5, "free-too-early", Protocol.REVIVE_MODES.FREE), ready_tick - 1))
    step_many(sim, expected_remaining - 1)
    assert.are.equal(1, sim:snapshot("acc-1").local_player.revive.remaining_ticks)
    assert.are.equal(0, #sim:snapshot("acc-1").snakes, "剩余倒计时归零前不得免费复活")
    sim:drain_command_results()

    assert.are.equal(ready_tick, sim:step())
    assert.are.equal(1, #sim:snapshot("acc-1").snakes)
    assert.is_nil(sim:snapshot("acc-1").local_player.revive)
  end)

  it("减时卡在 60 秒封顶区间不减少当前剩余倒计时", function()
    local card_price = Config.PERMANENT_UPGRADES.REVIVE_TIME_CARD.PRICE_GOLD_BEANS
    local revive_price = Config.REVIVE.PARADISE_COIN_REVIVE_PRICE
    local sim = Core.Simulation.new({ rng = wall_spawn_rng(), npc_enabled = false })
    assert.is_true(sim:set_account_context("acc-cap", {
      gold_beans = card_price * 2,
      paradise_coins = revive_price * 30,
    }))
    spawn_at_wall(sim, "acc-cap")
    local expected_death_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS
    for revive_index = 1, 30 do
      Helpers.kill_at(sim, "acc-cap", expected_death_tick)
      assert.is_not_nil(sim:snapshot("acc-cap").local_player.revive)
      sim:drain_events()
      local revive_tick = expected_death_tick + 1
      assert.is_true(sim:submit("acc-cap", choose_revive_message(
        revive_index * 10,
        "cap-revive-" .. revive_index,
        Protocol.REVIVE_MODES.PARADISE_COIN
      ), revive_tick))
      assert.are.equal(revive_tick, sim:step())
      sim:drain_events()
      expected_death_tick = revive_tick + SPAWN_PROTECTION_TICKS
    end

    local death_tick = expected_death_tick
    Helpers.kill_at(sim, "acc-cap", death_tick)
    local waiting_before = sim:snapshot("acc-cap").local_player.revive
    assert.are.equal(1800, waiting_before.total_ticks)
    assert.are.equal(1800, waiting_before.remaining_ticks)
    sim:drain_events()

    local purchase_tick = death_tick + 1
    assert.is_true(sim:submit("acc-cap", purchase_message(999, "cap-card-1", Protocol.UPGRADES.REVIVE_TIME_CARD), purchase_tick))
    assert.are.equal(purchase_tick, sim:step())
    local after_card = sim:snapshot("acc-cap").local_player.revive
    assert.are.equal(Formulas.reviveWaitTicks(30, 1), after_card.total_ticks)
    assert.are.equal(waiting_before.remaining_ticks - 1, after_card.remaining_ticks,
      "封顶区间总等待未缩短时，购买减时卡只能随时间自然流逝，不得额外扣减剩余拍数")
  end)

  it("保级复活保留阵亡前局内成长并让等待期间新购的永久蛇身生效", function()
    local body_price = Config.PERMANENT_UPGRADES.SNAKE_BODY.PRICE_GOLD_BEANS
    local speed_price = Config.PERMANENT_UPGRADES.SPEED.PRICE_GOLD_BEANS
    local keep_price = Config.REVIVE.KEEP_REVIVE_PRICE_GOLD_BEANS
    local body_levels = 5
    local speed_levels = 2
    local initial_gold = body_price * body_levels + speed_price * speed_levels + keep_price
    local sim = Core.Simulation.new({ rng = wall_spawn_rng() })
    assert.is_true(sim:set_account_context("acc-keep-body", { gold_beans = initial_gold }))
    local death_tick = spawn_and_kill(sim, "acc-keep-body")

    local products = {
      Protocol.UPGRADES.SNAKE_BODY, Protocol.UPGRADES.SNAKE_BODY,
      Protocol.UPGRADES.SPEED,
      Protocol.UPGRADES.SNAKE_BODY, Protocol.UPGRADES.SNAKE_BODY,
      Protocol.UPGRADES.SPEED, Protocol.UPGRADES.SNAKE_BODY,
    }
    local tick = death_tick
    for index, product in ipairs(products) do
      local gap = (index <= 2) and 1 or 15
      for _ = 1, gap - 1 do tick = sim:step() end
      tick = tick + 1
      assert.is_true(sim:submit("acc-keep-body", purchase_message(10 + index, "keep-buy-" .. index, product), tick))
      assert.are.equal(tick, sim:step())
      sim:drain_events()
    end

    local revive_tick = tick + 1
    assert.is_true(sim:submit("acc-keep-body", choose_revive_message(
      99,
      "keep-with-new-body",
      Protocol.REVIVE_MODES.KEEP_REVIVE
    ), revive_tick))
    assert.are.equal(revive_tick, sim:step())
    sim:drain_events()

    local snapshot = sim:snapshot("acc-keep-body")
    local revived = snapshot.snakes[1]
    assert.is_not_nil(revived)
    assert.are.equal(body_levels, snapshot.local_player.upgrades.SNAKE_BODY)
    assert.are.equal(speed_levels, snapshot.local_player.upgrades.SPEED)
    assert.are.equal(Formulas.initialScore(body_levels), revived.score,
      "阵亡时积分为基础 10 分，新购 5 级永久蛇身须在本次保级复活补齐 5 节基础分")
    assert.are.equal(Formulas.segmentsFromScore(Formulas.initialScore(body_levels)), #revived.segments)
    assert.are.equal(speed_levels, revived.attributes.speed_tier)
    assert.are.equal(initial_gold, snapshot.local_player.gold_beans)
  end)

  it("存活中购买请求被拒绝，等待态购买不受历史余额影响", function()
    local body_price = Config.PERMANENT_UPGRADES.SNAKE_BODY.PRICE_GOLD_BEANS
    local max_body = Config.PERMANENT_UPGRADES.SNAKE_BODY.MAX_LEVELS
    local alive_sim = Core.Simulation.new({ rng = wall_spawn_rng() })
    assert.is_true(alive_sim:set_account_context("acc-1", { gold_beans = 100 }))
    spawn_at_wall(alive_sim, "acc-1")
    local alive_entity_id = alive_sim:snapshot().snakes[1].entity_id
    assert.are.equal(true, alive_sim:submit(
      "acc-1",
      purchase_message(3, "buy-while-alive", Protocol.UPGRADES.SNAKE_BODY),
      2
    ))
    assert.are.equal(2, alive_sim:step())
    local alive_player = alive_sim:snapshot("acc-1").local_player
    assert.are.equal(100, alive_player.gold_beans)
    assert.are.equal(0, alive_player.upgrades.SNAKE_BODY)
    assert.are.same({
      {
        event_type = Protocol.EVENT_TYPES.PURCHASE_RESULT,
        tick = 2,
        entity_id = alive_entity_id,
        account_id = "acc-1",
        request_id = "buy-while-alive",
        product = Protocol.UPGRADES.SNAKE_BODY,
        ok = false,
        reason = Protocol.REJECTION_REASONS.INVALID_STATE,
        level = 0,
        max_level = max_body,
      },
    }, alive_sim:drain_events())

    local poor_sim = Core.Simulation.new({ rng = wall_spawn_rng() })
    assert.is_true(poor_sim:set_account_context("acc-1", { gold_beans = body_price - 1 }))
    local death_tick, dead_entity_id, initial_waiting = spawn_and_kill(poor_sim, "acc-1")
    local purchase_tick = death_tick + 1
    assert.are.equal(true, poor_sim:submit(
      "acc-1",
      purchase_message(3, "buy-insufficient", Protocol.UPGRADES.SNAKE_BODY),
      purchase_tick
    ))
    assert.are.equal(purchase_tick, poor_sim:step())
    local poor_snapshot = poor_sim:snapshot("acc-1")
    assert.are.equal(body_price - 1, poor_snapshot.local_player.gold_beans)
    assert.are.equal(1, poor_snapshot.local_player.upgrades.SNAKE_BODY)
    assert.are.equal(
      initial_waiting.remaining_ticks - 1,
      poor_snapshot.local_player.revive.remaining_ticks
    )
    assert.are.same({
      {
        event_type = Protocol.EVENT_TYPES.PURCHASE_RESULT,
        tick = purchase_tick,
        entity_id = dead_entity_id,
        account_id = "acc-1",
        request_id = "buy-insufficient",
        product = Protocol.UPGRADES.SNAKE_BODY,
        ok = true,
        level = 1,
        max_level = max_body,
      },
    }, poor_sim:drain_events())
  end)

  it("相同 request_id 重复提交只生效一次，不重复扣费或发放", function()
    local body_price = Config.PERMANENT_UPGRADES.SNAKE_BODY.PRICE_GOLD_BEANS
    local sim = Core.Simulation.new({ rng = wall_spawn_rng() })
    assert.is_true(sim:set_account_context("acc-1", { gold_beans = body_price * 4 }))
    local death_tick, dead_entity_id = spawn_and_kill(sim, "acc-1")
    local purchase_tick = death_tick + 1
    assert.are.equal(true, sim:submit(
      "acc-1",
      purchase_message(3, "buy-duplicate", Protocol.UPGRADES.SNAKE_BODY),
      purchase_tick
    ))
    assert.are.equal(true, sim:submit(
      "acc-1",
      purchase_message(4, "buy-duplicate", Protocol.UPGRADES.SNAKE_BODY),
      purchase_tick
    ))
    assert.are.equal(purchase_tick, sim:step())

    local snapshot = sim:snapshot("acc-1")
    assert.are.equal(body_price * 4, snapshot.local_player.gold_beans)
    assert.are.equal(1, snapshot.local_player.upgrades.SNAKE_BODY)
    assert.are.equal(
      Config.REVIVE.WAIT_BASE_S * Config.TICK_RATE - 1,
      snapshot.local_player.revive.remaining_ticks
    )
    assert.are.same({
      {
        event_type = Protocol.EVENT_TYPES.PURCHASE_RESULT,
        tick = purchase_tick,
        entity_id = dead_entity_id,
        account_id = "acc-1",
        request_id = "buy-duplicate",
        product = Protocol.UPGRADES.SNAKE_BODY,
        ok = true,
        level = 1,
        max_level = Config.PERMANENT_UPGRADES.SNAKE_BODY.MAX_LEVELS,
      },
    }, sim:drain_events())

    local replay_tick = purchase_tick + 1
    assert.are.equal(true, sim:submit(
      "acc-1",
      purchase_message(5, "buy-duplicate", Protocol.UPGRADES.SNAKE_BODY),
      replay_tick
    ))
    assert.are.equal(true, sim:submit(
      "acc-1",
      purchase_message(6, "buy-duplicate", Protocol.UPGRADES.SPEED),
      replay_tick
    ))
    assert.are.equal(replay_tick, sim:step())
    local replayed = sim:snapshot("acc-1")
    assert.are.equal(body_price * 4, replayed.local_player.gold_beans)
    assert.are.equal(1, replayed.local_player.upgrades.SNAKE_BODY)
    assert.are.equal(0, replayed.local_player.upgrades.SPEED)
    assert.are.same({}, sim:drain_events())
  end)

  it("五种永久强化按规格售价扣费，并从 Config 读取等级与限购", function()
    local expected_products = {
      { product = Protocol.UPGRADES.SNAKE_BODY, price = 5, max_level = 99 },
      { product = Protocol.UPGRADES.SPEED, price = 15, max_level = 30 },
      { product = Protocol.UPGRADES.SIZE, price = 10, max_level = 30 },
      { product = Protocol.UPGRADES.MAGNET, price = 20, max_level = 30 },
      { product = Protocol.UPGRADES.REVIVE_TIME_CARD, price = 5, max_level = 12 },
    }
    for _, expected in ipairs(expected_products) do
      local product_config = Config.PERMANENT_UPGRADES[expected.product]
      assert.are.equal(expected.price, product_config.PRICE_GOLD_BEANS)
      assert.are.equal(expected.max_level, product_config.MAX_LEVELS)

      local sim = Core.Simulation.new({ rng = wall_spawn_rng() })
      assert.is_true(sim:set_account_context("acc-1", { gold_beans = expected.price }))
      local death_tick, dead_entity_id = spawn_and_kill(sim, "acc-1")
      local purchase_tick = death_tick + 1
      assert.are.equal(true, sim:submit(
        "acc-1",
        purchase_message(3, "buy-" .. expected.product, expected.product),
        purchase_tick
      ))
      assert.are.equal(purchase_tick, sim:step())

      local player = sim:snapshot("acc-1").local_player
      assert.are.equal(expected.price, player.gold_beans)
      assert.are.equal(1, player.upgrades[expected.product])
      assert.are.equal(expected.price, player.shop[expected.product].price_gold_beans)
      assert.are.equal(expected.max_level, player.shop[expected.product].max_level)
      assert.are.same({
        {
          event_type = Protocol.EVENT_TYPES.PURCHASE_RESULT,
          tick = purchase_tick,
          entity_id = dead_entity_id,
          account_id = "acc-1",
          request_id = "buy-" .. expected.product,
          product = expected.product,
          ok = true,
          level = 1,
          max_level = expected.max_level,
        },
      }, sim:drain_events())
    end
  end)

  it("永久蛇身 99 级出生 1000 分 100 节，永久加速变大吸力达共享 30 档上限", function()
    local body_sim = Core.Simulation.new({ rng = wall_spawn_rng() })
    assert.is_true(body_sim:set_account_context("acc-1", {
      gold_beans = Config.PERMANENT_UPGRADES.SNAKE_BODY.PRICE_GOLD_BEANS,
      permanent_levels = { SNAKE_BODY = 98 },
    }))
    local body_death_tick = spawn_and_kill(body_sim, "acc-1")
    local body_purchase_tick = body_death_tick + 1
    assert.are.equal(true, body_sim:submit(
      "acc-1",
      purchase_message(3, "buy-body-99", Protocol.UPGRADES.SNAKE_BODY),
      body_purchase_tick
    ))
    assert.are.equal(body_purchase_tick, body_sim:step())
    assert.are.equal(99, body_sim:snapshot("acc-1").local_player.upgrades.SNAKE_BODY)
    body_sim:drain_events()

    step_until_revive_ready(body_sim, "acc-1")
    local max_body_snake = body_sim:snapshot("acc-1").snakes[1]
    assert.are.equal(1000, max_body_snake.score)
    assert.are.equal(100, #max_body_snake.segments)

    local attr_sim = Core.Simulation.new({ rng = wall_spawn_rng() })
    assert.is_true(attr_sim:set_account_context("acc-1", {
      gold_beans = 50,
      permanent_levels = { SPEED = 29, SIZE = 29, MAGNET = 29 },
    }))
    local attr_death_tick = spawn_and_kill(attr_sim, "acc-1")
    assert.is_true(attr_sim:submit(
      "acc-1",
      purchase_message(3, "buy-speed-30", Protocol.UPGRADES.SPEED),
      attr_death_tick + 1
    ))
    assert.are.equal(attr_death_tick + 1, attr_sim:step())
    assert.is_true(attr_sim:submit(
      "acc-1",
      purchase_message(4, "buy-size-30", Protocol.UPGRADES.SIZE),
      attr_death_tick + 2
    ))
    assert.are.equal(attr_death_tick + 2, attr_sim:step())
    attr_sim:drain_events()
    local magnet_tick = attr_death_tick + 17
    step_until_tick(attr_sim, magnet_tick - 1)
    assert.is_true(attr_sim:submit(
      "acc-1",
      purchase_message(5, "buy-magnet-30", Protocol.UPGRADES.MAGNET),
      magnet_tick
    ))
    assert.are.equal(magnet_tick, attr_sim:step())
    local capped_player = attr_sim:snapshot("acc-1").local_player
    assert.are.equal(30, capped_player.upgrades.SPEED)
    assert.are.equal(30, capped_player.upgrades.SIZE)
    assert.are.equal(30, capped_player.upgrades.MAGNET)
    assert.is_true(capped_player.shop.SPEED.at_max_level)
    assert.is_true(capped_player.shop.SIZE.at_max_level)
    assert.is_true(capped_player.shop.MAGNET.at_max_level)
    attr_sim:drain_events()

    step_until_revive_ready(attr_sim, "acc-1")
    local capped_snake = attr_sim:snapshot("acc-1").snakes[1]
    assert.are.same({ speed_tier = 30, size_tier = 30, magnet_tier = 30 }, capped_snake.attributes)
  end)

  it("减时卡达到 12 张后拒绝超限购买，总时长保持保底 1 秒", function()
    local card_price = Config.PERMANENT_UPGRADES.REVIVE_TIME_CARD.PRICE_GOLD_BEANS
    local sim = Core.Simulation.new({ rng = wall_spawn_rng() })
    assert.is_true(sim:set_account_context("acc-1", {
      gold_beans = card_price * 2,
      permanent_levels = { REVIVE_TIME_CARD = 11 },
    }))
    local death_tick, dead_entity_id, waiting = spawn_and_kill(sim, "acc-1")
    assert.are.equal(Config.REVIVE.WAIT_MIN_S * Config.TICK_RATE, waiting.total_ticks)

    local purchase_tick = death_tick + 1
    assert.are.equal(true, sim:submit(
      "acc-1",
      purchase_message(3, "buy-card-12", Protocol.UPGRADES.REVIVE_TIME_CARD),
      purchase_tick
    ))
    assert.are.equal(purchase_tick, sim:step())
    local maxed = sim:snapshot("acc-1")
    assert.are.equal(12, maxed.local_player.upgrades.REVIVE_TIME_CARD)
    assert.is_true(maxed.local_player.shop.REVIVE_TIME_CARD.at_max_level)
    assert.are.equal(card_price * 2, maxed.local_player.gold_beans)
    assert.are.equal(Config.REVIVE.WAIT_MIN_S * Config.TICK_RATE, maxed.local_player.revive.total_ticks)
    assert.are.equal(Config.REVIVE.WAIT_MIN_S * Config.TICK_RATE - 1, maxed.local_player.revive.remaining_ticks)
    sim:drain_events()

    local over_tick = purchase_tick + 1
    assert.are.equal(true, sim:submit(
      "acc-1",
      purchase_message(4, "buy-card-13", Protocol.UPGRADES.REVIVE_TIME_CARD),
      over_tick
    ))
    assert.are.equal(over_tick, sim:step())
    local rejected = sim:snapshot("acc-1")
    assert.are.equal(12, rejected.local_player.upgrades.REVIVE_TIME_CARD)
    assert.are.equal(card_price * 2, rejected.local_player.gold_beans)
    assert.are.same({
      {
        event_type = Protocol.EVENT_TYPES.PURCHASE_RESULT,
        tick = over_tick,
        entity_id = dead_entity_id,
        account_id = "acc-1",
        request_id = "buy-card-13",
        product = Protocol.UPGRADES.REVIVE_TIME_CARD,
        ok = false,
        reason = Protocol.REJECTION_REASONS.MAX_LEVEL,
        level = 12,
        max_level = 12,
      },
    }, sim:drain_events())
  end)

  it("提供只读购买预检与宿主确认后的应用入口，结果字段可直接构造回执", function()
    local body_price = Config.PERMANENT_UPGRADES.SNAKE_BODY.PRICE_GOLD_BEANS
    local sim = Core.Simulation.new({ rng = wall_spawn_rng() })
    assert.is_true(sim:set_account_context("acc-1", { gold_beans = body_price * 2 }))
    spawn_at_wall(sim, "acc-1")
    local dead_entity_id = sim:snapshot().snakes[1].entity_id

    local alive_quote = sim:validate_purchase("acc-1", Protocol.UPGRADES.SNAKE_BODY)
    assert.is_false(alive_quote.ok)
    assert.are.equal(Protocol.REJECTION_REASONS.INVALID_STATE, alive_quote.reason)
    assert.are.equal(0, alive_quote.balance)
    assert.are.equal(body_price * 2, sim:snapshot("acc-1").local_player.gold_beans)
    assert.are.equal(SPAWN_TICK, sim:snapshot().tick)

    local death_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS
    Helpers.kill_at(sim, "acc-1", death_tick)
    sim:drain_events()
    local quote = sim:validate_purchase("acc-1", Protocol.UPGRADES.SNAKE_BODY)
    assert.is_true(quote.ok)
    assert.are.equal(Protocol.UPGRADES.SNAKE_BODY, quote.product)
    assert.are.equal(dead_entity_id, quote.entity_id)
    assert.are.equal(0, quote.level)
    assert.are.equal(Config.PERMANENT_UPGRADES.SNAKE_BODY.MAX_LEVELS, quote.max_level)
    assert.are.equal(body_price, quote.price_gold_beans)
    assert.are.equal(body_price, quote.cost)
    assert.are.equal(Protocol.CURRENCIES.GOLD_BEANS, quote.currency)
    assert.are.equal(0, quote.balance)
    assert.are.equal(Config.REVIVE.WAIT_BASE_S * Config.TICK_RATE, quote.revive_remaining_ticks)
    assert.are.equal(0, sim:snapshot("acc-1").local_player.upgrades.SNAKE_BODY)
    assert.are.equal(body_price * 2, sim:snapshot("acc-1").local_player.gold_beans)

    local result = sim:apply_purchase("acc-1", Protocol.UPGRADES.SNAKE_BODY, "host-confirmed-1")
    assert.is_true(result.ok)
    assert.are.equal("host-confirmed-1", result.request_id)
    assert.are.equal(dead_entity_id, result.entity_id)
    assert.are.equal("acc-1", result.account_id)
    assert.are.equal(Protocol.UPGRADES.SNAKE_BODY, result.product)
    assert.are.equal(1, result.level)
    assert.are.equal(Config.PERMANENT_UPGRADES.SNAKE_BODY.MAX_LEVELS, result.max_level)
    assert.are.equal(body_price, result.cost)
    assert.are.equal(Protocol.CURRENCIES.GOLD_BEANS, result.currency)
    assert.are.equal(0, result.balance)
    assert.are.equal(death_tick, sim:snapshot().tick)

    local snapshot = sim:snapshot("acc-1")
    assert.are.equal(body_price * 2, snapshot.local_player.gold_beans)
    assert.are.equal(1, snapshot.local_player.upgrades.SNAKE_BODY)
    assert.are.same({
      {
        event_type = Protocol.EVENT_TYPES.PURCHASE_RESULT,
        tick = death_tick,
        entity_id = dead_entity_id,
        account_id = "acc-1",
        request_id = "host-confirmed-1",
        product = Protocol.UPGRADES.SNAKE_BODY,
        ok = true,
        level = 1,
        max_level = Config.PERMANENT_UPGRADES.SNAKE_BODY.MAX_LEVELS,
      },
    }, sim:drain_events())

    local receipt, encode_err = Protocol.encode(Protocol.new_message(
      Protocol.MESSAGE_TYPES.PURCHASE_RESULT,
      1,
      {
        request_id = result.request_id,
        entity_id = result.entity_id,
        account_id = result.account_id,
        product = result.product,
        ok = result.ok,
        reason = result.reason,
        level = result.level,
        max_level = result.max_level,
        cost = result.cost,
        currency = result.currency,
        balance = result.balance,
        revive_remaining_ticks = result.revive_remaining_ticks,
      }
    ))
    assert.is_string(receipt, tostring(encode_err))
  end)

  it("内核账号上下文校验严格拒绝未知永久等级键，未知商品预检返回 NOT_FOUND", function()
    local sim = Core.Simulation.new({ rng = wall_spawn_rng() })
    assert.is_true(sim:set_account_context("acc-strict", {
      gold_beans = 30,
      permanent_levels = { SPEED = 2 },
    }))

    local rejected_cases = {
      { UNKNOWN_UPGRADE = 1 },
      { SPEED = 3, LEGACY_UNKNOWN = 0 },
      { SNAKE_BODY = 100 },
      { REVIVE_TIME_CARD = 13 },
    }
    for _, levels in ipairs(rejected_cases) do
      local ok, err = sim:set_account_context("acc-strict", { permanent_levels = levels })
      assert.is_false(ok)
      assert.is_string(err)
    end

    spawn_and_kill(sim, "acc-strict")
    local lp = sim:snapshot("acc-strict").local_player
    assert.are.same({
      SNAKE_BODY = 0,
      SPEED = 2,
      SIZE = 0,
      MAGNET = 0,
      REVIVE_TIME_CARD = 0,
    }, lp.upgrades)

    local unknown_products = { "UNKNOWN_UPGRADE", "", 123, false }
    for _, product in ipairs(unknown_products) do
      local quote = sim:validate_purchase("acc-strict", product)
      assert.is_false(quote.ok)
      assert.are.equal(Protocol.REJECTION_REASONS.NOT_FOUND, quote.reason)
      assert.are.equal(0, quote.cost)
    end
    local nil_quote = sim:validate_purchase("acc-strict", nil)
    assert.is_false(nil_quote.ok)
    assert.are.equal(Protocol.REJECTION_REASONS.NOT_FOUND, nil_quote.reason)
  end)

  it("v3 流式快照保持 5 项 ReviveShop 固定输出顺序并与只读快照投影一致", function()
    local sim = Core.Simulation.new({ rng = wall_spawn_rng() })
    assert.is_true(sim:set_account_context("acc-order", {
      gold_beans = 60,
      permanent_levels = {
        SNAKE_BODY = 4,
        SPEED = 30,
        SIZE = 7,
        MAGNET = 1,
        REVIVE_TIME_CARD = 12,
      },
    }))
    spawn_and_kill(sim, "acc-order")

    local snap = sim:snapshot("acc-order")
    local encoder = Protocol.SnapshotEncoder.new()
    local wire = sim:write_snapshot_wire(1, "acc-order", encoder)
    assert.is_string(wire)

    local upgrades_segment = assert(wire:match('"upgrades":%b{}'))
    local shop_segment = assert(wire:match('"shop":%b{}'))
    local expected_order = { "SNAKE_BODY", "SPEED", "SIZE", "MAGNET", "REVIVE_TIME_CARD" }
    local prev_upgrade_pos = 0
    local prev_shop_pos = 0
    for _, key in ipairs(expected_order) do
      local upgrade_pos = assert(upgrades_segment:find('"' .. key .. '":', 1, true), "upgrades 缺少键: " .. key)
      assert.is_true(upgrade_pos > prev_upgrade_pos, "v3 upgrades 顺序漂移: " .. key)
      prev_upgrade_pos = upgrade_pos

      local shop_pos = assert(shop_segment:find('"' .. key .. '":', 1, true), "shop 缺少键: " .. key)
      assert.is_true(shop_pos > prev_shop_pos, "v3 shop 顺序漂移: " .. key)
      prev_shop_pos = shop_pos
    end

    local decoded = assert(Protocol.decode(wire))
    assert.are.same(snap.local_player.upgrades, decoded.local_player.upgrades)
    assert.are.same(snap.local_player.shop, decoded.local_player.shop)
    assert.are.same({
      SNAKE_BODY = { level = 4, max_level = 99, price_gold_beans = 5, at_max_level = false },
      SPEED = { level = 30, max_level = 30, price_gold_beans = 15, at_max_level = true },
      SIZE = { level = 7, max_level = 30, price_gold_beans = 10, at_max_level = false },
      MAGNET = { level = 1, max_level = 30, price_gold_beans = 20, at_max_level = false },
      REVIVE_TIME_CARD = { level = 12, max_level = 12, price_gold_beans = 5, at_max_level = true },
    }, decoded.local_player.shop)
  end)
end)
