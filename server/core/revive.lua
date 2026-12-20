-- 复活等待状态：阵亡后保留死亡坐标，并以整数 tick 计算免费复活倒计时。
local Kernel = require("common.kernel.api")
local Protocol = require("common.protocol.api").Protocol

local Formulas = Kernel.Formulas

local Revive = {}

Revive.STATUS_REVIVE_WAITING = "revive_waiting"

---@param state SimulationState
---@param snake table
---@return boolean
function Revive.begin_waiting(state, snake)
  if snake == nil
    or snake.kind ~= Protocol.ENTITY_KINDS.PLAYER
    or snake.account_id == nil
  then
    return false
  end
  local session = state.sessions[snake.account_id]
  if session == nil then
    return false
  end
  local permanent_levels = session.permanent_levels
  local time_card_count = 0
  if permanent_levels ~= nil then
    time_card_count = permanent_levels.REVIVE_TIME_CARD or 0
  end
  local total_ticks = assert(math.tointeger(Formulas.reviveWaitTicks(
    session.session_revive_count or 0,
    time_card_count
  )))
  session.status = Revive.STATUS_REVIVE_WAITING
  session.entity_id = snake.entity_id
  session.revive_waiting = {
    entity_id = snake.entity_id,
    total_ticks = total_ticks,
    ready_tick = state.tick + total_ticks,
    death_x_m = snake.x_m,
    death_y_m = snake.y_m,
  }
  return true
end

---@param state SimulationState
---@param session table
---@return integer
function Revive.remaining_ticks(state, session)
  local waiting = session.revive_waiting
  if waiting == nil then
    return 0
  end
  local remaining = waiting.ready_tick - state.tick
  if remaining <= 0 then
    return 0
  end
  return assert(math.tointeger(remaining))
end

---@param state SimulationState
---@return table[]
function Revive.collect_waiting(state)
  local result = {}
  local count = 0
  local order = state.session_order
  for i = 1, #order do
    local session = state.sessions[order[i]]
    local waiting = session ~= nil and session.revive_waiting or nil
    if waiting ~= nil then
      count = count + 1
      result[count] = {
        entity_id = waiting.entity_id,
        account_id = order[i],
        remaining_ticks = Revive.remaining_ticks(state, session),
        total_ticks = waiting.total_ticks,
        session_revive_count = session.session_revive_count,
        death_x_m = waiting.death_x_m,
        death_y_m = waiting.death_y_m,
      }
    end
  end
  return result
end

---@param state SimulationState
---@param account_id string
---@param session table?
---@return table?
function Revive.build_local_player(state, account_id, session)
  if session == nil or session.entity_id == nil then
    return nil
  end
  local permanent_levels = session.permanent_levels
  local player = {
    entity_id = session.entity_id,
    account_id = account_id,
    gold_beans = session.gold_beans or 0,
    paradise_coins = session.paradise_coins or 0,
    lifetime_revive_count = session.lifetime_revive_count or 0,
    session_revive_count = session.session_revive_count or 0,
    upgrades = {
      SNAKE_BODY = permanent_levels.SNAKE_BODY,
      SPEED = permanent_levels.SPEED,
      SIZE = permanent_levels.SIZE,
      MAGNET = permanent_levels.MAGNET,
      REVIVE_TIME_CARD = permanent_levels.REVIVE_TIME_CARD,
    },
  }
  local waiting = session.revive_waiting
  if waiting ~= nil then
    player.revive = {
      remaining_ticks = Revive.remaining_ticks(state, session),
      total_ticks = waiting.total_ticks,
      available_modes = { Protocol.REVIVE_MODES.FREE },
    }
  end
  return player
end

return Revive
