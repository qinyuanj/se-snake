-- 会话型战场深视图：统一投影、相机与两条渲染流，宿主仅注入渲染工厂。
local Protocol = require("common.arena_messages.api").Protocol
local Projection = require("client.arena_view.projection")
local EntityModel = require("client.arena_view.entity_model")
local Model = require("client.arena_view.model")
local Renderer = require("client.arena_view.renderer")

---@class ClientArenaView
---@field _projection ClientArenaProjection
---@field _entity_model ClientEntityModel
---@field _visual_model ClientVisualModel
---@field _entity_renderer ClientVisualRenderer?
---@field _visual_renderer ClientVisualRenderer?
---@field _factory table?
---@field _disposed boolean
local ArenaView = {}
ArenaView.__index = ArenaView

---@param options table?
---@return ClientArenaView
function ArenaView.new(options)
  options = options or {}
  local self = setmetatable({
    _projection = Projection.new(options),
    _entity_model = EntityModel.new({ config = options.config }),
    _visual_model = Model.new({ config = options.config }),
    _entity_renderer = nil,
    _visual_renderer = nil,
    _factory = nil,
    _disposed = false,
  }, ArenaView)
  if options.factory ~= nil then
    self:attach_factory(options.factory)
  end
  return self
end

function ArenaView:_sync_entities()
  if self._entity_renderer == nil then
    return
  end
  local descriptors = self._entity_model:sync(self._projection:view())
  pcall(self._entity_renderer.sync, self._entity_renderer, descriptors)
end

function ArenaView:_sync_visual()
  if self._visual_renderer == nil then
    return
  end
  pcall(self._visual_renderer.sync, self._visual_renderer, self._visual_model:descriptors())
end

---@param message table
---@return boolean, string?
function ArenaView:receive_message(message)
  if type(message) == "table" and message.type == Protocol.MESSAGE_TYPES.EVENT then
    self._visual_model:receive_message(message)
    self:_sync_visual()
    return false
  end
  local accepted, error_code = self._projection:receive_message(message)
  if not accepted then
    return false, error_code
  end
  self._visual_model:receive_message(message)
  self:_sync_visual()
  self:_sync_entities()
  return true
end

---@param delta_seconds number
---@return table
function ArenaView:advance(delta_seconds)
  self._projection:advance(delta_seconds)
  self:_sync_entities()
  return self._projection:view()
end

---@return table
function ArenaView:view()
  return self._projection:view()
end

---@param account_id string?
function ArenaView:set_local_account_id(account_id)
  self._projection:set_local_account_id(account_id)
end

function ArenaView:latest_tick()
  return self._projection:latest_tick()
end

function ArenaView:render_tick()
  return self._projection:render_tick()
end

function ArenaView:visual_model()
  return self._visual_model
end

---@param factory table
---@return boolean, string?
function ArenaView:attach_factory(factory)
  if self._disposed then
    return false, "disposed"
  end
  if type(factory) ~= "table" or type(factory.create) ~= "function" then
    return false, "invalid_visual_factory"
  end
  if self._factory ~= factory then
    if self._entity_renderer ~= nil then
      pcall(self._entity_renderer.dispose, self._entity_renderer)
    end
    if self._visual_renderer ~= nil then
      pcall(self._visual_renderer.dispose, self._visual_renderer)
    end
    self._entity_renderer = Renderer.new(factory)
    self._visual_renderer = Renderer.new(factory)
    self._factory = factory
  end
  self:_sync_visual()
  self:_sync_entities()
  return true
end

---@return boolean
function ArenaView:dispose()
  if self._disposed then
    return true
  end
  self._disposed = true
  if self._entity_renderer ~= nil then
    pcall(self._entity_renderer.dispose, self._entity_renderer)
  end
  if self._visual_renderer ~= nil then
    pcall(self._visual_renderer.dispose, self._visual_renderer)
  end
  self._entity_renderer = nil
  self._visual_renderer = nil
  self._factory = nil
  return true
end

return ArenaView
