-- 权威模拟编排：固定步长推进，每个 tick 严格按十阶段顺序执行。
local State = require("server.arena.state")
local Accounts = require("server.arena.accounts")
local Commands = require("server.arena.commands")
local Events = require("server.arena.events")
local Snapshot = require("server.arena.snapshot")
local Session = require("server.arena.session")
local Shop = require("server.arena.shop")
local Revive = require("server.arena.revive")
local Tick = require("server.arena.tick")

---@class SnakeSimulation
---@field _state SimulationState
---@field _commands SnakeCommands
---@field _events SnakeEventQueue
local Simulation = {}
Simulation.__index = Simulation

-- 账号上下文（永久等级、余额、累计复活次数）由 set_account_context 注入，跨退出重进保留。
---@param options { seed: integer?, rng: SnakeRng?, npc_enabled: boolean? }?
---@return SnakeSimulation
function Simulation.new(options)
  options = options or {}
  return setmetatable({
    _state = State.new({
      seed = options.seed,
      rng = options.rng,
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
  return Tick.step(self._state, self._commands, self._events)
end

-- 返回递归只读副本；传入 local_account_id 时附带该账号的 local_player 投影。
---@param local_account_id string?
---@return table
function Simulation:snapshot(local_account_id)
  return Snapshot.create(self._state, local_account_id)
end

-- 热路径广播快照：复用编码器缓冲逐行写出，不创建整棵只读快照树。
---@param seq integer
---@param local_account_id string?
---@param encoder table
---@return string
function Simulation:write_snapshot_wire(seq, local_account_id, encoder)
  return Snapshot.write_wire(self._state, seq, local_account_id, encoder)
end

-- 退出房间：立即清理蛇体与等待态，重进时视为新会话且会话复活次数归零。
---@param account_id string
---@return boolean
function Simulation:leave(account_id)
  local removed = Session.leave(self._state, account_id)
  self._commands:forget(account_id)
  return removed
end

-- 注入账号级只读上下文：余额、累计复活次数与永久等级；已入房会话的快照立即反映注入值。
---@param account_id string
---@param context { gold_beans: integer?, paradise_coins: integer?, lifetime_revive_count: integer?, permanent_levels: table? }
---@return boolean, string?
function Simulation:set_account_context(account_id, context)
  local ok, err = Accounts.set_context(self._state, account_id, context)
  if ok and context ~= nil and context.permanent_levels ~= nil then
    Revive.refresh_waiting(self._state, account_id)
  end
  return ok, err
end

-- 只读预检：供宿主层在平台支付与持久化前确认可购买性，不产生任何状态变化。
---@param account_id string
---@param product string
---@return table
function Simulation:validate_purchase(account_id, product)
  return Shop.quote(self._state, account_id, product)
end

-- 服务端确认后应用：平台支付与持久化顺序由宿主层编排。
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

function Simulation:validate_revive(account_id)
  local session = self._state.sessions[account_id]
  if session == nil or session.status ~= Revive.STATUS_REVIVE_WAITING or session.revive_waiting == nil then
    return nil
  end
  return session.entity_id
end

function Simulation:set_unavailable_products(products)
  local unavailable = {}
  for product, value in pairs(products) do
    if value == true then
      unavailable[product] = true
    end
  end
  self._state.unavailable_products = unavailable
end

function Simulation:apply_paid_revive(account_id, mode, request_id)
  return Commands.apply_revive(self._state, self._events, account_id, mode, request_id, self._state.tick)
end

-- 取走自上次调用以来的事件副本；队列按需扩容不丢单拍事件，网络分包上限由宿主 Runtime 处理。
---@return table[]
function Simulation:drain_events()
  return Events.drain(self._events)
end

return Simulation
