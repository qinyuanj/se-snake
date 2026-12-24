local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Spoke = require("common.packages.spoke.api")
local Persistence = require("server.gate.persistence")
local Transactions = require("server.gate.transactions")

local Config = Kernel.Config
local GOLD_BEANS = Protocol.CURRENCIES.GOLD_BEANS
local PAID_REVIVES = {
  [Protocol.REVIVE_MODES.KEEP_REVIVE] = {
    currency = GOLD_BEANS, price = Config.REVIVE.KEEP_REVIVE_PRICE_GOLD_BEANS,
  },
  [Protocol.REVIVE_MODES.PARADISE_COIN] = {
    currency = Protocol.CURRENCIES.PARADISE_COINS, price = Config.REVIVE.PARADISE_COIN_REVIVE_PRICE,
  },
}
local REJECTION_REASONS = Protocol.REJECTION_REASONS
local DEFAULT_SHOW_TIME_S = 10
local PAYMENT_GRACE_S = 5
local RECEIPT_RETRY_INITIAL_S = 1
local RECEIPT_RETRY_MAX_S = 5
local DEFAULT_MAX_ERRORS = 100
local DEFAULT_MAX_TRACKED_RECEIPTS = Protocol.LIMITS.MAX_TRACKED_REQUESTS

local PHASE = {
  IDLE = "idle",
  VALIDATING = "validating",
  AWAITING_CHARGE = "awaiting_charge",
  PERSISTING = "persisting",
  PERSIST_FAILED = "persist_failed",
  MANUAL_REVIEW = "manual_review",
  EXPIRED = "expired",
  FAILED = "failed",
  COMPLETED = "completed",
}

local VALID_PRODUCTS = {}
for _, product in pairs(Protocol.UPGRADES) do
  VALID_PRODUCTS[product] = true
end
local VALID_REASONS = {}
for _, reason in pairs(REJECTION_REASONS) do
  VALID_REASONS[reason] = true
end

local function is_state_independent_upgrade(product)
  return VALID_PRODUCTS[product] and product ~= Protocol.UPGRADES.REVIVE_TIME_CARD
end

local function deep_copy(value)
  if type(value) ~= "table" then
    return value
  end
  local copy = {}
  for key, item in pairs(value) do
    copy[key] = deep_copy(item)
  end
  return copy
end

local function valid_string(value)
  return type(value) == "string" and #value > 0
end

local function outbox_key(account_id, request_id)
  return account_id .. "\0" .. request_id
end

local function has_request(items, request_id)
  if items ~= nil then
    for _, item in ipairs(items) do
      if item.request_id == request_id then
        return true
      end
    end
  end
  return false
end

local function build_failure_receipt(account_id, request_id, quote, reason)
  reason = VALID_REASONS[reason] and reason or REJECTION_REASONS.INVALID_STATE
  if quote ~= nil and PAID_REVIVES[quote.product] ~= nil then
    return {
      account_id = account_id, request_id = request_id,
      entity_id = quote.entity_id or Protocol.LIMITS.MIN_ENTITY_ID,
      mode = quote.product, ok = false, reason = reason,
    }
  end
  if quote == nil
    or not VALID_PRODUCTS[quote.product]
    or math.type(quote.entity_id) ~= "integer"
    or quote.entity_id < Protocol.LIMITS.MIN_ENTITY_ID
  then
    return nil
  end
  local fields = {
    request_id = request_id,
    entity_id = quote.entity_id,
    account_id = account_id,
    product = quote.product,
    ok = false,
    reason = reason,
    level = quote.level or 0,
    max_level = math.max(1, quote.max_level or 1),
    cost = 0,
    currency = GOLD_BEANS,
    balance = 0,
  }
  if quote.revive_remaining_ticks ~= nil then
    fields.revive_remaining_ticks = quote.revive_remaining_ticks
  end
  return fields
end

local function build_success_receipt(pending, next_level, max_level, price)
  local fields = {
    request_id = pending.request_id,
    entity_id = pending.quote.entity_id,
    account_id = pending.account_id,
    product = pending.product,
    ok = true,
    level = next_level,
    max_level = max_level,
    cost = price,
    currency = GOLD_BEANS,
    balance = 0,
  }
  return fields
end

---@class SnakeReceiptOutboxItem
---@field account_id string
---@field request_id string
---@field receipt table
---@field is_timeout boolean
---@field timeout_slot_key string?
---@field retry_at_s number
---@field retry_delay_s number
---@field logged_error boolean

---@class SnakeSeenPurchaseRequests
---@field ids table<string, boolean>
---@field order string[]

---@param queue any
---@param item any
local function queue_push(queue, item)
  local tail = queue.tail + 1
  queue.tail = tail
  queue.items[tail] = item
end

---@param queue any
---@return any
local function queue_pop(queue)
  local head = queue.head
  if head > queue.tail then
    return nil
  end
  local items = queue.items
  local item = items[head]
  items[head] = nil
  if head == queue.tail then
    queue.head, queue.tail = 1, 0
  else
    queue.head = head + 1
  end
  return item
end

---@return any
local function new_queue()
  return { items = {}, head = 1, tail = 0 }
end

---@param queue any
---@return boolean
local function queue_empty(queue)
  return queue.head > queue.tail
end

local AccountPurchase = Spoke.Epoch.extend("AccountPurchase", {
  auto_arm_tick_after_init = false,
  init = function(node, builder)
    local purchase = node.purchase
    node.closed = false
    node.phase = Spoke.State.new("AccountPurchasePhase", PHASE.IDLE)
    node.session_active = Spoke.State.new(
      "AccountPurchaseSessionActive", purchase._player_epochs[node.account_id] ~= nil
    )
    node.request_pulse = Spoke.Trigger.new("PurchaseRequestPulse")
    node.complete_pulse = Spoke.Trigger.new("PurchaseCompletePulse")
    node.retry_pulse = Spoke.Trigger.new("PurchaseRetryPulse")
    node.req_inbox = new_queue()
    node.work_inbox = new_queue()
    node.work_ready = new_queue()
    node.draining = false
    builder:call(Spoke.Reaction.new("AccountPurchaseRequest", function()
      local ok, err = pcall(purchase._reconcile_request, purchase, node)
      if not ok then
        purchase:_record_error("purchase_reaction", node.account_id, nil, err, nil)
      end
    end, { node.request_pulse }))
    builder:call(Spoke.Reaction.new("AccountPurchaseComplete", function()
      local ok, err = pcall(purchase._reconcile_work, purchase, node)
      if not ok then
        purchase:_record_error("purchase_reaction", node.account_id, nil, err, nil)
      end
    end, { node.complete_pulse }))
    builder:call(Spoke.Reaction.new("AccountPurchaseRetry", function()
      local ok, err = pcall(purchase._reconcile_work, purchase, node)
      if not ok then
        purchase:_record_error("purchase_reaction", node.account_id, nil, err, nil)
      end
    end, { node.retry_pulse }))
    builder:on_cleanup(function()
      node.closed = true
      if purchase._accounts ~= nil and purchase._accounts[node.account_id] == node then
        purchase._accounts[node.account_id] = nil
      end
    end)
  end,
})

local PurchaseRoot = Spoke.Epoch.extend("PurchaseRoot", {
  auto_arm_tick_after_init = false,
  init = function(root, builder)
    local purchase = root.purchase
    root.account_dock = builder:call(Spoke.Dock.new("PurchaseAccounts"))
    builder:on_cleanup(function()
      if purchase ~= nil and purchase._root_epoch == root then
        purchase._root_epoch = nil
      end
    end)
  end,
})

local PlayerPurchaseBinding = Spoke.Epoch.extend("PurchasePlayerSession", {
  auto_arm_tick_after_init = false,
  init = function(binding, builder)
    local purchase = binding.purchase
    assert(purchase ~= nil and not purchase._disposed, "Purchase 已释放，无法挂载玩家会话")
    local account_id = binding.account_id
    local token = purchase:_bind_session(account_id)
    builder:on_cleanup(function()
      purchase:_unbind_session(account_id, token)
    end)
  end,
})

---@class SnakePurchaseOrchestrator
---@field _persistence SnakePersistence
---@field _commerce table
---@field _arena SnakePurchaseArena
---@field _account_transactions table
---@field _accounts table<string, any>
---@field _root_epoch any
---@field _flush (fun())?
---@field _disposed boolean
---@field _is_session_alive (fun(): boolean)?
---@field _send_receipt (fun(fields: table): boolean, string?)?
---@field _show_time_s number
---@field _max_errors integer
---@field _max_tracked_receipts integer
---@field _pending table<string, table>
---@field _player_epochs table<string, table>
---@field _history table<string, table<any, table<string, table[]>>>
---@field _retry table<string, table[]>
---@field _processing table<string, table[]>
---@field _outbox table<string, SnakeReceiptOutboxItem>
---@field _timeout_slot_keys table<string, string>
---@field _time_s number
---@field _seen_purchase_requests table<string, SnakeSeenPurchaseRequests>
---@field _receipts_sent table<string, table<string, boolean>>
---@field _receipt_orders table<string, string[]>
---@field _errors table[]
local Purchase = {}
Purchase.__index = Purchase

---@class SnakePurchaseArena
---@field validate_purchase fun(self: SnakePurchaseArena, account_id: string, product: string): table?
---@field apply_purchase fun(self: SnakePurchaseArena, account_id: string, product: string, request_id: string): table?
---@field validate_revive fun(self: SnakePurchaseArena, account_id: string): integer?
---@field apply_paid_revive fun(self: SnakePurchaseArena, account_id: string, mode: string, request_id: string): table?
---@field sync_account_context fun(self: SnakePurchaseArena, account_id: string, context: table): boolean, string?

---@param options table
---@return SnakePurchaseOrchestrator
function Purchase.new(options)
  assert(type(options) == "table", "Purchase.new 需要 options 表")
  assert(options.persistence ~= nil, "Purchase.new 缺少 persistence")
  assert(options.commerce ~= nil, "Purchase.new 缺少 commerce")
  assert(type(options.arena) == "table", "Purchase.new 缺少 arena")
  assert(type(options.arena.validate_purchase) == "function", "Purchase.new 缺少 arena.validate_purchase")
  assert(type(options.arena.apply_purchase) == "function", "Purchase.new 缺少 arena.apply_purchase")
  assert(type(options.arena.sync_account_context) == "function", "Purchase.new 缺少 arena.sync_account_context")

  local flush = options.flush
  if type(flush) ~= "function" then
    flush = nil
  end
  local show_time_s = options.show_time_s
  if type(show_time_s) ~= "number" or show_time_s <= 0 then
    show_time_s = DEFAULT_SHOW_TIME_S
  end
  local max_errors = options.max_errors
  if math.type(max_errors) ~= "integer" or max_errors < 1 then
    max_errors = DEFAULT_MAX_ERRORS
  end
  local max_tracked = options.max_tracked_receipts
  if math.type(max_tracked) ~= "integer" or max_tracked < 1 then
    max_tracked = DEFAULT_MAX_TRACKED_RECEIPTS
  end

  return setmetatable({
    _persistence = options.persistence,
    _commerce = options.commerce,
    _arena = options.arena,
    _accounts = {},
    _root_epoch = nil,
    _flush = flush,
    _disposed = false,
    _account_transactions = Transactions.Account.new({
      persistence = options.persistence,
      arena = options.arena,
    }),
    _send_receipt = options.send_receipt,
    _is_session_alive = options.is_session_alive,
    _show_time_s = show_time_s,
    _max_errors = max_errors,
    _max_tracked_receipts = max_tracked,
    _pending = {},
    _player_epochs = {},
    _history = {},
    _retry = {},
    _processing = {},
    _outbox = {},
    _timeout_slot_keys = {},
    _time_s = 0,
    _seen_purchase_requests = {},
    _receipts_sent = {},
    _receipt_orders = {},
    _errors = {},
  }, Purchase)
end

---@param builder any
---@return any
function Purchase:mount(builder)
  assert(not self._disposed, "Purchase 已释放，无法挂载")
  if self._root_epoch ~= nil then
    return self._root_epoch
  end
  local root = PurchaseRoot.new()
  root.purchase = self
  self._root_epoch = builder:call(root)
  return self._root_epoch
end

---@param account_id string
---@return any
function Purchase:player_epoch(account_id)
  assert(not self._disposed, "Purchase 已释放，无法创建玩家会话纪元")
  local binding = PlayerPurchaseBinding.new()
  binding.purchase = self
  binding.account_id = account_id
  return binding
end

---@param account_id string
---@return any
function Purchase:_account_node(account_id)
  local node = self._accounts[account_id]
  if node ~= nil and not node.closed then
    return node
  end
  assert(self._root_epoch ~= nil and not self._disposed, "Purchase 尚未挂载")
  node = AccountPurchase.new()
  node.purchase = self
  node.account_id = account_id
  self._accounts[account_id] = node
  self._root_epoch.account_dock:call(account_id, node)
  return node
end

function Purchase:_sync_node_phase(account_id)
  local node = self._accounts[account_id]
  if node == nil or node.phase == nil then
    return
  end
  local pending = self._pending[account_id]
  local phase
  if pending ~= nil then
    phase = pending.phase
  elseif self._processing[account_id] ~= nil and #self._processing[account_id] > 0 then
    phase = PHASE.PERSISTING
  elseif self._retry[account_id] ~= nil and #self._retry[account_id] > 0 then
    phase = PHASE.PERSIST_FAILED
  else
    phase = PHASE.IDLE
  end
  node.phase:set(phase)
end

function Purchase:_track_processing(account_id, pending)
  if pending == nil then
    return
  end
  local queue = self._processing[account_id]
  if queue == nil then
    self._processing[account_id] = { pending }
    return
  end
  for index = 1, #queue do
    if queue[index] == pending then
      return
    end
  end
  queue[#queue + 1] = pending
end

function Purchase:_untrack_processing(account_id, pending)
  local queue = self._processing[account_id]
  if queue == nil or pending == nil then
    return
  end
  for index = #queue, 1, -1 do
    if queue[index] == pending then
      table.remove(queue, index)
    end
  end
  if #queue == 0 then
    self._processing[account_id] = nil
  end
end

function Purchase:_maybe_drop_account_node(account_id)
  if self._disposed or self._root_epoch == nil or self._root_epoch.account_dock == nil then
    return
  end
  local node = self._accounts[account_id]
  if node == nil or node.closed or node.draining then
    return
  end
  if self._player_epochs[account_id] ~= nil
    or self._pending[account_id] ~= nil
    or (self._processing[account_id] ~= nil and #self._processing[account_id] > 0)
    or (self._retry[account_id] ~= nil and #self._retry[account_id] > 0)
    or not queue_empty(node.req_inbox)
    or not queue_empty(node.work_inbox)
    or not queue_empty(node.work_ready)
  then
    return
  end
  self._root_epoch.account_dock:drop(account_id)
end

function Purchase:_bind_session(account_id)
  local token = {}
  self._player_epochs[account_id] = token
  local node = self._accounts[account_id]
  if node ~= nil and node.session_active ~= nil then
    node.session_active:set(true)
  end
  return token
end

function Purchase:_unbind_session(account_id, token)
  if self._player_epochs[account_id] ~= token then
    return
  end
  self:cancel_pending(account_id)
end

---@param node any
function Purchase:_reconcile_request(node)
  while true do
    local item = queue_pop(node.req_inbox)
    if item == nil then
      break
    end
    local ok, err = pcall(self._stage_request, self, item)
    if not ok then
      if item.pending ~= nil and self._pending[node.account_id] == item.pending then
        self:_release(item.pending)
      end
      item.action = "return"
      item.ok, item.err = false, REJECTION_REASONS.INVALID_STATE
      item.staged = true
      self:_record_error("precheck_purchase", node.account_id, item.message and item.message.request_id, err, item.pending)
    end
  end
  self:_sync_node_phase(node.account_id)
end

---@param node any
function Purchase:_reconcile_work(node)
  self:_stage_work(node)
end

---@param item any
function Purchase:_stage_request(item)
  if item.staged then
    return
  end
  local account_id = item.account_id
  local message = item.message
  item.staged = true
  if not valid_string(account_id) or type(message) ~= "table" then
    item.action = "return"
    item.ok, item.err = false, REJECTION_REASONS.INVALID_PAYLOAD
    return
  end
  local request_id = message.request_id
  local product = message.product or message.mode
  if not valid_string(request_id) then
    item.action = "return"
    item.ok, item.err = false, REJECTION_REASONS.INVALID_PAYLOAD
    return
  end

  local seen = self._seen_purchase_requests[account_id]
  if (seen ~= nil and seen.ids[request_id])
    or self:_has_sent_receipt(account_id, request_id)
    or self._outbox[outbox_key(account_id, request_id)] ~= nil
    or self._persistence:get_receipt(account_id, request_id) ~= nil
    or has_request(self._retry[account_id], request_id)
    or has_request(self._processing[account_id], request_id)
  then
    item.action = "return"
    item.ok, item.err = true, REJECTION_REASONS.DUPLICATE
    return
  end

  local players = self._history[account_id]
  if players ~= nil then
    for _, history in pairs(players) do
      for _, candidates in pairs(history) do
        if has_request(candidates, request_id) then
          item.action = "return"
          item.ok, item.err = true, REJECTION_REASONS.DUPLICATE
          return
        end
      end
    end
  end

  local existing_pending = self._pending[account_id]
  if existing_pending ~= nil then
    item.action = "return"
    item.ok, item.err = true, REJECTION_REASONS.DUPLICATE
    if existing_pending.request_id ~= request_id then
      item.action = "conflict"
      item.err = REJECTION_REASONS.CONFLICT
    end
    return
  end

  local player_epoch = self._player_epochs[account_id]
  if player_epoch == nil then
    player_epoch = {}
    self._player_epochs[account_id] = player_epoch
    local node = self._accounts[account_id]
    if node ~= nil and node.session_active ~= nil then
      node.session_active:set(true)
    end
  end
  local pending = {
    account_id = account_id,
    request_id = request_id,
    product = product,
    phase = PHASE.VALIDATING,
    player_epoch = player_epoch,
  }
  item.pending = pending
  item.action = "start"
  self._pending[account_id] = pending
  self:_sync_node_phase(account_id)
end

function Purchase:_record_error(stage, account_id, request_id, err, pending)
  local printable, description = pcall(tostring, err)
  self._errors[#self._errors + 1] = {
    stage = stage,
    account_id = account_id,
    request_id = request_id,
    error = printable and description or "unprintable_error",
    product = pending and pending.product or nil,
    raw_goods_id = pending and pending.raw_goods_id or nil,
  }
  while #self._errors > self._max_errors do
    table.remove(self._errors, 1)
  end
end

function Purchase:_release(pending)
  if self._pending[pending.account_id] == pending then
    self._pending[pending.account_id] = nil
  end
  self:_sync_node_phase(pending.account_id)
end

local function forget_failed_prompt(pending)
  local candidates = pending.candidates
  if candidates == nil then
    return
  end
  pending.candidates = nil
  for index = #candidates, 1, -1 do
    if candidates[index] == pending then
      table.remove(candidates, index)
      break
    end
  end
end

function Purchase:_confirm_prompt(pending, claimed)
  local candidates = pending.candidates
  if candidates == nil then
    return
  end
  local count = #candidates
  for index = count, 1, -1 do
    if candidates[index] == pending then
      for previous_index = 1, index - 1 do
        local previous = candidates[previous_index]
        previous.candidates = nil
        if previous.phase == PHASE.EXPIRED then
          self:_record_error("superseded_purchase", pending.account_id, previous.request_id, "ambiguous_completion", previous)
        end
      end
      table.move(candidates, index, count, 1)
      for tail = count - index + 2, count do
        candidates[tail] = nil
      end
      if claimed then
        candidates[1] = { request_id = pending.request_id }
        pending.candidates = nil
      end
      return
    end
  end
end

function Purchase:advance(delta_seconds)
  self._time_s = self._time_s + delta_seconds
  ---@type table[]?
  local expired
  for _, pending in pairs(self._pending) do
    if pending.phase == PHASE.AWAITING_CHARGE and self._time_s >= pending.deadline_s then
      pending.phase = PHASE.EXPIRED
      self:_release(pending)
      expired = expired or {}
      expired[#expired + 1] = pending
    end
  end
  if expired ~= nil then
    for _, pending in ipairs(expired) do
      if pending.phase == PHASE.EXPIRED and self._player_epochs[pending.account_id] == pending.player_epoch then
        pending.timeout_notified = true
        local receipt = build_failure_receipt(
          pending.account_id, pending.request_id, pending.quote, REJECTION_REASONS.PURCHASE_TIMEOUT
        )
        self:_emit_receipt(receipt, true)
      end
    end
  end
  if next(self._outbox) == nil then
    return
  end
  ---@type string[]?
  local due
  for key, item in pairs(self._outbox) do
    if self._time_s >= item.retry_at_s then
      due = due or {}
      due[#due + 1] = key
    end
  end
  if due ~= nil then
    for _, key in ipairs(due) do
      local item = self._outbox[key]
      if item ~= nil and self._time_s >= item.retry_at_s then
        self:_send_outbox_item(key, item)
      end
    end
  end
end

function Purchase:_has_sent_receipt(account_id, request_id)
  local sent = self._receipts_sent[account_id]
  return sent ~= nil and sent[request_id] == true
end

function Purchase:_mark_receipt_sent(account_id, request_id)
  local sent = self._receipts_sent[account_id]
  local order = self._receipt_orders[account_id]
  if sent == nil then
    sent = {}
    order = {}
    self._receipts_sent[account_id] = sent
    self._receipt_orders[account_id] = order
  end
  if sent[request_id] then
    return
  end
  sent[request_id] = true
  order[#order + 1] = request_id
  while #order > self._max_tracked_receipts do
    local oldest = table.remove(order, 1)
    if oldest ~= nil then
      sent[oldest] = nil
    end
  end
end

function Purchase:_remove_outbox_item(key)
  local item = self._outbox[key]
  if item ~= nil then
    local slot = item.timeout_slot_key
    if slot ~= nil and self._timeout_slot_keys[slot] == key then
      self._timeout_slot_keys[slot] = nil
    end
    self._outbox[key] = nil
  end
end

function Purchase:_send_outbox_item(key, item)
  if self:_has_sent_receipt(item.account_id, item.request_id) then
    self:_remove_outbox_item(key)
    return true
  end
  if item.retry_at_s == math.huge or self._send_receipt == nil then
    return false
  end
  item.retry_at_s = math.huge
  local called, sent, err = pcall(self._send_receipt, deep_copy(item.receipt))
  if self._outbox[key] ~= item then
    return false
  end
  if called and sent == true then
    if not item.is_timeout then
      self:_mark_receipt_sent(item.account_id, item.request_id)
    end
    self:_remove_outbox_item(key)
    return true
  end
  if called and err == "invalid_player" then
    self:_remove_outbox_item(key)
    return false
  end
  if not item.logged_error then
    local detail = called and err or sent
    self:_record_error("send_receipt", item.account_id, item.request_id, detail or "receipt_send_failed", {
      product = item.receipt.product or item.receipt.mode,
    })
    item.logged_error = true
  end
  item.retry_at_s = self._time_s + item.retry_delay_s
  item.retry_delay_s = math.min(item.retry_delay_s * 2, RECEIPT_RETRY_MAX_S)
  return false
end

function Purchase:_emit_receipt(fields, is_timeout_notice)
  if fields == nil or self._send_receipt == nil then
    return false
  end
  local account_id, request_id = fields.account_id, fields.request_id
  local key = outbox_key(account_id, request_id)
  if self:_has_sent_receipt(account_id, request_id) then
    self:_remove_outbox_item(key)
    return true
  end
  local existing = self._outbox[key]
  if existing ~= nil and not existing.is_timeout then
    return self:_send_outbox_item(key, existing)
  end
  local slot
  if is_timeout_notice then
    slot = outbox_key(account_id, fields.product or fields.mode)
    local old_key = self._timeout_slot_keys[slot]
    if old_key ~= nil and old_key ~= key then
      self:_remove_outbox_item(old_key)
    end
  end
  self:_remove_outbox_item(key)
  local item = {
    account_id = account_id, request_id = request_id,
    receipt = deep_copy(fields), is_timeout = is_timeout_notice == true,
    timeout_slot_key = slot, retry_at_s = self._time_s,
    retry_delay_s = RECEIPT_RETRY_INITIAL_S,
    logged_error = existing ~= nil and existing.logged_error,
  }
  self._outbox[key] = item
  if slot ~= nil then
    self._timeout_slot_keys[slot] = key
  end
  return self:_send_outbox_item(key, item)
end

function Purchase:_validate_goods(product, expected_price, currency, validating)
  local raw_id = self._commerce.get_goods_id(product)
  if validating ~= nil and self._pending[validating.account_id] ~= validating then
    return nil
  end
  if not valid_string(raw_id) then
    self:_record_error("get_goods_info", nil, nil, "missing goods mapping: " .. tostring(product))
    return nil, REJECTION_REASONS.NOT_FOUND
  end
  local info, err = self._commerce.get_goods_info(raw_id)
  if validating ~= nil and self._pending[validating.account_id] ~= validating then
    return nil
  end
  if info == nil then
    self:_record_error("get_goods_info", nil, nil, raw_id .. ": " .. (err or "goods_not_found"))
    return nil, REJECTION_REASONS.NOT_FOUND, err
  end
  if info.is_for_sale ~= true then
    self:_record_error("get_goods_info", nil, nil, raw_id .. ": not_for_sale")
    return nil, REJECTION_REASONS.NOT_FOR_SALE
  end
  if info.raw_id ~= raw_id or info.currency ~= currency or info.price ~= expected_price then
    self:_record_error("get_goods_info", nil, nil, raw_id .. ": quote_mismatch")
    return nil, REJECTION_REASONS.CONFLICT
  end
  return raw_id, nil
end

function Purchase:check_catalog()
  local unavailable = {}
  local function check(product, price, currency)
    local called, raw_id = pcall(self._validate_goods, self, product, price, currency)
    if not called then
      self:_record_error("get_goods_info", nil, nil, raw_id, { product = product })
    end
    if not called or raw_id == nil then
      unavailable[product] = true
    end
  end
  for _, product in pairs(Protocol.UPGRADES) do
    local spec = Config.PERMANENT_UPGRADES[product]
    check(product, spec.PRICE_GOLD_BEANS, GOLD_BEANS)
  end
  for mode, spec in pairs(PAID_REVIVES) do
    check(mode, spec.price, spec.currency)
  end
  return unavailable
end

local function remove_ordered_id(order, target)
  if type(order) ~= "table" then
    return
  end
  for i = #order, 1, -1 do
    if order[i] == target then
      table.remove(order, i)
      return
    end
  end
end

-- 核心应用失败时补偿已提交的等级写入；平台侧扣费仍需人工复核。
function Purchase:_rollback_committed_purchase(pending)
  local rolled_back = false
  local ok, _, err = self._persistence:update_account(pending.account_id, function(record)
    rolled_back = false
    local stored = record.processed_requests[pending.request_id]
    if stored == nil then
      return nil
    end
    local stored_level = math.tointeger(stored.level)
    local current_level = math.tointeger(record.permanent_levels[pending.product]) or 0
    if stored_level ~= nil and current_level > 0 then
      record.permanent_levels[pending.product] = current_level - 1
    end
    record.processed_requests[pending.request_id] = nil
    remove_ordered_id(record.processed_request_order, pending.request_id)
    rolled_back = true
    return record
  end)
  if not ok then
    return false, err or "rollback_failed"
  end
  local synced, sync_err = self._account_transactions:sync_context(pending.account_id)
  if not synced then
    return false, sync_err
  end
  return true, rolled_back and nil or "rollback_not_applied"
end

---@return table[]
function Purchase:get_errors()
  return deep_copy(self._errors)
end

function Purchase:_quote(account_id, product)
  local spec = PAID_REVIVES[product]
  if spec == nil then
    return self._arena:validate_purchase(account_id, product)
  end
  local entity_id = self._arena:validate_revive(account_id)
  return {
    product = product, entity_id = entity_id, ok = entity_id ~= nil,
    reason = entity_id == nil and REJECTION_REASONS.INVALID_STATE or nil,
    cost = spec.price, currency = spec.currency,
  }
end

function Purchase:_prepare_prompt(pending, player)
  local account_id = pending.account_id
  if self._persistence:get_status(account_id) ~= Persistence.STATUS.LOADED then
    pending.quote = self:_quote(account_id, pending.product)
    return false, "account_not_loaded"
  end
  local quote = self:_quote(account_id, pending.product)
  pending.quote = deep_copy(quote)
  if quote == nil or not quote.ok then
    return false, quote ~= nil and quote.reason or REJECTION_REASONS.INVALID_STATE
  end
  local raw_goods_id, goods_reason, goods_error = self:_validate_goods(pending.product, quote.cost, quote.currency, pending)
  if raw_goods_id == nil then
    return false, goods_reason, goods_error
  end

  pending.raw_goods_id = raw_goods_id
  local players = self._history[account_id]
  if players == nil then
    players = setmetatable({}, { __mode = "k" })
    self._history[account_id] = players
  end
  local history = players[player]
  if history == nil then
    history = {}
    players[player] = history
  end
  local candidates = history[raw_goods_id] or {}
  history[raw_goods_id] = candidates
  candidates[#candidates + 1] = pending
  pending.candidates = candidates
  pending.phase = PHASE.AWAITING_CHARGE
  pending.deadline_s = self._time_s + self._show_time_s + PAYMENT_GRACE_S
  pending.prompt_started = true
  local seen = self._seen_purchase_requests[account_id]
  if seen == nil then
    seen = { ids = {}, order = {} }
    self._seen_purchase_requests[account_id] = seen
  end
  seen.ids[pending.request_id] = true
  local order = seen.order
  order[#order + 1] = pending.request_id
  if #order > self._max_tracked_receipts then
    seen.ids[table.remove(order, 1)] = nil
  end
  return self._commerce.prompt_purchase(player, raw_goods_id, self._show_time_s)
end

---@param player any
---@param account_id string
---@param message table
---@return boolean, string?
function Purchase:request_purchase(player, account_id, message)
  if not valid_string(account_id) or type(message) ~= "table" then
    return false, REJECTION_REASONS.INVALID_PAYLOAD
  end
  local request_id = message.request_id
  local product = message.product or message.mode
  if not valid_string(request_id) then
    return false, REJECTION_REASONS.INVALID_PAYLOAD
  end
  if self._disposed then
    return false, "not_mounted"
  end

  local node = self:_account_node(account_id)
  ---@type any
  local item = { account_id = account_id, player = player, message = message }
  queue_push(node.req_inbox, item)
  node.request_pulse:invoke()
  if self._flush ~= nil then
    self._flush()
  end
  if not item.staged then
    self:_reconcile_request(node)
  end
  if item.action == "return" then
    return item.ok == true, item.err
  end
  if item.action == "conflict" then
    local quoted, conflict_quote = pcall(self._quote, self, account_id, product)
    self:_emit_receipt(build_failure_receipt(
      account_id, request_id, quoted and conflict_quote or nil, REJECTION_REASONS.CONFLICT
    ))
    return false, REJECTION_REASONS.CONFLICT
  end

  local pending = item.pending
  if pending == nil then
    return false, REJECTION_REASONS.INVALID_STATE
  end
  local player_epoch = pending.player_epoch
  local called, prepared, reason, detail = pcall(self._prepare_prompt, self, pending, player)
  -- 同世代超时仍须处理开窗结果和迟到付款。离场才撤销开窗协程的归属。
  if self._player_epochs[account_id] ~= player_epoch
    or (not pending.prompt_started and self._pending[account_id] ~= pending) then
    self:_sync_node_phase(account_id)
    self:_maybe_drop_account_node(account_id)
    return false
  end
  if not called or not prepared then
    local stage = pending.prompt_started and "prompt_purchase" or "precheck_purchase"
    reason = called and (reason or "charge_failed") or REJECTION_REASONS.INVALID_STATE
    self:_record_error(stage, account_id, request_id, called and (detail or reason) or prepared, pending)
    if pending.phase == PHASE.VALIDATING or pending.phase == PHASE.AWAITING_CHARGE or pending.phase == PHASE.EXPIRED then
      pending.phase = PHASE.FAILED
      self:_release(pending)
      forget_failed_prompt(pending)
      if not pending.timeout_notified then
        local quote = pending.quote or { product = product, entity_id = Protocol.LIMITS.MIN_ENTITY_ID }
        self:_emit_receipt(build_failure_receipt(account_id, request_id, quote, reason))
      end
    end
    self:_sync_node_phase(account_id)
    return false, reason
  end

  self:_confirm_prompt(pending, false)
  self:_sync_node_phase(account_id)

  if pending.phase == PHASE.COMPLETED then
    return true, "completed"
  end
  if pending.phase == PHASE.MANUAL_REVIEW or pending.phase == PHASE.PERSIST_FAILED then
    return false, pending.last_error or pending.phase
  end
  return true, "pending"
end

function Purchase:_persist_and_commit(pending)
  pending.last_error = nil
  local spec = Config.PERMANENT_UPGRADES[pending.product]
  local max_level = spec.MAX_LEVELS
  local price = spec.PRICE_GOLD_BEANS
  ---@type { reason: string?, detail: string?, receipt: table? }?
  local outcome = nil

  local ok, _, err = self._persistence:update_account(pending.account_id, function(record)
    -- UpdateAsync 冲突重试会重入 transform，每轮必须重置结果状态。
    outcome = nil
    local existing = record.processed_requests[pending.request_id]
    if existing ~= nil then
      if type(existing) == "table" and existing.ok == true and existing.product == pending.product
        and existing.account_id == pending.account_id and existing.request_id == pending.request_id
        and existing.entity_id == pending.quote.entity_id then
        outcome = { receipt = deep_copy(existing) }
      else
        outcome = { reason = REJECTION_REASONS.CONFLICT, detail = "request_id_collision" }
      end
      return nil
    end
    local level = record.permanent_levels[pending.product] or 0
    if level >= max_level then
      outcome = { reason = REJECTION_REASONS.MAX_LEVEL }
      return nil
    end
    local next_level = level + 1
    record.permanent_levels[pending.product] = next_level
    local receipt = build_success_receipt(pending, next_level, max_level, price)
    record.processed_requests[pending.request_id] = deep_copy(receipt)
    record.processed_request_order[#record.processed_request_order + 1] = pending.request_id
    outcome = { receipt = receipt }
    return record
  end)

  if self._is_session_alive ~= nil and not self._is_session_alive() then
    return false, "not_mounted"
  end
  if not ok then
    pending.phase = PHASE.PERSIST_FAILED
    pending.last_error = err or "persist_failed"
    self:_record_error("persist", pending.account_id, pending.request_id, pending.last_error, pending)
    return false, pending.last_error
  end

  if outcome == nil then
    pending.phase = PHASE.MANUAL_REVIEW
    pending.last_error = "missing_persist_outcome"
    self:_record_error("persist", pending.account_id, pending.request_id, pending.last_error, pending)
    return false, pending.last_error
  end

  if outcome.reason ~= nil then
    pending.phase = PHASE.MANUAL_REVIEW
    pending.last_error = outcome.reason
    self:_record_error("persist_rejected", pending.account_id, pending.request_id, outcome.detail or outcome.reason, pending)
    return false, outcome.reason
  end

  local receipt = outcome.receipt
  if receipt == nil then
    pending.phase = PHASE.MANUAL_REVIEW
    pending.last_error = "missing_persist_receipt"
    self:_record_error("persist", pending.account_id, pending.request_id, pending.last_error, pending)
    return false, pending.last_error
  end
  local current_quote = self._arena:validate_purchase(pending.account_id, pending.product)
  local already_in_core = current_quote ~= nil
    and current_quote.level ~= nil
    and receipt.level ~= nil
    and current_quote.level >= receipt.level
  if not already_in_core and (not is_state_independent_upgrade(pending.product) or (current_quote ~= nil and current_quote.ok)) then
    local applied
    if not is_state_independent_upgrade(pending.product)
      and (current_quote == nil or current_quote.entity_id ~= pending.quote.entity_id or not current_quote.ok) then
      applied = { ok = false, reason = REJECTION_REASONS.INVALID_STATE }
    else
      applied = self._arena:apply_purchase(pending.account_id, pending.product, pending.request_id)
    end
    if applied == nil or applied.ok ~= true then
      local reason = applied ~= nil and applied.reason or "apply_failed"
      pending.phase = PHASE.MANUAL_REVIEW
      pending.last_error = reason
      self:_record_error("apply_core", pending.account_id, pending.request_id, reason, pending)
      local rollback_ok, rollback_err = self:_rollback_committed_purchase(pending)
      if not rollback_ok then
        self:_record_error("apply_rollback", pending.account_id, pending.request_id, rollback_err, pending)
      end
      return false, reason
    end
    receipt.revive_remaining_ticks = applied.revive_remaining_ticks
  else
    receipt.revive_remaining_ticks = current_quote ~= nil and current_quote.revive_remaining_ticks or nil
  end
  local synced, sync_err = self._account_transactions:sync_context(pending.account_id)
  if not synced then
    pending.phase = PHASE.MANUAL_REVIEW
    pending.last_error = sync_err
    self:_record_error("sync_context", pending.account_id, pending.request_id, sync_err, pending)
    return false, sync_err
  end
  pending.phase = PHASE.COMPLETED
  self:_emit_receipt(receipt)
  return true, "completed"
end

function Purchase:_complete(pending)
  local account_id = pending.account_id
  local paid_revive = PAID_REVIVES[pending.product] ~= nil
  local goods_id, goods_reason = self:_validate_goods(pending.product, pending.quote.cost, pending.quote.currency)
  if self._is_session_alive ~= nil and not self._is_session_alive() then
    return false, "not_mounted"
  end
  local quote = self:_quote(account_id, pending.product)
  if goods_id ~= pending.raw_goods_id or quote == nil
    or (not is_state_independent_upgrade(pending.product) and (not quote.ok or quote.entity_id ~= pending.quote.entity_id)) then
    pending.phase = PHASE.MANUAL_REVIEW
    pending.last_error = goods_reason or (quote ~= nil and quote.reason) or REJECTION_REASONS.INVALID_STATE
    self:_record_error("post_charge_invalid", account_id, pending.request_id, pending.last_error, pending)
    return false, pending.last_error
  end
  if paid_revive then
    local result = self._arena:apply_paid_revive(account_id, pending.product, pending.request_id)
    if result == nil or not result.ok then
      pending.phase = PHASE.MANUAL_REVIEW
      pending.last_error = result ~= nil and result.reason or REJECTION_REASONS.INVALID_STATE
      self:_record_error("apply_core", account_id, pending.request_id, pending.last_error, pending)
      return false, pending.last_error
    end
    pending.phase = PHASE.COMPLETED
    self:_emit_receipt(result)
    return true, "completed"
  end
  quote.entity_id = quote.entity_id or pending.quote.entity_id
  pending.quote = quote
  return self:_persist_and_commit(pending)
end

---@return boolean, string?
function Purchase:_process(pending, retry)
  local account_id = pending.account_id
  pending.phase = PHASE.PERSISTING
  self:_track_processing(account_id, pending)
  self:_sync_node_phase(account_id)
  local process = retry and self._persist_and_commit or self._complete
  local called, ok, err = pcall(process, self, pending)
  if self._disposed or (self._is_session_alive ~= nil and not self._is_session_alive()) then
    self:_untrack_processing(account_id, pending)
    self:_sync_node_phase(account_id)
    return false, "not_mounted"
  end
  self:_release(pending)
  if not called then
    local cause = ok
    if pending.phase ~= PHASE.COMPLETED then
      pending.phase = PHASE.MANUAL_REVIEW
      pending.last_error = PHASE.MANUAL_REVIEW
    end
    self:_record_error("process_purchase", account_id, pending.request_id, cause, pending)
    ok, err = false, PHASE.MANUAL_REVIEW
  end
  if pending.phase == PHASE.PERSIST_FAILED then
    local retries = self._retry[account_id] or {}
    self._retry[account_id] = retries
    if not has_request(retries, pending.request_id) then
      retries[#retries + 1] = pending
    end
  elseif pending.phase == PHASE.MANUAL_REVIEW then
    self:_emit_receipt(build_failure_receipt(
      account_id, pending.request_id, pending.quote, pending.last_error or err
    ))
  end
  self:_untrack_processing(account_id, pending)
  self:_sync_node_phase(account_id)
  return ok == true, err
end

---@param node any
function Purchase:_stage_work(node)
  local account_id = node.account_id
  while true do
    local item = queue_pop(node.work_inbox)
    if item == nil then
      break
    end
    item.staged = true
    if item.retry then
      if (self._processing[account_id] ~= nil and #self._processing[account_id] > 0) or node.draining then
        item.rejected = true
        item.ok, item.err = false, "pending_not_retryable"
      else
        local retries = self._retry[account_id]
        local pending = retries ~= nil and table.remove(retries, 1) or nil
        if retries ~= nil and #retries == 0 then
          self._retry[account_id] = nil
        end
        if pending == nil then
          item.rejected = true
          item.ok, item.err = false, "no_pending_purchase"
        else
          pending.phase = PHASE.PERSISTING
          self:_track_processing(account_id, pending)
          item.pending = pending
          queue_push(node.work_ready, item)
        end
      end
    else
      item.pending.phase = PHASE.PERSISTING
      self:_track_processing(account_id, item.pending)
      queue_push(node.work_ready, item)
    end
  end
  self:_sync_node_phase(account_id)
end

---@param node any
function Purchase:_drain_account_work(node)
  if node.draining or self._disposed then
    return
  end
  node.draining = true
  local account_id = node.account_id
  ---@type any
  local current_item
  local ok, err = pcall(function()
    while true do
      if self._disposed or (self._is_session_alive ~= nil and not self._is_session_alive()) then
        break
      end
      local item = queue_pop(node.work_ready)
      if item == nil then
        break
      end
      current_item = item
      item.ok, item.err = self:_process(item.pending, item.retry == true)
      item.done = true
      current_item = nil
      self:_sync_node_phase(account_id)
    end
  end)
  if current_item ~= nil then
    self:_untrack_processing(account_id, current_item.pending)
    current_item = nil
  end
  node.draining = false
  if self._disposed or (self._is_session_alive ~= nil and not self._is_session_alive()) then
    while true do
      local dropped = queue_pop(node.work_ready)
      if dropped == nil then
        break
      end
      self:_untrack_processing(account_id, dropped.pending)
    end
  end
  self:_sync_node_phase(account_id)
  if not ok then
    self:_record_error("process_purchase", account_id, nil, err, nil)
  end
  self:_maybe_drop_account_node(account_id)
end

-- SE GoodsPurchaseCompleted(goodsId, goodsNum, player) 无订单号。
---@param account_id string
---@param raw_goods_id string
---@param goods_num integer
---@param player any
---@return boolean, string?
function Purchase:on_purchase_completed(account_id, raw_goods_id, goods_num, player)
  if self._disposed then
    return false, "not_mounted"
  end
  local players = self._history[account_id]
  local history = players ~= nil and players[player] or nil
  local candidates = history ~= nil and history[raw_goods_id] or nil
  local pending = candidates ~= nil and candidates[#candidates] or nil
  if pending == nil then
    self:_record_error("unexpected_completion", account_id, nil, tostring(raw_goods_id))
    return false, "no_pending_purchase"
  end
  if math.type(goods_num) ~= "integer" or goods_num ~= 1 then
    self:_record_error("invalid_goods_num", account_id, pending.request_id, tostring(goods_num))
    return false, "invalid_goods_num"
  end
  if pending.phase ~= PHASE.AWAITING_CHARGE and pending.phase ~= PHASE.EXPIRED then
    local key = outbox_key(account_id, pending.request_id)
    local item = self._outbox[key]
    if item ~= nil and not item.is_timeout then
      self:_send_outbox_item(key, item)
    end
    return true, REJECTION_REASONS.DUPLICATE
  end
  self:_confirm_prompt(pending, true)
  pending.phase = PHASE.PERSISTING
  self:_track_processing(account_id, pending)
  local node = self:_account_node(account_id)
  self:_sync_node_phase(account_id)
  ---@type any
  local item = { account_id = account_id, pending = pending, retry = false }
  queue_push(node.work_inbox, item)
  node.complete_pulse:invoke()
  if self._flush ~= nil then
    self._flush()
  end
  if not item.staged then
    self:_stage_work(node)
  end
  self:_drain_account_work(node)
  if item.done then
    return item.ok == true, item.err
  end
  if self._disposed then
    return false, "not_mounted"
  end
  return true, "pending"
end

---@param account_id string
---@return boolean, string?
function Purchase:retry_pending(account_id)
  if self._disposed then
    return false, "not_mounted"
  end
  local retries = self._retry[account_id]
  if retries == nil or #retries == 0 then
    return false, "no_pending_purchase"
  end
  local node = self:_account_node(account_id)
  if self._processing[account_id] ~= nil or node.draining then
    return false, "pending_not_retryable"
  end
  ---@type any
  local item = { account_id = account_id, retry = true }
  queue_push(node.work_inbox, item)
  node.retry_pulse:invoke()
  if self._flush ~= nil then
    self._flush()
  end
  if not item.staged then
    self:_stage_work(node)
  end
  if item.rejected then
    return item.ok == true, item.err
  end
  self:_drain_account_work(node)
  if item.done then
    return item.ok == true, item.err
  end
  return false, "pending_not_retryable"
end

function Purchase:cancel_pending(account_id)
  self._player_epochs[account_id] = nil
  local node = self._accounts[account_id]
  if node ~= nil and node.session_active ~= nil then
    node.session_active:set(false)
  end
  for key, item in pairs(self._outbox) do
    if item.account_id == account_id then
      self:_remove_outbox_item(key)
    end
  end
  local cancelled = false
  local pending = self._pending[account_id]
  if pending ~= nil and (pending.phase == PHASE.AWAITING_CHARGE or pending.phase == PHASE.VALIDATING) then
    pending.phase = PHASE.EXPIRED
    self:_release(pending)
    cancelled = true
  end
  self:_sync_node_phase(account_id)
  self:_maybe_drop_account_node(account_id)
  return cancelled
end

function Purchase:dispose()
  self._disposed = true
  self._accounts = {}
  self._root_epoch = nil
  self._pending = {}
  self._player_epochs = {}
  self._history = {}
  self._retry = {}
  self._processing = {}
  self._outbox = {}
  self._timeout_slot_keys = {}
  self._seen_purchase_requests = {}
  self._receipts_sent = {}
  self._receipt_orders = {}
  self._arena = nil
  self._send_receipt = nil
end

return Purchase
