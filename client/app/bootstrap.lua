local spoke = require("common.packages.spoke.api")
local Protocol = require("common.protocol.api").Protocol
local UiKit = require("client.ui_kit.api")
local Channel = require("client.app.channel")
local Input = require("client.app.input")
local Projection = require("client.app.projection")
local VisualFeedback = require("client.feedback.api")

-- 静态作用域只执行一次初始化块，随后立即释放闭包引用。
local StaticScope = spoke.Epoch.extend("StaticScope", {
  auto_arm_tick_after_init = false,
  constructor = function(self, initFn)
    if initFn ~= nil and type(initFn) ~= "function" then
      error("StaticScope.new expects a block function", 2)
    end
    self._init_fn = initFn
  end,
  init = function(self, s)
    local initFn = self._init_fn
    self._init_fn = nil
    if initFn ~= nil then
      initFn(s)
    end
    return nil
  end,
})

local Bootstrap = {
  StaticScope = StaticScope,
}

---@class ClientEuiNodeAdapter
---@field _node any
local EuiNodeAdapter = {}
EuiNodeAdapter.__index = EuiNodeAdapter

function EuiNodeAdapter:set_text(text)
  self._node.Text = text
end

function EuiNodeAdapter:set_image(image)
  self._node.Image = image
end

function EuiNodeAdapter:set_color(r, g, b)
  if Color == nil or Color.New == nil then
    return
  end
  self._node.Color = Color.New(r / 255, g / 255, b / 255, 1)
end

function EuiNodeAdapter:set_visible(visible)
  self._node.Visible = visible
end

function EuiNodeAdapter:set_position(x, y)
  self._node.Position = Vector2.New(x, y)
end

function EuiNodeAdapter:set_size(width, height)
  self._node.Size = Vector2.New(width, height)
end

function EuiNodeAdapter:set_font_size(size)
  self._node.FontSize = size
end

---@class ClientEuiButtonAdapter
---@field _node any
local EuiButtonAdapter = {}
EuiButtonAdapter.__index = EuiButtonAdapter

function EuiButtonAdapter:set_text(text)
  self._node.ButtonText = text
end

function EuiButtonAdapter:set_visible(visible)
  self._node.Visible = visible
end

function EuiButtonAdapter:set_disabled(disabled)
  self._node.Disabled = disabled == true
end

function EuiButtonAdapter:set_position(x, y)
  self._node.Position = Vector2.New(x, y)
end

function EuiButtonAdapter:set_size(width, height)
  self._node.Size = Vector2.New(width, height)
end

function EuiButtonAdapter:set_font_size(size)
  self._node.ButtonTextFontSize = size
end

function EuiButtonAdapter:on_click(callback)
  local on_clicked = self._node.OnClicked
  if on_clicked ~= nil and on_clicked.Connect ~= nil then
    return on_clicked:Connect(callback)
  end
  return nil
end

---@class ClientEuiUiFactory
---@field _parent any
local EuiUiFactory = {}
EuiUiFactory.__index = EuiUiFactory

local function wrap_eui_node(node)
  if node == nil then
    return nil
  end
  return setmetatable({ _node = node }, EuiNodeAdapter)
end

local function wrap_eui_button(node)
  if node == nil then
    return nil
  end
  return setmetatable({ _node = node }, EuiButtonAdapter)
end

function EuiUiFactory:create_label(_name)
  local node = World:CreateUnit("EUITextLabel", {
    Parent = self._parent,
    Text = "",
    FontSize = 16,
    Visible = false,
    Position = Vector2.New(0, 0),
    Size = Vector2.New(0, 0),
  })
  return wrap_eui_node(node)
end

function EuiUiFactory:create_image(_name)
  local node = World:CreateUnit("EUIImage", {
    Parent = self._parent,
    Image = "",
    Visible = false,
    Position = Vector2.New(0, 0),
    Size = Vector2.New(0, 0),
  })
  return wrap_eui_node(node)
end

-- 占位世界换算：待实机探针校准，不视为已证实的米与引擎单位换算事实。
local PLACEHOLDER_METERS_TO_UNITS = 1

local function apply_render_mesh(unit, descriptor)
  if unit == nil or unit.SetRenderMeshWithDefaultSkin == nil then
    return false
  end
  local primary = descriptor.mesh_id
  local fallback = descriptor.fallback_mesh_id
  local applied = false
  if type(primary) == "string" and primary ~= "" then
    applied = pcall(unit.SetRenderMeshWithDefaultSkin, unit, primary)
  end
  if not applied and type(fallback) == "string" and fallback ~= "" and fallback ~= primary then
    applied = pcall(unit.SetRenderMeshWithDefaultSkin, unit, fallback)
  end
  return applied
end

local function apply_render_color(unit, color, alpha)
  if unit == nil then
    return
  end
  local rgb = color or { r = 255, g = 255, b = 255 }
  local color3 = Color3.FromRGB(rgb.r, rgb.g, rgb.b)
  local applied = false
  if unit.SetSlotModelColor ~= nil and Enums ~= nil then
    local slot_group = Enums.SkinSlotIndex
    local color_group = Enums.ModelColorIndex
    local slot = slot_group ~= nil and (slot_group.ALL or slot_group.SLOT_1) or nil
    local color_index = color_group ~= nil and (color_group.MODEL_COLOR_1 or 1) or nil
    if slot ~= nil and color_index ~= nil then
      applied = pcall(unit.SetSlotModelColor, unit, slot, color_index, color3)
    end
  end
  if not applied then
    pcall(function()
      unit.ModelColor1 = color3
    end)
  end
  pcall(function()
    unit.ModelAlpha = alpha or 1
    unit.ModelVisible = true
  end)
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
    _last_transforms = {},
  }, WorldRenderHandle)
  local count = sub_unit_count(descriptor)
  for _ = 1, count do
    local values = {
      Position = Vector3.New(0, 0, 0),
      Scale = Vector3.New(1, 1, 1),
      ModelVisible = true,
    }
    if factory._parent ~= nil then
      values.Parent = factory._parent
    end
    local unit = World:CreateUnit("RenderUnit", values)
    if unit ~= nil then
      handle._units[#handle._units + 1] = unit
      handle._last_transforms[#handle._units] = {}
    end
  end
  if #handle._units == 0 then
    return nil
  end
  handle:update(descriptor)
  return handle
end

function WorldRenderHandle:_apply_mesh(descriptor)
  local mesh_id = descriptor.mesh_id
  local fallback_mesh_id = descriptor.fallback_mesh_id
  if mesh_id == self._mesh_id and fallback_mesh_id == self._fallback_mesh_id then
    return
  end
  self._mesh_id = mesh_id
  self._fallback_mesh_id = fallback_mesh_id
  for i = 1, #self._units do
    apply_render_mesh(self._units[i], descriptor)
  end
end

function WorldRenderHandle:_apply_color(descriptor)
  local color = descriptor.color
  local r = color ~= nil and color.r or nil
  local g = color ~= nil and color.g or nil
  local b = color ~= nil and color.b or nil
  local alpha = descriptor.alpha or 1
  if r == self._color_r and g == self._color_g and b == self._color_b and alpha == self._alpha then
    return
  end
  self._color_r = r
  self._color_g = g
  self._color_b = b
  self._alpha = alpha
  for i = 1, #self._units do
    apply_render_color(self._units[i], color, alpha)
  end
end

function WorldRenderHandle:_set_transform(index, unit, x_m, y_m, height_m, scale_x_m, scale_y_m, scale_z_m)
  local cache = self._last_transforms[index]
  if cache.x_m == x_m
    and cache.y_m == y_m
    and cache.height_m == height_m
    and cache.scale_x_m == scale_x_m
    and cache.scale_y_m == scale_y_m
    and cache.scale_z_m == scale_z_m
  then
    return
  end
  cache.x_m = x_m
  cache.y_m = y_m
  cache.height_m = height_m
  cache.scale_x_m = scale_x_m
  cache.scale_y_m = scale_y_m
  cache.scale_z_m = scale_z_m
  local unit_scale = self._factory._meters_to_units
  unit.Position = Vector3.New(x_m * unit_scale, height_m * unit_scale, y_m * unit_scale)
  unit.Scale = Vector3.New(scale_x_m * unit_scale, scale_y_m * unit_scale, scale_z_m * unit_scale)
end

function WorldRenderHandle:update(descriptor)
  self:_apply_mesh(descriptor)
  self:_apply_color(descriptor)
  if descriptor.shape == "trail" or descriptor.shape == "line" then
    local origin_x_m = descriptor.origin_x_m or descriptor.x_m or 0
    local origin_y_m = descriptor.origin_y_m or descriptor.y_m or 0
    local target_x_m = descriptor.target_x_m or origin_x_m
    local target_y_m = descriptor.target_y_m or origin_y_m
    local width_m = descriptor.width_m or descriptor.diameter_m or 0.45
    local height_m = descriptor.height_m or 0.5
    local count = #self._units
    for i = 1, count do
      local ratio = (i - 0.5) / count
      local x_m = origin_x_m + (target_x_m - origin_x_m) * ratio
      local y_m = origin_y_m + (target_y_m - origin_y_m) * ratio
      self:_set_transform(i, self._units[i], x_m, y_m, height_m, width_m, 0.35, width_m)
    end
    return
  end
  local x_m = descriptor.x_m or 0
  local y_m = descriptor.y_m or 0
  local height_m = descriptor.height_m or 0
  local scale_x_m = descriptor.scale_x_m or 1
  local scale_y_m = descriptor.scale_y_m or 1
  local scale_z_m = descriptor.scale_z_m or 1
  for i = 1, #self._units do
    self:_set_transform(i, self._units[i], x_m, y_m, height_m, scale_x_m, scale_y_m, scale_z_m)
  end
end

function WorldRenderHandle:destroy()
  for i = 1, #self._units do
    local unit = self._units[i]
    if unit ~= nil and unit.Destroy ~= nil then
      unit:Destroy()
    end
  end
  self._units = {}
  self._last_transforms = {}
end

---@class ClientWorldRenderFactory
---@field _parent any?
---@field _meters_to_units number
local WorldRenderFactory = {}
WorldRenderFactory.__index = WorldRenderFactory

function WorldRenderFactory.new(options)
  if World == nil or type(World.CreateUnit) ~= "function" or Vector3 == nil or Color3 == nil then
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
    _meters_to_units = meters_to_units,
  }, WorldRenderFactory)
end

function WorldRenderFactory:create(descriptor)
  return WorldRenderHandle.new(self, descriptor)
end

function EuiUiFactory:create_button(_name)
  local node = World:CreateUnit("EUIButton", {
    Parent = self._parent,
    ButtonText = "",
    ButtonTextFontSize = 16,
    Disabled = false,
    Visible = false,
    Position = Vector2.New(0, 0),
    Size = Vector2.New(0, 0),
  })
  return wrap_eui_button(node)
end

---@return any?
local function resolve_eui_manager()
  if game == nil then
    return nil
  end
  ---@type any
  local players = game:GetService("Players")
  if players == nil then
    return nil
  end
  ---@type any
  local local_player = players.LocalPlayer
  if local_player == nil then
    return nil
  end
  ---@type any
  local player_gui = local_player.PlayerGui
  if player_gui == nil then
    return nil
  end
  return player_gui.EuiManager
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
---@field connections ClientBootstrapConnection[]
---@field projection ClientProjection?
---@field input ClientInput?
---@field projection_listener ClientMessageListener?
---@field visual_model table?
---@field visual_renderer table?
---@field panel_listeners ClientMessageListener[]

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
local active_session = nil

---@param session ClientBootstrapSession
local function disconnect_all(session)
  local connections = session.connections
  for i = #connections, 1, -1 do
    local connection = connections[i]
    if connection ~= nil then
      connection:Disconnect()
    end
  end
  session.connections = {}
end

-- 客户端编排初始化入口：幂等建立全部服务端下行通道订阅。
---@param options table?
---@return boolean, string?
function Bootstrap.init(options)
  if active_session ~= nil then
    return true
  end
  if game == nil or RemoteEvent == nil then
    return false, "host_unavailable"
  end
  ---@type ClientBootstrapRemoteEvent?
  local command_remote = RemoteEvent.New(Protocol.CHANNELS.COMMAND)
  if command_remote == nil then
    return false, "remote_event_unavailable"
  end

  local local_account_id = nil
  local visual_config = nil
  if type(options) == "table" then
    local_account_id = options.local_account_id
    visual_config = options.visual_config
  end
  local projection = Projection.new({ local_account_id = local_account_id })
  local visual_model = VisualFeedback.Model.new({ config = visual_config })
  local input = Input.new({
    send = function(message)
      return Bootstrap.send(message)
    end,
  })

  ---@type ClientBootstrapSession
  local session = {
    command_remote = command_remote,
    connections = {},
    projection = projection,
    input = input,
    visual_model = visual_model,
    panel_listeners = {},
  }
  for i = 1, #SERVER_TO_CLIENT_CHANNELS do
    local channel_name = SERVER_TO_CLIENT_CHANNELS[i]
    ---@type ClientBootstrapRemoteEvent?
    local remote = RemoteEvent.New(channel_name)
    if remote == nil or remote.OnClientEvent == nil then
      disconnect_all(session)
      return false, "remote_event_unavailable"
    end
    local connection = remote.OnClientEvent:Connect(function(payload)
      if active_session ~= session then
        return
      end
      channel:receive_wire(payload, channel_name)
    end)
    session.connections[#session.connections + 1] = connection
  end

  local projection_listener, listener_error = channel:on_message(function(message)
    if active_session ~= session then
      return
    end
    projection:receive_message(message)
    if session.visual_model ~= nil then
      session.visual_model:receive_message(message)
      if session.visual_renderer ~= nil then
        session.visual_renderer:sync(session.visual_model:descriptors())
      end
    end
  end)
  if projection_listener == nil then
    disconnect_all(session)
    return false, listener_error
  end
  session.projection_listener = projection_listener

  active_session = session
  return true
end

-- 客户端编排释放入口：幂等断开网络订阅并清空消息通道监听器。
---@return boolean
function Bootstrap.dispose()
  local session = active_session
  active_session = nil
  if session ~= nil then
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
    if session.visual_renderer ~= nil then
      session.visual_renderer:dispose()
    end
    session.command_remote = nil
    session.projection = nil
    session.input = nil
    session.projection_listener = nil
    session.visual_model = nil
    session.visual_renderer = nil
  end
  channel:dispose()
  channel = Channel.new()
  return true
end

---@return ClientProjection?
function Bootstrap.projection()
  local session = active_session
  if session == nil then
    return nil
  end
  return session.projection
end

---@return ClientInput?
function Bootstrap.input()
  local session = active_session
  if session == nil then
    return nil
  end
  return session.input
end

---@return table?
function Bootstrap.visual_model()
  local session = active_session
  if session == nil then
    return nil
  end
  return session.visual_model
end

---@param delta_seconds number
---@return boolean
function Bootstrap.advance(delta_seconds)
  local session = active_session
  if session == nil or session.projection == nil or session.input == nil then
    return false
  end
  session.projection:advance(delta_seconds)
  session.input:advance(delta_seconds)
  return true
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

-- 生产 EggyUI 普通控件创建入口只留在宿主适配层；面板只接收节点适配器。
---@param parent any?
---@return table?, string?
function Bootstrap.create_ui_factory(parent)
  if game == nil or World == nil or Vector2 == nil then
    return nil, "ui_unavailable"
  end
  local root = parent
  if root == nil then
    local eui_manager = resolve_eui_manager()
    if eui_manager == nil then
      return nil, "eui_manager_unavailable"
    end
    root = eui_manager:GetRootNode()
    if root == nil then
      return nil, "ui_root_unavailable"
    end
  end
  return setmetatable({ _parent = root }, EuiUiFactory)
end

---@param panel table
---@param session ClientBootstrapSession?
local function layout_and_sync_panel(panel, session)
  local eui_manager = resolve_eui_manager()
  if eui_manager ~= nil and eui_manager.GetDeviceResolution ~= nil then
    local resolution = eui_manager:GetDeviceResolution()
    if resolution ~= nil then
      panel:Relayout(resolution.x, resolution.y)
    end
  end
  if session ~= nil and session.projection ~= nil then
    panel:Update(session.projection:view())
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
  panel:Init()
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
  panel:Init()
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
  panel:Init()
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
  panel:Init()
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

-- 绑定视觉反馈渲染器：可注入离线假工厂，缺省由宿主适配工厂创建 RenderUnit。
---@param options table?
---@return table?, string?
function Bootstrap.create_visual_renderer(options)
  local session = active_session
  if session == nil or session.visual_model == nil then
    return nil, "not_initialized"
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
  if type(factory.create) ~= "function" then
    return nil, "invalid_visual_factory"
  end
  if session.visual_renderer ~= nil then
    session.visual_renderer:dispose()
  end
  local renderer = VisualFeedback.Renderer.new(factory)
  session.visual_renderer = renderer
  renderer:sync(session.visual_model:descriptors())
  return renderer
end

return Bootstrap
