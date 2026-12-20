-- 领域事件的预分配队列：事件字段与 common.arena_messages 的 EVENT_SCHEMA 对齐。
local Protocol = require("common.arena_messages.api").Protocol

local Events = {}
---@class SnakeEventQueue
---@field _slots table[]
---@field _capacity integer
---@field _count integer
local EventQueue = {}
EventQueue.__index = EventQueue

local VALID_EVENT_TYPES = {}
for _, event_type in pairs(Protocol.EVENT_TYPES) do
  VALID_EVENT_TYPES[event_type] = true
end

local EVENT_FIELDS = {
  "event_type",
  "tick",
  "entity_id",
  "kind",
  "account_id",
  "color_index",
  "x_m",
  "y_m",
  "heading_rad",
  "protection_ticks",
  "pickup_id",
  "pickup_kind",
  "score_delta",
  "stat_pickup_count",
  "skill",
  "target_x_m",
  "target_y_m",
  "radius_m",
  "duration_ticks",
  "length_m",
  "width_m",
  "victim_id",
  "cause",
  "killer_id",
  "source_entity_id",
  "mode",
  "score",
  "session_revive_count",
  "lifetime_revive_count",
  "request_id",
  "product",
  "ok",
  "reason",
  "level",
  "max_level",
  "board",
  "delta",
  "action",
  "value",
  "text",
}

local function clear_slot(slot)
  for i = 1, #EVENT_FIELDS do
    slot[EVENT_FIELDS[i]] = nil
  end
end

-- 仅构建事件表；字段 schema 由 common.arena_messages 编码边界最终校验。
---@param event_type string
---@param tick integer
---@param fields table?
---@return table?, string?
function Events.build(event_type, tick, fields)
  if not VALID_EVENT_TYPES[event_type] then
    return nil, Protocol.ERRORS.INVALID_FIELD
  end
  if math.type(tick) ~= "integer" or tick < 0 or tick > Protocol.LIMITS.MAX_TICK then
    return nil, Protocol.ERRORS.INVALID_FIELD
  end
  if fields ~= nil and type(fields) ~= "table" then
    return nil, Protocol.ERRORS.INVALID_FIELD
  end
  local event = {
    event_type = event_type,
    tick = tick,
  }
  if fields ~= nil then
    for key, value in pairs(fields) do
      if key == "event_type" or key == "tick" then
        return nil, Protocol.ERRORS.INVALID_FIELD
      end
      event[key] = value
    end
  end
  return event
end

---@param capacity integer?
---@return SnakeEventQueue
function Events.new_queue(capacity)
  local max_events = capacity or Protocol.LIMITS.MAX_EVENTS
  local slots = {}
  for i = 1, max_events do
    local slot = {}
    for j = 1, #EVENT_FIELDS do
      slot[EVENT_FIELDS[j]] = false
    end
    slots[i] = slot
  end
  return setmetatable({
    _slots = slots,
    _capacity = max_events,
    _count = 0,
  }, EventQueue)
end

---@param queue SnakeEventQueue
---@param event_type string
---@param tick integer
---@return table?
function Events.push(queue, event_type, tick)
  if queue._count >= queue._capacity then
    return nil
  end
  local slot = queue._slots[queue._count + 1]
  if slot == nil then
    return nil
  end
  clear_slot(slot)
  slot.event_type = event_type
  slot.tick = tick
  queue._count = queue._count + 1
  return slot
end

---@param queue SnakeEventQueue
---@return table[]
function Events.drain(queue)
  local result = {}
  for i = 1, queue._count do
    local source = queue._slots[i]
    if source == nil then
      source = {}
    end
    local copy = {}
    for j = 1, #EVENT_FIELDS do
      local key = EVENT_FIELDS[j]
      local value = source[key]
      if value ~= nil then
        copy[key] = value
      end
    end
    result[i] = copy
  end
  queue._count = 0
  return result
end

return Events
