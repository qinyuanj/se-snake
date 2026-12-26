-- 技能持有/施放/Buff 计时与拾取物吸附成长结算。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local SpatialGrid = require("server.arena.spatial_grid")
local State = require("server.arena.state")
local Pickups = require("server.arena.pickups")
local Collision = require("server.arena.collision")
local CombatSkills = require("server.arena.combat_skills")
local Movement = require("server.arena.movement")
local PlacedSkills = require("server.arena.placed_skills")

local Config, Formulas = Kernel.Config, Kernel.Formulas
local Events, Attributes, SKILLS = State.Events, State.Attributes, Protocol.SKILLS
local FORWARD_ARC_COS = math.cos(math.rad(Config.ABSORPTION.FORWARD_ARC_DEG / 2))
local MAX_HEAD_RADIUS_M = Config.ATTRIBUTES.SIZE.TEMP_MAX_DIAMETER_M / 2
local MAX_MAGNET_RADIUS_M = Config.ATTRIBUTES.MAGNET.TEMP_MAX_RADIUS_M
local GRID_COLS = SpatialGrid.GRID_COLS
-- 半圆边界取闭区间，容忍 90° 三角函数在浮点运算下的微小误差。
local ARC_BOUNDARY_EPSILON_M = 1e-9

local BUFF_SPECS = {
  { skill = SKILLS.GOLDEN_BELL, ticks = "golden_bell_ticks", start = "golden_bell_start_tick", expires = "golden_bell_expires_tick" },
  { skill = SKILLS.SPEED_BOOTS, ticks = "speed_boots_ticks", start = "speed_boots_start_tick", expires = "speed_boots_expires_tick" },
  { skill = SKILLS.GIANTIZE, ticks = "giantize_ticks", start = "giantize_start_tick", expires = "giantize_expires_tick" },
  { skill = SKILLS.VACUUM, ticks = "vacuum_ticks", start = "vacuum_start_tick", expires = "vacuum_expires_tick" },
}
---@type table<string, { skill: string, ticks: string, start: string, expires: string }>
local BUFF_BY_SKILL = {}
for i = 1, #BUFF_SPECS do BUFF_BY_SKILL[BUFF_SPECS[i].skill] = BUFF_SPECS[i] end

local DIRECT_CASTERS = {
  [SKILLS.MUD_SWAMP] = PlacedSkills.cast_mud_swamp,
  [SKILLS.AUTO_TURRET] = PlacedSkills.cast_auto_turret,
  [SKILLS.DISGUISE_MINE] = PlacedSkills.cast_disguise_mine,
  [SKILLS.INK_BOMB] = CombatSkills.cast_ink_bomb,
  [SKILLS.FIRE_RING] = CombatSkills.cast_fire_ring,
  [SKILLS.SCALPEL] = CombatSkills.cast_scalpel,
}

local Skills = {}

function Skills.is_skill(skill)
  return type(skill) == "string" and Config.SKILLS[skill] ~= nil
end

function Skills.pickup(snake, skill)
  if snake == nil or not Skills.is_skill(skill) then return false end
  snake.held_skill = skill
  return true
end

function Skills.duration_ticks(skill)
  local cfg = Config.SKILLS[skill]
  if cfg == nil or cfg.DURATION_S == nil then return nil end
  local ticks = math.tointeger(cfg.DURATION_S * Config.TICK_RATE)
  return (ticks ~= nil and ticks >= 1) and ticks or nil
end

function Skills.can_cast(snake, skill)
  if snake == nil or snake.in_use == false or snake.leaving or snake.pending_death_cause ~= nil then
    return false
  end
  if snake.held_skill == nil or snake.held_skill ~= skill then return false end
  return BUFF_BY_SKILL[skill] ~= nil or DIRECT_CASTERS[skill] ~= nil
end

function Skills.cast(state, snake, skill, events, first_active_tick)
  if not Skills.can_cast(snake, skill) then return false end
  local active_from = first_active_tick or state.tick
  local caster = DIRECT_CASTERS[skill]
  if caster ~= nil then return caster(state, snake, events, active_from) end
  local ticks = Skills.duration_ticks(skill)
  if ticks == nil then return false end
  local spec = BUFF_BY_SKILL[skill]
  if spec == nil then return false end
  snake.held_skill = nil
  snake[spec.ticks], snake[spec.start], snake[spec.expires] = ticks, active_from, active_from + ticks
  if events ~= nil then
    local e = Events.push(events, Protocol.EVENT_TYPES.SKILL_CAST, state.tick)
    if e ~= nil then
      e.entity_id, e.skill = snake.entity_id, skill
      e.x_m, e.y_m, e.heading_rad, e.duration_ticks = snake.x_m, snake.y_m, snake.heading_rad, ticks
    end
  end
  return true
end

function Skills.advance_buffs(state, tick)
  local snakes = state.snakes
  for i = 1, state.snake_capacity do
    local snake = snakes[i]
    if snake ~= nil and snake.in_use then
      for s = 1, #BUFF_SPECS do
        local spec = BUFF_SPECS[s]
        local ticks = snake[spec.ticks]
        if ticks ~= nil and ticks > 0 and (tick == nil or tick > (snake[spec.start] or 0)) then
          if ticks > 1 then
            snake[spec.ticks] = ticks - 1
          else
            snake[spec.ticks], snake[spec.start], snake[spec.expires] = 0, 0, 0
          end
        end
      end
    end
  end
end

-- 离房清理：按所有者实体与账号匹配移除放置物，保留其他实体。
function Skills.clear_placed_on_leave(state, owner_id, owner_account_id)
  return PlacedSkills.clear_by_owner(state, owner_id, owner_account_id)
end

-- 以下为阶段③吸附、拾取与 Food 积分成长结算（不对外导出内部几何辅助函数）。
local function can_absorb(snake, pickup)
  if snake == nil or pickup == nil or Pickups.is_in_cooldown(pickup, snake.entity_id) then return false end
  local kind = pickup.pickup_kind or pickup.kind
  if type(kind) ~= "string" then return false end
  if Config.FOOD[kind] ~= nil or Config.STAT_PICKUPS[kind] ~= nil then return true end
  return Skills.is_skill(kind) and snake.held_skill == nil
end

local function is_in_forward_semicircle(snake, tx, ty, radius_m)
  if radius_m <= 0 then return false end
  local dx, dy = tx - snake.x_m, ty - snake.y_m
  local d2 = dx * dx + dy * dy
  if d2 > radius_m * radius_m then return false end
  return dx * math.cos(snake.heading_rad) + dy * math.sin(snake.heading_rad) + ARC_BOUNDARY_EPSILON_M
    >= math.sqrt(d2) * FORWARD_ARC_COS
end

local function apply_pickup(snake, pickup_kind, tick)
  local stat_count = Attributes.apply_stat_pickup(snake, pickup_kind)
  if stat_count ~= nil then
    if Config.STAT_PICKUPS[pickup_kind].ATTRIBUTE == "SIZE" then Movement.sync_segments(snake, nil, tick) end
    return 0, stat_count
  end
  if Skills.pickup(snake, pickup_kind) then return 0, nil end
  local food = Config.FOOD[pickup_kind]
  if food == nil then return 0, nil end
  snake.score = Formulas.clampLiveScore(snake.score + food.SCORE)
  snake.segment_count = Formulas.segmentsFromScore(snake.score)
  snake.segment_x_m = snake.segment_x_m or {}
  snake.segment_y_m = snake.segment_y_m or {}
  Movement.sync_segments(snake, nil, tick)
  return food.SCORE, nil
end

local function pick_pickup(state, events, snake, pickup, pickup_index)
  local pickup_id, pickup_kind, x_m, y_m = pickup.entity_id, pickup.pickup_kind, pickup.x_m, pickup.y_m
  if not state.pickups:remove_at(pickup_index) then return false end
  local score_delta, stat_count = apply_pickup(snake, pickup_kind, state.tick)
  if events ~= nil then
    local e = Events.push(events, Protocol.EVENT_TYPES.PICKUP, state.tick)
    if e ~= nil then
      e.entity_id, e.pickup_id, e.pickup_kind = snake.entity_id, pickup_id, pickup_kind
      e.x_m, e.y_m, e.score_delta, e.stat_pickup_count = x_m, y_m, score_delta, stat_count
    end
  end
  return true
end

local function find_snake_by_id(state, entity_id)
  for i = 1, state.snake_capacity do
    local snake = state.snakes[i]
    if snake ~= nil and snake.in_use and snake.entity_id == entity_id then return snake end
  end
  return nil
end

local function has_any_magnet(state, tick)
  for i = 1, state.snake_capacity do
    local snake = state.snakes[i]
    if snake ~= nil and snake.in_use and Attributes.magnet_radius_m(snake, tick) > 0 then return true end
  end
  return false
end

local function find_absorbing_snake(state, pickup, grid, has_magnet, tick)
  local owner_id = pickup.absorbed_by_entity_id or 0
  if owner_id ~= 0 then
    local owner = find_snake_by_id(state, owner_id)
    if owner ~= nil and can_absorb(owner, pickup) then return owner end
    pickup.absorbed_by_entity_id = 0
  end
  if not has_magnet then return nil end
  local snakes, head_head, head_next = state.snakes, grid.head_head, grid.head_next
  local best_slot = 0
  ---@type table?
  local best_snake = nil
  local min_col, max_col, min_row, max_row = SpatialGrid.cell_range(pickup.x_m, pickup.y_m, MAX_MAGNET_RADIUS_M)
  for row = min_row, max_row do
    local row_offset = (row - 1) * GRID_COLS
    for col = min_col, max_col do
      local slot = head_head[row_offset + col] or 0
      while slot ~= 0 do
        if best_slot == 0 or slot < best_slot then
          local snake = snakes[slot]
          if snake ~= nil and snake.in_use then
            local radius_m = Attributes.magnet_radius_m(snake, tick)
            if radius_m > 0 and can_absorb(snake, pickup)
              and is_in_forward_semicircle(snake, pickup.x_m, pickup.y_m, radius_m)
            then
              best_slot, best_snake = slot, snake
            end
          end
        end
        slot = head_next[slot] or 0
      end
    end
  end
  if best_snake ~= nil then pickup.absorbed_by_entity_id = best_snake.entity_id end
  return best_snake
end

function Skills.step_absorption(state, events)
  local grid = SpatialGrid.ensure(state)
  SpatialGrid.rebuild_snakes(grid, state)
  local tick, pickups, snakes = state.tick, state.pickups, state.snakes
  local head_head, head_next = grid.head_head, grid.head_next
  for i = 1, pickups.capacity do
    local pickup = pickups.slots[i]
    if pickup ~= nil and pickup.in_use then
      local best_slot = 0
      ---@type table?
      local best_snake = nil
      local min_col, max_col, min_row, max_row = SpatialGrid.cell_range(pickup.x_m, pickup.y_m, MAX_HEAD_RADIUS_M)
      for row = min_row, max_row do
        local row_offset = (row - 1) * GRID_COLS
        for col = min_col, max_col do
          local slot = head_head[row_offset + col] or 0
          while slot ~= 0 do
            if best_slot == 0 or slot < best_slot then
              local snake = snakes[slot]
              if snake ~= nil and snake.in_use then
                local dx, dy = pickup.x_m - snake.x_m, pickup.y_m - snake.y_m
                local contact_r = Collision.effective_radius_m(snake, tick)
                if dx * dx + dy * dy <= contact_r * contact_r and not Pickups.is_in_cooldown(pickup, snake.entity_id) then
                  best_slot, best_snake = slot, snake
                end
              end
            end
            slot = head_next[slot] or 0
          end
        end
      end
      if best_snake ~= nil then pick_pickup(state, events, best_snake, pickup, i) end
    end
  end
  -- 仅在直接接触拾取结算完成后初始化阶段局部提示，避免漏判刚经直接接触获得磁场的蛇。
  local has_magnet = has_any_magnet(state, tick)
  for i = 1, pickups.capacity do
    local pickup = pickups.slots[i]
    if pickup ~= nil and pickup.in_use then
      local snake = find_absorbing_snake(state, pickup, grid, has_magnet, tick)
      if snake ~= nil then
        local dx, dy = snake.x_m - pickup.x_m, snake.y_m - pickup.y_m
        local dist_m = math.sqrt(dx * dx + dy * dy)
        local step_m = Formulas.absorptionSpeedMps(Attributes.speed_mps(snake, tick)) / Config.TICK_RATE
        if dist_m <= step_m + Collision.effective_radius_m(snake, tick) then
          pickup.x_m, pickup.y_m = snake.x_m, snake.y_m
          if pick_pickup(state, events, snake, pickup, i)
            and not has_magnet and Attributes.magnet_radius_m(snake, tick) > 0
          then
            has_magnet = true
          end
        else
          local ratio = step_m / dist_m
          pickup.x_m, pickup.y_m = pickup.x_m + dx * ratio, pickup.y_m + dy * ratio
        end
      end
    end
  end
end

return Skills
