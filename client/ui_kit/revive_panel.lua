-- 复活等待与 ReviveShop 面板：Init 经注入工厂建节点缓存句柄，Update/Relayout 仅原地更新。
local ReviveConfig = require("client.ui_kit.revive_config")
local ReviveModel = require("client.ui_kit.revive_model")

local MODE_ROWS = ReviveConfig.MODE_ROWS
local SHOP_ROWS = ReviveConfig.SHOP_ROWS
local EMPTY_TEXT = ReviveConfig.STATUS_EMPTY

local REFERENCE_WIDTH = 1920
local REFERENCE_HEIGHT = 1080
local PANEL_LEFT = 560
local PANEL_TOP = 120
local PANEL_WIDTH = 800
local HEADER_HEIGHT = 36
local HEADER_GAP = 12
local PENALTY_HEIGHT = 64
local SECTION_GAP = 16
local ROW_HEIGHT = 44
local ROW_GAP = 10
local COUNTDOWN_CAPTION_WIDTH = 180
local COUNTDOWN_VALUE_OFFSET = 192
local COUNTDOWN_VALUE_WIDTH = 140
local GOLD_CAPTION_OFFSET = 360
local GOLD_CAPTION_WIDTH = 72
local GOLD_VALUE_OFFSET = 440
local GOLD_VALUE_WIDTH = 110
local COIN_CAPTION_OFFSET = 560
local COIN_CAPTION_WIDTH = 84
local COIN_VALUE_OFFSET = 652
local COIN_VALUE_WIDTH = 148
local MODE_LABEL_WIDTH = 180
local MODE_PRICE_OFFSET = 192
local MODE_PRICE_WIDTH = 160
local MODE_STATUS_OFFSET = 364
local MODE_STATUS_WIDTH = 160
local MODE_BUTTON_OFFSET = 540
local MODE_BUTTON_WIDTH = 260
local SHOP_NAME_WIDTH = 180
local SHOP_PRICE_OFFSET = 192
local SHOP_PRICE_WIDTH = 140
local SHOP_LEVEL_OFFSET = 344
local SHOP_LEVEL_WIDTH = 100
local SHOP_STATUS_OFFSET = 456
local SHOP_STATUS_WIDTH = 120
local SHOP_BUTTON_OFFSET = 588
local SHOP_BUTTON_WIDTH = 212
local TITLE_FONT_SIZE = 24
local BODY_FONT_SIZE = 20
local PENALTY_FONT_SIZE = 18
local MIN_FONT_SIZE = 10

---@class ClientReviveNodeAdapter
---@field set_text fun(self: ClientReviveNodeAdapter, text: string)
---@field set_visible fun(self: ClientReviveNodeAdapter, visible: boolean)
---@field set_position fun(self: ClientReviveNodeAdapter, x: number, y: number)
---@field set_size fun(self: ClientReviveNodeAdapter, width: number, height: number)
---@field set_font_size fun(self: ClientReviveNodeAdapter, size: integer)
---@field set_disabled (fun(self: ClientReviveNodeAdapter, disabled: boolean))?
---@field on_click (fun(self: ClientReviveNodeAdapter, callback: fun()))?

---@class ClientReviveUiFactory
---@field create_label fun(self: ClientReviveUiFactory, name: string): ClientReviveNodeAdapter?
---@field create_button fun(self: ClientReviveUiFactory, name: string): ClientReviveNodeAdapter?
---@field set_layout_size (fun(self: ClientReviveUiFactory, screen_width: number, screen_height: number))?

---@class ClientReviveModeRow
---@field id string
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
---@field _countdown_caption ClientReviveNodeAdapter
---@field _countdown_value ClientReviveNodeAdapter
---@field _gold_caption ClientReviveNodeAdapter
---@field _gold_value ClientReviveNodeAdapter
---@field _coin_caption ClientReviveNodeAdapter
---@field _coin_value ClientReviveNodeAdapter
---@field _penalty_text ClientReviveNodeAdapter
---@field _shop_title ClientReviveNodeAdapter
---@field _feedback_text ClientReviveNodeAdapter
---@field _mode_rows ClientReviveModeRow[]
---@field _shop_rows ClientReviveShopRow[]
local RevivePanel = {}
RevivePanel.__index = RevivePanel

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

---@param node ClientReviveNodeAdapter?
---@param name string
---@return ClientReviveNodeAdapter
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

---@param panel ClientRevivePanel
---@param view table
local function apply_view(panel, view)
  local visible = view.visible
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
  panel._feedback_text:set_text(view.feedback_text)
  panel._feedback_text:set_visible(visible)

  local mode_rows = panel._mode_rows
  local mode_views = view.modes
  for i = 1, #mode_rows do
    local row = mode_rows[i]
    local entry = mode_views[i]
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
    row.status:set_text(entry.status_text)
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
    or type(factory.create_label) ~= "function"
    or type(factory.create_button) ~= "function"
  then
    error("RevivePanel.new 需要注入提供 create_label/create_button 的 UI 工厂", 2)
  end
  local on_revive = nil
  local on_purchase = nil
  local model = nil
  if type(options) == "table" then
    on_revive = options.on_revive
    on_purchase = options.on_purchase
    model = options.model
  end
  return setmetatable({
    _factory = factory,
    _model = model or ReviveModel.new(),
    _on_revive = on_revive,
    _on_purchase = on_purchase,
    _initialized = false,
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

  local countdown_caption = require_node(factory:create_label("revive_countdown_caption"), "revive_countdown_caption")
  countdown_caption:set_text(ReviveConfig.COUNTDOWN_CAPTION)
  countdown_caption:set_visible(false)
  local countdown_value = require_node(factory:create_label("revive_countdown_value"), "revive_countdown_value")
  countdown_value:set_text(EMPTY_TEXT)
  countdown_value:set_visible(false)

  local gold_caption = require_node(factory:create_label("revive_gold_beans_caption"), "revive_gold_beans_caption")
  gold_caption:set_text(ReviveConfig.GOLD_BEAN_LABEL)
  gold_caption:set_visible(false)
  local gold_value = require_node(factory:create_label("revive_gold_beans_value"), "revive_gold_beans_value")
  gold_value:set_text(EMPTY_TEXT)
  gold_value:set_visible(false)

  local coin_caption = require_node(factory:create_label("revive_paradise_coins_caption"), "revive_paradise_coins_caption")
  coin_caption:set_text(ReviveConfig.PARADISE_COIN_LABEL)
  coin_caption:set_visible(false)
  local coin_value = require_node(factory:create_label("revive_paradise_coins_value"), "revive_paradise_coins_value")
  coin_value:set_text(EMPTY_TEXT)
  coin_value:set_visible(false)

  local penalty_text = require_node(factory:create_label("revive_penalty_text"), "revive_penalty_text")
  penalty_text:set_text(ReviveConfig.PENALTY_TEXT)
  penalty_text:set_visible(false)

  local shop_title = require_node(factory:create_label("revive_shop_title"), "revive_shop_title")
  shop_title:set_text(ReviveConfig.SHOP_TITLE)
  shop_title:set_visible(false)

  local feedback_text = require_node(factory:create_label("revive_feedback_text"), "revive_feedback_text")
  feedback_text:set_text(EMPTY_TEXT)
  feedback_text:set_visible(false)

  self._countdown_caption = countdown_caption
  self._countdown_value = countdown_value
  self._gold_caption = gold_caption
  self._gold_value = gold_value
  self._coin_caption = coin_caption
  self._coin_value = coin_value
  self._penalty_text = penalty_text
  self._shop_title = shop_title
  self._feedback_text = feedback_text

  local mode_rows = self._mode_rows
  for i = 1, #MODE_ROWS do
    local row = MODE_ROWS[i]
    local prefix = "revive_mode_" .. row.id
    local label = require_node(factory:create_label(prefix .. "_label"), prefix .. "_label")
    local price = require_node(factory:create_label(prefix .. "_price"), prefix .. "_price")
    local status = require_node(factory:create_label(prefix .. "_status"), prefix .. "_status")
    local button = require_node(factory:create_button(prefix .. "_button"), prefix .. "_button")
    label:set_text(row.label)
    label:set_visible(false)
    price:set_text(row.price_text)
    price:set_visible(false)
    status:set_text(EMPTY_TEXT)
    status:set_visible(false)
    button:set_text(row.label)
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
      label = label,
      price = price,
      status = status,
      button = button,
    }
  end

  local shop_rows = self._shop_rows
  for i = 1, #SHOP_ROWS do
    local row = SHOP_ROWS[i]
    local prefix = "revive_shop_" .. row.id
    local name = require_node(factory:create_label(prefix .. "_name"), prefix .. "_name")
    local price = require_node(factory:create_label(prefix .. "_price"), prefix .. "_price")
    local level = require_node(factory:create_label(prefix .. "_level"), prefix .. "_level")
    local status = require_node(factory:create_label(prefix .. "_status"), prefix .. "_status")
    local button = require_node(factory:create_button(prefix .. "_button"), prefix .. "_button")
    name:set_text(row.label)
    name:set_visible(false)
    price:set_text(EMPTY_TEXT)
    price:set_visible(false)
    level:set_text(EMPTY_TEXT)
    level:set_visible(false)
    status:set_text(EMPTY_TEXT)
    status:set_visible(false)
    button:set_text(ReviveConfig.STATUS_BUY)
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
  local scale = math.min(sw / REFERENCE_WIDTH, sh / REFERENCE_HEIGHT)
  local left = round(PANEL_LEFT * scale)
  local top = round(PANEL_TOP * scale)
  local panel_width = round(PANEL_WIDTH * scale)
  local header_height = round(HEADER_HEIGHT * scale)
  local header_gap = round(HEADER_GAP * scale)
  local penalty_height = round(PENALTY_HEIGHT * scale)
  local section_gap = round(SECTION_GAP * scale)
  local row_height = round(ROW_HEIGHT * scale)
  local row_gap = round(ROW_GAP * scale)
  local title_font = scaled_font(TITLE_FONT_SIZE, scale)
  local body_font = scaled_font(BODY_FONT_SIZE, scale)
  local penalty_font = scaled_font(PENALTY_FONT_SIZE, scale)

  local countdown_caption = self._countdown_caption
  countdown_caption:set_position(left, top)
  countdown_caption:set_size(round(COUNTDOWN_CAPTION_WIDTH * scale), header_height)
  countdown_caption:set_font_size(title_font)
  local countdown_value = self._countdown_value
  countdown_value:set_position(left + round(COUNTDOWN_VALUE_OFFSET * scale), top)
  countdown_value:set_size(round(COUNTDOWN_VALUE_WIDTH * scale), header_height)
  countdown_value:set_font_size(title_font)

  local gold_caption = self._gold_caption
  gold_caption:set_position(left + round(GOLD_CAPTION_OFFSET * scale), top)
  gold_caption:set_size(round(GOLD_CAPTION_WIDTH * scale), header_height)
  gold_caption:set_font_size(body_font)
  local gold_value = self._gold_value
  gold_value:set_position(left + round(GOLD_VALUE_OFFSET * scale), top)
  gold_value:set_size(round(GOLD_VALUE_WIDTH * scale), header_height)
  gold_value:set_font_size(body_font)

  local coin_caption = self._coin_caption
  coin_caption:set_position(left + round(COIN_CAPTION_OFFSET * scale), top)
  coin_caption:set_size(round(COIN_CAPTION_WIDTH * scale), header_height)
  coin_caption:set_font_size(body_font)
  local coin_value = self._coin_value
  coin_value:set_position(left + round(COIN_VALUE_OFFSET * scale), top)
  coin_value:set_size(round(COIN_VALUE_WIDTH * scale), header_height)
  coin_value:set_font_size(body_font)

  local penalty_y = top + header_height + header_gap
  local penalty_text = self._penalty_text
  penalty_text:set_position(left, penalty_y)
  penalty_text:set_size(panel_width, penalty_height)
  penalty_text:set_font_size(penalty_font)

  local mode_rows = self._mode_rows
  local mode_y = penalty_y + penalty_height + section_gap
  local mode_label_width = round(MODE_LABEL_WIDTH * scale)
  local mode_price_x = left + round(MODE_PRICE_OFFSET * scale)
  local mode_price_width = round(MODE_PRICE_WIDTH * scale)
  local mode_status_x = left + round(MODE_STATUS_OFFSET * scale)
  local mode_status_width = round(MODE_STATUS_WIDTH * scale)
  local mode_button_x = left + round(MODE_BUTTON_OFFSET * scale)
  local mode_button_width = round(MODE_BUTTON_WIDTH * scale)
  for i = 1, #mode_rows do
    local row = mode_rows[i]
    row.label:set_position(left, mode_y)
    row.label:set_size(mode_label_width, row_height)
    row.label:set_font_size(body_font)
    row.price:set_position(mode_price_x, mode_y)
    row.price:set_size(mode_price_width, row_height)
    row.price:set_font_size(body_font)
    row.status:set_position(mode_status_x, mode_y)
    row.status:set_size(mode_status_width, row_height)
    row.status:set_font_size(body_font)
    row.button:set_position(mode_button_x, mode_y)
    row.button:set_size(mode_button_width, row_height)
    row.button:set_font_size(body_font)
    mode_y = mode_y + row_height + row_gap
  end

  local shop_title_y = mode_y + section_gap
  local shop_title = self._shop_title
  shop_title:set_position(left, shop_title_y)
  shop_title:set_size(panel_width, header_height)
  shop_title:set_font_size(title_font)

  local shop_rows = self._shop_rows
  local shop_y = shop_title_y + header_height + header_gap
  local shop_name_width = round(SHOP_NAME_WIDTH * scale)
  local shop_price_x = left + round(SHOP_PRICE_OFFSET * scale)
  local shop_price_width = round(SHOP_PRICE_WIDTH * scale)
  local shop_level_x = left + round(SHOP_LEVEL_OFFSET * scale)
  local shop_level_width = round(SHOP_LEVEL_WIDTH * scale)
  local shop_status_x = left + round(SHOP_STATUS_OFFSET * scale)
  local shop_status_width = round(SHOP_STATUS_WIDTH * scale)
  local shop_button_x = left + round(SHOP_BUTTON_OFFSET * scale)
  local shop_button_width = round(SHOP_BUTTON_WIDTH * scale)
  for i = 1, #shop_rows do
    local row = shop_rows[i]
    row.name:set_position(left, shop_y)
    row.name:set_size(shop_name_width, row_height)
    row.name:set_font_size(body_font)
    row.price:set_position(shop_price_x, shop_y)
    row.price:set_size(shop_price_width, row_height)
    row.price:set_font_size(body_font)
    row.level:set_position(shop_level_x, shop_y)
    row.level:set_size(shop_level_width, row_height)
    row.level:set_font_size(body_font)
    row.status:set_position(shop_status_x, shop_y)
    row.status:set_size(shop_status_width, row_height)
    row.status:set_font_size(body_font)
    row.button:set_position(shop_button_x, shop_y)
    row.button:set_size(shop_button_width, row_height)
    row.button:set_font_size(body_font)
    shop_y = shop_y + row_height + row_gap
  end

  local feedback_text = self._feedback_text
  feedback_text:set_position(left, shop_y + section_gap)
  feedback_text:set_size(panel_width, header_height)
  feedback_text:set_font_size(body_font)
  return true
end

---@return table
function RevivePanel:view()
  return self._model:view()
end

return RevivePanel
