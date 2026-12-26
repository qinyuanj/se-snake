-- 榜单面板：全屏 14588 遮罩 + 明亮 31003 底板 + 奶白榜单子卡与纯白平台榜单子卡。
-- 只读投影服务端 leaderboard 消息的 entries/rank/value，不本地重排或计入 NPC。
local Protocol = require("common.arena_messages.api").Protocol
local Spoke = require("common.packages.spoke.api")
local Tokens = require("client.arena_panels.ui_tokens")
local Layout = require("client.arena_panels.ui_layout")
local PanelBase = require("client.arena_panels.panel_base")

local LIMITS, ERRORS = Protocol.LIMITS, Protocol.ERRORS
local BOARD_IDS, PLATFORM_META = Protocol.LEADERBOARD_BOARDS, Protocol.PLATFORM_LEADERBOARD_BOARDS
local MESSAGE_TYPES = Protocol.MESSAGE_TYPES
local PLAYER_KIND, NPC_KIND = Protocol.ENTITY_KINDS.PLAYER, Protocol.ENTITY_KINDS.NPC
local MAX_ENTRIES, MAX_RANK, MAX_SCORE = LIMITS.MAX_LEADERBOARD_ENTRIES, LIMITS.MAX_RANK, LIMITS.MAX_SCORE
local MAX_ACCOUNT_ID_BYTES, MAX_DISPLAY_NAME_BYTES = LIMITS.MAX_ACCOUNT_ID_BYTES, LIMITS.MAX_DISPLAY_NAME_BYTES

local expect, place, s4, font, max1 = PanelBase.expect, PanelBase.place, PanelBase.s4, PanelBase.font, PanelBase.max1
local round4, valid_resolution = Layout.Util.round4, Layout.Util.valid_resolution
local number_text, is_int_range = PanelBase.number_text, PanelBase.is_int_range
local set_visible_list = PanelBase.set_visible_list

local MAX_VISIBLE_ENTRIES, EMPTY_TEXT = 10, ""
local REQUIRED_METHODS = { "create_label", "create_button" }
local RANK_CAPTION, PLAYER_CAPTION, EMPTY_BOARD_TEXT = "排名", "玩家", "暂无上榜数据"

local function cap(m) return m.source == "platform_default" and m.self_hosted == false and "平台默认 · 地图不自建" or "平台能力" end

local BOARDS = {
  { id = BOARD_IDS.KILLS, title = "人屠榜", value_caption = "击杀" },
  { id = BOARD_IDS.REVIVES, title = "复活榜", value_caption = "复活" },
}
local PLATFORM_BOARDS = {
  { meta = PLATFORM_META.CONTRIBUTION, title = "贡献榜", capability_text = cap(PLATFORM_META.CONTRIBUTION) },
  { meta = PLATFORM_META.COINS, title = "投币榜", capability_text = cap(PLATFORM_META.COINS) },
}

---@class ClientLeaderboardPanel: ClientPanelRuntime
---@field _m table
---@field _modal_rect ClientUiRect
---@field _visible SpokeState
---@field _selected SpokeState
---@field _revisions table<string, SpokeState>
local LeaderboardPanel = {}
LeaderboardPanel.__index = LeaderboardPanel
PanelBase.bind_runtime(LeaderboardPanel)

local function clbl(panel, parent, name, color, bold, align, text)
  return PanelBase.create_label(panel, name, parent, color, bold,
    Tokens.FONT_SIZE.CAPTION, align, Tokens.Z.MODAL_CONTENT, text, "slot")
end

---@param factory ClientPanelFactory
---@return ClientLeaderboardPanel
function LeaderboardPanel.new(factory)
  local states, bviews, bviews_id, pviews = {}, {}, {}, {}
  for i, def in ipairs(BOARDS) do
    local pool_b, pool_v, entries = {}, {}, {}
    for k = 1, MAX_ENTRIES do
      local e = { rank = 0, account_id = "", value = 0, rank_text = "", value_text = "", display_text = "" }
      pool_b[k], pool_v[k] = e, PanelBase.readonly(e)
    end
    local b = {
      id = def.id, title = def.title, rank_caption = RANK_CAPTION, player_caption = PLAYER_CAPTION,
      value_caption = def.value_caption, empty_text = EMPTY_BOARD_TEXT,
      data_version = nil, has_data = false, entry_count = 0, entries = PanelBase.readonly(entries),
    }
    local view = PanelBase.readonly(b)
    states[def.id] = { backing = b, view = view, entries = entries, pool_b = pool_b, pool_v = pool_v }
    bviews[i], bviews_id[def.id] = view, view
  end
  for i, row in ipairs(PLATFORM_BOARDS) do
    local meta = row.meta
    pviews[i] = PanelBase.readonly({
      id = meta.id, title = row.title, source = meta.source,
      self_hosted = meta.self_hosted, capability_text = row.capability_text,
    })
  end
  local backing = {
    visible = true, selected_board = BOARD_IDS.KILLS,
    boards = PanelBase.readonly(bviews), boards_by_id = PanelBase.readonly(bviews_id),
    platform_boards = PanelBase.readonly(pviews),
  }
  return PanelBase.base(factory, "LeaderboardPanel", REQUIRED_METHODS, {
    _m = { backing = backing, states = states, metrics = {}, chrome = {}, tabs = {}, boards = {}, platform = {} },
    _view = PanelBase.readonly(backing), _modal_rect = Layout.new_rect(),
    _visible = Spoke.State.new(true), _selected = Spoke.State.new(BOARDS[1].id),
    _revisions = { [BOARD_IDS.KILLS] = Spoke.State.new(0), [BOARD_IDS.REVIVES] = Spoke.State.new(0) },
  }, LeaderboardPanel)
end

---@return ClientLeaderboardPanel
function LeaderboardPanel:Init()
  if not PanelBase.begin_init(self) then return self end
  local factory, m, C, F, Z = self._factory, self._m, Tokens.COLOR, Tokens.FONT_SIZE, Tokens.Z
  local bg = nil
  if factory.create_image ~= nil then
    m.mask, bg = PanelBase.modal_shell(self, "leaderboard", nil, "slot", m.chrome)
    m.bg = bg
  end
  m.title = PanelBase.create_label(self, "leaderboard_title", bg, C.TEXT_DARK, true, F.TITLE, "center",
    Z.MODAL_LABEL, "排行榜", "slot", m.chrome)
  m.subtitle = PanelBase.create_label(self, "leaderboard_subtitle", bg, C.TEXT_SUB, false, F.CAPTION, "center",
    Z.MODAL_LABEL, "人屠榜与复活榜仅展示真人玩家，数值以服务端为准", "slot", m.chrome)

  local function add_tab(id, text)
    local name = "leaderboard_tab_" .. id
    local btn = PanelBase.create_button(self, name, {
      parent = bg, image = Tokens.ASSET.ROUND_RECT, color = C.CARD_WHITE,
      text_color = C.TEXT_DARK, z_order = Z.MODAL_CONTENT,
    }, text, "slot")
    if btn.on_click == nil or not btn:on_click(function()
      if self._disposed or not self._visible:now() then return end
      self._selected:set(id)
      m.backing.selected_board = id
      PanelBase.sync(self)
      if factory._flush_panel ~= nil then factory:_flush_panel() end
    end) then error("UI 工厂绑定榜签失败: " .. name, 2) end
    m.tabs[#m.tabs + 1] = { id = id, button = btn }
  end
  for _, def in ipairs(BOARDS) do add_tab(def.id, def.title) end
  for _, def in ipairs(PLATFORM_BOARDS) do add_tab(def.meta.id, def.title) end

  local function opt_card(name, color)
    return factory.create_image ~= nil
      and PanelBase.create_image(self, name, PanelBase.card_opts(bg, color), "slot") or nil
  end

  for i, def in ipairs(BOARDS) do
    local p = "leaderboard_" .. def.id
    local card = opt_card(p .. "_card", C.CARD_CREAM)
    local bp, rows = card or bg, {}
    for r = 1, MAX_VISIBLE_ENTRIES do
      local rp = p .. "_row_" .. tostring(r)
      local rk = clbl(self, bp, rp .. "_rank", C.TEXT_DARK, true, "left", EMPTY_TEXT)
      local pl = clbl(self, bp, rp .. "_player", C.TEXT_DARK, false, "left", EMPTY_TEXT)
      local vl = clbl(self, bp, rp .. "_value", C.TEXT_GOLD, true, "right", EMPTY_TEXT)
      rows[r] = { rank = rk, player = pl, value = vl, nodes = { rk, pl, vl } }
    end
    local title = PanelBase.create_label(self, p .. "_title", bp, C.TEXT_DARK, true, F.SUBTITLE, "left",
      Z.MODAL_LABEL, def.title, "slot")
    local rc = clbl(self, bp, p .. "_rank_caption", C.TEXT_SUB, false, "left", RANK_CAPTION)
    local pc = clbl(self, bp, p .. "_player_caption", C.TEXT_SUB, false, "left", PLAYER_CAPTION)
    local vc = clbl(self, bp, p .. "_value_caption", C.TEXT_SUB, false, "right", def.value_caption)
    m.boards[i] = {
      card = card, title = title, rc = rc, pc = pc, vc = vc, header = { title, rc, pc, vc, card }, rows = rows,
      empty = clbl(self, bp, p .. "_empty", C.TEXT_SUB, false, "center", EMPTY_BOARD_TEXT),
    }
  end

  m.platform_title = PanelBase.create_label(self, "leaderboard_platform_title", bg, C.TEXT_DARK, true, F.BODY,
    "left", Z.MODAL_LABEL, "平台榜单", "slot")
  for i, def in ipairs(PLATFORM_BOARDS) do
    local p = "leaderboard_platform_" .. def.meta.id
    local card = opt_card(p .. "_card", C.CARD_WHITE)
    local t = clbl(self, card or bg, p .. "_title", C.TEXT_DARK, true, "left", def.title)
    local s = clbl(self, card or bg, p .. "_source", C.TEXT_SUB, false, "right", def.capability_text)
    m.platform[i] = { card = card, title = t, source = s, nodes = { t, s, card } }
  end
  self._initialized = true
  return self
end

---@param source table?
---@return table
function LeaderboardPanel:Update(source)
  PanelBase.assert_init(self, "LeaderboardPanel")
  if self._disposed then return self._view end
  if type(source) == "table" and (source.type == MESSAGE_TYPES.LEADERBOARD
    or (source.type == nil and source.board ~= nil and source.entries ~= nil)) then
    self:apply_message(source)
  else
    PanelBase.sync(self)
  end
  return self._view
end

---@param message table?
---@return boolean, string?
function LeaderboardPanel:apply_message(message)
  PanelBase.assert_init(self, "LeaderboardPanel")
  if self._disposed then return false, "disposed" end
  if type(message) ~= "table" or (message.type ~= nil and message.type ~= MESSAGE_TYPES.LEADERBOARD) then
    return false, ERRORS.INVALID_PAYLOAD
  end
  if message.version ~= nil and message.version ~= Protocol.VERSION then return false, ERRORS.VERSION_MISMATCH end
  if message.channel ~= nil and message.channel ~= Protocol.CHANNELS.LEADERBOARD then
    return false, ERRORS.CHANNEL_MISMATCH
  end
  local board_id, ver, raw_entries = message.board, message.data_version, message.entries
  local state = self._m.states[board_id]
  if state == nil or not is_int_range(ver, 0, MAX_SCORE) or type(raw_entries) ~= "table"
    or #raw_entries > MAX_ENTRIES then return false, ERRORS.INVALID_FIELD end
  if state.backing.data_version ~= nil and ver < state.backing.data_version then
    return false, "stale_leaderboard_version"
  end
  for i = 1, #raw_entries do
    local raw = raw_entries[i]
    if type(raw) ~= "table" or not is_int_range(raw.rank, 1, MAX_RANK) or not is_int_range(raw.value, 0, MAX_SCORE)
      or type(raw.account_id) ~= "string" or #raw.account_id < 1 or #raw.account_id > MAX_ACCOUNT_ID_BYTES
      or (raw.kind ~= nil and raw.kind ~= PLAYER_KIND and raw.kind ~= NPC_KIND)
      or (raw.display_name ~= nil and (type(raw.display_name) ~= "string" or #raw.display_name < 1
        or #raw.display_name > MAX_DISPLAY_NAME_BYTES or raw.display_name:find("\0", 1, true) ~= nil)) then
      return false, ERRORS.INVALID_FIELD
    end
  end

  local entries, old_count, changed, accepted = state.entries, #state.entries, false, 0
  for i = 1, #raw_entries do
    local raw = raw_entries[i]
    if raw.kind ~= NPC_KIND then
      accepted = accepted + 1
      local e, disp = state.pool_b[accepted], raw.display_name or raw.account_id
      if accepted <= MAX_VISIBLE_ENTRIES and (accepted > old_count or e.rank ~= raw.rank
        or e.value ~= raw.value or e.display_text ~= disp) then changed = true end
      e.rank, e.account_id, e.value = raw.rank, raw.account_id, raw.value
      e.rank_text, e.value_text, e.display_text = number_text(raw.rank), number_text(raw.value), disp
      entries[accepted] = state.pool_v[accepted]
    end
  end
  for i = accepted + 1, old_count do entries[i] = nil end
  changed = changed or math.min(old_count, MAX_VISIBLE_ENTRIES) ~= math.min(accepted, MAX_VISIBLE_ENTRIES)
  state.backing.data_version, state.backing.entry_count, state.backing.has_data = ver, accepted, true
  if changed then PanelBase.bump(self._revisions[board_id]) end
  PanelBase.sync(self)
  return true, nil
end

-- 单一几何标量计算，写入预分配 metrics 表供 fitting Memo 与 layout_nodes 共享，避免重复计算与热路径分配。
local function compute_metrics(frame, m)
  local scale, portrait = frame.scale, frame.is_portrait
  local pad, st = s4(28, scale, 16), Tokens.STRETCH.MODAL_PANEL
  m.inset_x, m.inset_top = math.max(pad, st.left), math.max(pad, st.top)
  m.tf, m.sf = font(Tokens.FONT_SIZE.TITLE, scale), font(Tokens.FONT_SIZE.CAPTION, scale)
  m.btf, m.ptf = font(Tokens.FONT_SIZE.SUBTITLE, scale), font(Tokens.FONT_SIZE.BODY, scale)
  m.th, m.h24, m.g12 = s4(40, scale, m.tf + 4), s4(24, scale, m.sf + 4), s4(12, scale, 8)
  m.bth, m.bgap = s4(32, scale, m.btf + 4), s4(16, scale, 8)
  m.pth, m.pcgap, m.pch = s4(24, scale, m.ptf + 4), s4(6, scale, 4), s4(44, scale, m.sf + 8)
  local pcards_h = portrait and (m.pch * 2 + m.g12) or m.pch
  -- 按模态可用安全高度反算可见行数与行高，保证满数据时面板与平台卡都不越出安全区。
  local non_bh = m.inset_top + math.max(pad, st.bottom) + m.th + m.h24 + m.g12 * 2 + m.pth + m.pcgap + pcards_h
  local avail_h = math.max(0.0, frame.modal_avail_height - non_bh)
  local max_bh = portrait and math.floor((avail_h - m.bgap) * 0.5) or avail_h
  local rgap, chrome, min_rh = s4(2, scale, 2), m.g12 * 2 + m.bth + m.h24, m.sf + 2
  local block_h = max_bh - chrome
  local fitting = math.max(1, math.min(MAX_VISIBLE_ENTRIES, math.floor((block_h + rgap) / (min_rh + rgap))))
  m.rgap, m.chrome, m.non_bh = rgap, chrome, non_bh
  m.rh = math.min(s4(26, scale, m.sf + 4), math.max(min_rh, math.floor((block_h - (fitting - 1) * rgap) / fitting)))
  return fitting
end

local function card_origin(self, card, i, portrait, cx, y, w, h, gap)
  local x, yy = (i == 2 and not portrait) and (cx + w + gap) or cx, (i == 2 and portrait) and (y + h + gap) or y
  if card ~= nil then
    place(self, card, x, yy, w, h)
    return 0, 0
  end
  return x, yy
end

local function layout_nodes(self, sw, sh, fitting_rows)
  Layout.compute_into(sw, sh, self._frame)
  local frame, st = self._frame, self._m
  local m, scale, portrait = st.metrics, frame.scale, sw < sh
  compute_metrics(frame, m)
  local modal = Layout.modal_frame(frame, portrait and 680 or 1360, 700, self._modal_rect)
  local panel_w, iw = max1(modal.w), max1(max1(modal.w) - m.inset_x * 2)
  local rw, vw, cgap = s4(52, scale, 36), s4(88, scale, 56), s4(8, scale, 4)
  local bh = m.chrome + fitting_rows * m.rh + (fitting_rows - 1) * m.rgap
  local bsh = portrait and (bh * 2 + m.bgap) or bh
  local panel_h, panel_y = m.non_bh + bsh, frame.modal_top
  if frame.modal_avail_height > panel_h then panel_y = panel_y + round4((frame.modal_avail_height - panel_h) * 0.5) end
  place(self, st.mask, 0, 0, sw, sh, nil, sh)
  place(self, st.bg, modal.x, panel_y, panel_w, panel_h, nil, sh)
  local cx, ty = (st.bg ~= nil and 0 or modal.x) + m.inset_x, (st.bg ~= nil and 0 or panel_y) + m.inset_top
  local tw = math.floor(iw / 4)
  place(self, st.title, cx, ty, tw, m.th, m.tf)
  local tab_w = math.floor((iw - tw - cgap * #st.tabs) / #st.tabs)
  for i, tab in ipairs(st.tabs) do
    place(self, tab.button, cx + tw + cgap + (i - 1) * (tab_w + cgap), ty, tab_w, m.th, m.sf)
  end
  local sub_y = ty + m.th
  place(self, st.subtitle, cx, sub_y, iw, m.h24, m.sf)

  local bw = portrait and iw or max1(math.floor((iw - m.bgap) * 0.5))
  local bin_w = max1(bw - m.g12 * 2)
  local pw, boards_y = max1(bin_w - rw - vw - cgap * 2), sub_y + m.h24 + m.g12
  for i = 1, #st.boards do
    local n = st.boards[i]
    local lx, ly = card_origin(self, n.card, i, portrait, cx, boards_y, bw, bh, m.bgap)
    local rx, hy = lx + m.g12, ly + m.g12 + m.bth
    local px, vx, ry = rx + rw + cgap, lx + bw - m.g12 - vw, hy + m.h24
    place(self, n.title, rx, ly + m.g12, bin_w, m.bth, m.btf)
    place(self, n.rc, rx, hy, rw, m.h24, m.sf)
    place(self, n.pc, px, hy, pw, m.h24, m.sf)
    place(self, n.vc, vx, hy, vw, m.h24, m.sf)
    place(self, n.empty, rx, ry, bin_w, m.rh, m.sf)
    for r = 1, #n.rows do
      local row = n.rows[r]
      -- 超出可见行数的名次停在最后一行位置，避免隐藏节点挂出子卡边界。
      local sy = ry + ((r > fitting_rows and fitting_rows or r) - 1) * (m.rh + m.rgap)
      place(self, row.rank, rx, sy, rw, m.rh, m.sf)
      place(self, row.player, px, sy, pw, m.rh, m.sf)
      place(self, row.value, vx, sy, vw, m.rh, m.sf)
    end
  end

  local pt_y = boards_y + bsh + m.g12
  place(self, st.platform_title, cx, pt_y, iw, m.pth, m.ptf)
  local pc_y, pc_w = pt_y + m.pth + m.pcgap, portrait and iw or max1(math.floor((iw - m.g12) * 0.5))
  local cin_w = max1(pc_w - m.g12 * 2)
  local pn_w = math.min(s4(112, scale, 64), math.max(48, math.floor(cin_w * 0.42)))
  for i = 1, #st.platform do
    local n = st.platform[i]
    local lx, ly = card_origin(self, n.card, i, portrait, cx, pc_y, pc_w, m.pch, m.g12)
    place(self, n.title, lx + m.g12, ly, pn_w, m.pch, m.sf)
    place(self, n.source, lx + m.g12 + pn_w + cgap, ly, max1(cin_w - pn_w - cgap), m.pch, m.sf)
  end
end

---@param sw number
---@param sh number
---@return boolean
function LeaderboardPanel:Relayout(sw, sh) return PanelBase.relayout(self, sw, sh, nil, "LeaderboardPanel", false) end

---@param visible boolean
---@return boolean
function LeaderboardPanel:set_visible(visible)
  PanelBase.assert_init(self, "LeaderboardPanel")
  if self._disposed then return true end
  self._visible:set(visible == true)
  self._m.backing.visible = visible == true
  return PanelBase.sync(self)
end

---@param builder ClientPanelScope
function LeaderboardPanel:attach_spoke(builder)
  PanelBase.assert_init(self, "LeaderboardPanel", "榜单面板")
  local st = self._m
  local fitting = builder:call(Spoke.Memo.new(function(read)
    local w, h = read:d(self._width), read:d(self._height)
    if valid_resolution(w) and valid_resolution(h) then
      Layout.compute_into(w, h, self._frame)
      return compute_metrics(self._frame, st.metrics)
    end
    return MAX_VISIBLE_ENTRIES
  end))
  local tabs, boards, revs, platforms = {}, {}, {}, {}
  for i, tab in ipairs(st.tabs) do
    tabs[i] = builder:call(Spoke.Memo.new(function(read) return read:d(self._selected) == tab.id end))
  end
  for i, def in ipairs(BOARDS) do
    revs[i] = self._revisions[def.id]
    boards[i] = builder:call(Spoke.Memo.new(function(read)
      if not read:d(self._visible) or read:d(self._selected) ~= def.id then return -1 end
      read:d(revs[i])
      return math.min(self._view.boards[i].entry_count, read:d(fitting))
    end))
  end
  for i, def in ipairs(PLATFORM_BOARDS) do
    platforms[i] = builder:call(Spoke.Memo.new(function(read)
      return read:d(self._visible) and read:d(self._selected) == def.meta.id
    end))
  end
  PanelBase.effect(self, builder, function(panel, effect)
    local count = effect:d(fitting)
    PanelBase.apply_layout(panel, effect:d(panel._width), effect:d(panel._height), layout_nodes, count)
    local visible, view = effect:d(panel._visible), panel._view
    set_visible_list(panel, st.chrome, visible)
    for i, tab in ipairs(st.tabs) do
      expect(panel, tab.button, "set_visible", visible)
      expect(panel, tab.button, "set_rgba", effect:d(tabs[i]) and Tokens.COLOR.CARD_SELECTED or Tokens.COLOR.CARD_WHITE)
    end
    for i, n in ipairs(st.boards) do
      local rows = effect:d(boards[i])
      local active = rows >= 0
      set_visible_list(panel, n.header, active)
      expect(panel, n.empty, "set_visible", rows == 0)
      -- 同版重放可能只改变文案，不改变行数。
      if active then effect:d(revs[i]) end
      for r, row in ipairs(n.rows) do
        local e, shown = r <= count and view.boards[i].entries[r] or nil, r <= rows
        expect(panel, row.rank, "set_text", e and e.rank_text or EMPTY_TEXT)
        expect(panel, row.player, "set_text", e and e.display_text or EMPTY_TEXT)
        expect(panel, row.value, "set_text", e and e.value_text or EMPTY_TEXT)
        set_visible_list(panel, row.nodes, shown)
      end
    end
    local pvis = false
    for i, n in ipairs(st.platform) do
      local active = effect:d(platforms[i])
      pvis = pvis or active
      set_visible_list(panel, n.nodes, active)
    end
    expect(panel, st.platform_title, "set_visible", pvis)
  end)
end

return LeaderboardPanel
