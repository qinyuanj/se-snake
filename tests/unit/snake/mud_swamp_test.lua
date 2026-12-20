local Core = require("tests.support.player_core")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local FakeRng = require("tests.support.fake_rng")
local State = require("server.arena.state")
local MudSwamp = require("server.arena.mud_swamp")

local Config = Kernel.Config
local Formulas = Kernel.Formulas
local TICK_RATE = Config.TICK_RATE
local FIRST_NATURAL_SPAWN_TICK = assert(math.tointeger(
  TICK_RATE / Config.NATURAL_SPAWN_POOL.RATE_PER_S
))
local UNIT_CENTER = 0.5
local HALF_WIDTH_M = Config.ARENA.WIDTH_M / 2
local HALF_HEIGHT_M = Config.ARENA.HEIGHT_M / 2
local SPAWN_MARGIN_M = Config.SPAWN.BOUNDARY_MARGIN_M
local SAFE_MIN_X_M = -HALF_WIDTH_M + SPAWN_MARGIN_M
local SAFE_MAX_X_M = HALF_WIDTH_M - SPAWN_MARGIN_M
local SAFE_MIN_Y_M = -HALF_HEIGHT_M + SPAWN_MARGIN_M
local SAFE_MAX_Y_M = HALF_HEIGHT_M - SPAWN_MARGIN_M
local POOL_MARGIN_M = Config.NATURAL_SPAWN_POOL.BOUNDARY_MARGIN_M
local POOL_MIN_X_M = -HALF_WIDTH_M + POOL_MARGIN_M
local POOL_MAX_X_M = HALF_WIDTH_M - POOL_MARGIN_M
local POOL_MIN_Y_M = -HALF_HEIGHT_M + POOL_MARGIN_M
local POOL_MAX_Y_M = HALF_HEIGHT_M - POOL_MARGIN_M
local BASE_SPEED_MPS = Formulas.effectiveSpeedMps(0, 0, false, false, false)
local BASE_STEP_M = BASE_SPEED_MPS / TICK_RATE
local MUD_SPEED_MPS = Config.SPECIAL_OVERRIDES.ENEMY_MUD_SWAMP.SPEED_MPS
local MUD_STEP_M = MUD_SPEED_MPS / TICK_RATE
local COLLISION_OFFSET_M = 0.3
local MUD_SWAMP_ROLL = 841
local GOLDEN_BELL_ROLL = 901
local SPEED_BOOTS_ROLL = 941
local FOOD1_ROLL = 1

local function unit_for_x(x_m)
  return (x_m - POOL_MIN_X_M) / (POOL_MAX_X_M - POOL_MIN_X_M)
end

local function unit_for_y(y_m)
  return (y_m - POOL_MIN_Y_M) / (POOL_MAX_Y_M - POOL_MIN_Y_M)
end

local function safe_spawn_unit_for_x(x_m)
  return (x_m - SAFE_MIN_X_M) / (SAFE_MAX_X_M - SAFE_MIN_X_M)
end

local function safe_spawn_unit_for_y(y_m)
  return (y_m - SAFE_MIN_Y_M) / (SAFE_MAX_Y_M - SAFE_MIN_Y_M)
end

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

local function cast_skill_message(seq, request_id, skill)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.CAST_SKILL, seq, {
    request_id = request_id,
    skill = skill,
  })
end

local function direction_message(seq, direction_x, direction_y)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.DIRECTION_INPUT, seq, {
    direction_x = direction_x,
    direction_y = direction_y,
  })
end

local function spawn_snake(sim, account_id, color_index, tick)
  assert.are.equal(true, sim:submit(
    account_id,
    enter_message(1, account_id .. ":enter"),
    tick
  ))
  assert.are.equal(true, sim:submit(
    account_id,
    select_color_message(2, account_id .. ":color", color_index),
    tick
  ))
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

local function is_inside_mud(snake, placed)
  local dx_m = snake.x_m - placed.x_m
  local dy_m = snake.y_m - placed.y_m
  return dx_m * dx_m + dy_m * dy_m <= placed.radius_m * placed.radius_m
end

local function distance_between(first, second)
  local dx_m = first.x_m - second.x_m
  local dy_m = first.y_m - second.y_m
  return math.sqrt(dx_m * dx_m + dy_m * dy_m)
end

local function orbit_b_to(sim, target_tick, center_x_m, center_y_m, on_before_step)
  local tick = sim:snapshot().tick
  while tick < target_tick do
    local b = find_snake(sim:snapshot(), "acc-b")
    local dx_m = center_x_m - b.x_m
    local dy_m = center_y_m - b.y_m
    local distance_m = math.sqrt(dx_m * dx_m + dy_m * dy_m)
    if distance_m > 1e-9 then
      local next_tick = tick + 1
      assert.are.equal(true, sim:submit(
        "acc-b",
        direction_message(next_tick * 10, dx_m / distance_m, dy_m / distance_m),
        next_tick
      ))
    end
    if on_before_step ~= nil then
      on_before_step(tick + 1)
    end
    tick = sim:step()
  end
  assert.are.equal(target_tick, tick)
end

describe("server.arena 公开门面：MudSwamp 控场与减速优先级", function()
  it("释放泥巴沼泽在前进方向 10 m 生成落点，12 tick 落地、900 tick 后消失并产出领域事件", function()
    local pickup_x_m = FIRST_NATURAL_SPAWN_TICK * BASE_STEP_M + COLLISION_OFFSET_M
    local rng = FakeRng.new({
      int_values = { MUD_SWAMP_ROLL },
      int_default = FOOD1_ROLL,
      unit_values = {
        UNIT_CENTER,
        safe_spawn_unit_for_x(0),
        safe_spawn_unit_for_y(0),
        unit_for_x(pickup_x_m),
        unit_for_y(0),
      },
      unit_default = UNIT_CENTER,
    })
    local sim = Core.Simulation.new({ rng = rng })
    spawn_snake(sim, "acc-1", 5, 1)
    assert.are.equal(1, sim:step())
    sim:drain_events()

    step_to(sim, FIRST_NATURAL_SPAWN_TICK)
    assert.are.equal(
      Protocol.PICKUP_KINDS.MUD_SWAMP,
      sim:snapshot().pickups[1].pickup_kind
    )

    step_to(sim, FIRST_NATURAL_SPAWN_TICK + 1)
    local before_cast = sim:snapshot()
    local caster = before_cast.snakes[1]
    assert.are.equal(Protocol.SKILLS.MUD_SWAMP, caster.held_skill)
    assert.are.equal(Config.SCORE.INITIAL, caster.score)
    sim:drain_events()

    local cast_tick = FIRST_NATURAL_SPAWN_TICK + 2
    local wire = assert(Protocol.encode(cast_skill_message(
      3,
      "acc-1:cast-mud",
      Protocol.SKILLS.MUD_SWAMP
    )))
    local message = assert(Protocol.decode(wire))
    assert.are.equal(true, sim:submit("acc-1", message, cast_tick))
    assert.are.equal(cast_tick, sim:step())

    local skill_config = Config.SKILLS.MudSwamp
    local landing_ticks = assert(math.tointeger(skill_config.LANDING_S * TICK_RATE))
    local duration_ticks = assert(math.tointeger(skill_config.DURATION_S * TICK_RATE))
    assert.are.equal(12, landing_ticks)
    assert.are.equal(900, duration_ticks)

    local snapshot = sim:snapshot()
    local snake = snapshot.snakes[1]
    assert.is_nil(snake.held_skill)
    assert.are.equal(1, #snapshot.placed)
    local placed = snapshot.placed[1]
    assert.are.equal(Protocol.PLACED_KINDS.MUD_SWAMP, placed.kind)
    assert.are.equal(snake.entity_id, placed.owner_id)
    assert.are.equal(snake.color_index, placed.color_index)
    local expected_x_m = caster.x_m + math.cos(caster.heading_rad) * skill_config.CAST_DISTANCE_M
    local expected_y_m = caster.y_m + math.sin(caster.heading_rad) * skill_config.CAST_DISTANCE_M
    assert.is_near(expected_x_m, placed.x_m, 1e-9)
    assert.is_near(expected_y_m, placed.y_m, 1e-9)
    assert.are.equal(skill_config.RADIUS_M, placed.radius_m)
    assert.are.equal(duration_ticks, placed.remaining_ticks)
    assert.are.equal(landing_ticks, placed.activation_ticks)
    assert.are.equal("integer", math.type(placed.remaining_ticks))
    assert.are.equal("integer", math.type(placed.activation_ticks))
    assert.is_true(placed.entity_id >= Protocol.LIMITS.MIN_ENTITY_ID)

    local events = sim:drain_events()
    assert.are.equal(1, #events)
    local cast_event = events[1]
    assert.are.equal(Protocol.EVENT_TYPES.SKILL_CAST, cast_event.event_type)
    assert.are.equal(cast_tick, cast_event.tick)
    assert.are.equal(snake.entity_id, cast_event.entity_id)
    assert.are.equal(Protocol.SKILLS.MUD_SWAMP, cast_event.skill)
    assert.is_near(caster.x_m, cast_event.x_m, 1e-9)
    assert.is_near(caster.y_m, cast_event.y_m, 1e-9)
    assert.is_near(caster.heading_rad, cast_event.heading_rad, 1e-9)
    assert.is_near(placed.x_m, cast_event.target_x_m, 1e-9)
    assert.is_near(placed.y_m, cast_event.target_y_m, 1e-9)
    assert.are.equal(skill_config.RADIUS_M, cast_event.radius_m)
    assert.are.equal(duration_ticks, cast_event.duration_ticks)

    local snapshot_wire = assert(Protocol.encode(Protocol.new_message(
      Protocol.MESSAGE_TYPES.SNAPSHOT,
      1,
      snapshot
    )))
    local decoded_snapshot = assert(Protocol.decode(snapshot_wire))
    assert.are.equal(Protocol.PLACED_KINDS.MUD_SWAMP, decoded_snapshot.placed[1].kind)
    assert.are.equal(duration_ticks, decoded_snapshot.placed[1].remaining_ticks)
    assert.are.equal(landing_ticks, decoded_snapshot.placed[1].activation_ticks)
    local event_wire = assert(Protocol.encode(Protocol.new_message(
      Protocol.MESSAGE_TYPES.EVENT,
      2,
      { events = events }
    )))
    assert.are.same(cast_event, assert(Protocol.decode(event_wire)).events[1])

    step_to(sim, cast_tick + landing_ticks - 1)
    local landing = sim:snapshot().placed[1]
    assert.are.equal(1, landing.activation_ticks)
    assert.are.equal(duration_ticks, landing.remaining_ticks)

    step_to(sim, cast_tick + landing_ticks)
    local active = sim:snapshot().placed[1]
    assert.are.equal(0, active.activation_ticks)
    assert.are.equal(duration_ticks, active.remaining_ticks)
    assert.are.equal(0, #sim:drain_events())

    step_to(sim, cast_tick + landing_ticks + duration_ticks - 1)
    local last_tick = sim:snapshot()
    assert.are.equal(1, #last_tick.placed)
    assert.are.equal(1, last_tick.placed[1].remaining_ticks)
    assert.are.equal(0, #last_tick.snakes)
    sim:drain_events()

    step_to(sim, cast_tick + landing_ticks + duration_ticks)
    assert.are.equal(0, #sim:snapshot().placed)
    local expire_events = sim:drain_events()
    assert.are.equal(1, #expire_events)
    local expire_event = expire_events[1]
    assert.are.equal(Protocol.EVENT_TYPES.SKILL_EXPIRE, expire_event.event_type)
    assert.are.equal(cast_tick + landing_ticks + duration_ticks, expire_event.tick)
    assert.are.equal(placed.entity_id, expire_event.entity_id)
    assert.are.equal(Protocol.SKILLS.MUD_SWAMP, expire_event.skill)
    assert.is_near(placed.x_m, expire_event.x_m, 1e-9)
    assert.is_near(placed.y_m, expire_event.y_m, 1e-9)
    local expire_wire = assert(Protocol.encode(Protocol.new_message(
      Protocol.MESSAGE_TYPES.EVENT,
      3,
      { events = expire_events }
    )))
    assert.are.same(expire_event, assert(Protocol.decode(expire_wire)).events[1])
  end)

  it("落点超出战场边界时钳制到边界内", function()
    local cases = {
      {
        spawn_x_m = SAFE_MAX_X_M,
        spawn_y_m = 0,
        heading_unit = UNIT_CENTER,
        pickup_x_m = SAFE_MAX_X_M + 2.3,
        pickup_y_m = 0,
        expected_x_m = HALF_WIDTH_M,
        expected_y_m = 0,
      },
      {
        spawn_x_m = 0,
        spawn_y_m = SAFE_MAX_Y_M,
        heading_unit = 0.75,
        pickup_x_m = 0,
        pickup_y_m = SAFE_MAX_Y_M + 2.3,
        expected_x_m = 0,
        expected_y_m = HALF_HEIGHT_M,
      },
    }
    for _, case in ipairs(cases) do
      local rng = FakeRng.new({
        int_values = { MUD_SWAMP_ROLL },
        int_default = FOOD1_ROLL,
        unit_values = {
          case.heading_unit,
          safe_spawn_unit_for_x(case.spawn_x_m),
          safe_spawn_unit_for_y(case.spawn_y_m),
          unit_for_x(case.pickup_x_m),
          unit_for_y(case.pickup_y_m),
        },
        unit_default = UNIT_CENTER,
      })
      local sim = Core.Simulation.new({ rng = rng })
      spawn_snake(sim, "acc-1", 5, 1)
      assert.are.equal(1, sim:step())
      step_to(sim, FIRST_NATURAL_SPAWN_TICK + 1)
      assert.are.equal(Protocol.SKILLS.MUD_SWAMP, sim:snapshot().snakes[1].held_skill)
      sim:drain_events()

      local cast_tick = FIRST_NATURAL_SPAWN_TICK + 2
      assert.are.equal(true, sim:submit(
        "acc-1",
        cast_skill_message(3, "acc-1:cast-edge", Protocol.SKILLS.MUD_SWAMP),
        cast_tick
      ))
      step_to(sim, cast_tick)
      local snapshot = sim:snapshot()
      local placed = snapshot.placed[1]
      assert.is_not_nil(placed)
      assert.is_near(case.expected_x_m, placed.x_m, 1e-9)
      assert.is_near(case.expected_y_m, placed.y_m, 1e-9)
      assert.is_true(placed.x_m >= -HALF_WIDTH_M and placed.x_m <= HALF_WIDTH_M)
      assert.is_true(placed.y_m >= -HALF_HEIGHT_M and placed.y_m <= HALF_HEIGHT_M)

      local events = sim:drain_events()
      assert.are.equal(1, #events)
      assert.is_near(case.expected_x_m, events[1].target_x_m, 1e-9)
      assert.is_near(case.expected_y_m, events[1].target_y_m, 1e-9)
      assert.is_string(assert(Protocol.encode(Protocol.new_message(
        Protocol.MESSAGE_TYPES.SNAPSHOT,
        1,
        snapshot
      ))))
    end
  end)

  it("敌方蛇头在有效泥坑内锁速 5 m/s：出生保护与释放者免疫，免疫解除后恢复，SpeedBoots 不能覆盖，离开后恢复", function()
    local first_pickup_x_m = FIRST_NATURAL_SPAWN_TICK * BASE_STEP_M + COLLISION_OFFSET_M
    local speed_boots_pickup_tick = FIRST_NATURAL_SPAWN_TICK * 12
    assert.are.equal(72, speed_boots_pickup_tick)
    local speed_boots_pickup_x_m = 8.0 + speed_boots_pickup_tick * BASE_STEP_M
      + COLLISION_OFFSET_M
    local unit_values = {
      [1] = UNIT_CENTER,
      [2] = safe_spawn_unit_for_x(0),
      [3] = safe_spawn_unit_for_y(0),
      [4] = UNIT_CENTER,
      [5] = safe_spawn_unit_for_x(8),
      [6] = safe_spawn_unit_for_y(0),
      [7] = unit_for_x(first_pickup_x_m),
      [8] = unit_for_y(0),
      [29] = unit_for_x(speed_boots_pickup_x_m),
      [30] = unit_for_y(0),
    }
    local rng = FakeRng.new({
      int_values = {
        [1] = MUD_SWAMP_ROLL,
        [12] = SPEED_BOOTS_ROLL,
      },
      int_default = FOOD1_ROLL,
      unit_values = unit_values,
      unit_default = UNIT_CENTER,
    })
    local sim = Core.Simulation.new({ rng = rng })
    spawn_snake(sim, "acc-a", 3, 1)
    spawn_snake(sim, "acc-b", 8, 1)
    assert.are.equal(1, sim:step())
    sim:drain_events()

    step_to(sim, FIRST_NATURAL_SPAWN_TICK + 1)
    assert.are.equal(Protocol.SKILLS.MUD_SWAMP, find_snake(sim:snapshot(), "acc-a").held_skill)
    sim:drain_events()

    local cast_tick = FIRST_NATURAL_SPAWN_TICK * 9 + 4
    assert.are.equal(58, cast_tick)
    step_to(sim, cast_tick - 1)
    local pre_cast = sim:snapshot()
    local caster_before = find_snake(pre_cast, "acc-a")
    assert.are.equal(true, sim:submit(
      "acc-a",
      cast_skill_message(3, "acc-a:cast-mud", Protocol.SKILLS.MUD_SWAMP),
      cast_tick
    ))
    step_to(sim, cast_tick)
    local cast_snapshot = sim:snapshot()
    local placed = cast_snapshot.placed[1]
    assert.is_not_nil(placed)
    local skill_config = Config.SKILLS.MudSwamp
    local landing_ticks = assert(math.tointeger(skill_config.LANDING_S * TICK_RATE))
    local landing_tick = cast_tick + landing_ticks
    assert.are.equal(70, landing_tick)
    assert.is_near(
      caster_before.x_m + math.cos(caster_before.heading_rad) * skill_config.CAST_DISTANCE_M,
      placed.x_m,
      1e-9
    )
    sim:drain_events()

    step_to(sim, landing_tick - 1)
    local before_landing = sim:snapshot()
    assert.are.equal(1, before_landing.placed[1].activation_ticks)
    local b_before_landing = find_snake(before_landing, "acc-b")
    assert.is_true(b_before_landing.buffs.protection_ticks > 0)
    assert.is_false(b_before_landing.buffs.mud_slowed)
    assert.is_true(is_inside_mud(b_before_landing, before_landing.placed[1]))

    step_to(sim, landing_tick)
    local landed = sim:snapshot()
    local landed_mud = landed.placed[1]
    assert.are.equal(0, landed_mud.activation_ticks)
    local a_at_landing = find_snake(landed, "acc-a")
    local b_at_landing = find_snake(landed, "acc-b")
    assert.is_true(is_inside_mud(a_at_landing, landed_mud))
    assert.is_true(is_inside_mud(b_at_landing, landed_mud))
    assert.is_true(b_at_landing.buffs.protection_ticks > 0)
    assert.is_false(a_at_landing.buffs.mud_slowed)
    assert.is_false(b_at_landing.buffs.mud_slowed)
    assert.are.equal(BASE_SPEED_MPS, Core.Attributes.speed_mps(b_at_landing))
    assert.is_near(
      before_landing.placed[1].x_m,
      landed_mud.x_m,
      1e-9
    )
    local b_at_pre_landing = find_snake(before_landing, "acc-b")
    assert.is_near(b_at_pre_landing.x_m + BASE_STEP_M, b_at_landing.x_m, 1e-9)

    step_to(sim, speed_boots_pickup_tick)
    local before_pickup = sim:snapshot()
    local speed_boots_pickup = nil
    for i = 1, #before_pickup.pickups do
      if before_pickup.pickups[i].pickup_kind == Protocol.PICKUP_KINDS.SPEED_BOOTS then
        speed_boots_pickup = before_pickup.pickups[i]
      end
    end
    assert.is_not_nil(speed_boots_pickup)

    step_to(sim, speed_boots_pickup_tick + 1)
    local with_speed_boots = sim:snapshot()
    local b_with_boots = find_snake(with_speed_boots, "acc-b")
    assert.are.equal(Protocol.SKILLS.SPEED_BOOTS, b_with_boots.held_skill)
    assert.is_true(b_with_boots.buffs.protection_ticks > 0)
    assert.is_false(b_with_boots.buffs.mud_slowed)
    sim:drain_events()

    local protected_tick = landing_tick + 10
    step_to(sim, protected_tick)
    local protected = sim:snapshot()
    local b_protected = find_snake(protected, "acc-b")
    local a_protected = find_snake(protected, "acc-a")
    assert.is_true(b_protected.buffs.protection_ticks > 0)
    assert.is_true(is_inside_mud(b_protected, protected.placed[1]))
    assert.is_true(is_inside_mud(a_protected, protected.placed[1]))
    assert.is_false(b_protected.buffs.mud_slowed)
    assert.is_false(a_protected.buffs.mud_slowed)
    assert.are.equal(BASE_SPEED_MPS, Core.Attributes.speed_mps(b_protected))

    step_to(sim, 90)
    local before_unprotect = sim:snapshot()
    local a_before_unprotect = find_snake(before_unprotect, "acc-a")
    local b_before_unprotect = find_snake(before_unprotect, "acc-b")
    assert.are.equal(1, b_before_unprotect.buffs.protection_ticks)
    assert.is_true(is_inside_mud(b_before_unprotect, before_unprotect.placed[1]))
    assert.is_false(b_before_unprotect.buffs.mud_slowed)
    assert.are.equal(BASE_SPEED_MPS, Core.Attributes.speed_mps(b_before_unprotect))

    step_to(sim, 91)
    local unprotected = sim:snapshot()
    local a_unprotected = find_snake(unprotected, "acc-a")
    local b_unprotected = find_snake(unprotected, "acc-b")
    assert.are.equal(0, b_unprotected.buffs.protection_ticks)
    assert.is_true(is_inside_mud(b_unprotected, unprotected.placed[1]))
    assert.is_true(is_inside_mud(a_unprotected, unprotected.placed[1]))
    assert.is_true(b_unprotected.buffs.mud_slowed)
    assert.is_false(a_unprotected.buffs.mud_slowed)
    assert.are.equal(MUD_SPEED_MPS, Core.Attributes.speed_mps(b_unprotected))
    assert.are.equal(BASE_SPEED_MPS, Core.Attributes.speed_mps(a_unprotected))
    assert.is_near(b_before_unprotect.x_m + MUD_STEP_M, b_unprotected.x_m, 1e-9)
    assert.is_near(a_before_unprotect.x_m + BASE_STEP_M, a_unprotected.x_m, 1e-9)
    sim:drain_events()

    local cast_speed_boots_tick = 92
    assert.are.equal(true, sim:submit(
      "acc-b",
      cast_skill_message(4, "acc-b:cast-speed-boots", Protocol.SKILLS.SPEED_BOOTS),
      cast_speed_boots_tick
    ))
    step_to(sim, cast_speed_boots_tick)
    local mud_with_boots = sim:snapshot()
    local a_mud_with_boots = find_snake(mud_with_boots, "acc-a")
    local b_mud_with_boots = find_snake(mud_with_boots, "acc-b")
    local full_boot_ticks = assert(math.tointeger(
      Config.SKILLS.SpeedBoots.DURATION_S * TICK_RATE
    ))
    assert.are.equal(full_boot_ticks, b_mud_with_boots.buffs.speed_boots_ticks)
    assert.is_true(is_inside_mud(b_mud_with_boots, mud_with_boots.placed[1]))
    assert.is_true(b_mud_with_boots.buffs.mud_slowed)
    assert.are.equal(MUD_SPEED_MPS, Core.Attributes.speed_mps(b_mud_with_boots))
    assert.is_near(b_unprotected.x_m + MUD_STEP_M, b_mud_with_boots.x_m, 1e-9)
    assert.is_near(a_unprotected.x_m + BASE_STEP_M, a_mud_with_boots.x_m, 1e-9)
    assert.is_false(a_mud_with_boots.buffs.mud_slowed)
    assert.are.equal(20, Formulas.effectiveSpeedMps(0, 0, true, false, false))
    local speed_events = sim:drain_events()
    assert.are.equal(1, #speed_events)
    assert.are.equal(Protocol.EVENT_TYPES.SKILL_CAST, speed_events[1].event_type)
    assert.are.equal(Protocol.SKILLS.SPEED_BOOTS, speed_events[1].skill)

    step_to(sim, 102)
    local before_exit = sim:snapshot()
    step_to(sim, 103)
    local after_exit = sim:snapshot()
    local a_after_exit = find_snake(after_exit, "acc-a")
    assert.is_not_nil(a_after_exit)
    local a_before_exit = find_snake(before_exit, "acc-a")
    local b_before_exit = find_snake(before_exit, "acc-b")
    local b_after_exit = find_snake(after_exit, "acc-b")
    assert.is_false(is_inside_mud(b_after_exit, after_exit.placed[1]))
    assert.is_false(b_after_exit.buffs.mud_slowed)
    local boosted_speed_mps = Formulas.effectiveSpeedMps(0, 0, true, false, false)
    assert.are.equal(boosted_speed_mps, Core.Attributes.speed_mps(b_after_exit))
    assert.is_near(b_before_exit.x_m + boosted_speed_mps / TICK_RATE, b_after_exit.x_m, 1e-9)
    assert.is_true(is_inside_mud(a_after_exit, after_exit.placed[1]))
    assert.is_false(a_after_exit.buffs.mud_slowed)
    assert.are.equal(BASE_SPEED_MPS, Core.Attributes.speed_mps(a_after_exit))
    assert.is_near(a_before_exit.x_m + BASE_STEP_M, a_after_exit.x_m, 1e-9)
  end)

  it("GoldenBell 与出生保护期间免疫泥坑减速，免疫解除后若仍在坑内则恢复锁速", function()
    local golden_bell_pickup_x_m = 8.0 + FIRST_NATURAL_SPAWN_TICK * BASE_STEP_M
      + COLLISION_OFFSET_M
    local mud_pickup_x_m = FIRST_NATURAL_SPAWN_TICK * 2 * BASE_STEP_M + COLLISION_OFFSET_M
    local rng = FakeRng.new({
      int_values = {
        [1] = GOLDEN_BELL_ROLL,
        [2] = MUD_SWAMP_ROLL,
      },
      int_default = FOOD1_ROLL,
      unit_values = {
        [1] = UNIT_CENTER,
        [2] = safe_spawn_unit_for_x(0),
        [3] = safe_spawn_unit_for_y(0),
        [4] = UNIT_CENTER,
        [5] = safe_spawn_unit_for_x(8),
        [6] = safe_spawn_unit_for_y(0),
        [7] = unit_for_x(golden_bell_pickup_x_m),
        [8] = unit_for_y(0),
        [9] = unit_for_x(mud_pickup_x_m),
        [10] = unit_for_y(0),
      },
      unit_default = UNIT_CENTER,
    })
    local sim = Core.Simulation.new({ rng = rng })
    spawn_snake(sim, "acc-a", 3, 1)
    spawn_snake(sim, "acc-b", 8, 1)
    assert.are.equal(1, sim:step())
    sim:drain_events()

    step_to(sim, FIRST_NATURAL_SPAWN_TICK)
    assert.are.equal(
      Protocol.PICKUP_KINDS.GOLDEN_BELL,
      sim:snapshot().pickups[1].pickup_kind
    )
    step_to(sim, FIRST_NATURAL_SPAWN_TICK + 1)
    assert.are.equal(
      Protocol.SKILLS.GOLDEN_BELL,
      find_snake(sim:snapshot(), "acc-b").held_skill
    )
    sim:drain_events()

    step_to(sim, FIRST_NATURAL_SPAWN_TICK * 2)
    assert.are.equal(
      Protocol.PICKUP_KINDS.MUD_SWAMP,
      sim:snapshot().pickups[1].pickup_kind
    )
    step_to(sim, FIRST_NATURAL_SPAWN_TICK * 2 + 1)
    local armed = sim:snapshot()
    assert.are.equal(Protocol.SKILLS.MUD_SWAMP, find_snake(armed, "acc-a").held_skill)
    assert.are.equal(Protocol.SKILLS.GOLDEN_BELL, find_snake(armed, "acc-b").held_skill)
    sim:drain_events()

    local cast_tick = 14
    local caster_before = find_snake(sim:snapshot(), "acc-a")
    assert.are.equal(true, sim:submit(
      "acc-a",
      cast_skill_message(3, "acc-a:cast-mud", Protocol.SKILLS.MUD_SWAMP),
      cast_tick
    ))
    step_to(sim, cast_tick)
    local cast_snapshot = sim:snapshot()
    local mud_x_m = caster_before.x_m
      + math.cos(caster_before.heading_rad) * Config.SKILLS.MudSwamp.CAST_DISTANCE_M
    local mud_y_m = caster_before.y_m
      + math.sin(caster_before.heading_rad) * Config.SKILLS.MudSwamp.CAST_DISTANCE_M
    local placed = cast_snapshot.placed[1]
    assert.is_not_nil(placed)
    assert.is_near(mud_x_m, placed.x_m, 1e-9)
    assert.is_near(mud_y_m, placed.y_m, 1e-9)
    local landing_tick = cast_tick
      + assert(math.tointeger(Config.SKILLS.MudSwamp.LANDING_S * TICK_RATE))
    assert.are.equal(26, landing_tick)
    sim:drain_events()

    assert.are.equal(true, sim:submit(
      "acc-a",
      direction_message(1500, 0, -1),
      15
    ))

    orbit_b_to(sim, landing_tick, mud_x_m, mud_y_m)
    local landed = sim:snapshot()
    local b_at_landing = find_snake(landed, "acc-b")
    assert.are.equal(0, landed.placed[1].activation_ticks)
    assert.is_true(b_at_landing.buffs.protection_ticks > 0)
    assert.is_true(is_inside_mud(b_at_landing, landed.placed[1]))
    assert.is_false(b_at_landing.buffs.mud_slowed)
    assert.are.equal(BASE_SPEED_MPS, Core.Attributes.speed_mps(b_at_landing))

    orbit_b_to(sim, 90, mud_x_m, mud_y_m)
    local protected = sim:snapshot()
    local b_protected = find_snake(protected, "acc-b")
    assert.are.equal(1, b_protected.buffs.protection_ticks)
    assert.is_true(is_inside_mud(b_protected, protected.placed[1]))
    assert.is_false(b_protected.buffs.mud_slowed)
    assert.are.equal(BASE_SPEED_MPS, Core.Attributes.speed_mps(b_protected))

    orbit_b_to(sim, 91, mud_x_m, mud_y_m)
    local unprotected = sim:snapshot()
    local b_unprotected = find_snake(unprotected, "acc-b")
    assert.are.equal(0, b_unprotected.buffs.protection_ticks)
    assert.is_true(is_inside_mud(b_unprotected, unprotected.placed[1]))
    assert.is_true(b_unprotected.buffs.mud_slowed)
    assert.are.equal(MUD_SPEED_MPS, Core.Attributes.speed_mps(b_unprotected))
    assert.is_near(MUD_STEP_M, distance_between(b_protected, b_unprotected), 1e-9)

    orbit_b_to(sim, 92, mud_x_m, mud_y_m, function(next_tick)
      if next_tick == 92 then
        assert.are.equal(true, sim:submit(
          "acc-b",
          cast_skill_message(925, "acc-b:cast-golden-bell", Protocol.SKILLS.GOLDEN_BELL),
          92
        ))
      end
    end)
    local guarded = sim:snapshot()
    local b_guarded = find_snake(guarded, "acc-b")
    local full_golden_bell_ticks = assert(math.tointeger(
      Config.SKILLS.GoldenBell.DURATION_S * TICK_RATE
    ))
    assert.are.equal(full_golden_bell_ticks, b_guarded.buffs.golden_bell_ticks)
    assert.is_true(is_inside_mud(b_guarded, guarded.placed[1]))
    assert.is_false(b_guarded.buffs.mud_slowed)
    assert.are.equal(BASE_SPEED_MPS, Core.Attributes.speed_mps(b_guarded))
    assert.is_near(BASE_STEP_M, distance_between(b_unprotected, b_guarded), 1e-9)
    local golden_bell_events = sim:drain_events()
    assert.are.equal(1, #golden_bell_events)
    assert.are.equal(Protocol.EVENT_TYPES.SKILL_CAST, golden_bell_events[1].event_type)
    assert.are.equal(Protocol.SKILLS.GOLDEN_BELL, golden_bell_events[1].skill)
    assert.are.equal(full_golden_bell_ticks, golden_bell_events[1].duration_ticks)

    orbit_b_to(sim, 390, mud_x_m, mud_y_m)
    local before_bell_end = sim:snapshot()
    local b_before_bell_end = find_snake(before_bell_end, "acc-b")
    orbit_b_to(sim, 391, mud_x_m, mud_y_m)
    local bell_last_tick = sim:snapshot()
    local b_bell_last_tick = find_snake(bell_last_tick, "acc-b")
    assert.are.equal(1, b_bell_last_tick.buffs.golden_bell_ticks)
    assert.is_true(is_inside_mud(b_bell_last_tick, bell_last_tick.placed[1]))
    assert.is_false(b_bell_last_tick.buffs.mud_slowed)
    assert.are.equal(BASE_SPEED_MPS, Core.Attributes.speed_mps(b_bell_last_tick))
    assert.is_near(BASE_STEP_M, distance_between(b_before_bell_end, b_bell_last_tick), 1e-9)

    orbit_b_to(sim, 392, mud_x_m, mud_y_m)
    local bell_expired = sim:snapshot()
    local b_bell_expired = find_snake(bell_expired, "acc-b")
    assert.are.equal(0, b_bell_expired.buffs.golden_bell_ticks)
    assert.is_true(is_inside_mud(b_bell_expired, bell_expired.placed[1]))
    assert.is_true(b_bell_expired.buffs.mud_slowed)
    assert.are.equal(MUD_SPEED_MPS, Core.Attributes.speed_mps(b_bell_expired))
    assert.is_near(MUD_STEP_M, distance_between(b_bell_last_tick, b_bell_expired), 1e-9)
    assert.are.equal(1, #bell_expired.placed)
  end)

  it("泥坑落地前不减速，到达落地 tick 后才对坑内无保护敌方生效", function()
    local pickup_x_m = FIRST_NATURAL_SPAWN_TICK * BASE_STEP_M + COLLISION_OFFSET_M
    local rng = FakeRng.new({
      int_values = { MUD_SWAMP_ROLL },
      int_default = FOOD1_ROLL,
      unit_values = {
        [1] = UNIT_CENTER,
        [2] = safe_spawn_unit_for_x(0),
        [3] = safe_spawn_unit_for_y(0),
        [4] = UNIT_CENTER,
        [5] = safe_spawn_unit_for_x(8),
        [6] = safe_spawn_unit_for_y(0),
        [7] = unit_for_x(pickup_x_m),
        [8] = unit_for_y(0),
      },
      unit_default = UNIT_CENTER,
    })
    local sim = Core.Simulation.new({ rng = rng })
    spawn_snake(sim, "acc-a", 3, 1)
    spawn_snake(sim, "acc-b", 8, 1)
    assert.are.equal(1, sim:step())
    sim:drain_events()

    step_to(sim, FIRST_NATURAL_SPAWN_TICK + 1)
    assert.are.equal(Protocol.SKILLS.MUD_SWAMP, find_snake(sim:snapshot(), "acc-a").held_skill)
    sim:drain_events()

    step_to(sim, 91)
    local before_cast = sim:snapshot()
    local b_before_cast = find_snake(before_cast, "acc-b")
    assert.are.equal(0, b_before_cast.buffs.protection_ticks)
    assert.is_false(b_before_cast.buffs.mud_slowed)

    local cast_tick = 92
    assert.are.equal(true, sim:submit(
      "acc-a",
      cast_skill_message(3, "acc-a:cast-mud", Protocol.SKILLS.MUD_SWAMP),
      cast_tick
    ))
    step_to(sim, cast_tick)
    local cast_snapshot = sim:snapshot()
    local placed = cast_snapshot.placed[1]
    local b_at_cast = find_snake(cast_snapshot, "acc-b")
    assert.are.equal("integer", math.type(placed.activation_ticks))
    assert.are.equal(12, placed.activation_ticks)
    assert.are.equal(0, b_at_cast.buffs.protection_ticks)
    assert.is_true(is_inside_mud(b_at_cast, placed))
    assert.is_false(b_at_cast.buffs.mud_slowed)
    assert.are.equal(BASE_SPEED_MPS, Core.Attributes.speed_mps(b_at_cast))
    assert.is_near(b_before_cast.x_m + BASE_STEP_M, b_at_cast.x_m, 1e-9)
    sim:drain_events()

    local landing_tick = cast_tick
      + assert(math.tointeger(Config.SKILLS.MudSwamp.LANDING_S * TICK_RATE))
    assert.are.equal(104, landing_tick)

    step_to(sim, landing_tick - 2)
    local before_last_landing_tick = sim:snapshot()
    step_to(sim, landing_tick - 1)
    local last_landing_tick = sim:snapshot()
    local b_last_landing = find_snake(last_landing_tick, "acc-b")
    local b_before_last_landing = find_snake(before_last_landing_tick, "acc-b")
    assert.are.equal(1, last_landing_tick.placed[1].activation_ticks)
    assert.is_true(is_inside_mud(b_last_landing, last_landing_tick.placed[1]))
    assert.is_false(b_last_landing.buffs.mud_slowed)
    assert.are.equal(BASE_SPEED_MPS, Core.Attributes.speed_mps(b_last_landing))
    assert.is_near(
      b_before_last_landing.x_m + BASE_STEP_M,
      b_last_landing.x_m,
      1e-9
    )

    step_to(sim, landing_tick)
    local landed = sim:snapshot()
    local b_landed = find_snake(landed, "acc-b")
    assert.are.equal(0, landed.placed[1].activation_ticks)
    assert.is_true(is_inside_mud(b_landed, landed.placed[1]))
    assert.is_true(b_landed.buffs.mud_slowed)
    assert.are.equal(MUD_SPEED_MPS, Core.Attributes.speed_mps(b_landed))
    assert.is_near(b_last_landing.x_m + MUD_STEP_M, b_landed.x_m, 1e-9)
  end)

  it("释放者离房时清理其留在场上的泥巴沼泽", function()
    local pickup_x_m = FIRST_NATURAL_SPAWN_TICK * BASE_STEP_M + COLLISION_OFFSET_M
    local rng = FakeRng.new({
      int_values = { MUD_SWAMP_ROLL },
      int_default = FOOD1_ROLL,
      unit_values = {
        [1] = UNIT_CENTER,
        [2] = safe_spawn_unit_for_x(0),
        [3] = safe_spawn_unit_for_y(0),
        [4] = unit_for_x(pickup_x_m),
        [5] = unit_for_y(0),
      },
      unit_default = UNIT_CENTER,
    })
    local sim = Core.Simulation.new({ rng = rng })
    spawn_snake(sim, "acc-1", 5, 1)
    step_to(sim, FIRST_NATURAL_SPAWN_TICK + 1)
    assert.are.equal(Protocol.SKILLS.MUD_SWAMP, sim:snapshot().snakes[1].held_skill)

    local cast_tick = FIRST_NATURAL_SPAWN_TICK + 2
    assert.are.equal(true, sim:submit(
      "acc-1",
      cast_skill_message(3, "acc-1:cast-mud", Protocol.SKILLS.MUD_SWAMP),
      cast_tick
    ))
    step_to(sim, cast_tick)
    assert.are.equal(1, #sim:snapshot().placed)

    assert.is_true(sim:leave("acc-1"))
    local after_leave = sim:snapshot()
    assert.are.equal(0, #after_leave.snakes)
    assert.are.equal(0, #after_leave.placed)
    assert.is_false(sim:leave("acc-1"))
  end)

  it("放置物记录 owner_account_id，同账号复活后的新实体 ID 不被自己旧泥坑减速", function()
    local state = State.new({ seed = 1, npc_enabled = false })
    state.tick = 10
    local old_snake = assert(state:allocate_snake())
    old_snake.kind = Protocol.ENTITY_KINDS.PLAYER
    old_snake.account_id = "acc-owner"
    old_snake.color_index = 3
    old_snake.x_m = -5
    old_snake.y_m = 0
    old_snake.heading_rad = 0
    old_snake.in_use = true
    old_snake.held_skill = Protocol.SKILLS.MUD_SWAMP
    assert.is_true(MudSwamp.cast(state, old_snake, nil))

    local placed = assert(state.placed[1])
    assert.are.equal("acc-owner", placed.owner_account_id)
    local old_entity_id = old_snake.entity_id
    local old_slot_index = nil
    for i = 1, state.snake_capacity do
      if state.snakes[i] == old_snake then
        old_slot_index = i
        break
      end
    end
    assert.is_not_nil(old_slot_index)
    assert.is_true(state:release_snake_at(old_slot_index))

    state.tick = placed.activation_tick
    assert.is_true(state.tick >= placed.activation_tick)
    assert.is_true(state.tick < placed.expires_tick)

    local revived = assert(state:allocate_snake())
    assert.is_true(revived.entity_id ~= old_entity_id)
    revived.kind = Protocol.ENTITY_KINDS.PLAYER
    revived.account_id = "acc-owner"
    revived.color_index = 3
    revived.x_m = placed.x_m
    revived.y_m = placed.y_m
    revived.heading_rad = 0
    revived.in_use = true
    revived.protection_ticks = 0
    revived.protection_expires_tick = 0

    local enemy = assert(state:allocate_snake())
    enemy.kind = Protocol.ENTITY_KINDS.PLAYER
    enemy.account_id = "acc-enemy"
    enemy.color_index = 4
    enemy.x_m = placed.x_m
    enemy.y_m = placed.y_m
    enemy.heading_rad = 0
    enemy.in_use = true
    enemy.protection_ticks = 0
    enemy.protection_expires_tick = 0

    MudSwamp.update_slowed(state)
    assert.is_false(revived.mud_slowed)
    assert.is_true(enemy.mud_slowed)
  end)
end)
