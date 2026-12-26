-- 开发期 GM 抽屉面板：锚点 E（HUD 右侧同顶对齐），五个 Tab 在 Init 一次性建好，运行时只切换可见性。
--
-- 结构约定：
--   1. gm_drawer 是真实顶层容器，背景、标题、Tab 与五个事件页容器都是它的子节点；页内控件使用页容器局部坐标。
--   2. 折叠态只显示入口 chip；展开态隐藏 chip 并显示抽屉，抽屉自带收起按钮，二者永不同时可见。
--   3. 抽屉与居中模态面板互斥，模态可见时由宿主收起抽屉并隐藏入口。
--   4. 面板只发意图，具体状态改写全部由服务端权威结算。
local Spoke = require("common.packages.spoke.api")
local Tokens = require("client.arena_panels.ui_tokens")
local Layout = require("client.arena_panels.ui_layout")
local PanelBase = require("client.arena_panels.panel_base")

local Colors = Tokens.COLOR
local expect, place, s4, font, max1 = PanelBase.expect, PanelBase.place, PanelBase.s4, PanelBase.font, PanelBase.max1
local round4, set_visible_list = Layout.Util.round4, PanelBase.set_visible_list

local REQUIRED_METHODS = { "create_container", "create_label", "create_image", "create_button" }
local TABS = {
  { id = "attr", label = "属性" }, { id = "body", label = "蛇体" }, { id = "skill", label = "技能" },
  { id = "immortal", label = "无敌" }, { id = "quick", label = "快捷" },
}
local ATTRIBUTES = {
  { id = "speed", label = "速度", act = "attr.speed.delta", max = "attr.speed.max" },
  { id = "size", label = "体型", act = "attr.size.delta", max = "attr.size.max" },
  { id = "magnet", label = "吸收", act = "attr.magnet.delta", max = "attr.magnet.max" },
}
local PAGE_BTNS = {
  body = {
    { "gm_body_score_minus", "-100", Colors.GM_NEG, "score.delta", -100 },
    { "gm_body_score_plus", "+100", Colors.GM_POS, "score.delta", 100 },
    { "gm_body_score_set", "9999", Colors.GM_TEXT, "score.set", 9999 },
  },
  immortal = {
    { "gm_immortal_on", "无敌 10s", Colors.GM_POS, "immortal.on", 10 },
    { "gm_immortal_off", "关闭无敌", Colors.GM_NEG, "immortal.off" },
  },
  quick = {
    { "gm_quick_max", "开局满配", Colors.GM_TEXT, "quick.max" },
    { "gm_quick_reset_score", "重置积分", Colors.GM_TEXT, "quick.reset_score" },
    { "gm_quick_kill", "触发阵亡", Colors.GM_NEG, "quick.kill" },
    { "gm_quick_clear", "清空状态", Colors.GM_NEG, "quick.clear" },
  },
}

---@class ClientGmPanel: ClientPanelRuntime
---@field _m table
---@field _revision SpokeState
---@field _stat_revision SpokeState
---@field _entry_visible SpokeState
---@field _tab_views table[]
local GmPanel = {}
GmPanel.__index = GmPanel
PanelBase.bind_runtime(GmPanel)

local function emit(panel, tab_id, fields)
  local handler, view = panel._m.on_command, panel._view
  if handler == nil or panel._disposed or not view.open or view.tab ~= tab_id then return end
  handler(fields)
end

local function make_btn(panel, name, parent, text, tc, color, list, dis, on_click)
  local btn = PanelBase.create_button(panel, name, {
    parent = parent, image = Tokens.ASSET.BLOCK, color = color or Colors.GM_BTN, text = text, text_color = tc,
    font_size = Tokens.FONT_SIZE.CAPTION, stretch = Tokens.STRETCH.GM_BLOCK, z_order = Tokens.Z.PANEL_CONTENT,
  }, text, "slot", dis, list)
  if on_click ~= nil and btn.on_click ~= nil then btn:on_click(on_click) end
  return btn
end

local function make_lbl(panel, name, parent, text, bold, color, list)
  return PanelBase.create_label(panel, name, parent, color or Colors.GM_TEXT, bold,
    Tokens.FONT_SIZE.CAPTION, nil, Tokens.Z.PANEL_LABEL, text, "slot", list, text)
end

local function add_btns(panel, tab_id, page, specs, actions, out)
  for j, s in ipairs(specs) do
    out[j] = make_btn(panel, s[1], page, s[2], s[3], nil, actions, true,
      function() emit(panel, tab_id, { action = s[4], value = s[5] }) end)
  end
end

local function set_model_open(panel, open)
  local expanded = open == true
  if panel._m.backing.open ~= expanded then
    panel._m.backing.open = expanded
    PanelBase.bump(panel._revision)
  end
end

---@param factory ClientPanelFactory
---@param options table?
---@return ClientGmPanel
function GmPanel.new(factory, options)
  local on_open = type(options) == "table" and options.on_open or nil
  local backing = { open = false, tab = TABS[1].id, status = "就绪：等待指令" }
  local stat_backing, stat_attr = PanelBase.new_snake_stats()
  return PanelBase.base(factory, "GmPanel", REQUIRED_METHODS, {
    _m = {
      backing = backing, stat = stat_backing, attr = stat_attr, stat_view = PanelBase.readonly(stat_backing),
      on_command = type(options) == "table" and options.on_command or nil, on_open = on_open,
      nodes = { attr_rows = {}, body_btns = {}, skill_btns = {}, imm_btns = {}, quick_btns = {} },
    },
    _view = PanelBase.readonly(backing), _revision = Spoke.State.new(0), _stat_revision = Spoke.State.new(0),
    _entry_visible = Spoke.State.new(on_open == nil), _tab_views = {},
  }, GmPanel)
end

---@return ClientGmPanel
function GmPanel:Init()
  if not PanelBase.begin_init(self) then return self end
  local factory, m = self._factory, self._m
  local n = m.nodes

  local function toggle_open(target)
    if self._disposed or (target and (not self._entry_visible:now() or m.backing.open))
      or (not target and not m.backing.open)
    then
      return
    end
    if m.on_open ~= nil then
      m.on_open(target)
    else
      set_model_open(self, target)
      PanelBase.sync(self)
    end
  end
  n.toggle = PanelBase.create_button(self, "gm_toggle", {
    image = Tokens.ASSET.BLOCK, color = Colors.GM_BTN, text = "GM", text_color = Colors.GM_TEXT,
    font_size = Tokens.FONT_SIZE.BUTTON, stretch = Tokens.STRETCH.GM_BLOCK, z_order = Tokens.Z.PANEL_CONTENT,
  }, "GM", "none")
  PanelBase.init_field(self, n.toggle, "set_visible", self._entry_visible:now())
  if n.toggle.on_click ~= nil then n.toggle:on_click(function() toggle_open(true) end) end

  n.drawer = PanelBase.create_container(self, "gm_drawer", { z_order = Tokens.Z.PANEL_BG }, "slot")
  n.drawer_bg = PanelBase.create_image(self, "gm_drawer_bg", {
    parent = n.drawer, image = Tokens.ASSET.BLOCK, color = Colors.GM_SURFACE,
    opacity = Tokens.OPACITY.GM_SURFACE, stretch = Tokens.STRETCH.GM_BLOCK, z_order = Tokens.Z.PANEL_BG,
  }, "slot")
  n.title = PanelBase.create_label(self, "gm_title", n.drawer, Colors.GM_TEXT, true,
    Tokens.FONT_SIZE.SUBTITLE, nil, Tokens.Z.PANEL_LABEL, "开发 GM", "slot", nil, "开发 GM")
  n.collapse = make_btn(self, "gm_collapse", n.drawer, "收起", Colors.GM_SUB, nil, nil, false,
    function() toggle_open(false) end)
  n.status = make_lbl(self, "gm_status", n.drawer, "就绪：等待指令", false, Colors.GM_SUB)
  n.drawer_parts = { n.drawer_bg, n.title, n.collapse, n.status }

  for i, def in ipairs(TABS) do
    local tab_id = def.id
    local tab_btn = make_btn(self, "gm_tab_" .. tab_id, n.drawer, def.label, Colors.GM_SUB, Colors.GM_TAB_INACTIVE,
      nil, false, function()
        if self._disposed or not m.backing.open then return end
        if m.backing.tab ~= tab_id then
          m.backing.tab = tab_id
          PanelBase.bump(self._revision)
        end
        PanelBase.sync(self)
        if factory._flush_panel ~= nil then factory:_flush_panel() end
      end)
    local page = PanelBase.create_container(self, "gm_page_" .. tab_id, {
      parent = n.drawer, z_order = Tokens.Z.PANEL_BG,
    }, "slot")
    local controls, actions = {}, {}
    if tab_id == "attr" then
      for j, a in ipairs(ATTRIBUTES) do
        local p, act = "gm_attr_" .. a.id, a.act
        n.attr_rows[j] = {
          label = make_lbl(self, p .. "_label", page, a.label, false, nil, controls),
          value = make_lbl(self, p .. "_value", page, "0", true, nil, controls),
          minus = make_btn(self, p .. "_minus", page, "-1", Colors.GM_NEG, nil, actions, true,
            function() emit(self, "attr", { action = act, value = -1 }) end),
          plus = make_btn(self, p .. "_plus", page, "+1", Colors.GM_POS, nil, actions, true,
            function() emit(self, "attr", { action = act, value = 1 }) end),
        }
      end
      n.attr_max = make_btn(self, "gm_attr_max", page, "拉满", Colors.GM_POS, nil, actions, true, function()
        for _, item in ipairs(ATTRIBUTES) do emit(self, "attr", { action = item.max }) end
      end)
    elseif tab_id == "body" then
      n.body_sl = make_lbl(self, "gm_body_score_label", page, "积分", false, nil, controls)
      n.body_sv = make_lbl(self, "gm_body_score_value", page, "0", true, nil, controls)
      n.body_segl = make_lbl(self, "gm_body_segment_label", page, "节数", false, nil, controls)
      n.body_segv = make_lbl(self, "gm_body_segment_value", page, "0", false, Colors.GM_SUB, controls)
      add_btns(self, "body", page, PAGE_BTNS.body, actions, n.body_btns)
    elseif tab_id == "skill" then
      for j, sk in ipairs(PanelBase.SKILL_LIST) do
        local sid = sk.id
        n.skill_btns[j] = make_btn(self, "gm_skill_" .. sid, page, sk.label, Colors.GM_TEXT, nil, actions, true,
          function() emit(self, "skill", { action = "skill.grant", skill = sid }) end)
      end
      n.skill_clear = make_btn(self, "gm_skill_clear", page, "清除技能", Colors.GM_NEG, nil, actions, true,
        function() emit(self, "skill", { action = "skill.clear" }) end)
    elseif tab_id == "immortal" then
      n.imm_label = make_lbl(self, "gm_immortal_label", page, "无敌锁", false, nil, controls)
      add_btns(self, "immortal", page, PAGE_BTNS.immortal, actions, n.imm_btns)
    else
      add_btns(self, "quick", page, PAGE_BTNS.quick, actions, n.quick_btns)
    end
    self._tab_views[i] = { id = tab_id, button = tab_btn, page = page, controls = controls, actions = actions }
  end
  self._initialized = true
  return self
end

local function write_mode(panel, entry_visible, open)
  panel._entry_visible:set(entry_visible == true)
  set_model_open(panel, open)
end

---@param entry_visible boolean
---@param open boolean
function GmPanel:set_mode(entry_visible, open)
  if self._disposed then return end
  Spoke.batch(write_mode, self, entry_visible, open)
  if self._initialized then PanelBase.sync(self) end
end

---@param source table?
---@return table
function GmPanel:Update(source)
  PanelBase.assert_init(self, "GmPanel")
  local m = self._m
  if self._disposed then return m.stat_view end
  if PanelBase.sync_snake_stats(m.stat, m.attr, PanelBase.find_local_snake(source)) then
    PanelBase.bump(self._stat_revision)
  end
  PanelBase.sync(self)
  return m.stat_view
end

---@param status string
function GmPanel:set_status(status)
  if self._disposed then return end
  if type(status) == "string" and #status > 0 and self._m.backing.status ~= status then
    self._m.backing.status = status
    PanelBase.bump(self._revision)
  end
  if self._initialized then PanelBase.sync(self) end
end

local function layout_nodes(self, sw, sh)
  Layout.compute_into(sw, sh, self._frame)
  local f, n = self._frame, self._m.nodes
  local scale, tr, dr = f.scale, f.gm_toggle, f.gm_drawer
  place(self, n.toggle, tr.x, tr.y, tr.w, tr.h, font(Tokens.FONT_SIZE.BUTTON, scale), sh)
  place(self, n.drawer, dr.x, dr.y, dr.w, dr.h, nil, sh)
  place(self, n.drawer_bg, 0, 0, dr.w, dr.h)
  local pad, gap, h32, sth = s4(12, scale, 4), s4(8, scale, 4), s4(32, scale, 16), s4(24, scale, 12)
  local iw, col_w = max1(dr.w - pad * 2), s4(88, scale, 24)
  local cf, sf = font(Tokens.FONT_SIZE.CAPTION, scale), font(Tokens.FONT_SIZE.SUBTITLE, scale)
  place(self, n.title, pad, pad, max1(iw - col_w - gap), h32, sf)
  place(self, n.collapse, dr.w - pad - col_w, pad, col_w, h32, cf)
  place(self, n.status, pad, pad + h32 + gap, iw, sth, cf)
  local tab_y, views = pad + h32 + sth + gap * 2, self._tab_views
  local tab_w, body_y = max1(math.floor((iw - gap * (#views - 1)) / #views)), tab_y + h32 + gap
  local page_h = max1(dr.h - body_y - pad)
  for i = 1, #views do
    place(self, views[i].button, pad + (i - 1) * (tab_w + gap), tab_y, tab_w, h32, cf)
    place(self, views[i].page, pad, body_y, iw, page_h)
  end

  local step, lw, vw = h32 + gap, s4(44, scale, 1), s4(40, scale, 1)
  local bw = math.min(round4(56 * scale), max1(math.floor((iw - lw - vw - gap * 3) / 2)))
  for i = 1, #n.attr_rows do
    local row, ry, mx = n.attr_rows[i], (i - 1) * step, lw + vw + gap * 2
    place(self, row.label, 0, ry, lw, h32, cf)
    place(self, row.value, lw + gap, ry, vw, h32, cf)
    place(self, row.minus, mx, ry, bw, h32, cf)
    place(self, row.plus, mx + bw + gap, ry, bw, h32, cf)
  end
  place(self, n.attr_max, 0, #n.attr_rows * step, iw, h32, cf)

  local blw = math.min(iw, lw)
  local bvw, bvx, bbw = max1(iw - blw - gap), blw + gap, max1(math.floor((iw - gap * 2) / 3))
  place(self, n.body_sl, 0, 0, blw, h32, cf)
  place(self, n.body_sv, bvx, 0, bvw, h32, cf)
  for i = 1, #n.body_btns do place(self, n.body_btns[i], (i - 1) * (bbw + gap), step, bbw, h32, cf) end
  place(self, n.body_segl, 0, step * 2, blw, h32, cf)
  place(self, n.body_segv, bvx, step * 2, bvw, h32, cf)

  local skw = max1(math.floor((iw - gap) / 2))
  for i = 1, #n.skill_btns do
    place(self, n.skill_btns[i], ((i - 1) % 2) * (skw + gap), math.floor((i - 1) / 2) * step, skw, h32, cf)
  end
  place(self, n.skill_clear, 0, math.ceil(#n.skill_btns / 2) * step, iw, h32, cf)
  place(self, n.imm_label, 0, 0, iw, h32, cf)
  for i = 1, #n.imm_btns do place(self, n.imm_btns[i], (i - 1) * (skw + gap), step, skw, h32, cf) end
  for i = 1, #n.quick_btns do place(self, n.quick_btns[i], 0, (i - 1) * step, iw, h32, cf) end
end

---@param sw number
---@param sh number
---@return boolean
function GmPanel:Relayout(sw, sh) return PanelBase.relayout(self, sw, sh, nil, "GmPanel", false) end

---@param builder ClientPanelScope
function GmPanel:attach_spoke(builder)
  PanelBase.assert_init(self, "GmPanel", "GM 面板")
  local entry = builder:call(Spoke.Memo.new(function(read)
    read:d(self._revision)
    return not self._m.backing.open and read:d(self._entry_visible)
  end))
  PanelBase.effect(self, builder, function(panel, effect)
    effect:d(panel._revision)
    effect:d(panel._stat_revision)
    PanelBase.apply_layout(panel, effect:d(panel._width), effect:d(panel._height), layout_nodes)
    local view, sv, n = panel._view, panel._m.stat_view, panel._m.nodes
    local expanded = view.open
    expect(panel, n.toggle, "set_visible", effect:d(entry))
    expect(panel, n.drawer, "set_visible", expanded)
    set_visible_list(panel, n.drawer_parts, expanded)
    for _, tv in ipairs(panel._tab_views) do
      local active, visible = view.tab == tv.id, expanded and view.tab == tv.id
      expect(panel, tv.button, "set_visible", expanded)
      expect(panel, tv.button, "set_rgba", active and Colors.GM_TAB_ACTIVE or Colors.GM_TAB_INACTIVE)
      expect(panel, tv.button, "set_text_color", active and Colors.GM_TEXT or Colors.GM_SUB)
      expect(panel, tv.page, "set_visible", visible)
      set_visible_list(panel, tv.controls, visible)
      for _, btn in ipairs(tv.actions) do
        expect(panel, btn, "set_visible", visible)
        expect(panel, btn, "set_disabled", not visible)
      end
    end
    expect(panel, n.status, "set_text", view.status)
    PanelBase.project_snake_stats(panel, sv, n.body_sv, n.body_segv,
      n.attr_rows[1].value, n.attr_rows[2].value, n.attr_rows[3].value)
  end)
end

return GmPanel
