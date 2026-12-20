-- 账号上下文：账号级余额、累计复活次数与永久强化的唯一真源，供核心注入与快照回传。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol

local Config = Kernel.Config
local MAX_SCORE = Protocol.LIMITS.MAX_SCORE
local MAX_ACCOUNT_ID_BYTES = Protocol.LIMITS.MAX_ACCOUNT_ID_BYTES

local Accounts = {}

---@class SnakeAccountContext
---@field gold_beans integer
---@field paradise_coins integer
---@field lifetime_revive_count integer
---@field permanent_levels table<string, integer>

local UPGRADE_LIMITS = {
  { key = Protocol.UPGRADES.SNAKE_BODY, max = Config.PERMANENT_UPGRADES.SNAKE_BODY.MAX_LEVELS },
  { key = Protocol.UPGRADES.SPEED, max = Config.PERMANENT_UPGRADES.SPEED.MAX_LEVELS },
  { key = Protocol.UPGRADES.SIZE, max = Config.PERMANENT_UPGRADES.SIZE.MAX_LEVELS },
  { key = Protocol.UPGRADES.MAGNET, max = Config.PERMANENT_UPGRADES.MAGNET.MAX_LEVELS },
  {
    key = Protocol.UPGRADES.REVIVE_TIME_CARD,
    max = Config.PERMANENT_UPGRADES.REVIVE_TIME_CARD.MAX_LEVELS,
  },
}

local UPGRADE_MAX_BY_KEY = {}
for i = 1, #UPGRADE_LIMITS do
  local item = UPGRADE_LIMITS[i]
  UPGRADE_MAX_BY_KEY[item.key] = item.max
end

local CONTEXT_KEYS = {
  gold_beans = true,
  paradise_coins = true,
  lifetime_revive_count = true,
  permanent_levels = true,
}

local function valid_account_id(account_id)
  return type(account_id) == "string"
    and #account_id > 0
    and #account_id <= MAX_ACCOUNT_ID_BYTES
end

---@param source table?
---@return table<string, integer>
local function normalize_permanent_levels(source)
  local levels = {}
  for i = 1, #UPGRADE_LIMITS do
    local item = UPGRADE_LIMITS[i]
    local level = 0
    local raw = source ~= nil and source[item.key] or nil
    if type(raw) == "number" then
      local integer = math.tointeger(raw)
      if integer ~= nil then
        if integer < 0 then
          integer = 0
        elseif integer > item.max then
          integer = item.max
        end
        level = integer
      end
    end
    levels[item.key] = level
  end
  return levels
end

---@param levels any
---@return boolean, string?
local function validate_permanent_levels(levels)
  if type(levels) ~= "table" then
    return false, "永久等级必须是表"
  end
  for key, value in pairs(levels) do
    local max_levels = UPGRADE_MAX_BY_KEY[key]
    if max_levels == nil then
      return false, "未知永久等级字段: " .. tostring(key)
    end
    if type(value) ~= "number"
      or math.tointeger(value) == nil
      or value < 0
      or value > max_levels
    then
      return false, "永久等级非法: " .. tostring(key)
    end
  end
  return true
end

---@param value any
---@return boolean
local function valid_count(value)
  if type(value) ~= "number" then
    return false
  end
  local integer = math.tointeger(value)
  return integer ~= nil and integer >= 0 and integer <= MAX_SCORE
end

---@return SnakeAccountContext
local function new_context()
  return {
    gold_beans = 0,
    paradise_coins = 0,
    lifetime_revive_count = 0,
    permanent_levels = normalize_permanent_levels(nil),
  }
end

---@param source table?
---@return table<string, SnakeAccountContext>
function Accounts.from_permanent_upgrades(source)
  local contexts = {}
  if type(source) ~= "table" then
    return contexts
  end
  for account_id, levels in pairs(source) do
    if valid_account_id(account_id) and type(levels) == "table" then
      local context = new_context()
      context.permanent_levels = normalize_permanent_levels(levels)
      contexts[account_id] = context
    end
  end
  return contexts
end

---@param state SimulationState
---@param account_id string
---@return SnakeAccountContext
function Accounts.ensure(state, account_id)
  local existing = state.account_contexts[account_id]
  if existing ~= nil then
    return existing
  end
  local created = new_context()
  state.account_contexts[account_id] = created
  return created
end

---@param account SnakeAccountContext
---@param levels table<string, integer>
local function merge_permanent_levels(account, levels)
  local merged = normalize_permanent_levels(account.permanent_levels)
  for key, value in pairs(levels) do
    merged[key] = math.tointeger(value)
  end
  account.permanent_levels = merged
end

---@param state SimulationState
---@param account_id string
---@param levels table
---@return boolean, string?
function Accounts.set_permanent_levels(state, account_id, levels)
  if not valid_account_id(account_id) then
    return false, "账号标识非法"
  end
  local ok, err = validate_permanent_levels(levels)
  if not ok then
    return false, err
  end
  local account = Accounts.ensure(state, account_id)
  merge_permanent_levels(account, levels)
  return true
end

---@param state SimulationState
---@param account_id string
---@param context table
---@return boolean, string?
function Accounts.set_context(state, account_id, context)
  if not valid_account_id(account_id) then
    return false, "账号标识非法"
  end
  if type(context) ~= "table" then
    return false, "账号上下文必须是表"
  end
  for key in pairs(context) do
    if not CONTEXT_KEYS[key] then
      return false, "未知账号上下文字段: " .. tostring(key)
    end
  end
  local updates = {}
  local count_keys = { "gold_beans", "paradise_coins", "lifetime_revive_count" }
  for i = 1, #count_keys do
    local key = count_keys[i]
    local value = context[key]
    if value ~= nil then
      if not valid_count(value) then
        return false, "账号数值非法: " .. key
      end
      updates[key] = math.tointeger(value)
    end
  end
  local permanent_levels = context.permanent_levels
  if permanent_levels ~= nil then
    local ok, err = validate_permanent_levels(permanent_levels)
    if not ok then
      return false, err
    end
    updates.permanent_levels = permanent_levels
  end
  local account = Accounts.ensure(state, account_id)
  for i = 1, #count_keys do
    local key = count_keys[i]
    if updates[key] ~= nil then
      account[key] = updates[key]
    end
  end
  if updates.permanent_levels ~= nil then
    merge_permanent_levels(account, updates.permanent_levels)
  end
  return true
end

---@param product any
---@return integer?, integer?
function Accounts.product_spec(product)
  local upgrades = Config.PERMANENT_UPGRADES
  if product == Protocol.UPGRADES.SNAKE_BODY then
    return upgrades.SNAKE_BODY.MAX_LEVELS, upgrades.SNAKE_BODY.PRICE_GOLD_BEANS
  elseif product == Protocol.UPGRADES.SPEED then
    return upgrades.SPEED.MAX_LEVELS, upgrades.SPEED.PRICE_GOLD_BEANS
  elseif product == Protocol.UPGRADES.SIZE then
    return upgrades.SIZE.MAX_LEVELS, upgrades.SIZE.PRICE_GOLD_BEANS
  elseif product == Protocol.UPGRADES.MAGNET then
    return upgrades.MAGNET.MAX_LEVELS, upgrades.MAGNET.PRICE_GOLD_BEANS
  elseif product == Protocol.UPGRADES.REVIVE_TIME_CARD then
    return upgrades.REVIVE_TIME_CARD.MAX_LEVELS, upgrades.REVIVE_TIME_CARD.PRICE_GOLD_BEANS
  end
  return nil, nil
end

-- 复活商城只读目录状态：从配置真源投影售价、当前等级、限购与已满级标记。
---@param account SnakeAccountContext
---@return table<string, table>
function Accounts.shop_state(account)
  local function item_state(level, max_level, price_gold_beans)
    return {
      level = level,
      max_level = max_level,
      price_gold_beans = price_gold_beans,
      at_max_level = level >= max_level,
    }
  end
  local levels = account.permanent_levels
  local upgrades = Config.PERMANENT_UPGRADES
  local states = {}
  states.SNAKE_BODY = item_state(
    levels.SNAKE_BODY or 0,
    upgrades.SNAKE_BODY.MAX_LEVELS,
    upgrades.SNAKE_BODY.PRICE_GOLD_BEANS
  )
  states.SPEED = item_state(
    levels.SPEED or 0,
    upgrades.SPEED.MAX_LEVELS,
    upgrades.SPEED.PRICE_GOLD_BEANS
  )
  states.SIZE = item_state(
    levels.SIZE or 0,
    upgrades.SIZE.MAX_LEVELS,
    upgrades.SIZE.PRICE_GOLD_BEANS
  )
  states.MAGNET = item_state(
    levels.MAGNET or 0,
    upgrades.MAGNET.MAX_LEVELS,
    upgrades.MAGNET.PRICE_GOLD_BEANS
  )
  states.REVIVE_TIME_CARD = item_state(
    levels.REVIVE_TIME_CARD or 0,
    upgrades.REVIVE_TIME_CARD.MAX_LEVELS,
    upgrades.REVIVE_TIME_CARD.PRICE_GOLD_BEANS
  )
  return states
end

return Accounts
