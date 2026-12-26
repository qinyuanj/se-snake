local Core = require("tests.support.player_core")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local H = require("tests.support.arena_test_helpers")

local Config, Formulas = Kernel.Config, Kernel.Formulas
local FIXED_SEED, OFFSET_M, NAT_TICK = 20261220, 0.3, H.NATURAL_SPAWN_INTERVAL_TICKS
local MAX_TIERS, PK = Config.ATTRIBUTES.SPEED.MAX_BASE_TIERS, Protocol.PICKUP_KINDS
local ORIGIN = { account_id = "acc-1", x_m = 0, y_m = 0, heading_rad = 0, color_index = 5 }

local function step_for(tier)
  return Formulas.effectiveSpeedMps(tier, 0, false, false, false) / Config.TICK_RATE
end

local function spawn_one(sim, acc, levels)
  return H.spawn_all(sim, { { account_id = acc, color_index = 5 } }, levels and { [acc] = levels } or nil).snakes[1]
end

local function make_sim(pickups, levels, rng_opts)
  local sim = Core.Simulation.new({ rng = H.build_rng({ ORIGIN }, pickups, rng_opts) })
  return sim, spawn_one(sim, "acc-1", levels)
end

local function assert_tiers(snake, sp, sz, mg, sc, zc, mc)
  H.assert_fields(snake, {
    attributes = { speed_tier = sp, size_tier = sz, magnet_tier = mg },
    stat_pickup_counts = { speed = sc or 0, size = zc or 0, magnet = mc or 0 },
  })
end

local function assert_pickup_ev(ev, kind, count, pickup_id)
  local expected = {
    event_type = Protocol.EVENT_TYPES.PICKUP, pickup_kind = kind, score_delta = 0, stat_pickup_count = count,
  }
  if pickup_id ~= nil then
    expected.pickup_id = pickup_id
  end
  H.assert_fields(ev, expected)
end

describe("server.arena 公开门面：StatPickup 与三层属性上限", function()
  it("账号会话永久等级默认 0，注入后出生快照反映有效档位且不计入局内拾取计数", function()
    assert_tiers(spawn_one(Core.Simulation.new({ seed = FIXED_SEED }), "acc-default"), 0, 0, 0)
    local inj = spawn_one(
      Core.Simulation.new({ seed = FIXED_SEED }), "acc-injected", { SPEED = 10, SIZE = 5, MAGNET = 4 }
    )
    assert_tiers(inj, 10, 5, 4)
  end)

  it("永久等级注入拒绝非法账号、非法字段与越界档位，且失败时不产生部分写入", function()
    for _, case in ipairs({
      { "", { SPEED = 1 } }, { "acc-1", "not-a-table" }, { "acc-1", { UNKNOWN = 1 } },
      { "acc-1", { SPEED = -1 } }, { "acc-1", { SPEED = MAX_TIERS + 1 } }, { "acc-1", { SPEED = 1.5 } },
      { "acc-1", { SPEED = "1" } }, { "acc-1", { SPEED = math.huge } }, { "acc-1", { SPEED = 0 / 0 } },
      { "acc-1", { SPEED = 3, MAGNET = -1 } },
    }) do
      local sim = Core.Simulation.new({ seed = FIXED_SEED })
      local ok, err = sim:set_account_context(case[1], { permanent_levels = case[2] })
      assert.is_false(ok)
      assert.is_string(err)
      assert_tiers(spawn_one(sim, "acc-1"), 0, 0, 0)
    end
  end)

  it("会话永久等级在出生时决定有效速度、间距、碰撞范围与吸收半径", function()
    local sim = Core.Simulation.new({ seed = FIXED_SEED })
    local born = spawn_one(sim, "acc-1", { SPEED = 10, SIZE = 5, MAGNET = 4 })
    local h, step_m, spacing = born.heading_rad, step_for(10), Formulas.effectiveFollowSpacingM(5, 0, false)
    assert.are.equal(2, sim:step())
    local moved = sim:snapshot().snakes[1]
    assert_tiers(moved, 10, 5, 4)
    H.assert_fields(moved, {
      x_m = H.near(born.x_m + math.cos(h) * step_m), y_m = H.near(born.y_m + math.sin(h) * step_m),
    })
    H.assert_fields(moved.segments[1], {
      x_m = H.near(moved.x_m - math.cos(h) * spacing), y_m = H.near(moved.y_m - math.sin(h) * spacing),
    })
  end)

  for _, spec in ipairs({
    { "SpeedPickup 提升速度档位并写入快照与拾取事件，下一 tick 按新速度移动", PK.SPEED_PICKUP, { OFFSET_M },
      function(i, s, sim)
        assert_tiers(s, i, 0, 0, i, 0, 0)
        H.step_to(sim, NAT_TICK + 2)
        local step1 = step_for(1)
        H.assert_fields(sim:snapshot().snakes[1], {
          x_m = H.near(s.x_m + math.cos(s.heading_rad) * step1),
          y_m = H.near(s.y_m + math.sin(s.heading_rad) * step1),
        })
      end },
    { "SizePickup 提升体型并即时同步跟随间距与蛇头蛇身碰撞半径", PK.SIZE_PICKUP, { OFFSET_M, 0.53 },
      function(i, s)
        assert_tiers(s, 0, i, 0, 0, i, 0)
        H.assert_fields(s.segments[1], {
          x_m = H.near(s.x_m - Formulas.effectiveFollowSpacingM(i, 0, false)), y_m = H.near(s.y_m),
        })
      end },
    { "MagnetPickup 提升吸收半径并使碰撞范围外的前方道具可被吸附拾取", PK.MAGNET_PICKUP,
      { OFFSET_M, OFFSET_M, 0.8 }, function(i, s) assert_tiers(s, 0, 0, i, 0, 0, i) end },
  }) do
    it(spec[1], function()
      local pickups, kind, offsets = {}, spec[2], spec[3]
      for i, off in ipairs(offsets) do
        pickups[i] = { roll = H.roll_for_pickup(kind), x_m = NAT_TICK * i * H.BASE_STEP_M + off, y_m = 0 }
      end
      local sim = make_sim(pickups)
      for i = 1, #offsets do
        local tick, spawned_id = NAT_TICK * i, nil
        if i == #offsets then
          H.step_to(sim, tick)
          assert.are.equal(1, #sim:snapshot().pickups)
          assert.are.equal(kind, sim:snapshot().pickups[1].pickup_kind)
          spawned_id = sim:snapshot().pickups[1].entity_id
        end
        H.step_to(sim, tick + 1)
        local snap = sim:snapshot()
        if i == #offsets then
          assert.are.same({}, snap.pickups)
        end
        assert.are.equal(Config.SCORE.INITIAL, snap.snakes[1].score)
        local ev = sim:drain_events()
        assert.are.equal(1, #ev)
        assert_pickup_ev(ev[1], kind, i, spawned_id)
        spec[4](i, snap.snakes[1], sim)
      end
    end)
  end

  it("永久与局内共用 30 档上限：达上限后继续拾取仍消耗但计数不产生隐藏叠层", function()
    local pstep, cstep = step_for(MAX_TIERS - 1), step_for(MAX_TIERS)
    local x2 = NAT_TICK * pstep + NAT_TICK * cstep
    local sim = make_sim({
      [1] = { roll = H.ROLLS.SPEED_PICKUP, x_m = NAT_TICK * pstep + OFFSET_M, y_m = 0 },
      [2] = { roll = H.ROLLS.SPEED_PICKUP, x_m = x2 + OFFSET_M, y_m = 0 },
    }, { SPEED = MAX_TIERS - 1 })
    H.step_to(sim, NAT_TICK + 1)
    assert_tiers(sim:snapshot().snakes[1], MAX_TIERS, 0, 0, 1, 0, 0)
    assert.are.equal(1, sim:drain_events()[1].stat_pickup_count)
    H.step_to(sim, NAT_TICK * 2)
    assert.are.equal(1, #sim:snapshot().pickups)
    H.step_to(sim, NAT_TICK * 2 + 1)
    local snap = sim:snapshot()
    assert.are.same({}, snap.pickups)
    assert_tiers(snap.snakes[1], MAX_TIERS, 0, 0, 1, 0, 0)
    H.assert_fields(snap.snakes[1], { x_m = H.near(x2), score = Config.SCORE.INITIAL })
    local ev = sim:drain_events()
    assert.are.equal(1, #ev)
    assert_pickup_ev(ev[1], PK.SPEED_PICKUP, 1)
  end)

  it("三项永久等级满 30 档时继续拾取仍被消耗且档位与计数保持上限", function()
    local step_m, kinds, pickups = step_for(MAX_TIERS), { PK.SPEED_PICKUP, PK.SIZE_PICKUP, PK.MAGNET_PICKUP }, {}
    for i, kind in ipairs(kinds) do
      pickups[i] = { roll = H.roll_for_pickup(kind), x_m = NAT_TICK * i * step_m + OFFSET_M, y_m = 0 }
    end
    local sim = make_sim(pickups, { SPEED = MAX_TIERS, SIZE = MAX_TIERS, MAGNET = MAX_TIERS })
    H.step_to(sim, NAT_TICK * 3 + 1)
    local snap = sim:snapshot()
    assert.are.same({}, snap.pickups)
    local s = snap.snakes[1]
    assert.are.equal(Config.SCORE.INITIAL, s.score)
    assert_tiers(s, MAX_TIERS, MAX_TIERS, MAX_TIERS)
    assert.is_near(s.x_m - Formulas.effectiveFollowSpacingM(MAX_TIERS, 0, false), s.segments[1].x_m, 1e-9)
    local ev = sim:drain_events()
    assert.are.equal(#kinds, #ev)
    for i, kind in ipairs(kinds) do
      assert_pickup_ev(ev[i], kind, 0)
    end
  end)

  it("复活重置局内拾取计数但保留账号会话永久等级", function()
    local pstep = step_for(5)
    local sim = make_sim(
      { [1] = { roll = H.ROLLS.SPEED_PICKUP, x_m = NAT_TICK * pstep + OFFSET_M, y_m = 0 } },
      { SPEED = 5, SIZE = 2, MAGNET = 3, REVIVE_TIME_CARD = 12 },
      { unit_default = 0.0 }
    )
    H.step_to(sim, NAT_TICK + 1)
    assert_tiers(sim:snapshot().snakes[1], 6, 2, 3, 1, 0, 0)
    while #sim:snapshot().snakes > 0 do
      sim:step()
    end
    H.step_until_revive(sim, "acc-1")
    local rev = sim:snapshot().snakes[1]
    assert.are.equal(Formulas.initialScore(0), rev.score)
    assert_tiers(rev, 5, 2, 3)
    local rx, ry, rh = rev.x_m, rev.y_m, rev.heading_rad
    sim:step()
    local moved = sim:snapshot().snakes[1]
    H.assert_fields(moved, { x_m = H.near(rx + math.cos(rh) * pstep), y_m = H.near(ry + math.sin(rh) * pstep) })
    local sp2 = Formulas.effectiveFollowSpacingM(2, 0, false)
    assert.is_near(moved.x_m - math.cos(rh) * sp2, moved.segments[1].x_m, 1e-9)
  end)
end)
