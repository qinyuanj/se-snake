-- 渲染同步器：把模型产出的渲染描述差分到注入的宿主工厂，不直接接触任何引擎全局。
---@class ClientVisualRenderer
---@field _factory table
---@field _handles table<integer, table>
---@field _generation integer
---@field _active_count integer
local Renderer = {}
Renderer.__index = Renderer

---@param factory table
---@return ClientVisualRenderer
function Renderer.new(factory)
  if type(factory) ~= "table" or type(factory.create) ~= "function" then
    error("Visual Renderer.new 需要实现 create(descriptor) 的渲染工厂", 2)
  end
  return setmetatable({
    _factory = factory,
    _handles = {},
    _generation = 0,
    _active_count = 0,
  }, Renderer)
end

---@param descriptors table
---@return integer
function Renderer:sync(descriptors)
  self._generation = self._generation + 1
  local generation = self._generation
  local handles = self._handles
  local count = type(descriptors) == "table" and #descriptors or 0
  for i = 1, count do
    local descriptor = descriptors[i]
    local id = descriptor.id
    local slot = handles[id]
    if slot == nil then
      local handle = self._factory:create(descriptor)
      if handle ~= nil then
        handles[id] = { handle = handle, generation = generation }
        self._active_count = self._active_count + 1
      end
    else
      slot.generation = generation
      slot.handle:update(descriptor)
    end
  end

  local key = next(handles)
  while key ~= nil do
    local next_key = next(handles, key)
    local slot = handles[key]
    if slot.generation ~= generation then
      handles[key] = nil
      self._active_count = self._active_count - 1
      slot.handle:destroy()
    end
    key = next_key
  end
  return self._active_count
end

function Renderer:dispose()
  local handles = self._handles
  for _, slot in pairs(handles) do
    slot.handle:destroy()
  end
  self._handles = {}
  self._active_count = 0
  return true
end

---@return integer
function Renderer:active_count()
  return self._active_count
end

return Renderer
