-- EggyUI HUD 面板：Init 经注入工厂创建并缓存节点句柄，运行期只原地更新文本与布局字段。
local HudConfig = require("client.ui_kit.hud_config")
local HudModel = require("client.ui_kit.hud_model")

local REFERENCE_WIDTH = 1920
local REFERENCE_HEIGHT = 1080
local MARGIN = 24
local TOP_SAFE_INSET = 160
local LINE_HEIGHT = 32
local CAPTION_WIDTH = 96
local VALUE_WIDTH = 128
local GAP = 12
local STAT_FONT_SIZE = 24
local SECTION_GAP = 16
local SKILL_CAPTION_WIDTH = 160
local SKILL_CAPTION_HEIGHT = 32
local SKILL_ICON_SIZE = 64
local SKILL_ICON_GAP = 8
local SKILL_NAME_WIDTH = 160
local SKILL_NAME_HEIGHT = 32
local SKILL_FONT_SIZE = 20
local STATUS_ICON_SIZE = 24
local STATUS_NAME_WIDTH = 96
local STATUS_TIME_WIDTH = 96
local STATUS_HEIGHT = 28
local STATUS_GAP = 4
local STATUS_FONT_SIZE = 20
local MIN_FONT_SIZE = 10

local STAT_KEYS = HudConfig.STAT_ROWS
local STATUS_KEYS = HudConfig.STATUS_ROWS
local STAT_SCORE = 1
local STAT_SEGMENTS = 2
local STAT_SPEED = 3
local STAT_SIZE = 4
local STAT_MAGNET = 5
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
---@field create_label fun(self: ClientHudUiFactory, name: string): ClientHudNodeAdapter?
---@field create_image fun(self: ClientHudUiFactory, name: string): ClientHudNodeAdapter?
---@field set_layout_size (fun(self: ClientHudUiFactory, screen_width: number, screen_height: number))?

---@class ClientHudStatRow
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

---@class ClientHudView
---@field score_text string
---@field segment_count_text string
---@field attributes table
---@field held_skill string?
---@field held_skill_name string?
---@field held_skill_icon string?
---@field buffs table
---@field debuffs table
---@field protection ClientHudStatusView

---@class ClientHudPanel
---@field _factory ClientHudUiFactory
---@field _model table
---@field _initialized boolean
---@field _stat_rows ClientHudStatRow[]
---@field _status_rows ClientHudStatusRow[]
---@field _skill_caption ClientHudNodeAdapter
---@field _skill_icon ClientHudNodeAdapter
---@field _skill_name ClientHudNodeAdapter
local HudPanel = {}
HudPanel.__index = HudPanel

local function round(value)
  return math.floor(value + 0.5)
end

local function scaled_font(base_size, scale)
  local size = round(base_size * scale)
  if size < MIN_FONT_SIZE then
    return MIN_FONT_SIZE
  end
  return size
end

---@param node ClientHudNodeAdapter?
---@param name string
---@return ClientHudNodeAdapter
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

---@param view ClientHudView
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
    _stat_rows = {},
    _status_rows = {},
  }, HudPanel)
end

---@return ClientHudPanel
function HudPanel:Init()
  if self._initialized then
    return self
  end
  local factory = self._factory
  local stat_rows = self._stat_rows
  for i = 1, #STAT_KEYS do
    local key = STAT_KEYS[i]
    local caption = require_node(factory:create_label("stat_" .. key.id .. "_caption"), "stat_caption_" .. key.id)
    local value = require_node(factory:create_label("stat_" .. key.id .. "_value"), "stat_value_" .. key.id)
    caption:set_text(key.label)
    caption:set_visible(false)
    value:set_text(EMPTY_TEXT)
    value:set_visible(false)
    stat_rows[i] = { caption = caption, value = value }
  end

  local skill_caption = require_node(factory:create_label("skill_caption"), "skill_caption")
  skill_caption:set_text("头顶技能")
  skill_caption:set_visible(false)
  local skill_icon = require_node(factory:create_image("skill_icon"), "skill_icon")
  skill_icon:set_image(EMPTY_TEXT)
  skill_icon:set_visible(false)
  local skill_name = require_node(factory:create_label("skill_name"), "skill_name")
  skill_name:set_text(EMPTY_TEXT)
  skill_name:set_visible(false)
  self._skill_caption = skill_caption
  self._skill_icon = skill_icon
  self._skill_name = skill_name

  local status_rows = self._status_rows
  for i = 1, #STATUS_KEYS do
    local key = STATUS_KEYS[i]
    local icon = require_node(factory:create_image("status_" .. key.id .. "_icon"), "status_icon_" .. key.id)
    local name = require_node(factory:create_label("status_" .. key.id .. "_name"), "status_name_" .. key.id)
    local time = require_node(factory:create_label("status_" .. key.id .. "_time"), "status_time_" .. key.id)
    local icon_image = key.icon or EMPTY_TEXT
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
  local stat_rows = self._stat_rows
  for i = 1, #stat_rows do
    local row = stat_rows[i]
    row.caption:set_visible(true)
    row.value:set_visible(true)
  end
  local score_row = stat_rows[STAT_SCORE]
  ---@cast score_row ClientHudStatRow
  score_row.value:set_text(view.score_text)
  local segment_row = stat_rows[STAT_SEGMENTS]
  ---@cast segment_row ClientHudStatRow
  segment_row.value:set_text(view.segment_count_text)
  local speed_row = stat_rows[STAT_SPEED]
  ---@cast speed_row ClientHudStatRow
  speed_row.value:set_text(view.attributes.speed_tier_text)
  local size_row = stat_rows[STAT_SIZE]
  ---@cast size_row ClientHudStatRow
  size_row.value:set_text(view.attributes.size_tier_text)
  local magnet_row = stat_rows[STAT_MAGNET]
  ---@cast magnet_row ClientHudStatRow
  magnet_row.value:set_text(view.attributes.magnet_tier_text)

  local skill_caption = self._skill_caption
  local skill_icon = self._skill_icon
  local skill_name = self._skill_name
  skill_caption:set_visible(true)
  if view.held_skill ~= nil then
    skill_name:set_text(view.held_skill_name or EMPTY_TEXT)
    skill_name:set_visible(true)
    local icon = view.held_skill_icon
    if icon ~= nil and icon ~= EMPTY_TEXT then
      skill_icon:set_image(icon)
      skill_icon:set_visible(true)
    else
      skill_icon:set_visible(false)
    end
  else
    skill_icon:set_visible(false)
    skill_name:set_visible(false)
  end

  local status_rows = self._status_rows
  for i = 1, #status_rows do
    local row = status_rows[i]
    local status = status_of(view, row)
    if status ~= nil and status.active then
      row.name:set_visible(true)
      row.time:set_text(status.text)
      row.time:set_visible(true)
      if row.icon ~= nil then
        local icon = row.icon
        if row.icon_image ~= EMPTY_TEXT then
          icon:set_visible(true)
        else
          icon:set_visible(false)
        end
      end
    else
      row.icon:set_visible(false)
      row.name:set_visible(false)
      row.time:set_visible(false)
    end
  end
  return view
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
  local scale = math.min(sw / REFERENCE_WIDTH, sh / REFERENCE_HEIGHT)
  local margin = round(MARGIN * scale)
  local top = margin + round(TOP_SAFE_INSET * scale)
  local line_height = round(LINE_HEIGHT * scale)
  local caption_width = round(CAPTION_WIDTH * scale)
  local value_width = round(VALUE_WIDTH * scale)
  local gap = round(GAP * scale)
  local stat_font = scaled_font(STAT_FONT_SIZE, scale)
  local section_gap = round(SECTION_GAP * scale)
  local skill_caption_width = round(SKILL_CAPTION_WIDTH * scale)
  local skill_caption_height = round(SKILL_CAPTION_HEIGHT * scale)
  local skill_icon_size = round(SKILL_ICON_SIZE * scale)
  local skill_icon_gap = round(SKILL_ICON_GAP * scale)
  local skill_name_width = round(SKILL_NAME_WIDTH * scale)
  local skill_name_height = round(SKILL_NAME_HEIGHT * scale)
  local skill_font = scaled_font(SKILL_FONT_SIZE, scale)
  local status_icon_size = round(STATUS_ICON_SIZE * scale)
  local status_name_width = round(STATUS_NAME_WIDTH * scale)
  local status_time_width = round(STATUS_TIME_WIDTH * scale)
  local status_height = round(STATUS_HEIGHT * scale)
  local status_gap = round(STATUS_GAP * scale)
  local status_font = scaled_font(STATUS_FONT_SIZE, scale)

  local stat_rows = self._stat_rows
  local y = top
  for i = 1, #stat_rows do
    local row = stat_rows[i]
    local caption = row.caption
    caption:set_position(margin, y)
    caption:set_size(caption_width, line_height)
    caption:set_font_size(stat_font)
    local value = row.value
    value:set_position(margin + caption_width + gap, y)
    value:set_size(value_width, line_height)
    value:set_font_size(stat_font)
    y = y + line_height
  end

  local skill_caption = self._skill_caption
  skill_caption:set_position(sw - margin - skill_caption_width, top)
  skill_caption:set_size(skill_caption_width, skill_caption_height)
  skill_caption:set_font_size(skill_font)
  local skill_icon = self._skill_icon
  skill_icon:set_position(sw - margin - skill_icon_size, top + skill_caption_height + skill_icon_gap)
  skill_icon:set_size(skill_icon_size, skill_icon_size)
  local skill_name = self._skill_name
  skill_name:set_position(sw - margin - skill_name_width, top + skill_caption_height + skill_icon_gap + skill_icon_size + skill_icon_gap)
  skill_name:set_size(skill_name_width, skill_name_height)
  skill_name:set_font_size(skill_font)

  local status_rows = self._status_rows
  local status_y = top + #stat_rows * line_height + section_gap
  local status_name_x = margin + status_icon_size + gap
  local status_time_x = status_name_x + status_name_width + gap
  for i = 1, #status_rows do
    local row = status_rows[i]
    local icon = row.icon
    icon:set_position(margin, status_y)
    icon:set_size(status_icon_size, status_icon_size)
    local name = row.name
    name:set_position(status_name_x, status_y)
    name:set_size(status_name_width, status_height)
    name:set_font_size(status_font)
    local time = row.time
    time:set_position(status_time_x, status_y)
    time:set_size(status_time_width, status_height)
    time:set_font_size(status_font)
    status_y = status_y + status_height + status_gap
  end
  return true
end

---@return table
function HudPanel:view()
  return self._model:view()
end

return HudPanel
