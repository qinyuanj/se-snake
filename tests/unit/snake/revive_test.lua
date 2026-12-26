-- server.arena 公开门面：阵亡等待、三种复活（免费/乐园币/保级）、账号上下文与档案重载。
local Core = require("tests.support.player_core")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local FakeRng = require("tests.support.fake_rng")
local H = require("tests.support.arena_test_helpers")

local Config, Formulas, EV, MODES = Kernel.Config, Kernel.Formulas, Protocol.EVENT_TYPES, Protocol.REVIVE_MODES
local SPAWN_TICK, PROT_TICKS, HALF_W = H.SPAWN_TICK, H.SPAWN_PROTECTION_TICKS, Config.ARENA.WIDTH_M / 2
local WAIT_BASE, WAIT_MIN = Config.REVIVE.WAIT_BASE_S * Config.TICK_RATE, Config.REVIVE.WAIT_MIN_S * Config.TICK_RATE
local DEATH_X = HALF_W - Config.SNAKE.BASE_COLLISION_RADIUS_M + H.BASE_STEP_M
local ALL_MODES = { MODES.FREE, MODES.PARADISE_COIN, MODES.KEEP_REVIVE }
local ZERO_UP = { SNAKE_BODY = 0, SPEED = 0, SIZE = 0, MAGNET = 0, REVIVE_TIME_CARD = 0 }
local FRESH_BUFFS = {
  protection_ticks = PROT_TICKS, speed_boots_ticks = 0, giantize_ticks = 0,
  vacuum_ticks = 0, golden_bell_ticks = 0, mud_slowed = false,
}

local function lp(sim)
  return sim:snapshot("acc-1").local_player
end

local function wall_food_rng(speed_level)
  local step_m = Formulas.effectiveSpeedMps(speed_level or 0, 0, false, false, false) / Config.TICK_RATE
  return H.wall_spawn_rng({ H.unit_for_natural_x(HALF_W - Config.SPAWN.BOUNDARY_MARGIN_M + 5 * step_m), 0.5 })
end

local function alive_sim(ctx, rng)
  local sim = Core.Simulation.new({ rng = rng or H.wall_spawn_rng() })
  if ctx ~= nil then assert.is_true(sim:set_account_context("acc-1", ctx)) end
  H.spawn_at_wall(sim, "acc-1")
  return sim
end

local function dead_sim(ctx, rng)
  local sim = alive_sim(ctx, rng)
  local dead_id, dt = sim:snapshot().snakes[1].entity_id, SPAWN_TICK + PROT_TICKS
  H.step_to(sim, dt)
  sim:drain_events()
  return sim, dt, dead_id, lp(sim)
end

local function cmd_step(sim, msg, tick)
  assert.is_true(sim:submit("acc-1", msg, tick))
  assert.are.equal(tick, sim:step())
end

local function rejoin(sim, color)
  local t = sim:snapshot().tick + 1
  assert.is_true(sim:submit("acc-1", H.enter_message(1, "enter-again"), t))
  cmd_step(sim, H.select_color_message(2, "color-again", color), t)
  return sim:snapshot("acc-1")
end

local function verify_revived(sim, old_id, tick, mode, snake_exp, seg_cnt, lp_exp, sc, lc)
  local rev = sim:snapshot("acc-1").snakes[1]
  assert.is_true(old_id ~= rev.entity_id and #rev.segments == seg_cnt)
  H.assert_fields(rev, snake_exp)
  H.assert_fields(rev, { color_index = 5, buffs = FRESH_BUFFS })
  if lp_exp ~= nil then H.assert_fields(lp(sim), lp_exp) end
  local evs = sim:drain_events()
  assert.are.same({
    {
      event_type = EV.REVIVE, tick = tick, entity_id = rev.entity_id, account_id = "acc-1", mode = mode,
      x_m = rev.x_m, y_m = rev.y_m, heading_rad = rev.heading_rad,
      protection_ticks = rev.buffs.protection_ticks, score = rev.score,
      session_revive_count = sc, lifetime_revive_count = lc,
    },
    {
      event_type = EV.LEADERBOARD_DELTA, tick = tick,
      board = Protocol.LEADERBOARD_BOARDS.REVIVES, account_id = "acc-1", delta = 1,
    },
  }, evs)
  assert.is_table(H.round_trip_events(evs, 1))
  return rev
end

describe("server.arena 公开门面：阵亡与免费复活", function()
  it("阵亡后移除蛇体进入等待态，local_player.revive 暴露死亡坐标、公式倒计时与全部复活模式并可编解码", function()
    local sim, _, dead_id, player = dead_sim()
    assert.are.same({}, sim:snapshot("acc-1").snakes)
    assert.are.equal("integer", math.type(player.revive.remaining_ticks))
    H.assert_fields(player, {
      entity_id = dead_id, account_id = "acc-1", gold_beans = 0, paradise_coins = 0,
      lifetime_revive_count = 0, session_revive_count = 0, upgrades = ZERO_UP,
    })
    H.assert_fields(player.revive, {
      remaining_ticks = WAIT_BASE, total_ticks = WAIT_BASE, available_modes = ALL_MODES,
      death_x_m = H.near(DEATH_X), death_y_m = H.near(0),
    })
    local dec = H.round_trip_snapshot(sim:snapshot("acc-1"), 1)
    assert.are.same({ player.revive, player.upgrades }, { dec.local_player.revive, dec.local_player.upgrades })

    H.step_until_revive(sim, "acc-1")
    H.assert_fields(lp(sim), { session_revive_count = 1, revive = H.NIL })
    assert.is_true(dead_id ~= lp(sim).entity_id and sim:snapshot().local_player == nil)
  end)

  it("倒计时按整数 tick 递减，归零前 choose_revive 不复活且归零拍自动触发免费复活", function()
    local sim, dt, _, p0 = dead_sim()
    assert.are.equal(WAIT_BASE, p0.revive.remaining_ticks)
    cmd_step(sim, H.choose_revive_message(3, "revive-too-early"), dt + 1)
    local rem = lp(sim).revive.remaining_ticks
    assert.is_true(#sim:snapshot("acc-1").snakes == 0 and rem == WAIT_BASE - 1 and math.type(rem) == "integer")
    H.step_to(sim, dt + WAIT_BASE - 1)
    assert.are.equal(1, lp(sim).revive.remaining_ticks)
    sim:drain_events()
    assert.are.equal(dt + WAIT_BASE, sim:step())
    assert.are.equal(1, #sim:snapshot("acc-1").snakes)
    H.assert_fields(lp(sim), { revive = H.NIL, session_revive_count = 1 })
    local evs = sim:drain_events()
    assert.is_true(#evs == 2 and evs[2].event_type == EV.LEADERBOARD_DELTA)
    H.assert_fields(evs[1], { event_type = EV.REVIVE, mode = MODES.FREE, tick = dt + WAIT_BASE })
  end)

  it("归零后 free 复活重置局内 Score 与临时状态，给予 3 秒保护并递增会话复活次数", function()
    local sim = alive_sim(nil, wall_food_rng(0))
    H.step_to(sim, 7)
    local grown = sim:snapshot().snakes[1]
    assert.are.equal(Config.SCORE.INITIAL + Config.FOOD.Food1.SCORE, grown.score)
    H.step_to(sim, SPAWN_TICK + PROT_TICKS)
    sim:drain_events()
    verify_revived(sim, grown.entity_id, H.step_until_revive(sim, "acc-1"), MODES.FREE, {
      account_id = "acc-1", score = Config.SCORE.INITIAL, held_skill = H.NIL,
    }, 1, { revive = H.NIL }, 1, 1)
  end)

  it("永久强化在出生时生效、免费复活后保留，并重置局内成长与属性道具计数", function()
    local up = { SNAKE_BODY = 2, SPEED = 1, SIZE = 2, MAGNET = 3, REVIVE_TIME_CARD = 2 }
    local sim = alive_sim({ permanent_levels = up }, wall_food_rng(up.SPEED))
    local s0, attrs = Formulas.initialScore(2), { speed_tier = 1, size_tier = 2, magnet_tier = 3 }
    H.assert_fields(sim:snapshot().snakes[1], { score = s0, attributes = attrs })
    assert.is_true(#sim:snapshot().snakes[1].segments == Formulas.segmentsFromScore(s0))
    assert.are.same(up, lp(sim).upgrades)
    H.step_to(sim, 7)
    assert.are.equal(s0 + Config.FOOD.Food1.SCORE, sim:snapshot().snakes[1].score)
    H.step_to(sim, SPAWN_TICK + PROT_TICKS)
    sim:drain_events()
    assert.are.equal(WAIT_MIN, lp(sim).revive.total_ticks)
    H.step_until_revive(sim, "acc-1")
    local rev = sim:snapshot("acc-1").snakes[1]
    H.assert_fields(rev, { score = s0, attributes = attrs })
    assert.are.equal(Formulas.segmentsFromScore(s0), #rev.segments)
    H.assert_fields(lp(sim), { upgrades = up, session_revive_count = 1 })
  end)

  it("每次复活递增 SessionReviveCount，下一次等待时长按次数增长", function()
    local sim, _, _, p0 = dead_sim()
    assert.is_true(p0.session_revive_count == 0 and p0.revive.total_ticks == WAIT_BASE)
    H.step_until_revive(sim, "acc-1")
    assert.are.equal(1, lp(sim).session_revive_count)
    sim:drain_events()
    H.step_many(sim, PROT_TICKS)
    local next_wait = WAIT_BASE + Config.REVIVE.WAIT_PER_SESSION_REVIVE_S * Config.TICK_RATE
    assert.is_true(lp(sim).session_revive_count == 1 and lp(sim).revive.total_ticks == next_wait)
  end)

  it("退出重进清空等待态与会话复活次数，余额、累计复活次数与账号永久强化保持生效", function()
    local up = { SNAKE_BODY = 1, SPEED = 0, SIZE = 0, MAGNET = 0, REVIVE_TIME_CARD = 2 }
    local sim = dead_sim({ gold_beans = 12, paradise_coins = 130, lifetime_revive_count = 4, permanent_levels = up })
    H.step_until_revive(sim, "acc-1")
    assert.are.equal(1, lp(sim).session_revive_count)
    sim:drain_events()
    assert.is_true(sim:leave("acc-1"))
    assert.is_false(sim:leave("acc-1"))
    assert.is_nil(lp(sim))
    assert.are.equal(0, #sim:snapshot("acc-1").snakes)
    local rej = rejoin(sim, 7)
    H.assert_fields(rej.snakes[1], { color_index = 7, score = Formulas.initialScore(1) })
    H.assert_fields(rej.local_player, {
      gold_beans = 12, paradise_coins = 130, lifetime_revive_count = 5, session_revive_count = 0, upgrades = up,
    })
    sim:drain_events()
    H.step_many(sim, PROT_TICKS)
    assert.is_true(lp(sim).session_revive_count == 0 and lp(sim).revive.total_ticks == WAIT_MIN)
  end)

  it("免费复活重新选择安全出生点，避开边界与存活蛇头蛇身", function()
    local sim = Core.Simulation.new({ rng = H.wall_spawn_rng({ 0.5, H.unit_for_spawn_x(-60), 0.5 }) })
    H.spawn_all(sim, { { account_id = "acc-1", color_index = 8 }, { account_id = "acc-2", color_index = 3 } })
    local old_id = sim:snapshot().snakes[1].entity_id
    H.step_to(sim, SPAWN_TICK + PROT_TICKS)
    sim:drain_events()
    H.step_until_revive(sim, "acc-1")
    local snap = sim:snapshot()
    local rev, other, clear = snap.snakes[1], snap.snakes[2], Config.SPAWN.SNAKE_CLEARANCE_M - H.EPSILON
    assert.is_true(#snap.snakes == 2 and old_id ~= rev.entity_id and rev.color_index == 8)
    assert.is_true(rev.buffs.protection_ticks == PROT_TICKS and H.boundary_dist(rev) >= Config.SPAWN.BOUNDARY_MARGIN_M)
    assert.is_true(H.distance_between(rev, other) >= clear)
    for _, seg in ipairs(other.segments) do assert.is_true(H.distance_between(rev, seg) >= clear) end
  end)

  it("账号上下文合法注入可回传并支持编解码，非法字段与非法值被整体拒绝且无部分写入", function()
    local lv = { SNAKE_BODY = 1, SPEED = 0, SIZE = 2, MAGNET = 3, REVIVE_TIME_CARD = 0 }
    local sim = Core.Simulation.new({ rng = H.wall_spawn_rng() })
    assert.is_true(sim:set_account_context("acc-1", {
      gold_beans = 9, paradise_coins = 120, lifetime_revive_count = 7, permanent_levels = lv,
    }))
    for _, c in ipairs({
      { "", { gold_beans = 1 } }, { "acc-1", "not-a-table" }, { "acc-1", { unknown = 1 } },
      { "acc-1", { gold_beans = -1 } }, { "acc-1", { gold_beans = 1.5 } },
      { "acc-1", { gold_beans = Protocol.LIMITS.MAX_SCORE + 1 } }, { "acc-1", { paradise_coins = "100" } },
      { "acc-1", { lifetime_revive_count = math.huge } },
      { "acc-1", { gold_beans = 50, permanent_levels = { UNKNOWN = 1 } } },
      { "acc-1", { gold_beans = 50, permanent_levels = { SPEED = Config.ATTRIBUTES.SPEED.MAX_BASE_TIERS + 1 } } },
    }) do
      local ok, err = sim:set_account_context(c[1], c[2])
      assert.is_true(ok == false and type(err) == "string")
    end
    H.spawn_at_wall(sim, "acc-1")
    H.step_to(sim, SPAWN_TICK + PROT_TICKS)
    H.assert_fields(lp(sim), { gold_beans = 9, paradise_coins = 120, lifetime_revive_count = 7, upgrades = lv })
    assert.are.same(ALL_MODES, lp(sim).revive.available_modes)
    assert.are.same(ALL_MODES, H.round_trip_snapshot(sim:snapshot("acc-1"), 1).local_player.revive.available_modes)
    assert.is_true(sim:set_account_context("acc-1", { permanent_levels = { SPEED = 2 } }))
    assert.is_true(sim:set_account_context("acc-1", { gold_beans = 10 }))
    assert.is_true(lp(sim).gold_beans == 10 and lp(sim).upgrades.SPEED == 2)
  end)

  it("乐园币复活跳过倒计时立即完成并按免费规则重置，同时产出复活榜增量意图", function()
    local coins = Config.REVIVE.PARADISE_COIN_REVIVE_PRICE + 30
    local sim = alive_sim({
      gold_beans = 8, paradise_coins = coins, lifetime_revive_count = 6,
      permanent_levels = { SNAKE_BODY = 1, SIZE = 2 },
    }, wall_food_rng(0))
    H.step_to(sim, 7)
    local grown, dt = sim:snapshot().snakes[1], SPAWN_TICK + PROT_TICKS
    assert.are.equal(Formulas.initialScore(1) + Config.FOOD.Food1.SCORE, grown.score)
    H.step_to(sim, dt)
    sim:drain_events()
    assert.is_true(lp(sim).revive.remaining_ticks > 0)
    cmd_step(sim, H.choose_revive_message(3, "paradise-revive-1", MODES.PARADISE_COIN), dt + 1)
    verify_revived(sim, grown.entity_id, dt + 1, MODES.PARADISE_COIN, {
      score = Formulas.initialScore(1), held_skill = H.NIL, stat_pickup_counts = { speed = 0, size = 0, magnet = 0 },
    }, Formulas.segmentsFromScore(Formulas.initialScore(1)), {
      gold_beans = 8, paradise_coins = coins, session_revive_count = 1, lifetime_revive_count = 7, revive = H.NIL,
    }, 1, 7)
  end)

  it("KeepRevive 立即复活并完整保留积分、蛇身长度、属性道具计数与头顶技能，不保留残余 Buff", function()
    local int_v, unit_v = {}, { 0.5, H.unit_for_spawn_x(80), 0.5 }
    for i, p in ipairs({
      { 6, Protocol.PICKUP_KINDS.FOOD5 }, { 12, Protocol.PICKUP_KINDS.FOOD5 },
      { 18, Protocol.PICKUP_KINDS.SIZE_PICKUP }, { 24, Protocol.PICKUP_KINDS.GIANTIZE },
      { 30, Protocol.PICKUP_KINDS.INK_BOMB },
    }) do
      int_v[i] = H.roll_for_pickup(p[2])
      unit_v[#unit_v + 1], unit_v[#unit_v + 2] = H.unit_for_natural_x(80 + (p[1] - 1) * H.BASE_STEP_M + 0.3), 0.5
    end
    local sim = alive_sim({
      gold_beans = 12, paradise_coins = 20, lifetime_revive_count = 7, permanent_levels = { SIZE = 2, MAGNET = 3 },
    }, FakeRng.new({ int_values = int_v, int_default = H.FOOD1_ROLL, unit_values = unit_v, unit_default = 0 }))
    H.step_to(sim, 25)
    assert.are.equal(Protocol.SKILLS.GIANTIZE, sim:snapshot().snakes[1].held_skill)
    assert.is_true(H.submit_cast(sim, "acc-1", 3, Protocol.SKILLS.GIANTIZE, 26, "cast-giantize"))
    H.step_to(sim, 31)
    local before = sim:snapshot().snakes[1]
    local kept = {
      score = Config.SCORE.INITIAL + 2 * Config.FOOD.Food5.SCORE, held_skill = Protocol.SKILLS.INK_BOMB,
      stat_pickup_counts = { speed = 0, size = 1, magnet = 0 },
      attributes = { speed_tier = 0, size_tier = 3, magnet_tier = 3 },
    }
    H.assert_fields(before, kept)
    assert.is_true(#before.segments == 2 and before.buffs.giantize_ticks > 0)

    local dt = SPAWN_TICK + PROT_TICKS
    H.step_to(sim, dt)
    sim:drain_events()
    assert.is_true(#sim:snapshot().snakes == 0)
    assert.are.same(ALL_MODES, lp(sim).revive.available_modes)
    cmd_step(sim, H.choose_revive_message(4, "keep-revive-1", MODES.KEEP_REVIVE), dt + 1)
    local rev = verify_revived(sim, before.entity_id, dt + 1, MODES.KEEP_REVIVE, kept, 2, {
      gold_beans = 12, paradise_coins = 20, session_revive_count = 1, lifetime_revive_count = 8,
      revive = H.NIL, upgrades = { SNAKE_BODY = 0, SPEED = 0, SIZE = 2, MAGNET = 3, REVIVE_TIME_CARD = 0 },
    }, 1, 8)
    assert.is_near(Formulas.effectiveFollowSpacingM(2, 1, false), H.distance_between(rev, rev.segments[1]), H.EPSILON)
  end)

  it("存活中、非法模式与无效请求均被拒绝且不产生副作用，倒计时归零仍可自动免费复活", function()
    local kp, cp = Config.REVIVE.KEEP_REVIVE_PRICE_GOLD_BEANS, Config.REVIVE.PARADISE_COIN_REVIVE_PRICE
    local alive = alive_sim({ gold_beans = kp, paradise_coins = cp, lifetime_revive_count = 1 })
    local b0 = alive:snapshot().snakes[1]
    assert.is_true(alive:submit("acc-1", H.choose_revive_message(3, "alive-free"), 2))
    assert.is_true(alive:submit("acc-1", H.choose_revive_message(4, "alive-paradise", MODES.PARADISE_COIN), 2))
    cmd_step(alive, H.choose_revive_message(5, "alive-keep", MODES.KEEP_REVIVE), 2)
    H.assert_fields(alive:snapshot().snakes[1], { entity_id = b0.entity_id, score = b0.score })
    H.assert_fields(lp(alive), {
      gold_beans = kp, paradise_coins = cp, lifetime_revive_count = 1, session_revive_count = 0,
    })
    assert.are.same({}, alive:drain_events())

    local dt = SPAWN_TICK + PROT_TICKS
    H.step_to(alive, dt)
    alive:drain_events()
    local lp0 = lp(alive)
    assert.is_true(alive:submit("acc-1", H.choose_revive_message(6, "bad-mode", "resurrect"), dt + 1))
    assert.is_true(alive:submit("acc-1", H.choose_revive_message(7, "free-too-early"), dt + 1))
    local missing_rid = Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 8, { mode = MODES.PARADISE_COIN })
    cmd_step(alive, missing_rid, dt + 1)
    assert.are.equal(0, #alive:snapshot("acc-1").snakes)
    assert.are.equal(lp0.revive.remaining_ticks - 1, lp(alive).revive.remaining_ticks)
    H.assert_fields(lp(alive), {
      gold_beans = kp, paradise_coins = cp, lifetime_revive_count = 1, session_revive_count = 0,
    })
    assert.are.same({}, alive:drain_events())
    H.step_until_revive(alive, "acc-1")
    assert.are.equal(1, lp(alive).session_revive_count)
    assert.are.equal(2, #alive:drain_events())

    local gold = kp + 7
    local sim, dt2 = dead_sim({ gold_beans = gold, lifetime_revive_count = 5 })
    assert.is_true(sim:submit("acc-1", H.choose_revive_message(3, "keep-duplicate", MODES.KEEP_REVIVE), dt2 + 1))
    cmd_step(sim, H.choose_revive_message(4, "keep-duplicate", MODES.KEEP_REVIVE), dt2 + 1)
    local eid, evs = sim:snapshot("acc-1").snakes[1].entity_id, sim:drain_events()
    H.assert_fields(lp(sim), { gold_beans = gold, session_revive_count = 1, lifetime_revive_count = 6 })
    assert.is_true(#evs == 2 and evs[1].event_type == EV.REVIVE and evs[2].event_type == EV.LEADERBOARD_DELTA)
    cmd_step(sim, H.choose_revive_message(5, "keep-duplicate", MODES.KEEP_REVIVE), dt2 + 2)
    assert.are.equal(eid, sim:snapshot("acc-1").snakes[1].entity_id)
    H.assert_fields(lp(sim), { gold_beans = gold, session_revive_count = 1, lifetime_revive_count = 6 })
    assert.are.same({}, sim:drain_events())
  end)

  it("三种复活依次使用均递增会话与累计复活次数，且历史余额恒定", function()
    local kp, cp = Config.REVIVE.KEEP_REVIVE_PRICE_GOLD_BEANS, Config.REVIVE.PARADISE_COIN_REVIVE_PRICE
    local sim, dt = dead_sim({ gold_beans = kp, paradise_coins = cp })
    for idx, sc in ipairs({ { 3, "three-keep", MODES.KEEP_REVIVE }, { 4, "three-paradise", MODES.PARADISE_COIN } }) do
      H.assert_fields(lp(sim), { gold_beans = kp, paradise_coins = cp })
      assert.are.same(ALL_MODES, lp(sim).revive.available_modes)
      cmd_step(sim, H.choose_revive_message(sc[1], sc[2], sc[3]), dt + 1)
      sim:drain_events()
      dt = dt + 1 + PROT_TICKS
      H.step_to(sim, dt)
      sim:drain_events()
      assert.are.equal(idx, lp(sim).session_revive_count)
    end
    H.assert_fields(lp(sim), { paradise_coins = cp, session_revive_count = 2, lifetime_revive_count = 2 })
    assert.are.same(ALL_MODES, lp(sim).revive.available_modes)
    H.step_until_revive(sim, "acc-1")
    H.assert_fields(lp(sim), { session_revive_count = 3, lifetime_revive_count = 3 })
    local evs = sim:drain_events()
    assert.is_true(#evs == 2 and evs[2].board == Protocol.LEADERBOARD_BOARDS.REVIVES)
    H.assert_fields(evs[1], { mode = MODES.FREE, session_revive_count = 3, lifetime_revive_count = 3 })
  end)

  it("账号档案重载更新减时卡等级后实时重算倒计时，流式快照线格式与选色边界保持一致", function()
    local sim = Core.Simulation.new({ rng = H.wall_spawn_rng() })
    local function set_card(lv, tot, rem)
      assert.is_true(sim:set_account_context("acc-1", { permanent_levels = { REVIVE_TIME_CARD = lv } }))
      if tot ~= nil then H.assert_fields(lp(sim).revive, { total_ticks = tot, remaining_ticks = rem }) end
    end
    cmd_step(sim, H.enter_message(1, "enter-1"), SPAWN_TICK)
    set_card(0)
    assert.is_nil(lp(sim))
    cmd_step(sim, H.choose_revive_message(2, "revive-before-color", MODES.KEEP_REVIVE), 2)
    H.assert_fields(sim:drain_command_results()[1], { ok = false, reason = Protocol.REJECTION_REASONS.INVALID_STATE })
    cmd_step(sim, H.select_color_message(3, "color-1", 5), 3)
    local spawned, dt = sim:snapshot("acc-1").snakes[1], 3 + PROT_TICKS
    cmd_step(sim, H.select_color_message(4, "color-alive-dup", 9), 4)
    H.assert_fields(sim:snapshot("acc-1").snakes[1], { color_index = 5, entity_id = spawned.entity_id })
    H.step_to(sim, dt)
    sim:drain_events()
    H.assert_fields(lp(sim).revive, { total_ticks = 240, remaining_ticks = 240 })
    H.step_many(sim, 60)
    cmd_step(sim, H.select_color_message(5, "color-waiting-dup", 11), dt + 61)
    assert.is_true(#sim:snapshot("acc-1").snakes == 0 and lp(sim).revive.remaining_ticks == 179)

    set_card(1, 90, 29)
    local dec = assert(Protocol.decode(sim:write_snapshot_wire(1, "acc-1", Protocol.SnapshotEncoder.new())))
    assert.are.equal(spawned.entity_id, dec.local_player.entity_id)
    H.assert_fields(dec.local_player.revive, {
      total_ticks = 90, remaining_ticks = 29, available_modes = lp(sim).revive.available_modes,
    })
    H.step_many(sim, 27)
    cmd_step(sim, H.choose_revive_message(6, "free-early-after-reload", MODES.FREE), dt + 89)
    assert.is_true(lp(sim).revive.remaining_ticks == 1 and #sim:snapshot("acc-1").snakes == 0)
    sim:drain_command_results()
    assert.are.equal(dt + 90, sim:step())
    assert.are.equal(5, sim:snapshot("acc-1").snakes[1].color_index)
    H.assert_fields(lp(sim), { revive = H.NIL, session_revive_count = 1 })
    sim:drain_events()
    local dt2 = dt + 90 + PROT_TICKS
    H.step_to(sim, dt2)
    sim:drain_events()
    assert.are.equal(150, lp(sim).revive.total_ticks)
    H.step_many(sim, 30)
    assert.are.equal(120, lp(sim).revive.remaining_ticks)
    set_card(2, 30, 0)
    assert.are.equal(dt2 + 31, sim:step())
    assert.are.equal(1, #sim:snapshot("acc-1").snakes)
    H.assert_fields(lp(sim), { revive = H.NIL, session_revive_count = 2 })
  end)
end)
