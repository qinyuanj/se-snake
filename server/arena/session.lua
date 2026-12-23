-- 会话选色、永久强化与出生流程：进房先进入安全等待态，合法选色后才生成玩家蛇体。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Spawn = require("server.arena.spawn")
local Revive = require("server.arena.revive")
local Skills = require("server.arena.skills")
local Accounts = require("server.arena.accounts")

local Config = Kernel.Config
local Formulas = Kernel.Formulas
local MIN_COLOR_INDEX = Protocol.LIMITS.MIN_COLOR_INDEX
local MAX_COLOR_INDEX = Config.PALETTE.COLOR_COUNT
local MAX_ACCOUNT_ID_BYTES = Protocol.LIMITS.MAX_ACCOUNT_ID_BYTES
local STATUS_WAITING = "waiting"
local STATUS_ACTIVE = "active"

local Session = {}

local function valid_account_id(account_id)
  return type(account_id) == "string"
    and #account_id > 0
    and #account_id <= MAX_ACCOUNT_ID_BYTES
end

local function normalize_color_index(color_index)
  if type(color_index) ~= "number" then
    return nil
  end
  local normalized = math.tointeger(color_index)
  if normalized == nil or normalized < MIN_COLOR_INDEX or normalized > MAX_COLOR_INDEX then
    return nil
  end
  return normalized
end

---@param state SimulationState
---@param account_id string
---@return table?
function Session.enter(state, account_id)
  if not valid_account_id(account_id) then
    return nil
  end
  local existing = state.sessions[account_id]
  if existing ~= nil then
    return existing
  end
  Accounts.ensure(state, account_id)
  local waiting_buf = {
    entity_id = 0,
    total_ticks = 0,
    ready_tick = 0,
    death_tick = 0,
    death_x_m = 0,
    death_y_m = 0,
    preserved = {
      score = 0,
      permanent_body_levels = 0,
      speed_pickup_count = 0,
      size_pickup_count = 0,
      magnet_pickup_count = 0,
      held_skill = false,
    },
  }
  local session = {
    status = STATUS_WAITING,
    color_index = nil,
    entity_id = nil,
    session_revive_count = 0,
    revive_waiting = nil,
    revive_waiting_buf = waiting_buf,
  }
  state.sessions[account_id] = session
  state.session_order[#state.session_order + 1] = account_id
  return session
end

---@param state SimulationState
---@param account_id string
---@param color_index any
---@return table?
function Session.select_color(state, account_id, color_index)
  local session = state.sessions[account_id]
  if session == nil or session.status ~= STATUS_WAITING then
    return nil
  end
  local normalized = normalize_color_index(color_index)
  if normalized == nil then
    return nil
  end
  if state:find_snake_by_account(account_id) ~= nil then
    return nil
  end
  local snake = Spawn.spawn_player(state, account_id, normalized)
  if snake == nil then
    return nil
  end
  session.color_index = normalized
  session.entity_id = snake.entity_id
  session.status = STATUS_ACTIVE
  return snake
end

---@param state SimulationState
---@param account_id string
---@param mode string
---@return table?, table?, string?
function Session.choose_revive(state, account_id, mode)
  if not valid_account_id(account_id) then
    return nil, nil, "账号标识非法"
  end
  if mode ~= Protocol.REVIVE_MODES.FREE
    and mode ~= Protocol.REVIVE_MODES.PARADISE_COIN
    and mode ~= Protocol.REVIVE_MODES.KEEP_REVIVE
  then
    return nil, nil, "不支持的复活方式"
  end
  local session = state.sessions[account_id]
  if session == nil then
    return nil, nil, "玩家不在会话中"
  end
  if session.status ~= Revive.STATUS_REVIVE_WAITING then
    return nil, nil, "当前不在复活等待态"
  end
  if session.color_index == nil then
    return nil, nil, "尚未选择配色"
  end
  local waiting = session.revive_waiting
  if waiting == nil then
    return nil, nil, "当前不在复活等待态"
  end
  if state:find_snake_by_account(account_id) ~= nil then
    return nil, nil, "玩家仍存活"
  end
  local account = Accounts.ensure(state, account_id)
  if mode == Protocol.REVIVE_MODES.FREE then
    if Revive.remaining_ticks(state, session) > 0 then
      return nil, nil, "复活倒计时尚未归零"
    end
  elseif mode == Protocol.REVIVE_MODES.PARADISE_COIN then
    if account.paradise_coins < Config.REVIVE.PARADISE_COIN_REVIVE_PRICE then
      return nil, nil, "乐园币不足"
    end
  elseif account.gold_beans < Config.REVIVE.KEEP_REVIVE_PRICE_GOLD_BEANS then
    return nil, nil, "金豆不足"
  end
  local restore = nil
  if mode == Protocol.REVIVE_MODES.KEEP_REVIVE then
    local preserved = waiting.preserved
    local max_body_levels = Config.PERMANENT_UPGRADES.SNAKE_BODY.MAX_LEVELS
    local old_body_levels = math.min(max_body_levels, math.max(0, preserved.permanent_body_levels or 0))
    local new_body_levels = math.min(max_body_levels, math.max(
      0,
      (account.permanent_levels and account.permanent_levels.SNAKE_BODY) or 0
    ))
    local body_score_delta = math.tointeger(math.max(
      0,
      Formulas.initialScore(new_body_levels) - Formulas.initialScore(old_body_levels)
    )) or 0
    restore = {
      score = math.min(Protocol.LIMITS.MAX_SCORE, preserved.score + body_score_delta),
      speed_pickup_count = preserved.speed_pickup_count,
      size_pickup_count = preserved.size_pickup_count,
      magnet_pickup_count = preserved.magnet_pickup_count,
      held_skill = preserved.held_skill,
    }
  end
  local snake = Spawn.spawn_player(state, account_id, session.color_index, restore)
  if snake == nil then
    return nil, nil, "出生点分配失败"
  end
  if mode == Protocol.REVIVE_MODES.PARADISE_COIN then
    account.paradise_coins = assert(math.tointeger(
      account.paradise_coins - Config.REVIVE.PARADISE_COIN_REVIVE_PRICE
    ))
  elseif mode == Protocol.REVIVE_MODES.KEEP_REVIVE then
    account.gold_beans = assert(math.tointeger(
      account.gold_beans - Config.REVIVE.KEEP_REVIVE_PRICE_GOLD_BEANS
    ))
  end
  session.session_revive_count = session.session_revive_count + 1
  account.lifetime_revive_count = account.lifetime_revive_count + 1
  session.status = STATUS_ACTIVE
  session.entity_id = snake.entity_id
  session.revive_waiting = nil
  return snake, session
end

---@param state SimulationState
---@param account_id string
---@return boolean
function Session.leave(state, account_id)
  if not valid_account_id(account_id) then
    return false
  end
  local session = state.sessions[account_id]
  if session == nil then
    return false
  end
  local entity_id = session.entity_id
  for i = 1, state.snake_capacity do
    local snake = state.snakes[i]
    if snake ~= nil and snake.in_use and snake.account_id == account_id then
      entity_id = snake.entity_id
      state:release_snake_at(i)
    end
  end
  Skills.clear_placed_on_leave(state, entity_id, account_id)
  state.sessions[account_id] = nil
  local order = state.session_order
  for i = 1, #order do
    if order[i] == account_id then
      table.remove(order, i)
      break
    end
  end
  return true
end

return Session
