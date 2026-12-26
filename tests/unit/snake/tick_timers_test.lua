-- 固定 tick 第⑨阶段计时收敛测试：阶段顺序、首拍完整时长与快照前统一推进。
local Core = require("server.arena.api")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local H = require("tests.support.arena_test_helpers")
local Movement = require("server.arena.movement")
local Pickups = require("server.arena.pickups")
local Collision = require("server.arena.collision")
local CombatSkills = require("server.arena.combat_skills")
local PlacedSkills = require("server.arena.placed_skills")
local Skills = require("server.arena.skills")
local Commands = require("server.arena.commands")
local Npc = require("server.arena.npc")
local Snapshot = require("server.arena.snapshot")

local Config, TICK_RATE = Kernel.Config, Kernel.Config.TICK_RATE

local function ticks_of(seconds)
  return assert(math.tointeger(seconds * TICK_RATE))
end

local function find_by(rows, field, value)
  for i = 1, #rows do
    if rows[i][field] == value then
      return rows[i]
    end
  end
  return nil
end

describe("server.arena 固定 tick 第⑨阶段计时", function()
  it("十阶段严格按序执行，全部可变计时集中在第⑨阶段且位于快照之前", function()
    local order, originals, expected = {}, {}, { "commands" }

    local function patch(target, key, label)
      local orig = target[key]
      originals[#originals + 1] = { target, key, orig }
      target[key] = function(...)
        order[#order + 1] = label
        return orig(...)
      end
    end
    local ok, err = pcall(function()
      local sim = Core.Simulation.new({ seed = 1 })
      patch(sim._commands, "apply_due", "commands")
      for _, h in ipairs({
        { PlacedSkills, "update_slowed", "movement:slowed" }, { Movement, "step", "movement" },
        { Skills, "step_absorption", "absorption_pickup_growth" },
        { PlacedSkills, "step_turrets", "entity_settlement:turrets" },
        { PlacedSkills, "resolve_mines", "entity_settlement:mines" },
        { Collision, "step", "collision_kill" }, { Collision, "settle_deaths", "death_drop" },
        { Pickups, "step_natural_spawn", "refresh" }, { Npc, "step", "npc" },
        { Skills, "advance_buffs", "timers:buffs" }, { Commands, "advance_protection", "timers:protection" },
        { Pickups, "advance_timers", "timers:drop" }, { PlacedSkills, "advance", "timers:placed" },
        { CombatSkills, "advance", "timers:projectile_effect" },
        { Commands, "advance_auto_revives", "timers:auto_revives" },
        { Snapshot, "finalize", "snapshot_events" },
      }) do
        expected[#expected + 1] = h[3]
        patch(h[1], h[2], h[3])
      end
      assert.are.equal(1, sim:step())
      assert.are.same(expected, order)
    end)
    for i = #originals, 1, -1 do
      originals[i][1][originals[i][2]] = originals[i][3]
    end
    if not ok then
      error(err, 0)
    end
  end)

  it("新施加的 Buff、出生保护、掉落、泥坑、炮台、地雷与投射物保持首拍完整并在下一拍统一减一，快照读取推进后的值", function()
    local caster, pickups = { account_id = "acc-timer", x_m = -40, y_m = 0, heading_rad = 0 }, {}
    local specs = {
      { Protocol.SKILLS.GOLDEN_BELL, H.ROLLS.GOLDEN_BELL, nil, nil, ticks_of(Config.SKILLS.GoldenBell.DURATION_S) },
      { Protocol.SKILLS.MUD_SWAMP, H.ROLLS.MUD_SWAMP, "placed", Protocol.PLACED_KINDS.MUD_SWAMP,
        ticks_of(Config.SKILLS.MudSwamp.DURATION_S), ticks_of(Config.SKILLS.MudSwamp.LANDING_S) },
      { Protocol.SKILLS.DISGUISE_MINE, H.ROLLS.DISGUISE_MINE, "placed", Protocol.PLACED_KINDS.DISGUISE_MINE,
        ticks_of(Config.SKILLS.DisguiseMine.DURATION_S) },
      { Protocol.SKILLS.INK_BOMB, H.ROLLS.INK_BOMB, "projectiles", Protocol.PROJECTILE_KINDS.INK_BOMB,
        ticks_of(Config.SKILLS.InkBomb.FLIGHT_S) },
      { Protocol.SKILLS.FIRE_RING, H.ROLLS.FIRE_RING, "effects", Protocol.EFFECT_KINDS.FIRE_RING,
        ticks_of(Config.SKILLS.FireRing.EXPAND_EFFECT_DURATION_S) },
    }
    for i, sp in ipairs(specs) do
      pickups[i] = { roll = sp[2], at_spawn = caster }
    end
    local sim = Core.Simulation.new({
      rng = H.build_rng({ caster }, pickups, { unit_default = 0.0 }), npc_enabled = false,
    })
    H.submit_spawns(sim, { caster })
    assert.are.equal(1, sim:step())
    assert.are.equal(H.SPAWN_PROTECTION_TICKS, sim:snapshot().snakes[1].buffs.protection_ticks)
    assert.are.equal(2, sim:step())
    assert.are.equal(H.SPAWN_PROTECTION_TICKS - 1, sim:snapshot().snakes[1].buffs.protection_ticks)

    for i, sp in ipairs(specs) do
      local pt = i * H.NATURAL_SPAWN_INTERVAL_TICKS + 1
      H.step_to(sim, pt)
      assert.are.equal(sp[1], sim:snapshot().snakes[1].held_skill)
      assert.is_true(H.submit_cast(sim, "acc-timer", 2 + i, sp[1], pt + 1))
      assert.are.equal(pt + 1, sim:step())
      local s0 = sim:snapshot()
      assert.are.equal(pt + 2, sim:step())
      local s1 = sim:snapshot()
      if sp[3] == nil then
        assert.are.equal(sp[5], s0.snakes[1].buffs.golden_bell_ticks)
        assert.are.equal(sp[5] - 1, s1.snakes[1].buffs.golden_bell_ticks)
      else
        local r0 = assert(find_by(s0[sp[3]], "kind", sp[4]))
        local r1 = assert(find_by(s1[sp[3]], "entity_id", r0.entity_id))
        if sp[6] ~= nil then
          H.assert_fields(r0, { activation_ticks = sp[6], remaining_ticks = sp[5] })
          H.assert_fields(r1, { activation_ticks = sp[6] - 1, remaining_ticks = sp[5] })
        else
          assert.are.equal(sp[5], r0.remaining_ticks)
          assert.are.equal(sp[5] - 1, r1.remaining_ticks)
        end
      end
    end

    local cast_tick = H.SPAWN_PROTECTION_TICKS + 4
    local shooter = H.spawn_for_position_at("acc-shooter", -10, 0, 0, cast_tick)
    local victim = H.spawn_for_position_at("acc-victim", -4, 0, 0, cast_tick)
    local trng = H.build_rng(
      { shooter, victim }, { [1] = { roll = H.ROLLS.AUTO_TURRET, at_spawn = shooter } }, { unit_default = 0.0 }
    )
    local tsim = Core.Simulation.new({ rng = trng, npc_enabled = false })
    H.submit_spawns(tsim, { shooter, victim }, { ["acc-victim"] = { SNAKE_BODY = 3 } })
    H.step_to(tsim, cast_tick - 1)
    assert.are.equal(Protocol.SKILLS.AUTO_TURRET, H.find_snake(tsim:snapshot(), "acc-shooter").held_skill)
    assert.is_true(H.submit_cast(tsim, "acc-shooter", 3, Protocol.SKILLS.AUTO_TURRET, cast_tick))
    assert.are.equal(cast_tick, tsim:step())

    local tdur = ticks_of(Config.SKILLS.AutoTurret.DURATION_S)
    local dlife = ticks_of(Config.DROP_POOL.ITEM_LIFETIME_S)
    local dcd = ticks_of(Config.SKILLS.AutoTurret.VICTIM_PICKUP_COOLDOWN_S)
    local snap0 = tsim:snapshot()
    local t0 = assert(find_by(snap0.placed, "kind", Protocol.PLACED_KINDS.AUTO_TURRET))
    local d0 = assert(H.drops_in_snapshot(snap0)[1])
    H.assert_fields(t0, { remaining_ticks = tdur, cooldown_ticks = 8 })
    H.assert_fields(d0, { expires_in_ticks = dlife, cooldown_ticks = dcd })
    assert.are.equal(cast_tick + 1, tsim:step())
    local snap1 = tsim:snapshot()
    H.assert_fields(assert(H.find_placed(snap1, t0.entity_id)), { remaining_ticks = tdur - 1, cooldown_ticks = 7 })
    H.assert_fields(
      assert(H.find_pickup(snap1, d0.entity_id)), { expires_in_ticks = dlife - 1, cooldown_ticks = dcd - 1 }
    )
  end)

  it("复活等待倒计时由 tick 派生，首拍保持完整并在下一拍快照减一", function()
    local spawn = {
      account_id = "acc-revive",
      x_m = Config.ARENA.WIDTH_M / 2 - Config.SPAWN.BOUNDARY_MARGIN_M,
      y_m = 0, heading_rad = 0,
    }
    local sim = Core.Simulation.new({ rng = H.build_rng({ spawn }, nil, { unit_default = 0.0 }), npc_enabled = false })
    H.submit_spawns(sim, { spawn })
    local death_tick = 1 + H.SPAWN_PROTECTION_TICKS
    H.step_to(sim, death_tick)
    local on_death = sim:snapshot("acc-revive")
    assert.are.equal(0, #on_death.snakes)
    local total = assert(on_death.local_player.revive).remaining_ticks
    assert.are.equal(ticks_of(Config.REVIVE.WAIT_BASE_S), total)
    assert.are.equal("integer", math.type(total))
    assert.are.equal(death_tick + 1, sim:step())
    assert.are.equal(total - 1, assert(sim:snapshot("acc-revive").local_player.revive).remaining_ticks)
  end)
end)
