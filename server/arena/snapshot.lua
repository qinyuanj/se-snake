-- 只读快照与热路径流式快照：公开快照返回递归冻结副本；广播路径逐行流式序列化并复用缓冲。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Revive = require("server.arena.revive")
local Attributes = require("server.arena.attributes")

local Config = Kernel.Config

local READ_ONLY_ERROR_PREFIX = "快照为只读副本，禁止修改字段: "

local Snapshot = {}

local function freeze_copy(value)
  if type(value) ~= "table" then
    return value
  end
  local backing = {}
  for key, item in pairs(value) do
    backing[key] = freeze_copy(item)
  end
  return setmetatable({}, {
    __index = backing,
    __newindex = function(_, key)
      error(READ_ONLY_ERROR_PREFIX .. tostring(key), 2)
    end,
    __len = function()
      return #backing
    end,
    __pairs = function()
      return function(_, key)
        return next(backing, key)
      end, nil, nil
    end,
    __metatable = false,
  })
end

---@param state SimulationState
function Snapshot.finalize(state)
  state.snapshot_tick = state.tick
end

---@param state SimulationState
---@param local_account_id string?
---@return table
function Snapshot.create(state, local_account_id)
  local snakes = {}
  local snake_count = 0
  for i = 1, state.snake_capacity do
    local snake = state.snakes[i]
    if snake ~= nil and snake.in_use then
      snake_count = snake_count + 1
      local segments = {}
      local segment_x_m = snake.segment_x_m or {}
      local segment_y_m = snake.segment_y_m or {}
      for segment_index = 1, snake.segment_count do
        segments[segment_index] = {
          x_m = segment_x_m[segment_index],
          y_m = segment_y_m[segment_index],
        }
      end
      snakes[snake_count] = {
        entity_id = snake.entity_id,
        kind = snake.kind,
        account_id = snake.account_id,
        color_index = snake.color_index,
        x_m = snake.x_m,
        y_m = snake.y_m,
        heading_rad = snake.heading_rad,
        score = snake.score,
        segments = segments,
        attributes = {
          speed_tier = Attributes.speed_tier(snake),
          size_tier = Attributes.size_tier(snake),
          magnet_tier = Attributes.magnet_tier(snake),
        },
        stat_pickup_counts = {
          speed = snake.speed_pickup_count,
          size = snake.size_pickup_count,
          magnet = snake.magnet_pickup_count,
        },
        buffs = {
          speed_boots_ticks = snake.speed_boots_ticks,
          giantize_ticks = snake.giantize_ticks,
          vacuum_ticks = snake.vacuum_ticks,
          golden_bell_ticks = snake.golden_bell_ticks,
          protection_ticks = snake.protection_ticks,
          mud_slowed = snake.mud_slowed,
        },
        held_skill = snake.held_skill,
        leaving = snake.leaving,
      }
    end
  end

  local placed = {}
  local placed_count = 0
  local source_placed = state.placed
  if source_placed ~= nil then
    for i = 1, #source_placed do
      local entity = source_placed[i]
      if entity ~= nil then
        placed_count = placed_count + 1
        local placed_entry = {
          entity_id = entity.entity_id,
          kind = entity.kind,
          owner_id = entity.owner_id,
          color_index = entity.color_index,
          x_m = entity.x_m,
          y_m = entity.y_m,
          radius_m = entity.radius_m,
          remaining_ticks = entity.remaining_ticks,
          activation_ticks = entity.activation_ticks,
        }
        if entity.cooldown_ticks ~= nil then
          placed_entry.cooldown_ticks = entity.cooldown_ticks
        end
        if entity.disguise_as ~= nil then
          placed_entry.disguise_as = entity.disguise_as
        end
        placed[placed_count] = placed_entry
      end
    end
  end

  local snapshot = {
    tick = state.snapshot_tick,
    snakes = snakes,
    pickups = state.pickups:snapshot(),
    placed = placed,
    projectiles = state.projectiles:snapshot(),
    effects = state.effects:snapshot(),
    revive_waiting = Revive.collect_waiting(state),
  }
  if local_account_id ~= nil then
    local session = state.sessions[local_account_id]
    local local_player = Revive.build_local_player(state, local_account_id, session)
    if local_player ~= nil then
      snapshot.local_player = local_player
    end
  end
  return freeze_copy(snapshot)
end

local function snake_within_radius(snake, center_x_m, center_y_m, radius_sq)
  local dx_m = snake.x_m - center_x_m
  local dy_m = snake.y_m - center_y_m
  if dx_m * dx_m + dy_m * dy_m <= radius_sq then
    return true
  end
  local segment_count = snake.segment_count or 0
  local segment_x_m = snake.segment_x_m
  local segment_y_m = snake.segment_y_m
  if segment_x_m == nil or segment_y_m == nil then
    return false
  end
  for i = 1, segment_count do
    local sx_m = segment_x_m[i] - center_x_m
    local sy_m = segment_y_m[i] - center_y_m
    if sx_m * sx_m + sy_m * sy_m <= radius_sq then
      return true
    end
  end
  return false
end

local function find_local_snake(state, local_account_id)
  local session = state.sessions[local_account_id]
  if session == nil or session.entity_id == nil then
    return nil
  end
  local entity_id = session.entity_id
  for i = 1, state.snake_capacity do
    local snake = state.snakes[i]
    if snake ~= nil and snake.in_use and snake.entity_id == entity_id then
      return snake
    end
  end
  return nil
end

local function fill_snake_row(encoder, snake)
  local row = encoder.snake_row
  row.entity_id = snake.entity_id
  row.kind = snake.kind
  row.account_id = snake.account_id
  row.color_index = snake.color_index
  row.x_m = snake.x_m
  row.y_m = snake.y_m
  row.heading_rad = snake.heading_rad
  row.score = snake.score
  local segment_count = snake.segment_count or 0
  local segments = row.segments
  for i = segment_count + 1, encoder.snake_segment_count do
    segments[i] = nil
  end
  local segment_x_m = snake.segment_x_m
  local segment_y_m = snake.segment_y_m
  for i = 1, segment_count do
    local segment = segments[i]
    if segment == nil then
      segment = { x_m = 0, y_m = 0 }
      segments[i] = segment
    end
    segment.x_m = segment_x_m[i]
    segment.y_m = segment_y_m[i]
  end
  encoder.snake_segment_count = segment_count
  local attributes = row.attributes
  attributes.speed_tier = Attributes.speed_tier(snake)
  attributes.size_tier = Attributes.size_tier(snake)
  attributes.magnet_tier = Attributes.magnet_tier(snake)
  local counts = row.stat_pickup_counts
  counts.speed = snake.speed_pickup_count
  counts.size = snake.size_pickup_count
  counts.magnet = snake.magnet_pickup_count
  local buffs = row.buffs
  buffs.speed_boots_ticks = snake.speed_boots_ticks
  buffs.giantize_ticks = snake.giantize_ticks
  buffs.vacuum_ticks = snake.vacuum_ticks
  buffs.golden_bell_ticks = snake.golden_bell_ticks
  buffs.protection_ticks = snake.protection_ticks
  buffs.mud_slowed = snake.mud_slowed
  row.held_skill = snake.held_skill
  row.leaving = snake.leaving
end

local function fill_pickup_row(row, slot)
  row.entity_id = slot.entity_id
  row.pickup_kind = slot.pickup_kind
  row.x_m = slot.x_m
  row.y_m = slot.y_m
  row.pool = slot.pool
  if slot.pool == Protocol.PICKUP_POOLS.DROP and slot.expires_in_ticks > 0 then
    row.expires_in_ticks = slot.expires_in_ticks
  else
    row.expires_in_ticks = nil
  end
  if slot.cooldown_entity_id ~= 0 and slot.cooldown_ticks > 0 then
    row.cooldown_entity_id = slot.cooldown_entity_id
    row.cooldown_ticks = slot.cooldown_ticks
  else
    row.cooldown_entity_id = nil
    row.cooldown_ticks = nil
  end
end

local function fill_placed_row(row, entity)
  row.entity_id = entity.entity_id
  row.kind = entity.kind
  row.owner_id = entity.owner_id
  row.color_index = entity.color_index
  row.x_m = entity.x_m
  row.y_m = entity.y_m
  row.radius_m = entity.radius_m
  row.remaining_ticks = entity.remaining_ticks
  row.activation_ticks = entity.activation_ticks
  row.cooldown_ticks = entity.cooldown_ticks
  row.disguise_as = entity.disguise_as
end

local function fill_projectile_row(row, slot)
  row.entity_id = slot.entity_id
  row.kind = slot.kind
  row.owner_id = slot.owner_id
  row.x_m = slot.x_m
  row.y_m = slot.y_m
  row.target_x_m = slot.target_x_m
  row.target_y_m = slot.target_y_m
  row.radius_m = slot.radius_m
  row.remaining_ticks = slot.remaining_ticks
end

local function fill_effect_row(row, slot)
  row.entity_id = slot.entity_id
  row.kind = slot.kind
  row.owner_id = slot.owner_id
  row.x_m = slot.x_m
  row.y_m = slot.y_m
  row.radius_m = slot.radius_m
  row.heading_rad = slot.heading_rad
  row.length_m = slot.length_m
  row.width_m = slot.width_m
  row.remaining_ticks = slot.remaining_ticks
end

local function fill_revive_row(row, state, account_id, session)
  local waiting = session.revive_waiting
  row.entity_id = waiting.entity_id
  row.account_id = account_id
  row.remaining_ticks = Revive.remaining_ticks(state, session)
  row.total_ticks = waiting.total_ticks
  row.session_revive_count = session.session_revive_count or 0
  row.death_x_m = waiting.death_x_m
  row.death_y_m = waiting.death_y_m
end

local function fill_shop_item(item_row, level, max_level, price_gold_beans)
  item_row.level = level
  item_row.max_level = max_level
  item_row.price_gold_beans = price_gold_beans
  item_row.at_max_level = level >= max_level
end

local function fill_upgrade_row(levels, upgrades_row, shop_row, key, unavailable)
  local level = levels ~= nil and levels[key] or 0
  upgrades_row[key] = level
  local cfg = Config.PERMANENT_UPGRADES[key]
  fill_shop_item(shop_row[key], level, cfg.MAX_LEVELS, cfg.PRICE_GOLD_BEANS)
  shop_row[key].unavailable = unavailable[key]
end

local function fill_local_player_row(encoder, state, account_id, session)
  local row = encoder.local_player_row
  local account = state.account_contexts[account_id]
  local levels = account ~= nil and account.permanent_levels or nil
  row.entity_id = session.entity_id
  row.account_id = account_id
  row.gold_beans = account ~= nil and account.gold_beans or 0
  row.paradise_coins = account ~= nil and account.paradise_coins or 0
  row.lifetime_revive_count = account ~= nil and account.lifetime_revive_count or 0
  row.session_revive_count = session.session_revive_count or 0
  local upgrades_row = row.upgrades
  local shop_row = row.shop
  local unavailable = state.unavailable_products
  fill_upgrade_row(levels, upgrades_row, shop_row, Protocol.UPGRADES.SNAKE_BODY, unavailable)
  fill_upgrade_row(levels, upgrades_row, shop_row, Protocol.UPGRADES.SPEED, unavailable)
  fill_upgrade_row(levels, upgrades_row, shop_row, Protocol.UPGRADES.SIZE, unavailable)
  fill_upgrade_row(levels, upgrades_row, shop_row, Protocol.UPGRADES.MAGNET, unavailable)
  fill_upgrade_row(levels, upgrades_row, shop_row, Protocol.UPGRADES.REVIVE_TIME_CARD, unavailable)
  local waiting = session.revive_waiting
  local revive_row = row.revive_backing
  if waiting ~= nil then
    revive_row.remaining_ticks = Revive.remaining_ticks(state, session)
    revive_row.total_ticks = waiting.total_ticks
    local modes = revive_row.available_modes
    local mode_count = Revive.fill_modes(state, modes)
    for i = mode_count + 1, encoder.local_mode_count do
      modes[i] = nil
    end
    encoder.local_mode_count = mode_count
    revive_row.available_modes = modes
    row.revive = revive_row
  else
    row.revive = nil
  end
end

---@param state SimulationState
---@param seq integer
---@param local_account_id string?
---@param encoder table
---@return string
function Snapshot.write_wire(state, seq, local_account_id, encoder)
  encoder:begin(seq, state.snapshot_tick)
  local clip_enabled = Protocol.SNAPSHOT.CLIP_ENABLED and local_account_id ~= nil
  local local_snake = nil
  if local_account_id ~= nil then
    local_snake = find_local_snake(state, local_account_id)
  end
  local center_x_m = 0
  local center_y_m = 0
  ---@type number
  local radius_sq = 0
  if local_snake ~= nil then
    center_x_m = local_snake.x_m
    center_y_m = local_snake.y_m
  elseif clip_enabled then
    local session = state.sessions[local_account_id]
    local waiting = session ~= nil and session.revive_waiting or nil
    if waiting ~= nil and waiting.death_x_m ~= nil and waiting.death_y_m ~= nil then
      center_x_m = waiting.death_x_m
      center_y_m = waiting.death_y_m
    else
      clip_enabled = false
    end
  end
  if clip_enabled then
    local radius_m = Protocol.SNAPSHOT.CLIP_RADIUS_M
    radius_sq = radius_m * radius_m
  end

  local snakes = state.snakes
  for i = 1, state.snake_capacity do
    local snake = snakes[i]
    if snake ~= nil
      and snake.in_use
      and (not clip_enabled or snake == local_snake
        or snake_within_radius(snake, center_x_m, center_y_m, radius_sq))
    then
      fill_snake_row(encoder, snake)
      encoder:add_snake()
    end
  end
  encoder:end_snakes()

  local pickups = state.pickups
  for i = 1, pickups.capacity do
    local slot = pickups.slots[i]
    if slot ~= nil and slot.in_use then
      local include = true
      if clip_enabled then
        local dx_m = slot.x_m - center_x_m
        local dy_m = slot.y_m - center_y_m
        include = dx_m * dx_m + dy_m * dy_m <= radius_sq
      end
      if include then
        fill_pickup_row(encoder.pickup_row, slot)
        encoder:add_pickup()
      end
    end
  end
  encoder:end_pickups()

  local placed = state.placed
  if placed ~= nil then
    for i = 1, #placed do
      local entity = placed[i]
      if entity ~= nil then
        local include = true
        if clip_enabled then
          local range_m = Protocol.SNAPSHOT.CLIP_RADIUS_M + (entity.radius_m or 0)
          local dx_m = entity.x_m - center_x_m
          local dy_m = entity.y_m - center_y_m
          include = dx_m * dx_m + dy_m * dy_m <= range_m * range_m
        end
        if include then
          fill_placed_row(encoder.placed_row, entity)
          encoder:add_placed()
        end
      end
    end
  end
  encoder:end_placed()

  local projectiles = state.projectiles
  if projectiles ~= nil then
    for i = 1, projectiles.capacity do
      local slot = projectiles.slots[i]
      if slot ~= nil and slot.in_use then
        local include = true
        if clip_enabled then
          local range_m = Protocol.SNAPSHOT.CLIP_RADIUS_M + (slot.radius_m or 0)
          local dx_m = slot.x_m - center_x_m
          local dy_m = slot.y_m - center_y_m
          include = dx_m * dx_m + dy_m * dy_m <= range_m * range_m
        end
        if include then
          fill_projectile_row(encoder.projectile_row, slot)
          encoder:add_projectile()
        end
      end
    end
  end
  encoder:end_projectiles()

  local effects = state.effects
  if effects ~= nil then
    for i = 1, effects.capacity do
      local slot = effects.slots[i]
      if slot ~= nil and slot.in_use then
        local include = true
        if clip_enabled then
          local extent_m = slot.radius_m or slot.length_m or 0
          local range_m = Protocol.SNAPSHOT.CLIP_RADIUS_M + extent_m
          local dx_m = slot.x_m - center_x_m
          local dy_m = slot.y_m - center_y_m
          include = dx_m * dx_m + dy_m * dy_m <= range_m * range_m
        end
        if include then
          fill_effect_row(encoder.effect_row, slot)
          encoder:add_effect()
        end
      end
    end
  end
  encoder:end_effects()

  local order = state.session_order
  for i = 1, #order do
    local account_id = order[i]
    local session = state.sessions[account_id]
    if session ~= nil and session.revive_waiting ~= nil then
      fill_revive_row(encoder.revive_row, state, account_id, session)
      encoder:add_revive_waiting()
    end
  end
  encoder:end_revive_waiting()

  if local_account_id ~= nil then
    local session = state.sessions[local_account_id]
    if session ~= nil and session.entity_id ~= nil then
      fill_local_player_row(encoder, state, local_account_id, session)
      encoder:add_local_player()
    end
  end
  return encoder:finish()
end

return Snapshot
