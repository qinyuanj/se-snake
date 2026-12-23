local Protocol = require("common.arena_messages.api").Protocol
local Kernel = require("common.arena_rules.api")
local UiKit = require("client.arena_panels.api")
local Channel = require("client.gate.channel")
local Input = require("client.gate.input")
local ArenaViewApi = require("client.arena_view.api")

local Bootstrap = {}

---@type ClientBootstrapSession?
local active_session = nil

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
  local ok, connection = pcall(signal.Connect, signal, callback)
  if not ok or connection == nil then
    return nil
  end
  return connection
end

---@param remote any
local function destroy_remote(remote)
  if remote ~= nil and remote.Destroy ~= nil then
    pcall(remote.Destroy, remote)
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

-- SE 实测约束：EUIImage 的 StretchAreaPercentEnabled 默认 true，此时 StretchArea 按比例解释而非像素；
-- 本仓 Token 的九宫格边距全部是像素安全值，必须显式关闭百分比解释并同时写入 StretchArea。
---@param node any
---@param stretch table?
---@param width number
---@param height number
---@return boolean
local function apply_engine_stretch(node, stretch, width, height)
  if node == nil then
    return false
  end
  local value = to_engine_stretch(stretch, width, height)
  if value == nil then
    return false
  end
  node.StretchAreaPercentEnabled = false
  node.StretchArea = value
  return true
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
---@param node any
---@param field string
---@param cache_key string
---@param rgba table?
local function apply_adapter_color(adapter, node, field, cache_key, rgba)
  if type(rgba) ~= "table" then
    return
  end
  local cached = adapter[cache_key]
  if same_rgba(cached, rgba) then
    return
  end
  local color = to_engine_color(rgba)
  if color == nil then
    return
  end
  node[field] = color
  if cached == nil then
    adapter[cache_key] = { rgba[1], rgba[2], rgba[3], rgba[4] or 255 }
  else
    cached[1] = rgba[1]
    cached[2] = rgba[2]
    cached[3] = rgba[3]
    cached[4] = rgba[4] or 255
  end
end

---@param adapter table
local function adapter_apply_stretch(adapter)
  local stretch = adapter._stretch
  if stretch == nil then
    return
  end
  if adapter._stretch_w == adapter._width and adapter._stretch_h == adapter._height then
    return
  end
  if apply_engine_stretch(adapter._node, stretch, adapter._width, adapter._height) then
    adapter._stretch_w = adapter._width
    adapter._stretch_h = adapter._height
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
  if adapter._engine_x == adapter._logical_x and adapter._engine_y == y then
    return
  end
  adapter._engine_x = adapter._logical_x
  adapter._engine_y = y
  adapter._node.Position = Vector2.New(adapter._logical_x, y)
end

local function adapter_set_position(self, x, y)
  self._logical_x = x
  self._logical_y = y
  apply_adapter_position(self)
end

local function adapter_set_size(self, width, height)
  local size_changed = self._node_w ~= width or self._node_h ~= height
  self._width = width
  self._height = height
  if size_changed then
    self._node_w = width
    self._node_h = height
    self._node.Size = Vector2.New(width, height)
  end
  adapter_apply_stretch(self)
  apply_adapter_position(self)
  local children = self._children
  if children ~= nil then
    for i = 1, #children do
      local child = children[i]
      -- 铺满父容器的子节点（按钮文字标签）必须跟随父级尺寸，
      -- 否则重排后文字框与按钮底板尺寸脱节。
      if child._fill_parent == true then
        adapter_set_size(child, width, height)
      else
        apply_adapter_position(child)
      end
    end
  end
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
---@field _engine_x number?
---@field _engine_y number?
---@field _node_w number?
---@field _node_h number?
---@field _text string?
---@field _image string?
---@field _font_size number?
---@field _visible boolean?
---@field _touch_enabled boolean?
---@field _opacity number?
---@field _z_order number?
---@field _applied_color_rgba table?
---@field _applied_text_color_rgba table?
---@field _stretch table?
---@field _stretch_w number?
---@field _stretch_h number?
---@field _fill_parent boolean?
local EuiNodeAdapter = {}
EuiNodeAdapter.__index = EuiNodeAdapter

function EuiNodeAdapter:set_text(text)
  if self._text == text then
    return
  end
  self._text = text
  self._node.Text = text
end

function EuiNodeAdapter:set_image(image)
  if self._image == image then
    return
  end
  self._image = image
  self._node.Image = image
end

function EuiNodeAdapter:set_color(r, g, b)
  if Color == nil or Color.New == nil then
    return
  end
  local cached = self._applied_color_rgba
  if cached ~= nil and cached[1] == r and cached[2] == g and cached[3] == b and cached[4] == 255 then
    return
  end
  self._node.Color = Color.New(r, g, b, 255)
  if cached == nil then
    self._applied_color_rgba = { r, g, b, 255 }
  else
    cached[1] = r
    cached[2] = g
    cached[3] = b
    cached[4] = 255
  end
end

---@param rgba table?
function EuiNodeAdapter:set_rgba(rgba)
  apply_adapter_color(self, self._node, "Color", "_applied_color_rgba", rgba)
end

---@param rgba table?
function EuiNodeAdapter:set_text_color(rgba)
  apply_adapter_color(self, self._node, "TextColor", "_applied_text_color_rgba", rgba)
end

---@param opacity number?
function EuiNodeAdapter:set_opacity(opacity)
  if type(opacity) ~= "number" then
    return
  end
  if self._opacity == opacity then
    return
  end
  self._opacity = opacity
  self._node.Opacity = opacity
end

---@param z_order number?
function EuiNodeAdapter:set_z_order(z_order)
  if type(z_order) ~= "number" then
    return
  end
  if self._z_order == z_order then
    return
  end
  self._z_order = z_order
  self._node.LocalZOrder = z_order
end

---@param stretch table?
function EuiNodeAdapter:set_stretch(stretch)
  self._stretch = stretch
  self._stretch_w = nil
  self._stretch_h = nil
  adapter_apply_stretch(self)
end

---@param disabled boolean
function EuiNodeAdapter:set_disabled(disabled)
  local touch_enabled = disabled ~= true
  if self._touch_enabled == touch_enabled then
    return
  end
  self._touch_enabled = touch_enabled
  self._node.TouchEnabled = touch_enabled
end

function EuiNodeAdapter:set_visible(visible)
  if self._visible == visible then
    return
  end
  self._visible = visible
  self._node.Visible = visible
end

---@param callback fun()
---@return any?
function EuiNodeAdapter:on_click(callback)
  return safe_connect_client(self._node.OnClicked, callback)
end

EuiNodeAdapter.set_position = adapter_set_position
EuiNodeAdapter.set_size = adapter_set_size

function EuiNodeAdapter:set_font_size(size)
  if self._font_size == size then
    return
  end
  self._font_size = size
  self._node.FontSize = size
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
---@field _engine_x number?
---@field _engine_y number?
---@field _node_w number?
---@field _node_h number?
---@field _visible boolean?
---@field _touch_enabled boolean?
---@field _z_order number?
---@field _stretch table?
---@field _stretch_w number?
---@field _stretch_h number?
---@field _normal_rgba table?
---@field _press_rgba table?
---@field _disable_rgba table?
---@field _applied_color_rgba table?
---@field _disabled boolean
local EuiButtonAdapter = {}
EuiButtonAdapter.__index = EuiButtonAdapter

function EuiButtonAdapter:set_text(text)
  if self._label ~= nil then
    self._label:set_text(text)
  end
end

function EuiButtonAdapter:set_visible(visible)
  if self._visible == visible then
    return
  end
  self._visible = visible
  self._node.Visible = visible
  if self._label ~= nil then
    self._label:set_visible(visible)
  end
end

function EuiButtonAdapter:set_disabled(disabled)
  local is_disabled = disabled == true
  if self._disabled == is_disabled then
    return
  end
  self._disabled = is_disabled
  local touch_enabled = not is_disabled
  if self._touch_enabled ~= touch_enabled then
    self._touch_enabled = touch_enabled
    self._node.TouchEnabled = touch_enabled
  end
  local rgba = is_disabled and self._disable_rgba or self._normal_rgba
  if rgba ~= nil then
    apply_adapter_color(self, self._node, "Color", "_applied_color_rgba", rgba)
  end
end

---@param rgba table?
function EuiButtonAdapter:set_rgba(rgba)
  if same_rgba(self._normal_rgba, rgba) then
    return
  end
  local copied = copy_rgba(rgba)
  if copied == nil then
    return
  end
  self._normal_rgba = copied
  if not self._disabled then
    apply_adapter_color(self, self._node, "Color", "_applied_color_rgba", copied)
  end
end

---@param rgba table?
function EuiButtonAdapter:set_text_color(rgba)
  if self._label ~= nil then
    self._label:set_text_color(rgba)
  end
end

---@param z_order number?
function EuiButtonAdapter:set_z_order(z_order)
  if type(z_order) ~= "number" then
    return
  end
  if self._z_order == z_order then
    return
  end
  self._z_order = z_order
  self._node.LocalZOrder = z_order
end

---@param stretch table?
function EuiButtonAdapter:set_stretch(stretch)
  self._stretch = stretch
  self._stretch_w = nil
  self._stretch_h = nil
  adapter_apply_stretch(self)
end

function EuiButtonAdapter:set_font_size(size)
  if self._label ~= nil then
    self._label:set_font_size(size)
  end
end

EuiButtonAdapter.set_position = adapter_set_position
EuiButtonAdapter.set_size = adapter_set_size

function EuiButtonAdapter:on_click(callback)
  return safe_connect_client(self._node.OnClicked, callback)
end

---绑定色块按钮的按下反馈：按下切到按下染色，抬起恢复常态或禁用染色。
---@param adapter table
local function bind_button_press(adapter)
  local node = adapter._node
  if node == nil then
    return
  end
  local began = node.OnTouchBegan
  if began ~= nil and began.Connect ~= nil then
    began:Connect(function()
      if adapter._disabled then
        return
      end
      if adapter._press_rgba ~= nil then
        apply_adapter_color(adapter, node, "Color", "_applied_color_rgba", adapter._press_rgba)
      end
    end)
  end
  local ended = node.OnTouchEnded
  if ended ~= nil and ended.Connect ~= nil then
    ended:Connect(function()
      local rgba = adapter._disabled and adapter._disable_rgba or adapter._normal_rgba
      if rgba ~= nil then
        apply_adapter_color(adapter, node, "Color", "_applied_color_rgba", rgba)
      end
    end)
  end
end

---@class ClientEuiUiFactory
---@field _parent any
---@field _world any
---@field _layout { width: number, height: number }
---@field _nodes any[]
local EuiUiFactory = {}
EuiUiFactory.__index = EuiUiFactory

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
  factory._nodes[#factory._nodes + 1] = node
  local adapter = setmetatable({
    _factory = factory,
    _node = node,
    _parent_adapter = parent_adapter,
    _children = nil,
    _logical_x = 0,
    _logical_y = 0,
    _width = 0,
    _height = 0,
    _engine_x = 0,
    _engine_y = 0,
    _node_w = 0,
    _node_h = 0,
    _text = initial.text,
    _image = initial.image,
    _font_size = initial.font_size,
    _visible = initial.visible == true,
    _touch_enabled = initial.touch_enabled == true,
    _opacity = initial.opacity,
    _z_order = initial.z_order,
    _applied_color_rgba = copy_rgba(initial.color),
    _applied_text_color_rgba = copy_rgba(initial.text_color),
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
  factory._nodes[#factory._nodes + 1] = node
  local adapter = setmetatable({
    _factory = factory,
    _node = node,
    _parent_adapter = parent_adapter,
    _children = nil,
    _logical_x = 0,
    _logical_y = 0,
    _width = 0,
    _height = 0,
    _engine_x = 0,
    _engine_y = 0,
    _node_w = 0,
    _node_h = 0,
    _visible = initial.visible == true,
    _touch_enabled = initial.touch_enabled == true,
    _z_order = initial.z_order,
    _stretch = stretch,
    _normal_rgba = copy_rgba(initial.normal_color),
    _press_rgba = copy_rgba(initial.press_color),
    _disable_rgba = copy_rgba(initial.disable_color),
    _applied_color_rgba = copy_rgba(initial.applied_color),
    _disabled = initial.disabled == true,
  }, EuiButtonAdapter)
  attach_child(parent_adapter, adapter)
  return adapter
end

function EuiUiFactory:_create_unit(unit_type, values)
  local world = self._world
  if world == nil or type(world.CreateUnit) ~= "function" then
    return nil
  end
  local ok, node = pcall(world.CreateUnit, world, unit_type, values)
  if not ok then
    return nil
  end
  return node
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

function EuiUiFactory:dispose()
  local nodes = self._nodes
  for i = #nodes, 1, -1 do
    local node = nodes[i]
    if node ~= nil then
      if node.RemoveFromParent ~= nil then
        pcall(node.RemoveFromParent, node)
      elseif node.Destroy ~= nil then
        pcall(node.Destroy, node)
      end
    end
  end
  self._nodes = {}
  return true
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
  local normal_color = to_engine_color(normal_rgba)
  local disable_color = to_engine_color(disable_rgba)
  local values = {
    Name = name,
    Parent = parent_node,
    Anchor = Vector2.New(0, 0),
    Image = image,
    Color = is_disabled and disable_color or normal_color,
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
  local applied_rgba = is_disabled and disable_rgba or normal_rgba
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

---@param session ClientBootstrapSession
---@param view table
local function update_skill_button(session, view)
  local entity_id = view.local_entity_id
  if entity_id == nil and view.local_player ~= nil then
    entity_id = view.local_player.entity_id
  end
  local held_skill = nil
  if entity_id ~= nil then
    local snakes = view.snakes
    for i = 1, #snakes do
      if snakes[i].entity_id == entity_id then
        held_skill = snakes[i].held_skill
        break
      end
    end
  end
  session.held_skill = held_skill
  if session.skill_button ~= nil then
    session.skill_button:set_disabled(held_skill == nil)
    if held_skill ~= session.skill_button_skill then
      session.skill_button_skill = held_skill
      local label_text = "无技能"
      if held_skill ~= nil then
        local hud_view = session.hud_panel ~= nil and session.hud_panel:view() or nil
        local skill_name = hud_view ~= nil and hud_view.held_skill_name or nil
        label_text = "释放\n" .. (skill_name or held_skill)
      end
      session.skill_button:set_text(label_text)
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

---@param session ClientBootstrapSession
local function sync_visible_panels(session)
  if session.arena_view == nil then
    return
  end
  local view = session.arena_view:view()
  local color_visible = false
  if session.color_panel ~= nil then
    session.color_panel:Update(view)
    local color_view = session.color_panel:view()
    color_visible = color_view ~= nil and color_view.visible == true
  end
  local revive_visible = false
  if session.revive_panel ~= nil then
    session.revive_panel:Update(view)
    local revive_view = session.revive_panel:view()
    revive_visible = revive_view ~= nil and revive_view.visible == true
  end
  if color_visible or revive_visible then
    session.leaderboard_visible = false
  end
  -- 进房等待态与阵亡等待态都不是"在场"状态：常驻 HUD、技能键与摇杆整体隐藏，
  -- 避免玩家在未入场时看到满屏零值或点到无效控件。
  local in_arena = not color_visible and not revive_visible
  if session.hud_panel ~= nil then
    session.hud_panel:Update(view)
    session.hud_panel:set_visible(in_arena)
  end
  if session.skill_button ~= nil then
    session.skill_button:set_visible(in_arena)
  end
  if session.joystick ~= nil then
    local visible = in_arena and view.local_entity_id ~= nil
    if not visible then
      clear_joystick_touch(session)
    end
    session.joystick.Visible = visible
  end
  local leaderboard_open = session.leaderboard_visible == true
    and not color_visible
    and not revive_visible
  if session.leaderboard_panel ~= nil then
    session.leaderboard_panel:set_visible(leaderboard_open)
  end
  if session.leaderboard_toggle ~= nil then
    local toggle_visible = not color_visible and not revive_visible
    session.leaderboard_toggle:set_visible(toggle_visible)
    session.leaderboard_toggle:set_text(
      session.leaderboard_visible == true and "关闭榜单" or "榜单"
    )
  end
  if session.gm_panel ~= nil then
    -- 榜单为居中模态，展开时同样收起 GM 抽屉并隐藏入口，避免两层面板互相打架。
    local gm_entry_visible = not color_visible and not revive_visible and not leaderboard_open
    if not gm_entry_visible then
      session.gm_panel:collapse()
    end
    session.gm_panel:set_entry_visible(gm_entry_visible)
    session.gm_panel:Update(view)
  end
  update_skill_button(session, view)
end

---@param session ClientBootstrapSession
---@param screen_width number
---@param screen_height number
local function relayout_mobile_controls(session, screen_width, screen_height)
  if not valid_resolution(screen_width) or not valid_resolution(screen_height) then
    return false
  end
  -- 摇杆、技能键与榜单开关的几何全部取自 ui_layout 单一真源，避免两处常量各自漂移。
  local frame = session.ui_frame
  if frame == nil then
    frame = UiKit.Layout.new_frame()
    session.ui_frame = frame
  end
  if not UiKit.Layout.compute_into(screen_width, screen_height, frame) then
    return false
  end
  -- set_layout_size 必须早于任何 set_position：左下原点换算依赖工厂当前屏幕高度。
  local factories = session.ui_factories
  for i = 1, #factories do
    factories[i]:set_layout_size(screen_width, screen_height)
  end
  local joystick = frame.joystick
  if session.joystick ~= nil then
    -- 触控底盘采用引擎左下角原点，由逻辑左上角换算 y_eui = screen_height - y - h。
    session.joystick.Position = Vector2.New(joystick.x, screen_height - joystick.y - joystick.h)
    session.joystick.Size = Vector2.New(joystick.w, joystick.h)
    session.joystick_size = joystick.w
    if session.joystick_knob ~= nil then
      session.joystick_knob.Size = Vector2.New(joystick.w * 0.36, joystick.h * 0.36)
    end
    set_knob_offset(session.joystick_knob, joystick.w, 0, 0)
  end
  local skill = frame.skill_button
  if session.skill_button ~= nil then
    session.skill_button:set_position(
      skill.x,
      skill.y
    )
    session.skill_button:set_size(skill.w, skill.h)
  end
  local toggle = frame.leaderboard_toggle
  if session.leaderboard_toggle ~= nil then
    session.leaderboard_toggle:set_position(toggle.x, toggle.y)
    session.leaderboard_toggle:set_size(toggle.w, toggle.h)
  end
  return true
end

---@param session ClientBootstrapSession
---@param screen_width number
---@param screen_height number
local function relayout_session_panels(session, screen_width, screen_height)
  if not valid_resolution(screen_width) or not valid_resolution(screen_height) then
    return false
  end
  session.ui_layout.width = screen_width
  session.ui_layout.height = screen_height
  if session.hud_panel ~= nil then
    session.hud_panel:Relayout(screen_width, screen_height)
  end
  if session.color_panel ~= nil then
    session.color_panel:Relayout(screen_width, screen_height)
  end
  if session.revive_panel ~= nil then
    session.revive_panel:Relayout(screen_width, screen_height)
  end
  if session.leaderboard_panel ~= nil then
    session.leaderboard_panel:Relayout(screen_width, screen_height)
  end
  if session.gm_panel ~= nil then
    session.gm_panel:Relayout(screen_width, screen_height)
  end
  relayout_mobile_controls(session, screen_width, screen_height)
  return true
end

---@param session ClientBootstrapSession
---@param force boolean?
---@return boolean
local function refresh_resolution(session, force)
  local width, height = read_device_resolution()
  if width == nil or height == nil then
    return false
  end
  local layout = session.ui_layout
  if force or width ~= layout.width or height ~= layout.height then
    relayout_session_panels(session, width, height)
    return true
  end
  return false
end

---@param node any
local function dispose_node(node)
  if node == nil then
    return
  end
  if node.RemoveFromParent ~= nil then
    pcall(node.RemoveFromParent, node)
  elseif node.Destroy ~= nil then
    pcall(node.Destroy, node)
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

local function disconnect_local(connection)
  if connection ~= nil and connection.Disconnect ~= nil then
    pcall(connection.Disconnect, connection)
  end
end

---@param session ClientBootstrapSession
---@return any?
local function create_joystick(session)
  local world = resolve_world_for_create()
  local manager = resolve_eui_manager()
  if world == nil
    or manager == nil
    or type(manager.GetRootNode) ~= "function"
    or Vector2 == nil
  then
    return nil
  end
  local root_ok, root = pcall(manager.GetRootNode, manager)
  if not root_ok or root == nil then
    return nil
  end
  -- SE 当前 EUIJoystick 不显示也不接收触摸，触摸盘改用可绘制、可命中的 EUIImage。
  local size = UiKit.Layout.JOYSTICK_MIN_SIZE
  local ok, joystick = pcall(world.CreateUnit, world, "EUIImage", {
    Parent = root,
    Name = "joystick_move",
    Image = "official://image/11018",
    Color = to_engine_color({ 70, 130, 180, 255 }),
    Opacity = 0.45,
    Visible = true,
    TouchEnabled = true,
    SwallowTouchEnabled = true,
    LocalZOrder = UiKit.Tokens.Z.PANEL_BG,
  })
  if not ok or joystick == nil then
    return nil
  end
  local knob_ok, knob = pcall(world.CreateUnit, world, "EUIImage", {
    Parent = joystick,
    Name = "joystick_move_knob",
    Image = "official://image/11018",
    Color = to_engine_color({ 255, 220, 100, 255 }),
    Opacity = 0.95,
    Visible = true,
    TouchEnabled = false,
    SwallowTouchEnabled = false,
  })
  if not knob_ok or knob == nil then
    dispose_node(joystick)
    return nil
  end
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
    dispose_node(knob)
    dispose_node(joystick)
    return nil
  end

  local began_connection = safe_connect_client(joystick.OnTouchBegan, function(touch)
    if active_session ~= session or session.input == nil then
      return
    end
    if not joystick.Visible or session.joystick_origin_x ~= nil then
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
  local moved_connection = began_connection ~= nil and safe_connect_client(joystick.OnTouchMoved, function(touch)
    local origin_x = session.joystick_origin_x
    local origin_y = session.joystick_origin_y
    if active_session ~= session or session.input == nil or origin_x == nil or origin_y == nil then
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
  local ended_connection = moved_connection ~= nil and safe_connect_client(joystick.OnTouchEnded, function(touch)
    if active_session ~= session or session.input == nil then
      return
    end
    if session.joystick_touch_id ~= nil and touch ~= nil and touch.TouchID ~= session.joystick_touch_id then
      return
    end
    clear_joystick_touch(session)
  end) or nil

  if began_connection == nil or moved_connection == nil or ended_connection == nil then
    disconnect_local(ended_connection)
    disconnect_local(moved_connection)
    disconnect_local(began_connection)
    dispose_node(knob)
    dispose_node(joystick)
    return nil
  end
  session.connections[#session.connections + 1] = began_connection
  session.connections[#session.connections + 1] = moved_connection
  session.connections[#session.connections + 1] = ended_connection
  session.joystick = joystick
  session.joystick_knob = knob
  session.joystick_size = size
  session.mobile_nodes[#session.mobile_nodes + 1] = joystick
  session.mobile_nodes[#session.mobile_nodes + 1] = knob
  return joystick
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
local function create_skill_button(session)
  local factory = Bootstrap.create_ui_factory(nil)
  if factory == nil then
    return nil
  end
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
  button:set_visible(true)
  local click_conn = button:on_click(function()
    if active_session ~= session or session.input == nil or session.held_skill == nil then
      return
    end
    session.input:cast_skill(session.held_skill)
  end)
  if click_conn == nil then
    return nil
  end
  session.skill_button = button
  relayout_mobile_controls(session, session.ui_layout.width, session.ui_layout.height)
  return button
end

---@param session ClientBootstrapSession
---@return table?
local function create_leaderboard_toggle(session)
  local factory = Bootstrap.create_ui_factory(nil)
  if factory == nil then
    return nil
  end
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
    if active_session ~= session then
      return
    end
    session.leaderboard_visible = not session.leaderboard_visible
    sync_visible_panels(session)
  end)
  if click_conn == nil then
    return nil
  end
  session.leaderboard_toggle = button
  relayout_mobile_controls(session, session.ui_layout.width, session.ui_layout.height)
  return button
end

---创建开发期 GM 抽屉面板；生产构建（开关关闭）直接返回 nil，不产生任何 GM 节点。
---@param session ClientBootstrapSession
---@param parent any?
---@return table?, string?
local function create_gm_panel(session, parent)
  if not dev_gm_enabled() then
    return nil
  end
  local factory = Bootstrap.create_ui_factory(parent)
  if factory == nil then
    return nil
  end
  ---@type table?
  local panel = nil
  panel = UiKit.GmPanel.new(factory, {
    on_command = function(fields)
      if active_session ~= session or panel == nil then
        return
      end
      local current_panel = panel
      local ok = Bootstrap.send_gm(fields)
      if ok then
        current_panel:set_status("已发送：" .. tostring(fields.action))
      else
        current_panel:set_status("指令发送失败")
      end
    end,
  })
  local init_ok, init_err = pcall(panel.Init, panel)
  if not init_ok then
    return nil, tostring(init_err)
  end
  local listener = Bootstrap.on_message(function(message)
    if active_session ~= session or panel == nil then
      return
    end
    local current_panel = panel
    if message.type ~= Protocol.MESSAGE_TYPES.EVENT then
      return
    end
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
  end)
  if listener ~= nil then
    session.panel_listeners[#session.panel_listeners + 1] = listener
  end
  return panel
end

-- 单步挂载隔离：任一步失败时回收本步新增的工厂节点、面板监听与连接，避免重试累积半成品。
---@param session ClientBootstrapSession
---@param fn function
---@param arg any
---@return any?
local function run_mount_step(session, fn, arg)
  local factory_count = #session.ui_factories
  local listener_count = #session.panel_listeners
  local connection_count = #session.connections
  local mobile_count = #session.mobile_nodes
  local ok, result = pcall(fn, arg)
  if ok and result ~= nil then
    return result
  end
  for i = #session.ui_factories, factory_count + 1, -1 do
    session.ui_factories[i]:dispose()
    session.ui_factories[i] = nil
  end
  for i = #session.panel_listeners, listener_count + 1, -1 do
    session.panel_listeners[i]:dispose()
    session.panel_listeners[i] = nil
  end
  for i = #session.connections, connection_count + 1, -1 do
    local connection = session.connections[i]
    if connection ~= nil and connection.Disconnect ~= nil then
      pcall(connection.Disconnect, connection)
    end
    session.connections[i] = nil
  end
  for i = #session.mobile_nodes, mobile_count + 1, -1 do
    dispose_node(session.mobile_nodes[i])
    session.mobile_nodes[i] = nil
  end
  return nil
end

---@param session ClientBootstrapSession
local function is_auto_mount_complete(session)
  return session.hud_panel ~= nil
    and session.color_panel ~= nil
    and session.revive_panel ~= nil
    and session.leaderboard_panel ~= nil
    and session.joystick ~= nil
    and session.skill_button ~= nil
    and session.leaderboard_toggle ~= nil
    and session.visual_attached
    and (not dev_gm_enabled() or session.gm_panel ~= nil)
end

---@param session ClientBootstrapSession
local function auto_mount_session(session)
  pcall(disable_unused_core_gui)
  if session.leaderboard_panel == nil then
    session.leaderboard_panel = run_mount_step(session, Bootstrap.create_leaderboard_panel, nil)
  end
  if session.hud_panel == nil then
    session.hud_panel = run_mount_step(session, Bootstrap.create_hud, nil)
  end
  if session.color_panel == nil then
    session.color_panel = run_mount_step(session, Bootstrap.create_color_panel, nil)
  end
  if session.revive_panel == nil then
    session.revive_panel = run_mount_step(session, Bootstrap.create_revive_panel, nil)
  end
  if not session.visual_attached then
    run_mount_step(session, Bootstrap.attach_visual_factory, nil)
  end
  if session.joystick == nil then
    run_mount_step(session, create_joystick, session)
  end
  if session.skill_button == nil then
    session.skill_button = run_mount_step(session, create_skill_button, session)
  end
  if session.leaderboard_toggle == nil then
    session.leaderboard_toggle = run_mount_step(session, create_leaderboard_toggle, session)
  end
  if session.gm_panel == nil then
    session.gm_panel = run_mount_step(session, create_gm_panel, session)
  end
  -- 面板在 Bootstrap.init 的首次重排之后才创建，必须再跑一次全量重排，
  -- 否则 GM 抽屉等后建面板永远停在 0x0 几何上。
  local relayout_ok = true
  if valid_resolution(session.ui_layout.width) and valid_resolution(session.ui_layout.height) then
    relayout_ok = pcall(relayout_session_panels, session, session.ui_layout.width, session.ui_layout.height)
  end
  local sync_ok = pcall(sync_visible_panels, session)
  return relayout_ok and sync_ok and is_auto_mount_complete(session)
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
---@field inbound_remotes ClientBootstrapRemoteEvent[]
---@field connections ClientBootstrapConnection[]
---@field arena_view ClientArenaView?
---@field input ClientInput?
---@field projection_listener ClientMessageListener?
---@field visual_attached boolean
---@field panel_listeners ClientMessageListener[]
---@field local_account_id string?
---@field ui_layout { width: number, height: number }
---@field ui_frame table?
---@field ui_factories table[]
---@field mobile_nodes any[]
---@field hud_panel table?
---@field color_panel table?
---@field revive_panel table?
---@field leaderboard_panel table?
---@field gm_panel table?
---@field gm_remote any?
---@field gm_seq integer
---@field joystick any?
---@field joystick_knob any?
---@field joystick_size number?
---@field joystick_touch_id any?
---@field joystick_origin_x number?
---@field joystick_origin_y number?
---@field skill_button table?
---@field skill_button_skill string?
---@field leaderboard_toggle table?
---@field held_skill string?
---@field leaderboard_visible boolean
---@field auto_enter_room boolean
---@field auto_mount_ui boolean
---@field auto_mount_done boolean
---@field ui_mount_retry_cooldown_s number
---@field enter_room_elapsed_s number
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
---@type ClientBootstrapSession?
local pending_dispose_session = nil

---@param session ClientBootstrapSession
local function disconnect_all(session)
  local connections = session.connections
  for i = #connections, 1, -1 do
    local connection = connections[i]
    if connection ~= nil and connection.Disconnect ~= nil then
      pcall(connection.Disconnect, connection)
    end
  end
  session.connections = {}
end

---@param session ClientBootstrapSession
local function cleanup_client_session(session)
  if session.projection_listener ~= nil then
    session.projection_listener:dispose()
  end
  local panel_listeners = session.panel_listeners
  if panel_listeners ~= nil then
    for i = #panel_listeners, 1, -1 do
      panel_listeners[i]:dispose()
    end
    session.panel_listeners = {}
  end
  disconnect_all(session)
  local view_disposed = true
  ---@type string?
  local view_dispose_error = nil
  if session.arena_view ~= nil then
    local ok, disposed, dispose_error = pcall(session.arena_view.dispose, session.arena_view)
    if ok and disposed then
      session.arena_view = nil
    else
      view_disposed = false
      view_dispose_error = dispose_error
    end
  end
  local ui_factories = session.ui_factories
  if ui_factories ~= nil then
    for i = #ui_factories, 1, -1 do
      ui_factories[i]:dispose()
    end
    session.ui_factories = {}
  end
  local mobile_nodes = session.mobile_nodes
  if mobile_nodes ~= nil then
    for i = #mobile_nodes, 1, -1 do
      dispose_node(mobile_nodes[i])
    end
    session.mobile_nodes = {}
  end
  destroy_remote(session.command_remote)
  destroy_remote(session.gm_remote)
  for i = 1, #session.inbound_remotes do
    destroy_remote(session.inbound_remotes[i])
  end
  session.command_remote = nil
  session.inbound_remotes = {}
  session.input = nil
  session.projection_listener = nil
  session.visual_attached = false
  session.hud_panel = nil
  session.color_panel = nil
  session.revive_panel = nil
  session.leaderboard_panel = nil
  session.gm_panel = nil
  session.gm_remote = nil
  session.gm_seq = 0
  session.joystick = nil
  session.joystick_knob = nil
  session.joystick_size = nil
  session.skill_button = nil
  session.leaderboard_toggle = nil
  session.held_skill = nil
  session.leaderboard_visible = false
  session.auto_enter_room = false
  session.auto_mount_ui = false
  session.auto_mount_done = false
  session.ui_mount_retry_cooldown_s = 0
  session.enter_room_elapsed_s = 0
  session.camera_vectors = nil
  if not view_disposed then
    return false, view_dispose_error or "render_dispose_failed"
  end
  return true
end

-- 客户端编排初始化入口：幂等建立全部服务端下行通道订阅。
---@param options table?
---@return boolean, string?
function Bootstrap.init(options)
  if pending_dispose_session ~= nil then
    local cleaned, cleanup_error = cleanup_client_session(pending_dispose_session)
    if not cleaned then
      return false, cleanup_error
    end
    pending_dispose_session = nil
  end
  if active_session ~= nil then
    return true
  end
  if game == nil or type(game.GetService) ~= "function" then
    return false, "host_unavailable"
  end
  if RemoteEvent == nil or type(RemoteEvent.New) ~= "function" then
    return false, "host_unavailable"
  end
  local run_service = get_game_service("RunService")
  if run_service == nil or run_service.FrameUpdate == nil or run_service.FrameUpdate.Connect == nil then
    return false, "run_service_unavailable"
  end
  ---@type ClientBootstrapRemoteEvent?
  local command_remote = new_client_remote(Protocol.CHANNELS.COMMAND)
  if command_remote == nil or type(command_remote.FireServer) ~= "function" then
    destroy_remote(command_remote)
    return false, "remote_event_unavailable"
  end
  -- 开发期 GM 传输通道：生产构建不创建，普通玩家无从伪造 GM 指令。
  local gm_remote = nil
  if dev_gm_enabled() then
    gm_remote = new_client_remote(DEV_GM_CHANNEL)
    if gm_remote == nil then
      destroy_remote(command_remote)
      return false, "remote_event_unavailable"
    end
  end

  local local_account_id = nil
  local visual_config = nil
  local auto_mount = false
  if type(options) == "table" then
    local_account_id = options.local_account_id
    visual_config = options.visual_config
    auto_mount = options.auto_mount == true
  end
  if local_account_id == nil then
    local_account_id = resolve_local_account_id()
  else
    local_account_id = Kernel.AccountToken.encode(local_account_id)
  end
  local arena_view = assert(ArenaViewApi.ArenaView.new({
    local_account_id = local_account_id,
    config = visual_config,
  }))
  local input = Input.new({
    send = function(message)
      return Bootstrap.send(message)
    end,
  })

  ---@type ClientBootstrapSession
  local session = {
    command_remote = command_remote,
    gm_remote = gm_remote,
    inbound_remotes = {},
    connections = {},
    arena_view = arena_view,
    input = input,
    visual_attached = false,
    panel_listeners = {},
    local_account_id = local_account_id,
    ui_layout = { width = 0, height = 0 },
    ui_frame = nil,
    ui_factories = {},
    mobile_nodes = {},
    hud_panel = nil,
    color_panel = nil,
    revive_panel = nil,
    leaderboard_panel = nil,
    gm_panel = nil,
    gm_seq = 0,
    joystick = nil,
    joystick_knob = nil,
    joystick_size = nil,
    joystick_touch_id = nil,
    joystick_origin_x = nil,
    joystick_origin_y = nil,
    skill_button = nil,
    leaderboard_toggle = nil,
    held_skill = nil,
    leaderboard_visible = false,
    auto_enter_room = auto_mount,
    auto_mount_ui = auto_mount,
    auto_mount_done = false,
    ui_mount_retry_cooldown_s = 0,
    enter_room_elapsed_s = 0,
    frame_counter = 0,
    camera_vectors = nil,
  }
  for i = 1, #SERVER_TO_CLIENT_CHANNELS do
    local channel_name = SERVER_TO_CLIENT_CHANNELS[i]
    local remote = new_client_remote(channel_name)
    if remote == nil then
      cleanup_client_session(session)
      return false, "remote_event_unavailable"
    end
    session.inbound_remotes[#session.inbound_remotes + 1] = remote
    if remote.OnClientEvent == nil or remote.OnClientEvent.Connect == nil then
      cleanup_client_session(session)
      return false, "remote_event_unavailable"
    end
    local connection = safe_connect_client(remote.OnClientEvent, function(payload)
      if active_session ~= session then
        return
      end
      channel:receive_wire(payload, channel_name)
    end)
    if connection == nil then
      cleanup_client_session(session)
      return false, "remote_event_unavailable"
    end
    session.connections[#session.connections + 1] = connection
  end

  local projection_listener, listener_error = channel:on_message(function(message)
    if active_session ~= session then
      return
    end
    local accepted = arena_view:receive_channel_message(message)
    if accepted then
      pcall(sync_visible_panels, session)
    end
  end)
  if projection_listener == nil then
    cleanup_client_session(session)
    return false, listener_error
  end
  session.projection_listener = projection_listener

  local frame_connection = safe_connect_client(run_service.FrameUpdate, function(delta_seconds)
    if active_session ~= session then
      return
    end
    local valid_delta = is_finite_number(delta_seconds)
    if session.ui_mount_retry_cooldown_s > 0 and valid_delta and delta_seconds > 0 then
      session.ui_mount_retry_cooldown_s = math.max(0, session.ui_mount_retry_cooldown_s - delta_seconds)
    end
    if session.local_account_id == nil then
      local resolved_account_id = resolve_local_account_id()
      if resolved_account_id ~= nil then
        session.local_account_id = resolved_account_id
        if session.arena_view ~= nil then
          session.arena_view:set_local_account_id(resolved_account_id)
        end
      end
    end
    if session.auto_mount_ui and not session.auto_mount_done and session.ui_mount_retry_cooldown_s <= 0 then
      if not session.visual_attached then
        run_mount_step(session, Bootstrap.attach_visual_factory, nil)
      end
      if resolve_eui_manager() ~= nil then
        local mount_ok = auto_mount_session(session)
        session.auto_mount_done = mount_ok
        if mount_ok then
          pcall(refresh_resolution, session, true)
        else
          session.ui_mount_retry_cooldown_s = UI_MOUNT_RETRY_INTERVAL_S
        end
      end
    end
    if valid_delta and session.arena_view ~= nil then
      session.arena_view:advance(delta_seconds)
    end
    if valid_delta and session.input ~= nil then
      session.input:advance(delta_seconds)
    end
    if session.auto_enter_room
      and session.arena_view ~= nil
      and session.input ~= nil
      and session.arena_view:view().local_player == nil
    then
      if valid_delta then
        session.enter_room_elapsed_s = session.enter_room_elapsed_s + delta_seconds
      end
      if session.enter_room_elapsed_s >= ENTER_ROOM_RETRY_INTERVAL_S then
        session.enter_room_elapsed_s = 0
        pcall(session.input.enter_room, session.input)
      end
    end
    pcall(sync_camera, session)
    session.frame_counter = session.frame_counter + 1
    if session.frame_counter >= RESOLUTION_POLL_INTERVAL_FRAMES then
      session.frame_counter = 0
      pcall(refresh_resolution, session, false)
    end
  end)
  if frame_connection == nil then
    cleanup_client_session(session)
    return false, "frame_update_unavailable"
  end
  session.connections[#session.connections + 1] = frame_connection

  active_session = session
  pcall(refresh_resolution, session, true)
  if auto_mount then
    local mount_ok = auto_mount_session(session)
    session.auto_mount_done = mount_ok
    local enter_ok, enter_err = input:enter_room()
    if not enter_ok then
      Bootstrap.dispose()
      return false, enter_err or "enter_room_failed"
    end
  end
  return true
end

-- 客户端编排释放入口：幂等断开网络订阅并清空消息通道监听器。
---@return boolean, string?
function Bootstrap.dispose()
  local session = active_session
  if session ~= nil then
    clear_joystick_touch(session)
  end
  active_session = nil
  local all_disposed = true
  local dispose_error = nil
  if pending_dispose_session ~= nil then
    local cleaned, cleanup_error = cleanup_client_session(pending_dispose_session)
    if cleaned then
      pending_dispose_session = nil
    else
      all_disposed = false
      dispose_error = cleanup_error
    end
  end
  if session ~= nil then
    local cleaned, cleanup_error = cleanup_client_session(session)
    if not cleaned then
      all_disposed = false
      dispose_error = dispose_error or cleanup_error
      pending_dispose_session = session
    end
  end
  channel:dispose()
  channel = Channel.new()
  if not all_disposed then
    return false, dispose_error or "render_dispose_failed"
  end
  return true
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
  return channel:send(session.command_remote, message)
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
---@param parent any?
---@return table?, string?
function Bootstrap.create_ui_factory(parent)
  local world = resolve_world_for_create()
  if game == nil or world == nil or Vector2 == nil then
    return nil, "ui_unavailable"
  end
  local root = parent
  local eui_manager = resolve_eui_manager()
  if root == nil then
    if eui_manager == nil then
      return nil, "eui_manager_unavailable"
    end
    local ok, resolved_root = pcall(eui_manager.GetRootNode, eui_manager)
    if not ok then
      return nil, "ui_root_unavailable"
    end
    root = resolved_root
    if root == nil then
      return nil, "ui_root_unavailable"
    end
  end
  local session = active_session
  local layout
  if session ~= nil then
    layout = session.ui_layout
  else
    layout = { width = 0, height = 0 }
  end
  local width, height = read_device_resolution()
  if width ~= nil then
    layout.width = width
    layout.height = height
  end
  local factory = setmetatable({
    _parent = root,
    _world = world,
    _layout = layout,
    _nodes = {},
  }, EuiUiFactory)
  if session ~= nil then
    session.ui_factories[#session.ui_factories + 1] = factory
  end
  return factory
end

---@param panel table
---@param session ClientBootstrapSession?
local function layout_and_sync_panel(panel, session)
  local width, height = read_device_resolution()
  if width == nil and session ~= nil and valid_resolution(session.ui_layout.width) then
    width = session.ui_layout.width
    height = session.ui_layout.height
  end
  if width ~= nil then
    if session ~= nil then
      session.ui_layout.width = width
      session.ui_layout.height = height
    end
    panel:Relayout(width, height)
  end
  if session ~= nil and session.arena_view ~= nil then
    panel:Update(session.arena_view:view())
  end
end

---@param parent any?
---@return table?, string?
function Bootstrap.create_hud(parent)
  local factory, err = Bootstrap.create_ui_factory(parent)
  if factory == nil then
    return nil, err
  end
  local panel = UiKit.HudPanel.new(factory)
  local init_ok, init_err = pcall(panel.Init, panel)
  if not init_ok then
    return nil, tostring(init_err)
  end
  layout_and_sync_panel(panel, active_session)
  return panel
end

---@param parent any?
---@return table?, string?
function Bootstrap.create_color_panel(parent)
  local factory, err = Bootstrap.create_ui_factory(parent)
  if factory == nil then
    return nil, err
  end
  local session = active_session
  ---@type table?
  local panel
  panel = UiKit.ColorPanel.new(factory, {
    on_select = function(color_index)
      if session == nil or active_session ~= session or session.input == nil then
        return
      end
      local ok, _, message = session.input:select_color(color_index)
      if ok and panel ~= nil and message ~= nil and message.request_id ~= nil then
        panel:begin_select(color_index, message.request_id)
      end
    end,
  })
  local init_ok, init_err = pcall(panel.Init, panel)
  if not init_ok then
    return nil, tostring(init_err)
  end
  layout_and_sync_panel(panel, session)
  return panel
end

---@param parent any?
---@return table?, string?
function Bootstrap.create_leaderboard_panel(parent)
  local factory, err = Bootstrap.create_ui_factory(parent)
  if factory == nil then
    return nil, err
  end
  local session = active_session
  local panel = UiKit.LeaderboardPanel.new(factory)
  local init_ok, init_err = pcall(panel.Init, panel)
  if not init_ok then
    return nil, tostring(init_err)
  end
  if session ~= nil then
    local listener = channel:on_message(function(message)
      if active_session ~= session then
        return
      end
      panel:apply_message(message)
    end)
    if listener ~= nil then
      session.panel_listeners[#session.panel_listeners + 1] = listener
    end
  end
  layout_and_sync_panel(panel, session)
  return panel
end

---@param parent any?
---@return table?, string?
function Bootstrap.create_revive_panel(parent)
  local factory, err = Bootstrap.create_ui_factory(parent)
  if factory == nil then
    return nil, err
  end
  local session = active_session
  ---@type table?
  local panel
  panel = UiKit.RevivePanel.new(factory, {
    on_revive = function(mode)
      if session == nil or active_session ~= session or session.input == nil then
        return
      end
      local ok, _, message = session.input:choose_revive(mode)
      if ok and panel ~= nil and message ~= nil and message.request_id ~= nil then
        panel:begin_revive(mode, message.request_id)
      end
    end,
    on_purchase = function(product)
      if session == nil or active_session ~= session or session.input == nil then
        return
      end
      local ok, _, message = session.input:purchase_request(product)
      if ok and panel ~= nil and message ~= nil and message.request_id ~= nil then
        panel:begin_purchase(product, message.request_id)
      end
    end,
  })
  local init_ok, init_err = pcall(panel.Init, panel)
  if not init_ok then
    return nil, tostring(init_err)
  end
  if session ~= nil then
    local listener = channel:on_message(function(message)
      if active_session ~= session then
        return
      end
      panel:apply_receipt(message)
    end)
    if listener ~= nil then
      session.panel_listeners[#session.panel_listeners + 1] = listener
    end
  end
  layout_and_sync_panel(panel, session)
  return panel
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
function Bootstrap.attach_visual_factory(options)
  local session = active_session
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
  session.visual_attached = true
  return true
end

return Bootstrap
