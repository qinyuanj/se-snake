-- 基础世界实体视图模型：把投影快照转换为蛇头、蛇节、拾取物与头顶技能的占位描述。
-- 本模块保持零引擎全局；实际 RenderUnit 创建与销毁只发生在 Bootstrap 宿主适配层。
local Kernel = require("common.arena_rules.api")
local Appearance = require("client.arena_view.appearance")
local ReadOnly = require("client.arena_view.read_only")

local Formulas = Kernel.Formulas

local EMPTY = ReadOnly.wrap({})
local HELD_SKILL_CLEARANCE_M = 0.6

---@class ClientEntityModel
---@field _appearance table
---@field _generation integer
---@field _next_id integer
---@field _entries table[]
---@field _descriptors table[]
---@field _descriptor_view table
---@field _heads table<integer, table>
---@field _segments table<integer, table[]>
---@field _held_skills table<integer, table>
---@field _pickups table<integer, table>
local EntityModel = {}
EntityModel.__index = EntityModel

local function copy_appearance(backing, appearance)
  backing.appearance_key = appearance.appearance_key
  backing.shape = appearance.shape
  backing.model_id = appearance.model_id
  backing.mesh_id = appearance.mesh_id
  backing.fallback_mesh_id = appearance.fallback_mesh_id
  backing.using_fallback = appearance.using_fallback
  backing.effect_id = appearance.effect_id
  backing.audio_id = appearance.audio_id
  backing.icon_id = appearance.icon_id
  backing.color = appearance.color
  backing.alpha = appearance.alpha
  backing.material_key = appearance.material_key
  backing.skin_mode = appearance.skin_mode
  backing.diameter_m = appearance.diameter_m
  backing.center_height_m = appearance.center_height_m
  backing.ground_m = appearance.ground_m
end

local function set_sphere_geometry(backing, x_m, y_m, diameter_m, height_m)
  backing.x_m = x_m
  backing.y_m = y_m
  backing.radius_m = diameter_m / 2
  backing.current_radius_m = diameter_m / 2
  backing.height_m = height_m
  backing.scale_x_m = diameter_m
  backing.scale_y_m = diameter_m
  backing.scale_z_m = diameter_m
end

---@param options table?
---@return ClientEntityModel
function EntityModel.new(options)
  if type(options) ~= "table" then
    options = {}
  end
  local descriptors = {}
  return setmetatable({
    _appearance = Appearance.new(options.config),
    _generation = 0,
    _next_id = 0,
    _entries = {},
    _descriptors = descriptors,
    _descriptor_view = ReadOnly.wrap(descriptors),
    _heads = {},
    _segments = {},
    _held_skills = {},
    _pickups = {},
  }, EntityModel)
end

---@param kind string
---@param appearance_key string
---@return table
function EntityModel:_new_entry(kind, appearance_key)
  self._next_id = self._next_id + 1
  local backing = {
    id = self._next_id,
    kind = kind,
    active = true,
  }
  copy_appearance(backing, self._appearance:resolve(appearance_key))
  local entry = {
    backing = backing,
    view = ReadOnly.wrap(backing),
    kind = kind,
    seen_generation = 0,
  }
  self._entries[#self._entries + 1] = entry
  return entry
end

---@param entry table
function EntityModel._deactivate(entry)
  if entry == nil or not entry.backing.active then
    return
  end
  entry.backing.active = false
end

---@param snake table
---@param entry table
function EntityModel:_update_snake_head(snake, entry)
  local backing = entry.backing
  local attributes = snake.attributes or EMPTY
  local buffs = snake.buffs or EMPTY
  local diameter_m = Formulas.effectiveDiameterM(
    attributes.size_tier or 0,
    0,
    (buffs.giantize_ticks or 0) > 0
  )
  backing.entity_id = snake.entity_id
  backing.owner_id = snake.entity_id
  backing.color_index = snake.color_index
  backing.heading_rad = snake.heading_rad
  backing.color = self._appearance:color(snake.color_index)
  set_sphere_geometry(backing, snake.x_m, snake.y_m, diameter_m, diameter_m / 2)
end

---@param snake table
---@param index integer
---@param entry table
---@param diameter_m number
function EntityModel:_update_snake_segment(snake, index, entry, diameter_m)
  local segment = snake.segments[index]
  local backing = entry.backing
  backing.entity_id = snake.entity_id
  backing.owner_id = snake.entity_id
  backing.segment_index = index
  backing.color_index = snake.color_index
  backing.color = self._appearance:color(snake.color_index)
  set_sphere_geometry(backing, segment.x_m, segment.y_m, diameter_m, diameter_m / 2)
end

---@param snake table
---@param head_diameter_m number
---@param entry table
function EntityModel._update_held_skill(snake, head_diameter_m, entry)
  local backing = entry.backing
  local diameter_m = backing.diameter_m
  backing.entity_id = snake.entity_id
  backing.owner_id = snake.entity_id
  backing.skill = snake.held_skill
  backing.layer = "overhead"
  set_sphere_geometry(
    backing,
    snake.x_m,
    snake.y_m,
    diameter_m,
    head_diameter_m + HELD_SKILL_CLEARANCE_M + diameter_m / 2
  )
end

---@param pickup table
---@param entry table
function EntityModel._update_pickup(pickup, entry)
  local backing = entry.backing
  backing.entity_id = pickup.entity_id
  backing.pickup_kind = pickup.pickup_kind
  backing.pool = pickup.pool
  backing.layer = "ground"
  set_sphere_geometry(
    backing,
    pickup.x_m,
    pickup.y_m,
    backing.diameter_m,
    backing.ground_m + backing.center_height_m
  )
end

---@param view table
---@return table
function EntityModel:sync(view)
  self._generation = self._generation + 1
  local generation = self._generation
  local snakes = view ~= nil and view.snakes or EMPTY
  local pickups = view ~= nil and view.pickups or EMPTY

  for i = 1, #snakes do
    local snake = snakes[i]
    local entity_id = snake.entity_id
    local head = self._heads[entity_id]
    if head == nil then
      head = self:_new_entry("SnakeHead", "SnakeHead")
      self._heads[entity_id] = head
    end
    self:_update_snake_head(snake, head)
    head.seen_generation = generation

    local attributes = snake.attributes or EMPTY
    local buffs = snake.buffs or EMPTY
    local diameter_m = Formulas.effectiveDiameterM(
      attributes.size_tier or 0,
      0,
      (buffs.giantize_ticks or 0) > 0
    )
    local segments = self._segments[entity_id]
    if segments == nil then
      segments = {}
      self._segments[entity_id] = segments
    end
    local segment_count = #snake.segments
    for segment_index = 1, segment_count do
      local segment_entry = segments[segment_index]
      if segment_entry == nil then
        segment_entry = self:_new_entry("SnakeSegment", "SnakeSegment")
        segments[segment_index] = segment_entry
      end
      self:_update_snake_segment(snake, segment_index, segment_entry, diameter_m)
      segment_entry.seen_generation = generation
    end
    for segment_index = segment_count + 1, #segments do
      EntityModel._deactivate(segments[segment_index])
      segments[segment_index] = nil
    end

    local held = self._held_skills[entity_id]
    if snake.held_skill ~= nil then
      if held == nil or held.backing.appearance_key ~= snake.held_skill then
        if held ~= nil then
          EntityModel._deactivate(held)
        end
        held = self:_new_entry("HeldSkill", snake.held_skill)
        self._held_skills[entity_id] = held
      end
      EntityModel._update_held_skill(snake, diameter_m, held)
      held.seen_generation = generation
    elseif held ~= nil then
      EntityModel._deactivate(held)
      self._held_skills[entity_id] = nil
    end
  end

  for i = 1, #pickups do
    local pickup = pickups[i]
    local entity_id = pickup.entity_id
    local entry = self._pickups[entity_id]
    if entry == nil then
      entry = self:_new_entry("Pickup", pickup.pickup_kind)
      self._pickups[entity_id] = entry
    end
    EntityModel._update_pickup(pickup, entry)
    entry.seen_generation = generation
  end

  local entries = self._entries
  local descriptors = self._descriptors
  local write = 0
  for i = 1, #entries do
    local entry = entries[i]
    if entry.backing.active then
      if entry.seen_generation ~= generation then
        EntityModel._deactivate(entry)
        if entry.kind == "SnakeHead" then
          self._heads[entry.backing.entity_id] = nil
          self._segments[entry.backing.entity_id] = nil
        elseif entry.kind == "HeldSkill" then
          self._held_skills[entry.backing.entity_id] = nil
        elseif entry.kind == "Pickup" then
          self._pickups[entry.backing.entity_id] = nil
        end
      end
    end
    if entry.backing.active then
      write = write + 1
      entries[write] = entry
      descriptors[write] = entry.view
    end
  end
  for i = write + 1, #entries do
    entries[i] = nil
  end
  for i = write + 1, #descriptors do
    descriptors[i] = nil
  end
  return self._descriptor_view
end

---@return table
function EntityModel:descriptors()
  return self._descriptor_view
end

return EntityModel
