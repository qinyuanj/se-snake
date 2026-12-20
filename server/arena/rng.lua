-- 确定性伪随机数生成器：相同整数种子得到相同序列，不依赖全局随机状态。
---@class SnakeRng
---@field _state integer
local Rng = {}
Rng.__index = Rng

local UINT32_MASK = 0xffffffff
local UINT32_RANGE = 4294967296.0
local ZERO_SEED_FALLBACK = 0x6d2b79f5
local SHIFT_LEFT_A = 13
local SHIFT_RIGHT = 17
local SHIFT_LEFT_B = 5

---@param seed integer
---@return SnakeRng
function Rng.new(seed)
  if math.type(seed) ~= "integer" then
    error("Rng.new 需要整数种子", 2)
  end
  local state = seed & UINT32_MASK
  if state == 0 then
    state = ZERO_SEED_FALLBACK
  end
  return setmetatable({ _state = state }, Rng)
end

---@return integer
function Rng:next_u32()
  local state = self._state
  state = (state ~ (state << SHIFT_LEFT_A)) & UINT32_MASK
  state = (state ~ (state >> SHIFT_RIGHT)) & UINT32_MASK
  state = (state ~ (state << SHIFT_LEFT_B)) & UINT32_MASK
  self._state = state
  return state
end

---@return number
function Rng:next_unit()
  return self:next_u32() / UINT32_RANGE
end

---@param min_value number
---@param max_value number
---@return number
function Rng:range_float(min_value, max_value)
  return min_value + (max_value - min_value) * self:next_unit()
end

---@param min_value integer
---@param max_value integer
---@return integer
function Rng:range_int(min_value, max_value)
  local span = max_value - min_value + 1
  return min_value + (self:next_u32() % span)
end

return Rng
