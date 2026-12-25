-- 开发期 GM 抽屉面板：锚点 E（HUD 右侧同顶对齐），五个 Tab 在 Init 一次性建好，运行时只切换可见性。
--
-- 结构约定：
--   1. gm_drawer 是真实顶层容器，背景、标题、Tab 与五个事件页容器都是它的子节点；页内控件使用页容器局部坐标。
--   2. 折叠态只显示入口 chip；展开态隐藏 chip 并显示抽屉，抽屉自带收起按钮，二者永不同时可见。
--   3. 抽屉与居中模态面板互斥，模态可见时由宿主收起抽屉并隐藏入口。
--   4. 面板只发意图，具体状态改写全部由服务端权威结算。
local GmConfig = require("client.arena_panels.gm_config")
local GmModel = require("client.arena_panels.gm_model")
local HudModel = require("client.arena_panels.hud_model")
local Layout = require("client.arena_panels.ui_layout")
local LayoutUtil = require("client.arena_panels.layout_util")
local Tokens = require("client.arena_panels.ui_tokens")
local PanelRuntime = require("client.arena_panels.panel_runtime")
local Spoke = require("common.packages.spoke.api")

local expect = PanelRuntime.expect
local place = PanelRuntime.place
local require_node = PanelRuntime.require_node
local Colors = Tokens.COLOR

local round4 = LayoutUtil.round4
local scaled_font = LayoutUtil.scaled_font

local MIN_FONT_SIZE = 12

---@class ClientGmNodeAdapter
---@field set_text fun(self: ClientGmNodeAdapter, text: string)
---@field set_visible fun(self: ClientGmNodeAdapter, visible: boolean)
---@field set_disabled fun(self: ClientGmNodeAdapter, disabled: boolean)
---@field set_position fun(self: ClientGmNodeAdapter, x: number, y: number)
---@field set_size fun(self: ClientGmNodeAdapter, width: number, height: number)
---@field set_font_size fun(self: ClientGmNodeAdapter, size: integer)
---@field set_rgba fun(self: ClientGmNodeAdapter, rgba: table)
---@field set_text_color fun(self: ClientGmNodeAdapter, rgba: table)
---@field on_click fun(self: ClientGmNodeAdapter, callback: fun())

---@class ClientGmUiFactory: ClientPanelFactory
---@field create_container fun(self: ClientGmUiFactory, name: string, options: table?): ClientGmNodeAdapter?
---@field create_label fun(self: ClientGmUiFactory, name: string, options: table?): ClientGmNodeAdapter?
---@field create_image fun(self: ClientGmUiFactory, name: string, options: table?): ClientGmNodeAdapter?
---@field create_button fun(self: ClientGmUiFactory, name: string, options: table?): ClientGmNodeAdapter?
---@field set_layout_size (fun(self: ClientGmUiFactory, screen_width: number, screen_height: number))?
---@field dispose (fun(self: ClientGmUiFactory))?

---@class ClientGmAttrRow
---@field label ClientGmNodeAdapter
---@field value ClientGmNodeAdapter
---@field minus ClientGmNodeAdapter
---@field plus ClientGmNodeAdapter

---@class ClientGmTabView
---@field id string
---@field button ClientGmNodeAdapter
---@field page ClientGmNodeAdapter
---@field controls ClientGmNodeAdapter[]
---@field actions ClientGmNodeAdapter[]

---@class ClientGmPanel: ClientPanelRuntime
---@field _on_open (fun(open: boolean))?
---@field _factory ClientGmUiFactory
---@field _model ClientGmModel
---@field _hud_model ClientHudModel
---@field _on_command (fun(fields: table))?
---@field _initialized boolean
---@field _entry_visible SpokeState
---@field _width SpokeState
---@field _layout_width number?
---@field _frame ClientUiLayoutFrame
---@field _toggle ClientGmNodeAdapter
---@field _drawer ClientGmNodeAdapter
---@field _drawer_bg ClientGmNodeAdapter
---@field _title ClientGmNodeAdapter
---@field _collapse ClientGmNodeAdapter
---@field _status ClientGmNodeAdapter
---@field _drawer_parts ClientGmNodeAdapter[]
---@field _tab_views ClientGmTabView[]
---@field _attr_rows ClientGmAttrRow[]
---@field _attr_max ClientGmNodeAdapter
---@field _body_score_label ClientGmNodeAdapter
---@field _body_score_value ClientGmNodeAdapter
---@field _body_score_minus ClientGmNodeAdapter
---@field _body_score_plus ClientGmNodeAdapter
---@field _body_score_set ClientGmNodeAdapter
---@field _body_segment_label ClientGmNodeAdapter
---@field _body_segment_value ClientGmNodeAdapter
---@field _skill_buttons ClientGmNodeAdapter[]
---@field _skill_clear ClientGmNodeAdapter
---@field _immortal_label ClientGmNodeAdapter
---@field _immortal_on ClientGmNodeAdapter
---@field _immortal_off ClientGmNodeAdapter
---@field _quick_buttons ClientGmNodeAdapter[]
local GmPanel = {}
GmPanel.__index = GmPanel

---@param panel ClientGmPanel
---@param tab_id string
---@param fields table
local function emit(panel, tab_id, fields)
  local handler = panel._on_command
  local view = panel._model:view()
  if handler == nil or panel._disposed or not view.open or view.tab ~= tab_id then
    return
  end
  handler(fields)
end

---@param panel ClientGmPanel
---@param name string
---@param parent ClientGmNodeAdapter?
---@param text string
---@param text_color table
---@param color table?
---@return ClientGmNodeAdapter
local function make_button(panel, name, parent, text, text_color, color)
  return PanelRuntime.button(panel, name, {
    parent = parent, image = Tokens.ASSET.BLOCK, color = color or Colors.GM_BTN, text = text,
    text_color = text_color, font_size = Tokens.FONT_SIZE.CAPTION, stretch = Tokens.STRETCH.GM_BLOCK,
    z_order = Tokens.Z.PANEL_CONTENT,
  }, text)
end

---@param panel ClientGmPanel
---@param name string
---@param parent ClientGmNodeAdapter
---@param text string
---@param bold boolean
---@param color table?
---@return ClientGmNodeAdapter
local function make_label(panel, name, parent, text, bold, color)
  return PanelRuntime.label(panel, name, {
    parent = parent, text = text, color = color or Colors.GM_TEXT, bold = bold,
    font_size = Tokens.FONT_SIZE.CAPTION, z_order = Tokens.Z.PANEL_LABEL,
  }, text)
end

---@param list ClientGmNodeAdapter[]
---@param node ClientGmNodeAdapter
local function track(list, node)
  list[#list + 1] = node
end

local function build_attr_page(panel, page, controls, actions)
  local attrs_cfg = GmConfig.ATTRIBUTES
  local attr_rows = {}
  for j = 1, #attrs_cfg do
    local attr_def = attrs_cfg[j]
    ---@cast attr_def ClientGmAttrDef
    local prefix = "gm_attr_" .. attr_def.id
    local label = make_label(panel, prefix .. "_label", page, attr_def.label, false)
    local value = make_label(panel, prefix .. "_value", page, "0", true)
    local minus = make_button(panel, prefix .. "_minus", page, "-1", Colors.GM_NEG)
    local plus = make_button(panel, prefix .. "_plus", page, "+1", Colors.GM_POS)
    local action = attr_def.action
    minus:on_click(function() emit(panel, "attr", { action = action, value = -1 }) end)
    plus:on_click(function() emit(panel, "attr", { action = action, value = 1 }) end)
    attr_rows[j] = { label = label, value = value, minus = minus, plus = plus }
    track(controls, label)
    track(controls, value)
    track(actions, minus)
    track(actions, plus)
  end
  local attr_max = make_button(panel, "gm_attr_max", page, GmConfig.ATTR_MAX_TEXT, Colors.GM_POS)
  attr_max:on_click(function()
    for k = 1, #attrs_cfg do
      local item = attrs_cfg[k]
      ---@cast item ClientGmAttrDef
      emit(panel, "attr", { action = item.max_action })
    end
  end)
  panel._attr_rows = attr_rows
  panel._attr_max = attr_max
  track(actions, attr_max)
end

local function build_body_page(panel, page, controls, actions)
  local score_label = make_label(panel, "gm_body_score_label", page, GmConfig.BODY_SCORE_LABEL, false)
  local score_value = make_label(panel, "gm_body_score_value", page, "0", true)
  local score_minus = make_button(panel, "gm_body_score_minus", page, GmConfig.BODY_SCORE_MINUS_TEXT, Colors.GM_NEG)
  local score_plus = make_button(panel, "gm_body_score_plus", page, GmConfig.BODY_SCORE_PLUS_TEXT, Colors.GM_POS)
  local score_set = make_button(panel, "gm_body_score_set", page, GmConfig.BODY_SCORE_SET_TEXT, Colors.GM_TEXT)
  score_minus:on_click(function() emit(panel, "body", { action = "score.delta", value = -100 }) end)
  score_plus:on_click(function() emit(panel, "body", { action = "score.delta", value = 100 }) end)
  score_set:on_click(function() emit(panel, "body", { action = "score.set", value = 9999 }) end)
  local segment_label = make_label(panel, "gm_body_segment_label", page, GmConfig.BODY_SEGMENT_LABEL, false)
  local segment_value = make_label(panel, "gm_body_segment_value", page, "0", false, Colors.GM_SUB)
  panel._body_score_label = score_label
  panel._body_score_value = score_value
  panel._body_score_minus = score_minus
  panel._body_score_plus = score_plus
  panel._body_score_set = score_set
  panel._body_segment_label = segment_label
  panel._body_segment_value = segment_value
  track(controls, score_label)
  track(controls, score_value)
  track(actions, score_minus)
  track(actions, score_plus)
  track(actions, score_set)
  track(controls, segment_label)
  track(controls, segment_value)
end

local function build_skill_page(panel, page, _controls, actions)
  local skills_cfg = GmConfig.SKILLS
  local skill_buttons = {}
  for j = 1, #skills_cfg do
    local skill_def = skills_cfg[j]
    ---@cast skill_def ClientGmSkillDef
    local button = make_button(panel, "gm_skill_" .. skill_def.id, page, skill_def.label, Colors.GM_TEXT)
    local skill_id = skill_def.id
    button:on_click(function() emit(panel, "skill", { action = "skill.grant", skill = skill_id }) end)
    skill_buttons[j] = button
    track(actions, button)
  end
  local skill_clear = make_button(panel, "gm_skill_clear", page, GmConfig.SKILL_CLEAR_TEXT, Colors.GM_NEG)
  skill_clear:on_click(function() emit(panel, "skill", { action = "skill.clear" }) end)
  panel._skill_buttons = skill_buttons
  panel._skill_clear = skill_clear
  track(actions, skill_clear)
end

local function build_immortal_page(panel, page, controls, actions)
  local label = make_label(panel, "gm_immortal_label", page, GmConfig.IMMORTAL_LABEL, false)
  local on = make_button(panel, "gm_immortal_on", page, GmConfig.IMMORTAL_ON_TEXT, Colors.GM_POS)
  local off = make_button(panel, "gm_immortal_off", page, GmConfig.IMMORTAL_OFF_TEXT, Colors.GM_NEG)
  on:on_click(function() emit(panel, "immortal", { action = "immortal.on", value = 10 }) end)
  off:on_click(function() emit(panel, "immortal", { action = "immortal.off" }) end)
  panel._immortal_label = label
  panel._immortal_on = on
  panel._immortal_off = off
  track(controls, label)
  track(actions, on)
  track(actions, off)
end

local function build_quick_page(panel, page, _controls, actions)
  local quick_cfg = GmConfig.QUICK
  local quick_buttons = {}
  for j = 1, #quick_cfg do
    local quick_def = quick_cfg[j]
    ---@cast quick_def ClientGmQuickDef
    local text_color = (quick_def.id == "kill" or quick_def.id == "clear") and Colors.GM_NEG or Colors.GM_TEXT
    local button = make_button(panel, "gm_quick_" .. quick_def.id, page, quick_def.label, text_color)
    local action = quick_def.action
    button:on_click(function() emit(panel, "quick", { action = action }) end)
    quick_buttons[j] = button
    track(actions, button)
  end
  panel._quick_buttons = quick_buttons
end

---@type table<string, fun(panel: ClientGmPanel, page: ClientGmNodeAdapter, controls: ClientGmNodeAdapter[], actions: ClientGmNodeAdapter[])>
local PAGE_BUILDERS = {
  attr = build_attr_page,
  body = build_body_page,
  skill = build_skill_page,
  immortal = build_immortal_page,
  quick = build_quick_page,
}

---@param factory ClientGmUiFactory
---@param options table?
---@return ClientGmPanel
function GmPanel.new(factory, options)
  if type(factory) ~= "table"
    or type(factory.create_container) ~= "function"
    or type(factory.create_label) ~= "function"
    or type(factory.create_image) ~= "function"
    or type(factory.create_button) ~= "function"
  then
    error("GmPanel.new 需要注入提供 create_container/create_label/create_image/create_button 的 UI 工厂", 2)
  end
  local on_command = nil
  local on_open = nil
  if type(options) == "table" then
    on_command = options.on_command
    on_open = options.on_open
  end
  return setmetatable({
    _factory = PanelRuntime.factory(factory),
    _model = GmModel.new(),
    _hud_model = HudModel.new(),
    _on_command = on_command,
    _on_open = on_open,
    _initialized = false,
    _entry_visible = Spoke.State.new(on_open == nil),
    _width = Spoke.State.new(0),
    _height = Spoke.State.new(0),
    _retry_state = Spoke.State.new(0),
    _projection = PanelRuntime.new_projection(),
    _frame = Layout.new_frame(),
    _drawer_parts = {},
    _tab_views = {},
    _attr_rows = {},
    _skill_buttons = {},
    _quick_buttons = {},
  }, GmPanel)
end

---@return ClientGmPanel
function GmPanel:Init()
  if self._initialized or self._disposed then
    return self
  end
  PanelRuntime.init(self)
  local factory = self._factory
  local toggle = require_node(factory:create_button("gm_toggle", {
    image = Tokens.ASSET.BLOCK, color = Colors.GM_BTN, text = GmConfig.TOGGLE_TEXT,
    text_color = Colors.GM_TEXT, font_size = Tokens.FONT_SIZE.BUTTON,
    stretch = Tokens.STRETCH.GM_BLOCK, z_order = Tokens.Z.PANEL_CONTENT,
  }), "gm_toggle")
  PanelRuntime.init_text(self, toggle, GmConfig.TOGGLE_TEXT)
  PanelRuntime.init_field(self, toggle, "set_visible", self._entry_visible:now())
  toggle:on_click(function()
    if self._disposed or not self._entry_visible:now() or self._model:view().open then
      return
    end
    if self._on_open ~= nil then
      self._on_open(true)
      return
    end
    self._model:set_open(true)
    PanelRuntime.sync(self)
  end)
  self._toggle = toggle

  local drawer = require_node(factory:create_container("gm_drawer", {
    z_order = Tokens.Z.PANEL_BG,
  }), "gm_drawer")
  PanelRuntime.init_field(self, drawer, "set_visible", false)
  self._drawer = drawer

  local drawer_bg = require_node(factory:create_image("gm_drawer_bg", {
    parent = drawer, image = Tokens.ASSET.BLOCK, color = Colors.GM_SURFACE,
    opacity = Tokens.OPACITY.GM_SURFACE, stretch = Tokens.STRETCH.GM_BLOCK, z_order = Tokens.Z.PANEL_BG,
  }), "gm_drawer_bg")
  PanelRuntime.init_field(self, drawer_bg, "set_visible", false)
  self._drawer_bg = drawer_bg

  local title = PanelRuntime.label(self, "gm_title", {
    parent = drawer, text = GmConfig.TITLE, color = Colors.GM_TEXT, bold = true,
    font_size = Tokens.FONT_SIZE.SUBTITLE, z_order = Tokens.Z.PANEL_LABEL,
  }, GmConfig.TITLE)
  self._title = title

  local collapse = make_button(self, "gm_collapse", drawer, GmConfig.COLLAPSE_TEXT, Colors.GM_SUB)
  collapse:on_click(function()
    if self._disposed or not self._model:view().open then return end
    if self._on_open ~= nil then
      self._on_open(false)
      return
    end
    self._model:set_open(false)
    PanelRuntime.sync(self)
  end)
  self._collapse = collapse
  self._status = make_label(self, "gm_status", drawer, GmConfig.IDLE_STATUS, false, Colors.GM_SUB)
  self._drawer_parts = { drawer_bg, title, collapse, self._status }

  local tab_views = {}
  local tabs_cfg = GmConfig.TABS
  for i = 1, #tabs_cfg do
    local def = tabs_cfg[i]
    local tab_id = def.id
    local tab_button = make_button(self, "gm_tab_" .. tab_id, drawer, def.label, Colors.GM_SUB, Colors.GM_TAB_INACTIVE)
    tab_button:on_click(function()
      if self._disposed or not self._model:view().open then return end
      self._model:set_tab(tab_id)
      PanelRuntime.sync(self)
      local flush = factory._flush_panel
      if flush ~= nil then flush(factory) end
    end)
    local page = require_node(factory:create_container("gm_page_" .. tab_id, {
      parent = drawer, z_order = Tokens.Z.PANEL_BG,
    }), "gm_page_" .. tab_id)
    PanelRuntime.init_field(self, page, "set_visible", false)
    local controls, actions = {}, {}
    local build_page = PAGE_BUILDERS[tab_id]
    build_page(self, page, controls, actions)
    for _, button in ipairs(actions) do
      PanelRuntime.init_field(self, button, "set_disabled", true)
    end
    tab_views[i] = { id = tab_id, button = tab_button, page = page, controls = controls, actions = actions }
  end
  self._tab_views = tab_views

  self._initialized = true
  return self
end

local function set_mode(panel, entry_visible, open)
  panel._entry_visible:set(entry_visible == true)
  panel._model:set_open(open)
end

function GmPanel:set_mode(entry_visible, open)
  if self._disposed then return end
  Spoke.batch(set_mode, self, entry_visible, open)
  if self._initialized then PanelRuntime.sync(self) end
end

---@param source table?
---@return table
function GmPanel:Update(source)
  if not self._initialized then
    error("GmPanel 需先调用 Init", 2)
  end
  if self._disposed then return self._hud_model:view() end
  local view = self._hud_model:update(source)
  PanelRuntime.sync(self)
  return view
end

---@param status string
function GmPanel:set_status(status)
  if self._disposed then return end
  self._model:set_status(status)
  if self._initialized then PanelRuntime.sync(self) end
end

local function layout_attr_page(panel, inner_width, scale, caption_font, gap, row_height)
  local label_width = math.max(1, round4(GmConfig.ATTR_LABEL_WIDTH * scale))
  local value_width = math.max(1, round4(GmConfig.ATTR_VALUE_WIDTH * scale))
  local button_width = round4(GmConfig.ATTR_BUTTON_WIDTH * scale)
  local max_button_width = math.max(1, math.floor((inner_width - label_width - value_width - gap * 3) / 2))
  if button_width > max_button_width then button_width = max_button_width end
  local rows = panel._attr_rows
  for i = 1, #rows do
    local row = rows[i]
    local row_y = (i - 1) * (row_height + gap)
    place(panel, row.label, 0, row_y, label_width, row_height, caption_font)
    local value_x = label_width + gap
    place(panel, row.value, value_x, row_y, value_width, row_height, caption_font)
    local minus_x = value_x + value_width + gap
    place(panel, row.minus, minus_x, row_y, button_width, row_height, caption_font)
    place(panel, row.plus, minus_x + button_width + gap, row_y, button_width, row_height, caption_font)
  end
  local max_y = #rows * (row_height + gap)
  place(panel, panel._attr_max, 0, max_y, inner_width, row_height, caption_font)
end

local function layout_body_page(panel, inner_width, scale, caption_font, gap, row_height)
  local label_width = math.min(inner_width, math.max(1, round4(GmConfig.BODY_LABEL_WIDTH * scale)))
  local value_width = math.max(1, inner_width - label_width - gap)
  local value_x = label_width + gap
  place(panel, panel._body_score_label, 0, 0, label_width, row_height, caption_font)
  place(panel, panel._body_score_value, value_x, 0, value_width, row_height, caption_font)
  local action_y = row_height + gap
  local button_width = math.max(1, math.floor((inner_width - gap * 2) / 3))
  local step_x = button_width + gap
  place(panel, panel._body_score_minus, 0, action_y, button_width, row_height, caption_font)
  place(panel, panel._body_score_plus, step_x, action_y, button_width, row_height, caption_font)
  place(panel, panel._body_score_set, step_x * 2, action_y, button_width, row_height, caption_font)
  local second_row_y = action_y + row_height + gap
  place(panel, panel._body_segment_label, 0, second_row_y, label_width, row_height, caption_font)
  place(panel, panel._body_segment_value, value_x, second_row_y, value_width, row_height, caption_font)
end

local function layout_skill_page(panel, inner_width, caption_font, gap, row_height)
  local columns = GmConfig.SKILL_COLUMNS
  local buttons = panel._skill_buttons
  local rows = math.ceil(#buttons / columns)
  local button_width = math.max(1, math.floor((inner_width - gap * (columns - 1)) / columns))
  for i = 1, #buttons do
    local column = (i - 1) % columns
    local row = math.floor((i - 1) / columns)
    place(panel, buttons[i], column * (button_width + gap), row * (row_height + gap),
      button_width, row_height, caption_font)
  end
  place(panel, panel._skill_clear, 0, rows * (row_height + gap), inner_width, row_height, caption_font)
end

local function layout_immortal_page(panel, inner_width, caption_font, gap, row_height)
  place(panel, panel._immortal_label, 0, 0, inner_width, row_height, caption_font)
  local button_width = math.max(1, math.floor((inner_width - gap) / 2))
  local button_y = row_height + gap
  place(panel, panel._immortal_on, 0, button_y, button_width, row_height, caption_font)
  place(panel, panel._immortal_off, button_width + gap, button_y, button_width, row_height, caption_font)
end

local function layout_quick_page(panel, inner_width, caption_font, gap, row_height)
  local buttons = panel._quick_buttons
  for i = 1, #buttons do
    place(panel, buttons[i], 0, (i - 1) * (row_height + gap), inner_width, row_height, caption_font)
  end
end

---@param sw number
---@param sh number
---@return boolean
function GmPanel:Relayout(sw, sh)
  return PanelRuntime.relayout(self, sw, sh, nil, "GmPanel 需先调用 Init", false)
end

local function layout_nodes(self, sw, sh)
  Layout.compute_into(sw, sh, self._frame)
  local frame = self._frame
  local scale = frame.scale
  local toggle_rect = frame.gm_toggle
  local drawer_rect = frame.gm_drawer
  local toggle_font = scaled_font(Tokens.FONT_SIZE.BUTTON, scale, MIN_FONT_SIZE)
  place(self, self._toggle, toggle_rect.x, toggle_rect.y, toggle_rect.w, toggle_rect.h, toggle_font, sh)
  place(self, self._drawer, drawer_rect.x, drawer_rect.y, drawer_rect.w, drawer_rect.h, nil, sh)
  place(self, self._drawer_bg, 0, 0, drawer_rect.w, drawer_rect.h)
  local pad = math.max(4, round4(GmConfig.PANEL_PAD * scale))
  local gap = math.max(4, round4(GmConfig.GAP * scale))
  local section_gap = math.max(4, round4(GmConfig.SECTION_GAP * scale))
  local header_height = math.max(16, round4(GmConfig.HEADER_HEIGHT * scale))
  local status_height = math.max(12, round4(GmConfig.STATUS_HEIGHT * scale))
  local tab_height = math.max(16, round4(GmConfig.TAB_HEIGHT * scale))
  local row_height = math.max(16, round4(GmConfig.ROW_HEIGHT * scale))
  ---@type number
  local inner_width = drawer_rect.w - pad * 2
  if inner_width < 1 then inner_width = 1 end
  local caption_font = scaled_font(Tokens.FONT_SIZE.CAPTION, scale, MIN_FONT_SIZE)
  local subtitle_font = scaled_font(Tokens.FONT_SIZE.SUBTITLE, scale, MIN_FONT_SIZE)
  local collapse_width = math.max(24, round4(GmConfig.COLLAPSE_WIDTH * scale))
  ---@type number
  local title_width = math.max(1, inner_width - collapse_width - gap)
  place(self, self._title, pad, pad, title_width, header_height, subtitle_font)
  place(self, self._collapse, drawer_rect.w - pad - collapse_width, pad, collapse_width, header_height, caption_font)
  local status_y = pad + header_height + section_gap
  place(self, self._status, pad, status_y, inner_width, status_height, caption_font)
  local tab_y = status_y + status_height + section_gap
  local views = self._tab_views
  local tab_count = #views
  local tab_width = math.max(1, math.floor((inner_width - gap * (tab_count - 1)) / tab_count))
  for i = 1, #views do
    place(self, views[i].button, pad + (i - 1) * (tab_width + gap), tab_y, tab_width, tab_height, caption_font)
  end
  local body_y = tab_y + tab_height + section_gap
  local page_height = drawer_rect.h - body_y - pad
  if page_height < 1 then page_height = 1 end
  for i = 1, #views do
    place(self, views[i].page, pad, body_y, inner_width, page_height)
  end
  layout_attr_page(self, inner_width, scale, caption_font, gap, row_height)
  layout_body_page(self, inner_width, scale, caption_font, gap, row_height)
  layout_skill_page(self, inner_width, caption_font, gap, row_height)
  layout_immortal_page(self, inner_width, caption_font, gap, row_height)
  layout_quick_page(self, inner_width, caption_font, gap, row_height)
end

---@return table
function GmPanel:view()
  return self._model:view()
end

GmPanel.dispose = PanelRuntime.dispose
GmPanel._projection_clean = PanelRuntime.clean
GmPanel._projection_hidden = PanelRuntime.hidden
GmPanel._request_projection_retry = PanelRuntime.request_retry

---@param builder ClientPanelScope
function GmPanel:attach_spoke(builder)
  if not self._initialized or self._spoke_attached or self._disposed then
    error("GM 面板必须已初始化、未挂接且未释放", 2)
  end
  local model, hud_model = self._model, self._hud_model
  local entry = builder:call(Spoke.Memo.new(function(read)
    read:d(model._revision)
    return not model:view().open and read:d(self._entry_visible)
  end))
  PanelRuntime.effect(self, builder, function(panel, effect)
    effect:d(model._revision)
    effect:d(hud_model._revision)
    local width, height = effect:d(panel._width), effect:d(panel._height)
    PanelRuntime.apply_layout(panel, width, height, layout_nodes)
    local view = model:view()
    local hud_view = hud_model:view()
    local expanded = view.open
    expect(panel, panel._toggle, "set_visible", effect:d(entry))
    expect(panel, panel._drawer, "set_visible", expanded)
    for _, node in ipairs(panel._drawer_parts) do expect(panel, node, "set_visible", expanded) end
    for _, tab_view in ipairs(panel._tab_views) do
      local active = view.tab == tab_view.id
      local visible = expanded and active
      expect(panel, tab_view.button, "set_visible", expanded)
      expect(panel, tab_view.button, "set_rgba", active and Colors.GM_TAB_ACTIVE or Colors.GM_TAB_INACTIVE)
      expect(panel, tab_view.button, "set_text_color", active and Colors.GM_TEXT or Colors.GM_SUB)
      expect(panel, tab_view.page, "set_visible", visible)
      for _, node in ipairs(tab_view.controls) do expect(panel, node, "set_visible", visible) end
      for _, button in ipairs(tab_view.actions) do
        expect(panel, button, "set_visible", visible)
        expect(panel, button, "set_disabled", not visible)
      end
    end
    expect(panel, panel._status, "set_text", view.status)
    expect(panel, panel._body_score_value, "set_text", hud_view.score_text)
    expect(panel, panel._body_segment_value, "set_text", hud_view.segment_count_text)
    expect(panel, panel._attr_rows[1].value, "set_text", hud_view.attributes.speed_tier_text)
    expect(panel, panel._attr_rows[2].value, "set_text", hud_view.attributes.size_tier_text)
    expect(panel, panel._attr_rows[3].value, "set_text", hud_view.attributes.magnet_tier_text)
  end)
end

return GmPanel
