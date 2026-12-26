local Protocol = require("common.arena_messages.api").Protocol
local Kernel = require("common.arena_rules.api")
local UiKit = require("client.arena_panels.api")
local Channel = require("client.gate.channel")
local Input = require("client.gate.input")
local ArenaViewApi = require("client.arena_view.api")
local Spoke = require("common.packages.spoke.api")

local Bootstrap, T, CH = {}, UiKit.Tokens, Protocol.CHANNELS
---@type ClientBootstrapSession?
local active_session = nil
---@type fun(s: ClientBootstrapSession)
local flush_control

local M_COLOR, M_REVIVE, M_HUD, M_LB, M_GM = "SelectColor", "ReviveWaiting", "HUD", "Leaderboard", "DevGM"
-- 占位世界换算：待实机探针校准，不视为已证实的米与引擎单位换算事实。
local M2U, RES_POLL_FRAMES, ENTER_RETRY_S, MOUNT_RETRY_S = 1, 30, 0.6, 1
local DEV_GM_CHANNEL, LayoutUtil = Kernel.DevConfig.GM_CHANNEL, UiKit.LayoutUtil
local valid_resolution = LayoutUtil.valid_resolution
-- 进入战斗时隐藏不需要的原生 CoreGui 操控控件，仅保留自定义左下摇杆与右下技能键。
local DISABLED_CORE_GUI = {
  "Joystick", "JumpButton", "RollButton", "RushButton", "LiftButton", "BattleButton", "ResetButton",
}
local ALIGN_H, ALIGN_V = { center = "Center", right = "Right" }, { top = "Top", bottom = "Bottom" }
local DEFAULT_MESH_SPEC = { size = { x = 1, y = 1, z = 1 }, pivot = "center", tint1 = { r = 255, g = 255, b = 255 } }

local function is_finite(v) return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge end

local function get_service(name)
  if game == nil or type(game.GetService) ~= "function" then return nil end
  local ok, svc = pcall(game.GetService, game, name)
  return ok and svc or nil
end

local function safe_connect(sig, cb)
  if sig == nil or sig.Connect == nil then return nil end
  local ok, conn = pcall(sig.Connect, sig, function(...) pcall(cb, ...) end)
  return ok and conn or nil
end

local function safe_release(obj)
  local fn = obj ~= nil and (obj.Disconnect or obj.RemoveFromParent or obj.Destroy or obj.dispose) or nil
  if fn ~= nil then fn(obj) end
end

local function retain(list, rel, res)
  if res ~= nil then list[#list + 1], list[#list + 2] = rel, res end
  return res
end

local function release_all(list)
  while #list > 0 do
    local res, rel = table.remove(list), table.remove(list)
    pcall(rel, res)
  end
end

local function resolve_world(need_cam)
  local w = World
  if need_cam and w ~= nil and w.CurrentCamera ~= nil then return w.CurrentCamera end
  if not need_cam and w ~= nil and type(w.CreateUnit) == "function" then return w end
  local svc = get_service("World")
  if need_cam then return svc ~= nil and svc.CurrentCamera or nil end
  return (svc ~= nil and type(svc.CreateUnit) == "function") and svc or w
end

local function read_lp(players, want_uid)
  local lp = players.LocalPlayer
  if lp == nil then return nil end
  if want_uid then return lp.UserId end
  return lp.PlayerGui ~= nil and lp.PlayerGui.EuiManager or nil
end

local function resolve_player(want_uid)
  local players = get_service("Players")
  if players == nil then return nil end
  ---@type boolean, unknown
  local ok, val = pcall(read_lp, players, want_uid)
  return ok and val or nil
end

local function resolve_ui_root()
  ---@type table?
  local mgr = resolve_player(false)
  if mgr == nil then return nil, "eui_manager_unavailable" end
  local ok, root = pcall(function() return mgr:GetRootNode() end)
  if not ok or root == nil then return nil, "ui_root_unavailable" end
  return root
end

---@return number?, number?
local function read_device_resolution()
  ---@type table?
  local mgr = resolve_player(false)
  if mgr == nil or type(mgr.GetDeviceResolution) ~= "function" then return nil, nil end
  local ok, res = pcall(mgr.GetDeviceResolution, mgr)
  if not ok or res == nil or not valid_resolution(res.x) or not valid_resolution(res.y) then return nil, nil end
  return res.x, res.y
end

local function resolve_local_account_id()
  local uid = resolve_player(true)
  local id = uid ~= nil and tostring(uid) or ""
  return #id > 0 and Kernel.AccountToken.encode(id) or nil
end

local function read_touch_xy(t, k)
  local p = t[k]
  return p and p.x, p and p.y
end

local function read_touch_pos(t, k)
  if t == nil then return nil, nil end
  local ok, x, y = pcall(read_touch_xy, t, k)
  if ok and type(x) == "number" and type(y) == "number" then return x, y end
  return nil, nil
end

-- 面板层只下发 RGBA 表；引擎颜色构造只允许发生在宿主适配层。
local function to_color(c)
  return (type(c) == "table" and Color and Color.New) and Color.New(c[1], c[2], c[3], c[4] or 255) or nil
end

-- 九宫格安全钳制：上+下 必须小于高度，左+右 必须小于宽度，否则贴图折叠爆裂。
local function to_stretch(s, w, h)
  if type(s) ~= "table" or Vector4 == nil or Vector4.New == nil then return nil end
  local mv, mh = math.max(0, math.floor(h * 0.4)), math.max(0, math.floor(w * 0.4))
  return Vector4.New(math.min(s.top or 0, mv), math.min(s.bottom or 0, mv),
    math.min(s.left or 0, mh), math.min(s.right or 0, mh))
end

local function write_raw(node, field, ctor, a, b, c, d)
  if ctor == nil then
    node[field] = a
    return
  end
  node[field] = ctor(a, b, c, d)
end

-- 引擎 setter 可重入。同一属性以最后一次请求为准，只有成功写入的值可以跳过。
local function apply_field(slot)
  local fac = slot.adapter._factory
  local session = not fac._dedicated_panel and fac._session
  repeat
    if fac._disposed or fac._writes_stopped then
      if session then session.pending_controls[slot] = nil end
      return false
    end
    local revision, previous = slot.revision, slot.writing
    slot.writing = revision
    local ok = pcall(write_raw, slot.adapter._node, slot.field, slot.ctor, slot.a, slot.b, slot.c, slot.d)
    slot.writing = previous
    slot.clean = ok and revision == slot.revision
  until revision == slot.revision
  if session then
    if slot.clean then
      session.pending_controls[slot] = nil
    else
      session.pending_controls[slot] = session.control_pass
    end
  end
  return slot.clean
end

local function write_ui(ad, field, ctor, a, b, c, d)
  local fac = ad._factory
  if fac._disposed or fac._writes_stopped then return false end
  -- 面板由 PanelBase 按方法去重。父级重排和触摸反馈还会直接写坐标与颜色。
  if fac._dedicated_panel and field ~= "Position" and field ~= "Color" then
    return (pcall(write_raw, ad._node, field, ctor, a, b, c, d))
  end
  local slot = ad._fields[field]
  if not slot then
    slot = { adapter = ad, field = field, revision = 0 }
    ad._fields[field] = slot
  end
  if slot.ctor ~= ctor or slot.a ~= a or slot.b ~= b or slot.c ~= c or slot.d ~= d then
    slot.ctor, slot.a, slot.b, slot.c, slot.d = ctor, a, b, c, d
    slot.clean, slot.revision = false, slot.revision + 1
  end
  if slot.clean or slot.writing == slot.revision then return true end
  return apply_field(slot)
end

local function write_rgba(ad, field, c)
  if type(c) ~= "table" or Color == nil or Color.New == nil then return nil end
  return write_ui(ad, field, Color.New, c[1], c[2], c[3], c[4] or 255)
end

local function copy_rgba(c)
  if type(c) ~= "table" then return nil end
  local r, g, b, a = c[1], c[2], c[3], c[4] or 255
  return (type(r) == "number" and type(g) == "number" and type(b) == "number" and type(a) == "number")
    and { r, g, b, a } or nil
end

local function apply_btn_color(ad, rgba)
  if rgba == nil or Color == nil or Color.New == nil then return true end
  return write_rgba(ad, "Color", rgba)
end

---统一 EUI 节点与按钮适配器：
---SE 实测约束（2026-12）：`EUIButton.ButtonText` 在 11081 上不渲染且 `EUIButton` 不渲染子节点，
---按钮一律走「EUIImage 色块 + 子 EUITextLabel」。
---@class ClientEuiNode
---@field _factory ClientEuiUiFactory
---@field _node table
---@field _parent_adapter ClientEuiNode?
---@field _children ClientEuiNode[]?
---@field _label ClientEuiNode?
---@field _is_button boolean?
---@field _fill_parent boolean?
---@field _disabled boolean?
---@field _normal_rgba table?
---@field _press_rgba table?
---@field _disable_rgba table?
---@field _stretch table?
---@field _fields table<string, table>
local UiNode = {}
UiNode.__index = UiNode

-- 统一逻辑左上原点换算为引擎左下原点：顶层节点相对屏高，容器子节点相对父容器高。
local function apply_position(ad)
  local parent, layout = ad._parent_adapter, ad._factory._layout
  local ch = parent ~= nil and parent._height or (layout ~= nil and layout.height or 0)
  local x, y = ad._logical_x, ad._logical_y
  if ch > 0 then y = ch - y - ad._height end
  return write_ui(ad, "Position", Vector2.New, x, y)
end

function UiNode:set_position(x, y)
  self._logical_x, self._logical_y = x, y
  return apply_position(self)
end

function UiNode:set_size(w, h)
  self._width, self._height = w, h
  local ok = write_ui(self, "Size", Vector2.New, w, h)
  if self._stretch ~= nil and Vector4 ~= nil and Vector4.New ~= nil then
    -- SE 的 StretchArea 默认按比例解释，Token 的九宫格边距使用像素。
    ok = write_ui(self, "StretchAreaPercentEnabled", nil, false)
      and write_ui(self, "StretchArea", to_stretch, self._stretch, w, h) and ok
  end
  ok = apply_position(self) == true and ok
  if self._children ~= nil then
    for i = 1, #self._children do
      local c = self._children[i]
      -- 铺满父容器的子节点（按钮文字标签）必须跟随父级尺寸，否则重排后文字框与按钮底板脱节。
      if c._fill_parent then
        ok = c:set_size(w, h) == true and ok
      else
        ok = apply_position(c) == true and ok
      end
    end
  end
  return ok
end

for method, spec in pairs({
  set_text = { "Text", true }, set_font_size = { "FontSize", true },
  set_image = { "Image" }, set_text_color = { "TextColor", true, true },
}) do
  local field, fwd, is_col = spec[1], spec[2], spec[3]
  UiNode[method] = function(self, value)
    if fwd and self._is_button then
      if self._label == nil then return nil end
      return self._label[method](self._label, value)
    end
    if is_col then return write_rgba(self, field, value) end
    return write_ui(self, field, nil, value)
  end
end

function UiNode:set_visible(v)
  local ok = write_ui(self, "Visible", nil, v)
  return (self._label == nil or self._label:set_visible(v)) and ok
end

function UiNode:set_disabled(dis)
  if not self._is_button then return write_ui(self, "TouchEnabled", nil, dis ~= true) end
  self._disabled = dis == true
  local ok = write_ui(self, "TouchEnabled", nil, not self._disabled)
  return apply_btn_color(self, self._disabled and self._disable_rgba or self._normal_rgba) and ok
end

function UiNode:set_rgba(rgba)
  if not self._is_button then return write_rgba(self, "Color", rgba) end
  local copied = copy_rgba(rgba)
  if copied == nil then return end
  self._normal_rgba = copied
  if not self._disabled then return apply_btn_color(self, copied) end
end

function UiNode:set_color(r, g, b)
  if Color == nil or Color.New == nil then return nil end
  return write_ui(self, "Color", Color.New, r, g, b, 255)
end

function UiNode:on_click(cb) return self._factory:connect(self._node.OnClicked, cb) end

---@class ClientEuiUiFactory
---@field _parent unknown
---@field _world table
---@field _layout { width: number, height: number }
---@field _cleanups unknown[]
---@field _session ClientBootstrapSession?
---@field _slot_key string?
---@field _dedicated_panel boolean?
---@field _disposed boolean?
---@field _writes_stopped boolean?
local EuiUiFactory = {}
EuiUiFactory.__index = EuiUiFactory

local function guard_retain(self, res)
  if self._disposed then
    safe_release(res)
    return nil
  end
  return retain(self._cleanups, safe_release, res)
end

function EuiUiFactory:connect(sig, cb)
  if self._disposed then error("ui_factory_disposed", 2) end
  return guard_retain(self, safe_connect(sig, cb))
end

function EuiUiFactory:_create_unit(unit_type, values)
  if self._disposed then error("ui_factory_disposed", 2) end
  if self._world == nil or type(self._world.CreateUnit) ~= "function" then return nil end
  local ok, node = pcall(self._world.CreateUnit, self._world, unit_type, values)
  return ok and guard_retain(self, node) or nil
end

local function create_unit_node(fac, unit_type, name, opts, def_z, values, col, tcol, stretch)
  opts = type(opts) == "table" and opts or {}
  local p_opt = opts.parent
  local p_node, p_ad = p_opt or fac._parent, nil
  if type(p_opt) == "table" and p_opt._node ~= nil then p_node, p_ad = p_opt._node, p_opt end
  values.Name, values.Parent, values.Anchor, values.Visible = name, p_node, Vector2.New(0, 0), false
  values.LocalZOrder, values.Position, values.Size = opts.z_order or def_z, Vector2.New(0, 0), Vector2.New(0, 0)
  if col ~= nil then values.Color = to_color(col) end
  if tcol ~= nil then values.TextColor = to_color(tcol) end
  if type(stretch) == "table" then values.StretchAreaPercentEnabled = false end
  local node = fac:_create_unit(unit_type, values)
  if node == nil then return nil end
  local ad = setmetatable({
    _factory = fac, _node = node, _parent_adapter = p_ad,
    _logical_x = 0, _logical_y = 0, _width = 0, _height = 0, _fields = {}, _stretch = stretch,
  }, UiNode)
  if p_ad ~= nil then
    p_ad._children = p_ad._children or {}
    p_ad._children[#p_ad._children + 1] = ad
  end
  return ad
end

function EuiUiFactory:create_container(n, o) return create_unit_node(self, "EUILayout", n, o, T.Z.HUD_BG, {}) end

function EuiUiFactory:create_label(name, opts)
  local o, E = type(opts) == "table" and opts or {}, Enums
  local ah, av, ft = E and E.EUITextHorizontalAlignment, E and E.EUITextVerticalAlignment, E and E.TextFontType
  return create_unit_node(self, "EUITextLabel", name, o, T.Z.MODAL_CONTENT, {
    Text = o.text or "", FontSize = o.font_size or 16, TouchEnabled = false, SwallowTouchEnabled = false,
    Font = ft and (o.bold == true and ft.YUANTI_BOLD or ft.YUANTI_REGULAR) or nil,
    TextHorizontalAlignment = ah and ah[ALIGN_H[o.align_h] or "Left"] or nil,
    TextVerticalAlignment = av and av[ALIGN_V[o.align_v] or "Center"] or nil,
  }, nil, o.color or { 255, 255, 255, 255 })
end

function EuiUiFactory:create_image(name, opts)
  opts = type(opts) == "table" and opts or {}
  local touch = opts.touch_enabled == true
  return create_unit_node(self, "EUIImage", name, opts, T.Z.MODAL_CONTENT, {
    Image = opts.image or "", TouchEnabled = touch, SwallowTouchEnabled = touch and (opts.swallow_touch ~= false),
    Opacity = type(opts.opacity) == "number" and opts.opacity or nil,
  }, opts.color, nil, opts.stretch)
end

function EuiUiFactory:create_button(name, opts)
  opts = type(opts) == "table" and opts or {}
  local C, img, stretch = T.COLOR, opts.image or T.ASSET.ROUND_RECT, opts.stretch
  if stretch == nil and img == T.ASSET.ROUND_RECT then stretch = T.STRETCH.BUTTON end
  local dis_f, norm = opts.disabled == true, opts.color or C.BTN_BLUE
  local press, dis = opts.press_color or opts.color or C.BTN_BLUE_PRESS, opts.disable_color or C.BTN_DISABLED
  local app = dis_f and dis or norm
  local ad = create_unit_node(self, "EUIImage", name, opts, T.Z.MODAL_CONTENT,
    { Image = img, TouchEnabled = not dis_f, SwallowTouchEnabled = true }, app, nil, stretch)
  if ad == nil then return nil end
  ad._is_button, ad._disabled = true, dis_f
  ad._fields.Color = {
    adapter = ad, field = "Color", ctor = Color and Color.New, clean = true, revision = 0,
    a = app[1], b = app[2], c = app[3], d = app[4] or 255,
  }
  ad._normal_rgba, ad._press_rgba, ad._disable_rgba = copy_rgba(norm), copy_rgba(press), copy_rgba(dis)
  local lbl = self:create_label(name .. "_text", {
    parent = ad, text = opts.text or "", color = opts.text_color or C.BTN_BLUE_TEXT,
    bold = opts.bold ~= false, font_size = opts.font_size or T.FONT_SIZE.BUTTON,
    align_h = "center", align_v = "center", z_order = opts.z_order or T.Z.MODAL_CONTENT,
  })
  if lbl ~= nil then lbl._fill_parent, ad._label = true, lbl end
  self:connect(ad._node.OnTouchBegan, function() if not ad._disabled then apply_btn_color(ad, ad._press_rgba) end end)
  self:connect(ad._node.OnTouchEnded, function()
    apply_btn_color(ad, ad._disabled and ad._disable_rgba or ad._normal_rgba)
  end)
  return ad
end

function EuiUiFactory:set_layout_size(w, h)
  if valid_resolution(w) and valid_resolution(h) then self._layout.width, self._layout.height = w, h end
end

function EuiUiFactory:_stop_panel_writes() self._writes_stopped = true end

function EuiUiFactory:dispose()
  self._disposed, self._writes_stopped = true, true
  release_all(self._cleanups)
  return true
end

function EuiUiFactory:_flush_panel() if self._session and self._slot_key then flush_control(self._session) end end

local function mark_sync(s, only_modal)
  s[only_modal and "modal_recheck" or "reconcile_dirty"] = true
  s.sync_rev:set(s.sync_rev:now() + 1)
end

function EuiUiFactory:_panel_projected()
  if self._session ~= nil and self._session.project_modal then mark_sync(self._session, true) end
end

local function new_ui_factory(parent, world, w, h, session, slot_key, dedicated)
  return setmetatable({
    _parent = parent, _world = world, _layout = { width = w, height = h }, _cleanups = {},
    _session = session, _slot_key = slot_key, _dedicated_panel = dedicated,
  }, EuiUiFactory)
end

function EuiUiFactory:_for_panel()
  if self._disposed then error("ui_factory_disposed", 2) end
  if self._dedicated_panel then return self end
  local l = self._layout
  return retain(self._cleanups, EuiUiFactory.dispose,
    new_ui_factory(self._parent, self._world, l.width, l.height, self._session, self._slot_key, true))
end

local function set_mesh_default_skin(unit, id)
  if unit.SetRenderMeshWithDefaultSkin(unit, id) == false then return false end
  -- SE 实测对不存在的 mesh 不抛错，而是写入 official://skin/0 占位皮肤；SkinId 读取异常同样视为装载失败。
  return unit.SkinId ~= "official://skin/0"
end

-- 探测缓存以 Vector3.New 引用为键：引擎全局不变时只探测一次，测试替换构造器时会重新探测。
---@type function?
local probed_v3_new, v3_writable = nil, false

local function new_vec3(x, y, z)
  if Vector3 == nil or type(Vector3.New) ~= "function" then return nil end
  local ok, vec = pcall(Vector3.New, x, y, z)
  return ok and vec or nil
end

local function probe_v3(v)
  v.x = 1
  return v.x == 1
end

-- 分量可写时就地覆写预分配向量避免逐帧分配；Issue #47 只读值对象回退为构造新 Vector3。
local function write_vec3(vec, x, y, z)
  if Vector3 == nil or type(Vector3.New) ~= "function" then return nil end
  if probed_v3_new ~= Vector3.New then
    probed_v3_new, v3_writable = Vector3.New, false
    local probe = new_vec3(0, 0, 0)
    if probe ~= nil then
      ---@type boolean, unknown
      local ok, m = pcall(probe_v3, probe)
      v3_writable = ok and m == true
    end
  end
  if v3_writable and vec ~= nil then
    vec.x, vec.y, vec.z = x, y, z
    return vec
  end
  return new_vec3(x, y, z)
end

---@class ClientWorldRenderHandle
---@field _factory ClientWorldRenderFactory
---@field _applied_mesh_id string?
local WorldRenderHandle = {}
WorldRenderHandle.__index = WorldRenderHandle

local function pos1(v) return (type(v) == "number" and v > 0) and v or 1 end

local function try_mesh(unit, id)
  if type(id) ~= "string" or id == "" then return false end
  local ok, loaded = pcall(set_mesh_default_skin, unit, id)
  return ok and loaded == true
end

function WorldRenderHandle:_set_transform(idx, unit, px, py, pz, sx, sy, sz)
  local c = self._last_transforms[idx]
  if c.x == px and c.y == py and c.z == pz and c.sx == sx and c.sy == sy and c.sz == sz then return end
  local pos, scale = write_vec3(self._positions[idx], px, py, pz), write_vec3(self._scales[idx], sx, sy, sz)
  if pos == nil or scale == nil then error("vector3_construct_failed") end
  unit.Position, unit.Scale = pos, scale
  c.x, c.y, c.z, c.sx, c.sy, c.sz = px, py, pz, sx, sy, sz
end

function WorldRenderHandle:update(desc)
  local mesh_ch, units, p, fb = false, self._units, desc.mesh_id, desc.fallback_mesh_id
  if p ~= self._mesh_id or fb ~= self._fallback_mesh_id or self._applied_mesh_id == nil then
    self._mesh_id, self._fallback_mesh_id, mesh_ch, self._applied_mesh_id = p, fb, true, nil
    for i = 1, #units do
      local u = units[i]
      local got = (u ~= nil and u.SetRenderMeshWithDefaultSkin ~= nil)
        and (try_mesh(u, p) and p or (fb ~= p and try_mesh(u, fb) and fb or nil)) or nil
      if self._applied_mesh_id == nil then self._applied_mesh_id = got end
    end
  end
  local app, specs = self._applied_mesh_id, ArenaViewApi.Config.MESH_SPECS
  local spec = (specs ~= nil and app ~= nil) and specs[app] or nil
  local tint1 = spec ~= nil and spec.tint1 or nil
  local want = desc.tint_color == true or desc.using_fallback == true or (app ~= nil and p ~= nil and app ~= p)
  local col, alpha = want and desc.color or tint1, desc.alpha or 1
  local r, g, b = col and col.r or 255, col and col.g or 255, col and col.b or 255
  local col_ch, alpha_ch, tint_ch = r ~= self._color_r or g ~= self._color_g or b ~= self._color_b,
    alpha ~= self._alpha, want ~= self._tint_active
  if mesh_ch or col_ch or alpha_ch or tint_ch then
    local c3 = ((want and (mesh_ch or col_ch or tint_ch))
      or (not want and self._tint_active == true and tint1 ~= nil)) and Color3.FromRGB(r, g, b) or nil
    self._color_r, self._color_g, self._color_b, self._alpha, self._tint_active = r, g, b, alpha, want
    for i = 1, #units do
      -- ADR-0004 实机约束：只写 ModelColor1；写 ModelColor2~4 会重载默认皮肤并抹掉槽 1 颜色。
      if c3 ~= nil then pcall(write_raw, units[i], "ModelColor1", nil, c3) end
      if mesh_ch or alpha_ch then pcall(write_raw, units[i], "ModelAlpha", nil, alpha) end
    end
  end
  spec = spec or DEFAULT_MESH_SPEC
  local us, sz_t, count = self._factory._meters_to_units, spec.size, #units
  local bx, by, bz = pos1(sz_t and sz_t.x), pos1(sz_t and sz_t.y), pos1(sz_t and sz_t.z)
  local is_seg = desc.shape == "trail" or desc.shape == "line"
  local hm = desc.height_m or (is_seg and 0.5 or 0)
  local py = hm * us
  if is_seg then
    local wm, ox, oy = desc.width_m or desc.diameter_m or 0.45, desc.origin_x_m or desc.x_m or 0,
      desc.origin_y_m or desc.y_m or 0
    local tx, ty, sx, sy, sz = desc.target_x_m or ox, desc.target_y_m or oy, wm * us / bx, 0.35 * us / by, wm * us / bz
    for i = 1, count do
      local t = (i - 0.5) / count
      self:_set_transform(i, units[i], (ox + (tx - ox) * t) * us, py, (oy + (ty - oy) * t) * us, sx, sy, sz)
    end
    return
  end
  local sxm = desc.scale_x_m or desc.diameter_m or 1
  local sym, szm = desc.scale_y_m or desc.diameter_m or sxm, desc.scale_z_m or desc.diameter_m or sxm
  local sx, sy, sz
  if spec.pivot == "bottom" then
    -- 官方食物/道具模型为底部轴心：保持模型自然长宽比，底部对齐逻辑底面 height_m - diameter/2。
    local uni = math.max(sxm, sym, szm) * us / math.max(bx, by, bz)
    sx, sy, sz, py = uni, uni, uni, (hm - sym * 0.5) * us
  else
    local thick = (desc.shape == "ring" and sym >= sxm * 0.5) and (sxm * 0.18) or sym
    sx, sy, sz = sxm * us / bx, thick * us / by, szm * us / bz
  end
  for i = 1, count do
    self:_set_transform(i, units[i], (desc.x_m or 0) * us, py, (desc.y_m or 0) * us, sx, sy, sz)
  end
end

function WorldRenderHandle:destroy()
  local rem = {}
  for i = 1, #self._units do
    local u = self._units[i]
    if u ~= nil and u.Destroy ~= nil then
      local ok, done = pcall(u.Destroy, u)
      if not ok or done == false then rem[#rem + 1] = u end
    end
  end
  self._units = rem
  if #rem == 0 then self._positions, self._scales, self._last_transforms = {}, {}, {} end
  return #rem == 0
end

---@class ClientWorldRenderFactory
---@field _meters_to_units number
---@field create fun(self: ClientWorldRenderFactory, desc: table): ClientWorldRenderHandle?

local function create_render_handle(fac, desc)
  local h = setmetatable({ _factory = fac, _units = {}, _positions = {}, _scales = {}, _last_transforms = {} },
    WorldRenderHandle)
  local count = desc.shape == "trail" and 5
    or (desc.shape == "line" and math.max(2, math.min(8, math.ceil(desc.length_m or 0))) or 1)
  for _ = 1, count do
    local pos, scale = new_vec3(0, 0, 0), new_vec3(1, 1, 1)
    local ok, u = pcall(fac._world.CreateUnit, fac._world, "RenderUnit", {
      Position = pos, Scale = scale, ModelVisible = true, ModelAlpha = 1,
      UseSkinList = false, CastShadow = false, Parent = fac._parent,
    })
    if ok and u ~= nil then
      local idx = #h._units + 1
      h._units[idx], h._positions[idx], h._scales[idx], h._last_transforms[idx] = u, pos, scale, {}
    end
  end
  if #h._units == 0 or not pcall(h.update, h, desc) then
    h:destroy()
    return nil
  end
  return h
end

local function apply_camera_props(cam_unit, mode, pitch, dist, focus, pos, cf)
  if mode ~= nil then cam_unit.Mode = mode end
  cam_unit.Pitch, cam_unit.Distance, cam_unit.Focus, cam_unit.Position, cam_unit.CFrame = pitch, dist, focus, pos, cf
end

local function sync_camera(s)
  if s.arena_view == nil or Vector3 == nil or type(Vector3.New) ~= "function" then return false end
  local cam_unit = resolve_world(true)
  local cam = cam_unit ~= nil and s.arena_view:view().camera or nil
  if cam == nil or not cam.has_target then return false end
  local fx, fz, pitch = (cam.x_m or 0) * M2U, (cam.y_m or 0) * M2U, cam.pitch_deg or 55
  local dist, rad = (cam.distance_m or 0) * M2U, pitch * math.pi / 180
  local px, py, pz, vecs = fx, dist * math.sin(rad), fz + dist * math.cos(rad), s.camera_vectors
  if vecs == nil then
    vecs = { focus = new_vec3(0, 0, 0), position = new_vec3(0, 0, 0),
      direction = new_vec3(0, 0, 0), up = new_vec3(0, 1, 0) }
    s.camera_vectors = vecs
  end
  local focus, pos, dir = vecs.focus, vecs.position, vecs.direction
  if focus == nil or pos == nil or dir == nil
    or vecs.lfx ~= fx or vecs.lfz ~= fz or vecs.lpy ~= py or vecs.lpz ~= pz then
    -- Issue #47 只读回退：相机值未变化时复用上次构造的只读向量，避免静止帧重复分配。
    focus, pos, dir = write_vec3(focus, fx, 0, fz), write_vec3(pos, px, py, pz), write_vec3(dir, fx - px, -py, fz - pz)
    if focus == nil or pos == nil or dir == nil then return false end
    vecs.focus, vecs.position, vecs.direction, vecs.lfx, vecs.lfz, vecs.lpy, vecs.lpz = focus, pos, dir, fx, fz, py, pz
  end
  local cf = pos
  if CFrame ~= nil and type(CFrame.LookAlong) == "function" then
    -- CFrame.LookAlong 只返回新对象且 API 未提供就地覆写，构造结果无法复用。
    local ok, built = pcall(CFrame.LookAlong, pos, dir, vecs.up)
    if ok and built ~= nil then cf = built end
  end
  pcall(apply_camera_props, cam_unit, Enums and Enums.CameraMode and Enums.CameraMode.SCRIPTABLE,
    pitch, dist, focus, pos, cf)
  return true
end

local function write_knob_pos(knob, r, h, dx, dy)
  knob.Position = Vector2.New(r + math.max(-r + h, math.min(r - h, dx)) - h,
    r + math.max(-r + h, math.min(r - h, dy)) - h)
end

local function set_knob(knob, sz, dx, dy)
  if knob ~= nil and Vector2 ~= nil then pcall(write_knob_pos, knob, sz * 0.5, sz * 0.18, dx, dy) end
end

local function clear_joystick_touch(s)
  if s.joystick_origin_x == nil then return end
  s.joystick_touch_id, s.joystick_origin_x, s.joystick_origin_y = nil, nil, nil
  set_knob(s.joystick_knob, s.joystick_size or UiKit.Layout.JOYSTICK_MIN_SIZE, 0, 0)
  if s.input ~= nil then s.input:set_direction(0, 0) end
end

local function project_joystick(s, vis)
  if not vis then clear_joystick_touch(s) end
  local js = s.joystick
  if js == nil then return end
  if s.js_vis ~= vis then s.js_vis, s.js_vis_ok, s.js_touch_ok = vis, false, false end
  if not s.js_vis_ok then s.js_vis_ok = pcall(write_raw, js, "Visible", nil, vis) end
  if not s.js_touch_ok then s.js_touch_ok = pcall(write_raw, js, "TouchEnabled", nil, vis) end
end

local function write_panel_states(s, view)
  if s.color_panel ~= nil then s.color_panel:Update(view) end
  local waiting = view.local_player ~= nil and view.local_player.revive ~= nil
  if s.revive_panel ~= nil then waiting = s.revive_panel:Update(view).visible end
  local snake, eid = nil, view.local_entity_id
  if eid ~= nil then
    for i = 1, #view.snakes do
      local sn = view.snakes[i]
      if sn.entity_id == eid and sn.kind == Protocol.ENTITY_KINDS.PLAYER then
        snake = sn
        break
      end
    end
  end
  local in_arena, confirmed, intent = snake ~= nil, s.color_confirmed or (snake ~= nil), s.panel_intent
  if waiting or not in_arena then intent = nil end
  local release = s.release_capture or ((waiting or not in_arena) and s.joystick_origin_x ~= nil)
  local skill = snake and snake.held_skill or nil
  local changed = in_arena ~= s.in_arena or confirmed ~= s.color_confirmed or waiting ~= s.revive_waiting
    or intent ~= s.panel_intent or release ~= s.release_capture or skill ~= s.held_skill
  s.in_arena, s.color_confirmed, s.revive_waiting = in_arena, confirmed, waiting
  s.panel_intent, s.release_capture, s.held_skill = intent, release, skill
  if s.hud_panel ~= nil then s.hud_panel:Update(view) end
  if s.gm_panel ~= nil then s.gm_panel:Update(view) end
  if changed then mark_sync(s) end
end

local PANEL_SPECS = {
  { "leaderboard_panel", M_LB }, { "revive_panel", M_REVIVE },
  { "gm_panel", M_GM }, { "color_panel", M_COLOR }, { "hud_panel", M_HUD },
}
local ENTER_PANEL = { [M_LB] = "leaderboard_panel", [M_REVIVE] = "revive_panel", [M_COLOR] = "color_panel" }

local function sync_panel_mode(s, mode, full)
  if active_session ~= s then return end
  local btn = s.skill_button
  if full then
    if s.release_capture then
      clear_joystick_touch(s)
      s.release_capture = false
      if active_session ~= s then return end
    end
    s.project_modal = true
    if s.active_ui_mode ~= mode then s.active_ui_mode = nil end
    local hud = s.active_ui_mode == M_HUD
    for i = 1, #PANEL_SPECS do
      local sp, p = PANEL_SPECS[i], s[PANEL_SPECS[i][1]]
      if mode ~= sp[2] and p ~= nil then
        if sp[2] == M_GM then
          p:set_mode(hud, false)
        else
          p:set_visible(false)
        end
      end
    end
    if btn ~= nil then
      local held = s.held_skill
      if mode ~= M_HUD or hud then btn:set_visible(hud) end
      btn:set_disabled(not hud or held == nil)
      if held ~= s.skill_button_skill then
        s.skill_button_skill = held
        btn:set_text(held and ("释放\n" .. (UiKit.skill_name(held) or held)) or "无技能")
      end
    end
    if mode ~= M_HUD then project_joystick(s, false) end
  end
  if active_session ~= s or not s.project_modal then return end
  local hud_active = mode == M_HUD and s.active_ui_mode == M_HUD
  for i = 1, #PANEL_SPECS do
    local sp, p = PANEL_SPECS[i], s[PANEL_SPECS[i][1]]
    if mode ~= sp[2] and not (sp[2] == M_GM and hud_active) and p ~= nil and not p:_projection_hidden() then return end
  end
  if mode ~= M_HUD and s.joystick ~= nil and not s.js_vis_ok then return end
  s.project_modal = false
  if mode == M_HUD then
    if s.hud_panel ~= nil then s.hud_panel:set_visible(true) end
    if s.gm_panel ~= nil then s.gm_panel:set_mode(true, false) end
    if btn ~= nil then
      btn:set_visible(true)
      btn:set_disabled(s.held_skill == nil)
    end
    project_joystick(s, true)
  elseif mode == M_GM then
    if s.gm_panel ~= nil then s.gm_panel:set_mode(false, true) end
  else
    local ep = mode and ENTER_PANEL[mode] and s[ENTER_PANEL[mode]] or nil
    if ep ~= nil then ep:set_visible(true) end
  end
  local tog = s.leaderboard_toggle
  if tog ~= nil then
    local show = mode == M_HUD or mode == M_LB or mode == M_GM
    tog:set_visible(show)
    tog:set_disabled(not show)
    tog:set_text(mode == M_LB and "关闭榜单" or "榜单")
  end
  s.active_ui_mode = mode
end

local function refresh_resolution(s)
  local w, h = read_device_resolution()
  if w ~= nil and h ~= nil and (w ~= s.screen_w or h ~= s.screen_h) then
    s.screen_w, s.screen_h, s.relayout_dirty = w, h, true
    s.sync_rev:set(s.sync_rev:now() + 1)
  end
end

local function read_cam_basis(cam)
  local cf = cam ~= nil and cam.CFrame or nil
  local r, l = cf and cf.RightVector, cf and cf.LookVector
  if r == nil or l == nil or not is_finite(r.x) or not is_finite(r.z) or not is_finite(l.x) or not is_finite(l.z) then
    return nil
  end
  local rl, ll = math.sqrt(r.x * r.x + r.z * r.z), math.sqrt(l.x * l.x + l.z * l.z)
  if rl < 1e-6 or ll < 1e-6 then return nil end
  return r.x / rl, r.z / rl, l.x / ll, l.z / ll
end

local function create_joystick(s, fac)
  -- SE 当前 EUIJoystick 不显示也不接收触摸，触摸盘改用可绘制、可命中的 EUIImage。
  if Vector2 == nil or Vector2.New == nil then return nil end
  local size = UiKit.Layout.JOYSTICK_MIN_SIZE

  local function mk(parent, name, col, op, vis, sw, z, px, py, w, h)
    return fac:_create_unit("EUIImage", {
      Parent = parent, Name = name, Image = "official://image/11018", Color = to_color(col),
      Opacity = op, Visible = vis, TouchEnabled = false, SwallowTouchEnabled = sw, LocalZOrder = z,
      Anchor = Vector2.New(0, 0), Position = Vector2.New(px, py), Size = Vector2.New(w, h),
    })
  end
  local js = assert(mk(fac._parent, "joystick_move", { 70, 130, 180, 255 }, 0.45, false, true,
    T.Z.PANEL_BG, 0, 0, size, size), "joystick_unavailable")
  local off, kw = size * 0.5 - size * 0.18, size * 0.36
  local knob = assert(mk(js, "joystick_move_knob", { 255, 220, 100, 255 }, 0.95, true, false,
    nil, off, off, kw, kw), "joystick_knob_unavailable")

  local function other(t) return s.joystick_touch_id ~= nil and t ~= nil and t.TouchID ~= s.joystick_touch_id end

  local function hud_ready() return active_session == s and s.input ~= nil and s.active_ui_mode == M_HUD end

  assert(fac:connect(js.OnTouchBegan, function(t)
    if not hud_ready() or not js.Visible or not js.TouchEnabled or s.joystick_origin_x ~= nil or s.release_capture then
      return
    end
    local bx, by = read_touch_pos(t, "BeganPosition")
    if bx == nil or by == nil then return end
    s.joystick_touch_id, s.joystick_origin_x, s.joystick_origin_y = t.TouchID, bx, by
    set_knob(knob, s.joystick_size or size, 0, 0)
  end), "joystick_touch_unavailable")
  assert(fac:connect(js.OnTouchMoved, function(t)
    local ox, oy = s.joystick_origin_x, s.joystick_origin_y
    if not hud_ready() or s.release_capture or ox == nil or oy == nil or other(t) then return end
    local mx, my = read_touch_pos(t, "MovedPosition")
    if mx == nil or my == nil then return end
    local cur = s.joystick_size or size
    local rad = math.max(1.0, cur * 0.5)
    local dx, dy = (mx - ox) / rad, (my - oy) / rad
    local d = math.sqrt(dx * dx + dy * dy)
    if d > 1 then dx, dy = dx / d, dy / d end
    -- ADR-0004：默认相机位于蛇头 +Z 上方看向 -Z，RightVector 指向世界 -X；触摸 EUI 的 +y 为物理向上。
    ---@type boolean, unknown, unknown, unknown, unknown
    local ok, rx, rz, lx, lz = pcall(read_cam_basis, resolve_world(true))
    local wx, wz = -dx, -dy
    if ok and type(rx) == "number" and type(rz) == "number" and type(lx) == "number" and type(lz) == "number" then
      wx, wz = rx * dx + lx * dy, rz * dx + lz * dy
    end
    s.input:set_direction(wx, wz)
    set_knob(knob, cur, dx * rad, dy * rad)
  end), "joystick_touch_unavailable")
  assert(fac:connect(js.OnTouchEnded, function(t)
    if active_session == s and s.input ~= nil and not other(t) then clear_joystick_touch(s) end
  end), "joystick_touch_unavailable")
  return js, knob
end

local function set_panel_intent(s, next_intent)
  if next_intent ~= s.panel_intent then
    s.panel_intent = next_intent
    mark_sync(s)
  end
  flush_control(s)
end

local function create_hud_button(s, fac, is_skill)
  local btn = fac:create_button(is_skill and "btn_cast_skill" or "btn_toggle_leaderboard", is_skill and {
    image = T.ASSET.SKILL_BTN, color = T.COLOR.TINT_WHITE, press_color = T.COLOR.SKILL_BTN_PRESS,
    disable_color = T.COLOR.SKILL_BTN_DISABLED, text = "无技能", text_color = T.COLOR.BTN_GOLD_TEXT,
    font_size = T.FONT_SIZE.CAPTION, z_order = T.Z.HUD_ACCENT, disabled = true,
  } or { text = "榜单", z_order = T.Z.MODAL_LABEL })
  if btn == nil then return nil end
  local cb = is_skill and function()
    if active_session == s and s.input ~= nil and s.active_ui_mode == M_HUD and s.held_skill ~= nil then
      s.input:cast_skill(s.held_skill)
    end
  end or function()
    local m = s.active_ui_mode
    if active_session == s and s.leaderboard_panel ~= nil and (m == M_HUD or m == M_LB or m == M_GM) then
      set_panel_intent(s, m ~= M_LB and M_LB or nil)
    end
  end
  return btn:on_click(cb) and btn or nil
end

local function subscribe_channel(s, fac, ch, handler)
  retain(fac._cleanups, safe_release,
    s.channel:on_message(function(msg) if active_session == s then handler(msg) end end, ch))
end

local function create_gm_panel(s, fac)
  ---@type ClientGmPanel
  local p
  p = UiKit.GmPanel.new(fac, {
    on_open = function(open)
      local m = s.active_ui_mode
      if active_session == s and (m == M_HUD or m == M_GM) then set_panel_intent(s, open and M_GM or nil) end
    end,
    on_command = function(fields)
      if active_session ~= s or s.active_ui_mode ~= M_GM then return end
      p:set_status(Bootstrap.send_gm(fields) and ("已发送：" .. tostring(fields.action)) or "指令发送失败")
      flush_control(s)
    end,
  })
  subscribe_channel(s, fac, CH.EVENT, function(msg)
    if type(msg.events) ~= "table" then return end
    for i = 1, #msg.events do
      local ev = msg.events[i]
      if ev ~= nil and ev.event_type == Protocol.EVENT_TYPES.GM_INJECT
        and type(ev.text) == "string" and #ev.text > 0 then
        p:set_status(ev.text)
      end
    end
  end)
  return p
end

---@class ClientBootstrapRemoteEvent
---@field OnClientEvent { Connect: fun(self: table, cb: function): { Disconnect: fun(self: table) } }
---@field FireServer fun(self: ClientBootstrapRemoteEvent, payload: string)

---@class ClientBootstrapSession
---@field command_remote ClientBootstrapRemoteEvent?
---@field tree SpokeTreeInstance?
---@field channel ClientMessageChannel
---@field cleanups unknown[]
---@field sync_rev SpokeState
---@field arena_view ClientArenaView?
---@field input ClientInput?
---@field local_account_id string?
---@field gm_remote ClientBootstrapRemoteEvent?
---@field gm_seq integer
---@field control_error string?
---@field init_error string?
---@field project_modal boolean?
---@field revive_sending boolean?
---@field pending_controls table<table, integer>
---@field control_pass integer

local SERVER_CHANNELS = { CH.EVENT, CH.LEADERBOARD, CH.REVIVE, CH.SHOP, CH.SNAPSHOT }
local channel = Channel.new()
---@type ClientArenaView?
local pending_render_dispose = nil
---@type fun(builder: ClientPanelScope, s: ClientBootstrapSession)
local install_auto_mount

local function dispose_arena_view(av)
  local ok, done, err = pcall(av.dispose, av)
  if ok and done then
    pending_render_dispose = nil
    return true
  end
  pending_render_dispose = av
  return false, err or "render_dispose_failed"
end

local function flush_ui(session)
  local tree = session.tree
  if tree ~= nil and tree:has_pending() then tree:flush() end
end

local function drive_control(session)
  session.control_pass = session.control_pass + 1
  if active_session == session then
    session.channel:drain(assert(session.consume))
    if session.joystick ~= nil and (not session.js_vis_ok or not session.js_touch_ok) then mark_sync(session) end
    for i = 1, #PANEL_SPECS do
      local p = session[PANEL_SPECS[i][1]]
      if p ~= nil then p:_request_projection_retry() end
    end
  end
  flush_ui(session)
  -- 先投影新状态，再补写上次失败的独立按钮。面板自身由 PanelBase 重试。
  for slot, pass in pairs(session.pending_controls) do
    if pass < session.control_pass and active_session == session then apply_field(slot) end
  end
end

flush_control = function(s)
  local tree = s.tree
  if tree == nil or s.in_frame or s.flushing or s.revive_sending then return end
  s.flushing = true
  local ok, err = pcall(drive_control, s)
  s.flushing = false
  if not ok or tree.fault ~= nil then s.control_error = tostring(tree.fault or err) end
end

local function sync_view(s, av)
  local v = av:view()
  if s.waiting_for_room and v.local_player ~= nil then s.waiting_for_room = false end
  Spoke.batch(write_panel_states, s, v)
end

local function apply_receipt(s, msg)
  local panel = s.revive_panel
  if panel ~= nil and panel:apply_receipt(msg) and panel:view().visible ~= s.revive_waiting then
    s.revive_waiting = panel:view().visible
    mark_sync(s)
  end
end

local function advance(s, dt)
  local valid_dt, av, inp = is_finite(dt), s.arena_view, s.input
  if s.local_account_id == nil then
    s.local_account_id = resolve_local_account_id()
    if s.local_account_id ~= nil and av ~= nil then
      av:set_local_account_id(s.local_account_id)
      sync_view(s, av)
    end
  end
  local sdt = valid_dt and math.max(0, dt) or 0
  if s.poll_mount ~= nil then s.poll_mount(sdt) end
  if valid_dt and av ~= nil then av:advance(dt) end
  if valid_dt and inp ~= nil then inp:advance(dt) end
  if s.waiting_for_room then
    s.enter_retry_elapsed = s.enter_retry_elapsed + sdt
    if s.enter_retry_elapsed >= ENTER_RETRY_S then
      s.enter_retry_elapsed = 0
      if inp ~= nil then inp:enter_room() end
    end
  end
  pcall(sync_camera, s)
  s.frame_counter = s.frame_counter + 1
  if s.frame_counter >= RES_POLL_FRAMES then
    s.frame_counter = 0
    pcall(refresh_resolution, s)
  end
end

local ClientSessionRoot = Spoke.Epoch.extend("ClientSessionRoot", {
  auto_arm_tick_after_init = false,
  init = function(root, builder)
    local s = root.session

    local function mount(res, code)
      if res == nil then
        s.init_error = code
        error(code, 0)
      end
      builder:on_cleanup(function() pcall(safe_release, res) end)
      return res
    end

    local function mount_remote(ch)
      local ok, r = pcall(RemoteEvent.New, ch)
      return mount(ok and r or nil, "remote_event_unavailable")
    end
    builder:use(s.channel)
    s.command_remote = mount_remote(CH.COMMAND)
    if type(s.command_remote.FireServer) ~= "function" then mount(nil, "remote_event_unavailable") end
    if Kernel.DevConfig.GM_ENABLED == true then s.gm_remote = mount_remote(DEV_GM_CHANNEL) end
    local aid = root.options.local_account_id
    if aid == nil then
      aid = resolve_local_account_id()
    else
      aid = Kernel.AccountToken.encode(aid)
    end
    local av = assert(ArenaViewApi.ArenaView.new({ local_account_id = aid, config = root.options.visual_config }))
    s.local_account_id, s.arena_view = aid, av
    s.input = Input.new({ send = function(msg)
      if active_session ~= s then return false, "not_initialized" end
      return Bootstrap.send(msg)
    end })
    builder:call(Spoke.Effect.new("client_ui_reconcile", function(effect)
      effect:d(s.sync_rev)
      if s.auto_mount_boot and s.poll_mount ~= nil then
        s.auto_mount_boot = false
        s.poll_mount(0, true)
      end
      if s.relayout_dirty and s.relayout_slots ~= nil then
        s.relayout_dirty = false
        s.relayout_slots()
      end
      if s.reconcile_dirty or s.modal_recheck then
        local mode = s.revive_waiting and M_REVIVE or (not s.color_confirmed and M_COLOR)
          or (s.in_arena and (s.panel_intent or M_HUD)) or nil
        local full = s.reconcile_dirty
        s.reconcile_dirty, s.modal_recheck = false, false
        sync_panel_mode(s, mode, full)
      end
    end))
    for _, ch in ipairs(SERVER_CHANNELS) do
      local remote = mount_remote(ch)
      mount(safe_connect(remote.OnClientEvent, function(payload)
        local msg = active_session == s and s.channel:receive_wire(payload, ch) or nil
        if msg ~= nil then
          s.channel:enqueue(msg)
          flush_control(s)
        end
      end), "remote_event_unavailable")
    end
    mount(safe_connect(root.frame_signal, function(dt)
      if active_session ~= s or s.tree == nil or s.in_frame then return end
      s.in_frame = true
      pcall(advance, s, dt)
      s.in_frame = false
      flush_control(s)
    end), "frame_update_unavailable")
    builder:on_cleanup(function()
      if active_session == s then
        pcall(clear_joystick_touch, s)
        active_session = nil
      end
      release_all(s.cleanups)
      s.tree, s.poll_mount, s.relayout_slots, s.consume = nil, nil, nil, nil
    end)
    active_session = s
    pcall(refresh_resolution, s)
    if root.options.auto_mount == true then
      install_auto_mount(builder, s)
      s.waiting_for_room = true
    end

    s.consume = function(msg)
      local ch = msg.channel
      if ch == CH.SNAPSHOT or ch == CH.EVENT then
        local ok, acc = pcall(av.receive_channel_message, av, msg)
        if ch == CH.SNAPSHOT and (not ok or not acc) then return end
        if ch == CH.SNAPSHOT then sync_view(s, av) end
      elseif ch == CH.REVIVE or ch == CH.SHOP then
        Spoke.batch(apply_receipt, s, msg)
      end
      Spoke.batch(s.channel.dispatch, s.channel, msg)
    end
  end,
})

function Bootstrap.init(options)
  if active_session ~= nil then return active_session.control_error == nil, active_session.control_error end
  if pending_render_dispose ~= nil then
    local cleaned, err = dispose_arena_view(pending_render_dispose)
    if not cleaned then return false, err end
  end
  if game == nil or type(game.GetService) ~= "function"
    or RemoteEvent == nil or type(RemoteEvent.New) ~= "function" then
    return false, "host_unavailable"
  end
  local rs = get_service("RunService")
  if rs == nil or rs.FrameUpdate == nil or rs.FrameUpdate.Connect == nil then
    return false, "run_service_unavailable"
  end
  options = type(options) == "table" and options or {}
  ---@type ClientBootstrapSession
  local s = {
    channel = channel, cleanups = {}, sync_rev = Spoke.State.new(0), visual_attached = false, gm_seq = 0,
    pending_controls = {}, control_pass = 0,
    frame_counter = 0, screen_w = 0, screen_h = 0, waiting_for_room = false, enter_retry_elapsed = 0,
    in_arena = false, color_confirmed = false, revive_waiting = false, release_capture = false, reconcile_dirty = true,
  }
  local root = ClientSessionRoot.new()
  root.session, root.options, root.frame_signal = s, options, rs.FrameUpdate
  local tree, fault = Spoke.SpokeTree.spawn_manual(root, nil, { rollback_on_error = true })
  if fault ~= nil or active_session ~= s then
    if fault == nil then tree:dispose() end
    if channel == s.channel then channel = Channel.new() end
    return false, s.init_error or (fault and tostring(fault)) or "disposed"
  end
  s.tree = tree
  flush_control(s)
  local fail = s.control_error
  if fail == nil and options.auto_mount == true then
    local ok, err = assert(s.input):enter_room()
    if not ok then fail = err or "enter_room_failed" end
  end
  if fail ~= nil then
    Bootstrap.dispose()
    return false, fail
  end
  return true
end

function Bootstrap.dispose()
  local s = active_session
  if s ~= nil then pcall(clear_joystick_touch, s) end
  active_session = nil
  local cleaned, err = true, nil
  if pending_render_dispose ~= nil then cleaned, err = dispose_arena_view(pending_render_dispose) end
  if s ~= nil and s.tree ~= nil then
    s.tree:dispose()
  else
    channel:dispose()
  end
  channel = Channel.new()
  if pending_render_dispose ~= nil then return false, err or "render_dispose_failed" end
  return cleaned, err
end

function Bootstrap.view()
  local s = active_session
  return (s and s.arena_view) and s.arena_view:view() or nil
end

function Bootstrap.input() return active_session ~= nil and active_session.input or nil end

function Bootstrap.on_message(listener) return channel:on_message(listener) end

function Bootstrap.send(message)
  if active_session == nil then return false, "not_initialized" end
  return active_session.channel:send(active_session.command_remote, message)
end

-- 开发期 GM 指令下发：走独立的开发通道，生产构建直接拒绝。
function Bootstrap.send_gm(fields)
  local s = active_session
  if s == nil then return false, "not_initialized" end
  if Kernel.DevConfig.GM_ENABLED ~= true then return false, "gm_disabled" end
  if s.gm_remote == nil then return false, "gm_unavailable" end
  s.gm_seq = s.gm_seq + 1
  local payload = {}
  if type(fields) == "table" then
    for k, v in pairs(fields) do payload[k] = v end
  end
  payload.request_id = "gmc-" .. tostring(s.gm_seq)
  local msg, err = Protocol.new_message(Protocol.MESSAGE_TYPES.GM_COMMAND, s.gm_seq, payload)
  if msg ~= nil then msg, err = Protocol.encode_envelope(msg) end
  if msg == nil then return false, err end
  s.gm_remote:FireServer(msg)
  return true
end

local function make_ui_factory(parent, s, auto_s)
  local world = resolve_world(false)
  if game == nil or world == nil or type(world.CreateUnit) ~= "function" or Vector2 == nil then
    return nil, "ui_unavailable"
  end
  if parent == nil then
    local err
    parent, err = resolve_ui_root()
    if parent == nil then return nil, err end
  end
  local w, h
  if auto_s == nil then w, h = read_device_resolution() end
  return new_ui_factory(parent, world, w or (s and s.screen_w) or 0, h or (s and s.screen_h) or 0, auto_s)
end

function Bootstrap.create_ui_factory(parent)
  local fac, err = make_ui_factory(parent, active_session)
  if fac ~= nil and active_session ~= nil then retain(active_session.cleanups, EuiUiFactory.dispose, fac) end
  return fac, err
end

local function submit_revive(s, panel, send, begin, key)
  if s == nil or active_session ~= s or s.input == nil or s.revive_sending then return end
  s.revive_sending = true
  local ok, sent, _, msg = pcall(send, s.input, key)
  s.revive_sending = false
  if ok and sent and active_session == s and type(msg) == "table" and msg.request_id ~= nil then
    begin(panel, key, msg.request_id)
  end
  flush_control(s)
  if not ok then error(sent, 0) end
end

local PANEL_CREATORS = {
  create_hud = function(_, fac) return UiKit.HudPanel.new(fac) end,
  create_color_panel = function(s, fac)
    ---@type ClientColorPanel
    local p
    p = UiKit.ColorPanel.new(fac, { on_select = function(ci)
      if s == nil or active_session ~= s or s.input == nil then return end
      local ok, _, msg = s.input:select_color(ci)
      if ok and msg ~= nil and msg.request_id ~= nil then
        p:begin_select(ci, msg.request_id)
        flush_control(s)
      end
    end })
    return p
  end,
  create_leaderboard_panel = function(s, fac)
    local p = UiKit.LeaderboardPanel.new(fac)
    if s ~= nil then subscribe_channel(s, fac, CH.LEADERBOARD, function(msg) p:apply_message(msg) end) end
    return p
  end,
  create_revive_panel = function(s, fac, scope)
    ---@type ClientRevivePanel
    local p
    p = UiKit.RevivePanel.new(fac, {
      on_revive = function(m) submit_revive(s, p, Input.choose_revive, p.begin_revive, m) end,
      on_purchase = function(pr) submit_revive(s, p, Input.purchase_request, p.begin_purchase, pr) end,
    })
    if scope == nil and s ~= nil then subscribe_channel(s, fac, CH.REVIVE, function(msg) p:apply_receipt(msg) end) end
    return p
  end,
}

for name, create in pairs(PANEL_CREATORS) do
  Bootstrap[name] = function(parent)
    local s = active_session
    local fac, err = make_ui_factory(parent, s)
    if fac == nil then return nil, err end
    fac._dedicated_panel = true
    local ok, res = pcall(function()
      ---@type table?
      local p = create(s, fac)
      assert(p)
      p:Init()
      if name == "create_leaderboard_panel" and s ~= nil then p:set_visible(false) end
      if p.dispose ~= nil then retain(fac._cleanups, p.dispose, p) end
      if s ~= nil and active_session == s then retain(s.cleanups, EuiUiFactory.dispose, fac) end
      if s == nil or active_session == s then
        local w, h = fac._layout.width, fac._layout.height
        if valid_resolution(w) and valid_resolution(h) and not p:Relayout(w, h) then error("panel_layout_failed", 0) end
        if s ~= nil and s.arena_view ~= nil then p:Update(s.arena_view:view()) end
        if p._projection_clean ~= nil and not p:_projection_clean() then error("panel_sync_failed", 0) end
      end
      return p
    end)
    if ok and s ~= nil and active_session == s and not fac._disposed then flush_control(s) end
    if not ok or fac._disposed or (s ~= nil and active_session ~= s) then
      fac:dispose()
      return nil, (ok or (s ~= nil and active_session ~= s)) and "panel_disposed" or tostring(res)
    end
    return res
  end
end

function Bootstrap.create_visual_factory(options)
  local world = resolve_world(false)
  if world == nil or type(world.CreateUnit) ~= "function" or Vector3 == nil or Color3 == nil then
    return nil, "visual_unavailable"
  end
  local o = type(options) == "table" and options or {}
  local m2u = (type(o.meters_to_units) == "number" and o.meters_to_units > 0) and o.meters_to_units or M2U
  return { _parent = o.parent, _world = world, _meters_to_units = m2u, create = create_render_handle }
end

local function attach_visual(s, opts, do_retain)
  if s == nil or s.arena_view == nil then return nil, "not_initialized" end
  if s.visual_attached and opts == nil then return true end
  local fac, err
  if type(opts) == "table" and (type(opts.create) == "function" or opts.factory ~= nil) then
    fac = type(opts.create) == "function" and opts or opts.factory
  else
    fac, err = Bootstrap.create_visual_factory(opts)
  end
  if fac == nil then return nil, err or "visual_unavailable" end
  if type(fac) ~= "table" or type(fac.create) ~= "function" then return nil, "invalid_visual_factory" end
  local attached, aerr = s.arena_view:attach_factory(fac)
  if not attached then return nil, aerr end
  if do_retain and not s.visual_attached then
    retain(s.cleanups, dispose_arena_view, s.arena_view)
    s.visual_attached = true
  end
  return true
end

function Bootstrap.attach_visual_factory(options) return attach_visual(active_session, options, true) end

local function relayout_slot(s, slot, frame, w, h)
  if not valid_resolution(w) or not valid_resolution(h) or (slot.lw == w and slot.lh == h) then return end
  if not slot.control then
    slot.res:Relayout(w, h)
    slot.lw, slot.lh = w, h
    return
  end
  if w ~= frame._w or h ~= frame._h then
    if not UiKit.Layout.compute_into(w, h, frame) then return end
    frame._w, frame._h = w, h
  end
  local r = frame[slot.key]
  if slot.knob ~= nil then
    slot.res.Position, slot.res.Size = Vector2.New(r.x, h - r.y - r.h), Vector2.New(r.w, r.h)
    slot.knob.Size, s.joystick_size = Vector2.New(r.w * 0.36, r.h * 0.36), r.w
    set_knob(slot.knob, r.w, 0, 0)
  else
    slot.fac:set_layout_size(w, h)
    slot.res:set_position(r.x, r.y)
    slot.res:set_size(r.w, r.h)
  end
  slot.lw, slot.lh = w, h
end

install_auto_mount = function(builder, s)
  -- 保留极简 Dock 托管动态槽位：冷启动延迟补挂发生在 Init 之后，必须经 Dock 创建未封存子 scope。
  local dock, frame, PC = builder:call(Spoke.Dock.new("client_slots")), UiKit.Layout.new_frame(), PANEL_CREATORS
  ---@type table[]
  local slots = {
    { key = "leaderboard_panel", create = PC.create_leaderboard_panel }, { key = "hud_panel", create = PC.create_hud },
    { key = "color_panel", create = PC.create_color_panel }, { key = "revive_panel", create = PC.create_revive_panel },
    { key = "joystick", create = create_joystick, control = true },
    { key = "skill_button", create = function(_, f) return create_hud_button(s, f, true) end, control = true },
    { key = "leaderboard_toggle", create = function(_, f) return create_hud_button(s, f, false) end, control = true },
  }
  if Kernel.DevConfig.GM_ENABLED == true then slots[#slots + 1] = { key = "gm_panel", create = create_gm_panel } end

  local function try_mount(key, fn)
    local ok, err = pcall(dock.call, dock, key, Spoke.LambdaEpoch.new(fn))
    if not ok then
      dock:drop(key)
      print("client mount " .. key .. ": " .. tostring(err))
    end
    return ok
  end

  local function mount_ui(slot, parent, scope)
    local fac = assert(make_ui_factory(parent, s, s))
    scope:use(fac)
    fac._slot_key, fac._dedicated_panel = slot.key, not slot.control
    local res, knob = slot.create(s, fac, scope)
    assert(res, knob or "ui_slot_unavailable")
    if not slot.control then
      res:Init()
      retain(fac._cleanups, res.dispose, res)
      res:attach_spoke(scope)
      if slot.key == "gm_panel" then
        res:set_mode(false, false)
      else
        res:set_visible(false)
      end
    end
    slot.res, slot.knob, slot.fac, s[slot.key] = res, knob, fac, res
    relayout_slot(s, slot, frame, s.screen_w, s.screen_h)
    if knob ~= nil then
      s.js_vis, s.js_vis_ok, s.js_touch_ok, s.joystick_knob = false, true, true, knob
      s.joystick_size = s.joystick_size or UiKit.Layout.JOYSTICK_MIN_SIZE
    end
  end

  s.relayout_slots = function()
    for _, slot in ipairs(slots) do
      if slot.res ~= nil then
        local ok, err = pcall(relayout_slot, s, slot, frame, s.screen_w, s.screen_h)
        if not ok then print("client relayout " .. slot.key .. ": " .. tostring(err)) end
      end
    end
  end
  local elapsed, visual_at, ui_at, remaining = 0.0, 0.0, 0.0, #slots

  s.poll_mount = function(dt, is_boot)
    elapsed = elapsed + dt
    if not s.visual_attached and elapsed >= visual_at then
      local fac = Bootstrap.create_visual_factory()
      if fac ~= nil and not try_mount("world_renderer", function(scope)
        local av = assert(s.arena_view)
        assert(attach_visual(s, fac))
        scope:on_cleanup(function() dispose_arena_view(av) end)
        s.visual_attached = true
      end) then visual_at = elapsed + MOUNT_RETRY_S end
    end
    if remaining > 0 and elapsed >= ui_at then
      local parent = resolve_ui_root()
      if parent ~= nil then
        local sg, cgt = remaining == #slots and get_service("StarterGui") or nil, Enums and Enums.CoreGuiType
        if sg ~= nil and type(sg.SetCoreGuiEnabled) == "function" and cgt then
          for i = 1, #DISABLED_CORE_GUI do
            local val = cgt[DISABLED_CORE_GUI[i]]
            if val ~= nil then pcall(sg.SetCoreGuiEnabled, sg, val, false) end
          end
        end
        pcall(refresh_resolution, s)
        ui_at = elapsed + MOUNT_RETRY_S
        for _, slot in ipairs(slots) do
          if slot.res == nil and try_mount(slot.key, function(scope) mount_ui(slot, parent, scope) end) then
            remaining = remaining - 1
          end
        end
        Spoke.batch(write_panel_states, s, assert(s.arena_view):view())
        s.reconcile_dirty = true
        if not is_boot then s.sync_rev:set(s.sync_rev:now() + 1) end
      end
    end
    if remaining == 0 and s.visual_attached then s.poll_mount = nil end
  end
  s.auto_mount_boot = true
end

return Bootstrap
