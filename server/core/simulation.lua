-- 权威模拟编排：固定步长推进，每个 tick 严格按十阶段顺序执行。
local State = require("server.core.state")
local Commands = require("server.core.commands")
local Events = require("server.core.events")
local Snapshot = require("server.core.snapshot")
local Phases = require("server.core.phases")
local Spawn = require("server.core.spawn")
local Session = require("server.core.session")
local Movement = require("server.core.movement")
local Absorption = require("server.core.absorption")
local Collision = require("server.core.collision")
local Skills = require("server.core.skills")
local AreaSkills = require("server.core.area_skills")

---@class SnakeSimulation
---@field _state SimulationState
---@field _commands SnakeCommands
---@field _events SnakeEventQueue
local Simulation = {}
Simulation.__index = Simulation

local function step_commands(sim, tick)
  sim._commands:apply_due(sim._state, sim._events, tick)
end

local function step_movement(sim, _tick)
  Movement.step(sim._state)
end
local function step_absorption_pickup_growth(sim, _tick)
  Absorption.step(sim._state, sim._events)
end
local function step_entity_settlement(_sim, _tick) end
local function step_collision_kill(sim, _tick)
  Collision.step(sim._state, sim._events)
end
local function step_death_drop(_sim, _tick) end
local function step_refresh(sim, _tick)
  sim._state.natural_spawn:step(sim._state)
end
local function step_npc(_sim, _tick) end
local function step_timers(_sim, _tick) end

local function step_snapshot_events(sim, _tick)
  Snapshot.finalize(sim._state)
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
  if PHASE_HANDLERS[Phases[i]] == nil then
    error("缺少阶段处理器: " .. Phases[i])
  end
end

---@param options { seed: integer?, rng: SnakeRng? }?
---@return SnakeSimulation
function Simulation.new(options)
  options = options or {}
  return setmetatable({
    _state = State.new({ seed = options.seed, rng = options.rng }),
    _commands = Commands.new(),
    _events = Events.new_queue(),
  }, Simulation)
end

-- target_tick 省略时调度到下一 tick；指令按绝对 tick 与提交顺序结算。
---@param account_id string
---@param message table
---@param target_tick integer?
---@return boolean, string?
function Simulation:submit(account_id, message, target_tick)
  local next_tick = self._state.tick + 1
  if target_tick == nil then
    target_tick = next_tick
  end
  return self._commands:submit(account_id, message, target_tick, next_tick)
end

-- 固定步长推进一拍，宿主按 Config.TICK_RATE 驱动调用。
---@return integer
function Simulation:step()
  local state = self._state
  state.tick = state.tick + 1
  local tick = state.tick
  -- 在 tick 边界先推进既有保护、Buff、飞行物与特效计时，保证本 tick 新获得的状态拥有完整时长。
  Skills.advance_buffs(state)
  Spawn.advance_protection(state)
  AreaSkills.advance(state, self._events)
  for i = 1, #Phases do
    local phase_name = Phases[i]
    local handler = PHASE_HANDLERS[phase_name]
    if handler == nil then
      error("缺少阶段处理器: " .. phase_name)
    end
    handler(self, tick)
  end
  return tick
end

-- 返回递归只读副本，不泄露内部实体结构。
---@return table
function Simulation:snapshot()
  return Snapshot.create(self._state)
end

-- 会话内复活入口：沿用已选配色重新安全出生，供后续复活流程在清理蛇体后调用。
---@param account_id string
---@return boolean, string?
function Simulation:revive(account_id)
  local snake, err = Session.revive(self._state, account_id)
  if snake == nil then
    return false, err
  end
  return true
end

---@param account_id string
---@param levels table
---@return boolean, string?
function Simulation:set_permanent_levels(account_id, levels)
  return Session.set_permanent_levels(self._state, account_id, levels)
end

-- 取走自上次调用以来的事件副本；宿主应每个 tick 调用一次，队列容量等于单条事件消息上限。
---@return table[]
function Simulation:drain_events()
  return Events.drain(self._events)
end

---@param entity_id integer
---@return boolean
function Simulation:remove_pickup(entity_id)
  return self._state.pickups:remove(entity_id)
end

return Simulation
