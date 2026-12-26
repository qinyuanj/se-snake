-- 权威模拟状态与底座：预分配实体槽位/对象池、固定阶段表、确定性 RNG、事件队列、属性、账号与复活等待。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local SpatialGrid = require("server.arena.spatial_grid")

local Config, Formulas, LIMITS = Kernel.Config, Kernel.Formulas, Protocol.LIMITS
local MAX_SNAKES, MAX_PICKUPS = LIMITS.MAX_SNAKES, LIMITS.MAX_PICKUPS
local MAX_PROJECTILES, MAX_EFFECTS = LIMITS.MAX_PROJECTILES, LIMITS.MAX_EFFECTS
local MIN_ENTITY_ID, MAX_ENTITY_ID = LIMITS.MIN_ENTITY_ID, LIMITS.MAX_ENTITY_ID
local MAX_SCORE, MAX_ACCOUNT_ID_BYTES = LIMITS.MAX_SCORE, LIMITS.MAX_ACCOUNT_ID_BYTES
local NATURAL_POOL, DROP_POOL = Protocol.PICKUP_POOLS.NATURAL, Protocol.PICKUP_POOLS.DROP
local DEFAULT_SEED, NPC_RNG_SEED_SALT, SEGMENT_STRIDE = 1, 0x9e3779b9, SpatialGrid.SEGMENT_STRIDE

---@class SimulationState
---@field tick integer
---@field snapshot_tick integer
---@field next_entity_id integer
---@field snakes table[]
---@field snake_capacity integer
---@field rng SnakeRng
---@field npc_rng SnakeRng
---@field npc_enabled boolean
---@field sessions table<string, table>
---@field session_order string[]
---@field account_contexts table<string, SnakeAccountContext>
---@field unavailable_products table<string, boolean>
---@field pickups PickupState
---@field projectiles ArenaSlotPool
---@field effects ArenaSlotPool
---@field placed table[]
---@field spatial_grid SpatialGrid?
local State = {}
State.__index = State

function State.clamp(value, lower, upper)
  if value < lower then return lower end
  if value > upper then return upper end
  return value
end

-- 固定十阶段顺序是权威模拟不变式，后续规则只能在既有阶段内接入。
---@type string[]
State.PHASES = Kernel.freeze({
  "commands", "movement", "absorption_pickup_growth", "entity_settlement",
  "collision_kill", "death_drop", "refresh", "npc", "timers", "snapshot_events",
}, "PHASES 为只读顺序表，禁止修改: ")

-- 区块一：确定性伪随机数生成器（不依赖全局随机状态）。
---@class SnakeRng
---@field _state integer
local Rng = {}
Rng.__index = Rng
local UINT32_MASK, UINT32_RANGE, ZERO_SEED_FALLBACK = 0xffffffff, 4294967296.0, 0x6d2b79f5

function Rng.new(seed)
  if math.type(seed) ~= "integer" then error("Rng.new 需要整数种子", 2) end
  local s = seed & UINT32_MASK
  return setmetatable({ _state = s == 0 and ZERO_SEED_FALLBACK or s }, Rng)
end

function Rng:next_u32()
  local s = self._state
  s = (s ~ (s << 13)) & UINT32_MASK
  s = (s ~ (s >> 17)) & UINT32_MASK
  s = (s ~ (s << 5)) & UINT32_MASK
  self._state = s
  return s
end

function Rng:next_unit() return self:next_u32() / UINT32_RANGE end
function Rng:range_float(min_value, max_value) return min_value + (max_value - min_value) * self:next_unit() end
function Rng:range_int(min_value, max_value) return min_value + (self:next_u32() % (max_value - min_value + 1)) end

-- 区块二：预分配领域事件队列（建槽预置 40 键固定 Lua 5.4 hash 容量，防止热路径扩容分配）。
---@class SnakeEventQueue
---@field _slots table[]
---@field _capacity integer
---@field _count integer
local EventQueue = {}
EventQueue.__index = EventQueue

local Events = {}
local EVENT_FIELDS = {
  "event_type", "tick", "entity_id", "kind", "account_id", "color_index", "x_m", "y_m",
  "heading_rad", "protection_ticks", "pickup_id", "pickup_kind", "score_delta", "stat_pickup_count",
  "skill", "target_x_m", "target_y_m", "radius_m", "duration_ticks", "length_m", "width_m",
  "victim_id", "cause", "killer_id", "source_entity_id", "mode", "score", "session_revive_count",
  "lifetime_revive_count", "request_id", "product", "ok", "reason", "level", "max_level",
  "board", "delta", "action", "value", "text",
}

local function new_event_slot()
  local slot = {}
  for i = 1, #EVENT_FIELDS do slot[EVENT_FIELDS[i]] = false end
  return slot
end

---@param capacity integer?
---@return SnakeEventQueue
function Events.new_queue(capacity)
  local max_events, slots = capacity or LIMITS.MAX_EVENTS, {}
  for i = 1, max_events do slots[i] = new_event_slot() end
  return setmetatable({ _slots = slots, _capacity = max_events, _count = 0 }, EventQueue)
end

function Events.push(queue, event_type, tick)
  local index = queue._count + 1
  local slot = queue._slots[index]
  if slot == nil then
    slot = new_event_slot()
    queue._capacity = queue._capacity + 1
    queue._slots[queue._capacity] = slot
  end
  -- 仅清实写键；Lua 5.4 置 nil 保持 hash 桶容量不缩容且零分配。
  for key in pairs(slot) do slot[key] = nil end
  slot.event_type, slot.tick = event_type, tick
  queue._count = index
  return slot
end

function Events.drain(queue)
  local result = {}
  for i = 1, queue._count do
    local source, copy = queue._slots[i], {}
    if source ~= nil then
      for key, value in pairs(source) do copy[key] = value end
    end
    result[i] = copy
  end
  queue._count = 0
  return result
end

-- 区块三：属性结算（永久等级与局内拾取共用基础上限，有效值统一经 Formulas 计算）。
local Attributes = {}
local ATTR_FIELDS = {
  SPEED = { pickup = "speed_pickup_count", perm = "permanent_speed_levels", tier = "speed_tier" },
  SIZE = { pickup = "size_pickup_count", perm = "permanent_size_levels", tier = "size_tier" },
  MAGNET = { pickup = "magnet_pickup_count", perm = "permanent_magnet_levels", tier = "magnet_tier" },
}

local function buff_active(buffs, ticks_field, expires_field, tick)
  if (buffs[ticks_field] or 0) <= 0 then return false end
  local expires = buffs[expires_field]
  return not (tick ~= nil and expires ~= nil and expires > 0 and tick >= expires)
end

local function attr_inputs(snake, attr_key)
  local f = ATTR_FIELDS[attr_key]
  if snake[f.pickup] ~= nil or snake[f.perm] ~= nil then
    return snake[f.perm] or 0, snake[f.pickup] or 0
  end
  return (snake.attributes or snake)[f.tier] or 0, 0
end

local function effective_tier(snake, attr_key)
  local perm, picked = attr_inputs(snake, attr_key)
  return Formulas.effectiveBaseTier(perm, picked, Config.ATTRIBUTES[attr_key].MAX_BASE_TIERS)
end

local function attr_with_buff(snake, attr_key, fn, ticks_field, expires_field, tick)
  local perm, picked = attr_inputs(snake, attr_key)
  return fn(perm, picked, buff_active(snake.buffs or snake, ticks_field, expires_field, tick))
end

function Attributes.speed_tier(snake) return effective_tier(snake, "SPEED") end
function Attributes.size_tier(snake) return effective_tier(snake, "SIZE") end
function Attributes.magnet_tier(snake) return effective_tier(snake, "MAGNET") end

function Attributes.speed_mps(snake, tick)
  local perm, picked = attr_inputs(snake, "SPEED")
  local buffs = snake.buffs or snake
  return Formulas.effectiveSpeedMps(
    perm, picked,
    buff_active(buffs, "speed_boots_ticks", "speed_boots_expires_tick", tick),
    buffs.mud_slowed == true,
    buff_active(buffs, "golden_bell_ticks", "golden_bell_expires_tick", tick)
  )
end

function Attributes.diameter_m(snake, tick)
  return attr_with_buff(snake, "SIZE", Formulas.effectiveDiameterM, "giantize_ticks", "giantize_expires_tick", tick)
end

function Attributes.head_collision_radius_m(snake, tick) return Attributes.diameter_m(snake, tick) / 2 end

function Attributes.follow_spacing_m(snake, tick)
  return attr_with_buff(snake, "SIZE", Formulas.effectiveFollowSpacingM, "giantize_ticks", "giantize_expires_tick", tick)
end

function Attributes.magnet_radius_m(snake, tick)
  return attr_with_buff(snake, "MAGNET", Formulas.effectiveMagnetRadiusM, "vacuum_ticks", "vacuum_expires_tick", tick)
end

function Attributes.apply_stat_pickup(snake, pickup_kind)
  local stat = Config.STAT_PICKUPS[pickup_kind]
  if stat == nil then return nil end
  local f = ATTR_FIELDS[stat.ATTRIBUTE]
  local max_tiers = Config.ATTRIBUTES[stat.ATTRIBUTE].MAX_BASE_TIERS
  local capacity = max_tiers - State.clamp(snake[f.perm] or 0, 0, max_tiers)
  local count = snake[f.pickup] or 0
  -- 局内拾取计数以 30 - 永久等级 封顶；达上限后仍返回当前计数供事件上报。
  count = count > capacity and capacity or math.min(count + stat.TIER_GAIN, capacity)
  snake[f.pickup] = count
  return assert(math.tointeger(count))
end

-- 区块四：账号上下文（余额、累计复活次数与永久强化的唯一真源）。
---@class SnakeAccountContext
---@field gold_beans integer
---@field paradise_coins integer
---@field lifetime_revive_count integer
---@field permanent_levels table<string, integer>

local Accounts = {}
local UPGRADE_CFG = Config.PERMANENT_UPGRADES
local CONTEXT_KEYS = { gold_beans = true, paradise_coins = true, lifetime_revive_count = true, permanent_levels = true }
local COUNT_KEYS = { "gold_beans", "paradise_coins", "lifetime_revive_count" }

function Accounts.valid_account_id(account_id)
  return type(account_id) == "string" and #account_id > 0 and #account_id <= MAX_ACCOUNT_ID_BYTES
end

local function parse_int_in_range(value, upper)
  local integer = type(value) == "number" and math.tointeger(value) or nil
  return (integer ~= nil and integer >= 0 and integer <= upper) and integer or nil
end

local function normalize_permanent_levels(source)
  local levels = {}
  for key, cfg in pairs(UPGRADE_CFG) do
    local raw = source ~= nil and source[key] or nil
    local integer = type(raw) == "number" and math.tointeger(raw) or nil
    levels[key] = integer ~= nil and assert(math.tointeger(State.clamp(integer, 0, cfg.MAX_LEVELS))) or 0
  end
  return levels
end

---@param state SimulationState
---@param account_id string
---@return SnakeAccountContext
function Accounts.ensure(state, account_id)
  local existing = state.account_contexts[account_id]
  if existing ~= nil then return existing end
  local created = {
    gold_beans = 0, paradise_coins = 0, lifetime_revive_count = 0,
    permanent_levels = normalize_permanent_levels(nil),
  }
  state.account_contexts[account_id] = created
  return created
end

function Accounts.set_context(state, account_id, context)
  if not Accounts.valid_account_id(account_id) then return false, "账号标识非法" end
  if type(context) ~= "table" then return false, "账号上下文必须是表" end
  for key in pairs(context) do
    if not CONTEXT_KEYS[key] then return false, "未知账号上下文字段: " .. tostring(key) end
  end
  for i = 1, #COUNT_KEYS do
    local key = COUNT_KEYS[i]
    if context[key] ~= nil and parse_int_in_range(context[key], MAX_SCORE) == nil then
      return false, "账号数值非法: " .. key
    end
  end
  local levels = context.permanent_levels
  if levels ~= nil then
    if type(levels) ~= "table" then return false, "永久等级必须是表" end
    for key, value in pairs(levels) do
      local cfg = UPGRADE_CFG[key]
      if cfg == nil then return false, "未知永久等级字段: " .. tostring(key) end
      if parse_int_in_range(value, cfg.MAX_LEVELS) == nil then return false, "永久等级非法: " .. tostring(key) end
    end
  end
  local account = Accounts.ensure(state, account_id)
  for i = 1, #COUNT_KEYS do
    local key = COUNT_KEYS[i]
    if context[key] ~= nil then account[key] = math.tointeger(context[key]) end
  end
  if levels ~= nil then
    local merged = normalize_permanent_levels(account.permanent_levels)
    for key, value in pairs(levels) do merged[key] = math.tointeger(value) end
    account.permanent_levels = merged
  end
  return true
end

function Accounts.product_spec(product)
  local cfg = type(product) == "string" and UPGRADE_CFG[product] or nil
  if cfg == nil then return nil, nil end
  return cfg.MAX_LEVELS, cfg.PRICE_GOLD_BEANS
end

-- 区块五：复活等待状态（阵亡保留死亡坐标，以整数 tick 计算免费复活倒计时）。
local Revive = {}
local OPTIONAL_REVIVE_MODES = { Protocol.REVIVE_MODES.PARADISE_COIN, Protocol.REVIVE_MODES.KEEP_REVIVE }

function Revive.is_waiting(session)
  return session ~= nil and session.entity_id ~= nil and session.revive_waiting ~= nil
end

local function compute_wait_ticks(state, account_id, session)
  local levels = Accounts.ensure(state, account_id).permanent_levels
  return assert(math.tointeger(Formulas.reviveWaitTicks(
    session.session_revive_count or 0, levels and levels.REVIVE_TIME_CARD or 0
  )))
end

function Revive.begin_waiting(state, snake)
  if snake == nil or snake.kind ~= Protocol.ENTITY_KINDS.PLAYER or snake.account_id == nil then return false end
  local session = state.sessions[snake.account_id]
  if session == nil then return false end
  session.entity_id = snake.entity_id
  local w = session.revive_waiting_buf
  w.total_ticks = compute_wait_ticks(state, snake.account_id, session)
  w.death_tick, w.death_x_m, w.death_y_m = state.tick, snake.x_m, snake.y_m
  local p = w.preserved
  p.score, p.permanent_body_levels = snake.pre_death_score or snake.score, snake.permanent_body_levels or 0
  p.speed_pickup_count, p.size_pickup_count = snake.speed_pickup_count or 0, snake.size_pickup_count or 0
  p.magnet_pickup_count, p.held_skill = snake.magnet_pickup_count or 0, snake.held_skill
  session.revive_waiting = w
  return true
end

function Revive.refresh_waiting(state, account_id)
  local session = state.sessions[account_id]
  if not Revive.is_waiting(session) or state:find_snake_by_account(account_id) ~= nil then return nil end
  session.revive_waiting.total_ticks = compute_wait_ticks(state, account_id, session)
  return Revive.remaining_ticks(state, session)
end

function Revive.fill_modes(state, target)
  target[1] = Protocol.REVIVE_MODES.FREE
  local count, unavailable = 1, state.unavailable_products
  for i = 1, #OPTIONAL_REVIVE_MODES do
    local mode = OPTIONAL_REVIVE_MODES[i]
    if not unavailable[mode] then
      count = count + 1
      target[count] = mode
    end
  end
  return count
end

function Revive.available_modes(state)
  local modes = {}
  Revive.fill_modes(state, modes)
  return modes
end

function Revive.remaining_ticks(state, session)
  local waiting = session.revive_waiting
  if waiting == nil then return 0 end
  local remaining = waiting.death_tick + waiting.total_ticks - state.tick
  return remaining <= 0 and 0 or assert(math.tointeger(remaining))
end

-- 区块六：公共预分配槽位池（pickups / projectiles / effects 共用空闲栈分配与回收）。
---@class ArenaSlotPool
---@field slots table[]
---@field capacity integer
---@field free_top integer
---@field free_slots integer[]
---@field reset_slot fun(slot: table)
local SlotPool = {}
SlotPool.__index = SlotPool

---@class PickupSlot
---@field in_use boolean
---@field entity_id integer
---@field pickup_kind string?
---@field x_m number
---@field y_m number
---@field pool string?
---@field absorbed_by_entity_id integer
---@field expires_in_ticks integer
---@field spawn_tick integer
---@field cooldown_entity_id integer
---@field cooldown_ticks integer

---@class PickupState : ArenaSlotPool
---@field slots PickupSlot[]
---@field natural_count integer
---@field drop_count integer
local PickupPool = setmetatable({}, { __index = SlotPool })
PickupPool.__index = PickupPool

local function reset_pickup_slot(s)
  s.in_use, s.entity_id, s.pickup_kind, s.pool = false, 0, nil, nil
  s.x_m, s.y_m, s.absorbed_by_entity_id = 0, 0, 0
  s.expires_in_ticks, s.spawn_tick, s.cooldown_entity_id, s.cooldown_ticks = 0, 0, 0, 0
end

local function reset_projectile_slot(s)
  s.in_use, s.entity_id, s.kind, s.owner_id, s.owner_kind, s.owner_account_id = false, 0, nil, 0, nil, nil
  s.x_m, s.y_m, s.start_x_m, s.start_y_m, s.target_x_m, s.target_y_m = 0, 0, 0, 0, 0, 0
  s.radius_m, s.remaining_ticks, s.total_ticks, s.created_tick = 0, 0, 0, 0
end

local function reset_effect_slot(s)
  s.in_use, s.entity_id, s.kind, s.owner_id = false, 0, nil, 0
  s.x_m, s.y_m, s.radius_m, s.heading_rad, s.length_m, s.width_m = 0, 0, 0, 0, 0, 0
  s.remaining_ticks, s.created_tick = 0, 0
end

function SlotPool.new(capacity, reset_slot, mt)
  local slots, free_slots = {}, {}
  for i = 1, capacity do
    local slot = {}
    reset_slot(slot)
    slots[i], free_slots[i] = slot, capacity - i + 1
  end
  return setmetatable({
    slots = slots, capacity = capacity, free_top = capacity, free_slots = free_slots, reset_slot = reset_slot,
  }, mt or SlotPool)
end

---@return table?
function SlotPool:allocate(state)
  if self.free_top < 1 or state.next_entity_id > MAX_ENTITY_ID then return nil end
  local slot_index = self.free_slots[self.free_top]
  local slot = slot_index ~= nil and self.slots[slot_index] or nil
  if slot == nil then return nil end
  self.free_top = self.free_top - 1
  slot.in_use, slot.entity_id = true, state.next_entity_id
  state.next_entity_id = state.next_entity_id + 1
  return slot
end

---@param slot_index integer
function SlotPool:release_at(slot_index)
  local slot = self.slots[slot_index]
  if slot == nil or not slot.in_use then return false end
  self.reset_slot(slot)
  self.free_top = self.free_top + 1
  self.free_slots[self.free_top] = slot_index
  return true
end

local function adjust_pool_count(self, pool, delta)
  if pool == NATURAL_POOL then
    self.natural_count = self.natural_count + delta
  elseif pool == DROP_POOL then
    self.drop_count = self.drop_count + delta
  end
end

function PickupPool:add(
  state, pickup_kind, x_m, y_m, pool, expires_in_ticks, cooldown_entity_id, cooldown_ticks
)
  local slot = SlotPool.allocate(self, state)
  if slot == nil then return nil end
  local cooldown = math.tointeger(cooldown_ticks) or 0
  slot.pickup_kind, slot.x_m, slot.y_m, slot.pool = pickup_kind, x_m, y_m, pool
  slot.absorbed_by_entity_id, slot.spawn_tick = 0, state.tick or 0
  slot.expires_in_ticks = math.max(math.tointeger(expires_in_ticks) or 0, 0)
  slot.cooldown_ticks = cooldown > 0 and cooldown or 0
  slot.cooldown_entity_id = cooldown > 0 and (math.tointeger(cooldown_entity_id) or 0) or 0
  adjust_pool_count(self, pool, 1)
  return slot
end

---@param slot_index integer
function PickupPool:remove_at(slot_index)
  local slot = self.slots[slot_index]
  if slot == nil or not slot.in_use then return false end
  adjust_pool_count(self, slot.pool, -1)
  return SlotPool.release_at(self, slot_index)
end

function PickupPool:remove(entity_id)
  for i = 1, self.capacity do
    local slot = self.slots[i]
    if slot ~= nil and slot.in_use and slot.entity_id == entity_id then return self:remove_at(i) end
  end
  return false
end

function PickupPool:evict_oldest(pool)
  ---@type integer?
  local oldest_index = nil
  local oldest_id = math.huge
  for i = 1, self.capacity do
    local slot = self.slots[i]
    if slot ~= nil and slot.in_use and slot.pool == pool and slot.entity_id < oldest_id then
      oldest_id, oldest_index = slot.entity_id, i
    end
  end
  if oldest_index == nil then return nil end
  self:remove_at(oldest_index)
  return math.tointeger(oldest_id)
end

-- 区块七：蛇实体预分配槽位与状态生命周期。
local function reset_snake_runtime(s)
  s.kind, s.account_id, s.color_index = nil, nil, 1
  s.x_m, s.y_m, s.heading_rad, s.score, s.pre_death_score, s.segment_count = 0, 0, 0, 0, nil, 0
  s.permanent_body_levels, s.permanent_speed_levels, s.permanent_size_levels, s.permanent_magnet_levels = 0, 0, 0, 0
  s.speed_pickup_count, s.size_pickup_count, s.magnet_pickup_count = 0, 0, 0
  s.speed_boots_ticks, s.speed_boots_start_tick, s.speed_boots_expires_tick = 0, 0, 0
  s.giantize_ticks, s.giantize_start_tick, s.giantize_expires_tick = 0, 0, 0
  s.vacuum_ticks, s.vacuum_start_tick, s.vacuum_expires_tick = 0, 0, 0
  s.golden_bell_ticks, s.golden_bell_start_tick, s.golden_bell_expires_tick = 0, 0, 0
  s.protection_ticks, s.protection_start_tick, s.protection_expires_tick = 0, 0, 0
  s.mud_slowed, s.held_skill, s.leaving, s.spawn_tick = false, nil, false, 0
  s.has_direction_input, s.release_after_move, s.last_direction_input_tick, s.target_heading_rad = false, false, nil, 0
  s.path_start, s.path_count, s.path_total_length_m = 0, 0, 0
  s.pending_death_cause, s.pending_killer_id, s.pending_killer_kind, s.pending_killer_account_id = nil, 0, nil, nil
  s.ai_target_id, s.ai_target_is_placed, s.ai_next_decision_tick, s.ai_decision_phase = 0, false, 0, 0
end

local function new_snake_slot()
  local segment_grid_next = {}
  for i = 1, SEGMENT_STRIDE do segment_grid_next[i] = 0 end
  local snake = {
    in_use = false, entity_id = 0, segment_x_m = nil, segment_y_m = nil,
    segment_grid_next = segment_grid_next, path_x_m = nil, path_y_m = nil, path_capacity = 0,
  }
  reset_snake_runtime(snake)
  return snake
end

---@param options { seed: integer?, rng: SnakeRng?, npc_enabled: boolean? }
---@return SimulationState
function State.new(options)
  local seed = options.seed ~= nil and options.seed or DEFAULT_SEED
  local rng = options.rng ~= nil and options.rng or Rng.new(seed)
  -- NPC 使用独立派生随机流，保证玩家与自然刷新序列不被 NPC 调度扰动。
  local npc_rng = Rng.new((seed + NPC_RNG_SEED_SALT) & UINT32_MASK)
  local snakes = {}
  for i = 1, MAX_SNAKES do snakes[i] = new_snake_slot() end
  local pickups = SlotPool.new(MAX_PICKUPS, reset_pickup_slot, PickupPool)
  pickups.natural_count, pickups.drop_count = 0, 0
  return setmetatable({
    tick = 0, snapshot_tick = 0, next_entity_id = MIN_ENTITY_ID,
    snakes = snakes, snake_capacity = MAX_SNAKES,
    rng = rng, npc_rng = npc_rng, npc_enabled = options.npc_enabled ~= false,
    sessions = {}, session_order = {}, account_contexts = {}, unavailable_products = {},
    pickups = pickups, placed = {},
    projectiles = SlotPool.new(MAX_PROJECTILES, reset_projectile_slot),
    effects = SlotPool.new(MAX_EFFECTS, reset_effect_slot),
    spatial_grid = SpatialGrid.new(),
  }, State)
end

function State:find_snake_by_account(account_id)
  for i = 1, self.snake_capacity do
    local snake = self.snakes[i]
    if snake ~= nil and snake.in_use and snake.account_id == account_id then return snake end
  end
  return nil
end

local function allocate_snake_in_range(self, from_slot, to_slot, step)
  if self.next_entity_id > MAX_ENTITY_ID then return nil end
  for slot_index = from_slot, to_slot, step do
    local snake = self.snakes[slot_index]
    if snake ~= nil and not snake.in_use then
      snake.in_use, snake.entity_id = true, self.next_entity_id
      reset_snake_runtime(snake)
      self.next_entity_id = self.next_entity_id + 1
      return snake
    end
  end
  return nil
end

-- 玩家优先占用低槽位、NPC 优先占用高槽位，保证快照中真人实体顺序稳定。
function State:allocate_snake() return allocate_snake_in_range(self, 1, self.snake_capacity, 1) end
function State:allocate_npc_snake() return allocate_snake_in_range(self, self.snake_capacity, 1, -1) end

function State:release_snake_at(slot_index)
  local snake = self.snakes[slot_index]
  if snake == nil or not snake.in_use then return false end
  snake.in_use, snake.entity_id = false, 0
  reset_snake_runtime(snake)
  return true
end

State.Rng, State.Events, State.Attributes = Rng, Events, Attributes
State.Accounts, State.Revive, State.SlotPool = Accounts, Revive, SlotPool

return State
