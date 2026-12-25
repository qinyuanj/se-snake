-- 榜单面板：全屏 14588 遮罩 + 明亮 31003 底板 + 奶白榜单子卡与纯白平台榜单子卡。
local LeaderboardConfig = require("client.arena_panels.leaderboard_config")
local LeaderboardModel = require("client.arena_panels.leaderboard_model")
local Layout = require("client.arena_panels.ui_layout")
local LayoutUtil = require("client.arena_panels.layout_util")
local Tokens = require("client.arena_panels.ui_tokens")
local PanelRuntime = require("client.arena_panels.panel_runtime")
local Spoke = require("common.packages.spoke.api")

local expect = PanelRuntime.expect
local place = PanelRuntime.place
local require_node = PanelRuntime.require_node

local BOARDS = LeaderboardConfig.BOARDS
local PLATFORM_BOARDS = LeaderboardConfig.PLATFORM_BOARDS
local MAX_VISIBLE_ENTRIES = LeaderboardConfig.MAX_VISIBLE_ENTRIES
local EMPTY_TEXT = LeaderboardConfig.EMPTY_NODE_TEXT

local MAX_PANEL_WIDTH = 1360
local PORTRAIT_MAX_PANEL_WIDTH = 680
local DESIGN_HEIGHT = 700
local PANEL_PADDING = 28
local TITLE_HEIGHT = 40
local SUBTITLE_HEIGHT = 24
local SECTION_GAP = 12
local BOARD_TITLE_HEIGHT = 32
local HEADER_HEIGHT = 24
local ROW_HEIGHT = 26
local ROW_GAP = 2
local BOARD_GAP = 16
local BOARD_PADDING = 12
local RANK_WIDTH = 52
local VALUE_WIDTH = 88
local COLUMN_GAP = 8
local PLATFORM_TITLE_HEIGHT = 24
local PLATFORM_CARD_HEIGHT = 44
local PLATFORM_CARD_GAP = 6
local PLATFORM_GAP = 12
local PLATFORM_NAME_WIDTH = 112
local PLATFORM_SOURCE_GAP = 8
local MIN_FONT_SIZE = 12

---@class ClientLeaderboardNodeAdapter
---@field set_text fun(self: ClientLeaderboardNodeAdapter, text: string)
---@field set_visible fun(self: ClientLeaderboardNodeAdapter, visible: boolean)
---@field set_position fun(self: ClientLeaderboardNodeAdapter, x: number, y: number)
---@field set_size fun(self: ClientLeaderboardNodeAdapter, width: number, height: number)
---@field set_font_size fun(self: ClientLeaderboardNodeAdapter, size: integer)
---@field set_rgba fun(self: ClientLeaderboardNodeAdapter, rgba: table)
---@field on_click fun(self: ClientLeaderboardNodeAdapter, callback: fun()): boolean

---@class ClientLeaderboardUiFactory: ClientPanelFactory
---@field create_button fun(self: ClientLeaderboardUiFactory, name: string, options: table?): ClientLeaderboardNodeAdapter?
---@field create_label fun(self: ClientLeaderboardUiFactory, name: string, options: table?): ClientLeaderboardNodeAdapter?
---@field create_image fun(self: ClientLeaderboardUiFactory, name: string, options: table?): ClientLeaderboardNodeAdapter?
---@field set_layout_size (fun(self: ClientLeaderboardUiFactory, screen_width: number, screen_height: number))?

---@class ClientLeaderboardRowNodes
---@field rank ClientLeaderboardNodeAdapter
---@field player ClientLeaderboardNodeAdapter
---@field value ClientLeaderboardNodeAdapter

---@class ClientLeaderboardBoardNodes
---@field card ClientLeaderboardNodeAdapter?
---@field title ClientLeaderboardNodeAdapter
---@field rank_caption ClientLeaderboardNodeAdapter
---@field player_caption ClientLeaderboardNodeAdapter
---@field value_caption ClientLeaderboardNodeAdapter
---@field empty ClientLeaderboardNodeAdapter
---@field rows ClientLeaderboardRowNodes[]

---@class ClientLeaderboardPlatformNodes
---@field card ClientLeaderboardNodeAdapter?
---@field title ClientLeaderboardNodeAdapter
---@field source ClientLeaderboardNodeAdapter

---@class ClientLeaderboardPanel: ClientPanelRuntime
---@field _factory ClientLeaderboardUiFactory
---@field _model ClientLeaderboardModel
---@field _initialized boolean
---@field _frame ClientUiLayoutFrame
---@field _modal_rect ClientUiRect
---@field _visible SpokeState
---@field _selected SpokeState
---@field _width SpokeState
---@field _layout_width number?
---@field _revisions SpokeState[]
---@field _tabs { id: string, button: ClientLeaderboardNodeAdapter }[]
---@field _modal_mask ClientLeaderboardNodeAdapter?
---@field _modal_bg ClientLeaderboardNodeAdapter?
---@field _title ClientLeaderboardNodeAdapter
---@field _subtitle ClientLeaderboardNodeAdapter
---@field _boards ClientLeaderboardBoardNodes[]
---@field _platform_title ClientLeaderboardNodeAdapter
---@field _platform ClientLeaderboardPlatformNodes[]
local LeaderboardPanel = {}
LeaderboardPanel.__index = LeaderboardPanel

local round4 = LayoutUtil.round4
local valid_resolution = LayoutUtil.valid_resolution
local scaled_font = LayoutUtil.scaled_font

---@param panel ClientLeaderboardPanel
---@param node ClientLeaderboardNodeAdapter?
local function visibility(panel, node, visible)
  if node ~= nil then expect(panel, node, "set_visible", visible) end
end

local function content_label(panel, parent, name, color, bold, align_h, text)
  return PanelRuntime.label(panel, name, {
    parent = parent, color = color, bold = bold, font_size = Tokens.FONT_SIZE.CAPTION,
    align_h = align_h, align_v = "center", z_order = Tokens.Z.MODAL_CONTENT,
  }, text)
end

---@param factory ClientLeaderboardUiFactory
---@return ClientLeaderboardPanel
function LeaderboardPanel.new(factory)
  if type(factory) ~= "table" or type(factory.create_label) ~= "function" or type(factory.create_button) ~= "function" then
    error("LeaderboardPanel.new 需要注入提供 create_label/create_button 的 UI 工厂", 2)
  end
  return setmetatable({
    _factory = PanelRuntime.factory(factory),
    _model = LeaderboardModel.new(),
    _initialized = false,
    _frame = Layout.new_frame(),
    _modal_rect = Layout.new_rect(),
    _visible = Spoke.State.new(true),
    _selected = Spoke.State.new(assert(BOARDS[1]).id),
    _width = Spoke.State.new(0),
    _height = Spoke.State.new(0),
    _retry_state = Spoke.State.new(0),
    _projection = PanelRuntime.new_projection(),
    _revisions = { Spoke.State.new(0), Spoke.State.new(0) },
    _tabs = {},
    _boards = {},
    _platform = {},
  }, LeaderboardPanel)
end

---@return ClientLeaderboardPanel
function LeaderboardPanel:Init()
  if self._initialized or self._disposed then
    return self
  end
  PanelRuntime.init(self)
  local factory = self._factory
  local modal_bg = nil
  if factory.create_image ~= nil then
    local modal_mask = require_node(factory:create_image("leaderboard_modal_mask", {
      image = Tokens.ASSET.MODAL_MASK, color = Tokens.COLOR.TINT_WHITE, opacity = Tokens.OPACITY.MODAL_MASK,
      touch_enabled = true, swallow_touch = true, z_order = Tokens.Z.MODAL_MASK,
    }), "leaderboard_modal_mask")
    PanelRuntime.init_field(self, modal_mask, "set_visible", false)
    self._modal_mask = modal_mask
    modal_bg = require_node(factory:create_image("leaderboard_modal_bg", {
      image = Tokens.ASSET.MODAL_PANEL, color = Tokens.COLOR.TINT_WHITE, opacity = Tokens.OPACITY.SOLID,
      stretch = Tokens.STRETCH.MODAL_PANEL, z_order = Tokens.Z.MODAL_PANEL,
    }), "leaderboard_modal_bg")
    PanelRuntime.init_field(self, modal_bg, "set_visible", false)
    self._modal_bg = modal_bg
  end
  self._title = PanelRuntime.label(self, "leaderboard_title", {
    parent = modal_bg, color = Tokens.COLOR.TEXT_DARK, bold = true, font_size = Tokens.FONT_SIZE.TITLE,
    align_h = "center", align_v = "center", z_order = Tokens.Z.MODAL_LABEL,
  }, LeaderboardConfig.TITLE)
  self._subtitle = PanelRuntime.label(self, "leaderboard_subtitle", {
    parent = modal_bg, color = Tokens.COLOR.TEXT_SUB, font_size = Tokens.FONT_SIZE.CAPTION,
    align_h = "center", align_v = "center", z_order = Tokens.Z.MODAL_LABEL,
  }, LeaderboardConfig.SUBTITLE)

  local function add_tab(id, text)
    local name = "leaderboard_tab_" .. id
    local button = PanelRuntime.button(self, name, {
      parent = modal_bg, image = Tokens.ASSET.ROUND_RECT, color = Tokens.COLOR.CARD_WHITE,
      text_color = Tokens.COLOR.TEXT_DARK, z_order = Tokens.Z.MODAL_CONTENT,
    }, text)
    if not button:on_click(function()
      if self._disposed or not self._visible:now() then return end
      self._selected:set(id)
      self._model:set_selected(id)
      PanelRuntime.sync(self)
      local flush = factory._flush_panel
      if flush ~= nil then flush(factory) end
    end) then
      error("UI 工厂绑定榜签失败: " .. name, 2)
    end
    self._tabs[#self._tabs + 1] = { id = id, button = button }
  end
  for _, definition in ipairs(BOARDS) do add_tab(definition.id, definition.title) end
  for _, definition in ipairs(PLATFORM_BOARDS) do add_tab(definition.meta.id, definition.title) end

  for i = 1, #BOARDS do
    local definition = BOARDS[i]
    local prefix = "leaderboard_" .. definition.id
    local card = nil
    if factory.create_image ~= nil then
      card = require_node(factory:create_image(prefix .. "_card", {
        parent = modal_bg, image = Tokens.ASSET.ROUND_RECT, color = Tokens.COLOR.CARD_CREAM,
        stretch = Tokens.STRETCH.SUB_CARD, z_order = Tokens.Z.MODAL_CARD,
      }), prefix .. "_card")
      PanelRuntime.init_field(self, card, "set_visible", false)
    end
    local board_parent = card or modal_bg
    local board_title = PanelRuntime.label(self, prefix .. "_title", {
      parent = board_parent, color = Tokens.COLOR.TEXT_DARK, bold = true, font_size = Tokens.FONT_SIZE.SUBTITLE,
      align_h = "left", align_v = "center", z_order = Tokens.Z.MODAL_LABEL,
    }, definition.title)
    local rank_caption = content_label(self, board_parent, prefix .. "_rank_caption",
      Tokens.COLOR.TEXT_SUB, false, "left", LeaderboardConfig.RANK_CAPTION)
    local player_caption = content_label(self, board_parent, prefix .. "_player_caption",
      Tokens.COLOR.TEXT_SUB, false, "left", LeaderboardConfig.PLAYER_CAPTION)
    local value_caption = content_label(self, board_parent, prefix .. "_value_caption",
      Tokens.COLOR.TEXT_SUB, false, "right", definition.value_caption)
    local empty = content_label(self, board_parent, prefix .. "_empty",
      Tokens.COLOR.TEXT_SUB, false, "center", LeaderboardConfig.EMPTY_TEXT)
    local rows = {}
    for r = 1, MAX_VISIBLE_ENTRIES do
      local row_prefix = prefix .. "_row_" .. tostring(r)
      local rank = content_label(self, board_parent, row_prefix .. "_rank",
        Tokens.COLOR.TEXT_DARK, true, "left", EMPTY_TEXT)
      local player = content_label(self, board_parent, row_prefix .. "_player",
        Tokens.COLOR.TEXT_DARK, false, "left", EMPTY_TEXT)
      local value = content_label(self, board_parent, row_prefix .. "_value",
        Tokens.COLOR.TEXT_GOLD, true, "right", EMPTY_TEXT)
      rows[r] = { rank = rank, player = player, value = value }
    end
    self._boards[i] = {
      card = card,
      title = board_title,
      rank_caption = rank_caption,
      player_caption = player_caption,
      value_caption = value_caption,
      empty = empty,
      rows = rows,
    }
  end

  self._platform_title = PanelRuntime.label(self, "leaderboard_platform_title", {
    parent = modal_bg, color = Tokens.COLOR.TEXT_DARK, bold = true, font_size = Tokens.FONT_SIZE.BODY,
    align_h = "left", align_v = "center", z_order = Tokens.Z.MODAL_LABEL,
  }, LeaderboardConfig.PLATFORM_TITLE)
  for i = 1, #PLATFORM_BOARDS do
    local definition = PLATFORM_BOARDS[i]
    local prefix = "leaderboard_platform_" .. definition.meta.id
    local card = nil
    if factory.create_image ~= nil then
      card = require_node(factory:create_image(prefix .. "_card", {
        parent = modal_bg, image = Tokens.ASSET.ROUND_RECT, color = Tokens.COLOR.CARD_WHITE,
        stretch = Tokens.STRETCH.SUB_CARD, z_order = Tokens.Z.MODAL_CARD,
      }), prefix .. "_card")
      PanelRuntime.init_field(self, card, "set_visible", false)
    end
    local card_parent = card or modal_bg
    local platform_name = content_label(self, card_parent, prefix .. "_title",
      Tokens.COLOR.TEXT_DARK, true, "left", definition.title)
    local platform_source = content_label(self, card_parent, prefix .. "_source",
      Tokens.COLOR.TEXT_SUB, false, "right", definition.capability_text)
    self._platform[i] = { card = card, title = platform_name, source = platform_source }
  end

  self._initialized = true
  return self
end

local function assert_initialized(panel)
  if not panel._initialized then error("LeaderboardPanel 需先调用 Init", 3) end
end

---@param source table?
---@return table
function LeaderboardPanel:Update(source)
  assert_initialized(self)
  if not self._disposed then
    if source ~= nil and LeaderboardModel.is_message(source) then
      self:apply_message(source)
    else
      PanelRuntime.sync(self)
    end
  end
  return self:view()
end

---@param message table?
---@return boolean, string?
function LeaderboardPanel:apply_message(message)
  assert_initialized(self)
  if self._disposed then return false, "disposed" end
  local ok, err, changed = self._model:apply_message(message)
  if ok then
    if changed and message ~= nil then
      for index, definition in ipairs(BOARDS) do
        if definition.id == message.board then
          local revision = assert(self._revisions[index])
          revision:set(revision:now() + 1)
          break
        end
      end
    end
    PanelRuntime.sync(self)
  end
  return ok, err
end

---@param sw number
---@param sh number
---@return boolean
function LeaderboardPanel:Relayout(sw, sh)
  return PanelRuntime.relayout(self, sw, sh, nil, "LeaderboardPanel 需先调用 Init", false)
end

---@param frame ClientUiLayoutFrame
local function row_metrics(frame)
  local scale, portrait = frame.scale, frame.is_portrait
  local padding = math.max(16, round4(PANEL_PADDING * scale))
  local stretch = Tokens.STRETCH.MODAL_PANEL
  local inset_top = math.max(padding, stretch.top)
  local inset_bottom = math.max(padding, stretch.bottom)
  local title_font = scaled_font(Tokens.FONT_SIZE.TITLE, scale, MIN_FONT_SIZE)
  local subtitle_font = scaled_font(Tokens.FONT_SIZE.CAPTION, scale, MIN_FONT_SIZE)
  local board_title_font = scaled_font(Tokens.FONT_SIZE.SUBTITLE, scale, MIN_FONT_SIZE)
  local row_font = subtitle_font
  local title_height = math.max(round4(TITLE_HEIGHT * scale), title_font + 4)
  local subtitle_height = math.max(round4(SUBTITLE_HEIGHT * scale), subtitle_font + 4)
  local section_gap = math.max(8, round4(SECTION_GAP * scale))
  local board_title_height = math.max(round4(BOARD_TITLE_HEIGHT * scale), board_title_font + 4)
  local header_height = math.max(round4(HEADER_HEIGHT * scale), row_font + 4)
  local board_gap = math.max(8, round4(BOARD_GAP * scale))
  local board_padding = math.max(8, round4(BOARD_PADDING * scale))
  local platform_title_font = scaled_font(Tokens.FONT_SIZE.BODY, scale, MIN_FONT_SIZE)
  local platform_title_height = math.max(round4(PLATFORM_TITLE_HEIGHT * scale), platform_title_font + 4)
  local platform_card_gap = math.max(4, round4(PLATFORM_CARD_GAP * scale))
  local platform_card_height = math.max(round4(PLATFORM_CARD_HEIGHT * scale), row_font + 8)
  local platform_gap = math.max(8, round4(PLATFORM_GAP * scale))
  local platform_cards_height = portrait and (platform_card_height * 2 + platform_gap) or platform_card_height
  -- 按模态可用安全高度反算可见行数与行高：行高有可读下限，装不下的低位名次直接不显示，
  -- 保证满数据时面板与平台卡都不越出安全区。
  local non_board_height = inset_top + inset_bottom
    + title_height
    + subtitle_height
    + section_gap * 2
    + platform_title_height
    + platform_card_gap
    + platform_cards_height
  local avail_boards_h = math.max(0, frame.modal_avail_height - non_board_height)
  ---@type number
  local max_single_board_h = portrait
    and math.floor((avail_boards_h - board_gap) * 0.5)
    or avail_boards_h
  local row_gap = math.max(2, round4(ROW_GAP * scale))
  local row_chrome = board_padding * 2 + board_title_height + header_height
  local min_row_height = row_font + 2
  local rows_block_height = max_single_board_h - row_chrome
  local fitting_rows = math.floor((rows_block_height + row_gap) / (min_row_height + row_gap))
  if fitting_rows < 1 then
    fitting_rows = 1
  elseif fitting_rows > MAX_VISIBLE_ENTRIES then
    fitting_rows = MAX_VISIBLE_ENTRIES
  end
  local max_row_h = math.floor(
    (rows_block_height - (fitting_rows - 1) * row_gap) / fitting_rows
  )
  local row_height = math.min(
    math.max(row_font + 4, round4(ROW_HEIGHT * scale)),
    math.max(min_row_height, max_row_h)
  )
  return fitting_rows, row_height, row_chrome, row_gap, non_board_height
end

---@param self ClientLeaderboardPanel
---@param sw number
---@param sh number
---@param fitting_rows integer
local function layout_nodes(self, sw, sh, fitting_rows)
  Layout.compute_into(sw, sh, self._frame)
  local frame = self._frame
  local scale = frame.scale
  local portrait = sw < sh
  local design_width = portrait and PORTRAIT_MAX_PANEL_WIDTH or MAX_PANEL_WIDTH
  local modal = Layout.modal_frame(frame, design_width, DESIGN_HEIGHT, self._modal_rect)
  local panel_width = math.max(1, modal.w)
  local padding = math.max(16, round4(PANEL_PADDING * scale))
  local stretch = Tokens.STRETCH.MODAL_PANEL
  local inset_x = math.max(padding, stretch.left)
  local inset_top = math.max(padding, stretch.top)
  local inner_width = math.max(1, panel_width - inset_x * 2)

  local title_font = scaled_font(Tokens.FONT_SIZE.TITLE, scale, MIN_FONT_SIZE)
  local subtitle_font = scaled_font(Tokens.FONT_SIZE.CAPTION, scale, MIN_FONT_SIZE)
  local board_title_font = scaled_font(Tokens.FONT_SIZE.SUBTITLE, scale, MIN_FONT_SIZE)
  local row_font = scaled_font(Tokens.FONT_SIZE.CAPTION, scale, MIN_FONT_SIZE)
  local platform_title_font = scaled_font(Tokens.FONT_SIZE.BODY, scale, MIN_FONT_SIZE)
  local platform_font = scaled_font(Tokens.FONT_SIZE.CAPTION, scale, MIN_FONT_SIZE)

  local title_height = math.max(round4(TITLE_HEIGHT * scale), title_font + 4)
  local subtitle_height = math.max(round4(SUBTITLE_HEIGHT * scale), subtitle_font + 4)
  local section_gap = math.max(8, round4(SECTION_GAP * scale))
  local board_title_height = math.max(round4(BOARD_TITLE_HEIGHT * scale), board_title_font + 4)
  local header_height = math.max(round4(HEADER_HEIGHT * scale), row_font + 4)
  local board_gap = math.max(8, round4(BOARD_GAP * scale))
  local board_padding = math.max(8, round4(BOARD_PADDING * scale))
  local rank_width = math.max(36, round4(RANK_WIDTH * scale))
  local value_width = math.max(56, round4(VALUE_WIDTH * scale))
  local column_gap = math.max(4, round4(COLUMN_GAP * scale))
  local platform_title_height = math.max(round4(PLATFORM_TITLE_HEIGHT * scale), platform_title_font + 4)
  local platform_card_gap = math.max(4, round4(PLATFORM_CARD_GAP * scale))
  local platform_card_height = math.max(round4(PLATFORM_CARD_HEIGHT * scale), platform_font + 8)
  local platform_gap = math.max(8, round4(PLATFORM_GAP * scale))

  local _, row_height, row_chrome, row_gap, non_board_height = row_metrics(frame)
  local board_height = row_chrome + fitting_rows * row_height + (fitting_rows - 1) * row_gap
  local boards_height = portrait and (board_height * 2 + board_gap) or board_height
  local panel_height = non_board_height + boards_height

  local panel_x = modal.x
  local panel_y = frame.modal_top
  if frame.modal_avail_height > panel_height then
    panel_y = frame.modal_top + round4((frame.modal_avail_height - panel_height) * 0.5)
  end
  place(self, self._modal_mask, 0, 0, sw, sh, nil, sh)
  place(self, self._modal_bg, panel_x, panel_y, panel_width, panel_height, nil, sh)

  local has_bg = self._modal_bg ~= nil
  local origin_x = has_bg and 0 or panel_x
  local origin_y = has_bg and 0 or panel_y
  local content_x = origin_x + inset_x
  local title_y = origin_y + inset_top
  local title_width = math.floor(inner_width / 4)
  place(self, self._title, content_x, title_y, title_width, title_height, title_font)
  local tab_width = math.floor((inner_width - title_width - column_gap * #self._tabs) / #self._tabs)
  local first_tab_x = content_x + title_width + column_gap
  for index, tab in ipairs(self._tabs) do
    place(self, tab.button, first_tab_x + (index - 1) * (tab_width + column_gap), title_y,
      tab_width, title_height, subtitle_font)
  end
  local subtitle_y = title_y + title_height
  place(self, self._subtitle, content_x, subtitle_y, inner_width, subtitle_height, subtitle_font)

  local board_width = portrait and inner_width or math.max(1, math.floor((inner_width - board_gap) * 0.5))
  local board_inner_width = math.max(1, board_width - board_padding * 2)
  local player_width = math.max(1, board_inner_width - rank_width - value_width - column_gap * 2)
  local boards_y = subtitle_y + subtitle_height + section_gap
  local board_nodes = self._boards
  for i = 1, #board_nodes do
    local nodes = board_nodes[i]
    local board_x = content_x
    ---@type number
    local board_y = boards_y
    if i == 2 then
      if portrait then
        board_y = boards_y + board_height + board_gap
      else
        board_x = content_x + board_width + board_gap
      end
    end
    local local_x, local_y = board_x, board_y
    if nodes.card ~= nil then
      place(self, nodes.card, board_x, board_y, board_width, board_height)
      local_x, local_y = 0, 0
    end
    place(self, nodes.title, local_x + board_padding, local_y + board_padding,
      board_inner_width, board_title_height, board_title_font)
    local header_y = local_y + board_padding + board_title_height
    local rank_x = local_x + board_padding
    local player_x = rank_x + rank_width + column_gap
    local value_x = local_x + board_width - board_padding - value_width
    place(self, nodes.rank_caption, rank_x, header_y, rank_width, header_height, row_font)
    place(self, nodes.player_caption, player_x, header_y, player_width, header_height, row_font)
    place(self, nodes.value_caption, value_x, header_y, value_width, header_height, row_font)
    local rows_y = header_y + header_height
    place(self, nodes.empty, rank_x, rows_y, board_inner_width, row_height, row_font)
    local rows = nodes.rows
    for r = 1, #rows do
      local row = rows[r]
      -- 超出可见行数的名次停在最后一行位置，避免隐藏节点挂出子卡边界。
      local row_slot = r
      if row_slot > fitting_rows then row_slot = fitting_rows end
      local slot_y = rows_y + (row_slot - 1) * (row_height + row_gap)
      place(self, row.rank, rank_x, slot_y, rank_width, row_height, row_font)
      place(self, row.player, player_x, slot_y, player_width, row_height, row_font)
      place(self, row.value, value_x, slot_y, value_width, row_height, row_font)
    end
  end

  local platform_title_y = boards_y + boards_height + section_gap
  place(self, self._platform_title, content_x, platform_title_y,
    inner_width, platform_title_height, platform_title_font)
  local platform_cards_y = platform_title_y + platform_title_height + platform_card_gap
  local platform_card_width = portrait
    and inner_width
    or math.max(1, math.floor((inner_width - platform_gap) * 0.5))
  local card_pad = board_padding
  local card_inner_w = math.max(1, platform_card_width - card_pad * 2)
  local platform_source_gap = math.max(4, round4(PLATFORM_SOURCE_GAP * scale))
  local platform_name_width = math.min(
    math.max(64, round4(PLATFORM_NAME_WIDTH * scale)),
    math.max(48, math.floor(card_inner_w * 0.42))
  )
  local platform_source_width = math.max(1, card_inner_w - platform_name_width - platform_source_gap)
  local platform_nodes = self._platform
  for i = 1, #platform_nodes do
    local nodes = platform_nodes[i]
    local card_x, card_y = content_x, platform_cards_y
    if i == 2 then
      if portrait then
        card_y = platform_cards_y + platform_card_height + platform_gap
      else
        card_x = content_x + platform_card_width + platform_gap
      end
    end
    local local_x = card_x
    if nodes.card ~= nil then
      place(self, nodes.card, card_x, card_y, platform_card_width, platform_card_height)
      local_x = 0
    end
    local name_x = local_x + card_pad
    local row_y = nodes.card ~= nil and 0 or card_y
    place(self, nodes.title, name_x, row_y, platform_name_width, platform_card_height, platform_font)
    place(self, nodes.source, name_x + platform_name_width + platform_source_gap, row_y,
      platform_source_width, platform_card_height, platform_font)
  end
end

---@return table
function LeaderboardPanel:view()
  return self._model:view()
end

---@param visible boolean
---@return boolean
function LeaderboardPanel:set_visible(visible)
  assert_initialized(self)
  if self._disposed then return true end
  self._visible:set(visible == true)
  self._model:set_visible(visible)
  return PanelRuntime.sync(self)
end

LeaderboardPanel.dispose = PanelRuntime.dispose
LeaderboardPanel._projection_clean = PanelRuntime.clean
LeaderboardPanel._projection_hidden = PanelRuntime.hidden
LeaderboardPanel._request_projection_retry = PanelRuntime.request_retry

---@param builder ClientPanelScope
function LeaderboardPanel:attach_spoke(builder)
  if not self._initialized or self._spoke_attached or self._disposed then
    error("榜单面板必须已初始化、未挂接且未释放", 2)
  end
  local fitting = builder:call(Spoke.Memo.new(function(read)
    local width, height = read:d(self._width), read:d(self._height)
    if valid_resolution(width) and valid_resolution(height) then
      Layout.compute_into(width, height, self._frame)
      local count = row_metrics(self._frame)
      return count
    end
    return MAX_VISIBLE_ENTRIES
  end))
  local tabs, boards, platforms = {}, {}, {}
  for i, tab in ipairs(self._tabs) do
    tabs[i] = builder:call(Spoke.Memo.new(function(read) return read:d(self._selected) == tab.id end))
  end
  for i, definition in ipairs(BOARDS) do
    local revision = assert(self._revisions[i])
    boards[i] = builder:call(Spoke.Memo.new(function(read)
      if not read:d(self._visible) or read:d(self._selected) ~= definition.id then return -1 end
      read:d(revision)
      return math.min(self._model:view().boards[i].entry_count, read:d(fitting))
    end))
  end
  for i, definition in ipairs(PLATFORM_BOARDS) do
    platforms[i] = builder:call(Spoke.Memo.new(function(read)
      return read:d(self._visible) and read:d(self._selected) == definition.meta.id
    end))
  end
  PanelRuntime.effect(self, builder, function(panel, effect)
    local width, height = effect:d(panel._width), effect:d(panel._height)
    local count = effect:d(fitting)
    PanelRuntime.apply_layout(panel, width, height, layout_nodes, count)
    local visible = effect:d(panel._visible)
    visibility(panel, panel._modal_mask, visible)
    visibility(panel, panel._modal_bg, visible)
    visibility(panel, panel._title, visible)
    visibility(panel, panel._subtitle, visible)
    for i, tab in ipairs(panel._tabs) do
      visibility(panel, tab.button, visible)
      expect(panel, tab.button, "set_rgba", effect:d(tabs[i]) and Tokens.COLOR.CARD_SELECTED or Tokens.COLOR.CARD_WHITE)
    end
    local view = panel._model:view()
    for i, nodes in ipairs(panel._boards) do
      local rows = effect:d(boards[i])
      local active = rows >= 0
      visibility(panel, nodes.card, active)
      visibility(panel, nodes.title, active)
      visibility(panel, nodes.rank_caption, active)
      visibility(panel, nodes.player_caption, active)
      visibility(panel, nodes.value_caption, active)
      visibility(panel, nodes.empty, rows == 0)
      -- 同版重放可能只改变文案，不改变行数。
      if active then effect:d(assert(panel._revisions[i])) end
      for r, row in ipairs(nodes.rows) do
        local entry = r <= count and view.boards[i].entries[r] or nil
        local shown = r <= rows
        expect(panel, row.rank, "set_text", entry and entry.rank_text or EMPTY_TEXT)
        expect(panel, row.player, "set_text", entry and entry.display_text or EMPTY_TEXT)
        expect(panel, row.value, "set_text", entry and entry.value_text or EMPTY_TEXT)
        visibility(panel, row.rank, shown)
        visibility(panel, row.player, shown)
        visibility(panel, row.value, shown)
      end
    end
    local platform_visible = false
    for i, nodes in ipairs(panel._platform) do
      local active = effect:d(platforms[i])
      platform_visible = platform_visible or active
      visibility(panel, nodes.card, active)
      visibility(panel, nodes.title, active)
      visibility(panel, nodes.source, active)
    end
    visibility(panel, panel._platform_title, platform_visible)
  end)
end

return LeaderboardPanel
