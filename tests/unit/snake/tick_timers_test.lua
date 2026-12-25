-- 固定 tick 第⑨阶段计时收敛测试：阶段顺序、首拍完整时长与快照前统一推进。
local Core = require("server.arena.api")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Helpers = require("tests.support.arena_test_helpers")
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

local Config = Kernel.Config
local TICK_RATE = Config.TICK_RATE
local MUD_ACTIVATION_TICKS = assert(math.tointeger(Config.SKILLS.MudSwamp.LANDING_S * TICK_RATE))
local MUD_DURATION_TICKS = assert(math.tointeger(Config.SKILLS.MudSwamp.DURATION_S * TICK_RATE))
local PROTECTION_FULL_TICKS = assert(math.tointeger(Config.SPAWN.PROTECTION_S * TICK_RATE))
local GOLDEN_BELL_FULL_TICKS = assert(math.tointeger(Config.SKILLS.GoldenBell.DURATION_S * TICK_RATE))
local DROP_LIFETIME_TICKS = assert(math.tointeger(Config.DROP_POOL.ITEM_LIFETIME_S * TICK_RATE))
local DROP_COOLDOWN_FULL_TICKS = assert(math.tointeger(
  Config.SKILLS.AutoTurret.VICTIM_PICKUP_COOLDOWN_S * TICK_RATE
))
local TURRET_DURATION_TICKS = assert(math.tointeger(Config.SKILLS.AutoTurret.DURATION_S * TICK_RATE))
local MINE_DURATION_TICKS = assert(math.tointeger(Config.SKILLS.DisguiseMine.DURATION_S * TICK_RATE))
local INK_BOMB_FLIGHT_TICKS = assert(math.tointeger(Config.SKILLS.InkBomb.FLIGHT_S * TICK_RATE))
local FIRE_RING_DURATION_TICKS = assert(math.tointeger(
  Config.SKILLS.FireRing.EXPAND_EFFECT_DURATION_S * TICK_RATE
))
local HALF_WIDTH_M = Config.ARENA.WIDTH_M / 2
local SPAWN_MARGIN_M = Config.SPAWN.BOUNDARY_MARGIN_M

local INK_BOMB_ROLL = 801
local FIRE_RING_ROLL = 821
local MUD_SWAMP_ROLL = 841
local AUTO_TURRET_ROLL = 861
local GOLDEN_BELL_ROLL = 901
local DISGUISE_MINE_ROLL = 981

local function find_row(rows, predicate)
  for i = 1, #rows do
    if predicate(rows[i]) then
      return rows[i]
    end
  end
  return nil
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
      assert.are.same({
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
      }, order)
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
    -- 1. 在同一公开 Simulation 中逐技能施放：出生保护、金钟罩 Buff、泥坑、地雷、墨水弹、火环，
    --    验证每类计时器在施加/施放当拍快照保持完整，在下一拍快照统一减一。
    local caster = { account_id = "acc-timer", x_m = -40, y_m = 0, heading_rad = 0 }
    local pickups = {
      [1] = { roll = GOLDEN_BELL_ROLL, at_spawn = caster },
      [2] = { roll = MUD_SWAMP_ROLL, at_spawn = caster },
      [3] = { roll = DISGUISE_MINE_ROLL, at_spawn = caster },
      [4] = { roll = INK_BOMB_ROLL, at_spawn = caster },
      [5] = { roll = FIRE_RING_ROLL, at_spawn = caster },
    }
    local sim = Core.Simulation.new({
      rng = Helpers.build_rng({ caster }, pickups, { unit_default = 0.0 }),
      npc_enabled = false,
    })
    Helpers.submit_spawns(sim, { caster })
    assert.are.equal(1, sim:step())
    assert.are.equal(PROTECTION_FULL_TICKS, sim:snapshot().snakes[1].buffs.protection_ticks)
    assert.are.equal(2, sim:step())
    assert.are.equal(PROTECTION_FULL_TICKS - 1, sim:snapshot().snakes[1].buffs.protection_ticks)

    -- 依次拾取并在各自独立拍施放，检查当拍完整、下一拍减一。
    local seq = 3
    local function pick_and_cast(natural_index, skill)
      local pick_tick = natural_index * Helpers.NATURAL_SPAWN_INTERVAL_TICKS + 1
      Helpers.step_to(sim, pick_tick)
      assert.are.equal(skill, sim:snapshot().snakes[1].held_skill)
      local cast_tick = pick_tick + 1
      assert.is_true(Helpers.submit_cast(sim, "acc-timer", seq, skill, cast_tick))
      seq = seq + 1
      assert.are.equal(cast_tick, sim:step())
      local on_cast = sim:snapshot()
      assert.are.equal(cast_tick + 1, sim:step())
      local after_one = sim:snapshot()
      return on_cast, after_one
    end

    local bell_cast, bell_next = pick_and_cast(1, Protocol.SKILLS.GOLDEN_BELL)
    assert.are.equal(GOLDEN_BELL_FULL_TICKS, bell_cast.snakes[1].buffs.golden_bell_ticks)
    assert.are.equal(GOLDEN_BELL_FULL_TICKS - 1, bell_next.snakes[1].buffs.golden_bell_ticks)

    local mud_cast, mud_next = pick_and_cast(2, Protocol.SKILLS.MUD_SWAMP)
    local mud0 = assert(find_row(mud_cast.placed, function(r) return r.kind == Protocol.PLACED_KINDS.MUD_SWAMP end))
    local mud1 = assert(find_row(mud_next.placed, function(r) return r.entity_id == mud0.entity_id end))
    assert.are.equal(MUD_ACTIVATION_TICKS, mud0.activation_ticks)
    assert.are.equal(MUD_DURATION_TICKS, mud0.remaining_ticks)
    assert.are.equal(MUD_ACTIVATION_TICKS - 1, mud1.activation_ticks)
    assert.are.equal(MUD_DURATION_TICKS, mud1.remaining_ticks)

    local mine_cast, mine_next = pick_and_cast(3, Protocol.SKILLS.DISGUISE_MINE)
    local mine0 = assert(find_row(mine_cast.placed, function(r) return r.kind == Protocol.PLACED_KINDS.DISGUISE_MINE end))
    local mine1 = assert(find_row(mine_next.placed, function(r) return r.entity_id == mine0.entity_id end))
    assert.are.equal(MINE_DURATION_TICKS, mine0.remaining_ticks)
    assert.are.equal(MINE_DURATION_TICKS - 1, mine1.remaining_ticks)

    local ink_cast, ink_next = pick_and_cast(4, Protocol.SKILLS.INK_BOMB)
    local proj0 = assert(find_row(ink_cast.projectiles, function(r) return r.kind == Protocol.PROJECTILE_KINDS.INK_BOMB end))
    local proj1 = assert(find_row(ink_next.projectiles, function(r) return r.entity_id == proj0.entity_id end))
    assert.are.equal(INK_BOMB_FLIGHT_TICKS, proj0.remaining_ticks)
    assert.are.equal(INK_BOMB_FLIGHT_TICKS - 1, proj1.remaining_ticks)

    local ring_cast, ring_next = pick_and_cast(5, Protocol.SKILLS.FIRE_RING)
    local eff0 = assert(find_row(ring_cast.effects, function(r) return r.kind == Protocol.EFFECT_KINDS.FIRE_RING end))
    local eff1 = assert(find_row(ring_next.effects, function(r) return r.entity_id == eff0.entity_id end))
    assert.are.equal(FIRE_RING_DURATION_TICKS, eff0.remaining_ticks)
    assert.are.equal(FIRE_RING_DURATION_TICKS - 1, eff1.remaining_ticks)

    -- 2. 自动炮台寿命与射击冷却、以及炮台命中产生的带冷却掉落物：首拍完整，次拍统一减一。
    local cast_tick = PROTECTION_FULL_TICKS + 4
    local shooter = Helpers.spawn_for_position_at("acc-shooter", -10, 0, 0, cast_tick)
    local victim = Helpers.spawn_for_position_at("acc-victim", -4, 0, 0, cast_tick)
    local turret_sim = Core.Simulation.new({
      rng = Helpers.build_rng(
        { shooter, victim },
        { [1] = { roll = AUTO_TURRET_ROLL, at_spawn = shooter } },
        { unit_default = 0.0 }
      ),
      npc_enabled = false,
    })
    Helpers.submit_spawns(turret_sim, { shooter, victim }, {
      ["acc-victim"] = { SNAKE_BODY = 3 },
    })
    assert.are.equal(1, turret_sim:step())
    Helpers.step_to(turret_sim, cast_tick - 1)
    assert.are.equal(Protocol.SKILLS.AUTO_TURRET, Helpers.find_snake(turret_sim:snapshot(), "acc-shooter").held_skill)
    assert.is_true(Helpers.submit_cast(turret_sim, "acc-shooter", 3, Protocol.SKILLS.AUTO_TURRET, cast_tick))
    assert.are.equal(cast_tick, turret_sim:step())

    -- 施放当拍炮台在阶段④立即开火（处于射程内），开火后产生 8 tick 冷却并命中掉落冷却 Food10。
    local fire_snap = turret_sim:snapshot()
    local turret0 = assert(find_row(fire_snap.placed, function(r) return r.kind == Protocol.PLACED_KINDS.AUTO_TURRET end))
    local drops0 = Helpers.drops_in_snapshot(fire_snap)
    assert.are.equal(TURRET_DURATION_TICKS, turret0.remaining_ticks)
    assert.are.equal(8, turret0.cooldown_ticks)
    assert.is_true(#drops0 >= 1)
    local drop0 = drops0[1]
    assert.are.equal(DROP_LIFETIME_TICKS, drop0.expires_in_ticks)
    assert.are.equal(DROP_COOLDOWN_FULL_TICKS, drop0.cooldown_ticks)

    assert.are.equal(cast_tick + 1, turret_sim:step())
    local next_snap = turret_sim:snapshot()
    local turret1 = assert(find_row(next_snap.placed, function(r) return r.entity_id == turret0.entity_id end))
    local drop1 = assert(find_row(next_snap.pickups, function(r) return r.entity_id == drop0.entity_id end))
    assert.are.equal(TURRET_DURATION_TICKS - 1, turret1.remaining_ticks)
    assert.are.equal(7, turret1.cooldown_ticks)
    assert.are.equal(DROP_LIFETIME_TICKS - 1, drop1.expires_in_ticks)
    assert.are.equal(DROP_COOLDOWN_FULL_TICKS - 1, drop1.cooldown_ticks)
  end)

  it("复活等待倒计时由 tick 派生，首拍保持完整并在下一拍快照减一", function()
    local spawn = { account_id = "acc-revive", x_m = HALF_WIDTH_M - SPAWN_MARGIN_M, y_m = 0, heading_rad = 0 }
    local sim = Core.Simulation.new({
      rng = Helpers.build_rng({ spawn }, nil, { unit_default = 0.0 }),
      npc_enabled = false,
    })
    Helpers.submit_spawns(sim, { spawn })
    assert.are.equal(1, sim:step())
    local death_tick = 1 + PROTECTION_FULL_TICKS
    Helpers.step_to(sim, death_tick)

    local on_death = sim:snapshot("acc-revive")
    assert.are.equal(0, #on_death.snakes)
    assert.is_not_nil(on_death.local_player)
    assert.is_not_nil(on_death.local_player.revive)
    local total_ticks = on_death.local_player.revive.remaining_ticks
    assert.are.equal(assert(math.tointeger(Config.REVIVE.WAIT_BASE_S * TICK_RATE)), total_ticks)
    assert.are.equal("integer", math.type(total_ticks))

    assert.are.equal(death_tick + 1, sim:step())
    local next_snap = sim:snapshot("acc-revive")
    assert.is_not_nil(next_snap.local_player.revive)
    assert.are.equal(total_ticks - 1, next_snap.local_player.revive.remaining_ticks)
  end)
end)
