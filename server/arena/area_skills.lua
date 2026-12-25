-- 范围杀伤技能：InkBomb 抛投与 FireRing 扩散的实体槽位、推进与快照投影。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Events = require("server.arena.events")
local Collision = require("server.arena.collision")
local SpatialGrid = require("server.arena.spatial_grid")

local Config = Kernel.Config
local MAX_PROJECTILES = Protocol.LIMITS.MAX_PROJECTILES
local MAX_EFFECTS = Protocol.LIMITS.MAX_EFFECTS
local MAX_ENTITY_ID = Protocol.LIMITS.MAX_ENTITY_ID
local TICK_RATE = Config.TICK_RATE
local HALF_WIDTH_M = Config.ARENA.WIDTH_M / 2
local HALF_HEIGHT_M = Config.ARENA.HEIGHT_M / 2
local INK_BOMB_FLIGHT_TICKS = assert(math.tointeger(Config.SKILLS.InkBomb.FLIGHT_S * TICK_RATE))
local FIRE_RING_EFFECT_TICKS = assert(math.tointeger(
  Config.SKILLS.FireRing.EXPAND_EFFECT_DURATION_S * TICK_RATE
))
local GRID_COLS = SpatialGrid.GRID_COLS

local AreaSkills = {}

local function clamp(value, lower, upper)
  if value < lower then
    return lower
  end
  if value > upper then
    return upper
  end
  return value
end

---@class SlotPool
---@field slots table[]
---@field capacity integer
---@field free_top integer
---@field free_slots integer[]
---@field reset_slot fun(slot: table)
---@field build_entry fun(slot: table): table
local SlotPool = {}
SlotPool.__index = SlotPool

---@alias ProjectilePool SlotPool
---@alias EffectPool SlotPool

---@param slot table
local function reset_projectile_slot(slot)
  slot.in_use = false
  slot.entity_id = 0
  slot.kind = nil
  slot.owner_id = 0
  slot.owner_kind = nil
  slot.owner_account_id = nil
  slot.x_m = 0
  slot.y_m = 0
  slot.start_x_m = 0
  slot.start_y_m = 0
  slot.target_x_m = 0
  slot.target_y_m = 0
  slot.radius_m = 0
  slot.remaining_ticks = 0
  slot.total_ticks = 0
  slot.created_tick = 0
end

---@param slot table
local function reset_effect_slot(slot)
  slot.in_use = false
  slot.entity_id = 0
  slot.kind = nil
  slot.owner_id = 0
  slot.x_m = 0
  slot.y_m = 0
  slot.radius_m = 0
  slot.heading_rad = 0
  slot.length_m = 0
  slot.width_m = 0
  slot.remaining_ticks = 0
  slot.created_tick = 0
end

---@param slot table
---@return table
local function projectile_snapshot_entry(slot)
  return {
    entity_id = slot.entity_id,
    kind = slot.kind,
    owner_id = slot.owner_id,
    x_m = slot.x_m,
    y_m = slot.y_m,
    target_x_m = slot.target_x_m,
    target_y_m = slot.target_y_m,
    radius_m = slot.radius_m,
    remaining_ticks = slot.remaining_ticks,
  }
end

---@param slot table
---@return table
local function effect_snapshot_entry(slot)
  if slot.kind == Protocol.EFFECT_KINDS.SCALPEL_SLASH then
    return {
      entity_id = slot.entity_id,
      kind = slot.kind,
      owner_id = slot.owner_id,
      x_m = slot.x_m,
      y_m = slot.y_m,
      heading_rad = slot.heading_rad,
      length_m = slot.length_m,
      width_m = slot.width_m,
      remaining_ticks = slot.remaining_ticks,
    }
  end
  return {
    entity_id = slot.entity_id,
    kind = slot.kind,
    owner_id = slot.owner_id,
    x_m = slot.x_m,
    y_m = slot.y_m,
    radius_m = slot.radius_m,
    remaining_ticks = slot.remaining_ticks,
  }
end

---@param capacity integer
---@param reset_slot fun(slot: table)
---@param build_entry fun(slot: table): table
---@return SlotPool
local function new_slot_pool(capacity, reset_slot, build_entry)
  local slots = {}
  local free_slots = {}
  for i = 1, capacity do
    local slot = {}
    reset_slot(slot)
    slots[i] = slot
    free_slots[i] = capacity - i + 1
  end
  return setmetatable({
    slots = slots,
    capacity = capacity,
    free_top = capacity,
    free_slots = free_slots,
    reset_slot = reset_slot,
    build_entry = build_entry,
  }, SlotPool)
end

---@return ProjectilePool
function AreaSkills.new_projectile_pool()
  return new_slot_pool(MAX_PROJECTILES, reset_projectile_slot, projectile_snapshot_entry)
end

---@return EffectPool
function AreaSkills.new_effect_pool()
  return new_slot_pool(MAX_EFFECTS, reset_effect_slot, effect_snapshot_entry)
end

---@param state SimulationState
---@return table?
function SlotPool:allocate(state)
  if self.free_top < 1 or state.next_entity_id > MAX_ENTITY_ID then
    return nil
  end
  local slot_index = self.free_slots[self.free_top]
  if slot_index == nil then
    return nil
  end
  local slot = self.slots[slot_index]
  if slot == nil then
    return nil
  end
  self.free_top = self.free_top - 1
  slot.in_use = true
  slot.entity_id = state.next_entity_id
  state.next_entity_id = state.next_entity_id + 1
  return slot
end

---@param slot_index integer
function SlotPool:release_at(slot_index)
  local slot = self.slots[slot_index]
  if slot == nil or not slot.in_use then
    return
  end
  self.reset_slot(slot)
  self.free_top = self.free_top + 1
  self.free_slots[self.free_top] = slot_index
end

---@return table[]
function SlotPool:snapshot()
  local result = {}
  local result_count = 0
  local slots = self.slots
  local build_entry = self.build_entry
  for i = 1, self.capacity do
    local slot = slots[i]
    if slot ~= nil and slot.in_use then
      result_count = result_count + 1
      result[result_count] = build_entry(slot)
    end
  end
  return result
end

local function push_cast_event(events, tick, snake, skill, radius_m, duration_ticks, target_x_m, target_y_m)
  if events == nil then
    return
  end
  local event = Events.push(events, Protocol.EVENT_TYPES.SKILL_CAST, tick)
  if event ~= nil then
    event.entity_id = snake.entity_id
    event.skill = skill
    event.x_m = snake.x_m
    event.y_m = snake.y_m
    event.heading_rad = snake.heading_rad
    event.radius_m = radius_m
    event.duration_ticks = duration_ticks
    if target_x_m ~= nil then
      event.target_x_m = target_x_m
      event.target_y_m = target_y_m
    end
  end
end

---@param state SimulationState
---@param snake table
---@param events SnakeEventQueue?
---@return boolean
function AreaSkills.cast_ink_bomb(state, snake, events)
  local slot = state.projectiles:allocate(state)
  if slot == nil then
    return false
  end
  local skill_config = Config.SKILLS.InkBomb
  local launch_x_m = snake.x_m
  local launch_y_m = snake.y_m
  local target_x_m = clamp(
    launch_x_m + math.cos(snake.heading_rad) * skill_config.CAST_DISTANCE_M,
    -HALF_WIDTH_M,
    HALF_WIDTH_M
  )
  local target_y_m = clamp(
    launch_y_m + math.sin(snake.heading_rad) * skill_config.CAST_DISTANCE_M,
    -HALF_HEIGHT_M,
    HALF_HEIGHT_M
  )
  slot.kind = Protocol.PROJECTILE_KINDS.INK_BOMB
  slot.owner_id = snake.entity_id
  slot.owner_kind = snake.kind
  slot.owner_account_id = snake.account_id
  slot.x_m = launch_x_m
  slot.y_m = launch_y_m
  slot.start_x_m = launch_x_m
  slot.start_y_m = launch_y_m
  slot.target_x_m = target_x_m
  slot.target_y_m = target_y_m
  slot.radius_m = skill_config.RADIUS_M
  slot.remaining_ticks = INK_BOMB_FLIGHT_TICKS
  slot.total_ticks = INK_BOMB_FLIGHT_TICKS
  slot.created_tick = state.tick
  snake.held_skill = nil
  push_cast_event(
    events,
    state.tick,
    snake,
    Protocol.SKILLS.INK_BOMB,
    skill_config.RADIUS_M,
    INK_BOMB_FLIGHT_TICKS,
    target_x_m,
    target_y_m
  )
  return true
end

local function kill_snakes_in_radius(
  state,
  events,
  owner_id,
  owner_kind,
  owner_account_id,
  center_x_m,
  center_y_m,
  radius_m,
  cause
)
  local radius_sq = radius_m * radius_m
  local marked = false
  local grid = SpatialGrid.ensure(state)
  SpatialGrid.rebuild_snakes(grid, state)
  local head_head = grid.head_head
  local head_next = grid.head_next
  local snakes = state.snakes
  local min_column, max_column, min_row, max_row = SpatialGrid.cell_range(
    center_x_m,
    center_y_m,
    radius_m
  )
  for row = min_row, max_row do
    local row_offset = (row - 1) * GRID_COLS
    for column = min_column, max_column do
      local snake_slot = head_head[row_offset + column] or 0
      while snake_slot ~= 0 do
        local victim = snakes[snake_slot]
        if victim ~= nil
          and victim.in_use
          and victim.entity_id ~= owner_id
          and victim.pending_death_cause == nil
          and not Collision.is_invulnerable(victim, state.tick)
        then
          local dx_m = victim.x_m - center_x_m
          local dy_m = victim.y_m - center_y_m
          if dx_m * dx_m + dy_m * dy_m <= radius_sq then
            Collision.mark_death_by(
              victim,
              cause,
              owner_id,
              owner_kind,
              owner_account_id
            )
            marked = true
          end
        end
        snake_slot = head_next[snake_slot] or 0
      end
    end
  end
  if marked then
    Collision.settle_deaths(state, events)
  end
end

---@param state SimulationState
---@param snake table
---@param events SnakeEventQueue?
---@return boolean
function AreaSkills.cast_fire_ring(state, snake, events)
  local slot = state.effects:allocate(state)
  if slot == nil then
    return false
  end
  local skill_config = Config.SKILLS.FireRing
  local center_x_m = snake.x_m
  local center_y_m = snake.y_m
  slot.kind = Protocol.EFFECT_KINDS.FIRE_RING
  slot.owner_id = snake.entity_id
  slot.x_m = center_x_m
  slot.y_m = center_y_m
  slot.radius_m = skill_config.RADIUS_M
  slot.remaining_ticks = FIRE_RING_EFFECT_TICKS
  slot.created_tick = state.tick
  snake.held_skill = nil
  push_cast_event(
    events,
    state.tick,
    snake,
    Protocol.SKILLS.FIRE_RING,
    skill_config.RADIUS_M,
    FIRE_RING_EFFECT_TICKS
  )
  kill_snakes_in_radius(
    state,
    events,
    snake.entity_id,
    snake.kind,
    snake.account_id,
    center_x_m,
    center_y_m,
    skill_config.RADIUS_M,
    Protocol.DEATH_CAUSES.FIRE_RING
  )
  return true
end

local function advance_pool(state, events, pool, tick, is_projectile)
  if pool == nil then
    return
  end
  for i = 1, pool.capacity do
    local slot = pool.slots[i]
    if slot ~= nil and slot.in_use and (tick == nil or slot.created_tick ~= tick) then
      local remaining = slot.remaining_ticks - 1
      if remaining > 0 then
        slot.remaining_ticks = remaining
        if is_projectile then
          local ratio = (slot.total_ticks - remaining) / slot.total_ticks
          slot.x_m = slot.start_x_m + (slot.target_x_m - slot.start_x_m) * ratio
          slot.y_m = slot.start_y_m + (slot.target_y_m - slot.start_y_m) * ratio
        end
      else
        local owner_id = slot.owner_id
        local owner_kind = slot.owner_kind
        local owner_account_id = slot.owner_account_id
        local target_x_m = slot.target_x_m
        local target_y_m = slot.target_y_m
        local radius_m = slot.radius_m
        pool:release_at(i)
        if is_projectile then
          kill_snakes_in_radius(
            state,
            events,
            owner_id,
            owner_kind,
            owner_account_id,
            target_x_m,
            target_y_m,
            radius_m,
            Protocol.DEATH_CAUSES.INK_BOMB
          )
        end
      end
    end
  end
end

---@param state SimulationState
---@param events SnakeEventQueue?
---@param tick integer?
function AreaSkills.advance(state, events, tick)
  if state.projectiles == nil then
    return
  end
  advance_pool(state, events, state.projectiles, tick, true)
  advance_pool(state, events, state.effects, tick, false)
end

return AreaSkills
