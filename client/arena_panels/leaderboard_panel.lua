-- 榜单面板：全屏 14588 遮罩 + 明亮 31003 底板 + 奶白榜单子卡与纯白平台榜单子卡。
local LeaderboardConfig = require("client.arena_panels.leaderboard_config")
local LeaderboardModel = require("client.arena_panels.leaderboard_model")
local Layout = require("client.arena_panels.ui_layout")
local LayoutUtil = require("client.arena_panels.layout_util")
local Tokens = require("client.arena_panels.ui_tokens")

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

---@class ClientLeaderboardUiFactory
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

---@class ClientLeaderboardPanel
---@field _factory ClientLeaderboardUiFactory
---@field _model ClientLeaderboardModel
---@field _initialized boolean
---@field _frame ClientUiLayoutFrame
---@field _modal_rect ClientUiRect
---@field _visible_row_count integer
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

---@param node ClientLeaderboardNodeAdapter?
---@param name string
---@return ClientLeaderboardNodeAdapter
local function require_node(node, name)
  if node == nil then
    error("UI 工厂创建节点失败: " .. name, 3)
  end
  return node
end

---@param panel ClientLeaderboardPanel
---@param view table
local function apply_view(panel, view)
  local visible = view.visible
  if panel._modal_mask ~= nil then
    panel._modal_mask:set_visible(visible)
  end
  if panel._modal_bg ~= nil then
    panel._modal_bg:set_visible(visible)
  end
  panel._title:set_visible(visible)
  panel._subtitle:set_visible(visible)
  local board_nodes = panel._boards
  local board_views = view.boards
  for i = 1, #board_nodes do
    local nodes = board_nodes[i]
    local board = board_views[i]
    if nodes.card ~= nil then
      nodes.card:set_visible(visible)
    end
    nodes.title:set_visible(visible)
    nodes.rank_caption:set_visible(visible)
    nodes.player_caption:set_visible(visible)
    nodes.value_caption:set_visible(visible)
    local empty_visible = visible and board.entry_count == 0
    nodes.empty:set_visible(empty_visible)
    local entries = board.entries
    local rows = nodes.rows
    local visible_rows = panel._visible_row_count or MAX_VISIBLE_ENTRIES
    for r = 1, #rows do
      local row = rows[r]
      local entry = entries[r]
      if entry ~= nil and r <= visible_rows then
        row.rank:set_text(entry.rank_text)
        row.player:set_text(entry.display_text)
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
  panel._platform_title:set_visible(visible)
  local platform_nodes = panel._platform
  local platform_views = view.platform_boards
  for i = 1, #platform_nodes do
    local nodes = platform_nodes[i]
    local platform = platform_views[i]
    if nodes.card ~= nil then
      nodes.card:set_visible(visible)
    end
    nodes.title:set_text(platform.title)
    nodes.source:set_text(platform.capability_text)
    nodes.title:set_visible(visible)
    nodes.source:set_visible(visible)
  end
end

---@param factory ClientLeaderboardUiFactory
---@return ClientLeaderboardPanel
function LeaderboardPanel.new(factory)
  if type(factory) ~= "table" or type(factory.create_label) ~= "function" then
    error("LeaderboardPanel.new 需要注入提供 create_label 的 UI 工厂", 2)
  end
  return setmetatable({
    _factory = factory,
    _model = LeaderboardModel.new(),
    _initialized = false,
    _frame = Layout.new_frame(),
    _modal_rect = Layout.new_rect(),
    _visible_row_count = MAX_VISIBLE_ENTRIES,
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
  local modal_bg = nil
  if factory.create_image ~= nil then
    local modal_mask = require_node(factory:create_image("leaderboard_modal_mask", {
      image = Tokens.ASSET.MODAL_MASK,
      color = Tokens.COLOR.TINT_WHITE,
      opacity = Tokens.OPACITY.MODAL_MASK,
      touch_enabled = true,
      swallow_touch = true,
      z_order = Tokens.Z.MODAL_MASK,
    }), "leaderboard_modal_mask")
    modal_mask:set_visible(false)
    self._modal_mask = modal_mask
    modal_bg = require_node(factory:create_image("leaderboard_modal_bg", {
      image = Tokens.ASSET.MODAL_PANEL,
      color = Tokens.COLOR.TINT_WHITE,
      opacity = Tokens.OPACITY.SOLID,
      stretch = Tokens.STRETCH.MODAL_PANEL,
      z_order = Tokens.Z.MODAL_PANEL,
    }), "leaderboard_modal_bg")
    modal_bg:set_visible(false)
    self._modal_bg = modal_bg
  end
  local title = require_node(factory:create_label("leaderboard_title", {
    parent = modal_bg,
    color = Tokens.COLOR.TEXT_DARK,
    bold = true,
    font_size = Tokens.FONT_SIZE.TITLE,
    align_h = "center",
    align_v = "center",
    z_order = Tokens.Z.MODAL_LABEL,
  }), "leaderboard_title")
  title:set_text(LeaderboardConfig.TITLE)
  title:set_visible(false)
  local subtitle = require_node(factory:create_label("leaderboard_subtitle", {
    parent = modal_bg,
    color = Tokens.COLOR.TEXT_SUB,
    font_size = Tokens.FONT_SIZE.CAPTION,
    align_h = "center",
    align_v = "center",
    z_order = Tokens.Z.MODAL_LABEL,
  }), "leaderboard_subtitle")
  subtitle:set_text(LeaderboardConfig.SUBTITLE)
  subtitle:set_visible(false)
  self._title = title
  self._subtitle = subtitle

  local board_nodes = self._boards
  for i = 1, #BOARDS do
    local definition = BOARDS[i]
    local prefix = "leaderboard_" .. definition.id
    local card = nil
    if factory.create_image ~= nil then
      card = require_node(factory:create_image(prefix .. "_card", {
        parent = modal_bg,
        image = Tokens.ASSET.ROUND_RECT,
        color = Tokens.COLOR.CARD_CREAM,
        stretch = Tokens.STRETCH.SUB_CARD,
        z_order = Tokens.Z.MODAL_CARD,
      }), prefix .. "_card")
      card:set_visible(false)
    end
    local board_parent = card or modal_bg
    local board_title = require_node(factory:create_label(prefix .. "_title", {
      parent = board_parent,
      color = Tokens.COLOR.TEXT_DARK,
      bold = true,
      font_size = Tokens.FONT_SIZE.SUBTITLE,
      align_h = "left",
      align_v = "center",
      z_order = Tokens.Z.MODAL_LABEL,
    }), prefix .. "_title")
    board_title:set_text(definition.title)
    board_title:set_visible(false)
    local rank_caption = require_node(
      factory:create_label(prefix .. "_rank_caption", {
        parent = board_parent,
        color = Tokens.COLOR.TEXT_SUB,
        font_size = Tokens.FONT_SIZE.CAPTION,
        align_h = "left",
        align_v = "center",
        z_order = Tokens.Z.MODAL_CONTENT,
      }),
      prefix .. "_rank_caption"
    )
    rank_caption:set_text(LeaderboardConfig.RANK_CAPTION)
    rank_caption:set_visible(false)
    local player_caption = require_node(
      factory:create_label(prefix .. "_player_caption", {
        parent = board_parent,
        color = Tokens.COLOR.TEXT_SUB,
        font_size = Tokens.FONT_SIZE.CAPTION,
        align_h = "left",
        align_v = "center",
        z_order = Tokens.Z.MODAL_CONTENT,
      }),
      prefix .. "_player_caption"
    )
    player_caption:set_text(LeaderboardConfig.PLAYER_CAPTION)
    player_caption:set_visible(false)
    local value_caption = require_node(
      factory:create_label(prefix .. "_value_caption", {
        parent = board_parent,
        color = Tokens.COLOR.TEXT_SUB,
        font_size = Tokens.FONT_SIZE.CAPTION,
        align_h = "right",
        align_v = "center",
        z_order = Tokens.Z.MODAL_CONTENT,
      }),
      prefix .. "_value_caption"
    )
    value_caption:set_text(definition.value_caption)
    value_caption:set_visible(false)
    local empty = require_node(factory:create_label(prefix .. "_empty", {
      parent = board_parent,
      color = Tokens.COLOR.TEXT_SUB,
      font_size = Tokens.FONT_SIZE.CAPTION,
      align_h = "center",
      align_v = "center",
      z_order = Tokens.Z.MODAL_CONTENT,
    }), prefix .. "_empty")
    empty:set_text(LeaderboardConfig.EMPTY_TEXT)
    empty:set_visible(false)
    local rows = {}
    for r = 1, MAX_VISIBLE_ENTRIES do
      local row_prefix = prefix .. "_row_" .. tostring(r)
      local rank = require_node(factory:create_label(row_prefix .. "_rank", {
        parent = board_parent,
        color = Tokens.COLOR.TEXT_DARK,
        bold = true,
        font_size = Tokens.FONT_SIZE.CAPTION,
        align_h = "left",
        align_v = "center",
        z_order = Tokens.Z.MODAL_CONTENT,
      }), row_prefix .. "_rank")
      rank:set_text(EMPTY_TEXT)
      rank:set_visible(false)
      local player = require_node(
        factory:create_label(row_prefix .. "_player", {
          parent = board_parent,
          color = Tokens.COLOR.TEXT_DARK,
          font_size = Tokens.FONT_SIZE.CAPTION,
          align_h = "left",
          align_v = "center",
          z_order = Tokens.Z.MODAL_CONTENT,
        }),
        row_prefix .. "_player"
      )
      player:set_text(EMPTY_TEXT)
      player:set_visible(false)
      local value = require_node(factory:create_label(row_prefix .. "_value", {
        parent = board_parent,
        color = Tokens.COLOR.TEXT_GOLD,
        bold = true,
        font_size = Tokens.FONT_SIZE.CAPTION,
        align_h = "right",
        align_v = "center",
        z_order = Tokens.Z.MODAL_CONTENT,
      }), row_prefix .. "_value")
      value:set_text(EMPTY_TEXT)
      value:set_visible(false)
      rows[r] = { rank = rank, player = player, value = value }
    end
    board_nodes[i] = {
      card = card,
      title = board_title,
      rank_caption = rank_caption,
      player_caption = player_caption,
      value_caption = value_caption,
      empty = empty,
      rows = rows,
    }
  end

  local platform_title = require_node(
    factory:create_label("leaderboard_platform_title", {
      parent = modal_bg,
      color = Tokens.COLOR.TEXT_DARK,
      bold = true,
      font_size = Tokens.FONT_SIZE.BODY,
      align_h = "left",
      align_v = "center",
      z_order = Tokens.Z.MODAL_LABEL,
    }),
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
    local card = nil
    if factory.create_image ~= nil then
      card = require_node(factory:create_image(prefix .. "_card", {
        parent = modal_bg,
        image = Tokens.ASSET.ROUND_RECT,
        color = Tokens.COLOR.CARD_WHITE,
        stretch = Tokens.STRETCH.SUB_CARD,
        z_order = Tokens.Z.MODAL_CARD,
      }), prefix .. "_card")
      card:set_visible(false)
    end
    local card_parent = card or modal_bg
    local platform_name = require_node(
      factory:create_label(prefix .. "_title", {
        parent = card_parent,
        color = Tokens.COLOR.TEXT_DARK,
        bold = true,
        font_size = Tokens.FONT_SIZE.CAPTION,
        align_h = "left",
        align_v = "center",
        z_order = Tokens.Z.MODAL_CONTENT,
      }),
      prefix .. "_title"
    )
    platform_name:set_text(definition.title)
    platform_name:set_visible(false)
    local platform_source = require_node(
      factory:create_label(prefix .. "_source", {
        parent = card_parent,
        color = Tokens.COLOR.TEXT_SUB,
        font_size = Tokens.FONT_SIZE.CAPTION,
        align_h = "right",
        align_v = "center",
        z_order = Tokens.Z.MODAL_CONTENT,
      }),
      prefix .. "_source"
    )
    platform_source:set_text(definition.capability_text)
    platform_source:set_visible(false)
    platform_nodes[i] = {
      card = card,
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
  local inset_bottom = math.max(padding, stretch.bottom)
  local inner_width = math.max(1, panel_width - inset_x * 2)

  local title_font = scaled_font(Tokens.FONT_SIZE.TITLE, scale, MIN_FONT_SIZE)
  local subtitle_font = scaled_font(Tokens.FONT_SIZE.CAPTION, scale, MIN_FONT_SIZE)
  local board_title_font = scaled_font(Tokens.FONT_SIZE.SUBTITLE, scale, MIN_FONT_SIZE)
  local header_font = scaled_font(Tokens.FONT_SIZE.CAPTION, scale, MIN_FONT_SIZE)
  local row_font = scaled_font(Tokens.FONT_SIZE.CAPTION, scale, MIN_FONT_SIZE)
  local platform_title_font = scaled_font(Tokens.FONT_SIZE.BODY, scale, MIN_FONT_SIZE)
  local platform_font = scaled_font(Tokens.FONT_SIZE.CAPTION, scale, MIN_FONT_SIZE)

  local title_height = math.max(round4(TITLE_HEIGHT * scale), title_font + 4)
  local subtitle_height = math.max(round4(SUBTITLE_HEIGHT * scale), subtitle_font + 4)
  local section_gap = math.max(8, round4(SECTION_GAP * scale))
  local board_title_height = math.max(round4(BOARD_TITLE_HEIGHT * scale), board_title_font + 4)
  local header_height = math.max(round4(HEADER_HEIGHT * scale), header_font + 4)
  local board_gap = math.max(8, round4(BOARD_GAP * scale))
  local board_padding = math.max(8, round4(BOARD_PADDING * scale))
  local rank_width = math.max(36, round4(RANK_WIDTH * scale))
  local value_width = math.max(56, round4(VALUE_WIDTH * scale))
  local column_gap = math.max(4, round4(COLUMN_GAP * scale))
  local platform_title_height = math.max(round4(PLATFORM_TITLE_HEIGHT * scale), platform_title_font + 4)
  local platform_card_gap = math.max(4, round4(PLATFORM_CARD_GAP * scale))
  local platform_card_height = math.max(round4(PLATFORM_CARD_HEIGHT * scale), platform_font + 8)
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
  local row_block_height = fitting_rows * row_height + (fitting_rows - 1) * row_gap
  local board_height = row_chrome + row_block_height
  local boards_height = portrait and (board_height * 2 + board_gap) or board_height
  local panel_height = non_board_height + boards_height
  self._visible_row_count = fitting_rows

  local panel_x = modal.x
  local panel_y = frame.modal_top
  if frame.modal_avail_height > panel_height then
    panel_y = frame.modal_top + round4((frame.modal_avail_height - panel_height) * 0.5)
  end
  if self._modal_mask ~= nil then
    self._modal_mask:set_position(0, 0)
    self._modal_mask:set_size(sw, sh)
  end
  if self._modal_bg ~= nil then
    self._modal_bg:set_position(panel_x, panel_y)
    self._modal_bg:set_size(panel_width, panel_height)
  end

  local has_bg = self._modal_bg ~= nil
  local origin_x = has_bg and 0 or panel_x
  local origin_y = has_bg and 0 or panel_y
  local content_x = origin_x + inset_x
  local title_y = origin_y + inset_top
  local title_node = self._title
  title_node:set_position(content_x, title_y)
  title_node:set_size(inner_width, title_height)
  title_node:set_font_size(title_font)
  local subtitle_y = title_y + title_height
  local subtitle_node = self._subtitle
  subtitle_node:set_position(content_x, subtitle_y)
  subtitle_node:set_size(inner_width, subtitle_height)
  subtitle_node:set_font_size(subtitle_font)

  local board_width = portrait and inner_width or math.max(1, math.floor((inner_width - board_gap) * 0.5))
  local board_inner_width = math.max(1, board_width - board_padding * 2)
  local player_width = math.max(1, board_inner_width - rank_width - value_width - column_gap * 2)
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
    local local_x = board_x
    local local_y = board_y
    if nodes.card ~= nil then
      nodes.card:set_position(board_x, board_y)
      nodes.card:set_size(board_width, board_height)
      local_x = 0
      local_y = 0
    end
    local board_title_node = nodes.title
    board_title_node:set_position(local_x + board_padding, local_y + board_padding)
    board_title_node:set_size(board_inner_width, board_title_height)
    board_title_node:set_font_size(board_title_font)
    local header_y = local_y + board_padding + board_title_height
    local rank_x = local_x + board_padding
    local player_x = rank_x + rank_width + column_gap
    local value_x = local_x + board_width - board_padding - value_width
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
    for r = 1, #rows do
      local row = rows[r]
      -- 超出可见行数的名次不再向下排布，统一停在最后一行位置，
      -- 避免隐藏节点仍挂在子卡之外，破坏"任何节点都不越界"的契约。
      local row_slot = r
      if row_slot > fitting_rows then
        row_slot = fitting_rows
      end
      local slot_y = rows_y + (row_slot - 1) * (row_height + row_gap)
      row.rank:set_position(rank_x, slot_y)
      row.rank:set_size(rank_width, row_height)
      row.rank:set_font_size(row_font)
      row.player:set_position(player_x, slot_y)
      row.player:set_size(player_width, row_height)
      row.player:set_font_size(row_font)
      row.value:set_position(value_x, slot_y)
      row.value:set_size(value_width, row_height)
      row.value:set_font_size(row_font)
    end
  end

  local platform_title_y = boards_y + boards_height + section_gap
  local platform_title_node = self._platform_title
  platform_title_node:set_position(content_x, platform_title_y)
  platform_title_node:set_size(inner_width, platform_title_height)
  platform_title_node:set_font_size(platform_title_font)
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
    local card_x = content_x
    local card_y = platform_cards_y
    if i == 2 then
      if portrait then
        card_y = platform_cards_y + platform_card_height + platform_gap
      else
        card_x = content_x + platform_card_width + platform_gap
      end
    end
    local local_x = card_x
    local local_y = card_y
    if nodes.card ~= nil then
      nodes.card:set_position(card_x, card_y)
      nodes.card:set_size(platform_card_width, platform_card_height)
      local_x = 0
      local_y = 0
    end
    local platform_name = nodes.title
    platform_name:set_position(local_x + card_pad, local_y)
    platform_name:set_size(platform_name_width, platform_card_height)
    platform_name:set_font_size(platform_font)
    local platform_source = nodes.source
    platform_source:set_position(local_x + card_pad + platform_name_width + platform_source_gap, local_y)
    platform_source:set_size(platform_source_width, platform_card_height)
    platform_source:set_font_size(platform_font)
  end
  -- 可见行数随画幅变化，重排后必须重新投影一次，
  -- 否则旧画幅下放得下的名次在矮屏上仍处于可见态并溢出子卡。
  apply_view(self, self._model:view())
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
