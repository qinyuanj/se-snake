-- 指令队列、出生装配、会话流程、复活商店与开发期 GM 权威操作。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local State = require("server.arena.state")
local Collision = require("server.arena.collision")
local Movement = require("server.arena.movement")
local Skills = require("server.arena.skills")

local Config, Formulas = Kernel.Config, Kernel.Formulas
local Events, Attributes, Accounts, Revive, clamp =
  State.Events, State.Attributes, State.Accounts, State.Revive, State.clamp

local TICK_RATE = Config.TICK_RATE
local SPAWN_PROTECTION_TICKS = Config.SPAWN.PROTECTION_S * TICK_RATE
local MIN_COLOR_INDEX = assert(math.tointeger(Protocol.LIMITS.MIN_COLOR_INDEX))
local MAX_COLOR_INDEX = assert(math.tointeger(Config.PALETTE.COLOR_COUNT))
local SAFE_MIN_X_M = -Config.ARENA.WIDTH_M / 2 + Config.SPAWN.BOUNDARY_MARGIN_M
local SAFE_MAX_X_M = Config.ARENA.WIDTH_M / 2 - Config.SPAWN.BOUNDARY_MARGIN_M
local SAFE_MIN_Y_M = -Config.ARENA.HEIGHT_M / 2 + Config.SPAWN.BOUNDARY_MARGIN_M
local SAFE_MAX_Y_M = Config.ARENA.HEIGHT_M / 2 - Config.SPAWN.BOUNDARY_MARGIN_M
local SNAKE_CLEARANCE_SQ = Config.SPAWN.SNAKE_CLEARANCE_M * Config.SPAWN.SNAKE_CLEARANCE_M
local MAX_BODY_LEVELS = Config.PERMANENT_UPGRADES.SNAKE_BODY.MAX_LEVELS
local REJECTION_REASONS = Protocol.REJECTION_REASONS

---@class SnakeCommands
---@field _pending table[]
---@field _count integer
---@field _gate table
---@field _gm_gate table
---@field _results table[]
local Commands = {}
Commands.__index = Commands

-- 区块一：出生装配与出生保护计时（复用模块级扁平阻挡缓冲，避免每次出生建数百临时表）。
---@type number[]
local blocker_x = {}
---@type number[]
local blocker_y = {}

local function collect_blockers(state, ignore_snake)
  local count, snakes = 0, state.snakes
  for i = 1, state.snake_capacity do
    local snake = snakes[i]
    if snake ~= nil and snake.in_use and snake ~= ignore_snake then
      count = count + 1
      blocker_x[count], blocker_y[count] = snake.x_m, snake.y_m
      local seg_x, seg_y = snake.segment_x_m, snake.segment_y_m
      if seg_x ~= nil and seg_y ~= nil then
        for s = 1, snake.segment_count do
          count = count + 1
          blocker_x[count], blocker_y[count] = seg_x[s], seg_y[s]
        end
      end
    end
  end
  return count
end

local function footprint_distance_sq(count, x1, y1, x2, y2)
  local nearest_sq = math.huge
  for i = 1, count do
    local bx, by = blocker_x[i] or 0, blocker_y[i] or 0
    local dx1, dy1 = x1 - bx, y1 - by
    local d1 = dx1 * dx1 + dy1 * dy1
    if d1 < nearest_sq then nearest_sq = d1 end
    local dx2, dy2 = x2 - bx, y2 - by
    local d2 = dx2 * dx2 + dy2 * dy2
    if d2 < nearest_sq then nearest_sq = d2 end
  end
  return nearest_sq
end

local function choose_safe_point(rng, count, off_x, off_y)
  local best_x, best_y, best_sq = SAFE_MIN_X_M, SAFE_MIN_Y_M, -1.0
  for _ = 1, 64 do
    local x_m, y_m = rng:range_float(SAFE_MIN_X_M, SAFE_MAX_X_M), rng:range_float(SAFE_MIN_Y_M, SAFE_MAX_Y_M)
    local d2 = footprint_distance_sq(count, x_m, y_m, x_m + off_x, y_m + off_y)
    if d2 >= SNAKE_CLEARANCE_SQ then return x_m, y_m end
    if d2 > best_sq then best_sq, best_x, best_y = d2, x_m, y_m end
  end
  -- 极端拥挤时在安全区固定网格内取到最近蛇体最远的点，保证有限步返回。
  local span_x, span_y = SAFE_MAX_X_M - SAFE_MIN_X_M, SAFE_MAX_Y_M - SAFE_MIN_Y_M
  for gx = 0, 8 do
    local x_m = SAFE_MIN_X_M + span_x * gx / 8
    for gy = 0, 8 do
      local y_m = SAFE_MIN_Y_M + span_y * gy / 8
      local d2 = footprint_distance_sq(count, x_m, y_m, x_m + off_x, y_m + off_y)
      if d2 > best_sq then best_sq, best_x, best_y = d2, x_m, y_m end
    end
  end
  return best_x, best_y
end

-- 清理全部局内临时技能 Buff，不触碰永久等级与出生保护。
local function clear_temp_buffs(snake)
  snake.speed_boots_ticks, snake.speed_boots_start_tick, snake.speed_boots_expires_tick = 0, 0, 0
  snake.giantize_ticks, snake.giantize_start_tick, snake.giantize_expires_tick = 0, 0, 0
  snake.vacuum_ticks, snake.vacuum_start_tick, snake.vacuum_expires_tick = 0, 0, 0
  snake.golden_bell_ticks, snake.golden_bell_start_tick, snake.golden_bell_expires_tick = 0, 0, 0
  snake.mud_slowed = false
end

local function place_snake(state, snake, color_index, score, body_levels, permanent_levels, restore, rng, first_active_tick)
  snake.color_index, snake.permanent_body_levels = color_index, body_levels
  snake.permanent_speed_levels = permanent_levels ~= nil and permanent_levels.SPEED or 0
  snake.permanent_size_levels = permanent_levels ~= nil and permanent_levels.SIZE or 0
  snake.permanent_magnet_levels = permanent_levels ~= nil and permanent_levels.MAGNET or 0
  snake.speed_pickup_count = restore ~= nil and restore.speed_pickup_count or 0
  snake.size_pickup_count = restore ~= nil and restore.size_pickup_count or 0
  snake.magnet_pickup_count = restore ~= nil and restore.magnet_pickup_count or 0
  snake.score = restore ~= nil and restore.score or score
  clear_temp_buffs(snake)
  local prot_start = first_active_tick or state.tick
  snake.protection_ticks, snake.protection_start_tick, snake.protection_expires_tick =
    SPAWN_PROTECTION_TICKS, prot_start, prot_start + SPAWN_PROTECTION_TICKS
  snake.held_skill = restore ~= nil and restore.held_skill or nil
  snake.leaving = false
  local blocker_count = collect_blockers(state, snake)
  local heading_rad = rng:range_float(-math.pi, math.pi)
  local spacing_m = Attributes.follow_spacing_m(snake, state.tick)
  local dir_x, dir_y = math.cos(heading_rad), math.sin(heading_rad)
  local x_m, y_m = choose_safe_point(rng, blocker_count, -dir_x * spacing_m, -dir_y * spacing_m)
  snake.x_m, snake.y_m, snake.heading_rad = x_m, y_m, heading_rad
  snake.segment_count = Formulas.segmentsFromScore(snake.score)
  local seg_x, seg_y = snake.segment_x_m, snake.segment_y_m
  if seg_x == nil or seg_y == nil then
    seg_x, seg_y = {}, {}
    local seg_next = snake.segment_grid_next or {}
    -- 蛇身槽位按协议上限一次预分配，避免成长时在 tick 内逐节扩容。
    for i = 1, Config.SCORE.MAX_SEGMENTS do
      seg_x[i], seg_y[i], seg_next[i] = 0, 0, 0
    end
    snake.segment_x_m, snake.segment_y_m, snake.segment_grid_next = seg_x, seg_y, seg_next
  end
  for i = 1, snake.segment_count do
    seg_x[i], seg_y[i] = x_m - dir_x * spacing_m * i, y_m - dir_y * spacing_m * i
  end
  Movement.reset(state, snake)
end

local function spawn_player(state, account_id, color_index, restore)
  local snake = state:allocate_snake()
  if snake == nil then return nil end
  local account = account_id ~= nil and Accounts.ensure(state, account_id) or nil
  local permanent_levels = account ~= nil and account.permanent_levels or nil
  local body_levels = assert(math.tointeger(clamp(permanent_levels ~= nil and permanent_levels.SNAKE_BODY or 0, 0, MAX_BODY_LEVELS)))
  snake.kind, snake.account_id = Protocol.ENTITY_KINDS.PLAYER, account_id
  place_snake(state, snake, color_index, Formulas.initialScore(body_levels), body_levels, permanent_levels, restore, state.rng)
  return snake
end

function Commands.spawn_npc(state, first_active_tick)
  local snake = state:allocate_npc_snake()
  if snake == nil then return nil end
  snake.kind, snake.account_id = Protocol.ENTITY_KINDS.NPC, nil
  local color_index = state.npc_rng:range_int(MIN_COLOR_INDEX, MAX_COLOR_INDEX)
  place_snake(state, snake, color_index, Formulas.initialScore(0), 0, nil, nil, state.npc_rng, first_active_tick)
  return snake
end

function Commands.advance_protection(state, tick)
  for i = 1, state.snake_capacity do
    local snake = state.snakes[i]
    if snake ~= nil and snake.in_use and snake.protection_ticks > 0
      and (tick == nil or tick > (snake.protection_start_tick or 0))
    then
      snake.protection_ticks = snake.protection_ticks > 1 and (snake.protection_ticks - 1) or 0
    end
  end
end

-- 区块二：会话进房、选色、复活与离房。
local function enter_session(state, account_id)
  if not Accounts.valid_account_id(account_id) then return nil end
  local existing = state.sessions[account_id]
  if existing ~= nil then return existing end
  Accounts.ensure(state, account_id)
  local session = {
    color_index = nil, entity_id = nil, session_revive_count = 0, revive_waiting = nil,
    revive_waiting_buf = {
      total_ticks = 0, death_tick = 0, death_x_m = 0, death_y_m = 0,
      preserved = { score = 0, permanent_body_levels = 0, speed_pickup_count = 0, size_pickup_count = 0, magnet_pickup_count = 0, held_skill = false },
    },
  }
  state.sessions[account_id] = session
  state.session_order[#state.session_order + 1] = account_id
  return session
end

local function select_color_session(state, account_id, color_index)
  local session = state.sessions[account_id]
  if session == nil or session.entity_id ~= nil then return nil end
  local normalized = type(color_index) == "number" and math.tointeger(color_index) or nil
  if normalized == nil or normalized < MIN_COLOR_INDEX or normalized > MAX_COLOR_INDEX then return nil end
  if state:find_snake_by_account(account_id) ~= nil then return nil end
  local snake = spawn_player(state, account_id, normalized)
  if snake == nil then return nil end
  session.color_index, session.entity_id = normalized, snake.entity_id
  return snake
end

local function choose_revive(state, account_id, mode)
  if not Accounts.valid_account_id(account_id) then return nil, nil, "账号标识非法" end
  local MODES = Protocol.REVIVE_MODES
  if mode ~= MODES.FREE and mode ~= MODES.PARADISE_COIN and mode ~= MODES.KEEP_REVIVE then
    return nil, nil, "不支持的复活方式"
  end
  local session = state.sessions[account_id]
  if session == nil then return nil, nil, "玩家不在会话中" end
  if not Revive.is_waiting(session) then return nil, nil, "当前不在复活等待态" end
  if session.color_index == nil then return nil, nil, "尚未选择配色" end
  if state:find_snake_by_account(account_id) ~= nil then return nil, nil, "玩家仍存活" end
  local account = Accounts.ensure(state, account_id)
  if mode == MODES.FREE and Revive.remaining_ticks(state, session) > 0 then return nil, nil, "复活倒计时尚未归零" end
  local restore = nil
  if mode == MODES.KEEP_REVIVE then
    local p = session.revive_waiting.preserved
    local old_body = clamp(p.permanent_body_levels or 0, 0, MAX_BODY_LEVELS)
    local new_body = clamp((account.permanent_levels and account.permanent_levels.SNAKE_BODY) or 0, 0, MAX_BODY_LEVELS)
    local delta = math.tointeger(math.max(0, Formulas.initialScore(new_body) - Formulas.initialScore(old_body))) or 0
    restore = {
      score = Formulas.clampLiveScore(p.score + delta), held_skill = p.held_skill,
      speed_pickup_count = p.speed_pickup_count, size_pickup_count = p.size_pickup_count, magnet_pickup_count = p.magnet_pickup_count,
    }
  end
  local snake = spawn_player(state, account_id, session.color_index, restore)
  if snake == nil then return nil, nil, "出生点分配失败" end
  session.session_revive_count = session.session_revive_count + 1
  account.lifetime_revive_count = account.lifetime_revive_count + 1
  session.entity_id, session.revive_waiting = snake.entity_id, nil
  return snake, session
end

function Commands.leave(state, account_id)
  if not Accounts.valid_account_id(account_id) then return false end
  local session = state.sessions[account_id]
  if session == nil then return false end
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

-- 区块三：永久强化商店预检、生效与回执事件。
function Commands.quote_purchase(state, account_id, product)
  local max_level, price_gold_beans = Accounts.product_spec(product)
  local result = {
    ok = false, product = product, account_id = account_id,
    level = 0, max_level = max_level or 0, at_max_level = false,
    price_gold_beans = price_gold_beans or 0, cost = 0, currency = Protocol.CURRENCIES.GOLD_BEANS, balance = 0,
  }
  if max_level == nil or price_gold_beans == nil then
    result.reason = REJECTION_REASONS.NOT_FOUND
    return result
  end
  local account = state.account_contexts[account_id]
  local raw_level = account ~= nil and account.permanent_levels ~= nil and account.permanent_levels[product] or nil
  local level = math.tointeger(raw_level)
  level = (level ~= nil and level >= 0) and math.min(level, max_level) or 0
  local session = state.sessions[account_id]
  local waiting = (Revive.is_waiting(session) and state:find_snake_by_account(account_id) == nil)
    and session.revive_waiting or nil
  result.entity_id, result.level, result.at_max_level = session ~= nil and session.entity_id or nil, level, level >= max_level
  if waiting ~= nil then result.revive_remaining_ticks = Revive.remaining_ticks(state, session) end
  if waiting == nil then
    result.reason = REJECTION_REASONS.INVALID_STATE
    return result
  end
  if level >= max_level then
    result.reason = REJECTION_REASONS.MAX_LEVEL
    return result
  end
  result.ok, result.cost = true, price_gold_beans
  return result
end

function Commands.apply_purchase(state, account_id, product)
  local result = Commands.quote_purchase(state, account_id, product)
  if not result.ok then return result end
  local next_level = result.level + 1
  state.account_contexts[account_id].permanent_levels[product] = next_level
  result.level, result.at_max_level = next_level, next_level >= result.max_level
  if product == Protocol.UPGRADES.REVIVE_TIME_CARD then
    result.revive_remaining_ticks = Revive.refresh_waiting(state, account_id)
  end
  return result
end

function Commands.push_purchase_result(events, tick, account_id, request_id, result)
  if events == nil or result == nil or result.entity_id == nil
    or result.entity_id < Protocol.LIMITS.MIN_ENTITY_ID or Accounts.product_spec(result.product) == nil
  then
    return nil
  end
  local event = Events.push(events, Protocol.EVENT_TYPES.PURCHASE_RESULT, tick)
  if event == nil then return nil end
  event.entity_id, event.account_id, event.request_id = result.entity_id, account_id, request_id
  event.product, event.ok, event.level, event.max_level = result.product, result.ok, result.level, result.max_level
  if not result.ok then event.reason = result.reason end
  return event
end

-- 区块四：开发期 GM 权威操作（仅改写局内状态，绝不污染永久强化或出生保护）。
local GM_ATTR_FIELDS = {
  SPEED = { permanent = "permanent_speed_levels", pickup = "speed_pickup_count", max_tiers = Config.ATTRIBUTES.SPEED.MAX_BASE_TIERS, label = "速度" },
  SIZE = { permanent = "permanent_size_levels", pickup = "size_pickup_count", max_tiers = Config.ATTRIBUTES.SIZE.MAX_BASE_TIERS, label = "体型" },
  MAGNET = { permanent = "permanent_magnet_levels", pickup = "magnet_pickup_count", max_tiers = Config.ATTRIBUTES.MAGNET.MAX_BASE_TIERS, label = "吸收" },
}
local GM_ATTR_KEYS = { "SPEED", "SIZE", "MAGNET" }
local GM_ATTR_ACTIONS = {
  ["attr.speed.delta"] = { key = "SPEED", is_max = false }, ["attr.speed.max"] = { key = "SPEED", is_max = true },
  ["attr.size.delta"] = { key = "SIZE", is_max = false }, ["attr.size.max"] = { key = "SIZE", is_max = true },
  ["attr.magnet.delta"] = { key = "MAGNET", is_max = false }, ["attr.magnet.max"] = { key = "MAGNET", is_max = true },
}

local function clamp_int(value, lower, upper)
  local low = math.tointeger(math.floor(lower)) or 0
  local high = math.tointeger(math.floor(upper)) or low
  local normalized = math.tointeger(math.floor(value + 0.5)) or low
  return assert(math.tointeger(clamp(normalized, low, high)))
end

local function gm_apply_score(snake, score, tick)
  local clamped = Formulas.clampLiveScore(clamp_int(score, 0, Config.SCORE.MAX_LIVE_SCORE))
  snake.score, snake.segment_count = clamped, math.tointeger(Formulas.segmentsFromScore(clamped)) or 0
  Movement.sync_segments(snake, nil, tick)
  return clamped
end

local function gm_apply_attr_tier(snake, fields, attr_key, target_total_tier, tick)
  local permanent = clamp_int(snake[fields.permanent] or 0, 0, fields.max_tiers)
  local pickup = clamp_int(target_total_tier - permanent, 0, fields.max_tiers - permanent)
  snake[fields.pickup] = pickup
  if attr_key == "SIZE" then Movement.sync_segments(snake, nil, tick) end
  return clamp_int(permanent + pickup, 0, fields.max_tiers)
end

-- 无敌锁仅控制金钟罩状态，严禁混写出生保护 protection_ticks。
local function gm_set_immortal(snake, seconds, tick)
  local ticks = seconds > 0 and (math.tointeger(math.floor(seconds * TICK_RATE + 0.5)) or 0) or 0
  if ticks >= 1 then
    snake.golden_bell_ticks, snake.golden_bell_start_tick, snake.golden_bell_expires_tick = ticks, tick, tick + ticks
  else
    snake.golden_bell_ticks, snake.golden_bell_start_tick, snake.golden_bell_expires_tick = 0, 0, 0
  end
end

local GM_ACTIONS = {
  ["score.delta"] = function(snake, message, tick)
    local delta = type(message.value) == "number"
      and clamp_int(message.value, -Protocol.LIMITS.MAX_SCORE, Protocol.LIMITS.MAX_SCORE) or 100
    return true, "积分 → " .. tostring(gm_apply_score(snake, (snake.score or 0) + delta, tick))
  end,
  ["score.set"] = function(snake, message, tick)
    if type(message.value) ~= "number" then return false, "缺少 value" end
    return true, "积分 → " .. tostring(gm_apply_score(snake, message.value, tick))
  end,
  ["skill.grant"] = function(snake, message)
    local skill = message.skill
    if type(skill) ~= "string" or not Skills.is_skill(skill) then return false, "技能标识非法" end
    Skills.pickup(snake, skill)
    return true, "头顶技能 → " .. skill
  end,
  ["skill.clear"] = function(snake)
    snake.held_skill = nil
    return true, "头顶技能已清空"
  end,
  ["immortal.on"] = function(snake, message, tick)
    local seconds = clamp(type(message.value) == "number" and message.value or 10, 1, 300)
    gm_set_immortal(snake, seconds, tick)
    return true, "无敌锁开启 " .. tostring(math.floor(seconds)) .. " 秒"
  end,
  ["immortal.off"] = function(snake, _message, tick)
    gm_set_immortal(snake, 0, tick)
    return true, "无敌锁已关闭"
  end,
  ["quick.max"] = function(snake, _message, tick)
    for i = 1, #GM_ATTR_KEYS do
      local key = GM_ATTR_KEYS[i]
      gm_apply_attr_tier(snake, GM_ATTR_FIELDS[key], key, GM_ATTR_FIELDS[key].max_tiers, tick)
    end
    local score = gm_apply_score(snake, Config.PERMANENT_UPGRADES.SNAKE_BODY.MAX_INITIAL_SCORE, tick)
    gm_set_immortal(snake, 10, tick)
    return true, "开局满配：积分 " .. tostring(score)
  end,
  ["quick.reset_score"] = function(snake, _message, tick)
    local score = gm_apply_score(snake, Formulas.initialScore(snake.permanent_body_levels or 0), tick)
    return true, "积分已重置为 " .. tostring(score)
  end,
  ["quick.kill"] = function(snake)
    Collision.mark_death_by(snake, Protocol.DEATH_CAUSES.WALL, 0, nil, nil)
    return true, "已触发阵亡"
  end,
  ["quick.clear"] = function(snake, _message, tick)
    clear_temp_buffs(snake)
    snake.held_skill = nil
    for i = 1, #GM_ATTR_KEYS do
      local key = GM_ATTR_KEYS[i]
      snake[GM_ATTR_FIELDS[key].pickup] = 0
      if key == "SIZE" then Movement.sync_segments(snake, nil, tick) end
    end
    local score = gm_apply_score(snake, Formulas.initialScore(snake.permanent_body_levels or 0), tick)
    return true, "状态已清空：积分 " .. tostring(score)
  end,
}

local function execute_gm(state, events, entry, tick)
  local snake = state:find_snake_by_account(entry.account_id)
  if snake == nil then return end
  local message, text = entry.message, "未知 GM 指令"
  local action = message.action
  if type(action) ~= "string" then
    text = "缺少 action"
  else
    local attr_spec = GM_ATTR_ACTIONS[action]
    if attr_spec ~= nil then
      local fields = GM_ATTR_FIELDS[attr_spec.key]
      local current = clamp_int((snake[fields.permanent] or 0) + (snake[fields.pickup] or 0), 0, fields.max_tiers)
      local delta = type(message.value) == "number" and clamp_int(message.value, -fields.max_tiers, fields.max_tiers) or 1
      local tier = gm_apply_attr_tier(snake, fields, attr_spec.key, attr_spec.is_max and fields.max_tiers or (current + delta), tick)
      text = fields.label .. "档位 → " .. tostring(tier)
    elseif GM_ACTIONS[action] ~= nil then
      local _, action_text = GM_ACTIONS[action](snake, message, tick)
      text = action_text
    end
  end
  local event = Events.push(events, Protocol.EVENT_TYPES.GM_INJECT, tick)
  if event ~= nil then
    event.action, event.entity_id, event.value, event.text = action, snake.entity_id, message.value, text
  end
end

-- 区块五：指令队列入队、闸门限频与阶段①/阶段⑨结算。
local DEV_GM_GATE_OPTIONS = {
  limits = { [Protocol.MESSAGE_TYPES.GM_COMMAND] = { capacity = 60, refill_ticks = 1 } },
}
local REVIVE_REASON_BY_ERROR = { ["不支持的复活方式"] = REJECTION_REASONS.INVALID_PAYLOAD }

local function copy_message(message)
  local copy = {}
  for k, v in pairs(message) do copy[k] = v end
  return copy
end

local function is_pending_direction(entry, account_id, target_tick)
  return entry ~= nil and entry.account_id == account_id and entry.tick == target_tick
    and entry.message.type == Protocol.MESSAGE_TYPES.DIRECTION_INPUT
end

local function validate_submit(account_id, message, target_tick, next_tick)
  if not Accounts.valid_account_id(account_id) then return false, "account_id 必须是非空字符串" end
  if type(message) ~= "table" then return false, "指令必须是协议消息表" end
  if math.type(target_tick) ~= "integer" or target_tick < next_tick or target_tick > Protocol.LIMITS.MAX_TICK then
    return false, "指令 tick 超出可排队范围"
  end
  return true
end

function Commands.new()
  return setmetatable({
    _pending = {}, _count = 0,
    _gate = Protocol.CommandGate.new(),
    _gm_gate = Protocol.CommandGate.new(DEV_GM_GATE_OPTIONS),
    _results = {},
  }, Commands)
end

function Commands:submit(account_id, message, target_tick, next_tick)
  local ok, err = validate_submit(account_id, message, target_tick, next_tick)
  if not ok then return false, err end
  if message.type == Protocol.MESSAGE_TYPES.DIRECTION_INPUT then
    local pending = self._pending
    ---@type integer?
    local first_index = nil
    local last_is_release = false
    for i = 1, self._count do
      local entry = pending[i]
      if entry ~= nil and is_pending_direction(entry, account_id, target_tick) then
        if first_index == nil then first_index = i end
        last_is_release = entry.message.direction_x == 0 and entry.message.direction_y == 0
      end
    end
    if first_index ~= nil then
      local is_release = message.direction_x == 0 and message.direction_y == 0
      local first_entry = pending[first_index]
      if is_release and last_is_release then return true end
      if not is_release and first_entry ~= nil then
        first_entry.message.direction_x, first_entry.message.direction_y = message.direction_x, message.direction_y
        local write_index = 0
        for read_index = 1, self._count do
          local entry = pending[read_index]
          if read_index ~= first_index and is_pending_direction(entry, account_id, target_tick) then
            pending[read_index] = nil
          else
            write_index = write_index + 1
            if write_index ~= read_index then pending[write_index], pending[read_index] = entry, nil end
          end
        end
        self._count = write_index
        return true
      end
    end
  end
  self._count = self._count + 1
  self._pending[self._count] = { account_id = account_id, message = copy_message(message), tick = target_tick }
  return true
end

-- GM 调试指令使用独立闸门与特权提交入口，不占用普通玩家指令序号与限频额度。
function Commands:submit_gm(account_id, message, target_tick, next_tick)
  local ok, err = validate_submit(account_id, message, target_tick, next_tick)
  if not ok then return false, err end
  self._count = self._count + 1
  self._pending[self._count] = {
    account_id = account_id, message = copy_message(message), tick = target_tick, privileged_gm = true,
  }
  return true
end

local function push_spawn_event(events, snake, tick)
  local event = Events.push(events, Protocol.EVENT_TYPES.SPAWN, tick)
  if event == nil then return end
  event.entity_id, event.kind, event.account_id = snake.entity_id, snake.kind, snake.account_id
  event.color_index, event.x_m, event.y_m = snake.color_index, snake.x_m, snake.y_m
  event.heading_rad, event.protection_ticks = snake.heading_rad, snake.protection_ticks
end

local function push_revive_event(events, state, snake, session, mode, tick)
  local event = Events.push(events, Protocol.EVENT_TYPES.REVIVE, tick)
  if event == nil then return end
  local account = Accounts.ensure(state, snake.account_id)
  event.entity_id, event.account_id, event.mode = snake.entity_id, snake.account_id, mode
  event.x_m, event.y_m, event.heading_rad = snake.x_m, snake.y_m, snake.heading_rad
  event.protection_ticks, event.score = snake.protection_ticks, snake.score
  event.session_revive_count, event.lifetime_revive_count = session.session_revive_count, account.lifetime_revive_count
  if snake.kind ~= Protocol.ENTITY_KINDS.PLAYER then return end
  local delta = Events.push(events, Protocol.EVENT_TYPES.LEADERBOARD_DELTA, tick)
  if delta ~= nil then
    delta.board, delta.account_id, delta.delta = Protocol.LEADERBOARD_BOARDS.REVIVES, snake.account_id, 1
  end
end

function Commands.apply_revive(state, events, account_id, mode, request_id, tick)
  local snake, session, choose_err = choose_revive(state, account_id, mode)
  local result = {
    account_id = account_id, request_id = request_id,
    entity_id = snake ~= nil and snake.entity_id or Protocol.LIMITS.MIN_ENTITY_ID,
    mode = mode, ok = snake ~= nil and session ~= nil,
  }
  if snake ~= nil and session ~= nil then
    push_revive_event(events, state, snake, session, mode, tick)
  else
    local current = state.sessions[account_id]
    if current ~= nil and current.entity_id ~= nil then result.entity_id = current.entity_id end
    result.reason = REVIVE_REASON_BY_ERROR[choose_err] or REJECTION_REASONS.INVALID_STATE
  end
  return result
end

-- 免费复活倒计时归零自动触发：按 session_order 确定性结算，不生成客户端命令回执。
function Commands.advance_auto_revives(state, events, tick)
  local order = state.session_order
  for i = 1, #order do
    local account_id = order[i]
    local session = state.sessions[account_id]
    if Revive.is_waiting(session) and Revive.remaining_ticks(state, session) == 0 then
      local snake, revived = choose_revive(state, account_id, Protocol.REVIVE_MODES.FREE)
      if snake ~= nil and revived ~= nil then
        push_revive_event(events, state, snake, revived, Protocol.REVIVE_MODES.FREE, tick)
      end
    end
  end
end

function Commands:_apply(state, events, entry, tick)
  local gate = entry.privileged_gm == true and self._gm_gate or self._gate
  if gate:check(entry.account_id, entry.message, tick) ~= Protocol.VERDICTS.ACCEPT then return end
  local msg_type, TYPES = entry.message.type, Protocol.MESSAGE_TYPES
  if msg_type == TYPES.ENTER_ROOM then
    enter_session(state, entry.account_id)
  elseif msg_type == TYPES.SELECT_COLOR then
    local snake = select_color_session(state, entry.account_id, entry.message.color_index)
    if snake ~= nil then push_spawn_event(events, snake, tick) end
  elseif msg_type == TYPES.CHOOSE_REVIVE then
    self._results[#self._results + 1] = Commands.apply_revive(
      state, events, entry.account_id, entry.message.mode, entry.message.request_id, tick
    )
  elseif msg_type == TYPES.PURCHASE_REQUEST then
    local result = Commands.apply_purchase(state, entry.account_id, entry.message.product)
    Commands.push_purchase_result(events, tick, entry.account_id, entry.message.request_id, result)
  elseif msg_type == TYPES.DIRECTION_INPUT then
    local snake = state:find_snake_by_account(entry.account_id)
    if snake ~= nil then Movement.set_direction_input(snake, entry.message.direction_x, entry.message.direction_y, tick) end
  elseif msg_type == TYPES.CAST_SKILL then
    local snake = state:find_snake_by_account(entry.account_id)
    if snake ~= nil then Skills.cast(state, snake, entry.message.skill, events) end
  elseif msg_type == TYPES.GM_COMMAND then
    -- 生产构建的 GM 开关恒为关闭：即便有指令绕过传输层进入队列，也一律忽略且不改写权威状态。
    if Kernel.DevConfig.GM_ENABLED == true then execute_gm(state, events, entry, tick) end
  end
end

function Commands:drain_results()
  local results = self._results
  self._results = {}
  return results
end

function Commands:apply_due(state, events, tick)
  local pending, write_index, count = self._pending, 0, self._count
  for read_index = 1, count do
    local entry = pending[read_index]
    if entry ~= nil and entry.tick == tick then
      self:_apply(state, events, entry, tick)
      pending[read_index] = nil
    elseif entry ~= nil and entry.tick > tick then
      write_index = write_index + 1
      if write_index ~= read_index then pending[write_index], pending[read_index] = entry, nil end
    else
      pending[read_index] = nil
    end
  end
  self._count = write_index
end

function Commands:forget(account_id)
  self._gate:forget(account_id)
  self._gm_gate:forget(account_id)
  local pending, write_index, count = self._pending, 0, self._count
  for read_index = 1, count do
    local entry = pending[read_index]
    if entry ~= nil and entry.account_id ~= account_id then
      write_index = write_index + 1
      if write_index ~= read_index then pending[write_index], pending[read_index] = entry, nil end
    elseif entry ~= nil then
      pending[read_index] = nil
    end
  end
  self._count = write_index
end

return Commands
