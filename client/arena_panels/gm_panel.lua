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

local round4 = LayoutUtil.round4
local valid_resolution = LayoutUtil.valid_resolution
local scaled_font = LayoutUtil.scaled_font

local MIN_FONT_SIZE = 12
local ATTR_TIER_KEYS = { "speed_tier_text", "size_tier_text", "magnet_tier_text" }

---@class ClientGmNodeAdapter
---@field set_text fun(self: ClientGmNodeAdapter, text: string)
---@field set_visible fun(self: ClientGmNodeAdapter, visible: boolean)
---@field set_position fun(self: ClientGmNodeAdapter, x: number, y: number)
---@field set_size fun(self: ClientGmNodeAdapter, width: number, height: number)
---@field set_font_size fun(self: ClientGmNodeAdapter, size: integer)
---@field set_rgba fun(self: ClientGmNodeAdapter, rgba: table)
---@field set_text_color fun(self: ClientGmNodeAdapter, rgba: table)
---@field on_click fun(self: ClientGmNodeAdapter, callback: fun())

---@class ClientGmUiFactory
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

---@class ClientGmPanel
---@field _on_open (fun(open: boolean))?
---@field _factory ClientGmUiFactory
---@field _model ClientGmModel
---@field _hud_model table
---@field _on_command (fun(fields: table))?
---@field _initialized boolean
---@field _entry_visible boolean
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

---@param node ClientGmNodeAdapter?
---@param name string
---@return ClientGmNodeAdapter
local function require_node(node, name)
  if node == nil then
    error("UI 工厂创建节点失败: " .. name, 3)
  end
  return node
end

---@param panel ClientGmPanel
---@param fields table
local function emit(panel, fields)
  local handler = panel._on_command
  if handler == nil then
    return
  end
  handler(fields)
end

---@param factory ClientGmUiFactory
---@param name string
---@param parent ClientGmNodeAdapter?
---@param text string
---@param color table
---@param text_color table
---@return ClientGmNodeAdapter
local function make_button(factory, name, parent, text, color, text_color)
  local button = require_node(factory:create_button(name, {
    parent = parent,
    image = Tokens.ASSET.BLOCK,
    color = color,
    text = text,
    text_color = text_color,
    font_size = Tokens.FONT_SIZE.CAPTION,
    stretch = Tokens.STRETCH.GM_BLOCK,
    z_order = Tokens.Z.PANEL_CONTENT,
  }), name)
  button:set_visible(true)
  return button
end

---@param factory ClientGmUiFactory
---@param name string
---@param parent ClientGmNodeAdapter
---@param text string
---@param color table
---@param bold boolean
---@return ClientGmNodeAdapter
local function make_label(factory, name, parent, text, color, bold)
  local label = require_node(factory:create_label(name, {
    parent = parent,
    text = text,
    color = color,
    bold = bold,
    font_size = Tokens.FONT_SIZE.CAPTION,
    z_order = Tokens.Z.PANEL_LABEL,
  }), name)
  label:set_visible(true)
  return label
end

---@param controls ClientGmNodeAdapter[]
---@param node ClientGmNodeAdapter
---@return ClientGmNodeAdapter
local function track(controls, node)
  controls[#controls + 1] = node
  node:set_visible(true)
  return node
end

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
    _factory = factory,
    _model = GmModel.new(),
    _hud_model = HudModel.new(),
    _on_command = on_command,
    _on_open = on_open,
    _initialized = false,
    _entry_visible = on_open == nil,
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
  if self._initialized then
    return self
  end
  local factory = self._factory
  local tabs_cfg = GmConfig.TABS
  local attrs_cfg = GmConfig.ATTRIBUTES
  local skills_cfg = GmConfig.SKILLS
  local quick_cfg = GmConfig.QUICK

  local toggle = require_node(factory:create_button("gm_toggle", {
    image = Tokens.ASSET.BLOCK,
    color = Tokens.COLOR.GM_BTN,
    text = GmConfig.TOGGLE_TEXT,
    text_color = Tokens.COLOR.GM_TEXT,
    font_size = Tokens.FONT_SIZE.BUTTON,
    stretch = Tokens.STRETCH.GM_BLOCK,
    z_order = Tokens.Z.PANEL_CONTENT,
  }), "gm_toggle")
  toggle:set_visible(self._entry_visible)
  toggle:on_click(function()
    if not self._entry_visible then
      return
    end
    if self._on_open ~= nil then
      self._on_open(true)
      return
    end
    self._model:toggle()
    self:_apply_state()
  end)
  self._toggle = toggle

  local drawer = require_node(factory:create_container("gm_drawer", {
    z_order = Tokens.Z.PANEL_BG,
  }), "gm_drawer")
  drawer:set_visible(false)
  self._drawer = drawer

  local drawer_bg = require_node(factory:create_image("gm_drawer_bg", {
    parent = drawer,
    image = Tokens.ASSET.BLOCK,
    color = Tokens.COLOR.GM_SURFACE,
    opacity = Tokens.OPACITY.GM_SURFACE,
    stretch = Tokens.STRETCH.GM_BLOCK,
    z_order = Tokens.Z.PANEL_BG,
  }), "gm_drawer_bg")
  drawer_bg:set_visible(true)
  self._drawer_bg = drawer_bg

  local title = require_node(factory:create_label("gm_title", {
    parent = drawer,
    text = GmConfig.TITLE,
    color = Tokens.COLOR.GM_TEXT,
    bold = true,
    font_size = Tokens.FONT_SIZE.SUBTITLE,
    z_order = Tokens.Z.PANEL_LABEL,
  }), "gm_title")
  title:set_visible(true)
  self._title = title

  local collapse = make_button(
    factory,
    "gm_collapse",
    drawer,
    GmConfig.COLLAPSE_TEXT,
    Tokens.COLOR.GM_BTN,
    Tokens.COLOR.GM_SUB
  )
  collapse:on_click(function()
    if self._on_open ~= nil then
      self._on_open(false)
      return
    end
    self._model:set_open(false)
    self:_apply_state()
  end)
  self._collapse = collapse

  local status = make_label(
    factory,
    "gm_status",
    drawer,
    GmConfig.IDLE_STATUS,
    Tokens.COLOR.GM_SUB,
    false
  )
  self._status = status
  self._drawer_parts = { drawer_bg, title, collapse, status }

  local tab_views = {}
  for i = 1, #tabs_cfg do
    local def = tabs_cfg[i]
    ---@cast def ClientGmTabDef
    local tab_name = "gm_tab_" .. def.id
    local tab_button = make_button(
      factory,
      tab_name,
      drawer,
      def.label,
      Tokens.COLOR.GM_TAB_INACTIVE,
      Tokens.COLOR.GM_SUB
    )
    local tab_id = def.id
    tab_button:on_click(function()
      self._model:set_tab(tab_id)
      self:_apply_state()
    end)
    local page_name = "gm_page_" .. tab_id
    local page = require_node(factory:create_container(page_name, {
      parent = drawer,
      z_order = Tokens.Z.PANEL_BG,
    }), page_name)
    page:set_visible(false)
    local controls = {}
    local view = {
      id = tab_id,
      button = tab_button,
      page = page,
      controls = controls,
    }

    if tab_id == "attr" then
      local attr_rows = {}
      for j = 1, #attrs_cfg do
        local attr_def = attrs_cfg[j]
        ---@cast attr_def ClientGmAttrDef
        local prefix = "gm_attr_" .. attr_def.id
        local label = make_label(
          factory,
          prefix .. "_label",
          page,
          attr_def.label,
          Tokens.COLOR.GM_TEXT,
          false
        )
        local value = make_label(
          factory,
          prefix .. "_value",
          page,
          "0",
          Tokens.COLOR.GM_TEXT,
          true
        )
        local minus = make_button(
          factory,
          prefix .. "_minus",
          page,
          "-1",
          Tokens.COLOR.GM_BTN,
          Tokens.COLOR.GM_NEG
        )
        local plus = make_button(
          factory,
          prefix .. "_plus",
          page,
          "+1",
          Tokens.COLOR.GM_BTN,
          Tokens.COLOR.GM_POS
        )
        local action = attr_def.action
        minus:on_click(function()
          emit(self, { action = action, value = -1 })
        end)
        plus:on_click(function()
          emit(self, { action = action, value = 1 })
        end)
        attr_rows[#attr_rows + 1] = {
          label = label,
          value = value,
          minus = minus,
          plus = plus,
        }
        track(controls, label)
        track(controls, value)
        track(controls, minus)
        track(controls, plus)
      end
      local attr_max = make_button(
        factory,
        "gm_attr_max",
        page,
        GmConfig.ATTR_MAX_TEXT,
        Tokens.COLOR.GM_BTN,
        Tokens.COLOR.GM_POS
      )
      attr_max:on_click(function()
        for k = 1, #attrs_cfg do
          local item = attrs_cfg[k]
          ---@cast item ClientGmAttrDef
          emit(self, { action = item.max_action })
        end
      end)
      self._attr_rows = attr_rows
      self._attr_max = attr_max
      track(controls, attr_max)
    elseif tab_id == "body" then
      local score_label = make_label(
        factory,
        "gm_body_score_label",
        page,
        GmConfig.BODY_SCORE_LABEL,
        Tokens.COLOR.GM_TEXT,
        false
      )
      local score_value = make_label(
        factory,
        "gm_body_score_value",
        page,
        "0",
        Tokens.COLOR.GM_TEXT,
        true
      )
      local score_minus = make_button(
        factory,
        "gm_body_score_minus",
        page,
        GmConfig.BODY_SCORE_MINUS_TEXT,
        Tokens.COLOR.GM_BTN,
        Tokens.COLOR.GM_NEG
      )
      local score_plus = make_button(
        factory,
        "gm_body_score_plus",
        page,
        GmConfig.BODY_SCORE_PLUS_TEXT,
        Tokens.COLOR.GM_BTN,
        Tokens.COLOR.GM_POS
      )
      local score_set = make_button(
        factory,
        "gm_body_score_set",
        page,
        GmConfig.BODY_SCORE_SET_TEXT,
        Tokens.COLOR.GM_BTN,
        Tokens.COLOR.GM_TEXT
      )
      score_minus:on_click(function()
        emit(self, { action = "score.delta", value = -100 })
      end)
      score_plus:on_click(function()
        emit(self, { action = "score.delta", value = 100 })
      end)
      score_set:on_click(function()
        emit(self, { action = "score.set", value = 9999 })
      end)
      local segment_label = make_label(
        factory,
        "gm_body_segment_label",
        page,
        GmConfig.BODY_SEGMENT_LABEL,
        Tokens.COLOR.GM_TEXT,
        false
      )
      local segment_value = make_label(
        factory,
        "gm_body_segment_value",
        page,
        "0",
        Tokens.COLOR.GM_SUB,
        false
      )
      self._body_score_label = score_label
      self._body_score_value = score_value
      self._body_score_minus = score_minus
      self._body_score_plus = score_plus
      self._body_score_set = score_set
      self._body_segment_label = segment_label
      self._body_segment_value = segment_value
      track(controls, score_label)
      track(controls, score_value)
      track(controls, score_minus)
      track(controls, score_plus)
      track(controls, score_set)
      track(controls, segment_label)
      track(controls, segment_value)
    elseif tab_id == "skill" then
      local skill_buttons = {}
      for j = 1, #skills_cfg do
        local skill_def = skills_cfg[j]
        ---@cast skill_def ClientGmSkillDef
        local button = make_button(
          factory,
          "gm_skill_" .. skill_def.id,
          page,
          skill_def.label,
          Tokens.COLOR.GM_BTN,
          Tokens.COLOR.GM_TEXT
        )
        local skill_id = skill_def.id
        button:on_click(function()
          emit(self, { action = "skill.grant", skill = skill_id })
        end)
        skill_buttons[#skill_buttons + 1] = button
        track(controls, button)
      end
      local skill_clear = make_button(
        factory,
        "gm_skill_clear",
        page,
        GmConfig.SKILL_CLEAR_TEXT,
        Tokens.COLOR.GM_BTN,
        Tokens.COLOR.GM_NEG
      )
      skill_clear:on_click(function()
        emit(self, { action = "skill.clear" })
      end)
      self._skill_buttons = skill_buttons
      self._skill_clear = skill_clear
      track(controls, skill_clear)
    elseif tab_id == "immortal" then
      local immortal_label = make_label(
        factory,
        "gm_immortal_label",
        page,
        GmConfig.IMMORTAL_LABEL,
        Tokens.COLOR.GM_TEXT,
        false
      )
      local immortal_on = make_button(
        factory,
        "gm_immortal_on",
        page,
        GmConfig.IMMORTAL_ON_TEXT,
        Tokens.COLOR.GM_BTN,
        Tokens.COLOR.GM_POS
      )
      local immortal_off = make_button(
        factory,
        "gm_immortal_off",
        page,
        GmConfig.IMMORTAL_OFF_TEXT,
        Tokens.COLOR.GM_BTN,
        Tokens.COLOR.GM_NEG
      )
      immortal_on:on_click(function()
        emit(self, { action = "immortal.on", value = 10 })
      end)
      immortal_off:on_click(function()
        emit(self, { action = "immortal.off" })
      end)
      self._immortal_label = immortal_label
      self._immortal_on = immortal_on
      self._immortal_off = immortal_off
      track(controls, immortal_label)
      track(controls, immortal_on)
      track(controls, immortal_off)
    elseif tab_id == "quick" then
      local quick_buttons = {}
      for j = 1, #quick_cfg do
        local quick_def = quick_cfg[j]
        ---@cast quick_def ClientGmQuickDef
        local text_color = Tokens.COLOR.GM_TEXT
        if quick_def.id == "kill" or quick_def.id == "clear" then
          text_color = Tokens.COLOR.GM_NEG
        end
        local button = make_button(
          factory,
          "gm_quick_" .. quick_def.id,
          page,
          quick_def.label,
          Tokens.COLOR.GM_BTN,
          text_color
        )
        local action = quick_def.action
        button:on_click(function()
          emit(self, { action = action })
        end)
        quick_buttons[#quick_buttons + 1] = button
        track(controls, button)
      end
      self._quick_buttons = quick_buttons
    end

    tab_views[#tab_views + 1] = view
  end
  self._tab_views = tab_views

  self._initialized = true
  self:_apply_state()
  return self
end

---按模型状态同步入口、抽屉、Tab 与事件页可见性。
function GmPanel:_apply_state()
  local open = self._model:is_open()
  self._toggle:set_visible(self._entry_visible and not open)
  self._drawer:set_visible(open)
  local parts = self._drawer_parts
  for i = 1, #parts do
    parts[i]:set_visible(open)
  end
  local active_tab = self._model:tab()
  local views = self._tab_views
  for i = 1, #views do
    local view = views[i]
    local active = view.id == active_tab
    local visible = open and active
    view.button:set_visible(open)
    if active then
      view.button:set_rgba(Tokens.COLOR.GM_TAB_ACTIVE)
      view.button:set_text_color(Tokens.COLOR.GM_TEXT)
    else
      view.button:set_rgba(Tokens.COLOR.GM_TAB_INACTIVE)
      view.button:set_text_color(Tokens.COLOR.GM_SUB)
    end
    view.page:set_visible(visible)
    local controls = view.controls
    for c = 1, #controls do
      controls[c]:set_visible(visible)
    end
  end
end

---收起抽屉（模态面板出现时由宿主调用）。
function GmPanel:collapse()
  self._model:set_open(false)
  self:_apply_state()
end

---控制入口 chip 的可见性；抽屉展开时入口恒隐藏。
---@param visible boolean
function GmPanel:set_entry_visible(visible)
  self._entry_visible = visible == true
  self:_apply_state()
end

function GmPanel:set_mode(entry_visible, open)
  self._entry_visible = entry_visible
  self._model:set_open(open)
  self:_apply_state()
end

---@param source table?
---@return table
function GmPanel:Update(source)
  if not self._initialized then
    error("GmPanel 需先调用 Init", 2)
  end
  local view = self._hud_model:update(source)
  local attributes = view.attributes
  local attr_rows = self._attr_rows
  for i = 1, #attr_rows do
    attr_rows[i].value:set_text(attributes[ATTR_TIER_KEYS[i]])
  end
  self._body_score_value:set_text(view.score_text)
  self._body_segment_value:set_text(view.segment_count_text)
  self._status:set_text(self._model:status())
  self:_apply_state()
  return view
end

---@param status string
function GmPanel:set_status(status)
  self._model:set_status(status)
end

---@param panel ClientGmPanel
---@param inner_width number
---@param scale number
---@param caption_font integer
---@param gap number
---@param row_height number
local function layout_attr_page(panel, inner_width, scale, caption_font, gap, row_height)
  local label_width = round4(GmConfig.ATTR_LABEL_WIDTH * scale)
  if label_width < 1 then
    label_width = 1
  end
  local value_width = round4(GmConfig.ATTR_VALUE_WIDTH * scale)
  if value_width < 1 then
    value_width = 1
  end
  local button_width = round4(GmConfig.ATTR_BUTTON_WIDTH * scale)
  local max_button_width = math.floor((inner_width - label_width - value_width - gap * 3) / 2)
  if max_button_width < 1 then
    max_button_width = 1
  end
  if button_width > max_button_width then
    button_width = max_button_width
  end
  local rows = panel._attr_rows
  for i = 1, #rows do
    local row = rows[i]
    local row_y = (i - 1) * (row_height + gap)
    row.label:set_position(0, row_y)
    row.label:set_size(label_width, row_height)
    row.label:set_font_size(caption_font)
    local value_x = label_width + gap
    row.value:set_position(value_x, row_y)
    row.value:set_size(value_width, row_height)
    row.value:set_font_size(caption_font)
    local minus_x = value_x + value_width + gap
    row.minus:set_position(minus_x, row_y)
    row.minus:set_size(button_width, row_height)
    row.minus:set_font_size(caption_font)
    local plus_x = minus_x + button_width + gap
    row.plus:set_position(plus_x, row_y)
    row.plus:set_size(button_width, row_height)
    row.plus:set_font_size(caption_font)
  end
  local max_y = #rows * (row_height + gap)
  panel._attr_max:set_position(0, max_y)
  panel._attr_max:set_size(inner_width, row_height)
  panel._attr_max:set_font_size(caption_font)
end

---@param panel ClientGmPanel
---@param inner_width number
---@param scale number
---@param caption_font integer
---@param gap number
---@param row_height number
local function layout_body_page(panel, inner_width, scale, caption_font, gap, row_height)
  ---@type number
  local label_width = round4(GmConfig.BODY_LABEL_WIDTH * scale)
  if label_width < 1 then
    label_width = 1
  end
  if label_width > inner_width then
    label_width = inner_width
  end
  local value_width = inner_width - label_width - gap
  if value_width < 1 then
    value_width = 1
  end
  local value_x = label_width + gap
  local score_label = panel._body_score_label
  score_label:set_position(0, 0)
  score_label:set_size(label_width, row_height)
  score_label:set_font_size(caption_font)
  local score_value = panel._body_score_value
  score_value:set_position(value_x, 0)
  score_value:set_size(value_width, row_height)
  score_value:set_font_size(caption_font)
  local action_y = row_height + gap
  local button_width = math.floor((inner_width - gap * 2) / 3)
  if button_width < 1 then
    button_width = 1
  end
  local score_minus = panel._body_score_minus
  score_minus:set_position(0, action_y)
  score_minus:set_size(button_width, row_height)
  score_minus:set_font_size(caption_font)
  local second_x = button_width + gap
  local score_plus = panel._body_score_plus
  score_plus:set_position(second_x, action_y)
  score_plus:set_size(button_width, row_height)
  score_plus:set_font_size(caption_font)
  local third_x = second_x + button_width + gap
  local score_set = panel._body_score_set
  score_set:set_position(third_x, action_y)
  score_set:set_size(button_width, row_height)
  score_set:set_font_size(caption_font)
  local second_row_y = action_y + row_height + gap
  local segment_label = panel._body_segment_label
  segment_label:set_position(0, second_row_y)
  segment_label:set_size(label_width, row_height)
  segment_label:set_font_size(caption_font)
  local segment_value = panel._body_segment_value
  segment_value:set_position(value_x, second_row_y)
  segment_value:set_size(value_width, row_height)
  segment_value:set_font_size(caption_font)
end

---@param panel ClientGmPanel
---@param inner_width number
---@param caption_font integer
---@param gap number
---@param row_height number
local function layout_skill_page(panel, inner_width, caption_font, gap, row_height)
  local columns = GmConfig.SKILL_COLUMNS
  local buttons = panel._skill_buttons
  local rows = math.ceil(#buttons / columns)
  local button_width = math.floor((inner_width - gap * (columns - 1)) / columns)
  if button_width < 1 then
    button_width = 1
  end
  for i = 1, #buttons do
    local zero_based = i - 1
    local column = zero_based % columns
    local row = math.floor(zero_based / columns)
    local button = buttons[i]
    button:set_position(column * (button_width + gap), row * (row_height + gap))
    button:set_size(button_width, row_height)
    button:set_font_size(caption_font)
  end
  local clear_y = rows * (row_height + gap)
  local skill_clear = panel._skill_clear
  skill_clear:set_position(0, clear_y)
  skill_clear:set_size(inner_width, row_height)
  skill_clear:set_font_size(caption_font)
end

---@param panel ClientGmPanel
---@param inner_width number
---@param caption_font integer
---@param gap number
---@param row_height number
local function layout_immortal_page(panel, inner_width, caption_font, gap, row_height)
  local label = panel._immortal_label
  label:set_position(0, 0)
  label:set_size(inner_width, row_height)
  label:set_font_size(caption_font)
  local button_width = math.floor((inner_width - gap) / 2)
  if button_width < 1 then
    button_width = 1
  end
  local button_y = row_height + gap
  local immortal_on = panel._immortal_on
  immortal_on:set_position(0, button_y)
  immortal_on:set_size(button_width, row_height)
  immortal_on:set_font_size(caption_font)
  local immortal_off = panel._immortal_off
  immortal_off:set_position(button_width + gap, button_y)
  immortal_off:set_size(button_width, row_height)
  immortal_off:set_font_size(caption_font)
end

---@param panel ClientGmPanel
---@param inner_width number
---@param caption_font integer
---@param gap number
---@param row_height number
local function layout_quick_page(panel, inner_width, caption_font, gap, row_height)
  local buttons = panel._quick_buttons
  for i = 1, #buttons do
    local button = buttons[i]
    button:set_position(0, (i - 1) * (row_height + gap))
    button:set_size(inner_width, row_height)
    button:set_font_size(caption_font)
  end
end

---@param sw number
---@param sh number
---@return boolean
function GmPanel:Relayout(sw, sh)
  if not self._initialized then
    error("GmPanel 需先调用 Init", 2)
  end
  if not valid_resolution(sw) or not valid_resolution(sh) then
    return false
  end
  if self._factory.set_layout_size ~= nil then
    self._factory:set_layout_size(sw, sh)
  end
  Layout.compute_into(sw, sh, self._frame)
  local frame = self._frame
  local scale = frame.scale
  local toggle_rect = frame.gm_toggle
  local drawer_rect = frame.gm_drawer
  self._toggle:set_position(toggle_rect.x, toggle_rect.y)
  self._toggle:set_size(toggle_rect.w, toggle_rect.h)
  self._toggle:set_font_size(scaled_font(Tokens.FONT_SIZE.BUTTON, scale, MIN_FONT_SIZE))
  self._drawer:set_position(drawer_rect.x, drawer_rect.y)
  self._drawer:set_size(drawer_rect.w, drawer_rect.h)
  local drawer_bg = self._drawer_bg
  drawer_bg:set_position(0, 0)
  drawer_bg:set_size(drawer_rect.w, drawer_rect.h)
  local pad = math.max(4, round4(GmConfig.PANEL_PAD * scale))
  local gap = math.max(4, round4(GmConfig.GAP * scale))
  local section_gap = math.max(4, round4(GmConfig.SECTION_GAP * scale))
  local header_height = math.max(16, round4(GmConfig.HEADER_HEIGHT * scale))
  local status_height = math.max(12, round4(GmConfig.STATUS_HEIGHT * scale))
  local tab_height = math.max(16, round4(GmConfig.TAB_HEIGHT * scale))
  local row_height = math.max(16, round4(GmConfig.ROW_HEIGHT * scale))
  local inner_width = drawer_rect.w - pad * 2
  if inner_width < 1 then
    inner_width = 1
  end
  local caption_font = scaled_font(Tokens.FONT_SIZE.CAPTION, scale, MIN_FONT_SIZE)
  local subtitle_font = scaled_font(Tokens.FONT_SIZE.SUBTITLE, scale, MIN_FONT_SIZE)
  local collapse_width = math.max(24, round4(GmConfig.COLLAPSE_WIDTH * scale))
  local title_width = inner_width - collapse_width - gap
  if title_width < 1 then
    title_width = 1
  end
  local title = self._title
  title:set_position(pad, pad)
  title:set_size(title_width, header_height)
  title:set_font_size(subtitle_font)
  local collapse = self._collapse
  collapse:set_position(drawer_rect.w - pad - collapse_width, pad)
  collapse:set_size(collapse_width, header_height)
  collapse:set_font_size(caption_font)
  local status_y = pad + header_height + section_gap
  local status = self._status
  status:set_position(pad, status_y)
  status:set_size(inner_width, status_height)
  status:set_font_size(caption_font)
  local tab_y = status_y + status_height + section_gap
  local views = self._tab_views
  local tab_count = #views
  local tab_width = math.floor((inner_width - gap * (tab_count - 1)) / tab_count)
  if tab_width < 1 then
    tab_width = 1
  end
  for i = 1, #views do
    local view = views[i]
    view.button:set_position(pad + (i - 1) * (tab_width + gap), tab_y)
    view.button:set_size(tab_width, tab_height)
    view.button:set_font_size(caption_font)
  end
  local body_y = tab_y + tab_height + section_gap
  local page_height = drawer_rect.h - body_y - pad
  if page_height < 1 then
    page_height = 1
  end
  for i = 1, #views do
    local page = views[i].page
    page:set_position(pad, body_y)
    page:set_size(inner_width, page_height)
  end
  layout_attr_page(self, inner_width, scale, caption_font, gap, row_height)
  layout_body_page(self, inner_width, scale, caption_font, gap, row_height)
  layout_skill_page(self, inner_width, caption_font, gap, row_height)
  layout_immortal_page(self, inner_width, caption_font, gap, row_height)
  layout_quick_page(self, inner_width, caption_font, gap, row_height)
  return true
end

---@return table
function GmPanel:view()
  return self._model:view()
end

return GmPanel

