-- 拾取物槽位状态：初始化期预分配，按池容量回收复用，不泄露内部可变表。
local Protocol = require("common.protocol.api").Protocol

local MAX_PICKUPS = Protocol.LIMITS.MAX_PICKUPS
local MAX_ENTITY_ID = Protocol.LIMITS.MAX_ENTITY_ID
local NATURAL_POOL = Protocol.PICKUP_POOLS.NATURAL

---@class PickupSlot
---@field in_use boolean
---@field entity_id integer
---@field pickup_kind string?
---@field x_m number
---@field y_m number
---@field pool string?
---@field absorbed_by_entity_id integer

---@class PickupState
---@field slots PickupSlot[]
---@field capacity integer
---@field free_top integer
---@field free_slots integer[]
---@field natural_count integer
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
    }
    free_slots[i] = MAX_PICKUPS - i + 1
  end
  return setmetatable({
    slots = slots,
    capacity = MAX_PICKUPS,
    free_top = MAX_PICKUPS,
    free_slots = free_slots,
    natural_count = 0,
  }, Pickups)
end

---@param state SimulationState
---@param pickup_kind string
---@param x_m number
---@param y_m number
---@param pool string
---@return table?
function Pickups:add(state, pickup_kind, x_m, y_m, pool)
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
  state.next_entity_id = state.next_entity_id + 1
  if pool == NATURAL_POOL then
    self.natural_count = self.natural_count + 1
  end
  return slot
end

---@param entity_id integer
---@return boolean
function Pickups:remove(entity_id)
  for i = 1, self.capacity do
    local slot = self.slots[i]
    if slot ~= nil and slot.in_use and slot.entity_id == entity_id then
      if slot.pool == NATURAL_POOL then
        self.natural_count = self.natural_count - 1
      end
      slot.in_use = false
      slot.entity_id = 0
      slot.pickup_kind = nil
      slot.x_m = 0
      slot.y_m = 0
      slot.pool = nil
      slot.absorbed_by_entity_id = 0
      self.free_top = self.free_top + 1
      self.free_slots[self.free_top] = i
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
      result[result_count] = {
        entity_id = slot.entity_id,
        pickup_kind = slot.pickup_kind,
        x_m = slot.x_m,
        y_m = slot.y_m,
        pool = slot.pool,
      }
    end
  end
  return result
end

return Pickups
