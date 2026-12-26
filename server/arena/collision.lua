-- 蛇头边界、蛇身与双蛇头碰撞判定及击杀归属。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local SpatialGrid = require("server.arena.spatial_grid")
local State = require("server.arena.state")
local Pickups = require("server.arena.pickups")

local Config = Kernel.Config
local Events, Attributes, Revive, clamp = State.Events, State.Attributes, State.Revive, State.clamp
local HALF_WIDTH_M, HALF_HEIGHT_M = Config.ARENA.WIDTH_M / 2, Config.ARENA.HEIGHT_M / 2
local MAX_HEAD_RADIUS_M = Config.ATTRIBUTES.SIZE.TEMP_MAX_DIAMETER_M / 2
local GRID_COLS, SEGMENT_STRIDE = SpatialGrid.GRID_COLS, SpatialGrid.SEGMENT_STRIDE
local KILL_DISTANCE_TIE_EPSILON_SQ = 1e-12

local Collision = {}

local function timer_active(ticks, expires_tick, tick)
  if (ticks or 0) <= 0 then return false end
  return not (tick ~= nil and expires_tick ~= nil and expires_tick > 0 and tick >= expires_tick)
end

function Collision.is_invulnerable(snake, tick)
  if snake == nil or snake.in_use == false then return false end
  local buffs = snake.buffs or snake
  local protection_ticks = snake.protection_ticks ~= nil and snake.protection_ticks or buffs.protection_ticks
  local golden_bell_ticks = snake.golden_bell_ticks ~= nil and snake.golden_bell_ticks or buffs.golden_bell_ticks
  return timer_active(protection_ticks, snake.protection_expires_tick, tick)
    or timer_active(golden_bell_ticks, snake.golden_bell_expires_tick, tick)
end

function Collision.effective_radius_m(snake, tick)
  return snake ~= nil and Attributes.head_collision_radius_m(snake, tick) or 0
end

-- 无敌蛇贴墙滑行时钳制到接触内缘；非无敌蛇仅维持协议坐标范围，交由碰撞阶段判死。
function Collision.clamp_to_arena(snake, tick)
  if snake == nil then return end
  local inset_m = Collision.is_invulnerable(snake, tick) and Collision.effective_radius_m(snake, tick) or 0.0
  local max_x_m, max_y_m = HALF_WIDTH_M - inset_m, HALF_HEIGHT_M - inset_m
  snake.x_m = clamp(snake.x_m, -max_x_m, max_x_m)
  snake.y_m = clamp(snake.y_m, -max_y_m, max_y_m)
end

local function mark_death_fields(snake, cause, killer_id, killer_kind, killer_account_id, pre_death_score)
  if snake.pending_death_cause ~= nil then return end
  snake.pre_death_score, snake.pending_death_cause = pre_death_score, cause
  if killer_id == nil or killer_id <= 0 then
    snake.pending_killer_id, snake.pending_killer_kind, snake.pending_killer_account_id = 0, nil, nil
    return
  end
  snake.pending_killer_id, snake.pending_killer_kind, snake.pending_killer_account_id =
    killer_id, killer_kind, killer_account_id
end

function Collision.mark_death_by(snake, cause, killer_id, killer_kind, killer_account_id, pre_death_score)
  if snake ~= nil then
    mark_death_fields(snake, cause, killer_id, killer_kind, killer_account_id, pre_death_score)
  end
end

local function try_update_killer(best_id, best_slot, min_sq, slot, dist_sq, killer_id, killer_slot)
  if dist_sq <= min_sq[slot] + KILL_DISTANCE_TIE_EPSILON_SQ
    and (best_id[slot] == 0 or killer_id < best_id[slot])
  then
    best_id[slot], best_slot[slot] = killer_id, killer_slot
  end
end

local function scan_head_contacts(grid, snakes, capacity, tick, choose_killers)
  local head_head, head_next = grid.head_head, grid.head_next
  local death_flag, min_sq = grid.head_death_flag, grid.head_best_distance_sq
  local best_id, best_slot = grid.head_best_killer_id, grid.head_best_killer_slot
  local head_contact_radius_m, pair_count = MAX_HEAD_RADIUS_M * 2, 0
  for i = 1, capacity do
    local first = snakes[i]
    if first ~= nil and first.in_use
      and first.pending_death_cause == nil and not Collision.is_invulnerable(first, tick)
    then
      local first_r = Collision.effective_radius_m(first, tick)
      local token = SpatialGrid.begin_candidates(grid)
      local min_col, max_col, min_row, max_row = SpatialGrid.cell_range(first.x_m, first.y_m, head_contact_radius_m)
      for row = min_row, max_row do
        local row_offset = (row - 1) * GRID_COLS
        for col = min_col, max_col do
          local slot = head_head[row_offset + col] or 0
          while slot ~= 0 do
            if slot > i then SpatialGrid.add_candidate(grid, slot, token) end
            slot = head_next[slot] or 0
          end
        end
      end
      local candidates, count = SpatialGrid.sort_candidates(grid)
      for idx = 1, count do
        local slot = candidates[idx] or 0
        local second = snakes[slot]
        if second ~= nil and second.in_use
          and second.pending_death_cause == nil and not Collision.is_invulnerable(second, tick)
        then
          local radius_sum = first_r + Collision.effective_radius_m(second, tick)
          local dx, dy = first.x_m - second.x_m, first.y_m - second.y_m
          local dist_sq = dx * dx + dy * dy
          if dist_sq <= radius_sum * radius_sum then
            if choose_killers then
              try_update_killer(best_id, best_slot, min_sq, i, dist_sq, second.entity_id, slot)
              try_update_killer(best_id, best_slot, min_sq, slot, dist_sq, first.entity_id, i)
            else
              death_flag[i], death_flag[slot] = true, true
              if dist_sq < min_sq[i] then min_sq[i] = dist_sq end
              if dist_sq < min_sq[slot] then min_sq[slot] = dist_sq end
              pair_count = pair_count + 1
            end
          end
        end
      end
    end
  end
  return pair_count
end

local function settle_head_on_head(grid, snakes, capacity, tick)
  local death_flag, min_sq = grid.head_death_flag, grid.head_best_distance_sq
  local best_id, best_slot = grid.head_best_killer_id, grid.head_best_killer_slot
  for i = 1, capacity do
    death_flag[i], min_sq[i], best_id[i], best_slot[i] = false, math.huge, 0, 0
  end
  if scan_head_contacts(grid, snakes, capacity, tick, false) == 0 then return end
  scan_head_contacts(grid, snakes, capacity, tick, true)
  local cause = Protocol.DEATH_CAUSES.HEAD_ON_HEAD
  for i = 1, capacity do
    if death_flag[i] then
      local victim, killer = snakes[i], snakes[best_slot[i]]
      if victim ~= nil and killer ~= nil and victim.in_use and victim.pending_death_cause == nil then
        mark_death_fields(victim, cause, best_id[i], killer.kind, killer.account_id)
      end
    end
  end
end

function Collision.step(state)
  local tick, snakes, capacity = state.tick, state.snakes, state.snake_capacity
  for i = 1, capacity do
    local snake = snakes[i]
    if snake ~= nil and snake.in_use and not Collision.is_invulnerable(snake, tick) then
      local r = Collision.effective_radius_m(snake, tick)
      if snake.x_m - r <= -HALF_WIDTH_M or snake.x_m + r >= HALF_WIDTH_M
        or snake.y_m - r <= -HALF_HEIGHT_M or snake.y_m + r >= HALF_HEIGHT_M
      then
        mark_death_fields(snake, Protocol.DEATH_CAUSES.WALL, 0, nil, nil)
      end
    end
  end
  local grid = SpatialGrid.ensure(state)
  SpatialGrid.rebuild_snakes(grid, state)
  local segment_head = grid.segment_head
  settle_head_on_head(grid, snakes, capacity, tick)
  for i = 1, capacity do
    local head = snakes[i]
    if head ~= nil and head.in_use
      and head.pending_death_cause == nil and not Collision.is_invulnerable(head, tick)
    then
      local head_r = Collision.effective_radius_m(head, tick)
      local min_col, max_col, min_row, max_row = SpatialGrid.cell_range(head.x_m, head.y_m, head_r + MAX_HEAD_RADIUS_M)
      local best_owner_slot = 0
      ---@type table?
      local best_owner = nil
      for row = min_row, max_row do
        local row_offset = (row - 1) * GRID_COLS
        for col = min_col, max_col do
          local entry = segment_head[row_offset + col] or 0
          while entry ~= 0 do
            local owner_slot = assert(math.tointeger((entry - 1) // SEGMENT_STRIDE + 1))
            local seg_idx = assert(math.tointeger((entry - 1) % SEGMENT_STRIDE + 1))
            local owner = snakes[owner_slot]
            local owner_next = owner ~= nil and owner.segment_grid_next or nil
            local next_entry = owner_next ~= nil and (owner_next[seg_idx] or 0) or 0
            if owner_slot ~= i
              and (best_owner_slot == 0 or owner_slot < best_owner_slot)
              and owner ~= nil and owner.in_use and not Collision.is_invulnerable(owner, tick)
            then
              local seg_x, seg_y = owner.segment_x_m, owner.segment_y_m
              local sx, sy = seg_x and seg_x[seg_idx] or nil, seg_y and seg_y[seg_idx] or nil
              if sx ~= nil and sy ~= nil then
                local threshold_m = head_r + Collision.effective_radius_m(owner, tick)
                local dx, dy = sx - head.x_m, sy - head.y_m
                if dx * dx + dy * dy <= threshold_m * threshold_m then
                  best_owner_slot, best_owner = owner_slot, owner
                end
              end
            end
            entry = next_entry
          end
        end
      end
      if best_owner ~= nil then
        mark_death_fields(
          head, Protocol.DEATH_CAUSES.SNAKE_BODY, best_owner.entity_id, best_owner.kind, best_owner.account_id
        )
      end
    end
  end
end

function Collision.settle_deaths(state, events)
  local tick, snakes = state.tick, state.snakes
  for i = 1, state.snake_capacity do
    local snake = snakes[i]
    if snake ~= nil and snake.in_use and snake.pending_death_cause ~= nil then
      local cause, killer_id, victim_id = snake.pending_death_cause, snake.pending_killer_id, snake.entity_id
      if events ~= nil then
        local death = Events.push(events, Protocol.EVENT_TYPES.DEATH, tick)
        if death ~= nil then
          death.entity_id, death.cause = victim_id, cause
          death.killer_id = killer_id > 0 and killer_id or nil
          death.x_m, death.y_m = snake.x_m, snake.y_m
        end
        if killer_id > 0 then
          local kill = Events.push(events, Protocol.EVENT_TYPES.KILL, tick)
          if kill ~= nil then kill.killer_id, kill.victim_id, kill.cause = killer_id, victim_id, cause end
          local killer_account = snake.pending_killer_account_id
          if snake.pending_killer_kind == Protocol.ENTITY_KINDS.PLAYER
            and type(killer_account) == "string" and #killer_account > 0
          then
            local delta = Events.push(events, Protocol.EVENT_TYPES.LEADERBOARD_DELTA, tick)
            if delta ~= nil then
              delta.board, delta.account_id, delta.delta = Protocol.LEADERBOARD_BOARDS.KILLS, killer_account, 1
            end
          end
        end
      end
      Pickups.settle_death(state, events, snake)
      Revive.begin_waiting(state, snake)
      state:release_snake_at(i)
    end
  end
end

return Collision
