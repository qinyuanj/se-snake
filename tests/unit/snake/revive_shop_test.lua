-- server.arena 公开门面：ReviveShop 五项永久强化、减时卡边界、限购、预检与 v3 顺序。
local Core = require("tests.support.player_core")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local H = require("tests.support.arena_test_helpers")

local Config, Formulas, EV, UP = Kernel.Config, Kernel.Formulas, Protocol.EVENT_TYPES, Kernel.Config.PERMANENT_UPGRADES
local SPAWN_TICK, PROT_TICKS = H.SPAWN_TICK, H.SPAWN_PROTECTION_TICKS
local WAIT_BASE, WAIT_MIN = Config.REVIVE.WAIT_BASE_S * Config.TICK_RATE, Config.REVIVE.WAIT_MIN_S * Config.TICK_RATE
local BODY, CARD, SPD = Protocol.UPGRADES.SNAKE_BODY, Protocol.UPGRADES.REVIVE_TIME_CARD, Protocol.UPGRADES.SPEED

local function lp(sim, acc)
  return sim:snapshot(acc or "acc-1").local_player
end

local function buy_msg(seq, rid, product)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, seq, { request_id = rid, product = product })
end

local function alive_sim(ctx, acc, opts)
  acc = acc or "acc-1"
  local sim = Core.Simulation.new(opts or { rng = H.wall_spawn_rng() })
  if ctx ~= nil then assert.is_true(sim:set_account_context(acc, ctx)) end
  H.spawn_at_wall(sim, acc)
  return sim
end

local function dead_sim(ctx, acc)
  acc = acc or "acc-1"
  local sim = alive_sim(ctx, acc)
  local dead_id, dt = sim:snapshot().snakes[1].entity_id, SPAWN_TICK + PROT_TICKS
  H.step_to(sim, dt)
  sim:drain_events()
  return sim, dt, dead_id, assert(lp(sim, acc).revive)
end

local function buy_at(sim, acc, seq, rid, product, tick)
  assert.is_true(sim:submit(acc, buy_msg(seq, rid, product), tick))
  assert.are.equal(tick, sim:step())
end

local function buy_expect(sim, acc, seq, rid, prod, tick, eid, ok, lvl, max_lvl, reason)
  buy_at(sim, acc, seq, rid, prod, tick)
  local evs = sim:drain_events()
  assert.are.same({
    {
      event_type = EV.PURCHASE_RESULT, tick = tick, entity_id = eid, account_id = acc,
      request_id = rid, product = prod, ok = ok, level = lvl, max_level = max_lvl, reason = reason,
    },
  }, evs)
  return evs
end

describe("server.arena 公开门面：ReviveShop 永久强化与购买校验", function()
  it("阵亡等待期间购买永久蛇身会扣费升级，并在本次复活出生时生效", function()
    local cfg = UP.SNAKE_BODY
    local sim, dt, dead_id = dead_sim({ gold_beans = 20 })
    local evs = buy_expect(sim, "acc-1", 3, "buy-body-1", BODY, dt + 1, dead_id, true, 1, cfg.MAX_LEVELS)
    assert.is_table(H.round_trip_events(evs, 1))
    assert.is_true(lp(sim).gold_beans == 20 and lp(sim).upgrades.SNAKE_BODY == 1)
    assert.are.equal(WAIT_BASE - 1, lp(sim).revive.remaining_ticks)
    H.step_until_revive(sim, "acc-1")
    local rev = sim:snapshot("acc-1").snakes[1]
    assert.is_true(rev.score == Config.SCORE.INITIAL + cfg.SCORE_PER_LEVEL and #rev.segments == 2)
  end)

  it("达到限购后拒绝发放并暴露已满级状态，快照可通过协议往返", function()
    local max_b, price = UP.SNAKE_BODY.MAX_LEVELS, UP.SNAKE_BODY.PRICE_GOLD_BEANS
    local sim, dt, dead_id = dead_sim({ gold_beans = price * 3, permanent_levels = { SNAKE_BODY = max_b - 1 } })
    local function entry(lvl, maxed)
      return { level = lvl, max_level = max_b, price_gold_beans = price, at_max_level = maxed }
    end
    assert.are.same(entry(max_b - 1, false), lp(sim).shop.SNAKE_BODY)
    assert.is_false(lp(sim).shop.SPEED.at_max_level)
    buy_at(sim, "acc-1", 3, "buy-body-to-max", BODY, dt + 1)
    sim:drain_events()
    assert.is_true(lp(sim).upgrades.SNAKE_BODY == max_b and lp(sim).gold_beans == price * 3)
    assert.are.same(entry(max_b, true), lp(sim).shop.SNAKE_BODY)
    buy_expect(
      sim, "acc-1", 4, "buy-body-over-max", BODY, dt + 2, dead_id, false, max_b, max_b,
      Protocol.REJECTION_REASONS.MAX_LEVEL
    )
    local rej = sim:snapshot("acc-1")
    assert.is_true(rej.local_player.upgrades.SNAKE_BODY == max_b and rej.local_player.gold_beans == price * 3
      and rej.local_player.shop.SNAKE_BODY.at_max_level)
    assert.are.same(rej.local_player.shop, H.round_trip_snapshot(rej, 1).local_player.shop)
  end)

  it("购买减时卡立即重算总时长并减少剩余倒计时，压到 0 时同拍自动免费复活", function()
    local cfg = UP.REVIVE_TIME_CARD
    local red_t = cfg.WAIT_REDUCTION_S_PER_LEVEL * Config.TICK_RATE
    local sim, dt, dead_id, init_w = dead_sim({ gold_beans = cfg.PRICE_GOLD_BEANS * 3 })
    assert.are.equal(WAIT_BASE, init_w.total_ticks)
    H.step_many(sim, 60)
    buy_expect(sim, "acc-1", 3, "buy-time-card-1", CARD, dt + 61, dead_id, true, 1, cfg.MAX_LEVELS)
    assert.is_true(lp(sim).gold_beans == cfg.PRICE_GOLD_BEANS * 3 and lp(sim).upgrades.REVIVE_TIME_CARD == 1)
    H.assert_fields(lp(sim).revive, {
      total_ticks = WAIT_BASE - red_t, remaining_ticks = init_w.remaining_ticks - 61 - red_t,
    })
    local rev_t = H.step_until_revive(sim, "acc-1")
    sim:drain_events()
    H.step_to(sim, rev_t + PROT_TICKS)
    local ds = Config.REVIVE.WAIT_PER_SESSION_REVIVE_S - Config.REVIVE.WAIT_REDUCTION_PER_CARD_S
    assert.are.equal(WAIT_BASE + ds * Config.TICK_RATE, lp(sim).revive.total_ticks)

    local s2, dt2, _, w2 = dead_sim({ gold_beans = cfg.PRICE_GOLD_BEANS })
    H.step_many(s2, w2.remaining_ticks - 30)
    buy_at(s2, "acc-1", 3, "buy-time-card-floor", CARD, dt2 + w2.remaining_ticks - 29)
    assert.are.equal(1, #s2:snapshot("acc-1").snakes)
    H.assert_fields(lp(s2), { revive = H.NIL, session_revive_count = 1 })
    local evs = s2:drain_events()
    assert.is_true(#evs == 3 and evs[1].event_type == EV.PURCHASE_RESULT and evs[3].event_type == EV.LEADERBOARD_DELTA)
    H.assert_fields(evs[2], { event_type = EV.REVIVE, mode = Protocol.REVIVE_MODES.FREE })
  end)

  it("减时卡按总时长的实际减少量刷新剩余倒计时并遵守 1 秒保底总时长", function()
    local cfg = UP.REVIVE_TIME_CARD
    local sim, dt = dead_sim({ gold_beans = cfg.PRICE_GOLD_BEANS * 2 })
    buy_at(sim, "acc-1", 3, "card-partial-1", CARD, dt + 1)
    local first = lp(sim).revive
    assert.are.equal(Formulas.reviveWaitTicks(0, 1), first.total_ticks)
    buy_at(sim, "acc-1", 4, "card-partial-2", CARD, dt + 2)
    local exp_total = Formulas.reviveWaitTicks(0, 2)
    local red = first.total_ticks - exp_total
    local exp_rem = math.max(0, first.remaining_ticks - 1 - red)
    assert.is_true(red < cfg.WAIT_REDUCTION_S_PER_LEVEL * Config.TICK_RATE and exp_rem > 0)
    assert.are.equal(2, lp(sim).upgrades.REVIVE_TIME_CARD)
    H.assert_fields(lp(sim).revive, { total_ticks = exp_total, remaining_ticks = exp_rem })
    local ready = dt + 2 + exp_rem
    assert.is_true(sim:submit("acc-1", H.choose_revive_message(5, "free-early", Protocol.REVIVE_MODES.FREE), ready - 1))
    H.step_many(sim, exp_rem - 1)
    assert.is_true(lp(sim).revive.remaining_ticks == 1 and #sim:snapshot("acc-1").snakes == 0)
    sim:drain_command_results()
    assert.are.equal(ready, sim:step())
    assert.are.equal(1, #sim:snapshot("acc-1").snakes)
    assert.is_nil(lp(sim).revive)
  end)

  it("减时卡在 60 秒封顶区间不减少当前剩余倒计时", function()
    local sim, dt = alive_sim({
      gold_beans = UP.REVIVE_TIME_CARD.PRICE_GOLD_BEANS * 2,
      paradise_coins = Config.REVIVE.PARADISE_COIN_REVIVE_PRICE * 30,
    }, "acc-cap", { rng = H.wall_spawn_rng(), npc_enabled = false }), SPAWN_TICK + PROT_TICKS
    for idx = 1, 30 do
      H.step_to(sim, dt)
      assert.is_not_nil(lp(sim, "acc-cap").revive)
      sim:drain_events()
      local m = H.choose_revive_message(idx * 10, "cap-" .. idx, Protocol.REVIVE_MODES.PARADISE_COIN)
      assert.is_true(sim:submit("acc-cap", m, dt + 1))
      assert.are.equal(dt + 1, sim:step())
      sim:drain_events()
      dt = dt + 1 + PROT_TICKS
    end
    H.step_to(sim, dt)
    local before = lp(sim, "acc-cap").revive
    H.assert_fields(before, { total_ticks = 1800, remaining_ticks = 1800 })
    sim:drain_events()
    buy_at(sim, "acc-cap", 999, "cap-card-1", CARD, dt + 1)
    H.assert_fields(lp(sim, "acc-cap").revive, {
      total_ticks = Formulas.reviveWaitTicks(30, 1), remaining_ticks = before.remaining_ticks - 1,
    })
  end)

  it("保级复活保留阵亡前局内成长并让等待期间新购的永久蛇身生效", function()
    local gold = UP.SNAKE_BODY.PRICE_GOLD_BEANS * 5 + UP.SPEED.PRICE_GOLD_BEANS * 2
      + Config.REVIVE.KEEP_REVIVE_PRICE_GOLD_BEANS
    local sim, tick = dead_sim({ gold_beans = gold }, "acc-keep-body")
    for i, prod in ipairs({ BODY, BODY, SPD, BODY, BODY, SPD, BODY }) do
      local gap = i <= 2 and 1 or 15
      H.step_many(sim, gap - 1)
      tick = tick + gap
      buy_at(sim, "acc-keep-body", 10 + i, "keep-buy-" .. i, prod, tick)
      sim:drain_events()
    end
    local msg = H.choose_revive_message(99, "keep-with-new-body", Protocol.REVIVE_MODES.KEEP_REVIVE)
    assert.is_true(sim:submit("acc-keep-body", msg, tick + 1))
    assert.are.equal(tick + 1, sim:step())
    sim:drain_events()
    local rev, p = assert(sim:snapshot("acc-keep-body").snakes[1]), lp(sim, "acc-keep-body")
    assert.is_true(p.upgrades.SNAKE_BODY == 5 and p.upgrades.SPEED == 2 and p.gold_beans == gold)
    assert.is_true(rev.score == Formulas.initialScore(5) and rev.attributes.speed_tier == 2
      and #rev.segments == Formulas.segmentsFromScore(Formulas.initialScore(5)))
  end)

  it("存活中购买请求被拒绝，等待态购买不受历史余额影响且重复 request_id 幂等", function()
    local cfg = UP.SNAKE_BODY
    local alive = alive_sim({ gold_beans = 100 })
    buy_expect(
      alive, "acc-1", 3, "buy-while-alive", BODY, 2, alive:snapshot().snakes[1].entity_id,
      false, 0, cfg.MAX_LEVELS, Protocol.REJECTION_REASONS.INVALID_STATE
    )
    assert.is_true(lp(alive).gold_beans == 100 and lp(alive).upgrades.SNAKE_BODY == 0)
    local poor, dt, dead_id, w = dead_sim({ gold_beans = cfg.PRICE_GOLD_BEANS - 1 })
    buy_expect(poor, "acc-1", 3, "buy-insufficient", BODY, dt + 1, dead_id, true, 1, cfg.MAX_LEVELS)
    assert.is_true(lp(poor).gold_beans == cfg.PRICE_GOLD_BEANS - 1 and lp(poor).upgrades.SNAKE_BODY == 1
      and lp(poor).revive.remaining_ticks == w.remaining_ticks - 1)

    local sim, dt2, dead_id2 = dead_sim({ gold_beans = cfg.PRICE_GOLD_BEANS * 4 })
    local t = dt2 + 1
    assert.is_true(sim:submit("acc-1", buy_msg(3, "buy-duplicate", BODY), t))
    buy_expect(sim, "acc-1", 4, "buy-duplicate", BODY, t, dead_id2, true, 1, cfg.MAX_LEVELS)
    assert.is_true(lp(sim).gold_beans == cfg.PRICE_GOLD_BEANS * 4 and lp(sim).upgrades.SNAKE_BODY == 1
      and lp(sim).revive.remaining_ticks == WAIT_BASE - 1)
    assert.is_true(sim:submit("acc-1", buy_msg(5, "buy-duplicate", BODY), t + 1))
    buy_at(sim, "acc-1", 6, "buy-duplicate", SPD, t + 1)
    assert.are.same({ cfg.PRICE_GOLD_BEANS * 4, 1, 0 },
      { lp(sim).gold_beans, lp(sim).upgrades.SNAKE_BODY, lp(sim).upgrades.SPEED })
    assert.are.equal(0, #sim:drain_events())
  end)

  it("五种永久强化按规格售价扣费，并从 Config 读取等级与限购", function()
    for _, sp in ipairs({
      { BODY, 5, 99 }, { SPD, 15, 30 }, { Protocol.UPGRADES.SIZE, 10, 30 },
      { Protocol.UPGRADES.MAGNET, 20, 30 }, { CARD, 5, 12 },
    }) do
      local prod, price, max_lvl = sp[1], sp[2], sp[3]
      H.assert_fields(UP[prod], { PRICE_GOLD_BEANS = price, MAX_LEVELS = max_lvl })
      local sim, dt, dead_id = dead_sim({ gold_beans = price })
      buy_expect(sim, "acc-1", 3, "buy-" .. prod, prod, dt + 1, dead_id, true, 1, max_lvl)
      assert.is_true(lp(sim).gold_beans == price and lp(sim).upgrades[prod] == 1)
      H.assert_fields(lp(sim).shop[prod], { price_gold_beans = price, max_level = max_lvl })
    end
  end)

  it("永久强化满级边界：蛇身 99 级 100 节、三属性 30 档上限、减时卡 12 张保底 1 秒并拒绝超限", function()
    local bsim, bt = dead_sim({ gold_beans = UP.SNAKE_BODY.PRICE_GOLD_BEANS, permanent_levels = { SNAKE_BODY = 98 } })
    buy_at(bsim, "acc-1", 3, "buy-body-99", BODY, bt + 1)
    assert.are.equal(99, lp(bsim).upgrades.SNAKE_BODY)
    bsim:drain_events()
    H.step_until_revive(bsim, "acc-1")
    local bs = bsim:snapshot("acc-1").snakes[1]
    assert.is_true(bs.score == 1000 and #bs.segments == 100)

    local asim, at = dead_sim({ gold_beans = 50, permanent_levels = { SPEED = 29, SIZE = 29, MAGNET = 29 } })
    buy_at(asim, "acc-1", 3, "buy-speed-30", SPD, at + 1)
    buy_at(asim, "acc-1", 4, "buy-size-30", Protocol.UPGRADES.SIZE, at + 2)
    asim:drain_events()
    H.step_to(asim, at + 16)
    buy_at(asim, "acc-1", 5, "buy-magnet-30", Protocol.UPGRADES.MAGNET, at + 17)
    for _, k in ipairs({ "SPEED", "SIZE", "MAGNET" }) do
      assert.is_true(lp(asim).upgrades[k] == 30 and lp(asim).shop[k].at_max_level)
    end
    asim:drain_events()
    H.step_until_revive(asim, "acc-1")
    assert.are.same({ speed_tier = 30, size_tier = 30, magnet_tier = 30 }, asim:snapshot("acc-1").snakes[1].attributes)

    local price = UP.REVIVE_TIME_CARD.PRICE_GOLD_BEANS
    local csim, ct, cid, cw = dead_sim({ gold_beans = price * 2, permanent_levels = { REVIVE_TIME_CARD = 11 } })
    assert.are.equal(WAIT_MIN, cw.total_ticks)
    buy_at(csim, "acc-1", 3, "buy-card-12", CARD, ct + 1)
    assert.is_true(lp(csim).upgrades.REVIVE_TIME_CARD == 12 and lp(csim).shop.REVIVE_TIME_CARD.at_max_level
      and lp(csim).gold_beans == price * 2)
    H.assert_fields(lp(csim).revive, { total_ticks = WAIT_MIN, remaining_ticks = WAIT_MIN - 1 })
    csim:drain_events()
    buy_expect(csim, "acc-1", 4, "buy-card-13", CARD, ct + 2, cid, false, 12, 12, Protocol.REJECTION_REASONS.MAX_LEVEL)
    assert.is_true(lp(csim).upgrades.REVIVE_TIME_CARD == 12 and lp(csim).gold_beans == price * 2)
  end)

  it("提供只读购买预检与宿主确认应用入口，并拒绝未知键与未知商品", function()
    local cfg = UP.SNAKE_BODY
    local sim = alive_sim({ gold_beans = cfg.PRICE_GOLD_BEANS * 2, permanent_levels = { SPEED = 2 } })
    local dead_id, dt = sim:snapshot().snakes[1].entity_id, SPAWN_TICK + PROT_TICKS
    for _, lv in ipairs({
      { UNKNOWN_UPGRADE = 1 }, { SPEED = 3, LEGACY_UNKNOWN = 0 }, { SNAKE_BODY = 100 }, { REVIVE_TIME_CARD = 13 },
    }) do
      local ok, err = sim:set_account_context("acc-1", { permanent_levels = lv })
      assert.is_true(ok == false and type(err) == "string")
    end
    H.assert_fields(sim:validate_purchase("acc-1", BODY), {
      ok = false, reason = Protocol.REJECTION_REASONS.INVALID_STATE, balance = 0,
    })
    assert.are.equal(SPAWN_TICK, sim:snapshot().tick)
    H.step_to(sim, dt)
    sim:drain_events()
    assert.are.same({ SNAKE_BODY = 0, SPEED = 2, SIZE = 0, MAGNET = 0, REVIVE_TIME_CARD = 0 }, lp(sim).upgrades)
    for _, prod in ipairs({ "UNKNOWN_UPGRADE", "", 123, false }) do
      H.assert_fields(sim:validate_purchase("acc-1", prod), {
        ok = false, reason = Protocol.REJECTION_REASONS.NOT_FOUND, cost = 0,
      })
    end
    H.assert_fields(sim:validate_purchase("acc-1", nil), { ok = false, reason = Protocol.REJECTION_REASONS.NOT_FOUND })

    local shared = {
      ok = true, product = BODY, entity_id = dead_id, max_level = cfg.MAX_LEVELS,
      cost = cfg.PRICE_GOLD_BEANS, currency = Protocol.CURRENCIES.GOLD_BEANS, balance = 0,
    }
    local v = sim:validate_purchase("acc-1", BODY)
    H.assert_fields(v, shared)
    H.assert_fields(v, { level = 0, price_gold_beans = cfg.PRICE_GOLD_BEANS, revive_remaining_ticks = WAIT_BASE })
    assert.are.equal(0, lp(sim).upgrades.SNAKE_BODY)
    local res = sim:apply_purchase("acc-1", BODY, "host-confirmed-1")
    H.assert_fields(res, shared)
    H.assert_fields(res, { request_id = "host-confirmed-1", account_id = "acc-1", level = 1 })
    assert.is_true(sim:snapshot().tick == dt and lp(sim).gold_beans == cfg.PRICE_GOLD_BEANS * 2
      and lp(sim).upgrades.SNAKE_BODY == 1)
    assert.are.same({
      {
        event_type = EV.PURCHASE_RESULT, tick = dt, entity_id = dead_id, account_id = "acc-1",
        request_id = "host-confirmed-1", product = BODY, ok = true, level = 1, max_level = cfg.MAX_LEVELS,
      },
    }, sim:drain_events())
    local payload = {}
    for _, k in ipairs({
      "request_id", "entity_id", "account_id", "product", "ok", "reason",
      "level", "max_level", "cost", "currency", "balance", "revive_remaining_ticks",
    }) do payload[k] = res[k] end
    local receipt, err = Protocol.encode(Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_RESULT, 1, payload))
    assert.is_string(receipt, tostring(err))
  end)

  it("v3 流式快照保持 5 项 ReviveShop 固定输出顺序并与只读快照投影一致", function()
    local sim = dead_sim({
      gold_beans = 60,
      permanent_levels = { SNAKE_BODY = 4, SPEED = 30, SIZE = 7, MAGNET = 1, REVIVE_TIME_CARD = 12 },
    }, "acc-order")
    local snap = sim:snapshot("acc-order")
    local wire = assert(sim:write_snapshot_wire(1, "acc-order", Protocol.SnapshotEncoder.new()))
    local up_seg, shop_seg, pu, ps = assert(wire:match('"upgrades":%b{}')), assert(wire:match('"shop":%b{}')), 0, 0
    for _, k in ipairs({ "SNAKE_BODY", "SPEED", "SIZE", "MAGNET", "REVIVE_TIME_CARD" }) do
      local u, s = assert(up_seg:find('"' .. k .. '":', 1, true)), assert(shop_seg:find('"' .. k .. '":', 1, true))
      assert.is_true(u > pu and s > ps)
      pu, ps = u, s
    end
    local dec = assert(Protocol.decode(wire))
    assert.are.same({ snap.local_player.upgrades, snap.local_player.shop },
      { dec.local_player.upgrades, dec.local_player.shop })
    assert.are.same({
      SNAKE_BODY = { level = 4, max_level = 99, price_gold_beans = 5, at_max_level = false },
      SPEED = { level = 30, max_level = 30, price_gold_beans = 15, at_max_level = true },
      SIZE = { level = 7, max_level = 30, price_gold_beans = 10, at_max_level = false },
      MAGNET = { level = 1, max_level = 30, price_gold_beans = 20, at_max_level = false },
      REVIVE_TIME_CARD = { level = 12, max_level = 12, price_gold_beans = 5, at_max_level = true },
    }, dec.local_player.shop)
  end)
end)
