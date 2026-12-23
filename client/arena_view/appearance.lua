-- 外观解析：把逻辑键映射为纯 Lua 渲染外观，资源缺失时回退到基础几何与默认颜色。
local Kernel = require("common.arena_rules.api")
local VisualConfig = require("client.arena_view.visual_config")
local ReadOnly = require("client.arena_view.read_only")

local Config = Kernel.Config
local FALLBACK_SHAPE = "sphere"

local function valid_resource(value)
  if type(value) == "string" and value ~= "" then
    return value
  end
  return nil
end

local function copy_color(color, fallback)
  if type(color) ~= "table" then
    color = fallback
  end
  return ReadOnly.wrap({
    r = color.r,
    g = color.g,
    b = color.b,
  })
end

local function pick_section(config, lower_key, upper_key, fallback)
  if config == nil then
    return fallback
  end
  if config[lower_key] ~= nil then
    return config[lower_key]
  end
  if config[upper_key] ~= nil then
    return config[upper_key]
  end
  return fallback
end

---@class ClientVisualAppearance
---@field _colors table
---@field _fallback_color table
---@field _shapes table
---@field _models table
---@field _effects table
---@field _audio table
---@field _icons table
local Appearance = {}
Appearance.__index = Appearance

---@param config table?
---@return ClientVisualAppearance
function Appearance.new(config)
  local palette = pick_section(config, "palette", "PALETTE", VisualConfig.PALETTE)
  local colors = {}
  if type(palette) == "table" then
    for i = 1, #palette do
      local entry = palette[i]
      if entry ~= nil and entry.index ~= nil and type(entry.rgb) == "table" then
        colors[entry.index] = copy_color(entry.rgb, VisualConfig.FALLBACK_COLOR)
      end
    end
  end
  return setmetatable({
    _colors = colors,
    _fallback_color = copy_color(VisualConfig.FALLBACK_COLOR, VisualConfig.FALLBACK_COLOR),
    _shapes = pick_section(config, "shapes", "SHAPES", VisualConfig.SHAPES),
    _models = pick_section(config, "models", "MODELS", VisualConfig.MODELS),
    _effects = pick_section(config, "effects", "EFFECTS", VisualConfig.EFFECTS),
    _audio = pick_section(config, "audio", "AUDIO", VisualConfig.AUDIO),
    _icons = pick_section(config, "icons", "ICONS", VisualConfig.ICONS),
  }, Appearance)
end

---@param color_index integer
---@return table
function Appearance:color(color_index)
  return self._colors[color_index] or self._fallback_color
end

---@param key string
---@return table
function Appearance:resolve(key)
  local appearance_key = key
  if key == "DisguiseMine" then
    appearance_key = Config.SKILLS.DisguiseMine.DISGUISE_AS
  end
  local defaults = VisualConfig.APPEARANCE[appearance_key] or {}
  local shape = defaults.shape or FALLBACK_SHAPE
  local shape_entry = type(self._shapes) == "table" and self._shapes[shape] or nil
  local fallback_sphere = VisualConfig.SHAPES[FALLBACK_SHAPE]
  local placeholder_mesh_id = valid_resource(shape_entry and shape_entry.mesh)
    or valid_resource(fallback_sphere and fallback_sphere.mesh)
    or ""
  local model_table = type(self._models) == "table" and self._models or {}
  local effect_table = type(self._effects) == "table" and self._effects or {}
  local audio_table = type(self._audio) == "table" and self._audio or {}
  local icon_table = type(self._icons) == "table" and self._icons or {}
  local model_id = valid_resource(model_table[appearance_key])
  local diameter_m = defaults.diameter_m or 1
  local center_height_m = defaults.center_height_m or diameter_m / 2
  local ground_m = defaults.ground_m or 0
  local alpha = defaults.alpha or 1
  return ReadOnly.wrap({
    appearance_key = appearance_key,
    shape = shape,
    model_id = model_id,
    mesh_id = model_id or placeholder_mesh_id,
    fallback_mesh_id = placeholder_mesh_id,
    using_fallback = model_id == nil,
    effect_id = valid_resource(effect_table[appearance_key]),
    audio_id = valid_resource(audio_table[appearance_key]),
    icon_id = valid_resource(icon_table[appearance_key]) or VisualConfig.FALLBACK_ICON,
    color = copy_color(defaults.color, VisualConfig.FALLBACK_COLOR),
    alpha = alpha,
    tint_color = defaults.tint_color == true,
    material_key = defaults.material_key or "solid",
    skin_mode = "default",
    diameter_m = diameter_m,
    center_height_m = center_height_m,
    ground_m = ground_m,
  })
end

return Appearance
