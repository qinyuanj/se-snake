-- 复活等待状态：阵亡后保留死亡坐标，并以整数 tick 计算免费复活倒计时。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Accounts = require("server.arena.accounts")

local Config = Kernel.Config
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
  local account = Accounts.ensure(state, snake.account_id)
  local permanent_levels = account.permanent_levels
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
  local waiting = session.revive_waiting_buf
  if waiting == nil then
    waiting = {
      preserved = {},
    }
    session.revive_waiting_buf = waiting
  end
  waiting.entity_id = snake.entity_id
  waiting.total_ticks = total_ticks
  waiting.ready_tick = state.tick + total_ticks
  waiting.death_tick = state.tick
  waiting.death_x_m = snake.x_m
  waiting.death_y_m = snake.y_m
  local preserved = waiting.preserved
  preserved.score = snake.pre_death_score or snake.score
  preserved.permanent_body_levels = snake.permanent_body_levels or 0
  preserved.speed_pickup_count = snake.speed_pickup_count or 0
  preserved.size_pickup_count = snake.size_pickup_count or 0
  preserved.magnet_pickup_count = snake.magnet_pickup_count or 0
  preserved.held_skill = snake.held_skill
  session.revive_waiting = waiting
  return true
end

---@param state SimulationState
---@param account_id string
---@return integer?
function Revive.refresh_waiting(state, account_id)
  local session = state.sessions[account_id]
  if session == nil
    or session.status ~= Revive.STATUS_REVIVE_WAITING
    or session.revive_waiting == nil
    or state:find_snake_by_account(account_id) ~= nil
  then
    return nil
  end
  local account = Accounts.ensure(state, account_id)
  local permanent_levels = account.permanent_levels
  local card_count = permanent_levels ~= nil and permanent_levels.REVIVE_TIME_CARD or 0
  local next_total = assert(math.tointeger(Formulas.reviveWaitTicks(
    session.session_revive_count or 0,
    card_count
  )))
  local waiting = session.revive_waiting
  waiting.total_ticks = next_total
  waiting.ready_tick = (waiting.death_tick or state.tick) + next_total
  return Revive.remaining_ticks(state, session)
end

---@param state SimulationState
---@param account_id string
---@param target table
---@return integer
function Revive.fill_modes(state, account_id, target)
  local count = 1
  target[1] = Protocol.REVIVE_MODES.FREE
  local account = state.account_contexts[account_id]
  if account == nil then
    return count
  end
  if account.paradise_coins >= Config.REVIVE.PARADISE_COIN_REVIVE_PRICE then
    count = count + 1
    target[count] = Protocol.REVIVE_MODES.PARADISE_COIN
  end
  if account.gold_beans >= Config.REVIVE.KEEP_REVIVE_PRICE_GOLD_BEANS then
    count = count + 1
    target[count] = Protocol.REVIVE_MODES.KEEP_REVIVE
  end
  return count
end

---@param state SimulationState
---@param account_id string
---@return string[]
function Revive.available_modes(state, account_id)
  local modes = {}
  local count = Revive.fill_modes(state, account_id, modes)
  for i = count + 1, #modes do
    modes[i] = nil
  end
  return modes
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
  local account = Accounts.ensure(state, account_id)
  local permanent_levels = account.permanent_levels
  local player = {
    entity_id = session.entity_id,
    account_id = account_id,
    gold_beans = account.gold_beans,
    paradise_coins = account.paradise_coins,
    lifetime_revive_count = account.lifetime_revive_count,
    session_revive_count = session.session_revive_count or 0,
    upgrades = {
      SNAKE_BODY = permanent_levels.SNAKE_BODY,
      SPEED = permanent_levels.SPEED,
      SIZE = permanent_levels.SIZE,
      MAGNET = permanent_levels.MAGNET,
      REVIVE_TIME_CARD = permanent_levels.REVIVE_TIME_CARD,
    },
    shop = Accounts.shop_state(account),
  }
  local waiting = session.revive_waiting
  if waiting ~= nil then
    player.revive = {
      remaining_ticks = Revive.remaining_ticks(state, session),
      total_ticks = waiting.total_ticks,
      available_modes = Revive.available_modes(state, account_id),
    }
  end
  return player
end

return Revive
