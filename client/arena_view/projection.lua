-- 战场视图内部投影：校验并消费归一化快照，原地写入单份只读插值视图与相机目标。
-- 上游 validate_message / decode 已为每条快照递归新建行表，插值槽直接持有其行引用而不二次深拷贝。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Camera = require("client.arena_view.camera")
local ReadOnly = require("client.arena_view.read_only")

local Formulas = Kernel.Formulas
local Config = Kernel.Config
local ERRORS = Protocol.ERRORS
local TWO_PI = math.pi * 2
local TICK_RATE = Config.TICK_RATE
local EMPTY = {}

local UPGRADE_KEYS = {}
for _, key in pairs(Protocol.UPGRADES) do
  UPGRADE_KEYS[#UPGRADE_KEYS + 1] = key
end
table.sort(UPGRADE_KEYS)

---@class ClientArenaProjection
---@field _camera ClientArenaCamera
---@field _latest_seq integer?
---@field _latest_tick integer?
---@field _local_account_id string?
---@field _local_entity_id integer?
---@field _local_player table
---@field _local_player_present boolean
---@field _prev table?
---@field _curr table?
---@field _slot_a table
---@field _slot_b table
---@field _render_tick number?
---@field _view_backing table
---@field _view table
---@field _snakes_backing table
---@field _pickups_backing table
---@field _out_snakes table[]
---@field _out_pickups table[]
---@field _out_snake_count integer
---@field _out_pickup_count integer
local Projection = {}
Projection.__index = Projection

Projection.ERRORS = {
  STALE_SNAPSHOT = "stale_snapshot",
}

local function clamp(value, lower, upper)
  if value < lower then
    return lower
  end
  if value > upper then
    return upper
  end
  return value
end

local function lerp(from_value, to_value, alpha)
  return from_value + (to_value - from_value) * alpha
end

local function lerp_angle(from_rad, to_rad, alpha)
  local delta = (to_rad - from_rad + math.pi) % TWO_PI - math.pi
  return (from_rad + delta * alpha + math.pi) % TWO_PI - math.pi
end

local function new_local_player_record()
  local shop_backing = {}
  local shop_item_backings = {}
  for i = 1, #UPGRADE_KEYS do
    local key = UPGRADE_KEYS[i]
    local item_backing = {}
    shop_item_backings[key] = item_backing
    shop_backing[key] = ReadOnly.wrap(item_backing)
  end
  local backing = {}
  local upgrades_backing = {}
  local modes_backing = {}
  local revive_backing = {}
  local upgrades = ReadOnly.wrap(upgrades_backing)
  local modes = ReadOnly.wrap(modes_backing)
  local revive = ReadOnly.wrap(revive_backing)
  local shop = ReadOnly.wrap(shop_backing)
  backing.upgrades = upgrades
  return {
    backing = backing,
    view = ReadOnly.wrap(backing),
    upgrades_backing = upgrades_backing,
    shop_backing = shop_backing,
    shop_item_backings = shop_item_backings,
    shop = shop,
    revive_backing = revive_backing,
    revive = revive,
    modes_backing = modes_backing,
    modes = modes,
    mode_count = 0,
  }
end

local function clear_local_shop(record)
  record.backing.shop = nil
  for i = 1, #UPGRADE_KEYS do
    local item = record.shop_item_backings[UPGRADE_KEYS[i]]
    item.level = nil
    item.max_level = nil
    item.price_gold_beans = nil
    item.at_max_level = nil
    item.unavailable = nil
  end
end

local function clear_local_revive(record)
  record.backing.revive = nil
  local revive = record.revive_backing
  revive.death_x_m = nil
  revive.death_y_m = nil
  revive.remaining_ticks = nil
  revive.total_ticks = nil
  revive.available_modes = nil
  for i = 1, record.mode_count do
    record.modes_backing[i] = nil
  end
  record.mode_count = 0
end

local function clear_local_player(record)
  local backing = record.backing
  backing.entity_id = nil
  backing.account_id = nil
  backing.gold_beans = nil
  backing.paradise_coins = nil
  backing.lifetime_revive_count = nil
  backing.session_revive_count = nil
  for i = 1, #UPGRADE_KEYS do
    record.upgrades_backing[UPGRADE_KEYS[i]] = nil
  end
  clear_local_shop(record)
  clear_local_revive(record)
end

local function write_local_player(record, source)
  local backing = record.backing
  backing.entity_id = source.entity_id
  backing.account_id = source.account_id
  backing.gold_beans = source.gold_beans
  backing.paradise_coins = source.paradise_coins
  backing.lifetime_revive_count = source.lifetime_revive_count
  backing.session_revive_count = source.session_revive_count

  local upgrades = source.upgrades
  for i = 1, #UPGRADE_KEYS do
    local key = UPGRADE_KEYS[i]
    record.upgrades_backing[key] = upgrades[key]
  end

  local shop = source.shop
  if shop ~= nil then
    for i = 1, #UPGRADE_KEYS do
      local key = UPGRADE_KEYS[i]
      local src = shop[key]
      local dst = record.shop_item_backings[key]
      dst.level = src.level
      dst.max_level = src.max_level
      dst.price_gold_beans = src.price_gold_beans
      dst.at_max_level = src.at_max_level
      dst.unavailable = src.unavailable == true
    end
    backing.shop = record.shop
  else
    clear_local_shop(record)
  end

  local revive = source.revive
  if revive ~= nil then
    local dst_revive = record.revive_backing
    dst_revive.death_x_m = revive.death_x_m
    dst_revive.death_y_m = revive.death_y_m
    dst_revive.remaining_ticks = revive.remaining_ticks
    dst_revive.total_ticks = revive.total_ticks
    local modes = revive.available_modes
    local mode_count = #modes
    for i = 1, mode_count do
      record.modes_backing[i] = modes[i]
    end
    for i = mode_count + 1, record.mode_count do
      record.modes_backing[i] = nil
    end
    record.mode_count = mode_count
    dst_revive.available_modes = record.modes
    backing.revive = record.revive
  else
    clear_local_revive(record)
  end
end

local function new_slot()
  return { tick = 0, seq = 0, snakes = EMPTY, pickups = EMPTY, snake_by_id = {}, pickup_by_id = {} }
end

local function write_slot(slot, message)
  slot.tick = message.tick
  slot.seq = message.seq
  local snakes = message.snakes
  slot.snakes = snakes
  local snake_by_id = slot.snake_by_id
  for id in pairs(snake_by_id) do
    snake_by_id[id] = nil
  end
  for i = 1, #snakes do
    local row = snakes[i]
    snake_by_id[row.entity_id] = row
  end
  local pickups = message.pickups
  slot.pickups = pickups
  local pickup_by_id = slot.pickup_by_id
  for id in pairs(pickup_by_id) do
    pickup_by_id[id] = nil
  end
  for i = 1, #pickups do
    local row = pickups[i]
    pickup_by_id[row.entity_id] = row
  end
end

local function new_snake_out()
  local attr_backing = {}
  local buff_backing = {}
  local seg_views = {}
  local backing = {
    attributes = ReadOnly.wrap(attr_backing),
    buffs = ReadOnly.wrap(buff_backing),
    segments = ReadOnly.wrap(seg_views),
  }
  return {
    backing = backing,
    view = ReadOnly.wrap(backing),
    attr_backing = attr_backing,
    buff_backing = buff_backing,
    seg_backings = {},
    seg_views = seg_views,
    segment_count = 0,
  }
end

local function new_pickup_out()
  local backing = {}
  return { backing = backing, view = ReadOnly.wrap(backing) }
end

local function write_snake(out, to, from, alpha)
  local target = out.backing
  target.entity_id = to.entity_id
  target.kind = to.kind
  target.account_id = to.account_id
  target.color_index = to.color_index
  target.score = to.score
  target.held_skill = to.held_skill
  target.leaving = to.leaving

  local attr = out.attr_backing
  local src_attr = to.attributes
  attr.speed_tier = src_attr.speed_tier
  attr.size_tier = src_attr.size_tier
  attr.magnet_tier = src_attr.magnet_tier

  local buff = out.buff_backing
  local src_buff = to.buffs
  buff.speed_boots_ticks = src_buff.speed_boots_ticks
  buff.giantize_ticks = src_buff.giantize_ticks
  buff.vacuum_ticks = src_buff.vacuum_ticks
  buff.golden_bell_ticks = src_buff.golden_bell_ticks
  buff.protection_ticks = src_buff.protection_ticks
  buff.mud_slowed = src_buff.mud_slowed

  local from_segments = nil
  if from ~= nil and alpha < 1 then
    target.x_m = lerp(from.x_m, to.x_m, alpha)
    target.y_m = lerp(from.y_m, to.y_m, alpha)
    target.heading_rad = lerp_angle(from.heading_rad, to.heading_rad, alpha)
    from_segments = from.segments
  else
    target.x_m = to.x_m
    target.y_m = to.y_m
    target.heading_rad = to.heading_rad
  end

  local segments = to.segments
  local count = #segments
  local seg_backings = out.seg_backings
  local seg_views = out.seg_views
  for i = 1, count do
    local backing = seg_backings[i]
    if backing == nil then
      backing = { x_m = 0, y_m = 0 }
      seg_backings[i] = backing
      seg_views[i] = ReadOnly.wrap(backing)
    end
    local seg = segments[i]
    ---@type any
    local prev_seg = from_segments ~= nil and from_segments[i] or nil
    if prev_seg ~= nil then
      backing.x_m = lerp(prev_seg.x_m, seg.x_m, alpha)
      backing.y_m = lerp(prev_seg.y_m, seg.y_m, alpha)
    else
      backing.x_m = seg.x_m
      backing.y_m = seg.y_m
    end
  end
  for i = count + 1, out.segment_count do
    seg_views[i] = nil
  end
  out.segment_count = count
end

local function write_pickup(out, to, from, alpha)
  local target = out.backing
  target.entity_id = to.entity_id
  target.pickup_kind = to.pickup_kind
  target.pool = to.pool
  target.expires_in_ticks = to.expires_in_ticks
  target.cooldown_entity_id = to.cooldown_entity_id
  target.cooldown_ticks = to.cooldown_ticks
  if from ~= nil and alpha < 1 then
    target.x_m = lerp(from.x_m, to.x_m, alpha)
    target.y_m = lerp(from.y_m, to.y_m, alpha)
  else
    target.x_m = to.x_m
    target.y_m = to.y_m
  end
end

local function update_local_entity_id(self)
  local current = self._curr
  local local_entity_id = nil
  if current ~= nil then
    if self._local_player_present then
      local_entity_id = self._local_player.backing.entity_id
    end
    local account_id = self._local_account_id
    if local_entity_id == nil and account_id ~= nil then
      local snakes = current.snakes
      for i = 1, #snakes do
        local snake = snakes[i]
        if snake.account_id == account_id then
          local_entity_id = snake.entity_id
          break
        end
      end
    end
  end
  self._local_entity_id = local_entity_id
end

function Projection:_push_snapshot(message)
  local current = self._curr
  local target = current == self._slot_a and self._slot_b or self._slot_a
  write_slot(target, message)
  if current == nil then
    self._curr = target
    self._render_tick = message.tick
  else
    self._prev = current
    self._curr = target
    local render_tick = self._render_tick
    if render_tick < current.tick then
      render_tick = current.tick
    elseif render_tick > target.tick then
      render_tick = target.tick
    end
    self._render_tick = render_tick
  end

  local local_player = message.local_player
  if local_player ~= nil then
    write_local_player(self._local_player, local_player)
    self._local_player_present = true
  else
    if self._local_player_present then
      clear_local_player(self._local_player)
    end
    self._local_player_present = false
  end
  update_local_entity_id(self)
end

function Projection:_sample(delta_seconds)
  local current = self._curr
  local view = self._view_backing
  local render_tick = self._render_tick
  local alpha = 1
  if current == nil then
    render_tick = nil
    view.latest_tick = nil
    view.local_entity_id = nil
    view.local_player = nil
  else
    render_tick = render_tick or current.tick
    if type(delta_seconds) == "number"
      and delta_seconds == delta_seconds
      and delta_seconds > 0
      and delta_seconds ~= math.huge
      and render_tick < current.tick
    then
      render_tick = math.min(render_tick + delta_seconds * TICK_RATE, current.tick)
      self._render_tick = render_tick
    end
    local previous = self._prev
    if previous ~= nil and current.tick > previous.tick then
      alpha = clamp((render_tick - previous.tick) / (current.tick - previous.tick), 0, 1)
    end
    view.latest_tick = current.tick
    view.local_entity_id = self._local_entity_id
    view.local_player = self._local_player_present and self._local_player.view or nil
  end
  view.render_tick = render_tick
  view.alpha = alpha

  local previous = current ~= nil and self._prev or nil
  local prev_snakes = previous ~= nil and previous.snake_by_id or nil
  local snakes = current ~= nil and current.snakes or EMPTY
  local snake_count = #snakes
  local out_snakes = self._out_snakes
  local snakes_backing = self._snakes_backing
  for i = 1, snake_count do
    local to = snakes[i]
    local out = out_snakes[i]
    if out == nil then
      out = new_snake_out()
      out_snakes[i] = out
    end
    write_snake(out, to, prev_snakes ~= nil and prev_snakes[to.entity_id] or nil, alpha)
    snakes_backing[i] = out.view
  end
  for i = snake_count + 1, self._out_snake_count do
    snakes_backing[i] = nil
  end
  self._out_snake_count = snake_count

  local prev_pickups = previous ~= nil and previous.pickup_by_id or nil
  local pickups = current ~= nil and current.pickups or EMPTY
  local pickup_count = #pickups
  local out_pickups = self._out_pickups
  local pickups_backing = self._pickups_backing
  for i = 1, pickup_count do
    local to = pickups[i]
    local out = out_pickups[i]
    if out == nil then
      out = new_pickup_out()
      out_pickups[i] = out
    end
    write_pickup(out, to, prev_pickups ~= nil and prev_pickups[to.entity_id] or nil, alpha)
    pickups_backing[i] = out.view
  end
  for i = pickup_count + 1, self._out_pickup_count do
    pickups_backing[i] = nil
  end
  self._out_pickup_count = pickup_count

  ---@type any
  local local_snake = nil
  local local_entity_id = view.local_entity_id
  if local_entity_id ~= nil then
    for i = 1, snake_count do
      if snakes_backing[i].entity_id == local_entity_id then
        local_snake = snakes_backing[i]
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
    self._camera:follow(local_entity_id, local_snake.x_m, local_snake.y_m, size_scale)
  else
    self._camera:lose_target()
  end
  self._camera:advance(delta_seconds)
  return render_tick or 0
end

---@param options table?
---@return ClientArenaProjection
function Projection.new(options)
  options = options or {}
  local snakes_backing = {}
  local pickups_backing = {}
  local view_backing = {
    alpha = 1,
    snakes = ReadOnly.wrap(snakes_backing),
    pickups = ReadOnly.wrap(pickups_backing),
  }
  local self = setmetatable({
    _camera = Camera.new(),
    _latest_seq = nil,
    _latest_tick = nil,
    _local_account_id = options.local_account_id,
    _local_entity_id = nil,
    _local_player = new_local_player_record(),
    _local_player_present = false,
    _prev = nil,
    _curr = nil,
    _slot_a = new_slot(),
    _slot_b = new_slot(),
    _render_tick = nil,
    _view_backing = view_backing,
    _view = ReadOnly.wrap(view_backing),
    _snakes_backing = snakes_backing,
    _pickups_backing = pickups_backing,
    _out_snakes = {},
    _out_pickups = {},
    _out_snake_count = 0,
    _out_pickup_count = 0,
  }, Projection)
  view_backing.camera = self._camera:view()
  self:_sample(0)
  return self
end

---@param message table
function Projection:receive_message(message)
  local normalized, error_code = Protocol.validate_message(message)
  if normalized == nil then
    return false, error_code
  end
  return self:receive_normalized_message(normalized)
end

---@param normalized table 已归一化快照
function Projection:receive_normalized_message(normalized)
  if type(normalized) ~= "table" then
    return false, ERRORS.INVALID_PAYLOAD
  end
  if normalized.channel ~= Protocol.CHANNELS.SNAPSHOT then
    return false, ERRORS.CHANNEL_MISMATCH
  end
  if normalized.type ~= Protocol.MESSAGE_TYPES.SNAPSHOT then
    return false, ERRORS.INVALID_PAYLOAD
  end
  if (self._latest_seq ~= nil and normalized.seq <= self._latest_seq)
    or (self._latest_tick ~= nil and normalized.tick <= self._latest_tick)
  then
    return false, Projection.ERRORS.STALE_SNAPSHOT
  end
  self:_push_snapshot(normalized)
  self._latest_seq = normalized.seq
  self._latest_tick = normalized.tick
  self:_sample(0)
  return true, nil, normalized
end

---@param delta_seconds number
---@return number
function Projection:advance(delta_seconds)
  return self:_sample(delta_seconds)
end

---@return table
function Projection:view()
  return self._view
end

---@param account_id string?
function Projection:set_local_account_id(account_id)
  self._local_account_id = account_id
  update_local_entity_id(self)
  self:_sample(0)
end

return Projection
