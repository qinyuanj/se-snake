-- 拾取物槽位状态：初始化期预分配，按池容量回收复用，不泄露内部可变表。
local Protocol = require("common.arena_messages.api").Protocol

local MAX_PICKUPS = Protocol.LIMITS.MAX_PICKUPS
local MAX_ENTITY_ID = Protocol.LIMITS.MAX_ENTITY_ID
local NATURAL_POOL = Protocol.PICKUP_POOLS.NATURAL
local DROP_POOL = Protocol.PICKUP_POOLS.DROP

---@class PickupSlot
---@field in_use boolean
---@field entity_id integer
---@field pickup_kind string?
---@field x_m number
---@field y_m number
---@field pool string?
---@field absorbed_by_entity_id integer
---@field expires_in_ticks integer
---@field expires_start_tick integer
---@field cooldown_entity_id integer
---@field cooldown_ticks integer
---@field cooldown_start_tick integer

---@class PickupState
---@field slots PickupSlot[]
---@field capacity integer
---@field free_top integer
---@field free_slots integer[]
---@field natural_count integer
---@field drop_count integer
local Pickups = {}
Pickups.__index = Pickups

---@return PickupState
function Pickups.new()
  local slots = {}
  local free_slots = {}
  for i = 1, MAX_PICKUPS do
    slots[i] = {
      in_use = false,
      entity_id = 0,
      pickup_kind = nil,
      x_m = 0,
      y_m = 0,
      pool = nil,
      absorbed_by_entity_id = 0,
      expires_in_ticks = 0,
      expires_start_tick = 0,
      cooldown_entity_id = 0,
      cooldown_ticks = 0,
      cooldown_start_tick = 0,
    }
    free_slots[i] = MAX_PICKUPS - i + 1
  end
  return setmetatable({
    slots = slots,
    capacity = MAX_PICKUPS,
    free_top = MAX_PICKUPS,
    free_slots = free_slots,
    natural_count = 0,
    drop_count = 0,
  }, Pickups)
end

---@param state SimulationState
---@param pickup_kind string
---@param x_m number
---@param y_m number
---@param pool string
---@param expires_in_ticks integer?
---@param cooldown_entity_id integer?
---@param cooldown_ticks integer?
---@return table?
function Pickups:add(
  state,
  pickup_kind,
  x_m,
  y_m,
  pool,
  expires_in_ticks,
  cooldown_entity_id,
  cooldown_ticks
)
  if self.free_top < 1 or state.next_entity_id > MAX_ENTITY_ID then
    return nil
  end
  local slot_index = self.free_slots[self.free_top]
  if slot_index == nil then
    return nil
  end
  local slot = self.slots[slot_index]
  if slot == nil then
    return nil
  end
  self.free_top = self.free_top - 1
  slot.in_use = true
  slot.entity_id = state.next_entity_id
  slot.pickup_kind = pickup_kind
  slot.x_m = x_m
  slot.y_m = y_m
  slot.pool = pool
  slot.absorbed_by_entity_id = 0
  local lifetime = math.tointeger(expires_in_ticks) or 0
  if lifetime < 0 then
    lifetime = 0
  end
  local cooldown_target = math.tointeger(cooldown_entity_id) or 0
  local cooldown = math.tointeger(cooldown_ticks) or 0
  if cooldown <= 0 then
    cooldown = 0
    cooldown_target = 0
  end
  slot.expires_in_ticks = lifetime
  local start_tick = state.tick or 0
  slot.expires_start_tick = start_tick
  slot.cooldown_entity_id = cooldown_target
  slot.cooldown_ticks = cooldown
  slot.cooldown_start_tick = start_tick
  state.next_entity_id = state.next_entity_id + 1
  if pool == NATURAL_POOL then
    self.natural_count = self.natural_count + 1
  elseif pool == DROP_POOL then
    self.drop_count = self.drop_count + 1
  end
  return slot
end

---@param slot_index integer
---@return boolean
function Pickups:remove_at(slot_index)
  local slot = self.slots[slot_index]
  if slot == nil or not slot.in_use then
    return false
  end
  if slot.pool == NATURAL_POOL then
    self.natural_count = self.natural_count - 1
  elseif slot.pool == DROP_POOL then
    self.drop_count = self.drop_count - 1
  end
  slot.in_use = false
  slot.entity_id = 0
  slot.pickup_kind = nil
  slot.x_m = 0
  slot.y_m = 0
  slot.pool = nil
  slot.absorbed_by_entity_id = 0
  slot.expires_in_ticks = 0
  slot.expires_start_tick = 0
  slot.cooldown_entity_id = 0
  slot.cooldown_ticks = 0
  slot.cooldown_start_tick = 0
  self.free_top = self.free_top + 1
  self.free_slots[self.free_top] = slot_index
  return true
end

---@param entity_id integer
---@return boolean
function Pickups:remove(entity_id)
  for i = 1, self.capacity do
    local slot = self.slots[i]
    if slot ~= nil and slot.in_use and slot.entity_id == entity_id then
      return self:remove_at(i)
    end
  end
  return false
end

---@param pool string
---@return integer?
function Pickups:evict_oldest(pool)
  ---@type integer?
  local oldest_index = nil
  local oldest_id = math.huge
  for i = 1, self.capacity do
    local slot = self.slots[i]
    if slot ~= nil and slot.in_use and slot.pool == pool and slot.entity_id < oldest_id then
      oldest_id = slot.entity_id
      oldest_index = i
    end
  end
  if oldest_index == nil then
    return nil
  end
  local slot_index = oldest_index
  local evicted_slot = self.slots[slot_index]
  if evicted_slot == nil then
    return nil
  end
  local evicted_id = evicted_slot.entity_id
  self:remove_at(slot_index)
  return evicted_id
end

---@param pickup_id integer
---@param entity_id integer
---@param cooldown_ticks integer
---@param start_tick integer?
---@return boolean
function Pickups:apply_cooldown(pickup_id, entity_id, cooldown_ticks, start_tick)
  local ticks = math.tointeger(cooldown_ticks) or 0
  if ticks < 0 then
    ticks = 0
  end
  for i = 1, self.capacity do
    local slot = self.slots[i]
    if slot ~= nil and slot.in_use and slot.entity_id == pickup_id then
      if ticks > 0 then
        slot.cooldown_entity_id = math.tointeger(entity_id) or 0
        slot.cooldown_ticks = ticks
        slot.cooldown_start_tick = start_tick or 0
      else
        slot.cooldown_entity_id = 0
        slot.cooldown_ticks = 0
        slot.cooldown_start_tick = 0
      end
      return true
    end
  end
  return false
end

---@return table[]
function Pickups:snapshot()
  local result = {}
  local result_count = 0
  for i = 1, self.capacity do
    local slot = self.slots[i]
    if slot ~= nil and slot.in_use then
      result_count = result_count + 1
      local entry = {
        entity_id = slot.entity_id,
        pickup_kind = slot.pickup_kind,
        x_m = slot.x_m,
        y_m = slot.y_m,
        pool = slot.pool,
      }
      if slot.pool == DROP_POOL and slot.expires_in_ticks > 0 then
        entry.expires_in_ticks = slot.expires_in_ticks
      end
      if slot.cooldown_entity_id ~= 0 and slot.cooldown_ticks > 0 then
        entry.cooldown_entity_id = slot.cooldown_entity_id
        entry.cooldown_ticks = slot.cooldown_ticks
      end
      result[result_count] = entry
    end
  end
  return result
end

return Pickups
