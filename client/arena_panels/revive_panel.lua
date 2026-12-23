-- 复活等待与 ReviveShop 面板：14588 全屏遮罩 + 31003 明亮底板 + 11081 奶白子卡，全部节点在 Init 经注入工厂创建。
local ReviveConfig = require("client.arena_panels.revive_config")
local ReviveModel = require("client.arena_panels.revive_model")
local Layout = require("client.arena_panels.ui_layout")
local LayoutUtil = require("client.arena_panels.layout_util")
local Tokens = require("client.arena_panels.ui_tokens")

local MODE_ROWS = ReviveConfig.MODE_ROWS
local SHOP_ROWS = ReviveConfig.SHOP_ROWS
local EMPTY_TEXT = ReviveConfig.STATUS_EMPTY

local PANEL_WIDTH = 1120
local PANEL_HEIGHT = 820
local PANEL_PAD = 28
local HEADER_HEIGHT = 48
local PENALTY_HEIGHT = 60
local MODE_CARD_HEIGHT = 188
local MODE_TITLE_HEIGHT = 32
local MODE_PRICE_HEIGHT = 24
local SHOP_TITLE_HEIGHT = 32
local SHOP_ROW_HEIGHT = 44
local FEEDBACK_HEIGHT = 36
local GAP_SM = 12
local GAP_MD = 16
local GAP_LG = 20
local CARD_PAD = 16
local CARD_GAP = 8
local BUTTON_HEIGHT = 44
local SHOP_BUTTON_WIDTH = 200
local COUNTDOWN_CAPTION_WIDTH = 160
local COUNTDOWN_VALUE_WIDTH = 100
local GOLD_CAPTION_WIDTH = 72
local GOLD_VALUE_WIDTH = 120
local COIN_CAPTION_WIDTH = 96
local COIN_VALUE_WIDTH = 140
local INLINE_GAP = 8
local WALLET_GAP = 16
local MIN_FONT_SIZE = 12

---@class ClientReviveNodeAdapter
---@field set_text fun(self: ClientReviveNodeAdapter, text: string)
---@field set_visible fun(self: ClientReviveNodeAdapter, visible: boolean)
---@field set_position fun(self: ClientReviveNodeAdapter, x: number, y: number)
---@field set_size fun(self: ClientReviveNodeAdapter, width: number, height: number)
---@field set_font_size fun(self: ClientReviveNodeAdapter, size: integer)
---@field set_disabled (fun(self: ClientReviveNodeAdapter, disabled: boolean))?
---@field on_click (fun(self: ClientReviveNodeAdapter, callback: fun()))?

---@class ClientReviveUiFactory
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
---@field status ClientReviveNodeAdapter
---@field button ClientReviveNodeAdapter

---@class ClientReviveShopRow
---@field id string
---@field name ClientReviveNodeAdapter
---@field price ClientReviveNodeAdapter
---@field level ClientReviveNodeAdapter
---@field status ClientReviveNodeAdapter
---@field button ClientReviveNodeAdapter

---@class ClientRevivePanel
---@field _factory ClientReviveUiFactory
---@field _model ClientReviveModel
---@field _on_revive (fun(mode: string))?
---@field _on_purchase (fun(product: string))?
---@field _initialized boolean
---@field _frame ClientUiLayoutFrame
---@field _modal_rect ClientUiRect
---@field _root ClientReviveNodeAdapter
---@field _modal_mask ClientReviveNodeAdapter
---@field _modal_bg ClientReviveNodeAdapter
---@field _penalty_card ClientReviveNodeAdapter
---@field _countdown_caption ClientReviveNodeAdapter
---@field _countdown_value ClientReviveNodeAdapter
---@field _gold_caption ClientReviveNodeAdapter
---@field _gold_value ClientReviveNodeAdapter
---@field _coin_caption ClientReviveNodeAdapter
---@field _coin_value ClientReviveNodeAdapter
---@field _penalty_text ClientReviveNodeAdapter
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

---@param node ClientReviveNodeAdapter?
---@param name string
---@return ClientReviveNodeAdapter
local function require_node(node, name)
  if node == nil then
    error("UI 工厂创建节点失败: " .. name, 3)
  end
  return node
end

---@param panel ClientRevivePanel
---@param view table
local function apply_view(panel, view)
  local visible = view.visible
  panel._root:set_visible(visible)
  panel._modal_mask:set_visible(visible)
  panel._modal_bg:set_visible(visible)
  panel._penalty_card:set_visible(visible)
  panel._countdown_caption:set_visible(visible)
  panel._countdown_value:set_text(view.countdown_text)
  panel._countdown_value:set_visible(visible)
  panel._gold_caption:set_visible(visible)
  panel._gold_value:set_text(view.gold_beans_text)
  panel._gold_value:set_visible(visible)
  panel._coin_caption:set_visible(visible)
  panel._coin_value:set_text(view.paradise_coins_text)
  panel._coin_value:set_visible(visible)
  panel._penalty_text:set_text(view.penalty_text)
  panel._penalty_text:set_visible(visible)
  panel._shop_title:set_visible(visible)
  panel._shop_card:set_visible(visible)
  panel._feedback_text:set_text(view.feedback_text)
  panel._feedback_text:set_visible(visible)

  local mode_rows = panel._mode_rows
  local mode_views = view.modes
  for i = 1, #mode_rows do
    local row = mode_rows[i]
    local entry = mode_views[i]
    row.card:set_visible(visible)
    row.label:set_visible(visible)
    row.price:set_text(entry.price_text)
    row.price:set_visible(visible)
    row.status:set_text(entry.status_text)
    row.status:set_visible(visible)
    local button = row.button
    button:set_text(entry.label)
    button:set_visible(visible)
    if button.set_disabled ~= nil then
      button:set_disabled(not entry.enabled)
    end
  end

  local shop_rows = panel._shop_rows
  local shop_views = view.shop
  for i = 1, #shop_rows do
    local row = shop_rows[i]
    local entry = shop_views[i]
    row.name:set_visible(visible)
    row.price:set_text(entry.price_text)
    row.price:set_visible(visible)
    row.level:set_text(entry.level_text)
    row.level:set_visible(visible)
    row.status:set_text(entry.effect_text)
    row.status:set_visible(visible)
    local button = row.button
    button:set_text(entry.status_text)
    button:set_visible(visible)
    if button.set_disabled ~= nil then
      button:set_disabled(not entry.enabled)
    end
  end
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
    _factory = factory,
    _model = ReviveModel.new(),
    _on_revive = on_revive,
    _on_purchase = on_purchase,
    _initialized = false,
    _frame = Layout.new_frame(),
    _modal_rect = Layout.new_rect(),
    _mode_rows = {},
    _shop_rows = {},
  }, RevivePanel)
end

---@return ClientRevivePanel
function RevivePanel:Init()
  if self._initialized then
    return self
  end
  local factory = self._factory
  local root = require_node(factory:create_container("revive_root", {
    z_order = Tokens.Z.MODAL_MASK,
  }), "revive_root")
  root:set_visible(false)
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
  modal_mask:set_visible(false)
  self._modal_mask = modal_mask

  local modal_bg = require_node(factory:create_image("revive_modal_bg", {
    parent = root,
    image = Tokens.ASSET.MODAL_PANEL,
    color = Tokens.COLOR.TINT_WHITE,
    opacity = Tokens.OPACITY.SOLID,
    stretch = Tokens.STRETCH.MODAL_PANEL,
    z_order = Tokens.Z.MODAL_PANEL,
  }), "revive_modal_bg")
  modal_bg:set_visible(false)
  self._modal_bg = modal_bg

  local countdown_caption = require_node(factory:create_label("revive_countdown_caption", {
    parent = modal_bg,
    text = ReviveConfig.COUNTDOWN_CAPTION,
    color = Tokens.COLOR.TEXT_DARK,
    bold = true,
    font_size = Tokens.FONT_SIZE.SUBTITLE,
    align_h = "left",
    align_v = "center",
    z_order = Tokens.Z.MODAL_LABEL,
  }), "revive_countdown_caption")
  countdown_caption:set_visible(false)
  self._countdown_caption = countdown_caption
  local countdown_value = require_node(factory:create_label("revive_countdown_value", {
    parent = modal_bg,
    text = EMPTY_TEXT,
    color = Tokens.COLOR.TEXT_GOLD,
    bold = true,
    font_size = Tokens.FONT_SIZE.SUBTITLE,
    align_h = "left",
    align_v = "center",
    z_order = Tokens.Z.MODAL_LABEL,
  }), "revive_countdown_value")
  countdown_value:set_visible(false)
  self._countdown_value = countdown_value
  local gold_caption = require_node(factory:create_label("revive_gold_beans_caption", {
    parent = modal_bg,
    text = ReviveConfig.GOLD_BEAN_LABEL,
    color = Tokens.COLOR.TEXT_SUB,
    font_size = Tokens.FONT_SIZE.CAPTION,
    align_h = "left",
    align_v = "center",
    z_order = Tokens.Z.MODAL_LABEL,
  }), "revive_gold_beans_caption")
  gold_caption:set_visible(false)
  self._gold_caption = gold_caption
  local gold_value = require_node(factory:create_label("revive_gold_beans_value", {
    parent = modal_bg,
    text = EMPTY_TEXT,
    color = Tokens.COLOR.TEXT_GOLD,
    bold = true,
    font_size = Tokens.FONT_SIZE.BODY,
    align_h = "left",
    align_v = "center",
    z_order = Tokens.Z.MODAL_LABEL,
  }), "revive_gold_beans_value")
  gold_value:set_visible(false)
  self._gold_value = gold_value
  local coin_caption = require_node(factory:create_label("revive_paradise_coins_caption", {
    parent = modal_bg,
    text = ReviveConfig.PARADISE_COIN_LABEL,
    color = Tokens.COLOR.TEXT_SUB,
    font_size = Tokens.FONT_SIZE.CAPTION,
    align_h = "left",
    align_v = "center",
    z_order = Tokens.Z.MODAL_LABEL,
  }), "revive_paradise_coins_caption")
  coin_caption:set_visible(false)
  self._coin_caption = coin_caption
  local coin_value = require_node(factory:create_label("revive_paradise_coins_value", {
    parent = modal_bg,
    text = EMPTY_TEXT,
    color = Tokens.COLOR.TEXT_DARK,
    bold = true,
    font_size = Tokens.FONT_SIZE.BODY,
    align_h = "left",
    align_v = "center",
    z_order = Tokens.Z.MODAL_LABEL,
  }), "revive_paradise_coins_value")
  coin_value:set_visible(false)
  self._coin_value = coin_value

  local penalty_card = require_node(factory:create_image("revive_penalty_card", {
    parent = modal_bg,
    image = Tokens.ASSET.ROUND_RECT,
    color = Tokens.COLOR.CARD_CREAM,
    opacity = Tokens.OPACITY.SOLID,
    stretch = Tokens.STRETCH.SUB_CARD,
    z_order = Tokens.Z.MODAL_CARD,
  }), "revive_penalty_card")
  penalty_card:set_visible(false)
  self._penalty_card = penalty_card
  local penalty_text = require_node(factory:create_label("revive_penalty_text", {
    parent = penalty_card,
    text = ReviveConfig.PENALTY_TEXT,
    color = Tokens.COLOR.TEXT_DARK,
    font_size = Tokens.FONT_SIZE.CAPTION,
    align_h = "left",
    align_v = "center",
    z_order = Tokens.Z.MODAL_LABEL,
  }), "revive_penalty_text")
  penalty_text:set_visible(false)
  self._penalty_text = penalty_text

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
    card:set_visible(false)
    local label = require_node(factory:create_label(prefix .. "_label", {
      parent = card,
      text = row.label,
      color = Tokens.COLOR.TEXT_DARK,
      bold = true,
      font_size = Tokens.FONT_SIZE.SUBTITLE,
      align_h = "center",
      align_v = "center",
      z_order = Tokens.Z.MODAL_LABEL,
    }), prefix .. "_label")
    label:set_visible(false)
    local price = require_node(factory:create_label(prefix .. "_price", {
      parent = card,
      text = row.price_text,
      color = Tokens.COLOR.TEXT_GOLD,
      font_size = Tokens.FONT_SIZE.CAPTION,
      align_h = "center",
      align_v = "center",
      z_order = Tokens.Z.MODAL_LABEL,
    }), prefix .. "_price")
    price:set_visible(false)
    local status = require_node(factory:create_label(prefix .. "_status", {
      parent = card,
      text = EMPTY_TEXT,
      color = Tokens.COLOR.TEXT_SUB,
      font_size = Tokens.FONT_SIZE.CAPTION,
      align_h = "center",
      align_v = "center",
      z_order = Tokens.Z.MODAL_LABEL,
    }), prefix .. "_status")
    status:set_visible(false)
    local button = require_node(factory:create_button(prefix .. "_button", {
      parent = card,
      image = Tokens.ASSET.ROUND_RECT,
      color = Tokens.COLOR.BTN_GOLD,
      disable_color = Tokens.COLOR.BTN_DISABLED,
      text_color = Tokens.COLOR.BTN_GOLD_TEXT,
      text = row.label,
      font_size = Tokens.FONT_SIZE.BUTTON,
      stretch = Tokens.STRETCH.BUTTON,
      z_order = Tokens.Z.MODAL_CONTENT,
      disabled = true,
    }), prefix .. "_button")
    button:set_visible(false)
    if button.set_disabled ~= nil then
      button:set_disabled(true)
    end
    if button.on_click ~= nil then
      local mode_id = row.id
      button:on_click(function()
        ---@type table?
        local entry = self._model:view().modes_by_id[mode_id]
        if entry ~= nil and entry.enabled and self._on_revive ~= nil then
          self._on_revive(mode_id)
        end
      end)
    end
    mode_rows[i] = {
      id = row.id,
      card = card,
      label = label,
      price = price,
      status = status,
      button = button,
    }
  end

  local shop_title = require_node(factory:create_label("revive_shop_title", {
    parent = modal_bg,
    text = ReviveConfig.SHOP_TITLE,
    color = Tokens.COLOR.TEXT_DARK,
    bold = true,
    font_size = Tokens.FONT_SIZE.SUBTITLE,
    align_h = "left",
    align_v = "center",
    z_order = Tokens.Z.MODAL_LABEL,
  }), "revive_shop_title")
  shop_title:set_visible(false)
  self._shop_title = shop_title

  local shop_card = require_node(factory:create_image("revive_shop_card", {
    parent = modal_bg,
    image = Tokens.ASSET.ROUND_RECT,
    color = Tokens.COLOR.CARD_CREAM,
    opacity = Tokens.OPACITY.SOLID,
    stretch = Tokens.STRETCH.SUB_CARD,
    z_order = Tokens.Z.MODAL_CARD,
  }), "revive_shop_card")
  shop_card:set_visible(false)
  self._shop_card = shop_card

  local shop_rows = self._shop_rows
  for i = 1, #SHOP_ROWS do
    local row = SHOP_ROWS[i]
    local prefix = "revive_shop_" .. row.id
    local name = require_node(factory:create_label(prefix .. "_name", {
      parent = shop_card,
      text = row.label,
      color = Tokens.COLOR.TEXT_DARK,
      bold = true,
      font_size = Tokens.FONT_SIZE.BODY,
      align_h = "left",
      align_v = "center",
      z_order = Tokens.Z.MODAL_LABEL,
    }), prefix .. "_name")
    name:set_visible(false)
    local price = require_node(factory:create_label(prefix .. "_price", {
      parent = shop_card,
      text = EMPTY_TEXT,
      color = Tokens.COLOR.TEXT_GOLD,
      font_size = Tokens.FONT_SIZE.BODY,
      align_h = "left",
      align_v = "center",
      z_order = Tokens.Z.MODAL_LABEL,
    }), prefix .. "_price")
    price:set_visible(false)
    local level = require_node(factory:create_label(prefix .. "_level", {
      parent = shop_card,
      text = EMPTY_TEXT,
      color = Tokens.COLOR.TEXT_DARK,
      font_size = Tokens.FONT_SIZE.BODY,
      align_h = "left",
      align_v = "center",
      z_order = Tokens.Z.MODAL_LABEL,
    }), prefix .. "_level")
    level:set_visible(false)
    local status = require_node(factory:create_label(prefix .. "_status", {
      parent = shop_card,
      text = EMPTY_TEXT,
      color = Tokens.COLOR.TEXT_SUB,
      font_size = Tokens.FONT_SIZE.BODY,
      align_h = "left",
      align_v = "center",
      z_order = Tokens.Z.MODAL_LABEL,
    }), prefix .. "_status")
    status:set_visible(false)
    local button = require_node(factory:create_button(prefix .. "_button", {
      parent = shop_card,
      image = Tokens.ASSET.ROUND_RECT,
      color = Tokens.COLOR.BTN_BLUE,
      disable_color = Tokens.COLOR.BTN_DISABLED,
      text_color = Tokens.COLOR.BTN_BLUE_TEXT,
      text = ReviveConfig.STATUS_BUY,
      font_size = Tokens.FONT_SIZE.BUTTON,
      stretch = Tokens.STRETCH.BUTTON,
      z_order = Tokens.Z.MODAL_CONTENT,
      disabled = true,
    }), prefix .. "_button")
    button:set_visible(false)
    if button.set_disabled ~= nil then
      button:set_disabled(true)
    end
    if button.on_click ~= nil then
      local product_id = row.id
      button:on_click(function()
        ---@type table?
        local entry = self._model:view().shop_by_id[product_id]
        if entry ~= nil and entry.enabled and self._on_purchase ~= nil then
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
    font_size = Tokens.FONT_SIZE.BODY,
    align_h = "center",
    align_v = "center",
    z_order = Tokens.Z.MODAL_LABEL,
  }), "revive_feedback_text")
  feedback_text:set_visible(false)
  self._feedback_text = feedback_text

  self._initialized = true
  return self
end

---@param source table?
---@return table
function RevivePanel:Update(source)
  if not self._initialized then
    error("RevivePanel 需先调用 Init", 2)
  end
  local view = self._model:update(source)
  apply_view(self, view)
  return view
end

---@param product string
---@param request_id string
---@return boolean
function RevivePanel:begin_purchase(product, request_id)
  if not self._initialized then
    error("RevivePanel 需先调用 Init", 2)
  end
  local ok = self._model:begin_purchase(product, request_id)
  if ok then
    apply_view(self, self._model:view())
  end
  return ok
end

---@param mode string
---@param request_id string
---@return boolean
function RevivePanel:begin_revive(mode, request_id)
  if not self._initialized then
    error("RevivePanel 需先调用 Init", 2)
  end
  local ok = self._model:begin_revive(mode, request_id)
  if ok then
    apply_view(self, self._model:view())
  end
  return ok
end

---@param receipt table?
---@return boolean
function RevivePanel:apply_purchase_result(receipt)
  if not self._initialized then
    error("RevivePanel 需先调用 Init", 2)
  end
  local ok = self._model:apply_purchase_result(receipt)
  if ok then
    apply_view(self, self._model:view())
  end
  return ok
end

---@param receipt table?
---@return boolean
function RevivePanel:apply_revive_result(receipt)
  if not self._initialized then
    error("RevivePanel 需先调用 Init", 2)
  end
  local ok = self._model:apply_revive_result(receipt)
  if ok then
    apply_view(self, self._model:view())
  end
  return ok
end

---@param message table?
---@return boolean
function RevivePanel:apply_receipt(message)
  if not self._initialized then
    error("RevivePanel 需先调用 Init", 2)
  end
  local ok = self._model:apply_receipt(message)
  if ok then
    apply_view(self, self._model:view())
  end
  return ok
end

---@param sw number
---@param sh number
---@return boolean
function RevivePanel:Relayout(sw, sh)
  if not self._initialized then
    error("RevivePanel 需先调用 Init", 2)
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
  local modal = Layout.modal_frame(frame, PANEL_WIDTH, PANEL_HEIGHT, self._modal_rect)
  local panel_x = modal.x
  local panel_y = modal.y
  local panel_w = modal.w
  local panel_h = modal.h

  self._root:set_position(0, 0)
  self._root:set_size(sw, sh)
  self._modal_mask:set_position(0, 0)
  self._modal_mask:set_size(sw, sh)
  self._modal_bg:set_position(panel_x, panel_y)
  self._modal_bg:set_size(panel_w, panel_h)

  local title_font = scaled_font(Tokens.FONT_SIZE.SUBTITLE, scale, MIN_FONT_SIZE)
  local body_font = scaled_font(Tokens.FONT_SIZE.BODY, scale, MIN_FONT_SIZE)
  local button_font = scaled_font(Tokens.FONT_SIZE.BUTTON, scale, MIN_FONT_SIZE)
  local caption_font = scaled_font(Tokens.FONT_SIZE.CAPTION, scale, MIN_FONT_SIZE)

  local padding = math.max(12, round4(PANEL_PAD * scale))
  local inner_w = panel_w - padding * 2
  if inner_w < 1 then
    inner_w = 1
  end
  local gap_sm = math.max(8, round4(GAP_SM * scale))
  local gap_md = math.max(8, round4(GAP_MD * scale))
  local gap_lg = math.max(8, round4(GAP_LG * scale))
  local card_pad = math.max(8, round4(CARD_PAD * scale))
  local card_gap = math.max(4, round4(CARD_GAP * scale))
  local inline_gap = math.max(4, round4(INLINE_GAP * scale))
  local wallet_gap = math.max(8, round4(WALLET_GAP * scale))
  local header_h = math.max(round4(HEADER_HEIGHT * scale), title_font + 8)
  local penalty_h = math.max(round4(PENALTY_HEIGHT * scale), caption_font + 20)
  local mode_title_h = math.max(round4(MODE_TITLE_HEIGHT * scale), title_font + 4)
  local mode_price_h = math.max(round4(MODE_PRICE_HEIGHT * scale), caption_font + 4)
  local mode_status_h = mode_price_h
  local button_h = math.max(round4(BUTTON_HEIGHT * scale), button_font + 12)
  local mode_card_h = math.max(
    round4(MODE_CARD_HEIGHT * scale),
    card_pad * 2 + mode_title_h + mode_price_h + mode_status_h + button_h + card_gap * 4
  )
  local shop_title_h = math.max(round4(SHOP_TITLE_HEIGHT * scale), title_font + 4)
  local shop_row_h = math.max(round4(SHOP_ROW_HEIGHT * scale), body_font + 12)
  local row_gap = card_gap
  local shop_card_h = card_pad * 2
    + #SHOP_ROWS * shop_row_h
    + (#SHOP_ROWS - 1) * row_gap
  local feedback_h = math.max(round4(FEEDBACK_HEIGHT * scale), body_font + 8)
  local content_h = padding * 2
    + header_h
    + gap_sm
    + penalty_h
    + gap_md
    + mode_card_h
    + gap_lg
    + shop_title_h
    + gap_sm
    + shop_card_h
    + gap_sm
    + feedback_h
  local extra = panel_h - content_h
  local content_top = padding
  if extra > 0 then
    content_top = content_top + math.floor(extra * 0.5)
  end

  local header_y = content_top
  local penalty_y = header_y + header_h + gap_sm
  local mode_y = penalty_y + penalty_h + gap_md
  local shop_title_y = mode_y + mode_card_h + gap_lg
  local shop_card_y = shop_title_y + shop_title_h + gap_sm
  local feedback_y = shop_card_y + shop_card_h + gap_sm

  local content_right = panel_w - padding
  local countdown_caption_w = round4(COUNTDOWN_CAPTION_WIDTH * scale)
  local countdown_value_w = round4(COUNTDOWN_VALUE_WIDTH * scale)
  local gold_caption_w = round4(GOLD_CAPTION_WIDTH * scale)
  local gold_value_w = round4(GOLD_VALUE_WIDTH * scale)
  local coin_caption_w = round4(COIN_CAPTION_WIDTH * scale)
  local coin_value_w = round4(COIN_VALUE_WIDTH * scale)
  local coin_value_x = content_right - coin_value_w
  local coin_caption_x = coin_value_x - inline_gap - coin_caption_w
  local gold_value_x = coin_caption_x - wallet_gap - gold_value_w
  local gold_caption_x = gold_value_x - inline_gap - gold_caption_w
  local countdown_caption_x = padding
  local countdown_value_x = countdown_caption_x + countdown_caption_w + inline_gap

  local countdown_caption = self._countdown_caption
  countdown_caption:set_position(countdown_caption_x, header_y)
  countdown_caption:set_size(countdown_caption_w, header_h)
  countdown_caption:set_font_size(title_font)
  local countdown_value = self._countdown_value
  countdown_value:set_position(countdown_value_x, header_y)
  countdown_value:set_size(countdown_value_w, header_h)
  countdown_value:set_font_size(title_font)
  local gold_caption = self._gold_caption
  gold_caption:set_position(gold_caption_x, header_y)
  gold_caption:set_size(gold_caption_w, header_h)
  gold_caption:set_font_size(caption_font)
  local gold_value = self._gold_value
  gold_value:set_position(gold_value_x, header_y)
  gold_value:set_size(gold_value_w, header_h)
  gold_value:set_font_size(body_font)
  local coin_caption = self._coin_caption
  coin_caption:set_position(coin_caption_x, header_y)
  coin_caption:set_size(coin_caption_w, header_h)
  coin_caption:set_font_size(caption_font)
  local coin_value = self._coin_value
  coin_value:set_position(coin_value_x, header_y)
  coin_value:set_size(coin_value_w, header_h)
  coin_value:set_font_size(body_font)

  local penalty_card = self._penalty_card
  penalty_card:set_position(padding, penalty_y)
  penalty_card:set_size(inner_w, penalty_h)
  local penalty_text = self._penalty_text
  penalty_text:set_position(card_pad, 0)
  penalty_text:set_size(inner_w - card_pad * 2, penalty_h)
  penalty_text:set_font_size(caption_font)

  local mode_gap = gap_md
  local mode_card_w = math.floor((inner_w - mode_gap * 2) / 3)
  if mode_card_w < 1 then
    mode_card_w = 1
  end
  local mode_inner_w = mode_card_w - card_pad * 2
  if mode_inner_w < 1 then
    mode_inner_w = 1
  end
  local mode_card_x = padding
  local mode_rows = self._mode_rows
  for i = 1, #mode_rows do
    local row = mode_rows[i]
    local card = row.card
    card:set_position(mode_card_x, mode_y)
    card:set_size(mode_card_w, mode_card_h)
    local label = row.label
    label:set_position(card_pad, card_pad)
    label:set_size(mode_inner_w, mode_title_h)
    label:set_font_size(title_font)
    local price = row.price
    local price_y = card_pad + mode_title_h + card_gap
    price:set_position(card_pad, price_y)
    price:set_size(mode_inner_w, mode_price_h)
    price:set_font_size(caption_font)
    local status = row.status
    local status_y = price_y + mode_price_h + card_gap
    status:set_position(card_pad, status_y)
    status:set_size(mode_inner_w, mode_status_h)
    status:set_font_size(caption_font)
    local button = row.button
    local button_y = status_y + mode_status_h + card_gap * 2
    button:set_position(card_pad, button_y)
    button:set_size(mode_inner_w, button_h)
    button:set_font_size(button_font)
    mode_card_x = mode_card_x + mode_card_w + mode_gap
  end

  local shop_title = self._shop_title
  shop_title:set_position(padding, shop_title_y)
  shop_title:set_size(inner_w, shop_title_h)
  shop_title:set_font_size(title_font)

  local shop_card = self._shop_card
  shop_card:set_position(padding, shop_card_y)
  shop_card:set_size(inner_w, shop_card_h)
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
  local name_w = math.floor(columns_rem * 0.30)
  local price_w = math.floor(columns_rem * 0.24)
  local level_w = math.floor(columns_rem * 0.20)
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
    name:set_position(name_x, row_y)
    name:set_size(name_w, shop_row_h)
    name:set_font_size(body_font)
    local price = row.price
    price:set_position(price_x, row_y)
    price:set_size(price_w, shop_row_h)
    price:set_font_size(body_font)
    local level = row.level
    level:set_position(level_x, row_y)
    level:set_size(level_w, shop_row_h)
    level:set_font_size(body_font)
    local status = row.status
    status:set_position(status_x, row_y)
    status:set_size(status_w, shop_row_h)
    status:set_font_size(body_font)
    local button = row.button
    button:set_position(shop_button_x, row_y)
    button:set_size(shop_button_w, shop_row_h)
    button:set_font_size(button_font)
    row_y = row_y + shop_row_h + row_gap
  end

  local feedback_text = self._feedback_text
  feedback_text:set_position(padding, feedback_y)
  feedback_text:set_size(inner_w, feedback_h)
  feedback_text:set_font_size(body_font)
  return true
end

---@return table
function RevivePanel:view()
  return self._model:view()
end

return RevivePanel
