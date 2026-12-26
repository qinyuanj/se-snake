-- 战场实体与视觉反馈描述模型：零引擎全局（实际 RenderUnit 仅在宿主适配层创建销毁），
-- 纯表现模型只消费客户端快照与领域事件，不自行判定命中、伤害或击杀结果。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local VisualConfig = require("client.arena_view.visual_config")

local Config, Formulas, freeze = Kernel.Config, Kernel.Formulas, Kernel.freeze
local TICK_RATE, SKILLS, P_SKILLS = Config.TICK_RATE, Config.SKILLS, Protocol.SKILLS
local RO_PREFIX, BASE_D, HELD_SKILL_CLEARANCE_M = "视觉反馈只读视图，禁止修改字段: ", Config.SNAKE.BASE_DIAMETER_M, 0.6
local MINE_APP = SKILLS.DisguiseMine.DISGUISE_AS

local function ro(t)
  return freeze(t, RO_PREFIX, true)
end

local function t(s)
  return assert(math.tointeger(s * TICK_RATE))
end

local EMPTY = ro({})
local TICKS = {
  ink_flight = t(SKILLS.InkBomb.FLIGHT_S), mud_landing = t(SKILLS.MudSwamp.LANDING_S),
  mud_duration = t(SKILLS.MudSwamp.DURATION_S), fire_ring = t(SKILLS.FireRing.EXPAND_EFFECT_DURATION_S),
  scalpel = t(SKILLS.Scalpel.SLASH_EFFECT_DURATION_S), turret = t(SKILLS.AutoTurret.DURATION_S),
  golden_bell = t(SKILLS.GoldenBell.DURATION_S), spawn_prot = t(Config.SPAWN.PROTECTION_S),
  mine = t(SKILLS.DisguiseMine.DURATION_S),
  -- 仅视觉脉冲回退值，不参与权威攻击间隔或命中判定；权威时长优先读取事件 duration_ticks。
  turret_attack = VisualConfig.TIMING.AutoTurretAttackTicks,
  -- 墨汁炸弹爆炸为服务端瞬发判定，该时长仅控制客户端爆炸视觉淡出。
  explosion = VisualConfig.TIMING.InkBombExplosionTicks,
}

local APPEARANCE_FIELDS = {
  "appearance_key", "shape", "model_id", "mesh_id", "fallback_mesh_id", "using_fallback",
  "effect_id", "audio_id", "icon_id", "color", "alpha", "tint_color", "material_key",
  "skin_mode", "diameter_m", "center_height_m", "ground_m",
}
local SHIELD_SPECS = {
  { "golden_shield", "GoldenBellShield", "GoldenBellShield" },
  { "protection_shield", "SpawnProtectionShield", "SpawnProtection" },
}
local EFFECT_VISUAL_KINDS = {
  [Protocol.EFFECT_KINDS.FIRE_RING] = "FireRing", [Protocol.EFFECT_KINDS.SCALPEL_SLASH] = "ScalpelSlash",
}
local EXPIRE_POOLS = { { "mud", true }, { "effect", false }, { "turret", false }, { "mine", true } }
local POOL_NAMES = { "ink", "mud", "effect", "turret", "mine", "golden_shield", "protection_shield" }
local SWEEP_POOLS = { "golden_shield", "protection_shield", "mud", "turret", "mine" }
local CAST_SPECS = {
  [P_SKILLS.MUD_SWAMP] = { "mud", "MudSwampLanding", "landing", "ground", nil, TICKS.mud_duration },
  [P_SKILLS.FIRE_RING] = { "effect", "FireRing", "expanding", "ground", "FireRing", TICKS.fire_ring },
  [P_SKILLS.SCALPEL] = { "effect", "ScalpelSlash", "slash", "ground", "ScalpelSlash", TICKS.scalpel },
  [P_SKILLS.AUTO_TURRET] = { "turret", "AutoTurret", "deploy", "entity", nil, TICKS.turret },
  [P_SKILLS.DISGUISE_MINE] = { "mine", "DisguiseMine", "placed", "entity", nil, TICKS.mine, MINE_APP, "DisguiseMine" },
}

local function clamp(value, lower, upper)
  if value < lower then return lower end
  if value > upper then return upper end
  return value
end

local function snake_diameter_m(snake)
  local attrs, buffs = snake.attributes, snake.buffs
  return Formulas.effectiveDiameterM(
    attrs ~= nil and attrs.size_tier or 0, 0, buffs ~= nil and (buffs.giantize_ticks or 0) > 0
  )
end

local function new_entry(self, kind, phase, layer, owner_id, app_key, res_key)
  local next_id, resolved_key = self._next_id + 1, app_key or kind
  self._next_id = next_id
  local appearance = self._appearance:resolve(resolved_key)
  local b = { id = next_id, kind = kind, active = true, phase = phase, layer = layer, owner_id = owner_id }
  for i = 1, #APPEARANCE_FIELDS do b[APPEARANCE_FIELDS[i]] = appearance[APPEARANCE_FIELDS[i]] end
  if res_key ~= nil and res_key ~= resolved_key then
    local res = self._appearance:resolve(res_key)
    b.effect_id, b.audio_id, b.icon_id = res.effect_id, res.audio_id, res.icon_id
  end
  local entry = { id = next_id, kind = kind, backing = b, view = ro(b), active = true, seen_generation = 0 }
  self._entries[#self._entries + 1] = entry
  return entry
end

local function ensure_entry(self, map, key, kind, layer, app_key)
  local entry = map[key]
  if entry == nil then
    entry = new_entry(self, kind, nil, layer, nil, app_key)
    map[key] = entry
  end
  return entry
end

local function deactivate(entry)
  if entry == nil or not entry.active then return end
  entry.active, entry.backing.active = false, false
end

local function set_box_geom(b, r, cr, h, sx, sy, sz)
  b.radius_m, b.current_radius_m, b.height_m = r, cr, h
  b.scale_x_m, b.scale_y_m, b.scale_z_m = sx, sy, sz
end

local function set_sphere_geom(b, x_m, y_m, d, height_m)
  local r, h = d / 2, height_m ~= nil and height_m or (b.ground_m + b.center_height_m)
  b.x_m, b.y_m = x_m, y_m
  set_box_geom(b, r, r, h, d, d, d)
end

local function set_segment_geom(b, ox, oy, tx, ty, heading_rad, len, width_m, height_m, set_cr)
  local half_w = width_m * 0.5
  b.origin_x_m, b.origin_y_m, b.target_x_m, b.target_y_m = ox, oy, tx, ty
  b.x_m, b.y_m, b.heading_rad = (ox + tx) * 0.5, (oy + ty) * 0.5, heading_rad
  b.length_m, b.width_m, b.radius_m, b.height_m = len, width_m, half_w, height_m
  if set_cr then b.current_radius_m = half_w end
  b.scale_x_m, b.scale_y_m, b.scale_z_m = len, width_m, width_m
end

local function write_effect_geom(b, is_ring, x_m, y_m, radius_m, heading, len, width_m, progress)
  b.progress = progress
  if is_ring then
    local cr = radius_m * progress
    set_box_geom(b, radius_m, cr, 0.06, cr * 2, 0.05, cr * 2)
  else
    set_segment_geom(
      b, x_m, y_m, x_m + math.cos(heading) * len, y_m + math.sin(heading) * len, heading, len, width_m, 0.5, true
    )
  end
end

local function compact_views(entries, views)
  local write = 0
  for i = 1, #entries do
    local entry = entries[i]
    if entry.active then
      write = write + 1
      entries[write], views[write] = entry, entry.view
    end
  end
  for i = write + 1, #entries do entries[i] = nil end
  for i = write + 1, #views do views[i] = nil end
end

---@alias EM1 { _appearance: table, _generation: integer, _next_id: integer, _entries: table[], _descriptors: table[] }
---@alias EM2 { _descriptor_view: table, _heads: table<integer, table>, _segments: table<integer, table[]> }
---@alias EM3 { _held_skills: table<integer, table>, _pickups: table<integer, table>, _maps_by_kind: table }
---@class ClientEntityModel: EM1, EM2, EM3
local EntityModel = {}
EntityModel.__index = EntityModel

---@param options table?
---@return ClientEntityModel
function EntityModel.new(options)
  local opts = type(options) == "table" and options or EMPTY
  local descriptors, heads, held_skills, pickups = {}, {}, {}, {}
  return setmetatable({
    _appearance = opts.appearance, _generation = 0, _next_id = 0,
    _entries = {}, _descriptors = descriptors, _descriptor_view = ro(descriptors),
    _heads = heads, _segments = {}, _held_skills = held_skills, _pickups = pickups,
    _maps_by_kind = { SnakeHead = heads, HeldSkill = held_skills, Pickup = pickups },
  }, EntityModel)
end

---@param view table
---@return table
function EntityModel:sync(view)
  self._generation = self._generation + 1
  local gen, appearance = self._generation, self._appearance
  local snakes, pickups = view ~= nil and view.snakes or EMPTY, view ~= nil and view.pickups or EMPTY

  for i = 1, #snakes do
    local snake = snakes[i]
    local eid, d, color = snake.entity_id, snake_diameter_m(snake), appearance:color(snake.color_index)
    local head = ensure_entry(self, self._heads, eid, "SnakeHead")
    local hb = head.backing
    hb.entity_id, hb.owner_id, hb.color_index = eid, eid, snake.color_index
    hb.heading_rad, hb.color, head.seen_generation = snake.heading_rad, color, gen
    set_sphere_geom(hb, snake.x_m, snake.y_m, d, d / 2)

    local segments = self._segments[eid]
    if segments == nil then
      segments = {}
      self._segments[eid] = segments
    end
    local snake_segments = snake.segments
    for j = 1, #snake_segments do
      local seg_entry, seg = ensure_entry(self, segments, j, "SnakeSegment"), snake_segments[j]
      local sb = seg_entry.backing
      sb.entity_id, sb.owner_id, sb.segment_index, sb.color_index, sb.color = eid, eid, j, snake.color_index, color
      set_sphere_geom(sb, seg.x_m, seg.y_m, d, d / 2)
      seg_entry.seen_generation = gen
    end
    for j = #snake_segments + 1, #segments do
      deactivate(segments[j])
      segments[j] = nil
    end
    local held = self._held_skills[eid]
    if snake.held_skill ~= nil then
      if held == nil or held.backing.skill ~= snake.held_skill then
        deactivate(held)
        held = new_entry(self, "HeldSkill", nil, "overhead", eid, snake.held_skill)
        self._held_skills[eid] = held
      end
      local kb = held.backing
      kb.entity_id, kb.owner_id, kb.skill, held.seen_generation = eid, eid, snake.held_skill, gen
      set_sphere_geom(kb, snake.x_m, snake.y_m, kb.diameter_m, d + HELD_SKILL_CLEARANCE_M + kb.diameter_m / 2)
    elseif held ~= nil then
      deactivate(held)
      self._held_skills[eid] = nil
    end
  end
  for i = 1, #pickups do
    local p = pickups[i]
    local entry = ensure_entry(self, self._pickups, p.entity_id, "Pickup", "ground", p.pickup_kind)
    local pb = entry.backing
    pb.entity_id, pb.pickup_kind, pb.pool, entry.seen_generation = p.entity_id, p.pickup_kind, p.pool, gen
    set_sphere_geom(pb, p.x_m, p.y_m, pb.diameter_m, nil)
  end
  local entries, maps = self._entries, self._maps_by_kind
  for i = 1, #entries do
    local entry = entries[i]
    if entry.active and entry.seen_generation ~= gen then
      deactivate(entry)
      local eid, map = entry.backing.entity_id, maps[entry.kind]
      if map ~= nil then map[eid] = nil end
      if entry.kind == "SnakeHead" then self._segments[eid] = nil end
    end
  end
  compact_views(entries, self._descriptors)
  return self._descriptor_view
end

---@return table
local function add_tracked(model, list, kind, phase, layer, owner_id, tick, track_kind, app_key, res_key)
  local state = {
    entry = new_entry(model, kind, phase, layer, owner_id, app_key, res_key),
    kind = track_kind, owner_id = owner_id, entity_id = nil, started_tick = tick, seen_gen = 0, active = true,
  }
  list[#list + 1] = state
  return state
end

local function spawn_transient(model, kind, phase, layer, owner_id, tick, dur, max_radius_m)
  local entry = new_entry(model, kind, phase, layer, owner_id)
  local b = entry.backing
  b.remaining_ticks, b.total_ticks, b.progress = dur, dur, 0
  model._transients[#model._transients + 1] = {
    entry = entry, active = true, phase = phase,
    expires_tick = tick + dur, total_ticks = dur, max_radius_m = max_radius_m,
  }
  return b
end

local function advance_transients(model, tick)
  local transients, write = model._transients, 0
  for i = 1, #transients do
    local tr = transients[i]
    if tr.active then
      local remaining = tr.expires_tick - tick
      if remaining <= 0 then
        deactivate(tr.entry)
        tr.active = false
      else
        local b, total = tr.entry.backing, tr.total_ticks
        local progress = total > 0 and clamp((total - remaining + 1) / total, 0, 1) or 1
        b.remaining_ticks, b.progress = remaining, progress
        if tr.phase == "explosion" then
          local r = tr.max_radius_m * progress
          b.current_radius_m, b.scale_x_m, b.scale_z_m = r, r * 2, r * 2
        end
        write = write + 1
        transients[write] = tr
      end
    end
  end
  for i = write + 1, #transients do transients[i] = nil end
end

local function upsert_tracked(model, pool, source, tick, gen, vkind, sync_fn)
  local entity_id = source.entity_id
  local state = pool.by_id[entity_id]
  if state == nil then
    local owner_id, list = source.owner_id, pool.list
    for i = 1, #list do
      local c = list[i]
      if c.active and c.entity_id == nil and c.owner_id == owner_id and (vkind == nil or c.kind == vkind) then
        c.entity_id, pool.by_id[entity_id], state = entity_id, c, c
        break
      end
    end
  end
  if state == nil then
    local created = sync_fn(model, nil, source, tick, pool.list)
    created.entity_id, pool.by_id[entity_id], state = entity_id, created, created
  elseif state.active then
    sync_fn(model, state, source, tick, pool.list)
  else
    return
  end
  state.seen_gen = gen
  if state.entry ~= nil then
    local b = state.entry.backing
    b.entity_id, b.owner_id, b.remaining_ticks = entity_id, source.owner_id, source.remaining_ticks
  end
end

local function sweep_pool(model, pool, gen, tick, cutoff_tick, is_ink, on_deactivate)
  local list, by_id, write = pool.list, pool.by_id, 0
  for i = 1, #list do
    local state = list[i]
    if state.active then
      local entity_id = state.entity_id
      local remove
      if entity_id ~= nil then
        remove = state.seen_gen ~= gen
      elseif is_ink then
        remove = tick >= state.started_tick + state.duration_ticks
      else
        remove = cutoff_tick > state.started_tick
      end
      if remove then
        state.active = false
        deactivate(state.entry)
        if entity_id ~= nil then by_id[entity_id] = nil end
        if on_deactivate ~= nil then on_deactivate(model, state, tick) end
      else
        write = write + 1
        list[write] = state
      end
    end
  end
  for i = write + 1, #list do list[i] = nil end
end

local function expire_pool(pool, entity_id, match_owner)
  pool.by_id[entity_id] = nil
  local list = pool.list
  for i = 1, #list do
    local s = list[i]
    if s.active and (s.entity_id == entity_id or (match_owner and s.entity_id == nil and s.owner_id == entity_id)) then
      s.active = false
      deactivate(s.entry)
    end
  end
end

local function sync_ink_group(model, group, src, tick, list)
  local owner_id = src.owner_id or src.entity_id
  local eid = src.owner_id ~= nil and src.entity_id or nil
  local sx, sy = src.x_m or 0, src.y_m or 0
  local tx, ty = src.target_x_m or sx, src.target_y_m or sy
  local radius_m = src.radius_m or SKILLS.InkBomb.RADIUS_M
  if group == nil then
    group = {
      active = true, owner_id = owner_id, entity_id = nil, started_tick = tick,
      duration_ticks = src.duration_ticks or TICKS.ink_flight, seen_gen = 0,
      warning = new_entry(model, "InkBombWarning", "flight", "ground", owner_id),
      projectile = new_entry(model, "InkBombProjectile", "flight", "fx", owner_id),
    }
    list[#list + 1] = group
  end
  group.target_x_m, group.target_y_m, group.radius_m = tx, ty, radius_m
  local wb, pb = group.warning.backing, group.projectile.backing
  wb.entity_id, wb.x_m, wb.y_m, wb.remaining_ticks = eid, tx, ty, src.remaining_ticks
  set_box_geom(wb, radius_m, radius_m, 0.06, radius_m * 2, 0.05, radius_m * 2)
  pb.entity_id, pb.target_x_m, pb.target_y_m, pb.remaining_ticks = eid, tx, ty, src.remaining_ticks
  set_sphere_geom(pb, sx, sy, pb.diameter_m, nil)
  return group
end

local function deactivate_ink_group(model, group, tick)
  deactivate(group.warning)
  deactivate(group.projectile)
  local dur = TICKS.explosion
  local r = group.radius_m / dur
  local b = spawn_transient(model, "InkBombExplosion", "explosion", "ground", nil, tick, dur, group.radius_m)
  b.x_m, b.y_m = group.target_x_m, group.target_y_m
  set_box_geom(b, group.radius_m, r, 0.08, r * 2, 0.08, r * 2)
end

local function sync_mud_state(model, state, source, tick, list)
  local act, cur = source.activation_ticks or 0, state
  if cur == nil then
    local phase = act > 0 and "landing" or "active"
    local kind = phase == "landing" and "MudSwampLanding" or "MudSwampPool"
    local created = add_tracked(model, list, kind, phase, "ground", source.owner_id, tick)
    created.phase, created.total_ticks, cur = phase, TICKS.mud_duration, created
  end
  if cur.phase == "landing" and act == 0 then
    deactivate(cur.entry)
    cur.entry = new_entry(model, "MudSwampPool", "active", "ground", source.owner_id)
    cur.phase, cur.started_tick = "active", tick
  end
  local b, d = cur.entry.backing, source.radius_m * 2
  b.x_m, b.y_m, b.activation_ticks, b.total_ticks = source.x_m, source.y_m, act, cur.total_ticks
  set_box_geom(b, source.radius_m, source.radius_m, cur.phase == "landing" and 0.06 or 0.04, d, 0.06, d)
  return cur
end

local function sync_effect_state(model, state, source, tick, list)
  local cur = state
  if cur == nil then
    local vkind = EFFECT_VISUAL_KINDS[source.kind]
    local is_ring = vkind == "FireRing"
    local phase = is_ring and "expanding" or "slash"
    local created = add_tracked(model, list, vkind, phase, "ground", source.owner_id, tick, vkind)
    created.entry.backing.total_ticks, cur = is_ring and TICKS.fire_ring or TICKS.scalpel, created
  end
  local b = cur.entry.backing
  local total = b.total_ticks or 0
  local progress = total > 0 and clamp((total - source.remaining_ticks + 1) / total, 0, 1) or 1
  write_effect_geom(
    b, cur.kind == "FireRing", source.x_m, source.y_m, source.radius_m,
    source.heading_rad, source.length_m, source.width_m, progress
  )
  return cur
end

local function spawn_turret_attack(model, state, event, tick)
  local dur = TICKS.turret_attack
  local b = spawn_transient(model, "AutoTurretAttack", "attacking", "effect", state.owner_id, tick, dur, 0)
  local dx, dy = event.x_m - state.x_m, event.y_m - state.y_m
  local len = math.sqrt(dx * dx + dy * dy)
  b.entity_id, b.victim_id, b.color = state.entity_id, event.victim_id, state.entry.backing.color
  set_segment_geom(
    b, state.x_m, state.y_m, event.x_m, event.y_m,
    len > 0 and math.atan(dy, dx) or 0, len, b.diameter_m or 0.45, 0.45, false
  )
end

local function flush_pending_attacks(model, state, tick)
  local pending, write = model._pending_attacks, 0
  for i = 1, #pending do
    local attack = pending[i]
    if state ~= nil and attack.turret_entity_id == state.entity_id then
      spawn_turret_attack(model, state, attack, tick)
    elseif state ~= nil or attack.tick + TICKS.turret_attack >= tick then
      write = write + 1
      pending[write] = attack
    end
  end
  for i = write + 1, #pending do pending[i] = nil end
end

local function sync_turret_state(model, state, source, tick, list)
  local cur = state
  if cur == nil then
    local created = add_tracked(model, list, "AutoTurret", "deploy", "entity", source.owner_id, tick)
    created.entity_id, cur = source.entity_id, created
  end
  local act, b = source.activation_ticks or 0, cur.entry.backing
  b.color_index, b.color = source.color_index, model._appearance:color(source.color_index)
  b.total_ticks, b.range_radius_m = TICKS.turret, source.radius_m
  b.activation_ticks, b.cooldown_ticks, b.phase = act, source.cooldown_ticks or 0, act > 0 and "deploy" or "active"
  set_sphere_geom(b, source.x_m, source.y_m, b.diameter_m, nil)
  cur.x_m, cur.y_m = source.x_m, source.y_m
  flush_pending_attacks(model, cur, tick)
  return cur
end

local function sync_mine_state(model, state, source, tick, list)
  local app_key, cur, owner = source.disguise_as or MINE_APP, state, source.owner_id
  if cur == nil then
    cur = add_tracked(model, list, "DisguiseMine", "placed", "entity", owner, tick, nil, app_key, "DisguiseMine")
  end
  local b = cur.entry.backing
  b.activation_ticks, b.disguised_as, b.appearance_key = source.activation_ticks or 0, app_key, app_key
  set_sphere_geom(b, source.x_m, source.y_m, b.diameter_m, nil)
  return cur
end

local PLACED_SPECS = {
  [Protocol.PLACED_KINDS.MUD_SWAMP] = { "mud", sync_mud_state },
  [Protocol.PLACED_KINDS.AUTO_TURRET] = { "turret", sync_turret_state },
  [Protocol.PLACED_KINDS.DISGUISE_MINE] = { "mine", sync_mine_state },
}

local function upsert_shield(model, is_golden, entity_id, x_m, y_m, ticks_left, diameter_m, gen)
  local s = SHIELD_SPECS[is_golden and 1 or 2]
  local pool = model._pools[s[1]]
  local state = pool.by_id[entity_id]
  if ticks_left <= 0 then
    if state ~= nil and state.active then
      state.active, pool.by_id[entity_id] = false, nil
      deactivate(state.entry)
    end
    return
  end
  if state == nil then
    local created = add_tracked(model, pool.list, s[2], "active", "shield", nil, 0, s[2], s[3])
    created.entity_id, pool.by_id[entity_id], state = entity_id, created, created
  end
  local b, full = state.entry.backing, is_golden and TICKS.golden_bell or TICKS.spawn_prot
  local shield_d = diameter_m * (is_golden and 1.8 or 1.55)
  local r = shield_d * 0.5
  b.entity_id, b.phase, b.remaining_ticks, b.total_ticks = entity_id, "active", ticks_left, full
  b.progress, b.x_m, b.y_m, b.snake_diameter_m = clamp((full - ticks_left + 1) / full, 0, 1), x_m, y_m, diameter_m
  set_box_geom(b, r, r, diameter_m * 0.5, shield_d, shield_d, shield_d)
  state.seen_gen = gen
end

local function apply_skill_cast(model, e, tick)
  local skill, owner_id = e.skill, e.entity_id
  if skill == P_SKILLS.INK_BOMB then
    sync_ink_group(model, nil, e, tick, model._pools.ink.list)
    return
  end
  if skill == P_SKILLS.GOLDEN_BELL then
    upsert_shield(model, true, owner_id, e.x_m or 0, e.y_m or 0, e.duration_ticks or TICKS.golden_bell, BASE_D, 0)
    return
  end
  local s = CAST_SPECS[skill]
  if s == nil then return end
  local total = e.duration_ticks or s[6]
  local state = add_tracked(model, model._pools[s[1]].list, s[2], s[3], s[4], owner_id, tick, s[5], s[7], s[8])
  local b, tx, ty = state.entry.backing, e.target_x_m or e.x_m or 0, e.target_y_m or e.y_m or 0
  b.remaining_ticks, b.total_ticks = total, total
  if skill == P_SKILLS.MUD_SWAMP then
    local r = e.radius_m or SKILLS.MudSwamp.RADIUS_M
    b.x_m, b.y_m, b.activation_ticks, state.phase, state.total_ticks = tx, ty, TICKS.mud_landing, "landing", total
    set_box_geom(b, r, r, 0.06, r * 2, 0.05, r * 2)
  elseif skill == P_SKILLS.FIRE_RING or skill == P_SKILLS.SCALPEL then
    local is_ring = skill == P_SKILLS.FIRE_RING
    if is_ring then b.x_m, b.y_m = e.x_m or 0, e.y_m or 0 end
    write_effect_geom(
      b, is_ring, e.x_m or 0, e.y_m or 0, e.radius_m or SKILLS.FireRing.RADIUS_M,
      e.heading_rad or 0, e.length_m or SKILLS.Scalpel.LENGTH_M,
      e.width_m or SKILLS.Scalpel.WIDTH_M, total > 0 and clamp(1 / total, 0, 1) or 1
    )
  elseif skill == P_SKILLS.AUTO_TURRET then
    b.color_index, b.color = 1, model._appearance:color(1)
    b.range_radius_m = e.radius_m or SKILLS.AutoTurret.ATTACK_RADIUS_M
    set_sphere_geom(b, tx, ty, b.diameter_m, nil)
  else
    b.disguised_as = MINE_APP
    set_sphere_geom(b, tx, ty, b.diameter_m, nil)
  end
end

---@alias VM1 { _appearance: table, _tick: integer, _snapshot_gen: integer, _next_id: integer, _entries: table[] }
---@alias VM2 { _view_backing: table[], _view: table, _pools: table<string, table>, _pending_attacks: table[] }
---@class ClientVisualModel: VM1, VM2
---@field _transients table[]
local VisualModel = {}
VisualModel.__index = VisualModel

---@param options table?
---@return ClientVisualModel
function VisualModel.new(options)
  local opts, view_backing, pools = type(options) == "table" and options or EMPTY, {}, {}
  for i = 1, #POOL_NAMES do pools[POOL_NAMES[i]] = { list = {}, by_id = {} } end
  return setmetatable({
    _appearance = opts.appearance, _tick = -1, _snapshot_gen = 0, _next_id = 0,
    _entries = {}, _view_backing = view_backing, _view = ro(view_backing),
    _pools = pools, _pending_attacks = {}, _transients = {},
  }, VisualModel)
end

---@param events table[]
---@return boolean
function VisualModel:apply_events(events)
  if type(events) ~= "table" then return false end
  local pools = self._pools
  for i = 1, #events do
    local e = events[i]
    if type(e) == "table" then
      local tick, etype = e.tick or math.max(self._tick, 0), e.event_type
      if tick > self._tick then
        self._tick = tick
        advance_transients(self, tick)
      end
      if etype == Protocol.EVENT_TYPES.SKILL_CAST then
        apply_skill_cast(self, e, tick)
      elseif etype == Protocol.EVENT_TYPES.SKILL_EXPIRE then
        for j = 1, #EXPIRE_POOLS do expire_pool(pools[EXPIRE_POOLS[j][1]], e.entity_id, EXPIRE_POOLS[j][2]) end
      elseif etype == Protocol.EVENT_TYPES.SKILL_HIT and e.skill == P_SKILLS.AUTO_TURRET then
        local state = pools.turret.by_id[e.entity_id]
        if state ~= nil and state.active then
          spawn_turret_attack(self, state, e, tick)
        else
          self._pending_attacks[#self._pending_attacks + 1] = {
            turret_entity_id = e.entity_id, victim_id = e.victim_id, x_m = e.x_m, y_m = e.y_m, tick = tick,
          }
        end
      elseif etype == Protocol.EVENT_TYPES.SPAWN or etype == Protocol.EVENT_TYPES.REVIVE then
        upsert_shield(self, false, e.entity_id, e.x_m, e.y_m, e.protection_ticks or TICKS.spawn_prot, BASE_D, 0)
      end
    end
  end
  compact_views(self._entries, self._view_backing)
  return true
end

---@param snapshot table
---@return boolean
function VisualModel:apply_snapshot(snapshot)
  if type(snapshot) ~= "table" then return false end
  local tick = snapshot.tick or math.max(self._tick, 0)
  self._tick = math.max(self._tick, tick)
  local vt, gen, pools = self._tick, self._snapshot_gen + 1, self._pools
  self._snapshot_gen = gen
  advance_transients(self, vt)
  local snakes = snapshot.snakes or EMPTY
  for i = 1, #snakes do
    local snake, d, buffs = snakes[i], snake_diameter_m(snakes[i]), snakes[i].buffs or EMPTY
    upsert_shield(self, true, snake.entity_id, snake.x_m, snake.y_m, buffs.golden_bell_ticks or 0, d, gen)
    upsert_shield(self, false, snake.entity_id, snake.x_m, snake.y_m, buffs.protection_ticks or 0, d, gen)
  end
  local projs, effects, placed = snapshot.projectiles or EMPTY, snapshot.effects or EMPTY, snapshot.placed or EMPTY
  local ink_kind = Protocol.PROJECTILE_KINDS.INK_BOMB
  for i = 1, #projs do
    if projs[i].kind == ink_kind then upsert_tracked(self, pools.ink, projs[i], vt, gen, nil, sync_ink_group) end
  end
  sweep_pool(self, pools.ink, gen, vt, vt, true, deactivate_ink_group)
  for i = 1, #effects do
    local vkind = EFFECT_VISUAL_KINDS[effects[i].kind]
    if vkind ~= nil then upsert_tracked(self, pools.effect, effects[i], vt, gen, vkind, sync_effect_state) end
  end
  sweep_pool(self, pools.effect, gen, vt, tick)
  for i = 1, #placed do
    local s = PLACED_SPECS[placed[i].kind]
    if s ~= nil then upsert_tracked(self, pools[s[1]], placed[i], vt, gen, nil, s[2]) end
  end
  for i = 1, #SWEEP_POOLS do sweep_pool(self, pools[SWEEP_POOLS[i]], gen, vt, vt) end
  flush_pending_attacks(self, nil, vt)
  compact_views(self._entries, self._view_backing)
  return true
end

---@return table
function VisualModel:descriptors()
  return self._view
end

return { EntityModel = EntityModel, VisualModel = VisualModel }
