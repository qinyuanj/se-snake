-- EggyUI HUD 面板：Init 经注入工厂创建并缓存节点句柄，运行期只原地更新文本与布局字段。
--
-- 信息密度：左侧冷暗主卡展开 5 行（积分、蛇身节、速度、体型、吸收）+ 下方 6 行状态卡（无激活时整卡隐藏）；
-- 右上头顶技能卡在未持有技能时整卡隐藏，持有技能时显示圆形底槽与图标。
local HudConfig = require("client.arena_panels.hud_config")
local HudModel = require("client.arena_panels.hud_model")
local Layout = require("client.arena_panels.ui_layout")
local LayoutUtil = require("client.arena_panels.layout_util")
local Tokens = require("client.arena_panels.ui_tokens")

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
local BUFF_KIND = "buff"
local DEBUFF_KIND = "debuff"
local PROTECTION_KIND = "protection"
local EMPTY_TEXT = ""

---@class ClientHudNodeAdapter
---@field set_text fun(self: ClientHudNodeAdapter, text: string)
---@field set_image fun(self: ClientHudNodeAdapter, image: string)
---@field set_visible fun(self: ClientHudNodeAdapter, visible: boolean)
---@field set_position fun(self: ClientHudNodeAdapter, x: number, y: number)
---@field set_size fun(self: ClientHudNodeAdapter, width: number, height: number)
---@field set_font_size fun(self: ClientHudNodeAdapter, size: integer)

---@class ClientHudUiFactory
---@field create_label fun(self: ClientHudUiFactory, name: string, options: table?): ClientHudNodeAdapter?
---@field create_image fun(self: ClientHudUiFactory, name: string, options: table?): ClientHudNodeAdapter?
---@field set_layout_size (fun(self: ClientHudUiFactory, screen_width: number, screen_height: number))?

---@class ClientHudStatRow
---@field id string
---@field caption ClientHudNodeAdapter
---@field value ClientHudNodeAdapter

---@class ClientHudStatusRow
---@field id string
---@field kind string
---@field icon ClientHudNodeAdapter
---@field icon_image string
---@field name ClientHudNodeAdapter
---@field time ClientHudNodeAdapter

---@class ClientHudStatusView
---@field active boolean
---@field text string

---@class ClientHudPanel
---@field _factory ClientHudUiFactory
---@field _model table
---@field _initialized boolean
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

---@param view table
---@param row ClientHudStatusRow
---@return ClientHudStatusView?
local function status_of(view, row)
  local kind = row.kind
  if kind == BUFF_KIND then
    return view.buffs[row.id]
  end
  if kind == DEBUFF_KIND then
    return view.debuffs[row.id]
  end
  if kind == PROTECTION_KIND then
    return view.protection
  end
  return nil
end

---按整体显隐与模型最新状态投影状态卡：底板与各行图标/名称/时间同一时刻决定可见性。
---@param panel ClientHudPanel
---@param view table
local function project_status_rows(panel, view)
  local shell_visible = panel._shell_visible
  local status_rows = panel._status_rows
  local any_active = false
  for i = 1, #status_rows do
    local row = status_rows[i]
    local status = status_of(view, row)
    local active = false
    if status ~= nil and status.active then
      active = true
      any_active = true
      row.time:set_text(status.text)
    end
    local row_visible = shell_visible and active
    row.name:set_visible(row_visible)
    row.time:set_visible(row_visible)
    row.icon:set_visible(row_visible and row.icon_image ~= EMPTY_TEXT)
  end
  panel._status_bg:set_visible(shell_visible and any_active)
end

local function reflow_status_rows(panel, view)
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
    local status = status_of(view, row)
    if status ~= nil and status.active then
      active_count = active_count + 1
      local row_y = pad + (active_count - 1) * (row_h + gap)
      row.icon:set_position(pad, row_y + panel._status_icon_y_off)
      row.name:set_position(panel._status_name_x, row_y)
      row.time:set_position(panel._status_time_x, row_y)
    end
  end
  local box_h = panel._status_box_full_h
  if active_count > 0 then
    box_h = pad * 2 + active_count * row_h + (active_count - 1) * gap
  end
  panel._status_bg:set_position(panel._status_box_x, panel._status_box_y)
  panel._status_bg:set_size(panel._status_box_w, box_h)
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
    _factory = factory,
    _model = HudModel.new(),
    _initialized = false,
    _frame = Layout.new_frame(),
    _stat_rows = {},
    _status_rows = {},
    _shell_visible = true,
    _has_skill = false,
    _skill_icon_visible = false,
    _status_layout_ready = false,
  }, HudPanel)
end

---@return ClientHudPanel
function HudPanel:Init()
  if self._initialized then
    return self
  end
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
    caption:set_text(key.label)
    caption:set_visible(false)
    value:set_text(EMPTY_TEXT)
    value:set_visible(false)
    stat_rows[i] = { id = key.id, caption = caption, value = value }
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
  skill_caption:set_text(HudConfig.SKILL_CAPTION)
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
    name:set_text(key.label)
    name:set_visible(false)
    time:set_text(EMPTY_TEXT)
    time:set_visible(false)
    status_rows[i] = {
      id = key.id,
      kind = key.kind,
      icon = icon,
      icon_image = icon_image,
      name = name,
      time = time,
    }
  end
  self._initialized = true
  return self
end

---@param source table?
---@return table
function HudPanel:Update(source)
  if not self._initialized then
    error("HudPanel 需先调用 Init", 2)
  end
  local view = self._model:update(source)
  local shell_visible = self._shell_visible
  local stat_rows = self._stat_rows
  for i = 1, #stat_rows do
    local row = stat_rows[i]
    row.caption:set_visible(shell_visible)
    row.value:set_visible(shell_visible)
  end
  local score_row = stat_rows[1]
  local segment_row = stat_rows[2]
  local speed_row = stat_rows[3]
  local size_row = stat_rows[4]
  local magnet_row = stat_rows[5]
  if score_row == nil or segment_row == nil or speed_row == nil
    or size_row == nil or magnet_row == nil then
    error("HUD 统计行未初始化", 2)
  end
  score_row.value:set_text(view.score_text)
  segment_row.value:set_text(view.segment_count_text)
  local attributes = view.attributes
  speed_row.value:set_text(attributes.speed_tier_text)
  size_row.value:set_text(attributes.size_tier_text)
  magnet_row.value:set_text(attributes.magnet_tier_text)

  local skill_caption = self._skill_caption
  local skill_slot_bg = self._skill_slot_bg
  local skill_icon = self._skill_icon
  local skill_name = self._skill_name
  local has_skill = view.held_skill ~= nil
  self._has_skill = has_skill
  skill_caption:set_visible(shell_visible and has_skill)
  skill_slot_bg:set_visible(shell_visible and has_skill)
  if has_skill then
    skill_name:set_text(view.held_skill_name or EMPTY_TEXT)
    skill_name:set_visible(shell_visible)
    local icon = view.held_skill_icon
    if icon ~= nil and icon ~= EMPTY_TEXT then
      skill_icon:set_image(icon)
      skill_icon:set_visible(shell_visible)
      self._skill_icon_visible = true
    else
      skill_icon:set_visible(false)
      self._skill_icon_visible = false
    end
  else
    skill_icon:set_visible(false)
    self._skill_icon_visible = false
    skill_name:set_text(EMPTY_TEXT)
    skill_name:set_visible(false)
  end

  self._card_bg:set_visible(shell_visible)
  self._skill_bg:set_visible(shell_visible and has_skill)
  project_status_rows(self, view)
  reflow_status_rows(self, view)
  return view
end

---整体显隐：进房等待态与阵亡等待态下 HUD 整体隐藏，只在真正入场后常驻。
---@param visible boolean
---@return boolean
function HudPanel:set_visible(visible)
  if not self._initialized then
    error("HudPanel 需先调用 Init", 2)
  end
  self._shell_visible = visible == true
  local shell_visible = self._shell_visible
  self._card_bg:set_visible(shell_visible)
  for i = 1, #self._stat_rows do
    local row = self._stat_rows[i]
    row.caption:set_visible(shell_visible)
    row.value:set_visible(shell_visible)
  end
  local has_skill = self._has_skill == true
  self._skill_bg:set_visible(shell_visible and has_skill)
  self._skill_caption:set_visible(shell_visible and has_skill)
  self._skill_slot_bg:set_visible(shell_visible and has_skill)
  self._skill_name:set_visible(shell_visible and has_skill)
  self._skill_icon:set_visible(shell_visible and has_skill and self._skill_icon_visible == true)
  project_status_rows(self, self._model:view())
  return true
end

---@param sw number
---@param sh number
---@return boolean
function HudPanel:Relayout(sw, sh)
  if not self._initialized then
    error("HudPanel 需先调用 Init", 2)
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
  local pad = frame.hud_pad
  local row_height = frame.hud_row_height
  local row_gap = frame.hud_row_gap
  local value_gap = math.max(4, round4(VALUE_GAP * scale))
  local caption_font = scaled_font(Tokens.FONT_SIZE.CAPTION, scale, MIN_FONT_SIZE)
  local value_font = scaled_font(Tokens.FONT_SIZE.BODY, scale, MIN_FONT_SIZE)

  local card = frame.hud_card
  self._card_bg:set_position(card.x, card.y)
  self._card_bg:set_size(card.w, card.h)
  local inner_w = card.w - pad * 2
  local caption_width = math.max(CAPTION_MIN_WIDTH, round4(CAPTION_WIDTH * scale))
  if caption_width > inner_w - value_gap - 32 then
    caption_width = math.max(32, math.floor(inner_w * 0.48))
  end
  local value_width = math.max(1, inner_w - caption_width - value_gap)
  local stat_rows = self._stat_rows
  for i = 1, #stat_rows do
    local row = stat_rows[i]
    local row_y = pad + (i - 1) * (row_height + row_gap)
    row.caption:set_position(pad, row_y)
    row.caption:set_size(caption_width, row_height)
    row.caption:set_font_size(caption_font)
    row.value:set_position(pad + caption_width + value_gap, row_y)
    row.value:set_size(value_width, row_height)
    row.value:set_font_size(value_font)
  end

  local status = frame.hud_status
  self._status_bg:set_position(status.x, status.y)
  self._status_bg:set_size(status.w, status.h)
  local status_pad = frame.status_pad
  local status_height = frame.status_row_height
  local status_gap = frame.status_row_gap
  local status_inner_w = status.w - status_pad * 2
  local status_icon_size = math.max(12, math.min(status_height, round4(STATUS_ICON_SIZE * scale)))
  local status_name_width = math.min(
    math.max(48, round4(STATUS_NAME_WIDTH * scale)),
    math.max(36, math.floor((status_inner_w - status_icon_size - value_gap * 2) * 0.56))
  )
  local status_time_width = math.max(
    1,
    status_inner_w - status_icon_size - status_name_width - value_gap * 2
  )
  local status_icon_y_off = math.floor((status_height - status_icon_size) * 0.5)
  local status_name_x = status_pad + status_icon_size + value_gap
  local status_time_x = status_name_x + status_name_width + value_gap
  local status_rows = self._status_rows
  for i = 1, #status_rows do
    local row = status_rows[i]
    local row_y = status_pad + (i - 1) * (status_height + status_gap)
    local icon_y = row_y + status_icon_y_off
    row.icon:set_position(status_pad, icon_y)
    row.icon:set_size(status_icon_size, status_icon_size)
    row.name:set_position(status_name_x, row_y)
    row.name:set_size(status_name_width, status_height)
    row.name:set_font_size(caption_font)
    row.time:set_position(status_time_x, row_y)
    row.time:set_size(status_time_width, status_height)
    row.time:set_font_size(caption_font)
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
  reflow_status_rows(self, self._model:view())

  local skill = frame.hud_skill
  self._skill_bg:set_position(skill.x, skill.y)
  self._skill_bg:set_size(skill.w, skill.h)
  local skill_pad = pad
  local skill_caption_height = math.max(16, round4(SKILL_CAPTION_HEIGHT * scale))
  local skill_name_height = math.max(16, round4(SKILL_NAME_HEIGHT * scale))
  local skill_icon_gap = math.max(4, round4(SKILL_ICON_GAP * scale))
  local skill_width = math.max(1, skill.w - skill_pad * 2)
  local max_slot = math.min(
    skill_width,
    skill.h - skill_pad * 2 - skill_caption_height - skill_name_height - skill_icon_gap * 2
  )
  local slot_size = math.max(24, math.min(round4(SKILL_SLOT_SIZE * scale), max_slot))
  local icon_size = math.max(16, slot_size - 8)
  self._skill_caption:set_position(skill_pad, skill_pad)
  self._skill_caption:set_size(skill_width, skill_caption_height)
  self._skill_caption:set_font_size(caption_font)
  local slot_x = math.floor((skill.w - slot_size) * 0.5)
  local slot_y = skill_pad + skill_caption_height + skill_icon_gap
  self._skill_slot_bg:set_position(slot_x, slot_y)
  self._skill_slot_bg:set_size(slot_size, slot_size)
  local icon_offset = math.floor((slot_size - icon_size) * 0.5)
  self._skill_icon:set_position(slot_x + icon_offset, slot_y + icon_offset)
  self._skill_icon:set_size(icon_size, icon_size)
  self._skill_name:set_position(skill_pad, slot_y + slot_size + skill_icon_gap)
  self._skill_name:set_size(skill_width, skill_name_height)
  self._skill_name:set_font_size(caption_font)
  return true
end

---@return table
function HudPanel:view()
  return self._model:view()
end

return HudPanel
