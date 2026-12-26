-- 可编排随机源替身：支持定序记录、绝对值脚本与队列脚本三种模式（零业务依赖）。
local FakeRng = {}
FakeRng.__index = FakeRng

local function check_range(value, lo, hi, label)
  if value < lo or value > hi then error(label .. tostring(value), 3) end
end

function FakeRng.new(opts)
  opts = opts or {}
  local ud = opts.unit_default
  if ud == nil then ud = 0.5 end
  return setmetatable({
    _int_values = opts.int_values or {}, _int_default = opts.int_default, _int_index = 0,
    _unit_values = opts.unit_values or {}, _unit_default = ud, _unit_index = 0, int_calls = {}, float_calls = {},
  }, FakeRng)
end

function FakeRng:range_int(min_value, max_value)
  self._int_index = self._int_index + 1
  local value = self._int_values[self._int_index]
  if value == nil then value = self._int_default end
  if value == nil then error("FakeRng 缺少第 " .. tostring(self._int_index) .. " 个整数随机值", 2) end
  check_range(value, min_value, max_value, "FakeRng 整数随机值越界: ")
  self.int_calls[self._int_index] = { min_value = min_value, max_value = max_value }
  return value
end

function FakeRng:range_float(min_value, max_value)
  self._unit_index = self._unit_index + 1
  local unit = self._unit_values[self._unit_index]
  if unit == nil then unit = self._unit_default end
  self.float_calls[self._unit_index] = { min_value = min_value, max_value = max_value, unit = unit }
  return min_value + (max_value - min_value) * unit
end

--- 绝对坐标脚本 RNG：浮点耗尽回退中点，整数耗尽回退下界。
function FakeRng.exact(float_values, int_values)
  local float_index, int_index, rng = 0, 0, {}
  float_values = float_values or {}

  function rng.range_float(_, lo, hi)
    float_index = float_index + 1
    local v = float_values[float_index]
    if v == nil then v = (lo + hi) / 2 end
    check_range(v, lo - 1e-9, hi + 1e-9, "FakeRng.exact 浮点值越界: ")
    return v
  end

  function rng.range_int(_, lo, hi)
    int_index = int_index + 1
    local v = (int_values and int_values[int_index]) or lo
    check_range(v, lo, hi, "FakeRng.exact 整数值越界: ")
    return v
  end

  return rng
end

local ScriptedRng = {}
ScriptedRng.__index = ScriptedRng

function ScriptedRng:push_float(unit)
  self.floats[#self.floats + 1] = unit
  return self
end

function ScriptedRng:push_int(value)
  self.ints[#self.ints + 1] = value
  return self
end

function ScriptedRng:range_float(lo, hi)
  return lo + (hi - lo) * (#self.floats > 0 and table.remove(self.floats, 1) or self.float_default)
end

function ScriptedRng:range_int(lo, hi)
  local v = #self.ints > 0 and table.remove(self.ints, 1) or self.int_default
  if self.clamp_int then return math.max(lo, math.min(hi, v)) end
  return v
end

--- 队列式脚本 RNG：支持按需 push_float/push_int 及可选整数钳制。
function FakeRng.scripted(opts)
  opts = opts or {}
  local fd, id = opts.float_default, opts.int_default
  if fd == nil then fd = 0.005 end
  if id == nil then id = 1 end
  return setmetatable({
    floats = opts.floats or {}, ints = opts.ints or {}, float_default = fd, int_default = id,
    clamp_int = opts.clamp_int == true,
  }, ScriptedRng)
end

return FakeRng
