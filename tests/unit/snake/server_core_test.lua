local Core = require("tests.support.player_core")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local FakeRng = require("tests.support.fake_rng")
local H = require("tests.support.arena_test_helpers")

local Config, Formulas = Kernel.Config, Kernel.Formulas
local FIXED_SEED, PROT_TICKS, CLEARANCE_M = 20261220, H.SPAWN_PROTECTION_TICKS, Config.SPAWN.SNAKE_CLEARANCE_M
local SAFE_X = Config.ARENA.WIDTH_M / 2 - Config.SPAWN.BOUNDARY_MARGIN_M
local SAFE_Y = Config.ARENA.HEIGHT_M / 2 - Config.SPAWN.BOUNDARY_MARGIN_M

local function assert_safe_bounds(s)
  assert.is_true(s.x_m >= -SAFE_X - 1e-9 and s.x_m <= SAFE_X + 1e-9)
  assert.is_true(s.y_m >= -SAFE_Y - 1e-9 and s.y_m <= SAFE_Y + 1e-9)
end

local function assert_clear_of(pos, other)
  assert.is_true(H.distance_between(pos.x_m, pos.y_m, other.x_m, other.y_m) >= CLEARANCE_M - 1e-9)
  for _, seg in ipairs(other.segments) do
    assert.is_true(H.distance_between(pos.x_m, pos.y_m, seg.x_m, seg.y_m) >= CLEARANCE_M - 1e-9)
  end
end

local function assert_empty_step(sim, tick)
  assert.are.equal(tick, sim:step())
  assert.are.same({ 0, {} }, { #sim:snapshot().snakes, sim:drain_events() })
end

local function spawn_pair(units, unit_default, levels)
  local sim = Core.Simulation.new({
    rng = FakeRng.new({ unit_values = units, unit_default = unit_default, int_default = 1 }),
    npc_enabled = false,
  })
  local specs = { { account_id = "acc-1", color_index = 1 }, { account_id = "acc-2", color_index = 2 } }
  local snap = H.spawn_all(sim, specs, levels)
  return snap.snakes[1], snap.snakes[2]
end

local function sub(sim, acc, msg, tick)
  assert.is_true(sim:submit(acc, msg, tick))
end

local function encode_snap(snap)
  return assert(Protocol.encode(Protocol.new_message(Protocol.MESSAGE_TYPES.SNAPSHOT, 1, snap)))
end

describe("server.arena 公开门面：权威模拟骨架", function()
  it("进入房间先安全等待，合法选色后才出生并产出出生事件", function()
    local sim = Core.Simulation.new({ seed = FIXED_SEED })
    assert.are.equal(0, sim:snapshot().tick)
    sub(sim, "acc-1", H.enter_message(1, "enter-1"), 1)
    assert_empty_step(sim, 1)
    sub(sim, "acc-1", H.select_color_message(2, "color-1", 5), 2)
    assert.are.equal(2, sim:step())

    local snap = sim:snapshot()
    H.assert_fields(snap, { tick = 2, pickups = {}, placed = {}, projectiles = {}, effects = {} })
    assert.are.equal(1, #snap.snakes)
    local s = snap.snakes[1]
    H.assert_fields(s, {
      entity_id = 1, kind = Protocol.ENTITY_KINDS.PLAYER, account_id = "acc-1",
      score = Config.SCORE.INITIAL, color_index = 5, leaving = false,
    })
    H.assert_fields(s.buffs, { protection_ticks = PROT_TICKS, mud_slowed = false })
    assert.are.same({ Formulas.initialScore(0), Formulas.segmentsFromScore(s.score) }, { s.score, #s.segments })
    assert_safe_bounds(s)
    assert.is_nil(sim:snapshot("acc-1").local_player.revive)
    assert.are.same({ {
      event_type = Protocol.EVENT_TYPES.SPAWN, tick = 2, entity_id = s.entity_id, kind = s.kind,
      account_id = s.account_id, color_index = s.color_index, x_m = s.x_m, y_m = s.y_m,
      heading_rad = s.heading_rad, protection_ticks = PROT_TICKS,
    } }, sim:drain_events())
    assert.are.same({}, sim:drain_events())
  end)

  it("未进房、未选色或非法颜色选择均被拒绝且不生成实体", function()
    local no_enter = Core.Simulation.new({ seed = FIXED_SEED })
    sub(no_enter, "acc-1", H.select_color_message(1, "color-no-enter", 3), 1)
    assert_empty_step(no_enter, 1)

    for _, color in ipairs({ Protocol.LIMITS.MIN_COLOR_INDEX - 1, Config.PALETTE.COLOR_COUNT + 1, 2.5, "3", false }) do
      local sim = Core.Simulation.new({ seed = FIXED_SEED })
      sub(sim, "acc-1", H.enter_message(1, "enter-bad"), 1)
      assert.are.equal(1, sim:step())
      local fields = color ~= false
        and { request_id = "color-bad", color_index = color }
        or { request_id = "color-bad" }
      sub(sim, "acc-1", Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, fields), 2)
      assert_empty_step(sim, 2)
    end
    for color = Protocol.LIMITS.MIN_COLOR_INDEX, Config.PALETTE.COLOR_COUNT do
      local sim = Core.Simulation.new({ seed = FIXED_SEED })
      assert.are.equal(color, H.spawn_all(sim, { { account_id = "acc-1", color_index = color } }).snakes[1].color_index)
    end

    local rec = Core.Simulation.new({ seed = FIXED_SEED })
    sub(rec, "acc-1", H.enter_message(1, "enter-r"), 1)
    assert.are.equal(1, rec:step())
    sub(rec, "acc-1", H.select_color_message(2, "bad-r", 0), 2)
    assert_empty_step(rec, 2)
    sub(rec, "acc-1", H.select_color_message(3, "ok-r", 6), 3)
    assert.are.equal(3, rec:step())
    assert.are.equal(6, rec:snapshot().snakes[1].color_index)

    local act = Core.Simulation.new({ seed = FIXED_SEED })
    H.spawn_all(act, { { account_id = "acc-1", color_index = 4 } })
    sub(act, "acc-1", H.select_color_message(3, "color-again", 9), 2)
    assert.are.equal(2, act:step())
    assert.are.same({ 4, {} }, { act:snapshot().snakes[1].color_index, act:drain_events() })
  end)

  it("安全出生点满足边界净空并避开全部蛇头蛇身阻挡点", function()
    local first, second = spawn_pair({
      0.5, H.unit_for_spawn_x(10), H.unit_for_spawn_y(10),
      0.5, H.unit_for_spawn_x(12), H.unit_for_spawn_y(10), H.unit_for_spawn_x(-30), H.unit_for_spawn_y(-30),
    }, 0.99)
    H.assert_fields(first, { x_m = H.near(10), y_m = H.near(10) })
    H.assert_fields(second, { x_m = H.near(-30), y_m = H.near(-30) })
    assert_safe_bounds(second)
    assert_clear_of(second, first)
  end)

  it("随机候选全部不可用时兜底选择安全区内的最远可用点", function()
    local first, second = spawn_pair({ 0.5, 0.5, 0.5, 0.5, 0.5, 0.5 }, 0.5)
    H.assert_fields(first, { x_m = H.near(0), y_m = H.near(0) })
    assert_safe_bounds(second)
    assert.is_near(SAFE_X, math.abs(second.x_m), 1e-6)
    assert.is_near(SAFE_Y, math.abs(second.y_m), 1e-6)
    assert.is_true(H.distance_between(first, second) >= H.distance_between(0, 0, SAFE_X, SAFE_Y) - 1e-6)
  end)

  it("安全出生点为初始蛇身节同时预留净空", function()
    local sz, cand1_x = 10, CLEARANCE_M + 0.4
    assert.is_true(Formulas.effectiveFollowSpacingM(sz, 0, false) > 0.5 and cand1_x - 2.0 < CLEARANCE_M)
    local _, second = spawn_pair(
      { 0.5, 0.5, 0.5, 0.5, H.unit_for_spawn_x(cand1_x), 0.5, H.unit_for_spawn_x(40), 0.5 },
      0.99, { ["acc-2"] = { SIZE = sz } }
    )
    H.assert_fields(second, { x_m = H.near(40, 1e-6), y_m = H.near(0, 1e-6) })
    for _, seg in ipairs(second.segments) do
      assert.is_true(H.distance_between(seg.x_m, seg.y_m, 0, 0) >= CLEARANCE_M)
    end
  end)

  it("连续出生点在固定种子下可复现且满足边界与所有存活蛇头蛇身净空", function()
    local function run(seed)
      local sim, specs = Core.Simulation.new({ seed = seed }), {}
      for i = 1, 100 do
        specs[i] = { account_id = "acc-" .. i, color_index = (i % Config.PALETTE.COLOR_COUNT) + 1 }
      end
      local snap = H.spawn_all(sim, specs)
      for i, s in ipairs(snap.snakes) do
        assert_safe_bounds(s)
        for j, o in ipairs(snap.snakes) do
          if i ~= j then
            assert_clear_of(s, o)
          end
        end
      end
      return snap
    end

    assert.are.same(run(FIXED_SEED), run(FIXED_SEED))
  end)

  it("出生保护为 3 秒整数 tick，逐 tick 递减并在到期后解除", function()
    local rng = FakeRng.new({
      unit_values = { 0.5, H.unit_for_spawn_x(SAFE_X - 3.0), 0.5 }, unit_default = 0.5, int_default = 1,
    })
    local sim = Core.Simulation.new({ rng = rng, npc_enabled = false })
    H.submit_spawns(sim, { { account_id = "acc-1", color_index = 3 } })
    assert.are.equal(1, sim:step())
    local pt = sim:snapshot().snakes[1].buffs.protection_ticks
    assert.are.same({ PROT_TICKS, "integer", PROT_TICKS },
      { pt, math.type(pt), sim:drain_events()[1].protection_ticks })
    for rem = PROT_TICKS - 1, 1, -1 do
      sim:step()
      assert.are.equal(rem, sim:snapshot().snakes[1].buffs.protection_ticks)
    end
    sim:step()
    if sim:snapshot().snakes[1] ~= nil then
      assert.are.equal(0, sim:snapshot().snakes[1].buffs.protection_ticks)
    end
    local death = nil
    for _ = 1, 20 do
      sim:step()
      local deaths = H.events_of_type(sim:drain_events(), Protocol.EVENT_TYPES.DEATH)
      if #deaths > 0 then
        death = deaths[1]
        break
      end
    end
    assert.are.equal(Protocol.DEATH_CAUSES.WALL, assert(death).cause)
  end)

  it("同一会话复活沿用已选配色，并在其他存活蛇净空之外重新出生", function()
    local rng = FakeRng.new({
      unit_values = { 0.5, 1.0, 0.5, 0.5, H.unit_for_spawn_x(-60), 0.5 }, unit_default = 0.0, int_default = 1,
    })
    local sim = Core.Simulation.new({ rng = rng })
    H.spawn_all(sim, { { account_id = "acc-1", color_index = 9 }, { account_id = "acc-2", color_index = 3 } })
    H.step_to(sim, 1 + PROT_TICKS)
    sim:drain_events()
    H.step_until_revive(sim, "acc-1")
    local rev, other = sim:snapshot().snakes[1], sim:snapshot().snakes[2]
    assert.are.same({ 9, PROT_TICKS }, { rev.color_index, rev.buffs.protection_ticks })
    assert_safe_bounds(rev)
    assert_clear_of(rev, other)
    assert.is_false(sim:leave("acc-unknown"))

    local w = Core.Simulation.new({ seed = FIXED_SEED })
    sub(w, "acc-wait", H.enter_message(1, "enter-wait"), 1)
    assert.are.equal(1, w:step())
    sub(w, "acc-wait", H.choose_revive_message(2, "free-wait"), 2)
    assert_empty_step(w, 2)
  end)

  it("生产构建下 GM 指令被忽略：不产出事件也不改变玩法状态", function()
    local sim = Core.Simulation.new({ seed = FIXED_SEED })
    H.submit_spawns(sim, { { account_id = "acc-1", color_index = 7 } })
    sub(sim, "acc-1", H.gm_message(3, "gm-1", "set_score", {
      target_id = 1, x_m = 12.5, y_m = -4.5, value = Config.SCORE.INITIAL, text = "GM",
    }), 1)
    assert.are.equal(1, sim:step())
    local ev = sim:drain_events()
    assert.are.same({ 1, Protocol.EVENT_TYPES.SPAWN, Config.SCORE.INITIAL },
      { #ev, ev[1].event_type, sim:snapshot().snakes[1].score })
  end)

  it("公开固定十阶段顺序且顺序表不可修改", function()
    local expected = {
      "commands", "movement", "absorption_pickup_growth", "entity_settlement",
      "collision_kill", "death_drop", "refresh", "npc", "timers", "snapshot_events",
    }
    assert.are.same(expected, Core.PHASES)
    assert.is_false(pcall(function() Core.PHASES[1] = "changed" end))
    assert.are.equal("commands", Core.PHASES[1])
    local pmap, pcnt = H.assert_read_only_pairs(Core.PHASES)
    assert.are.equal(#expected, pcnt)
    local indexed = {}
    for i, v in ipairs(Core.PHASES) do
      assert.are.equal(expected[i], pmap[i])
      indexed[i] = v
    end
    assert.are.same(expected, indexed)
  end)

  it("相同输入与种子产生完全一致的快照和事件序列，且整数 tick 不依赖浮点累加", function()
    local function run(seed)
      local sim = Core.Simulation.new({ seed = seed })
      H.submit_spawns(sim, { { account_id = "acc-1", color_index = 4 }, { account_id = "acc-2", color_index = 8 } })
      sub(sim, "acc-1", H.gm_message(3, "gm-1", "inspect", { target_id = 1 }), 2)
      local events, total = {}, Config.TICK_RATE * 2
      for _ = 1, total do
        assert.are.equal("integer", math.type(sim:step()))
        for _, ev in ipairs(sim:drain_events()) do
          events[#events + 1] = ev
        end
      end
      local snap = sim:snapshot()
      assert.are.same({ total, "integer" }, { snap.tick, math.type(snap.tick) })
      return snap, events
    end

    local sa, ea = run(FIXED_SEED)
    local sb, eb = run(FIXED_SEED)
    assert.are.same(ea, eb)
    assert.are.equal(2, #ea)
    assert.are.equal(encode_snap(sa), encode_snap(sb))
    assert.are_not.equal(encode_snap(sa), encode_snap(run(FIXED_SEED + 1)))
    assert.are.same({ 1, 2 }, { sa.snakes[1].entity_id, sa.snakes[2].entity_id })
  end)

  it("指令按绝对 tick 与提交顺序结算，并复用协议网关拒绝重复和过期请求", function()
    local sim = Core.Simulation.new({ seed = FIXED_SEED })
    sub(sim, "acc-1", H.enter_message(1, "enter-1"), 2)
    sub(sim, "acc-1", H.enter_message(1, "enter-1"), 2)
    sub(sim, "acc-1", H.select_color_message(2, "color-1", 5), 2)
    assert_empty_step(sim, 1)

    sub(sim, "acc-2", H.enter_message(1, "enter-2"))
    sub(sim, "acc-2", H.select_color_message(2, "color-2", 6))
    local past_ok, past_err = sim:submit("acc-3", H.enter_message(1, "enter-3"), 1)
    assert.is_true(past_ok == false and type(past_err) == "string")

    assert.are.equal(2, sim:step())
    local snap, ev = sim:snapshot(), sim:drain_events()
    H.assert_fields(snap.snakes[1], { account_id = "acc-1", entity_id = 1 })
    H.assert_fields(snap.snakes[2], { account_id = "acc-2", entity_id = 2 })
    assert.are.same({ 2, 2, 2 }, { #ev, ev[1].tick, ev[2].tick })

    for _, row in ipairs({ { 1, "gm-stale", 3 }, { 3, "gm-fresh", 4 } }) do
      sub(sim, "acc-1", H.gm_message(row[1], row[2], "inspect"), row[3])
      assert.are.equal(row[3], sim:step())
      assert.are.same({}, sim:drain_events())
    end
  end)

  it("公开快照为递归只读副本，事件与快照的外部修改不污染内部状态", function()
    local sim = Core.Simulation.new({ seed = FIXED_SEED })
    sub(sim, "acc-1", H.enter_message(1, "enter-1"))
    sub(sim, "acc-1", H.select_color_message(2, "color-1", 5))
    assert.are.equal(1, sim:step())

    local snap = sim:snapshot()
    local ox, oh = snap.snakes[1].x_m, snap.snakes[1].heading_rad
    for _, mutate in ipairs({
      function() snap.tick = 99 end,
      function() snap.snakes[1].score = 0 end,
      function() snap.snakes[1].attributes.speed_tier = 3 end,
      function() snap.snakes[1].segments[1].x_m = 0 end,
    }) do
      assert.is_false(pcall(mutate))
    end
    local fresh = sim:snapshot()
    H.assert_fields(fresh, { tick = 1 })
    H.assert_fields(fresh.snakes[1], { score = Config.SCORE.INITIAL, x_m = ox })
    assert.are.equal(0, fresh.snakes[1].attributes.speed_tier)

    local sfields, scnt = H.assert_read_only_pairs(snap)
    assert.are.equal(6, scnt)
    for _, f in ipairs({ "tick", "snakes", "pickups", "placed", "projectiles", "effects" }) do
      assert.are.equal(snap[f], assert(sfields[f]))
    end
    assert.are.equal(ox, H.assert_read_only_pairs(snap.snakes[1]).x_m)
    H.assert_read_only_pairs(snap.snakes[1].segments[1])
    assert.are.equal(0, H.assert_read_only_pairs(snap.snakes[1].attributes).speed_tier)
    assert.are.same({ speed_tier = 0, size_tier = 0, magnet_tier = 0 }, snap.snakes[1].attributes)

    local ev = sim:drain_events()
    ev[1].entity_id, ev[1].x_m = 999, -99
    sub(sim, "acc-2", H.enter_message(1, "enter-2"))
    sub(sim, "acc-2", H.select_color_message(2, "color-2", 6))
    assert.are.equal(2, sim:step())
    local nev = sim:drain_events()
    assert.are.equal(1, #nev)
    H.assert_fields(nev[1], { event_type = Protocol.EVENT_TYPES.SPAWN, entity_id = 2, account_id = "acc-2" })
    assert.are.equal(1, sim:snapshot().snakes[1].entity_id)
    assert.is_near(ox + math.cos(oh) * H.BASE_STEP_M, sim:snapshot().snakes[1].x_m, 1e-9)
  end)

  it("指令入队拒绝非法账号、非法消息与越界 tick", function()
    local sim = Core.Simulation.new({ seed = FIXED_SEED })
    local overlong = string.rep("a", Protocol.LIMITS.MAX_ACCOUNT_ID_BYTES + 1)
    for _, c in ipairs({
      { "", H.enter_message(1, "enter-empty") }, { overlong, H.enter_message(1, "enter-long") },
      { "acc-1", "not-a-message" },
      { "acc-1", H.enter_message(1, "enter-overflow"), Protocol.LIMITS.MAX_TICK + 1 },
    }) do
      local ok, err = sim:submit(c[1], c[2], c[3])
      assert.is_true(ok == false and type(err) == "string")
    end
  end)
end)
