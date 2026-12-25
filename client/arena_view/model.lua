-- 纯 Lua 视觉反馈模型：只消费客户端快照与领域事件，不自行判定命中、伤害或击杀结果。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local ReadOnly = require("client.arena_view.read_only")
local SnakeGeometry = require("client.arena_view.snake_geometry")
local VisualConfig = require("client.arena_view.visual_config")

local Config = Kernel.Config
local TICK_RATE = Config.TICK_RATE
local INK_BOMB_FLIGHT_TICKS = assert(math.tointeger(Config.SKILLS.InkBomb.FLIGHT_S * TICK_RATE))
local MUD_LANDING_TICKS = assert(math.tointeger(Config.SKILLS.MudSwamp.LANDING_S * TICK_RATE))
local MUD_DURATION_TICKS = assert(math.tointeger(Config.SKILLS.MudSwamp.DURATION_S * TICK_RATE))
local FIRE_RING_EFFECT_TICKS = assert(math.tointeger(
  Config.SKILLS.FireRing.EXPAND_EFFECT_DURATION_S * TICK_RATE
))
local SCALPEL_EFFECT_TICKS = assert(math.tointeger(
  Config.SKILLS.Scalpel.SLASH_EFFECT_DURATION_S * TICK_RATE
))
local TURRET_DURATION_TICKS = assert(math.tointeger(Config.SKILLS.AutoTurret.DURATION_S * TICK_RATE))
-- 仅视觉脉冲回退值，不参与权威攻击间隔或命中判定；权威时长优先读取事件 duration_ticks。
local TURRET_ATTACK_TICKS = VisualConfig.TIMING.AutoTurretAttackTicks
local GOLDEN_BELL_TICKS = assert(math.tointeger(Config.SKILLS.GoldenBell.DURATION_S * TICK_RATE))
local SPAWN_PROTECTION_TICKS = assert(math.tointeger(Config.SPAWN.PROTECTION_S * TICK_RATE))
local DISGUISE_MINE_TICKS = assert(math.tointeger(Config.SKILLS.DisguiseMine.DURATION_S * TICK_RATE))
local DISGUISE_MINE_APPEARANCE = Config.SKILLS.DisguiseMine.DISGUISE_AS
local EMPTY = ReadOnly.wrap({})
-- 墨汁炸弹爆炸为服务端瞬发判定，该时长仅控制客户端爆炸视觉淡出。
local EXPLOSION_TICKS = VisualConfig.TIMING.InkBombExplosionTicks

local SHIELD_BUFF_SPECS = {
  { kind = "GoldenBellShield", appearance_key = "GoldenBellShield", buff_key = "golden_bell_ticks" },
  { kind = "SpawnProtectionShield", appearance_key = "SpawnProtection", buff_key = "protection_ticks" },
}
local APPEARANCE_FIELDS = {
  "appearance_key", "shape", "model_id", "mesh_id", "fallback_mesh_id",
  "using_fallback", "effect_id", "audio_id", "icon_id", "color", "alpha",
  "tint_color", "material_key", "skin_mode", "diameter_m", "center_height_m", "ground_m",
}

local function clamp(value, lower, upper)
  if value < lower then
    return lower
  elseif value > upper then
    return upper
  end
  return value
end

---@class ClientVisualModel
---@field _appearance table
---@field _tick integer
---@field _snapshot_gen integer
---@field _next_id integer
---@field _entries table[]
---@field _view_backing table[]
---@field _view table
---@field _ink_groups table[]
---@field _ink_by_entity table<integer, table>
---@field _mud_entries table[]
---@field _mud_by_entity table<integer, table>
---@field _effect_entries table[]
---@field _effect_by_entity table<integer, table>
---@field _turret_entries table[]
---@field _turret_by_entity table<integer, table>
---@field _pending_attacks table[]
---@field _mine_entries table[]
---@field _mine_by_entity table<integer, table>
---@field _golden_shields table<integer, table>
---@field _protection_shields table<integer, table>
---@field _shield_entries table[]
---@field _transients table[]
local Model = {}
Model.__index = Model

---@param options table?
---@return ClientVisualModel
function Model.new(options)
  options = options or {}
  local view_backing = {}
  return setmetatable({
    _appearance = options.appearance,
    _tick = -1,
    _snapshot_gen = 0,
    _next_id = 0,
    _entries = {},
    _view_backing = view_backing,
    _view = ReadOnly.wrap(view_backing),
    _ink_groups = {},
    _ink_by_entity = {},
    _mud_entries = {},
    _mud_by_entity = {},
    _effect_entries = {},
    _effect_by_entity = {},
    _turret_entries = {},
    _turret_by_entity = {},
    _pending_attacks = {},
    _mine_entries = {},
    _mine_by_entity = {},
    _golden_shields = {},
    _protection_shields = {},
    _shield_entries = {},
    _transients = {},
  }, Model)
end

---@param kind string
---@param appearance_key string
---@param resource_key string?
---@return table
function Model:_new_entry(kind, appearance_key, resource_key)
  local next_id = self._next_id + 1
  self._next_id = next_id
  local appearance = self._appearance:resolve(appearance_key)
  local backing = {
    id = next_id,
    kind = kind,
    active = true,
  }
  for i = 1, #APPEARANCE_FIELDS do
    local field = APPEARANCE_FIELDS[i]
    backing[field] = appearance[field]
  end
  if resource_key ~= nil and resource_key ~= appearance_key then
    local resources = self._appearance:resolve(resource_key)
    backing.effect_id = resources.effect_id
    backing.audio_id = resources.audio_id
    backing.icon_id = resources.icon_id
  end
  local entry = {
    id = next_id,
    backing = backing,
    view = ReadOnly.wrap(backing),
    active = true,
  }
  self._entries[#self._entries + 1] = entry
  return entry
end

local function init_entry_base(entry, phase, layer, owner_id)
  local backing = entry.backing
  backing.phase = phase
  backing.layer = layer
  backing.owner_id = owner_id
  return backing
end

local function set_scale(backing, scale_x_m, scale_y_m, scale_z_m)
  backing.scale_x_m = scale_x_m
  backing.scale_y_m = scale_y_m
  backing.scale_z_m = scale_z_m
end

---@param entry table
function Model.deactivate(entry)
  if entry == nil or not entry.active then
    return
  end
  entry.active = false
  entry.backing.active = false
end

---@param entry table
---@param radius_m number
---@param height_m number
---@param thickness_m number
function Model.set_flat_geometry(entry, radius_m, height_m, thickness_m)
  local backing = entry.backing
  local diameter_m = radius_m * 2
  backing.radius_m = radius_m
  backing.current_radius_m = radius_m
  backing.height_m = height_m
  set_scale(backing, diameter_m, thickness_m, diameter_m)
end

---@param entry table
---@param full_radius_m number
---@param current_radius_m number
---@param progress number
function Model.set_expanding_ring_geometry(entry, full_radius_m, current_radius_m, progress)
  local backing = entry.backing
  backing.radius_m = full_radius_m
  backing.current_radius_m = current_radius_m
  backing.progress = progress
  backing.height_m = 0.06
  local diameter_m = current_radius_m * 2
  set_scale(backing, diameter_m, 0.05, diameter_m)
end

---@param entry table
---@param origin_x_m number
---@param origin_y_m number
---@param heading_rad number
---@param length_m number
---@param width_m number
function Model.set_slash_geometry(entry, origin_x_m, origin_y_m, heading_rad, length_m, width_m)
  local backing = entry.backing
  local dir_x = math.cos(heading_rad)
  local dir_y = math.sin(heading_rad)
  local half_width_m = width_m * 0.5
  backing.origin_x_m = origin_x_m
  backing.origin_y_m = origin_y_m
  backing.heading_rad = heading_rad
  backing.length_m = length_m
  backing.width_m = width_m
  backing.x_m = origin_x_m + dir_x * length_m * 0.5
  backing.y_m = origin_y_m + dir_y * length_m * 0.5
  backing.target_x_m = origin_x_m + dir_x * length_m
  backing.target_y_m = origin_y_m + dir_y * length_m
  backing.radius_m = half_width_m
  backing.current_radius_m = half_width_m
  backing.height_m = 0.5
  set_scale(backing, length_m, width_m, width_m)
end

---@param entry table
---@param origin_x_m number
---@param origin_y_m number
---@param target_x_m number
---@param target_y_m number
---@param width_m number
function Model.set_line_geometry(entry, origin_x_m, origin_y_m, target_x_m, target_y_m, width_m)
  local backing = entry.backing
  local dx_m = target_x_m - origin_x_m
  local dy_m = target_y_m - origin_y_m
  local length_m = math.sqrt(dx_m * dx_m + dy_m * dy_m)
  backing.origin_x_m = origin_x_m
  backing.origin_y_m = origin_y_m
  backing.target_x_m = target_x_m
  backing.target_y_m = target_y_m
  backing.x_m = origin_x_m + dx_m * 0.5
  backing.y_m = origin_y_m + dy_m * 0.5
  backing.heading_rad = length_m > 0 and math.atan(dy_m, dx_m) or 0
  backing.length_m = length_m
  backing.width_m = width_m
  backing.radius_m = width_m * 0.5
  set_scale(backing, length_m, width_m, width_m)
  backing.height_m = 0.45
end

---@param entry table
---@param snake_diameter_m number
---@param x_m number
---@param y_m number
---@param is_golden boolean
function Model.set_shield_geometry(entry, snake_diameter_m, x_m, y_m, is_golden)
  local backing = entry.backing
  local scale = is_golden and 1.8 or 1.55
  local diameter_m = snake_diameter_m * scale
  local radius_m = diameter_m * 0.5
  backing.x_m = x_m
  backing.y_m = y_m
  backing.snake_diameter_m = snake_diameter_m
  backing.radius_m = radius_m
  backing.current_radius_m = radius_m
  backing.height_m = snake_diameter_m * 0.5
  set_scale(backing, diameter_m, diameter_m, diameter_m)
end

---@param entry table
---@param x_m number
---@param y_m number
---@param diameter_m number
function Model.set_sphere_geometry(entry, x_m, y_m, diameter_m)
  local backing = entry.backing
  local radius_m = diameter_m / 2
  backing.x_m = x_m
  backing.y_m = y_m
  backing.radius_m = radius_m
  backing.current_radius_m = radius_m
  backing.height_m = backing.ground_m + backing.center_height_m
  set_scale(backing, diameter_m, diameter_m, diameter_m)
end

local function add_transient(model, entry, phase, tick, duration_ticks, max_radius_m)
  local transients = model._transients
  transients[#transients + 1] = {
    entry = entry,
    active = true,
    phase = phase,
    expires_tick = tick + duration_ticks,
    total_ticks = duration_ticks,
    max_radius_m = max_radius_m,
  }
end

---@param tick integer
function Model:_advance_transients(tick)
  local transients = self._transients
  local write = 0
  for i = 1, #transients do
    local transient = transients[i]
    if transient.active then
      local remaining = transient.expires_tick - tick
      if remaining <= 0 then
        Model.deactivate(transient.entry)
        transient.active = false
      else
        local backing = transient.entry.backing
        backing.remaining_ticks = remaining
        local total = transient.total_ticks
        local progress = total > 0 and clamp((total - remaining + 1) / total, 0, 1) or 1
        backing.progress = progress
        if transient.phase == "explosion" then
          local current_radius = transient.max_radius_m * progress
          backing.current_radius_m = current_radius
          backing.scale_x_m = current_radius * 2
          backing.scale_z_m = current_radius * 2
        end
        write = write + 1
        transients[write] = transient
      end
    end
  end
  for i = write + 1, #transients do
    transients[i] = nil
  end
end

---@param x_m number
---@param y_m number
---@param radius_m number
---@param tick integer
function Model:_spawn_ink_explosion(x_m, y_m, radius_m, tick)
  local entry = self:_new_entry("InkBombExplosion", "InkBombExplosion")
  local backing = entry.backing
  backing.phase = "explosion"
  backing.layer = "ground"
  backing.x_m = x_m
  backing.y_m = y_m
  backing.radius_m = radius_m
  backing.remaining_ticks = EXPLOSION_TICKS
  backing.total_ticks = EXPLOSION_TICKS
  backing.progress = 0
  Model.set_flat_geometry(entry, radius_m, 0.08, 0.08)
  backing.current_radius_m = radius_m / EXPLOSION_TICKS
  backing.scale_x_m = backing.current_radius_m * 2
  backing.scale_z_m = backing.current_radius_m * 2
  add_transient(self, entry, "explosion", tick, EXPLOSION_TICKS, radius_m)
end

---@param owner_id integer
---@param start_x_m number
---@param start_y_m number
---@param target_x_m number
---@param target_y_m number
---@param radius_m number
---@param tick integer
---@param duration_ticks integer?
---@return table
function Model:_create_ink_group(owner_id, start_x_m, start_y_m, target_x_m, target_y_m, radius_m, tick, duration_ticks)
  local warning = self:_new_entry("InkBombWarning", "InkBombWarning")
  local warning_backing = init_entry_base(warning, "flight", "ground", owner_id)
  warning_backing.x_m = target_x_m
  warning_backing.y_m = target_y_m
  Model.set_flat_geometry(warning, radius_m, 0.06, 0.05)

  local projectile = self:_new_entry("InkBombProjectile", "InkBombProjectile")
  local projectile_backing = init_entry_base(projectile, "flight", "fx", owner_id)
  projectile_backing.target_x_m = target_x_m
  projectile_backing.target_y_m = target_y_m
  Model.set_sphere_geometry(projectile, start_x_m, start_y_m, projectile_backing.diameter_m)

  return {
    active = true, owner_id = owner_id, entity_id = nil, warning = warning, projectile = projectile,
    target_x_m = target_x_m, target_y_m = target_y_m, radius_m = radius_m, started_tick = tick,
    duration_ticks = duration_ticks or INK_BOMB_FLIGHT_TICKS,
    seen_gen = 0,
  }
end

---@return table
local function new_tracked_state(entries, entry, owner_id, tick, kind)
  local state = {
    entry = entry, kind = kind, owner_id = owner_id, entity_id = nil,
    started_tick = tick, seen_gen = 0, active = true,
  }
  entries[#entries + 1] = state
  return state
end

local function find_tracked_state(entries, by_entity, source, visual_kind)
  local entity_id = source.entity_id
  local state = by_entity[entity_id]
  if state ~= nil then
    return state
  end
  local owner_id = source.owner_id
  for i = 1, #entries do
    local candidate = entries[i]
    if candidate.active
      and candidate.entity_id == nil
      and candidate.owner_id == owner_id
      and (visual_kind == nil or candidate.kind == visual_kind)
    then
      candidate.entity_id = entity_id
      by_entity[entity_id] = candidate
      return candidate
    end
  end
  return nil
end

local function unconfirmed_past_cutoff(state, _, cutoff_tick)
  return cutoff_tick > state.started_tick
end

local function ink_unconfirmed_expired(state, tick)
  return tick >= state.started_tick + state.duration_ticks
end

local function sweep_tracked_states(model, entries, by_entity, generation, tick, cutoff_tick, spec)
  local unconfirmed_expired = spec.unconfirmed_expired
  local on_deactivate = spec.on_deactivate
  local write = 0
  for i = 1, #entries do
    local state = entries[i]
    if state.active then
      local entity_id = state.entity_id
      local remove
      if entity_id ~= nil then
        remove = state.seen_gen ~= generation
      else
        remove = unconfirmed_expired(state, tick, cutoff_tick)
      end
      if remove then
        state.active = false
        if state.entry ~= nil then
          Model.deactivate(state.entry)
        end
        if entity_id ~= nil then
          by_entity[entity_id] = nil
        end
        if on_deactivate ~= nil then
          on_deactivate(model, state, tick)
        end
      else
        write = write + 1
        entries[write] = state
      end
    end
  end
  for i = write + 1, #entries do
    entries[i] = nil
  end
end

local function reconcile_tracked(model, entries, by_entity, sources, tick, generation, snapshot_tick, spec)
  local accepted_kinds = spec.accepted_kinds
  local visual_kinds = spec.visual_kinds
  for i = 1, #sources do
    local source = sources[i]
    if accepted_kinds[source.kind] then
      local visual_kind = visual_kinds ~= nil and visual_kinds[source.kind] or nil
      local state = find_tracked_state(entries, by_entity, source, visual_kind)
      if state == nil then
        local created = spec.sync(model, nil, source, tick, generation, entries)
        created.entity_id = source.entity_id
        by_entity[source.entity_id] = created
      elseif state.active then
        spec.sync(model, state, source, tick, generation, entries)
      end
    end
  end
  sweep_tracked_states(
    model, entries, by_entity, generation, tick, snapshot_tick or tick, spec
  )
end

local function sync_ink_group(model, group, projectile, tick, generation, groups)
  if group == nil then
    group = model:_create_ink_group(
      projectile.owner_id, projectile.x_m, projectile.y_m,
      projectile.target_x_m, projectile.target_y_m, projectile.radius_m, tick, nil
    )
    groups[#groups + 1] = group
  end
  group.seen_gen = generation
  group.target_x_m = projectile.target_x_m
  group.target_y_m = projectile.target_y_m
  group.radius_m = projectile.radius_m
  local entity_id = projectile.entity_id
  local warning = group.warning.backing
  warning.entity_id = entity_id
  warning.x_m = projectile.target_x_m
  warning.y_m = projectile.target_y_m
  warning.remaining_ticks = projectile.remaining_ticks
  Model.set_flat_geometry(group.warning, projectile.radius_m, 0.06, 0.05)
  local projectile_backing = group.projectile.backing
  projectile_backing.entity_id = entity_id
  projectile_backing.x_m = projectile.x_m
  projectile_backing.y_m = projectile.y_m
  projectile_backing.remaining_ticks = projectile.remaining_ticks
  Model.set_sphere_geometry(group.projectile, projectile.x_m, projectile.y_m, projectile_backing.diameter_m)
  return group
end

local function deactivate_ink_group(model, group, tick)
  Model.deactivate(group.warning)
  Model.deactivate(group.projectile)
  model:_spawn_ink_explosion(group.target_x_m, group.target_y_m, group.radius_m, tick)
end

local INK_RECONCILE = {
  accepted_kinds = { [Protocol.PROJECTILE_KINDS.INK_BOMB] = true }, sync = sync_ink_group,
  unconfirmed_expired = ink_unconfirmed_expired,
  on_deactivate = deactivate_ink_group,
}

---@param tick integer
---@param projectiles table[]
---@param generation integer
function Model:_reconcile_ink_bombs(tick, projectiles, generation)
  reconcile_tracked(self, self._ink_groups, self._ink_by_entity, projectiles, tick, generation, nil, INK_RECONCILE)
end

local function target_xy(event)
  return event.target_x_m or event.x_m or 0, event.target_y_m or event.y_m or 0
end

---@param event table
---@param tick integer
function Model:_apply_skill_cast(event, tick)
  local skill = event.skill
  local owner_id = event.entity_id
  if skill == Protocol.SKILLS.INK_BOMB then
    local start_x_m = event.x_m or 0
    local start_y_m = event.y_m or 0
    local target_x_m, target_y_m = target_xy(event)
    local group = self:_create_ink_group(
      owner_id,
      start_x_m,
      start_y_m,
      target_x_m,
      target_y_m,
      event.radius_m or Config.SKILLS.InkBomb.RADIUS_M,
      tick,
      event.duration_ticks or INK_BOMB_FLIGHT_TICKS
    )
    self._ink_groups[#self._ink_groups + 1] = group
  elseif skill == Protocol.SKILLS.MUD_SWAMP then
    local target_x_m, target_y_m = target_xy(event)
    local duration_ticks = event.duration_ticks or MUD_DURATION_TICKS
    local entry = self:_new_entry("MudSwampLanding", "MudSwampLanding")
    local backing = init_entry_base(entry, "landing", "ground", owner_id)
    backing.x_m = target_x_m
    backing.y_m = target_y_m
    backing.activation_ticks = MUD_LANDING_TICKS
    backing.remaining_ticks = duration_ticks
    backing.total_ticks = duration_ticks
    Model.set_flat_geometry(entry, event.radius_m or Config.SKILLS.MudSwamp.RADIUS_M, 0.06, 0.05)
    local state = new_tracked_state(self._mud_entries, entry, owner_id, tick, nil)
    state.phase = "landing"
    state.total_ticks = duration_ticks
  elseif skill == Protocol.SKILLS.FIRE_RING then
    local radius_m = event.radius_m or Config.SKILLS.FireRing.RADIUS_M
    local total_ticks = event.duration_ticks or FIRE_RING_EFFECT_TICKS
    local entry = self:_new_entry("FireRing", "FireRing")
    local backing = init_entry_base(entry, "expanding", "ground", owner_id)
    backing.x_m = event.x_m or 0
    backing.y_m = event.y_m or 0
    backing.remaining_ticks = total_ticks
    backing.total_ticks = total_ticks
    local progress = total_ticks > 0 and clamp(1 / total_ticks, 0, 1) or 1
    Model.set_expanding_ring_geometry(entry, radius_m, radius_m * progress, progress)
    new_tracked_state(self._effect_entries, entry, owner_id, tick, "FireRing")
  elseif skill == Protocol.SKILLS.SCALPEL then
    local total_ticks = event.duration_ticks or SCALPEL_EFFECT_TICKS
    local entry = self:_new_entry("ScalpelSlash", "ScalpelSlash")
    local backing = init_entry_base(entry, "slash", "ground", owner_id)
    backing.remaining_ticks = total_ticks
    backing.total_ticks = total_ticks
    backing.progress = total_ticks > 0 and clamp(1 / total_ticks, 0, 1) or 1
    Model.set_slash_geometry(
      entry, event.x_m or 0, event.y_m or 0, event.heading_rad or 0,
      event.length_m or Config.SKILLS.Scalpel.LENGTH_M, event.width_m or Config.SKILLS.Scalpel.WIDTH_M
    )
    new_tracked_state(self._effect_entries, entry, owner_id, tick, "ScalpelSlash")
  elseif skill == Protocol.SKILLS.AUTO_TURRET then
    local x_m, y_m = target_xy(event)
    local total_ticks = event.duration_ticks or TURRET_DURATION_TICKS
    local entry = self:_new_entry("AutoTurret", "AutoTurret")
    local backing = init_entry_base(entry, "deploy", "entity", owner_id)
    backing.color_index = 1
    backing.color = self._appearance:color(1)
    backing.range_radius_m = event.radius_m or Config.SKILLS.AutoTurret.ATTACK_RADIUS_M
    backing.remaining_ticks = total_ticks
    backing.total_ticks = total_ticks
    Model.set_sphere_geometry(entry, x_m, y_m, backing.diameter_m)
    new_tracked_state(self._turret_entries, entry, owner_id, tick, nil)
  elseif skill == Protocol.SKILLS.DISGUISE_MINE then
    local x_m, y_m = target_xy(event)
    local total_ticks = event.duration_ticks or DISGUISE_MINE_TICKS
    local entry = self:_new_entry("DisguiseMine", DISGUISE_MINE_APPEARANCE, "DisguiseMine")
    local backing = init_entry_base(entry, "placed", "entity", owner_id)
    backing.disguised_as = DISGUISE_MINE_APPEARANCE
    backing.remaining_ticks = total_ticks
    backing.total_ticks = total_ticks
    Model.set_sphere_geometry(entry, x_m, y_m, backing.diameter_m)
    new_tracked_state(self._mine_entries, entry, owner_id, tick, nil)
  elseif skill == Protocol.SKILLS.GOLDEN_BELL then
    self:_upsert_shield(
      "GoldenBellShield", "GoldenBellShield", owner_id, event.x_m or 0, event.y_m or 0,
      event.duration_ticks or GOLDEN_BELL_TICKS, Config.SNAKE.BASE_DIAMETER_M, 0
    )
  end
end

local function sync_mud_state(model, state, source, tick, generation, entries)
  local activation_ticks = source.activation_ticks or 0
  if state == nil then
    local phase = activation_ticks > 0 and "landing" or "active"
    local appearance_key = phase == "landing" and "MudSwampLanding" or "MudSwampPool"
    local entry = model:_new_entry(appearance_key, appearance_key)
    local backing = init_entry_base(entry, phase, "ground", source.owner_id)
    backing.entity_id = source.entity_id
    state = {
      entry = entry, phase = phase, owner_id = source.owner_id, entity_id = source.entity_id,
      total_ticks = MUD_DURATION_TICKS, started_tick = tick, seen_gen = 0, active = true,
    }
    entries[#entries + 1] = state
  end
  if state.phase == "landing" and activation_ticks == 0 then
    Model.deactivate(state.entry)
    local pool = model:_new_entry("MudSwampPool", "MudSwampPool")
    local backing = init_entry_base(pool, "active", "ground", source.owner_id)
    backing.entity_id = source.entity_id
    backing.activation_ticks = 0
    state.entry = pool
    state.phase = "active"
    state.started_tick = tick
  end
  local backing = state.entry.backing
  backing.owner_id = source.owner_id
  backing.entity_id = source.entity_id
  backing.x_m = source.x_m
  backing.y_m = source.y_m
  backing.activation_ticks = activation_ticks
  backing.remaining_ticks = source.remaining_ticks
  backing.total_ticks = state.total_ticks
  local height_m = state.phase == "landing" and 0.06 or 0.04
  Model.set_flat_geometry(state.entry, source.radius_m, height_m, 0.06)
  state.seen_gen = generation
  return state
end

local MUD_RECONCILE = {
  accepted_kinds = { [Protocol.PLACED_KINDS.MUD_SWAMP] = true },
  sync = sync_mud_state, unconfirmed_expired = unconfirmed_past_cutoff,
}

---@param tick integer
---@param placed table[]
---@param generation integer
function Model:_reconcile_mud_swamps(tick, placed, generation)
  reconcile_tracked(self, self._mud_entries, self._mud_by_entity, placed, tick, generation, nil, MUD_RECONCILE)
end

---@param kind string
---@param source table
---@param state table
---@param generation integer
function Model._update_effect_state(kind, source, state, generation)
  local entry = state.entry
  local backing = entry.backing
  backing.entity_id = source.entity_id
  backing.owner_id = source.owner_id
  backing.remaining_ticks = source.remaining_ticks
  local total_ticks = backing.total_ticks or 0
  backing.progress = total_ticks > 0 and clamp((total_ticks - source.remaining_ticks + 1) / total_ticks, 0, 1) or 1
  if kind == "FireRing" then
    local radius_m = source.radius_m
    local progress = backing.progress
    Model.set_expanding_ring_geometry(entry, radius_m, radius_m * progress, progress)
  else
    Model.set_slash_geometry(entry, source.x_m, source.y_m, source.heading_rad, source.length_m, source.width_m)
  end
  state.seen_gen = generation
end

local EFFECT_VISUAL_KINDS = {
  [Protocol.EFFECT_KINDS.FIRE_RING] = "FireRing",
  [Protocol.EFFECT_KINDS.SCALPEL_SLASH] = "ScalpelSlash",
}

local function sync_effect_state(model, state, source, tick, generation, entries)
  if state == nil then
    local visual_kind = EFFECT_VISUAL_KINDS[source.kind]
    local is_ring = visual_kind == "FireRing"
    local entry = model:_new_entry(visual_kind, visual_kind)
    local backing = init_entry_base(entry, is_ring and "expanding" or "slash", "ground", source.owner_id)
    backing.entity_id = source.entity_id
    backing.total_ticks = is_ring and FIRE_RING_EFFECT_TICKS or SCALPEL_EFFECT_TICKS
    state = new_tracked_state(entries, entry, source.owner_id, tick, visual_kind)
  end
  Model._update_effect_state(state.kind, source, state, generation)
  return state
end

local EFFECT_RECONCILE = {
  accepted_kinds = {
    [Protocol.EFFECT_KINDS.FIRE_RING] = true, [Protocol.EFFECT_KINDS.SCALPEL_SLASH] = true,
  },
  visual_kinds = EFFECT_VISUAL_KINDS, sync = sync_effect_state,
  unconfirmed_expired = unconfirmed_past_cutoff,
}

---@param tick integer
---@param effects table[]
---@param generation integer
---@param snapshot_tick integer?
function Model:_reconcile_effects(tick, effects, generation, snapshot_tick)
  reconcile_tracked(
    self, self._effect_entries, self._effect_by_entity, effects, tick, generation, snapshot_tick, EFFECT_RECONCILE
  )
end

local function expire_tracked(entries, by_entity, entity_id, match_owner)
  local mapped = by_entity[entity_id]
  if mapped ~= nil and mapped.active then
    mapped.active = false
    Model.deactivate(mapped.entry)
    by_entity[entity_id] = nil
  end
  for i = 1, #entries do
    local state = entries[i]
    if state.active
      and (state.entity_id == entity_id
        or (match_owner and state.entity_id == nil and state.owner_id == entity_id))
    then
      state.active = false
      Model.deactivate(state.entry)
    end
  end
end

---@param event table
function Model:_apply_skill_expire(event)
  local entity_id = event.entity_id
  expire_tracked(self._mud_entries, self._mud_by_entity, entity_id, true)
  expire_tracked(self._effect_entries, self._effect_by_entity, entity_id, false)
  expire_tracked(self._turret_entries, self._turret_by_entity, entity_id, false)
  expire_tracked(self._mine_entries, self._mine_by_entity, entity_id, true)
end

local function shield_map(model, is_golden)
  return is_golden and model._golden_shields or model._protection_shields
end

---@param kind string
---@param appearance_key string
---@param entity_id integer
---@param x_m number
---@param y_m number
---@param ticks integer
---@param snake_diameter_m number
---@param generation integer
---@return table?
function Model:_upsert_shield(kind, appearance_key, entity_id, x_m, y_m, ticks, snake_diameter_m, generation)
  local is_golden = kind == "GoldenBellShield"
  local map = shield_map(self, is_golden)
  local state = map[entity_id]
  if ticks <= 0 then
    if state ~= nil and state.active then
      state.active = false
      Model.deactivate(state.entry)
      map[entity_id] = nil
    end
    return nil
  end
  if state == nil then
    local entry = self:_new_entry(kind, appearance_key)
    init_entry_base(entry, "active", "shield", nil).entity_id = entity_id
    state = {
      entry = entry,
      kind = kind,
      entity_id = entity_id,
      seen_gen = generation,
      active = true,
    }
    self._shield_entries[#self._shield_entries + 1] = state
    map[entity_id] = state
  end
  local backing = state.entry.backing
  backing.entity_id = entity_id
  backing.phase = "active"
  backing.remaining_ticks = ticks
  local full_ticks = is_golden and GOLDEN_BELL_TICKS or SPAWN_PROTECTION_TICKS
  backing.total_ticks = full_ticks
  backing.progress = clamp((full_ticks - ticks + 1) / full_ticks, 0, 1)
  Model.set_shield_geometry(state.entry, snake_diameter_m, x_m, y_m, is_golden)
  state.seen_gen = generation
  return state
end

---@param snakes table[]
---@param generation integer
function Model:_reconcile_snakes(snakes, generation)
  for i = 1, #snakes do
    local snake = snakes[i]
    local buffs = snake.buffs or EMPTY
    local diameter_m = SnakeGeometry.diameter_m(snake)
    for j = 1, #SHIELD_BUFF_SPECS do
      local spec = SHIELD_BUFF_SPECS[j]
      self:_upsert_shield(
        spec.kind,
        spec.appearance_key,
        snake.entity_id,
        snake.x_m,
        snake.y_m,
        buffs[spec.buff_key] or 0,
        diameter_m,
        generation
      )
    end
  end

  local entries = self._shield_entries
  local write = 0
  for i = 1, #entries do
    local state = entries[i]
    if state.active then
      if state.seen_gen ~= generation then
        state.active = false
        Model.deactivate(state.entry)
        local map = shield_map(self, state.kind == "GoldenBellShield")
        if map[state.entity_id] == state then
          map[state.entity_id] = nil
        end
      else
        write = write + 1
        entries[write] = state
      end
    end
  end
  for i = write + 1, #entries do
    entries[i] = nil
  end
end

---@param state table
---@param event table
---@param tick integer
function Model:_spawn_turret_attack(state, event, tick)
  local entry = self:_new_entry("AutoTurretAttack", "AutoTurretAttack")
  local backing = init_entry_base(entry, "attacking", "effect", state.owner_id)
  backing.entity_id = state.entity_id
  backing.victim_id = event.victim_id
  backing.color = state.entry.backing.color
  backing.remaining_ticks = TURRET_ATTACK_TICKS
  backing.total_ticks = TURRET_ATTACK_TICKS
  backing.progress = 0
  Model.set_line_geometry(
    entry,
    state.x_m,
    state.y_m,
    event.x_m,
    event.y_m,
    backing.diameter_m or 0.45
  )
  add_transient(self, entry, "attack", tick, TURRET_ATTACK_TICKS, 0)
end

---@param state table
---@param tick integer
function Model:_resolve_pending_attacks(state, tick)
  local pending = self._pending_attacks
  local write = 0
  for i = 1, #pending do
    local attack = pending[i]
    if attack.turret_entity_id == state.entity_id then
      self:_spawn_turret_attack(state, attack, tick)
    else
      write = write + 1
      pending[write] = attack
    end
  end
  for i = write + 1, #pending do
    pending[i] = nil
  end
end

local function sync_turret_state(model, state, source, tick, generation, entries)
  if state == nil then
    local entry = model:_new_entry("AutoTurret", "AutoTurret")
    local backing = init_entry_base(entry, "deploy", "entity", source.owner_id)
    backing.entity_id = source.entity_id
    state = {
      entry = entry, owner_id = source.owner_id, entity_id = source.entity_id,
      x_m = source.x_m, y_m = source.y_m, started_tick = tick, seen_gen = 0, active = true,
    }
    entries[#entries + 1] = state
  end
  local activation_ticks = source.activation_ticks or 0
  local backing = state.entry.backing
  backing.entity_id = source.entity_id
  backing.owner_id = source.owner_id
  backing.color_index = source.color_index
  backing.color = model._appearance:color(source.color_index)
  backing.remaining_ticks = source.remaining_ticks
  backing.total_ticks = TURRET_DURATION_TICKS
  backing.range_radius_m = source.radius_m
  backing.activation_ticks = activation_ticks
  backing.cooldown_ticks = source.cooldown_ticks or 0
  backing.phase = activation_ticks > 0 and "deploy" or "active"
  Model.set_sphere_geometry(state.entry, source.x_m, source.y_m, backing.diameter_m)
  state.x_m = source.x_m
  state.y_m = source.y_m
  state.seen_gen = generation
  model:_resolve_pending_attacks(state, tick)
  return state
end

local TURRET_RECONCILE = {
  accepted_kinds = { [Protocol.PLACED_KINDS.AUTO_TURRET] = true },
  sync = sync_turret_state, unconfirmed_expired = unconfirmed_past_cutoff,
}

---@param tick integer
---@param placed table[]
---@param generation integer
function Model:_reconcile_turrets(tick, placed, generation)
  reconcile_tracked(self, self._turret_entries, self._turret_by_entity, placed, tick, generation, nil, TURRET_RECONCILE)
  local pending = self._pending_attacks
  local pending_write = 0
  for i = 1, #pending do
    local attack = pending[i]
    if attack.tick + TURRET_ATTACK_TICKS >= tick then
      pending_write = pending_write + 1
      pending[pending_write] = attack
    end
  end
  for i = pending_write + 1, #pending do
    pending[i] = nil
  end
end

local function sync_mine_state(model, state, source, tick, generation, entries)
  local appearance_key = source.disguise_as or DISGUISE_MINE_APPEARANCE
  if state == nil then
    local entry = model:_new_entry("DisguiseMine", appearance_key, "DisguiseMine")
    local backing = init_entry_base(entry, "placed", "entity", source.owner_id)
    backing.entity_id = source.entity_id
    backing.disguised_as = appearance_key
    state = new_tracked_state(entries, entry, source.owner_id, tick, nil)
  end
  local backing = state.entry.backing
  backing.entity_id = source.entity_id
  backing.owner_id = source.owner_id
  backing.remaining_ticks = source.remaining_ticks
  backing.activation_ticks = source.activation_ticks or 0
  backing.disguised_as = appearance_key
  backing.appearance_key = appearance_key
  Model.set_sphere_geometry(state.entry, source.x_m, source.y_m, backing.diameter_m)
  state.seen_gen = generation
  return state
end

local MINE_RECONCILE = {
  accepted_kinds = { [Protocol.PLACED_KINDS.DISGUISE_MINE] = true },
  sync = sync_mine_state, unconfirmed_expired = unconfirmed_past_cutoff,
}

---@param tick integer
---@param placed table[]
---@param generation integer
function Model:_reconcile_mines(tick, placed, generation)
  reconcile_tracked(self, self._mine_entries, self._mine_by_entity, placed, tick, generation, nil, MINE_RECONCILE)
end

---@param event table
---@param tick integer
function Model:_apply_skill_hit(event, tick)
  if event.skill ~= Protocol.SKILLS.AUTO_TURRET then
    return
  end
  local state = self._turret_by_entity[event.entity_id]
  if state ~= nil and state.active then
    self:_spawn_turret_attack(state, event, tick)
  else
    self._pending_attacks[#self._pending_attacks + 1] = {
      turret_entity_id = event.entity_id,
      victim_id = event.victim_id,
      x_m = event.x_m,
      y_m = event.y_m,
      tick = tick,
    }
  end
end

---@param event table
function Model:_apply_spawn_protection(event)
  local ticks = event.protection_ticks or SPAWN_PROTECTION_TICKS
  self:_upsert_shield(
    "SpawnProtectionShield",
    "SpawnProtection",
    event.entity_id,
    event.x_m,
    event.y_m,
    ticks,
    Config.SNAKE.BASE_DIAMETER_M,
    0
  )
end

---@param events table[]
---@return boolean
function Model:apply_events(events)
  if type(events) ~= "table" then
    return false
  end
  for i = 1, #events do
    local event = events[i]
    if type(event) == "table" then
      local tick = event.tick or math.max(self._tick, 0)
      if tick > self._tick then
        self._tick = tick
        self:_advance_transients(tick)
      end
      if event.event_type == Protocol.EVENT_TYPES.SKILL_CAST then
        self:_apply_skill_cast(event, tick)
      elseif event.event_type == Protocol.EVENT_TYPES.SKILL_EXPIRE then
        self:_apply_skill_expire(event)
      elseif event.event_type == Protocol.EVENT_TYPES.SKILL_HIT then
        self:_apply_skill_hit(event, tick)
      elseif event.event_type == Protocol.EVENT_TYPES.SPAWN
        or event.event_type == Protocol.EVENT_TYPES.REVIVE
      then
        self:_apply_spawn_protection(event)
      end
    end
  end
  self:_refresh_view()
  return true
end

---@param snapshot table
---@return boolean
function Model:apply_snapshot(snapshot)
  if type(snapshot) ~= "table" then
    return false
  end
  local tick = snapshot.tick or math.max(self._tick, 0)
  self._tick = math.max(self._tick, tick)
  local visual_tick = self._tick
  self._snapshot_gen = self._snapshot_gen + 1
  local generation = self._snapshot_gen
  self:_advance_transients(visual_tick)
  self:_reconcile_snakes(snapshot.snakes or EMPTY, generation)
  self:_reconcile_ink_bombs(visual_tick, snapshot.projectiles or EMPTY, generation)
  self:_reconcile_mud_swamps(visual_tick, snapshot.placed or EMPTY, generation)
  self:_reconcile_effects(visual_tick, snapshot.effects or EMPTY, generation, tick)
  self:_reconcile_turrets(visual_tick, snapshot.placed or EMPTY, generation)
  self:_reconcile_mines(visual_tick, snapshot.placed or EMPTY, generation)
  self:_refresh_view()
  return true
end

function Model:_refresh_view()
  local entries = self._entries
  local view = self._view_backing
  local write = 0
  for i = 1, #entries do
    local entry = entries[i]
    if entry.active then
      write = write + 1
      entries[write] = entry
      view[write] = entry.view
    end
  end
  for i = write + 1, #entries do
    entries[i] = nil
  end
  for i = write + 1, #view do
    view[i] = nil
  end
end

---@return table
function Model:descriptors()
  self:_refresh_view()
  return self._view
end

return Model
