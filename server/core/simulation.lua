-- 权威模拟编排：固定步长推进，每个 tick 严格按十阶段顺序执行。
local State = require("server.core.state")
local Accounts = require("server.core.accounts")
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
local DropPool = require("server.core.drop_pool")
local MudSwamp = require("server.core.mud_swamp")
local DisguiseMine = require("server.core.disguise_mine")
local AreaSkills = require("server.core.area_skills")
local Npc = require("server.core.npc")
local AutoTurret = require("server.core.auto_turret")
local Shop = require("server.core.shop")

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
local function step_entity_settlement(sim, _tick)
  AutoTurret.step(sim._state, sim._events)
  DisguiseMine.resolve_triggers(sim._state, sim._events)
end
local function step_collision_kill(sim, _tick)
  Collision.step(sim._state, sim._events)
end
local function step_death_drop(sim, _tick)
  Collision.settle_deaths(sim._state, sim._events)
end
local function step_refresh(sim, _tick)
  sim._state.natural_spawn:step(sim._state)
end
local function step_npc(sim, _tick)
  Npc.step(sim._state, sim._events)
end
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

-- 账号上下文（永久等级、余额、累计复活次数）跨退出重进保留；永久等级支持 options.permanent_upgrades 与 set_account_context 注入。
---@param options { seed: integer?, rng: SnakeRng?, permanent_upgrades: table<string, table>?, npc_enabled: boolean? }?
---@return SnakeSimulation
function Simulation.new(options)
  options = options or {}
  return setmetatable({
    _state = State.new({
      seed = options.seed,
      rng = options.rng,
      permanent_upgrades = options.permanent_upgrades,
      npc_enabled = options.npc_enabled,
    }),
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

-- 仅宿主 GM 自定义事件入口可调用：走特权闸门提交调试指令，不影响普通玩家序列。
---@param account_id string
---@param message table
---@param target_tick integer?
---@return boolean, string?
function Simulation:submit_gm(account_id, message, target_tick)
  local next_tick = self._state.tick + 1
  if target_tick == nil then
    target_tick = next_tick
  end
  return self._commands:submit_gm(account_id, message, target_tick, next_tick)
end

---@return table[]
function Simulation:drain_command_results()
  return self._commands:drain_results()
end

-- 固定步长推进一拍，宿主按 Config.TICK_RATE 驱动调用。
---@return integer
function Simulation:step()
  local state = self._state
  state.tick = state.tick + 1
  local tick = state.tick
  -- 在 tick 边界先推进保护、Buff、掉落、放置物、飞行物与特效计时，保证本 tick 新获得的状态拥有完整时长。
  Skills.advance_buffs(state)
  Spawn.advance_protection(state)
  DropPool.advance_timers(state)
  MudSwamp.advance(state, self._events)
  AutoTurret.advance(state, self._events)
  DisguiseMine.advance(state, self._events)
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

-- 返回递归只读副本；传入 local_account_id 时附带该账号的 local_player 投影。
---@param local_account_id string?
---@return table
function Simulation:snapshot(local_account_id)
  return Snapshot.create(self._state, local_account_id)
end

-- 退出房间：立即清理蛇体与等待态，重进时视为新会话且会话复活次数归零。
---@param account_id string
---@return boolean
function Simulation:leave(account_id)
  local removed = Session.leave(self._state, account_id)
  self._commands:forget(account_id)
  return removed
end

---@param account_id string
---@param levels table
---@return boolean, string?
function Simulation:set_permanent_levels(account_id, levels)
  return Accounts.set_permanent_levels(self._state, account_id, levels)
end

-- 注入账号级只读上下文：余额、累计复活次数与永久等级；已入房会话的快照立即反映注入值。
---@param account_id string
---@param context { gold_beans: integer?, paradise_coins: integer?, lifetime_revive_count: integer?, permanent_levels: table? }
---@return boolean, string?
function Simulation:set_account_context(account_id, context)
  return Accounts.set_context(self._state, account_id, context)
end

-- 只读预检：供宿主层在平台支付与持久化前确认可购买性，不产生任何状态变化。
---@param account_id string
---@param product string
---@return table
function Simulation:validate_purchase(account_id, product)
  return Shop.quote(self._state, account_id, product)
end

-- 服务端确认后应用：在核心内存完成扣费与发货；平台支付与持久化顺序由宿主层（#24）编排。
---@param account_id string
---@param product string
---@param request_id string?
---@return table
function Simulation:apply_purchase(account_id, product, request_id)
  local result = Shop.purchase(self._state, account_id, product)
  if request_id ~= nil then
    result.request_id = request_id
    Shop.push_result(self._events, self._state.tick, account_id, request_id, result)
  end
  return result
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
