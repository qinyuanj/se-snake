-- 榜单面板：Init 一次建齐榜单行与平台展示节点，Update/Relayout 仅原地更新。
local LeaderboardConfig = require("client.ui_kit.leaderboard_config")
local LeaderboardModel = require("client.ui_kit.leaderboard_model")

local BOARDS = LeaderboardConfig.BOARDS
local PLATFORM_BOARDS = LeaderboardConfig.PLATFORM_BOARDS
local MAX_VISIBLE_ENTRIES = LeaderboardConfig.MAX_VISIBLE_ENTRIES
local EMPTY_TEXT = LeaderboardConfig.EMPTY_NODE_TEXT

local REFERENCE_LONG_SIDE = 1920
local REFERENCE_SHORT_SIDE = 1080
local OUTER_MARGIN = 24
local MAX_PANEL_WIDTH = 1560
local PORTRAIT_MAX_PANEL_WIDTH = 1040
local PANEL_PADDING = 32
local TITLE_HEIGHT = 40
local SUBTITLE_HEIGHT = 24
local SECTION_GAP = 16
local BOARD_TITLE_HEIGHT = 32
local HEADER_HEIGHT = 24
local ROW_HEIGHT = 26
local ROW_GAP = 2
local BOARD_GAP = 24
local BOARD_PADDING = 12
local RANK_WIDTH = 56
local VALUE_WIDTH = 96
local COLUMN_GAP = 10
local PLATFORM_TITLE_HEIGHT = 28
local PLATFORM_CARD_HEIGHT = 48
local PLATFORM_CARD_GAP = 8
local PLATFORM_GAP = 12
local PLATFORM_NAME_WIDTH = 120
local PLATFORM_SOURCE_GAP = 12
local TITLE_FONT_SIZE = 28
local SUBTITLE_FONT_SIZE = 16
local BOARD_TITLE_FONT_SIZE = 22
local HEADER_FONT_SIZE = 14
local ROW_FONT_SIZE = 18
local PLATFORM_TITLE_FONT_SIZE = 20
local PLATFORM_FONT_SIZE = 18
local PLATFORM_SOURCE_FONT_SIZE = 16
local MIN_FONT_SIZE = 12

---@class ClientLeaderboardNodeAdapter
---@field set_text fun(self: ClientLeaderboardNodeAdapter, text: string)
---@field set_visible fun(self: ClientLeaderboardNodeAdapter, visible: boolean)
---@field set_position fun(self: ClientLeaderboardNodeAdapter, x: number, y: number)
---@field set_size fun(self: ClientLeaderboardNodeAdapter, width: number, height: number)
---@field set_font_size fun(self: ClientLeaderboardNodeAdapter, size: integer)

---@class ClientLeaderboardUiFactory
---@field create_label fun(self: ClientLeaderboardUiFactory, name: string): ClientLeaderboardNodeAdapter?
---@field set_layout_size (fun(self: ClientLeaderboardUiFactory, screen_width: number, screen_height: number))?

---@class ClientLeaderboardRowNodes
---@field rank ClientLeaderboardNodeAdapter
---@field player ClientLeaderboardNodeAdapter
---@field value ClientLeaderboardNodeAdapter

---@class ClientLeaderboardBoardNodes
---@field title ClientLeaderboardNodeAdapter
---@field rank_caption ClientLeaderboardNodeAdapter
---@field player_caption ClientLeaderboardNodeAdapter
---@field value_caption ClientLeaderboardNodeAdapter
---@field empty ClientLeaderboardNodeAdapter
---@field rows ClientLeaderboardRowNodes[]

---@class ClientLeaderboardPlatformNodes
---@field title ClientLeaderboardNodeAdapter
---@field source ClientLeaderboardNodeAdapter

---@class ClientLeaderboardPanel
---@field _factory ClientLeaderboardUiFactory
---@field _model ClientLeaderboardModel
---@field _initialized boolean
---@field _title ClientLeaderboardNodeAdapter
---@field _subtitle ClientLeaderboardNodeAdapter
---@field _boards ClientLeaderboardBoardNodes[]
---@field _platform_title ClientLeaderboardNodeAdapter
---@field _platform ClientLeaderboardPlatformNodes[]
local LeaderboardPanel = {}
LeaderboardPanel.__index = LeaderboardPanel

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

---@param node ClientLeaderboardNodeAdapter?
---@param name string
---@return ClientLeaderboardNodeAdapter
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

---@param panel ClientLeaderboardPanel
---@param view table
local function apply_view(panel, view)
  local visible = view.visible
  panel._title:set_visible(visible)
  panel._subtitle:set_visible(visible)
  local board_nodes = panel._boards
  local board_views = view.boards
  for i = 1, #board_nodes do
    local nodes = board_nodes[i]
    local board = board_views[i]
    nodes.title:set_visible(visible)
    nodes.rank_caption:set_visible(visible)
    nodes.player_caption:set_visible(visible)
    nodes.value_caption:set_visible(visible)
    local empty_visible = visible and board.entry_count == 0
    nodes.empty:set_visible(empty_visible)
    local entries = board.entries
    local rows = nodes.rows
    for r = 1, #rows do
      local row = rows[r]
      local entry = entries[r]
      if entry ~= nil then
        row.rank:set_text(entry.rank_text)
        row.player:set_text(entry.account_id)
        row.value:set_text(entry.value_text)
        row.rank:set_visible(visible)
        row.player:set_visible(visible)
        row.value:set_visible(visible)
      else
        row.rank:set_text(EMPTY_TEXT)
        row.player:set_text(EMPTY_TEXT)
        row.value:set_text(EMPTY_TEXT)
        row.rank:set_visible(false)
        row.player:set_visible(false)
        row.value:set_visible(false)
      end
    end
  end
  local platform_nodes = panel._platform
  local platform_views = view.platform_boards
  for i = 1, #platform_nodes do
    local nodes = platform_nodes[i]
    local platform = platform_views[i]
    nodes.title:set_text(platform.title)
    nodes.source:set_text(platform.capability_text)
    nodes.title:set_visible(visible)
    nodes.source:set_visible(visible)
  end
end

---@param factory ClientLeaderboardUiFactory
---@param options table?
---@return ClientLeaderboardPanel
function LeaderboardPanel.new(factory, options)
  if type(factory) ~= "table" or type(factory.create_label) ~= "function" then
    error("LeaderboardPanel.new 需要注入提供 create_label 的 UI 工厂", 2)
  end
  local model = nil
  if type(options) == "table" then
    model = options.model
  end
  return setmetatable({
    _factory = factory,
    _model = model or LeaderboardModel.new(),
    _initialized = false,
    _boards = {},
    _platform = {},
  }, LeaderboardPanel)
end

---@return ClientLeaderboardPanel
function LeaderboardPanel:Init()
  if self._initialized then
    return self
  end
  local factory = self._factory
  local title = require_node(factory:create_label("leaderboard_title"), "leaderboard_title")
  title:set_text(LeaderboardConfig.TITLE)
  title:set_visible(false)
  local subtitle = require_node(factory:create_label("leaderboard_subtitle"), "leaderboard_subtitle")
  subtitle:set_text(LeaderboardConfig.SUBTITLE)
  subtitle:set_visible(false)
  self._title = title
  self._subtitle = subtitle

  local board_nodes = self._boards
  for i = 1, #BOARDS do
    local definition = BOARDS[i]
    local prefix = "leaderboard_" .. definition.id
    local board_title = require_node(factory:create_label(prefix .. "_title"), prefix .. "_title")
    board_title:set_text(definition.title)
    board_title:set_visible(false)
    local rank_caption = require_node(
      factory:create_label(prefix .. "_rank_caption"),
      prefix .. "_rank_caption"
    )
    rank_caption:set_text(LeaderboardConfig.RANK_CAPTION)
    rank_caption:set_visible(false)
    local player_caption = require_node(
      factory:create_label(prefix .. "_player_caption"),
      prefix .. "_player_caption"
    )
    player_caption:set_text(LeaderboardConfig.PLAYER_CAPTION)
    player_caption:set_visible(false)
    local value_caption = require_node(
      factory:create_label(prefix .. "_value_caption"),
      prefix .. "_value_caption"
    )
    value_caption:set_text(definition.value_caption)
    value_caption:set_visible(false)
    local empty = require_node(factory:create_label(prefix .. "_empty"), prefix .. "_empty")
    empty:set_text(LeaderboardConfig.EMPTY_TEXT)
    empty:set_visible(false)
    local rows = {}
    for r = 1, MAX_VISIBLE_ENTRIES do
      local row_prefix = prefix .. "_row_" .. tostring(r)
      local rank = require_node(factory:create_label(row_prefix .. "_rank"), row_prefix .. "_rank")
      rank:set_text(EMPTY_TEXT)
      rank:set_visible(false)
      local player = require_node(
        factory:create_label(row_prefix .. "_player"),
        row_prefix .. "_player"
      )
      player:set_text(EMPTY_TEXT)
      player:set_visible(false)
      local value = require_node(factory:create_label(row_prefix .. "_value"), row_prefix .. "_value")
      value:set_text(EMPTY_TEXT)
      value:set_visible(false)
      rows[r] = { rank = rank, player = player, value = value }
    end
    board_nodes[i] = {
      title = board_title,
      rank_caption = rank_caption,
      player_caption = player_caption,
      value_caption = value_caption,
      empty = empty,
      rows = rows,
    }
  end

  local platform_title = require_node(
    factory:create_label("leaderboard_platform_title"),
    "leaderboard_platform_title"
  )
  platform_title:set_text(LeaderboardConfig.PLATFORM_TITLE)
  platform_title:set_visible(false)
  self._platform_title = platform_title
  local platform_nodes = self._platform
  for i = 1, #PLATFORM_BOARDS do
    local definition = PLATFORM_BOARDS[i]
    local meta = definition.meta
    local prefix = "leaderboard_platform_" .. meta.id
    local platform_name = require_node(
      factory:create_label(prefix .. "_title"),
      prefix .. "_title"
    )
    platform_name:set_text(definition.title)
    platform_name:set_visible(false)
    local platform_source = require_node(
      factory:create_label(prefix .. "_source"),
      prefix .. "_source"
    )
    platform_source:set_text(definition.capability_text)
    platform_source:set_visible(false)
    platform_nodes[i] = {
      title = platform_name,
      source = platform_source,
    }
  end

  self._initialized = true
  return self
end

---@param source table?
---@return table
function LeaderboardPanel:Update(source)
  if not self._initialized then
    error("LeaderboardPanel 需先调用 Init", 2)
  end
  local view = self._model:update(source)
  apply_view(self, view)
  return view
end

---@param message table?
---@return boolean, string?
function LeaderboardPanel:apply_message(message)
  if not self._initialized then
    error("LeaderboardPanel 需先调用 Init", 2)
  end
  local ok, err = self._model:apply_message(message)
  if ok then
    apply_view(self, self._model:view())
  end
  return ok, err
end

---@param sw number
---@param sh number
---@return boolean
function LeaderboardPanel:Relayout(sw, sh)
  if not self._initialized then
    error("LeaderboardPanel 需先调用 Init", 2)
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
  local outer_margin = round(OUTER_MARGIN * scale)
  local max_width = sw - outer_margin * 2
  if max_width < 1 then
    max_width = sw
  end
  local design_width = MAX_PANEL_WIDTH
  if portrait then
    design_width = PORTRAIT_MAX_PANEL_WIDTH
  end
  local panel_width = round(design_width * scale)
  if panel_width > max_width then
    panel_width = max_width
  end
  if panel_width < 1 then
    panel_width = 1
  end
  local padding = round(PANEL_PADDING * scale)
  local inner_width = panel_width - padding * 2
  if inner_width < 1 then
    inner_width = 1
  end
  local title_font = scaled_font(TITLE_FONT_SIZE, scale)
  local subtitle_font = scaled_font(SUBTITLE_FONT_SIZE, scale)
  local board_title_font = scaled_font(BOARD_TITLE_FONT_SIZE, scale)
  local header_font = scaled_font(HEADER_FONT_SIZE, scale)
  local row_font = scaled_font(ROW_FONT_SIZE, scale)
  local platform_title_font = scaled_font(PLATFORM_TITLE_FONT_SIZE, scale)
  local platform_font = scaled_font(PLATFORM_FONT_SIZE, scale)
  local platform_source_font = scaled_font(PLATFORM_SOURCE_FONT_SIZE, scale)
  local title_height = math.max(round(TITLE_HEIGHT * scale), title_font + 4)
  local subtitle_height = math.max(round(SUBTITLE_HEIGHT * scale), subtitle_font + 4)
  local section_gap = round(SECTION_GAP * scale)
  local board_title_height = math.max(round(BOARD_TITLE_HEIGHT * scale), board_title_font + 4)
  local header_height = math.max(round(HEADER_HEIGHT * scale), header_font + 4)
  local row_height = math.max(round(ROW_HEIGHT * scale), row_font + 4)
  local row_gap = round(ROW_GAP * scale)
  local board_gap = round(BOARD_GAP * scale)
  local board_padding = round(BOARD_PADDING * scale)
  local rank_width = round(RANK_WIDTH * scale)
  local value_width = round(VALUE_WIDTH * scale)
  local column_gap = round(COLUMN_GAP * scale)
  local platform_title_height = math.max(
    round(PLATFORM_TITLE_HEIGHT * scale),
    platform_title_font + 4
  )
  local platform_card_gap = round(PLATFORM_CARD_GAP * scale)
  local platform_card_height = math.max(
    round(PLATFORM_CARD_HEIGHT * scale),
    platform_source_font + 4
  )
  local platform_gap = round(PLATFORM_GAP * scale)
  local row_block_height = MAX_VISIBLE_ENTRIES * row_height
    + (MAX_VISIBLE_ENTRIES - 1) * row_gap
  local board_height = board_title_height + header_height + row_block_height
  local boards_height = board_height
  if portrait then
    boards_height = board_height * 2 + board_gap
  end
  local platform_cards_height = platform_card_height
  if portrait then
    platform_cards_height = platform_card_height * 2 + platform_gap
  end
  local panel_height = padding * 2
    + title_height
    + subtitle_height
    + section_gap
    + boards_height
    + section_gap
    + platform_title_height
    + platform_card_gap
    + platform_cards_height
  local panel_x = round((sw - panel_width) / 2)
  local panel_y = round((sh - panel_height) / 2)
  if panel_x < 0 then
    panel_x = 0
  end
  if panel_y < 0 then
    panel_y = 0
  end
  local content_x = panel_x + padding
  local title_y = panel_y + padding
  local title_node = self._title
  title_node:set_position(content_x, title_y)
  title_node:set_size(inner_width, title_height)
  title_node:set_font_size(title_font)
  local subtitle_y = title_y + title_height
  local subtitle_node = self._subtitle
  subtitle_node:set_position(content_x, subtitle_y)
  subtitle_node:set_size(inner_width, subtitle_height)
  subtitle_node:set_font_size(subtitle_font)

  local board_width = inner_width
  if not portrait then
    board_width = math.floor((inner_width - board_gap) / 2)
    if board_width < 1 then
      board_width = 1
    end
  end
  local board_inner_width = board_width - board_padding * 2
  if board_inner_width < 1 then
    board_inner_width = 1
  end
  local player_width = board_inner_width - rank_width - value_width - column_gap * 2
  if player_width < 1 then
    player_width = 1
  end
  local boards_y = subtitle_y + subtitle_height + section_gap
  local board_nodes = self._boards
  for i = 1, #board_nodes do
    local nodes = board_nodes[i]
    local board_x = content_x
    local board_y = boards_y
    if i == 2 then
      if portrait then
        board_y = boards_y + board_height + board_gap
      else
        board_x = content_x + board_width + board_gap
      end
    end
    local board_title_node = nodes.title
    board_title_node:set_position(board_x, board_y)
    board_title_node:set_size(board_width, board_title_height)
    board_title_node:set_font_size(board_title_font)
    local header_y = board_y + board_title_height
    local rank_x = board_x + board_padding
    local player_x = rank_x + rank_width + column_gap
    local value_x = board_x + board_width - board_padding - value_width
    local rank_caption = nodes.rank_caption
    rank_caption:set_position(rank_x, header_y)
    rank_caption:set_size(rank_width, header_height)
    rank_caption:set_font_size(header_font)
    local player_caption = nodes.player_caption
    player_caption:set_position(player_x, header_y)
    player_caption:set_size(player_width, header_height)
    player_caption:set_font_size(header_font)
    local value_caption = nodes.value_caption
    value_caption:set_position(value_x, header_y)
    value_caption:set_size(value_width, header_height)
    value_caption:set_font_size(header_font)
    local rows_y = header_y + header_height
    local empty_node = nodes.empty
    empty_node:set_position(rank_x, rows_y)
    empty_node:set_size(board_inner_width, row_height)
    empty_node:set_font_size(row_font)
    local rows = nodes.rows
    local row_y = rows_y
    for r = 1, #rows do
      local row = rows[r]
      row.rank:set_position(rank_x, row_y)
      row.rank:set_size(rank_width, row_height)
      row.rank:set_font_size(row_font)
      row.player:set_position(player_x, row_y)
      row.player:set_size(player_width, row_height)
      row.player:set_font_size(row_font)
      row.value:set_position(value_x, row_y)
      row.value:set_size(value_width, row_height)
      row.value:set_font_size(row_font)
      row_y = row_y + row_height + row_gap
    end
  end

  local platform_title_y = boards_y + boards_height + section_gap
  local platform_title_node = self._platform_title
  platform_title_node:set_position(content_x, platform_title_y)
  platform_title_node:set_size(inner_width, platform_title_height)
  platform_title_node:set_font_size(platform_title_font)
  local platform_cards_y = platform_title_y + platform_title_height + platform_card_gap
  local platform_card_width = inner_width
  if not portrait then
    platform_card_width = math.floor((inner_width - platform_gap) / 2)
    if platform_card_width < 1 then
      platform_card_width = 1
    end
  end
  local platform_name_width = round(PLATFORM_NAME_WIDTH * scale)
  if platform_name_width > platform_card_width - 1 then
    platform_name_width = platform_card_width - 1
  end
  if platform_name_width < 1 then
    platform_name_width = 1
  end
  local platform_source_gap = round(PLATFORM_SOURCE_GAP * scale)
  local platform_source_width = platform_card_width - platform_name_width - platform_source_gap
  if platform_source_width < 1 then
    platform_source_width = 1
  end
  local platform_nodes = self._platform
  for i = 1, #platform_nodes do
    local nodes = platform_nodes[i]
    local card_x = content_x
    local card_y = platform_cards_y
    if i == 2 then
      if portrait then
        card_y = platform_cards_y + platform_card_height + platform_gap
      else
        card_x = content_x + platform_card_width + platform_gap
      end
    end
    local platform_name = nodes.title
    platform_name:set_position(card_x, card_y)
    platform_name:set_size(platform_name_width, platform_card_height)
    platform_name:set_font_size(platform_font)
    local platform_source = nodes.source
    platform_source:set_position(card_x + platform_name_width + platform_source_gap, card_y)
    platform_source:set_size(platform_source_width, platform_card_height)
    platform_source:set_font_size(platform_source_font)
  end
  return true
end

---@return table
function LeaderboardPanel:view()
  return self._model:view()
end

---@param visible boolean
---@return boolean
function LeaderboardPanel:set_visible(visible)
  if not self._initialized then
    error("LeaderboardPanel 需先调用 Init", 2)
  end
  local view = self._model:set_visible(visible)
  apply_view(self, view)
  return true
end

return LeaderboardPanel
