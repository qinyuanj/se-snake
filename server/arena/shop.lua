-- 复活商城购买：只处理核心内存校验、扣费与发货；平台支付和持久化由宿主层接入。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Events = require("server.arena.events")
local Revive = require("server.arena.revive")
local Accounts = require("server.arena.accounts")

local Config = Kernel.Config
local Formulas = Kernel.Formulas
local GOLD_BEANS = Protocol.CURRENCIES.GOLD_BEANS
local REJECTION_REASONS = Protocol.REJECTION_REASONS
local TIME_CARD_PRODUCT = Protocol.UPGRADES.REVIVE_TIME_CARD
---@type integer
local TIME_CARD_REDUCTION_TICKS = assert(math.tointeger(
  Config.PERMANENT_UPGRADES.REVIVE_TIME_CARD.WAIT_REDUCTION_S_PER_LEVEL * Config.TICK_RATE
))

local Shop = {}

local function resolve_session(state, account_id)
  local session = state.sessions[account_id]
  local is_waiting = session ~= nil
    and session.status == Revive.STATUS_REVIVE_WAITING
    and session.revive_waiting ~= nil
    and state:find_snake_by_account(account_id) == nil
  if not is_waiting then
    return session, nil
  end
  return session, session.revive_waiting
end

local function current_level(account, product, max_level)
  if account == nil or account.permanent_levels == nil then
    return 0
  end
  local raw = account.permanent_levels[product]
  local integer = math.tointeger(raw)
  if integer == nil or integer < 0 then
    return 0
  end
  if integer > max_level then
    return max_level
  end
  return integer
end

-- 只读预检：供核心命令与宿主层在外部扣费/持久化前确认可购买性。
---@param state SimulationState
---@param account_id string
---@param product any
---@return table
function Shop.quote(state, account_id, product)
  local account = state.account_contexts[account_id]
  local balance = account ~= nil and account.gold_beans or 0
  local max_level, price_gold_beans = Accounts.product_spec(product)
  if max_level == nil or price_gold_beans == nil then
    return {
      ok = false,
      reason = REJECTION_REASONS.NOT_FOUND,
      product = product,
      account_id = account_id,
      level = 0,
      max_level = 0,
      at_max_level = false,
      price_gold_beans = 0,
      cost = 0,
      currency = GOLD_BEANS,
      balance = balance,
    }
  end
  local level = current_level(account, product, max_level)
  local session, waiting = resolve_session(state, account_id)
  local result = {
    ok = false,
    product = product,
    account_id = account_id,
    entity_id = session ~= nil and session.entity_id or nil,
    level = level,
    max_level = max_level,
    at_max_level = level >= max_level,
    price_gold_beans = price_gold_beans,
    cost = 0,
    currency = GOLD_BEANS,
    balance = balance,
  }
  if waiting ~= nil then
    result.revive_remaining_ticks = Revive.remaining_ticks(state, session)
  end
  if waiting == nil then
    result.reason = REJECTION_REASONS.INVALID_STATE
    return result
  end
  if level >= max_level then
    result.reason = REJECTION_REASONS.MAX_LEVEL
    return result
  end
  if balance < price_gold_beans then
    result.reason = REJECTION_REASONS.INSUFFICIENT_FUNDS
    return result
  end
  result.ok = true
  result.cost = price_gold_beans
  return result
end

-- 在核心内存中执行扣费与发货；失败时返回拒绝结果且不修改任何状态。
---@param state SimulationState
---@param account_id string
---@param product any
---@return table
function Shop.purchase(state, account_id, product)
  local result = Shop.quote(state, account_id, product)
  if not result.ok then
    return result
  end
  local next_level = result.level + 1
  local next_total_ticks = 0
  local next_revive_remaining = 0
  local waiting = nil
  if product == TIME_CARD_PRODUCT then
    local session = state.sessions[account_id]
    if session == nil or session.revive_waiting == nil then
      result.ok = false
      result.reason = REJECTION_REASONS.INVALID_STATE
      result.cost = 0
      return result
    end
    local remaining_before = result.revive_remaining_ticks
    if remaining_before == nil then
      result.ok = false
      result.reason = REJECTION_REASONS.INVALID_STATE
      result.cost = 0
      return result
    end
    waiting = session.revive_waiting
    next_total_ticks = assert(math.tointeger(Formulas.reviveWaitTicks(
      session.session_revive_count or 0,
      next_level
    )))
    next_revive_remaining = assert(math.tointeger(remaining_before - TIME_CARD_REDUCTION_TICKS))
    if next_revive_remaining < 0 then
      next_revive_remaining = 0
    end
  end
  local account = state.account_contexts[account_id]
  account.gold_beans = result.balance - result.cost
  account.permanent_levels[product] = next_level
  result.balance = account.gold_beans
  result.level = next_level
  result.at_max_level = next_level >= result.max_level
  if waiting ~= nil then
    waiting.total_ticks = next_total_ticks
    waiting.ready_tick = state.tick + next_revive_remaining
    result.revive_remaining_ticks = next_revive_remaining
  end
  return result
end

---@param events SnakeEventQueue
---@param tick integer
---@param account_id string
---@param request_id string
---@param result table
---@return table?
function Shop.push_result(events, tick, account_id, request_id, result)
  if events == nil or result == nil then
    return nil
  end
  if result.entity_id == nil or result.entity_id < Protocol.LIMITS.MIN_ENTITY_ID then
    return nil
  end
  if Accounts.product_spec(result.product) == nil then
    return nil
  end
  local event = Events.push(events, Protocol.EVENT_TYPES.PURCHASE_RESULT, tick)
  if event == nil then
    return nil
  end
  event.entity_id = result.entity_id
  event.account_id = account_id
  event.request_id = request_id
  event.product = result.product
  event.ok = result.ok
  if not result.ok then
    event.reason = result.reason
  end
  event.level = result.level
  event.max_level = result.max_level
  return event
end

return Shop
