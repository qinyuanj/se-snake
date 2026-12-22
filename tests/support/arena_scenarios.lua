local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local State = require("server.arena.state")
local Spawn = require("server.arena.spawn")
local Collision = require("server.arena.collision")
local Events = require("server.arena.events")
local DropPool = require("server.arena.drop_pool")
local Absorption = require("server.arena.absorption")
local MudSwamp = require("server.arena.mud_swamp")

local Config = Kernel.Config
local SPAWN_PROTECTION_TICKS = Config.SPAWN.PROTECTION_S * Config.TICK_RATE
local ArenaScenarios = {}
ArenaScenarios.DIRECT_PICKUP_COOLDOWN_TICKS = 30
ArenaScenarios.DROP_POOL_OVERFLOW_COUNT = 5

function ArenaScenarios.protected_head_on_collision()
  local state = State.new({ seed = 7 })
  local vulnerable = assert(state:allocate_snake())
  Spawn.place_player(state, vulnerable, "acc-vulnerable", 1)
  local protector = assert(state:allocate_snake())
  Spawn.place_player(state, protector, "acc-protector", 2)
  vulnerable.segment_count = 0
  protector.segment_count = 0
  vulnerable.x_m = -0.25
  vulnerable.y_m = 0
  vulnerable.heading_rad = 0
  vulnerable.protection_ticks = 0
  vulnerable.protection_start_tick = 0
  vulnerable.protection_expires_tick = 0
  protector.x_m = 0.25
  protector.y_m = 0
  protector.heading_rad = math.pi
  state.tick = 120
  protector.protection_ticks = SPAWN_PROTECTION_TICKS
  protector.protection_start_tick = state.tick
  protector.protection_expires_tick = state.tick + SPAWN_PROTECTION_TICKS
  local queue = Events.new_queue()
  Collision.step(state, queue)
  return {
    events = Events.drain(queue),
    vulnerable_in_use = vulnerable.in_use,
    protector_in_use = protector.in_use,
    vulnerable_pending_death_cause = vulnerable.pending_death_cause,
    protector_pending_death_cause = protector.pending_death_cause,
  }
end

function ArenaScenarios.drop_pool_soft_cap()
  local state = State.new({ seed = 12345 })
  local natural_cap = Config.NATURAL_SPAWN_POOL.MAX_COUNT
  local max_natural_steps = math.ceil(
    natural_cap * Config.TICK_RATE / Config.NATURAL_SPAWN_POOL.RATE_PER_S
  )
  for _ = 1, max_natural_steps do
    if state.pickups.natural_count >= natural_cap then
      break
    end
    state.natural_spawn:step(state)
  end
  assert.are.equal(
    natural_cap,
    state.pickups.natural_count,
    "自然刷新夹具未在确定步数预算内达到软上限"
  )
  local natural_snapshot = state.pickups:snapshot()
  local spawned_drop_ids = {}
  for _ = 1, Config.DROP_POOL.SOFT_CAP + ArenaScenarios.DROP_POOL_OVERFLOW_COUNT do
    local id = assert(DropPool.spawn_food10(state, nil, 0, 0, 0, 0, 0))
    spawned_drop_ids[#spawned_drop_ids + 1] = id
  end
  local initial_snapshot = state.pickups:snapshot()
  local result = {
    natural_snapshot = natural_snapshot,
    spawned_drop_ids = spawned_drop_ids,
    initial_snapshot = initial_snapshot,
    initial_natural_count = state.pickups.natural_count,
    initial_drop_count = state.pickups.drop_count,
  }
  result.next_drop_id = assert(DropPool.spawn_food10(state, nil, 0, 0, 0, 0, 0))
  result.after_snapshot = state.pickups:snapshot()
  result.after_natural_count = state.pickups.natural_count
  result.after_drop_count = state.pickups.drop_count
  return result
end

local function new_direct_pickup_snake(state)
  local snake = assert(state:allocate_snake())
  snake.x_m = 0
  snake.y_m = 0
  snake.heading_rad = 0
  snake.score = Config.SCORE.INITIAL
  snake.segment_count = 1
  snake.segment_x_m = {}
  snake.segment_y_m = {}
  return snake
end

function ArenaScenarios.drop_pickup_cooldown()
  local queue = Events.new_queue()
  local state = State.new({ seed = 1 })
  local snake = new_direct_pickup_snake(state)
  local cooldown_ticks = ArenaScenarios.DIRECT_PICKUP_COOLDOWN_TICKS
  local pickup_id = assert(DropPool.spawn_food10(state, nil, 0, 0, 0, snake.entity_id, cooldown_ticks))
  local direct = {
    pickup_id = pickup_id,
    snake_entity_id = snake.entity_id,
    initial_snapshot = state.pickups:snapshot(),
  }
  Absorption.step(state, queue)
  direct.blocked_drop_count = state.pickups.drop_count
  direct.blocked_score = snake.score
  for _ = 1, cooldown_ticks - 1 do
    DropPool.advance_timers(state)
  end
  direct.almost_ready_snapshot = state.pickups:snapshot()
  Absorption.step(state, queue)
  direct.almost_ready_drop_count = state.pickups.drop_count
  DropPool.advance_timers(state)
  direct.ready_snapshot = state.pickups:snapshot()
  Absorption.step(state, queue)
  direct.final_drop_count = state.pickups.drop_count
  direct.final_score = snake.score
  direct.final_segment_count = snake.segment_count
  direct.final_snapshot = state.pickups:snapshot()

  local absorb_state = State.new({ seed = 2 })
  local magnet_snake = new_direct_pickup_snake(absorb_state)
  magnet_snake.magnet_pickup_count = 2
  assert(DropPool.spawn_food10(absorb_state, nil, 0.75, 0, 0, magnet_snake.entity_id, cooldown_ticks))
  Absorption.step(absorb_state, queue)
  local magnet = { blocked_snapshot = absorb_state.pickups:snapshot() }
  for _ = 1, cooldown_ticks do
    DropPool.advance_timers(absorb_state)
  end
  Absorption.step(absorb_state, queue)
  magnet.final_snapshot = absorb_state.pickups:snapshot()
  magnet.final_score = magnet_snake.score

  local write_state = State.new({ seed = 3 })
  local write_id = assert(DropPool.spawn_food10(write_state, nil, 1, 1, 0, 0, 0))
  assert(DropPool.set_pickup_cooldown(write_state, write_id, 42, 15))
  local write = { written_snapshot = write_state.pickups:snapshot() }
  write.missing_updated = DropPool.set_pickup_cooldown(write_state, write_id + 100, 42, 15)
  assert(DropPool.set_pickup_cooldown(write_state, write_id, 42, 0))
  write.cleared_snapshot = write_state.pickups:snapshot()
  return { direct = direct, magnet = magnet, write = write }
end

function ArenaScenarios.same_account_revive_mud_swamp()
  local state = State.new({ seed = 1, npc_enabled = false })
  local cast_tick = 10
  local activation_ticks = assert(math.tointeger(Config.SKILLS.MudSwamp.LANDING_S * Config.TICK_RATE))
  state.tick = cast_tick
  local old_snake = assert(state:allocate_snake())
  old_snake.kind = Protocol.ENTITY_KINDS.PLAYER
  old_snake.account_id = "acc-owner"
  old_snake.color_index = 3
  old_snake.x_m = -5
  old_snake.y_m = 0
  old_snake.heading_rad = 0
  old_snake.in_use = true
  old_snake.held_skill = Protocol.SKILLS.MUD_SWAMP
  assert(MudSwamp.cast(state, old_snake, nil))

  local placed = assert(state.placed[1])
  local old_entity_id = old_snake.entity_id
  local old_slot_index = nil
  for i = 1, state.snake_capacity do
    if state.snakes[i] == old_snake then
      old_slot_index = i
      break
    end
  end
  assert(old_slot_index ~= nil)
  assert(state:release_snake_at(old_slot_index))
  state.tick = cast_tick + activation_ticks

  local revived = assert(state:allocate_snake())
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
  return {
    placed_owner_account_id = placed.owner_account_id,
    old_entity_id = old_entity_id,
    revived_entity_id = revived.entity_id,
    update_tick = state.tick,
    activation_tick = placed.activation_tick,
    expires_tick = placed.expires_tick,
    revived_mud_slowed = revived.mud_slowed,
    enemy_mud_slowed = enemy.mud_slowed,
  }
end

function ArenaScenarios.leaving_npc_placed_cleanup(seed)
  local state = State.new({ seed = seed })
  local leaving_npc = assert(state:allocate_npc_snake())
  leaving_npc.kind = Protocol.ENTITY_KINDS.NPC
  leaving_npc.leaving = true
  leaving_npc.x_m = 0
  leaving_npc.y_m = 0
  leaving_npc.score = Config.SCORE.INITIAL
  leaving_npc.segment_count = 1
  leaving_npc.segment_x_m = { -1 }
  leaving_npc.segment_y_m = { 0 }
  leaving_npc.pending_death_cause = Protocol.DEATH_CAUSES.WALL

  local active_npc = assert(state:allocate_npc_snake())
  active_npc.kind = Protocol.ENTITY_KINDS.NPC
  active_npc.leaving = false
  active_npc.x_m = 10
  active_npc.y_m = 10
  active_npc.score = Config.SCORE.INITIAL
  active_npc.segment_count = 1
  active_npc.segment_x_m = { 9 }
  active_npc.segment_y_m = { 10 }
  active_npc.pending_death_cause = Protocol.DEATH_CAUSES.WALL
  local active_npc_id = active_npc.entity_id

  state.placed = {
    { id = 1, kind = Protocol.PLACED_KINDS.MUD_SWAMP, owner_id = leaving_npc.entity_id, x_m = 0, y_m = 0, radius_m = 5 },
    { id = 2, kind = Protocol.PLACED_KINDS.MUD_SWAMP, owner_id = active_npc_id, x_m = 10, y_m = 10, radius_m = 5 },
    { id = 3, kind = Protocol.PLACED_KINDS.MUD_SWAMP, owner_id = 999, x_m = 20, y_m = 20, radius_m = 5 },
  }
  Collision.settle_deaths(state, nil)
  local owner_ids = {}
  for i, placed in ipairs(state.placed) do
    owner_ids[i] = placed.owner_id
  end
  return { active_npc_id = active_npc_id, placed_owner_ids = owner_ids }
end

return ArenaScenarios
