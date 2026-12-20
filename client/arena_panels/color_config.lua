-- 进房选色面板配置：12 色主题映射与展示文案；数量真源复用 Kernel.Config.PALETTE.COLOR_COUNT。
local Kernel = require("common.arena_rules.api")
local VisualFeedback = require("client.arena_view.api")

local COLOR_COUNT = Kernel.Config.PALETTE.COLOR_COUNT
local SHARED_PALETTE = VisualFeedback.Config.PALETTE

local ColorConfig = {}

---@class ClientColorPaletteDef
---@field label string
---@field r integer
---@field g integer
---@field b integer

ColorConfig.COLOR_COUNT = COLOR_COUNT
ColorConfig.TITLE = "选择蛇体配色"
ColorConfig.HINT = "选好配色后由服务端确认入场，同一会话复活沿用所选配色"
ColorConfig.STATUS_PROMPT = "请选择蛇体配色"
ColorConfig.STATUS_PENDING = "已提交配色，等待服务端确认"
ColorConfig.EMPTY_TEXT = ""

---@type ClientColorPaletteDef[]
ColorConfig.COLORS = {}

if #SHARED_PALETTE ~= COLOR_COUNT then
  error("共享配色数量必须与 Config.PALETTE.COLOR_COUNT 一致", 2)
end

local seen_rgb = {}
for i = 1, COLOR_COUNT do
  local source = SHARED_PALETTE[i]
  local rgb = type(source) == "table" and source.rgb or nil
  if type(source) ~= "table"
    or source.index ~= i
    or type(source.name) ~= "string"
    or #source.name == 0
    or type(rgb) ~= "table"
    or math.type(rgb.r) ~= "integer"
    or math.type(rgb.g) ~= "integer"
    or math.type(rgb.b) ~= "integer"
  then
    error("共享配色第 " .. tostring(i) .. " 项格式无效", 2)
  end
  local r = rgb.r
  local g = rgb.g
  local b = rgb.b
  local key = tostring(r) .. "," .. tostring(g) .. "," .. tostring(b)
  if r < 0 or r > 255
    or g < 0 or g > 255
    or b < 0 or b > 255
    or seen_rgb[key]
  then
    error("共享配色须为 0-255 的彼此可区分颜色: " .. tostring(source.name), 2)
  end
  seen_rgb[key] = true
  ColorConfig.COLORS[i] = {
    label = source.name,
    r = r,
    g = g,
    b = b,
  }
end

ColorConfig.CONFIRMED_TEXT = {}
for i = 1, COLOR_COUNT do
  local color = ColorConfig.COLORS[i]
  ---@cast color ClientColorPaletteDef
  ColorConfig.CONFIRMED_TEXT[i] = "当前配色：" .. color.label
end

return ColorConfig
