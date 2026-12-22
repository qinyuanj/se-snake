-- 会话型战场深视图：统一投影、相机与两条渲染流，宿主仅注入渲染工厂。
local Protocol = require("common.arena_messages.api").Protocol
local Appearance = require("client.arena_view.appearance")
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
---@return ClientArenaView?, string?
function ArenaView.new(options)
  options = options or {}
  local appearance = Appearance.new(options.config)
  local self = setmetatable({
    _projection = Projection.new(options),
    _entity_model = EntityModel.new({ appearance = appearance }),
    _visual_model = Model.new({ appearance = appearance }),
    _entity_renderer = nil,
    _visual_renderer = nil,
    _factory = nil,
    _disposed = false,
  }, ArenaView)
  if options.factory ~= nil then
    local attached, attach_error = self:attach_factory(options.factory)
    if not attached then
      return nil, attach_error
    end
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

local function finish_snapshot(self, accepted, error_code, normalized)
  if not accepted then
    return false, error_code
  end
  self._visual_model:apply_snapshot(normalized)
  self:_sync_visual()
  self:_sync_entities()
  return true
end

local function finish_event(self, events)
  self._visual_model:apply_events(events)
  self:_sync_visual()
  return false
end

---@param message table
---@return boolean, string?
function ArenaView:receive_message(message)
  if type(message) == "table" and message.type == Protocol.MESSAGE_TYPES.EVENT then
    local normalized, error_code = Protocol.validate_message(message)
    if normalized == nil then
      return false, error_code
    end
    return finish_event(self, normalized.events)
  end
  return finish_snapshot(self, self._projection:receive_message(message))
end

-- 内部调用约定：仅供 client.gate Channel:receive_wire 已解码归一化的消息复用；外部纯数据必须走 receive_message。
---@param message table
---@return boolean, string?
function ArenaView:receive_channel_message(message)
  if type(message) == "table" and message.type == Protocol.MESSAGE_TYPES.EVENT then
    return finish_event(self, message.events)
  end
  return finish_snapshot(self, self._projection:receive_normalized_message(message))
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

---@param factory table
---@return boolean, string?
function ArenaView:attach_factory(factory)
  if type(factory) ~= "table" or type(factory.create) ~= "function" then
    return false, "invalid_visual_factory"
  end
  if self._disposed then
    return false, "disposed"
  end
  if self._factory ~= nil and self._factory ~= factory then
    return false, "factory_already_attached"
  end
  if self._factory == nil then
    self._entity_renderer = Renderer.new(factory)
    self._visual_renderer = Renderer.new(factory)
    self._factory = factory
  end
  self:_sync_visual()
  self:_sync_entities()
  return true
end

---@return boolean, string?
function ArenaView:dispose()
  if self._disposed and self._entity_renderer == nil and self._visual_renderer == nil then
    return true
  end
  self._disposed = true
  local all_disposed = true
  if self._entity_renderer ~= nil then
    local ok, disposed = pcall(self._entity_renderer.dispose, self._entity_renderer)
    if ok and disposed then
      self._entity_renderer = nil
    else
      all_disposed = false
    end
  end
  if self._visual_renderer ~= nil then
    local ok, disposed = pcall(self._visual_renderer.dispose, self._visual_renderer)
    if ok and disposed then
      self._visual_renderer = nil
    else
      all_disposed = false
    end
  end
  if not all_disposed then
    return false, "render_dispose_failed"
  end
  self._factory = nil
  return true
end

return ArenaView
