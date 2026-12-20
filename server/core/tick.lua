-- 固定 30 Hz 权威模拟的单一 tick 调度：先推进边界计时，再按固定十阶段顺序结算。
local Phases = require("server.core.phases")
local Snapshot = require("server.core.snapshot")
local Spawn = require("server.core.spawn")
local Movement = require("server.core.movement")
local Absorption = require("server.core.absorption")
local Collision = require("server.core.collision")
local Skills = require("server.core.skills")
local DropPool = require("server.core.drop_pool")
local MudSwamp = require("server.core.mud_swamp")
local DisguiseMine = require("server.core.disguise_mine")
local AreaSkills = require("server.core.area_skills")
local Npc = require("server.core.npc")
local AutoTurret = require("server.core.auto_turret")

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

local function step_collision_kill(state, _commands, events, _tick)
  Collision.step(state, events)
end

local function step_death_drop(state, _commands, events, _tick)
  Collision.settle_deaths(state, events)
end

local function step_refresh(state, _commands, _events, _tick)
  state.natural_spawn:step(state)
end

local function step_npc(state, _commands, events, _tick)
  Npc.step(state, events)
end

local function step_timers(_state, _commands, _events, _tick) end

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
  -- 在 tick 边界先推进保护、Buff、掉落、放置物、飞行物与特效计时，保证本 tick 新获得的状态拥有完整时长。
  Skills.advance_buffs(state)
  Spawn.advance_protection(state)
  DropPool.advance_timers(state)
  MudSwamp.advance(state, events)
  AutoTurret.advance(state, events)
  DisguiseMine.advance(state, events)
  AreaSkills.advance(state, events)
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
