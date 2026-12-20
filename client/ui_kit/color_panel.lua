-- 进房选色面板：Init 经注入工厂创建并缓存 12 色节点，Update/Relayout 仅原地更新。
local ColorConfig = require("client.ui_kit.color_config")
local ColorModel = require("client.ui_kit.color_model")

local COLOR_COUNT = ColorConfig.COLOR_COUNT
local COLORS = ColorConfig.COLORS
local EMPTY_TEXT = ColorConfig.EMPTY_TEXT

local REFERENCE_LONG_SIDE = 1920
local REFERENCE_SHORT_SIDE = 1080
local OUTER_MARGIN = 24
local MAX_PANEL_WIDTH = 1120
local PANEL_PADDING = 32
local TITLE_HEIGHT = 44
local HINT_HEIGHT = 28
local STATUS_HEIGHT = 30
local SECTION_GAP = 16
local CELL_HEIGHT = 60
local CELL_GAP = 14
local SWATCH_SIZE = 44
local SWATCH_GAP = 12
local BUTTON_HEIGHT = 44
local TITLE_FONT_SIZE = 28
local HINT_FONT_SIZE = 16
local STATUS_FONT_SIZE = 16
local BUTTON_FONT_SIZE = 20
local MIN_FONT_SIZE = 12
local LANDSCAPE_COLUMNS = 4
local PORTRAIT_COLUMNS = 3

---@class ClientColorNodeAdapter
---@field set_text fun(self: ClientColorNodeAdapter, text: string)
---@field set_color (fun(self: ClientColorNodeAdapter, r: integer, g: integer, b: integer))?
---@field set_visible fun(self: ClientColorNodeAdapter, visible: boolean)
---@field set_position fun(self: ClientColorNodeAdapter, x: number, y: number)
---@field set_size fun(self: ClientColorNodeAdapter, width: number, height: number)
---@field set_font_size fun(self: ClientColorNodeAdapter, size: integer)
---@field set_disabled (fun(self: ClientColorNodeAdapter, disabled: boolean))?
---@field on_click (fun(self: ClientColorNodeAdapter, callback: fun()))?

---@class ClientColorUiFactory
---@field create_label fun(self: ClientColorUiFactory, name: string): ClientColorNodeAdapter?
---@field create_image fun(self: ClientColorUiFactory, name: string): ClientColorNodeAdapter?
---@field create_button fun(self: ClientColorUiFactory, name: string): ClientColorNodeAdapter?
---@field set_layout_size (fun(self: ClientColorUiFactory, screen_width: number, screen_height: number))?

---@class ClientColorOptionNodes
---@field swatch ClientColorNodeAdapter
---@field button ClientColorNodeAdapter

---@class ClientColorPanel
---@field _factory ClientColorUiFactory
---@field _model ClientColorModel
---@field _on_select (fun(color_index: integer))?
---@field _initialized boolean
---@field _title ClientColorNodeAdapter
---@field _hint ClientColorNodeAdapter
---@field _status ClientColorNodeAdapter
---@field _options ClientColorOptionNodes[]
local ColorPanel = {}
ColorPanel.__index = ColorPanel

---@param value number
---@return number
local function round(value)
  return math.floor(value + 0.5)
end

---@param base_size number
---@param scale number
---@return integer
local function scaled_font(base_size, scale)
  local size = math.floor(base_size * scale + 0.5)
  if size < MIN_FONT_SIZE then
    return MIN_FONT_SIZE
  end
  return size
end

---@param node ClientColorNodeAdapter?
---@param name string
---@return ClientColorNodeAdapter
local function require_node(node, name)
  if node == nil then
    error("UI 工厂创建节点失败: " .. name, 3)
  end
  return node
end

local function valid_resolution(value)
  return type(value) == "number"
    and value == value
    and value > 0
    and value ~= math.huge
end

---@param panel ClientColorPanel
---@param view table
local function apply_view(panel, view)
  local visible = view.visible
  panel._title:set_visible(visible)
  panel._hint:set_visible(visible)
  panel._status:set_text(view.status_text)
  panel._status:set_visible(visible)
  local options = panel._options
  local colors = view.colors
  for i = 1, #options do
    local option = options[i]
    local entry = colors[i]
    option.swatch:set_visible(visible)
    option.button:set_text(entry.label)
    option.button:set_visible(visible)
    if option.button.set_disabled ~= nil then
      option.button:set_disabled(not entry.enabled)
    end
  end
end

---@param factory ClientColorUiFactory
---@param options table?
---@return ClientColorPanel
function ColorPanel.new(factory, options)
  if type(factory) ~= "table"
    or type(factory.create_label) ~= "function"
    or type(factory.create_image) ~= "function"
    or type(factory.create_button) ~= "function"
  then
    error("ColorPanel.new 需要注入提供 create_label/create_image/create_button 的 UI 工厂", 2)
  end
  local on_select = nil
  local model = nil
  if type(options) == "table" then
    on_select = options.on_select
    model = options.model
  end
  return setmetatable({
    _factory = factory,
    _model = model or ColorModel.new(options),
    _on_select = on_select,
    _initialized = false,
    _options = {},
  }, ColorPanel)
end

---@return ClientColorPanel
function ColorPanel:Init()
  if self._initialized then
    return self
  end
  local factory = self._factory
  local title = require_node(factory:create_label("color_title"), "color_title")
  title:set_text(ColorConfig.TITLE)
  title:set_visible(false)
  local hint = require_node(factory:create_label("color_hint"), "color_hint")
  hint:set_text(ColorConfig.HINT)
  hint:set_visible(false)
  local status = require_node(factory:create_label("color_status"), "color_status")
  status:set_text(EMPTY_TEXT)
  status:set_visible(false)
  self._title = title
  self._hint = hint
  self._status = status

  local options = self._options
  for i = 1, COLOR_COUNT do
    local def = COLORS[i]
    ---@cast def ClientColorPaletteDef
    local prefix = "color_" .. tostring(i)
    local swatch = require_node(factory:create_image(prefix .. "_swatch"), prefix .. "_swatch")
    swatch:set_visible(false)
    if swatch.set_color ~= nil then
      swatch:set_color(def.r, def.g, def.b)
    end
    local button = require_node(factory:create_button(prefix .. "_button"), prefix .. "_button")
    button:set_text(def.label)
    button:set_visible(false)
    if button.set_disabled ~= nil then
      button:set_disabled(true)
    end
    if button.on_click ~= nil then
      local color_index = i
      button:on_click(function()
        ---@type table?
        local entry = self._model:view().colors[color_index]
        if entry ~= nil and entry.enabled and self._on_select ~= nil then
          self._on_select(color_index)
        end
      end)
    end
    options[i] = {
      swatch = swatch,
      button = button,
    }
  end

  self._initialized = true
  return self
end

---@param source table?
---@return table
function ColorPanel:Update(source)
  if not self._initialized then
    error("ColorPanel 需先调用 Init", 2)
  end
  local view = self._model:update(source)
  apply_view(self, view)
  return view
end

---@param color_index integer
---@param request_id string
---@return boolean
function ColorPanel:begin_select(color_index, request_id)
  if not self._initialized then
    error("ColorPanel 需先调用 Init", 2)
  end
  local ok = self._model:begin_select(color_index, request_id)
  if ok then
    apply_view(self, self._model:view())
  end
  return ok
end

---@param sw number
---@param sh number
---@return boolean
function ColorPanel:Relayout(sw, sh)
  if not self._initialized then
    error("ColorPanel 需先调用 Init", 2)
  end
  if not valid_resolution(sw) or not valid_resolution(sh) then
    return false
  end
  if self._factory.set_layout_size ~= nil then
    self._factory:set_layout_size(sw, sh)
  end
  local portrait = sw < sh
  local scale
  if portrait then
    scale = math.min(sw / REFERENCE_SHORT_SIDE, sh / REFERENCE_LONG_SIDE)
  else
    scale = math.min(sw / REFERENCE_LONG_SIDE, sh / REFERENCE_SHORT_SIDE)
  end
  local screen_margin = round(OUTER_MARGIN * scale)
  local max_width = sw - screen_margin * 2
  if max_width < 1 then
    max_width = sw
  end
  local panel_width = round(MAX_PANEL_WIDTH * scale)
  if panel_width > max_width then
    panel_width = max_width
  end
  local padding = round(PANEL_PADDING * scale)
  local title_height = round(TITLE_HEIGHT * scale)
  local hint_height = round(HINT_HEIGHT * scale)
  local status_height = round(STATUS_HEIGHT * scale)
  local section_gap = round(SECTION_GAP * scale)
  local cell_height = round(CELL_HEIGHT * scale)
  local cell_gap = round(CELL_GAP * scale)
  local swatch_size = round(SWATCH_SIZE * scale)
  local swatch_gap = round(SWATCH_GAP * scale)
  local button_height = round(BUTTON_HEIGHT * scale)
  local columns = portrait and PORTRAIT_COLUMNS or LANDSCAPE_COLUMNS
  local rows = math.floor((COLOR_COUNT + columns - 1) / columns)
  local panel_height = padding * 2
    + title_height
    + hint_height
    + section_gap
    + rows * cell_height
    + (rows - 1) * cell_gap
    + section_gap
    + status_height
  local panel_x = round((sw - panel_width) / 2)
  local panel_y = round((sh - panel_height) / 2)
  local inner_width = panel_width - padding * 2
  local title_font = scaled_font(TITLE_FONT_SIZE, scale)
  local hint_font = scaled_font(HINT_FONT_SIZE, scale)
  local status_font = scaled_font(STATUS_FONT_SIZE, scale)
  local button_font = scaled_font(BUTTON_FONT_SIZE, scale)

  local content_x = panel_x + padding
  local title_y = panel_y + padding
  local title_node = self._title
  title_node:set_position(content_x, title_y)
  title_node:set_size(inner_width, title_height)
  title_node:set_font_size(title_font)
  local hint_y = title_y + title_height
  local hint_node = self._hint
  hint_node:set_position(content_x, hint_y)
  hint_node:set_size(inner_width, hint_height)
  hint_node:set_font_size(hint_font)

  local grid_y = hint_y + hint_height + section_gap
  local cell_width = math.floor((inner_width - cell_gap * (columns - 1)) / columns)
  local button_width = cell_width - swatch_size - swatch_gap
  if button_width < 1 then
    button_width = 1
  end
  local options = self._options
  for i = 1, #options do
    local option = options[i]
    local zero_based = i - 1
    local column = zero_based % columns
    local row = math.floor(zero_based / columns)
    local cell_x = content_x + column * (cell_width + cell_gap)
    local cell_y = grid_y + row * (cell_height + cell_gap)
    local swatch_y = cell_y + math.floor((cell_height - swatch_size) / 2)
    local button_y = cell_y + math.floor((cell_height - button_height) / 2)
    local swatch = option.swatch
    swatch:set_position(cell_x, swatch_y)
    swatch:set_size(swatch_size, swatch_size)
    local button = option.button
    button:set_position(cell_x + swatch_size + swatch_gap, button_y)
    button:set_size(button_width, button_height)
    button:set_font_size(button_font)
  end

  local status_y = panel_y + panel_height - padding - status_height
  local status_node = self._status
  status_node:set_position(content_x, status_y)
  status_node:set_size(inner_width, status_height)
  status_node:set_font_size(status_font)
  return true
end

---@return table
function ColorPanel:view()
  return self._model:view()
end

return ColorPanel
