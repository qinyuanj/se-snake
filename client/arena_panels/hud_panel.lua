-- EggyUI HUD 面板：Init 经注入工厂创建并缓存节点句柄，运行期只原地更新文本与布局字段。
--
-- 信息密度：左侧冷暗主卡展开 5 行（积分、蛇身节、速度、体型、吸收）+ 下方 6 行状态卡（无激活时整卡隐藏）；
-- 右上头顶技能卡在未持有技能时整卡隐藏，持有技能时显示圆形底槽与图标。
local HudConfig = require("client.arena_panels.hud_config")
local HudModel = require("client.arena_panels.hud_model")
local Layout = require("client.arena_panels.ui_layout")
local LayoutUtil = require("client.arena_panels.layout_util")
local PanelRuntime = require("client.arena_panels.panel_runtime")
local Tokens = require("client.arena_panels.ui_tokens")
local Spoke = require("common.packages.spoke.api")

local round4 = LayoutUtil.round4
local valid_resolution = LayoutUtil.valid_resolution
local scaled_font = LayoutUtil.scaled_font

local MIN_FONT_SIZE = 12
local CAPTION_WIDTH = 72
local CAPTION_MIN_WIDTH = 48
local VALUE_GAP = 8
local STATUS_ICON_SIZE = 24
local STATUS_NAME_WIDTH = 88
local SKILL_CAPTION_HEIGHT = 24
local SKILL_SLOT_SIZE = 68
local SKILL_ICON_GAP = 8
local SKILL_NAME_HEIGHT = 24
local EMPTY_TEXT = ""

---@class ClientHudNodeAdapter
---@field set_text fun(self: ClientHudNodeAdapter, text: string)
---@field set_image fun(self: ClientHudNodeAdapter, image: string)
---@field set_visible fun(self: ClientHudNodeAdapter, visible: boolean)
---@field set_position fun(self: ClientHudNodeAdapter, x: number, y: number)
---@field set_size fun(self: ClientHudNodeAdapter, width: number, height: number)
---@field set_font_size fun(self: ClientHudNodeAdapter, size: integer)

---@class ClientHudUiFactory: ClientPanelFactory
---@field create_label fun(self: ClientHudUiFactory, name: string, options: table?): ClientHudNodeAdapter?
---@field create_image fun(self: ClientHudUiFactory, name: string, options: table?): ClientHudNodeAdapter?
---@field set_layout_size (fun(self: ClientHudUiFactory, screen_width: number, screen_height: number))?

---@class ClientHudStatRow
---@field caption ClientHudNodeAdapter
---@field value ClientHudNodeAdapter

---@class ClientHudStatusRow
---@field icon ClientHudNodeAdapter
---@field icon_image string
---@field name ClientHudNodeAdapter
---@field time ClientHudNodeAdapter

---@class ClientHudPanel: ClientPanelRuntime
---@field _factory ClientHudUiFactory
---@field _model ClientHudModel
---@field _initialized boolean
---@field _visible SpokeState
---@field _width SpokeState
---@field _height SpokeState
---@field _layout_width number?
---@field _layout_height number?
---@field _layout_mask integer?
---@field _frame ClientUiLayoutFrame
---@field _card_bg ClientHudNodeAdapter
---@field _status_bg ClientHudNodeAdapter
---@field _skill_bg ClientHudNodeAdapter
---@field _stat_rows ClientHudStatRow[]
---@field _status_rows ClientHudStatusRow[]
---@field _skill_caption ClientHudNodeAdapter
---@field _skill_slot_bg ClientHudNodeAdapter
---@field _skill_icon ClientHudNodeAdapter
---@field _skill_name ClientHudNodeAdapter
local HudPanel = {}
HudPanel.__index = HudPanel

---@param node ClientHudNodeAdapter?
---@param name string
---@return ClientHudNodeAdapter
local function require_node(node, name)
  if node == nil then
    error("UI 工厂创建节点失败: " .. name, 3)
  end
  return node
end

local function reflow_status_rows(panel, mask)
  if panel._status_layout_ready ~= true then
    return
  end
  local status_rows = panel._status_rows
  local pad = panel._status_pad
  local row_h = panel._status_row_h
  local gap = panel._status_row_gap
  local active_count = 0
  for i = 1, #status_rows do
    local row = status_rows[i]
    if mask & (1 << (i - 1)) ~= 0 then
      active_count = active_count + 1
      local row_y = pad + (active_count - 1) * (row_h + gap)
      PanelRuntime.expect(panel, row.icon, "set_position", pad, row_y + panel._status_icon_y_off)
      PanelRuntime.expect(panel, row.name, "set_position", panel._status_name_x, row_y)
      PanelRuntime.expect(panel, row.time, "set_position", panel._status_time_x, row_y)
    end
  end
  local box_h = panel._status_box_full_h
  if active_count > 0 then
    box_h = pad * 2 + active_count * row_h + (active_count - 1) * gap
  end
  PanelRuntime.expect(panel, panel._status_bg, "set_position", panel._status_box_x, panel._status_box_y, panel._layout_height)
  PanelRuntime.expect(panel, panel._status_bg, "set_size", panel._status_box_w, box_h)
end

local function project_stat_visibility(panel, visible)
  PanelRuntime.expect(panel, panel._card_bg, "set_visible", visible)
  for _, row in ipairs(panel._stat_rows) do
    PanelRuntime.expect(panel, row.caption, "set_visible", visible)
    PanelRuntime.expect(panel, row.value, "set_visible", visible)
  end
end

local function project_skill_visibility(panel, visible, has_skill, icon)
  local shown = visible and has_skill
  PanelRuntime.expect(panel, panel._skill_bg, "set_visible", shown)
  PanelRuntime.expect(panel, panel._skill_caption, "set_visible", shown)
  PanelRuntime.expect(panel, panel._skill_slot_bg, "set_visible", shown)
  PanelRuntime.expect(panel, panel._skill_name, "set_visible", shown)
  PanelRuntime.expect(panel, panel._skill_icon, "set_visible", shown and icon ~= nil and icon ~= EMPTY_TEXT)
end

local function project_status_visibility(panel, visible, mask)
  PanelRuntime.expect(panel, panel._status_bg, "set_visible", visible and mask ~= 0)
  for index, row in ipairs(panel._status_rows) do
    local shown = visible and mask & (1 << (index - 1)) ~= 0
    PanelRuntime.expect(panel, row.name, "set_visible", shown)
    PanelRuntime.expect(panel, row.time, "set_visible", shown)
    PanelRuntime.expect(panel, row.icon, "set_visible", shown and row.icon_image ~= EMPTY_TEXT)
  end
end

---@param factory ClientHudUiFactory
---@return ClientHudPanel
function HudPanel.new(factory)
  if type(factory) ~= "table"
    or type(factory.create_label) ~= "function"
    or type(factory.create_image) ~= "function"
  then
    error("HudPanel.new 需要注入提供 create_label/create_image 的 UI 工厂", 2)
  end
  return setmetatable({
    _factory = PanelRuntime.factory(factory),
    _model = HudModel.new(),
    _initialized = false,
    _frame = Layout.new_frame(),
    _stat_rows = {},
    _status_rows = {},
    _visible = Spoke.State.new(),
    _width = Spoke.State.new(0),
    _height = Spoke.State.new(0),
    _status_layout_ready = false,
    _projection = PanelRuntime.new_projection(),
    _retry_state = Spoke.State.new(0),
  }, HudPanel)
end

---@return ClientHudPanel
function HudPanel:Init()
  if self._initialized or self._disposed then
    return self
  end
  PanelRuntime.init(self)
  local factory = self._factory
  local card_bg = require_node(factory:create_image("hud_card_bg", {
    color = Tokens.COLOR.HUD_SURFACE,
    image = Tokens.ASSET.ROUND_RECT,
    opacity = Tokens.OPACITY.HUD_SURFACE,
    stretch = Tokens.STRETCH.HUD_CARD,
    z_order = Tokens.Z.HUD_BG,
  }), "hud_card_bg")
  local status_bg = require_node(factory:create_image("hud_status_bg", {
    color = Tokens.COLOR.HUD_SURFACE,
    image = Tokens.ASSET.ROUND_RECT,
    opacity = Tokens.OPACITY.HUD_SURFACE,
    stretch = Tokens.STRETCH.HUD_CARD,
    z_order = Tokens.Z.HUD_BG,
  }), "hud_status_bg")
  local skill_bg = require_node(factory:create_image("hud_skill_bg", {
    color = Tokens.COLOR.HUD_SURFACE,
    image = Tokens.ASSET.ROUND_RECT,
    opacity = Tokens.OPACITY.HUD_SURFACE,
    stretch = Tokens.STRETCH.HUD_CARD,
    z_order = Tokens.Z.HUD_BG,
  }), "hud_skill_bg")
  card_bg:set_visible(false)
  status_bg:set_visible(false)
  skill_bg:set_visible(false)
  self._card_bg = card_bg
  self._status_bg = status_bg
  self._skill_bg = skill_bg

  local stat_rows = self._stat_rows
  for i = 1, #HudConfig.STAT_ROWS do
    local key = HudConfig.STAT_ROWS[i]
    local caption = require_node(
      factory:create_label("stat_" .. key.id .. "_caption", {
        parent = card_bg,
        color = Tokens.COLOR.HUD_LABEL,
        font_size = Tokens.FONT_SIZE.CAPTION,
        align_h = "left",
        align_v = "center",
        z_order = Tokens.Z.HUD_CONTENT,
      }),
      "stat_caption_" .. key.id
    )
    local value = require_node(
      factory:create_label("stat_" .. key.id .. "_value", {
        parent = card_bg,
        color = key.accent and Tokens.COLOR.HUD_ACCENT or Tokens.COLOR.HUD_TEXT,
        bold = true,
        font_size = Tokens.FONT_SIZE.BODY,
        align_h = "right",
        align_v = "center",
        z_order = Tokens.Z.HUD_CONTENT,
      }),
      "stat_value_" .. key.id
    )
    PanelRuntime.init_text(self, caption, key.label)
    caption:set_visible(false)
    value:set_text(EMPTY_TEXT)
    value:set_visible(false)
    stat_rows[i] = { caption = caption, value = value }
  end

  local skill_caption = require_node(factory:create_label("skill_caption", {
    parent = skill_bg,
    color = Tokens.COLOR.HUD_ACCENT,
    bold = true,
    font_size = Tokens.FONT_SIZE.CAPTION,
    align_h = "center",
    align_v = "center",
    z_order = Tokens.Z.HUD_CONTENT,
  }), "skill_caption")
  PanelRuntime.init_text(self, skill_caption, HudConfig.SKILL_CAPTION)
  skill_caption:set_visible(false)
  local skill_slot_bg = require_node(factory:create_image("skill_slot_bg", {
    parent = skill_bg,
    image = Tokens.ASSET.SKILL_SLOT,
    color = Tokens.COLOR.HUD_SLOT,
    z_order = Tokens.Z.HUD_CONTENT,
  }), "skill_slot_bg")
  skill_slot_bg:set_visible(false)
  local skill_icon = require_node(factory:create_image("skill_icon", {
    parent = skill_bg,
    image = EMPTY_TEXT,
    z_order = Tokens.Z.HUD_ACCENT,
  }), "skill_icon")
  skill_icon:set_image(EMPTY_TEXT)
  skill_icon:set_visible(false)
  local skill_name = require_node(factory:create_label("skill_name", {
    parent = skill_bg,
    color = Tokens.COLOR.HUD_TEXT,
    bold = true,
    font_size = Tokens.FONT_SIZE.CAPTION,
    align_h = "center",
    align_v = "center",
    z_order = Tokens.Z.HUD_CONTENT,
  }), "skill_name")
  skill_name:set_text(EMPTY_TEXT)
  skill_name:set_visible(false)
  self._skill_caption = skill_caption
  self._skill_slot_bg = skill_slot_bg
  self._skill_icon = skill_icon
  self._skill_name = skill_name

  local status_rows = self._status_rows
  for i = 1, #HudConfig.STATUS_ROWS do
    local key = HudConfig.STATUS_ROWS[i]
    local icon_image = key.icon or EMPTY_TEXT
    local icon = require_node(factory:create_image("status_" .. key.id .. "_icon", {
      parent = status_bg,
      image = icon_image,
      z_order = Tokens.Z.HUD_CONTENT,
    }), "status_icon_" .. key.id)
    local name = require_node(factory:create_label("status_" .. key.id .. "_name", {
      parent = status_bg,
      color = Tokens.COLOR.HUD_LABEL,
      font_size = Tokens.FONT_SIZE.CAPTION,
      align_h = "left",
      align_v = "center",
      z_order = Tokens.Z.HUD_CONTENT,
    }), "status_name_" .. key.id)
    local time = require_node(factory:create_label("status_" .. key.id .. "_time", {
      parent = status_bg,
      color = Tokens.COLOR.HUD_TEXT,
      bold = true,
      font_size = Tokens.FONT_SIZE.CAPTION,
      align_h = "right",
      align_v = "center",
      z_order = Tokens.Z.HUD_CONTENT,
    }), "status_time_" .. key.id)
    icon:set_image(icon_image)
    icon:set_visible(false)
    PanelRuntime.init_text(self, name, key.label)
    name:set_visible(false)
    time:set_text(EMPTY_TEXT)
    time:set_visible(false)
    status_rows[i] = {
      icon = icon,
      icon_image = icon_image,
      name = name,
      time = time,
    }
  end
  self._initialized = true
  return self
end

---@type fun(panel: ClientHudPanel)
local project

---@param source table?
---@return table
function HudPanel:Update(source)
  if self._disposed then
    return self._model:view()
  end
  if not self._initialized then
    error("HudPanel 需先调用 Init", 2)
  end
  local view = self._model:update(source)
  if self._visible:now() == nil then
    self._visible:set(true)
  end
  PanelRuntime.sync(self, project)
  return view
end

---@param visible boolean
---@return boolean
function HudPanel:set_visible(visible)
  if self._disposed then
    return true
  end
  if not self._initialized then
    error("HudPanel 需先调用 Init", 2)
  end
  visible = visible == true
  self._visible:set(visible)
  PanelRuntime.sync(self, project)
  return true
end

HudPanel.dispose = PanelRuntime.dispose
HudPanel._projection_clean = PanelRuntime.clean
HudPanel._projection_hidden = PanelRuntime.hidden
HudPanel._request_projection_retry = PanelRuntime.request_retry

local function set_resolution(panel, width, height)
  panel._width:set(width)
  panel._height:set(height)
end

---@param sw number
---@param sh number
---@return boolean
function HudPanel:Relayout(sw, sh)
  if self._disposed then
    return valid_resolution(sw) and valid_resolution(sh)
  end
  if not self._initialized then
    error("HudPanel 需先调用 Init", 2)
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
  local pad = frame.hud_pad
  local row_height = frame.hud_row_height
  local row_gap = frame.hud_row_gap
  local value_gap = math.max(4, round4(VALUE_GAP * scale))
  local caption_font = scaled_font(Tokens.FONT_SIZE.CAPTION, scale, MIN_FONT_SIZE)
  local value_font = scaled_font(Tokens.FONT_SIZE.BODY, scale, MIN_FONT_SIZE)

  local card = frame.hud_card
  PanelRuntime.expect(self, self._card_bg, "set_position", card.x, card.y, sh)
  PanelRuntime.expect(self, self._card_bg, "set_size", card.w, card.h)
  local inner_w = card.w - pad * 2
  local caption_width = math.max(CAPTION_MIN_WIDTH, round4(CAPTION_WIDTH * scale))
  if caption_width > inner_w - value_gap - 32 then
    caption_width = math.max(32, math.floor(inner_w * 0.48))
  end
  local value_width = math.tointeger(math.max(1, inner_w - caption_width - value_gap))
  local stat_rows = self._stat_rows
  for i = 1, #stat_rows do
    local row = stat_rows[i]
    local row_y = pad + (i - 1) * (row_height + row_gap)
    PanelRuntime.expect(self, row.caption, "set_position", pad, row_y)
    PanelRuntime.expect(self, row.caption, "set_size", caption_width, row_height)
    PanelRuntime.expect(self, row.caption, "set_font_size", caption_font)
    PanelRuntime.expect(self, row.value, "set_position", pad + caption_width + value_gap, row_y)
    PanelRuntime.expect(self, row.value, "set_size", value_width, row_height)
    PanelRuntime.expect(self, row.value, "set_font_size", value_font)
  end

  local status = frame.hud_status
  PanelRuntime.expect(self, self._status_bg, "set_position", status.x, status.y, sh)
  PanelRuntime.expect(self, self._status_bg, "set_size", status.w, status.h)
  local status_pad = frame.status_pad
  local status_height = frame.status_row_height
  local status_gap = frame.status_row_gap
  local status_inner_w = status.w - status_pad * 2
  local status_icon_size = math.max(12, math.min(status_height, round4(STATUS_ICON_SIZE * scale)))
  local status_name_width = math.min(
    math.max(48, round4(STATUS_NAME_WIDTH * scale)),
    math.max(36, math.floor((status_inner_w - status_icon_size - value_gap * 2) * 0.56))
  )
  local status_time_width = math.tointeger(math.max(
    1,
    status_inner_w - status_icon_size - status_name_width - value_gap * 2
  ))
  local status_icon_y_off = math.floor((status_height - status_icon_size) * 0.5)
  local status_name_x = status_pad + status_icon_size + value_gap
  local status_time_x = status_name_x + status_name_width + value_gap
  local status_rows = self._status_rows
  for i = 1, #status_rows do
    local row = status_rows[i]
    local row_y = status_pad + (i - 1) * (status_height + status_gap)
    local icon_y = row_y + status_icon_y_off
    PanelRuntime.expect(self, row.icon, "set_position", status_pad, icon_y)
    PanelRuntime.expect(self, row.icon, "set_size", status_icon_size, status_icon_size)
    PanelRuntime.expect(self, row.name, "set_position", status_name_x, row_y)
    PanelRuntime.expect(self, row.name, "set_size", status_name_width, status_height)
    PanelRuntime.expect(self, row.name, "set_font_size", caption_font)
    PanelRuntime.expect(self, row.time, "set_position", status_time_x, row_y)
    PanelRuntime.expect(self, row.time, "set_size", status_time_width, status_height)
    PanelRuntime.expect(self, row.time, "set_font_size", caption_font)
  end
  self._status_box_x = status.x
  self._status_box_y = status.y
  self._status_box_w = status.w
  self._status_box_full_h = status.h
  self._status_pad = status_pad
  self._status_row_h = status_height
  self._status_row_gap = status_gap
  self._status_icon_y_off = status_icon_y_off
  self._status_name_x = status_name_x
  self._status_time_x = status_time_x
  self._status_layout_ready = true

  local skill = frame.hud_skill
  PanelRuntime.expect(self, self._skill_bg, "set_position", skill.x, skill.y, sh)
  PanelRuntime.expect(self, self._skill_bg, "set_size", skill.w, skill.h)
  local skill_pad = pad
  local skill_caption_height = math.max(16, round4(SKILL_CAPTION_HEIGHT * scale))
  local skill_name_height = math.max(16, round4(SKILL_NAME_HEIGHT * scale))
  local skill_icon_gap = math.max(4, round4(SKILL_ICON_GAP * scale))
  local skill_width = assert(math.tointeger(math.max(1, skill.w - skill_pad * 2)))
  local max_slot = assert(math.tointeger(math.min(
    skill_width,
    skill.h - skill_pad * 2 - skill_caption_height - skill_name_height - skill_icon_gap * 2
  )))
  local slot_size = math.max(24, math.min(round4(SKILL_SLOT_SIZE * scale), max_slot))
  local icon_size = math.max(16, slot_size - 8)
  PanelRuntime.expect(self, self._skill_caption, "set_position", skill_pad, skill_pad)
  PanelRuntime.expect(self, self._skill_caption, "set_size", skill_width, skill_caption_height)
  PanelRuntime.expect(self, self._skill_caption, "set_font_size", caption_font)
  local slot_x = math.floor((skill.w - slot_size) * 0.5)
  local slot_y = skill_pad + skill_caption_height + skill_icon_gap
  PanelRuntime.expect(self, self._skill_slot_bg, "set_position", slot_x, slot_y)
  PanelRuntime.expect(self, self._skill_slot_bg, "set_size", slot_size, slot_size)
  local icon_offset = math.floor((slot_size - icon_size) * 0.5)
  PanelRuntime.expect(self, self._skill_icon, "set_position", slot_x + icon_offset, slot_y + icon_offset)
  PanelRuntime.expect(self, self._skill_icon, "set_size", icon_size, icon_size)
  PanelRuntime.expect(self, self._skill_name, "set_position", skill_pad, slot_y + slot_size + skill_icon_gap)
  PanelRuntime.expect(self, self._skill_name, "set_size", skill_width, skill_name_height)
  PanelRuntime.expect(self, self._skill_name, "set_font_size", caption_font)
end

local function shown_mask(visible, mask)
  return visible and mask or 0
end

local function skill_text(skill)
  return HudConfig.skill_name(skill) or EMPTY_TEXT
end

local function project_layout(self, width, height, mask)
  local layout_changed = self._layout_width ~= width or self._layout_height ~= height
  if layout_changed and valid_resolution(width) and valid_resolution(height) then
    if self._factory.set_layout_size ~= nil then self._factory:set_layout_size(width, height) end
    self._layout_height = height
    relayout(self, width, height)
    self._layout_width = width
  end
  if layout_changed or self._layout_mask ~= mask then
    reflow_status_rows(self, mask)
    self._layout_mask = mask
  end
end

local function project_content(self, visible, mask, held_skill, name)
  local icon = HudConfig.SKILL_ICONS[held_skill]
  project_stat_visibility(self, visible)
  project_skill_visibility(self, visible, held_skill ~= nil, icon)
  project_status_visibility(self, visible, shown_mask(visible, mask))
  PanelRuntime.expect(self, self._skill_name, "set_text", name)
  PanelRuntime.expect(self, self._skill_icon, "set_image", icon or EMPTY_TEXT)
end

project = function(self)
  local mask, skill = self._model:active_status_mask(), self._model._held_skill:now()
  project_layout(self, self._width:now(), self._height:now(), mask)
  project_content(self, self._visible:now() == true, mask, skill, skill_text(skill))
  for index, state in ipairs(self._model._stats) do
    PanelRuntime.expect(self, self._stat_rows[index].value, "set_text", HudModel.stat_text(index, state:now()))
  end
  for index, state in ipairs(self._model._statuses) do
    PanelRuntime.expect(self, self._status_rows[index].time, "set_text", HudModel.status_text(index, state:now()))
  end
end

---@class ClientPanelScope
---@field call fun(self: ClientPanelScope, epoch: any): any
---@field ports fun(self: ClientPanelScope): ClientPanelTickPorts
---@class ClientPanelTickPorts
---@field request_tick fun(self: ClientPanelTickPorts)

---@param builder ClientPanelScope
function HudPanel:attach_spoke(builder)
  if not self._initialized or self._spoke_attached or self._disposed then
    error("HUD 面板必须已初始化、未挂接且未释放", 2)
  end
  local mask = builder:call(Spoke.Memo.new(function(memo) return self._model:active_status_mask(memo) end))
  local skill = builder:call(Spoke.Memo.new(function(memo)
    return skill_text(memo:d(self._model._held_skill))
  end))
  local stats, statuses = {}, {}
  for index, state in ipairs(self._model._stats) do
    stats[index] = builder:call(Spoke.Memo.new(function(memo)
      return HudModel.stat_text(index, memo:d(state))
    end))
  end
  for index, state in ipairs(self._model._statuses) do
    statuses[index] = builder:call(Spoke.Memo.new(function(memo)
      return HudModel.status_text(index, memo:d(state))
    end))
  end
  PanelRuntime.effect(self, builder, function(panel, effect)
    local active_mask, name = effect:d(mask), effect:d(skill)
    project_layout(panel, effect:d(panel._width), effect:d(panel._height), active_mask)
    project_content(panel, effect:d(panel._visible) == true, active_mask, effect:d(panel._model._held_skill), name)
    for index, text in ipairs(stats) do
      PanelRuntime.expect(panel, panel._stat_rows[index].value, "set_text", effect:d(text))
    end
    for index, text in ipairs(statuses) do
      PanelRuntime.expect(panel, panel._status_rows[index].time, "set_text", effect:d(text))
    end
  end)
end

---@return table
function HudPanel:view()
  return self._model:view()
end

return HudPanel
