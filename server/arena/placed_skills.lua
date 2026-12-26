-- 放置物技能：泥巴沼泽、自动炮台与伪装地雷的施放、减速、阶段④两步结算、单遍计时推进与离房清理。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local SpatialGrid = require("server.arena.spatial_grid")
local State = require("server.arena.state")
local Pickups = require("server.arena.pickups")
local Collision = require("server.arena.collision")
local Movement = require("server.arena.movement")

local Config, Formulas = Kernel.Config, Kernel.Formulas
local Events, clamp = State.Events, State.clamp
local TICK_RATE = Config.TICK_RATE
local HALF_WIDTH_M, HALF_HEIGHT_M = Config.ARENA.WIDTH_M / 2, Config.ARENA.HEIGHT_M / 2
local MAX_HEAD_RADIUS_M = Config.ATTRIBUTES.SIZE.TEMP_MAX_DIAMETER_M / 2
local GRID_COLS, SEGMENT_STRIDE = SpatialGrid.GRID_COLS, SpatialGrid.SEGMENT_STRIDE
local PLACED_KINDS, SKILLS = Protocol.PLACED_KINDS, Protocol.SKILLS
local MUD_KIND, TURRET_KIND, MINE_KIND = PLACED_KINDS.MUD_SWAMP, PLACED_KINDS.AUTO_TURRET, PLACED_KINDS.DISGUISE_MINE
local MUD_SKILL, TURRET_SKILL, MINE_SKILL = SKILLS.MUD_SWAMP, SKILLS.AUTO_TURRET, SKILLS.DISGUISE_MINE

local MUD_CFG, TURRET_CFG, MINE_CFG = Config.SKILLS.MudSwamp, Config.SKILLS.AutoTurret, Config.SKILLS.DisguiseMine
local MUD_LANDING_TICKS = assert(math.tointeger(MUD_CFG.LANDING_S * TICK_RATE))
local MUD_DURATION_TICKS = assert(math.tointeger(MUD_CFG.DURATION_S * TICK_RATE))
local TURRET_DURATION_TICKS = assert(math.tointeger(TURRET_CFG.DURATION_S * TICK_RATE))
local TURRET_MAX_ACTIVE = assert(math.tointeger(TURRET_CFG.MAX_ACTIVE_COUNT))
local TURRET_DAMAGE = assert(math.tointeger(TURRET_CFG.SCORE_DAMAGE))
local TURRET_DROP_FOOD10 = assert(math.tointeger(TURRET_CFG.DROP_FOOD10_COUNT))
local TURRET_VICTIM_CD_TICKS = assert(math.tointeger(TURRET_CFG.VICTIM_PICKUP_COOLDOWN_S * TICK_RATE))
-- 0.25 s 在 30 Hz 下折合 7.5 tick，以 8/7 tick 整数交替等价调度，避免浮点累加。
local TURRET_HALF_TICKS = assert(math.tointeger(TURRET_CFG.ATTACK_INTERVAL_S * TICK_RATE * 2))
local TURRET_SHORT_TICKS = TURRET_HALF_TICKS // 2
local TURRET_LONG_TICKS = TURRET_SHORT_TICKS + (TURRET_HALF_TICKS % 2)
local MINE_DURATION_TICKS = assert(math.tointeger(MINE_CFG.DURATION_S * TICK_RATE))
local MINE_MAX_ACTIVE = assert(math.tointeger(MINE_CFG.MAX_ACTIVE_COUNT))

local PlacedSkills = {}

local function matches_owner(entity, owner_id, owner_account_id)
  return entity.owner_id == owner_id
    or (owner_account_id ~= nil and entity.owner_account_id == owner_account_id)
end

local function is_enemy_snake(entity, snake)
  return snake ~= nil and snake.in_use and snake.pending_death_cause == nil
    and not matches_owner(entity, snake.entity_id, snake.account_id)
end

local function push_expire_event(events, tick, entity, skill)
  if events == nil then return end
  local e = Events.push(events, Protocol.EVENT_TYPES.SKILL_EXPIRE, tick)
  if e ~= nil then
    e.entity_id, e.skill, e.x_m, e.y_m = entity.entity_id, skill, entity.x_m, entity.y_m
  end
end

-- 统一检查放置物上限、单账号超限淘汰（炮台淘汰不发过期事件，地雷淘汰必须发过期事件）并推送施放事件。
local function deploy_placed(
  state, snake, events, kind, skill, max_active, emit_expire_on_evict, tx, ty, radius_m, duration_ticks, extra
)
  if state == nil or snake == nil then return false end
  local placed = state.placed
  if placed == nil then
    placed = {}
    state.placed = placed
  end
  ---@type integer?
  local replace_index = nil
  if max_active ~= nil then
    local active_count, oldest_id = 0, math.huge
    for i = 1, #placed do
      local entity = placed[i]
      if entity ~= nil and entity.kind == kind and matches_owner(entity, snake.entity_id, snake.account_id) then
        active_count = active_count + 1
        if entity.entity_id < oldest_id then oldest_id, replace_index = entity.entity_id, i end
      end
    end
    if active_count < max_active then replace_index = nil end
  end
  local effective_count = #placed - (replace_index ~= nil and 1 or 0)
  if effective_count >= Protocol.LIMITS.MAX_PLACED
    or state.next_entity_id == nil or state.next_entity_id > Protocol.LIMITS.MAX_ENTITY_ID
  then
    return false
  end
  if replace_index ~= nil then
    local evicted = table.remove(placed, replace_index)
    if emit_expire_on_evict and evicted ~= nil then push_expire_event(events, state.tick, evicted, skill) end
  end
  local entity_id = state.next_entity_id
  state.next_entity_id = entity_id + 1
  snake.held_skill = nil
  extra.entity_id, extra.kind = entity_id, kind
  extra.owner_id, extra.owner_account_id = snake.entity_id, snake.account_id
  extra.created_tick, extra.color_index = state.tick, snake.color_index
  extra.x_m, extra.y_m, extra.radius_m, extra.remaining_ticks = tx, ty, radius_m, duration_ticks
  placed[#placed + 1] = extra
  if events ~= nil then
    local e = Events.push(events, Protocol.EVENT_TYPES.SKILL_CAST, state.tick)
    if e ~= nil then
      e.entity_id, e.skill = snake.entity_id, skill
      e.x_m, e.y_m, e.heading_rad = snake.x_m, snake.y_m, snake.heading_rad
      e.target_x_m, e.target_y_m, e.radius_m, e.duration_ticks = tx, ty, radius_m, duration_ticks
    end
  end
  return true
end

function PlacedSkills.cast_mud_swamp(state, snake, events)
  if state == nil or snake == nil then return false end
  local tx = clamp(snake.x_m + math.cos(snake.heading_rad) * MUD_CFG.CAST_DISTANCE_M, -HALF_WIDTH_M, HALF_WIDTH_M)
  local ty = clamp(snake.y_m + math.sin(snake.heading_rad) * MUD_CFG.CAST_DISTANCE_M, -HALF_HEIGHT_M, HALF_HEIGHT_M)
  return deploy_placed(state, snake, events, MUD_KIND, MUD_SKILL, nil, false, tx, ty, MUD_CFG.RADIUS_M, MUD_DURATION_TICKS, {
    activation_ticks = MUD_LANDING_TICKS,
    activation_tick = state.tick + MUD_LANDING_TICKS,
    expires_tick = state.tick + MUD_LANDING_TICKS + MUD_DURATION_TICKS,
  })
end

function PlacedSkills.cast_auto_turret(state, snake, events, first_active_tick)
  if state == nil or snake == nil then return false end
  local active_from = first_active_tick or state.tick
  return deploy_placed(
    state, snake, events, TURRET_KIND, TURRET_SKILL, TURRET_MAX_ACTIVE, false,
    snake.x_m, snake.y_m, TURRET_CFG.ATTACK_RADIUS_M, TURRET_DURATION_TICKS,
    {
      owner_kind = snake.kind, activation_ticks = 0, cooldown_ticks = 0, cooldown_updated_tick = 0,
      active_from_tick = active_from, expires_tick = active_from + TURRET_DURATION_TICKS, attack_phase = 0,
    }
  )
end

function PlacedSkills.cast_disguise_mine(state, snake, events, first_active_tick)
  if state == nil or snake == nil then return false end
  local tx = clamp(snake.x_m - math.cos(snake.heading_rad) * MINE_CFG.PLACE_BEHIND_M, -HALF_WIDTH_M, HALF_WIDTH_M)
  local ty = clamp(snake.y_m - math.sin(snake.heading_rad) * MINE_CFG.PLACE_BEHIND_M, -HALF_HEIGHT_M, HALF_HEIGHT_M)
  local active_from = first_active_tick or state.tick
  return deploy_placed(state, snake, events, MINE_KIND, MINE_SKILL, MINE_MAX_ACTIVE, true, tx, ty, 0, MINE_DURATION_TICKS, {
    owner_kind = snake.kind, activation_ticks = 0, active_from_tick = active_from,
    expires_tick = active_from + MINE_DURATION_TICKS, disguise_as = MINE_CFG.DISGUISE_AS,
  })
end

-- 离房清理：仅供主动退房/掉线按所有者移除；阵亡与 NPC 待退场均保留放置物至到期或触发。
function PlacedSkills.clear_by_owner(state, owner_id, owner_account_id)
  local placed = state ~= nil and state.placed or nil
  if placed == nil then return 0 end
  local removed, write_index, count = 0, 0, #placed
  for i = 1, count do
    local entity = placed[i]
    if entity ~= nil then
      if matches_owner(entity, owner_id, owner_account_id) then
        removed = removed + 1
      else
        write_index = write_index + 1
        placed[write_index] = entity
      end
    end
  end
  for i = write_index + 1, count do placed[i] = nil end
  return removed
end

-- 阶段②紧邻 Movement.step 前刷新泥巴沼泽减速状态。
function PlacedSkills.update_slowed(state)
  local placed, snakes, tick = state.placed, state.snakes, state.tick
  if placed == nil or #placed == 0 then
    for i = 1, state.snake_capacity do
      local snake = snakes[i]
      if snake ~= nil then snake.mud_slowed = false end
    end
    return
  end
  local grid = SpatialGrid.ensure(state)
  SpatialGrid.rebuild_placed(grid, state)
  local placed_head, placed_next = grid.placed_head, grid.placed_next
  for i = 1, state.snake_capacity do
    local snake = snakes[i]
    if snake ~= nil then
      local slowed = false
      if snake.in_use and not Collision.is_invulnerable(snake, tick) then
        local x_m, y_m, eid, aid = snake.x_m, snake.y_m, snake.entity_id, snake.account_id
        local min_col, max_col, min_row, max_row = SpatialGrid.cell_range(x_m, y_m, MUD_CFG.RADIUS_M)
        for row = min_row, max_row do
          local row_offset = (row - 1) * GRID_COLS
          for col = min_col, max_col do
            local idx = placed_head[row_offset + col] or 0
            while idx ~= 0 and not slowed do
              local e = placed[idx]
              if e ~= nil and e.kind == MUD_KIND and e.remaining_ticks > 0
                and (e.activation_tick ~= nil and tick >= e.activation_tick
                  or e.activation_tick == nil and e.activation_ticks == 0)
                and (e.expires_tick == nil or tick < e.expires_tick)
                and not matches_owner(e, eid, aid)
              then
                local dx, dy = x_m - e.x_m, y_m - e.y_m
                if dx * dx + dy * dy <= e.radius_m * e.radius_m then slowed = true end
              end
              idx = placed_next[idx] or 0
            end
            if slowed then break end
          end
          if slowed then break end
        end
      end
      snake.mud_slowed = slowed
    end
  end
end

local function find_turret_target(state, entity, grid)
  local snakes, x_m, y_m, radius_m = state.snakes, entity.x_m, entity.y_m, entity.radius_m
  local radius_sq = radius_m * radius_m
  local min_col, max_col, min_row, max_row = SpatialGrid.cell_range(x_m, y_m, radius_m)
  local segment_head = grid.segment_head
  ---@type table?
  local best_owner = nil
  local best_x, best_y, best_id, best_seg, best_sq = 0, 0, math.huge, math.huge, math.huge
  for row = min_row, max_row do
    local row_offset = (row - 1) * GRID_COLS
    for col = min_col, max_col do
      local entry = segment_head[row_offset + col] or 0
      while entry ~= 0 do
        local slot, seg_idx = (entry - 1) // SEGMENT_STRIDE + 1, (entry - 1) % SEGMENT_STRIDE + 1
        local snake = snakes[slot]
        local seg_next = snake ~= nil and snake.segment_grid_next or nil
        local next_entry = seg_next ~= nil and (seg_next[seg_idx] or 0) or 0
        if snake ~= nil and is_enemy_snake(entity, snake) and seg_idx <= (snake.segment_count or 0) then
          local sx = snake.segment_x_m and snake.segment_x_m[seg_idx] or nil
          local sy = snake.segment_y_m and snake.segment_y_m[seg_idx] or nil
          if sx ~= nil and sy ~= nil then
            local dx, dy = sx - x_m, sy - y_m
            local d2 = dx * dx + dy * dy
            if d2 <= radius_sq then
              local eid = snake.entity_id
              if d2 < best_sq or (d2 == best_sq and (eid < best_id or (eid == best_id and seg_idx < best_seg))) then
                best_sq, best_id, best_seg, best_owner, best_x, best_y = d2, eid, seg_idx, snake, sx, sy
              end
            end
          end
        end
        entry = next_entry
      end
    end
  end
  if best_owner ~= nil then return best_owner, best_x, best_y end
  ---@type table?
  local best_head = nil
  local best_head_id, best_head_sq = math.huge, math.huge
  local head_head, head_next = grid.head_head, grid.head_next
  for row = min_row, max_row do
    local row_offset = (row - 1) * GRID_COLS
    for col = min_col, max_col do
      local slot = head_head[row_offset + col] or 0
      while slot ~= 0 do
        local snake = snakes[slot]
        if snake ~= nil and is_enemy_snake(entity, snake) then
          local dx, dy = snake.x_m - x_m, snake.y_m - y_m
          local d2 = dx * dx + dy * dy
          if d2 <= radius_sq and (d2 < best_head_sq or (d2 == best_head_sq and snake.entity_id < best_head_id)) then
            best_head, best_head_id, best_head_sq = snake, snake.entity_id, d2
          end
        end
        slot = head_next[slot] or 0
      end
    end
  end
  if best_head ~= nil then return best_head, best_head.x_m, best_head.y_m end
  return nil
end

local function apply_turret_hit(state, entity, events, victim, hit_x_m, hit_y_m)
  if Collision.is_invulnerable(victim, state.tick) then return end
  local prev_score = victim.score
  local score = Formulas.clampLiveScore(prev_score - TURRET_DAMAGE)
  victim.score, victim.segment_count = score, Formulas.segmentsFromScore(score)
  Movement.sync_segments(victim, nil, state.tick)
  if events ~= nil then
    local e = Events.push(events, Protocol.EVENT_TYPES.SKILL_HIT, state.tick)
    if e ~= nil then
      e.entity_id, e.victim_id, e.skill = entity.entity_id, victim.entity_id, TURRET_SKILL
      e.x_m, e.y_m, e.score_delta = hit_x_m, hit_y_m, -TURRET_DAMAGE
    end
  end
  for _ = 1, TURRET_DROP_FOOD10 do
    Pickups.spawn_food10(state, events, hit_x_m, hit_y_m, victim.entity_id, victim.entity_id, TURRET_VICTIM_CD_TICKS)
  end
  if not Formulas.isAliveAtScore(score) then
    Collision.mark_death_by(
      victim, Protocol.DEATH_CAUSES.AUTO_TURRET, entity.owner_id, entity.owner_kind, entity.owner_account_id, prev_score
    )
    Collision.settle_deaths(state, events)
  end
end

-- 阶段④第一步：自动炮台先结算并即时移除致死受害蛇，严禁与地雷合为单遍。
function PlacedSkills.step_turrets(state, events)
  local placed = state.placed
  if placed == nil then return end
  local grid = SpatialGrid.ensure(state)
  SpatialGrid.rebuild_snakes(grid, state)
  local tick = state.tick
  for i = 1, #placed do
    local e = placed[i]
    if e ~= nil and e.kind == TURRET_KIND and e.remaining_ticks > 0
      and (e.expires_tick == nil or tick < e.expires_tick) and e.cooldown_ticks <= 1
    then
      local phase = e.attack_phase or 0
      e.cooldown_ticks = phase == 0 and TURRET_LONG_TICKS or TURRET_SHORT_TICKS
      e.cooldown_updated_tick, e.attack_phase = tick, (phase + 1) % 2
      local victim, hx, hy = find_turret_target(state, e, grid)
      if victim ~= nil and hx ~= nil and hy ~= nil then apply_turret_hit(state, e, events, victim, hx, hy) end
    end
  end
end

-- 阶段④第二步：重建蛇网格后结算伪装地雷触发，并立即结算致死避免阶段⑤误将死蛇当活体。
function PlacedSkills.resolve_mines(state, events)
  local placed = state.placed
  if placed == nil or #placed == 0 then return end
  local grid = SpatialGrid.ensure(state)
  SpatialGrid.rebuild_snakes(grid, state)
  local head_head, head_next, snakes = grid.head_head, grid.head_next, state.snakes
  local write_index, count, marked_death, tick = 0, #placed, false, state.tick
  for i = 1, count do
    local e = placed[i]
    if e ~= nil then
      local detonated = false
      if e.kind == MINE_KIND and e.remaining_ticks > 0 and (e.expires_tick == nil or tick < e.expires_tick) then
        local best_slot = 0
        ---@type table?
        local best_snake = nil
        local min_col, max_col, min_row, max_row = SpatialGrid.cell_range(e.x_m, e.y_m, MAX_HEAD_RADIUS_M)
        for row = min_row, max_row do
          local row_offset = (row - 1) * GRID_COLS
          for col = min_col, max_col do
            local slot = head_head[row_offset + col] or 0
            while slot ~= 0 do
              if best_slot == 0 or slot < best_slot then
                local snake = snakes[slot]
                if snake ~= nil and is_enemy_snake(e, snake) and not Collision.is_invulnerable(snake, tick) then
                  local dx, dy = e.x_m - snake.x_m, e.y_m - snake.y_m
                  local r = Collision.effective_radius_m(snake, tick)
                  if dx * dx + dy * dy <= r * r then best_slot, best_snake = slot, snake end
                end
              end
              slot = head_next[slot] or 0
            end
          end
        end
        if best_snake ~= nil then
          if events ~= nil then
            local hit = Events.push(events, Protocol.EVENT_TYPES.SKILL_HIT, tick)
            if hit ~= nil then
              hit.entity_id, hit.victim_id, hit.skill = e.owner_id, best_snake.entity_id, MINE_SKILL
              hit.x_m, hit.y_m, hit.score_delta = e.x_m, e.y_m, -(math.tointeger(best_snake.score) or 0)
            end
          end
          Collision.mark_death_by(best_snake, Protocol.DEATH_CAUSES.DISGUISE_MINE, e.owner_id, e.owner_kind, e.owner_account_id)
          marked_death, detonated = true, true
        end
      end
      if not detonated then
        write_index = write_index + 1
        placed[write_index] = e
      end
    end
  end
  for i = write_index + 1, count do placed[i] = nil end
  if marked_death then Collision.settle_deaths(state, events) end
end

-- 阶段⑨单遍推进全部放置物计时，保留三类放置物的首拍条件、落地延迟与炮台冷却递减规则。
function PlacedSkills.advance(state, events, tick)
  local placed = state.placed
  if placed == nil then return end
  local write_index, count = 0, #placed
  for i = 1, count do
    local e = placed[i]
    if e ~= nil then
      local expired, kind = false, e.kind
      if kind == MUD_KIND then
        if tick == nil or e.created_tick ~= tick then
          if e.activation_ticks > 0 then
            e.activation_ticks = e.activation_ticks - 1
          else
            e.remaining_ticks = e.remaining_ticks - 1
            if e.remaining_ticks <= 0 then
              expired = true
              push_expire_event(events, state.tick, e, MUD_SKILL)
            end
          end
        end
      elseif (kind == TURRET_KIND or kind == MINE_KIND)
        and (tick == nil or tick > (e.active_from_tick or e.created_tick))
      then
        local remaining = e.remaining_ticks - 1
        if remaining <= 0 then
          expired = true
          push_expire_event(events, state.tick, e, kind == TURRET_KIND and TURRET_SKILL or MINE_SKILL)
        else
          e.remaining_ticks = remaining
          if kind == TURRET_KIND and e.cooldown_ticks > 0 and e.cooldown_updated_tick ~= tick then
            e.cooldown_ticks = e.cooldown_ticks - 1
          end
        end
      end
      if not expired then
        write_index = write_index + 1
        placed[write_index] = e
      end
    end
  end
  for i = write_index + 1, count do placed[i] = nil end
end

return PlacedSkills
