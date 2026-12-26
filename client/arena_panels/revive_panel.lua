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
local DIGIT_WIDTH_EM = 0.6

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
---@field price_digits integer
---@field price_icon ClientReviveNodeAdapter
---@field price ClientReviveNodeAdapter
---@field effect ClientReviveNodeAdapter
---@field status ClientReviveNodeAdapter
---@field button ClientReviveNodeAdapter

---@class ClientReviveShopRow
---@field id string
---@field name ClientReviveNodeAdapter
---@field price_icon ClientReviveNodeAdapter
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
local expect = PanelRuntime.expect
local place = PanelRuntime.place
local require_node = PanelRuntime.require_node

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

local function track_hidden(panel, node)
  panel._visibility_nodes[#panel._visibility_nodes + 1] = node
  return node
end

local function init_hidden(panel, node)
  PanelRuntime.init_field(panel, node, "set_visible", false)
  return track_hidden(panel, node)
end

local function init_label(panel, name, options, text)
  return track_hidden(panel, PanelRuntime.label(panel, name, options, text))
end

local function init_price_icon(panel, parent, prefix, image)
  local name = prefix .. "_price_icon"
  return init_hidden(panel, require_node(panel._factory:create_image(name, {
    parent = parent, image = image, color = Tokens.COLOR.TINT_WHITE,
    opacity = Tokens.OPACITY.SOLID, z_order = Tokens.Z.MODAL_LABEL,
  }), name))
end

local function init_button(panel, name, options, text)
  local button = track_hidden(panel, PanelRuntime.button(panel, name, options, text))
  if button.set_disabled ~= nil then
    PanelRuntime.init_field(panel, button, "set_disabled", true)
  end
  return button
end

local function card_options(parent)
  return {
    parent = parent, image = Tokens.ASSET.ROUND_RECT, color = Tokens.COLOR.CARD_CREAM,
    opacity = Tokens.OPACITY.SOLID, stretch = Tokens.STRETCH.SUB_CARD, z_order = Tokens.Z.MODAL_CARD,
  }
end

---@return ClientRevivePanel
function RevivePanel:Init()
  if self._initialized or self._disposed then
    return self
  end
  PanelRuntime.init(self)
  local factory = self._factory
  local root = init_hidden(self, require_node(factory:create_container("revive_root", {
    z_order = Tokens.Z.MODAL_MASK,
  }), "revive_root"))
  self._root = root

  local modal_mask = init_hidden(self, require_node(factory:create_image("revive_modal_mask", {
    parent = root, image = Tokens.ASSET.MODAL_MASK, color = Tokens.COLOR.TINT_WHITE,
    opacity = Tokens.OPACITY.MODAL_MASK, touch_enabled = true, swallow_touch = true, z_order = Tokens.Z.MODAL_MASK,
  }), "revive_modal_mask"))
  self._modal_mask = modal_mask

  local modal_bg = init_hidden(self, require_node(factory:create_image("revive_modal_bg", {
    parent = root, image = Tokens.ASSET.MODAL_PANEL, color = Tokens.COLOR.TINT_WHITE, opacity = Tokens.OPACITY.SOLID,
    stretch = Tokens.STRETCH.MODAL_PANEL, z_order = Tokens.Z.MODAL_PANEL,
  }), "revive_modal_bg"))
  self._modal_bg = modal_bg

  local countdown_card = init_hidden(self, require_node(
    factory:create_image("revive_countdown_card", card_options(modal_bg)), "revive_countdown_card"))
  self._countdown_card = countdown_card
  self._countdown_caption = init_label(self, "revive_countdown_caption", {
    parent = countdown_card, color = Tokens.COLOR.TEXT_DARK, bold = true, font_size = Tokens.FONT_SIZE.TITLE,
    align_h = "left", align_v = "center", z_order = Tokens.Z.MODAL_LABEL,
  }, ReviveConfig.COUNTDOWN_CAPTION)
  self._countdown_value = init_label(self, "revive_countdown_value", {
    parent = countdown_card, text = EMPTY_TEXT, color = Tokens.COLOR.TEXT_GOLD, bold = true,
    font_size = Tokens.FONT_SIZE.TITLE, align_h = "left", align_v = "center", z_order = Tokens.Z.MODAL_LABEL,
  })
  self._countdown_effect = init_label(self, "revive_countdown_effect", {
    parent = countdown_card, color = Tokens.COLOR.TEXT_DARK, font_size = Tokens.FONT_SIZE.SUBTITLE,
    align_h = "left", align_v = "center", z_order = Tokens.Z.MODAL_LABEL,
  }, ReviveConfig.COUNTDOWN_EFFECT_TEXT)

  for i = 1, #MODE_ROWS do
    local row = MODE_ROWS[i]
    local prefix = "revive_mode_" .. row.id
    local card = init_hidden(self, require_node(factory:create_image(prefix .. "_card", card_options(modal_bg)), prefix .. "_card"))
    local label = init_label(self, prefix .. "_label", {
      parent = card, color = Tokens.COLOR.TEXT_DARK, bold = true, font_size = Tokens.FONT_SIZE.TITLE,
      align_h = "center", align_v = "center", z_order = Tokens.Z.MODAL_LABEL,
    }, row.label)
    local price = init_label(self, prefix .. "_price", {
      parent = card, color = Tokens.COLOR.TEXT_GOLD, font_size = Tokens.FONT_SIZE.SUBTITLE,
      align_h = "left", align_v = "center", z_order = Tokens.Z.MODAL_LABEL,
    }, row.price_text)
    local effect = init_label(self, prefix .. "_effect", {
      parent = card, color = Tokens.COLOR.TEXT_DARK, font_size = Tokens.FONT_SIZE.SUBTITLE,
      align_h = "center", align_v = "center", z_order = Tokens.Z.MODAL_LABEL,
    }, row.effect_text)
    local status = init_label(self, prefix .. "_status", {
      parent = card, text = EMPTY_TEXT, color = Tokens.COLOR.TEXT_SUB, font_size = Tokens.FONT_SIZE.SUBTITLE,
      align_h = "center", align_v = "center", z_order = Tokens.Z.MODAL_LABEL,
    })
    local button = init_button(self, prefix .. "_button", {
      parent = card, image = Tokens.ASSET.ROUND_RECT, color = Tokens.COLOR.BTN_GOLD,
      disable_color = Tokens.COLOR.BTN_DISABLED, text_color = Tokens.COLOR.BTN_GOLD_TEXT,
      font_size = Tokens.FONT_SIZE.HEADING, stretch = Tokens.STRETCH.BUTTON,
      z_order = Tokens.Z.MODAL_CONTENT, disabled = true,
    }, row.label)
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
    self._mode_rows[i] = {
      id = row.id, card = card, label = label, price = price,
      price_icon = init_price_icon(self, card, prefix, row.price_icon), price_digits = #row.price_text,
      effect = effect, status = status, button = button,
    }
  end

  self._shop_title = init_label(self, "revive_shop_title", {
    parent = modal_bg, color = Tokens.COLOR.TEXT_DARK, bold = true, font_size = Tokens.FONT_SIZE.TITLE,
    align_h = "left", align_v = "center", z_order = Tokens.Z.MODAL_LABEL,
  }, ReviveConfig.SHOP_TITLE)
  self._shop_card = init_hidden(self, require_node(
    factory:create_image("revive_shop_card", card_options(modal_bg)), "revive_shop_card"))

  for i = 1, #SHOP_ROWS do
    local row = SHOP_ROWS[i]
    local prefix = "revive_shop_" .. row.id
    local shop_card = self._shop_card
    local name = init_label(self, prefix .. "_name", {
      parent = shop_card, color = Tokens.COLOR.TEXT_DARK, bold = true, font_size = Tokens.FONT_SIZE.HEADING,
      align_h = "left", align_v = "center", z_order = Tokens.Z.MODAL_LABEL,
    }, row.label)
    local price = init_label(self, prefix .. "_price", {
      parent = shop_card, text = EMPTY_TEXT, color = Tokens.COLOR.TEXT_GOLD, font_size = Tokens.FONT_SIZE.HEADING,
      align_h = "left", align_v = "center", z_order = Tokens.Z.MODAL_LABEL,
    })
    local level = init_label(self, prefix .. "_level", {
      parent = shop_card, text = EMPTY_TEXT, color = Tokens.COLOR.TEXT_DARK, font_size = Tokens.FONT_SIZE.HEADING,
      align_h = "left", align_v = "center", z_order = Tokens.Z.MODAL_LABEL,
    })
    local status = init_label(self, prefix .. "_status", {
      parent = shop_card, color = Tokens.COLOR.TEXT_SUB, font_size = Tokens.FONT_SIZE.HEADING,
      align_h = "left", align_v = "center", z_order = Tokens.Z.MODAL_LABEL,
    }, row.effect_text)
    local button = init_button(self, prefix .. "_button", {
      parent = shop_card, image = Tokens.ASSET.ROUND_RECT, color = Tokens.COLOR.BTN_BLUE,
      disable_color = Tokens.COLOR.BTN_DISABLED, text_color = Tokens.COLOR.BTN_BLUE_TEXT,
      text = ReviveConfig.STATUS_BUY, font_size = Tokens.FONT_SIZE.HEADING, stretch = Tokens.STRETCH.BUTTON,
      z_order = Tokens.Z.MODAL_CONTENT, disabled = true,
    })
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
    self._shop_rows[i] = {
      id = row.id, name = name, price = price, level = level, status = status, button = button,
      price_icon = init_price_icon(self, shop_card, prefix, row.price_icon),
    }
  end

  self._feedback_text = init_label(self, "revive_feedback_text", {
    parent = modal_bg, text = EMPTY_TEXT, color = Tokens.COLOR.TEXT_DARK, font_size = Tokens.FONT_SIZE.HEADING,
    align_h = "center", align_v = "center", z_order = Tokens.Z.MODAL_LABEL,
  })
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

---@param sw number
---@param sh number
---@return boolean
function RevivePanel:Relayout(sw, sh)
  return PanelRuntime.relayout(self, sw, sh, nil, "RevivePanel 需先调用 Init", false)
end

local function layout_nodes(self, sw, sh)
  Layout.compute_into(sw, sh, self._frame)
  local frame = self._frame
  local scale = frame.scale

  -- 全屏复活底板铺满视口，内部内容区落入 CoreGui 与安全区之内。
  place(self, self._root, 0, 0, sw, sh, nil, sh)
  place(self, self._modal_mask, 0, 0, sw, sh)
  place(self, self._modal_bg, 0, 0, sw, sh)

  -- 复活界面字号整体上调两档受控字阶（4px 栅格：24->32、20->28、16->24）。
  local title_font = scaled_font(Tokens.FONT_SIZE.TITLE, scale, MIN_FONT_SIZE)
  local body_font = scaled_font(Tokens.FONT_SIZE.HEADING, scale, MIN_FONT_SIZE)
  local button_font = body_font
  local caption_font = scaled_font(Tokens.FONT_SIZE.SUBTITLE, scale, MIN_FONT_SIZE)

  local content_x = frame.margin
  local inner_w = math.max(1, frame.modal_avail_width)
  local gap_sm = math.max(8, round4(GAP_SM * scale))
  local gap_md = math.max(8, round4(GAP_MD * scale))
  local gap_lg = math.max(8, round4(GAP_LG * scale))
  local card_pad = math.max(8, round4(CARD_PAD * scale))
  local card_gap = math.max(4, round4(CARD_GAP * scale))
  local inline_gap = math.max(4, round4(INLINE_GAP * scale))

  local shop_title_h = math.max(round4(SHOP_TITLE_HEIGHT * scale), title_font + 4)
  local shop_row_h = math.max(MIN_BUTTON_HEIGHT, round4(SHOP_ROW_HEIGHT * scale), body_font + 12)
  local row_gap = card_gap
  local shop_card_h = card_pad * 2 + #SHOP_ROWS * shop_row_h + (#SHOP_ROWS - 1) * row_gap

  local countdown_header_h = math.max(round4(HEADER_HEIGHT * scale), title_font + 4)
  local countdown_effect_h = math.max(round4(COUNTDOWN_EFFECT_HEIGHT * scale), caption_font + 4)
  local countdown_card_h = card_pad * 2 + countdown_header_h + card_gap + countdown_effect_h

  local mode_title_h = math.max(round4(MODE_TITLE_HEIGHT * scale), title_font + 4)
  local mode_price_h = math.max(round4(MODE_PRICE_HEIGHT * scale), round4(caption_font + Tokens.GRID))
  local mode_effect_h = math.max(round4(MODE_EFFECT_HEIGHT * scale), caption_font + 4)
  local mode_status_h = mode_effect_h
  local button_h = math.max(MIN_BUTTON_HEIGHT, round4(BUTTON_HEIGHT * scale), button_font + 12)
  local mode_card_h = math.max(
    round4(MODE_CARD_HEIGHT * scale),
    card_pad * 2 + mode_title_h + mode_price_h + mode_effect_h + mode_status_h + button_h + card_gap * 4
  )
  local feedback_h = math.max(round4(FEEDBACK_HEIGHT * scale), body_font + 4)
  local content_h = countdown_card_h + gap_lg + shop_title_h + gap_sm + shop_card_h
    + gap_md + mode_card_h + gap_sm + feedback_h
  local avail_h = frame.modal_avail_height
  local content_top = frame.modal_top
  if avail_h > content_h then
    content_top = content_top + math.floor((avail_h - content_h) * 0.5)
  elseif sh > content_h then
    content_top = math.floor((sh - content_h) * 0.5)
  end

  local countdown_y = content_top
  local shop_title_y = countdown_y + countdown_card_h + gap_lg
  local shop_card_y = shop_title_y + shop_title_h + gap_sm
  local mode_y = shop_card_y + shop_card_h + gap_md
  local feedback_y = mode_y + mode_card_h + gap_sm

  place(self, self._shop_title, content_x, shop_title_y, inner_w, shop_title_h, title_font)
  place(self, self._shop_card, content_x, shop_card_y, inner_w, shop_card_h)
  local shop_row_w = math.max(1, inner_w - card_pad * 2)
  local shop_button_w = math.min(math.floor(shop_row_w), math.max(64, math.floor(round4(SHOP_BUTTON_WIDTH * scale))))
  local col_gap = math.max(4, round4(GAP_SM * scale))
  local columns_rem = math.max(4, shop_row_w - shop_button_w - col_gap * 4)
  local shop_icon_size = round4(body_font + Tokens.GRID)
  local full_price_w = shop_icon_size + card_gap + round4(body_font * ReviveConfig.SHOP_PRICE_DIGITS) + Tokens.GRID
  local price_w = math.min(full_price_w, round4(columns_rem * 0.4))
  local other_w = columns_rem - price_w
  local name_w = round4(other_w * 0.32)
  local level_w = round4(other_w * 0.22)
  local status_w = other_w - name_w - level_w
  local name_x = card_pad
  local price_x = name_x + name_w + col_gap
  local amount_x = price_x + shop_icon_size + card_gap
  local level_x = price_x + price_w + col_gap
  local status_x = level_x + level_w + col_gap
  local shop_button_x = card_pad + shop_row_w - shop_button_w
  local shop_rows = self._shop_rows
  for i = 1, #shop_rows do
    local row = shop_rows[i]
    local row_y = card_pad + (i - 1) * (shop_row_h + row_gap)
    place(self, row.name, name_x, row_y, name_w, shop_row_h, body_font)
    local icon_y = row_y + (shop_row_h - shop_icon_size) * 0.5
    place(self, row.price_icon, price_x, icon_y, shop_icon_size, shop_icon_size)
    place(self, row.price, amount_x, row_y, price_w - shop_icon_size - card_gap, shop_row_h, body_font)
    place(self, row.level, level_x, row_y, level_w, shop_row_h, body_font)
    place(self, row.status, status_x, row_y, status_w, shop_row_h, body_font)
    place(self, row.button, shop_button_x, row_y, shop_button_w, shop_row_h, button_font)
  end

  place(self, self._countdown_card, content_x, countdown_y, inner_w, countdown_card_h)
  local countdown_inner_w = math.max(1, math.floor(inner_w) - math.floor(card_pad * 2))
  local countdown_caption_w = math.floor(math.min(round4(COUNTDOWN_CAPTION_WIDTH * scale), countdown_inner_w))
  local countdown_value_w = math.floor(math.min(
    round4(COUNTDOWN_VALUE_WIDTH * scale),
    math.max(1, countdown_inner_w - countdown_caption_w - inline_gap)
  ))
  local countdown_value_x = card_pad + countdown_caption_w + inline_gap
  local countdown_effect_y = card_pad + countdown_header_h + card_gap
  place(self, self._countdown_caption, card_pad, card_pad, countdown_caption_w, countdown_header_h, title_font)
  place(self, self._countdown_value, countdown_value_x, card_pad, countdown_value_w, countdown_header_h, title_font)
  place(self, self._countdown_effect, card_pad, countdown_effect_y, countdown_inner_w, countdown_effect_h, caption_font)

  local mode_rows = self._mode_rows
  local mode_count = #mode_rows
  local mode_gap = gap_md
  local mode_card_w = math.max(1, math.floor((inner_w - mode_gap * (mode_count - 1)) / mode_count))
  local mode_inner_w = math.max(1, mode_card_w - card_pad * 2)
  local mode_card_x = content_x
  for i = 1, mode_count do
    local row = mode_rows[i]
    place(self, row.card, mode_card_x, mode_y, mode_card_w, mode_card_h)
    place(self, row.label, card_pad, card_pad, mode_inner_w, mode_title_h, title_font)
    local price_y = card_pad + mode_title_h + card_gap
    local digits_w = caption_font * row.price_digits
    local icon_x = round4((mode_card_w - mode_price_h - card_gap - digits_w * DIGIT_WIDTH_EM) * 0.5)
    place(self, row.price_icon, icon_x, price_y, mode_price_h, mode_price_h)
    local amount_w = round4(digits_w) + Tokens.GRID
    place(self, row.price, icon_x + mode_price_h + card_gap, price_y, amount_w, mode_price_h, caption_font)
    local effect_y = price_y + mode_price_h + card_gap
    place(self, row.effect, card_pad, effect_y, mode_inner_w, mode_effect_h, caption_font)
    local status_y = effect_y + mode_effect_h + card_gap
    place(self, row.status, card_pad, status_y, mode_inner_w, mode_status_h, caption_font)
    local button_y = status_y + mode_status_h + card_gap
    place(self, row.button, card_pad, button_y, mode_inner_w, button_h, button_font)
    mode_card_x = mode_card_x + mode_card_w + mode_gap
  end

  place(self, self._feedback_text, content_x, feedback_y, inner_w, feedback_h, body_font)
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
  PanelRuntime.apply_layout(panel, width, height, layout_nodes)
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
