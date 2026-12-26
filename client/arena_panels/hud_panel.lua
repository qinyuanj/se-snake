-- EggyUI HUD 面板：Init 经注入工厂创建并缓存节点句柄，运行期只原地更新文本与布局字段。
--
-- 信息密度：左侧冷暗主卡展开 5 行（积分、蛇身节、速度、体型、吸收）+ 下方 6 行状态卡（无激活时整卡隐藏）；
-- 右上头顶技能卡在未持有技能时整卡隐藏，持有技能时显示圆形底槽与图标。
local Kernel = require("common.arena_rules.api")
local Spoke = require("common.packages.spoke.api")
local Tokens = require("client.arena_panels.ui_tokens")
local Layout = require("client.arena_panels.ui_layout")
local PanelBase = require("client.arena_panels.panel_base")

local TICK_RATE, SKILL_ICONS = Kernel.Config.TICK_RATE, PanelBase.SKILL_ICONS
local expect, place, s4, font, max1 = PanelBase.expect, PanelBase.place, PanelBase.s4, PanelBase.font, PanelBase.max1
local round4, set_visible_list = Layout.Util.round4, PanelBase.set_visible_list

local EMPTY_TEXT, MUD_SLOWED_TEXT = "", "生效中"
local REQUIRED_METHODS = { "create_label", "create_image" }
local STAT_ROWS = {
  { id = "score", label = "积分" }, { id = "segments", label = "蛇身节" },
  { id = "speed", label = "速度", accent = true }, { id = "size", label = "体型", accent = true },
  { id = "magnet", label = "吸收", accent = true },
}
local STATUS_ROWS = {
  { id = "speed_boots", label = "飞毛腿", icon = SKILL_ICONS.SpeedBoots, field = "speed_boots_ticks" },
  { id = "giantize", label = "巨大化", icon = SKILL_ICONS.Giantize, field = "giantize_ticks" },
  { id = "vacuum", label = "吸尘器", icon = SKILL_ICONS.Vacuum, field = "vacuum_ticks" },
  { id = "golden_bell", label = "金钟罩", icon = SKILL_ICONS.GoldenBell, field = "golden_bell_ticks" },
  { id = "mud_swamp", label = "泥巴沼泽", icon = SKILL_ICONS.MudSwamp, field = "mud_slowed", mud = true },
  { id = "protection", label = "出生保护", field = "protection_ticks" },
}
local EMPTY_BUFFS = {
  speed_boots_ticks = 0, giantize_ticks = 0, vacuum_ticks = 0,
  golden_bell_ticks = 0, protection_ticks = 0, mud_slowed = false,
}

---@class ClientHudPanel: ClientPanelRuntime
---@field _m table
---@field _revision SpokeState
---@field _visible SpokeState
---@field _sl table
---@field _stat_rows table[]
---@field _status_rows table[]
---@field _skill_nodes ClientPanelNode[]
local HudPanel = {}
HudPanel.__index = HudPanel
PanelBase.bind_runtime(HudPanel)

local function write_status(entry, def, value)
  if def.mud then
    local slowed = value == true
    entry.active, entry.remaining_ticks, entry.remaining_s = slowed, nil, nil
    entry.text = slowed and MUD_SLOWED_TEXT or EMPTY_TEXT
    return
  end
  local rem = (value or 0) > 0 and value or 0
  entry.active, entry.remaining_ticks, entry.remaining_s = rem > 0, rem, rem / TICK_RATE
  entry.text = PanelBase.ticks_text(rem, TICK_RATE)
end

---@param factory ClientPanelFactory
---@return ClientHudPanel
function HudPanel.new(factory)
  local backing, attr = PanelBase.new_snake_stats()
  local st = { {}, {}, {}, {}, {}, {} }
  for i, def in ipairs(STATUS_ROWS) do write_status(st[i], def, 0) end
  backing.buffs = PanelBase.readonly({
    speed_boots = PanelBase.readonly(st[1]), giantize = PanelBase.readonly(st[2]),
    vacuum = PanelBase.readonly(st[3]), golden_bell = PanelBase.readonly(st[4]),
  })
  backing.debuffs = PanelBase.readonly({ mud_swamp = PanelBase.readonly(st[5]) })
  backing.protection = PanelBase.readonly(st[6])
  return PanelBase.base(factory, "HudPanel", REQUIRED_METHODS, {
    _m = { backing = backing, attr = attr, status = st, mask = 0 },
    _view = PanelBase.readonly(backing), _revision = Spoke.State.new(0), _visible = Spoke.State.new(),
    _sl = { ready = false }, _stat_rows = {}, _stat_vis = {}, _status_rows = {}, _skill_nodes = {},
  }, HudPanel)
end

---@return ClientHudPanel
function HudPanel:Init()
  if not PanelBase.begin_init(self) then return self end
  local C, F, Z, cl = Tokens.COLOR, Tokens.FONT_SIZE, Tokens.Z, PanelBase.create_label
  local ZC = Z.HUD_CONTENT

  local function bg(name)
    local opts = PanelBase.card_opts(nil, C.HUD_SURFACE, Z.HUD_BG, Tokens.STRETCH.HUD_CARD, Tokens.OPACITY.HUD_SURFACE)
    return PanelBase.create_image(self, name, opts, "direct")
  end
  local card_bg, status_bg, skill_bg = bg("hud_card_bg"), bg("hud_status_bg"), bg("hud_skill_bg")
  local sv = { card_bg }
  self._card_bg, self._status_bg, self._stat_vis = card_bg, status_bg, sv
  for i, key in ipairs(STAT_ROWS) do
    local p, vc = "stat_" .. key.id, key.accent and C.HUD_ACCENT or C.HUD_TEXT
    self._stat_rows[i] = {
      caption = cl(self, p .. "_caption", card_bg, C.HUD_LABEL, false, F.CAPTION, "left", ZC, key.label, "direct", sv),
      value = cl(self, p .. "_value", card_bg, vc, true, F.BODY, "right", ZC, EMPTY_TEXT, "direct_text", sv),
    }
  end
  local sk_cap = cl(self, "skill_caption", skill_bg, C.HUD_ACCENT, true, F.CAPTION, "center", ZC, "头顶技能", "direct")
  local sk_slot = PanelBase.create_image(self, "skill_slot_bg", {
    parent = skill_bg, image = Tokens.ASSET.SKILL_SLOT, color = C.HUD_SLOT, z_order = ZC,
  }, "direct")
  local sk_icon = PanelBase.create_image(self, "skill_icon", {
    parent = skill_bg, image = EMPTY_TEXT, z_order = Z.HUD_ACCENT,
  }, "direct")
  if sk_icon.set_image ~= nil then sk_icon:set_image(EMPTY_TEXT) end
  local sk_name = cl(self, "skill_name", skill_bg, C.HUD_TEXT, true, F.CAPTION, "center", ZC, EMPTY_TEXT, "direct_text")
  self._skill_icon, self._skill_nodes = sk_icon, { skill_bg, sk_cap, sk_slot, sk_name }

  for i, key in ipairs(STATUS_ROWS) do
    local p, img = "status_" .. key.id, key.icon or EMPTY_TEXT
    local icon = PanelBase.create_image(self, p .. "_icon", { parent = status_bg, image = img, z_order = ZC }, "direct")
    if icon.set_image ~= nil then icon:set_image(img) end
    self._status_rows[i] = {
      icon = icon, icon_image = img,
      name = cl(self, p .. "_name", status_bg, C.HUD_LABEL, false, F.CAPTION, "left", ZC, key.label, "direct"),
      time = cl(self, p .. "_time", status_bg, C.HUD_TEXT, true, F.CAPTION, "right", ZC, EMPTY_TEXT, "direct_text"),
    }
  end
  self._initialized = true
  return self
end

local function layout_nodes(self, sw, sh)
  Layout.compute_into(sw, sh, self._frame)
  local f = self._frame
  local scale, pad, row_h, row_gap = f.scale, f.hud_pad, f.hud_row_height, f.hud_row_gap
  local vgap, cap_f, val_f = s4(8, scale, 4), font(Tokens.FONT_SIZE.CAPTION, scale), font(Tokens.FONT_SIZE.BODY, scale)

  local card = f.hud_card
  place(self, self._card_bg, card.x, card.y, card.w, card.h, nil, sh)
  local inner_w, cap_w = card.w - pad * 2, s4(72, scale, 48)
  if cap_w > inner_w - vgap - 32 then cap_w = math.max(32, math.floor(inner_w * 0.48)) end
  local val_w = math.tointeger(max1(inner_w - cap_w - vgap))
  for i = 1, #self._stat_rows do
    local row, ry = self._stat_rows[i], pad + (i - 1) * (row_h + row_gap)
    place(self, row.caption, pad, ry, cap_w, row_h, cap_f)
    place(self, row.value, pad + cap_w + vgap, ry, val_w, row_h, val_f)
  end

  local st, sl = f.hud_status, self._sl
  place(self, self._status_bg, st.x, st.y, st.w, st.h, nil, sh)
  local s_pad, s_h, s_gap = f.status_pad, f.status_row_height, f.status_row_gap
  local s_in_w, icon_sz = st.w - s_pad * 2, math.max(12, math.min(s_h, round4(24 * scale)))
  local name_w = math.min(s4(88, scale, 48), math.max(36, math.floor((s_in_w - icon_sz - vgap * 2) * 0.56)))
  local time_w = math.tointeger(max1(s_in_w - icon_sz - name_w - vgap * 2))
  local icon_off, name_x = math.floor((s_h - icon_sz) * 0.5), s_pad + icon_sz + vgap
  local time_x = name_x + name_w + vgap
  for i = 1, #self._status_rows do
    local row, ry = self._status_rows[i], s_pad + (i - 1) * (s_h + s_gap)
    place(self, row.icon, s_pad, ry + icon_off, icon_sz, icon_sz)
    place(self, row.name, name_x, ry, name_w, s_h, cap_f)
    place(self, row.time, time_x, ry, time_w, s_h, cap_f)
  end
  sl.x, sl.y, sl.w, sl.full_h, sl.pad, sl.row_h, sl.gap = st.x, st.y, st.w, st.h, s_pad, s_h, s_gap
  sl.icon_off, sl.name_x, sl.time_x, sl.ready = icon_off, name_x, time_x, true

  local sk, sn = f.hud_skill, self._skill_nodes
  place(self, sn[1], sk.x, sk.y, sk.w, sk.h, nil, sh)
  local lbl_h, igap = s4(24, scale, 16), s4(8, scale, 4)
  local sk_w = assert(math.tointeger(max1(sk.w - pad * 2)))
  local max_slot = assert(math.tointeger(math.min(sk_w, sk.h - pad * 2 - lbl_h * 2 - igap * 2)))
  local slot_sz = math.max(24, math.min(round4(68 * scale), max_slot))
  local sicon_sz, slot_x, slot_y = math.max(16, slot_sz - 8), math.floor((sk.w - slot_sz) * 0.5), pad + lbl_h + igap
  local ioff = math.floor((slot_sz - sicon_sz) * 0.5)
  place(self, sn[2], pad, pad, sk_w, lbl_h, cap_f)
  place(self, sn[3], slot_x, slot_y, slot_sz, slot_sz)
  place(self, self._skill_icon, slot_x + ioff, slot_y + ioff, sicon_sz, sicon_sz)
  place(self, sn[4], pad, slot_y + slot_sz + igap, sk_w, lbl_h, cap_f)
end

local function project(self, width, height, visible, mask)
  if width == nil then
    width, height, visible, mask = self._width:now(), self._height:now(), self._visible:now() == true, self._m.mask
  end
  local layout_changed = self._layout_width ~= width or self._layout_height ~= height
  PanelBase.apply_layout(self, width, height, layout_nodes)
  local sl = self._sl
  if sl.ready and (layout_changed or sl.mask ~= mask) then
    local active = 0
    for i = 1, #self._status_rows do
      local row = self._status_rows[i]
      if mask & (1 << (i - 1)) ~= 0 then
        active = active + 1
        local ry = sl.pad + (active - 1) * (sl.row_h + sl.gap)
        place(self, row.icon, sl.pad, ry + sl.icon_off)
        place(self, row.name, sl.name_x, ry)
        place(self, row.time, sl.time_x, ry)
      end
    end
    local box_h = active > 0 and (sl.pad * 2 + active * sl.row_h + (active - 1) * sl.gap) or sl.full_h
    place(self, self._status_bg, sl.x, sl.y, sl.w, box_h, nil, self._layout_height)
    sl.mask = mask
  end
  local view, stat_rows, sn = self._view, self._stat_rows, self._skill_nodes
  local icon, skill_shown = SKILL_ICONS[view.held_skill], visible and view.held_skill ~= nil
  set_visible_list(self, self._stat_vis, visible)
  set_visible_list(self, sn, skill_shown)
  expect(self, self._skill_icon, "set_visible", skill_shown and icon ~= nil and icon ~= EMPTY_TEXT)
  expect(self, sn[4], "set_text", view.held_skill_name or EMPTY_TEXT)
  expect(self, self._skill_icon, "set_image", icon or EMPTY_TEXT)

  local shown_mask = visible and mask or 0
  expect(self, self._status_bg, "set_visible", visible and shown_mask ~= 0)
  for i = 1, #self._status_rows do
    local row, entry = self._status_rows[i], self._m.status[i]
    local row_shown = visible and (shown_mask & (1 << (i - 1)) ~= 0)
    expect(self, row.name, "set_visible", row_shown)
    expect(self, row.time, "set_visible", row_shown)
    expect(self, row.icon, "set_visible", row_shown and row.icon_image ~= EMPTY_TEXT)
    expect(self, row.time, "set_text", entry.active and entry.text or EMPTY_TEXT)
  end
  PanelBase.project_snake_stats(self, view, stat_rows[1].value, stat_rows[2].value,
    stat_rows[3].value, stat_rows[4].value, stat_rows[5].value)
end

---@param source table?
---@return table
function HudPanel:Update(source)
  if self._disposed then return self._view end
  PanelBase.assert_init(self, "HudPanel")
  local snake, m = PanelBase.find_local_snake(source), self._m
  local b, sb = m.backing, snake and snake.buffs or EMPTY_BUFFS
  local skill = snake and snake.held_skill or nil
  local changed = PanelBase.sync_snake_stats(b, m.attr, snake) or b.held_skill ~= skill
  b.held_skill = skill
  b.held_skill_name = skill ~= nil and PanelBase.skill_name(skill) or nil
  b.held_skill_icon = skill ~= nil and SKILL_ICONS[skill] or nil

  local mask = 0
  for i = 1, #STATUS_ROWS do
    local def, entry = STATUS_ROWS[i], m.status[i]
    if def.mud then
      local active = sb[def.field] == true
      if entry.active ~= active then changed = true end
      write_status(entry, def, active)
    else
      local raw = sb[def.field] or 0
      if entry.remaining_ticks ~= raw then changed = true end
      write_status(entry, def, raw)
    end
    if entry.active then mask = mask | (1 << (i - 1)) end
  end
  m.mask = mask
  if changed then PanelBase.bump(self._revision) end
  if self._visible:now() == nil then self._visible:set(true) end
  PanelBase.sync(self, project)
  return self._view
end

---@param visible boolean
---@return boolean
function HudPanel:set_visible(visible) return PanelBase.set_visible(self, "HudPanel", visible, project) end

---@param sw number
---@param sh number
---@return boolean
function HudPanel:Relayout(sw, sh) return PanelBase.relayout(self, sw, sh, project, "HudPanel", true) end

---@param builder ClientPanelScope
function HudPanel:attach_spoke(builder)
  PanelBase.assert_init(self, "HudPanel", "HUD 面板")
  local mask = builder:call(Spoke.Memo.new(function(memo)
    memo:d(self._revision)
    return self._m.mask
  end))
  PanelBase.effect(self, builder, function(panel, effect)
    effect:d(panel._revision)
    project(panel, effect:d(panel._width), effect:d(panel._height), effect:d(panel._visible) == true, effect:d(mask))
  end)
end

return HudPanel
