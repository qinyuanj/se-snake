-- 离线 UI 节点工厂替身：记录节点创建与原地字段更新，供 HUD 面板接缝测试使用。
local FakeNode = {}
FakeNode.__index = FakeNode

local function new_node(kind, name, position, size)
  return setmetatable({
    kind = kind,
    name = name,
    Text = "",
    ButtonText = "",
    Image = "",
    Visible = false,
    Disabled = false,
    FontSize = 0,
    ButtonTextFontSize = 0,
    Position = position,
    Size = size,
    Color = { r = 0, g = 0, b = 0 },
    set_text_calls = 0,
    set_image_calls = 0,
    set_color_calls = 0,
    set_visible_calls = 0,
    set_disabled_calls = 0,
    set_position_calls = 0,
    set_size_calls = 0,
    set_font_size_calls = 0,
    _on_click = nil,
  }, FakeNode)
end

function FakeNode:set_text(text)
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

function FakeNode:set_visible(visible)
  self.Visible = visible
  self.set_visible_calls = self.set_visible_calls + 1
end

function FakeNode:set_disabled(disabled)
  self.Disabled = disabled == true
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
  self.set_size_calls = self.set_size_calls + 1
end

function FakeNode:set_font_size(size)
  self.FontSize = size
  if self.kind == "EUIButton" then
    self.ButtonTextFontSize = size
  end
  self.set_font_size_calls = self.set_font_size_calls + 1
end

function FakeNode:on_click(callback)
  self._on_click = callback
end

function FakeNode:simulate_click()
  if self.Disabled or not self.Visible then
    return false
  end
  if self._on_click ~= nil then
    self._on_click()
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
  }, FakeUiFactory)
end

function FakeUiFactory:_create(kind, name)
  local node = new_node(kind, name, { x = 0, y = 0 }, { width = 0, height = 0 })
  self.create_count = self.create_count + 1
  self.nodes[name] = node
  self.order[#self.order + 1] = node
  return node
end

function FakeUiFactory:create_label(name)
  return self:_create("EUITextLabel", name)
end

function FakeUiFactory:create_image(name)
  return self:_create("EUIImage", name)
end

function FakeUiFactory:create_button(name)
  return self:_create("EUIButton", name)
end

return FakeUiFactory
