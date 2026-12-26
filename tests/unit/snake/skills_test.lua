local Core = require("tests.support.player_core")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local FakeRng = require("tests.support.fake_rng")
local Helpers = require("tests.support.arena_test_helpers")

local Config = Kernel.Config
local Formulas = Kernel.Formulas

local UNIT_CENTER = 0.5
local SPAWN_TICK = Helpers.SPAWN_TICK
local FIRST_NATURAL_SPAWN_TICK = Helpers.NATURAL_SPAWN_INTERVAL_TICKS
local BASE_STEP_M = Helpers.BASE_STEP_M
local COLLISION_OFFSET_M = 0.3

local GOLDEN_BELL_ROLL = 901
local VACUUM_ROLL = 921
local SPEED_BOOTS_ROLL = 941
local GIANTIZE_ROLL = 961
local DISGUISE_MINE_ROLL = 981
local FOOD1_ROLL = 1

local unit_for_x = Helpers.unit_for_natural_x
local unit_for_y = Helpers.unit_for_natural_y
local safe_spawn_unit_for_x = Helpers.unit_for_spawn_x
local enter_message = Helpers.enter_message
local select_color_message = Helpers.select_color_message
local cast_skill_message = Helpers.cast_skill_message
local step_to = Helpers.step_to

local function spawn_snake(sim)
  assert.are.equal(true, sim:submit("acc-1", enter_message(1, "acc-1:enter"), SPAWN_TICK))
  assert.are.equal(true, sim:submit(
    "acc-1",
    select_color_message(2, "acc-1:color", 5),
    SPAWN_TICK
  ))
  assert.are.equal(SPAWN_TICK, sim:step())
  sim:drain_events()
  return sim:snapshot().snakes[1]
end

local function natural_spawn_values(heading_unit, x_units, y_units, rolls)
  local units = { heading_unit, UNIT_CENTER, UNIT_CENTER }
  for i = 1, #rolls do
    units[#units + 1] = x_units[i]
    units[#units + 1] = y_units[i]
  end
  return {
    int_values = rolls,
    int_default = FOOD1_ROLL,
    unit_values = units,
    unit_default = UNIT_CENTER,
  }
end

local function pickup_by_kind(snapshot, pickup_kind)
  for i = 1, #snapshot.pickups do
    local pickup = snapshot.pickups[i]
    if pickup.pickup_kind == pickup_kind then
      return pickup
    end
  end
  return nil
end

describe("server.arena 公开门面：技能持有与自身 Buff", function()
  it("贴脸拾取新技能替换旧技能且旧技能直接消失不掉落", function()
    local first_pickup_x_m = FIRST_NATURAL_SPAWN_TICK * BASE_STEP_M + COLLISION_OFFSET_M
    local second_spawn_tick = FIRST_NATURAL_SPAWN_TICK * 2
    local second_pickup_x_m = second_spawn_tick * BASE_STEP_M + COLLISION_OFFSET_M
    local rng = FakeRng.new(natural_spawn_values(
      UNIT_CENTER,
      { unit_for_x(first_pickup_x_m), unit_for_x(second_pickup_x_m) },
      { unit_for_y(0), unit_for_y(0) },
      { GOLDEN_BELL_ROLL, VACUUM_ROLL }
    ))
    local sim = Core.Simulation.new({ rng = rng })
    spawn_snake(sim)

    step_to(sim, FIRST_NATURAL_SPAWN_TICK + 1)
    local first_snapshot = sim:snapshot()
    local first = first_snapshot.snakes[1]
    assert.are.equal(Protocol.SKILLS.GOLDEN_BELL, first.held_skill)
    assert.are.equal(Config.SCORE.INITIAL, first.score)
    assert.are.same({}, first_snapshot.pickups)
    local first_events = sim:drain_events()
    assert.are.equal(1, #first_events)
    assert.are.equal(Protocol.EVENT_TYPES.PICKUP, first_events[1].event_type)
    assert.are.equal(Protocol.PICKUP_KINDS.GOLDEN_BELL, first_events[1].pickup_kind)
    assert.are.equal(0, first_events[1].score_delta)

    step_to(sim, second_spawn_tick)
    assert.are.equal(Protocol.PICKUP_KINDS.VACUUM, sim:snapshot().pickups[1].pickup_kind)
    step_to(sim, second_spawn_tick + 1)
    local snapshot = sim:snapshot()
    local snake = snapshot.snakes[1]
    assert.are.equal(Protocol.SKILLS.VACUUM, snake.held_skill)
    assert.are.equal(Config.SCORE.INITIAL, snake.score)
    assert.are.same({}, snapshot.pickups)
    local second_events = sim:drain_events()
    assert.are.equal(1, #second_events)
    assert.are.equal(Protocol.EVENT_TYPES.PICKUP, second_events[1].event_type)
    assert.are.equal(Protocol.PICKUP_KINDS.VACUUM, second_events[1].pickup_kind)
    assert.are.equal(0, second_events[1].score_delta)
  end)

  it("已持有时远程吸附不吸技能道具，且食物仍可被吸附拾取", function()
    local remote_speed_boots_x_m = 14.0
    local direct_golden_bell_x_m = FIRST_NATURAL_SPAWN_TICK * 2 * BASE_STEP_M
      + COLLISION_OFFSET_M
    local food_x_m = 9.0
    local rng = FakeRng.new(natural_spawn_values(
      UNIT_CENTER,
      {
        unit_for_x(remote_speed_boots_x_m),
        unit_for_x(direct_golden_bell_x_m),
        unit_for_x(food_x_m),
      },
      { unit_for_y(0), unit_for_y(0), unit_for_y(0) },
      { SPEED_BOOTS_ROLL, GOLDEN_BELL_ROLL, FOOD1_ROLL }
    ))
    local sim = Core.Simulation.new({ rng = rng })
    assert.is_true(sim:set_account_context("acc-1", { permanent_levels = { MAGNET = 30 } }))
    spawn_snake(sim)

    step_to(sim, FIRST_NATURAL_SPAWN_TICK * 2)
    local before_direct = sim:snapshot()
    local moving_speed_boots = pickup_by_kind(
      before_direct,
      Protocol.PICKUP_KINDS.SPEED_BOOTS
    )
    local golden_bell = pickup_by_kind(before_direct, Protocol.PICKUP_KINDS.GOLDEN_BELL)
    assert.is_not_nil(moving_speed_boots)
    assert.is_not_nil(golden_bell)
    assert.is_near(8.0, moving_speed_boots.x_m, 1e-9)

    step_to(sim, FIRST_NATURAL_SPAWN_TICK * 2 + 1)
    local after_direct = sim:snapshot()
    assert.are.equal(Protocol.SKILLS.GOLDEN_BELL, after_direct.snakes[1].held_skill)
    local stopped_speed_boots = pickup_by_kind(
      after_direct,
      Protocol.PICKUP_KINDS.SPEED_BOOTS
    )
    assert.is_not_nil(stopped_speed_boots)
    assert.is_near(8.0, stopped_speed_boots.x_m, 1e-9)
    sim:drain_events()

    step_to(sim, FIRST_NATURAL_SPAWN_TICK * 3)
    assert.is_not_nil(pickup_by_kind(sim:snapshot(), Protocol.PICKUP_KINDS.FOOD1))
    step_to(sim, FIRST_NATURAL_SPAWN_TICK * 3 + 3)
    local final = sim:snapshot()
    local snake = final.snakes[1]
    assert.are.equal(Protocol.SKILLS.GOLDEN_BELL, snake.held_skill)
    assert.are.equal(Config.SCORE.INITIAL + Config.FOOD.Food1.SCORE, snake.score)
    assert.is_nil(pickup_by_kind(final, Protocol.PICKUP_KINDS.FOOD1))
    local held_speed_boots = pickup_by_kind(final, Protocol.PICKUP_KINDS.SPEED_BOOTS)
    assert.is_not_nil(held_speed_boots)
    assert.is_near(8.0, held_speed_boots.x_m, 1e-9)
    local events = sim:drain_events()
    assert.are.equal(1, #events)
    assert.are.equal(Protocol.EVENT_TYPES.PICKUP, events[1].event_type)
    assert.are.equal(Protocol.PICKUP_KINDS.FOOD1, events[1].pickup_kind)
    assert.are.equal(Config.FOOD.Food1.SCORE, events[1].score_delta)
  end)

  it("持有 GoldenBell 技能道具时三种 STAT_PICKUPS 仍可远程吸附拾取且不吸其他技能", function()
    local spawn = { account_id = "acc-1", x_m = 0, y_m = 0, heading_rad = 0 }
    local function spawn_offset(tick, dx, dy)
      local x_m, y_m = Helpers.position_at_tick(spawn, tick)
      return x_m + dx, y_m + dy
    end
    local bell_x, bell_y = spawn_offset(7, 0.2, 0)
    -- 三个 STAT_PICKUPS 与负对照 InkBomb 均偏离蛇行进直线 y=0 三米（远大于 0.5 m 接触半径），
    -- 唯有远程磁吸才能拾取；InkBomb 为技能道具应原地不动。
    local speed_x, speed_y = spawn_offset(13, 3, 3)
    local size_x, size_y = spawn_offset(19, 3, 3)
    local magnet_x, magnet_y = spawn_offset(25, 3, 3)
    local ink_x, ink_y = spawn_offset(31, 4, 3)
    local sim = Core.Simulation.new({
      rng = Helpers.build_rng({ spawn }, {
        [1] = { roll = GOLDEN_BELL_ROLL, x_m = bell_x, y_m = bell_y },
        [2] = { roll = 651, x_m = speed_x, y_m = speed_y },
        [3] = { roll = 701, x_m = size_x, y_m = size_y },
        [4] = { roll = 751, x_m = magnet_x, y_m = magnet_y },
        [5] = { roll = 801, x_m = ink_x, y_m = ink_y },
      }, { unit_default = 0.0 }),
      npc_enabled = false,
    })
    Helpers.submit_spawns(sim, { spawn }, { ["acc-1"] = { MAGNET = 20 } })
    step_to(sim, 50)

    local snap = sim:snapshot()
    local snake = Helpers.find_snake(snap, "acc-1")
    assert.is_not_nil(snake)
    assert.are.equal(Protocol.SKILLS.GOLDEN_BELL, snake.held_skill)
    assert.are.equal(1, snake.stat_pickup_counts.speed)
    assert.are.equal(1, snake.stat_pickup_counts.size)
    assert.are.equal(1, snake.stat_pickup_counts.magnet)
    assert.is_nil(pickup_by_kind(snap, Protocol.PICKUP_KINDS.SPEED_PICKUP))
    assert.is_nil(pickup_by_kind(snap, Protocol.PICKUP_KINDS.SIZE_PICKUP))
    assert.is_nil(pickup_by_kind(snap, Protocol.PICKUP_KINDS.MAGNET_PICKUP))
    local ink = pickup_by_kind(snap, Protocol.PICKUP_KINDS.INK_BOMB)
    assert.is_not_nil(ink)
    assert.is_near(ink_x, ink.x_m, 1e-9)
    assert.is_near(ink_y, ink.y_m, 1e-9)
  end)

  it("满档磁铁叠加吸尘器后 25 m 有效半径内 24.9 m 可吸而外 25.1 m 不动的内外对照", function()
    local spawn = { account_id = "acc-v", x_m = 0, y_m = 0, heading_rad = 0 }
    local function pos_x(tick)
      local x_m = Helpers.position_at_tick(spawn, tick)
      return x_m
    end
    local bell_x = Helpers.position_at_tick(spawn, 7)
    local inner_x = pos_x(13) + 24.9
    local outer_x = pos_x(19) + 25.1
    local sim = Core.Simulation.new({
      rng = Helpers.build_rng({ spawn }, {
        [1] = { roll = VACUUM_ROLL, x_m = bell_x + 0.2, y_m = 0 },
        [2] = { roll = 351, x_m = inner_x, y_m = 0 }, -- Food3 作内侧 24.9 m 样本
        [3] = { roll = 551, x_m = outer_x, y_m = 0 }, -- Food5 作外侧 25.1 m 样本
      }, { unit_default = 0.0 }),
      npc_enabled = false,
    })
    Helpers.submit_spawns(sim, { spawn }, { ["acc-v"] = { MAGNET = 30 } })
    assert.is_near(15.0, Formulas.effectiveMagnetRadiusM(30, 0, false), 1e-9)
    assert.is_near(25.0, Formulas.effectiveMagnetRadiusM(30, 0, true), 1e-9)

    step_to(sim, 7)
    assert.are.equal(Protocol.SKILLS.VACUUM, Helpers.find_snake(sim:snapshot(), "acc-v").held_skill)
    assert.is_true(sim:submit(
      "acc-v",
      cast_skill_message(3, "acc-v:vacuum", Protocol.SKILLS.VACUUM),
      8
    ))
    step_to(sim, 12)
    assert.is_true(Helpers.find_snake(sim:snapshot(), "acc-v").buffs.vacuum_ticks > 0)
    local inner12 = pickup_by_kind(sim:snapshot(), Protocol.PICKUP_KINDS.FOOD3)
    assert.is_not_nil(inner12)
    assert.is_near(inner_x, inner12.x_m, 1e-9)
    sim:drain_events()

    -- 吸附基准为第 13 拍阶段③实际蛇头位置（阶段②移动之后），此时内样距离恰为 24.9 m。
    step_to(sim, 13)
    local snap13 = sim:snapshot()
    assert.is_near(pos_x(13), Helpers.find_snake(snap13, "acc-v").x_m, 1e-9)
    local inner13 = nil
    for _, pickup in ipairs(snap13.pickups) do
      if pickup.entity_id == inner12.entity_id then
        inner13 = pickup
      end
    end
    assert.is_not_nil(inner13, "24.9 m 内样第 13 拍不应被瞬移消失而跳过牵引过程")
    assert.is_true(inner13.x_m < inner_x - 0.1, "24.9 m 内样应在第 13 拍被吸尘器牵引向蛇头")
    sim:drain_events()

    -- 外侧样本第 19 拍阶段③距离恰为 25.1 m（> 25 m），当拍不动；下一拍进入 25 m 后随即被牵引。
    step_to(sim, 18)
    local outer18 = pickup_by_kind(sim:snapshot(), Protocol.PICKUP_KINDS.FOOD5)
    assert.is_not_nil(outer18)
    assert.is_near(outer_x, outer18.x_m, 1e-9)
    sim:drain_events()

    step_to(sim, 19)
    local snap19 = sim:snapshot()
    local snake19 = Helpers.find_snake(snap19, "acc-v")
    local outer19 = nil
    for _, pickup in ipairs(snap19.pickups) do
      if pickup.entity_id == outer18.entity_id then
        outer19 = pickup
      end
    end
    assert.is_not_nil(outer19)
    assert.is_near(pos_x(19), snake19.x_m, 1e-9)
    assert.is_near(25.1, outer19.x_m - snake19.x_m, 1e-9)
    assert.is_near(outer_x, outer19.x_m, 1e-9, "25.1 m 外样在吸附基准拍不应移动")

    step_to(sim, 20)
    local outer20 = nil
    for _, pickup in ipairs(sim:snapshot().pickups) do
      if pickup.entity_id == outer18.entity_id then
        outer20 = pickup
      end
    end
    assert.is_not_nil(outer20)
    assert.is_true(outer20.x_m < outer_x, "外样第 20 拍进入 25 m 半径后应开始被牵引")
  end)

  it("释放金钟罩经协议命令路径结算并接入统一无敌矩阵", function()
    local pickup_x_m = FIRST_NATURAL_SPAWN_TICK * BASE_STEP_M + COLLISION_OFFSET_M
    local rng = FakeRng.new(natural_spawn_values(
      UNIT_CENTER,
      { unit_for_x(pickup_x_m) },
      { unit_for_y(0) },
      { GOLDEN_BELL_ROLL }
    ))
    local sim = Core.Simulation.new({ rng = rng })
    spawn_snake(sim)
    step_to(sim, FIRST_NATURAL_SPAWN_TICK + 1)
    local before_cast = sim:snapshot().snakes[1]
    assert.are.equal(Protocol.SKILLS.GOLDEN_BELL, before_cast.held_skill)
    sim:drain_events()

    local cast_tick = FIRST_NATURAL_SPAWN_TICK + 2
    local wire = assert(Protocol.encode(cast_skill_message(
      3,
      "acc-1:cast-golden-bell",
      Protocol.SKILLS.GOLDEN_BELL
    )))
    local message = assert(Protocol.decode(wire))
    assert.are.equal(true, sim:submit("acc-1", message, cast_tick))
    assert.are.equal(cast_tick, sim:step())

    local snapshot = sim:snapshot()
    local snake = snapshot.snakes[1]
    local full_ticks = Config.SKILLS.GoldenBell.DURATION_S * Config.TICK_RATE
    assert.are.equal(full_ticks, snake.buffs.golden_bell_ticks)
    assert.are.equal("integer", math.type(snake.buffs.golden_bell_ticks))
    assert.is_nil(snake.held_skill)
    assert.are.equal(0, snake.buffs.speed_boots_ticks)
    assert.are.equal(0, snake.buffs.vacuum_ticks)
    assert.are.equal(0, snake.buffs.giantize_ticks)

    local events = sim:drain_events()
    assert.are.equal(1, #events)
    assert.are.equal(Protocol.EVENT_TYPES.SKILL_CAST, events[1].event_type)
    assert.are.equal(cast_tick, events[1].tick)
    assert.are.equal(snake.entity_id, events[1].entity_id)
    assert.are.equal(Protocol.SKILLS.GOLDEN_BELL, events[1].skill)
    assert.are.equal(full_ticks, events[1].duration_ticks)
    assert.is_near(before_cast.x_m, events[1].x_m, 1e-9)
    assert.is_near(before_cast.y_m, events[1].y_m, 1e-9)
    assert.is_near(before_cast.heading_rad, events[1].heading_rad, 1e-9)
    assert.is_string(assert(Protocol.encode(Protocol.new_message(
      Protocol.MESSAGE_TYPES.EVENT,
      1,
      { events = events }
    ))))

    local protection_expired_tick = SPAWN_TICK + Config.SPAWN.PROTECTION_S * Config.TICK_RATE
    step_to(sim, protection_expired_tick)
    local still_guarded = sim:snapshot().snakes[1]
    assert.are.equal(0, still_guarded.buffs.protection_ticks)
    assert.are.equal(full_ticks - (protection_expired_tick - cast_tick), still_guarded.buffs.golden_bell_ticks)

    step_to(sim, cast_tick + full_ticks - 1)
    local wall_guarded = sim:snapshot().snakes[1]
    assert.is_not_nil(wall_guarded)
    assert.are.equal(0, wall_guarded.buffs.protection_ticks)
    assert.are.equal(1, wall_guarded.buffs.golden_bell_ticks)
    assert.is_true(wall_guarded.x_m >= 99.0)
    sim:drain_events()

    step_to(sim, cast_tick + full_ticks)
    local expired = assert(sim:snapshot().snakes[1])
    assert.are.equal(0, expired.buffs.golden_bell_ticks)
    assert.is_near(99.5, expired.x_m, 1e-9)
    assert.is_near(wall_guarded.y_m - BASE_STEP_M, expired.y_m, 1e-9)
    assert.are.same({}, sim:drain_events())
  end)

  it("重复释放同种 Buff 只刷新满时长整数 tick 且不叠加", function()
    local first_x_m = FIRST_NATURAL_SPAWN_TICK * BASE_STEP_M + COLLISION_OFFSET_M
    local second_spawn_tick = FIRST_NATURAL_SPAWN_TICK * 2
    local second_x_m = second_spawn_tick * BASE_STEP_M + COLLISION_OFFSET_M
    local rng = FakeRng.new(natural_spawn_values(
      UNIT_CENTER,
      { unit_for_x(first_x_m), unit_for_x(second_x_m) },
      { unit_for_y(0), unit_for_y(0) },
      { GOLDEN_BELL_ROLL, GOLDEN_BELL_ROLL }
    ))
    local sim = Core.Simulation.new({ rng = rng })
    spawn_snake(sim)
    step_to(sim, FIRST_NATURAL_SPAWN_TICK + 1)
    sim:drain_events()

    local full_ticks = Config.SKILLS.GoldenBell.DURATION_S * Config.TICK_RATE
    local first_cast_tick = FIRST_NATURAL_SPAWN_TICK + 2
    assert.are.equal(true, sim:submit(
      "acc-1",
      cast_skill_message(3, "acc-1:cast-golden-1", Protocol.SKILLS.GOLDEN_BELL),
      first_cast_tick
    ))
    step_to(sim, first_cast_tick)
    assert.are.equal(full_ticks, sim:snapshot().snakes[1].buffs.golden_bell_ticks)
    sim:drain_events()

    step_to(sim, second_spawn_tick + 1)
    local recast_ready = sim:snapshot().snakes[1]
    assert.are.equal(Protocol.SKILLS.GOLDEN_BELL, recast_ready.held_skill)
    assert.are.equal(full_ticks - 5, recast_ready.buffs.golden_bell_ticks)
    sim:drain_events()

    local second_cast_tick = second_spawn_tick + 2
    assert.are.equal(true, sim:submit(
      "acc-1",
      cast_skill_message(4, "acc-1:cast-golden-2", Protocol.SKILLS.GOLDEN_BELL),
      second_cast_tick
    ))
    step_to(sim, second_cast_tick)
    local refreshed = sim:snapshot().snakes[1]
    assert.are.equal(full_ticks, refreshed.buffs.golden_bell_ticks)
    assert.are.equal("integer", math.type(refreshed.buffs.golden_bell_ticks))
    assert.is_nil(refreshed.held_skill)
    local events = sim:drain_events()
    assert.are.equal(1, #events)
    assert.are.equal(Protocol.EVENT_TYPES.SKILL_CAST, events[1].event_type)
    assert.are.equal(full_ticks, events[1].duration_ticks)
  end)

  it("释放飞毛腿获得 30 秒 +100% 速度并可突破基础上限至 50 m/s", function()
    local max_base_tiers = Config.ATTRIBUTES.SPEED.MAX_BASE_TIERS
    local base_speed_mps = Formulas.effectiveSpeedMps(
      max_base_tiers,
      0,
      false,
      false,
      false
    )
    local boosted_speed_mps = Formulas.effectiveSpeedMps(
      max_base_tiers,
      0,
      true,
      false,
      false
    )
    local base_step_m = base_speed_mps / Config.TICK_RATE
    local boosted_step_m = boosted_speed_mps / Config.TICK_RATE
    local first_pickup_x_m = FIRST_NATURAL_SPAWN_TICK * base_step_m + COLLISION_OFFSET_M
    local second_spawn_tick = FIRST_NATURAL_SPAWN_TICK * 2
    local first_cast_tick = FIRST_NATURAL_SPAWN_TICK + 2
    local second_cast_tick = second_spawn_tick + 2
    local second_pickup_x_m = FIRST_NATURAL_SPAWN_TICK * base_step_m
      + FIRST_NATURAL_SPAWN_TICK * boosted_step_m
      + COLLISION_OFFSET_M
    local rng = FakeRng.new(natural_spawn_values(
      UNIT_CENTER,
      { unit_for_x(first_pickup_x_m), unit_for_x(second_pickup_x_m) },
      { unit_for_y(0), unit_for_y(0) },
      { SPEED_BOOTS_ROLL, SPEED_BOOTS_ROLL }
    ))
    local sim = Core.Simulation.new({ rng = rng })
    assert.is_true(sim:set_account_context("acc-1", { permanent_levels = { SPEED = max_base_tiers } }))
    spawn_snake(sim)
    step_to(sim, FIRST_NATURAL_SPAWN_TICK + 1)
    local before_cast = sim:snapshot().snakes[1]
    assert.are.equal(Protocol.SKILLS.SPEED_BOOTS, before_cast.held_skill)
    sim:drain_events()

    assert.are.equal(true, sim:submit(
      "acc-1",
      cast_skill_message(3, "acc-1:cast-speed-1", Protocol.SKILLS.SPEED_BOOTS),
      first_cast_tick
    ))
    step_to(sim, first_cast_tick)
    local full_ticks = Config.SKILLS.SpeedBoots.DURATION_S * Config.TICK_RATE
    local snapshot = sim:snapshot()
    local snake = snapshot.snakes[1]
    assert.are.equal(full_ticks, snake.buffs.speed_boots_ticks)
    assert.are.equal("integer", math.type(snake.buffs.speed_boots_ticks))
    assert.is_nil(snake.held_skill)
    assert.are.equal(50, boosted_speed_mps)
    assert.is_near(before_cast.x_m + boosted_step_m, snake.x_m, 1e-9)
    sim:drain_events()

    step_to(sim, second_spawn_tick + 1)
    local recast_ready = sim:snapshot().snakes[1]
    assert.are.equal(Protocol.SKILLS.SPEED_BOOTS, recast_ready.held_skill)
    assert.are.equal(full_ticks - 5, recast_ready.buffs.speed_boots_ticks)
    assert.is_near(snake.x_m + boosted_step_m * 5, recast_ready.x_m, 1e-9)
    sim:drain_events()

    assert.are.equal(true, sim:submit(
      "acc-1",
      cast_skill_message(4, "acc-1:cast-speed-2", Protocol.SKILLS.SPEED_BOOTS),
      second_cast_tick
    ))
    step_to(sim, second_cast_tick)
    local refreshed = sim:snapshot().snakes[1]
    assert.are.equal(full_ticks, refreshed.buffs.speed_boots_ticks)
    assert.is_near(recast_ready.x_m + boosted_step_m, refreshed.x_m, 1e-9)
  end)

  it("释放巨大化同步放大体型、碰撞半径与跟随间距至 500%", function()
    local max_base_tiers = Config.ATTRIBUTES.SIZE.MAX_BASE_TIERS
    local pickup_x_m = FIRST_NATURAL_SPAWN_TICK * BASE_STEP_M + COLLISION_OFFSET_M
    local rng = FakeRng.new(natural_spawn_values(
      UNIT_CENTER,
      { unit_for_x(pickup_x_m) },
      { unit_for_y(0) },
      { GIANTIZE_ROLL }
    ))
    local sim = Core.Simulation.new({ rng = rng })
    assert.is_true(sim:set_account_context("acc-1", { permanent_levels = { SIZE = max_base_tiers } }))
    spawn_snake(sim)
    step_to(sim, FIRST_NATURAL_SPAWN_TICK + 1)
    local before_cast = sim:snapshot().snakes[1]
    assert.are.equal(Protocol.SKILLS.GIANTIZE, before_cast.held_skill)
    assert.is_near(before_cast.x_m - 4.0, before_cast.segments[1].x_m, 1e-9)
    sim:drain_events()

    local cast_tick = FIRST_NATURAL_SPAWN_TICK + 2
    assert.are.equal(true, sim:submit(
      "acc-1",
      cast_skill_message(3, "acc-1:cast-giantize", Protocol.SKILLS.GIANTIZE),
      cast_tick
    ))
    step_to(sim, cast_tick)
    local full_ticks = Config.SKILLS.Giantize.DURATION_S * Config.TICK_RATE
    local snapshot = sim:snapshot()
    local snake = snapshot.snakes[1]
    assert.are.equal(full_ticks, snake.buffs.giantize_ticks)
    assert.are.equal("integer", math.type(snake.buffs.giantize_ticks))
    assert.is_nil(snake.held_skill)
    assert.is_near(snake.x_m - 5.0, snake.segments[1].x_m, 1e-9)
    assert.is_near(snake.y_m, snake.segments[1].y_m, 1e-9)

    local events = sim:drain_events()
    assert.are.equal(1, #events)
    assert.are.equal(Protocol.EVENT_TYPES.SKILL_CAST, events[1].event_type)
    assert.are.equal(Protocol.SKILLS.GIANTIZE, events[1].skill)
    assert.are.equal(full_ticks, events[1].duration_ticks)

    step_to(sim, cast_tick + 1)
    local next_tick = sim:snapshot().snakes[1]
    assert.are.equal(full_ticks - 1, next_tick.buffs.giantize_ticks)
    assert.is_near(next_tick.x_m - 5.0, next_tick.segments[1].x_m, 1e-9)
  end)

  it("释放吸尘器将前方吸附半径扩至 25 m，自然技能道具可吸且持有时防误顶", function()
    local max_base_tiers = Config.ATTRIBUTES.MAGNET.MAX_BASE_TIERS
    local vacuum_pickup_x_m = FIRST_NATURAL_SPAWN_TICK * BASE_STEP_M + COLLISION_OFFSET_M
    local golden_bell_x_m = 24.0
    local disguise_mine_x_m = 30.0
    local rng = FakeRng.new(natural_spawn_values(
      UNIT_CENTER,
      {
        unit_for_x(vacuum_pickup_x_m),
        unit_for_x(golden_bell_x_m),
        unit_for_x(disguise_mine_x_m),
      },
      { unit_for_y(0), unit_for_y(0), unit_for_y(0) },
      { VACUUM_ROLL, GOLDEN_BELL_ROLL, DISGUISE_MINE_ROLL }
    ))
    local sim = Core.Simulation.new({ rng = rng })
    assert.is_true(sim:set_account_context("acc-1", { permanent_levels = { MAGNET = max_base_tiers } }))
    spawn_snake(sim)
    step_to(sim, FIRST_NATURAL_SPAWN_TICK + 1)
    local before_cast = sim:snapshot().snakes[1]
    assert.are.equal(Protocol.SKILLS.VACUUM, before_cast.held_skill)
    sim:drain_events()

    local cast_tick = FIRST_NATURAL_SPAWN_TICK + 2
    assert.are.equal(true, sim:submit(
      "acc-1",
      cast_skill_message(3, "acc-1:cast-vacuum", Protocol.SKILLS.VACUUM),
      cast_tick
    ))
    step_to(sim, cast_tick)
    local full_ticks = Config.SKILLS.Vacuum.DURATION_S * Config.TICK_RATE
    local snapshot = sim:snapshot()
    local snake = snapshot.snakes[1]
    assert.are.equal(full_ticks, snake.buffs.vacuum_ticks)
    assert.are.equal("integer", math.type(snake.buffs.vacuum_ticks))
    assert.is_nil(snake.held_skill)
    sim:drain_events()

    step_to(sim, FIRST_NATURAL_SPAWN_TICK * 3 + 2)
    local mid = sim:snapshot()
    local moving_golden_bell = pickup_by_kind(mid, Protocol.PICKUP_KINDS.GOLDEN_BELL)
    local natural_mine = pickup_by_kind(mid, Protocol.PICKUP_KINDS.DISGUISE_MINE)
    assert.is_not_nil(moving_golden_bell)
    assert.is_not_nil(natural_mine)
    assert.is_near(16.0, moving_golden_bell.x_m, 1e-9)
    assert.is_near(28.0, natural_mine.x_m, 1e-9, "空手时自然地雷技能道具在 25m 内应被正常牵引")
    assert.is_near(0, natural_mine.y_m, 1e-9)
    assert.is_nil(mid.snakes[1].held_skill)
    sim:drain_events()

    step_to(sim, cast_tick + 19)
    local picked = sim:snapshot()
    assert.are.equal(Protocol.SKILLS.GOLDEN_BELL, picked.snakes[1].held_skill)
    assert.is_nil(pickup_by_kind(picked, Protocol.PICKUP_KINDS.GOLDEN_BELL))
    local still_natural_mine = pickup_by_kind(picked, Protocol.PICKUP_KINDS.DISGUISE_MINE)
    assert.is_not_nil(still_natural_mine, "已持有金钟罩后不得自动吸附替换为自然地雷技能道具")
    assert.is_near(22.0, still_natural_mine.x_m, 1e-9)
    assert.is_near(0, still_natural_mine.y_m, 1e-9)
    local events = sim:drain_events()
    assert.are.equal(1, #events)
    assert.are.equal(Protocol.PICKUP_KINDS.GOLDEN_BELL, events[1].pickup_kind)
  end)

  it("满档体型巨大化直径 5 m：贴墙半径 2.5 m 与头身合半径 3 m 的实际碰撞/边界证明", function()
    local half_width_m = Config.ARENA.WIDTH_M / 2
    local step_m = Formulas.effectiveSpeedMps(0, 0, false, false, false) / Config.TICK_RATE

    -- 1. 满档 SIZE=30 + Giantize：碰撞半径 2.5 m（直径 5 m），保护结束前后均沿 x=97.5 前进。
    local wall_spawn = { account_id = "acc-gw", x_m = 80, y_m = 0, heading_rad = 0 }
    local gx = Helpers.position_at_tick(wall_spawn, 7)
    local wall_sim = Core.Simulation.new({
      rng = Helpers.build_rng({ wall_spawn }, {
        [1] = { roll = GIANTIZE_ROLL, x_m = gx + 0.2, y_m = 0 },
      }, { unit_default = 0.0 }),
      npc_enabled = false,
    })
    Helpers.submit_spawns(wall_sim, { wall_spawn }, { ["acc-gw"] = { SIZE = 30 } })
    step_to(wall_sim, 7)
    assert.are.equal(Protocol.SKILLS.GIANTIZE, Helpers.find_snake(wall_sim:snapshot(), "acc-gw").held_skill)
    assert.is_true(Helpers.submit_cast(wall_sim, "acc-gw", 3, Protocol.SKILLS.GIANTIZE, 8))
    step_to(wall_sim, 90)
    local at_90 = Helpers.find_snake(wall_sim:snapshot(), "acc-gw")
    assert.are.equal(1, at_90.buffs.protection_ticks)
    assert.is_true(at_90.buffs.giantize_ticks > 0)
    assert.is_near(half_width_m - 2.5, at_90.x_m, 1e-9, "巨大化满档贴墙内缘应为 97.5 m（半径 2.5 m）")
    assert.is_near(5.0, at_90.segments[1].y_m - at_90.y_m, 1e-9)
    wall_sim:drain_events()
    assert.are.equal(91, wall_sim:step())
    local at_91 = assert(wall_sim:snapshot().snakes[1])
    assert.are.equal(0, at_91.buffs.protection_ticks)
    assert.is_near(97.5, at_91.x_m, 1e-9)
    assert.is_near(at_90.y_m - step_m, at_91.y_m, 1e-9)
    assert.are.same({}, wall_sim:drain_events())

    -- 2. 头身合半径 = 2.5 + 0.5 = 3.0 m：2.85 m 侧距在巨大化后撞蛇身死亡；3.15 m 贴近幸存；不施放巨大化时 2.85 m 幸存。
    local function run_body_case(dy, cast_giantize)
      local head_spawn = { account_id = "acc-a", x_m = 0, y_m = 0, heading_rad = 0 }
      local body_spawn = { account_id = "acc-b", x_m = 15, y_m = dy, heading_rad = 0 }
      local px = Helpers.position_at_tick(head_spawn, 7)
      local sim = Core.Simulation.new({
        rng = Helpers.build_rng({ head_spawn, body_spawn }, {
          [1] = { roll = GIANTIZE_ROLL, x_m = px + 0.2, y_m = 0 },
        }, { unit_default = 0.0 }),
        npc_enabled = false,
      })
      Helpers.submit_spawns(sim, { head_spawn, body_spawn }, {
        ["acc-a"] = { SIZE = 30 },
        ["acc-b"] = { SNAKE_BODY = 20 },
      })
      step_to(sim, 90)
      sim:drain_events()
      if cast_giantize then
        assert.is_true(Helpers.submit_cast(sim, "acc-a", 3, Protocol.SKILLS.GIANTIZE, 91))
      end
      local min_seg_distance = math.huge
      local death_event = nil
      for tick = 91, 115 do
        local before = sim:snapshot()
        local head_before = Helpers.find_snake(before, "acc-a")
        local body_before = Helpers.find_snake(before, "acc-b")
        if head_before and body_before then
          for _, seg in ipairs(body_before.segments) do
            local d = math.sqrt((head_before.x_m - seg.x_m)^2 + (head_before.y_m - seg.y_m)^2)
            if d < min_seg_distance then
              min_seg_distance = d
            end
          end
        end
        assert.are.equal(tick, sim:step())
        for _, event in ipairs(sim:drain_events()) do
          if event.event_type == Protocol.EVENT_TYPES.DEATH and event.entity_id == head_before.entity_id then
            death_event = event
          end
        end
        if death_event ~= nil then
          return { death = death_event, min_seg = min_seg_distance, owner_id = body_before.entity_id }
        end
      end
      return { death = nil, min_seg = min_seg_distance, owner_id = body_spawn.account_id }
    end

    local inside = run_body_case(2.85, true)
    assert.is_not_nil(inside.death, "巨大化头身合半径 3.0 m 下 2.85 m 蛇身应判碰撞")
    assert.are.equal(Protocol.DEATH_CAUSES.SNAKE_BODY, inside.death.cause)
    assert.are.equal(inside.owner_id, inside.death.killer_id)
    assert.is_true(inside.min_seg < 3.0 and inside.min_seg > 2.7)

    local outside = run_body_case(3.15, true)
    assert.is_nil(outside.death, "3.15 m 在 3.0 m 合半径外应安全并行")
    assert.is_true(outside.min_seg > 3.0 and outside.min_seg < 3.3)

    local no_giant_control = run_body_case(2.85, false)
    assert.is_nil(no_giant_control.death, "不释放巨大化时 2.85 m 超出 2.0+0.5 m 合半径不应碰撞")
    assert.is_true(no_giant_control.min_seg > 2.5 and no_giant_control.min_seg < 2.95)
  end)

  it("未持有、错配与未知技能释放均由服务端拒绝且不消耗", function()
    local pickup_x_m = FIRST_NATURAL_SPAWN_TICK * BASE_STEP_M + COLLISION_OFFSET_M
    local rng = FakeRng.new(natural_spawn_values(
      UNIT_CENTER,
      { unit_for_x(pickup_x_m) },
      { unit_for_y(0) },
      { DISGUISE_MINE_ROLL }
    ))
    local sim = Core.Simulation.new({ rng = rng })
    spawn_snake(sim)

    assert.are.equal(true, sim:submit(
      "acc-1",
      cast_skill_message(3, "acc-1:cast-empty", Protocol.SKILLS.GOLDEN_BELL),
      2
    ))
    step_to(sim, 2)
    assert.are.same({}, sim:drain_events())
    assert.is_nil(sim:snapshot().snakes[1].held_skill)
    assert.are.equal(0, sim:snapshot().snakes[1].buffs.golden_bell_ticks)

    step_to(sim, FIRST_NATURAL_SPAWN_TICK + 1)
    assert.are.equal(Protocol.SKILLS.DISGUISE_MINE, sim:snapshot().snakes[1].held_skill)
    sim:drain_events()

    assert.are.equal(true, sim:submit(
      "acc-1",
      cast_skill_message(4, "acc-1:cast-mismatch", Protocol.SKILLS.GOLDEN_BELL),
      8
    ))
    step_to(sim, 8)
    assert.are.same({}, sim:drain_events())
    assert.are.equal(Protocol.SKILLS.DISGUISE_MINE, sim:snapshot().snakes[1].held_skill)

    assert.are.equal(true, sim:submit(
      "acc-1",
      cast_skill_message(6, "acc-1:cast-unknown", "UnknownSkill"),
      10
    ))
    step_to(sim, 10)
    assert.are.same({}, sim:drain_events())
    local final = sim:snapshot().snakes[1]
    assert.are.equal(Protocol.SKILLS.DISGUISE_MINE, final.held_skill)
    assert.are.equal(0, final.buffs.golden_bell_ticks)
    assert.are.equal(0, final.buffs.speed_boots_ticks)
    assert.are.equal(0, final.buffs.giantize_ticks)
    assert.are.equal(0, final.buffs.vacuum_ticks)
  end)

  it("阵亡后释放技能被服务端拒绝且不产生事件", function()
    local spawn_x_m = 88.0
    local pickup_x_m = spawn_x_m
      + FIRST_NATURAL_SPAWN_TICK * BASE_STEP_M
      + COLLISION_OFFSET_M
    local rng = FakeRng.new({
      int_values = { GOLDEN_BELL_ROLL },
      int_default = FOOD1_ROLL,
      unit_values = {
        UNIT_CENTER,
        safe_spawn_unit_for_x(spawn_x_m),
        unit_for_y(0),
        unit_for_x(pickup_x_m),
        unit_for_y(0),
      },
      unit_default = UNIT_CENTER,
    })
    local sim = Core.Simulation.new({ rng = rng })
    spawn_snake(sim)
    step_to(sim, FIRST_NATURAL_SPAWN_TICK + 1)
    assert.are.equal(Protocol.SKILLS.GOLDEN_BELL, sim:snapshot().snakes[1].held_skill)

    local death_tick = SPAWN_TICK + Config.SPAWN.PROTECTION_S * Config.TICK_RATE
    Helpers.kill_at(sim, "acc-1", death_tick)
    assert.are.same({}, sim:snapshot().snakes)
    sim:drain_events()

    assert.are.equal(true, sim:submit(
      "acc-1",
      cast_skill_message(3, "acc-1:cast-dead", Protocol.SKILLS.GOLDEN_BELL),
      death_tick + 1
    ))
    step_to(sim, death_tick + 1)
    assert.are.same({}, sim:snapshot().snakes)
    assert.are.same({}, sim:drain_events())
  end)
end)

describe("R3技能到期边界：Giantize 与 Vacuum 在 expires_tick 当拍停止生效", function()
  local function run_with_dev_gm(fn)
    local original_gm = Kernel.DevConfig.GM_ENABLED
    Kernel.DevConfig.GM_ENABLED = true
    local ok, err = pcall(fn)
    Kernel.DevConfig.GM_ENABLED = original_gm
    if not ok then
      error(err, 2)
    end
  end

  it("R3技能到期：Giantize 到期拍碰撞半径恢复基础值，无敌贴墙内缘同步放宽", function()
    local spawn_x, spawn_y = 80.0, 0.0
    local rng = FakeRng.new({
      int_default = FOOD1_ROLL,
      unit_values = {
        Helpers.unit_for_heading(0),
        Helpers.unit_for_spawn_x(spawn_x),
        Helpers.unit_for_spawn_y(spawn_y),
      },
      unit_default = UNIT_CENTER,
    })
    local sim = Core.Simulation.new({ rng = rng, npc_enabled = false })
    Helpers.submit_spawns(sim, { "acc-giant" }, nil, 1)
    local cast_tick = 91
    local duration_ticks = assert(math.tointeger(Config.SKILLS.Giantize.DURATION_S * Config.TICK_RATE))
    local expire_tick = cast_tick + duration_ticks
    local prev_x = 0
    run_with_dev_gm(function()
      assert.are.equal(1, sim:step())
      local spawned = assert(Helpers.find_snake(sim:snapshot(), "acc-giant"))
      assert.is_near(spawn_x, spawned.x_m, 1e-6)
      assert.is_near(spawn_y, spawned.y_m, 1e-6)
      sim:drain_events()
      for tick = 2, expire_tick do
        if tick == expire_tick then
          assert(sim:submit("acc-giant", Helpers.direction_message(4, -1, 0), tick))
        elseif tick == 50 then
          assert.is_true(sim:submit_gm("acc-giant", Protocol.new_message(
            Protocol.MESSAGE_TYPES.GM_COMMAND,
            tick,
            { request_id = "r3-giant-bell", action = "immortal.on", value = 60 }
          ), tick))
        elseif tick == cast_tick then
          assert.is_true(sim:submit_gm("acc-giant", Protocol.new_message(
            Protocol.MESSAGE_TYPES.GM_COMMAND,
            tick,
            {
              request_id = "r3-giant-grant",
              action = "skill.grant",
              skill = Protocol.SKILLS.GIANTIZE,
            }
          ), tick))
          assert.is_true(sim:submit(
            "acc-giant",
            Helpers.cast_skill_message(3, "r3-giant-cast", Protocol.SKILLS.GIANTIZE),
            tick
          ))
        end
        assert.are.equal(tick, sim:step())
        if tick == expire_tick - 1 or tick == expire_tick then
          local snake = assert(Helpers.find_snake(sim:snapshot(), "acc-giant"))
          assert.is_true(snake.buffs.golden_bell_ticks > 0, "贴墙内缩对照需保持金钟罩无敌")
          if tick == expire_tick - 1 then
            assert.are.equal(1, snake.buffs.giantize_ticks)
            assert.is_near(-99.0, snake.x_m, 1e-6, "巨大化直径 2m 时西墙内缘为 -99m")
            prev_x = snake.x_m
          else
            assert.are.equal(0, snake.buffs.giantize_ticks)
            assert.is_near(
              prev_x - BASE_STEP_M * math.sin(math.rad(12)),
              snake.x_m,
              1e-6,
              "expires_tick 当拍直径恢复 1m 后贴墙钳制半径须恢复 0.5m"
            )
          end
        end
        sim:drain_events()
      end
    end)
  end)

  it("R3技能到期：Giantize 在 expires_tick 前一拍保持 2m 节距，到期拍恢复 1m 节距", function()
    local spawn = { x_m = -20, y_m = -20, heading_rad = 0 }
    local rng = FakeRng.new({
      int_default = FOOD1_ROLL,
      unit_values = {
        Helpers.unit_for_heading(spawn.heading_rad),
        Helpers.unit_for_spawn_x(spawn.x_m),
        Helpers.unit_for_spawn_y(spawn.y_m),
      },
      unit_default = 0.0,
    })
    local sim = Core.Simulation.new({ rng = rng, npc_enabled = false })
    Helpers.submit_spawns(sim, { "acc-spacing" }, nil, 1)
    local cast_tick = 91
    local duration_ticks = assert(math.tointeger(Config.SKILLS.Giantize.DURATION_S * Config.TICK_RATE))
    local expire_tick = cast_tick + duration_ticks
    run_with_dev_gm(function()
      assert.are.equal(1, sim:step())
      local hero1 = assert(Helpers.find_snake(sim:snapshot(), "acc-spacing"))
      assert.is_near(spawn.x_m, hero1.x_m, 1e-6)
      assert.is_near(spawn.y_m, hero1.y_m, 1e-6)
      sim:drain_events()
      for tick = 2, expire_tick do
        if tick < expire_tick - 30 then
          if tick == 2 or (tick - 2) % 80 == 0 then
            local leg = math.floor((tick - 2) / 80) % 4
            local angle = leg * (math.pi / 2)
            assert.is_true(sim:submit(
              "acc-spacing",
              Helpers.direction_message(tick * 10, math.cos(angle), math.sin(angle)),
              tick
            ))
          end
        elseif tick == expire_tick - 30 then
          assert.is_true(sim:submit(
            "acc-spacing",
            Helpers.direction_message(tick * 10, 1, 0),
            tick
          ))
        end
        if tick == cast_tick then
          assert.is_true(sim:submit_gm("acc-spacing", Protocol.new_message(
            Protocol.MESSAGE_TYPES.GM_COMMAND,
            tick,
            {
              request_id = "r3-spacing-grant",
              action = "skill.grant",
              skill = Protocol.SKILLS.GIANTIZE,
            }
          ), tick))
          assert.is_true(sim:submit(
            "acc-spacing",
            Helpers.cast_skill_message(tick * 10 + 1, "r3-spacing-cast", Protocol.SKILLS.GIANTIZE),
            tick
          ))
        end
        assert.are.equal(tick, sim:step())
        if tick == expire_tick - 1 or tick == expire_tick then
          local snake = assert(Helpers.find_snake(sim:snapshot(), "acc-spacing"))
          assert.are.equal(1, #snake.segments)
          assert.is_near(0, snake.heading_rad, 1e-9, "边界直线段航向必须为 0")
          local seg = snake.segments[1]
          local spacing = math.sqrt((snake.x_m - seg.x_m)^2 + (snake.y_m - seg.y_m)^2)
          if tick == expire_tick - 1 then
            assert.are.equal(1, snake.buffs.giantize_ticks)
            assert.is_near(2.0, spacing, 1e-6, "expires_tick 前一拍仍保持巨大化节距")
          else
            assert.are.equal(0, snake.buffs.giantize_ticks)
            assert.is_near(1.0, spacing, 1e-6, "expires_tick 当拍节距不得再使用巨大化")
          end
        end
        sim:drain_events()
      end
    end)
  end)

  local function run_vacuum_drop_boundary(victim_offset_x, on_tick)
    local hero_spawn = { x_m = -20, y_m = -20, heading_rad = 0 }
    local victim_spawn = { x_m = -20 + victim_offset_x, y_m = -20, heading_rad = 0 }
    local rng = Helpers.build_rng({ hero_spawn, victim_spawn }, {}, { unit_default = 0.0 })
    local sim = Core.Simulation.new({ rng = rng, npc_enabled = false })
    Helpers.submit_spawns(sim, { "acc-hero", "acc-victim" }, nil, 1)
    local cast_tick = 91
    local duration_ticks = assert(math.tointeger(Config.SKILLS.Vacuum.DURATION_S * Config.TICK_RATE))
    local expire_tick = cast_tick + duration_ticks

    local function submit_pair_direction(tick, dir_x, dir_y)
      assert.is_true(sim:submit(
        "acc-hero",
        Helpers.direction_message(tick * 10, dir_x, dir_y),
        tick
      ))
      assert.is_true(sim:submit(
        "acc-victim",
        Helpers.direction_message(tick * 10 + 1, dir_x, dir_y),
        tick
      ))
    end

    run_with_dev_gm(function()
      assert.are.equal(1, sim:step())
      local snap1 = sim:snapshot()
      local hero1 = assert(Helpers.find_snake(snap1, "acc-hero"))
      local victim1 = assert(Helpers.find_snake(snap1, "acc-victim"))
      assert.is_near(hero_spawn.x_m, hero1.x_m, 1e-6)
      assert.is_near(victim_spawn.x_m, victim1.x_m, 1e-6)
      sim:drain_events()

      for tick = 2, expire_tick do
        if tick < expire_tick - 51 then
          if tick == 2 or (tick - 2) % 80 == 0 then
            local leg = math.floor((tick - 2) / 80) % 4
            local angle = leg * (math.pi / 2)
            submit_pair_direction(tick, math.cos(angle), math.sin(angle))
          end
        elseif tick == expire_tick - 51 then
          submit_pair_direction(tick, 1, 0)
        end
        if tick == cast_tick then
          assert.is_true(sim:submit_gm("acc-hero", Protocol.new_message(
            Protocol.MESSAGE_TYPES.GM_COMMAND,
            tick,
            {
              request_id = "r3-vacuum-grant",
              action = "skill.grant",
              skill = Protocol.SKILLS.VACUUM,
            }
          ), tick))
          assert.is_true(sim:submit(
            "acc-hero",
            Helpers.cast_skill_message(tick * 10 + 2, "r3-vacuum-cast", Protocol.SKILLS.VACUUM),
            tick
          ))
        end
        if tick == expire_tick - 2 then
          assert.is_true(sim:submit_gm("acc-victim", Protocol.new_message(
            Protocol.MESSAGE_TYPES.GM_COMMAND,
            tick,
            { request_id = "r3-vacuum-kill", action = "quick.kill" }
          ), tick))
        end
        assert.are.equal(tick, sim:step())
        on_tick(tick, expire_tick, sim)
        sim:drain_events()
      end
    end)
  end

  local function single_drop_food10(snapshot)
    local found = nil
    local count = 0
    for _, pickup in ipairs(snapshot.pickups) do
      if pickup.pool == Protocol.PICKUP_POOLS.DROP
        and pickup.pickup_kind == Protocol.PICKUP_KINDS.FOOD10
      then
        count = count + 1
        found = pickup
      end
    end
    assert.are.equal(1, count, "测试只应存在受害者掉出的 1 个 Food10")
    return found
  end

  it("R3技能到期：Vacuum 在 expires_tick 前一拍仍正常牵引掉落物", function()
    local prev_x, prev_y = 0, 0
    run_vacuum_drop_boundary(8.0, function(tick, expire_tick, sim)
      if tick == expire_tick - 2 then
        local snap = sim:snapshot()
        local hero = assert(Helpers.find_snake(snap, "acc-hero"))
        assert.is_nil(Helpers.find_snake(snap, "acc-victim"))
        local drop = single_drop_food10(snap)
        assert.is_near(7.0, drop.x_m - hero.x_m, 1e-3, "掉落物须位于蛇头正前方约 7m 处")
        prev_x, prev_y = drop.x_m, drop.y_m
      elseif tick == expire_tick - 1 then
        local snap = sim:snapshot()
        local hero = assert(Helpers.find_snake(snap, "acc-hero"))
        assert.are.equal(1, hero.buffs.vacuum_ticks)
        local drop = single_drop_food10(snap)
        local pulled = math.sqrt((drop.x_m - prev_x)^2 + (drop.y_m - prev_y)^2)
        assert.is_near(1.0, pulled, 1e-6, "expires_tick 前一拍 Vacuum 正常牵引 1m")
        assert.is_true(Helpers.distance_between(hero, drop) > 1.5, "前一拍样本不得被提前拾取")
      end
    end)
  end)

  it("R3技能到期：Vacuum 到期拍不牵引首次进入半径的未认领掉落物", function()
    local drop_x_989, drop_y_989 = 0, 0
    run_vacuum_drop_boundary(11.5, function(tick, expire_tick, sim)
      if tick == expire_tick - 2 then
        local snap = sim:snapshot()
        local hero = assert(Helpers.find_snake(snap, "acc-hero"))
        local drop = single_drop_food10(snap)
        assert.is_near(10.5, drop.x_m - hero.x_m, 1e-3, "掉落点相对 989 拍蛇头偏前 10.5m")
        drop_x_989, drop_y_989 = drop.x_m, drop.y_m
      elseif tick == expire_tick - 1 then
        local snap = sim:snapshot()
        local hero = assert(Helpers.find_snake(snap, "acc-hero"))
        assert.are.equal(1, hero.buffs.vacuum_ticks)
        local drop = single_drop_food10(snap)
        assert.is_near(
          10.5 - BASE_STEP_M,
          drop.x_m - hero.x_m,
          1e-3,
          "990 拍蛇头前移后样本仍在 10m 真空半径外，尚未被吸附认领"
        )
        assert.is_true(drop.x_m - hero.x_m > 10.0, "990 拍样本距蛇头仍大于 10m 半径")
        assert.is_near(drop_x_989, drop.x_m, 1e-9, "990 拍样本超出半径不应位移 x")
        assert.is_near(drop_y_989, drop.y_m, 1e-9, "990 拍样本超出半径不应位移 y")
      elseif tick == expire_tick then
        local snap = sim:snapshot()
        local hero = assert(Helpers.find_snake(snap, "acc-hero"))
        assert.are.equal(0, hero.buffs.vacuum_ticks)
        local drop = single_drop_food10(snap)
        assert.is_true(
          drop.x_m - hero.x_m < 10.0,
          "991 拍蛇头再前移后样本几何距离已进入 10m 带内（若误用真空半径则会被牵引）"
        )
        assert.is_true(drop.x_m - hero.x_m > 8.0)
        assert.is_near(drop_x_989, drop.x_m, 1e-9, "expires_tick 当拍 Vacuum 不得牵引首次入圈掉落物 x")
        assert.is_near(drop_y_989, drop.y_m, 1e-9, "expires_tick 当拍 Vacuum 不得牵引首次入圈掉落物 y")
      end
    end)
  end)
end)
