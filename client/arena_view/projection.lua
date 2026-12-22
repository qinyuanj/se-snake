-- 客户端只读投影门面：校验并消费权威快照，安全忽略非法与过期消息，不修改权威状态。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Camera = require("client.arena_view.camera")
local Interpolation = require("client.arena_view.interpolation")
local ReadOnly = require("client.arena_view.read_only")

local Formulas = Kernel.Formulas
local ERRORS = Protocol.ERRORS
local LIMITS = Protocol.LIMITS

---@class ClientArenaProjection
---@field _interpolation ClientArenaInterpolationBuffer
---@field _camera ClientArenaCamera
---@field _latest_seq integer?
---@field _latest_tick integer?
---@field _view_backing table
---@field _view table
local Projection = {}
Projection.__index = Projection

Projection.ERRORS = {
  STALE_SNAPSHOT = "stale_snapshot",
}

local function build_value_set(source)
  local set = {}
  for _, value in pairs(source) do
    set[value] = true
  end
  return set
end

local ENTITY_KIND_SET = build_value_set(Protocol.ENTITY_KINDS)
local SKILL_SET = build_value_set(Protocol.SKILLS)
local PICKUP_KIND_SET = build_value_set(Protocol.PICKUP_KINDS)
local PICKUP_POOL_SET = build_value_set(Protocol.PICKUP_POOLS)
local REVIVE_MODE_SET = build_value_set(Protocol.REVIVE_MODES)
local UPGRADE_KEYS = {}
for _, key in pairs(Protocol.UPGRADES) do
  UPGRADE_KEYS[#UPGRADE_KEYS + 1] = key
end
table.sort(UPGRADE_KEYS)

local function is_finite_number(value)
  return type(value) == "number"
    and value == value
    and value ~= math.huge
    and value ~= -math.huge
end

local function is_integer_in_range(value, lower, upper)
  return is_finite_number(value)
    and value == math.floor(value)
    and value >= lower
    and value <= upper
end

-- 线格式已由 Protocol 校验；直接传入消息表时，这里只验证投影实际消费的标量形状。
local function valid_segments(segments)
  if type(segments) ~= "table" or #segments > LIMITS.MAX_SEGMENTS then
    return false
  end
  for i = 1, #segments do
    local segment = segments[i]
    if type(segment) ~= "table"
      or not is_finite_number(segment.x_m)
      or not is_finite_number(segment.y_m)
    then
      return false
    end
  end
  return true
end

local function valid_snake(snake)
  if type(snake) ~= "table" then
    return false
  end
  if not is_integer_in_range(snake.entity_id, LIMITS.MIN_ENTITY_ID, LIMITS.MAX_ENTITY_ID) then
    return false
  end
  if type(snake.kind) ~= "string"
    or not ENTITY_KIND_SET[snake.kind]
    or (snake.account_id ~= nil and type(snake.account_id) ~= "string")
    or not is_integer_in_range(snake.color_index, LIMITS.MIN_COLOR_INDEX, LIMITS.MAX_COLOR_INDEX)
    or not is_finite_number(snake.x_m)
    or not is_finite_number(snake.y_m)
    or not is_finite_number(snake.heading_rad)
    or not is_integer_in_range(snake.score, 0, LIMITS.MAX_SCORE)
    or type(snake.leaving) ~= "boolean"
    or type(snake.attributes) ~= "table"
    or type(snake.buffs) ~= "table"
  then
    return false
  end
  local attributes = snake.attributes
  if not is_integer_in_range(attributes.speed_tier, 0, LIMITS.MAX_TIER)
    or not is_integer_in_range(attributes.size_tier, 0, LIMITS.MAX_TIER)
    or not is_integer_in_range(attributes.magnet_tier, 0, LIMITS.MAX_TIER)
  then
    return false
  end
  local buffs = snake.buffs
  if not is_integer_in_range(buffs.speed_boots_ticks, 0, LIMITS.MAX_TICK)
    or not is_integer_in_range(buffs.giantize_ticks, 0, LIMITS.MAX_TICK)
    or not is_integer_in_range(buffs.vacuum_ticks, 0, LIMITS.MAX_TICK)
    or not is_integer_in_range(buffs.golden_bell_ticks, 0, LIMITS.MAX_TICK)
    or not is_integer_in_range(buffs.protection_ticks, 0, LIMITS.MAX_TICK)
    or type(buffs.mud_slowed) ~= "boolean"
  then
    return false
  end
  if snake.held_skill ~= nil
    and (type(snake.held_skill) ~= "string" or not SKILL_SET[snake.held_skill])
  then
    return false
  end
  return valid_segments(snake.segments)
end

local function valid_pickup(pickup)
  if type(pickup) ~= "table" then
    return false
  end
  if not is_integer_in_range(pickup.entity_id, LIMITS.MIN_ENTITY_ID, LIMITS.MAX_ENTITY_ID)
    or type(pickup.pickup_kind) ~= "string"
    or not PICKUP_KIND_SET[pickup.pickup_kind]
    or not is_finite_number(pickup.x_m)
    or not is_finite_number(pickup.y_m)
    or type(pickup.pool) ~= "string"
    or not PICKUP_POOL_SET[pickup.pool]
  then
    return false
  end
  if pickup.expires_in_ticks ~= nil
    and not is_integer_in_range(pickup.expires_in_ticks, 0, LIMITS.MAX_TICK)
  then
    return false
  end
  if pickup.cooldown_entity_id ~= nil
    and not is_integer_in_range(pickup.cooldown_entity_id, LIMITS.MIN_ENTITY_ID, LIMITS.MAX_ENTITY_ID)
  then
    return false
  end
  if pickup.cooldown_ticks ~= nil
    and not is_integer_in_range(pickup.cooldown_ticks, 0, LIMITS.MAX_TICK)
  then
    return false
  end
  return true
end

local function valid_local_player(player)
  if type(player) ~= "table" then
    return false
  end
  if not is_integer_in_range(player.entity_id, LIMITS.MIN_ENTITY_ID, LIMITS.MAX_ENTITY_ID)
    or type(player.account_id) ~= "string"
    or not is_integer_in_range(player.gold_beans, 0, LIMITS.MAX_SCORE)
    or not is_integer_in_range(player.paradise_coins, 0, LIMITS.MAX_SCORE)
    or not is_integer_in_range(player.lifetime_revive_count, 0, LIMITS.MAX_SCORE)
    or not is_integer_in_range(player.session_revive_count, 0, LIMITS.MAX_SCORE)
    or type(player.upgrades) ~= "table"
  then
    return false
  end
  for i = 1, #UPGRADE_KEYS do
    local key = UPGRADE_KEYS[i]
    if not is_integer_in_range(player.upgrades[key], 0, LIMITS.MAX_UPGRADE_LEVEL) then
      return false
    end
  end
  local revive = player.revive
  if revive ~= nil then
    if type(revive) ~= "table"
      or not is_integer_in_range(revive.remaining_ticks, 0, LIMITS.MAX_TICK)
      or not is_integer_in_range(revive.total_ticks, 0, LIMITS.MAX_TICK)
      or type(revive.available_modes) ~= "table"
      or #revive.available_modes > 3
    then
      return false
    end
    for i = 1, #revive.available_modes do
      local mode = revive.available_modes[i]
      if type(mode) ~= "string" or not REVIVE_MODE_SET[mode] then
        return false
      end
    end
  end
  local shop = player.shop
  if shop ~= nil then
    if type(shop) ~= "table" then
      return false
    end
    for i = 1, #UPGRADE_KEYS do
      local item = shop[UPGRADE_KEYS[i]]
      if type(item) ~= "table"
        or not is_integer_in_range(item.level, 0, LIMITS.MAX_UPGRADE_LEVEL)
        or not is_integer_in_range(item.max_level, 1, LIMITS.MAX_UPGRADE_LEVEL)
        or not is_integer_in_range(item.price_gold_beans, 0, LIMITS.MAX_SCORE)
        or type(item.at_max_level) ~= "boolean"
      then
        return false
      end
    end
  end
  return true
end

local function valid_revive_waiting(entries)
  if type(entries) ~= "table" or #entries > LIMITS.MAX_REVIVE_WAITING then
    return false
  end
  for i = 1, #entries do
    local entry = entries[i]
    if type(entry) ~= "table"
      or not is_integer_in_range(entry.entity_id, LIMITS.MIN_ENTITY_ID, LIMITS.MAX_ENTITY_ID)
      or (entry.account_id ~= nil and type(entry.account_id) ~= "string")
      or not is_integer_in_range(entry.remaining_ticks, 0, LIMITS.MAX_TICK)
      or not is_integer_in_range(entry.total_ticks, 0, LIMITS.MAX_TICK)
      or not is_integer_in_range(entry.session_revive_count, 0, LIMITS.MAX_SCORE)
      or not is_finite_number(entry.death_x_m)
      or not is_finite_number(entry.death_y_m)
    then
      return false
    end
  end
  return true
end

local function validate_snapshot(message)
  if type(message) ~= "table" then
    return false, ERRORS.INVALID_PAYLOAD
  end
  if message.version ~= Protocol.VERSION then
    return false, ERRORS.VERSION_MISMATCH
  end
  if message.channel ~= Protocol.CHANNELS.SNAPSHOT then
    return false, ERRORS.CHANNEL_MISMATCH
  end
  if message.type ~= Protocol.MESSAGE_TYPES.SNAPSHOT then
    return false, ERRORS.INVALID_PAYLOAD
  end
  if not is_integer_in_range(message.seq, 0, LIMITS.MAX_SEQ)
    or not is_integer_in_range(message.tick, 0, LIMITS.MAX_TICK)
  then
    return false, ERRORS.INVALID_FIELD
  end
  if type(message.snakes) ~= "table"
    or #message.snakes > LIMITS.MAX_SNAKES
    or type(message.pickups) ~= "table"
    or #message.pickups > LIMITS.MAX_PICKUPS
  then
    return false, ERRORS.INVALID_FIELD
  end
  for i = 1, #message.snakes do
    if not valid_snake(message.snakes[i]) then
      return false, ERRORS.INVALID_FIELD
    end
  end
  for i = 1, #message.pickups do
    if not valid_pickup(message.pickups[i]) then
      return false, ERRORS.INVALID_FIELD
    end
  end
  if message.local_player ~= nil and not valid_local_player(message.local_player) then
    return false, ERRORS.INVALID_FIELD
  end
  if message.revive_waiting ~= nil and not valid_revive_waiting(message.revive_waiting) then
    return false, ERRORS.INVALID_FIELD
  end
  return true, nil
end

---@param options table?
---@return ClientArenaProjection
function Projection.new(options)
  options = options or {}
  local self = setmetatable({
    _interpolation = Interpolation.new(options),
    _camera = Camera.new(),
    _latest_seq = nil,
    _latest_tick = nil,
    _view_backing = {},
  }, Projection)
  self._view = ReadOnly.wrap(self._view_backing)
  self._view_backing.camera = self._camera:view()
  self:_refresh(0)
  return self
end

---@param delta_seconds number
function Projection:_refresh(delta_seconds)
  local sample = self._interpolation:sample()
  local view = self._view_backing
  view.latest_tick = sample.latest_tick
  view.render_tick = sample.render_tick
  view.alpha = sample.alpha
  view.snakes = sample.snakes
  view.pickups = sample.pickups
  view.local_entity_id = sample.local_entity_id
  view.local_player = sample.local_player
  view.revive_waiting = sample.revive_waiting

  ---@type table?
  local local_snake = nil
  if sample.local_entity_id ~= nil then
    local snakes = sample.snakes
    for i = 1, #snakes do
      if snakes[i].entity_id == sample.local_entity_id then
        local_snake = snakes[i]
        break
      end
    end
  end
  if local_snake ~= nil then
    local size_scale = Formulas.effectiveSizePercent(
      local_snake.attributes.size_tier,
      0,
      local_snake.buffs.giantize_ticks > 0
    ) / 100
    self._camera:follow(sample.local_entity_id, local_snake.x_m, local_snake.y_m, size_scale)
  else
    self._camera:lose_target()
  end
  self._camera:advance(delta_seconds)
end

function Projection:receive_wire(wire)
  local message, decode_error = Protocol.decode(wire)
  if message == nil then
    return false, decode_error
  end
  return self:receive_message(message)
end

function Projection:receive_message(message)
  local valid, error_code = validate_snapshot(message)
  if not valid then
    return false, error_code
  end
  if (self._latest_seq ~= nil and message.seq <= self._latest_seq)
    or (self._latest_tick ~= nil and message.tick <= self._latest_tick)
  then
    return false, Projection.ERRORS.STALE_SNAPSHOT
  end
  self._interpolation:push(message)
  self._latest_seq = message.seq
  self._latest_tick = message.tick
  self:_refresh(0)
  return true
end

function Projection:advance(delta_seconds)
  local render_tick = self._interpolation:advance(delta_seconds)
  self:_refresh(delta_seconds)
  return render_tick
end

function Projection:view()
  return self._view
end

---@param account_id string?
function Projection:set_local_account_id(account_id)
  self._interpolation:set_local_account_id(account_id)
  self:_refresh(0)
end

function Projection:latest_tick()
  return self._latest_tick
end

function Projection:render_tick()
  return self._interpolation:render_tick()
end

return Projection
