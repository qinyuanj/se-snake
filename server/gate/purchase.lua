-- 服务端购买与付费复活编排：零 Spoke、零引擎全局，按单账号串行队列与双独立去重桶承接扣费闭环。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Persistence = require("server.gate.persistence")

local Config, RR, GOLD_BEANS = Kernel.Config, Protocol.REJECTION_REASONS, Protocol.CURRENCIES.GOLD_BEANS
local PAID_REVIVES = {
  [Protocol.REVIVE_MODES.KEEP_REVIVE] = { currency = GOLD_BEANS, price = Config.REVIVE.KEEP_REVIVE_PRICE_GOLD_BEANS },
  [Protocol.REVIVE_MODES.PARADISE_COIN] = {
    currency = Protocol.CURRENCIES.PARADISE_COINS, price = Config.REVIVE.PARADISE_COIN_REVIVE_PRICE,
  },
}
local DEFAULT_SHOW_TIME_S, PAYMENT_GRACE_S, RECEIPT_RETRY_INITIAL_S, RECEIPT_RETRY_MAX_S = 10, 5, 1, 5
local DEFAULT_MAX_ERRORS, DEFAULT_MAX_TRACKED = 100, Protocol.LIMITS.MAX_TRACKED_REQUESTS
local PHASE = {
  VALIDATING = "validating", AWAITING_CHARGE = "awaiting_charge", PERSISTING = "persisting",
  PERSIST_FAILED = "persist_failed", MANUAL_REVIEW = "manual_review",
  EXPIRED = "expired", FAILED = "failed", COMPLETED = "completed",
}
local VALID_PRODUCTS, VALID_REASONS = {}, {}
for _, product in pairs(Protocol.UPGRADES) do VALID_PRODUCTS[product] = true end
for _, reason in pairs(RR) do VALID_REASONS[reason] = true end

---@class SnakePurchaseArena
---@field validate_purchase fun(self: SnakePurchaseArena, account_id: string, product: string): table?
---@field apply_purchase fun(self: SnakePurchaseArena, account_id: string, product: string, request_id: string): table?
---@field validate_revive fun(self: SnakePurchaseArena, account_id: string): integer?
---@field apply_paid_revive fun(self: SnakePurchaseArena, account_id: string, mode: string, request_id: string): table?
---@field sync_account_context fun(self: SnakePurchaseArena, id: string, ctx: SnakeAccountContext): boolean, string?

---@class SnakeReceiptOutboxItem
---@field account_id string
---@field request_id string
---@field receipt table
---@field is_timeout boolean
---@field timeout_slot? string
---@field retry_at_s number
---@field retry_delay_s number
---@field logged_error boolean

---@class SnakeAccountPurchase
---@field session_token? table
---@field queue { items: table[], draining: boolean }
---@field retry table[]
---@field processing table[]
---@field history table<table, table<string, table[]>>
---@field timeout_slots table<string, string>
---@field seen_prompted { ids: table<string, boolean>, order: string[] }
---@field sent_receipts { ids: table<string, boolean>, order: string[] }

-- 区块一：纯数据与集合辅助。
local function is_state_free(p) return VALID_PRODUCTS[p] and p ~= Protocol.UPGRADES.REVIVE_TIME_CARD end

local function deep_copy(v)
  if type(v) ~= "table" then return v end
  local copy = {}
  for k, item in pairs(v) do copy[k] = deep_copy(item) end
  return copy
end

local function valid_string(v) return type(v) == "string" and #v > 0 end

local function has_request(items, rid)
  for i = 1, #items do if items[i].request_id == rid then return true end end
  return false
end

local function remove_item(list, target, remove_all)
  if type(list) ~= "table" then return end
  for i = #list, 1, -1 do
    if list[i] == target then
      table.remove(list, i)
      if not remove_all then return end
    end
  end
end

local function track_bounded(bucket, id, limit)
  if bucket.ids[id] then return end
  bucket.ids[id], bucket.order[#bucket.order + 1] = true, id
  while #bucket.order > limit do
    local oldest = table.remove(bucket.order, 1)
    if oldest ~= nil then bucket.ids[oldest] = nil end
  end
end

local function build_failure_receipt(aid, rid, quote, reason)
  reason = VALID_REASONS[reason] and reason or RR.INVALID_STATE
  local min_id, prod = Protocol.LIMITS.MIN_ENTITY_ID, quote and quote.product or nil
  if prod and PAID_REVIVES[prod] then
    return {
      account_id = aid, request_id = rid, entity_id = quote.entity_id or min_id,
      mode = prod, ok = false, reason = reason,
    }
  end
  if not quote or not VALID_PRODUCTS[prod] or math.type(quote.entity_id) ~= "integer" or quote.entity_id < min_id then
    return nil
  end
  return {
    request_id = rid, entity_id = quote.entity_id, account_id = aid, product = prod, ok = false, reason = reason,
    level = quote.level or 0, max_level = math.max(1, quote.max_level or 1),
    cost = 0, currency = GOLD_BEANS, balance = 0, revive_remaining_ticks = quote.revive_remaining_ticks,
  }
end

-- 区块二：编排器实例、玩家会话绑定、去重与回执 Outbox。
---@class SnakePurchase
---@field _persistence SnakePersistence
---@field _commerce table
---@field _arena SnakePurchaseArena
---@field _mounted boolean
---@field _disposed boolean
---@field _send_receipt? fun(fields: table): boolean, string?
---@field _is_session_alive? fun(): boolean
---@field _show_time_s number
---@field _max_errors integer
---@field _max_tracked_receipts integer
---@field _time_s number
---@field _active table<string, table>
---@field _outbox table<string, SnakeReceiptOutboxItem>
---@field _accounts table<string, SnakeAccountPurchase>
---@field _errors table[]
local Purchase = {}
Purchase.__index = Purchase

---@param options table
---@return SnakePurchase
function Purchase.new(options)
  assert(type(options) == "table", "Purchase.new 需要 options 表")
  for _, k in ipairs({ "persistence", "commerce" }) do assert(options[k] ~= nil, "Purchase.new 缺少 " .. k) end
  assert(type(options.arena) == "table", "Purchase.new 缺少 arena")
  for _, n in ipairs({ "validate_purchase", "apply_purchase", "sync_account_context" }) do
    assert(type(options.arena[n]) == "function", "Purchase.new 缺少 arena." .. n)
  end
  local function pos_int(v, d) return math.type(v) == "integer" and v >= 1 and v or d end
  local show = options.show_time_s
  return setmetatable({
    _persistence = options.persistence, _commerce = options.commerce, _arena = options.arena,
    _mounted = false, _disposed = false, _send_receipt = options.send_receipt,
    _is_session_alive = options.is_session_alive,
    _show_time_s = type(show) == "number" and show > 0 and show or DEFAULT_SHOW_TIME_S,
    _max_errors = pos_int(options.max_errors, DEFAULT_MAX_ERRORS),
    _max_tracked_receipts = pos_int(options.max_tracked_receipts, DEFAULT_MAX_TRACKED),
    _time_s = 0, _active = {}, _outbox = {}, _accounts = {}, _errors = {},
  }, Purchase)
end

function Purchase:_assert_builder(builder, disposed_msg, builder_msg)
  assert(not self._disposed, disposed_msg)
  assert(type(builder) == "table" and type(builder.on_cleanup) == "function", builder_msg)
end

---@param builder SpokeEffectBuilder
---@return SnakePurchase
function Purchase:mount(builder)
  self:_assert_builder(builder, "Purchase 已释放，无法挂载", "Purchase:mount 需要有效的 EpochBuilder")
  if self._mounted then return self end
  self._mounted = true
  builder:on_cleanup(function()
    self._mounted = false
    for _, acct in pairs(self._accounts) do acct.queue = { items = {}, draining = false } end
  end)
  return self
end

-- 绑定在线玩家会话世代令牌：玩家离场时自动取消待决订单与该账号回执 Outbox。
---@param builder SpokeEffectBuilder
function Purchase:bind_player(aid, builder)
  self:_assert_builder(builder, "Purchase 已释放，无法挂载玩家会话", "Purchase:bind_player 需要有效的 EpochBuilder")
  local acct, token = self:_account(aid), {}
  acct.session_token = token
  builder:on_cleanup(function()
    if self._accounts[aid] == acct and acct.session_token == token then self:cancel_pending(aid) end
  end)
  return token
end

function Purchase:_account(aid)
  local acct = self._accounts[aid]
  if not acct then
    -- 弱键映射 player 对象：玩家离场后允许 GC 回收，且订单表本身不持有 player 引用。
    acct = {
      queue = { items = {}, draining = false }, retry = {}, processing = {}, timeout_slots = {},
      history = setmetatable({}, { __mode = "k" }),
      seen_prompted = { ids = {}, order = {} }, sent_receipts = { ids = {}, order = {} },
    }
    self._accounts[aid] = acct
  end
  return acct
end

function Purchase:_record_error(stage, aid, rid, err, order)
  local ok, desc = pcall(tostring, err)
  self._errors[#self._errors + 1] = {
    stage = stage, account_id = aid, request_id = rid, error = ok and desc or "unprintable_error",
    product = order and order.product or nil, raw_goods_id = order and order.raw_goods_id or nil,
  }
  while #self._errors > self._max_errors do table.remove(self._errors, 1) end
end

function Purchase:_fail_review(order, stage, reason, detail)
  order.phase, order.last_error = PHASE.MANUAL_REVIEW, reason
  self:_record_error(stage, order.account_id, order.request_id, detail or reason, order)
  return false, reason
end

function Purchase:_inactive()
  return self._disposed or (self._is_session_alive ~= nil and not self._is_session_alive())
end

function Purchase:_release(order)
  if self._active[order.account_id] == order then self._active[order.account_id] = nil end
end

-- 8 源去重判定，防重复开窗与跨状态并发冲突。
function Purchase:_claim_request_slot(aid, rid, product)
  local acct = self._accounts[aid]
  if (acct and (acct.seen_prompted.ids[rid] or acct.sent_receipts.ids[rid]
      or has_request(acct.retry, rid) or has_request(acct.processing, rid)))
    or self._outbox[aid .. "\0" .. rid] ~= nil or self._persistence:get_receipt(aid, rid) ~= nil
  then
    return "duplicate", nil
  end
  for _, hist in pairs(acct and acct.history or {}) do
    for _, cands in pairs(hist) do if has_request(cands, rid) then return "duplicate", nil end end
  end
  local ex = self._active[aid]
  if ex then return ex.request_id ~= rid and "conflict" or "duplicate", nil end
  acct = self:_account(aid)
  acct.session_token = acct.session_token or {}
  local order = {
    account_id = aid, request_id = rid, product = product, phase = PHASE.VALIDATING, session_token = acct.session_token,
  }
  self._active[aid] = order
  return "start", order
end

function Purchase:_confirm_prompt(order, claimed)
  local cands = order.candidates
  if not cands then return end
  local count = #cands
  for i = count, 1, -1 do
    if cands[i] == order then
      for j = 1, i - 1 do
        local prev = cands[j]
        prev.candidates = nil
        if prev.phase == PHASE.EXPIRED then
          self:_record_error("superseded_purchase", order.account_id, prev.request_id, "ambiguous_completion", prev)
        end
      end
      table.move(cands, i, count, 1)
      for tail = count - i + 2, count do cands[tail] = nil end
      if claimed then cands[1], order.candidates = { request_id = order.request_id }, nil end
      return
    end
  end
end

function Purchase:_remove_outbox_item(key)
  local item = self._outbox[key]
  if item == nil then return end
  local acct = item.timeout_slot and self._accounts[item.account_id] or nil
  if acct and acct.timeout_slots[item.timeout_slot] == key then acct.timeout_slots[item.timeout_slot] = nil end
  self._outbox[key] = nil
end

function Purchase:_send_outbox_item(key, item)
  local acct = self._accounts[item.account_id]
  if acct and acct.sent_receipts.ids[item.request_id] then
    self:_remove_outbox_item(key)
    return true
  end
  if item.retry_at_s == math.huge or not self._send_receipt then return false end
  item.retry_at_s = math.huge
  local called, sent, err = pcall(self._send_receipt, deep_copy(item.receipt))
  if self._outbox[key] ~= item then return false end
  if called and (sent == true or err == "invalid_player") then
    if sent == true and not item.is_timeout then
      track_bounded(self:_account(item.account_id).sent_receipts, item.request_id, self._max_tracked_receipts)
    end
    self:_remove_outbox_item(key)
    return sent == true
  end
  if not item.logged_error then
    self:_record_error("send_receipt", item.account_id, item.request_id,
      (called and err or sent) or "receipt_send_failed", { product = item.receipt.product or item.receipt.mode })
    item.logged_error = true
  end
  item.retry_at_s = self._time_s + item.retry_delay_s
  item.retry_delay_s = math.min(item.retry_delay_s * 2, RECEIPT_RETRY_MAX_S)
  return false
end

function Purchase:_emit_receipt(fields, is_timeout)
  if not fields or not self._send_receipt then return false end
  local aid, rid = fields.account_id, fields.request_id
  local key, acct = aid .. "\0" .. rid, self:_account(aid)
  if acct.sent_receipts.ids[rid] then
    self:_remove_outbox_item(key)
    return true
  end
  local ex = self._outbox[key]
  if ex and not ex.is_timeout then return self:_send_outbox_item(key, ex) end
  local slot = is_timeout and (fields.product or fields.mode) or nil
  if slot and acct.timeout_slots[slot] then self:_remove_outbox_item(acct.timeout_slots[slot]) end
  self:_remove_outbox_item(key)
  local item = {
    account_id = aid, request_id = rid, receipt = deep_copy(fields), is_timeout = is_timeout == true,
    timeout_slot = slot, retry_at_s = self._time_s, retry_delay_s = RECEIPT_RETRY_INITIAL_S,
    logged_error = ex ~= nil and ex.logged_error,
  }
  self._outbox[key] = item
  if slot then acct.timeout_slots[slot] = key end
  return self:_send_outbox_item(key, item)
end

-- 区块三：心跳超时推进、商品校验、开窗请求与扣费后提交/补偿闭环。
-- 心跳推进：空表 O(1) 零分配早退，满足千次零脏心跳分配基线。
function Purchase:advance(delta_seconds)
  local now = self._time_s + delta_seconds
  self._time_s = now
  if next(self._active) == nil and next(self._outbox) == nil then return end
  local expired, due = {}, {}
  for _, o in pairs(self._active) do
    if o.phase == PHASE.AWAITING_CHARGE and now >= o.deadline_s then
      o.phase, expired[#expired + 1] = PHASE.EXPIRED, o
      self:_release(o)
    end
  end
  for _, o in ipairs(expired) do
    local acct = self._accounts[o.account_id]
    if o.phase == PHASE.EXPIRED and acct and acct.session_token == o.session_token then
      o.timeout_notified = true
      self:_emit_receipt(build_failure_receipt(o.account_id, o.request_id, o.quote, RR.PURCHASE_TIMEOUT), true)
    end
  end
  for key, item in pairs(self._outbox) do if now >= item.retry_at_s then due[#due + 1] = key end end
  for _, key in ipairs(due) do
    local item = self._outbox[key]
    if item and now >= item.retry_at_s then self:_send_outbox_item(key, item) end
  end
end

function Purchase:_validate_goods(product, expected_price, currency, validating)
  local function bad(msg, reason, raw_err)
    self:_record_error("get_goods_info", nil, nil, msg)
    return nil, reason, raw_err
  end
  local function gone() return validating and self._active[validating.account_id] ~= validating end
  local raw_id = self._commerce.get_goods_id(product)
  if gone() then return nil end
  if not valid_string(raw_id) then return bad("missing goods mapping: " .. tostring(product), RR.NOT_FOUND) end
  local info, err = self._commerce.get_goods_info(raw_id)
  if gone() then return nil end
  if info == nil then return bad(raw_id .. ": " .. (err or "goods_not_found"), RR.NOT_FOUND, err) end
  if info.is_for_sale ~= true then return bad(raw_id .. ": not_for_sale", RR.NOT_FOR_SALE) end
  if info.raw_id ~= raw_id or info.currency ~= currency or info.price ~= expected_price then
    return bad(raw_id .. ": quote_mismatch", RR.CONFLICT)
  end
  return raw_id, nil
end

function Purchase:check_catalog()
  local unavailable = {}
  local function check(p, price, cur)
    local ok, raw_id = pcall(self._validate_goods, self, p, price, cur)
    if not ok then self:_record_error("get_goods_info", nil, nil, raw_id, { product = p }) end
    if not ok or raw_id == nil then unavailable[p] = true end
  end
  for _, p in pairs(Protocol.UPGRADES) do check(p, Config.PERMANENT_UPGRADES[p].PRICE_GOLD_BEANS, GOLD_BEANS) end
  for mode, spec in pairs(PAID_REVIVES) do check(mode, spec.price, spec.currency) end
  return unavailable
end

function Purchase:get_errors() return deep_copy(self._errors) end

function Purchase:_quote(aid, product)
  local spec = PAID_REVIVES[product]
  if spec == nil then return self._arena:validate_purchase(aid, product) end
  local eid = self._arena:validate_revive(aid)
  return {
    product = product, entity_id = eid, ok = eid ~= nil,
    reason = eid == nil and RR.INVALID_STATE or nil, cost = spec.price, currency = spec.currency,
  }
end

function Purchase:_prepare_prompt(order, player)
  local aid, quote = order.account_id, self:_quote(order.account_id, order.product)
  order.quote = deep_copy(quote)
  if self._persistence:get_status(aid) ~= Persistence.STATUS.LOADED then return false, "account_not_loaded" end
  if not quote or not quote.ok then return false, quote and quote.reason or RR.INVALID_STATE end
  local raw_id, g_reason, g_err = self:_validate_goods(order.product, quote.cost, quote.currency, order)
  if raw_id == nil then return false, g_reason, g_err end
  local acct = self:_account(aid)
  order.raw_goods_id, acct.history[player] = raw_id, acct.history[player] or {}
  local cands = acct.history[player][raw_id] or {}
  acct.history[player][raw_id], cands[#cands + 1] = cands, order
  order.candidates, order.phase, order.prompt_started = cands, PHASE.AWAITING_CHARGE, true
  order.deadline_s = self._time_s + self._show_time_s + PAYMENT_GRACE_S
  -- 已开窗请求独立计入 seen_prompted，避免被停售预检等终态失败回执挤出。
  track_bounded(acct.seen_prompted, order.request_id, self._max_tracked_receipts)
  return self._commerce.prompt_purchase(player, raw_id, self._show_time_s)
end

function Purchase:request_purchase(player, aid, msg)
  if not valid_string(aid) or type(msg) ~= "table" or not valid_string(msg.request_id) then
    return false, RR.INVALID_PAYLOAD
  end
  if self._disposed then return false, "not_mounted" end
  assert(self._mounted, "Purchase 尚未挂载")
  local rid, prod, prev = msg.request_id, msg.product or msg.mode, self._active[aid]
  local claimed, action, order = pcall(self._claim_request_slot, self, aid, rid, prod)
  if not claimed then
    local leaked = self._active[aid]
    if leaked and leaked ~= prev and leaked.request_id == rid then self:_release(leaked) end
    self:_record_error("precheck_purchase", aid, rid, action, leaked)
    return false, RR.INVALID_STATE
  end
  if action == "duplicate" then return true, RR.DUPLICATE end
  if action == "conflict" then
    local ok, cq = pcall(self._quote, self, aid, prod)
    self:_emit_receipt(build_failure_receipt(aid, rid, ok and cq or nil, RR.CONFLICT))
    return false, RR.CONFLICT
  end
  if not order then return false, RR.INVALID_STATE end
  local token, called, prepared, reason, detail = order.session_token, pcall(self._prepare_prompt, self, order, player)
  local acct = self._accounts[aid]
  -- 同世代超时仍须处理开窗结果与迟到付款；仅离场或释放撤销开窗协程归属。
  if not acct or acct.session_token ~= token or (not order.prompt_started and self._active[aid] ~= order) then
    return false
  end
  if not called or not prepared then
    local stage = order.prompt_started and "prompt_purchase" or "precheck_purchase"
    reason = called and (reason or "charge_failed") or RR.INVALID_STATE
    self:_record_error(stage, aid, rid, called and (detail or reason) or prepared, order)
    if order.phase == PHASE.VALIDATING or order.phase == PHASE.AWAITING_CHARGE or order.phase == PHASE.EXPIRED then
      self:_release(order)
      remove_item(order.candidates, order, false)
      order.phase, order.candidates = PHASE.FAILED, nil
      if not order.timeout_notified then
        local fb = order.quote or { product = prod, entity_id = Protocol.LIMITS.MIN_ENTITY_ID }
        self:_emit_receipt(build_failure_receipt(aid, rid, fb, reason))
      end
    end
    return false, reason
  end
  self:_confirm_prompt(order, false)
  local p = order.phase
  if p == PHASE.COMPLETED then return true, "completed" end
  if p == PHASE.MANUAL_REVIEW or p == PHASE.PERSIST_FAILED then return false, order.last_error or p end
  return true, "pending"
end

function Purchase:_persist_and_commit(order)
  order.last_error = nil
  local aid, rid, prod = order.account_id, order.request_id, order.product
  local spec = Config.PERMANENT_UPGRADES[prod]
  local function sync_ctx()
    local ctx = self._persistence:get_account_context(aid)
    if not ctx then return false, "account_context_unavailable" end
    return self._arena:sync_account_context(aid, ctx)
  end
  ---@type table?
  local outcome = nil
  local ok, _, err = self._persistence:update_account(aid, function(rec)
    outcome = nil
    local ex = rec.processed_requests[rid]
    if ex ~= nil then
      local same = type(ex) == "table" and ex.ok == true and ex.product == prod
        and ex.account_id == aid and ex.request_id == rid and ex.entity_id == order.quote.entity_id
      outcome = same and { receipt = deep_copy(ex) } or { reason = RR.CONFLICT, detail = "request_id_collision" }
      return nil
    end
    local lv = rec.permanent_levels[prod] or 0
    if lv >= spec.MAX_LEVELS then
      outcome = { reason = RR.MAX_LEVEL }
      return nil
    end
    rec.permanent_levels[prod] = lv + 1
    local receipt = {
      request_id = rid, entity_id = order.quote.entity_id, account_id = aid, product = prod, ok = true,
      level = lv + 1, max_level = spec.MAX_LEVELS, cost = spec.PRICE_GOLD_BEANS, currency = GOLD_BEANS, balance = 0,
    }
    rec.processed_requests[rid], rec.processed_request_order[#rec.processed_request_order + 1] = deep_copy(receipt), rid
    outcome = { receipt = receipt }
    return rec
  end)
  if self:_inactive() then return false, "not_mounted" end
  if not ok then
    order.phase, order.last_error = PHASE.PERSIST_FAILED, err or "persist_failed"
    self:_record_error("persist", aid, rid, order.last_error, order)
    return false, order.last_error
  end
  if not outcome then return self:_fail_review(order, "persist", "missing_persist_outcome") end
  if outcome.reason then return self:_fail_review(order, "persist_rejected", outcome.reason, outcome.detail) end
  local receipt = outcome.receipt
  if not receipt then return self:_fail_review(order, "persist", "missing_persist_receipt") end
  local cq, free = self._arena:validate_purchase(aid, prod), is_state_free(prod)
  local in_core = cq and cq.level and receipt.level and cq.level >= receipt.level
  if not in_core and (not free or (cq and cq.ok)) then
    local valid_target = free or (cq and cq.ok and cq.entity_id == order.quote.entity_id)
    local applied = valid_target and self._arena:apply_purchase(aid, prod, rid) or nil
    if not applied or applied.ok ~= true then
      local reason = valid_target and (applied and applied.reason or "apply_failed") or RR.INVALID_STATE
      self:_fail_review(order, "apply_core", reason)
      -- 核心应用失败时补偿已提交的等级写入；平台侧扣费仍需人工复核。
      local rb_ok, _, rb_err = self._persistence:update_account(aid, function(rec)
        local stored = rec.processed_requests[rid]
        if not stored then return nil end
        local lv = math.tointeger(rec.permanent_levels[prod]) or 0
        if math.tointeger(stored.level) and lv > 0 then rec.permanent_levels[prod] = lv - 1 end
        rec.processed_requests[rid] = nil
        remove_item(rec.processed_request_order, rid, false)
        return rec
      end)
      local synced, sync_err = false, nil
      if rb_ok then synced, sync_err = sync_ctx() end
      if not rb_ok or not synced then
        self:_record_error("apply_rollback", aid, rid, rb_ok and sync_err or (rb_err or "rollback_failed"), order)
      end
      return false, reason
    end
    receipt.revive_remaining_ticks = applied.revive_remaining_ticks
  else
    receipt.revive_remaining_ticks = cq and cq.revive_remaining_ticks or nil
  end
  local synced, sync_err = sync_ctx()
  if not synced then return self:_fail_review(order, "sync_context", sync_err) end
  order.phase = PHASE.COMPLETED
  self:_emit_receipt(receipt)
  return true, "completed"
end

function Purchase:_complete(order)
  local aid, prod = order.account_id, order.product
  local goods_id, g_reason = self:_validate_goods(prod, order.quote.cost, order.quote.currency)
  if self:_inactive() then return false, "not_mounted" end
  local quote = self:_quote(aid, prod)
  if goods_id ~= order.raw_goods_id or not quote
    or (not is_state_free(prod) and (not quote.ok or quote.entity_id ~= order.quote.entity_id))
  then
    return self:_fail_review(order, "post_charge_invalid", g_reason or (quote and quote.reason) or RR.INVALID_STATE)
  end
  if PAID_REVIVES[prod] then
    local res = self._arena:apply_paid_revive(aid, prod, order.request_id)
    if not res or not res.ok then
      return self:_fail_review(order, "apply_core", res and res.reason or RR.INVALID_STATE)
    end
    order.phase = PHASE.COMPLETED
    self:_emit_receipt(res)
    return true, "completed"
  end
  quote.entity_id, order.quote = quote.entity_id or order.quote.entity_id, quote
  return self:_persist_and_commit(order)
end

function Purchase:_enqueue_work(aid, order, retry)
  local acct = self:_account(aid)
  order.phase = PHASE.PERSISTING
  if not has_request(acct.processing, order.request_id) then acct.processing[#acct.processing + 1] = order end
  local queue, item = acct.queue, { order = order, retry = retry, done = false, ok = false, err = nil }
  queue.items[#queue.items + 1] = item
  if queue.draining or self._disposed then return item end
  queue.draining = true
  while not self:_inactive() and #queue.items > 0 do
    local cur = table.remove(queue.items, 1)
    local ord = cur.order
    local called, ok, err = pcall(cur.retry and self._persist_and_commit or self._complete, self, ord)
    if self:_inactive() then
      remove_item(acct.processing, ord, true)
      cur.ok, cur.err, cur.done = false, "not_mounted", true
      break
    end
    self:_release(ord)
    if not called then
      if ord.phase ~= PHASE.COMPLETED then ord.phase, ord.last_error = PHASE.MANUAL_REVIEW, PHASE.MANUAL_REVIEW end
      self:_record_error("process_purchase", aid, ord.request_id, ok, ord)
      ok, err = false, PHASE.MANUAL_REVIEW
    end
    if ord.phase == PHASE.PERSIST_FAILED then
      if not has_request(acct.retry, ord.request_id) then acct.retry[#acct.retry + 1] = ord end
    elseif ord.phase == PHASE.MANUAL_REVIEW then
      self:_emit_receipt(build_failure_receipt(aid, ord.request_id, ord.quote, ord.last_error or err))
    end
    remove_item(acct.processing, ord, true)
    cur.ok, cur.err, cur.done = ok == true, err, true
  end
  queue.draining = false
  if self:_inactive() then
    for _, dropped in ipairs(queue.items) do remove_item(acct.processing, dropped.order, true) end
    queue.items = {}
  end
  return item
end

-- SE GoodsPurchaseCompleted(goodsId, goodsNum, player) 无订单号，按玩家弱键历史末项认领。
function Purchase:on_purchase_completed(aid, raw_goods_id, goods_num, player)
  if self._disposed then return false, "not_mounted" end
  local acct = self._accounts[aid]
  local cands = acct and acct.history[player] and acct.history[player][raw_goods_id] or nil
  local order = cands and cands[#cands] or nil
  if not order then
    self:_record_error("unexpected_completion", aid, nil, tostring(raw_goods_id))
    return false, "no_pending_purchase"
  end
  if math.type(goods_num) ~= "integer" or goods_num ~= 1 then
    self:_record_error("invalid_goods_num", aid, order.request_id, tostring(goods_num))
    return false, "invalid_goods_num"
  end
  if order.phase ~= PHASE.AWAITING_CHARGE and order.phase ~= PHASE.EXPIRED then
    local key = aid .. "\0" .. order.request_id
    local item = self._outbox[key]
    if item and not item.is_timeout then self:_send_outbox_item(key, item) end
    return true, RR.DUPLICATE
  end
  assert(self._mounted, "Purchase 尚未挂载")
  self:_confirm_prompt(order, true)
  local item = self:_enqueue_work(aid, order, false)
  if item.done then return item.ok == true, item.err end
  return not self._disposed, self._disposed and "not_mounted" or "pending"
end

function Purchase:retry_pending(aid)
  if self._disposed then return false, "not_mounted" end
  local acct = self._accounts[aid]
  if not acct or #acct.retry == 0 then return false, "no_pending_purchase" end
  assert(self._mounted, "Purchase 尚未挂载")
  if #acct.processing > 0 or acct.queue.draining or #acct.queue.items > 0 then return false, "pending_not_retryable" end
  local item = self:_enqueue_work(aid, table.remove(acct.retry, 1), true)
  if item.done then return item.ok == true, item.err end
  return false, "pending_not_retryable"
end

function Purchase:cancel_pending(aid)
  local acct = self._accounts[aid]
  if acct then acct.session_token = nil end
  for key, item in pairs(self._outbox) do if item.account_id == aid then self:_remove_outbox_item(key) end end
  local order = self._active[aid]
  if not order or (order.phase ~= PHASE.AWAITING_CHARGE and order.phase ~= PHASE.VALIDATING) then return false end
  order.phase = PHASE.EXPIRED
  self:_release(order)
  return true
end

function Purchase:dispose()
  self._disposed, self._mounted, self._send_receipt = true, false, nil
  self._active, self._outbox, self._accounts = {}, {}, {}
end

return Purchase
