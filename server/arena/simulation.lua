-- 权威模拟编排与固定十阶段 30 Hz 单拍调度，所有计时统一收敛在第⑨阶段。
local State = require("server.arena.state")
local Pickups = require("server.arena.pickups")
local Collision = require("server.arena.collision")
local CombatSkills = require("server.arena.combat_skills")
local Movement = require("server.arena.movement")
local PlacedSkills = require("server.arena.placed_skills")
local Skills = require("server.arena.skills")
local Commands = require("server.arena.commands")
local Npc = require("server.arena.npc")
local Snapshot = require("server.arena.snapshot")

local Events, Accounts, Revive = State.Events, State.Accounts, State.Revive

---@class SnakeSimulation
---@field _state SimulationState
---@field _commands SnakeCommands
---@field _events SnakeEventQueue
local Simulation = {}
Simulation.__index = Simulation

-- 账号上下文（永久等级、余额、累计复活次数）由 set_account_context 注入，跨退出重进保留。
function Simulation.new(options)
  options = options or {}
  return setmetatable({
    _state = State.new({ seed = options.seed, rng = options.rng, npc_enabled = options.npc_enabled }),
    _commands = Commands.new(),
    _events = Events.new_queue(),
  }, Simulation)
end

-- target_tick 省略时调度到下一 tick；指令按绝对 tick 与提交顺序结算。
function Simulation:submit(account_id, message, target_tick)
  local next_tick = self._state.tick + 1
  if target_tick == nil then target_tick = next_tick end
  return self._commands:submit(account_id, message, target_tick, next_tick)
end

-- 仅宿主 GM 自定义事件入口可调用：走特权闸门提交调试指令，不影响普通玩家序列。
function Simulation:submit_gm(account_id, message, target_tick)
  local next_tick = self._state.tick + 1
  if target_tick == nil then target_tick = next_tick end
  return self._commands:submit_gm(account_id, message, target_tick, next_tick)
end

function Simulation:drain_command_results()
  return self._commands:drain_results()
end

-- 固定步长推进一拍，严格按十阶段经模块表字段调度（允许单测拦截各阶段顺序）。
function Simulation:step()
  local state, commands, events = self._state, self._commands, self._events
  state.tick = state.tick + 1
  local tick = state.tick
  commands:apply_due(state, events, tick)
  PlacedSkills.update_slowed(state)
  Movement.step(state)
  Skills.step_absorption(state, events)
  PlacedSkills.step_turrets(state, events)
  PlacedSkills.resolve_mines(state, events)
  Collision.step(state)
  Collision.settle_deaths(state, events)
  Pickups.step_natural_spawn(state)
  Npc.step(state, events)
  Skills.advance_buffs(state, tick)
  Commands.advance_protection(state, tick)
  Pickups.advance_timers(state, tick)
  PlacedSkills.advance(state, events, tick)
  CombatSkills.advance(state, events, tick)
  Commands.advance_auto_revives(state, events, tick)
  Snapshot.finalize(state)
  return tick
end

-- 返回递归只读副本；传入 local_account_id 时附带该账号的 local_player 投影。
function Simulation:snapshot(local_account_id)
  return Snapshot.create(self._state, local_account_id)
end

-- 热路径广播快照：复用编码器缓冲逐行写出，不创建整棵只读快照树。
function Simulation:write_snapshot_wire(seq, local_account_id, encoder)
  return Snapshot.write_wire(self._state, seq, local_account_id, encoder)
end

-- 退出房间：立即清理蛇体与等待态，重进时视为新会话且会话复活次数归零。
function Simulation:leave(account_id)
  local removed = Commands.leave(self._state, account_id)
  self._commands:forget(account_id)
  return removed
end

-- 注入账号级只读上下文：余额、累计复活次数与永久等级；已入房会话的快照立即反映注入值。
function Simulation:set_account_context(account_id, context)
  local ok, err = Accounts.set_context(self._state, account_id, context)
  if ok and context ~= nil and context.permanent_levels ~= nil then
    Revive.refresh_waiting(self._state, account_id)
  end
  return ok, err
end

-- 只读预检：供宿主层在平台支付与持久化前确认可购买性，不产生任何状态变化。
function Simulation:validate_purchase(account_id, product)
  return Commands.quote_purchase(self._state, account_id, product)
end

-- 服务端确认后应用：平台支付与持久化顺序由宿主层编排。
function Simulation:apply_purchase(account_id, product, request_id)
  local result = Commands.apply_purchase(self._state, account_id, product)
  if request_id ~= nil then
    result.request_id = request_id
    Commands.push_purchase_result(self._events, self._state.tick, account_id, request_id, result)
  end
  return result
end

function Simulation:validate_revive(account_id)
  local session = self._state.sessions[account_id]
  return Revive.is_waiting(session) and session.entity_id or nil
end

function Simulation:set_unavailable_products(products)
  local unavailable = {}
  for product, value in pairs(products) do
    if value == true then unavailable[product] = true end
  end
  self._state.unavailable_products = unavailable
end

function Simulation:apply_paid_revive(account_id, mode, request_id)
  return Commands.apply_revive(self._state, self._events, account_id, mode, request_id, self._state.tick)
end

-- 取走自上次调用以来的事件副本；队列按需扩容不丢单拍事件，网络分包上限由宿主 Runtime 处理。
function Simulation:drain_events()
  return Events.drain(self._events)
end

return Simulation
