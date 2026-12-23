local Protocol = require("common.arena_messages.api").Protocol
local Kernel = require("common.arena_rules.api")
local UiKit = require("client.arena_panels.api")
local Channel = require("client.gate.channel")
local Input = require("client.gate.input")
local ArenaViewApi = require("client.arena_view.api")
local Spoke = require("common.packages.spoke.api")

local Bootstrap = {}

---@type ClientBootstrapSession?
local active_session = nil
---@type fun(session: ClientBootstrapSession)
local flush_control

local MODE_SELECT_COLOR = "SelectColor"
local MODE_REVIVE_WAITING = "ReviveWaiting"
local MODE_HUD = "HUD"
local MODE_LEADERBOARD = "Leaderboard"
local MODE_DEV_GM = "DevGM"

-- 占位世界换算：待实机探针校准，不视为已证实的米与引擎单位换算事实。
local PLACEHOLDER_METERS_TO_UNITS = 1
local RESOLUTION_POLL_INTERVAL_FRAMES = 30
local ENTER_ROOM_RETRY_INTERVAL_S = 0.6
local UI_MOUNT_RETRY_INTERVAL_S = 1

local function is_finite_number(value)
  return type(value) == "number"
    and value == value
    and value ~= math.huge
    and value ~= -math.huge
end
-- 开发期 GM 构建开关：生产构建恒为关闭，客户端既不创建 GM 节点也不建立 GM 传输通道。
local DEV_GM_CHANNEL = Kernel.DevConfig.GM_CHANNEL

-- 按运行期真源读取构建开关：生产构建恒为关闭。
local function dev_gm_enabled()
  return Kernel.DevConfig.GM_ENABLED == true
end

local LayoutUtil = UiKit.LayoutUtil
local valid_resolution = LayoutUtil.valid_resolution

-- 进入战斗时隐藏不需要的原生 CoreGui 操控控件，仅保留自定义左下摇杆与右下技能键。
local DISABLED_CORE_GUI_TYPES = {
  "Joystick",
  "JumpButton",
  "RollButton",
  "RushButton",
  "LiftButton",
  "BattleButton",
  "ResetButton",
}

---@param service_name string
---@return any?
local function get_game_service(service_name)
  if game == nil or type(game.GetService) ~= "function" then
    return nil
  end
  local ok, service = pcall(game.GetService, game, service_name)
  if not ok then
    return nil
  end
  return service
end

---@param channel_name string
---@return ClientBootstrapRemoteEvent?
local function new_client_remote(channel_name)
  local ok, remote = pcall(RemoteEvent.New, channel_name)
  if not ok or remote == nil then
    return nil
  end
  ---@cast remote ClientBootstrapRemoteEvent
  return remote
end

---@param signal any
---@param callback fun(...: any)
---@return ClientBootstrapConnection?
local function safe_connect_client(signal, callback)
  if signal == nil or signal.Connect == nil then
    return nil
  end
  local ok, connection = pcall(signal.Connect, signal, function(...)
    pcall(callback, ...)
  end)
  if not ok or connection == nil then
    return nil
  end
  return connection
end

local function disconnect_local(connection)
  if connection ~= nil and connection.Disconnect ~= nil then
    connection:Disconnect()
  end
end

local function dispose_listener(listener)
  listener:dispose()
end

local function dispose_node(node)
  if node.RemoveFromParent ~= nil then
    node:RemoveFromParent()
  elseif node.Destroy ~= nil then
    node:Destroy()
  end
end

---@class ClientCleanup
---@field release function
---@field resource any

---@param cleanups ClientCleanup[]
local function retain(cleanups, release, resource)
  if resource ~= nil then
    cleanups[#cleanups + 1] = { release = release, resource = resource }
  end
  return resource
end

---@param cleanups ClientCleanup[]
local function release_all(cleanups)
  while #cleanups > 0 do
    local cleanup = table.remove(cleanups)
    pcall(cleanup.release, cleanup.resource)
  end
end

---@param remote any
local function destroy_remote(remote)
  if remote.Destroy ~= nil then
    remote:Destroy()
  end
end

---@return any?
local function resolve_world_for_create()
  if World ~= nil and type(World.CreateUnit) == "function" then
    return World
  end
  local service = get_game_service("World")
  if service ~= nil and type(service.CreateUnit) == "function" then
    return service
  end
  return World
end

---@return any?
local function resolve_current_camera()
  if World ~= nil and World.CurrentCamera ~= nil then
    return World.CurrentCamera
  end
  local service = get_game_service("World")
  if service ~= nil then
    return service.CurrentCamera
  end
  return nil
end

-- 面板层只下发 RGBA 表；引擎颜色构造只允许发生在宿主适配层。
---@param rgba table?
---@return any?
local function to_engine_color(rgba)
  if type(rgba) ~= "table" then
    return nil
  end
  if Color == nil or Color.New == nil then
    return nil
  end
  return Color.New(rgba[1], rgba[2], rgba[3], rgba[4] or 255)
end

-- 内置圆体字阶：面板只声明常规体或粗圆体两种受控档位。
---@param bold boolean?
---@return any?
local function to_engine_font(bold)
  if Enums == nil or Enums.TextFontType == nil then
    return nil
  end
  if bold == true then
    return Enums.TextFontType.YUANTI_BOLD
  end
  return Enums.TextFontType.YUANTI_REGULAR
end

---@param align string?
---@return any?
local function to_engine_align_h(align)
  if Enums == nil or Enums.EUITextHorizontalAlignment == nil then
    return nil
  end
  if align == "center" then
    return Enums.EUITextHorizontalAlignment.Center
  end
  if align == "right" then
    return Enums.EUITextHorizontalAlignment.Right
  end
  return Enums.EUITextHorizontalAlignment.Left
end

---@param align string?
---@return any?
local function to_engine_align_v(align)
  if Enums == nil or Enums.EUITextVerticalAlignment == nil then
    return nil
  end
  if align == "top" then
    return Enums.EUITextVerticalAlignment.Top
  end
  if align == "bottom" then
    return Enums.EUITextVerticalAlignment.Bottom
  end
  return Enums.EUITextVerticalAlignment.Center
end

-- 九宫格安全钳制：上+下 必须小于高度，左+右 必须小于宽度，否则贴图折叠爆裂。
---@param stretch table?
---@param width number
---@param height number
---@return any?
local function to_engine_stretch(stretch, width, height)
  if type(stretch) ~= "table" then
    return nil
  end
  if Vector4 == nil or Vector4.New == nil then
    return nil
  end
  local max_vertical = math.max(0, math.floor(height * 0.4))
  local max_horizontal = math.max(0, math.floor(width * 0.4))
  local top = math.min(stretch.top or 0, max_vertical)
  local bottom = math.min(stretch.bottom or 0, max_vertical)
  local left = math.min(stretch.left or 0, max_horizontal)
  local right = math.min(stretch.right or 0, max_horizontal)
  return Vector4.New(top, bottom, left, right)
end

local function write_engine_field(node, field, value)
  node[field] = value
end

local function write_constructed_field(node, field, constructor, first, second, third, fourth)
  if fourth ~= nil then
    node[field] = constructor(first, second, third, fourth)
  elseif third ~= nil then
    node[field] = constructor(first, second, third)
  else
    node[field] = constructor(first, second)
  end
end

local function apply_ui_slot(factory, node, field, slot)
  local revision = slot.revision
  local pending = factory._failed_writes[node]
  if pending ~= nil then
    pending[field] = nil
    if next(pending) == nil then
      factory._failed_writes[node] = nil
    end
  end
  local previous = slot.in_flight
  slot.in_flight = revision
  local called, result = pcall(slot.setter, node, field, slot.first, slot.second, slot.third, slot.fourth, slot.fifth)
  local ok = called and result ~= false
  slot.in_flight = previous
  if factory._disposed or factory._writes_stopped then
    return false
  end
  if revision ~= slot.revision then
    if ok then
      slot.clean = false
      return apply_ui_slot(factory, node, field, slot)
    end
    return slot.clean
  end
  slot.clean = ok
  pending = factory._failed_writes[node]
  if ok then
    if pending ~= nil then
      pending[field] = nil
      if next(pending) == nil then factory._failed_writes[node] = nil end
    end
  else
    if pending == nil then
      pending = {}
      factory._failed_writes[node] = pending
    end
    pending[field] = slot
    if factory._session ~= nil then
      factory._session.ui_retries[factory] = true
    end
  end
  return ok
end

local function write_ui_node_field(factory, node, field, setter, first, second, third, fourth, fifth)
  if factory._disposed or factory._writes_stopped then
    return false
  end
  local fields = factory._write_slots[node]
  if fields == nil then
    fields = {}
    factory._write_slots[node] = fields
  end
  local slot = fields[field]
  if slot == nil then
    slot = { revision = 0 }
    fields[field] = slot
  end
  if slot.setter == setter and slot.first == first and slot.second == second and slot.third == third
    and slot.fourth == fourth and slot.fifth == fifth then
    if slot.clean or slot.in_flight == slot.revision then
      return true
    end
  else
    slot.revision = slot.revision + 1
    slot.setter, slot.first, slot.second, slot.third, slot.fourth, slot.fifth = setter, first, second, third, fourth, fifth
    slot.clean = false
  end
  return apply_ui_slot(factory, node, field, slot)
end

local function write_ui_field(adapter, field, setter, ...)
  if adapter._factory._panel_managed then
    local factory = adapter._factory
    if factory._disposed or factory._writes_stopped then return false end
    return pcall(setter, adapter._node, field, ...)
  end
  return write_ui_node_field(adapter._factory, adapter._node, field, setter, ...)
end

local function retry_factory_fields(factory)
  if factory._retrying then
    return
  end
  factory._retrying = true
  for node, fields in pairs(factory._write_slots) do
    for field, slot in pairs(fields) do
      if factory._disposed or factory._writes_stopped then
        break
      end
      local pending = factory._failed_writes[node]
      if pending ~= nil and pending[field] == slot then
        apply_ui_slot(factory, node, field, slot)
      end
    end
  end
  factory._retrying = false
end

local function retry_ui_fields(session)
  for factory in pairs(session.ui_retries) do
    if factory ~= session.joystick_factory then
      retry_factory_fields(factory)
      if next(factory._failed_writes) == nil then
        session.ui_retries[factory] = nil
      end
    end
  end
end

---@param rgba table?
---@return table?
local function copy_rgba(rgba)
  if type(rgba) ~= "table" then
    return nil
  end
  local r = rgba[1]
  local g = rgba[2]
  local b = rgba[3]
  local a = rgba[4] or 255
  if type(r) ~= "number" or type(g) ~= "number" or type(b) ~= "number" or type(a) ~= "number" then
    return nil
  end
  return { r, g, b, a }
end

---@param cached table?
---@param rgba table?
---@return boolean
local function same_rgba(cached, rgba)
  if cached == nil or type(rgba) ~= "table" then
    return false
  end
  return cached[1] == rgba[1]
    and cached[2] == rgba[2]
    and cached[3] == rgba[3]
    and cached[4] == (rgba[4] or 255)
end

---@param adapter table
---@param field string
---@param rgba table?
local function apply_adapter_color(adapter, field, rgba)
  if type(rgba) ~= "table" then
    return
  end
  if Color == nil or Color.New == nil then return end
  return write_ui_field(adapter, field, write_constructed_field, Color.New, rgba[1], rgba[2], rgba[3], rgba[4] or 255)
end

local function apply_button_color(adapter, rgba)
  if Color == nil or Color.New == nil then return end
  return write_ui_node_field(adapter._factory, adapter._node, "Color", write_constructed_field,
    Color.New, rgba[1], rgba[2], rgba[3], rgba[4] or 255)
end

---@param adapter table
local function adapter_apply_stretch(adapter)
  local stretch = adapter._stretch
  if stretch == nil then
    return
  end
  if Vector4 ~= nil and Vector4.New ~= nil then
    -- SE 的 StretchArea 默认按比例解释，Token 的九宫格边距使用像素。
    local flags_ok = write_ui_field(adapter, "StretchAreaPercentEnabled", write_engine_field, false)
    local area_ok = write_ui_field(adapter, "StretchArea", write_constructed_field, to_engine_stretch,
      stretch, adapter._width, adapter._height)
    return flags_ok and area_ok
  end
end

-- 统一逻辑左上原点换算为引擎左下原点：顶层节点相对屏高，容器子节点相对父容器高。
---@param adapter table
local function apply_adapter_position(adapter)
  local parent_adapter = adapter._parent_adapter
  local container_height
  if parent_adapter ~= nil then
    container_height = parent_adapter._height
  else
    local layout = adapter._factory._layout
    container_height = layout ~= nil and layout.height or 0
  end
  local y = adapter._logical_y
  if container_height > 0 then
    y = container_height - adapter._logical_y - adapter._height
  end
  local x = adapter._logical_x
  if not adapter._factory._panel_managed then
    return write_ui_field(adapter, "Position", write_constructed_field, Vector2.New, x, y)
  end
  local depth = adapter._position_depth or 0
  if depth == 0 and adapter._position_x == x and adapter._position_y == y then
    return true
  end
  adapter._position_depth = depth + 1
  local ok = write_ui_field(adapter, "Position", write_constructed_field, Vector2.New, x, y)
  adapter._position_depth = depth
  adapter._position_x, adapter._position_y = ok and x or nil, ok and y or nil
  return ok
end

local function adapter_set_position(self, x, y)
  self._logical_x = x
  self._logical_y = y
  return apply_adapter_position(self)
end

local function adapter_set_size(self, width, height)
  self._width = width
  self._height = height
  local sized = write_ui_field(self, "Size", write_constructed_field, Vector2.New, width, height)
  local stretched = adapter_apply_stretch(self) ~= false
  local positioned = apply_adapter_position(self)
  local ok = sized and stretched and positioned
  local children = self._children
  if children ~= nil then
    for i = 1, #children do
      local child = children[i]
      -- 铺满父容器的子节点（按钮文字标签）必须跟随父级尺寸，
      -- 否则重排后文字框与按钮底板尺寸脱节。
      local child_ok
      if child._fill_parent == true then
        child_ok = adapter_set_size(child, self._width, self._height)
      else
        child_ok = apply_adapter_position(child)
      end
      ok = child_ok and ok
    end
  end
  return ok
end

---@class ClientEuiNodeAdapter
---@field _factory table
---@field _node any
---@field _parent_adapter table?
---@field _children table[]?
---@field _logical_x number
---@field _logical_y number
---@field _width number
---@field _height number
---@field _visible boolean?
---@field _stretch table?
---@field _fill_parent boolean?
local EuiNodeAdapter = {}
EuiNodeAdapter.__index = EuiNodeAdapter

function EuiNodeAdapter:set_text(text)
  return write_ui_field(self, "Text", write_engine_field, text)
end

function EuiNodeAdapter:set_image(image)
  return write_ui_field(self, "Image", write_engine_field, image)
end

function EuiNodeAdapter:set_color(r, g, b)
  if Color == nil or Color.New == nil then return end
  return write_ui_field(self, "Color", write_constructed_field, Color.New, r, g, b, 255)
end

---@param rgba table?
function EuiNodeAdapter:set_rgba(rgba)
  return apply_adapter_color(self, "Color", rgba)
end

---@param rgba table?
function EuiNodeAdapter:set_text_color(rgba)
  return apply_adapter_color(self, "TextColor", rgba)
end

---@param opacity number?
function EuiNodeAdapter:set_opacity(opacity)
  if type(opacity) ~= "number" then return end
  return write_ui_field(self, "Opacity", write_engine_field, opacity)
end

---@param z_order number?
function EuiNodeAdapter:set_z_order(z_order)
  if type(z_order) ~= "number" then return end
  return write_ui_field(self, "LocalZOrder", write_engine_field, z_order)
end

---@param stretch table?
function EuiNodeAdapter:set_stretch(stretch)
  self._stretch = stretch
  adapter_apply_stretch(self)
end

---@param disabled boolean
function EuiNodeAdapter:set_disabled(disabled)
  return write_ui_field(self, "TouchEnabled", write_engine_field, disabled ~= true)
end

function EuiNodeAdapter:set_visible(visible)
  return write_ui_field(self, "Visible", write_engine_field, visible)
end

---@param callback fun()
---@return any?
function EuiNodeAdapter:on_click(callback)
  return self._factory:connect(self._node.OnClicked, callback)
end

EuiNodeAdapter.set_position = adapter_set_position
EuiNodeAdapter.set_size = adapter_set_size

function EuiNodeAdapter:set_font_size(size)
  return write_ui_field(self, "FontSize", write_engine_field, size)
end

---宿主按钮适配器：底板是 EUIImage 色块，文案是挂在底板下的子 EUITextLabel。
---
---SE 实测约束（2026-12 试玩取证）：`EUIButton.ButtonText` 只在按钮贴图自带文本框时（如 10059/10049）
---才落在按钮内；11081 圆角矩形不渲染内建文字，改用 `EUIButton` 会得到空白按钮。
---而 `EUIButton` 不渲染子节点，因此按钮一律走「EUIImage 色块 + 子 EUITextLabel」，
---这也是官方 `eggy-se-ui-dev` 的 `_createColorBtn` 模式。
---@class ClientEuiButtonAdapter
---@field _factory table
---@field _node any
---@field _label table?
---@field _parent_adapter table?
---@field _children table[]?
---@field _logical_x number
---@field _logical_y number
---@field _width number
---@field _height number
---@field _visible boolean?
---@field _stretch table?
---@field _normal_rgba table?
---@field _press_rgba table?
---@field _disable_rgba table?
---@field _disabled boolean
local EuiButtonAdapter = {}
EuiButtonAdapter.__index = EuiButtonAdapter

function EuiButtonAdapter:set_text(text)
  if self._label ~= nil then
    return self._label:set_text(text)
  end
end

function EuiButtonAdapter:set_visible(visible)
  self._visible = visible
  local ok = write_ui_field(self, "Visible", write_engine_field, visible)
  if self._label ~= nil then
    return self._label:set_visible(self._visible) and ok
  end
  return ok
end

function EuiButtonAdapter:set_disabled(disabled)
  self._disabled = disabled == true
  local ok = write_ui_field(self, "TouchEnabled", write_engine_field, not self._disabled)
  local rgba = self._disabled and self._disable_rgba or self._normal_rgba
  if rgba ~= nil then return apply_button_color(self, rgba) and ok end
  return ok
end

---@param rgba table?
function EuiButtonAdapter:set_rgba(rgba)
  if not self._factory._panel_managed and same_rgba(self._normal_rgba, rgba) then
    return
  end
  local copied = copy_rgba(rgba)
  if copied == nil then
    return
  end
  self._normal_rgba = copied
  if not self._disabled then
    return apply_button_color(self, copied)
  end
end

---@param rgba table?
function EuiButtonAdapter:set_text_color(rgba)
  if self._label ~= nil then
    return self._label:set_text_color(rgba)
  end
end

---@param z_order number?
function EuiButtonAdapter:set_z_order(z_order)
  if type(z_order) == "number" then return write_ui_field(self, "LocalZOrder", write_engine_field, z_order) end
end

---@param stretch table?
function EuiButtonAdapter:set_stretch(stretch)
  self._stretch = stretch
  adapter_apply_stretch(self)
end

function EuiButtonAdapter:set_font_size(size)
  if self._label ~= nil then
    return self._label:set_font_size(size)
  end
end

EuiButtonAdapter.set_position = adapter_set_position
EuiButtonAdapter.set_size = adapter_set_size

function EuiButtonAdapter:on_click(callback)
  return self._factory:connect(self._node.OnClicked, callback)
end

---绑定色块按钮的按下反馈：按下切到按下染色，抬起恢复常态或禁用染色。
---@param adapter table
local function bind_button_press(adapter)
  local node = adapter._node
  if node == nil then
    return
  end
  local factory = adapter._factory
  factory:connect(node.OnTouchBegan, function()
    if not adapter._disabled and adapter._press_rgba ~= nil then
      apply_button_color(adapter, adapter._press_rgba)
    end
  end)
  factory:connect(node.OnTouchEnded, function()
    local rgba = adapter._disabled and adapter._disable_rgba or adapter._normal_rgba
    if rgba ~= nil then
      apply_button_color(adapter, rgba)
    end
  end)
end

---@class ClientEuiUiFactory
---@field _parent any
---@field _world any
---@field _layout { width: number, height: number }
---@field _cleanups ClientCleanup[]
---@field _session ClientBootstrapSession?
---@field _disposed boolean?
---@field _writes_stopped boolean?
---@field _retrying boolean?
---@field _slot_key string?
---@field _dedicated_panel boolean?
---@field _panel_managed boolean?
---@field _failed_writes table<any, table<string, table>>
---@field _write_slots table<any, table<string, table>>
local EuiUiFactory = {}
EuiUiFactory.__index = EuiUiFactory

function EuiUiFactory:connect(signal, callback)
  if self._disposed then
    error("ui_factory_disposed", 2)
  end
  local connection = safe_connect_client(signal, callback)
  if self._disposed then
    disconnect_local(connection)
    return nil
  end
  return retain(self._cleanups, disconnect_local, connection)
end

---@param factory ClientEuiUiFactory
---@param parent_opt any?
---@return any, table?
local function resolve_parent(factory, parent_opt)
  if type(parent_opt) == "table" and parent_opt._node ~= nil then
    return parent_opt._node, parent_opt
  end
  return parent_opt or factory._parent, nil
end

---@param parent_adapter table?
---@param child table
local function attach_child(parent_adapter, child)
  if parent_adapter == nil then
    return
  end
  local children = parent_adapter._children
  if children == nil then
    children = {}
    parent_adapter._children = children
  end
  children[#children + 1] = child
end

local function seed_ui_fields(factory, node, initial)
  if factory._panel_managed and initial.applied_color == nil then return end
  local function seed(field, setter, first, second, third, fourth, fifth)
    if first == nil then return end
    factory._write_slots[node][field] = {
      revision = 0, clean = true, setter = setter,
      first = first, second = second, third = third, fourth = fourth, fifth = fifth,
    }
  end
  factory._write_slots[node] = {}
  local rgba = initial.applied_color or initial.color
  if rgba ~= nil and Color ~= nil then
    seed("Color", write_constructed_field, Color.New, rgba[1], rgba[2], rgba[3], rgba[4] or 255)
  end
  if factory._panel_managed then return end
  seed("Position", write_constructed_field, Vector2.New, 0, 0)
  seed("Size", write_constructed_field, Vector2.New, 0, 0)
  seed("Visible", write_engine_field, initial.visible == true)
  seed("TouchEnabled", write_engine_field, initial.touch_enabled == true)
  seed("Text", write_engine_field, initial.text)
  seed("Image", write_engine_field, initial.image)
  seed("FontSize", write_engine_field, initial.font_size)
  seed("Opacity", write_engine_field, initial.opacity)
  seed("LocalZOrder", write_engine_field, initial.z_order)
  rgba = initial.text_color
  if rgba ~= nil and Color ~= nil then
    seed("TextColor", write_constructed_field, Color.New, rgba[1], rgba[2], rgba[3], rgba[4] or 255)
  end
end

---@param factory table
---@param node any
---@param parent_adapter table?
---@param initial table?
---@return table?
local function wrap_eui_node(factory, node, parent_adapter, initial)
  if node == nil then
    return nil
  end
  initial = initial or {}
  seed_ui_fields(factory, node, initial)
  local adapter = setmetatable({
    _factory = factory,
    _node = node,
    _parent_adapter = parent_adapter,
    _children = nil,
    _logical_x = 0,
    _logical_y = 0,
    _width = 0,
    _height = 0,
    _visible = initial.visible == true,
    _stretch = nil,
  }, EuiNodeAdapter)
  attach_child(parent_adapter, adapter)
  return adapter
end

---@param factory table
---@param node any
---@param parent_adapter table?
---@param stretch table?
---@param initial table?
---@return table?
local function wrap_eui_button(factory, node, parent_adapter, stretch, initial)
  if node == nil then
    return nil
  end
  initial = initial or {}
  seed_ui_fields(factory, node, initial)
  local adapter = setmetatable({
    _factory = factory,
    _node = node,
    _parent_adapter = parent_adapter,
    _children = nil,
    _logical_x = 0,
    _logical_y = 0,
    _width = 0,
    _height = 0,
    _visible = initial.visible == true,
    _stretch = stretch,
    _normal_rgba = copy_rgba(initial.normal_color),
    _press_rgba = copy_rgba(initial.press_color),
    _disable_rgba = copy_rgba(initial.disable_color),
    _disabled = initial.disabled == true,
  }, EuiButtonAdapter)
  attach_child(parent_adapter, adapter)
  return adapter
end

function EuiUiFactory:_create_unit(unit_type, values)
  if self._disposed then
    error("ui_factory_disposed", 2)
  end
  local world = self._world
  if world == nil or type(world.CreateUnit) ~= "function" then
    return nil
  end
  local ok, node = pcall(world.CreateUnit, world, unit_type, values)
  if not ok then
    return nil
  end
  if self._disposed and node ~= nil then
    dispose_node(node)
    return nil
  end
  return retain(self._cleanups, dispose_node, node)
end

function EuiUiFactory:create_container(name, options)
  if type(options) ~= "table" then
    options = {}
  end
  local parent_node, parent_adapter = resolve_parent(self, options.parent)
  local node = self:_create_unit("EUILayout", {
    Name = name,
    Parent = parent_node,
    Anchor = Vector2.New(0, 0),
    Visible = false,
    LocalZOrder = options.z_order or UiKit.Tokens.Z.HUD_BG,
    Position = Vector2.New(0, 0),
    Size = Vector2.New(0, 0),
  })
  return wrap_eui_node(self, node, parent_adapter, {
    visible = false,
    touch_enabled = false,
    z_order = options.z_order or UiKit.Tokens.Z.HUD_BG,
  })
end

function EuiUiFactory:create_label(name, options)
  if type(options) ~= "table" then
    options = {}
  end
  local parent_node, parent_adapter = resolve_parent(self, options.parent)
  local text_color = to_engine_color({ 255, 255, 255, 255 })
  local values = {
    Name = name,
    Parent = parent_node,
    Anchor = Vector2.New(0, 0),
    Text = options.text or "",
    TextColor = text_color,
    FontSize = options.font_size or 16,
    Visible = false,
    TouchEnabled = false,
    SwallowTouchEnabled = false,
    LocalZOrder = options.z_order or UiKit.Tokens.Z.MODAL_CONTENT,
    Position = Vector2.New(0, 0),
    Size = Vector2.New(0, 0),
  }
  local font = to_engine_font(options.bold)
  if font ~= nil then
    values.Font = font
  end
  local align_h = to_engine_align_h(options.align_h)
  if align_h ~= nil then
    values.TextHorizontalAlignment = align_h
  end
  local align_v = to_engine_align_v(options.align_v)
  if align_v ~= nil then
    values.TextVerticalAlignment = align_v
  end
  if options.color ~= nil then
    local rgba = to_engine_color(options.color)
    if rgba ~= nil then
      values.TextColor = rgba
    end
  end
  local node = self:_create_unit("EUITextLabel", values)
  return wrap_eui_node(self, node, parent_adapter, {
    text = values.Text,
    font_size = values.FontSize,
    visible = false,
    touch_enabled = false,
    z_order = values.LocalZOrder,
    text_color = options.color or { 255, 255, 255, 255 },
  })
end

function EuiUiFactory:create_image(name, options)
  if type(options) ~= "table" then
    options = {}
  end
  local parent_node, parent_adapter = resolve_parent(self, options.parent)
  local touch_enabled = options.touch_enabled == true
  local swallow_touch = touch_enabled and (options.swallow_touch ~= false)
  local values = {
    Name = name,
    Parent = parent_node,
    Anchor = Vector2.New(0, 0),
    Image = options.image or "",
    Visible = false,
    TouchEnabled = touch_enabled,
    SwallowTouchEnabled = swallow_touch,
    LocalZOrder = options.z_order or UiKit.Tokens.Z.MODAL_CONTENT,
    Position = Vector2.New(0, 0),
    Size = Vector2.New(0, 0),
  }
  if options.color ~= nil then
    local rgba = to_engine_color(options.color)
    if rgba ~= nil then
      values.Color = rgba
    end
  end
  if type(options.opacity) == "number" then
    values.Opacity = options.opacity
  end
  if type(options.z_order) == "number" then
    values.LocalZOrder = options.z_order
  end
  if type(options.stretch) == "table" then
    values.StretchAreaPercentEnabled = false
  end
  local node = self:_create_unit("EUIImage", values)
  local adapter = wrap_eui_node(self, node, parent_adapter, {
    image = values.Image,
    visible = false,
    touch_enabled = touch_enabled,
    z_order = values.LocalZOrder,
    opacity = options.opacity,
    color = options.color,
  })
  if adapter == nil then
    return nil
  end
  if type(options.stretch) == "table" and node ~= nil then
    node.StretchAreaPercentEnabled = false
  end
  if touch_enabled and node ~= nil then
    node.TouchEnabled = true
    node.SwallowTouchEnabled = swallow_touch
  end
  adapter._stretch = options.stretch
  return adapter
end

function EuiUiFactory:set_layout_size(screen_width, screen_height)
  if valid_resolution(screen_width) and valid_resolution(screen_height) then
    self._layout.width = screen_width
    self._layout.height = screen_height
  end
end

function EuiUiFactory:_stop_panel_writes()
  self._writes_stopped = true
  if self._session ~= nil then
    self._session.ui_retries[self] = nil
  end
  for node in pairs(self._failed_writes) do
    self._failed_writes[node] = nil
  end
end

function EuiUiFactory:dispose()
  self._disposed = true
  self:_stop_panel_writes()
  release_all(self._cleanups)
  return true
end

function EuiUiFactory:_manage_panel_writes()
  self._panel_managed = true
end

function EuiUiFactory:_flush_panel()
  local session = self._session
  if session ~= nil and self._slot_key ~= nil then flush_control(session) end
end

function EuiUiFactory:_panel_projected()
  local session = self._session
  if self._panel_managed and session ~= nil and session.project_modal then
    session.modal_revision:set(session.modal_revision:now() + 1)
  end
end

function EuiUiFactory:_for_panel()
  if self._disposed then
    error("ui_factory_disposed", 2)
  end
  if self._dedicated_panel then
    return self
  end
  local panel_factory = setmetatable({
    _parent = self._parent,
    _world = self._world,
    _layout = { width = self._layout.width, height = self._layout.height },
    _cleanups = {},
    _session = self._session,
    _slot_key = self._slot_key,
    _dedicated_panel = true,
    _failed_writes = {},
    _write_slots = {},
  }, EuiUiFactory)
  return retain(self._cleanups, EuiUiFactory.dispose, panel_factory)
end

local function set_mesh_with_default_skin(unit, mesh_id)
  local result = unit.SetRenderMeshWithDefaultSkin(unit, mesh_id)
  if result == false then
    return false
  end
  -- SE 实测对不存在的 mesh 不抛错，而是写入 official://skin/0 占位皮肤；SkinId 读取异常同样视为装载失败。
  return unit.SkinId ~= "official://skin/0"
end

local function write_model_color1(unit, color3)
  unit.ModelColor1 = color3
end

local function write_model_alpha(unit, alpha)
  unit.ModelAlpha = alpha
end

local function try_render_mesh(unit, mesh_id)
  if type(mesh_id) ~= "string" or mesh_id == "" then
    return false
  end
  local ok, loaded = pcall(set_mesh_with_default_skin, unit, mesh_id)
  return ok and loaded == true
end

local function apply_render_mesh(unit, descriptor)
  if unit == nil or unit.SetRenderMeshWithDefaultSkin == nil then
    return nil
  end
  local primary = descriptor.mesh_id
  local fallback = descriptor.fallback_mesh_id
  if try_render_mesh(unit, primary) then
    return primary
  end
  if fallback ~= primary and try_render_mesh(unit, fallback) then
    return fallback
  end
  return nil
end

-- 探测缓存以 Vector3.New 引用为键：引擎全局不变时只探测一次，测试替换构造器时会重新探测。
local probed_vector3_new = nil
local vector3_component_writable = false

---@param x number
---@param y number
---@param z number
---@return any?
local function new_vector3(x, y, z)
  if Vector3 == nil or type(Vector3.New) ~= "function" then
    return nil
  end
  local ok, vec = pcall(Vector3.New, x, y, z)
  if not ok then
    return nil
  end
  return vec
end

---@return boolean
local function is_vector3_component_writable()
  if Vector3 == nil or type(Vector3.New) ~= "function" then
    return false
  end
  if probed_vector3_new == Vector3.New then
    return vector3_component_writable
  end
  probed_vector3_new = Vector3.New
  vector3_component_writable = false
  local vec = new_vector3(0, 0, 0)
  if vec ~= nil then
    local ok, matched = pcall(function()
      vec.x = 1
      return vec.x == 1
    end)
    vector3_component_writable = ok and matched == true
  end
  return vector3_component_writable
end

local DEFAULT_MESH_SPEC = {
  size = { x = 1, y = 1, z = 1 },
  pivot = "center",
  tint1 = { r = 255, g = 255, b = 255 },
}

local function mesh_spec_of(mesh_id)
  local specs = ArenaViewApi.Config.MESH_SPECS
  local spec = specs ~= nil and mesh_id ~= nil and specs[mesh_id] or nil
  if spec == nil then
    return DEFAULT_MESH_SPEC
  end
  return spec
end

local function positive_base(value)
  if type(value) ~= "number" or value <= 0 then
    return 1
  end
  return value
end

---@class ClientWorldRenderHandle
---@field _factory table
---@field _units any[]
---@field _mesh_id string?
---@field _fallback_mesh_id string?
---@field _color_r any
---@field _color_g any
---@field _color_b any
---@field _alpha any
---@field _positions any[]
---@field _scales any[]
---@field _applied_mesh_id string?
---@field _tint_active boolean?
local WorldRenderHandle = {}
WorldRenderHandle.__index = WorldRenderHandle

local function sub_unit_count(descriptor)
  if descriptor.shape == "trail" then
    return 5
  end
  if descriptor.shape == "line" then
    local length_m = descriptor.length_m or 0
    local count = math.ceil(length_m)
    if count < 2 then
      count = 2
    elseif count > 8 then
      count = 8
    end
    return count
  end
  return 1
end

function WorldRenderHandle.new(factory, descriptor)
  local handle = setmetatable({
    _factory = factory,
    _units = {},
    _mesh_id = nil,
    _fallback_mesh_id = nil,
    _color_r = nil,
    _color_g = nil,
    _color_b = nil,
    _alpha = nil,
    _positions = {},
    _scales = {},
    _last_transforms = {},
    _applied_mesh_id = nil,
    _tint_active = nil,
  }, WorldRenderHandle)
  local count = sub_unit_count(descriptor)
  for _ = 1, count do
    local position = new_vector3(0, 0, 0)
    local scale = new_vector3(1, 1, 1)
    local values = {
      Position = position,
      Scale = scale,
      ModelVisible = true,
      ModelAlpha = 1,
      UseSkinList = false,
      CastShadow = false,
    }
    if factory._parent ~= nil then
      values.Parent = factory._parent
    end
    local ok, unit = pcall(factory._world.CreateUnit, factory._world, "RenderUnit", values)
    if not ok then
      unit = nil
    end
    if unit ~= nil then
      local index = #handle._units + 1
      handle._units[index] = unit
      handle._positions[index] = position
      handle._scales[index] = scale
      handle._last_transforms[index] = {}
    end
  end
  if #handle._units == 0 then
    return nil
  end
  local ok = pcall(handle.update, handle, descriptor)
  if not ok then
    handle:destroy()
    return nil
  end
  return handle
end

function WorldRenderHandle:_apply_mesh(descriptor)
  local mesh_id = descriptor.mesh_id
  local fallback_mesh_id = descriptor.fallback_mesh_id
  if mesh_id == self._mesh_id and fallback_mesh_id == self._fallback_mesh_id and self._applied_mesh_id ~= nil then
    return false
  end
  self._mesh_id = mesh_id
  self._fallback_mesh_id = fallback_mesh_id
  local first_applied = nil
  for i = 1, #self._units do
    local applied = apply_render_mesh(self._units[i], descriptor)
    if first_applied == nil then
      first_applied = applied
    end
  end
  self._applied_mesh_id = first_applied
  return true
end

function WorldRenderHandle:_apply_color(descriptor, mesh_changed)
  local applied_mesh = self._applied_mesh_id
  local specs = ArenaViewApi.Config.MESH_SPECS
  local spec = (specs ~= nil and applied_mesh ~= nil) and specs[applied_mesh] or nil
  local tint1 = spec ~= nil and spec.tint1 or nil
  local is_placeholder_fallback = descriptor.using_fallback == true
    or (applied_mesh ~= nil and descriptor.mesh_id ~= nil and applied_mesh ~= descriptor.mesh_id)
  local want_tint = descriptor.tint_color == true or is_placeholder_fallback
  local color = want_tint and descriptor.color or tint1
  local r = color ~= nil and color.r or 255
  local g = color ~= nil and color.g or 255
  local b = color ~= nil and color.b or 255
  local alpha = descriptor.alpha or 1
  local color_changed = r ~= self._color_r or g ~= self._color_g or b ~= self._color_b
  local alpha_changed = alpha ~= self._alpha
  local tint_mode_changed = want_tint ~= self._tint_active
  if not mesh_changed and not color_changed and not alpha_changed and not tint_mode_changed then
    return
  end
  local write_color = (want_tint and (mesh_changed or color_changed or tint_mode_changed))
    or (not want_tint and self._tint_active == true and tint1 ~= nil)
  local color3 = write_color and Color3.FromRGB(r, g, b) or nil
  self._color_r = r
  self._color_g = g
  self._color_b = b
  self._alpha = alpha
  self._tint_active = want_tint
  for i = 1, #self._units do
    local unit = self._units[i]
    if color3 ~= nil then
      -- ADR-0004 实机约束：只写 ModelColor1；写 ModelColor2~4 会重载默认皮肤并抹掉槽 1 颜色。
      pcall(write_model_color1, unit, color3)
    end
    if mesh_changed or alpha_changed then
      pcall(write_model_alpha, unit, alpha)
    end
  end
end

function WorldRenderHandle:_set_transform(index, unit, position_x_units, position_y_units, position_z_units, scale_x_units, scale_y_units, scale_z_units)
  local cache = self._last_transforms[index]
  if cache.x == position_x_units
    and cache.y == position_y_units
    and cache.z == position_z_units
    and cache.sx == scale_x_units
    and cache.sy == scale_y_units
    and cache.sz == scale_z_units
  then
    return
  end
  local applied_in_place = false
  if is_vector3_component_writable() then
    -- 分量可写时复用预分配向量，稳态更新只写分量，不再逐帧构造 Vector3。
    local position_vector = self._positions[index]
    local scale_vector = self._scales[index]
    if position_vector ~= nil and scale_vector ~= nil then
      position_vector.x = position_x_units
      position_vector.y = position_y_units
      position_vector.z = position_z_units
      scale_vector.x = scale_x_units
      scale_vector.y = scale_y_units
      scale_vector.z = scale_z_units
      unit.Position = position_vector
      unit.Scale = scale_vector
      applied_in_place = true
    end
  end
  if not applied_in_place then
    -- Issue #47 只读回退：引擎只读值对象不可就地写分量，仅在变换缓存未命中时构造新 Vector3。
    local position_vector = new_vector3(position_x_units, position_y_units, position_z_units)
    local scale_vector = new_vector3(scale_x_units, scale_y_units, scale_z_units)
    if position_vector == nil or scale_vector == nil then
      error("vector3_construct_failed")
    end
      unit.Position = position_vector
      unit.Scale = scale_vector
  end
  cache.x = position_x_units
  cache.y = position_y_units
  cache.z = position_z_units
  cache.sx = scale_x_units
  cache.sy = scale_y_units
  cache.sz = scale_z_units
end

function WorldRenderHandle:update(descriptor)
  local mesh_changed = self:_apply_mesh(descriptor)
  self:_apply_color(descriptor, mesh_changed)
  local unit_scale = self._factory._meters_to_units
  local spec = mesh_spec_of(self._applied_mesh_id)
  local bx = positive_base(spec.size and spec.size.x)
  local by = positive_base(spec.size and spec.size.y)
  local bz = positive_base(spec.size and spec.size.z)
  if descriptor.shape == "trail" or descriptor.shape == "line" then
    local origin_x_m = descriptor.origin_x_m or descriptor.x_m or 0
    local origin_y_m = descriptor.origin_y_m or descriptor.y_m or 0
    local target_x_m = descriptor.target_x_m or origin_x_m
    local target_y_m = descriptor.target_y_m or origin_y_m
    local width_m = descriptor.width_m or descriptor.diameter_m or 0.45
    local height_m = descriptor.height_m or 0.5
    local pos_y_units = height_m * unit_scale
    local sx = width_m * unit_scale / bx
    local sy = 0.35 * unit_scale / by
    local sz = width_m * unit_scale / bz
    local count = #self._units
    for i = 1, count do
      local ratio = (i - 0.5) / count
      local x_m = origin_x_m + (target_x_m - origin_x_m) * ratio
      local y_m = origin_y_m + (target_y_m - origin_y_m) * ratio
      self:_set_transform(
        i,
        self._units[i],
        x_m * unit_scale,
        pos_y_units,
        y_m * unit_scale,
        sx,
        sy,
        sz
      )
    end
    return
  end
  local x_m = descriptor.x_m or 0
  local y_m = descriptor.y_m or 0
  local height_m = descriptor.height_m or 0
  local scale_x_m = descriptor.scale_x_m or descriptor.diameter_m or 1
  local scale_y_m = descriptor.scale_y_m or descriptor.diameter_m or scale_x_m
  local scale_z_m = descriptor.scale_z_m or descriptor.diameter_m or scale_x_m
  local pos_x_units = x_m * unit_scale
  local pos_z_units = y_m * unit_scale
  local pos_y_units = height_m * unit_scale
  local sx, sy, sz
  if spec.pivot == "bottom" then
    -- 官方食物/道具模型为底部轴心：保持模型自然长宽比，底部对齐逻辑底面 height_m - diameter/2。
    local max_target = math.max(scale_x_m, scale_y_m, scale_z_m)
    local max_base = math.max(bx, by, bz)
    local uniform_scale = max_target * unit_scale / max_base
    sx, sy, sz = uniform_scale, uniform_scale, uniform_scale
    pos_y_units = (height_m - scale_y_m * 0.5) * unit_scale
  elseif descriptor.shape == "ring" then
    local thickness_m = scale_y_m
    if thickness_m >= scale_x_m * 0.5 then
      thickness_m = scale_x_m * 0.18
    end
    sx = scale_x_m * unit_scale / bx
    sy = thickness_m * unit_scale / by
    sz = scale_z_m * unit_scale / bz
  else
    sx = scale_x_m * unit_scale / bx
    sy = scale_y_m * unit_scale / by
    sz = scale_z_m * unit_scale / bz
  end
  for i = 1, #self._units do
    self:_set_transform(i, self._units[i], pos_x_units, pos_y_units, pos_z_units, sx, sy, sz)
  end
end

function WorldRenderHandle:destroy()
  local remaining_units = {}
  for i = 1, #self._units do
    local unit = self._units[i]
    if unit ~= nil and unit.Destroy ~= nil then
      local ok, destroyed = pcall(unit.Destroy, unit)
      if not ok or destroyed == false then
        remaining_units[#remaining_units + 1] = unit
      end
    end
  end
  self._units = remaining_units
  if #remaining_units == 0 then
    self._positions = {}
    self._scales = {}
    self._last_transforms = {}
  end
  return #remaining_units == 0
end

---@class ClientWorldRenderFactory
---@field _parent any?
---@field _meters_to_units number
local WorldRenderFactory = {}
WorldRenderFactory.__index = WorldRenderFactory

function WorldRenderFactory.new(options)
  local world = resolve_world_for_create()
  if world == nil or type(world.CreateUnit) ~= "function" or Vector3 == nil or Color3 == nil then
    return nil, "visual_unavailable"
  end
  if type(options) ~= "table" then
    options = {}
  end
  local meters_to_units = options.meters_to_units
  if type(meters_to_units) ~= "number" or meters_to_units <= 0 then
    meters_to_units = PLACEHOLDER_METERS_TO_UNITS
  end
  return setmetatable({
    _parent = options.parent,
    _world = world,
    _meters_to_units = meters_to_units,
  }, WorldRenderFactory)
end

function WorldRenderFactory:create(descriptor)
  return WorldRenderHandle.new(self, descriptor)
end

function EuiUiFactory:create_button(name, options)
  if type(options) ~= "table" then
    options = {}
  end
  local tokens = UiKit.Tokens
  local parent_node, parent_adapter = resolve_parent(self, options.parent)
  local image = options.image or tokens.ASSET.ROUND_RECT
  local stretch = options.stretch
  if stretch == nil and image == tokens.ASSET.ROUND_RECT then
    stretch = tokens.STRETCH.BUTTON
  end
  local is_disabled = options.disabled == true
  local normal_rgba = options.color or tokens.COLOR.BTN_BLUE
  local press_rgba = options.press_color or options.color or tokens.COLOR.BTN_BLUE_PRESS
  local disable_rgba = options.disable_color or tokens.COLOR.BTN_DISABLED
  local applied_rgba = is_disabled and disable_rgba or normal_rgba
  local values = {
    Name = name,
    Parent = parent_node,
    Anchor = Vector2.New(0, 0),
    Image = image,
    Color = to_engine_color(applied_rgba),
    TouchEnabled = not is_disabled,
    SwallowTouchEnabled = true,
    Visible = false,
    LocalZOrder = options.z_order or tokens.Z.MODAL_CONTENT,
    Position = Vector2.New(0, 0),
    Size = Vector2.New(0, 0),
  }
  if type(stretch) == "table" then
    values.StretchAreaPercentEnabled = false
  end
  local node = self:_create_unit("EUIImage", values)
  if node ~= nil then
    node.TouchEnabled = not is_disabled
    node.SwallowTouchEnabled = true
    if type(stretch) == "table" then
      node.StretchAreaPercentEnabled = false
    end
  end
  local adapter = wrap_eui_button(self, node, parent_adapter, stretch, {
    visible = false,
    touch_enabled = not is_disabled,
    z_order = values.LocalZOrder,
    disabled = is_disabled,
    normal_color = normal_rgba,
    press_color = press_rgba,
    disable_color = disable_rgba,
    applied_color = applied_rgba,
  })
  if adapter == nil then
    return nil
  end
  -- 按钮文案由子 EUITextLabel 承载：EUIImage 不渲染内建文字，
  -- 子标签铺满按钮底板并居中对齐，文字才会稳定落在按钮内。
  local label = self:create_label(name .. "_text", {
    parent = adapter,
    text = options.text or "",
    color = options.text_color or tokens.COLOR.BTN_BLUE_TEXT,
    bold = options.bold ~= false,
    font_size = options.font_size or tokens.FONT_SIZE.BUTTON,
    align_h = "center",
    align_v = "center",
    z_order = options.z_order or tokens.Z.MODAL_CONTENT,
  })
  if label ~= nil then
    label._fill_parent = true
    adapter._label = label
  end
  bind_button_press(adapter)
  return adapter
end

---@return any?
local function read_local_eui_manager(players)
  local local_player = players.LocalPlayer
  if local_player == nil then
    return nil
  end
  local player_gui = local_player.PlayerGui
  if player_gui == nil then
    return nil
  end
  return player_gui.EuiManager
end

local function read_local_user_id(players)
  local local_player = players.LocalPlayer
  if local_player == nil then
    return nil
  end
  return local_player.UserId
end

local function resolve_eui_manager()
  local players = get_game_service("Players")
  if players == nil then
    return nil
  end
  local ok, manager = pcall(read_local_eui_manager, players)
  if not ok then
    return nil
  end
  return manager
end

local function get_ui_root(manager)
  return manager:GetRootNode()
end

local function resolve_ui_root()
  local manager = resolve_eui_manager()
  if manager == nil then
    return nil, "eui_manager_unavailable"
  end
  local ok, root = pcall(get_ui_root, manager)
  if not ok or root == nil then
    return nil, "ui_root_unavailable"
  end
  return root
end

---@return string?
local function resolve_local_account_id()
  local players = get_game_service("Players")
  if players == nil then
    return nil
  end
  local ok, user_id = pcall(read_local_user_id, players)
  if not ok or user_id == nil then
    return nil
  end
  local account_id = tostring(user_id)
  if #account_id == 0 then
    return nil
  end
  return Kernel.AccountToken.encode(account_id)
end

---@return number?, number?
local function read_device_resolution()
  local manager = resolve_eui_manager()
  if manager == nil or type(manager.GetDeviceResolution) ~= "function" then
    return nil, nil
  end
  local ok, resolution = pcall(manager.GetDeviceResolution, manager)
  if not ok or resolution == nil then
    return nil, nil
  end
  local width = resolution.x
  local height = resolution.y
  if not valid_resolution(width) or not valid_resolution(height) then
    return nil, nil
  end
  return width, height
end

local function apply_camera_properties(camera_unit, mode, pitch, distance, focus, position, cframe)
  if mode ~= nil then
    camera_unit.Mode = mode
  end
  camera_unit.Pitch = pitch
  camera_unit.Distance = distance
  camera_unit.Focus = focus
  camera_unit.Position = position
  camera_unit.CFrame = cframe
end

---@param session ClientBootstrapSession
---@return boolean
local function sync_camera(session)
  if session.arena_view == nil or Vector3 == nil or type(Vector3.New) ~= "function" then
    return false
  end
  local camera_unit = resolve_current_camera()
  if camera_unit == nil then
    return false
  end
  local view = session.arena_view:view()
  ---@type { has_target: boolean?, x_m: number?, y_m: number?, pitch_deg: number?, distance_m: number? }
  local camera_view = view.camera
  if camera_view == nil or not camera_view.has_target then
    return false
  end
  local scale = PLACEHOLDER_METERS_TO_UNITS
  local focus_x = (camera_view.x_m or 0) * scale
  local focus_z = (camera_view.y_m or 0) * scale
  local pitch_deg = camera_view.pitch_deg or 55
  local distance = (camera_view.distance_m or 0) * scale
  local pitch_rad = pitch_deg * math.pi / 180
  local horizontal = distance * math.cos(pitch_rad)
  local vertical = distance * math.sin(pitch_rad)
  local position_x = focus_x
  local position_y = vertical
  local position_z = focus_z + horizontal
  local vectors = session.camera_vectors
  if vectors == nil then
    vectors = {
      focus = new_vector3(0, 0, 0),
      position = new_vector3(0, 0, 0),
      direction = new_vector3(0, 0, 0),
      up = new_vector3(0, 1, 0),
    }
    session.camera_vectors = vectors
  end
  local focus, position, direction
  if is_vector3_component_writable() and vectors.focus ~= nil and vectors.position ~= nil and vectors.direction ~= nil then
    focus = vectors.focus
    position = vectors.position
    direction = vectors.direction
    focus.x = focus_x
    focus.y = 0
    focus.z = focus_z
    position.x = position_x
    position.y = position_y
    position.z = position_z
    direction.x = focus_x - position_x
    direction.y = -position_y
    direction.z = focus_z - position_z
  else
    if vectors.last_focus_x == focus_x
      and vectors.last_focus_z == focus_z
      and vectors.last_pos_y == position_y
      and vectors.last_pos_z == position_z
      and vectors.focus ~= nil
      and vectors.position ~= nil
      and vectors.direction ~= nil
    then
      focus = vectors.focus
      position = vectors.position
      direction = vectors.direction
    else
      -- Issue #47 只读回退：相机值未变化时复用上次构造的只读向量，避免静止帧重复分配。
      focus = new_vector3(focus_x, 0, focus_z)
      position = new_vector3(position_x, position_y, position_z)
      direction = new_vector3(focus_x - position_x, -position_y, focus_z - position_z)
      if focus == nil or position == nil or direction == nil then
        return false
      end
      vectors.focus = focus
      vectors.position = position
      vectors.direction = direction
      vectors.last_focus_x = focus_x
      vectors.last_focus_z = focus_z
      vectors.last_pos_y = position_y
      vectors.last_pos_z = position_z
    end
  end
  ---@type any
  local cframe = position
  if CFrame ~= nil and type(CFrame.LookAlong) == "function" then
    -- CFrame.LookAlong 只返回新对象且 API 未提供就地覆写，构造结果无法复用。
    local ok, built = pcall(CFrame.LookAlong, position, direction, vectors.up)
    if ok and built ~= nil then
      cframe = built
    end
  end
  local mode = nil
  if Enums ~= nil and Enums.CameraMode ~= nil then
    mode = Enums.CameraMode.SCRIPTABLE
  end
  pcall(apply_camera_properties, camera_unit, mode, pitch_deg, distance, focus, position, cframe)
  return true
end

---@param view table
local function find_local_player_snake(view)
  local entity_id = view.local_entity_id
  if entity_id ~= nil then
    local snakes = view.snakes
    for i = 1, #snakes do
      local snake = snakes[i]
      if snake.entity_id == entity_id and snake.kind == Protocol.ENTITY_KINDS.PLAYER then
        return snake
      end
    end
  end
end

local function set_knob_offset(knob, size, dx, dy)
  if knob == nil or Vector2 == nil then
    return
  end
  local radius = size * 0.5
  local half = size * 0.18
  pcall(function()
    local offset_x = math.max(-radius + half, math.min(radius - half, dx))
    local offset_y = math.max(-radius + half, math.min(radius - half, dy))
    knob.Position = Vector2.New(radius + offset_x - half, radius + offset_y - half)
  end)
end

---@param session ClientBootstrapSession
local function clear_joystick_touch(session)
  if session.joystick_origin_x == nil then
    return
  end
  session.joystick_touch_id = nil
  session.joystick_origin_x = nil
  session.joystick_origin_y = nil
  set_knob_offset(session.joystick_knob, session.joystick_size, 0, 0)
  if session.input ~= nil then
    session.input:set_direction(0, 0)
  end
end

local function project_joystick(session, visible)
  if not visible then
    clear_joystick_touch(session)
  end
  local joystick = session.joystick
  local factory = session.joystick_factory
  if joystick == nil or factory == nil then
    return
  end
  if session.joystick_visible ~= visible then
    session.joystick_visible = visible
    write_ui_node_field(factory, joystick, "Visible", write_engine_field, visible)
    write_ui_node_field(factory, joystick, "TouchEnabled", write_engine_field, visible)
  end
end

local function write_panel_states(session, view)
  if session.color_panel ~= nil then
    session.color_panel:Update(view)
  end
  local waiting = view.local_player ~= nil and view.local_player.revive ~= nil
  if session.revive_panel ~= nil then
    waiting = session.revive_panel:Update(view).visible
  end
  local snake = find_local_player_snake(view)
  local in_arena = snake ~= nil
  session.in_arena:set(in_arena)
  session.revive_waiting:set(waiting)
  if in_arena then
    session.color_confirmed:set(true)
  end
  if waiting or not in_arena then
    session.panel_intent:set(nil)
  end
  if (waiting or not in_arena) and session.joystick_origin_x ~= nil then
    session.release_capture:set(true)
  end
  if session.hud_panel ~= nil then
    session.hud_panel:Update(view)
  end
  if session.gm_panel ~= nil then
    session.gm_panel:Update(view)
  end
  session.held_skill:set(snake and snake.held_skill)
end

local function cancel_joystick_hide(session)
  local factory, joystick = session.joystick_factory, session.joystick
  local pending = factory ~= nil and joystick ~= nil and factory._failed_writes[joystick]
  if pending and pending.Visible ~= nil and pending.Visible.first == false then
    pending.Visible = nil
  end
  if pending and pending.TouchEnabled ~= nil and pending.TouchEnabled.first == false then
    pending.TouchEnabled = nil
  end
end

local function project_panel_mode(session, mode, held_skill)
  if session.active_ui_mode ~= mode then
    session.active_ui_mode = nil
  end
  local hud = session.active_ui_mode == MODE_HUD
  local leaderboard = mode == MODE_LEADERBOARD
  if not leaderboard and session.leaderboard_panel ~= nil then
    session.leaderboard_panel:set_visible(false)
  end
  if mode ~= MODE_REVIVE_WAITING and session.revive_panel ~= nil then
    session.revive_panel:set_visible(false)
  end
  if mode ~= MODE_DEV_GM and session.gm_panel ~= nil then
    session.gm_panel:set_mode(hud, false)
  end
  if mode ~= MODE_SELECT_COLOR and session.color_panel ~= nil then
    session.color_panel:set_visible(false)
  end
  if mode ~= MODE_HUD and session.hud_panel ~= nil then
    session.hud_panel:set_visible(false)
  end
  if session.skill_button ~= nil then
    if mode ~= MODE_HUD or hud then
      session.skill_button:set_visible(hud)
    end
    session.skill_button:set_disabled(not hud or held_skill == nil)
    if held_skill ~= session.skill_button_skill then
      session.skill_button_skill = held_skill
      local skill_name = UiKit.skill_name(held_skill)
      session.skill_button:set_text(skill_name and ("释放\n" .. skill_name) or "无技能")
    end
  end
  if mode == MODE_HUD then
    cancel_joystick_hide(session)
  else
    project_joystick(session, false)
  end
end

local function enter_panel_mode(session, mode)
  if mode == MODE_HUD then
    if session.hud_panel ~= nil then
      session.hud_panel:set_visible(true)
    end
    if session.gm_panel ~= nil then
      session.gm_panel:set_mode(true, false)
    end
    if session.skill_button ~= nil then
      session.skill_button:set_visible(true)
      session.skill_button:set_disabled(session.held_skill:now() == nil)
    end
    project_joystick(session, true)
  elseif mode == MODE_SELECT_COLOR and session.color_panel ~= nil then
    session.color_panel:set_visible(true)
  elseif mode == MODE_REVIVE_WAITING and session.revive_panel ~= nil then
    session.revive_panel:set_visible(true)
  elseif mode == MODE_LEADERBOARD and session.leaderboard_panel ~= nil then
    session.leaderboard_panel:set_visible(true)
  elseif mode == MODE_DEV_GM and session.gm_panel ~= nil then
    session.gm_panel:set_mode(false, true)
  end
  if session.leaderboard_toggle ~= nil then
    local leaderboard = mode == MODE_LEADERBOARD
    local show_toggle = mode == MODE_HUD or leaderboard or mode == MODE_DEV_GM
    session.leaderboard_toggle:set_visible(show_toggle)
    session.leaderboard_toggle:set_disabled(not show_toggle)
    session.leaderboard_toggle:set_text(leaderboard and "关闭榜单" or "榜单")
  end
  session.active_ui_mode = mode
end

local function set_screen_resolution(session, width, height)
  session.screen_width:set(width)
  session.screen_height:set(height)
end

---@param session ClientBootstrapSession
local function refresh_resolution(session)
  local width, height = read_device_resolution()
  if width ~= nil and height ~= nil then
    Spoke.batch(set_screen_resolution, session, width, height)
  end
end

local function read_touch_field(value, key)
  return value[key]
end

local function read_position_xy(position)
  return position.x, position.y
end

local function touch_xy(touch, key)
  if touch == nil then
    return nil
  end
  local pos_ok, position = pcall(read_touch_field, touch, key)
  if not pos_ok or position == nil then
    return nil
  end
  local xy_ok, x, y = pcall(read_position_xy, position)
  if not xy_ok or type(x) ~= "number" or type(y) ~= "number" then
    return nil
  end
  return x, y
end

---@return number?, number?, number?, number?
local function read_camera_ground_basis(camera)
  if camera == nil then
    return nil
  end
  local cframe = camera.CFrame
  local right = cframe ~= nil and cframe.RightVector or nil
  local look = cframe ~= nil and cframe.LookVector or nil
  local rx = right ~= nil and right.x or nil
  local rz = right ~= nil and right.z or nil
  local lx = look ~= nil and look.x or nil
  local lz = look ~= nil and look.z or nil
  if type(rx) ~= "number" or type(rz) ~= "number"
    or type(lx) ~= "number" or type(lz) ~= "number"
    or rx ~= rx or rz ~= rz or lx ~= lx or lz ~= lz
    or rx == math.huge or rx == -math.huge
    or rz == math.huge or rz == -math.huge
    or lx == math.huge or lx == -math.huge
    or lz == math.huge or lz == -math.huge
  then
    return nil
  end
  local r_len = math.sqrt(rx * rx + rz * rz)
  local l_len = math.sqrt(lx * lx + lz * lz)
  if r_len < 1e-6 or l_len < 1e-6 then
    return nil
  end
  return rx / r_len, rz / r_len, lx / l_len, lz / l_len
end

---@return number?, number?, number?, number?
local function read_camera_ground_basis_safe(camera)
  local ok, rx, rz, lx, lz = pcall(read_camera_ground_basis, camera)
  if not ok
    or type(rx) ~= "number" or type(rz) ~= "number"
    or type(lx) ~= "number" or type(lz) ~= "number"
  then
    return nil
  end
  return rx, rz, lx, lz
end

-- ADR-0004：默认相机位于蛇头 +Z 上方看向 -Z，RightVector 指向世界 -X；触摸 EUI 的 +y 为物理向上。
local function screen_drag_to_world_direction(dx, dy)
  local rx, rz, lx, lz = read_camera_ground_basis_safe(resolve_current_camera())
  if rx == nil or rz == nil or lx == nil or lz == nil then
    return -dx, -dy
  end
  return rx * dx + lx * dy, rz * dx + lz * dy
end

---@param session ClientBootstrapSession
---@return any joystick, any knob
local function create_joystick(session, factory)
  -- SE 当前 EUIJoystick 不显示也不接收触摸，触摸盘改用可绘制、可命中的 EUIImage。
  local size = UiKit.Layout.JOYSTICK_MIN_SIZE
  local joystick = factory:_create_unit("EUIImage", {
    Parent = factory._parent,
    Name = "joystick_move",
    Image = "official://image/11018",
    Color = to_engine_color({ 70, 130, 180, 255 }),
    Opacity = 0.45,
    Visible = false,
    TouchEnabled = false,
    SwallowTouchEnabled = true,
    LocalZOrder = UiKit.Tokens.Z.PANEL_BG,
  })
  assert(joystick, "joystick_unavailable")
  local knob = factory:_create_unit("EUIImage", {
    Parent = joystick,
    Name = "joystick_move_knob",
    Image = "official://image/11018",
    Color = to_engine_color({ 255, 220, 100, 255 }),
    Opacity = 0.95,
    Visible = true,
    TouchEnabled = false,
    SwallowTouchEnabled = false,
  })
  assert(knob, "joystick_knob_unavailable")
  local props_ok = pcall(function()
    joystick.Anchor = Vector2.New(0, 0)
    joystick.Position = Vector2.New(0, 0)
    joystick.Size = Vector2.New(size, size)
    joystick.Opacity = 0.45
    knob.Anchor = Vector2.New(0, 0)
    knob.Position = Vector2.New(size * 0.5 - size * 0.18, size * 0.5 - size * 0.18)
    knob.Size = Vector2.New(size * 0.36, size * 0.36)
    knob.Opacity = 0.95
  end)
  if not props_ok then
    return nil
  end

  local began_connection = factory:connect(joystick.OnTouchBegan, function(touch)
    if active_session ~= session or session.input == nil then
      return
    end
    if session.active_ui_mode ~= MODE_HUD or not joystick.Visible or not joystick.TouchEnabled
      or session.joystick_origin_x ~= nil or session.release_capture:now() then
      return
    end
    local bx, by = touch_xy(touch, "BeganPosition")
    if bx == nil or by == nil then
      return
    end
    session.joystick_touch_id = touch ~= nil and touch.TouchID or nil
    session.joystick_origin_x = bx
    session.joystick_origin_y = by
    set_knob_offset(knob, session.joystick_size or size, 0, 0)
  end)
  local moved_connection = began_connection ~= nil and factory:connect(joystick.OnTouchMoved, function(touch)
    local origin_x = session.joystick_origin_x
    local origin_y = session.joystick_origin_y
    if active_session ~= session or session.input == nil or session.active_ui_mode ~= MODE_HUD or session.release_capture:now()
      or origin_x == nil or origin_y == nil then
      return
    end
    if session.joystick_touch_id ~= nil and touch ~= nil and touch.TouchID ~= session.joystick_touch_id then
      return
    end
    local mx, my = touch_xy(touch, "MovedPosition")
    if mx == nil or my == nil then
      return
    end
    local current_size = session.joystick_size or size
    local radius = math.max(1, current_size * 0.5)
    local dx = (mx - origin_x) / radius
    local dy = (my - origin_y) / radius
    local distance = math.sqrt(dx * dx + dy * dy)
    if distance > 1 then
      dx = dx / distance
      dy = dy / distance
    end
    local world_dx, world_dz = screen_drag_to_world_direction(dx, dy)
    session.input:set_direction(world_dx, world_dz)
    set_knob_offset(knob, current_size, dx * radius, dy * radius)
  end) or nil
  local ended_connection = moved_connection ~= nil and factory:connect(joystick.OnTouchEnded, function(touch)
    if active_session ~= session or session.input == nil then
      return
    end
    if session.joystick_touch_id ~= nil and touch ~= nil and touch.TouchID ~= session.joystick_touch_id then
      return
    end
    clear_joystick_touch(session)
  end) or nil
  assert(ended_connection, "joystick_touch_unavailable")
  return joystick, knob
end

local function disable_unused_core_gui()
  local starter_gui = get_game_service("StarterGui")
  if starter_gui == nil or type(starter_gui.SetCoreGuiEnabled) ~= "function" then
    return
  end
  if Enums == nil or Enums.CoreGuiType == nil then
    return
  end
  local core_types = Enums.CoreGuiType
  for i = 1, #DISABLED_CORE_GUI_TYPES do
    local key = DISABLED_CORE_GUI_TYPES[i]
    local enum_value = core_types[key]
    if enum_value ~= nil then
      pcall(starter_gui.SetCoreGuiEnabled, starter_gui, enum_value, false)
    end
  end
end

---@param session ClientBootstrapSession
---@return table?
local function create_skill_button(session, factory)
  local tokens = UiKit.Tokens
  local button = factory:create_button("btn_cast_skill", {
    image = tokens.ASSET.SKILL_BTN,
    press_image = tokens.ASSET.SKILL_BTN_PRESS,
    disable_image = tokens.ASSET.SKILL_BTN,
    color = tokens.COLOR.TINT_WHITE,
    press_color = tokens.COLOR.SKILL_BTN_PRESS,
    disable_color = tokens.COLOR.SKILL_BTN_DISABLED,
    text = "无技能",
    text_color = tokens.COLOR.BTN_GOLD_TEXT,
    bold = true,
    font_size = tokens.FONT_SIZE.CAPTION,
    z_order = tokens.Z.HUD_ACCENT,
    disabled = true,
  })
  if button == nil then
    return nil
  end
  button:set_text("无技能")
  button:set_disabled(true)
  button:set_visible(false)
  local click_conn = button:on_click(function()
    local held_skill = session.held_skill:now()
    if active_session ~= session or session.input == nil or session.active_ui_mode ~= MODE_HUD
      or held_skill == nil then
      return
    end
    session.input:cast_skill(held_skill)
  end)
  if click_conn == nil then
    return nil
  end
  return button
end

---@param session ClientBootstrapSession
---@return table?
local function create_leaderboard_toggle(session, factory)
  local tokens = UiKit.Tokens
  local button = factory:create_button("btn_toggle_leaderboard", {
    image = tokens.ASSET.ROUND_RECT,
    color = tokens.COLOR.BTN_BLUE,
    press_color = tokens.COLOR.BTN_BLUE_PRESS,
    disable_color = tokens.COLOR.BTN_DISABLED,
    text = "榜单",
    text_color = tokens.COLOR.BTN_BLUE_TEXT,
    bold = true,
    font_size = tokens.FONT_SIZE.BUTTON,
    stretch = tokens.STRETCH.BUTTON,
    z_order = tokens.Z.MODAL_LABEL,
  })
  if button == nil then
    return nil
  end
  button:set_text("榜单")
  button:set_font_size(tokens.FONT_SIZE.BUTTON)
  button:set_disabled(false)
  button:set_visible(false)
  local click_conn = button:on_click(function()
    local mode = session.active_ui_mode
    if active_session ~= session or session.leaderboard_panel == nil
      or (mode ~= MODE_HUD and mode ~= MODE_LEADERBOARD and mode ~= MODE_DEV_GM) then
      return
    end
    session.panel_intent:set(mode ~= MODE_LEADERBOARD and MODE_LEADERBOARD or nil)
    flush_control(session)
  end)
  if click_conn == nil then
    return nil
  end
  return button
end

---@param session ClientBootstrapSession
---@return table?, string?
local function create_gm_panel(session, factory)
  ---@type ClientGmPanel?
  local panel
  local created = UiKit.GmPanel.new(factory, {
    on_open = function(open)
      local mode = session.active_ui_mode
      if active_session == session and (mode == MODE_HUD or mode == MODE_DEV_GM) then
        session.panel_intent:set(open and MODE_DEV_GM or nil)
        flush_control(session)
      end
    end,
    on_command = function(fields)
      if active_session ~= session or panel == nil or session.active_ui_mode ~= MODE_DEV_GM then
        return
      end
      local current_panel = panel
      local ok = Bootstrap.send_gm(fields)
      if ok then
        current_panel:set_status("已发送：" .. tostring(fields.action))
      else
        current_panel:set_status("指令发送失败")
      end
      flush_control(session)
    end,
  })
  panel = created
  created:Init()
  local listener = session.channel:on_message(function(message)
    if active_session ~= session or panel == nil then
      return
    end
    local current_panel = panel
    local events = message.events
    if type(events) ~= "table" then
      return
    end
    for i = 1, #events do
      local event = events[i]
      if event ~= nil and event.event_type == Protocol.EVENT_TYPES.GM_INJECT then
        local text = event.text
        if type(text) == "string" and #text > 0 then
          current_panel:set_status(text)
        end
      end
    end
  end, Protocol.CHANNELS.EVENT)
  retain(factory._cleanups, dispose_listener, listener)
  return created
end


---@class ClientBootstrapConnection
---@field Disconnect fun(self: ClientBootstrapConnection)

---@class ClientBootstrapSignal
---@field Connect fun(self: ClientBootstrapSignal, callback: fun(payload: any)): ClientBootstrapConnection

---@class ClientBootstrapRemoteEvent
---@field OnClientEvent ClientBootstrapSignal
---@field FireServer fun(self: ClientBootstrapRemoteEvent, payload: string)

---@class ClientBootstrapSession
---@field command_remote ClientBootstrapRemoteEvent?
---@field tree SpokeTreeInstance?
---@field channel ClientMessageChannel
---@field cleanups ClientCleanup[]
---@field in_frame boolean?
---@field flushing boolean?
---@field revive_sending boolean?
---@field control_error string?
---@field init_error string?
---@field arena_view ClientArenaView?
---@field input ClientInput?
---@field visual_attached boolean
---@field local_account_id string?
---@field screen_width SpokeState
---@field screen_height SpokeState
---@field waiting_for_room? SpokeState
---@field poll_mount (fun(delta_seconds: number))?
---@field retry_enter (fun(delta_seconds: number))?
---@field hud_panel table?
---@field color_panel table?
---@field revive_panel table?
---@field leaderboard_panel table?
---@field gm_panel table?
---@field gm_remote any?
---@field gm_seq integer
---@field joystick any?
---@field joystick_factory ClientEuiUiFactory?
---@field joystick_knob any?
---@field joystick_size number?
---@field joystick_touch_id any?
---@field joystick_origin_x number?
---@field joystick_origin_y number?
---@field skill_button table?
---@field skill_button_skill string?
---@field leaderboard_toggle table?
---@field held_skill SpokeState
---@field in_arena SpokeState
---@field color_confirmed SpokeState
---@field revive_waiting SpokeState
---@field panel_intent SpokeState
---@field slots_revision SpokeState
---@field modal_revision SpokeState
---@field consume (fun(message: table))?
---@field project_modal boolean?
---@field active_ui_mode string?
---@field joystick_visible boolean?
---@field release_capture SpokeState
---@field joystick_retry_revision SpokeState
---@field ui_retries table<ClientEuiUiFactory, boolean>
---@field frame_counter integer
---@field camera_vectors table?

---@type string[]
local SERVER_TO_CLIENT_CHANNELS = {}
for _, channel_name in pairs(Protocol.CHANNELS) do
  if channel_name ~= Protocol.CHANNELS.COMMAND then
    SERVER_TO_CLIENT_CHANNELS[#SERVER_TO_CLIENT_CHANNELS + 1] = channel_name
  end
end
table.sort(SERVER_TO_CLIENT_CHANNELS)

local channel = Channel.new()
---@type ClientArenaView?
local pending_render_dispose = nil

---@param arena_view ClientArenaView
local function dispose_arena_view(arena_view)
  local ok, disposed, err = pcall(arena_view.dispose, arena_view)
  if ok and disposed then
    pending_render_dispose = nil
    return true
  end
  pending_render_dispose = arena_view
  return false, err or "render_dispose_failed"
end

---@param session ClientBootstrapSession
local function finish_enter_room(session)
  local arena_view = session.arena_view
  if session.waiting_for_room ~= nil and arena_view ~= nil and arena_view:view().local_player ~= nil then
    session.waiting_for_room:set(false)
  end
end

---@type fun(builder: ClientPanelScope, session: ClientBootstrapSession)
local install_auto_mount

local UI_SLOT_MODE = {
  hud_panel = MODE_HUD,
  joystick = MODE_HUD,
  skill_button = MODE_HUD,
  color_panel = MODE_SELECT_COLOR,
  revive_panel = MODE_REVIVE_WAITING,
  leaderboard_panel = MODE_LEADERBOARD,
  gm_panel = MODE_DEV_GM,
}

local function modal_hide_pending(session, mode)
  local hud, color, revive = session.hud_panel, session.color_panel, session.revive_panel
  local leaderboard, gm = session.leaderboard_panel, session.gm_panel
  if (mode ~= MODE_HUD and hud ~= nil and not hud:_projection_hidden())
    or (mode ~= MODE_SELECT_COLOR and color ~= nil and not color:_projection_hidden())
    or (mode ~= MODE_REVIVE_WAITING and revive ~= nil and not revive:_projection_hidden())
    or (mode ~= MODE_LEADERBOARD and leaderboard ~= nil and not leaderboard:_projection_hidden())
    or (mode ~= MODE_DEV_GM and not (mode == MODE_HUD and session.active_ui_mode == MODE_HUD)
      and gm ~= nil and not gm:_projection_hidden()) then
    return true
  end
  for factory in pairs(session.ui_retries) do
    if factory._slot_key ~= nil and UI_SLOT_MODE[factory._slot_key] ~= mode then
      for _, pending in pairs(factory._failed_writes) do
        if pending.Visible ~= nil and pending.Visible.first == false then
          return true
        end
      end
    end
  end
  return false
end

local function flush_ui(session)
  local tree = session.tree
  if tree ~= nil and tree:has_pending() then
    tree:flush()
  end
end

local function derive_panel_mode(waiting, confirmed, in_arena, intent)
  if waiting then
    return MODE_REVIVE_WAITING
  elseif not confirmed then
    return MODE_SELECT_COLOR
  elseif in_arena then
    return intent or MODE_HUD
  end
end

local function finish_panel_mode(session, mode)
  if active_session == session and session.project_modal and not modal_hide_pending(session, mode) then
    session.project_modal = false
    enter_panel_mode(session, mode)
  end
end

local function reconcile_panel_mode(session, mode, skill, release_capture, retry_joystick)
  if active_session ~= session then
    return
  end
  if release_capture then
    clear_joystick_touch(session)
    session.release_capture:set(false)
    if active_session ~= session then return end
  end
  local factory = session.joystick_factory
  if retry_joystick and factory ~= nil and session.joystick_visible == (mode == MODE_HUD) then
    retry_factory_fields(factory)
    if next(factory._failed_writes) == nil then
      session.ui_retries[factory] = nil
    end
  end
  session.project_modal = true
  project_panel_mode(session, mode, skill)
  finish_panel_mode(session, mode)
end

local function drive_control(session)
  local recheck_modal = session.project_modal and next(session.ui_retries) ~= nil
  retry_ui_fields(session)
  if active_session == session then
    session.channel:drain(assert(session.consume))
    local factory = session.joystick_factory
    if factory ~= nil and session.ui_retries[factory] and next(factory._failed_writes) ~= nil then
      session.joystick_retry_revision:set(session.joystick_retry_revision:now() + 1)
    end
    if session.hud_panel ~= nil then session.hud_panel:_request_projection_retry() end
    if session.color_panel ~= nil then session.color_panel:_request_projection_retry() end
    if session.revive_panel ~= nil then session.revive_panel:_request_projection_retry() end
    if session.leaderboard_panel ~= nil then session.leaderboard_panel:_request_projection_retry() end
    if session.gm_panel ~= nil then session.gm_panel:_request_projection_retry() end
    if recheck_modal then session.modal_revision:set(session.modal_revision:now() + 1) end
  end
  flush_ui(session)
end

---@param session ClientBootstrapSession
flush_control = function(session)
  local tree = session.tree
  if tree == nil or session.in_frame or session.flushing or session.revive_sending then
    return
  end
  local previous = session.flushing
  session.flushing = true
  local ok, err = pcall(drive_control, session)
  session.flushing = previous
  if not ok or tree.fault ~= nil then
    session.control_error = tostring(tree.fault or err)
  end
end

---@param session ClientBootstrapSession
local function advance(session, delta_seconds)
  local valid_delta = is_finite_number(delta_seconds)
  if session.local_account_id == nil then
    local resolved_account_id = resolve_local_account_id()
    if resolved_account_id ~= nil then
      session.local_account_id = resolved_account_id
      if session.arena_view ~= nil then
        session.arena_view:set_local_account_id(resolved_account_id)
        finish_enter_room(session)
        Spoke.batch(write_panel_states, session, session.arena_view:view())
      end
    end
  end
  local startup_delta = valid_delta and math.max(0, delta_seconds) or 0
  if session.poll_mount ~= nil then
    session.poll_mount(startup_delta)
  end
  if valid_delta and session.arena_view ~= nil then
    session.arena_view:advance(delta_seconds)
  end
  if valid_delta and session.input ~= nil then
    session.input:advance(delta_seconds)
  end
  if session.retry_enter ~= nil then
    session.retry_enter(startup_delta)
  end
  pcall(sync_camera, session)
  session.frame_counter = session.frame_counter + 1
  if session.frame_counter >= RESOLUTION_POLL_INTERVAL_FRAMES then
    session.frame_counter = 0
    pcall(refresh_resolution, session)
  end
end

local ClientSessionRoot = Spoke.Epoch.extend("ClientSessionRoot", {
  auto_arm_tick_after_init = false,
  init = function(root, builder)
    local session = root.session
    local function require_mount(resource, code)
      if resource == nil then
        session.init_error = code
        error(code, 0)
      end
      return resource
    end
    local function mount_remote(channel_name)
      local remote = require_mount(new_client_remote(channel_name), "remote_event_unavailable")
      builder:on_cleanup(function()
        pcall(destroy_remote, remote)
      end)
      return remote
    end
    local function mount_connection(signal, callback, code)
      local connection = require_mount(safe_connect_client(signal, callback), code)
      builder:on_cleanup(function()
        pcall(disconnect_local, connection)
      end)
    end
    builder:use(session.channel)
    local command_remote = mount_remote(Protocol.CHANNELS.COMMAND)
    require_mount(type(command_remote.FireServer) == "function" and command_remote or nil, "remote_event_unavailable")
    session.command_remote = command_remote
    if dev_gm_enabled() then
      session.gm_remote = mount_remote(DEV_GM_CHANNEL)
    end

    local account_id = root.options.local_account_id
    if account_id == nil then
      account_id = resolve_local_account_id()
    else
      account_id = Kernel.AccountToken.encode(account_id)
    end
    session.local_account_id = account_id
    local arena_view = assert(ArenaViewApi.ArenaView.new({
      local_account_id = account_id,
      config = root.options.visual_config,
    }))
    session.arena_view = arena_view
    local input = Input.new({
      send = function(message)
        if active_session ~= session then
          return false, "not_initialized"
        end
        return Bootstrap.send(message)
      end,
    })
    session.input = input

    local panel_mode = builder:call(Spoke.Memo.new("client_panel_mode", function(memo)
      return derive_panel_mode(memo:d(session.revive_waiting), memo:d(session.color_confirmed),
        memo:d(session.in_arena), memo:d(session.panel_intent))
    end))
    local joystick_retry_revision = session.joystick_retry_revision:now()
    builder:call(Spoke.Effect.new("client_panel_projection", function(effect)
      effect:d(session.slots_revision)
      local revision = effect:d(session.joystick_retry_revision)
      local retry = revision ~= joystick_retry_revision
      joystick_retry_revision = revision
      reconcile_panel_mode(session, effect:d(panel_mode), effect:d(session.held_skill),
        effect:d(session.release_capture), retry)
    end))
    builder:call(Spoke.Effect.new("client_modal_visibility", function(effect)
      effect:d(session.modal_revision)
      finish_panel_mode(session, panel_mode:now())
    end))
    local function dispatch(message)
      session.channel:dispatch(message)
    end
    for _, pulse in ipairs(session.channel.triggers) do
      builder:use(pulse:subscribe(dispatch))
    end
    for _, channel_name in ipairs(SERVER_TO_CLIENT_CHANNELS) do
      local remote = mount_remote(channel_name)
      mount_connection(remote.OnClientEvent, function(payload)
        if active_session ~= session then
          return
        end
        local message = session.channel:receive_wire(payload, channel_name)
        if message ~= nil then
          session.channel:enqueue(message)
          flush_control(session)
        end
      end, "remote_event_unavailable")
    end
    mount_connection(root.frame_signal, function(delta_seconds)
      if active_session ~= session or session.tree == nil or session.in_frame then
        return
      end
      local previous = session.in_frame
      session.in_frame = true
      pcall(advance, session, delta_seconds)
      session.in_frame = previous
      flush_control(session)
    end, "frame_update_unavailable")

    builder:on_cleanup(function()
      if active_session == session then
        pcall(clear_joystick_touch, session)
        active_session = nil
      end
      release_all(session.cleanups)
      session.tree = nil
      session.arena_view = nil
      session.input = nil
      session.command_remote = nil
      session.gm_remote = nil
      session.hud_panel = nil
      session.color_panel = nil
      session.revive_panel = nil
      session.leaderboard_panel = nil
      session.gm_panel = nil
      session.joystick = nil
      session.joystick_factory = nil
      session.joystick_knob = nil
      session.skill_button = nil
      session.leaderboard_toggle = nil
      session.camera_vectors = nil
      session.consume = nil
    end)
    active_session = session
    pcall(refresh_resolution, session)
    if root.options.auto_mount == true then
      install_auto_mount(builder, session)
      local waiting = Spoke.State.new(true)
      session.waiting_for_room = waiting
      builder:call(Spoke.Phase.new("enter_room", waiting, function(phase)
        local elapsed = 0
        session.retry_enter = function(delta_seconds)
          elapsed = elapsed + delta_seconds
          if elapsed >= ENTER_ROOM_RETRY_INTERVAL_S and waiting:now() then
            elapsed = 0
            input:enter_room()
          end
        end
        phase:on_cleanup(function()
          session.retry_enter = nil
        end)
      end))
    end

    session.consume = function(message)
      local channel_name = message.channel
      if channel_name == Protocol.CHANNELS.SNAPSHOT or channel_name == Protocol.CHANNELS.EVENT then
        local ok, accepted = pcall(arena_view.receive_channel_message, arena_view, message)
        if channel_name == Protocol.CHANNELS.SNAPSHOT and (not ok or not accepted) then
          return
        end
      end
      if channel_name == Protocol.CHANNELS.SNAPSHOT then
        finish_enter_room(session)
        Spoke.batch(write_panel_states, session, arena_view:view())
      elseif (channel_name == Protocol.CHANNELS.REVIVE or channel_name == Protocol.CHANNELS.SHOP)
        and session.revive_panel ~= nil then
        local panel = session.revive_panel
        Spoke.batch(function()
          if panel:apply_receipt(message) then
            session.revive_waiting:set(panel:view().visible)
          end
        end)
      end
      session.channel:publish(message)
    end
  end,
})

---@param options table?
---@return boolean, string?
function Bootstrap.init(options)
  if active_session ~= nil then
    local err = active_session.control_error
    return err == nil, err
  end
  if pending_render_dispose ~= nil then
    local cleaned, cleanup_error = dispose_arena_view(pending_render_dispose)
    if not cleaned then
      return false, cleanup_error
    end
  end
  if game == nil or type(game.GetService) ~= "function" or RemoteEvent == nil or type(RemoteEvent.New) ~= "function" then
    return false, "host_unavailable"
  end
  local run_service = get_game_service("RunService")
  if run_service == nil or run_service.FrameUpdate == nil or run_service.FrameUpdate.Connect == nil then
    return false, "run_service_unavailable"
  end
  options = type(options) == "table" and options or {}
  ---@type ClientBootstrapSession
  local session = {
    channel = channel,
    cleanups = {},
    visual_attached = false,
    screen_width = Spoke.State.new(0),
    screen_height = Spoke.State.new(0),
    gm_seq = 0,
    in_arena = Spoke.State.new(false),
    color_confirmed = Spoke.State.new(false),
    revive_waiting = Spoke.State.new(false),
    panel_intent = Spoke.State.new(),
    held_skill = Spoke.State.new(),
    slots_revision = Spoke.State.new(0),
    modal_revision = Spoke.State.new(0),
    release_capture = Spoke.State.new(false),
    joystick_retry_revision = Spoke.State.new(0),
    ui_retries = {},
    frame_counter = 0,
  }
  local root = ClientSessionRoot.new()
  root.session = session
  root.options = options
  root.frame_signal = run_service.FrameUpdate
  local tree, fault = Spoke.SpokeTree.spawn_manual(root, nil, { rollback_on_error = true })
  if fault ~= nil or active_session ~= session then
    if fault == nil then
      tree:dispose()
    end
    if channel == session.channel then
      channel = Channel.new()
    end
    return false, session.init_error or (fault and tostring(fault)) or "disposed"
  end
  session.tree = tree
  flush_control(session)
  if session.control_error ~= nil then
    Bootstrap.dispose()
    return false, session.control_error
  end
  if options.auto_mount == true then
    local enter_ok, err = assert(session.input):enter_room()
    if not enter_ok then
      Bootstrap.dispose()
      return false, err or "enter_room_failed"
    end
  end
  return true
end

---@return boolean, string?
function Bootstrap.dispose()
  local session = active_session
  if session ~= nil then
    pcall(clear_joystick_touch, session)
  end
  active_session = nil
  local cleaned, err = true, nil
  if pending_render_dispose ~= nil then
    cleaned, err = dispose_arena_view(pending_render_dispose)
  end
  if session ~= nil and session.tree ~= nil then
    session.tree:dispose()
  else
    channel:dispose()
  end
  channel = Channel.new()
  if pending_render_dispose ~= nil then
    return false, err or "render_dispose_failed"
  end
  return cleaned, err
end

---@return table?
function Bootstrap.view()
  local session = active_session
  if session == nil or session.arena_view == nil then
    return nil
  end
  return session.arena_view:view()
end

---@return ClientInput?
function Bootstrap.input()
  local session = active_session
  if session == nil then
    return nil
  end
  return session.input
end

---@param listener fun(message: table)
---@return ClientMessageListener?, string?
function Bootstrap.on_message(listener)
  return channel:on_message(listener)
end

---@param message table
---@return boolean, string?
function Bootstrap.send(message)
  local session = active_session
  if session == nil then
    return false, "not_initialized"
  end
  return session.channel:send(session.command_remote, message)
end

-- 开发期 GM 指令下发：走独立的开发通道，生产构建直接拒绝。
---@param fields table?
---@return boolean, string?
function Bootstrap.send_gm(fields)
  local session = active_session
  if session == nil then
    return false, "not_initialized"
  end
  if not dev_gm_enabled() then
    return false, "gm_disabled"
  end
  local remote = session.gm_remote
  if remote == nil then
    return false, "gm_unavailable"
  end
  session.gm_seq = session.gm_seq + 1
  local payload = {}
  if type(fields) == "table" then
    for key, value in pairs(fields) do
      payload[key] = value
    end
  end
  payload.request_id = "gmc-" .. tostring(session.gm_seq)
  ---@type any
  local protocol_api = Protocol
  local message, message_err = protocol_api.new_message(
    protocol_api.MESSAGE_TYPES.GM_COMMAND,
    session.gm_seq,
    payload
  )
  if message == nil then
    return false, message_err
  end
  local envelope, encode_err = protocol_api.encode_envelope(message)
  if envelope == nil then
    return false, encode_err
  end
  remote:FireServer(envelope)
  return true
end

-- 生产 EggyUI 普通控件创建入口只留在宿主适配层；面板只接收节点适配器。
local function resolve_ui_world()
  local world = resolve_world_for_create()
  if game == nil or world == nil or type(world.CreateUnit) ~= "function" or Vector2 == nil then
    return nil
  end
  return world
end

---@return ClientEuiUiFactory
local function new_ui_factory(world, parent, width, height, auto_session)
  return setmetatable({
    _parent = parent,
    _world = world,
    _layout = { width = width, height = height },
    _cleanups = {},
    _session = auto_session,
    _failed_writes = {},
    _write_slots = {},
  }, EuiUiFactory)
end

local function resolve_ui_factory(parent, session)
  local world = resolve_ui_world()
  if world == nil then
    return nil, "ui_unavailable"
  end
  if parent == nil then
    local err
    parent, err = resolve_ui_root()
    if parent == nil then
      return nil, err
    end
  end
  local width, height = read_device_resolution()
  return new_ui_factory(world, parent,
    width or (session and session.screen_width:now()) or 0,
    height or (session and session.screen_height:now()) or 0)
end

---@param parent any?
---@return ClientEuiUiFactory?, string?
function Bootstrap.create_ui_factory(parent)
  local session = active_session
  local factory, err = resolve_ui_factory(parent, session)
  if factory ~= nil and session ~= nil then
    retain(session.cleanups, EuiUiFactory.dispose, factory)
  end
  return factory, err
end

local function layout_and_sync_panel(panel, session, width, height)
  if valid_resolution(width) and valid_resolution(height) then
    if not panel:Relayout(width, height) then
      error("panel_layout_failed", 0)
    end
  end
  if session ~= nil and session.arena_view ~= nil then
    panel:Update(session.arena_view:view())
  end
end

local function create_hud(_, factory)
  local panel = UiKit.HudPanel.new(factory)
  panel:Init()
  return panel
end

local function create_color_panel(session, factory)
  ---@type ClientColorPanel?
  local panel
  local created = UiKit.ColorPanel.new(factory, {
    on_select = function(color_index)
      if session == nil or active_session ~= session or session.input == nil then
        return
      end
      local ok, _, message = session.input:select_color(color_index)
      if ok and panel ~= nil and message ~= nil and message.request_id ~= nil then
        panel:begin_select(color_index, message.request_id)
        flush_control(session)
      end
    end,
  })
  panel = created
  created:Init()
  return created
end

local function create_leaderboard_panel(session, factory, scope)
  local panel = UiKit.LeaderboardPanel.new(factory)
  panel:Init()
  -- 手动实例保留榜单订阅，显隐由调用方控制。自动挂载时初始隐藏，避免双遮罩。
  if scope == nil and session ~= nil and session.leaderboard_panel ~= nil then
    panel:set_visible(false)
  end
  if session ~= nil then
    local listener = session.channel:on_message(function(message)
      if active_session ~= session then
        return
      end
      panel:apply_message(message)
    end, Protocol.CHANNELS.LEADERBOARD)
    retain(factory._cleanups, dispose_listener, listener)
  end
  return panel
end

---@param session ClientBootstrapSession?
---@param panel ClientRevivePanel
---@param send fun(input: ClientInput, key: string): boolean, string?, table?
---@param begin fun(panel: ClientRevivePanel, key: string, request_id: string): boolean
---@param key string
local function submit_revive(session, panel, send, begin, key)
  if session == nil or active_session ~= session or session.input == nil or session.revive_sending then
    return
  end
  session.revive_sending = true
  local called, sent, _, message = pcall(send, session.input, key)
  session.revive_sending = false
  if called and sent and active_session == session and message ~= nil and message.request_id ~= nil then
    begin(panel, key, message.request_id)
  end
  flush_control(session)
  if not called then error(sent, 0) end
end

local function create_revive_panel(session, factory, scope)
  ---@type ClientRevivePanel?
  local panel
  local created = UiKit.RevivePanel.new(factory, {
    on_revive = function(mode)
      if panel ~= nil then
        submit_revive(session, panel, Input.choose_revive, panel.begin_revive, mode)
      end
    end,
    on_purchase = function(product)
      if panel ~= nil then
        submit_revive(session, panel, Input.purchase_request, panel.begin_purchase, product)
      end
    end,
  })
  panel = created
  created:Init()
  if scope == nil and session ~= nil then
    local listener = session.channel:on_message(function(message)
      if active_session ~= session then
        return
      end
      created:apply_receipt(message)
    end, Protocol.CHANNELS.REVIVE)
    retain(factory._cleanups, dispose_listener, listener)
  end
  return created
end

local function create_panel(parent, create)
  local session = active_session
  local factory, err = resolve_ui_factory(parent, session)
  if factory == nil then
    return nil, err
  end
  factory._dedicated_panel = true
  local ok, result = pcall(function()
    local panel = create(session, factory)
    if panel.dispose ~= nil then
      retain(factory._cleanups, panel.dispose, panel)
    end
    if session ~= nil and active_session == session then
      retain(session.cleanups, EuiUiFactory.dispose, factory)
    end
    if session == nil or active_session == session then
      layout_and_sync_panel(panel, session, factory._layout.width, factory._layout.height)
      if next(factory._failed_writes) ~= nil or (panel._projection_clean ~= nil and not panel:_projection_clean()) then
        error("panel_sync_failed", 0)
      end
    end
    return panel
  end)
  if not ok then
    factory:dispose()
    if session ~= nil and active_session ~= session then
      return nil, "panel_disposed"
    end
    return nil, tostring(result)
  end
  if session ~= nil and active_session == session and not factory._disposed then
    flush_control(session)
  end
  if factory._disposed or (session ~= nil and active_session ~= session) then
    factory:dispose()
    return nil, "panel_disposed"
  end
  return result
end

function Bootstrap.create_hud(parent)
  return create_panel(parent, create_hud)
end

function Bootstrap.create_color_panel(parent)
  return create_panel(parent, create_color_panel)
end

function Bootstrap.create_leaderboard_panel(parent)
  return create_panel(parent, create_leaderboard_panel)
end

function Bootstrap.create_revive_panel(parent)
  return create_panel(parent, create_revive_panel)
end

-- 世界占位渲染工厂入口：只有本宿主适配层可以接触 World/Vector3/Color3 等引擎全局。
---@param options { parent: any?, meters_to_units: number? }?
---@return table?, string?
function Bootstrap.create_visual_factory(options)
  return WorldRenderFactory.new(options)
end

-- 挂接战场视图渲染工厂：可注入离线假工厂，缺省由宿主适配工厂创建 RenderUnit。
---@param options table?
---@return boolean?, string?
local function attach_visual_factory(session, options)
  if session == nil or session.arena_view == nil then
    return nil, "not_initialized"
  end
  if session.visual_attached and options == nil then
    return true
  end
  local factory, err
  if type(options) == "table" and type(options.create) == "function" then
    factory = options
  elseif type(options) == "table" and options.factory ~= nil then
    factory = options.factory
  else
    factory, err = Bootstrap.create_visual_factory(options)
  end
  if factory == nil then
    return nil, err or "visual_unavailable"
  end
  if type(factory) ~= "table" or type(factory.create) ~= "function" then
    return nil, "invalid_visual_factory"
  end
  local attached, attach_error = session.arena_view:attach_factory(factory)
  if not attached then
    return nil, attach_error
  end
  return true
end

function Bootstrap.attach_visual_factory(options)
  local session = active_session
  local attached, err = attach_visual_factory(session, options)
  if attached and session ~= nil and not session.visual_attached then
    retain(session.cleanups, dispose_arena_view, session.arena_view)
    session.visual_attached = true
  end
  return attached, err
end

---@class ClientUiSlot
---@field key string
---@field create function
---@field control boolean?
---@field relayout (fun(width: number, height: number))?

local CLIENT_UI_SLOTS = {
  { key = "leaderboard_panel", create = create_leaderboard_panel },
  { key = "hud_panel", create = create_hud },
  { key = "color_panel", create = create_color_panel },
  { key = "revive_panel", create = create_revive_panel },
  { key = "joystick", create = create_joystick, control = true },
  { key = "skill_button", create = create_skill_button, control = true },
  { key = "leaderboard_toggle", create = create_leaderboard_toggle, control = true },
}

---@param builder ClientPanelScope
---@param session ClientBootstrapSession
install_auto_mount = function(builder, session)
  local dock = builder:call(Spoke.Dock.new("client_slots"))
  ---@type ClientUiSlot[]
  local slots = {}
  for index, slot in ipairs(CLIENT_UI_SLOTS) do
    slots[index] = { key = slot.key, create = slot.create, control = slot.control }
  end
  if dev_gm_enabled() then
    slots[#slots + 1] = { key = "gm_panel", create = create_gm_panel }
  end

  local width_state, height_state = session.screen_width, session.screen_height
  local frame = UiKit.Layout.new_frame()
  local frame_width, frame_height = 0, 0
  local function layout_control(slot, resource, knob, factory, width, height)
    if width ~= frame_width or height ~= frame_height then
      if not UiKit.Layout.compute_into(width, height, frame) then
        return
      end
      frame_width, frame_height = width, height
    end
    local rect = slot.key == "joystick" and frame.joystick
      or (slot.key == "skill_button" and frame.skill_button or frame.leaderboard_toggle)
    if knob ~= nil then
      resource.Position = Vector2.New(rect.x, height - rect.y - rect.h)
      resource.Size = Vector2.New(rect.w, rect.h)
      knob.Size = Vector2.New(rect.w * 0.36, rect.h * 0.36)
      set_knob_offset(knob, rect.w, 0, 0)
      session.joystick_size = rect.w
    else
      factory:set_layout_size(width, height)
      resource:set_position(rect.x, rect.y)
      resource:set_size(rect.w, rect.h)
    end
  end

  local function mount_ui(slot, parent, scope)
    local width, height = width_state:now(), height_state:now()
    local factory = scope:use(new_ui_factory(assert(resolve_ui_world(), "ui_unavailable"), parent, width, height, session))
    factory._slot_key = slot.key
    factory._dedicated_panel = true
    local resource, knob = slot.create(session, factory, scope)
    assert(resource, knob or "ui_slot_unavailable")
    if not slot.control then
      retain(factory._cleanups, resource.dispose, resource)
      resource:attach_spoke(scope)
      if slot.key == "gm_panel" then
        resource:set_mode(false, false)
      else
        resource:set_visible(false)
      end
    end
    local layout_width, layout_height = 0, 0
    local function relayout(next_width, next_height)
      if next_width == layout_width and next_height == layout_height then
        return
      end
      if slot.control then
        layout_control(slot, resource, knob, factory, next_width, next_height)
      else
        resource:Relayout(next_width, next_height)
      end
      layout_width, layout_height = next_width, next_height
    end
    if valid_resolution(width) and valid_resolution(height) then
      relayout(width, height)
    end
    if knob ~= nil then
      session.joystick_factory = factory
      session.joystick_visible = false
      session.joystick_knob = knob
      session.joystick_size = session.joystick_size or UiKit.Layout.JOYSTICK_MIN_SIZE
    end
    if slot.key == "skill_button" then
      session.skill_button_skill = nil
    end
    session[slot.key] = resource
    slot.relayout = relayout
  end

  builder:call(Spoke.Effect.new("client_resolution", function(effect)
    local width, height = effect:d(width_state), effect:d(height_state)
    if valid_resolution(width) and valid_resolution(height) then
      for _, slot in ipairs(slots) do
        if slot.relayout ~= nil then
          local ok, err = pcall(slot.relayout, width, height)
          if not ok then
            print("client relayout " .. slot.key .. ": " .. tostring(err))
          end
        end
      end
    end
  end))

  local Slot = Spoke.Epoch.extend("ClientSlot", { init = function(slot, scope)
    slot.mount(scope)
  end })
  local function try_mount(key, mount)
    local child = Slot.new()
    child.mount = mount
    local ok, err = pcall(dock.call, dock, key, child)
    if not ok then
      dock:drop(key)
      print("client mount " .. key .. ": " .. tostring(err))
    end
    return ok
  end

  local pending = Spoke.State.new(true)
  builder:call(Spoke.Phase.new("client_mount", pending, function(phase)
    local elapsed, visual_retry_at = 0.0, 0.0
    local remaining = #slots
    local next_ui_attempt = 0.0
    session.poll_mount = function(delta_seconds)
      elapsed = elapsed + delta_seconds
      if not session.visual_attached and elapsed >= visual_retry_at then
        local factory = Bootstrap.create_visual_factory()
        if factory ~= nil and not try_mount("world_renderer", function(scope)
          local arena_view = assert(session.arena_view)
          local attached, err = attach_visual_factory(session, factory)
          assert(attached, err)
          scope:on_cleanup(function()
            dispose_arena_view(arena_view)
          end)
          session.visual_attached = true
        end) then
          visual_retry_at = elapsed + UI_MOUNT_RETRY_INTERVAL_S
        end
      end
      if remaining > 0 and elapsed >= next_ui_attempt then
        local parent = resolve_ui_root()
        if parent ~= nil then
          if remaining == #slots then
            pcall(disable_unused_core_gui)
          end
          pcall(refresh_resolution, session)
          next_ui_attempt = elapsed + UI_MOUNT_RETRY_INTERVAL_S
          for _, slot in ipairs(slots) do
            if slot.relayout == nil and try_mount(slot.key, function(scope)
              mount_ui(slot, parent, scope)
            end) then
              remaining = remaining - 1
            end
          end
          Spoke.batch(write_panel_states, session, assert(session.arena_view):view())
          session.slots_revision:set(session.slots_revision:now() + 1)
        end
      end
      if remaining == 0 and session.visual_attached then
        pending:set(false)
      end
    end
    phase:on_cleanup(function()
      session.poll_mount = nil
    end)
    session.poll_mount(0)
  end))
end

return Bootstrap
