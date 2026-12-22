local spoke = require("common.packages.spoke.api")
local Protocol = require("common.arena_messages.api").Protocol
local Kernel = require("common.arena_rules.api")
local UiKit = require("client.arena_panels.api")
local Channel = require("client.gate.channel")
local Input = require("client.gate.input")
local Projection = require("client.gate.projection")
local VisualFeedback = require("client.arena_view.api")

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

---@type ClientBootstrapSession?
local active_session = nil

-- 占位世界换算：待实机探针校准，不视为已证实的米与引擎单位换算事实。
local PLACEHOLDER_METERS_TO_UNITS = 1
local RESOLUTION_POLL_INTERVAL_FRAMES = 30
local ENTER_ROOM_RETRY_INTERVAL_S = 0.6
local MOBILE_MARGIN_BASE = 24
local MOBILE_MIN_MARGIN = 12
local JOYSTICK_SIZE_BASE = 160
local JOYSTICK_MIN_SIZE = 120
local SKILL_BUTTON_SIZE_BASE = 96
local SKILL_BUTTON_MIN_SIZE = 72
local LEADERBOARD_TOGGLE_WIDTH_BASE = 128
local LEADERBOARD_TOGGLE_HEIGHT_BASE = 48
local LEADERBOARD_TOGGLE_TOP_BASE = 160 + 144 + 12
local LEADERBOARD_TOGGLE_MIN_HEIGHT = 36
local LayoutUtil = UiKit.LayoutUtil
local valid_resolution = LayoutUtil.valid_resolution
local round_value = LayoutUtil.round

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

local function apply_adapter_position(adapter)
  local layout = adapter._factory._layout
  local screen_height = layout ~= nil and layout.height or 0
  local y = adapter._logical_y
  if screen_height > 0 then
    y = screen_height - adapter._logical_y - adapter._height
  end
  adapter._node.Position = Vector2.New(adapter._logical_x, y)
end

local function adapter_set_position(self, x, y)
  self._logical_x = x
  self._logical_y = y
  apply_adapter_position(self)
end

local function adapter_set_size(self, width, height)
  self._width = width
  self._height = height
  self._node.Size = Vector2.New(width, height)
  apply_adapter_position(self)
end

---@class ClientEuiNodeAdapter
---@field _factory table
---@field _node any
---@field _logical_x number
---@field _logical_y number
---@field _width number
---@field _height number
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
  self._node.Color = Color.New(r, g, b, 255)
end

function EuiNodeAdapter:set_visible(visible)
  self._node.Visible = visible
end

EuiNodeAdapter.set_position = adapter_set_position
EuiNodeAdapter.set_size = adapter_set_size

function EuiNodeAdapter:set_font_size(size)
  self._node.FontSize = size
end

---@class ClientEuiButtonAdapter
---@field _factory table
---@field _node any
---@field _logical_x number
---@field _logical_y number
---@field _width number
---@field _height number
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

EuiButtonAdapter.set_position = adapter_set_position
EuiButtonAdapter.set_size = adapter_set_size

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
---@field _world any
---@field _layout { width: number, height: number }
---@field _nodes any[]
local EuiUiFactory = {}
EuiUiFactory.__index = EuiUiFactory

local function wrap_eui_node(factory, node)
  if node == nil then
    return nil
  end
  factory._nodes[#factory._nodes + 1] = node
  return setmetatable({
    _factory = factory,
    _node = node,
    _logical_x = 0,
    _logical_y = 0,
    _width = 0,
    _height = 0,
  }, EuiNodeAdapter)
end

local function wrap_eui_button(factory, node)
  if node == nil then
    return nil
  end
  factory._nodes[#factory._nodes + 1] = node
  return setmetatable({
    _factory = factory,
    _node = node,
    _logical_x = 0,
    _logical_y = 0,
    _width = 0,
    _height = 0,
  }, EuiButtonAdapter)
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

function EuiUiFactory:create_label(name)
  local text_color = nil
  if Color ~= nil and Color.New ~= nil then
    text_color = Color.New(255, 255, 255, 255)
  end
  local node = self:_create_unit("EUITextLabel", {
    Name = name,
    Parent = self._parent,
    Anchor = Vector2.New(0, 0),
    Text = "",
    TextColor = text_color,
    FontSize = 16,
    Visible = false,
    Position = Vector2.New(0, 0),
    Size = Vector2.New(0, 0),
  })
  return wrap_eui_node(self, node)
end

function EuiUiFactory:create_image(name)
  -- SE 的 EUIImage 默认按比例解释九宫格边距；本仓配置使用像素值。
  local node = self:_create_unit("EUIImage", {
    Name = name,
    Parent = self._parent,
    Anchor = Vector2.New(0, 0),
    Image = "",
    StretchAreaPercentEnabled = false,
    Visible = false,
    Position = Vector2.New(0, 0),
    Size = Vector2.New(0, 0),
  })
  return wrap_eui_node(self, node)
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
---@field _positions any[]
---@field _scales any[]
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
  }, WorldRenderHandle)
  local count = sub_unit_count(descriptor)
  for _ = 1, count do
    local position = Vector3.New(0, 0, 0)
    local scale = Vector3.New(1, 1, 1)
    local values = {
      Position = position,
      Scale = scale,
      ModelVisible = true,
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
  -- 复用单位初始化时预分配的向量对象，稳态更新只写分量，不再逐帧构造 Vector3。
  local position_vector = self._positions[index]
  position_vector.x = x_m * unit_scale
  position_vector.y = height_m * unit_scale
  position_vector.z = y_m * unit_scale
  unit.Position = position_vector
  local scale_vector = self._scales[index]
  scale_vector.x = scale_x_m * unit_scale
  scale_vector.y = scale_y_m * unit_scale
  scale_vector.z = scale_z_m * unit_scale
  unit.Scale = scale_vector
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
  self._positions = {}
  self._scales = {}
  self._last_transforms = {}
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

function EuiUiFactory:create_button(name)
  local text_color = nil
  if Color ~= nil and Color.New ~= nil then
    text_color = Color.New(28, 32, 44, 255)
  end
  local node = self:_create_unit("EUIButton", {
    Name = name,
    Parent = self._parent,
    Anchor = Vector2.New(0, 0),
    ButtonText = "",
    ButtonTextFontSize = 16,
    ButtonTextColor = text_color,
    Disabled = false,
    TouchEnabled = true,
    Visible = false,
    Position = Vector2.New(0, 0),
    Size = Vector2.New(0, 0),
  })
  return wrap_eui_button(self, node)
end

---@return any?
local function resolve_eui_manager()
  local players = get_game_service("Players")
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

---@return string?
local function resolve_local_account_id()
  local players = get_game_service("Players")
  if players == nil then
    return nil
  end
  local local_player = players.LocalPlayer
  if local_player == nil or local_player.UserId == nil then
    return nil
  end
  local account_id = tostring(local_player.UserId)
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
  if session.projection == nil or Vector3 == nil or type(Vector3.New) ~= "function" then
    return false
  end
  local camera_unit = resolve_current_camera()
  if camera_unit == nil then
    return false
  end
  local view = session.projection:view()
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
  local vectors = session.camera_vectors
  if vectors == nil then
    vectors = {
      focus = Vector3.New(0, 0, 0),
      position = Vector3.New(0, 0, 0),
      direction = Vector3.New(0, 0, 0),
      up = Vector3.New(0, 1, 0),
    }
    session.camera_vectors = vectors
  end
  local focus = vectors.focus
  focus.x = focus_x
  focus.y = 0
  focus.z = focus_z
  local position_x = focus_x
  local position_y = vertical
  local position_z = focus_z + horizontal
  local position = vectors.position
  position.x = position_x
  position.y = position_y
  position.z = position_z
  local direction = vectors.direction
  direction.x = focus_x - position_x
  direction.y = -position_y
  direction.z = focus_z - position_z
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
  end
end

---@param session ClientBootstrapSession
local function sync_world_entities(session)
  if session.entity_model == nil or session.projection == nil then
    return false
  end
  local descriptors = session.entity_model:sync(session.projection:view())
  if session.entity_renderer ~= nil then
    session.entity_renderer:sync(descriptors)
  end
  return true
end

---@param session ClientBootstrapSession
local function sync_visible_panels(session)
  if session.projection == nil then
    return
  end
  local view = session.projection:view()
  if session.hud_panel ~= nil then
    session.hud_panel:Update(view)
  end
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
  if session.leaderboard_panel ~= nil then
    local leaderboard_visible = session.leaderboard_visible == true
      and not color_visible
      and not revive_visible
    session.leaderboard_panel:set_visible(leaderboard_visible)
  end
  if session.leaderboard_toggle ~= nil then
    local toggle_visible = not color_visible and not revive_visible
    session.leaderboard_toggle:set_visible(toggle_visible)
    session.leaderboard_toggle:set_text(
      session.leaderboard_visible == true and "关闭榜单" or "榜单"
    )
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
  local scale = math.min(screen_width / 1920, screen_height / 1080)
  local margin = round_value(MOBILE_MARGIN_BASE * scale)
  if margin < MOBILE_MIN_MARGIN then
    margin = MOBILE_MIN_MARGIN
  end
  local joystick_size = round_value(JOYSTICK_SIZE_BASE * scale)
  if joystick_size < JOYSTICK_MIN_SIZE then
    joystick_size = JOYSTICK_MIN_SIZE
  end
  local skill_size = round_value(SKILL_BUTTON_SIZE_BASE * scale)
  if skill_size < SKILL_BUTTON_MIN_SIZE then
    skill_size = SKILL_BUTTON_MIN_SIZE
  end
  if session.joystick ~= nil then
    session.joystick.Position = Vector2.New(margin, margin)
    session.joystick.Size = Vector2.New(joystick_size, joystick_size)
  end
  if session.skill_button ~= nil then
    session.skill_button:set_position(
      screen_width - margin - skill_size,
      screen_height - margin - skill_size
    )
    session.skill_button:set_size(skill_size, skill_size)
  end
  if session.leaderboard_toggle ~= nil then
    local toggle_width = round_value(LEADERBOARD_TOGGLE_WIDTH_BASE * scale)
    if toggle_width < 1 then
      toggle_width = 1
    end
    local toggle_height = round_value(LEADERBOARD_TOGGLE_HEIGHT_BASE * scale)
    if toggle_height < LEADERBOARD_TOGGLE_MIN_HEIGHT then
      toggle_height = LEADERBOARD_TOGGLE_MIN_HEIGHT
    end
    local toggle_top = margin + round_value(LEADERBOARD_TOGGLE_TOP_BASE * scale)
    session.leaderboard_toggle:set_position(screen_width - margin - toggle_width, toggle_top)
    session.leaderboard_toggle:set_size(toggle_width, toggle_height)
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
  local ok, joystick = pcall(world.CreateUnit, world, "EUIJoystick", {
    Parent = root,
    Name = "joystick_move",
    Position = Vector2.New(MOBILE_MIN_MARGIN, MOBILE_MIN_MARGIN),
    Size = Vector2.New(JOYSTICK_MIN_SIZE, JOYSTICK_MIN_SIZE),
    Enabled = true,
  })
  if not ok or joystick == nil then
    return nil
  end
  joystick.Enabled = true
  if joystick.OnValueChanged ~= nil and joystick.OnValueChanged.Connect ~= nil then
    local connection = joystick.OnValueChanged:Connect(function(angle, distance)
      if active_session ~= session or session.input == nil then
        return
      end
      if type(angle) ~= "number" or type(distance) ~= "number" then
        return
      end
      local radians = angle * math.pi / 180
      session.input:set_direction(math.sin(radians) * distance, math.cos(radians) * distance)
    end)
    if connection ~= nil then
      session.connections[#session.connections + 1] = connection
    end
  end
  session.joystick = joystick
  session.mobile_nodes[#session.mobile_nodes + 1] = joystick
  return joystick
end

---@param session ClientBootstrapSession
---@return table?
local function create_skill_button(session)
  local factory = Bootstrap.create_ui_factory(nil)
  if factory == nil then
    return nil
  end
  local button = factory:create_button("btn_cast_skill")
  if button == nil then
    return nil
  end
  button:set_text("释放技能")
  button:set_font_size(20)
  button:set_disabled(true)
  button:set_visible(true)
  button:on_click(function()
    if active_session ~= session or session.input == nil or session.held_skill == nil then
      return
    end
    session.input:cast_skill(session.held_skill)
  end)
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
  local button = factory:create_button("btn_toggle_leaderboard")
  if button == nil then
    return nil
  end
  button:set_text("榜单")
  button:set_font_size(18)
  button:set_disabled(false)
  button:set_visible(false)
  button:on_click(function()
    if active_session ~= session then
      return
    end
    session.leaderboard_visible = not session.leaderboard_visible
    sync_visible_panels(session)
  end)
  session.leaderboard_toggle = button
  relayout_mobile_controls(session, session.ui_layout.width, session.ui_layout.height)
  return button
end

---@param session ClientBootstrapSession
local function auto_mount_session(session)
  local ok, panel = pcall(Bootstrap.create_leaderboard_panel)
  if ok and panel ~= nil then
    session.leaderboard_panel = panel
  end
  ok, panel = pcall(Bootstrap.create_hud)
  if ok and panel ~= nil then
    session.hud_panel = panel
  end
  ok, panel = pcall(Bootstrap.create_color_panel)
  if ok and panel ~= nil then
    session.color_panel = panel
  end
  ok, panel = pcall(Bootstrap.create_revive_panel)
  if ok and panel ~= nil then
    session.revive_panel = panel
  end
  local renderer_ok, renderer = pcall(Bootstrap.create_visual_renderer)
  if renderer_ok and renderer ~= nil then
    session.visual_renderer = renderer
  end
  local factory_ok, factory = pcall(Bootstrap.create_visual_factory)
  if factory_ok and factory ~= nil then
    session.entity_model = VisualFeedback.EntityModel.new({ config = session.visual_config })
    session.entity_renderer = VisualFeedback.Renderer.new(factory)
  end
  create_joystick(session)
  create_skill_button(session)
  create_leaderboard_toggle(session)
  relayout_mobile_controls(session, session.ui_layout.width, session.ui_layout.height)
  sync_visible_panels(session)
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
---@field projection ClientProjection?
---@field input ClientInput?
---@field projection_listener ClientMessageListener?
---@field visual_model table?
---@field visual_renderer table?
---@field entity_model table?
---@field entity_renderer table?
---@field visual_config table?
---@field panel_listeners ClientMessageListener[]
---@field local_account_id string?
---@field ui_layout { width: number, height: number }
---@field ui_factories table[]
---@field mobile_nodes any[]
---@field hud_panel table?
---@field color_panel table?
---@field revive_panel table?
---@field leaderboard_panel table?
---@field joystick any?
---@field skill_button table?
---@field leaderboard_toggle table?
---@field held_skill string?
---@field leaderboard_visible boolean
---@field auto_enter_room boolean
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
  if game == nil or type(game.GetService) ~= "function" then
    return false, "host_unavailable"
  end
  if RemoteEvent == nil or type(RemoteEvent.New) ~= "function" then
    return false, "host_unavailable"
  end
  ---@type ClientBootstrapRemoteEvent?
  local command_remote = RemoteEvent.New(Protocol.CHANNELS.COMMAND)
  if command_remote == nil then
    return false, "remote_event_unavailable"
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
    inbound_remotes = {},
    connections = {},
    projection = projection,
    input = input,
    visual_model = visual_model,
    entity_model = nil,
    entity_renderer = nil,
    visual_config = visual_config,
    panel_listeners = {},
    local_account_id = local_account_id,
    ui_layout = { width = 0, height = 0 },
    ui_factories = {},
    mobile_nodes = {},
    hud_panel = nil,
    color_panel = nil,
    revive_panel = nil,
    leaderboard_panel = nil,
    joystick = nil,
    skill_button = nil,
    leaderboard_toggle = nil,
    held_skill = nil,
    leaderboard_visible = false,
    auto_enter_room = auto_mount,
    enter_room_elapsed_s = 0,
    frame_counter = 0,
    camera_vectors = nil,
  }
  for i = 1, #SERVER_TO_CLIENT_CHANNELS do
    local channel_name = SERVER_TO_CLIENT_CHANNELS[i]
    ---@type ClientBootstrapRemoteEvent?
    local remote = RemoteEvent.New(channel_name)
    if remote == nil or remote.OnClientEvent == nil then
      disconnect_all(session)
      return false, "remote_event_unavailable"
    end
    session.inbound_remotes[#session.inbound_remotes + 1] = remote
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
    local accepted = projection:receive_message(message)
    if session.visual_model ~= nil then
      session.visual_model:receive_message(message)
      if session.visual_renderer ~= nil then
        session.visual_renderer:sync(session.visual_model:descriptors())
      end
    end
    sync_world_entities(session)
    if accepted then
      sync_visible_panels(session)
    end
  end)
  if projection_listener == nil then
    disconnect_all(session)
    return false, listener_error
  end
  session.projection_listener = projection_listener

  local run_service = get_game_service("RunService")
  if run_service ~= nil
    and run_service.FrameUpdate ~= nil
    and run_service.FrameUpdate.Connect ~= nil
  then
    local frame_connection = run_service.FrameUpdate:Connect(function(delta_seconds)
      if active_session ~= session then
        return
      end
      if session.projection ~= nil then
        session.projection:advance(delta_seconds)
      end
      if session.input ~= nil then
        session.input:advance(delta_seconds)
      end
      if session.auto_enter_room
        and session.projection ~= nil
        and session.input ~= nil
        and session.projection:view().local_player == nil
      then
        session.enter_room_elapsed_s = session.enter_room_elapsed_s + delta_seconds
        if session.enter_room_elapsed_s >= ENTER_ROOM_RETRY_INTERVAL_S then
          session.enter_room_elapsed_s = 0
          session.input:enter_room()
        end
      end
      sync_world_entities(session)
      sync_camera(session)
      session.frame_counter = session.frame_counter + 1
      if session.frame_counter >= RESOLUTION_POLL_INTERVAL_FRAMES then
        session.frame_counter = 0
        refresh_resolution(session, false)
      end
    end)
    session.connections[#session.connections + 1] = frame_connection
  end

  active_session = session
  refresh_resolution(session, true)
  if auto_mount then
    auto_mount_session(session)
    input:enter_room()
  end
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
    if session.entity_renderer ~= nil then
      session.entity_renderer:dispose()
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
    session.command_remote = nil
    session.inbound_remotes = {}
    session.projection = nil
    session.input = nil
    session.projection_listener = nil
    session.visual_model = nil
    session.visual_renderer = nil
    session.entity_model = nil
    session.entity_renderer = nil
    session.visual_config = nil
    session.hud_panel = nil
    session.color_panel = nil
    session.revive_panel = nil
    session.leaderboard_panel = nil
    session.joystick = nil
    session.skill_button = nil
    session.leaderboard_toggle = nil
    session.held_skill = nil
    session.leaderboard_visible = false
    session.auto_enter_room = false
    session.enter_room_elapsed_s = 0
    session.camera_vectors = nil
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
  sync_world_entities(session)
  sync_camera(session)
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
