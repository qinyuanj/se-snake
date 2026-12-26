local Core = require("server.arena.api")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local H = require("tests.support.arena_test_helpers")

local Config = Kernel.Config
local SKILLS, KINDS, EVENTS = Protocol.SKILLS, Protocol.PICKUP_KINDS, Protocol.EVENT_TYPES
local PLACED, DEATH_CAUSES = Protocol.PLACED_KINDS, Protocol.DEATH_CAUSES
local ROLLS, near, assert_fields = H.ROLLS, H.near, H.assert_fields

local NAT_INT, BASE_RADIUS_M = H.NATURAL_SPAWN_INTERVAL_TICKS, Config.SNAKE.BASE_COLLISION_RADIUS_M
local HALF_W, HALF_H = Config.ARENA.WIDTH_M / 2, Config.ARENA.HEIGHT_M / 2
local PLACE_BEHIND_M = Config.SKILLS.DisguiseMine.PLACE_BEHIND_M
local DURATION_TICKS = assert(math.tointeger(Config.SKILLS.DisguiseMine.DURATION_S * H.TICK_RATE))
local CASTER = { account_id = "acc-caster", x_m = 0, y_m = 0, heading_rad = 0 }

local function step_to(sim, tick)
  assert.are.equal(tick, H.step_to(sim, tick))
end

local function cast_at(sim, acc, seq, skill, tick)
  assert.is_true(H.submit_cast(sim, acc, seq, skill, tick, acc .. ":cast:" .. tostring(tick)))
  step_to(sim, tick)
end

local function stage_mine(spawns, opts)
  opts = opts or {}
  return H.stage_skill_cast(Core.Simulation.new, {
    spawns = spawns, skill = SKILLS.DISGUISE_MINE, caster_account = opts.caster_account or "acc-caster",
    pickups = opts.pickups, permanent_levels = opts.permanent_levels,
    sim_options = { npc_enabled = false }, cast = opts.cast, cast_tick = opts.cast_tick,
  })
end

local function orbit_to(sim, acc, tx, ty, max_ticks, seq)
  local tick = sim:snapshot().tick
  for i = 1, max_ticks do
    local s = H.find_snake(sim:snapshot(), acc)
    if s == nil or H.distance_between(s.x_m, s.y_m, tx, ty) <= BASE_RADIUS_M then return s end
    H.steer_to(sim, acc, tx, ty, tick + 1, seq + i)
    tick = sim:step()
  end
  return H.find_snake(sim:snapshot(), acc)
end

describe("server.arena 公开门面：DisguiseMine 伪装地雷", function()
  it("释放在蛇头身后 2 m，输出 Food5 伪装字段，1800 tick 到期并产出协议事件", function()
    local sim, ctx = stage_mine({ CASTER })
    local pre, snap = ctx.holding, ctx.snapshot
    local caster, mine = H.find_snake(snap, "acc-caster"), snap.placed[1]
    assert.is_true(DURATION_TICKS == 1800 and mine.disguise_as == Config.SKILLS.DisguiseMine.DISGUISE_AS)
    assert.is_true(caster.held_skill == nil and math.type(mine.remaining_ticks) == "integer")
    assert.is_true(mine.entity_id >= Protocol.LIMITS.MIN_ENTITY_ID)
    assert_fields(mine, {
      kind = PLACED.DISGUISE_MINE, disguise_as = "Food5", owner_id = caster.entity_id,
      color_index = caster.color_index, radius_m = 0, remaining_ticks = DURATION_TICKS, activation_ticks = 0,
      x_m = near(pre.x_m - math.cos(pre.heading_rad) * PLACE_BEHIND_M),
      y_m = near(pre.y_m - math.sin(pre.heading_rad) * PLACE_BEHIND_M),
    })
    assert_fields(ctx.events[1], {
      event_type = EVENTS.SKILL_CAST, tick = ctx.cast_tick, entity_id = caster.entity_id,
      skill = SKILLS.DISGUISE_MINE, x_m = pre.x_m, y_m = pre.y_m, heading_rad = pre.heading_rad,
      target_x_m = mine.x_m, target_y_m = mine.y_m, radius_m = 0, duration_ticks = DURATION_TICKS,
    })
    assert.are.same(ctx.events, H.round_trip_events(ctx.events, 1))
    assert_fields(H.round_trip_snapshot(snap, 2).placed[1], {
      kind = PLACED.DISGUISE_MINE, disguise_as = "Food5", remaining_ticks = DURATION_TICKS,
    })

    step_to(sim, ctx.cast_tick + DURATION_TICKS - 1)
    assert.are.equal(1, sim:snapshot().placed[1].remaining_ticks)
    sim:drain_events()
    step_to(sim, ctx.cast_tick + DURATION_TICKS)
    assert.are.equal(0, #sim:snapshot().placed)
    local exp = sim:drain_events()
    assert_fields(exp[1], {
      event_type = EVENTS.SKILL_EXPIRE, tick = ctx.cast_tick + DURATION_TICKS,
      entity_id = mine.entity_id, skill = SKILLS.DISGUISE_MINE, x_m = mine.x_m, y_m = mine.y_m,
    })
    assert.are.same(exp, H.round_trip_events(exp, 3))
  end)

  it("部署坐标随朝向取反并在边界处钳制至战场内", function()
    local _, ctx1 = stage_mine({ { account_id = "acc-caster", x_m = 0, y_m = 0, heading_rad = math.pi / 2 } })
    assert_fields(ctx1.snapshot.placed[1], {
      x_m = near(ctx1.holding.x_m), y_m = near(ctx1.holding.y_m - PLACE_BEHIND_M),
    })

    -- 出生保护期内贴墙滑行至 x = -99.5，转向 +X 后释放，身后 2 m 越界应钳制至 -100。
    local edge = { account_id = "acc-caster", x_m = -90, y_m = 0, heading_rad = math.pi }
    local sim = stage_mine({ edge }, { cast = false })
    step_to(sim, 35)
    local wall = H.find_snake(sim:snapshot(), "acc-caster")
    assert.is_true(wall.buffs.protection_ticks > 0 and wall.held_skill == SKILLS.DISGUISE_MINE)
    assert.is_near(-HALF_W + BASE_RADIUS_M, wall.x_m, H.EPSILON)
    for tick = 36, 46 do
      assert.is_true(sim:submit("acc-caster", H.direction_message(tick, 1, 0), tick))
      assert.are.equal(tick, sim:step())
    end
    local pre = H.find_snake(sim:snapshot(), "acc-caster")
    assert.is_true(pre.x_m - math.cos(pre.heading_rad) * PLACE_BEHIND_M < -HALF_W)
    cast_at(sim, "acc-caster", 100, SKILLS.DISGUISE_MINE, 47)
    local mine = sim:snapshot().placed[1]
    assert.is_near(-HALF_W, mine.x_m, H.EPSILON)
    assert.is_true(mine.y_m >= -HALF_H and mine.y_m <= HALF_H)
  end)

  it("敌方蛇头直接触碰引爆并击杀，记录归属并走统一死亡与掉落结算", function()
    local sim, ctx = stage_mine({ CASTER, { account_id = "acc-enemy", x_m = -32, y_m = 0, heading_rad = 0 } })
    local mine = ctx.snapshot.placed[1]
    assert_fields(mine, { x_m = near(0), y_m = near(0) })
    step_to(sim, 95)
    local pre = H.find_snake(sim:snapshot(), "acc-enemy")
    assert.is_true(pre.buffs.protection_ticks == 0 and math.abs(pre.x_m - mine.x_m) > BASE_RADIUS_M)
    sim:drain_events()
    step_to(sim, 96)
    local after = sim:snapshot("acc-enemy")
    assert.is_true(H.find_snake(after, "acc-enemy") == nil and #after.placed == 0)
    assert.is_true(after.local_player.account_id == "acc-enemy" and after.local_player.revive ~= nil)
    local drops, evs = H.drops_in_snapshot(after), sim:drain_events()
    assert.is_true(#drops == 1 and drops[1].pickup_kind == KINDS.FOOD10 and #evs == 5)
    assert_fields(evs[1], {
      event_type = EVENTS.SKILL_HIT, tick = 96, entity_id = ctx.holding.entity_id, victim_id = pre.entity_id,
      skill = SKILLS.DISGUISE_MINE, x_m = mine.x_m, y_m = mine.y_m, score_delta = -pre.score,
    })
    assert_fields(evs[2], {
      event_type = EVENTS.DEATH, entity_id = pre.entity_id,
      cause = DEATH_CAUSES.DISGUISE_MINE, killer_id = ctx.holding.entity_id,
    })
    assert_fields(evs[3], {
      event_type = EVENTS.KILL, tick = 96, killer_id = ctx.holding.entity_id,
      victim_id = pre.entity_id, cause = DEATH_CAUSES.DISGUISE_MINE,
    })
    assert_fields(evs[4], {
      event_type = EVENTS.LEADERBOARD_DELTA, board = Protocol.LEADERBOARD_BOARDS.KILLS,
      account_id = "acc-caster", delta = 1,
    })
    assert_fields(evs[5], { event_type = EVENTS.DROP, pickup_id = drops[1].entity_id })
    assert.are.same(evs, H.round_trip_events(evs, 1))
  end)

  local enemy_bell = { account_id = "acc-enemy", x_m = -32, y_m = 0, heading_rad = 0 }
  for _, case in ipairs({
    {
      name = "己方蛇头穿过自身地雷无效果且地雷保留",
      spawns = { CASTER },
      check = function(sim, mine)
        step_to(sim, 91)
        assert.are.equal(0, H.find_snake(sim:snapshot(), "acc-caster").buffs.protection_ticks)
        local crossed = orbit_to(sim, "acc-caster", mine.x_m, mine.y_m, 120, 100)
        assert.is_true(crossed ~= nil and H.distance_between(crossed, mine) <= BASE_RADIUS_M)
      end,
    },
    {
      name = "出生保护穿过与未保护蛇身扫过均不引爆地雷",
      spawns = { CASTER, { account_id = "acc-enemy", x_m = -28, y_m = 0, heading_rad = 0 } },
      opts = { permanent_levels = { ["acc-enemy"] = { SNAKE_BODY = 5 } } },
      check = function(sim, mine)
        step_to(sim, 85)
        local on_mine = H.find_snake(sim:snapshot(), "acc-enemy")
        assert.is_true(on_mine.buffs.protection_ticks > 0)
        assert_fields(on_mine, { x_m = near(mine.x_m), y_m = near(mine.y_m) })
        step_to(sim, 93)
        local sw, hit = H.find_snake(sim:snapshot(), "acc-enemy"), false
        assert.is_true(sw.buffs.protection_ticks == 0 and math.abs(sw.x_m - mine.x_m) > BASE_RADIUS_M)
        for _, seg in ipairs(sw.segments) do
          if H.distance_between(seg, mine) <= 0.5 then hit = true end
        end
        assert.is_true(hit)
        step_to(sim, 105)
        assert.is_not_nil(H.find_snake(sim:snapshot(), "acc-enemy"))
      end,
    },
    {
      name = "金钟罩目标安全穿过地雷且不引爆",
      spawns = { CASTER, enemy_bell },
      opts = { pickups = { [2] = { roll = ROLLS.GOLDEN_BELL, at_spawn = enemy_bell } } },
      check = function(sim, mine)
        step_to(sim, NAT_INT * 2 + 1)
        cast_at(sim, "acc-enemy", 3, SKILLS.GOLDEN_BELL, NAT_INT * 2 + 2)
        sim:drain_events()
        step_to(sim, 96)
        local g = H.find_snake(sim:snapshot(), "acc-enemy")
        assert.is_true(g.buffs.protection_ticks == 0 and g.buffs.golden_bell_ticks > 0)
        assert.is_true(H.distance_between(g, mine) <= BASE_RADIUS_M)
      end,
    },
  }) do
    it(case.name, function()
      local sim, ctx = stage_mine(case.spawns, case.opts)
      local mine = ctx.snapshot.placed[1]
      case.check(sim, mine)
      local snap = sim:snapshot()
      assert.is_true(#snap.placed == 1 and snap.placed[1].entity_id == mine.entity_id)
      assert.are.same({}, sim:drain_events())
    end)
  end

  it("已放置地雷不受最大吸收与 Vacuum 牵引，同位置真 Food5 正常被吸走", function()
    local enemy = { account_id = "acc-enemy", x_m = -40, y_m = 0, heading_rad = 0 }
    local pickups = { [2] = { roll = ROLLS.VACUUM, at_spawn = enemy }, [8] = { roll = ROLLS.FOOD5, x_m = 0, y_m = 0 } }
    for idx = 3, 7 do pickups[idx] = { roll = ROLLS.FOOD1, x_m = -80, y_m = 80 } end
    local sim = stage_mine({ CASTER, enemy }, {
      pickups = pickups, permanent_levels = { ["acc-enemy"] = { MAGNET = Config.ATTRIBUTES.MAGNET.MAX_BASE_TIERS } },
    })
    step_to(sim, NAT_INT * 2 + 1)
    cast_at(sim, "acc-enemy", 3, SKILLS.VACUUM, NAT_INT * 2 + 2)
    step_to(sim, 48)
    local before, food5 = sim:snapshot(), nil
    for _, p in ipairs(before.pickups) do
      if p.pickup_kind == KINDS.FOOD5 then food5 = p end
    end
    local eb = H.find_snake(before, "acc-enemy")
    assert.is_near(0, food5.x_m, H.EPSILON)
    assert.is_near(0, before.placed[1].x_m, H.EPSILON)
    assert.is_true(eb.buffs.vacuum_ticks > 0 and math.abs(food5.x_m - eb.x_m) <= 25.0)
    step_to(sim, 55)
    assert.is_true(H.find_pickup(sim:snapshot(), food5.entity_id).x_m < -4.0)
    assert_fields(sim:snapshot().placed[1], { x_m = near(0), y_m = near(0) })
  end)

  local function deploy_caster_mines(sim, from_idx, to_idx, seq_off)
    local ids, pos = {}, {}
    for idx = from_idx, to_idx do
      step_to(sim, idx * NAT_INT + 1)
      cast_at(sim, "acc-caster", idx + seq_off, SKILLS.DISGUISE_MINE, idx * NAT_INT + 2)
      local p = sim:snapshot().placed
      assert.are.equal(idx, #p)
      ids[#ids + 1], pos[#pos + 1] = p[#p].entity_id, { x_m = p[#p].x_m, y_m = p[#p].y_m }
    end
    return ids, pos
  end

  it("单人同时上限 5 颗，第 6 颗替换最早一颗且不影响其他玩家地雷", function()
    local other, pickups = { account_id = "acc-other", x_m = 0, y_m = 40, heading_rad = 0 }, {}
    for i = 2, 7 do pickups[i] = { roll = ROLLS.DISGUISE_MINE, at_spawn = CASTER } end
    local sim, ctx = stage_mine({ other, CASTER }, { caster_account = "acc-other", pickups = pickups })
    local other_id, ids, pos = ctx.snapshot.placed[1].entity_id, deploy_caster_mines(sim, 2, 6, 2)
    local sixth_ct = 7 * NAT_INT + 2
    step_to(sim, sixth_ct - 1)
    sim:drain_events()
    cast_at(sim, "acc-caster", 9, SKILLS.DISGUISE_MINE, sixth_ct)
    local p, evs = sim:snapshot().placed, sim:drain_events()
    assert.are.same({ other_id, ids[2], ids[3], ids[4], ids[5] }, {
      p[1].entity_id, p[2].entity_id, p[3].entity_id, p[4].entity_id, p[5].entity_id,
    })
    assert.is_true(#p == 6 and p[6].entity_id ~= ids[1] and evs[2].event_type == EVENTS.SKILL_CAST)
    assert_fields(evs[1], {
      event_type = EVENTS.SKILL_EXPIRE, tick = sixth_ct, entity_id = ids[1],
      skill = SKILLS.DISGUISE_MINE, x_m = pos[1].x_m, y_m = pos[1].y_m,
    })
    assert.are.same(evs, H.round_trip_events(evs, 1))
  end)

  it("释放者阵亡后地雷留场并正确归属击杀，离房时清理其全部地雷", function()
    local sim1, ctx1 = stage_mine({
      CASTER,
      { account_id = "acc-killer", x_m = 60, y_m = 0, heading_rad = math.pi },
      { account_id = "acc-enemy", x_m = -36, y_m = 0, heading_rad = 0 },
    })
    step_to(sim1, 92)
    assert.is_true(H.find_snake(sim1:snapshot(), "acc-caster") == nil)
    assert.are.equal(ctx1.snapshot.placed[1].entity_id, sim1:snapshot().placed[1].entity_id)
    sim1:drain_events()
    step_to(sim1, 112)
    assert.is_true(H.find_snake(sim1:snapshot(), "acc-enemy") == nil and #sim1:snapshot().placed == 0)
    local evs = sim1:drain_events()
    assert_fields(H.events_of_type(evs, EVENTS.KILL)[1], {
      killer_id = ctx1.holding.entity_id, cause = DEATH_CAUSES.DISGUISE_MINE,
    })
    assert_fields(H.events_of_type(evs, EVENTS.LEADERBOARD_DELTA)[1], { account_id = "acc-caster", delta = 1 })

    local other = { account_id = "acc-other", x_m = 0, y_m = 40, heading_rad = 0 }
    local sim2, ctx2 = stage_mine({ other, CASTER }, {
      caster_account = "acc-other",
      pickups = {
        [2] = { roll = ROLLS.DISGUISE_MINE, at_spawn = CASTER },
        [3] = { roll = ROLLS.DISGUISE_MINE, at_spawn = CASTER },
      },
    })
    deploy_caster_mines(sim2, 2, 3, 1)
    assert.is_true(sim2:leave("acc-caster"))
    local after_leave = sim2:snapshot().placed
    assert.is_true(#after_leave == 1 and after_leave[1].entity_id == ctx2.snapshot.placed[1].entity_id)
  end)
end)
