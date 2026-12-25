local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local ReadOnly = require("client.arena_panels.read_only")
local ReviveConfig = require("client.arena_panels.revive_config")
local Spoke = require("common.packages.spoke.api")

local Config = Kernel.Config
local TICK_RATE = Config.TICK_RATE
local MAX_WAIT_TENTHS = math.tointeger(Config.REVIVE.WAIT_MAX_S * 10) or 600
local MODE_ROWS = ReviveConfig.MODE_ROWS
local SHOP_ROWS = ReviveConfig.SHOP_ROWS
local TIME_CARD = Protocol.UPGRADES.REVIVE_TIME_CARD
local PURCHASE_RESULT_TYPE = Protocol.MESSAGE_TYPES.PURCHASE_RESULT
local REVIVE_RESULT_TYPE = Protocol.MESSAGE_TYPES.REVIVE_RESULT
local PURCHASE_TIMEOUT = Protocol.REJECTION_REASONS.PURCHASE_TIMEOUT

local COUNTDOWN_TEXT = {}
for tenth = 0, MAX_WAIT_TENTHS do
  COUNTDOWN_TEXT[tenth] = tostring(math.floor(tenth / 10)) .. "." .. tostring(tenth % 10) .. "s"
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

---@class ClientReviveRequest
---@field id string
---@field key string
---@field episode integer
---@field order integer
---@field timed_out boolean?

---@class ClientReviveModel
---@field _backing table
---@field _mode_backings table<string, table>
---@field _mode_server_allowed table
---@field _shop_backings table<string, table>
---@field _pending_purchases table<string, ClientReviveRequest>
---@field _pending_revive ClientReviveRequest?
---@field _deferred_requests ClientReviveRequest[]
---@field _episode integer
---@field _waiting boolean
---@field _session_revive_count integer?
---@field _request_order integer
---@field _feedback_order integer
---@field _last_snapshot_tick number?
---@field _revive_confirmed_tick number?
---@field _remaining_confirmed_tick number?
---@field _shop_confirmed_tick table
---@field _view table
---@field _revision SpokeState
---@field _before_summary any[]
---@field _after_summary any[]
local ReviveModel = {}
ReviveModel.__index = ReviveModel

local function touch(model)
  model._revision:set(model._revision:now() + 1)
end

local function write_summary(model, out)
  local backing = model._backing
  out[1], out[2], out[3] = backing.visible, backing.countdown_text, backing.feedback_text
  out[4], out[5], out[6] = backing.remaining_ticks, backing.total_ticks, backing.session_revive_count
  local n = 6
  for i = 1, #MODE_ROWS do
    local entry = model._mode_backings[MODE_ROWS[i].id]
    out[n + 1], out[n + 2], out[n + 3] = entry.available, entry.enabled, entry.status_text
    n = n + 3
  end
  for i = 1, #SHOP_ROWS do
    local entry = model._shop_backings[SHOP_ROWS[i].id]
    out[n + 1], out[n + 2], out[n + 3] = entry.level, entry.price_text, entry.level_text
    out[n + 4], out[n + 5], out[n + 6] = entry.status_text, entry.enabled, entry.unavailable
    n = n + 6
  end
  out.count = n
end

local function finish_update(model, before)
  local after = model._after_summary
  write_summary(model, after)
  local count = before.count or 0
  for i = 1, count do
    if before[i] ~= after[i] then
      touch(model)
      return
    end
  end
end

local function refresh_mode_entries(model)
  local backing = model._backing
  local visible = backing.visible
  local pending_mode = model._pending_revive and model._pending_revive.key
  local any_pending = pending_mode ~= nil
  local server_allowed = model._mode_server_allowed
  for i = 1, #MODE_ROWS do
    local row = MODE_ROWS[i]
    local id = row.id
    local entry = model._mode_backings[id]
    local allowed = visible and server_allowed[id] == true
    local pending = pending_mode == id
    entry.available = allowed
    entry.pending = pending
    entry.enabled = allowed and not any_pending
    entry.status_text = pending and ReviveConfig.STATUS_PENDING
      or (allowed and ReviveConfig.STATUS_READY or ReviveConfig.STATUS_UNAVAILABLE)
  end
end

local function refresh_shop_entry(model, id)
  local entry = model._shop_backings[id]
  local visible = model._backing.visible
  local pending = model._pending_purchases[id] ~= nil
  local at_max = entry.at_max_level
  entry.pending = pending
  entry.grayed = at_max
  entry.enabled = visible and not at_max and not pending and not entry.unavailable
  local status
  if at_max then status = ReviveConfig.STATUS_MAX_LEVEL
  elseif pending then status = ReviveConfig.STATUS_PENDING
  elseif entry.enabled then status = ReviveConfig.STATUS_BUY
  else status = ReviveConfig.STATUS_UNAVAILABLE end
  entry.status_text = status
end

local function refresh_all_shop_entries(model)
  for i = 1, #SHOP_ROWS do
    refresh_shop_entry(model, SHOP_ROWS[i].id)
  end
end

local function defer_request(model, request)
  local requests = model._deferred_requests
  requests[#requests + 1] = request
  if #requests > Protocol.LIMITS.MAX_TRACKED_REQUESTS then
    table.remove(requests, 1)
  end
end

local function defer_pending_purchases(model)
  for _, row in ipairs(SHOP_ROWS) do
    local request = model._pending_purchases[row.id]
    if request ~= nil then
      defer_request(model, request)
      model._pending_purchases[row.id] = nil
    end
  end
end

local function end_waiting(model)
  model._waiting = false
  model._remaining_confirmed_tick = nil
  defer_pending_purchases(model)
  if model._pending_revive ~= nil then
    defer_request(model, model._pending_revive)
    model._pending_revive = nil
  end
end

local function new_request(model, key, id)
  model._request_order = model._request_order + 1
  return { id = id, key = key, episode = model._episode, order = model._request_order }
end

local function take_deferred_request(model, key, id, timeout)
  local requests = model._deferred_requests
  for index = #requests, 1, -1 do
    local request = requests[index]
    if request.key == key and request.id == id then
      if timeout then
        if request.timed_out then
          return nil
        end
        request.timed_out = true
      else
        table.remove(requests, index)
      end
      return request
    end
  end
  return nil
end

local function update_feedback(model, request, status)
  if request.order >= model._feedback_order then
    model._feedback_order = request.order
    model._backing.feedback_text = status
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
      effect_text = row.effect_text,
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
      unavailable = false,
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
    session_revive_count = 0,
    remaining_ticks = 0,
    total_ticks = 0,
    countdown_text = COUNTDOWN_TEXT[0],
    countdown_effect_text = ReviveConfig.COUNTDOWN_EFFECT_TEXT,
    feedback_text = ReviveConfig.STATUS_EMPTY,
    modes = ReadOnly.wrap(mode_list),
    modes_by_id = ReadOnly.wrap(mode_views),
    shop = ReadOnly.wrap(shop_list),
    shop_by_id = ReadOnly.wrap(shop_views),
  }
  return setmetatable({
    _backing = backing,
    _mode_backings = mode_backings,
    _mode_server_allowed = mode_server_allowed,
    _shop_backings = shop_backings,
    _pending_purchases = {},
    _deferred_requests = {},
    _episode = 0,
    _waiting = false,
    _request_order = 0,
    _feedback_order = 0,
    _last_snapshot_tick = nil,
    _revive_confirmed_tick = nil,
    _remaining_confirmed_tick = nil,
    _shop_confirmed_tick = {},
    _view = ReadOnly.wrap(backing),
    _revision = Spoke.State.new(0),
    _before_summary = {},
    _after_summary = {},
  }, ReviveModel)
end

---@param source table?
---@return table
function ReviveModel:update(source)
  local before = self._before_summary
  write_summary(self, before)
  local backing = self._backing
  local source_tick = snapshot_tick_of(source)
  if source_tick ~= nil then
    self._last_snapshot_tick = source_tick
  end
  local local_player = type(source) == "table" and source.local_player or nil
  local was_visible = backing.visible
  if type(local_player) ~= "table" then
    if not protected_by_receipt(self._revive_confirmed_tick, source_tick) then
      self._revive_confirmed_tick = nil
      backing.visible = false
      backing.session_revive_count = 0
      if was_visible then backing.feedback_text = ReviveConfig.STATUS_EMPTY end
      backing.total_ticks = 0
      set_countdown(backing, 0)
      for i = 1, #MODE_ROWS do
        self._mode_server_allowed[MODE_ROWS[i].id] = false
      end
      refresh_mode_entries(self)
      refresh_all_shop_entries(self)
      finish_update(self, before)
    end
    return self._view
  end
  if not protected_by_receipt(self._revive_confirmed_tick, source_tick) then
    self._revive_confirmed_tick = nil
    local revive = local_player.revive
    local revive_count = local_player.session_revive_count
    if type(revive) == "table" then
      if not self._waiting or (revive_count ~= nil and self._session_revive_count ~= nil
        and revive_count ~= self._session_revive_count) then
        end_waiting(self)
        self._episode = self._episode + 1
        self._waiting = true
        backing.feedback_text = ReviveConfig.STATUS_EMPTY
      end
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
      end_waiting(self)
      backing.visible = false
      backing.total_ticks = 0
      set_countdown(backing, 0)
      for i = 1, #MODE_ROWS do
        self._mode_server_allowed[MODE_ROWS[i].id] = false
      end
    end
    self._session_revive_count = revive_count
    backing.session_revive_count = revive_count or 0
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
        entry.unavailable = item.unavailable == true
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
        entry.unavailable = false
      end
    end
    refresh_shop_entry(self, id)
  end

  refresh_mode_entries(self)
  if was_visible and not backing.visible then
    backing.feedback_text = ReviveConfig.STATUS_EMPTY
  end
  finish_update(self, before)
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
  if entry == nil or not entry.enabled then
    return false
  end
  self._pending_purchases[product] = new_request(self, product, request_id)
  refresh_shop_entry(self, product)
  touch(self)
  return true
end

---@param mode string
---@param request_id string
---@return boolean
function ReviveModel:begin_revive(mode, request_id)
  if not self._backing.visible or not valid_request_id(request_id) then
    return false
  end
  if self._pending_revive ~= nil then
    return false
  end
  local entry = self._mode_backings[mode]
  if entry == nil or not entry.available then
    return false
  end
  self._pending_revive = new_request(self, mode, request_id)
  refresh_mode_entries(self)
  touch(self)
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
  local timeout = receipt.ok == false and receipt.reason == PURCHASE_TIMEOUT
  local request = self._pending_purchases[product]
  if request ~= nil and request.id == request_id then
    self._pending_purchases[product] = nil
    if timeout then
      request.timed_out = true
      defer_request(self, request)
    end
  else
    request = take_deferred_request(self, product, request_id, timeout)
    if request == nil then
      return false
    end
  end
  local backing = self._backing
  local current_episode = self._waiting and request.episode == self._episode
  local confirmed_tick = self._last_snapshot_tick or -1
  if receipt.ok ~= true then
    if current_episode then
      update_feedback(self, request, ReviveConfig.PURCHASE_FAIL_TEXT[receipt.reason] or ReviveConfig.STATUS_PURCHASE_FAILED)
    end
    refresh_shop_entry(self, product)
    touch(self)
    return true
  end

  local entry = self._shop_backings[product]
  if entry ~= nil and receipt.level ~= nil and receipt.level > entry.level then
    local level = receipt.level
    local max_level = receipt.max_level ~= nil and receipt.max_level or entry.max_level
    entry.level = level
    entry.max_level = max_level
    entry.level_text = level_text_of(level, max_level)
    entry.at_max_level = level >= max_level
    self._shop_confirmed_tick[product] = confirmed_tick
  end
  if current_episode and backing.visible and product == TIME_CARD and receipt.revive_remaining_ticks ~= nil
    and receipt.revive_remaining_ticks < backing.remaining_ticks then
    set_countdown(backing, receipt.revive_remaining_ticks)
    self._remaining_confirmed_tick = confirmed_tick
    refresh_mode_entries(self)
  end
  if current_episode then
    update_feedback(self, request, ReviveConfig.STATUS_PURCHASE_OK)
  end
  refresh_shop_entry(self, product)
  touch(self)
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
  if mode == nil or not valid_request_id(request_id) then
    return false
  end
  local timeout = receipt.ok == false and receipt.reason == PURCHASE_TIMEOUT
  local request = self._pending_revive
  if request ~= nil and request.key == mode and request.id == request_id then
    self._pending_revive = nil
    refresh_mode_entries(self)
    if timeout then
      request.timed_out = true
      defer_request(self, request)
    end
  else
    request = take_deferred_request(self, mode, request_id, timeout)
    if request == nil then
      return false
    end
  end
  if not self._waiting or request.episode ~= self._episode then
    touch(self)
    return true
  end
  local backing = self._backing
  if receipt.ok ~= true then
    update_feedback(self, request, ReviveConfig.REVIVE_FAIL_TEXT[receipt.reason] or ReviveConfig.STATUS_REVIVE_FAILED)
    refresh_mode_entries(self)
    touch(self)
    return true
  end
  self._revive_confirmed_tick = self._last_snapshot_tick or -1
  self._waiting = false
  self._remaining_confirmed_tick = nil
  backing.visible = false
  backing.total_ticks = 0
  set_countdown(backing, 0)
  update_feedback(self, request, ReviveConfig.STATUS_REVIVE_OK)
  defer_pending_purchases(self)
  for i = 1, #MODE_ROWS do
    self._mode_server_allowed[MODE_ROWS[i].id] = false
  end
  refresh_mode_entries(self)
  refresh_all_shop_entries(self)
  touch(self)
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
