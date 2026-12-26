-- 只读快照与热路径流式快照：公开快照经 Kernel.freeze 递归冻结；广播路径逐行流式序列化并复用缓冲。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local State = require("server.arena.state")

local Config, Attributes, Revive = Kernel.Config, State.Attributes, State.Revive
local READ_ONLY_ERROR_PREFIX = "快照为只读副本，禁止修改字段: "
local CLIP_RADIUS_M = Protocol.SNAPSHOT.CLIP_RADIUS_M
local CLIP_RADIUS_SQ = CLIP_RADIUS_M * CLIP_RADIUS_M
local DROP_POOL, SCALPEL_SLASH = Protocol.PICKUP_POOLS.DROP, Protocol.EFFECT_KINDS.SCALPEL_SLASH
local EXTENT_NONE, EXTENT_RADIUS, EXTENT_EFFECT = 0, 1, 2
local UPGRADE_KEYS = {
  Protocol.UPGRADES.SNAKE_BODY, Protocol.UPGRADES.SPEED, Protocol.UPGRADES.SIZE,
  Protocol.UPGRADES.MAGNET, Protocol.UPGRADES.REVIVE_TIME_CARD,
}

local Snapshot = {}

local function fill_snake_fields(target, snake)
  target.entity_id, target.kind, target.account_id = snake.entity_id, snake.kind, snake.account_id
  target.color_index, target.x_m, target.y_m = snake.color_index, snake.x_m, snake.y_m
  target.heading_rad, target.score, target.held_skill, target.leaving =
    snake.heading_rad, snake.score, snake.held_skill, snake.leaving
  local attrs, counts, buffs = target.attributes, target.stat_pickup_counts, target.buffs
  attrs.speed_tier, attrs.size_tier, attrs.magnet_tier =
    Attributes.speed_tier(snake), Attributes.size_tier(snake), Attributes.magnet_tier(snake)
  counts.speed, counts.size, counts.magnet = snake.speed_pickup_count, snake.size_pickup_count, snake.magnet_pickup_count
  buffs.speed_boots_ticks, buffs.giantize_ticks = snake.speed_boots_ticks, snake.giantize_ticks
  buffs.vacuum_ticks, buffs.golden_bell_ticks = snake.vacuum_ticks, snake.golden_bell_ticks
  buffs.protection_ticks, buffs.mud_slowed = snake.protection_ticks, snake.mud_slowed
end

local function fill_pickup_row(row, slot)
  row.entity_id, row.pickup_kind, row.pool = slot.entity_id, slot.pickup_kind, slot.pool
  row.x_m, row.y_m = slot.x_m, slot.y_m
  row.expires_in_ticks = (slot.pool == DROP_POOL and slot.expires_in_ticks > 0) and slot.expires_in_ticks or nil
  local has_cd = slot.cooldown_entity_id ~= 0 and slot.cooldown_ticks > 0
  row.cooldown_entity_id = has_cd and slot.cooldown_entity_id or nil
  row.cooldown_ticks = has_cd and slot.cooldown_ticks or nil
end

local function fill_placed_fields(row, e)
  row.entity_id, row.kind, row.owner_id, row.color_index = e.entity_id, e.kind, e.owner_id, e.color_index
  row.x_m, row.y_m, row.radius_m = e.x_m, e.y_m, e.radius_m
  row.remaining_ticks, row.activation_ticks, row.cooldown_ticks, row.disguise_as =
    e.remaining_ticks, e.activation_ticks, e.cooldown_ticks, e.disguise_as
end

local function fill_projectile_row(row, slot)
  row.entity_id, row.kind, row.owner_id, row.x_m, row.y_m = slot.entity_id, slot.kind, slot.owner_id, slot.x_m, slot.y_m
  row.target_x_m, row.target_y_m = slot.target_x_m, slot.target_y_m
  row.radius_m, row.remaining_ticks = slot.radius_m, slot.remaining_ticks
end

local function fill_effect_row(row, slot)
  row.entity_id, row.kind, row.owner_id, row.x_m, row.y_m = slot.entity_id, slot.kind, slot.owner_id, slot.x_m, slot.y_m
  row.remaining_ticks = slot.remaining_ticks
  if slot.kind == SCALPEL_SLASH then
    row.radius_m = nil
    row.heading_rad, row.length_m, row.width_m = slot.heading_rad, slot.length_m, slot.width_m
  else
    row.radius_m = slot.radius_m
    row.heading_rad, row.length_m, row.width_m = nil, nil, nil
  end
end

local function fill_local_player(target, state, account_id, session, encoder_opt)
  local account = state.account_contexts[account_id]
  local levels, unavailable = account and account.permanent_levels or nil, state.unavailable_products
  target.entity_id, target.account_id = session.entity_id, account_id
  target.gold_beans = account and account.gold_beans or 0
  target.paradise_coins = account and account.paradise_coins or 0
  target.lifetime_revive_count = account and account.lifetime_revive_count or 0
  target.session_revive_count = session.session_revive_count or 0
  local upgrades_row, shop_row = target.upgrades, target.shop
  for i = 1, #UPGRADE_KEYS do
    local key = UPGRADE_KEYS[i]
    local level, cfg = levels and levels[key] or 0, Config.PERMANENT_UPGRADES[key]
    upgrades_row[key] = level
    local item = shop_row[key]
    if item == nil then
      item = {}
      shop_row[key] = item
    end
    item.level, item.max_level = level, cfg.MAX_LEVELS
    item.price_gold_beans, item.at_max_level, item.unavailable = cfg.PRICE_GOLD_BEANS, level >= cfg.MAX_LEVELS, unavailable[key]
  end
  local waiting = session.revive_waiting
  if waiting == nil then
    target.revive = nil
    return
  end
  local revive_row = encoder_opt ~= nil and target.revive_backing or {}
  revive_row.remaining_ticks = Revive.remaining_ticks(state, session)
  revive_row.total_ticks, revive_row.death_x_m, revive_row.death_y_m =
    waiting.total_ticks, waiting.death_x_m, waiting.death_y_m
  if encoder_opt ~= nil then
    local modes = revive_row.available_modes
    local mode_count = Revive.fill_modes(state, modes)
    for i = mode_count + 1, encoder_opt.local_mode_count do modes[i] = nil end
    encoder_opt.local_mode_count = mode_count
    revive_row.available_modes = modes
  else
    revive_row.available_modes = Revive.available_modes(state)
  end
  target.revive = revive_row
end

function Snapshot.finalize(state) state.snapshot_tick = state.tick end

local function collect_entries(source, require_in_use, fill_fn)
  local result, n = {}, 0
  if source == nil then return result end
  local list, count = require_in_use and source.slots or source, require_in_use and source.capacity or #source
  for i = 1, count do
    local item = list[i]
    if item ~= nil and (not require_in_use or item.in_use) then
      local entry = {}
      fill_fn(entry, item)
      n = n + 1
      result[n] = entry
    end
  end
  return result
end

function Snapshot.create(state, local_account_id)
  local snakes, snake_count = {}, 0
  for i = 1, state.snake_capacity do
    local snake = state.snakes[i]
    if snake ~= nil and snake.in_use then
      local segments, seg_x, seg_y = {}, snake.segment_x_m or {}, snake.segment_y_m or {}
      for s = 1, snake.segment_count do segments[s] = { x_m = seg_x[s], y_m = seg_y[s] } end
      local entry = { segments = segments, attributes = {}, stat_pickup_counts = {}, buffs = {} }
      fill_snake_fields(entry, snake)
      snake_count = snake_count + 1
      snakes[snake_count] = entry
    end
  end
  local snapshot = {
    tick = state.snapshot_tick,
    snakes = snakes,
    pickups = collect_entries(state.pickups, true, fill_pickup_row),
    placed = collect_entries(state.placed, false, fill_placed_fields),
    projectiles = collect_entries(state.projectiles, true, fill_projectile_row),
    effects = collect_entries(state.effects, true, fill_effect_row),
  }
  local session = local_account_id ~= nil and state.sessions[local_account_id] or nil
  if session ~= nil and session.entity_id ~= nil then
    local local_player = { upgrades = {}, shop = {} }
    fill_local_player(local_player, state, local_account_id, session, nil)
    snapshot.local_player = local_player
  end
  return Kernel.freeze(snapshot, READ_ONLY_ERROR_PREFIX)
end

local function within_clip(x_m, y_m, cx, cy, range_sq)
  local dx, dy = x_m - cx, y_m - cy
  return dx * dx + dy * dy <= range_sq
end

local function snake_within_radius(snake, cx, cy, radius_sq)
  if within_clip(snake.x_m, snake.y_m, cx, cy, radius_sq) then return true end
  local seg_x, seg_y = snake.segment_x_m, snake.segment_y_m
  if seg_x == nil or seg_y == nil then return false end
  for i = 1, snake.segment_count or 0 do
    if within_clip(seg_x[i], seg_y[i], cx, cy, radius_sq) then return true end
  end
  return false
end

local function resolve_local_and_clip(state, local_account_id)
  if local_account_id == nil then return nil, false, 0, 0 end
  local session = state.sessions[local_account_id]
  ---@type table?
  local local_snake = nil
  if session ~= nil and session.entity_id ~= nil then
    local eid = session.entity_id
    for i = 1, state.snake_capacity do
      local snake = state.snakes[i]
      if snake ~= nil and snake.in_use and snake.entity_id == eid then
        local_snake = snake
        break
      end
    end
  end
  if not Protocol.SNAPSHOT.CLIP_ENABLED then return local_snake, false, 0, 0 end
  if local_snake ~= nil then return local_snake, true, local_snake.x_m, local_snake.y_m end
  local waiting = session and session.revive_waiting or nil
  if waiting ~= nil and waiting.death_x_m ~= nil and waiting.death_y_m ~= nil then
    return nil, true, waiting.death_x_m, waiting.death_y_m
  end
  return nil, false, 0, 0
end

-- 只传标量与静态行/方法引用，避免为每个实体或每次快照创建闭包、临时表。
local function write_entities(
  source, require_in_use, extent_mode, row, fill_fn, add_fn, end_fn,
  encoder, clip_enabled, cx, cy
)
  if source ~= nil then
    local list, count = require_in_use and source.slots or source, require_in_use and source.capacity or #source
    for i = 1, count do
      local entity = list[i]
      if entity ~= nil and (not require_in_use or entity.in_use) then
        local visible = not clip_enabled
        if not visible then
          local extra = extent_mode == EXTENT_RADIUS and (entity.radius_m or 0)
            or (extent_mode == EXTENT_EFFECT and (entity.radius_m or entity.length_m or 0) or 0)
          local range_sq = extra == 0 and CLIP_RADIUS_SQ or ((CLIP_RADIUS_M + extra) ^ 2)
          visible = within_clip(entity.x_m, entity.y_m, cx, cy, range_sq)
        end
        if visible then
          fill_fn(row, entity)
          add_fn(encoder)
        end
      end
    end
  end
  end_fn(encoder)
end

function Snapshot.write_wire(state, seq, local_account_id, encoder)
  encoder:begin(seq, state.snapshot_tick)
  local local_snake, clip_enabled, cx, cy = resolve_local_and_clip(state, local_account_id)
  local snakes, row = state.snakes, encoder.snake_row
  for i = 1, state.snake_capacity do
    local snake = snakes[i]
    if snake ~= nil and snake.in_use
      and (not clip_enabled or snake == local_snake or snake_within_radius(snake, cx, cy, CLIP_RADIUS_SQ))
    then
      local seg_count, segments = snake.segment_count or 0, row.segments
      for s = seg_count + 1, encoder.snake_segment_count do segments[s] = nil end
      local seg_x, seg_y = snake.segment_x_m, snake.segment_y_m
      for s = 1, seg_count do
        local seg = segments[s]
        if seg == nil then
          seg = { x_m = 0, y_m = 0 }
          segments[s] = seg
        end
        seg.x_m, seg.y_m = seg_x[s], seg_y[s]
      end
      encoder.snake_segment_count = seg_count
      fill_snake_fields(row, snake)
      encoder:add_snake()
    end
  end
  encoder:end_snakes()
  write_entities(state.pickups, true, EXTENT_NONE, encoder.pickup_row, fill_pickup_row, encoder.add_pickup, encoder.end_pickups, encoder, clip_enabled, cx, cy)
  write_entities(state.placed, false, EXTENT_RADIUS, encoder.placed_row, fill_placed_fields, encoder.add_placed, encoder.end_placed, encoder, clip_enabled, cx, cy)
  write_entities(state.projectiles, true, EXTENT_RADIUS, encoder.projectile_row, fill_projectile_row, encoder.add_projectile, encoder.end_projectiles, encoder, clip_enabled, cx, cy)
  write_entities(state.effects, true, EXTENT_EFFECT, encoder.effect_row, fill_effect_row, encoder.add_effect, encoder.end_effects, encoder, clip_enabled, cx, cy)
  local session = local_account_id ~= nil and state.sessions[local_account_id] or nil
  if session ~= nil and session.entity_id ~= nil then
    fill_local_player(encoder.local_player_row, state, local_account_id, session, encoder)
    encoder:add_local_player()
  end
  return encoder:finish()
end

return Snapshot
