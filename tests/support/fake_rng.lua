-- 可编排的随机源替身：记录调用参数，供自然刷新池测试隔离真实随机序列。
local FakeRng = {}
FakeRng.__index = FakeRng

---@param options { int_values: integer[]?, int_default: integer?, unit_values: number[]?, unit_default: number? }?
---@return table
function FakeRng.new(options)
  options = options or {}
  return setmetatable({
    _int_values = options.int_values or {},
    _int_default = options.int_default,
    _int_index = 0,
    _unit_values = options.unit_values or {},
    _unit_default = options.unit_default or 0.5,
    _unit_index = 0,
    int_calls = {},
    float_calls = {},
  }, FakeRng)
end

---@param min_value integer
---@param max_value integer
---@return integer
function FakeRng:range_int(min_value, max_value)
  self._int_index = self._int_index + 1
  local value = self._int_values[self._int_index]
  if value == nil then
    value = self._int_default
  end
  if value == nil then
    error("FakeRng 缺少第 " .. tostring(self._int_index) .. " 个整数随机值", 2)
  end
  if value < min_value or value > max_value then
    error("FakeRng 整数随机值越界: " .. tostring(value), 2)
  end
  self.int_calls[self._int_index] = { min_value = min_value, max_value = max_value }
  return value
end

---@param min_value number
---@param max_value number
---@return number
function FakeRng:range_float(min_value, max_value)
  self._unit_index = self._unit_index + 1
  local unit = self._unit_values[self._unit_index]
  if unit == nil then
    unit = self._unit_default
  end
  self.float_calls[self._unit_index] = {
    min_value = min_value,
    max_value = max_value,
    unit = unit,
  }
  return min_value + (max_value - min_value) * unit
end

return FakeRng
