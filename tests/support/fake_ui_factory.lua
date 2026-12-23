-- 离线 UI 节点工厂替身：支持真实父子嵌套、九宫格钳制、触控状态与引擎左下角坐标换算校验。
local Signal = require("tests.support.fake_services").Signal

local FakeNode = {}
FakeNode.__index = FakeNode

local function safe_stretch(stretch, width, height)
  if type(stretch) ~= "table" then
    return nil
  end
  local max_v = math.max(0, math.floor(height * 0.4))
  local max_h = math.max(0, math.floor(width * 0.4))
  return {
    top = math.min(stretch.top or 0, max_v),
    bottom = math.min(stretch.bottom or 0, max_v),
    left = math.min(stretch.left or 0, max_h),
    right = math.min(stretch.right or 0, max_h),
  }
end

local function new_node(factory, kind, name, parent)
  local node = setmetatable({
    _factory = factory,
    kind = kind,
    name = name,
    parent = parent,
    children = {},
    Text = "",
    ButtonText = "",
    Image = "",
    NormalImage = "",
    PressImage = "",
    DisableImage = "",
    Visible = false,
    Disabled = false,
    TouchEnabled = false,
    SwallowTouchEnabled = false,
    Opacity = 1.0,
    LocalZOrder = 0,
    FontSize = 0,
    ButtonTextFontSize = 0,
    TextHorizontalAlignment = "left",
    TextVerticalAlignment = "center",
    StretchArea = nil,
    _raw_stretch = nil,
    Position = { x = 0, y = 0 },
    Size = { width = 0, height = 0 },
    Color = { r = 255, g = 255, b = 255, a = 255 },
    TextColor = { 255, 255, 255, 255 },
    set_text_calls = 0,
    set_image_calls = 0,
    set_color_calls = 0,
    set_visible_calls = 0,
    set_disabled_calls = 0,
    set_position_calls = 0,
    set_size_calls = 0,
    set_font_size_calls = 0,
    disposed = false,
  }, FakeNode)
  if parent ~= nil then
    parent.children[#parent.children + 1] = node
  end
  return node
end

function FakeNode:set_text(text)
  if self._label ~= nil then
    self._label:set_text(text)
    self.set_text_calls = self.set_text_calls + 1
    return
  end
  self.Text = text
  if self.kind == "EUIButton" then
    self.ButtonText = text
  end
  self.set_text_calls = self.set_text_calls + 1
end

function FakeNode:set_image(image)
  self.Image = image
  self.set_image_calls = self.set_image_calls + 1
end

function FakeNode:set_color(r, g, b)
  self.Color.r = r
  self.Color.g = g
  self.Color.b = b
  self.set_color_calls = self.set_color_calls + 1
end

function FakeNode:set_rgba(rgba)
  if type(rgba) ~= "table" then
    return
  end
  self.Color = {
    r = rgba[1],
    g = rgba[2],
    b = rgba[3],
    a = rgba[4] or 255,
  }
  self.set_color_calls = self.set_color_calls + 1
end

function FakeNode:set_text_color(rgba)
  if self._label ~= nil then
    self._label:set_text_color(rgba)
    self.set_color_calls = self.set_color_calls + 1
    return
  end
  if type(rgba) ~= "table" then
    return
  end
  self.TextColor = rgba
  self.set_color_calls = self.set_color_calls + 1
end

function FakeNode:set_opacity(opacity)
  if type(opacity) == "number" then
    self.Opacity = opacity
  end
end

function FakeNode:set_z_order(z_order)
  if type(z_order) == "number" then
    self.LocalZOrder = z_order
  end
end

function FakeNode:set_stretch(stretch)
  self._raw_stretch = stretch
  self.StretchArea = safe_stretch(stretch, self.Size.width, self.Size.height)
end

function FakeNode:set_visible(visible)
  self.Visible = visible
  if self._label ~= nil then
    self._label:set_visible(visible)
  end
  self.set_visible_calls = self.set_visible_calls + 1
end

function FakeNode:set_disabled(disabled)
  local is_disabled = disabled == true
  self.Disabled = is_disabled
  self.TouchEnabled = not is_disabled
  if self._disable_color ~= nil then
    self.Color = is_disabled and self._disable_color or (self._normal_color or self.Color)
  end
  self.set_disabled_calls = self.set_disabled_calls + 1
end

function FakeNode:set_position(x, y)
  self.Position.x = x
  self.Position.y = y
  self.set_position_calls = self.set_position_calls + 1
end

function FakeNode:set_size(width, height)
  self.Size.width = width
  self.Size.height = height
  if self._raw_stretch ~= nil then
    self.StretchArea = safe_stretch(self._raw_stretch, width, height)
  end
  -- 铺满父容器的文字子标签必须跟随按钮尺寸，与宿主 _fill_parent 传播一致。
  if self._label ~= nil then
    self._label:set_size(width, height)
  end
  self.set_size_calls = self.set_size_calls + 1
end

function FakeNode:set_font_size(size)
  if self._label ~= nil then
    self._label:set_font_size(size)
    self.set_font_size_calls = self.set_font_size_calls + 1
    return
  end
  self.FontSize = size
  if self.kind == "EUIButton" then
    self.ButtonTextFontSize = size
  end
  self.set_font_size_calls = self.set_font_size_calls + 1
end

function FakeNode:on_click(callback)
  if self.OnClicked == nil then self.OnClicked = Signal.new() end
  self.OnClicked:Connect(callback)
  return true
end

function FakeNode:is_effectively_visible()
  local current = self
  while current ~= nil do
    if current.Visible ~= true or current.disposed == true then
      return false
    end
    current = current.parent
  end
  return true
end

---返回该节点相对屏幕左上角的逻辑世界矩形。
function FakeNode:world_rect()
  local x = self.Position.x
  local y = self.Position.y
  local current = self.parent
  while current ~= nil do
    x = x + current.Position.x
    y = y + current.Position.y
    current = current.parent
  end
  return { x = x, y = y, w = self.Size.width, h = self.Size.height }
end

---模拟 bootstrap.lua 换算后的引擎左下原点局部与世界坐标。
function FakeNode:engine_rect(screen_height)
  local local_container_h = self.parent ~= nil and self.parent.Size.height or screen_height
  local local_y = local_container_h - self.Position.y - self.Size.height
  local world_x = self.Position.x
  local world_y = local_y
  local current = self.parent
  while current ~= nil do
    local parent_h = current.parent ~= nil and current.parent.Size.height or screen_height
    world_x = world_x + current.Position.x
    world_y = world_y + (parent_h - current.Position.y - current.Size.height)
    current = current.parent
  end
  return {
    local_x = self.Position.x,
    local_y = local_y,
    x = world_x,
    y = world_y,
    w = self.Size.width,
    h = self.Size.height,
  }
end

function FakeNode:simulate_click()
  if self.Disabled or not self.TouchEnabled or not self:is_effectively_visible() then
    return false
  end
  if self.OnClicked ~= nil then
    self.OnClicked:Fire()
    return true
  end
  return false
end

function FakeNode:FindFirstChild(name)
  error("HUD 热路径禁止 FindFirstChild: " .. tostring(name), 2)
end

local FakeUiFactory = {}
FakeUiFactory.__index = FakeUiFactory

function FakeUiFactory.new()
  return setmetatable({
    create_count = 0,
    nodes = {},
    order = {},
    text_nodes = {},
    layout_width = 0,
    layout_height = 0,
  }, FakeUiFactory)
end

function FakeUiFactory:set_layout_size(sw, sh)
  self.layout_width = sw
  self.layout_height = sh
end

function FakeUiFactory:_create(kind, name, parent)
  local node = new_node(self, kind, name, parent)
  self.create_count = self.create_count + 1
  self.nodes[name] = node
  self.order[#self.order + 1] = node
  return node
end

function FakeUiFactory:create_container(name, options)
  local opts = type(options) == "table" and options or {}
  local node = self:_create("EUILayout", name, opts.parent)
  node.LocalZOrder = opts.z_order or 0
  return node
end

function FakeUiFactory:create_label(name, options)
  local opts = type(options) == "table" and options or {}
  local node = self:_create("EUITextLabel", name, opts.parent)
  self.text_nodes[#self.text_nodes + 1] = node
  if opts.text ~= nil then
    node.Text = opts.text
  end
  if opts.color ~= nil then
    node.TextColor = opts.color
  end
  if opts.font_size ~= nil then
    node.FontSize = opts.font_size
  end
  if opts.align_h ~= nil then
    node.TextHorizontalAlignment = opts.align_h
  end
  if opts.align_v ~= nil then
    node.TextVerticalAlignment = opts.align_v
  end
  if type(opts.z_order) == "number" then
    node.LocalZOrder = opts.z_order
  end
  node.TouchEnabled = false
  node.SwallowTouchEnabled = false
  return node
end

function FakeUiFactory:create_image(name, options)
  local opts = type(options) == "table" and options or {}
  local node = self:_create("EUIImage", name, opts.parent)
  if opts.image ~= nil then
    node.Image = opts.image
  end
  if opts.color ~= nil then
    node:set_rgba(opts.color)
  end
  if type(opts.opacity) == "number" then
    node.Opacity = opts.opacity
  end
  if type(opts.z_order) == "number" then
    node.LocalZOrder = opts.z_order
  end
  if opts.stretch ~= nil then
    node._raw_stretch = opts.stretch
    node.StretchArea = safe_stretch(opts.stretch, 0, 0)
  end
  if opts.touch_enabled == true then
    node.TouchEnabled = true
    node.SwallowTouchEnabled = opts.swallow_touch ~= false
  end
  return node
end

function FakeUiFactory:create_button(name, options)
  local opts = type(options) == "table" and options or {}
  -- 与宿主一致：按钮是「EUIImage 色块 + 子 EUITextLabel」，文字由子标签承载。
  local node = self:_create("EUIImage", name, opts.parent)
  local normal_image = opts.image or "official://image/11081"
  node.Image = normal_image
  node.NormalImage = normal_image
  node.PressImage = opts.press_image or normal_image
  node.DisableImage = opts.disable_image or normal_image
  if opts.color ~= nil then
    node:set_rgba(opts.color)
    node._normal_color = {
      r = opts.color[1],
      g = opts.color[2],
      b = opts.color[3],
      a = opts.color[4] or 255,
    }
  end
  if opts.disable_color ~= nil then
    node._disable_color = {
      r = opts.disable_color[1],
      g = opts.disable_color[2],
      b = opts.disable_color[3],
      a = opts.disable_color[4] or 255,
    }
  end
  if type(opts.z_order) == "number" then
    node.LocalZOrder = opts.z_order
  end
  if opts.stretch ~= nil then
    node._raw_stretch = opts.stretch
    node.StretchArea = safe_stretch(opts.stretch, 0, 0)
  elseif normal_image == "official://image/11081" then
    node._raw_stretch = { top = 16, bottom = 16, left = 16, right = 16 }
  end
  local disabled = opts.disabled == true
  node.Disabled = disabled
  node.TouchEnabled = not disabled
  node.SwallowTouchEnabled = true
  local label = self:create_label(name .. "_text", {
    parent = node,
    text = opts.text or "",
    color = opts.text_color,
    font_size = opts.font_size,
    align_h = "center",
    align_v = "center",
    z_order = opts.z_order,
  })
  node._label = label
  node.is_button = true
  return node
end

function FakeUiFactory:dispose()
  for i = #self.order, 1, -1 do
    self.order[i].disposed = true
    self.order[i].Visible = false
  end
  self.order = {}
  self.nodes = {}
  self.text_nodes = {}
  return true
end

return FakeUiFactory
