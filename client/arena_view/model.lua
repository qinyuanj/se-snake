-- 纯 Lua 视觉反馈模型：只消费客户端快照与领域事件，不自行判定命中、伤害或击杀结果。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Appearance = require("client.arena_view.appearance")
local ReadOnly = require("client.arena_view.read_only")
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
local EMPTY = ReadOnly.wrap({})
-- 墨汁炸弹爆炸为服务端瞬发判定，该时长仅控制客户端爆炸视觉淡出。
local EXPLOSION_TICKS = VisualConfig.TIMING.InkBombExplosionTicks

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
    _appearance = Appearance.new(options.config),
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

---@param key string
---@return table
function Model:appearance(key)
  return self._appearance:resolve(key)
end

---@param kind string
---@param appearance_key string
---@param resource_key string?
---@return table
function Model:_new_entry(kind, appearance_key, resource_key)
  self._next_id = self._next_id + 1
  local backing = {
    id = self._next_id,
    kind = kind,
    active = true,
  }
  local appearance = self._appearance:resolve(appearance_key)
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
  if resource_key ~= nil and resource_key ~= appearance_key then
    local resources = self._appearance:resolve(resource_key)
    backing.effect_id = resources.effect_id
    backing.audio_id = resources.audio_id
    backing.icon_id = resources.icon_id
  end
  local entry = {
    id = self._next_id,
    backing = backing,
    view = ReadOnly.wrap(backing),
    active = true,
  }
  self._entries[#self._entries + 1] = entry
  return entry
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
  backing.scale_x_m = diameter_m
  backing.scale_y_m = thickness_m
  backing.scale_z_m = diameter_m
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
  backing.scale_x_m = current_radius_m * 2
  backing.scale_y_m = 0.05
  backing.scale_z_m = current_radius_m * 2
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
  backing.origin_x_m = origin_x_m
  backing.origin_y_m = origin_y_m
  backing.heading_rad = heading_rad
  backing.length_m = length_m
  backing.width_m = width_m
  backing.x_m = origin_x_m + dir_x * length_m * 0.5
  backing.y_m = origin_y_m + dir_y * length_m * 0.5
  backing.target_x_m = origin_x_m + dir_x * length_m
  backing.target_y_m = origin_y_m + dir_y * length_m
  backing.radius_m = width_m * 0.5
  backing.current_radius_m = width_m * 0.5
  backing.height_m = 0.5
  backing.scale_x_m = length_m
  backing.scale_y_m = width_m
  backing.scale_z_m = width_m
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
  backing.scale_x_m = length_m
  backing.scale_y_m = width_m
  backing.scale_z_m = width_m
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
  backing.x_m = x_m
  backing.y_m = y_m
  backing.snake_diameter_m = snake_diameter_m
  backing.radius_m = diameter_m * 0.5
  backing.current_radius_m = diameter_m * 0.5
  backing.height_m = snake_diameter_m * 0.5
  backing.scale_x_m = diameter_m
  backing.scale_y_m = diameter_m
  backing.scale_z_m = diameter_m
end

---@param entry table
---@param x_m number
---@param y_m number
---@param diameter_m number
function Model.set_sphere_geometry(entry, x_m, y_m, diameter_m)
  local backing = entry.backing
  backing.x_m = x_m
  backing.y_m = y_m
  backing.radius_m = diameter_m / 2
  backing.current_radius_m = diameter_m / 2
  backing.height_m = backing.ground_m + backing.center_height_m
  backing.scale_x_m = diameter_m
  backing.scale_y_m = diameter_m
  backing.scale_z_m = diameter_m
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
  local transient = {
    entry = entry,
    active = true,
    phase = "explosion",
    expires_tick = tick + EXPLOSION_TICKS,
    total_ticks = EXPLOSION_TICKS,
    max_radius_m = radius_m,
  }
  self._transients[#self._transients + 1] = transient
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
  warning.backing.phase = "flight"
  warning.backing.layer = "ground"
  warning.backing.owner_id = owner_id
  warning.backing.x_m = target_x_m
  warning.backing.y_m = target_y_m
  Model.set_flat_geometry(warning, radius_m, 0.06, 0.05)

  local projectile = self:_new_entry("InkBombProjectile", "InkBombProjectile")
  projectile.backing.phase = "flight"
  projectile.backing.layer = "fx"
  projectile.backing.owner_id = owner_id
  projectile.backing.target_x_m = target_x_m
  projectile.backing.target_y_m = target_y_m
  Model.set_sphere_geometry(projectile, start_x_m, start_y_m, projectile.backing.diameter_m)

  return {
    active = true,
    owner_id = owner_id,
    entity_id = nil,
    warning = warning,
    projectile = projectile,
    target_x_m = target_x_m,
    target_y_m = target_y_m,
    radius_m = radius_m,
    started_tick = tick,
    duration_ticks = duration_ticks or INK_BOMB_FLIGHT_TICKS,
    seen_gen = 0,
  }
end

---@param tick integer
---@param projectiles table[]
---@param generation integer
function Model:_reconcile_ink_bombs(tick, projectiles, generation)
  local groups = self._ink_groups
  local by_entity = self._ink_by_entity
  for i = 1, #projectiles do
    local projectile = projectiles[i]
    if projectile.kind == Protocol.PROJECTILE_KINDS.INK_BOMB then
      local group = by_entity[projectile.entity_id]
      if group == nil then
        for j = 1, #groups do
          local candidate = groups[j]
          if candidate.active
            and candidate.entity_id == nil
            and candidate.owner_id == projectile.owner_id
          then
            group = candidate
            group.entity_id = projectile.entity_id
            by_entity[projectile.entity_id] = group
            break
          end
        end
      end
      if group == nil then
        group = self:_create_ink_group(
          projectile.owner_id,
          projectile.x_m,
          projectile.y_m,
          projectile.target_x_m,
          projectile.target_y_m,
          projectile.radius_m,
          tick,
          nil
        )
        group.entity_id = projectile.entity_id
        by_entity[projectile.entity_id] = group
        groups[#groups + 1] = group
      end
      group.seen_gen = generation
      group.target_x_m = projectile.target_x_m
      group.target_y_m = projectile.target_y_m
      group.radius_m = projectile.radius_m
      local warning = group.warning.backing
      warning.entity_id = projectile.entity_id
      warning.x_m = projectile.target_x_m
      warning.y_m = projectile.target_y_m
      warning.remaining_ticks = projectile.remaining_ticks
      Model.set_flat_geometry(group.warning, projectile.radius_m, 0.06, 0.05)
      local projectile_backing = group.projectile.backing
      projectile_backing.entity_id = projectile.entity_id
      projectile_backing.x_m = projectile.x_m
      projectile_backing.y_m = projectile.y_m
      projectile_backing.remaining_ticks = projectile.remaining_ticks
      Model.set_sphere_geometry(
        group.projectile,
        projectile.x_m,
        projectile.y_m,
        projectile_backing.diameter_m
      )
    end
  end

  local write = 0
  for i = 1, #groups do
    local group = groups[i]
    if group.active then
      if group.entity_id ~= nil and group.seen_gen ~= generation then
        group.active = false
        Model.deactivate(group.warning)
        Model.deactivate(group.projectile)
        by_entity[group.entity_id] = nil
        self:_spawn_ink_explosion(group.target_x_m, group.target_y_m, group.radius_m, tick)
      elseif group.entity_id == nil and tick >= group.started_tick + group.duration_ticks then
        group.active = false
        Model.deactivate(group.warning)
        Model.deactivate(group.projectile)
        self:_spawn_ink_explosion(group.target_x_m, group.target_y_m, group.radius_m, tick)
      end
      if group.active then
        write = write + 1
        groups[write] = group
      end
    end
  end
  for i = write + 1, #groups do
    groups[i] = nil
  end
end

---@param event table
---@param tick integer
function Model:_apply_skill_cast(event, tick)
  local skill = event.skill
  if skill == Protocol.SKILLS.INK_BOMB then
    local start_x_m = event.x_m or 0
    local start_y_m = event.y_m or 0
    local target_x_m = event.target_x_m or start_x_m
    local target_y_m = event.target_y_m or start_y_m
    local radius_m = event.radius_m or Config.SKILLS.InkBomb.RADIUS_M
    local duration_ticks = event.duration_ticks or INK_BOMB_FLIGHT_TICKS
    local group = self:_create_ink_group(
      event.entity_id,
      start_x_m,
      start_y_m,
      target_x_m,
      target_y_m,
      radius_m,
      tick,
      duration_ticks
    )
    self._ink_groups[#self._ink_groups + 1] = group
  elseif skill == Protocol.SKILLS.MUD_SWAMP then
    local target_x_m = event.target_x_m or event.x_m or 0
    local target_y_m = event.target_y_m or event.y_m or 0
    local radius_m = event.radius_m or Config.SKILLS.MudSwamp.RADIUS_M
    local duration_ticks = event.duration_ticks or MUD_DURATION_TICKS
    local landing = self:_new_entry("MudSwampLanding", "MudSwampLanding")
    local backing = landing.backing
    backing.phase = "landing"
    backing.layer = "ground"
    backing.owner_id = event.entity_id
    backing.x_m = target_x_m
    backing.y_m = target_y_m
    backing.activation_ticks = MUD_LANDING_TICKS
    backing.remaining_ticks = duration_ticks
    backing.total_ticks = duration_ticks
    Model.set_flat_geometry(landing, radius_m, 0.06, 0.05)
    self._mud_entries[#self._mud_entries + 1] = {
      entry = landing,
      phase = "landing",
      owner_id = event.entity_id,
      entity_id = nil,
      total_ticks = duration_ticks,
      started_tick = tick,
      seen_gen = 0,
      active = true,
    }
  elseif skill == Protocol.SKILLS.FIRE_RING then
    local x_m = event.x_m or 0
    local y_m = event.y_m or 0
    local radius_m = event.radius_m or Config.SKILLS.FireRing.RADIUS_M
    local total_ticks = event.duration_ticks or FIRE_RING_EFFECT_TICKS
    local entry = self:_new_entry("FireRing", "FireRing")
    local backing = entry.backing
    backing.phase = "expanding"
    backing.layer = "ground"
    backing.owner_id = event.entity_id
    backing.x_m = x_m
    backing.y_m = y_m
    backing.remaining_ticks = total_ticks
    backing.total_ticks = total_ticks
    local progress = total_ticks > 0 and clamp(1 / total_ticks, 0, 1) or 1
    Model.set_expanding_ring_geometry(entry, radius_m, radius_m * progress, progress)
    self._effect_entries[#self._effect_entries + 1] = {
      entry = entry,
      kind = "FireRing",
      owner_id = event.entity_id,
      entity_id = nil,
      started_tick = tick,
      seen_gen = 0,
      active = true,
    }
  elseif skill == Protocol.SKILLS.SCALPEL then
    local total_ticks = event.duration_ticks or SCALPEL_EFFECT_TICKS
    local length_m = event.length_m or Config.SKILLS.Scalpel.LENGTH_M
    local width_m = event.width_m or Config.SKILLS.Scalpel.WIDTH_M
    local entry = self:_new_entry("ScalpelSlash", "ScalpelSlash")
    local backing = entry.backing
    backing.phase = "slash"
    backing.layer = "ground"
    backing.owner_id = event.entity_id
    backing.remaining_ticks = total_ticks
    backing.total_ticks = total_ticks
    backing.progress = total_ticks > 0 and clamp(1 / total_ticks, 0, 1) or 1
    Model.set_slash_geometry(
      entry,
      event.x_m or 0,
      event.y_m or 0,
      event.heading_rad or 0,
      length_m,
      width_m
    )
    self._effect_entries[#self._effect_entries + 1] = {
      entry = entry,
      kind = "ScalpelSlash",
      owner_id = event.entity_id,
      entity_id = nil,
      started_tick = tick,
      seen_gen = 0,
      active = true,
    }
  elseif skill == Protocol.SKILLS.AUTO_TURRET then
    local x_m = event.target_x_m or event.x_m or 0
    local y_m = event.target_y_m or event.y_m or 0
    local total_ticks = event.duration_ticks or TURRET_DURATION_TICKS
    local entry = self:_new_entry("AutoTurret", "AutoTurret")
    local backing = entry.backing
    backing.phase = "deploy"
    backing.layer = "entity"
    backing.owner_id = event.entity_id
    backing.color_index = 1
    backing.color = self._appearance:color(1)
    backing.range_radius_m = event.radius_m or Config.SKILLS.AutoTurret.ATTACK_RADIUS_M
    backing.remaining_ticks = total_ticks
    backing.total_ticks = total_ticks
    Model.set_sphere_geometry(entry, x_m, y_m, backing.diameter_m)
    self._turret_entries[#self._turret_entries + 1] = {
      entry = entry,
      owner_id = event.entity_id,
      entity_id = nil,
      started_tick = tick,
      seen_gen = 0,
      active = true,
    }
  elseif skill == Protocol.SKILLS.DISGUISE_MINE then
    local appearance_key = Config.SKILLS.DisguiseMine.DISGUISE_AS
    local x_m = event.target_x_m or event.x_m or 0
    local y_m = event.target_y_m or event.y_m or 0
    local total_ticks = event.duration_ticks
      or assert(math.tointeger(Config.SKILLS.DisguiseMine.DURATION_S * TICK_RATE))
    local entry = self:_new_entry("DisguiseMine", appearance_key, "DisguiseMine")
    local backing = entry.backing
    backing.phase = "placed"
    backing.layer = "entity"
    backing.owner_id = event.entity_id
    backing.disguised_as = appearance_key
    backing.remaining_ticks = total_ticks
    backing.total_ticks = total_ticks
    Model.set_sphere_geometry(entry, x_m, y_m, backing.diameter_m)
    self._mine_entries[#self._mine_entries + 1] = {
      entry = entry,
      owner_id = event.entity_id,
      entity_id = nil,
      started_tick = tick,
      seen_gen = 0,
      active = true,
    }
  elseif skill == Protocol.SKILLS.GOLDEN_BELL then
    local ticks = event.duration_ticks or GOLDEN_BELL_TICKS
    self:_upsert_shield(
      "GoldenBellShield",
      "GoldenBellShield",
      event.entity_id,
      event.x_m or 0,
      event.y_m or 0,
      ticks,
      Config.SNAKE.BASE_DIAMETER_M,
      0
    )
  end
end

---@param tick integer
---@param placed table[]
---@param generation integer
function Model:_reconcile_mud_swamps(tick, placed, generation)
  local entries = self._mud_entries
  local by_entity = self._mud_by_entity
  for i = 1, #placed do
    local source = placed[i]
    if source.kind == Protocol.PLACED_KINDS.MUD_SWAMP then
      local state = by_entity[source.entity_id]
      if state == nil then
        for j = 1, #entries do
          local candidate = entries[j]
          if candidate.active
            and candidate.entity_id == nil
            and candidate.owner_id == source.owner_id
          then
            state = candidate
            state.entity_id = source.entity_id
            by_entity[source.entity_id] = state
            break
          end
        end
      end
      if state == nil then
        local phase = (source.activation_ticks or 0) > 0 and "landing" or "active"
        local appearance_key = phase == "landing" and "MudSwampLanding" or "MudSwampPool"
        local entry = self:_new_entry(appearance_key, appearance_key)
        entry.backing.phase = phase
        entry.backing.layer = "ground"
        entry.backing.owner_id = source.owner_id
        entry.backing.entity_id = source.entity_id
        state = {
          entry = entry,
          phase = phase,
          owner_id = source.owner_id,
          entity_id = source.entity_id,
          total_ticks = MUD_DURATION_TICKS,
          started_tick = tick,
          seen_gen = 0,
          active = true,
        }
        entries[#entries + 1] = state
        by_entity[source.entity_id] = state
      end
      if state.active then
        local activation_ticks = source.activation_ticks or 0
        if state.phase == "landing" and activation_ticks == 0 then
          Model.deactivate(state.entry)
          local pool = self:_new_entry("MudSwampPool", "MudSwampPool")
          pool.backing.phase = "active"
          pool.backing.layer = "ground"
          pool.backing.owner_id = source.owner_id
          pool.backing.entity_id = source.entity_id
          pool.backing.activation_ticks = 0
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
        Model.set_flat_geometry(
          state.entry,
          source.radius_m,
          state.phase == "landing" and 0.06 or 0.04,
          0.06
        )
        state.seen_gen = generation
      end
    end
  end

  local write = 0
  for i = 1, #entries do
    local state = entries[i]
    if state.active then
      if state.entity_id ~= nil and state.seen_gen ~= generation then
        state.active = false
        Model.deactivate(state.entry)
        by_entity[state.entity_id] = nil
      elseif state.entity_id == nil and tick > state.started_tick then
        state.active = false
        Model.deactivate(state.entry)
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
  if total_ticks > 0 then
    backing.progress = clamp((total_ticks - source.remaining_ticks + 1) / total_ticks, 0, 1)
  else
    backing.progress = 1
  end
  if kind == "FireRing" then
    local radius_m = source.radius_m
    local progress = backing.progress
    Model.set_expanding_ring_geometry(entry, radius_m, radius_m * progress, progress)
  else
    Model.set_slash_geometry(
      entry,
      source.x_m,
      source.y_m,
      source.heading_rad,
      source.length_m,
      source.width_m
    )
  end
  state.seen_gen = generation
end

---@param tick integer
---@param effects table[]
---@param generation integer
function Model:_reconcile_effects(tick, effects, generation)
  local entries = self._effect_entries
  local by_entity = self._effect_by_entity
  for i = 1, #effects do
    local source = effects[i]
    local kind = source.kind
    if kind == Protocol.EFFECT_KINDS.FIRE_RING or kind == Protocol.EFFECT_KINDS.SCALPEL_SLASH then
      local state = by_entity[source.entity_id]
      if state == nil then
        for j = 1, #entries do
          local candidate = entries[j]
          if candidate.active
            and candidate.entity_id == nil
            and candidate.owner_id == source.owner_id
            and ((kind == Protocol.EFFECT_KINDS.FIRE_RING and candidate.kind == "FireRing")
              or (kind == Protocol.EFFECT_KINDS.SCALPEL_SLASH and candidate.kind == "ScalpelSlash"))
          then
            state = candidate
            state.entity_id = source.entity_id
            by_entity[source.entity_id] = state
            break
          end
        end
      end
      if state == nil then
        local visual_kind = kind == Protocol.EFFECT_KINDS.FIRE_RING and "FireRing" or "ScalpelSlash"
        local entry = self:_new_entry(visual_kind, visual_kind)
        local backing = entry.backing
        backing.phase = visual_kind == "FireRing" and "expanding" or "slash"
        backing.layer = "ground"
        backing.owner_id = source.owner_id
        backing.entity_id = source.entity_id
        backing.total_ticks = visual_kind == "FireRing" and FIRE_RING_EFFECT_TICKS or SCALPEL_EFFECT_TICKS
        state = {
          entry = entry,
          kind = visual_kind,
          owner_id = source.owner_id,
          entity_id = source.entity_id,
          started_tick = tick,
          seen_gen = 0,
          active = true,
        }
        entries[#entries + 1] = state
        by_entity[source.entity_id] = state
      end
      if state.active then
        Model._update_effect_state(state.kind, source, state, generation)
      end
    end
  end

  local write = 0
  for i = 1, #entries do
    local state = entries[i]
    if state.active then
      if state.entity_id ~= nil and state.seen_gen ~= generation then
        state.active = false
        Model.deactivate(state.entry)
        by_entity[state.entity_id] = nil
      elseif state.entity_id == nil and tick > state.started_tick then
        state.active = false
        Model.deactivate(state.entry)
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

---@param event table
function Model:_apply_skill_expire(event)
  local entity_id = event.entity_id
  local mud = self._mud_by_entity[entity_id]
  if mud ~= nil and mud.active then
    mud.active = false
    Model.deactivate(mud.entry)
    self._mud_by_entity[entity_id] = nil
  end
  for i = 1, #self._mud_entries do
    local state = self._mud_entries[i]
    if state.active then
      if state.entity_id == entity_id or (state.entity_id == nil and state.owner_id == entity_id) then
        state.active = false
        Model.deactivate(state.entry)
      end
    end
  end
  local effect = self._effect_by_entity[entity_id]
  if effect ~= nil and effect.active then
    effect.active = false
    Model.deactivate(effect.entry)
    self._effect_by_entity[entity_id] = nil
  end
  for i = 1, #self._effect_entries do
    local state = self._effect_entries[i]
    if state.active and state.entity_id == entity_id then
      state.active = false
      Model.deactivate(state.entry)
    end
  end
  local turret = self._turret_by_entity[entity_id]
  if turret ~= nil and turret.active then
    turret.active = false
    Model.deactivate(turret.entry)
    self._turret_by_entity[entity_id] = nil
  end
  for i = 1, #self._turret_entries do
    local state = self._turret_entries[i]
    if state.active and state.entity_id == entity_id then
      state.active = false
      Model.deactivate(state.entry)
    end
  end
  local mine = self._mine_by_entity[entity_id]
  if mine ~= nil and mine.active then
    mine.active = false
    Model.deactivate(mine.entry)
    self._mine_by_entity[entity_id] = nil
  end
  for i = 1, #self._mine_entries do
    local state = self._mine_entries[i]
    if state.active
      and (state.entity_id == entity_id
        or (state.entity_id == nil and state.owner_id == entity_id))
    then
      state.active = false
      Model.deactivate(state.entry)
    end
  end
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
  local map = kind == "GoldenBellShield" and self._golden_shields or self._protection_shields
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
    entry.backing.phase = "active"
    entry.backing.layer = "shield"
    entry.backing.entity_id = entity_id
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
  local full_ticks = kind == "GoldenBellShield" and GOLDEN_BELL_TICKS or SPAWN_PROTECTION_TICKS
  backing.total_ticks = full_ticks
  backing.progress = clamp((full_ticks - ticks + 1) / full_ticks, 0, 1)
  Model.set_shield_geometry(state.entry, snake_diameter_m, x_m, y_m, kind == "GoldenBellShield")
  state.seen_gen = generation
  return state
end

---@param snakes table[]
---@param generation integer
function Model:_reconcile_snakes(snakes, generation)
  local formulas = Kernel.Formulas
  for i = 1, #snakes do
    local snake = snakes[i]
    local buffs = snake.buffs or EMPTY
    local attributes = snake.attributes or EMPTY
    local diameter_m = formulas.effectiveDiameterM(
      attributes.size_tier or 0,
      0,
      (buffs.giantize_ticks or 0) > 0
    )
    self:_upsert_shield(
      "GoldenBellShield",
      "GoldenBellShield",
      snake.entity_id,
      snake.x_m,
      snake.y_m,
      buffs.golden_bell_ticks or 0,
      diameter_m,
      generation
    )
    self:_upsert_shield(
      "SpawnProtectionShield",
      "SpawnProtection",
      snake.entity_id,
      snake.x_m,
      snake.y_m,
      buffs.protection_ticks or 0,
      diameter_m,
      generation
    )
  end

  local entries = self._shield_entries
  local write = 0
  for i = 1, #entries do
    local state = entries[i]
    if state.active then
      if state.seen_gen ~= generation then
        state.active = false
        Model.deactivate(state.entry)
        local map = state.kind == "GoldenBellShield" and self._golden_shields or self._protection_shields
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
  local backing = entry.backing
  backing.phase = "attacking"
  backing.layer = "effect"
  backing.owner_id = state.owner_id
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
  self._transients[#self._transients + 1] = {
    entry = entry,
    active = true,
    phase = "attack",
    expires_tick = tick + TURRET_ATTACK_TICKS,
    total_ticks = TURRET_ATTACK_TICKS,
    max_radius_m = 0,
  }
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

---@param tick integer
---@param placed table[]
---@param generation integer
function Model:_reconcile_turrets(tick, placed, generation)
  local entries = self._turret_entries
  local by_entity = self._turret_by_entity
  for i = 1, #placed do
    local source = placed[i]
    if source.kind == Protocol.PLACED_KINDS.AUTO_TURRET then
      local state = by_entity[source.entity_id]
      if state == nil then
        for j = 1, #entries do
          local candidate = entries[j]
          if candidate.active
            and candidate.entity_id == nil
            and candidate.owner_id == source.owner_id
          then
            state = candidate
            state.entity_id = source.entity_id
            by_entity[source.entity_id] = state
            break
          end
        end
      end
      if state == nil then
        local entry = self:_new_entry("AutoTurret", "AutoTurret")
        entry.backing.phase = "deploy"
        entry.backing.layer = "entity"
        entry.backing.owner_id = source.owner_id
        entry.backing.entity_id = source.entity_id
        state = {
          entry = entry,
          owner_id = source.owner_id,
          entity_id = source.entity_id,
          x_m = source.x_m,
          y_m = source.y_m,
          started_tick = tick,
          seen_gen = 0,
          active = true,
        }
        entries[#entries + 1] = state
        by_entity[source.entity_id] = state
      end
      if state.active then
        local backing = state.entry.backing
        backing.entity_id = source.entity_id
        backing.owner_id = source.owner_id
        backing.color_index = source.color_index
        backing.color = self._appearance:color(source.color_index)
        backing.remaining_ticks = source.remaining_ticks
        backing.total_ticks = TURRET_DURATION_TICKS
        backing.range_radius_m = source.radius_m
        backing.activation_ticks = source.activation_ticks or 0
        backing.cooldown_ticks = source.cooldown_ticks or 0
        backing.phase = (source.activation_ticks or 0) > 0 and "deploy" or "active"
        Model.set_sphere_geometry(state.entry, source.x_m, source.y_m, backing.diameter_m)
        state.x_m = source.x_m
        state.y_m = source.y_m
        state.seen_gen = generation
        self:_resolve_pending_attacks(state, tick)
      end
    end
  end

  local write = 0
  for i = 1, #entries do
    local state = entries[i]
    if state.active then
      if state.entity_id ~= nil and state.seen_gen ~= generation then
        state.active = false
        Model.deactivate(state.entry)
        by_entity[state.entity_id] = nil
      elseif state.entity_id == nil and tick > state.started_tick then
        state.active = false
        Model.deactivate(state.entry)
      else
        write = write + 1
        entries[write] = state
      end
    end
  end
  for i = write + 1, #entries do
    entries[i] = nil
  end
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

---@param tick integer
---@param placed table[]
---@param generation integer
function Model:_reconcile_mines(tick, placed, generation)
  local entries = self._mine_entries
  local by_entity = self._mine_by_entity
  local default_appearance_key = Config.SKILLS.DisguiseMine.DISGUISE_AS
  for i = 1, #placed do
    local source = placed[i]
    if source.kind == Protocol.PLACED_KINDS.DISGUISE_MINE then
      local appearance_key = source.disguise_as or default_appearance_key
      local state = by_entity[source.entity_id]
      if state == nil then
        for j = 1, #entries do
          local candidate = entries[j]
          if candidate.active
            and candidate.entity_id == nil
            and candidate.owner_id == source.owner_id
          then
            state = candidate
            state.entity_id = source.entity_id
            by_entity[source.entity_id] = state
            break
          end
        end
      end
      if state == nil then
        local entry = self:_new_entry("DisguiseMine", appearance_key, "DisguiseMine")
        entry.backing.phase = "placed"
        entry.backing.layer = "entity"
        entry.backing.owner_id = source.owner_id
        entry.backing.entity_id = source.entity_id
        entry.backing.disguised_as = appearance_key
        state = {
          entry = entry,
          owner_id = source.owner_id,
          entity_id = source.entity_id,
          started_tick = tick,
          seen_gen = 0,
          active = true,
        }
        entries[#entries + 1] = state
        by_entity[source.entity_id] = state
      end
      if state.active then
        local backing = state.entry.backing
        backing.entity_id = source.entity_id
        backing.owner_id = source.owner_id
        backing.remaining_ticks = source.remaining_ticks
        backing.activation_ticks = source.activation_ticks or 0
        backing.disguised_as = appearance_key
        backing.appearance_key = appearance_key
        Model.set_sphere_geometry(state.entry, source.x_m, source.y_m, backing.diameter_m)
        state.seen_gen = generation
      end
    end
  end

  local write = 0
  for i = 1, #entries do
    local state = entries[i]
    if state.active then
      if state.entity_id ~= nil and state.seen_gen ~= generation then
        state.active = false
        Model.deactivate(state.entry)
        by_entity[state.entity_id] = nil
      elseif state.entity_id == nil and tick > state.started_tick then
        state.active = false
        Model.deactivate(state.entry)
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
  if self._tick >= 0 and tick < self._tick then
    return false
  end
  self._tick = tick
  self._snapshot_gen = self._snapshot_gen + 1
  local generation = self._snapshot_gen
  self:_advance_transients(tick)
  self:_reconcile_snakes(snapshot.snakes or EMPTY, generation)
  self:_reconcile_ink_bombs(tick, snapshot.projectiles or EMPTY, generation)
  self:_reconcile_mud_swamps(tick, snapshot.placed or EMPTY, generation)
  self:_reconcile_effects(tick, snapshot.effects or EMPTY, generation)
  self:_reconcile_turrets(tick, snapshot.placed or EMPTY, generation)
  self:_reconcile_mines(tick, snapshot.placed or EMPTY, generation)
  self:_refresh_view()
  return true
end

---@param message table
---@return boolean
function Model:receive_message(message)
  if type(message) ~= "table" then
    return false
  end
  if message.type == Protocol.MESSAGE_TYPES.SNAPSHOT then
    return self:apply_snapshot(message)
  elseif message.type == Protocol.MESSAGE_TYPES.EVENT then
    return self:apply_events(message.events or EMPTY)
  end
  return false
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
