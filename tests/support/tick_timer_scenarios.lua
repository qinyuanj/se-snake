local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local State = require("server.arena.state")
local Commands = require("server.arena.commands")
local Events = require("server.arena.events")
local Tick = require("server.arena.tick")
local AutoTurret = require("server.arena.auto_turret")
local DisguiseMine = require("server.arena.disguise_mine")
local Skills = require("server.arena.skills")
local DropPool = require("server.arena.drop_pool")
local MudSwamp = require("server.arena.mud_swamp")
local AreaSkills = require("server.arena.area_skills")
local Snapshot = require("server.arena.snapshot")
local Session = require("server.arena.session")
local Revive = require("server.arena.revive")

local Config = Kernel.Config
local TICK_RATE = Config.TICK_RATE
local TickTimerScenarios = {}
TickTimerScenarios.INITIAL_DROP_COOLDOWN_TICKS = 5

local function find_slot_index(state, target)
  for i = 1, state.snake_capacity do
    if state.snakes[i] == target then
      return i
    end
  end
  return nil
end

local function find_pickup_slot(state, entity_id)
  for i = 1, state.pickups.capacity do
    local slot = state.pickups.slots[i]
    if slot ~= nil and slot.in_use and slot.entity_id == entity_id then
      return slot
    end
  end
  return nil
end

local function find_snapshot_row(rows, predicate)
  for i = 1, #rows do
    local row = rows[i]
    if predicate(row) then
      return row
    end
  end
  return nil
end

local function new_manual_snake(state, account_id, color_index)
  local snake = assert(state:allocate_snake())
  snake.kind = Protocol.ENTITY_KINDS.PLAYER
  snake.account_id = account_id
  snake.color_index = color_index
  snake.x_m = 0
  snake.y_m = 0
  snake.heading_rad = 0
  snake.in_use = true
  snake.spawn_tick = math.huge
  snake.segment_count = 0
  return snake
end

function TickTimerScenarios.first_tick_durations()
  local state = State.new({ seed = 1, npc_enabled = false })
  local snake = new_manual_snake(state, "acc-1", 3)
  local events = Events.new_queue()
  state.tick = 5

  local protection_full = assert(math.tointeger(Config.SPAWN.PROTECTION_S * TICK_RATE))
  snake.protection_ticks = protection_full
  snake.protection_start_tick = state.tick
  snake.protection_expires_tick = state.tick + protection_full

  snake.held_skill = Protocol.SKILLS.GOLDEN_BELL
  assert.is_true(Skills.cast(state, snake, Protocol.SKILLS.GOLDEN_BELL, events))
  local buff_full = assert(Skills.duration_ticks(Protocol.SKILLS.GOLDEN_BELL))

  local drop_id = assert(DropPool.spawn(
    state,
    events,
    Protocol.PICKUP_KINDS.FOOD10,
    10,
    10,
    nil,
    snake.entity_id,
    TickTimerScenarios.INITIAL_DROP_COOLDOWN_TICKS
  ))
  local drop_slot = assert(find_pickup_slot(state, drop_id))
  local drop_lifetime = drop_slot.expires_in_ticks

  snake.held_skill = Protocol.SKILLS.MUD_SWAMP
  assert.is_true(MudSwamp.cast(state, snake, events))
  snake.held_skill = Protocol.SKILLS.AUTO_TURRET
  assert.is_true(AutoTurret.cast(state, snake, events))
  snake.held_skill = Protocol.SKILLS.DISGUISE_MINE
  assert.is_true(DisguiseMine.cast(state, snake, events))
  snake.held_skill = Protocol.SKILLS.INK_BOMB
  assert.is_true(AreaSkills.cast_ink_bomb(state, snake, events))
  snake.held_skill = Protocol.SKILLS.FIRE_RING
  assert.is_true(AreaSkills.cast_fire_ring(state, snake, events))

  local mud = assert(find_snapshot_row(state.placed, function(row)
    return row.kind == Protocol.PLACED_KINDS.MUD_SWAMP
  end))
  local turret = assert(find_snapshot_row(state.placed, function(row)
    return row.kind == Protocol.PLACED_KINDS.AUTO_TURRET
  end))
  local mine = assert(find_snapshot_row(state.placed, function(row)
    return row.kind == Protocol.PLACED_KINDS.DISGUISE_MINE
  end))
  local projectile = assert(state.projectiles.slots[1])
  local effect = assert(state.effects.slots[1])

  local initial = {
    protection_ticks = snake.protection_ticks,
    buff_ticks = snake.golden_bell_ticks,
    drop_ticks = drop_slot.expires_in_ticks,
    drop_cooldown_ticks = drop_slot.cooldown_ticks,
    mud_activation_ticks = mud.activation_ticks,
    mud_remaining_ticks = mud.remaining_ticks,
    turret_remaining_ticks = turret.remaining_ticks,
    turret_cooldown_ticks = turret.cooldown_ticks,
    mine_remaining_ticks = mine.remaining_ticks,
    projectile_remaining_ticks = projectile.remaining_ticks,
    effect_remaining_ticks = effect.remaining_ticks,
  }
  local commands = Commands.new()
  local first_tick = Tick.step(state, commands, events)
  local first = {
    protection_ticks = snake.protection_ticks,
    buff_ticks = snake.golden_bell_ticks,
    drop_ticks = drop_slot.expires_in_ticks,
    drop_cooldown_ticks = drop_slot.cooldown_ticks,
    mud_activation_ticks = mud.activation_ticks,
    mud_remaining_ticks = mud.remaining_ticks,
    turret_remaining_ticks = turret.remaining_ticks,
    turret_cooldown_updated_tick = turret.cooldown_updated_tick,
    turret_cooldown_ticks = turret.cooldown_ticks,
    mine_remaining_ticks = mine.remaining_ticks,
    projectile_remaining_ticks = projectile.remaining_ticks,
    effect_remaining_ticks = effect.remaining_ticks,
  }

  local snapshot = Snapshot.create(state)
  local snake_row = assert(find_snapshot_row(snapshot.snakes, function(row)
    return row.entity_id == snake.entity_id
  end))
  local pickup_row = assert(find_snapshot_row(snapshot.pickups, function(row)
    return row.entity_id == drop_id
  end))
  local mud_row = assert(find_snapshot_row(snapshot.placed, function(row)
    return row.entity_id == mud.entity_id
  end))
  local turret_row = assert(find_snapshot_row(snapshot.placed, function(row)
    return row.entity_id == turret.entity_id
  end))
  local mine_row = assert(find_snapshot_row(snapshot.placed, function(row)
    return row.entity_id == mine.entity_id
  end))
  local projectile_row = assert(find_snapshot_row(snapshot.projectiles, function(row)
    return row.kind == Protocol.PROJECTILE_KINDS.INK_BOMB
  end))
  local effect_row = assert(find_snapshot_row(snapshot.effects, function(row)
    return row.kind == Protocol.EFFECT_KINDS.FIRE_RING
  end))
  local snapshot_values = {
    protection_ticks = snake_row.buffs.protection_ticks,
    buff_ticks = snake_row.buffs.golden_bell_ticks,
    drop_ticks = pickup_row.expires_in_ticks,
    drop_cooldown_ticks = pickup_row.cooldown_ticks,
    mud_activation_ticks = mud_row.activation_ticks,
    mud_remaining_ticks = mud_row.remaining_ticks,
    turret_remaining_ticks = turret_row.remaining_ticks,
    turret_cooldown_ticks = turret_row.cooldown_ticks,
    mine_remaining_ticks = mine_row.remaining_ticks,
    projectile_remaining_ticks = projectile_row.remaining_ticks,
    effect_remaining_ticks = effect_row.remaining_ticks,
  }
  local second_tick = Tick.step(state, commands, events)
  return {
    protection_full = protection_full,
    buff_full = buff_full,
    drop_lifetime = drop_lifetime,
    initial = initial,
    first_tick = first_tick,
    first = first,
    snapshot = snapshot_values,
    second_tick = second_tick,
    second = {
      turret_remaining_ticks = turret.remaining_ticks,
      turret_cooldown_ticks = turret.cooldown_ticks,
    },
  }
end

function TickTimerScenarios.revive_waiting_countdown()
  local state = State.new({ seed = 7, npc_enabled = false })
  local session = assert(Session.enter(state, "acc-revive"))
  local snake = assert(Session.select_color(state, "acc-revive", 4))
  state.tick = 10
  assert.is_true(Revive.begin_waiting(state, snake))
  local slot_index = assert(find_slot_index(state, snake))
  assert.is_true(state:release_snake_at(slot_index))

  local waiting = assert(session.revive_waiting)
  local first = Snapshot.create(state)
  local next_tick = Tick.step(state, Commands.new(), Events.new_queue())
  local second = Snapshot.create(state)
  return {
    cast_tick = 10,
    total_ticks = waiting.total_ticks,
    ready_tick = waiting.ready_tick,
    first_count = #first.revive_waiting,
    first_remaining_ticks = first.revive_waiting[1].remaining_ticks,
    next_tick = next_tick,
    second_remaining_ticks = second.revive_waiting[1].remaining_ticks,
  }
end

return TickTimerScenarios
