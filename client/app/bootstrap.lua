local spoke = require("common.packages.spoke.api")
local Protocol = require("common.protocol.api").Protocol
local UiKit = require("client.ui_kit.api")
local Channel = require("client.app.channel")
local Input = require("client.app.input")
local Projection = require("client.app.projection")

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
  if type(options) == "table" then
    local_account_id = options.local_account_id
  end
  local projection = Projection.new({ local_account_id = local_account_id })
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
    session.command_remote = nil
    session.projection = nil
    session.input = nil
    session.projection_listener = nil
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

return Bootstrap
