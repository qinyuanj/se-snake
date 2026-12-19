---@class Spoke.Heap<T>
---@field count fun(self: Spoke.Heap<T>): integer
---@field insert fun(self: Spoke.Heap<T>, value: T)
---@field peek_min fun(self: Spoke.Heap<T>): T
---@field remove_min fun(self: Spoke.Heap<T>): T
---@field clear fun(self: Spoke.Heap<T>)
---@field rebuild fun(self: Spoke.Heap<T>)

---@class Spoke.HeapClass
local Heap = {}

---@class Spoke.HeapImpl: Spoke.Heap<any>
---@field package _values any[]
---@field package _count integer
---@field private _compare fun(a: any, b: any): integer
local methods = Heap --[[@as table]]
methods.__index = methods

---@generic T
---@param compare fun(a: T, b: T): integer
---@return Spoke.Heap<T>
function Heap.new(compare)
  if type(compare) ~= "function" then
    error("Heap.new expects a comparison function", 2)
  end
  return setmetatable({
    _values = {},
    _count = 0,
    _compare = compare,
  }, methods)
end

function methods:count()
  return self._count
end

---@param index integer
function methods:_heapify_up(index)
  local values = self._values
  local compare = self._compare
  local value = values[index]
  while index > 1 do
    local parent = index >> 1
    local parent_val = values[parent]
    if compare(value, parent_val) >= 0 then
      break
    end
    values[index] = parent_val
    index = parent
  end
  values[index] = value
end

---@param index integer
function methods:_heapify_down(index)
  local values = self._values
  local count = self._count
  local compare = self._compare
  local value = values[index]
  while true do
    local left = index + index
    if left > count then
      break
    end
    local smallest = left
    local smallest_val = values[left]
    local right = left + 1
    if right <= count then
      local right_val = values[right]
      if compare(right_val, smallest_val) < 0 then
        smallest = right
        smallest_val = right_val
      end
    end
    if compare(smallest_val, value) >= 0 then
      break
    end
    values[index] = smallest_val
    index = smallest
  end
  values[index] = value
end

function methods:insert(value)
  local count = self._count + 1
  self._count = count
  local values = self._values
  values[count] = value
  if count > 1 then
    local compare = self._compare
    local index = count
    while index > 1 do
      local parent = index >> 1
      local parent_val = values[parent]
      if compare(value, parent_val) >= 0 then
        break
      end
      values[index] = parent_val
      index = parent
    end
    values[index] = value
  end
end

function methods:peek_min()
  if self._count == 0 then
    error("Heap is empty", 2)
  end
  return self._values[1]
end

function methods:remove_min()
  local count = self._count
  if count == 0 then
    error("Heap is empty", 2)
  end
  local values = self._values
  local minimum = values[1]
  if count == 1 then
    values[1] = nil
    self._count = 0
    return minimum
  end
  local last = values[count]
  values[count] = nil
  count = count - 1
  self._count = count
  local compare = self._compare
  local index = 1
  while true do
    local left = index + index
    if left > count then
      break
    end
    local smallest = left
    local smallest_val = values[left]
    local right = left + 1
    if right <= count then
      local right_val = values[right]
      if compare(right_val, smallest_val) < 0 then
        smallest = right
        smallest_val = right_val
      end
    end
    if compare(smallest_val, last) >= 0 then
      break
    end
    values[index] = smallest_val
    index = smallest
  end
  values[index] = last
  return minimum
end

function methods:clear()
  self._values = {}
  self._count = 0
end

function methods:rebuild()
  for index = self._count >> 1, 1, -1 do
    self:_heapify_down(index)
  end
end

return Heap
