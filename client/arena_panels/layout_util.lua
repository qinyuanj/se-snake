-- 客户端 UI 布局公共计算：分辨率校验、四舍五入与缩放字号统一收敛，避免面板各自复制。
local LayoutUtil = {}

---@param value any
---@return boolean
function LayoutUtil.valid_resolution(value)
  return type(value) == "number"
    and value == value
    and value > 0
    and value ~= math.huge
end

---@param value number
---@return number
function LayoutUtil.round(value)
  return math.floor(value + 0.5)
end

---@param base_size number
---@param scale number
---@param min_font_size integer
---@return integer
function LayoutUtil.scaled_font(base_size, scale, min_font_size)
  local size = math.floor(base_size * scale + 0.5)
  if size < min_font_size then
    return min_font_size
  end
  return size
end

---@param value number
---@return integer
function LayoutUtil.round4(value)
  return math.floor(value / 4 + 0.5) * 4
end

---@param value number
---@return integer
function LayoutUtil.floor4(value)
  return math.floor(value / 4) * 4
end

return LayoutUtil
