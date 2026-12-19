local SpokeHandle = require("common.packages.spoke.runtime.spoke_handle")
local SpokeError = require("common.packages.spoke.runtime.spoke_error")
local SpokeRuntime = require("common.packages.spoke.runtime.spoke_runtime")

---@class Spoke.Subscribable<T>
---@field subscribe fun(self: any, fn: fun(value: T)): Spoke.SpokeHandle

---@class Spoke.Signal<T>: Spoke.Subscribable<T>
---@field now fun(self: any): T
---@field unsubscribe fun(self: any, fn: fun(value: T))

---@alias Spoke.TriggerList Spoke.Subscribable<any> | Spoke.Subscribable<any>[]

---@class Spoke.TriggerSubscription<T>
---@field id integer
---@field fn (fun(value: T))?

---@class Spoke.Trigger<T>: Spoke.Subscribable<T>
---@field name string?
---@field subscribe fun(self: Spoke.Trigger<T>, fn: fun(value: T)): Spoke.SpokeHandle
---@field unsubscribe fun(self: Spoke.Trigger<T>, fn: fun(value: T))
---@field invoke fun(self: Spoke.Trigger<T>, payload?: T)

---@class Spoke.TriggerClass
local Trigger = {}

---@class Spoke.TriggerImpl: Spoke.Trigger<any>
---@field private _subs Spoke.TriggerSubscription<any>[]
---@field private _dead_count integer
---@field private _id_count integer
---@field private _events table<integer, any>
---@field private _event_head integer
---@field private _event_tail integer
---@field private _is_flushing boolean
---@field private _dispatch_list table<integer, (fun(value: any))?>?
---@field private _unsub_fn (fun(id: any))?
local methods = Trigger --[[@as table]]
methods.__index = methods

---@param name? string
---@return Spoke.Trigger<any>
function Trigger.new(name)
  return setmetatable({
    name = name,
    _subs = {},
    _dead_count = 0,
    _id_count = 0,
    _event_head = 1,
    _event_tail = 0,
    _is_flushing = false,
  }, methods)
end

---@param subs Spoke.TriggerSubscription<any>[]
---@param dead_count integer
---@return integer
local function compact_in_place(subs, dead_count)
  local n = #subs
  if dead_count * 2 <= n then
    return dead_count
  end
  local write = 0
  for read = 1, n do
    if subs[read].fn ~= nil then
      write = write + 1
      subs[write] = subs[read]
    end
  end
  for index = write + 1, n do
    subs[index] = nil
  end
  return 0
end

---@param fn fun(value: any)
---@return Spoke.SpokeHandle
function methods:_subscribe(fn)
  if type(fn) ~= "function" then
    error("Trigger.subscribe expects a function", 2)
  end
  local subs = self._subs
  local dead = self._dead_count
  if dead > 0 then
    self._dead_count = compact_in_place(subs, dead)
  end
  local id = self._id_count
  self._id_count = id + 1
  subs[#subs + 1] = { id = id, fn = fn }
  local unsub_fn = self._unsub_fn
  if unsub_fn == nil then
    local trigger = self
    unsub_fn = function(sub_id)
      trigger:_unsub_by_id(sub_id)
    end
    self._unsub_fn = unsub_fn
  end
  return SpokeHandle.of(id, unsub_fn)
end

function methods:subscribe(fn)
  return self:_subscribe(fn)
end

---@param id integer
function methods:_unsub_by_id(id)
  local subs = self._subs
  local lo, hi = 1, #subs
  while lo <= hi do
    local mid = (lo + hi) // 2
    local sub = subs[mid]
    ---@cast sub -nil
    if sub.id < id then
      lo = mid + 1
    elseif sub.id > id then
      hi = mid - 1
    else
      if sub.fn == nil then
        return
      end
      sub.fn = nil
      self._dead_count = self._dead_count + 1
      return
    end
  end
end

---@param fn fun(value: any)
function methods:_unsub_by_fn(fn)
  local subs = self._subs
  local dead = self._dead_count
  for index = 1, #subs do
    local sub = subs[index]
    if sub.fn == fn then
      sub.fn = nil
      dead = dead + 1
    end
  end
  self._dead_count = dead
end

function methods:unsubscribe(fn)
  if type(fn) ~= "function" then
    error("Trigger.unsubscribe expects a function", 2)
  end
  self:_unsub_by_fn(fn)
end

---@param payload any
function methods:_dispatch(payload)
  local subs = self._subs
  local sub_count = #subs
  if sub_count == 0 then
    return
  end
  if sub_count == 1 then
    local fn = subs[1].fn
    if fn ~= nil then
      local ok, err = pcall(fn, payload)
      if not ok then
        local log_ok, log_err = pcall(SpokeError.log, "Trigger subscriber error", err)
        if not log_ok then
          self._is_flushing = false
          SpokeRuntime._hold_count = SpokeRuntime._hold_count - 1
          error(log_err, 0)
        end
      end
    end
    return
  end
  local dispatch_list = self._dispatch_list
  if dispatch_list == nil then
    dispatch_list = {}
    self._dispatch_list = dispatch_list
  end
  local count = 0
  for index = 1, sub_count do
    local fn = subs[index].fn
    if fn ~= nil then
      count = count + 1
      dispatch_list[count] = fn
    end
  end
  for index = 1, count do
    local fn = dispatch_list[index]
    dispatch_list[index] = nil
    local ok, err = pcall(fn, payload)
    if not ok then
      local log_ok, log_err = pcall(SpokeError.log, "Trigger subscriber error", err)
      if not log_ok then
        for clear = index + 1, count do
          dispatch_list[clear] = nil
        end
        self._is_flushing = false
        SpokeRuntime._hold_count = SpokeRuntime._hold_count - 1
        error(log_err, 0)
      end
    end
  end
end

function methods:_drain()
  local events = self._events
  while self._event_head <= self._event_tail do
    local head = self._event_head
    local payload = events[head]
    events[head] = nil
    self._event_head = head + 1
    self:_dispatch(payload)
  end
  self._event_head = 1
  self._event_tail = 0
end

function methods:invoke(payload)
  if self._is_flushing then
    local events = self._events
    if events == nil then
      events = {}
      self._events = events
    end
    local tail = self._event_tail + 1
    self._event_tail = tail
    events[tail] = payload
    return
  end
  SpokeRuntime._hold_count = SpokeRuntime._hold_count + 1
  self._is_flushing = true
  self:_dispatch(payload)
  if self._event_head <= self._event_tail then
    self:_drain()
  end
  self._is_flushing = false
  local dead = self._dead_count
  if dead > 0 then
    self._dead_count = compact_in_place(self._subs, dead)
  end
  local hold = SpokeRuntime._hold_count - 1
  SpokeRuntime._hold_count = hold
  if hold == 0 and SpokeRuntime._scheduled_trees._count > 0 then
    SpokeRuntime.try_flush()
  end
end

return Trigger
