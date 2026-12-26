-- 客户端面板共享底座：统一类型签名、只读视图、版本化写槽/Spoke 运行时、建树原语、文本缓存与技能真源。
local Kernel = require("common.arena_rules.api")
local Spoke = require("common.packages.spoke.api")
local Tokens = require("client.arena_panels.ui_tokens")
local Layout = require("client.arena_panels.ui_layout")

local LayoutUtil = Layout.Util
local round4, scaled_font, valid_resolution = LayoutUtil.round4, LayoutUtil.scaled_font, LayoutUtil.valid_resolution
local freeze, ASSET, RO_PREFIX, MIN_FONT_SIZE = Kernel.freeze, Tokens.ASSET, "只读视图，禁止修改字段: ", 12

---@class ClientPanelNode
---@field set_text fun(self: ClientPanelNode, text: string)
---@field set_visible fun(self: ClientPanelNode, visible: boolean)
---@field set_position fun(self: ClientPanelNode, x: number, y: number)
---@field set_size fun(self: ClientPanelNode, width: number, height: number)
---@field set_font_size fun(self: ClientPanelNode, size: integer)
---@field set_image (fun(self: ClientPanelNode, image: string))?
---@field set_color (fun(self: ClientPanelNode, r: integer, g: integer, b: integer))?
---@field set_rgba (fun(self: ClientPanelNode, rgba: table))?
---@field set_text_color (fun(self: ClientPanelNode, rgba: table))?
---@field set_disabled (fun(self: ClientPanelNode, disabled: boolean))?
---@field on_click (fun(self: ClientPanelNode, callback: fun()): boolean?)?

---@class ClientPanelFactory
---@field create_container (fun(self: ClientPanelFactory, name: string, options: table?): ClientPanelNode?)?
---@field create_label (fun(self: ClientPanelFactory, name: string, options: table?): ClientPanelNode?)?
---@field create_image (fun(self: ClientPanelFactory, name: string, options: table?): ClientPanelNode?)?
---@field create_button (fun(self: ClientPanelFactory, name: string, options: table?): ClientPanelNode?)?
---@field set_layout_size (fun(self: ClientPanelFactory, screen_width: number, screen_height: number))?
---@field dispose (fun(self: ClientPanelFactory))?
---@field _flush_panel (fun(self: ClientPanelFactory))?

---@class ClientPanelScope
---@field call fun(self: ClientPanelScope, epoch: any): any
---@field ports fun(self: ClientPanelScope): ClientPanelTickPorts

---@class ClientPanelTickPorts
---@field request_tick fun(self: ClientPanelTickPorts)

---@class ClientPanelRuntime
---@field _factory ClientPanelFactory
---@field _frame ClientUiLayoutFrame
---@field _projection { by_node: table, slots: table[] }
---@field _width SpokeState
---@field _height SpokeState
---@field _layout_width number?
---@field _layout_height number?
---@field _initialized boolean?
---@field _disposed boolean?
---@field _retry_state SpokeState
---@field _view table
---@field attach_spoke fun(self: ClientPanelRuntime, builder: ClientPanelScope)

local PanelBase = {}

-- 10 种头顶技能单一真源：名称与官方图标均由此派生，供 HUD 与 GM 共用。
local SKILL_SPECS = {
  { "InkBomb", "墨汁炸弹", ASSET.ICON_INK_BOMB }, { "FireRing", "火环", ASSET.ICON_FIRE_RING },
  { "MudSwamp", "泥巴沼泽", ASSET.ICON_MUD_SWAMP }, { "AutoTurret", "自动炮台", ASSET.ICON_AUTO_TURRET },
  { "Scalpel", "手术刀", ASSET.ICON_SCALPEL }, { "GoldenBell", "金钟罩", ASSET.ICON_GOLDEN_BELL },
  { "Vacuum", "吸尘器", ASSET.ICON_VACUUM }, { "SpeedBoots", "飞毛腿", ASSET.ICON_SPEED_BOOTS },
  { "Giantize", "巨大化", ASSET.ICON_GIANTIZE }, { "DisguiseMine", "伪装地雷", ASSET.ICON_DISGUISE_MINE },
}
PanelBase.SKILL_LIST, PanelBase.SKILL_NAMES, PanelBase.SKILL_ICONS = {}, {}, {}
for i, s in ipairs(SKILL_SPECS) do
  PanelBase.SKILL_LIST[i] = { id = s[1], label = s[2], icon = s[3] }
  PanelBase.SKILL_NAMES[s[1]], PanelBase.SKILL_ICONS[s[1]] = s[2], s[3]
end

-- 预热常用整数与倒计时文本，确保面板 Update/Relayout 热路径零表构造、零字符串拼接。
local NUMBER_CACHE, TENTHS_CACHE, PAIR_CACHE = {}, {}, {}
for v = 0, 1024 do NUMBER_CACHE[v] = tostring(v) end
for t = 0, 600 do TENTHS_CACHE[t] = tostring(math.floor(t / 10)) .. "." .. tostring(t % 10) .. "s" end

---@param skill string?
---@return string?
function PanelBase.skill_name(skill) return PanelBase.SKILL_NAMES[skill] or skill end

---@generic T
---@param backing T
---@return T
function PanelBase.readonly(backing) return freeze(backing, RO_PREFIX, true) end

local function cached(t, k, v)
  t[k] = v
  return v
end

function PanelBase.number_text(v) return NUMBER_CACHE[v] or cached(NUMBER_CACHE, v, tostring(v)) end

function PanelBase.ticks_text(remaining_ticks, tick_rate, max_tenths)
  local ticks = (remaining_ticks or 0) > 0 and remaining_ticks or 0
  local tenths = math.max(0, math.ceil(ticks * 10 / tick_rate))
  if max_tenths ~= nil and tenths > max_tenths then tenths = max_tenths end
  return TENTHS_CACHE[tenths]
    or cached(TENTHS_CACHE, tenths, tostring(math.floor(tenths / 10)) .. "." .. tostring(tenths % 10) .. "s")
end

function PanelBase.pair_text(group, k1, k2, sep)
  local g = PAIR_CACHE[group] or cached(PAIR_CACHE, group, {})
  local sub = g[k2] or cached(g, k2, {})
  return sub[k1] or cached(sub, k1, tostring(k1) .. sep .. tostring(k2))
end

function PanelBase.is_int_range(v, lo, hi)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
    and v == math.floor(v) and v >= lo and v <= hi
end

function PanelBase.find_local_snake(source, local_account_id)
  if type(source) ~= "table" or type(source.snakes) ~= "table" then return nil end
  local snakes, eid = source.snakes, source.local_entity_id
  if eid == nil and type(source.local_player) == "table" then
    eid = source.local_player.entity_id
    if local_account_id == nil then local_account_id = source.local_player.account_id end
  end
  local key, target = eid ~= nil and "entity_id" or "account_id", eid ~= nil and eid or local_account_id
  if target == nil then return nil end
  for i = 1, #snakes do
    if snakes[i] ~= nil and snakes[i][key] == target then return snakes[i] end
  end
  return nil
end

local EMPTY_ATTRS = { speed_tier = 0, size_tier = 0, magnet_tier = 0 }

-- HUD 与 GM 共享蛇体 5 项基础统计结构，保证初始态与热路径同步遵循单一真源。
function PanelBase.new_snake_stats()
  local zero = PanelBase.number_text(0)
  local attr = {
    speed_tier = 0, size_tier = 0, magnet_tier = 0,
    speed_tier_text = zero, size_tier_text = zero, magnet_tier_text = zero,
  }
  return {
    has_snake = false, score = 0, score_text = zero, segment_count = 0, segment_count_text = zero,
    attributes = PanelBase.readonly(attr),
  }, attr
end

function PanelBase.sync_snake_stats(b, attr, snake)
  local sa = snake and snake.attributes or EMPTY_ATTRS
  local score = snake and snake.score or 0
  local seg = snake and type(snake.segments) == "table" and #snake.segments or 0
  local sp, sz, mg = sa.speed_tier or 0, sa.size_tier or 0, sa.magnet_tier or 0
  local changed = b.has_snake ~= (snake ~= nil) or b.score ~= score or b.segment_count ~= seg
    or attr.speed_tier ~= sp or attr.size_tier ~= sz or attr.magnet_tier ~= mg
  b.has_snake, b.score, b.score_text = snake ~= nil, score, PanelBase.number_text(score)
  b.segment_count, b.segment_count_text = seg, PanelBase.number_text(seg)
  attr.speed_tier, attr.speed_tier_text = sp, PanelBase.number_text(sp)
  attr.size_tier, attr.size_tier_text = sz, PanelBase.number_text(sz)
  attr.magnet_tier, attr.magnet_tier_text = mg, PanelBase.number_text(mg)
  return changed
end

function PanelBase.project_snake_stats(panel, sv, score_n, seg_n, sp_n, sz_n, mg_n)
  local attr = sv.attributes
  PanelBase.expect(panel, score_n, "set_text", sv.score_text)
  PanelBase.expect(panel, seg_n, "set_text", sv.segment_count_text)
  PanelBase.expect(panel, sp_n, "set_text", attr.speed_tier_text)
  PanelBase.expect(panel, sz_n, "set_text", attr.size_tier_text)
  PanelBase.expect(panel, mg_n, "set_text", attr.magnet_tier_text)
end

---@return integer
function PanelBase.s4(base, scale, min_v) return math.max(min_v, round4(base * scale)) end

function PanelBase.max1(v) return v < 1 and 1 or v end

---@return integer
function PanelBase.font(base, scale) return scaled_font(base, scale, MIN_FONT_SIZE) end

function PanelBase.bump(state) state:set(state:now() + 1) end

function PanelBase.base(factory, name, methods, fields, cls)
  local ok = type(factory) == "table"
  if ok then
    for i = 1, #methods do
      if type(factory[methods[i]]) ~= "function" then
        ok = false
        break
      end
    end
  end
  if not ok then error(name .. ".new 需要注入提供 " .. table.concat(methods, "/") .. " 的 UI 工厂", 3) end
  fields._factory = factory._for_panel and factory:_for_panel() or factory
  fields._initialized, fields._frame, fields._projection = false, Layout.new_frame(), { by_node = {}, slots = {} }
  fields._retry_state, fields._width, fields._height = Spoke.State.new(0), Spoke.State.new(0), Spoke.State.new(0)
  return setmetatable(fields, cls)
end

function PanelBase.assert_init(panel, name, attach_label)
  if attach_label ~= nil then
    if not panel._initialized or panel._spoke_attached or panel._disposed then
      error(attach_label .. "必须已初始化、未挂接且未释放", 3)
    end
  elseif not panel._initialized then
    error(name .. " 需先调用 Init", 3)
  end
end

function PanelBase.begin_init(panel) return not panel._initialized and not panel._disposed end

function PanelBase.dispose(panel)
  local tree = panel._owned_spoke_tree
  panel._disposed, panel._owned_spoke_tree = true, nil
  if panel._factory._stop_panel_writes ~= nil then panel._factory:_stop_panel_writes() end
  if tree ~= nil then tree:dispose() end
end

-- 顶层节点需传 root_height = sh，使画幅高度变化时驱动引擎左下原点坐标刷新。
function PanelBase.expect(panel, node, method, first, second, root_height)
  local proj = panel._projection
  local fields = proj.by_node[node]
  if fields == nil then
    fields = {}
    proj.by_node[node] = fields
  end
  local slot = fields[method]
  if slot == nil then
    slot = { node = node, method = method, depth = 0, vversion = 0, dirty = true }
    fields[method], proj.slots[#proj.slots + 1] = slot, slot
  end
  if slot.v1 ~= first or slot.v2 ~= second or slot.root_height ~= root_height then
    slot.v1, slot.v2, slot.root_height, slot.vversion, slot.dirty = first, second, root_height, slot.vversion + 1, true
  end
end

local function write_slot(panel, slot)
  repeat
    local ver = slot.vversion
    if slot.in_version == ver then return end
    local prev, first, second = slot.in_version, slot.v1, slot.v2
    slot.in_version, slot.depth, slot.attempted_version = ver, slot.depth + 1, ver
    local ok, res = pcall(slot.node[slot.method], slot.node, first, second)
    slot.depth, slot.in_version = slot.depth - 1, prev
    local cur = ver == slot.vversion
    slot.has_ok = cur and ok and res ~= false
    slot.dirty = not slot.has_ok
    if slot.has_ok then slot.last1, slot.last2 = first, second end
    if cur then return end
  until panel._disposed
end

function PanelBase.init_field(panel, node, method, value)
  PanelBase.expect(panel, node, method, value)
  write_slot(panel, panel._projection.by_node[node][method])
end

local function mk(panel, creator, name, options, text, vis_mode, disabled_slot, track_list)
  local fn = panel._factory[creator]
  local node = fn ~= nil and fn(panel._factory, name, options) or nil
  if node == nil then error("UI 工厂创建节点失败: " .. name, 4) end
  if text ~= nil then
    if vis_mode == "direct_text" then
      node:set_text(text)
    else
      PanelBase.init_field(panel, node, "set_text", text)
    end
  end
  local mode = vis_mode == "direct_text" and "direct" or vis_mode
  if mode == "slot" then
    PanelBase.init_field(panel, node, "set_visible", false)
  elseif mode == "direct" then
    node:set_visible(false)
  end
  if disabled_slot and node.set_disabled ~= nil then PanelBase.init_field(panel, node, "set_disabled", true) end
  if track_list ~= nil then track_list[#track_list + 1] = node end
  return node
end

function PanelBase.create_image(p, n, o, v, tr) return mk(p, "create_image", n, o, nil, v, false, tr) end

function PanelBase.create_container(p, n, o, v, tr) return mk(p, "create_container", n, o, nil, v, false, tr) end

-- 统一标签创建：直接收口 align_v="center" 与字阶/层级/初始文本与写槽语义。
function PanelBase.create_label(panel, name, parent, color, bold, size, align, z, text, mode, track, opt_text)
  local opts = {
    parent = parent, color = color, bold = bold, font_size = size,
    align_h = align, align_v = align ~= nil and "center" or nil, z_order = z, text = opt_text,
  }
  return mk(panel, "create_label", name, opts, text, mode or "slot", false, track)
end

function PanelBase.create_button(p, n, o, t, v, d, r) return mk(p, "create_button", n, o, t, v or "slot", d, r) end

function PanelBase.modal_shell(panel, prefix, parent, vis_mode, track_list)
  local mask = PanelBase.create_image(panel, prefix .. "_modal_mask", {
    parent = parent, image = ASSET.MODAL_MASK, color = Tokens.COLOR.TINT_WHITE,
    opacity = Tokens.OPACITY.MODAL_MASK, touch_enabled = true, swallow_touch = true, z_order = Tokens.Z.MODAL_MASK,
  }, vis_mode, track_list)
  local bg = PanelBase.create_image(panel, prefix .. "_modal_bg", {
    parent = parent, image = ASSET.MODAL_PANEL, color = Tokens.COLOR.TINT_WHITE, opacity = Tokens.OPACITY.SOLID,
    stretch = Tokens.STRETCH.MODAL_PANEL, z_order = Tokens.Z.MODAL_PANEL,
  }, vis_mode, track_list)
  return mask, bg
end

function PanelBase.card_opts(parent, color, z_order, stretch, opacity)
  return {
    parent = parent, image = ASSET.ROUND_RECT, color = color, opacity = opacity,
    stretch = stretch or Tokens.STRETCH.SUB_CARD, z_order = z_order or Tokens.Z.MODAL_CARD,
  }
end

-- 原地几何投影：仅按非空参数写入对应字段，不构造临时表。
function PanelBase.place(panel, node, x, y, w, h, font_size, root_height)
  if node == nil then return end
  if x ~= nil and y ~= nil then PanelBase.expect(panel, node, "set_position", x, y, root_height) end
  if w ~= nil and h ~= nil then PanelBase.expect(panel, node, "set_size", w, h) end
  if font_size ~= nil then PanelBase.expect(panel, node, "set_font_size", font_size) end
end

function PanelBase.set_visible_list(p, ns, v) for i = 1, #ns do PanelBase.expect(p, ns[i], "set_visible", v) end end

function PanelBase.set_visible(panel, name, visible, fallback)
  if panel._disposed then return true end
  PanelBase.assert_init(panel, name)
  panel._visible:set(visible == true)
  PanelBase.sync(panel, fallback)
  return true
end

local function write_res(panel, w, h)
  panel._width:set(w)
  panel._height:set(h)
end

-- disposed_first 区分两组既有边界契约：选色/HUD 释放后不检查初始化直接校验画幅，其余先检查初始化。
function PanelBase.relayout(panel, sw, sh, fallback, name, disposed_first)
  if disposed_first and panel._disposed then return valid_resolution(sw) and valid_resolution(sh) end
  if not panel._initialized then error(name .. " 需先调用 Init", 3) end
  if not valid_resolution(sw) or not valid_resolution(sh) then return false end
  if panel._disposed then return true end
  Spoke.batch(write_res, panel, sw, sh)
  return PanelBase.sync(panel, fallback)
end

function PanelBase.apply_layout(panel, width, height, layout_fn, extra)
  if not valid_resolution(width) or not valid_resolution(height) then return false end
  if width == panel._layout_width and height == panel._layout_height then return false end
  if panel._factory.set_layout_size ~= nil then panel._factory:set_layout_size(width, height) end
  layout_fn(panel, width, height, extra)
  panel._layout_width, panel._layout_height = width, height
  return true
end

local function reconcile(panel, retry)
  for _, slot in ipairs(panel._projection.slots) do
    if panel._disposed then return end
    local ok = slot.depth == 0 and not slot.dirty and slot.has_ok and slot.last1 == slot.v1 and slot.last2 == slot.v2
    if not ok and (retry or slot.depth > 0 or slot.attempted_version ~= slot.vversion) then write_slot(panel, slot) end
  end
end

function PanelBase.clean(panel)
  if panel._disposed or panel._projection_error ~= nil then return false end
  for _, slot in ipairs(panel._projection.slots) do
    if slot.dirty and slot.depth == 0 then return false end
  end
  return true
end

function PanelBase.hidden(panel)
  local has_vis = false
  for _, slot in ipairs(panel._projection.slots) do
    if slot.method == "set_visible" then
      if slot.v1 ~= false or slot.dirty or slot.depth > 0 then return false end
      has_vis = true
    end
  end
  return has_vis
end

function PanelBase.request_retry(panel)
  if panel._retry_ports ~= nil and not panel._disposed and not PanelBase.clean(panel) then
    PanelBase.bump(panel._retry_state)
    panel._retry_ports:request_tick()
  end
end

local function project_slots(panel, derive, input, retry)
  derive(panel, input)
  reconcile(panel, retry)
end

local function project(panel, derive, input, retry)
  local notify = panel._factory._panel_projected
  local was_hidden, prev = notify ~= nil and PanelBase.hidden(panel), panel._in_projection
  panel._in_projection = true
  local ok, err = pcall(project_slots, panel, derive, input, retry)
  panel._in_projection, panel._projection_error = prev, not ok and err or nil
  if notify ~= nil and not panel._disposed and not was_hidden and PanelBase.hidden(panel) then
    notify(panel._factory)
  end
end

local function flush_owned(panel, tree)
  if not tree:has_pending() then return end
  local prev = panel._in_own_flush
  panel._in_own_flush = true
  local ok, err = pcall(tree.flush, tree)
  panel._in_own_flush = prev
  if not ok or tree.fault ~= nil then error(tostring(tree.fault or err), 0) end
end

function PanelBase.sync(panel, fallback)
  if panel._disposed then return false end
  if panel._in_projection or panel._in_own_flush then
    if fallback == nil then return true end
    project(panel, fallback, nil, true)
    return PanelBase.clean(panel)
  end
  if not panel._spoke_attached then
    local tree, fault = Spoke.SpokeTree.spawn_manual(
      Spoke.LambdaEpoch.new(function(b) panel:attach_spoke(b) end), nil, { rollback_on_error = true })
    if fault ~= nil then error(tostring(fault), 0) end
    panel._owned_spoke_tree = tree
  end
  local tree = panel._owned_spoke_tree
  if tree == nil then
    if panel._factory._slot_key == nil then PanelBase.request_retry(panel) end
    return true
  end
  if fallback == nil or panel._projection_error ~= nil then PanelBase.request_retry(panel) end
  flush_owned(panel, tree)
  if not PanelBase.clean(panel) and not panel._disposed then
    if fallback == nil then
      PanelBase.request_retry(panel)
      flush_owned(panel, tree)
    elseif panel._projection_error == nil then
      local prev = panel._in_projection
      panel._in_projection = true
      local ok, err = pcall(reconcile, panel, true)
      panel._in_projection = prev
      if not ok then error(err, 0) end
    end
  end
  return PanelBase.clean(panel)
end

function PanelBase.effect(panel, builder, derive)
  panel._spoke_attached, panel._retry_ports, panel._retry_revision = true, builder:ports(), panel._retry_state:now()
  local first = true
  builder:call(Spoke.Effect.new(function(effect)
    if panel._disposed then return end
    local rev = effect:d(panel._retry_state)
    local retry = rev ~= panel._retry_revision
      or (first and panel._owned_spoke_tree == nil and panel._factory._slot_key == nil)
    first, panel._retry_revision = false, rev
    project(panel, derive, effect, retry)
  end))
end

function PanelBase.bind_runtime(cls)
  cls.view = function(panel) return panel._view end
  cls.dispose, cls._projection_clean = PanelBase.dispose, PanelBase.clean
  cls._projection_hidden, cls._request_projection_retry = PanelBase.hidden, PanelBase.request_retry
end

return PanelBase
