-- 固定 tick 第⑨阶段计时收敛测试：阶段顺序、首拍完整时长与快照前统一推进。
local Core = require("server.arena.api")
local Kernel = require("common.arena_rules.api")
local TickTimerScenarios = require("tests.support.tick_timer_scenarios")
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
local INITIAL_DROP_COOLDOWN_TICKS = TickTimerScenarios.INITIAL_DROP_COOLDOWN_TICKS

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
    local result = TickTimerScenarios.first_tick_durations()
    local initial = result.initial
    assert.are.equal(result.protection_full, initial.protection_ticks)
    assert.are.equal(result.buff_full, initial.buff_ticks)
    assert.are.equal(result.drop_lifetime, initial.drop_ticks)
    assert.are.equal(INITIAL_DROP_COOLDOWN_TICKS, initial.drop_cooldown_ticks)
    assert.are.equal(MUD_ACTIVATION_TICKS, initial.mud_activation_ticks)
    assert.are.equal(MUD_DURATION_TICKS, initial.mud_remaining_ticks)
    assert.is_true(initial.turret_remaining_ticks > 0)
    assert.are.equal(0, initial.turret_cooldown_ticks)
    assert.is_true(initial.mine_remaining_ticks > 0)
    assert.is_true(initial.projectile_remaining_ticks > 0)
    assert.is_true(initial.effect_remaining_ticks > 0)

    local first = result.first
    assert.are.equal(6, result.first_tick)
    assert.are.equal(result.protection_full - 1, first.protection_ticks)
    assert.are.equal(result.buff_full - 1, first.buff_ticks)
    assert.are.equal(result.drop_lifetime - 1, first.drop_ticks)
    assert.are.equal(INITIAL_DROP_COOLDOWN_TICKS - 1, first.drop_cooldown_ticks)
    assert.are.equal(MUD_ACTIVATION_TICKS - 1, first.mud_activation_ticks)
    assert.are.equal(MUD_DURATION_TICKS, first.mud_remaining_ticks)
    assert.are.equal(initial.turret_remaining_ticks - 1, first.turret_remaining_ticks)
    assert.are.equal(6, first.turret_cooldown_updated_tick)
    assert.is_true(first.turret_cooldown_ticks > 1)
    assert.are.equal(initial.mine_remaining_ticks - 1, first.mine_remaining_ticks)
    assert.are.equal(initial.projectile_remaining_ticks - 1, first.projectile_remaining_ticks)
    assert.are.equal(initial.effect_remaining_ticks - 1, first.effect_remaining_ticks)

    local snapshot = result.snapshot
    assert.are.equal(result.protection_full - 1, snapshot.protection_ticks)
    assert.are.equal(result.buff_full - 1, snapshot.buff_ticks)
    assert.are.equal(result.drop_lifetime - 1, snapshot.drop_ticks)
    assert.are.equal(INITIAL_DROP_COOLDOWN_TICKS - 1, snapshot.drop_cooldown_ticks)
    assert.are.equal(MUD_ACTIVATION_TICKS - 1, snapshot.mud_activation_ticks)
    assert.are.equal(MUD_DURATION_TICKS, snapshot.mud_remaining_ticks)
    assert.are.equal(initial.turret_remaining_ticks - 1, snapshot.turret_remaining_ticks)
    assert.are.equal(first.turret_cooldown_ticks, snapshot.turret_cooldown_ticks)
    assert.are.equal(initial.mine_remaining_ticks - 1, snapshot.mine_remaining_ticks)
    assert.are.equal(initial.projectile_remaining_ticks - 1, snapshot.projectile_remaining_ticks)
    assert.are.equal(initial.effect_remaining_ticks - 1, snapshot.effect_remaining_ticks)

    assert.are.equal(7, result.second_tick)
    assert.are.equal(initial.turret_remaining_ticks - 2, result.second.turret_remaining_ticks)
    assert.are.equal(first.turret_cooldown_ticks - 1, result.second.turret_cooldown_ticks)
  end)

  it("复活等待倒计时由 tick 派生，首拍保持完整并在下一拍快照减一", function()
    local result = TickTimerScenarios.revive_waiting_countdown()
    assert.is_true(result.total_ticks > 0)
    assert.are.equal(result.cast_tick + result.total_ticks, result.ready_tick)
    assert.are.equal(1, result.first_count)
    assert.are.equal(result.total_ticks, result.first_remaining_ticks)
    assert.are.equal(result.cast_tick + 1, result.next_tick)
    assert.are.equal(result.total_ticks - 1, result.second_remaining_ticks)
  end)
end)
