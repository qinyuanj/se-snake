-- 会话型战场深视图：统一投影、相机、外观解析与两条独立渲染流，宿主仅注入渲染工厂。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local VC = require("client.arena_view.visual_config")
local Projection = require("client.arena_view.projection")
local EffectsModel = require("client.arena_view.effects_model")

local Config, freeze = Kernel.Config, Kernel.freeze
local EntityModel, VisualModel = EffectsModel.EntityModel, EffectsModel.VisualModel
local FALLBACK_SHAPE, FB_COLOR, EMPTY = "sphere", VC.FALLBACK_COLOR, {}
local RO_PREFIX = "视觉反馈只读视图，禁止修改字段: "

local function valid_resource(value)
  return type(value) == "string" and value ~= "" and value or nil
end

local function copy_color(color, fallback)
  local src = type(color) == "table" and color or fallback
  return freeze({ r = src.r, g = src.g, b = src.b }, RO_PREFIX, true)
end

local function pick_section(config, l, u, fb)
  local v = fb
  if config ~= nil and config[l] ~= nil then v = config[l] end
  if config ~= nil and config[l] == nil and config[u] ~= nil then v = config[u] end
  return type(v) == "table" and v or EMPTY
end

local function destroy_handle(handles, key, slot)
  local ok, destroyed = pcall(slot.handle.destroy, slot.handle)
  if ok and destroyed ~= false then
    handles[key] = nil
    return true
  end
  return false
end

---@alias AppA { _colors: table<integer, table>, _fallback_color: table, _shapes: table<string, table>, _cache: table }
---@alias AppB { _models: table<string, string>, _effects: table<string, string>, _audio: table<string, string> }
---@class ClientVisualAppearance: AppA, AppB
---@field _icons table<string, string>
local Appearance = {}
Appearance.__index = Appearance

function Appearance.new(cfg)
  local p, colors = pick_section, {}
  local palette = p(cfg, "palette", "PALETTE", VC.PALETTE)
  for i = 1, #palette do
    local e = palette[i]
    if e ~= nil and e.index ~= nil and type(e.rgb) == "table" then colors[e.index] = copy_color(e.rgb, FB_COLOR) end
  end
  return setmetatable({
    _colors = colors, _fallback_color = copy_color(FB_COLOR, FB_COLOR), _cache = {},
    _shapes = p(cfg, "shapes", "SHAPES", VC.SHAPES), _models = p(cfg, "models", "MODELS", VC.MODELS),
    _effects = p(cfg, "effects", "EFFECTS", VC.EFFECTS), _audio = p(cfg, "audio", "AUDIO", VC.AUDIO),
    _icons = p(cfg, "icons", "ICONS", VC.ICONS),
  }, Appearance)
end

function Appearance:color(color_index)
  return self._colors[color_index] or self._fallback_color
end

function Appearance:resolve(key)
  local app_key = key == "DisguiseMine" and Config.SKILLS.DisguiseMine.DISGUISE_AS or key
  local cached = self._cache[app_key]
  if cached ~= nil then return cached end
  local def = VC.APPEARANCE[app_key] or EMPTY
  local shape = def.shape or FALLBACK_SHAPE
  local se, fs = self._shapes[shape], VC.SHAPES[FALLBACK_SHAPE]
  local placeholder = valid_resource(se and se.mesh) or valid_resource(fs and fs.mesh) or ""
  local model_id, d = valid_resource(self._models[app_key]), def.diameter_m or 1
  local resolved = freeze({
    appearance_key = app_key, shape = shape, model_id = model_id,
    mesh_id = model_id or placeholder, fallback_mesh_id = placeholder, using_fallback = model_id == nil,
    effect_id = valid_resource(self._effects[app_key]), audio_id = valid_resource(self._audio[app_key]),
    icon_id = valid_resource(self._icons[app_key]) or VC.FALLBACK_ICON,
    color = copy_color(def.color, FB_COLOR), alpha = def.alpha or 1,
    tint_color = def.tint_color == true, material_key = def.material_key or "solid", skin_mode = "default",
    diameter_m = d, center_height_m = def.center_height_m or d / 2, ground_m = def.ground_m or 0,
  }, RO_PREFIX, true)
  self._cache[app_key] = resolved
  return resolved
end

---@class ClientVisualRenderer: { _factory: table, _handles: table<integer, table>, _generation: integer }
local Renderer = {}
Renderer.__index = Renderer

function Renderer.new(factory)
  if type(factory) ~= "table" or type(factory.create) ~= "function" then
    error("Visual Renderer.new 需要实现 create(descriptor) 的渲染工厂", 2)
  end
  return setmetatable({ _factory = factory, _handles = {}, _generation = 0 }, Renderer)
end

function Renderer:sync(descriptors)
  self._generation = self._generation + 1
  local gen, handles = self._generation, self._handles
  for i = 1, type(descriptors) == "table" and #descriptors or 0 do
    local d = descriptors[i]
    local slot = handles[d.id]
    if slot == nil then
      local handle = self._factory:create(d)
      if handle ~= nil then handles[d.id] = { handle = handle, generation = gen } end
    else
      slot.generation = gen
      slot.handle:update(d)
    end
  end
  local key = next(handles)
  while key ~= nil do
    local next_key, slot = next(handles, key), handles[key]
    if slot.generation ~= gen then destroy_handle(handles, key, slot) end
    key = next_key
  end
end

function Renderer:dispose()
  local handles, all_destroyed = self._handles, true
  for key, slot in pairs(handles) do
    if not destroy_handle(handles, key, slot) then all_destroyed = false end
  end
  return all_destroyed
end

local function sync_streams(self, sync_visual, sync_entity)
  if sync_visual and self._visual_renderer ~= nil then
    pcall(self._visual_renderer.sync, self._visual_renderer, self._visual_model:descriptors())
  end
  if sync_entity and self._entity_renderer ~= nil then
    pcall(self._entity_renderer.sync, self._entity_renderer, self._entity_model:sync(self._projection:view()))
  end
end

local function handle_message(self, message, validate)
  if type(message) == "table" and message.type == Protocol.MESSAGE_TYPES.EVENT then
    local events = message.events
    if validate then
      local normalized, err = Protocol.validate_message(message)
      if normalized == nil then return false, err end
      events = normalized.events
    end
    self._visual_model:apply_events(events)
    sync_streams(self, true, false)
    return false
  end
  local recv = validate and self._projection.receive_message or self._projection.receive_normalized_message
  local accepted, err, normalized = recv(self._projection, message)
  if not accepted then return false, err end
  self._visual_model:apply_snapshot(normalized)
  sync_streams(self, true, true)
  return true
end

local function dispose_renderer(renderer)
  if renderer == nil then return nil, true end
  local ok, disposed = pcall(renderer.dispose, renderer)
  if ok and disposed then return nil, true end
  return renderer, false
end

---@alias VCore { _projection: ClientArenaProjection, _entity_model: ClientEntityModel, _factory: table? }
---@alias VRend { _visual_model: ClientVisualModel, _entity_renderer: ClientVisualRenderer?, _disposed: boolean }
---@class ClientArenaView: VCore, VRend
---@field _visual_renderer ClientVisualRenderer?
local ArenaView = {}
ArenaView.__index = ArenaView

---@param options table?
---@return ClientArenaView?, string?
function ArenaView.new(options)
  options = options or {}
  local app = Appearance.new(options.config)
  local self = setmetatable({
    _projection = Projection.new(options), _entity_model = EntityModel.new({ appearance = app }),
    _visual_model = VisualModel.new({ appearance = app }), _disposed = false,
  }, ArenaView)
  if options.factory ~= nil then
    local attached, err = self:attach_factory(options.factory)
    if not attached then return nil, err end
  end
  return self
end

---@param message table
---@return boolean, string?
function ArenaView:receive_message(message)
  return handle_message(self, message, true)
end

-- 内部调用约定：仅供 client.gate Channel:receive_wire 已解码归一化的消息复用；外部纯数据必须走 receive_message。
---@param message table
---@return boolean, string?
function ArenaView:receive_channel_message(message)
  return handle_message(self, message, false)
end

---@param delta_seconds number
---@return table
function ArenaView:advance(delta_seconds)
  self._projection:advance(delta_seconds)
  sync_streams(self, false, true)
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
  if type(factory) ~= "table" or type(factory.create) ~= "function" then return false, "invalid_visual_factory" end
  if self._disposed then return false, "disposed" end
  if self._factory ~= nil and self._factory ~= factory then return false, "factory_already_attached" end
  if self._factory == nil then
    self._entity_renderer, self._visual_renderer, self._factory = Renderer.new(factory), Renderer.new(factory), factory
  end
  sync_streams(self, true, true)
  return true
end

---@return boolean, string?
function ArenaView:dispose()
  if self._disposed and self._entity_renderer == nil and self._visual_renderer == nil then return true end
  self._disposed = true
  local entity_ok, visual_ok
  self._entity_renderer, entity_ok = dispose_renderer(self._entity_renderer)
  self._visual_renderer, visual_ok = dispose_renderer(self._visual_renderer)
  if not entity_ok or not visual_ok then return false, "render_dispose_failed" end
  self._factory = nil
  return true
end

return ArenaView
