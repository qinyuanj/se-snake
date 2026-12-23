-- 复活等待与 ReviveShop 视图模型：仅消费服务端快照与匹配 request_id 的回执，不本地裁决购买或复活。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local ReadOnly = require("client.arena_panels.read_only")
local ReviveConfig = require("client.arena_panels.revive_config")

local Config = Kernel.Config
local TICK_RATE = Config.TICK_RATE
local MAX_WAIT_TENTHS = math.tointeger(Config.REVIVE.WAIT_MAX_S * 10) or 600
local NUMBER_PRECOMPUTE_MAX = 200
local MODE_ROWS = ReviveConfig.MODE_ROWS
local SHOP_ROWS = ReviveConfig.SHOP_ROWS
local FREE_MODE = Protocol.REVIVE_MODES.FREE
local GOLD_BEANS = Protocol.CURRENCIES.GOLD_BEANS
local PARADISE_COINS = Protocol.CURRENCIES.PARADISE_COINS
local PURCHASE_RESULT_TYPE = Protocol.MESSAGE_TYPES.PURCHASE_RESULT
local REVIVE_RESULT_TYPE = Protocol.MESSAGE_TYPES.REVIVE_RESULT

local COUNTDOWN_TEXT = {}
for tenth = 0, MAX_WAIT_TENTHS do
  COUNTDOWN_TEXT[tenth] = tostring(math.floor(tenth / 10)) .. "." .. tostring(tenth % 10) .. "s"
end

local NUMBER_TEXT = {}
local NUMBER_CACHE = {}
for value = 0, NUMBER_PRECOMPUTE_MAX do
  NUMBER_TEXT[value] = tostring(value)
end

local PRICE_TEXT_CACHE = {}
local LEVEL_TEXT_CACHE = {}
for i = 1, #SHOP_ROWS do
  local row = SHOP_ROWS[i]
  local price = row.default_price
  PRICE_TEXT_CACHE[price] = tostring(price) .. ReviveConfig.GOLD_BEAN_UNIT
  local max_level = row.default_max_level
  local levels = {}
  for level = 0, max_level do
    levels[level] = tostring(level) .. "/" .. tostring(max_level)
  end
  LEVEL_TEXT_CACHE[max_level] = levels
end

local function number_text(value)
  local text = NUMBER_TEXT[value]
  if text ~= nil then
    return text
  end
  text = NUMBER_CACHE[value]
  if text == nil then
    text = tostring(value)
    NUMBER_CACHE[value] = text
  end
  return text
end

local function countdown_text(remaining_ticks)
  local ticks = remaining_ticks or 0
  if ticks < 0 then
    ticks = 0
  end
  local tenths = math.ceil(ticks * 10 / TICK_RATE)
  if tenths < 0 then
    tenths = 0
  elseif tenths > MAX_WAIT_TENTHS then
    tenths = MAX_WAIT_TENTHS
  end
  return COUNTDOWN_TEXT[tenths]
end

local function price_text_of(price_gold_beans)
  local text = PRICE_TEXT_CACHE[price_gold_beans]
  if text == nil then
    text = tostring(price_gold_beans) .. ReviveConfig.GOLD_BEAN_UNIT
    PRICE_TEXT_CACHE[price_gold_beans] = text
  end
  return text
end

local function level_text_of(level, max_level)
  local by_max = LEVEL_TEXT_CACHE[max_level]
  if by_max == nil then
    by_max = {}
    LEVEL_TEXT_CACHE[max_level] = by_max
  end
  local text = by_max[level]
  if text == nil then
    text = tostring(level) .. "/" .. tostring(max_level)
    by_max[level] = text
  end
  return text
end

local function valid_request_id(request_id)
  return type(request_id) == "string" and #request_id > 0
end

local function snapshot_tick_of(source)
  if type(source) ~= "table" then
    return nil
  end
  if type(source.latest_tick) == "number" then
    return source.latest_tick
  end
  if type(source.tick) == "number" then
    return source.tick
  end
  return nil
end

local function protected_by_receipt(confirmed_tick, source_tick)
  if confirmed_tick == nil then
    return false
  end
  if source_tick == nil then
    return true
  end
  return source_tick <= confirmed_tick
end

local function contains_mode(modes, target_mode)
  if type(modes) ~= "table" then
    return false
  end
  for i = 1, #modes do
    if modes[i] == target_mode then
      return true
    end
  end
  return false
end

---@class ClientReviveModel
---@field _backing table
---@field _mode_backings table<string, table>
---@field _mode_list table[]
---@field _mode_server_allowed table
---@field _shop_backings table<string, table>
---@field _shop_list table[]
---@field _pending_purchases table<string, string?>
---@field _pending_revive_mode string?
---@field _pending_revive_request_id string?
---@field _last_snapshot_tick number?
---@field _revive_confirmed_tick number?
---@field _remaining_confirmed_tick number?
---@field _balance_confirmed_tick table
---@field _shop_confirmed_tick table
---@field _view table
local ReviveModel = {}
ReviveModel.__index = ReviveModel

local function refresh_mode_entries(model)
  local backing = model._backing
  local visible = backing.visible
  local remaining_ticks = backing.remaining_ticks
  local pending_mode = model._pending_revive_mode
  local any_pending = pending_mode ~= nil
  local server_allowed = model._mode_server_allowed
  for i = 1, #MODE_ROWS do
    local row = MODE_ROWS[i]
    local id = row.id
    local entry = model._mode_backings[id]
    local allowed = visible and server_allowed[id] == true
    local available = allowed
    if id == FREE_MODE then
      available = allowed and remaining_ticks == 0
    end
    local pending = pending_mode == id
    local enabled = available and not any_pending
    entry.available = available
    entry.pending = pending
    entry.enabled = enabled
    if pending then
      entry.status_text = ReviveConfig.STATUS_PENDING
    elseif available then
      entry.status_text = ReviveConfig.STATUS_READY
    elseif id == FREE_MODE and allowed and remaining_ticks > 0 then
      entry.status_text = ReviveConfig.STATUS_WAITING
    else
      entry.status_text = ReviveConfig.STATUS_UNAVAILABLE
    end
  end
end

local function refresh_shop_entry(model, id)
  local entry = model._shop_backings[id]
  local visible = model._backing.visible
  local pending = model._pending_purchases[id] ~= nil
  local at_max_level = entry.at_max_level
  entry.pending = pending
  entry.grayed = at_max_level
  entry.enabled = visible and not at_max_level and not pending
  if at_max_level then
    entry.status_text = ReviveConfig.STATUS_MAX_LEVEL
  elseif pending then
    entry.status_text = ReviveConfig.STATUS_PENDING
  elseif visible then
    entry.status_text = ReviveConfig.STATUS_BUY
  else
    entry.status_text = ReviveConfig.STATUS_UNAVAILABLE
  end
end

local function refresh_all_shop_entries(model)
  for i = 1, #SHOP_ROWS do
    refresh_shop_entry(model, SHOP_ROWS[i].id)
  end
end

local function clear_pending_purchases(model)
  for i = 1, #SHOP_ROWS do
    model._pending_purchases[SHOP_ROWS[i].id] = nil
  end
end

local function set_countdown(backing, remaining_ticks)
  local ticks = remaining_ticks or 0
  if ticks < 0 then
    ticks = 0
  end
  backing.remaining_ticks = ticks
  backing.countdown_text = countdown_text(ticks)
end

local function set_balances(backing, gold_beans, paradise_coins)
  backing.gold_beans = gold_beans
  backing.gold_beans_text = number_text(gold_beans)
  backing.paradise_coins = paradise_coins
  backing.paradise_coins_text = number_text(paradise_coins)
end

---@return ClientReviveModel
function ReviveModel.new()
  local mode_backings = {}
  local mode_views = {}
  local mode_list = {}
  local mode_server_allowed = {}
  for i = 1, #MODE_ROWS do
    local row = MODE_ROWS[i]
    local entry = {
      id = row.id,
      label = row.label,
      price_text = row.price_text,
      available = false,
      pending = false,
      enabled = false,
      status_text = ReviveConfig.STATUS_UNAVAILABLE,
    }
    local view = ReadOnly.wrap(entry)
    mode_backings[row.id] = entry
    mode_views[row.id] = view
    mode_list[i] = view
    mode_server_allowed[row.id] = false
  end

  local shop_backings = {}
  local shop_views = {}
  local shop_list = {}
  for i = 1, #SHOP_ROWS do
    local row = SHOP_ROWS[i]
    local entry = {
      id = row.id,
      label = row.label,
      effect_text = row.effect_text,
      level = 0,
      max_level = row.default_max_level,
      level_text = level_text_of(0, row.default_max_level),
      price_gold_beans = row.default_price,
      price_text = price_text_of(row.default_price),
      at_max_level = false,
      pending = false,
      enabled = false,
      grayed = false,
      status_text = ReviveConfig.STATUS_UNAVAILABLE,
    }
    local view = ReadOnly.wrap(entry)
    shop_backings[row.id] = entry
    shop_views[row.id] = view
    shop_list[i] = view
  end

  local backing = {
    visible = false,
    remaining_ticks = 0,
    total_ticks = 0,
    countdown_text = COUNTDOWN_TEXT[0],
    penalty_text = ReviveConfig.PENALTY_TEXT,
    gold_beans = 0,
    gold_beans_text = NUMBER_TEXT[0],
    paradise_coins = 0,
    paradise_coins_text = NUMBER_TEXT[0],
    feedback_text = ReviveConfig.STATUS_EMPTY,
    modes = ReadOnly.wrap(mode_list),
    modes_by_id = ReadOnly.wrap(mode_views),
    shop = ReadOnly.wrap(shop_list),
    shop_by_id = ReadOnly.wrap(shop_views),
  }
  return setmetatable({
    _backing = backing,
    _mode_backings = mode_backings,
    _mode_list = mode_list,
    _mode_server_allowed = mode_server_allowed,
    _shop_backings = shop_backings,
    _shop_list = shop_list,
    _pending_purchases = {},
    _pending_revive_mode = nil,
    _pending_revive_request_id = nil,
    _last_snapshot_tick = nil,
    _revive_confirmed_tick = nil,
    _remaining_confirmed_tick = nil,
    _balance_confirmed_tick = {},
    _shop_confirmed_tick = {},
    _view = ReadOnly.wrap(backing),
  }, ReviveModel)
end

---@param source table?
---@return table
function ReviveModel:update(source)
  local backing = self._backing
  local was_visible = backing.visible
  local source_tick = snapshot_tick_of(source)
  if source_tick ~= nil then
    self._last_snapshot_tick = source_tick
  end
  local local_player = type(source) == "table" and source.local_player or nil
  if type(local_player) ~= "table" then
    if not protected_by_receipt(self._revive_confirmed_tick, source_tick) then
      self._revive_confirmed_tick = nil
      backing.visible = false
      backing.total_ticks = 0
      set_countdown(backing, 0)
      for i = 1, #MODE_ROWS do
        self._mode_server_allowed[MODE_ROWS[i].id] = false
      end
      refresh_mode_entries(self)
      refresh_all_shop_entries(self)
    end
    return self._view
  end

  local gold_beans = backing.gold_beans
  if not protected_by_receipt(self._balance_confirmed_tick[GOLD_BEANS], source_tick) then
    self._balance_confirmed_tick[GOLD_BEANS] = nil
    gold_beans = local_player.gold_beans or 0
  end
  local paradise_coins = backing.paradise_coins
  if not protected_by_receipt(self._balance_confirmed_tick[PARADISE_COINS], source_tick) then
    self._balance_confirmed_tick[PARADISE_COINS] = nil
    paradise_coins = local_player.paradise_coins or 0
  end
  set_balances(backing, gold_beans, paradise_coins)

  if not protected_by_receipt(self._revive_confirmed_tick, source_tick) then
    self._revive_confirmed_tick = nil
    local revive = local_player.revive
    if type(revive) == "table" then
      backing.visible = true
      backing.total_ticks = revive.total_ticks or 0
      if not protected_by_receipt(self._remaining_confirmed_tick, source_tick) then
        self._remaining_confirmed_tick = nil
        set_countdown(backing, revive.remaining_ticks or 0)
      end
      local modes = revive.available_modes
      for i = 1, #MODE_ROWS do
        local id = MODE_ROWS[i].id
        self._mode_server_allowed[id] = contains_mode(modes, id)
      end
    else
      backing.visible = false
      backing.total_ticks = 0
      self._remaining_confirmed_tick = nil
      set_countdown(backing, 0)
      for i = 1, #MODE_ROWS do
        self._mode_server_allowed[MODE_ROWS[i].id] = false
      end
    end
  end

  local shop = local_player.shop
  local upgrades = local_player.upgrades
  for i = 1, #SHOP_ROWS do
    local row = SHOP_ROWS[i]
    local id = row.id
    local entry = self._shop_backings[id]
    if not protected_by_receipt(self._shop_confirmed_tick[id], source_tick) then
      self._shop_confirmed_tick[id] = nil
      local item = type(shop) == "table" and shop[id] or nil
      if type(item) == "table" then
        local level = item.level or 0
        local max_level = item.max_level or row.default_max_level
        local price = item.price_gold_beans or row.default_price
        entry.level = level
        entry.max_level = max_level
        entry.level_text = level_text_of(level, max_level)
        entry.price_gold_beans = price
        entry.price_text = price_text_of(price)
        entry.at_max_level = item.at_max_level == true or level >= max_level
      else
        local level = type(upgrades) == "table" and (upgrades[id] or 0) or 0
        local max_level = row.default_max_level
        local price = row.default_price
        entry.level = level
        entry.max_level = max_level
        entry.level_text = level_text_of(level, max_level)
        entry.price_gold_beans = price
        entry.price_text = price_text_of(price)
        entry.at_max_level = level >= max_level
      end
    end
    refresh_shop_entry(self, id)
  end

  refresh_mode_entries(self)
  if backing.visible and not was_visible then
    backing.feedback_text = ReviveConfig.STATUS_EMPTY
  end
  return self._view
end

---@param product string
---@param request_id string
---@return boolean
function ReviveModel:begin_purchase(product, request_id)
  if not self._backing.visible or not valid_request_id(request_id) then
    return false
  end
  local entry = self._shop_backings[product]
  if entry == nil or entry.at_max_level or self._pending_purchases[product] ~= nil then
    return false
  end
  self._pending_purchases[product] = request_id
  refresh_shop_entry(self, product)
  return true
end

---@param mode string
---@param request_id string
---@return boolean
function ReviveModel:begin_revive(mode, request_id)
  if not self._backing.visible or not valid_request_id(request_id) then
    return false
  end
  if self._pending_revive_mode ~= nil then
    return false
  end
  local entry = self._mode_backings[mode]
  if entry == nil or not entry.available then
    return false
  end
  self._pending_revive_mode = mode
  self._pending_revive_request_id = request_id
  refresh_mode_entries(self)
  return true
end

---@param receipt table?
---@return boolean
function ReviveModel:apply_purchase_result(receipt)
  if type(receipt) ~= "table" then
    return false
  end
  local product = receipt.product
  local request_id = receipt.request_id
  if product == nil or not valid_request_id(request_id) then
    return false
  end
  if self._pending_purchases[product] ~= request_id then
    return false
  end
  self._pending_purchases[product] = nil
  local backing = self._backing
  local confirmed_tick = self._last_snapshot_tick or -1
  if receipt.ok ~= true then
    backing.feedback_text = ReviveConfig.PURCHASE_FAIL_TEXT[receipt.reason] or ReviveConfig.STATUS_PURCHASE_FAILED
    refresh_shop_entry(self, product)
    return true
  end

  local entry = self._shop_backings[product]
  if entry ~= nil then
    local level = receipt.level ~= nil and receipt.level or entry.level
    local max_level = receipt.max_level ~= nil and receipt.max_level or entry.max_level
    entry.level = level
    entry.max_level = max_level
    entry.level_text = level_text_of(level, max_level)
    entry.at_max_level = level >= max_level
    self._shop_confirmed_tick[product] = confirmed_tick
  end
  if receipt.balance ~= nil then
    if receipt.currency == GOLD_BEANS then
      backing.gold_beans = receipt.balance
      backing.gold_beans_text = number_text(receipt.balance)
      self._balance_confirmed_tick[GOLD_BEANS] = confirmed_tick
    elseif receipt.currency == PARADISE_COINS then
      backing.paradise_coins = receipt.balance
      backing.paradise_coins_text = number_text(receipt.balance)
      self._balance_confirmed_tick[PARADISE_COINS] = confirmed_tick
    end
  end
  if receipt.revive_remaining_ticks ~= nil then
    set_countdown(backing, receipt.revive_remaining_ticks)
    self._remaining_confirmed_tick = confirmed_tick
    refresh_mode_entries(self)
  end
  backing.feedback_text = ReviveConfig.STATUS_PURCHASE_OK
  refresh_shop_entry(self, product)
  return true
end

---@param receipt table?
---@return boolean
function ReviveModel:apply_revive_result(receipt)
  if type(receipt) ~= "table" then
    return false
  end
  local mode = receipt.mode
  local request_id = receipt.request_id
  if mode ~= self._pending_revive_mode or request_id ~= self._pending_revive_request_id then
    return false
  end
  self._pending_revive_mode = nil
  self._pending_revive_request_id = nil
  local backing = self._backing
  if receipt.ok ~= true then
    backing.feedback_text = ReviveConfig.REVIVE_FAIL_TEXT[receipt.reason] or ReviveConfig.STATUS_REVIVE_FAILED
    refresh_mode_entries(self)
    return true
  end
  self._revive_confirmed_tick = self._last_snapshot_tick or -1
  self._remaining_confirmed_tick = nil
  backing.visible = false
  backing.total_ticks = 0
  set_countdown(backing, 0)
  backing.feedback_text = ReviveConfig.STATUS_REVIVE_OK
  clear_pending_purchases(self)
  for i = 1, #MODE_ROWS do
    self._mode_server_allowed[MODE_ROWS[i].id] = false
  end
  refresh_mode_entries(self)
  refresh_all_shop_entries(self)
  return true
end

---@param message table?
---@return boolean
function ReviveModel:apply_receipt(message)
  if type(message) ~= "table" then
    return false
  end
  if message.type == PURCHASE_RESULT_TYPE then
    return self:apply_purchase_result(message)
  end
  if message.type == REVIVE_RESULT_TYPE then
    return self:apply_revive_result(message)
  end
  return false
end

---@return table
function ReviveModel:view()
  return self._view
end

return ReviveModel
