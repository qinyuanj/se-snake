-- 离线 UI 节点工厂替身：支持父子嵌套、九宫格钳制、触控状态与左下角坐标换算。
local Signal = require("tests.support.fake_services").Signal

local function rgba_table(rgba) return { r = rgba[1], g = rgba[2], b = rgba[3], a = rgba[4] or 255 } end

local function safe_stretch(stretch, width, height)
  if type(stretch) ~= "table" then return nil end
  local max_v, max_h = math.max(0, math.floor(height * 0.4)), math.max(0, math.floor(width * 0.4))
  return {
    top = math.min(stretch.top or 0, max_v), bottom = math.min(stretch.bottom or 0, max_v),
    left = math.min(stretch.left or 0, max_h), right = math.min(stretch.right or 0, max_h),
  }
end

local function label_proxy(method, field, button_field, counter, require_table)
  return function(self, value)
    if self._label ~= nil then
      self._label[method](self._label, value)
      self[counter] = self[counter] + 1
      return
    end
    if require_table and type(value) ~= "table" then return end
    self[field] = value
    if button_field ~= nil and self.kind == "EUIButton" then self[button_field] = value end
    self[counter] = self[counter] + 1
  end
end

local function engine_y(n, h) return (n.parent and n.parent.Size.height or h) - n.Position.y - n.Size.height end

local Node = {}
Node.__index = Node

Node.set_text = label_proxy("set_text", "Text", "ButtonText", "set_text_calls", false)
Node.set_font_size = label_proxy("set_font_size", "FontSize", "ButtonTextFontSize", "set_font_size_calls", false)
Node.set_text_color = label_proxy("set_text_color", "TextColor", nil, "set_color_calls", true)

function Node:set_image(image) self.Image = image end

function Node:set_color(r, g, b)
  self.Color.r, self.Color.g, self.Color.b, self.set_color_calls = r, g, b, self.set_color_calls + 1
end

function Node:set_rgba(rgba)
  if type(rgba) ~= "table" then return end
  self.Color, self.set_color_calls = rgba_table(rgba), self.set_color_calls + 1
end

function Node:set_visible(visible)
  self.Visible = visible
  if self._label ~= nil then self._label:set_visible(visible) end
  self.set_visible_calls = self.set_visible_calls + 1
end

function Node:set_disabled(disabled)
  local off = disabled == true
  self.Disabled, self.TouchEnabled, self.set_disabled_calls = off, not off, self.set_disabled_calls + 1
  if self._disable_color ~= nil then
    self.Color = off and self._disable_color or (self._normal_color or self.Color)
  end
end

function Node:set_position(x, y)
  self.Position.x, self.Position.y, self.set_position_calls = x, y, self.set_position_calls + 1
end

function Node:set_size(w, h)
  self.Size.width, self.Size.height, self.set_size_calls = w, h, self.set_size_calls + 1
  if self._raw_stretch ~= nil then self.StretchArea = safe_stretch(self._raw_stretch, w, h) end
  -- 铺满父容器的文字子标签必须跟随按钮尺寸，与宿主 _fill_parent 传播一致。
  if self._label ~= nil then self._label:set_size(w, h) end
end

function Node:on_click(callback)
  self.OnClicked = self.OnClicked or Signal.new()
  self.OnClicked:Connect(callback)
  return true
end

function Node:is_effectively_visible()
  local cur = self
  while cur ~= nil do
    if cur.Visible ~= true or cur.disposed == true then return false end
    cur = cur.parent
  end
  return true
end

function Node:world_rect()
  local x, y, cur = self.Position.x, self.Position.y, self.parent
  while cur ~= nil do x, y, cur = x + cur.Position.x, y + cur.Position.y, cur.parent end
  return { x = x, y = y, w = self.Size.width, h = self.Size.height }
end

function Node:engine_rect(screen_height)
  local ly = engine_y(self, screen_height)
  local wx, wy, cur = self.Position.x, ly, self.parent
  while cur ~= nil do wx, wy, cur = wx + cur.Position.x, wy + engine_y(cur, screen_height), cur.parent end
  return { local_x = self.Position.x, local_y = ly, x = wx, y = wy, w = self.Size.width, h = self.Size.height }
end

function Node:simulate_click()
  if self.Disabled or not self.TouchEnabled or not self:is_effectively_visible() or self.OnClicked == nil then
    return false
  end
  self.OnClicked:Fire()
  return true
end

function Node:FindFirstChild(name) error("HUD 热路径禁止 FindFirstChild: " .. tostring(name), 2) end

local function new_node(factory, kind, name, parent)
  local node = setmetatable({
    _factory = factory, kind = kind, name = name, parent = parent, children = {},
    Text = "", ButtonText = "", Image = "", Visible = false, Disabled = false, TouchEnabled = false,
    SwallowTouchEnabled = false, Opacity = 1.0, LocalZOrder = 0, FontSize = 0, ButtonTextFontSize = 0,
    TextHorizontalAlignment = "left", TextVerticalAlignment = "center", disposed = false,
    Position = { x = 0, y = 0 }, Size = { width = 0, height = 0 },
    Color = { r = 255, g = 255, b = 255, a = 255 }, TextColor = { 255, 255, 255, 255 },
    set_text_calls = 0, set_color_calls = 0, set_visible_calls = 0, set_disabled_calls = 0,
    set_position_calls = 0, set_size_calls = 0, set_font_size_calls = 0,
  }, Node)
  if parent ~= nil then parent.children[#parent.children + 1] = node end
  return node
end

local LABEL_OPTS = {
  text = "Text", color = "TextColor", font_size = "FontSize",
  align_h = "TextHorizontalAlignment", align_v = "TextVerticalAlignment",
}

local Factory = {}
Factory.__index = Factory

function Factory.new()
  return setmetatable({
    create_count = 0, nodes = {}, order = {}, text_nodes = {}, layout_width = 0, layout_height = 0,
  }, Factory)
end

function Factory:set_layout_size(sw, sh) self.layout_width, self.layout_height = sw, sh end

function Factory:_create(kind, name, opts)
  opts = type(opts) == "table" and opts or {}
  local node = new_node(self, kind, name, opts.parent)
  self.create_count, self.nodes[name], self.order[#self.order + 1] = self.create_count + 1, node, node
  if type(opts.z_order) == "number" then node.LocalZOrder = opts.z_order end
  if opts.stretch ~= nil then node._raw_stretch, node.StretchArea = opts.stretch, safe_stretch(opts.stretch, 0, 0) end
  return node, opts
end

function Factory:create_container(name, options) return (self:_create("EUILayout", name, options)) end

function Factory:create_label(name, options)
  local node, opts = self:_create("EUITextLabel", name, options)
  self.text_nodes[#self.text_nodes + 1] = node
  for k, f in pairs(LABEL_OPTS) do
    if opts[k] ~= nil then node[f] = opts[k] end
  end
  return node
end

function Factory:create_image(name, options)
  local node, opts = self:_create("EUIImage", name, options)
  if opts.image ~= nil then node.Image = opts.image end
  if opts.color ~= nil then node:set_rgba(opts.color) end
  if type(opts.opacity) == "number" then node.Opacity = opts.opacity end
  if opts.touch_enabled == true then node.TouchEnabled, node.SwallowTouchEnabled = true, opts.swallow_touch ~= false end
  return node
end

-- 与宿主一致：按钮是「EUIImage 色块 + 子 EUITextLabel」，文字由子标签承载。
function Factory:create_button(name, options)
  local node, opts = self:_create("EUIImage", name, options)
  local img = opts.image or "official://image/11081"
  node.Image, node.is_button = img, true
  if opts.color ~= nil then
    node:set_rgba(opts.color)
    node._normal_color = rgba_table(opts.color)
  end
  if opts.disable_color ~= nil then node._disable_color = rgba_table(opts.disable_color) end
  if opts.stretch == nil and img == "official://image/11081" then
    node._raw_stretch = { top = 16, bottom = 16, left = 16, right = 16 }
  end
  local off = opts.disabled == true
  node.Disabled, node.TouchEnabled, node.SwallowTouchEnabled = off, not off, true
  node._label = self:create_label(name .. "_text", {
    parent = node, text = opts.text or "", color = opts.text_color, font_size = opts.font_size,
    align_h = "center", align_v = "center", z_order = opts.z_order,
  })
  return node
end

function Factory:dispose()
  for i = #self.order, 1, -1 do self.order[i].disposed, self.order[i].Visible = true, false end
  self.order, self.nodes, self.text_nodes = {}, {}, {}
  return true
end

return Factory
