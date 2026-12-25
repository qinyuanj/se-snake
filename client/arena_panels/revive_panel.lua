-- 复活等待与 ReviveShop 面板：14588 全屏遮罩 + 31003 明亮底板 + 11081 奶白子卡，全部节点在 Init 经注入工厂创建。
local ReviveConfig = require("client.arena_panels.revive_config")
local ReviveModel = require("client.arena_panels.revive_model")
local Layout = require("client.arena_panels.ui_layout")
local LayoutUtil = require("client.arena_panels.layout_util")
local PanelRuntime = require("client.arena_panels.panel_runtime")
local Tokens = require("client.arena_panels.ui_tokens")
local Spoke = require("common.packages.spoke.api")

local MODE_ROWS = ReviveConfig.MODE_ROWS
local SHOP_ROWS = ReviveConfig.SHOP_ROWS
local EMPTY_TEXT = ReviveConfig.STATUS_EMPTY

local HEADER_HEIGHT = 36
local COUNTDOWN_EFFECT_HEIGHT = 28
local MODE_CARD_HEIGHT = 224
local MODE_TITLE_HEIGHT = 36
local MODE_PRICE_HEIGHT = 28
local MODE_EFFECT_HEIGHT = 28
local SHOP_TITLE_HEIGHT = 36
local SHOP_ROW_HEIGHT = 44
local FEEDBACK_HEIGHT = 32
local GAP_SM = 8
local GAP_MD = 12
local GAP_LG = 16
local CARD_PAD = 12
local CARD_GAP = 4
local BUTTON_HEIGHT = 44
local MIN_BUTTON_HEIGHT = 36
local SHOP_BUTTON_WIDTH = 220
local COUNTDOWN_CAPTION_WIDTH = 208
local COUNTDOWN_VALUE_WIDTH = 120
local INLINE_GAP = 8
local MIN_FONT_SIZE = 12

---@class ClientReviveNodeAdapter
---@field set_text fun(self: ClientReviveNodeAdapter, text: string)
---@field set_visible fun(self: ClientReviveNodeAdapter, visible: boolean)
---@field set_position fun(self: ClientReviveNodeAdapter, x: number, y: number)
---@field set_size fun(self: ClientReviveNodeAdapter, width: number, height: number)
---@field set_font_size fun(self: ClientReviveNodeAdapter, size: integer)
---@field set_disabled (fun(self: ClientReviveNodeAdapter, disabled: boolean))?
---@field on_click (fun(self: ClientReviveNodeAdapter, callback: fun()))?

---@class ClientReviveUiFactory: ClientPanelFactory
---@field create_container fun(self: ClientReviveUiFactory, name: string, options: table?): ClientReviveNodeAdapter?
---@field create_label fun(self: ClientReviveUiFactory, name: string, options: table?): ClientReviveNodeAdapter?
---@field create_image fun(self: ClientReviveUiFactory, name: string, options: table?): ClientReviveNodeAdapter?
---@field create_button fun(self: ClientReviveUiFactory, name: string, options: table?): ClientReviveNodeAdapter?
---@field set_layout_size (fun(self: ClientReviveUiFactory, screen_width: number, screen_height: number))?
---@field dispose (fun(self: ClientReviveUiFactory))?

---@class ClientReviveModeRow
---@field id string
---@field card ClientReviveNodeAdapter
---@field label ClientReviveNodeAdapter
---@field price ClientReviveNodeAdapter
---@field effect ClientReviveNodeAdapter
---@field status ClientReviveNodeAdapter
---@field button ClientReviveNodeAdapter

---@class ClientReviveShopRow
---@field id string
---@field name ClientReviveNodeAdapter
---@field price ClientReviveNodeAdapter
---@field level ClientReviveNodeAdapter
---@field status ClientReviveNodeAdapter
---@field button ClientReviveNodeAdapter

---@class ClientRevivePanel: ClientPanelRuntime
---@field _factory ClientReviveUiFactory
---@field _mode_visible SpokeState
---@field _width SpokeState
---@field _layout_width number?
---@field _visibility_nodes ClientReviveNodeAdapter[]
---@field _model ClientReviveModel
---@field _on_revive (fun(mode: string))?
---@field _on_purchase (fun(product: string))?
---@field _initialized boolean
---@field _frame ClientUiLayoutFrame
---@field _root ClientReviveNodeAdapter
---@field _modal_mask ClientReviveNodeAdapter
---@field _modal_bg ClientReviveNodeAdapter
---@field _countdown_card ClientReviveNodeAdapter
---@field _countdown_caption ClientReviveNodeAdapter
---@field _countdown_value ClientReviveNodeAdapter
---@field _countdown_effect ClientReviveNodeAdapter
---@field _shop_title ClientReviveNodeAdapter
---@field _shop_card ClientReviveNodeAdapter
---@field _feedback_text ClientReviveNodeAdapter
---@field _mode_rows ClientReviveModeRow[]
---@field _shop_rows ClientReviveShopRow[]
local RevivePanel = {}
RevivePanel.__index = RevivePanel

local round4 = LayoutUtil.round4
local scaled_font = LayoutUtil.scaled_font
local valid_resolution = LayoutUtil.valid_resolution
local expect = PanelRuntime.expect

---@param node ClientReviveNodeAdapter?
---@param name string
---@return ClientReviveNodeAdapter
local function require_node(node, name)
  if node == nil then
    error("UI 工厂创建节点失败: " .. name, 3)
  end
  return node
end



---@param factory ClientReviveUiFactory
---@param options table?
---@return ClientRevivePanel
function RevivePanel.new(factory, options)
  if type(factory) ~= "table"
    or type(factory.create_container) ~= "function"
    or type(factory.create_label) ~= "function"
    or type(factory.create_image) ~= "function"
    or type(factory.create_button) ~= "function"
  then
    error("RevivePanel.new 需要注入提供 create_container/create_label/create_image/create_button 的 UI 工厂", 2)
  end
  local on_revive = nil
  local on_purchase = nil
  if type(options) == "table" then
    on_revive = options.on_revive
    on_purchase = options.on_purchase
  end
  return setmetatable({
    _factory = PanelRuntime.factory(factory),
    _model = ReviveModel.new(),
    _mode_visible = Spoke.State.new(),
    _width = Spoke.State.new(0),
    _height = Spoke.State.new(0),
    _retry_state = Spoke.State.new(0),
    _projection = PanelRuntime.new_projection(),
    _visibility_nodes = {},
    _on_revive = on_revive,
    _on_purchase = on_purchase,
    _initialized = false,
    _frame = Layout.new_frame(),
    _mode_rows = {},
    _shop_rows = {},
  }, RevivePanel)
end

local function init_hidden(panel, node)
  local nodes = panel._visibility_nodes
  nodes[#nodes + 1] = node
  PanelRuntime.init_field(panel, node, "set_visible", false)
end

---@return ClientRevivePanel
function RevivePanel:Init()
  if self._initialized or self._disposed then
    return self
  end
  PanelRuntime.init(self)
  local factory = self._factory
  local root = require_node(factory:create_container("revive_root", {
    z_order = Tokens.Z.MODAL_MASK,
  }), "revive_root")
  init_hidden(self, root)
  self._root = root

  local modal_mask = require_node(factory:create_image("revive_modal_mask", {
    parent = root,
    image = Tokens.ASSET.MODAL_MASK,
    color = Tokens.COLOR.TINT_WHITE,
    opacity = Tokens.OPACITY.MODAL_MASK,
    touch_enabled = true,
    swallow_touch = true,
    z_order = Tokens.Z.MODAL_MASK,
  }), "revive_modal_mask")
  init_hidden(self, modal_mask)
  self._modal_mask = modal_mask

  local modal_bg = require_node(factory:create_image("revive_modal_bg", {
    parent = root,
    image = Tokens.ASSET.MODAL_PANEL,
    color = Tokens.COLOR.TINT_WHITE,
    opacity = Tokens.OPACITY.SOLID,
    stretch = Tokens.STRETCH.MODAL_PANEL,
    z_order = Tokens.Z.MODAL_PANEL,
  }), "revive_modal_bg")
  init_hidden(self, modal_bg)
  self._modal_bg = modal_bg

  local countdown_card = require_node(factory:create_image("revive_countdown_card", {
    parent = modal_bg,
    image = Tokens.ASSET.ROUND_RECT,
    color = Tokens.COLOR.CARD_CREAM,
    opacity = Tokens.OPACITY.SOLID,
    stretch = Tokens.STRETCH.SUB_CARD,
    z_order = Tokens.Z.MODAL_CARD,
  }), "revive_countdown_card")
  init_hidden(self, countdown_card)
  self._countdown_card = countdown_card
  local countdown_caption = require_node(factory:create_label("revive_countdown_caption", {
    parent = countdown_card,
    color = Tokens.COLOR.TEXT_DARK,
    bold = true,
    font_size = Tokens.FONT_SIZE.TITLE,
    align_h = "left",
    align_v = "center",
    z_order = Tokens.Z.MODAL_LABEL,
  }), "revive_countdown_caption")
  PanelRuntime.init_text(self, countdown_caption, ReviveConfig.COUNTDOWN_CAPTION)
  init_hidden(self, countdown_caption)
  self._countdown_caption = countdown_caption
  local countdown_value = require_node(factory:create_label("revive_countdown_value", {
    parent = countdown_card,
    text = EMPTY_TEXT,
    color = Tokens.COLOR.TEXT_GOLD,
    bold = true,
    font_size = Tokens.FONT_SIZE.TITLE,
    align_h = "left",
    align_v = "center",
    z_order = Tokens.Z.MODAL_LABEL,
  }), "revive_countdown_value")
  init_hidden(self, countdown_value)
  self._countdown_value = countdown_value
  local countdown_effect = require_node(factory:create_label("revive_countdown_effect", {
    parent = countdown_card,
    color = Tokens.COLOR.TEXT_DARK,
    font_size = Tokens.FONT_SIZE.SUBTITLE,
    align_h = "left",
    align_v = "center",
    z_order = Tokens.Z.MODAL_LABEL,
  }), "revive_countdown_effect")
  PanelRuntime.init_text(self, countdown_effect, ReviveConfig.COUNTDOWN_EFFECT_TEXT)
  init_hidden(self, countdown_effect)
  self._countdown_effect = countdown_effect

  local mode_rows = self._mode_rows
  for i = 1, #MODE_ROWS do
    local row = MODE_ROWS[i]
    local prefix = "revive_mode_" .. row.id
    local card = require_node(factory:create_image(prefix .. "_card", {
      parent = modal_bg,
      image = Tokens.ASSET.ROUND_RECT,
      color = Tokens.COLOR.CARD_CREAM,
      opacity = Tokens.OPACITY.SOLID,
      stretch = Tokens.STRETCH.SUB_CARD,
      z_order = Tokens.Z.MODAL_CARD,
    }), prefix .. "_card")
    init_hidden(self, card)
    local label = require_node(factory:create_label(prefix .. "_label", {
      parent = card,
      color = Tokens.COLOR.TEXT_DARK,
      bold = true,
      font_size = Tokens.FONT_SIZE.TITLE,
      align_h = "center",
      align_v = "center",
      z_order = Tokens.Z.MODAL_LABEL,
    }), prefix .. "_label")
    PanelRuntime.init_text(self, label, row.label)
    init_hidden(self, label)
    local price = require_node(factory:create_label(prefix .. "_price", {
      parent = card,
      color = Tokens.COLOR.TEXT_GOLD,
      font_size = Tokens.FONT_SIZE.SUBTITLE,
      align_h = "center",
      align_v = "center",
      z_order = Tokens.Z.MODAL_LABEL,
    }), prefix .. "_price")
    PanelRuntime.init_text(self, price, row.price_text)
    init_hidden(self, price)
    local effect = require_node(factory:create_label(prefix .. "_effect", {
      parent = card,
      color = Tokens.COLOR.TEXT_DARK,
      font_size = Tokens.FONT_SIZE.SUBTITLE,
      align_h = "center",
      align_v = "center",
      z_order = Tokens.Z.MODAL_LABEL,
    }), prefix .. "_effect")
    PanelRuntime.init_text(self, effect, row.effect_text)
    init_hidden(self, effect)
    local status = require_node(factory:create_label(prefix .. "_status", {
      parent = card,
      text = EMPTY_TEXT,
      color = Tokens.COLOR.TEXT_SUB,
      font_size = Tokens.FONT_SIZE.SUBTITLE,
      align_h = "center",
      align_v = "center",
      z_order = Tokens.Z.MODAL_LABEL,
    }), prefix .. "_status")
    init_hidden(self, status)
    local button = require_node(factory:create_button(prefix .. "_button", {
      parent = card,
      image = Tokens.ASSET.ROUND_RECT,
      color = Tokens.COLOR.BTN_GOLD,
      disable_color = Tokens.COLOR.BTN_DISABLED,
      text_color = Tokens.COLOR.BTN_GOLD_TEXT,
      font_size = Tokens.FONT_SIZE.HEADING,
      stretch = Tokens.STRETCH.BUTTON,
      z_order = Tokens.Z.MODAL_CONTENT,
      disabled = true,
    }), prefix .. "_button")
    PanelRuntime.init_text(self, button, row.label)
    init_hidden(self, button)
    if button.set_disabled ~= nil then
      PanelRuntime.init_field(self, button, "set_disabled", true)
    end
    if button.on_click ~= nil then
      local mode_id = row.id
      button:on_click(function()
        ---@type table?
        local entry = self._model:view().modes_by_id[mode_id]
        if not self._disposed and self._mode_visible:now() ~= false and entry ~= nil and entry.enabled and self._on_revive ~= nil then
          self._on_revive(mode_id)
        end
      end)
    end
    mode_rows[i] = {
      id = row.id,
      card = card,
      label = label,
      price = price,
      effect = effect,
      status = status,
      button = button,
    }
  end

  local shop_title = require_node(factory:create_label("revive_shop_title", {
    parent = modal_bg,
    color = Tokens.COLOR.TEXT_DARK,
    bold = true,
    font_size = Tokens.FONT_SIZE.TITLE,
    align_h = "left",
    align_v = "center",
    z_order = Tokens.Z.MODAL_LABEL,
  }), "revive_shop_title")
  PanelRuntime.init_text(self, shop_title, ReviveConfig.SHOP_TITLE)
  init_hidden(self, shop_title)
  self._shop_title = shop_title

  local shop_card = require_node(factory:create_image("revive_shop_card", {
    parent = modal_bg,
    image = Tokens.ASSET.ROUND_RECT,
    color = Tokens.COLOR.CARD_CREAM,
    opacity = Tokens.OPACITY.SOLID,
    stretch = Tokens.STRETCH.SUB_CARD,
    z_order = Tokens.Z.MODAL_CARD,
  }), "revive_shop_card")
  init_hidden(self, shop_card)
  self._shop_card = shop_card

  local shop_rows = self._shop_rows
  for i = 1, #SHOP_ROWS do
    local row = SHOP_ROWS[i]
    local prefix = "revive_shop_" .. row.id
    local name = require_node(factory:create_label(prefix .. "_name", {
      parent = shop_card,
      color = Tokens.COLOR.TEXT_DARK,
      bold = true,
      font_size = Tokens.FONT_SIZE.HEADING,
      align_h = "left",
      align_v = "center",
      z_order = Tokens.Z.MODAL_LABEL,
    }), prefix .. "_name")
    PanelRuntime.init_text(self, name, row.label)
    init_hidden(self, name)
    local price = require_node(factory:create_label(prefix .. "_price", {
      parent = shop_card,
      text = EMPTY_TEXT,
      color = Tokens.COLOR.TEXT_GOLD,
      font_size = Tokens.FONT_SIZE.HEADING,
      align_h = "left",
      align_v = "center",
      z_order = Tokens.Z.MODAL_LABEL,
    }), prefix .. "_price")
    init_hidden(self, price)
    local level = require_node(factory:create_label(prefix .. "_level", {
      parent = shop_card,
      text = EMPTY_TEXT,
      color = Tokens.COLOR.TEXT_DARK,
      font_size = Tokens.FONT_SIZE.HEADING,
      align_h = "left",
      align_v = "center",
      z_order = Tokens.Z.MODAL_LABEL,
    }), prefix .. "_level")
    init_hidden(self, level)
    local status = require_node(factory:create_label(prefix .. "_status", {
      parent = shop_card,
      color = Tokens.COLOR.TEXT_SUB,
      font_size = Tokens.FONT_SIZE.HEADING,
      align_h = "left",
      align_v = "center",
      z_order = Tokens.Z.MODAL_LABEL,
    }), prefix .. "_status")
    PanelRuntime.init_text(self, status, row.effect_text)
    init_hidden(self, status)
    local button = require_node(factory:create_button(prefix .. "_button", {
      parent = shop_card,
      image = Tokens.ASSET.ROUND_RECT,
      color = Tokens.COLOR.BTN_BLUE,
      disable_color = Tokens.COLOR.BTN_DISABLED,
      text_color = Tokens.COLOR.BTN_BLUE_TEXT,
      text = ReviveConfig.STATUS_BUY,
      font_size = Tokens.FONT_SIZE.HEADING,
      stretch = Tokens.STRETCH.BUTTON,
      z_order = Tokens.Z.MODAL_CONTENT,
      disabled = true,
    }), prefix .. "_button")
    init_hidden(self, button)
    if button.set_disabled ~= nil then
      PanelRuntime.init_field(self, button, "set_disabled", true)
    end
    if button.on_click ~= nil then
      local product_id = row.id
      button:on_click(function()
        ---@type table?
        local entry = self._model:view().shop_by_id[product_id]
        if not self._disposed and self._mode_visible:now() ~= false and entry ~= nil and entry.enabled and self._on_purchase ~= nil then
          self._on_purchase(product_id)
        end
      end)
    end
    shop_rows[i] = {
      id = row.id,
      name = name,
      price = price,
      level = level,
      status = status,
      button = button,
    }
  end

  local feedback_text = require_node(factory:create_label("revive_feedback_text", {
    parent = modal_bg,
    text = EMPTY_TEXT,
    color = Tokens.COLOR.TEXT_DARK,
    font_size = Tokens.FONT_SIZE.HEADING,
    align_h = "center",
    align_v = "center",
    z_order = Tokens.Z.MODAL_LABEL,
  }), "revive_feedback_text")
  init_hidden(self, feedback_text)
  self._feedback_text = feedback_text

  self._initialized = true
  return self
end

local function assert_initialized(panel)
  if not panel._initialized then error("RevivePanel 需先调用 Init", 3) end
end

local project

---@param source table?
---@return table
function RevivePanel:Update(source)
  assert_initialized(self)
  if self._disposed then return self:view() end
  local view = self._model:update(source)
  PanelRuntime.sync(self, project)
  return view
end

local function apply(panel, reduce, first, second)
  assert_initialized(panel)
  if panel._disposed then return false end
  local accepted = reduce(panel._model, first, second)
  if accepted then PanelRuntime.sync(panel, project) end
  return accepted
end

function RevivePanel:begin_purchase(product, request_id)
  return apply(self, ReviveModel.begin_purchase, product, request_id)
end

function RevivePanel:begin_revive(mode, request_id)
  return apply(self, ReviveModel.begin_revive, mode, request_id)
end

function RevivePanel:apply_purchase_result(receipt)
  return apply(self, ReviveModel.apply_purchase_result, receipt)
end

function RevivePanel:apply_revive_result(receipt)
  return apply(self, ReviveModel.apply_revive_result, receipt)
end

function RevivePanel:apply_receipt(message)
  return apply(self, ReviveModel.apply_receipt, message)
end

local function set_resolution(panel, width, height)
  panel._width:set(width)
  panel._height:set(height)
end

---@param sw number
---@param sh number
---@return boolean
function RevivePanel:Relayout(sw, sh)
  assert_initialized(self)
  if not valid_resolution(sw) or not valid_resolution(sh) then return false end
  if self._disposed then return true end
  Spoke.batch(set_resolution, self, sw, sh)
  return PanelRuntime.sync(self)
end

local function relayout(self, sw, sh)
  if self._factory.set_layout_size ~= nil then
    self._factory:set_layout_size(sw, sh)
  end
  Layout.compute_into(sw, sh, self._frame)
  local frame = self._frame
  local scale = frame.scale

  -- 全屏复活底板铺满视口，内部内容区落入 CoreGui 与安全区之内。
  expect(self, self._root, "set_position", 0, 0, sh)
  expect(self, self._root, "set_size", sw, sh)
  expect(self, self._modal_mask, "set_position", 0, 0)
  expect(self, self._modal_mask, "set_size", sw, sh)
  expect(self, self._modal_bg, "set_position", 0, 0)
  expect(self, self._modal_bg, "set_size", sw, sh)

  -- 全屏复活界面字号整体上调两档受控字阶（4px 栅格：24->32、20->28、16->24）。
  local title_font = scaled_font(Tokens.FONT_SIZE.TITLE, scale, MIN_FONT_SIZE)
  local body_font = scaled_font(Tokens.FONT_SIZE.HEADING, scale, MIN_FONT_SIZE)
  local button_font = scaled_font(Tokens.FONT_SIZE.HEADING, scale, MIN_FONT_SIZE)
  local caption_font = scaled_font(Tokens.FONT_SIZE.SUBTITLE, scale, MIN_FONT_SIZE)

  local content_x = frame.margin
  local inner_w = frame.modal_avail_width
  if inner_w < 1 then
    inner_w = 1
  end
  local gap_sm = math.max(8, round4(GAP_SM * scale))
  local gap_md = math.max(8, round4(GAP_MD * scale))
  local gap_lg = math.max(8, round4(GAP_LG * scale))
  local card_pad = math.max(8, round4(CARD_PAD * scale))
  local card_gap = math.max(4, round4(CARD_GAP * scale))
  local inline_gap = math.max(4, round4(INLINE_GAP * scale))

  local shop_title_h = math.max(round4(SHOP_TITLE_HEIGHT * scale), title_font + 4)
  local shop_row_h = math.max(MIN_BUTTON_HEIGHT, round4(SHOP_ROW_HEIGHT * scale), body_font + 12)
  local row_gap = card_gap
  local shop_card_h = card_pad * 2
    + #SHOP_ROWS * shop_row_h
    + (#SHOP_ROWS - 1) * row_gap

  local countdown_header_h = math.max(round4(HEADER_HEIGHT * scale), title_font + 4)
  local countdown_effect_h = math.max(round4(COUNTDOWN_EFFECT_HEIGHT * scale), caption_font + 4)
  local countdown_card_h = card_pad * 2 + countdown_header_h + card_gap + countdown_effect_h

  local mode_title_h = math.max(round4(MODE_TITLE_HEIGHT * scale), title_font + 4)
  local mode_price_h = math.max(round4(MODE_PRICE_HEIGHT * scale), caption_font + 4)
  local mode_effect_h = math.max(round4(MODE_EFFECT_HEIGHT * scale), caption_font + 4)
  local mode_status_h = mode_price_h
  local button_h = math.max(MIN_BUTTON_HEIGHT, round4(BUTTON_HEIGHT * scale), button_font + 12)
  local mode_card_h = math.max(
    round4(MODE_CARD_HEIGHT * scale),
    card_pad * 2 + mode_title_h + mode_price_h + mode_effect_h + mode_status_h + button_h + card_gap * 4
  )
  local feedback_h = math.max(round4(FEEDBACK_HEIGHT * scale), body_font + 4)
  local content_h = shop_title_h
    + gap_sm
    + shop_card_h
    + gap_lg
    + countdown_card_h
    + gap_md
    + mode_card_h
    + gap_sm
    + feedback_h
  local avail_h = frame.modal_avail_height
  local content_top = frame.modal_top
  if avail_h > content_h then
    content_top = content_top + math.floor((avail_h - content_h) * 0.5)
  elseif sh > content_h then
    content_top = math.floor((sh - content_h) * 0.5)
  end

  -- 复活商城在上，复活区域（倒计时自动复活区 + 付费复活选项卡）在下。
  local shop_title_y = content_top
  local shop_card_y = shop_title_y + shop_title_h + gap_sm
  local countdown_y = shop_card_y + shop_card_h + gap_lg
  local mode_y = countdown_y + countdown_card_h + gap_md
  local feedback_y = mode_y + mode_card_h + gap_sm

  local shop_title = self._shop_title
  expect(self, shop_title, "set_position", content_x, shop_title_y)
  expect(self, shop_title, "set_size", inner_w, shop_title_h)
  expect(self, shop_title, "set_font_size", title_font)

  local shop_card = self._shop_card
  expect(self, shop_card, "set_position", content_x, shop_card_y)
  expect(self, shop_card, "set_size", inner_w, shop_card_h)
  local shop_row_w = inner_w - card_pad * 2
  if shop_row_w < 1 then
    shop_row_w = 1
  end
  local shop_button_w = math.max(64, math.floor(round4(SHOP_BUTTON_WIDTH * scale)))
  if shop_button_w > shop_row_w then
    shop_button_w = math.floor(shop_row_w)
  end
  local col_gap = math.max(4, round4(GAP_SM * scale))
  local columns_rem = shop_row_w - shop_button_w - col_gap * 4
  if columns_rem < 4 then
    columns_rem = 4
  end
  local name_w = math.floor(columns_rem * 0.28)
  local price_w = math.floor(columns_rem * 0.22)
  local level_w = math.floor(columns_rem * 0.18)
  local status_w = columns_rem - name_w - price_w - level_w
  local name_x = card_pad
  local price_x = name_x + name_w + col_gap
  local level_x = price_x + price_w + col_gap
  local status_x = level_x + level_w + col_gap
  local shop_button_x = card_pad + shop_row_w - shop_button_w
  local shop_rows = self._shop_rows
  local row_y = card_pad
  for i = 1, #shop_rows do
    local row = shop_rows[i]
    local name = row.name
    expect(self, name, "set_position", name_x, row_y)
    expect(self, name, "set_size", name_w, shop_row_h)
    expect(self, name, "set_font_size", body_font)
    local price = row.price
    expect(self, price, "set_position", price_x, row_y)
    expect(self, price, "set_size", price_w, shop_row_h)
    expect(self, price, "set_font_size", body_font)
    local level = row.level
    expect(self, level, "set_position", level_x, row_y)
    expect(self, level, "set_size", level_w, shop_row_h)
    expect(self, level, "set_font_size", body_font)
    local status = row.status
    expect(self, status, "set_position", status_x, row_y)
    expect(self, status, "set_size", status_w, shop_row_h)
    expect(self, status, "set_font_size", body_font)
    local button = row.button
    expect(self, button, "set_position", shop_button_x, row_y)
    expect(self, button, "set_size", shop_button_w, shop_row_h)
    expect(self, button, "set_font_size", button_font)
    row_y = row_y + shop_row_h + row_gap
  end

  local countdown_card = self._countdown_card
  expect(self, countdown_card, "set_position", content_x, countdown_y)
  expect(self, countdown_card, "set_size", inner_w, countdown_card_h)
  local countdown_inner_w = math.floor(inner_w) - math.floor(card_pad * 2)
  if countdown_inner_w < 1 then
    countdown_inner_w = 1
  end
  local countdown_caption_w = math.floor(math.min(round4(COUNTDOWN_CAPTION_WIDTH * scale), countdown_inner_w))
  local countdown_value_w = math.floor(math.min(
    round4(COUNTDOWN_VALUE_WIDTH * scale),
    math.max(1, countdown_inner_w - countdown_caption_w - inline_gap)
  ))
  local countdown_caption_x = card_pad
  local countdown_value_x = countdown_caption_x + countdown_caption_w + inline_gap
  local countdown_effect_y = card_pad + countdown_header_h + card_gap
  local countdown_caption = self._countdown_caption
  expect(self, countdown_caption, "set_position", countdown_caption_x, card_pad)
  expect(self, countdown_caption, "set_size", countdown_caption_w, countdown_header_h)
  expect(self, countdown_caption, "set_font_size", title_font)
  local countdown_value = self._countdown_value
  expect(self, countdown_value, "set_position", countdown_value_x, card_pad)
  expect(self, countdown_value, "set_size", countdown_value_w, countdown_header_h)
  expect(self, countdown_value, "set_font_size", title_font)
  local countdown_effect = self._countdown_effect
  expect(self, countdown_effect, "set_position", card_pad, countdown_effect_y)
  expect(self, countdown_effect, "set_size", countdown_inner_w, countdown_effect_h)
  expect(self, countdown_effect, "set_font_size", caption_font)

  local mode_rows = self._mode_rows
  local mode_count = #mode_rows
  local mode_gap = gap_md
  local mode_card_w = math.floor((inner_w - mode_gap * (mode_count - 1)) / mode_count)
  if mode_card_w < 1 then
    mode_card_w = 1
  end
  local mode_inner_w = mode_card_w - card_pad * 2
  if mode_inner_w < 1 then
    mode_inner_w = 1
  end
  local mode_card_x = content_x
  for i = 1, mode_count do
    local row = mode_rows[i]
    local card = row.card
    expect(self, card, "set_position", mode_card_x, mode_y)
    expect(self, card, "set_size", mode_card_w, mode_card_h)
    local label = row.label
    expect(self, label, "set_position", card_pad, card_pad)
    expect(self, label, "set_size", mode_inner_w, mode_title_h)
    expect(self, label, "set_font_size", title_font)
    local price = row.price
    local price_y = card_pad + mode_title_h + card_gap
    expect(self, price, "set_position", card_pad, price_y)
    expect(self, price, "set_size", mode_inner_w, mode_price_h)
    expect(self, price, "set_font_size", caption_font)
    local effect = row.effect
    local effect_y = price_y + mode_price_h + card_gap
    expect(self, effect, "set_position", card_pad, effect_y)
    expect(self, effect, "set_size", mode_inner_w, mode_effect_h)
    expect(self, effect, "set_font_size", caption_font)
    local status = row.status
    local status_y = effect_y + mode_effect_h + card_gap
    expect(self, status, "set_position", card_pad, status_y)
    expect(self, status, "set_size", mode_inner_w, mode_status_h)
    expect(self, status, "set_font_size", caption_font)
    local button = row.button
    local button_y = status_y + mode_status_h + card_gap
    expect(self, button, "set_position", card_pad, button_y)
    expect(self, button, "set_size", mode_inner_w, button_h)
    expect(self, button, "set_font_size", button_font)
    mode_card_x = mode_card_x + mode_card_w + mode_gap
  end

  local feedback_text = self._feedback_text
  expect(self, feedback_text, "set_position", content_x, feedback_y)
  expect(self, feedback_text, "set_size", inner_w, feedback_h)
  expect(self, feedback_text, "set_font_size", body_font)
end

---@return table
function RevivePanel:view()
  return self._model:view()
end

function RevivePanel:set_visible(visible)
  if self._disposed then return end
  self._mode_visible:set(visible)
  if self._initialized then PanelRuntime.sync(self, project) end
end

local function button_disabled(panel, button, disabled)
  if button.set_disabled ~= nil then
    expect(panel, button, "set_disabled", disabled)
  end
end

local function project_layout(panel, width, height)
  if valid_resolution(width) and valid_resolution(height)
    and (width ~= panel._layout_width or height ~= panel._layout_height) then
    relayout(panel, width, height)
    panel._layout_width, panel._layout_height = width, height
  end
end

local function project_content(panel, visible, view)
  for _, node in ipairs(panel._visibility_nodes) do
    expect(panel, node, "set_visible", visible)
  end
  expect(panel, panel._countdown_value, "set_text", view.countdown_text)
  local feedback = view.feedback_text
  if not view.visible and feedback ~= ReviveConfig.STATUS_REVIVE_OK then feedback = EMPTY_TEXT end
  expect(panel, panel._feedback_text, "set_text", feedback)
  for index, row in ipairs(panel._mode_rows) do
    local entry = view.modes[index]
    expect(panel, row.status, "set_text", entry.status_text)
    button_disabled(panel, row.button, not visible or not entry.enabled)
  end
  for index, row in ipairs(panel._shop_rows) do
    local entry = view.shop[index]
    expect(panel, row.price, "set_text", entry.price_text)
    expect(panel, row.level, "set_text", entry.level_text)
    expect(panel, row.button, "set_text", entry.status_text)
    button_disabled(panel, row.button, not visible or not entry.enabled)
  end
end

project = function(panel)
  local view = panel._model:view()
  project_layout(panel, panel._width:now(), panel._height:now())
  project_content(panel, panel._mode_visible:now() ~= false and view.visible == true, view)
end

RevivePanel.dispose = PanelRuntime.dispose
RevivePanel._projection_clean = PanelRuntime.clean
RevivePanel._projection_hidden = PanelRuntime.hidden
RevivePanel._request_projection_retry = PanelRuntime.request_retry

---@param builder ClientPanelScope
function RevivePanel:attach_spoke(builder)
  if not self._initialized or self._spoke_attached or self._disposed then
    error("复活面板必须已初始化、未挂接且未释放", 2)
  end
  local model = self._model
  PanelRuntime.effect(self, builder, function(panel, effect)
    effect:d(model._revision)
    project_layout(panel, effect:d(panel._width), effect:d(panel._height))
    local view = model:view()
    project_content(panel, effect:d(panel._mode_visible) ~= false and view.visible == true, view)
  end)
end

return RevivePanel
