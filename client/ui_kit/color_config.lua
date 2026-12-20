-- 进房选色面板配置：12 色主题映射与展示文案；数量真源复用 Kernel.Config.PALETTE.COLOR_COUNT。
local Kernel = require("common.kernel.api")

local COLOR_COUNT = Kernel.Config.PALETTE.COLOR_COUNT

local ColorConfig = {}

---@class ClientColorPaletteDef
---@field id string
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
ColorConfig.COLORS = {
  { id = "strawberry_red", label = "草莓红", r = 255, g = 72, b = 96 },
  { id = "honey_orange", label = "蜜橘橙", r = 255, g = 140, b = 40 },
  { id = "lemon_yellow", label = "柠檬黄", r = 250, g = 214, b = 60 },
  { id = "lime_green", label = "青柠绿", r = 148, g = 220, b = 60 },
  { id = "emerald_green", label = "翡翠绿", r = 44, g = 196, b = 110 },
  { id = "mint_cyan", label = "薄荷青", r = 40, g = 206, b = 190 },
  { id = "sky_blue", label = "晴空蓝", r = 64, g = 164, b = 255 },
  { id = "berry_blue", label = "莓果蓝", r = 72, g = 96, b = 230 },
  { id = "grape_purple", label = "葡萄紫", r = 158, g = 92, b = 238 },
  { id = "sakura_pink", label = "樱花粉", r = 255, g = 128, b = 196 },
  { id = "caramel_brown", label = "焦糖棕", r = 176, g = 106, b = 62 },
  { id = "night_slate", label = "夜幕灰蓝", r = 78, g = 86, b = 110 },
}

if #ColorConfig.COLORS ~= COLOR_COUNT then
  error("配色映射数量必须与 Config.PALETTE.COLOR_COUNT 一致", 2)
end

local seen_rgb = {}
for i = 1, #ColorConfig.COLORS do
  local color = ColorConfig.COLORS[i]
  local key = tostring(color.r) .. "," .. tostring(color.g) .. "," .. tostring(color.b)
  if color.r < 0 or color.r > 255
    or color.g < 0 or color.g > 255
    or color.b < 0 or color.b > 255
    or seen_rgb[key]
  then
    error("配色映射须为 0-255 的彼此可区分颜色: " .. tostring(color.id), 2)
  end
  seen_rgb[key] = true
end

ColorConfig.CONFIRMED_TEXT = {}
for i = 1, #ColorConfig.COLORS do
  ColorConfig.CONFIRMED_TEXT[i] = "当前配色：" .. ColorConfig.COLORS[i].label
end

return ColorConfig
