local Core = require("tests.support.player_core")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local FakeRng = require("tests.support.fake_rng")

local Config = Kernel.Config
local Formulas = Kernel.Formulas

local EPSILON = 1e-9
local SPAWN_TICK = 1
local SPAWN_PROTECTION_TICKS = Config.SPAWN.PROTECTION_S * Config.TICK_RATE
local NATURAL_SPAWN_INTERVAL_TICKS = assert(math.tointeger(
  Config.TICK_RATE / Config.NATURAL_SPAWN_POOL.RATE_PER_S
))
local BASE_STEP_M = Formulas.effectiveSpeedMps(0, 0, false, false, false) / Config.TICK_RATE
local SLASH_EFFECT_TICKS = assert(math.tointeger(
  Config.SKILLS.Scalpel.SLASH_EFFECT_DURATION_S * Config.TICK_RATE
))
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
local SCALPEL_ROLL = 881
local GOLDEN_BELL_ROLL = 901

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

-- 自然刷新第 index 次发生在 index * 6 tick，蛇头在下一 tick 吸附阶段已前进 index * 6 - 1 步。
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
end

local function find_snake(snapshot, account_id)
  for i = 1, #snapshot.snakes do
    if snapshot.snakes[i].account_id == account_id then
      return snapshot.snakes[i]
    end
  end
  return nil
end

local function drop_pickups(snapshot)
  local result = {}
  for i = 1, #snapshot.pickups do
    local pickup = snapshot.pickups[i]
    if pickup.pool == Protocol.PICKUP_POOLS.DROP then
      result[#result + 1] = pickup
    end
  end
  return result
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

local function encode_events(events)
  local message = Protocol.new_message(Protocol.MESSAGE_TYPES.EVENT, 1, {
    events = events,
  })
  local wire, encode_err = Protocol.encode(message)
  assert.is_string(wire, tostring(encode_err))
  local decoded, decode_err = Protocol.decode(wire)
  assert.is_nil(decode_err, tostring(decode_err))
  return decoded.events
end

local function encode_snapshot(snapshot, seq)
  local message = Protocol.new_message(Protocol.MESSAGE_TYPES.SNAPSHOT, seq, {
    tick = snapshot.tick,
    snakes = snapshot.snakes,
    pickups = snapshot.pickups,
    placed = snapshot.placed,
    projectiles = snapshot.projectiles,
    effects = snapshot.effects,
    revive_waiting = snapshot.revive_waiting,
  })
  local wire, encode_err = Protocol.encode(message)
  assert.is_string(wire, tostring(encode_err))
  local decoded, decode_err = Protocol.decode(wire)
  assert.is_nil(decode_err, tostring(decode_err))
  return decoded
end

describe("server.arena 公开门面：Scalpel 手术刀", function()
  it("释放手术刀消耗头顶技能，生成 ScalpelSlash 几何快照与事件并按 tick 清理", function()
    local caster_spawn = { x_m = -80, y_m = 0, heading_rad = 0 }
    local rng = build_rng({ caster_spawn }, {
      { roll = SCALPEL_ROLL, at_spawn = caster_spawn },
    })
    local sim = Core.Simulation.new({ rng = rng })
    local accounts = { "acc-caster" }
    submit_spawns(sim, accounts)

    step_to(sim, NATURAL_SPAWN_INTERVAL_TICKS + 1)
    local holding = find_snake(sim:snapshot(), "acc-caster")
    assert.are.equal(Protocol.SKILLS.SCALPEL, holding.held_skill)
    assert.is_true(Core.Skills.can_cast(holding, Protocol.SKILLS.SCALPEL))
    assert.is_false(Core.Skills.can_cast(holding, Protocol.SKILLS.GOLDEN_BELL))
    sim:drain_events()

    local cast_tick = NATURAL_SPAWN_INTERVAL_TICKS + 2
    local caster_before = find_snake(sim:snapshot(), "acc-caster")
    submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.SCALPEL, cast_tick)
    assert.are.equal(cast_tick, sim:step())

    local snapshot = sim:snapshot()
    local caster = find_snake(snapshot, "acc-caster")
    assert.is_not_nil(caster)
    assert.is_nil(caster.held_skill)
    assert.are.equal(1, #snapshot.effects)
    local effect = snapshot.effects[1]
    assert.are.equal("integer", math.type(effect.entity_id))
    assert.are.equal(Protocol.EFFECT_KINDS.SCALPEL_SLASH, effect.kind)
    assert.are.equal(caster.entity_id, effect.owner_id)
    assert.is_near(caster_before.x_m, effect.x_m, EPSILON)
    assert.is_near(caster_before.y_m, effect.y_m, EPSILON)
    assert.is_near(caster_before.heading_rad, effect.heading_rad, EPSILON)
    assert.are.equal(Config.SKILLS.Scalpel.LENGTH_M, effect.length_m)
    assert.are.equal(Config.SKILLS.Scalpel.WIDTH_M, effect.width_m)
    assert.are.equal(SLASH_EFFECT_TICKS, effect.remaining_ticks)
    assert.are.equal("integer", math.type(effect.remaining_ticks))

    local events = sim:drain_events()
    assert.are.equal(1, #events)
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.SKILL_CAST,
      tick = cast_tick,
      entity_id = caster.entity_id,
      skill = Protocol.SKILLS.SCALPEL,
      x_m = caster_before.x_m,
      y_m = caster_before.y_m,
      heading_rad = caster_before.heading_rad,
      length_m = Config.SKILLS.Scalpel.LENGTH_M,
      width_m = Config.SKILLS.Scalpel.WIDTH_M,
      duration_ticks = SLASH_EFFECT_TICKS,
    }, events[1])
    assert.are.same(events, encode_events(events))

    local encoded_snapshot = encode_snapshot(snapshot, 1)
    assert.are.equal(1, #encoded_snapshot.effects)
    assert.are.equal(Protocol.EFFECT_KINDS.SCALPEL_SLASH, encoded_snapshot.effects[1].kind)
    assert.are.equal(SLASH_EFFECT_TICKS, encoded_snapshot.effects[1].remaining_ticks)

    step_to(sim, cast_tick + SLASH_EFFECT_TICKS - 1)
    local ticking = sim:snapshot()
    assert.are.equal(1, #ticking.effects)
    assert.are.equal(1, ticking.effects[1].remaining_ticks)
    assert.are.same({}, sim:drain_events())

    step_to(sim, cast_tick + SLASH_EFFECT_TICKS)
    local finished = sim:snapshot()
    assert.are.same({}, finished.effects)
    assert.are.same({}, sim:drain_events())

    local recast_tick = cast_tick + SLASH_EFFECT_TICKS + 1
    submit_cast(sim, "acc-caster", 4, Protocol.SKILLS.SCALPEL, recast_tick)
    step_to(sim, recast_tick)
    assert.are.same({}, sim:snapshot().effects)
    assert.are.same({}, sim:drain_events())
  end)

  it("斩中矩形内敌方蛇头直接击杀并归属释放者，不伤自身", function()
    local caster_spawn = { x_m = -80, y_m = 0, heading_rad = 0 }
    local target_spawn = { x_m = -73.5, y_m = 0, heading_rad = 0 }
    local rng = build_rng({ caster_spawn, target_spawn }, {
      { roll = SCALPEL_ROLL, at_spawn = caster_spawn },
    })
    local sim = Core.Simulation.new({ rng = rng })
    local accounts = { "acc-caster", "acc-target" }
    submit_spawns(sim, accounts, {
      ["acc-target"] = { SNAKE_BODY = 2 },
    })

    local cast_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS
    step_to(sim, cast_tick - 1)
    local before = sim:snapshot()
    local caster_before = find_snake(before, "acc-caster")
    local target_before = find_snake(before, "acc-target")
    assert.are.equal(Protocol.SKILLS.SCALPEL, caster_before.held_skill)
    assert.are.equal(1, caster_before.buffs.protection_ticks)
    assert.are.equal(1, target_before.buffs.protection_ticks)
    assert.are.equal(3, #target_before.segments)
    assert.are.equal(30, target_before.score)
    sim:drain_events()

    submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.SCALPEL, cast_tick)
    assert.are.equal(cast_tick, sim:step())

    local snapshot = sim:snapshot()
    local caster = find_snake(snapshot, "acc-caster")
    assert.is_not_nil(caster)
    assert.is_nil(caster.held_skill)
    assert.are.equal(10, caster.score)
    assert.are.equal(1, #caster.segments)
    assert.is_nil(find_snake(snapshot, "acc-target"))
    assert.are.equal(1, #snapshot.effects)
    local drops = drop_pickups(snapshot)
    assert.are.equal(1, #drops)
    local drop = drops[1]
    assert.are.equal(Protocol.PICKUP_KINDS.FOOD10, drop.pickup_kind)
    assert.are.equal(Protocol.PICKUP_POOLS.DROP, drop.pool)
    assert.is_near(target_before.segments[1].x_m, drop.x_m, EPSILON)
    assert.is_near(target_before.segments[1].y_m, drop.y_m, EPSILON)
    assert.are.equal(1, #snapshot.revive_waiting)
    assert.are.equal("acc-target", snapshot.revive_waiting[1].account_id)
    assert.are.equal(target_before.entity_id, snapshot.revive_waiting[1].entity_id)
    assert.are.equal(
      Config.REVIVE.WAIT_BASE_S * Config.TICK_RATE,
      snapshot.revive_waiting[1].remaining_ticks
    )

    local events = sim:drain_events()
    assert.are.equal(5, #events)
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.SKILL_CAST,
      tick = cast_tick,
      entity_id = caster.entity_id,
      skill = Protocol.SKILLS.SCALPEL,
      x_m = caster_before.x_m,
      y_m = caster_before.y_m,
      heading_rad = caster_before.heading_rad,
      length_m = Config.SKILLS.Scalpel.LENGTH_M,
      width_m = Config.SKILLS.Scalpel.WIDTH_M,
      duration_ticks = SLASH_EFFECT_TICKS,
    }, events[1])
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.DEATH,
      tick = cast_tick,
      entity_id = target_before.entity_id,
      cause = Protocol.DEATH_CAUSES.SCALPEL,
      killer_id = caster.entity_id,
      x_m = target_before.x_m,
      y_m = target_before.y_m,
    }, events[2])
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.KILL,
      tick = cast_tick,
      killer_id = caster.entity_id,
      victim_id = target_before.entity_id,
      cause = Protocol.DEATH_CAUSES.SCALPEL,
    }, events[3])
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.LEADERBOARD_DELTA,
      tick = cast_tick,
      board = Protocol.LEADERBOARD_BOARDS.KILLS,
      account_id = "acc-caster",
      delta = 1,
    }, events[4])
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.DROP,
      tick = cast_tick,
      pickup_id = drop.entity_id,
      pickup_kind = Protocol.PICKUP_KINDS.FOOD10,
      source_entity_id = target_before.entity_id,
      x_m = drop.x_m,
      y_m = drop.y_m,
    }, events[5])
    assert.are.same(events, encode_events(events))
    assert.are.equal(1, #encode_snapshot(snapshot, 1).effects)
  end)

  it("矩形外（超宽、超长、背后）的敌方蛇头不被斩中", function()
    local caster_spawn = { x_m = -80, y_m = 0, heading_rad = 0 }
    local wide_spawn = { x_m = -73.5, y_m = 1.2, heading_rad = 0 }
    local far_spawn = { x_m = -64, y_m = 0, heading_rad = 0 }
    local behind_spawn = { x_m = -88, y_m = 0, heading_rad = 0 }
    local rng = build_rng(
      { caster_spawn, wide_spawn, far_spawn, behind_spawn },
      { { roll = SCALPEL_ROLL, at_spawn = caster_spawn } }
    )
    local sim = Core.Simulation.new({ rng = rng })
    local accounts = { "acc-caster", "acc-wide", "acc-far", "acc-behind" }
    submit_spawns(sim, accounts)

    local cast_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS
    step_to(sim, cast_tick - 1)
    assert.are.equal(Protocol.SKILLS.SCALPEL, find_snake(sim:snapshot(), "acc-caster").held_skill)
    sim:drain_events()

    submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.SCALPEL, cast_tick)
    assert.are.equal(cast_tick, sim:step())

    local snapshot = sim:snapshot()
    assert.is_not_nil(find_snake(snapshot, "acc-caster"))
    assert.is_not_nil(find_snake(snapshot, "acc-wide"))
    assert.is_not_nil(find_snake(snapshot, "acc-far"))
    assert.is_not_nil(find_snake(snapshot, "acc-behind"))
    assert.are.same({}, drop_pickups(snapshot))
    assert.are.equal(1, #snapshot.effects)
    assert.are.same({}, snapshot.revive_waiting)
    local events = sim:drain_events()
    assert.are.equal(1, #events)
    assert.are.equal(Protocol.EVENT_TYPES.SKILL_CAST, events[1].event_type)
  end)

  it("仅命中敌方蛇身时自最靠前被斩节起爆出 Food10、扣分保留余数并缩短蛇身", function()
    local caster_spawn = { x_m = -80, y_m = 0, heading_rad = 0 }
    local target_spawn = { x_m = -68.4, y_m = 0, heading_rad = 0 }
    local rng = build_rng({ caster_spawn, target_spawn }, {
      { roll = FOOD1_ROLL, at_spawn = target_spawn },
      { roll = SCALPEL_ROLL, at_spawn = caster_spawn },
    })
    local sim = Core.Simulation.new({ rng = rng })
    local accounts = { "acc-caster", "acc-target" }
    submit_spawns(sim, accounts, {
      ["acc-target"] = { SNAKE_BODY = 2 },
    })

    local cast_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS
    step_to(sim, cast_tick - 1)
    local before = sim:snapshot()
    local caster_before = find_snake(before, "acc-caster")
    local target_before = find_snake(before, "acc-target")
    assert.are.equal(Protocol.SKILLS.SCALPEL, caster_before.held_skill)
    assert.are.equal(31, target_before.score)
    assert.are.equal(3, #target_before.segments)
    assert.is_true(target_before.segments[1].x_m - caster_before.x_m > Config.SKILLS.Scalpel.LENGTH_M)
    assert.is_true(target_before.segments[2].x_m - caster_before.x_m <= Config.SKILLS.Scalpel.LENGTH_M)
    assert.is_true(target_before.segments[3].x_m - caster_before.x_m <= Config.SKILLS.Scalpel.LENGTH_M)
    sim:drain_events()

    submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.SCALPEL, cast_tick)
    assert.are.equal(cast_tick, sim:step())

    local snapshot = sim:snapshot()
    local caster = find_snake(snapshot, "acc-caster")
    local target = find_snake(snapshot, "acc-target")
    assert.is_not_nil(caster)
    assert.is_not_nil(target)
    assert.is_nil(caster.held_skill)
    assert.is_nil(target.held_skill)
    assert.are.equal(11, target.score)
    assert.are.equal(1, #target.segments)
    assert.are.same({}, snapshot.revive_waiting)

    local drops = drop_pickups(snapshot)
    assert.are.equal(2, #drops)
    assert.are.equal(Protocol.PICKUP_KINDS.FOOD10, drops[1].pickup_kind)
    assert.are.equal(Protocol.PICKUP_KINDS.FOOD10, drops[2].pickup_kind)
    assert.are.equal(Protocol.PICKUP_POOLS.DROP, drops[1].pool)
    assert.are.equal(Protocol.PICKUP_POOLS.DROP, drops[2].pool)
    assert.are.equal(
      Config.DROP_POOL.ITEM_LIFETIME_S * Config.TICK_RATE,
      drops[1].expires_in_ticks
    )
    assert.is_nil(drops[1].cooldown_entity_id)
    assert.is_nil(drops[1].cooldown_ticks)
    assert.is_near(target_before.segments[2].x_m, drops[1].x_m, EPSILON)
    assert.is_near(target_before.segments[2].y_m, drops[1].y_m, EPSILON)
    assert.is_near(target_before.segments[3].x_m, drops[2].x_m, EPSILON)
    assert.is_near(target_before.segments[3].y_m, drops[2].y_m, EPSILON)

    local events = sim:drain_events()
    assert.are.equal(4, #events)
    assert.are.equal(Protocol.EVENT_TYPES.SKILL_CAST, events[1].event_type)
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.SKILL_HIT,
      tick = cast_tick,
      entity_id = caster.entity_id,
      victim_id = target_before.entity_id,
      skill = Protocol.SKILLS.SCALPEL,
      x_m = target_before.segments[2].x_m,
      y_m = target_before.segments[2].y_m,
      score_delta = -20,
    }, events[2])
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.DROP,
      tick = cast_tick,
      pickup_id = drops[1].entity_id,
      pickup_kind = Protocol.PICKUP_KINDS.FOOD10,
      source_entity_id = target_before.entity_id,
      x_m = drops[1].x_m,
      y_m = drops[1].y_m,
    }, events[3])
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.DROP,
      tick = cast_tick,
      pickup_id = drops[2].entity_id,
      pickup_kind = Protocol.PICKUP_KINDS.FOOD10,
      source_entity_id = target_before.entity_id,
      x_m = drops[2].x_m,
      y_m = drops[2].y_m,
    }, events[4])
    assert.are.same(events, encode_events(events))
    local encoded = encode_snapshot(snapshot, 1)
    assert.are.equal(2, #drop_pickups(encoded))
  end)

  it("斩断第 1 节致积分 < 10 时立即走统一死亡结算", function()
    local caster_spawn = { x_m = -80, y_m = 0, heading_rad = 0 }
    local target_spawn = { x_m = -69.5, y_m = 0, heading_rad = 0 }
    local rng = build_rng({ caster_spawn, target_spawn }, {
      { roll = FOOD1_ROLL, at_spawn = target_spawn },
      { roll = SCALPEL_ROLL, at_spawn = caster_spawn },
      { roll = GOLDEN_BELL_ROLL, at_spawn = target_spawn },
    })
    local sim = Core.Simulation.new({ rng = rng })
    local accounts = { "acc-caster", "acc-target" }
    submit_spawns(sim, accounts, {
      ["acc-target"] = { SNAKE_BODY = 2 },
    })

    local cast_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS
    step_to(sim, cast_tick - 1)
    local before = sim:snapshot()
    local caster_before = find_snake(before, "acc-caster")
    local target_before = find_snake(before, "acc-target")
    assert.are.equal(Protocol.SKILLS.SCALPEL, caster_before.held_skill)
    assert.are.equal(Protocol.SKILLS.GOLDEN_BELL, target_before.held_skill)
    assert.are.equal(31, target_before.score)
    assert.are.equal(3, #target_before.segments)
    assert.is_true(target_before.x_m - caster_before.x_m > Config.SKILLS.Scalpel.LENGTH_M)
    assert.is_true(target_before.segments[1].x_m - caster_before.x_m <= Config.SKILLS.Scalpel.LENGTH_M)
    sim:drain_events()

    submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.SCALPEL, cast_tick)
    assert.are.equal(cast_tick, sim:step())

    local snapshot = sim:snapshot()
    assert.is_not_nil(find_snake(snapshot, "acc-caster"))
    assert.is_nil(find_snake(snapshot, "acc-target"))
    assert.are.equal(1, #snapshot.revive_waiting)
    assert.are.equal("acc-target", snapshot.revive_waiting[1].account_id)
    assert.are.equal(
      Config.REVIVE.WAIT_BASE_S * Config.TICK_RATE,
      snapshot.revive_waiting[1].remaining_ticks
    )

    local drops = drop_pickups(snapshot)
    assert.are.equal(5, #drops)
    local food10_count = 0
    local golden_bell_count = 0
    for i = 1, #drops do
      if drops[i].pickup_kind == Protocol.PICKUP_KINDS.FOOD10 then
        food10_count = food10_count + 1
      elseif drops[i].pickup_kind == Protocol.PICKUP_KINDS.GOLDEN_BELL then
        golden_bell_count = golden_bell_count + 1
      end
    end
    assert.are.equal(4, food10_count)
    assert.are.equal(1, golden_bell_count)
    assert.is_near(target_before.segments[1].x_m, drops[1].x_m, EPSILON)
    assert.is_near(target_before.segments[1].y_m, drops[1].y_m, EPSILON)
    assert.is_near(target_before.segments[2].x_m, drops[2].x_m, EPSILON)
    assert.is_near(target_before.segments[2].y_m, drops[2].y_m, EPSILON)
    assert.is_near(target_before.segments[3].x_m, drops[3].x_m, EPSILON)
    assert.is_near(target_before.segments[3].y_m, drops[3].y_m, EPSILON)
    assert.is_near(target_before.x_m, drops[4].x_m, EPSILON)
    assert.is_near(target_before.y_m, drops[4].y_m, EPSILON)
    assert.is_near(target_before.x_m, drops[5].x_m, EPSILON)
    assert.is_near(target_before.y_m, drops[5].y_m, EPSILON)

    local events = sim:drain_events()
    assert.are.equal(10, #events)
    assert.are.equal(Protocol.EVENT_TYPES.SKILL_CAST, events[1].event_type)
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.SKILL_HIT,
      tick = cast_tick,
      entity_id = caster_before.entity_id,
      victim_id = target_before.entity_id,
      skill = Protocol.SKILLS.SCALPEL,
      x_m = target_before.segments[1].x_m,
      y_m = target_before.segments[1].y_m,
      score_delta = -30,
    }, events[2])
    assert.are.equal(Protocol.EVENT_TYPES.DROP, events[3].event_type)
    assert.are.equal(Protocol.EVENT_TYPES.DROP, events[4].event_type)
    assert.are.equal(Protocol.EVENT_TYPES.DROP, events[5].event_type)
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.DEATH,
      tick = cast_tick,
      entity_id = target_before.entity_id,
      cause = Protocol.DEATH_CAUSES.SCALPEL,
      killer_id = caster_before.entity_id,
      x_m = target_before.x_m,
      y_m = target_before.y_m,
    }, events[6])
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.KILL,
      tick = cast_tick,
      killer_id = caster_before.entity_id,
      victim_id = target_before.entity_id,
      cause = Protocol.DEATH_CAUSES.SCALPEL,
    }, events[7])
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.LEADERBOARD_DELTA,
      tick = cast_tick,
      board = Protocol.LEADERBOARD_BOARDS.KILLS,
      account_id = "acc-caster",
      delta = 1,
    }, events[8])
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.DROP,
      tick = cast_tick,
      pickup_id = drops[4].entity_id,
      pickup_kind = Protocol.PICKUP_KINDS.FOOD10,
      source_entity_id = target_before.entity_id,
      x_m = drops[4].x_m,
      y_m = drops[4].y_m,
    }, events[9])
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.DROP,
      tick = cast_tick,
      pickup_id = drops[5].entity_id,
      pickup_kind = Protocol.PICKUP_KINDS.GOLDEN_BELL,
      source_entity_id = target_before.entity_id,
      x_m = drops[5].x_m,
      y_m = drops[5].y_m,
    }, events[10])
    assert.are.same(events, encode_events(events))
  end)

  it("GoldenBell 目标整次斩击无效：不击杀、不切段、不扣分、不掉落", function()
    local caster_spawn = { x_m = -80, y_m = 0, heading_rad = 0 }
    local target_spawn = { x_m = -73.5, y_m = 0, heading_rad = 0 }
    local rng = build_rng({ caster_spawn, target_spawn }, {
      { roll = GOLDEN_BELL_ROLL, at_spawn = target_spawn },
      { roll = SCALPEL_ROLL, at_spawn = caster_spawn },
    })
    local sim = Core.Simulation.new({ rng = rng })
    local accounts = { "acc-caster", "acc-target" }
    submit_spawns(sim, accounts, {
      ["acc-target"] = { SNAKE_BODY = 2 },
    })

    step_to(sim, 7)
    assert.are.equal(
      Protocol.SKILLS.GOLDEN_BELL,
      find_snake(sim:snapshot(), "acc-target").held_skill
    )
    sim:drain_events()
    submit_cast(sim, "acc-target", 3, Protocol.SKILLS.GOLDEN_BELL, 8)
    step_to(sim, 8)
    assert.is_true(
      find_snake(sim:snapshot(), "acc-target").buffs.golden_bell_ticks > 0
    )
    sim:drain_events()

    local cast_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS
    step_to(sim, cast_tick - 1)
    local before = sim:snapshot()
    local caster_before = find_snake(before, "acc-caster")
    local target_before = find_snake(before, "acc-target")
    assert.are.equal(Protocol.SKILLS.SCALPEL, caster_before.held_skill)
    assert.are.equal(30, target_before.score)
    assert.are.equal(3, #target_before.segments)
    assert.is_true(target_before.buffs.golden_bell_ticks > 0)
    assert.is_true(Core.Collision.is_invulnerable(target_before))
    assert.is_true(target_before.x_m - caster_before.x_m < Config.SKILLS.Scalpel.LENGTH_M)
    sim:drain_events()

    submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.SCALPEL, cast_tick)
    assert.are.equal(cast_tick, sim:step())

    local snapshot = sim:snapshot()
    local caster = find_snake(snapshot, "acc-caster")
    local target = find_snake(snapshot, "acc-target")
    assert.is_not_nil(caster)
    assert.is_not_nil(target)
    assert.is_nil(caster.held_skill)
    assert.are.equal(0, target.buffs.protection_ticks)
    assert.is_true(target.buffs.golden_bell_ticks > 0)
    assert.are.equal(30, target.score)
    assert.are.equal(3, #target.segments)
    assert.are.same({}, drop_pickups(snapshot))
    assert.are.same({}, snapshot.revive_waiting)
    assert.are.equal(1, #snapshot.effects)

    local events = sim:drain_events()
    assert.are.equal(1, #events)
    assert.are.equal(Protocol.EVENT_TYPES.SKILL_CAST, events[1].event_type)
  end)

  it("出生保护目标整次斩击无效：不击杀、不切段、不扣分、不掉落", function()
    local caster_spawn = { x_m = -80, y_m = 0, heading_rad = 0 }
    local target_spawn = { x_m = -73.5, y_m = 0, heading_rad = 0 }
    local rng = build_rng({ caster_spawn, target_spawn }, {
      { roll = SCALPEL_ROLL, at_spawn = caster_spawn },
    })
    local sim = Core.Simulation.new({ rng = rng })
    local accounts = { "acc-caster", "acc-target" }
    submit_spawns(sim, accounts, {
      ["acc-target"] = { SNAKE_BODY = 2 },
    })

    local cast_tick = 14
    step_to(sim, cast_tick - 1)
    local before = sim:snapshot()
    local caster_before = find_snake(before, "acc-caster")
    local target_before = find_snake(before, "acc-target")
    assert.are.equal(Protocol.SKILLS.SCALPEL, caster_before.held_skill)
    assert.are.equal(30, target_before.score)
    assert.are.equal(3, #target_before.segments)
    assert.is_true(target_before.buffs.protection_ticks > 0)
    assert.is_true(Core.Collision.is_invulnerable(target_before))
    assert.is_true(target_before.x_m - caster_before.x_m < Config.SKILLS.Scalpel.LENGTH_M)
    sim:drain_events()

    submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.SCALPEL, cast_tick)
    assert.are.equal(cast_tick, sim:step())

    local snapshot = sim:snapshot()
    local caster = find_snake(snapshot, "acc-caster")
    local target = find_snake(snapshot, "acc-target")
    assert.is_not_nil(caster)
    assert.is_not_nil(target)
    assert.is_nil(caster.held_skill)
    assert.are.equal(30, target.score)
    assert.are.equal(3, #target.segments)
    assert.is_true(target.buffs.protection_ticks > 0)
    assert.are.same({}, drop_pickups(snapshot))
    assert.are.same({}, snapshot.revive_waiting)
    assert.are.equal(1, #snapshot.effects)

    local events = sim:drain_events()
    assert.are.equal(1, #events)
    assert.are.equal(Protocol.EVENT_TYPES.SKILL_CAST, events[1].event_type)
  end)

  it("斩击几何随当前朝向旋转", function()
    local heading_rad = math.pi / 2
    local caster_spawn = { x_m = 0, y_m = -80, heading_rad = heading_rad }
    local front_spawn = { x_m = 0, y_m = -73.5, heading_rad = heading_rad }
    local side_spawn = { x_m = 8, y_m = -73.5, heading_rad = heading_rad }
    local far_spawn = { x_m = 0, y_m = -64, heading_rad = heading_rad }
    local rng = build_rng(
      { caster_spawn, front_spawn, side_spawn, far_spawn },
      { { roll = SCALPEL_ROLL, at_spawn = caster_spawn } }
    )
    local sim = Core.Simulation.new({ rng = rng })
    local accounts = { "acc-caster", "acc-front", "acc-side", "acc-far" }
    submit_spawns(sim, accounts)

    local cast_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS
    step_to(sim, cast_tick - 1)
    local before = sim:snapshot()
    local caster_before = find_snake(before, "acc-caster")
    local front_before = find_snake(before, "acc-front")
    local side_before = find_snake(before, "acc-side")
    assert.are.equal(Protocol.SKILLS.SCALPEL, caster_before.held_skill)
    local dir_x_m = math.cos(heading_rad)
    local dir_y_m = math.sin(heading_rad)
    local front_dx_m = front_before.x_m - caster_before.x_m
    local front_dy_m = front_before.y_m - caster_before.y_m
    assert.is_near(6.5, front_dx_m * dir_x_m + front_dy_m * dir_y_m, EPSILON)
    assert.is_near(0, math.abs(front_dy_m * dir_x_m - front_dx_m * dir_y_m), EPSILON)
    local side_dx_m = side_before.x_m - caster_before.x_m
    local side_dy_m = side_before.y_m - caster_before.y_m
    assert.is_near(6.5, side_dx_m * dir_x_m + side_dy_m * dir_y_m, EPSILON)
    assert.is_near(8, math.abs(side_dy_m * dir_x_m - side_dx_m * dir_y_m), EPSILON)
    sim:drain_events()

    submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.SCALPEL, cast_tick)
    assert.are.equal(cast_tick, sim:step())

    local snapshot = sim:snapshot()
    assert.is_not_nil(find_snake(snapshot, "acc-caster"))
    assert.is_nil(find_snake(snapshot, "acc-front"))
    assert.is_not_nil(find_snake(snapshot, "acc-side"))
    assert.is_not_nil(find_snake(snapshot, "acc-far"))
    assert.are.equal(1, #drop_pickups(snapshot))
    local events = sim:drain_events()
    assert.are.equal(5, #events)
    assert.are.equal(Protocol.EVENT_TYPES.SKILL_CAST, events[1].event_type)
    assert.are.equal(Protocol.EVENT_TYPES.DEATH, events[2].event_type)
    assert.are.equal(front_before.entity_id, events[2].entity_id)
    assert.are.equal(Protocol.DEATH_CAUSES.SCALPEL, events[2].cause)
    assert.are.equal(caster_before.entity_id, events[2].killer_id)
  end)

  it("矩形长宽边界按闭区间判定", function()
    local caster_spawn = { x_m = -80, y_m = 0, heading_rad = 0 }
    local boundary_spawn = { x_m = -70.01, y_m = 1.0, heading_rad = 0 }
    local rng = build_rng({ caster_spawn, boundary_spawn }, {
      { roll = SCALPEL_ROLL, at_spawn = caster_spawn },
    })
    local sim = Core.Simulation.new({ rng = rng })
    local accounts = { "acc-caster", "acc-boundary" }
    submit_spawns(sim, accounts)

    local cast_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS
    step_to(sim, cast_tick - 1)
    local before = sim:snapshot()
    local caster_before = find_snake(before, "acc-caster")
    local boundary_before = find_snake(before, "acc-boundary")
    assert.are.equal(Protocol.SKILLS.SCALPEL, caster_before.held_skill)
    assert.is_near(9.99, boundary_before.x_m - caster_before.x_m, 1e-6)
    assert.is_near(1.0, boundary_before.y_m - caster_before.y_m, 1e-6)
    sim:drain_events()

    submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.SCALPEL, cast_tick)
    assert.are.equal(cast_tick, sim:step())

    local snapshot = sim:snapshot()
    assert.is_nil(find_snake(snapshot, "acc-boundary"))
    assert.are.equal(1, #drop_pickups(snapshot))
    local events = sim:drain_events()
    assert.are.equal(5, #events)
    assert.are.equal(Protocol.EVENT_TYPES.DEATH, events[2].event_type)
    assert.are.equal(boundary_before.entity_id, events[2].entity_id)
  end)

  it("单次斩击按每条受击蛇分别结算爆头击杀与切段", function()
    local caster_spawn = { x_m = -80, y_m = 0, heading_rad = 0 }
    local headshot_spawn = { x_m = -74.0, y_m = -0.99, heading_rad = 0 }
    local cut_spawn = { x_m = -68.2, y_m = 0.99, heading_rad = 0 }
    local rng = build_rng({ caster_spawn, headshot_spawn, cut_spawn }, {
      { roll = SCALPEL_ROLL, at_spawn = caster_spawn },
    })
    local sim = Core.Simulation.new({ rng = rng })
    local accounts = { "acc-caster", "acc-headshot", "acc-cut" }
    submit_spawns(sim, accounts, {
      ["acc-cut"] = { SNAKE_BODY = 1 },
    })

    local cast_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS
    step_to(sim, cast_tick - 1)
    local before = sim:snapshot()
    local caster_before = find_snake(before, "acc-caster")
    local headshot_before = find_snake(before, "acc-headshot")
    local cut_before = find_snake(before, "acc-cut")
    assert.are.equal(Protocol.SKILLS.SCALPEL, caster_before.held_skill)
    assert.are.equal(20, cut_before.score)
    assert.are.equal(2, #cut_before.segments)
    assert.is_true(cut_before.segments[1].x_m - caster_before.x_m > Config.SKILLS.Scalpel.LENGTH_M)
    assert.is_true(cut_before.segments[2].x_m - caster_before.x_m <= Config.SKILLS.Scalpel.LENGTH_M)
    sim:drain_events()

    submit_cast(sim, "acc-caster", 3, Protocol.SKILLS.SCALPEL, cast_tick)
    assert.are.equal(cast_tick, sim:step())

    local snapshot = sim:snapshot()
    local cut_after = find_snake(snapshot, "acc-cut")
    assert.is_nil(find_snake(snapshot, "acc-headshot"))
    assert.is_not_nil(cut_after)
    assert.are.equal(10, cut_after.score)
    assert.are.equal(1, #cut_after.segments)
    local drops = drop_pickups(snapshot)
    assert.are.equal(2, #drops)
    assert.is_near(cut_before.segments[2].x_m, drops[1].x_m, EPSILON)
    assert.is_near(cut_before.segments[2].y_m, drops[1].y_m, EPSILON)
    assert.is_near(headshot_before.segments[1].x_m, drops[2].x_m, EPSILON)
    assert.is_near(headshot_before.segments[1].y_m, drops[2].y_m, EPSILON)

    local events = sim:drain_events()
    assert.are.equal(7, #events)
    assert.are.equal(Protocol.EVENT_TYPES.SKILL_CAST, events[1].event_type)
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.SKILL_HIT,
      tick = cast_tick,
      entity_id = caster_before.entity_id,
      victim_id = cut_before.entity_id,
      skill = Protocol.SKILLS.SCALPEL,
      x_m = cut_before.segments[2].x_m,
      y_m = cut_before.segments[2].y_m,
      score_delta = -10,
    }, events[2])
    assert.are.equal(Protocol.EVENT_TYPES.DROP, events[3].event_type)
    assert.are.equal(cut_before.entity_id, events[3].source_entity_id)
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.DEATH,
      tick = cast_tick,
      entity_id = headshot_before.entity_id,
      cause = Protocol.DEATH_CAUSES.SCALPEL,
      killer_id = caster_before.entity_id,
      x_m = headshot_before.x_m,
      y_m = headshot_before.y_m,
    }, events[4])
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.KILL,
      tick = cast_tick,
      killer_id = caster_before.entity_id,
      victim_id = headshot_before.entity_id,
      cause = Protocol.DEATH_CAUSES.SCALPEL,
    }, events[5])
    assert.are.equal(Protocol.EVENT_TYPES.LEADERBOARD_DELTA, events[6].event_type)
    assert.are.equal(Protocol.EVENT_TYPES.DROP, events[7].event_type)
    assert.are.equal(headshot_before.entity_id, events[7].source_entity_id)
    assert.are.same(events, encode_events(events))
  end)
end)
