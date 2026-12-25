-- 固定 30 Hz 权威模拟的单一 tick 调度：按固定十阶段顺序结算，计时集中在第⑨阶段。
local Phases = require("server.arena.phases")
local Snapshot = require("server.arena.snapshot")
local Spawn = require("server.arena.spawn")
local Movement = require("server.arena.movement")
local Absorption = require("server.arena.absorption")
local Collision = require("server.arena.collision")
local NaturalSpawn = require("server.arena.natural_spawn")
local Skills = require("server.arena.skills")
local DropPool = require("server.arena.drop_pool")
local MudSwamp = require("server.arena.mud_swamp")
local DisguiseMine = require("server.arena.disguise_mine")
local AreaSkills = require("server.arena.area_skills")
local Npc = require("server.arena.npc")
local AutoTurret = require("server.arena.auto_turret")

local Tick = {}

local function step_commands(state, commands, events, tick)
  commands:apply_due(state, events, tick)
end

local function step_movement(state, _commands, _events, _tick)
  Movement.step(state)
end

local function step_absorption_pickup_growth(state, _commands, events, _tick)
  Absorption.step(state, events)
end

local function step_entity_settlement(state, _commands, events, _tick)
  AutoTurret.step(state, events)
  DisguiseMine.resolve_triggers(state, events)
end

local function step_collision_kill(state, _commands, _events, _tick)
  Collision.step(state)
end

local function step_death_drop(state, _commands, events, _tick)
  Collision.settle_deaths(state, events)
end

local function step_refresh(state, _commands, _events, _tick)
  NaturalSpawn.step(state)
end

local function step_npc(state, _commands, events, _tick)
  Npc.step(state, events)
end

-- 计时统一在此阶段推进；复活等待倒计时归零自动触发免费复活。
local function step_timers(state, commands, events, tick)
  Skills.advance_buffs(state, tick)
  Spawn.advance_protection(state, tick)
  DropPool.advance_timers(state, tick)
  MudSwamp.advance(state, events, tick)
  AutoTurret.advance(state, events, tick)
  DisguiseMine.advance(state, events, tick)
  AreaSkills.advance(state, events, tick)
  commands.advance_auto_revives(state, events, tick)
end

local function step_snapshot_events(state, _commands, _events, _tick)
  Snapshot.finalize(state)
end

local PHASE_HANDLERS = {
  commands = step_commands,
  movement = step_movement,
  absorption_pickup_growth = step_absorption_pickup_growth,
  entity_settlement = step_entity_settlement,
  collision_kill = step_collision_kill,
  death_drop = step_death_drop,
  refresh = step_refresh,
  npc = step_npc,
  timers = step_timers,
  snapshot_events = step_snapshot_events,
}

for i = 1, #Phases do
  local phase_name = Phases[i]
  if PHASE_HANDLERS[phase_name] == nil then
    error("缺少阶段处理器: " .. phase_name)
  end
end

---@param state SimulationState
---@param commands SnakeCommands
---@param events SnakeEventQueue
---@return integer
function Tick.step(state, commands, events)
  state.tick = state.tick + 1
  local tick = state.tick
  for i = 1, #Phases do
    local phase_name = Phases[i]
    local handler = PHASE_HANDLERS[phase_name]
    if handler == nil then
      error("缺少阶段处理器: " .. phase_name)
    end
    handler(state, commands, events, tick)
  end
  return tick
end

return Tick
