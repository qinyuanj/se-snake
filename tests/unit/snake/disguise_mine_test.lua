local Core = require("server.arena.api")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local FakeRng = require("tests.support.fake_rng")

local Config = Kernel.Config
local Formulas = Kernel.Formulas

local EPSILON = 1e-9
local SPAWN_TICK = 1
local TICK_RATE = Config.TICK_RATE
local NATURAL_SPAWN_INTERVAL_TICKS = assert(math.tointeger(
  TICK_RATE / Config.NATURAL_SPAWN_POOL.RATE_PER_S
))
local BASE_STEP_M = Formulas.effectiveSpeedMps(0, 0, false, false, false) / TICK_RATE
local PLACE_BEHIND_M = Config.SKILLS.DisguiseMine.PLACE_BEHIND_M
local DURATION_TICKS = assert(math.tointeger(
  Config.SKILLS.DisguiseMine.DURATION_S * TICK_RATE
))
local DISGUISE_AS = Config.SKILLS.DisguiseMine.DISGUISE_AS
local HALF_WIDTH_M = Config.ARENA.WIDTH_M / 2
local HALF_HEIGHT_M = Config.ARENA.HEIGHT_M / 2
local SPAWN_MIN_X_M = -HALF_WIDTH_M + Config.SPAWN.BOUNDARY_MARGIN_M
local SPAWN_MAX_X_M = HALF_WIDTH_M - Config.SPAWN.BOUNDARY_MARGIN_M
local SPAWN_MIN_Y_M = -HALF_HEIGHT_M + Config.SPAWN.BOUNDARY_MARGIN_M
local SPAWN_MAX_Y_M = HALF_HEIGHT_M - Config.SPAWN.BOUNDARY_MARGIN_M
local NATURAL_MARGIN_M = Config.NATURAL_SPAWN_POOL.BOUNDARY_MARGIN_M
local NATURAL_MIN_X_M = -HALF_WIDTH_M + NATURAL_MARGIN_M
local NATURAL_MAX_X_M = HALF_WIDTH_M - NATURAL_MARGIN_M
local NATURAL_MIN_Y_M = -HALF_HEIGHT_M + NATURAL_MARGIN_M
local NATURAL_MAX_Y_M = HALF_HEIGHT_M - NATURAL_MARGIN_M

local FOOD1_ROLL = 1
local FOOD5_ROLL = 551
local GOLDEN_BELL_ROLL = 901
local VACUUM_ROLL = 921
local DISGUISE_MINE_ROLL = 981

local function unit_for_heading(heading_rad)
  return (heading_rad + math.pi) / (math.pi * 2)
end

local function unit_for_spawn_x(x_m)
  return (x_m - SPAWN_MIN_X_M) / (SPAWN_MAX_X_M - SPAWN_MIN_X_M)
end

local function unit_for_spawn_y(y_m)
  return (y_m - SPAWN_MIN_Y_M) / (SPAWN_MAX_Y_M - SPAWN_MIN_Y_M)
end

local function unit_for_natural_x(x_m)
  return (x_m - NATURAL_MIN_X_M) / (NATURAL_MAX_X_M - NATURAL_MIN_X_M)
end

local function unit_for_natural_y(y_m)
  return (y_m - NATURAL_MIN_Y_M) / (NATURAL_MAX_Y_M - NATURAL_MIN_Y_M)
end

local function snake_position_after_moves(spawn, moves)
  return spawn.x_m + math.cos(spawn.heading_rad) * BASE_STEP_M * moves,
    spawn.y_m + math.sin(spawn.heading_rad) * BASE_STEP_M * moves
end

local function natural_spawn_point(spawn, spawn_index)
  return snake_position_after_moves(
    spawn,
    spawn_index * NATURAL_SPAWN_INTERVAL_TICKS - 1
  )
end

local function build_rng(spawns, feed_specs)
  local units = {}
  for i = 1, #spawns do
    local spawn = spawns[i]
    units[#units + 1] = unit_for_heading(spawn.heading_rad)
    units[#units + 1] = unit_for_spawn_x(spawn.x_m)
    units[#units + 1] = unit_for_spawn_y(spawn.y_m)
  end
  local int_values = {}
  for i = 1, #feed_specs do
    local feed = feed_specs[i]
    int_values[i] = feed.roll
    if feed.at_spawn ~= nil then
      local x_m, y_m = natural_spawn_point(feed.at_spawn, i)
      units[#units + 1] = unit_for_natural_x(x_m)
      units[#units + 1] = unit_for_natural_y(y_m)
    else
      units[#units + 1] = unit_for_natural_x(feed.x_m)
      units[#units + 1] = unit_for_natural_y(feed.y_m)
    end
  end
  return FakeRng.new({
    int_values = int_values,
    int_default = FOOD1_ROLL,
    unit_values = units,
    unit_default = 0.99,
  })
end

local function submit_spawns(sim, accounts, permanent_levels)
  if permanent_levels ~= nil then
    for i = 1, #accounts do
      local account_id = accounts[i]
      local levels = permanent_levels[account_id]
      if levels ~= nil then
        assert.is_true(sim:set_permanent_levels(account_id, levels))
      end
    end
  end
  for i = 1, #accounts do
    local account_id = accounts[i]
    assert.is_true(sim:submit(
      account_id,
      Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
        request_id = account_id .. ":enter",
      }),
      SPAWN_TICK
    ))
    assert.is_true(sim:submit(
      account_id,
      Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
        request_id = account_id .. ":color",
        color_index = i + 1,
      }),
      SPAWN_TICK
    ))
  end
  assert.are.equal(SPAWN_TICK, sim:step())
  sim:drain_events()
end

local function step_to(sim, target_tick)
  local tick = sim:snapshot().tick
  while tick < target_tick do
    tick = sim:step()
  end
  assert.are.equal(target_tick, tick)
end

local function find_snake(snapshot, account_id)
  for i = 1, #snapshot.snakes do
    if snapshot.snakes[i].account_id == account_id then
      return snapshot.snakes[i]
    end
  end
  return nil
end

local function submit_cast(sim, account_id, seq, skill, tick)
  assert.is_true(sim:submit(
    account_id,
    Protocol.new_message(Protocol.MESSAGE_TYPES.CAST_SKILL, seq, {
      request_id = account_id .. ":cast:" .. tostring(tick),
      skill = skill,
    }),
    tick
  ))
end

local function encode_snapshot(snapshot, seq)
  local message = assert(Protocol.new_message(Protocol.MESSAGE_TYPES.SNAPSHOT, seq, {
    tick = snapshot.tick,
    snakes = snapshot.snakes,
    pickups = snapshot.pickups,
    placed = snapshot.placed,
    projectiles = snapshot.projectiles,
    effects = snapshot.effects,
    revive_waiting = snapshot.revive_waiting,
  }))
  local wire = assert(Protocol.encode(message))
  return assert(Protocol.decode(wire))
end

local function encode_events(events, seq)
  local wire = assert(Protocol.encode(assert(Protocol.new_message(
    Protocol.MESSAGE_TYPES.EVENT,
    seq or 1,
    { events = events }
  ))))
  return assert(Protocol.decode(wire)).events
end

local function direction_message(seq, direction_x, direction_y)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.DIRECTION_INPUT, seq, {
    direction_x = direction_x,
    direction_y = direction_y,
  })
end

local function orbit_to(sim, account_id, target_x_m, target_y_m, max_ticks, seq_base)
  local tick = sim:snapshot().tick
  local seq = seq_base or 100
  for _ = 1, max_ticks do
    local snake = find_snake(sim:snapshot(), account_id)
    if snake == nil then
      return nil
    end
    local dx_m = target_x_m - snake.x_m
    local dy_m = target_y_m - snake.y_m
    local dist_m = math.sqrt(dx_m * dx_m + dy_m * dy_m)
    if dist_m <= 1e-9 then
      return snake
    end
    local next_tick = tick + 1
    seq = seq + 1
    assert.is_true(sim:submit(
      account_id,
      direction_message(seq, dx_m / dist_m, dy_m / dist_m),
      next_tick
    ))
    tick = sim:step()
    snake = find_snake(sim:snapshot(), account_id)
    if snake ~= nil then
      local after_dx_m = target_x_m - snake.x_m
      local after_dy_m = target_y_m - snake.y_m
      local radius_m = Core.Collision.effective_radius_m(snake)
      if after_dx_m * after_dx_m + after_dy_m * after_dy_m <= radius_m * radius_m then
        return snake
      end
    end
  end
  return find_snake(sim:snapshot(), account_id)
end

describe("server.arena 公开门面：DisguiseMine 伪装地雷", function()
  it("释放在蛇头身后 2 m，输出 Food5 伪装字段，1800 tick 到期并产出协议事件", function()
    local caster_spawn = { x_m = 0, y_m = 0, heading_rad = 0 }
    local rng = build_rng({ caster_spawn }, {
      { roll = DISGUISE_MINE_ROLL, at_spawn = caster_spawn },
    })
    local sim = Core.Simulation.new({ rng = rng, npc_enabled = false })
    submit_spawns(sim, { "acc-caster" })

    step_to(sim, NATURAL_SPAWN_INTERVAL_TICKS + 1)
    local before_cast = sim:snapshot()
    local caster_before = find_snake(before_cast, "acc-caster")
    assert.are.equal(Protocol.SKILLS.DISGUISE_MINE, caster_before.held_skill)
    sim:drain_events()

    local cast_tick = NATURAL_SPAWN_INTERVAL_TICKS + 2
    submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.DISGUISE_MINE, cast_tick)
    assert.are.equal(cast_tick, sim:step())

    assert.are.equal(1800, DURATION_TICKS)
    local snapshot = sim:snapshot()
    local caster_after = find_snake(snapshot, "acc-caster")
    assert.is_nil(caster_after.held_skill)
    assert.are.equal(1, #snapshot.placed)
    local mine = snapshot.placed[1]
    assert.are.equal(Protocol.PLACED_KINDS.DISGUISE_MINE, mine.kind)
    assert.are.equal(DISGUISE_AS, mine.disguise_as)
    assert.are.equal("Food5", mine.disguise_as)
    assert.are.equal(caster_after.entity_id, mine.owner_id)
    assert.are.equal(caster_after.color_index, mine.color_index)
    assert.is_near(
      caster_before.x_m - math.cos(caster_before.heading_rad) * PLACE_BEHIND_M,
      mine.x_m,
      EPSILON
    )
    assert.is_near(
      caster_before.y_m - math.sin(caster_before.heading_rad) * PLACE_BEHIND_M,
      mine.y_m,
      EPSILON
    )
    assert.are.equal(0, mine.radius_m)
    assert.are.equal(DURATION_TICKS, mine.remaining_ticks)
    assert.are.equal(0, mine.activation_ticks)
    assert.are.equal("integer", math.type(mine.remaining_ticks))
    assert.is_true(mine.entity_id >= Protocol.LIMITS.MIN_ENTITY_ID)

    local events = sim:drain_events()
    assert.are.equal(1, #events)
    local cast_event = events[1]
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.SKILL_CAST,
      tick = cast_tick,
      entity_id = caster_after.entity_id,
      skill = Protocol.SKILLS.DISGUISE_MINE,
      x_m = caster_before.x_m,
      y_m = caster_before.y_m,
      heading_rad = caster_before.heading_rad,
      target_x_m = mine.x_m,
      target_y_m = mine.y_m,
      radius_m = 0,
      duration_ticks = DURATION_TICKS,
    }, cast_event)
    assert.are.same(events, encode_events(events, 1))

    local decoded_snapshot = encode_snapshot(snapshot, 2)
    assert.are.equal(Protocol.PLACED_KINDS.DISGUISE_MINE, decoded_snapshot.placed[1].kind)
    assert.are.equal("Food5", decoded_snapshot.placed[1].disguise_as)
    assert.are.equal(DURATION_TICKS, decoded_snapshot.placed[1].remaining_ticks)

    step_to(sim, cast_tick + DURATION_TICKS - 1)
    local last_alive = sim:snapshot()
    assert.are.equal(1, #last_alive.placed)
    assert.are.equal(1, last_alive.placed[1].remaining_ticks)
    sim:drain_events()

    step_to(sim, cast_tick + DURATION_TICKS)
    assert.are.equal(0, #sim:snapshot().placed)
    local expire_events = sim:drain_events()
    assert.are.equal(1, #expire_events)
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.SKILL_EXPIRE,
      tick = cast_tick + DURATION_TICKS,
      entity_id = mine.entity_id,
      skill = Protocol.SKILLS.DISGUISE_MINE,
      x_m = mine.x_m,
      y_m = mine.y_m,
    }, expire_events[1])
    assert.are.same(expire_events, encode_events(expire_events, 3))
  end)

  it("部署坐标随朝向取反并在边界处钳制至战场内", function()
    do
      local heading_spawn = { x_m = 0, y_m = 0, heading_rad = math.pi / 2 }
      local rng = build_rng({ heading_spawn }, {
        { roll = DISGUISE_MINE_ROLL, at_spawn = heading_spawn },
      })
      local sim = Core.Simulation.new({ rng = rng, npc_enabled = false })
      submit_spawns(sim, { "acc-caster" })
      step_to(sim, NATURAL_SPAWN_INTERVAL_TICKS + 1)
      local caster_before = find_snake(sim:snapshot(), "acc-caster")
      assert.are.equal(Protocol.SKILLS.DISGUISE_MINE, caster_before.held_skill)
      sim:drain_events()
      local cast_tick = NATURAL_SPAWN_INTERVAL_TICKS + 2
      submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.DISGUISE_MINE, cast_tick)
      step_to(sim, cast_tick)
      local mine = sim:snapshot().placed[1]
      assert.is_near(caster_before.x_m, mine.x_m, EPSILON)
      assert.is_near(caster_before.y_m - PLACE_BEHIND_M, mine.y_m, EPSILON)
    end
    do
      -- 出生保护期内贴墙滑行至 x = -99.5，转向 +X 后释放，身后 2 m 越界应钳制至 -100。
      local edge_spawn = { x_m = -90, y_m = 0, heading_rad = math.pi }
      local rng = build_rng({ edge_spawn }, {
        { roll = DISGUISE_MINE_ROLL, at_spawn = edge_spawn },
      })
      local sim = Core.Simulation.new({ rng = rng, npc_enabled = false })
      submit_spawns(sim, { "acc-caster" })
      step_to(sim, 35)
      local at_wall = find_snake(sim:snapshot(), "acc-caster")
      assert.are.equal(Protocol.SKILLS.DISGUISE_MINE, at_wall.held_skill)
      assert.is_true(at_wall.buffs.protection_ticks > 0)
      assert.is_near(-HALF_WIDTH_M + Config.SNAKE.BASE_COLLISION_RADIUS_M, at_wall.x_m, EPSILON)
      local cast_tick = 47
      for tick = 36, cast_tick - 1 do
        assert.is_true(sim:submit(
          "acc-caster",
          Protocol.new_message(Protocol.MESSAGE_TYPES.DIRECTION_INPUT, tick, {
            direction_x = 1,
            direction_y = 0,
          }),
          tick
        ))
        assert.are.equal(tick, sim:step())
      end
      local caster_before = find_snake(sim:snapshot(), "acc-caster")
      assert.is_true(
        caster_before.x_m - math.cos(caster_before.heading_rad) * PLACE_BEHIND_M < -HALF_WIDTH_M
      )
      sim:drain_events()
      submit_cast(sim, "acc-caster", 100, Protocol.SKILLS.DISGUISE_MINE, cast_tick)
      step_to(sim, cast_tick)
      local mine = sim:snapshot().placed[1]
      assert.is_near(-HALF_WIDTH_M, mine.x_m, EPSILON)
      assert.is_true(mine.y_m >= -HALF_HEIGHT_M and mine.y_m <= HALF_HEIGHT_M)
    end
  end)

  it("敌方蛇头直接触碰引爆并击杀，记录归属并走统一死亡与掉落结算", function()
    local caster_spawn = { x_m = 0, y_m = 0, heading_rad = 0 }
    local enemy_spawn = { x_m = -32, y_m = 0, heading_rad = 0 }
    local rng = build_rng({ caster_spawn, enemy_spawn }, {
      { roll = DISGUISE_MINE_ROLL, at_spawn = caster_spawn },
    })
    local sim = Core.Simulation.new({ rng = rng, npc_enabled = false })
    submit_spawns(sim, { "acc-caster", "acc-enemy" })

    step_to(sim, NATURAL_SPAWN_INTERVAL_TICKS + 1)
    local caster_before = find_snake(sim:snapshot(), "acc-caster")
    assert.are.equal(Protocol.SKILLS.DISGUISE_MINE, caster_before.held_skill)
    sim:drain_events()

    local cast_tick = NATURAL_SPAWN_INTERVAL_TICKS + 2
    submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.DISGUISE_MINE, cast_tick)
    assert.are.equal(cast_tick, sim:step())
    local mine = sim:snapshot().placed[1]
    assert.is_near(0, mine.x_m, EPSILON)
    assert.is_near(0, mine.y_m, EPSILON)
    sim:drain_events()

    step_to(sim, 95)
    local before_hit = sim:snapshot()
    local enemy_before = find_snake(before_hit, "acc-enemy")
    assert.is_not_nil(enemy_before)
    assert.are.equal(0, enemy_before.buffs.protection_ticks)
    assert.are.equal(1, #before_hit.placed)
    assert.is_true(math.abs(enemy_before.x_m - mine.x_m) > Core.Collision.effective_radius_m(enemy_before))
    sim:drain_events()

    step_to(sim, 96)
    local after_hit = sim:snapshot()
    assert.is_nil(find_snake(after_hit, "acc-enemy"))
    assert.are.equal(0, #after_hit.placed)
    assert.are.equal(1, #after_hit.revive_waiting)
    assert.are.equal("acc-enemy", after_hit.revive_waiting[1].account_id)

    local drops = {}
    for i = 1, #after_hit.pickups do
      if after_hit.pickups[i].pool == Protocol.PICKUP_POOLS.DROP then
        drops[#drops + 1] = after_hit.pickups[i]
      end
    end
    assert.are.equal(1, #drops)
    assert.are.equal(Protocol.PICKUP_KINDS.FOOD10, drops[1].pickup_kind)

    local events = sim:drain_events()
    assert.are.equal(5, #events)
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.SKILL_HIT,
      tick = 96,
      entity_id = caster_before.entity_id,
      victim_id = enemy_before.entity_id,
      skill = Protocol.SKILLS.DISGUISE_MINE,
      x_m = mine.x_m,
      y_m = mine.y_m,
      score_delta = -enemy_before.score,
    }, events[1])
    assert.are.equal(Protocol.EVENT_TYPES.DEATH, events[2].event_type)
    assert.are.equal(enemy_before.entity_id, events[2].entity_id)
    assert.are.equal(Protocol.DEATH_CAUSES.DISGUISE_MINE, events[2].cause)
    assert.are.equal(caster_before.entity_id, events[2].killer_id)
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.KILL,
      tick = 96,
      killer_id = caster_before.entity_id,
      victim_id = enemy_before.entity_id,
      cause = Protocol.DEATH_CAUSES.DISGUISE_MINE,
    }, events[3])
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.LEADERBOARD_DELTA,
      tick = 96,
      board = Protocol.LEADERBOARD_BOARDS.KILLS,
      account_id = "acc-caster",
      delta = 1,
    }, events[4])
    assert.are.equal(Protocol.EVENT_TYPES.DROP, events[5].event_type)
    assert.are.equal(drops[1].entity_id, events[5].pickup_id)
    assert.are.same(events, encode_events(events, 1))
  end)

  it("己方蛇头穿过自身地雷无效果且地雷保留", function()
    local caster_spawn = { x_m = 0, y_m = 0, heading_rad = 0 }
    local rng = build_rng({ caster_spawn }, {
      { roll = DISGUISE_MINE_ROLL, at_spawn = caster_spawn },
    })
    local sim = Core.Simulation.new({ rng = rng, npc_enabled = false })
    submit_spawns(sim, { "acc-caster" })
    step_to(sim, NATURAL_SPAWN_INTERVAL_TICKS + 1)
    sim:drain_events()
    submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.DISGUISE_MINE, NATURAL_SPAWN_INTERVAL_TICKS + 2)
    step_to(sim, NATURAL_SPAWN_INTERVAL_TICKS + 2)
    local mine = sim:snapshot().placed[1]
    assert.is_not_nil(mine)
    sim:drain_events()

    step_to(sim, 91)
    assert.are.equal(0, find_snake(sim:snapshot(), "acc-caster").buffs.protection_ticks)
    local crossed = orbit_to(sim, "acc-caster", mine.x_m, mine.y_m, 120, 100)
    assert.is_not_nil(crossed)
    local dx_m = crossed.x_m - mine.x_m
    local dy_m = crossed.y_m - mine.y_m
    local radius_m = Core.Collision.effective_radius_m(crossed)
    assert.is_true(dx_m * dx_m + dy_m * dy_m <= radius_m * radius_m)
    assert.are.equal(1, #sim:snapshot().placed)
    assert.are.equal(mine.entity_id, sim:snapshot().placed[1].entity_id)
    assert.are.same({}, sim:drain_events())
  end)

  it("出生保护穿过与未保护蛇身扫过均不引爆地雷", function()
    local caster_spawn = { x_m = 0, y_m = 0, heading_rad = 0 }
    local enemy_spawn = { x_m = -28, y_m = 0, heading_rad = 0 }
    local rng = build_rng({ caster_spawn, enemy_spawn }, {
      { roll = DISGUISE_MINE_ROLL, at_spawn = caster_spawn },
    })
    local sim = Core.Simulation.new({ rng = rng, npc_enabled = false })
    submit_spawns(sim, { "acc-caster", "acc-enemy" }, {
      ["acc-enemy"] = { SNAKE_BODY = 5 },
    })
    step_to(sim, NATURAL_SPAWN_INTERVAL_TICKS + 1)
    sim:drain_events()
    submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.DISGUISE_MINE, NATURAL_SPAWN_INTERVAL_TICKS + 2)
    step_to(sim, NATURAL_SPAWN_INTERVAL_TICKS + 2)
    local mine = sim:snapshot().placed[1]
    assert.is_near(0, mine.x_m, EPSILON)
    sim:drain_events()

    step_to(sim, 85)
    local enemy_on_mine = find_snake(sim:snapshot(), "acc-enemy")
    assert.is_not_nil(enemy_on_mine)
    assert.is_true(enemy_on_mine.buffs.protection_ticks > 0)
    assert.is_near(mine.x_m, enemy_on_mine.x_m, EPSILON)
    assert.is_near(mine.y_m, enemy_on_mine.y_m, EPSILON)
    assert.are.equal(1, #sim:snapshot().placed)

    step_to(sim, 93)
    local enemy_sweeping = find_snake(sim:snapshot(), "acc-enemy")
    assert.is_not_nil(enemy_sweeping)
    assert.are.equal(0, enemy_sweeping.buffs.protection_ticks)
    assert.is_true(math.abs(enemy_sweeping.x_m - mine.x_m) > Core.Collision.effective_radius_m(enemy_sweeping))
    local segment_hit = false
    for i = 1, #enemy_sweeping.segments do
      local seg = enemy_sweeping.segments[i]
      local dx_m = seg.x_m - mine.x_m
      local dy_m = seg.y_m - mine.y_m
      if dx_m * dx_m + dy_m * dy_m <= 0.25 then
        segment_hit = true
        break
      end
    end
    assert.is_true(segment_hit)

    step_to(sim, 105)
    assert.is_not_nil(find_snake(sim:snapshot(), "acc-enemy"))
    assert.are.equal(1, #sim:snapshot().placed)
    assert.are.same({}, sim:drain_events())
  end)

  it("金钟罩目标安全穿过地雷且不引爆", function()
    local caster_spawn = { x_m = 0, y_m = 0, heading_rad = 0 }
    local enemy_spawn = { x_m = -32, y_m = 0, heading_rad = 0 }
    local rng = build_rng({ caster_spawn, enemy_spawn }, {
      { roll = DISGUISE_MINE_ROLL, at_spawn = caster_spawn },
      { roll = GOLDEN_BELL_ROLL, at_spawn = enemy_spawn },
    })
    local sim = Core.Simulation.new({ rng = rng, npc_enabled = false })
    submit_spawns(sim, { "acc-caster", "acc-enemy" })

    step_to(sim, NATURAL_SPAWN_INTERVAL_TICKS + 1)
    submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.DISGUISE_MINE, NATURAL_SPAWN_INTERVAL_TICKS + 2)
    step_to(sim, NATURAL_SPAWN_INTERVAL_TICKS * 2 + 1)
    assert.are.equal(Protocol.SKILLS.GOLDEN_BELL, find_snake(sim:snapshot(), "acc-enemy").held_skill)
    sim:drain_events()
    submit_cast(sim, "acc-enemy", 3, Protocol.SKILLS.GOLDEN_BELL, NATURAL_SPAWN_INTERVAL_TICKS * 2 + 2)
    step_to(sim, NATURAL_SPAWN_INTERVAL_TICKS * 2 + 2)
    local mine = sim:snapshot().placed[1]
    sim:drain_events()

    step_to(sim, 96)
    local enemy_on_mine = find_snake(sim:snapshot(), "acc-enemy")
    assert.is_not_nil(enemy_on_mine)
    assert.are.equal(0, enemy_on_mine.buffs.protection_ticks)
    assert.is_true(enemy_on_mine.buffs.golden_bell_ticks > 0)
    local dx_m = enemy_on_mine.x_m - mine.x_m
    local dy_m = enemy_on_mine.y_m - mine.y_m
    local radius_m = Core.Collision.effective_radius_m(enemy_on_mine)
    assert.is_true(dx_m * dx_m + dy_m * dy_m <= radius_m * radius_m)
    assert.are.equal(1, #sim:snapshot().placed)
    assert.are.equal(mine.entity_id, sim:snapshot().placed[1].entity_id)
    assert.are.same({}, sim:drain_events())
  end)

  it("已放置地雷不受最大吸收与 Vacuum 牵引，同位置真 Food5 正常被吸走", function()
    local caster_spawn = { x_m = 0, y_m = 0, heading_rad = 0 }
    local enemy_spawn = { x_m = -40, y_m = 0, heading_rad = 0 }
    local rng = build_rng({ caster_spawn, enemy_spawn }, {
      { roll = DISGUISE_MINE_ROLL, at_spawn = caster_spawn },
      { roll = VACUUM_ROLL, at_spawn = enemy_spawn },
      { roll = FOOD1_ROLL, x_m = -80, y_m = 80 },
      { roll = FOOD1_ROLL, x_m = -80, y_m = 80 },
      { roll = FOOD1_ROLL, x_m = -80, y_m = 80 },
      { roll = FOOD1_ROLL, x_m = -80, y_m = 80 },
      { roll = FOOD1_ROLL, x_m = -80, y_m = 80 },
      { roll = FOOD5_ROLL, x_m = 0, y_m = 0 },
    })
    local sim = Core.Simulation.new({ rng = rng, npc_enabled = false })
    submit_spawns(sim, { "acc-caster", "acc-enemy" }, {
      ["acc-enemy"] = { MAGNET = Config.ATTRIBUTES.MAGNET.MAX_BASE_TIERS },
    })
    step_to(sim, NATURAL_SPAWN_INTERVAL_TICKS + 1)
    submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.DISGUISE_MINE, NATURAL_SPAWN_INTERVAL_TICKS + 2)
    step_to(sim, NATURAL_SPAWN_INTERVAL_TICKS * 2 + 1)
    assert.are.equal(Protocol.SKILLS.VACUUM, find_snake(sim:snapshot(), "acc-enemy").held_skill)
    submit_cast(sim, "acc-enemy", 3, Protocol.SKILLS.VACUUM, NATURAL_SPAWN_INTERVAL_TICKS * 2 + 2)
    step_to(sim, 48)
    local before_pull = sim:snapshot()
    local mine = before_pull.placed[1]
    assert.is_false(Core.Absorption.can_absorb({ held_skill = nil }, mine))
    local food5 = nil
    for i = 1, #before_pull.pickups do
      if before_pull.pickups[i].pickup_kind == Protocol.PICKUP_KINDS.FOOD5 then
        food5 = before_pull.pickups[i]
      end
    end
    assert.is_not_nil(food5)
    assert.is_near(0, food5.x_m, EPSILON)
    assert.is_near(0, mine.x_m, EPSILON)
    assert.are.equal(25.0, Core.Absorption.effective_radius_m(find_snake(before_pull, "acc-enemy")))

    step_to(sim, 55)
    local during_pull = sim:snapshot()
    local food5_after = nil
    for i = 1, #during_pull.pickups do
      if during_pull.pickups[i].entity_id == food5.entity_id then
        food5_after = during_pull.pickups[i]
      end
    end
    assert.is_not_nil(food5_after)
    assert.is_true(food5_after.x_m < -4.0)
    assert.is_near(0, during_pull.placed[1].x_m, EPSILON)
    assert.is_near(0, during_pull.placed[1].y_m, EPSILON)
  end)

  it("单人同时上限 5 颗，第 6 颗替换最早一颗且不影响其他玩家地雷", function()
    local other_spawn = { x_m = 0, y_m = 40, heading_rad = 0 }
    local caster_spawn = { x_m = 0, y_m = 0, heading_rad = 0 }
    local rng = build_rng({ other_spawn, caster_spawn }, {
      { roll = DISGUISE_MINE_ROLL, at_spawn = other_spawn },
      { roll = DISGUISE_MINE_ROLL, at_spawn = caster_spawn },
      { roll = DISGUISE_MINE_ROLL, at_spawn = caster_spawn },
      { roll = DISGUISE_MINE_ROLL, at_spawn = caster_spawn },
      { roll = DISGUISE_MINE_ROLL, at_spawn = caster_spawn },
      { roll = DISGUISE_MINE_ROLL, at_spawn = caster_spawn },
      { roll = DISGUISE_MINE_ROLL, at_spawn = caster_spawn },
    })
    local sim = Core.Simulation.new({ rng = rng, npc_enabled = false })
    submit_spawns(sim, { "acc-other", "acc-caster" })

    step_to(sim, NATURAL_SPAWN_INTERVAL_TICKS + 1)
    submit_cast(sim, "acc-other", 3, Protocol.SKILLS.DISGUISE_MINE, NATURAL_SPAWN_INTERVAL_TICKS + 2)
    step_to(sim, NATURAL_SPAWN_INTERVAL_TICKS + 2)
    local other_mine = sim:snapshot().placed[1]
    assert.is_not_nil(other_mine)

    local caster_mine_ids = {}
    local caster_mine_positions = {}
    for index = 2, 6 do
      local pickup_tick = index * NATURAL_SPAWN_INTERVAL_TICKS + 1
      step_to(sim, pickup_tick)
      assert.are.equal(Protocol.SKILLS.DISGUISE_MINE, find_snake(sim:snapshot(), "acc-caster").held_skill)
      local cast_tick = pickup_tick + 1
      submit_cast(sim, "acc-caster", index + 2, Protocol.SKILLS.DISGUISE_MINE, cast_tick)
      step_to(sim, cast_tick)
      local placed = sim:snapshot().placed
      assert.are.equal(index, #placed)
      local newest = placed[#placed]
      caster_mine_ids[#caster_mine_ids + 1] = newest.entity_id
      caster_mine_positions[#caster_mine_positions + 1] = { x_m = newest.x_m, y_m = newest.y_m }
    end
    sim:drain_events()

    local sixth_pickup_tick = 7 * NATURAL_SPAWN_INTERVAL_TICKS + 1
    step_to(sim, sixth_pickup_tick)
    assert.are.equal(Protocol.SKILLS.DISGUISE_MINE, find_snake(sim:snapshot(), "acc-caster").held_skill)
    sim:drain_events()
    local sixth_cast_tick = sixth_pickup_tick + 1
    submit_cast(sim, "acc-caster", 9, Protocol.SKILLS.DISGUISE_MINE, sixth_cast_tick)
    step_to(sim, sixth_cast_tick)

    local after_sixth = sim:snapshot()
    assert.are.equal(6, #after_sixth.placed)
    assert.are.equal(other_mine.entity_id, after_sixth.placed[1].entity_id)
    for i = 2, 5 do
      assert.are.equal(caster_mine_ids[i], after_sixth.placed[i].entity_id)
    end
    local sixth_mine = after_sixth.placed[6]
    assert.is_true(sixth_mine.entity_id ~= caster_mine_ids[1])

    local events = sim:drain_events()
    assert.are.equal(2, #events)
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.SKILL_EXPIRE,
      tick = sixth_cast_tick,
      entity_id = caster_mine_ids[1],
      skill = Protocol.SKILLS.DISGUISE_MINE,
      x_m = caster_mine_positions[1].x_m,
      y_m = caster_mine_positions[1].y_m,
    }, events[1])
    assert.are.equal(Protocol.EVENT_TYPES.SKILL_CAST, events[2].event_type)
    assert.are.same(events, encode_events(events, 1))
  end)

  it("释放者阵亡后地雷留场并正确归属击杀，离房时清理其全部地雷", function()
    do
      local caster_spawn = { x_m = 0, y_m = 0, heading_rad = 0 }
      local killer_spawn = { x_m = 60, y_m = 0, heading_rad = math.pi }
      local enemy_spawn = { x_m = -36, y_m = 0, heading_rad = 0 }
      local rng = build_rng({ caster_spawn, killer_spawn, enemy_spawn }, {
        { roll = DISGUISE_MINE_ROLL, at_spawn = caster_spawn },
      })
      local sim = Core.Simulation.new({ rng = rng, npc_enabled = false })
      submit_spawns(sim, { "acc-caster", "acc-killer", "acc-enemy" })
      step_to(sim, NATURAL_SPAWN_INTERVAL_TICKS + 1)
      local caster_id = find_snake(sim:snapshot(), "acc-caster").entity_id
      submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.DISGUISE_MINE, NATURAL_SPAWN_INTERVAL_TICKS + 2)
      step_to(sim, NATURAL_SPAWN_INTERVAL_TICKS + 2)
      local mine = sim:snapshot().placed[1]

      step_to(sim, 92)
      assert.is_nil(find_snake(sim:snapshot(), "acc-caster"))
      assert.are.equal(1, #sim:snapshot().placed)
      assert.are.equal(mine.entity_id, sim:snapshot().placed[1].entity_id)
      sim:drain_events()

      step_to(sim, 112)
      assert.is_nil(find_snake(sim:snapshot(), "acc-enemy"))
      assert.are.equal(0, #sim:snapshot().placed)
      local events = sim:drain_events()
      local kill_event = nil
      local delta_event = nil
      for i = 1, #events do
        if events[i].event_type == Protocol.EVENT_TYPES.KILL then
          kill_event = events[i]
        elseif events[i].event_type == Protocol.EVENT_TYPES.LEADERBOARD_DELTA then
          delta_event = events[i]
        end
      end
      assert.is_not_nil(kill_event)
      assert.are.equal(caster_id, kill_event.killer_id)
      assert.are.equal(Protocol.DEATH_CAUSES.DISGUISE_MINE, kill_event.cause)
      assert.is_not_nil(delta_event)
      assert.are.equal("acc-caster", delta_event.account_id)
      assert.are.equal(1, delta_event.delta)
    end

    do
      local other_spawn = { x_m = 0, y_m = 40, heading_rad = 0 }
      local caster_spawn = { x_m = 0, y_m = 0, heading_rad = 0 }
      local rng = build_rng({ other_spawn, caster_spawn }, {
        { roll = DISGUISE_MINE_ROLL, at_spawn = other_spawn },
        { roll = DISGUISE_MINE_ROLL, at_spawn = caster_spawn },
        { roll = DISGUISE_MINE_ROLL, at_spawn = caster_spawn },
      })
      local sim = Core.Simulation.new({ rng = rng, npc_enabled = false })
      submit_spawns(sim, { "acc-other", "acc-caster" })
      step_to(sim, NATURAL_SPAWN_INTERVAL_TICKS + 1)
      submit_cast(sim, "acc-other", 3, Protocol.SKILLS.DISGUISE_MINE, NATURAL_SPAWN_INTERVAL_TICKS + 2)
      step_to(sim, NATURAL_SPAWN_INTERVAL_TICKS * 2 + 1)
      submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.DISGUISE_MINE, NATURAL_SPAWN_INTERVAL_TICKS * 2 + 2)
      step_to(sim, NATURAL_SPAWN_INTERVAL_TICKS * 3 + 1)
      submit_cast(sim, "acc-caster", 4, Protocol.SKILLS.DISGUISE_MINE, NATURAL_SPAWN_INTERVAL_TICKS * 3 + 2)
      step_to(sim, NATURAL_SPAWN_INTERVAL_TICKS * 3 + 2)
      local before_leave = sim:snapshot()
      assert.are.equal(3, #before_leave.placed)
      local other_mine_id = before_leave.placed[1].entity_id

      assert.is_true(sim:leave("acc-caster"))
      local after_leave = sim:snapshot()
      assert.are.equal(1, #after_leave.placed)
      assert.are.equal(other_mine_id, after_leave.placed[1].entity_id)
    end
  end)

  it("can_cast 仅允许存活且持有 DisguiseMine 的蛇释放", function()
    local skill = Protocol.SKILLS.DISGUISE_MINE
    assert.is_true(Core.Skills.can_cast({ in_use = true, held_skill = skill }, skill))
    assert.is_false(Core.Skills.can_cast({ in_use = false, held_skill = skill }, skill))
    assert.is_false(Core.Skills.can_cast({ in_use = true, leaving = true, held_skill = skill }, skill))
    assert.is_false(Core.Skills.can_cast({
      in_use = true,
      pending_death_cause = Protocol.DEATH_CAUSES.WALL,
      held_skill = skill,
    }, skill))
    assert.is_false(Core.Skills.can_cast({
      in_use = true,
      held_skill = Protocol.SKILLS.GOLDEN_BELL,
    }, skill))
  end)
end)
