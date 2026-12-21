-- 固定 tick 第⑨阶段计时收敛测试：阶段顺序、首拍完整时长与快照前统一推进。
local Core = require("server.arena.api")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local State = require("server.arena.state")
local Commands = require("server.arena.commands")
local Events = require("server.arena.events")
local Tick = require("server.arena.tick")
local Movement = require("server.arena.movement")
local Absorption = require("server.arena.absorption")
local AutoTurret = require("server.arena.auto_turret")
local DisguiseMine = require("server.arena.disguise_mine")
local Collision = require("server.arena.collision")
local NaturalSpawn = require("server.arena.natural_spawn")
local Npc = require("server.arena.npc")
local Skills = require("server.arena.skills")
local Spawn = require("server.arena.spawn")
local DropPool = require("server.arena.drop_pool")
local MudSwamp = require("server.arena.mud_swamp")
local AreaSkills = require("server.arena.area_skills")
local Snapshot = require("server.arena.snapshot")
local Session = require("server.arena.session")
local Revive = require("server.arena.revive")

local Config = Kernel.Config
local TICK_RATE = Config.TICK_RATE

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

describe("server.arena 固定 tick 第⑨阶段计时", function()
  it("十阶段严格按序执行，全部可变计时集中在第⑨阶段且位于快照之前", function()
    local order = {}
    local originals = {}
    local function patch(target, key, label)
      local original = target[key]
      originals[#originals + 1] = { target = target, key = key, original = original }
      target[key] = function(...)
        order[#order + 1] = label
        return original(...)
      end
    end

    local ok, err = pcall(function()
      local simulation = Core.Simulation.new({ seed = 1 })
      local commands = simulation._commands
      local original_apply_due = commands.apply_due
      commands.apply_due = function(self, ...)
        order[#order + 1] = "commands"
        return original_apply_due(self, ...)
      end

      patch(Movement, "step", "movement")
      patch(Absorption, "step", "absorption_pickup_growth")
      patch(AutoTurret, "step", "entity_settlement")
      patch(DisguiseMine, "resolve_triggers", "entity_settlement")
      patch(Collision, "step", "collision_kill")
      patch(Collision, "settle_deaths", "death_drop")
      patch(NaturalSpawn, "step", "refresh")
      patch(Npc, "step", "npc")
      patch(Skills, "advance_buffs", "timers:buffs")
      patch(Spawn, "advance_protection", "timers:protection")
      patch(DropPool, "advance_timers", "timers:drop")
      patch(MudSwamp, "advance", "timers:mud")
      patch(AutoTurret, "advance", "timers:turret")
      patch(DisguiseMine, "advance", "timers:mine")
      patch(AreaSkills, "advance", "timers:projectile_effect")
      patch(Snapshot, "finalize", "snapshot_events")

      assert.are.equal(1, simulation:step())
      local expected = {
        "commands",
        "movement",
        "absorption_pickup_growth",
        "entity_settlement",
        "entity_settlement",
        "collision_kill",
        "death_drop",
        "death_drop",
        "refresh",
        "npc",
        "timers:buffs",
        "timers:protection",
        "timers:drop",
        "timers:mud",
        "timers:turret",
        "timers:mine",
        "timers:projectile_effect",
        "snapshot_events",
      }
      assert.are.same(expected, order)
    end)
    for i = #originals, 1, -1 do
      local entry = originals[i]
      entry.target[entry.key] = entry.original
    end
    if not ok then
      error(err, 0)
    end
  end)

  it("新施加的 Buff、出生保护、掉落、泥坑、炮台、地雷与投射物保持首拍完整并在下一拍统一减一，快照读取推进后的值", function()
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
      5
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

    local mud_activation_full = mud.activation_ticks
    local mud_remaining_full = mud.remaining_ticks
    local turret_remaining_full = turret.remaining_ticks
    local turret_cooldown_full = turret.cooldown_ticks
    local mine_remaining_full = mine.remaining_ticks
    local projectile_remaining_full = projectile.remaining_ticks
    local effect_remaining_full = effect.remaining_ticks

    assert.are.equal(protection_full, snake.protection_ticks)
    assert.are.equal(buff_full, snake.golden_bell_ticks)
    assert.are.equal(drop_lifetime, drop_slot.expires_in_ticks)
    assert.are.equal(5, drop_slot.cooldown_ticks)
    assert.are.equal(12, mud_activation_full)
    assert.are.equal(900, mud_remaining_full)
    assert.is_true(turret_remaining_full > 0)
    assert.are.equal(0, turret_cooldown_full)
    assert.is_true(mine_remaining_full > 0)
    assert.is_true(projectile_remaining_full > 0)
    assert.is_true(effect_remaining_full > 0)

    local commands = Commands.new()
    assert.are.equal(6, Tick.step(state, commands, events))

    assert.are.equal(protection_full - 1, snake.protection_ticks)
    assert.are.equal(buff_full - 1, snake.golden_bell_ticks)
    assert.are.equal(drop_lifetime - 1, drop_slot.expires_in_ticks)
    assert.are.equal(4, drop_slot.cooldown_ticks)
    assert.are.equal(mud_activation_full - 1, mud.activation_ticks)
    assert.are.equal(mud_remaining_full, mud.remaining_ticks)
    assert.are.equal(turret_remaining_full - 1, turret.remaining_ticks)
    assert.are.equal(6, turret.cooldown_updated_tick)
    local turret_cooldown_after_settlement = turret.cooldown_ticks
    assert.is_true(turret_cooldown_after_settlement > 1)
    assert.are.equal(mine_remaining_full - 1, mine.remaining_ticks)
    assert.are.equal(projectile_remaining_full - 1, projectile.remaining_ticks)
    assert.are.equal(effect_remaining_full - 1, effect.remaining_ticks)

    local snapshot = Snapshot.create(state)
    local snake_row = assert(find_snapshot_row(snapshot.snakes, function(row)
      return row.entity_id == snake.entity_id
    end))
    assert.are.equal(protection_full - 1, snake_row.buffs.protection_ticks)
    assert.are.equal(buff_full - 1, snake_row.buffs.golden_bell_ticks)
    local pickup_row = assert(find_snapshot_row(snapshot.pickups, function(row)
      return row.entity_id == drop_id
    end))
    assert.are.equal(drop_lifetime - 1, pickup_row.expires_in_ticks)
    assert.are.equal(4, pickup_row.cooldown_ticks)
    local mud_row = assert(find_snapshot_row(snapshot.placed, function(row)
      return row.entity_id == mud.entity_id
    end))
    assert.are.equal(mud_activation_full - 1, mud_row.activation_ticks)
    assert.are.equal(mud_remaining_full, mud_row.remaining_ticks)
    local turret_row = assert(find_snapshot_row(snapshot.placed, function(row)
      return row.entity_id == turret.entity_id
    end))
    assert.are.equal(turret_remaining_full - 1, turret_row.remaining_ticks)
    assert.are.equal(turret_cooldown_after_settlement, turret_row.cooldown_ticks)
    local mine_row = assert(find_snapshot_row(snapshot.placed, function(row)
      return row.entity_id == mine.entity_id
    end))
    assert.are.equal(mine_remaining_full - 1, mine_row.remaining_ticks)
    local projectile_row = assert(find_snapshot_row(snapshot.projectiles, function(row)
      return row.kind == Protocol.PROJECTILE_KINDS.INK_BOMB
    end))
    assert.are.equal(projectile_remaining_full - 1, projectile_row.remaining_ticks)
    local effect_row = assert(find_snapshot_row(snapshot.effects, function(row)
      return row.kind == Protocol.EFFECT_KINDS.FIRE_RING
    end))
    assert.are.equal(effect_remaining_full - 1, effect_row.remaining_ticks)

    assert.are.equal(7, Tick.step(state, commands, events))
    assert.are.equal(turret_remaining_full - 2, turret.remaining_ticks)
    assert.are.equal(turret_cooldown_after_settlement - 1, turret.cooldown_ticks)
  end)

  it("复活等待倒计时由 tick 派生，首拍保持完整并在下一拍快照减一", function()
    local state = State.new({ seed = 7, npc_enabled = false })
    local session = assert(Session.enter(state, "acc-revive"))
    local snake = assert(Session.select_color(state, "acc-revive", 4))
    state.tick = 10
    assert.is_true(Revive.begin_waiting(state, snake))
    local slot_index = assert(find_slot_index(state, snake))
    assert.is_true(state:release_snake_at(slot_index))

    local waiting = assert(session.revive_waiting)
    assert.is_true(waiting.total_ticks > 0)
    assert.are.equal(10 + waiting.total_ticks, waiting.ready_tick)
    local first = Snapshot.create(state)
    assert.are.equal(1, #first.revive_waiting)
    assert.are.equal(waiting.total_ticks, first.revive_waiting[1].remaining_ticks)

    assert.are.equal(11, Tick.step(state, Commands.new(), Events.new_queue()))
    local second = Snapshot.create(state)
    assert.are.equal(waiting.total_ticks - 1, second.revive_waiting[1].remaining_ticks)
  end)
end)
