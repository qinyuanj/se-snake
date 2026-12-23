local Computation = require("common.packages.spoke.reactive.computation")
local Trigger = require("common.packages.spoke.reactive.trigger")
local EffectBuilder = require("common.packages.spoke.reactive.effect_builder")

local MemoBuilder = EffectBuilder.MemoBuilder

local collect_triggers = Computation._collect_triggers

---@alias Spoke.MemoSelector<T> fun(s: Spoke.MemoBuilder): T

---@class Spoke.Memo<T>: Spoke.Computation, Spoke.Signal<T>
---@field now fun(self: Spoke.Memo<T>): T
---@field subscribe fun(self: Spoke.Memo<T>, fn: fun(value: T)): Spoke.SpokeHandle
---@field unsubscribe fun(self: Spoke.Memo<T>, fn: fun(value: T))

---@class Spoke.MemoClass
local Memo = Computation.extend("Memo", {
  ---@param self Spoke.MemoImpl
  ---@param selector? Spoke.MemoSelector<any>
  ---@param ... Spoke.TriggerList
  constructor = function(self, selector, ...)
    if selector ~= nil and type(selector) ~= "function" then
      error("Memo selector must be a function", 2)
    end
    local triggers = collect_triggers(...)
    Computation.constructor(self, triggers)
    self._selector = selector
  end,

  ---@param self Spoke.MemoImpl
  ---@param s Spoke.MemoBuilder
  on_run = function(self, s)
    local selector = self._selector
    if selector == nil then
      return
    end
    local next_value = selector(s)
    if self._value ~= next_value then
      self._value = next_value
      local trigger = self._trigger
      if trigger ~= nil then
        trigger:invoke(next_value)
      end
    end
  end,
})

local raw_new = (Memo --[[@as table]]).new

---@generic T
---@overload fun(name: string, selector: Spoke.MemoSelector<T>, ...: Spoke.TriggerList): Spoke.Memo<T>
---@overload fun(selector: Spoke.MemoSelector<T>, ...: Spoke.TriggerList): Spoke.Memo<T>
---@overload fun(name: string, selector: nil, ...: Spoke.TriggerList): Spoke.Memo<nil>
---@overload fun(selector?: nil, ...: Spoke.TriggerList): Spoke.Memo<nil>
---@param ... any
---@return Spoke.Memo<any>
function Memo.new(...)
  return raw_new(...)
end

---@class Spoke.MemoImpl: Spoke.Memo<any>
---@field package _selector Spoke.MemoSelector<any>?
---@field package _value any
---@field package _trigger Spoke.Trigger<any>?
local methods = Memo --[[@as table]]

function methods._make_tick_builder(epoch, frame, reuse)
  return MemoBuilder.for_tick(epoch, frame, epoch._tracker, reuse)
end

function methods:now()
  return self._value
end

function methods:subscribe(fn)
  if type(fn) ~= "function" then
    error("Trigger.subscribe expects a function", 2)
  end
  local trigger = self._trigger
  if trigger == nil then
    trigger = Trigger.new()
    self._trigger = trigger
  end
  return trigger:subscribe(fn)
end

function methods:unsubscribe(fn)
  if type(fn) ~= "function" then
    error("Trigger.unsubscribe expects a function", 2)
  end
  local trigger = self._trigger
  if trigger ~= nil then
    trigger:unsubscribe(fn)
  end
end

return Memo
