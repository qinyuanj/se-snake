-- NPC AI 决策规则：整数 tick 节拍、合法目标筛选与技能检测几何。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Skills = require("server.arena.skills")
local DropPool = require("server.arena.drop_pool")
local Movement = require("server.arena.movement")
local SpatialGrid = require("server.arena.spatial_grid")

local Config = Kernel.Config
local AI_CONFIG = Config.NPC.AI
-- 0.25 s 在 30 Hz 下为 7.5 tick，用 8/7 tick 交替整数调度等价逼近，避免浮点累加。
local DECISION_HALF_TICKS = assert(math.tointeger(
  AI_CONFIG.DECISION_INTERVAL_S * Config.TICK_RATE * 2
))
local DECISION_SHORT_TICKS = DECISION_HALF_TICKS // 2
local DECISION_LONG_TICKS = DECISION_SHORT_TICKS + (DECISION_HALF_TICKS % 2)
local DISGUISE_MINE_KIND = Protocol.PLACED_KINDS.DISGUISE_MINE
local DISGUISE_AS = Config.SKILLS.DisguiseMine.DISGUISE_AS
local NPC_KIND = Protocol.ENTITY_KINDS.NPC
local GEOMETRY_EPSILON_M = 1e-9
local INK_BOMB_MIN_RANGE_M = AI_CONFIG.INK_BOMB_MIN_RANGE_M
local INK_BOMB_MAX_RANGE_M = AI_CONFIG.INK_BOMB_MAX_RANGE_M
local INK_BOMB_HALF_ANGLE_COS = math.cos(math.rad(AI_CONFIG.INK_BOMB_HALF_ANGLE_DEG))
local MUD_SWAMP_MIN_RANGE_M = AI_CONFIG.MUD_SWAMP_MIN_RANGE_M
local MUD_SWAMP_MAX_RANGE_M = AI_CONFIG.MUD_SWAMP_MAX_RANGE_M
local MUD_SWAMP_HALF_ANGLE_COS = math.cos(math.rad(AI_CONFIG.MUD_SWAMP_HALF_ANGLE_DEG))
local FIRE_RING_RADIUS_M = AI_CONFIG.FIRE_RING_DETECT_RADIUS_M
local SCALPEL_LENGTH_M = AI_CONFIG.SCALPEL_DETECT_LENGTH_M
local SCALPEL_HALF_WIDTH_M = AI_CONFIG.SCALPEL_DETECT_WIDTH_M / 2
local SCALPEL_QUERY_RADIUS_M = math.sqrt(
  SCALPEL_LENGTH_M * SCALPEL_LENGTH_M + SCALPEL_HALF_WIDTH_M * SCALPEL_HALF_WIDTH_M
)
local BOUNDARY_AVOID_DISTANCE_M = AI_CONFIG.BOUNDARY_AVOID_DISTANCE_M
local HALF_WIDTH_M = Config.ARENA.WIDTH_M / 2
local HALF_HEIGHT_M = Config.ARENA.HEIGHT_M / 2
local GRID_COLS = SpatialGrid.GRID_COLS
local GRID_ROWS = SpatialGrid.GRID_ROWS
local CELL_SIZE_M = SpatialGrid.CELL_SIZE_M
local SEGMENT_STRIDE = SpatialGrid.SEGMENT_STRIDE
local IMMEDIATE_SKILLS = {
  [Protocol.SKILLS.GOLDEN_BELL] = true,
  [Protocol.SKILLS.VACUUM] = true,
  [Protocol.SKILLS.SPEED_BOOTS] = true,
  [Protocol.SKILLS.GIANTIZE] = true,
  [Protocol.SKILLS.AUTO_TURRET] = true,
  [Protocol.SKILLS.DISGUISE_MINE] = true,
}

local NpcAi = {}

---@param step_index integer?
---@return integer
function NpcAi.decision_interval_ticks(step_index)
  local index = math.tointeger(step_index) or 0
  if index % 2 == 0 then
    return DECISION_LONG_TICKS
  end
  return DECISION_SHORT_TICKS
end

---@param x_m number?
---@param y_m number?
---@return boolean
function NpcAi.is_near_boundary(x_m, y_m)
  if x_m == nil or y_m == nil then
    return false
  end
  return x_m + HALF_WIDTH_M < BOUNDARY_AVOID_DISTANCE_M
    or HALF_WIDTH_M - x_m < BOUNDARY_AVOID_DISTANCE_M
    or y_m + HALF_HEIGHT_M < BOUNDARY_AVOID_DISTANCE_M
    or HALF_HEIGHT_M - y_m < BOUNDARY_AVOID_DISTANCE_M
end

-- 返回目标对 NPC 呈现的拾取物类型；非法目标返回 nil，敌方 DisguiseMine 呈现为 Food5。
---@param snake table?
---@param target table?
---@return string?
function NpcAi.visible_pickup_kind(snake, target)
  if snake == nil or target == nil then
    return nil
  end
  if target.pickup_kind ~= nil then
    if target.in_use == false then
      return nil
    end
    if DropPool.is_in_cooldown(target, snake.entity_id) then
      return nil
    end
    local pickup_kind = target.pickup_kind
    if Config.FOOD[pickup_kind] ~= nil or Config.STAT_PICKUPS[pickup_kind] ~= nil then
      return pickup_kind
    end
    if Skills.is_skill(pickup_kind) then
      if snake.held_skill ~= nil then
        return nil
      end
      return pickup_kind
    end
    return nil
  end
  if target.kind == DISGUISE_MINE_KIND and target.owner_id ~= nil then
    if target.owner_id == snake.entity_id then
      return nil
    end
    if snake.account_id ~= nil and target.owner_account_id == snake.account_id then
      return nil
    end
    return DISGUISE_AS
  end
  return nil
end

local function is_in_forward_sector(
  origin_x_m,
  origin_y_m,
  heading_rad,
  target_x_m,
  target_y_m,
  min_range_m,
  max_range_m,
  half_angle_cos
)
  local dx_m = target_x_m - origin_x_m
  local dy_m = target_y_m - origin_y_m
  local distance_m = math.sqrt(dx_m * dx_m + dy_m * dy_m)
  if distance_m < min_range_m - GEOMETRY_EPSILON_M
    or distance_m > max_range_m + GEOMETRY_EPSILON_M
  then
    return false
  end
  local forward_m = dx_m * math.cos(heading_rad) + dy_m * math.sin(heading_rad)
  return forward_m + GEOMETRY_EPSILON_M >= distance_m * half_angle_cos
end

---@param origin_x_m number
---@param origin_y_m number
---@param heading_rad number
---@param target_x_m number
---@param target_y_m number
---@return boolean
function NpcAi.is_in_ink_bomb_range(
  origin_x_m,
  origin_y_m,
  heading_rad,
  target_x_m,
  target_y_m
)
  return is_in_forward_sector(
    origin_x_m,
    origin_y_m,
    heading_rad,
    target_x_m,
    target_y_m,
    INK_BOMB_MIN_RANGE_M,
    INK_BOMB_MAX_RANGE_M,
    INK_BOMB_HALF_ANGLE_COS
  )
end

---@param origin_x_m number
---@param origin_y_m number
---@param heading_rad number
---@param target_x_m number
---@param target_y_m number
---@return boolean
function NpcAi.is_in_mud_swamp_range(
  origin_x_m,
  origin_y_m,
  heading_rad,
  target_x_m,
  target_y_m
)
  return is_in_forward_sector(
    origin_x_m,
    origin_y_m,
    heading_rad,
    target_x_m,
    target_y_m,
    MUD_SWAMP_MIN_RANGE_M,
    MUD_SWAMP_MAX_RANGE_M,
    MUD_SWAMP_HALF_ANGLE_COS
  )
end

---@param origin_x_m number
---@param origin_y_m number
---@param _heading_rad number
---@param target_x_m number
---@param target_y_m number
---@return boolean
function NpcAi.is_in_fire_ring_range(
  origin_x_m,
  origin_y_m,
  _heading_rad,
  target_x_m,
  target_y_m
)
  local dx_m = target_x_m - origin_x_m
  local dy_m = target_y_m - origin_y_m
  local distance_m = math.sqrt(dx_m * dx_m + dy_m * dy_m)
  return distance_m <= FIRE_RING_RADIUS_M + GEOMETRY_EPSILON_M
end

---@param origin_x_m number
---@param origin_y_m number
---@param heading_rad number
---@param target_x_m number
---@param target_y_m number
---@return boolean
function NpcAi.is_in_scalpel_slash(
  origin_x_m,
  origin_y_m,
  heading_rad,
  target_x_m,
  target_y_m
)
  local dx_m = target_x_m - origin_x_m
  local dy_m = target_y_m - origin_y_m
  local dir_x_m = math.cos(heading_rad)
  local dir_y_m = math.sin(heading_rad)
  local forward_m = dx_m * dir_x_m + dy_m * dir_y_m
  if forward_m < -GEOMETRY_EPSILON_M
    or forward_m > SCALPEL_LENGTH_M + GEOMETRY_EPSILON_M
  then
    return false
  end
  local lateral_m = dy_m * dir_x_m - dx_m * dir_y_m
  return math.abs(lateral_m) <= SCALPEL_HALF_WIDTH_M + GEOMETRY_EPSILON_M
end

-- 攻击类技能检测元数据唯一映射：纯规则判定与空间网格判定共用同一解析结果。
local SKILL_DETECTORS = {
  [Protocol.SKILLS.INK_BOMB] = {
    detect = NpcAi.is_in_ink_bomb_range,
    query_radius_m = INK_BOMB_MAX_RANGE_M,
    checks_segments = false,
  },
  [Protocol.SKILLS.MUD_SWAMP] = {
    detect = NpcAi.is_in_mud_swamp_range,
    query_radius_m = MUD_SWAMP_MAX_RANGE_M,
    checks_segments = false,
  },
  [Protocol.SKILLS.FIRE_RING] = {
    detect = NpcAi.is_in_fire_ring_range,
    query_radius_m = FIRE_RING_RADIUS_M,
    checks_segments = false,
  },
  [Protocol.SKILLS.SCALPEL] = {
    detect = NpcAi.is_in_scalpel_slash,
    query_radius_m = SCALPEL_QUERY_RADIUS_M,
    checks_segments = true,
  },
}

---@param skill any
---@return table?
function NpcAi.resolve_skill_detector(skill)
  return SKILL_DETECTORS[skill]
end

local function has_enemy_segment_in_slash(enemy, origin_x_m, origin_y_m, heading_rad)
  local segments = enemy.segments
  if segments ~= nil then
    for i = 1, #segments do
      local segment = segments[i]
      if segment ~= nil
        and NpcAi.is_in_scalpel_slash(
          origin_x_m,
          origin_y_m,
          heading_rad,
          segment.x_m,
          segment.y_m
        )
      then
        return true
      end
    end
    return false
  end
  local segment_count = math.tointeger(enemy.segment_count) or 0
  local segment_x_m = enemy.segment_x_m
  local segment_y_m = enemy.segment_y_m
  if segment_x_m == nil or segment_y_m == nil then
    return false
  end
  for i = 1, segment_count do
    local x_m = segment_x_m[i]
    local y_m = segment_y_m[i]
    if x_m ~= nil
      and y_m ~= nil
      and NpcAi.is_in_scalpel_slash(origin_x_m, origin_y_m, heading_rad, x_m, y_m)
    then
      return true
    end
  end
  return false
end

-- 纯规则判定：Buff/放置类无条件立即释放，攻击类按对应几何检测敌方蛇头（Scalpel 含蛇身节）。
---@param snake table?
---@param skill string?
---@param enemies table?
---@param enemy_capacity integer?
---@return boolean
function NpcAi.should_cast(snake, skill, enemies, enemy_capacity)
  if snake == nil or skill == nil then
    return false
  end
  if IMMEDIATE_SKILLS[skill] then
    return true
  end
  local detector = SKILL_DETECTORS[skill]
  if detector == nil then
    return false
  end
  local detect = detector.detect
  if enemies == nil then
    return false
  end
  local origin_x_m = snake.x_m
  local origin_y_m = snake.y_m
  local heading_rad = snake.heading_rad
  local self_id = snake.entity_id
  local checks_segments = detector.checks_segments
  local count = math.tointeger(enemy_capacity) or #enemies
  for i = 1, count do
    local enemy = enemies[i]
    if enemy ~= nil
      and enemy.in_use ~= false
      and (self_id == nil or enemy.entity_id ~= self_id)
      and enemy.pending_death_cause == nil
    then
      if detect(origin_x_m, origin_y_m, heading_rad, enemy.x_m, enemy.y_m) then
        return true
      end
      if checks_segments
        and has_enemy_segment_in_slash(enemy, origin_x_m, origin_y_m, heading_rad)
      then
        return true
      end
    end
  end
  return false
end

---@param state SimulationState
---@param snake table
---@param skill string
---@param grid SpatialGrid
---@return boolean
local function grid_should_cast(state, snake, skill, grid)
  if IMMEDIATE_SKILLS[skill] then
    return true
  end
  local detector = SKILL_DETECTORS[skill]
  if detector == nil then
    return false
  end
  local detect = detector.detect
  local query_radius_m = detector.query_radius_m
  local checks_segments = detector.checks_segments
  local origin_x_m = snake.x_m
  local origin_y_m = snake.y_m
  local heading_rad = snake.heading_rad
  local self_id = snake.entity_id
  local snakes = state.snakes
  local min_column, max_column, min_row, max_row = SpatialGrid.cell_range(
    origin_x_m,
    origin_y_m,
    query_radius_m
  )
  local head_head = grid.head_head
  local head_next = grid.head_next
  for row = min_row, max_row do
    local row_offset = (row - 1) * GRID_COLS
    for column = min_column, max_column do
      local enemy_slot = head_head[row_offset + column] or 0
      while enemy_slot ~= 0 do
        local enemy = snakes[enemy_slot]
        if enemy ~= nil
          and enemy.in_use ~= false
          and (self_id == nil or enemy.entity_id ~= self_id)
          and enemy.pending_death_cause == nil
          and detect(origin_x_m, origin_y_m, heading_rad, enemy.x_m, enemy.y_m)
        then
          return true
        end
        enemy_slot = head_next[enemy_slot] or 0
      end
    end
  end
  if not checks_segments then
    return false
  end
  local segment_head = grid.segment_head
  for row = min_row, max_row do
    local row_offset = (row - 1) * GRID_COLS
    for column = min_column, max_column do
      local entry = segment_head[row_offset + column] or 0
      while entry ~= 0 do
        local enemy_slot = assert(math.tointeger((entry - 1) // SEGMENT_STRIDE + 1))
        local segment_index = assert(math.tointeger((entry - 1) % SEGMENT_STRIDE + 1))
        local enemy = snakes[enemy_slot]
        local enemy_next = enemy ~= nil and enemy.segment_grid_next or nil
        local next_entry = enemy_next ~= nil and (enemy_next[segment_index] or 0) or 0
        if enemy ~= nil
          and enemy.in_use ~= false
          and (self_id == nil or enemy.entity_id ~= self_id)
          and enemy.pending_death_cause == nil
        then
          local segment_count = math.tointeger(enemy.segment_count) or 0
          if segment_index <= segment_count then
            local segment_x_m = enemy.segment_x_m
            local segment_y_m = enemy.segment_y_m
            local sx = segment_x_m ~= nil and segment_x_m[segment_index] or nil
            local sy = segment_y_m ~= nil and segment_y_m[segment_index] or nil
            if sx ~= nil and sy ~= nil
              and detect(origin_x_m, origin_y_m, heading_rad, sx, sy)
            then
              return true
            end
          end
        end
        entry = next_entry
      end
    end
  end
  return false
end

---@param state SimulationState
---@param entity_id integer
---@return table?
local function find_pickup_by_id(state, entity_id)
  local pickups = state.pickups
  if pickups == nil then
    return nil
  end
  for i = 1, pickups.capacity do
    local pickup = pickups.slots[i]
    if pickup ~= nil and pickup.in_use and pickup.entity_id == entity_id then
      return pickup
    end
  end
  return nil
end

---@param state SimulationState
---@param entity_id integer
---@return table?
local function find_placed_by_id(state, entity_id)
  local placed = state.placed
  if placed == nil then
    return nil
  end
  for i = 1, #placed do
    local entity = placed[i]
    if entity ~= nil and entity.entity_id == entity_id then
      return entity
    end
  end
  return nil
end

---@param state SimulationState
---@param snake table
---@return table?
local function resolve_target(state, snake)
  local target_id = snake.ai_target_id or 0
  if target_id == 0 then
    return nil
  end
  local target
  if snake.ai_target_is_placed then
    target = find_placed_by_id(state, target_id)
  else
    target = find_pickup_by_id(state, target_id)
  end
  if target == nil or NpcAi.visible_pickup_kind(snake, target) == nil then
    return nil
  end
  return target
end

local function select_target(state, snake, grid)
  local snake_x_m = snake.x_m
  local snake_y_m = snake.y_m
  local best_target = nil
  local best_id = 0
  local best_distance_sq = math.huge
  local best_placed = false
  local pickups = state.pickups
  local pickup_slots = pickups ~= nil and pickups.slots or nil
  local pickup_head = grid.pickup_head
  local pickup_next = grid.pickup_next
  local placed = state.placed
  SpatialGrid.rebuild_placed(grid, state)
  local placed_head = grid.placed_head
  local placed_next = grid.placed_next
  local perimeter_cells = grid.perimeter_cells
  local snake_cell = SpatialGrid.cell_index(snake_x_m, snake_y_m)
  local center_column = (snake_cell - 1) % GRID_COLS + 1
  local center_row = (snake_cell - 1) // GRID_COLS + 1
  local max_ring = math.max(
    center_column - 1,
    GRID_COLS - center_column,
    center_row - 1,
    GRID_ROWS - center_row
  )
  for ring = 0, max_ring do
    if ring > 0 and best_id ~= 0 then
      local lower_bound_m = (ring - 1) * CELL_SIZE_M
      if lower_bound_m * lower_bound_m > best_distance_sq then
        break
      end
    end
    local cell_count = 0
    if ring == 0 then
      cell_count = 1
      perimeter_cells[1] = snake_cell
    else
      local top_row = center_row - ring
      local bottom_row = center_row + ring
      for dx = -ring, ring do
        local column = center_column + dx
        if column >= 1 and column <= GRID_COLS then
          if top_row >= 1 then
            cell_count = cell_count + 1
            perimeter_cells[cell_count] = (top_row - 1) * GRID_COLS + column
          end
          if bottom_row <= GRID_ROWS and bottom_row ~= top_row then
            cell_count = cell_count + 1
            perimeter_cells[cell_count] = (bottom_row - 1) * GRID_COLS + column
          end
        end
      end
      local left_column = center_column - ring
      local right_column = center_column + ring
      for dy = -ring + 1, ring - 1 do
        local row = center_row + dy
        if row >= 1 and row <= GRID_ROWS then
          if left_column >= 1 then
            cell_count = cell_count + 1
            perimeter_cells[cell_count] = (row - 1) * GRID_COLS + left_column
          end
          if right_column <= GRID_COLS and right_column ~= left_column then
            cell_count = cell_count + 1
            perimeter_cells[cell_count] = (row - 1) * GRID_COLS + right_column
          end
        end
      end
    end
    for cell_index = 1, cell_count do
      local cell = perimeter_cells[cell_index]
      if pickup_slots ~= nil then
        local pickup_slot = pickup_head[cell] or 0
        while pickup_slot ~= 0 do
          local pickup = pickup_slots[pickup_slot]
          if pickup ~= nil
            and pickup.in_use
            and NpcAi.visible_pickup_kind(snake, pickup) ~= nil
          then
            local dx_m = pickup.x_m - snake_x_m
            local dy_m = pickup.y_m - snake_y_m
            local distance_sq = dx_m * dx_m + dy_m * dy_m
            if distance_sq < best_distance_sq
              or (distance_sq == best_distance_sq and pickup.entity_id < best_id)
            then
              best_distance_sq = distance_sq
              best_id = pickup.entity_id
              best_target = pickup
              best_placed = false
            end
          end
          pickup_slot = pickup_next[pickup_slot] or 0
        end
      end
      if placed ~= nil then
        local placed_index = placed_head[cell] or 0
        while placed_index ~= 0 do
          local entity = placed[placed_index]
          if entity ~= nil
            and entity.kind == DISGUISE_MINE_KIND
            and NpcAi.visible_pickup_kind(snake, entity) ~= nil
          then
            local dx_m = entity.x_m - snake_x_m
            local dy_m = entity.y_m - snake_y_m
            local distance_sq = dx_m * dx_m + dy_m * dy_m
            if distance_sq < best_distance_sq
              or (distance_sq == best_distance_sq and entity.entity_id < best_id)
            then
              best_distance_sq = distance_sq
              best_id = entity.entity_id
              best_target = entity
              best_placed = true
            end
          end
          placed_index = placed_next[placed_index] or 0
        end
      end
    end
  end
  snake.ai_target_id = best_id
  snake.ai_target_is_placed = best_placed
  return best_target
end

local function steer_toward(snake, target)
  local dx_m = target.x_m - snake.x_m
  local dy_m = target.y_m - snake.y_m
  if dx_m == 0 and dy_m == 0 then
    return false
  end
  Movement.set_direction_input(snake, dx_m, dy_m)
  return true
end

local function step_snake(state, snake, events, tick, grid)
  if snake == nil or not snake.in_use or snake.kind ~= NPC_KIND then
    return
  end
  local held_skill = snake.held_skill
  if held_skill ~= nil and IMMEDIATE_SKILLS[held_skill] then
    Skills.cast(state, snake, held_skill, events)
  end
  local next_decision_tick = snake.ai_next_decision_tick or 0
  local decision_due = next_decision_tick == 0 or tick >= next_decision_tick
  if decision_due then
    local phase = snake.ai_decision_phase or 0
    snake.ai_next_decision_tick = tick + NpcAi.decision_interval_ticks(phase)
    snake.ai_decision_phase = (phase + 1) % 2
    local attack_skill = snake.held_skill
    if attack_skill ~= nil
      and not IMMEDIATE_SKILLS[attack_skill]
      and grid_should_cast(state, snake, attack_skill, grid)
    then
      Skills.cast(state, snake, attack_skill, events)
    end
  end
  local target = resolve_target(state, snake)
  local target_lost = target == nil and (snake.ai_target_id or 0) ~= 0
  if decision_due or target_lost then
    target = select_target(state, snake, grid)
  end
  if NpcAi.is_near_boundary(snake.x_m, snake.y_m) then
    Movement.set_direction_input(snake, -snake.x_m, -snake.y_m)
  elseif target ~= nil then
    steer_toward(snake, target)
  elseif decision_due or target_lost then
    local wander_heading_rad = state.npc_rng:range_float(-math.pi, math.pi)
    Movement.set_direction_input(
      snake,
      math.cos(wander_heading_rad),
      math.sin(wander_heading_rad)
    )
  end
end

-- NPC 阶段入口：对当前存活 NPC 执行一次决策、转向与技能释放。
---@param state SimulationState
---@param events SnakeEventQueue?
function NpcAi.step(state, events)
  if state == nil then
    return
  end
  local snakes = state.snakes
  local tick = state.tick
  local grid = SpatialGrid.ensure(state)
  SpatialGrid.rebuild_snakes(grid, state)
  SpatialGrid.rebuild_pickups(grid, state)
  for i = 1, state.snake_capacity do
    local snake = snakes[i]
    if snake ~= nil and snake.in_use and snake.kind == NPC_KIND then
      step_snake(state, snake, events, tick, grid)
    end
  end
end

-- 本 tick 新补位 NPC 的即时初始化：全部生成完成后再消费随机流，避免扰动后续出生序列。
---@param state SimulationState
---@param events SnakeEventQueue?
function NpcAi.initialize_pending(state, events)
  if state == nil then
    return
  end
  local snakes = state.snakes
  local tick = state.tick
  local grid = SpatialGrid.ensure(state)
  SpatialGrid.rebuild_snakes(grid, state)
  SpatialGrid.rebuild_pickups(grid, state)
  for i = 1, state.snake_capacity do
    local snake = snakes[i]
    if snake ~= nil
      and snake.in_use
      and snake.kind == NPC_KIND
      and (snake.ai_next_decision_tick or 0) == 0
    then
      step_snake(state, snake, events, tick, grid)
    end
  end
end

return NpcAi
