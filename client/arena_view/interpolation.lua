-- 客户端快照插值缓冲：复制权威快照样本并按渲染 tick 线性插值，不修改服务端数据。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local ReadOnly = require("client.arena_view.read_only")

local Config = Kernel.Config
local TWO_PI = math.pi * 2
local TICK_RATE = Config.TICK_RATE
local EMPTY = ReadOnly.wrap({})

---@class ClientArenaInterpolationBuffer
---@field _tick_rate number
---@field _local_account_id string?
---@field _prev table?
---@field _curr table?
---@field _render_tick number?
---@field _sample_backing table
---@field _sample_view table
---@field _snakes_backing table
---@field _pickups_backing table
---@field _revive_backing table
---@field _out_snakes table[]
---@field _out_pickups table[]
---@field _out_revive table[]
---@field _out_local_player table
---@field _out_snake_count integer
---@field _out_pickup_count integer
---@field _out_revive_count integer
local Interpolation = {}
Interpolation.__index = Interpolation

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

function Interpolation.lerp_angle(from_rad, to_rad, alpha)
  local delta = (to_rad - from_rad + math.pi) % TWO_PI - math.pi
  local value = from_rad + delta * alpha
  return (value + math.pi) % TWO_PI - math.pi
end

local function new_snake_record()
  local record = {
    backing = {},
    attr_backing = {},
    buff_backing = {},
    segments_backing = {},
    segments = {},
    segment_count = 0,
  }
  record.view = ReadOnly.wrap(record.backing)
  record.attributes = ReadOnly.wrap(record.attr_backing)
  record.buffs = ReadOnly.wrap(record.buff_backing)
  record.segments_view = ReadOnly.wrap(record.segments_backing)
  record.backing.attributes = record.attributes
  record.backing.buffs = record.buffs
  record.backing.segments = record.segments_view
  return record
end

local function ensure_segment(record, index)
  local segment = record.segments[index]
  if segment == nil then
    local backing = {}
    segment = { backing = backing, view = ReadOnly.wrap(backing) }
    record.segments[index] = segment
  end
  return segment
end

local function new_pickup_record()
  local backing = {}
  return { backing = backing, view = ReadOnly.wrap(backing) }
end

local UPGRADE_KEYS = {}
for _, key in pairs(Protocol.UPGRADES) do
  UPGRADE_KEYS[#UPGRADE_KEYS + 1] = key
end
table.sort(UPGRADE_KEYS)

local function new_local_player_record()
  local shop_backing = {}
  local shop_item_backings = {}
  for i = 1, #UPGRADE_KEYS do
    local key = UPGRADE_KEYS[i]
    local item_backing = {}
    shop_item_backings[key] = item_backing
    shop_backing[key] = ReadOnly.wrap(item_backing)
  end
  local record = {
    backing = {},
    upgrades_backing = {},
    shop_backing = shop_backing,
    shop_item_backings = shop_item_backings,
    revive_backing = {},
    modes_backing = {},
    mode_count = 0,
  }
  record.view = ReadOnly.wrap(record.backing)
  record.upgrades = ReadOnly.wrap(record.upgrades_backing)
  record.shop = ReadOnly.wrap(shop_backing)
  record.revive = ReadOnly.wrap(record.revive_backing)
  record.modes = ReadOnly.wrap(record.modes_backing)
  record.backing.upgrades = record.upgrades
  return record
end

local function new_revive_waiting_record()
  local backing = {}
  return { backing = backing, view = ReadOnly.wrap(backing) }
end

local function write_snake_record(record, source)
  local backing = record.backing
  backing.entity_id = source.entity_id
  backing.kind = source.kind
  backing.account_id = source.account_id
  backing.color_index = source.color_index
  backing.x_m = source.x_m
  backing.y_m = source.y_m
  backing.heading_rad = source.heading_rad
  backing.score = source.score
  backing.held_skill = source.held_skill
  backing.leaving = source.leaving

  local attributes = source.attributes
  record.attr_backing.speed_tier = attributes.speed_tier
  record.attr_backing.size_tier = attributes.size_tier
  record.attr_backing.magnet_tier = attributes.magnet_tier

  local buffs = source.buffs
  record.buff_backing.speed_boots_ticks = buffs.speed_boots_ticks
  record.buff_backing.giantize_ticks = buffs.giantize_ticks
  record.buff_backing.vacuum_ticks = buffs.vacuum_ticks
  record.buff_backing.golden_bell_ticks = buffs.golden_bell_ticks
  record.buff_backing.protection_ticks = buffs.protection_ticks
  record.buff_backing.mud_slowed = buffs.mud_slowed

  local segments = source.segments
  local segment_count = #segments
  for i = 1, segment_count do
    local segment = ensure_segment(record, i)
    segment.backing.x_m = segments[i].x_m
    segment.backing.y_m = segments[i].y_m
    record.segments_backing[i] = segment.view
  end
  for i = segment_count + 1, record.segment_count do
    record.segments_backing[i] = nil
  end
  record.segment_count = segment_count
end

local function write_pickup_record(record, source)
  local backing = record.backing
  backing.entity_id = source.entity_id
  backing.pickup_kind = source.pickup_kind
  backing.x_m = source.x_m
  backing.y_m = source.y_m
  backing.pool = source.pool
  backing.expires_in_ticks = source.expires_in_ticks
  backing.cooldown_entity_id = source.cooldown_entity_id
  backing.cooldown_ticks = source.cooldown_ticks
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
      local src_item = shop[key]
      local dst_item = record.shop_item_backings[key]
      dst_item.level = src_item.level
      dst_item.max_level = src_item.max_level
      dst_item.price_gold_beans = src_item.price_gold_beans
      dst_item.at_max_level = src_item.at_max_level
    end
    backing.shop = record.shop
  else
    backing.shop = nil
  end

  local revive = source.revive
  if revive ~= nil then
    local revive_backing = record.revive_backing
    revive_backing.remaining_ticks = revive.remaining_ticks
    revive_backing.total_ticks = revive.total_ticks
    local modes = revive.available_modes
    local mode_count = #modes
    for i = 1, mode_count do
      record.modes_backing[i] = modes[i]
    end
    for i = mode_count + 1, record.mode_count do
      record.modes_backing[i] = nil
    end
    record.mode_count = mode_count
    revive_backing.available_modes = record.modes
    backing.revive = record.revive
  else
    backing.revive = nil
    record.revive_backing.remaining_ticks = nil
    record.revive_backing.total_ticks = nil
    record.revive_backing.available_modes = nil
    for i = 1, record.mode_count do
      record.modes_backing[i] = nil
    end
    record.mode_count = 0
  end
end

local function copy_local_player_record(destination, source)
  local target = destination.backing
  local origin = source.backing
  target.entity_id = origin.entity_id
  target.account_id = origin.account_id
  target.gold_beans = origin.gold_beans
  target.paradise_coins = origin.paradise_coins
  target.lifetime_revive_count = origin.lifetime_revive_count
  target.session_revive_count = origin.session_revive_count

  for i = 1, #UPGRADE_KEYS do
    local key = UPGRADE_KEYS[i]
    destination.upgrades_backing[key] = source.upgrades_backing[key]
  end

  if origin.shop ~= nil then
    for i = 1, #UPGRADE_KEYS do
      local key = UPGRADE_KEYS[i]
      local src_item = source.shop_item_backings[key]
      local dst_item = destination.shop_item_backings[key]
      dst_item.level = src_item.level
      dst_item.max_level = src_item.max_level
      dst_item.price_gold_beans = src_item.price_gold_beans
      dst_item.at_max_level = src_item.at_max_level
    end
    target.shop = destination.shop
  else
    target.shop = nil
  end

  local source_revive = origin.revive
  if source_revive ~= nil then
    local revive_backing = destination.revive_backing
    revive_backing.remaining_ticks = source.revive_backing.remaining_ticks
    revive_backing.total_ticks = source.revive_backing.total_ticks
    local mode_count = source.mode_count
    for i = 1, mode_count do
      destination.modes_backing[i] = source.modes_backing[i]
    end
    for i = mode_count + 1, destination.mode_count do
      destination.modes_backing[i] = nil
    end
    destination.mode_count = mode_count
    revive_backing.available_modes = destination.modes
    target.revive = destination.revive
  else
    target.revive = nil
    destination.revive_backing.remaining_ticks = nil
    destination.revive_backing.total_ticks = nil
    destination.revive_backing.available_modes = nil
    for i = 1, destination.mode_count do
      destination.modes_backing[i] = nil
    end
    destination.mode_count = 0
  end
end

local function write_revive_waiting_record(record, source)
  local backing = record.backing
  backing.entity_id = source.entity_id
  backing.account_id = source.account_id
  backing.remaining_ticks = source.remaining_ticks
  backing.total_ticks = source.total_ticks
  backing.session_revive_count = source.session_revive_count
  backing.death_x_m = source.death_x_m
  backing.death_y_m = source.death_y_m
end

---@class ClientArenaInterpolationSlot
---@field local_account_id string?
---@field tick integer
---@field seq integer
---@field snake_count integer
---@field snakes table[]
---@field snake_by_id table<any, table>
---@field pickup_count integer
---@field pickups table[]
---@field pickup_by_id table<any, table>
---@field revive_count integer
---@field revive_waiting table[]
---@field local_entity_id integer?
---@field local_player table
---@field local_player_present boolean
local Slot = {}
Slot.__index = Slot

---@param local_account_id string?
---@return ClientArenaInterpolationSlot
function Slot.new(local_account_id)
  return setmetatable({
    local_account_id = local_account_id,
    tick = nil,
    seq = nil,
    snake_count = 0,
    snakes = {},
    snake_by_id = {},
    pickup_count = 0,
    pickups = {},
    pickup_by_id = {},
    revive_count = 0,
    revive_waiting = {},
    local_entity_id = nil,
    local_player = new_local_player_record(),
    local_player_present = false,
  }, Slot)
end

---@param slot ClientArenaInterpolationSlot
local function update_slot_local_entity_id(slot)
  local local_entity_id = nil
  if slot.local_player_present then
    local_entity_id = slot.local_player.backing.entity_id
  end
  if local_entity_id == nil and slot.local_account_id ~= nil then
    for i = 1, slot.snake_count do
      local snake = slot.snakes[i]
      if snake ~= nil then
        local backing = snake.backing
        if backing.account_id == slot.local_account_id then
          local_entity_id = backing.entity_id
          break
        end
      end
    end
  end
  slot.local_entity_id = local_entity_id
end

---@param message table
function Slot:write_snapshot(message)
  self.tick = message.tick
  self.seq = message.seq
  for entity_id in pairs(self.snake_by_id) do
    self.snake_by_id[entity_id] = nil
  end
  for entity_id in pairs(self.pickup_by_id) do
    self.pickup_by_id[entity_id] = nil
  end
  self.snake_count = 0
  self.pickup_count = 0
  self.revive_count = 0
  self.local_player_present = false
  self.local_player.backing.revive = nil

  local snakes = message.snakes
  for i = 1, #snakes do
    local source = snakes[i]
    local record = self.snakes[i]
    if record == nil then
      record = new_snake_record()
      self.snakes[i] = record
    end
    write_snake_record(record, source)
    self.snake_by_id[source.entity_id] = record
    self.snake_count = i
  end

  local pickups = message.pickups
  for i = 1, #pickups do
    local source = pickups[i]
    local record = self.pickups[i]
    if record == nil then
      record = new_pickup_record()
      self.pickups[i] = record
    end
    write_pickup_record(record, source)
    self.pickup_by_id[source.entity_id] = record
    self.pickup_count = i
  end

  local revive_waiting = message.revive_waiting or EMPTY
  for i = 1, #revive_waiting do
    local source = revive_waiting[i]
    local record = self.revive_waiting[i]
    if record == nil then
      record = new_revive_waiting_record()
      self.revive_waiting[i] = record
    end
    write_revive_waiting_record(record, source)
    self.revive_count = i
  end

  local local_player = message.local_player
  if local_player ~= nil then
    self.local_player_present = true
    write_local_player(self.local_player, local_player)
  end

  update_slot_local_entity_id(self)
end

local function write_interpolated_snake(destination, current, previous, alpha)
  local target = destination.backing
  local from = previous ~= nil and previous.backing or nil
  local to = current.backing
  target.entity_id = to.entity_id
  target.kind = to.kind
  target.account_id = to.account_id
  target.color_index = to.color_index
  target.score = to.score
  target.held_skill = to.held_skill
  target.leaving = to.leaving
  destination.attr_backing.speed_tier = current.attr_backing.speed_tier
  destination.attr_backing.size_tier = current.attr_backing.size_tier
  destination.attr_backing.magnet_tier = current.attr_backing.magnet_tier
  destination.buff_backing.speed_boots_ticks = current.buff_backing.speed_boots_ticks
  destination.buff_backing.giantize_ticks = current.buff_backing.giantize_ticks
  destination.buff_backing.vacuum_ticks = current.buff_backing.vacuum_ticks
  destination.buff_backing.golden_bell_ticks = current.buff_backing.golden_bell_ticks
  destination.buff_backing.protection_ticks = current.buff_backing.protection_ticks
  destination.buff_backing.mud_slowed = current.buff_backing.mud_slowed

  if from ~= nil and alpha < 1 then
    target.x_m = lerp(from.x_m, to.x_m, alpha)
    target.y_m = lerp(from.y_m, to.y_m, alpha)
    target.heading_rad = Interpolation.lerp_angle(from.heading_rad, to.heading_rad, alpha)
  else
    target.x_m = to.x_m
    target.y_m = to.y_m
    target.heading_rad = to.heading_rad
  end

  local segment_count = current.segment_count
  for i = 1, segment_count do
    local segment = ensure_segment(destination, i)
    local to_segment = current.segments[i].backing
    if from ~= nil and alpha < 1 and i <= previous.segment_count then
      local from_segment = previous.segments[i].backing
      segment.backing.x_m = lerp(from_segment.x_m, to_segment.x_m, alpha)
      segment.backing.y_m = lerp(from_segment.y_m, to_segment.y_m, alpha)
    else
      segment.backing.x_m = to_segment.x_m
      segment.backing.y_m = to_segment.y_m
    end
    destination.segments_backing[i] = segment.view
  end
  for i = segment_count + 1, destination.segment_count do
    destination.segments_backing[i] = nil
  end
  destination.segment_count = segment_count
end

local function write_interpolated_pickup(destination, current, previous, alpha)
  local target = destination.backing
  local source = current.backing
  target.entity_id = source.entity_id
  target.pickup_kind = source.pickup_kind
  target.pool = source.pool
  target.expires_in_ticks = source.expires_in_ticks
  target.cooldown_entity_id = source.cooldown_entity_id
  target.cooldown_ticks = source.cooldown_ticks
  if previous ~= nil and alpha < 1 then
    target.x_m = lerp(previous.backing.x_m, source.x_m, alpha)
    target.y_m = lerp(previous.backing.y_m, source.y_m, alpha)
  else
    target.x_m = source.x_m
    target.y_m = source.y_m
  end
end

---@param options table?
---@return ClientArenaInterpolationBuffer
function Interpolation.new(options)
  options = options or {}
  local sample_backing = {}
  local snakes_backing = {}
  local pickups_backing = {}
  local revive_backing = {}
  sample_backing.snakes = ReadOnly.wrap(snakes_backing)
  sample_backing.pickups = ReadOnly.wrap(pickups_backing)
  sample_backing.revive_waiting = ReadOnly.wrap(revive_backing)
  return setmetatable({
    _tick_rate = options.tick_rate or TICK_RATE,
    _local_account_id = options.local_account_id,
    _prev = nil,
    _curr = nil,
    _render_tick = nil,
    _sample_backing = sample_backing,
    _sample_view = ReadOnly.wrap(sample_backing),
    _snakes_backing = snakes_backing,
    _pickups_backing = pickups_backing,
    _revive_backing = revive_backing,
    _out_snakes = {},
    _out_pickups = {},
    _out_revive = {},
    _out_local_player = new_local_player_record(),
    _out_snake_count = 0,
    _out_pickup_count = 0,
    _out_revive_count = 0,
  }, Interpolation)
end

-- 仅消费经 Protocol 校验的权威快照；外部消息应先经过 Projection 门面校验。
---@param message table
function Interpolation:push(message)
  local current = self._curr
  if current == nil then
    local first = Slot.new(self._local_account_id)
    first:write_snapshot(message)
    self._curr = first
    self._render_tick = message.tick
    return
  end

  local target = self._prev
  if target == nil then
    target = Slot.new(self._local_account_id)
  end
  target:write_snapshot(message)
  self._prev = current
  self._curr = target
  local render_tick = self._render_tick
  if render_tick == nil or render_tick < current.tick then
    render_tick = current.tick
  elseif render_tick > target.tick then
    render_tick = target.tick
  end
  self._render_tick = render_tick
end

---@param delta_seconds number
---@return number
function Interpolation:advance(delta_seconds)
  local current = self._curr
  local render_tick = self._render_tick
  if current == nil or render_tick == nil then
    return 0
  end
  if type(delta_seconds) ~= "number"
    or delta_seconds ~= delta_seconds
    or delta_seconds <= 0
    or delta_seconds == math.huge
  then
    return render_tick
  end
  render_tick = clamp(
    render_tick + delta_seconds * self._tick_rate,
    render_tick,
    current.tick
  )
  self._render_tick = render_tick
  return render_tick
end

---@param account_id string?
function Interpolation:set_local_account_id(account_id)
  self._local_account_id = account_id
  if self._prev ~= nil then
    self._prev.local_account_id = account_id
    update_slot_local_entity_id(self._prev)
  end
  if self._curr ~= nil then
    self._curr.local_account_id = account_id
    update_slot_local_entity_id(self._curr)
  end
end

function Interpolation:latest_seq()
  local current = self._curr
  if current == nil then
    return nil
  end
  return current.seq
end

function Interpolation:latest_tick()
  local current = self._curr
  if current == nil then
    return nil
  end
  return current.tick
end

function Interpolation:render_tick()
  return self._render_tick
end

---@return table
function Interpolation:sample()
  local current = self._curr
  local output = self._sample_backing
  if current == nil then
    output.latest_tick = nil
    output.render_tick = nil
    output.alpha = 1
    output.local_entity_id = nil
    output.local_player = nil
    for i = 1, self._out_snake_count do
      self._snakes_backing[i] = nil
    end
    for i = 1, self._out_pickup_count do
      self._pickups_backing[i] = nil
    end
    for i = 1, self._out_revive_count do
      self._revive_backing[i] = nil
    end
    self._out_snake_count = 0
    self._out_pickup_count = 0
    self._out_revive_count = 0
    return self._sample_view
  end

  local previous = self._prev
  local alpha = 1
  local render_tick = self._render_tick or current.tick
  if previous ~= nil and current.tick > previous.tick then
    alpha = clamp((render_tick - previous.tick) / (current.tick - previous.tick), 0, 1)
  end
  output.latest_tick = current.tick
  output.render_tick = render_tick
  output.alpha = alpha
  output.local_entity_id = current.local_entity_id

  for i = 1, current.snake_count do
    local current_snake = current.snakes[i]
    local output_snake = self._out_snakes[i]
    if output_snake == nil then
      output_snake = new_snake_record()
      self._out_snakes[i] = output_snake
    end
    local previous_snake = nil
    if previous ~= nil then
      previous_snake = previous.snake_by_id[current_snake.backing.entity_id]
    end
    write_interpolated_snake(output_snake, current_snake, previous_snake, alpha)
    self._snakes_backing[i] = output_snake.view
  end
  for i = current.snake_count + 1, self._out_snake_count do
    self._snakes_backing[i] = nil
  end
  self._out_snake_count = current.snake_count

  for i = 1, current.pickup_count do
    local current_pickup = current.pickups[i]
    local output_pickup = self._out_pickups[i]
    if output_pickup == nil then
      output_pickup = new_pickup_record()
      self._out_pickups[i] = output_pickup
    end
    local previous_pickup = nil
    if previous ~= nil then
      previous_pickup = previous.pickup_by_id[current_pickup.backing.entity_id]
    end
    write_interpolated_pickup(output_pickup, current_pickup, previous_pickup, alpha)
    self._pickups_backing[i] = output_pickup.view
  end
  for i = current.pickup_count + 1, self._out_pickup_count do
    self._pickups_backing[i] = nil
  end
  self._out_pickup_count = current.pickup_count

  if current.local_player_present then
    copy_local_player_record(self._out_local_player, current.local_player)
    output.local_player = self._out_local_player.view
  else
    output.local_player = nil
  end

  for i = 1, current.revive_count do
    local output_record = self._out_revive[i]
    if output_record == nil then
      output_record = new_revive_waiting_record()
      self._out_revive[i] = output_record
    end
    write_revive_waiting_record(output_record, current.revive_waiting[i].backing)
    self._revive_backing[i] = output_record.view
  end
  for i = current.revive_count + 1, self._out_revive_count do
    self._revive_backing[i] = nil
  end
  self._out_revive_count = current.revive_count

  return self._sample_view
end

return Interpolation
