-- 进房选色面板：全屏 14588 遮罩 + 明亮 31003 底板 + 12 张 11081 奶白子卡。
-- 单击圆形色块或配色按钮均即刻发送 SELECT_COLOR，不设二次确认按钮。
local ColorConfig = require("client.arena_panels.color_config")
local ColorModel = require("client.arena_panels.color_model")
local Layout = require("client.arena_panels.ui_layout")
local LayoutUtil = require("client.arena_panels.layout_util")
local PanelRuntime = require("client.arena_panels.panel_runtime")
local Tokens = require("client.arena_panels.ui_tokens")
local Spoke = require("common.packages.spoke.api")

local COLOR_COUNT = ColorConfig.COLOR_COUNT
local COLORS = ColorConfig.COLORS
local EMPTY_TEXT = ColorConfig.EMPTY_TEXT

local MAX_PANEL_WIDTH = 1080
local PORTRAIT_MAX_PANEL_WIDTH = 680
local DESIGN_HEIGHT = 600
local PANEL_PADDING = 32
local TITLE_HEIGHT = 44
local HINT_HEIGHT = 28
local STATUS_HEIGHT = 32
local SECTION_GAP = 16
local CELL_HEIGHT = 68
local CELL_GAP = 12
local CARD_PAD = 8
local SWATCH_SIZE = 40
local SWATCH_GAP = 8
local BUTTON_HEIGHT = 44
local MIN_FONT_SIZE = 12
local LANDSCAPE_COLUMNS = 4
local PORTRAIT_COLUMNS = 3

---@class ClientColorNodeAdapter
---@field set_text fun(self: ClientColorNodeAdapter, text: string)
---@field set_color (fun(self: ClientColorNodeAdapter, r: integer, g: integer, b: integer))?
---@field set_visible fun(self: ClientColorNodeAdapter, visible: boolean)
---@field set_rgba (fun(self: ClientColorNodeAdapter, rgba: table))?
---@field set_position fun(self: ClientColorNodeAdapter, x: number, y: number)
---@field set_size fun(self: ClientColorNodeAdapter, width: number, height: number)
---@field set_font_size fun(self: ClientColorNodeAdapter, size: integer)
---@field set_disabled (fun(self: ClientColorNodeAdapter, disabled: boolean))?
---@field on_click (fun(self: ClientColorNodeAdapter, callback: fun()))?

---@class ClientColorUiFactory: ClientPanelFactory
---@field create_label fun(self: ClientColorUiFactory, name: string, options: table?): ClientColorNodeAdapter?
---@field create_image fun(self: ClientColorUiFactory, name: string, options: table?): ClientColorNodeAdapter?
---@field create_button fun(self: ClientColorUiFactory, name: string, options: table?): ClientColorNodeAdapter?
---@field set_layout_size (fun(self: ClientColorUiFactory, screen_width: number, screen_height: number))?

---@class ClientColorOptionNodes
---@field card ClientColorNodeAdapter
---@field swatch ClientColorNodeAdapter
---@field button ClientColorNodeAdapter

---@class ClientColorPanel: ClientPanelRuntime
---@field _factory ClientColorUiFactory
---@field _model ClientColorModel
---@field _on_select (fun(color_index: integer))?
---@field _initialized boolean
---@field _visible SpokeState
---@field _width SpokeState
---@field _height SpokeState
---@field _layout_width number?
---@field _layout_height number?
---@field _modal_mask ClientColorNodeAdapter
---@field _modal_bg ClientColorNodeAdapter
---@field _title ClientColorNodeAdapter
---@field _hint ClientColorNodeAdapter
---@field _status ClientColorNodeAdapter
---@field _frame ClientUiLayoutFrame
---@field _modal_rect ClientUiRect
---@field _options ClientColorOptionNodes[]
local ColorPanel = {}
ColorPanel.__index = ColorPanel

local round4 = LayoutUtil.round4
local valid_resolution = LayoutUtil.valid_resolution
local scaled_font = LayoutUtil.scaled_font

---@param node ClientColorNodeAdapter?
---@param name string
---@return ClientColorNodeAdapter
local function require_node(node, name)
  if node == nil then
    error("UI 工厂创建节点失败: " .. name, 3)
  end
  return node
end

---@param panel ClientColorPanel
---@param visible boolean
local function project_visibility(panel, visible)
  PanelRuntime.expect(panel, panel._modal_mask, "set_visible", visible)
  PanelRuntime.expect(panel, panel._modal_bg, "set_visible", visible)
  PanelRuntime.expect(panel, panel._title, "set_visible", visible)
  PanelRuntime.expect(panel, panel._hint, "set_visible", visible)
  PanelRuntime.expect(panel, panel._status, "set_visible", visible)
  local options = panel._options
  for i = 1, #options do
    local option = options[i]
    PanelRuntime.expect(panel, option.card, "set_visible", visible)
    PanelRuntime.expect(panel, option.swatch, "set_visible", visible)
    PanelRuntime.expect(panel, option.button, "set_visible", visible)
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
  if type(options) == "table" then
    on_select = options.on_select
  end
  return setmetatable({
    _factory = PanelRuntime.factory(factory),
    _model = ColorModel.new(options),
    _on_select = on_select,
    _initialized = false,
    _frame = Layout.new_frame(),
    _modal_rect = Layout.new_rect(),
    _options = {},
    _projection = PanelRuntime.new_projection(),
    _retry_state = Spoke.State.new(0),
    _visible = Spoke.State.new(),
    _width = Spoke.State.new(0),
    _height = Spoke.State.new(0),
  }, ColorPanel)
end

---@return ClientColorPanel
function ColorPanel:Init()
  if self._initialized or self._disposed then
    return self
  end
  PanelRuntime.init(self)
  local factory = self._factory
  local modal_mask = require_node(factory:create_image("color_modal_mask", {
    image = Tokens.ASSET.MODAL_MASK,
    color = Tokens.COLOR.TINT_WHITE,
    opacity = Tokens.OPACITY.MODAL_MASK,
    touch_enabled = true,
    swallow_touch = true,
    z_order = Tokens.Z.MODAL_MASK,
  }), "color_modal_mask")
  modal_mask:set_visible(false)
  local modal_bg = require_node(factory:create_image("color_modal_bg", {
    image = Tokens.ASSET.MODAL_PANEL,
    color = Tokens.COLOR.TINT_WHITE,
    opacity = Tokens.OPACITY.SOLID,
    stretch = Tokens.STRETCH.MODAL_PANEL,
    z_order = Tokens.Z.MODAL_PANEL,
  }), "color_modal_bg")
  modal_bg:set_visible(false)
  self._modal_mask = modal_mask
  self._modal_bg = modal_bg

  local title = require_node(factory:create_label("color_title", {
    parent = modal_bg,
    color = Tokens.COLOR.TEXT_DARK,
    bold = true,
    font_size = Tokens.FONT_SIZE.TITLE,
    align_h = "center",
    align_v = "center",
    z_order = Tokens.Z.MODAL_LABEL,
  }), "color_title")
  PanelRuntime.init_text(self, title, ColorConfig.TITLE)
  title:set_visible(false)
  local hint = require_node(factory:create_label("color_hint", {
    parent = modal_bg,
    color = Tokens.COLOR.TEXT_SUB,
    font_size = Tokens.FONT_SIZE.CAPTION,
    align_h = "center",
    align_v = "center",
    z_order = Tokens.Z.MODAL_LABEL,
  }), "color_hint")
  PanelRuntime.init_text(self, hint, ColorConfig.HINT)
  hint:set_visible(false)
  local status = require_node(factory:create_label("color_status", {
    parent = modal_bg,
    color = Tokens.COLOR.TEXT_GOLD,
    bold = true,
    font_size = Tokens.FONT_SIZE.CAPTION,
    align_h = "center",
    align_v = "center",
    z_order = Tokens.Z.MODAL_LABEL,
  }), "color_status")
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
    local card = require_node(factory:create_image(prefix .. "_card", {
      parent = modal_bg,
      image = Tokens.ASSET.ROUND_RECT,
      color = Tokens.COLOR.CARD_CREAM,
      stretch = Tokens.STRETCH.SUB_CARD,
      z_order = Tokens.Z.MODAL_CARD,
    }), prefix .. "_card")
    card:set_visible(false)
    local swatch = require_node(factory:create_image(prefix .. "_swatch", {
      parent = card,
      image = Tokens.ASSET.CIRCLE,
      touch_enabled = true,
      swallow_touch = true,
      z_order = Tokens.Z.MODAL_CONTENT,
    }), prefix .. "_swatch")
    swatch:set_visible(false)
    if swatch.set_color ~= nil then
      swatch:set_color(def.r, def.g, def.b)
    end
    if swatch.set_disabled ~= nil then
      swatch:set_disabled(true)
    end
    local button = require_node(factory:create_button(prefix .. "_button", {
      parent = card,
      image = Tokens.ASSET.ROUND_RECT,
      color = Tokens.COLOR.BTN_BLUE,
      press_color = Tokens.COLOR.BTN_BLUE_PRESS,
      disable_color = Tokens.COLOR.BTN_DISABLED,
      text = def.label,
      text_color = Tokens.COLOR.BTN_BLUE_TEXT,
      bold = true,
      font_size = Tokens.FONT_SIZE.BUTTON,
      stretch = Tokens.STRETCH.BUTTON,
      z_order = Tokens.Z.MODAL_CONTENT,
      disabled = true,
    }), prefix .. "_button")
    PanelRuntime.init_text(self, button, def.label)
    button:set_visible(false)
    if button.set_disabled ~= nil then
      button:set_disabled(true)
    end
    local color_index = i
    local function trigger_select()
      ---@type table?
      local entry = self._model:view().colors[color_index]
      if not self._disposed and self._visible:now() and entry ~= nil and entry.enabled and self._on_select ~= nil then
        self._on_select(color_index)
      end
    end
    if swatch.on_click ~= nil then
      swatch:on_click(trigger_select)
    end
    if button.on_click ~= nil then
      button:on_click(trigger_select)
    end
    options[i] = {
      card = card,
      swatch = swatch,
      button = button,
    }
  end

  self._initialized = true
  return self
end

---@type fun(panel: ClientColorPanel)
local project

---@param source table?
---@return table
function ColorPanel:Update(source)
  if self._disposed then
    return self._model:view()
  end
  if not self._initialized then
    error("ColorPanel 需先调用 Init", 2)
  end
  local view = self._model:update(source)
  if self._visible:now() == nil then
    self._visible:set(true)
  end
  PanelRuntime.sync(self, project)
  return view
end

---@param color_index integer
---@param request_id string
---@return boolean
function ColorPanel:begin_select(color_index, request_id)
  if self._disposed then
    return false
  end
  if not self._initialized then
    error("ColorPanel 需先调用 Init", 2)
  end
  if self._visible:now() == false or not self._model:begin_select(color_index, request_id) then
    return false
  end
  self._visible:set(true)
  PanelRuntime.sync(self, project)
  return true
end

function ColorPanel:set_visible(visible)
  if self._disposed then
    return
  end
  assert(self._initialized, "ColorPanel 需先调用 Init")
  self._visible:set(visible == true)
  PanelRuntime.sync(self, project)
end

ColorPanel.dispose = PanelRuntime.dispose
ColorPanel._projection_clean = PanelRuntime.clean
ColorPanel._projection_hidden = PanelRuntime.hidden
ColorPanel._request_projection_retry = PanelRuntime.request_retry

local function set_resolution(panel, width, height)
  panel._width:set(width)
  panel._height:set(height)
end

---@param sw number
---@param sh number
---@return boolean
function ColorPanel:Relayout(sw, sh)
  if self._disposed then
    return valid_resolution(sw) and valid_resolution(sh)
  end
  if not self._initialized then
    error("ColorPanel 需先调用 Init", 2)
  end
  if not valid_resolution(sw) or not valid_resolution(sh) then
    return false
  end
  Spoke.batch(set_resolution, self, sw, sh)
  return PanelRuntime.sync(self, project)
end

local function relayout(self, sw, sh)
  Layout.compute_into(sw, sh, self._frame)
  local frame = self._frame
  local scale = frame.scale
  local portrait = sw < sh
  local design_width = portrait and PORTRAIT_MAX_PANEL_WIDTH or MAX_PANEL_WIDTH
  local modal = Layout.modal_frame(frame, design_width, DESIGN_HEIGHT, self._modal_rect)
  local panel_width = modal.w
  local padding = math.max(16, round4(PANEL_PADDING * scale))
  local title_font = scaled_font(Tokens.FONT_SIZE.TITLE, scale, MIN_FONT_SIZE)
  local hint_font = scaled_font(Tokens.FONT_SIZE.CAPTION, scale, MIN_FONT_SIZE)
  local status_font = scaled_font(Tokens.FONT_SIZE.CAPTION, scale, MIN_FONT_SIZE)
  local button_font = scaled_font(Tokens.FONT_SIZE.BUTTON, scale, MIN_FONT_SIZE)
  local title_height = math.max(title_font + 8, round4(TITLE_HEIGHT * scale))
  local hint_height = math.max(hint_font + 6, round4(HINT_HEIGHT * scale))
  local status_height = math.max(status_font + 8, round4(STATUS_HEIGHT * scale))
  local section_gap = math.max(8, round4(SECTION_GAP * scale))
  local cell_gap = math.max(8, round4(CELL_GAP * scale))
  local card_pad = math.max(4, round4(CARD_PAD * scale))
  local columns = portrait and PORTRAIT_COLUMNS or LANDSCAPE_COLUMNS
  local rows = math.floor((COLOR_COUNT + columns - 1) / columns)
  local fixed_height = padding * 2
    + title_height
    + hint_height
    + section_gap * 2
    + status_height
    + (rows - 1) * cell_gap
  local max_cell_height = math.floor((frame.modal_avail_height - fixed_height) / rows)
  local cell_height = math.min(math.max(44, round4(CELL_HEIGHT * scale)), math.max(44, max_cell_height))
  local panel_height = padding * 2
    + title_height
    + hint_height
    + section_gap
    + rows * cell_height
    + (rows - 1) * cell_gap
    + section_gap
    + status_height
  local panel_x = modal.x
  local panel_y = frame.modal_top
  if frame.modal_avail_height > panel_height then
    panel_y = frame.modal_top + round4((frame.modal_avail_height - panel_height) * 0.5)
  end
  PanelRuntime.expect(self, self._modal_mask, "set_size", sw, sh)
  PanelRuntime.expect(self, self._modal_mask, "set_position", 0, 0, sh)
  PanelRuntime.expect(self, self._modal_bg, "set_position", panel_x, panel_y, sh)
  PanelRuntime.expect(self, self._modal_bg, "set_size", panel_width, panel_height)

  local inner_width = math.max(1, panel_width - padding * 2)
  local title_y = padding
  local title_node = self._title
  PanelRuntime.expect(self, title_node, "set_position", padding, title_y)
  PanelRuntime.expect(self, title_node, "set_size", inner_width, title_height)
  PanelRuntime.expect(self, title_node, "set_font_size", title_font)
  local hint_y = title_y + title_height
  local hint_node = self._hint
  PanelRuntime.expect(self, hint_node, "set_position", padding, hint_y)
  PanelRuntime.expect(self, hint_node, "set_size", inner_width, hint_height)
  PanelRuntime.expect(self, hint_node, "set_font_size", hint_font)

  local grid_y = hint_y + hint_height + section_gap
  local cell_width = math.floor((inner_width - cell_gap * (columns - 1)) / columns)
  local card_inner_h = math.max(24, cell_height - card_pad * 2)
  local swatch_size = math.max(20, math.min(round4(SWATCH_SIZE * scale), card_inner_h))
  local swatch_gap = math.max(4, round4(SWATCH_GAP * scale))
  local button_height = math.max(28, math.min(round4(BUTTON_HEIGHT * scale), card_inner_h))
  local button_width = math.max(1, cell_width - card_pad * 2 - swatch_size - swatch_gap)
  local options = self._options
  for i = 1, #options do
    local option = options[i]
    local zero_based = i - 1
    local column = zero_based % columns
    local row = math.floor(zero_based / columns)
    local cell_x = padding + column * (cell_width + cell_gap)
    local cell_y = grid_y + row * (cell_height + cell_gap)
    PanelRuntime.expect(self, option.card, "set_position", cell_x, cell_y)
    PanelRuntime.expect(self, option.card, "set_size", cell_width, cell_height)
    local swatch_y = math.floor((cell_height - swatch_size) * 0.5)
    local button_y = math.floor((cell_height - button_height) * 0.5)
    PanelRuntime.expect(self, option.swatch, "set_position", card_pad, swatch_y)
    PanelRuntime.expect(self, option.swatch, "set_size", swatch_size, swatch_size)
    PanelRuntime.expect(self, option.button, "set_position", card_pad + swatch_size + swatch_gap, button_y)
    PanelRuntime.expect(self, option.button, "set_size", button_width, button_height)
    PanelRuntime.expect(self, option.button, "set_font_size", button_font)
  end

  local status_y = panel_height - padding - status_height
  local status_node = self._status
  PanelRuntime.expect(self, status_node, "set_position", padding, status_y)
  PanelRuntime.expect(self, status_node, "set_size", inner_width, status_height)
  PanelRuntime.expect(self, status_node, "set_font_size", status_font)
end

local function modal_visible(visible, confirmed)
  return visible == true and confirmed == nil
end

local function project_layout(self, width, height)
  if (self._layout_width ~= width or self._layout_height ~= height) and valid_resolution(width) and valid_resolution(height) then
    if self._factory.set_layout_size ~= nil then self._factory:set_layout_size(width, height) end
    self._layout_height = height
    relayout(self, width, height)
    self._layout_width = width
  end
end

local function project_content(self, visible, disabled, selected, text)
  project_visibility(self, visible)
  for index, option in ipairs(self._options) do
    if option.swatch.set_disabled ~= nil then
      PanelRuntime.expect(self, option.swatch, "set_disabled", disabled)
    end
    if option.button.set_disabled ~= nil then
      PanelRuntime.expect(self, option.button, "set_disabled", disabled)
    end
    if option.card.set_rgba ~= nil then
      local rgba = index == selected and Tokens.COLOR.CARD_SELECTED or Tokens.COLOR.CARD_CREAM
      PanelRuntime.expect(self, option.card, "set_rgba", rgba)
    end
  end
  PanelRuntime.expect(self, self._status, "set_text", text)
end

project = function(self)
  local pending, confirmed = self._model._pending_state:now(), self._model._confirmed_state:now()
  local visible = modal_visible(self._visible:now(), confirmed)
  project_layout(self, self._width:now(), self._height:now())
  project_content(self, visible, not visible or pending ~= nil, ColorModel.selected_color(pending, confirmed),
    ColorModel.status_text(pending, confirmed))
end

---@param builder ClientPanelScope
function ColorPanel:attach_spoke(builder)
  if not self._initialized or self._spoke_attached or self._disposed then
    error("选色面板必须已初始化、未挂接且未释放", 2)
  end
  local visible = builder:call(Spoke.Memo.new(function(memo)
    return modal_visible(memo:d(self._visible), memo:d(self._model._confirmed_state))
  end))
  local selected = builder:call(Spoke.Memo.new(function(memo)
    return ColorModel.selected_color(memo:d(self._model._pending_state), memo:d(self._model._confirmed_state))
  end))
  local text = builder:call(Spoke.Memo.new(function(memo)
    return ColorModel.status_text(memo:d(self._model._pending_state), memo:d(self._model._confirmed_state))
  end))
  PanelRuntime.effect(self, builder, function(panel, effect)
    local shown = effect:d(visible)
    local pending = effect:d(panel._model._pending_state)
    project_layout(panel, effect:d(panel._width), effect:d(panel._height))
    project_content(panel, shown, not shown or pending ~= nil, effect:d(selected), effect:d(text))
  end)
end

---@return table
function ColorPanel:view()
  return self._model:view()
end

return ColorPanel
