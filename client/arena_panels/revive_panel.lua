-- 复活等待与 ReviveShop 面板：14588 全屏遮罩 + 31003 明亮底板 + 11081 奶白子卡，全部节点在 Init 经注入工厂创建。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Spoke = require("common.packages.spoke.api")
local Tokens = require("client.arena_panels.ui_tokens")
local Layout = require("client.arena_panels.ui_layout")
local PanelBase = require("client.arena_panels.panel_base")

local Config = Kernel.Config
local TICK_RATE, REVIVE, UPGRADES = Config.TICK_RATE, Config.REVIVE, Config.PERMANENT_UPGRADES
local MAX_WAIT_TENTHS = math.tointeger(REVIVE.WAIT_MAX_S * 10) or 600
local REVIVE_MODES, UPGRADE_IDS = Protocol.REVIVE_MODES, Protocol.UPGRADES
local REASONS, MSG_TYPES = Protocol.REJECTION_REASONS, Protocol.MESSAGE_TYPES
local TIME_CARD, PURCHASE_TIMEOUT = UPGRADE_IDS.REVIVE_TIME_CARD, REASONS.PURCHASE_TIMEOUT
local MAX_TRACKED_REQUESTS = Protocol.LIMITS.MAX_TRACKED_REQUESTS

local expect, place, s4, font, max1 = PanelBase.expect, PanelBase.place, PanelBase.s4, PanelBase.font, PanelBase.max1
local round4, pair_text, set_visible_list = Layout.Util.round4, PanelBase.pair_text, PanelBase.set_visible_list

local REQUIRED_METHODS = { "create_container", "create_label", "create_image", "create_button" }
local EMPTY_TEXT, GOLD_BEAN_UNIT, PARADISE_COIN_UNIT = "", " 金豆", " 乐园币"
local STATUS_PENDING, STATUS_READY, STATUS_UNAVAILABLE, STATUS_BUY = "待确认", "可复活", "不可用", "购买"
local STATUS_MAX_LEVEL, STATUS_PURCHASE_OK, STATUS_REVIVE_OK = "已满级", "购买成功", "复活成功"
local STATUS_PURCHASE_FAILED, STATUS_REVIVE_FAILED = "购买失败", "复活失败"
-- 三种复活方式的效果说明分别展示在各自区域（对齐 docs/design/gameplay-spec.md 第 5.4 节）。
local COUNTDOWN_EFFECT_TEXT = "倒计时结束自动复活，重置本局成长属性，仅保留商城永久强化"

-- 免费复活倒计时结束自动触发，不再作为界面选项卡片展示。
local MODE_ROWS = {
  { id = REVIVE_MODES.PARADISE_COIN, label = "乐园币复活",
    price_text = pair_text("p", REVIVE.PARADISE_COIN_REVIVE_PRICE, PARADISE_COIN_UNIT, ""),
    effect_text = "立即复活，重置本局成长属性，仅保留商城永久强化" },
  { id = REVIVE_MODES.KEEP_REVIVE, label = "保级复活",
    price_text = pair_text("p", REVIVE.KEEP_REVIVE_PRICE_GOLD_BEANS, GOLD_BEAN_UNIT, ""),
    effect_text = "跳过倒计时立即复活，保留阵亡前全部状态" },
}
local SHOP_ROWS = {
  { id = UPGRADE_IDS.SNAKE_BODY, label = "永久蛇身", effect_text = "出生蛇身 +1 节", cfg = UPGRADES.SNAKE_BODY },
  { id = UPGRADE_IDS.SIZE, label = "永久变大", effect_text = "体型间距 +10%", cfg = UPGRADES.SIZE },
  { id = UPGRADE_IDS.SPEED, label = "永久加速", effect_text = "出生速度 +10%", cfg = UPGRADES.SPEED },
  { id = UPGRADE_IDS.MAGNET, label = "永久吸力", effect_text = "吸收半径 +0.5m", cfg = UPGRADES.MAGNET },
  { id = TIME_CARD, label = "减时卡", effect_text = "复活等待 -5s", cfg = UPGRADES.REVIVE_TIME_CARD },
}
for _, row in ipairs(SHOP_ROWS) do
  pair_text("p", row.cfg.PRICE_GOLD_BEANS, GOLD_BEAN_UNIT, "")
  for lv = 0, row.cfg.MAX_LEVELS do pair_text("l", lv, row.cfg.MAX_LEVELS, "/") end
end

local REASON_LABELS = {
  [REASONS.INVALID_STATE] = "当前状态不可操作", [REASONS.INSUFFICIENT_FUNDS] = "余额不足",
  [REASONS.MAX_LEVEL] = "已满级", [REASONS.NOT_FOUND] = "商品不存在",
  [REASONS.NOT_FOR_SALE] = "商品未在售", [REASONS.DUPLICATE] = "请勿重复提交",
  [REASONS.RATE_LIMITED] = "操作过快", [REASONS.CONFLICT] = "请求冲突",
  [REASONS.INVALID_PAYLOAD] = "请求参数无效", [REASONS.STALE_SEQUENCE] = "请求已过期",
  [REASONS.EXPIRED] = "请求已超时", [PURCHASE_TIMEOUT] = "付款已超时",
}
local PURCHASE_FAIL_TEXT, REVIVE_FAIL_TEXT = {}, {}
for reason, label in pairs(REASON_LABELS) do
  PURCHASE_FAIL_TEXT[reason] = STATUS_PURCHASE_FAILED .. ": " .. label
  REVIVE_FAIL_TEXT[reason] = STATUS_REVIVE_FAILED .. ": " .. label
end

---@class ClientRevivePanel: ClientPanelRuntime
---@field _m table
---@field _revision SpokeState
---@field _mode_visible SpokeState
local RevivePanel = {}
RevivePanel.__index = RevivePanel
PanelBase.bind_runtime(RevivePanel)

local function set_countdown(b, ticks)
  local rem = (ticks or 0) > 0 and ticks or 0
  b.remaining_ticks, b.countdown_text = rem, PanelBase.ticks_text(rem, TICK_RATE, MAX_WAIT_TENTHS)
end

local function sync_summary(panel, compare)
  local m = panel._m
  local out, b, n = compare and m.after_sum or m.before_sum, m.backing, 6
  out[1], out[2], out[3], out[4], out[5], out[6] = b.visible, b.countdown_text, b.feedback_text,
    b.remaining_ticks, b.total_ticks, b.session_revive_count
  for i = 1, #MODE_ROWS do
    local e = m.modes[MODE_ROWS[i].id]
    out[n + 1], out[n + 2], out[n + 3], n = e.available, e.enabled, e.status_text, n + 3
  end
  for i = 1, #SHOP_ROWS do
    local e = m.shops[SHOP_ROWS[i].id]
    out[n + 1], out[n + 2], out[n + 3], out[n + 4], out[n + 5], out[n + 6], n =
      e.level, e.price_text, e.level_text, e.status_text, e.enabled, e.unavailable, n + 6
  end
  out.count = n
  if not compare then return end
  for i = 1, m.before_sum.count or 0 do
    if m.before_sum[i] ~= out[i] then
      PanelBase.bump(panel._revision)
      return
    end
  end
end

local function refresh_shop_one(m, id)
  local e = m.shops[id]
  local pending, at_max = m.pending_purchases[id] ~= nil, e.at_max_level
  e.pending, e.grayed = pending, at_max
  e.enabled = m.backing.visible and not at_max and not pending and not e.unavailable
  e.status_text = at_max and STATUS_MAX_LEVEL
    or (pending and STATUS_PENDING or (e.enabled and STATUS_BUY or STATUS_UNAVAILABLE))
end

local function refresh_modes(m)
  local vis, pm = m.backing.visible, m.pending_revive and m.pending_revive.key
  for i = 1, #MODE_ROWS do
    local id = MODE_ROWS[i].id
    local e, allowed, pending = m.modes[id], vis and m.allowed[id] == true, pm == id
    e.available, e.pending, e.enabled = allowed, pending, allowed and pm == nil
    e.status_text = pending and STATUS_PENDING or (allowed and STATUS_READY or STATUS_UNAVAILABLE)
  end
end

local function reset_waiting(m, refresh_all_flag)
  m.backing.visible, m.backing.total_ticks = false, 0
  set_countdown(m.backing, 0)
  for i = 1, #MODE_ROWS do m.allowed[MODE_ROWS[i].id] = false end
  if refresh_all_flag then
    for i = 1, #SHOP_ROWS do refresh_shop_one(m, SHOP_ROWS[i].id) end
    refresh_modes(m)
  end
end

local function defer_req(m, req)
  m.deferred[#m.deferred + 1] = req
  if #m.deferred > MAX_TRACKED_REQUESTS then table.remove(m.deferred, 1) end
end

local function clear_pending(m, include_revive)
  for i = 1, #SHOP_ROWS do
    local id = SHOP_ROWS[i].id
    if m.pending_purchases[id] ~= nil then
      defer_req(m, m.pending_purchases[id])
      m.pending_purchases[id] = nil
    end
  end
  if include_revive then
    m.waiting, m.remaining_tick = false, nil
    if m.pending_revive ~= nil then
      defer_req(m, m.pending_revive)
      m.pending_revive = nil
    end
  end
end

---@param factory ClientPanelFactory
---@param options table?
---@return ClientRevivePanel
function RevivePanel.new(factory, options)
  local modes, mode_v, mode_list, allowed, shops, shop_v, shop_list = {}, {}, {}, {}, {}, {}, {}
  for i, r in ipairs(MODE_ROWS) do
    local e = {
      id = r.id, label = r.label, price_text = r.price_text, effect_text = r.effect_text,
      available = false, pending = false, enabled = false, status_text = STATUS_UNAVAILABLE,
    }
    modes[r.id], mode_v[r.id], allowed[r.id] = e, PanelBase.readonly(e), false
    mode_list[i] = mode_v[r.id]
  end
  for i, r in ipairs(SHOP_ROWS) do
    local cfg = r.cfg
    local e = {
      id = r.id, label = r.label, effect_text = r.effect_text, level = 0, max_level = cfg.MAX_LEVELS,
      level_text = pair_text("l", 0, cfg.MAX_LEVELS, "/"), price_gold_beans = cfg.PRICE_GOLD_BEANS,
      price_text = pair_text("p", cfg.PRICE_GOLD_BEANS, GOLD_BEAN_UNIT, ""), at_max_level = false,
      unavailable = false, pending = false, enabled = false, grayed = false, status_text = STATUS_UNAVAILABLE,
    }
    shops[r.id], shop_v[r.id] = e, PanelBase.readonly(e)
    shop_list[i] = shop_v[r.id]
  end
  local backing = {
    visible = false, session_revive_count = 0, remaining_ticks = 0, total_ticks = 0,
    countdown_text = PanelBase.ticks_text(0, TICK_RATE, MAX_WAIT_TENTHS),
    countdown_effect_text = COUNTDOWN_EFFECT_TEXT, feedback_text = EMPTY_TEXT,
    modes = PanelBase.readonly(mode_list), modes_by_id = PanelBase.readonly(mode_v),
    shop = PanelBase.readonly(shop_list), shop_by_id = PanelBase.readonly(shop_v),
  }
  local o = type(options) == "table" and options or nil
  return PanelBase.base(factory, "RevivePanel", REQUIRED_METHODS, {
    _m = {
      backing = backing, modes = modes, allowed = allowed, shops = shops,
      pending_purchases = {}, deferred = {}, episode = 0, waiting = false, req_order = 0, fb_order = 0,
      shop_ticks = {}, before_sum = {}, after_sum = {}, vis = {}, mode_rows = {}, shop_rows = {},
      on_revive = o and o.on_revive or nil, on_purchase = o and o.on_purchase or nil,
    },
    _view = PanelBase.readonly(backing), _revision = Spoke.State.new(0), _mode_visible = Spoke.State.new(),
  }, RevivePanel)
end

---@return ClientRevivePanel
function RevivePanel:Init()
  if not PanelBase.begin_init(self) then return self end
  local m, C, F, Z = self._m, Tokens.COLOR, Tokens.FONT_SIZE, Tokens.Z
  local vis = m.vis

  local function lbl(name, parent, col, bold, sz, align, text, empty_init)
    return PanelBase.create_label(self, name, parent, col, bold, sz, align,
      Z.MODAL_LABEL, text, "slot", vis, empty_init and EMPTY_TEXT or nil)
  end

  local function card(name, parent)
    local opts = PanelBase.card_opts(parent, C.CARD_CREAM, Z.MODAL_CARD, Tokens.STRETCH.SUB_CARD, Tokens.OPACITY.SOLID)
    return PanelBase.create_image(self, name, opts, "slot", vis)
  end

  local function mk_btn(name, parent, color, tc, init_t, opt_t, map_key, id, cb_key)
    local btn = PanelBase.create_button(self, name, {
      parent = parent, image = Tokens.ASSET.ROUND_RECT, color = color, disable_color = C.BTN_DISABLED,
      text_color = tc, text = opt_t, font_size = F.HEADING, stretch = Tokens.STRETCH.BUTTON,
      z_order = Z.MODAL_CONTENT, disabled = true,
    }, init_t, "slot", true, vis)
    if btn.on_click ~= nil then
      btn:on_click(function()
        local e, cb = self._view[map_key][id], m[cb_key]
        if not self._disposed and self._mode_visible:now() ~= false and e ~= nil and e.enabled and cb ~= nil then
          cb(id)
        end
      end)
    end
    return btn
  end
  m.root = PanelBase.create_container(self, "revive_root", { z_order = Z.MODAL_MASK }, "slot", vis)
  m.mask, m.bg = PanelBase.modal_shell(self, "revive", m.root, "slot", vis)
  local bg = m.bg
  m.cd_card = card("revive_countdown_card", bg)
  m.cd_cap = lbl("revive_countdown_caption", m.cd_card, C.TEXT_DARK, true, F.TITLE, "left", "复活倒计时")
  m.cd_val = lbl("revive_countdown_value", m.cd_card, C.TEXT_GOLD, true, F.TITLE, "left", nil, true)
  m.cd_eff = lbl("revive_countdown_effect", m.cd_card, C.TEXT_DARK, false, F.SUBTITLE, "left", COUNTDOWN_EFFECT_TEXT)
  for i, row in ipairs(MODE_ROWS) do
    local id = row.id
    local p = "revive_mode_" .. id
    local mcard = card(p .. "_card", bg)
    m.mode_rows[i] = {
      card = mcard,
      button = mk_btn(p .. "_button", mcard, C.BTN_GOLD, C.BTN_GOLD_TEXT, row.label, nil,
        "modes_by_id", id, "on_revive"),
      label = lbl(p .. "_label", mcard, C.TEXT_DARK, true, F.TITLE, "center", row.label),
      price = lbl(p .. "_price", mcard, C.TEXT_GOLD, false, F.SUBTITLE, "center", row.price_text),
      effect = lbl(p .. "_effect", mcard, C.TEXT_DARK, false, F.SUBTITLE, "center", row.effect_text),
      status = lbl(p .. "_status", mcard, C.TEXT_SUB, false, F.SUBTITLE, "center", nil, true),
    }
  end
  m.shop_title = lbl("revive_shop_title", bg, C.TEXT_DARK, true, F.TITLE, "left", "复活商城")
  m.shop_card = card("revive_shop_card", bg)
  for i, row in ipairs(SHOP_ROWS) do
    local id = row.id
    local p = "revive_shop_" .. id
    m.shop_rows[i] = {
      button = mk_btn(p .. "_button", m.shop_card, C.BTN_BLUE, C.BTN_BLUE_TEXT, nil, STATUS_BUY,
        "shop_by_id", id, "on_purchase"),
      name = lbl(p .. "_name", m.shop_card, C.TEXT_DARK, true, F.HEADING, "left", row.label),
      price = lbl(p .. "_price", m.shop_card, C.TEXT_GOLD, false, F.HEADING, "left", nil, true),
      level = lbl(p .. "_level", m.shop_card, C.TEXT_DARK, false, F.HEADING, "left", nil, true),
      status = lbl(p .. "_status", m.shop_card, C.TEXT_SUB, false, F.HEADING, "left", row.effect_text),
    }
  end
  m.fb_text = lbl("revive_feedback_text", bg, C.TEXT_DARK, false, F.HEADING, "center", nil, true)
  self._initialized = true
  return self
end

local function layout_nodes(self, sw, sh)
  Layout.compute_into(sw, sh, self._frame)
  local f, m = self._frame, self._m
  local scale = f.scale
  -- 全屏复活底板铺满视口，内部内容区落入 CoreGui 与安全区之内。
  place(self, m.root, 0, 0, sw, sh, nil, sh)
  place(self, m.mask, 0, 0, sw, sh)
  place(self, m.bg, 0, 0, sw, sh)
  -- 复活界面字号整体上调两档受控字阶（4px 栅格：24->32、20->28、16->24）。
  local tf, bf = font(Tokens.FONT_SIZE.TITLE, scale), font(Tokens.FONT_SIZE.HEADING, scale)
  local cf, cx, iw = font(Tokens.FONT_SIZE.SUBTITLE, scale), f.margin, max1(f.modal_avail_width)
  local g_sm, g_md, g_lg = s4(8, scale, 8), s4(12, scale, 8), s4(16, scale, 8)
  local cg, ig, fbh = s4(4, scale, 4), s4(8, scale, 4), s4(32, scale, bf + 4)
  local h36, h28, h44 = s4(36, scale, tf + 4), s4(28, scale, cf + 4), math.max(36, round4(44 * scale), bf + 12)
  local sch, cd_ch = g_md * 2 + #SHOP_ROWS * h44 + (#SHOP_ROWS - 1) * cg, g_md * 2 + h36 + cg + h28
  local mch = math.max(round4(224 * scale), g_md * 2 + h36 + h28 * 3 + h44 + cg * 4)
  local ch, top = h36 + g_sm + sch + g_lg + cd_ch + g_md + mch + g_sm + fbh, f.modal_top
  if f.modal_avail_height > ch then
    top = top + math.floor((f.modal_avail_height - ch) * 0.5)
  elseif sh > ch then
    top = math.floor((sh - ch) * 0.5)
  end
  -- 复活商城在上，复活区域（倒计时自动复活区 + 付费复活选项卡）在下。
  local scy, cdy = top + h36 + g_sm, top + h36 + g_sm + sch + g_lg
  local mode_y, srw = cdy + cd_ch + g_md, max1(iw - g_md * 2)
  place(self, m.shop_title, cx, top, iw, h36, tf)
  place(self, m.shop_card, cx, scy, iw, sch)
  local sbw = math.min(math.floor(srw), math.max(64, math.floor(round4(220 * scale))))
  local rem = math.max(4.0, srw - sbw - ig * 4)
  local nw, pw, lw = math.floor(rem * 0.28), math.floor(rem * 0.22), math.floor(rem * 0.18)
  local px, lx, sx = g_md + nw + ig, g_md + nw + pw + ig * 2, g_md + nw + pw + lw + ig * 3
  for i = 1, #m.shop_rows do
    local row, ry = m.shop_rows[i], g_md + (i - 1) * (h44 + cg)
    place(self, row.name, g_md, ry, nw, h44, bf)
    place(self, row.price, px, ry, pw, h44, bf)
    place(self, row.level, lx, ry, lw, h44, bf)
    place(self, row.status, sx, ry, rem - nw - pw - lw, h44, bf)
    place(self, row.button, g_md + srw - sbw, ry, sbw, h44, bf)
  end
  place(self, m.cd_card, cx, cdy, iw, cd_ch)
  local cinw = max1(math.floor(iw) - math.floor(g_md * 2))
  local ccw = math.floor(math.min(round4(208 * scale), cinw))
  local cvw = math.floor(math.min(round4(120 * scale), max1(cinw - ccw - ig)))
  place(self, m.cd_cap, g_md, g_md, ccw, h36, tf)
  place(self, m.cd_val, g_md + ccw + ig, g_md, cvw, h36, tf)
  place(self, m.cd_eff, g_md, g_md + h36 + cg, cinw, h28, cf)

  local mn = #m.mode_rows
  local mw = max1(math.floor((iw - g_md * (mn - 1)) / mn))
  local miw, py = max1(mw - g_md * 2), g_md + h36 + cg
  local ey, sy, by = py + h28 + cg, py + (h28 + cg) * 2, py + (h28 + cg) * 3
  for i = 1, mn do
    local row = m.mode_rows[i]
    place(self, row.card, cx + (i - 1) * (mw + g_md), mode_y, mw, mch)
    place(self, row.label, g_md, g_md, miw, h36, tf)
    place(self, row.price, g_md, py, miw, h28, cf)
    place(self, row.effect, g_md, ey, miw, h28, cf)
    place(self, row.status, g_md, sy, miw, h28, cf)
    place(self, row.button, g_md, by, miw, h44, bf)
  end
  place(self, m.fb_text, cx, mode_y + mch + g_sm, iw, fbh, bf)
end

local function project(panel, width, height, visible)
  local view, m = panel._view, panel._m
  if width == nil then
    width, height = panel._width:now(), panel._height:now()
    visible = panel._mode_visible:now() ~= false and view.visible == true
  end
  PanelBase.apply_layout(panel, width, height, layout_nodes)
  set_visible_list(panel, m.vis, visible)
  expect(panel, m.cd_val, "set_text", view.countdown_text)
  local fb = (not view.visible and view.feedback_text ~= STATUS_REVIVE_OK) and EMPTY_TEXT or view.feedback_text
  expect(panel, m.fb_text, "set_text", fb)
  for i, row in ipairs(m.mode_rows) do
    local e = view.modes[i]
    expect(panel, row.status, "set_text", e.status_text)
    if row.button.set_disabled ~= nil then expect(panel, row.button, "set_disabled", not visible or not e.enabled) end
  end
  for i, row in ipairs(m.shop_rows) do
    local e = view.shop[i]
    expect(panel, row.price, "set_text", e.price_text)
    expect(panel, row.level, "set_text", e.level_text)
    expect(panel, row.button, "set_text", e.status_text)
    if row.button.set_disabled ~= nil then expect(panel, row.button, "set_disabled", not visible or not e.enabled) end
  end
end

---@param source table?
---@return table
function RevivePanel:Update(source)
  PanelBase.assert_init(self, "RevivePanel")
  if self._disposed then return self._view end
  local m = self._m
  local b = m.backing
  sync_summary(self, false)
  local has_src = type(source) == "table"
  local tick = has_src and (type(source.latest_tick) == "number" and source.latest_tick
    or (type(source.tick) == "number" and source.tick or nil)) or nil
  if tick ~= nil then m.last_tick = tick end
  local lp, was_vis = has_src and source.local_player or nil, b.visible
  local revive_prot = m.revive_tick ~= nil and (tick == nil or tick <= m.revive_tick)
  if type(lp) ~= "table" then
    if not revive_prot then
      m.revive_tick, b.session_revive_count = nil, 0
      if was_vis then b.feedback_text = EMPTY_TEXT end
      reset_waiting(m, true)
      sync_summary(self, true)
    end
    PanelBase.sync(self, project)
    return self._view
  end
  if not revive_prot then
    m.revive_tick = nil
    local revive, rc = lp.revive, lp.session_revive_count
    if type(revive) == "table" then
      if not m.waiting or (rc ~= nil and m.session_rc ~= nil and rc ~= m.session_rc) then
        clear_pending(m, true)
        m.episode, m.waiting, b.feedback_text = m.episode + 1, true, EMPTY_TEXT
      end
      b.visible, b.total_ticks = true, revive.total_ticks or 0
      if m.remaining_tick == nil or (tick ~= nil and tick > m.remaining_tick) then
        m.remaining_tick = nil
        set_countdown(b, revive.remaining_ticks or 0)
      end
      local modes = type(revive.available_modes) == "table" and revive.available_modes or nil
      for i = 1, #MODE_ROWS do
        local id, found = MODE_ROWS[i].id, false
        if modes ~= nil then
          for k = 1, #modes do
            if modes[k] == id then
              found = true
              break
            end
          end
        end
        m.allowed[id] = found
      end
    else
      clear_pending(m, true)
      reset_waiting(m, false)
    end
    m.session_rc, b.session_revive_count = rc, rc or 0
  end

  local shop, upgrades = lp.shop, lp.upgrades
  for i = 1, #SHOP_ROWS do
    local row = SHOP_ROWS[i]
    local id, cfg = row.id, row.cfg
    local e, st = m.shops[id], m.shop_ticks[id]
    if st == nil or (tick ~= nil and tick > st) then
      m.shop_ticks[id] = nil
      local item = type(shop) == "table" and shop[id] or nil
      local has = type(item) == "table"
      local lv = has and (item.level or 0) or (type(upgrades) == "table" and (upgrades[id] or 0) or 0)
      local mlv = has and (item.max_level or cfg.MAX_LEVELS) or cfg.MAX_LEVELS
      local price = has and (item.price_gold_beans or cfg.PRICE_GOLD_BEANS) or cfg.PRICE_GOLD_BEANS
      e.level, e.max_level, e.price_gold_beans = lv, mlv, price
      e.level_text, e.price_text = pair_text("l", lv, mlv, "/"), pair_text("p", price, GOLD_BEAN_UNIT, "")
      e.at_max_level, e.unavailable = (has and item.at_max_level == true) or lv >= mlv, has and item.unavailable == true
    end
    refresh_shop_one(m, id)
  end
  refresh_modes(m)
  if was_vis and not b.visible then b.feedback_text = EMPTY_TEXT end
  sync_summary(self, true)
  PanelBase.sync(self, project)
  return self._view
end

local function commit(panel)
  PanelBase.bump(panel._revision)
  PanelBase.sync(panel, project)
  return true
end

local function begin_action(panel, is_revive, key, rid)
  PanelBase.assert_init(panel, "RevivePanel")
  local m = panel._m
  local ok = not panel._disposed and m.backing.visible and type(rid) == "string" and #rid > 0
  if not ok or (is_revive and m.pending_revive ~= nil) then return false end
  local e = (is_revive and m.modes or m.shops)[key]
  if e == nil or (is_revive and not e.available) or (not is_revive and not e.enabled) then return false end
  m.req_order = m.req_order + 1
  local req = { id = rid, key = key, is_revive = is_revive, episode = m.episode, order = m.req_order }
  if is_revive then
    m.pending_revive = req
    refresh_modes(m)
  else
    m.pending_purchases[key] = req
    refresh_shop_one(m, key)
  end
  return commit(panel)
end

---@param product string
---@param request_id string
---@return boolean
function RevivePanel:begin_purchase(product, request_id) return begin_action(self, false, product, request_id) end

---@param mode string
---@param request_id string
---@return boolean
function RevivePanel:begin_revive(mode, request_id) return begin_action(self, true, mode, request_id) end

local function set_fb(m, req, text)
  if req.order >= m.fb_order then m.fb_order, m.backing.feedback_text = req.order, text end
end

local function take_receipt(panel, receipt, is_revive, key_field)
  PanelBase.assert_init(panel, "RevivePanel")
  if panel._disposed or type(receipt) ~= "table" then return nil, nil end
  local key, rid = receipt[key_field], receipt.request_id
  if key == nil or type(rid) ~= "string" or #rid == 0 then return nil, nil end
  local m, timeout = panel._m, receipt.ok == false and receipt.reason == PURCHASE_TIMEOUT
  if (is_revive and m.modes or m.shops)[key] == nil then return nil, nil end
  local req = m.pending_purchases[key]
  if is_revive then req = m.pending_revive end
  if req ~= nil and req.key == key and req.id == rid then
    if is_revive then
      m.pending_revive = nil
      refresh_modes(m)
    else
      m.pending_purchases[key] = nil
    end
    if timeout then
      req.timed_out = true
      defer_req(m, req)
    end
    return req, key
  end
  for idx = #m.deferred, 1, -1 do
    local item = m.deferred[idx]
    if item.is_revive == is_revive and item.key == key and item.id == rid then
      if timeout then
        if item.timed_out then return nil, nil end
        item.timed_out = true
      else
        table.remove(m.deferred, idx)
      end
      return item, key
    end
  end
  return nil, nil
end

local function apply_result(panel, receipt, is_revive)
  local req, key = take_receipt(panel, receipt, is_revive, is_revive and "mode" or "product")
  if req == nil or receipt == nil then return false end
  local m = panel._m
  local b, cur_ep, tick = m.backing, m.waiting and req.episode == m.episode, m.last_tick or -1
  if is_revive and not cur_ep then return commit(panel) end
  if receipt.ok ~= true then
    if cur_ep then
      set_fb(m, req, (is_revive and REVIVE_FAIL_TEXT or PURCHASE_FAIL_TEXT)[receipt.reason]
        or (is_revive and STATUS_REVIVE_FAILED or STATUS_PURCHASE_FAILED))
    end
    if is_revive then
      refresh_modes(m)
    else
      refresh_shop_one(m, key)
    end
  elseif is_revive then
    m.revive_tick, m.waiting, m.remaining_tick = tick, false, nil
    set_fb(m, req, STATUS_REVIVE_OK)
    clear_pending(m, false)
    reset_waiting(m, true)
  else
    local e = m.shops[key]
    if e ~= nil and receipt.level ~= nil and receipt.level > e.level then
      local lv, mlv = receipt.level, receipt.max_level ~= nil and receipt.max_level or e.max_level
      e.level, e.max_level, e.level_text, e.at_max_level, m.shop_ticks[key] = lv, mlv, pair_text("l", lv, mlv, "/"),
        lv >= mlv, tick
    end
    if cur_ep and b.visible and key == TIME_CARD and receipt.revive_remaining_ticks ~= nil
      and receipt.revive_remaining_ticks < b.remaining_ticks then
      set_countdown(b, receipt.revive_remaining_ticks)
      m.remaining_tick = tick
      refresh_modes(m)
    end
    if cur_ep then set_fb(m, req, STATUS_PURCHASE_OK) end
    refresh_shop_one(m, key)
  end
  return commit(panel)
end

---@param receipt table?
---@return boolean
function RevivePanel:apply_purchase_result(receipt) return apply_result(self, receipt, false) end

---@param receipt table?
---@return boolean
function RevivePanel:apply_revive_result(receipt) return apply_result(self, receipt, true) end

---@param message table?
---@return boolean
function RevivePanel:apply_receipt(message)
  PanelBase.assert_init(self, "RevivePanel")
  if self._disposed or type(message) ~= "table" then return false end
  if message.type == MSG_TYPES.PURCHASE_RESULT then return apply_result(self, message, false) end
  if message.type == MSG_TYPES.REVIVE_RESULT then return apply_result(self, message, true) end
  return false
end

---@param sw number
---@param sh number
---@return boolean
function RevivePanel:Relayout(sw, sh) return PanelBase.relayout(self, sw, sh, nil, "RevivePanel", false) end

---@param visible boolean?
function RevivePanel:set_visible(visible)
  if self._disposed then return end
  self._mode_visible:set(visible)
  if self._initialized then PanelBase.sync(self, project) end
end

---@param builder ClientPanelScope
function RevivePanel:attach_spoke(builder)
  PanelBase.assert_init(self, "RevivePanel", "复活面板")
  PanelBase.effect(self, builder, function(panel, effect)
    effect:d(panel._revision)
    project(panel, effect:d(panel._width), effect:d(panel._height),
      effect:d(panel._mode_visible) ~= false and panel._view.visible == true)
  end)
end

return RevivePanel
