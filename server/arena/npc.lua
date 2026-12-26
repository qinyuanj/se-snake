-- NPC 数量档位维持、退场生命周期与 AI 决策（整数节拍、合法目标筛选与技能几何）。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local SpatialGrid = require("server.arena.spatial_grid")
local Pickups = require("server.arena.pickups")
local Movement = require("server.arena.movement")
local Skills = require("server.arena.skills")
local Commands = require("server.arena.commands")

local Config = Kernel.Config
local AI_CFG = Config.NPC.AI
local SKILLS = Protocol.SKILLS
-- 0.25 s 在 30 Hz 下为 7.5 tick，用 8/7 tick 交替整数调度等价逼近，避免浮点累加。
local DECISION_HALF_TICKS = assert(math.tointeger(AI_CFG.DECISION_INTERVAL_S * Config.TICK_RATE * 2))
local DECISION_SHORT_TICKS = DECISION_HALF_TICKS // 2
local DECISION_LONG_TICKS = DECISION_SHORT_TICKS + (DECISION_HALF_TICKS % 2)
local DISGUISE_MINE_KIND = Protocol.PLACED_KINDS.DISGUISE_MINE
local DISGUISE_AS = Config.SKILLS.DisguiseMine.DISGUISE_AS
local NPC_KIND = Protocol.ENTITY_KINDS.NPC
local GEOMETRY_EPSILON_M = 1e-9
local BOUNDARY_AVOID_M = AI_CFG.BOUNDARY_AVOID_DISTANCE_M
local HALF_WIDTH_M, HALF_HEIGHT_M = Config.ARENA.WIDTH_M / 2, Config.ARENA.HEIGHT_M / 2
local GRID_COLS, GRID_ROWS = SpatialGrid.GRID_COLS, SpatialGrid.GRID_ROWS
local CELL_SIZE_M, SEGMENT_STRIDE = SpatialGrid.CELL_SIZE_M, SpatialGrid.SEGMENT_STRIDE
local SCALPEL_LEN_M, SCALPEL_HALF_W_M = AI_CFG.SCALPEL_DETECT_LENGTH_M, AI_CFG.SCALPEL_DETECT_WIDTH_M / 2

local IMMEDIATE_SKILLS = {
  [SKILLS.GOLDEN_BELL] = true, [SKILLS.VACUUM] = true, [SKILLS.SPEED_BOOTS] = true,
  [SKILLS.GIANTIZE] = true, [SKILLS.AUTO_TURRET] = true, [SKILLS.DISGUISE_MINE] = true,
}

-- 攻击类技能采用数据表驱动检测参数，避免为每个技能重复编写几何闭包。
local SKILL_DETECTORS = {
  [SKILLS.INK_BOMB] = {
    mode = "sector", query_radius_m = AI_CFG.INK_BOMB_MAX_RANGE_M,
    min_r = AI_CFG.INK_BOMB_MIN_RANGE_M, max_r = AI_CFG.INK_BOMB_MAX_RANGE_M,
    half_cos = math.cos(math.rad(AI_CFG.INK_BOMB_HALF_ANGLE_DEG)),
  },
  [SKILLS.MUD_SWAMP] = {
    mode = "sector", query_radius_m = AI_CFG.MUD_SWAMP_MAX_RANGE_M,
    min_r = AI_CFG.MUD_SWAMP_MIN_RANGE_M, max_r = AI_CFG.MUD_SWAMP_MAX_RANGE_M,
    half_cos = math.cos(math.rad(AI_CFG.MUD_SWAMP_HALF_ANGLE_DEG)),
  },
  [SKILLS.FIRE_RING] = { mode = "radius", query_radius_m = AI_CFG.FIRE_RING_DETECT_RADIUS_M },
  [SKILLS.SCALPEL] = {
    mode = "slash", checks_segments = true,
    query_radius_m = math.sqrt(SCALPEL_LEN_M * SCALPEL_LEN_M + SCALPEL_HALF_W_M * SCALPEL_HALF_W_M),
  },
}

local Npc = {}

local function is_near_boundary(x_m, y_m)
  if x_m == nil or y_m == nil then return false end
  return x_m + HALF_WIDTH_M < BOUNDARY_AVOID_M or HALF_WIDTH_M - x_m < BOUNDARY_AVOID_M
    or y_m + HALF_HEIGHT_M < BOUNDARY_AVOID_M or HALF_HEIGHT_M - y_m < BOUNDARY_AVOID_M
end

-- 返回目标对 NPC 呈现的拾取物类型；非法目标返回 nil，敌方 DisguiseMine 呈现为 Food5。
local function visible_pickup_kind(snake, target)
  if snake == nil or target == nil then return nil end
  if target.pickup_kind ~= nil then
    if target.in_use == false or Pickups.is_in_cooldown(target, snake.entity_id) then return nil end
    local kind = target.pickup_kind
    if Config.FOOD[kind] ~= nil or Config.STAT_PICKUPS[kind] ~= nil then return kind end
    if Skills.is_skill(kind) and snake.held_skill == nil then return kind end
    return nil
  end
  if target.kind == DISGUISE_MINE_KIND and target.owner_id ~= nil then
    if target.owner_id == snake.entity_id then return nil end
    if snake.account_id ~= nil and target.owner_account_id == snake.account_id then return nil end
    return DISGUISE_AS
  end
  return nil
end

local function matches_detector(detector, ox, oy, heading, tx, ty)
  local dx, dy = tx - ox, ty - oy
  if detector.mode == "radius" then
    return math.sqrt(dx * dx + dy * dy) <= detector.query_radius_m + GEOMETRY_EPSILON_M
  end
  local cx, sy = math.cos(heading), math.sin(heading)
  local forward = dx * cx + dy * sy
  if detector.mode == "sector" then
    local dist = math.sqrt(dx * dx + dy * dy)
    if dist < detector.min_r - GEOMETRY_EPSILON_M or dist > detector.max_r + GEOMETRY_EPSILON_M then return false end
    return forward + GEOMETRY_EPSILON_M >= dist * detector.half_cos
  end
  if forward < -GEOMETRY_EPSILON_M or forward > SCALPEL_LEN_M + GEOMETRY_EPSILON_M then return false end
  return math.abs(dy * cx - dx * sy) <= SCALPEL_HALF_W_M + GEOMETRY_EPSILON_M
end

local function is_valid_enemy(enemy, self_id)
  return enemy ~= nil and enemy.in_use ~= false
    and (self_id == nil or enemy.entity_id ~= self_id) and enemy.pending_death_cause == nil
end

local function grid_should_cast(state, snake, skill, grid)
  if IMMEDIATE_SKILLS[skill] then return true end
  local detector = SKILL_DETECTORS[skill]
  if detector == nil then return false end
  local ox, oy, heading, self_id = snake.x_m, snake.y_m, snake.heading_rad, snake.entity_id
  local snakes = state.snakes
  local min_col, max_col, min_row, max_row = SpatialGrid.cell_range(ox, oy, detector.query_radius_m)
  local head_head, head_next = grid.head_head, grid.head_next
  for row = min_row, max_row do
    local row_offset = (row - 1) * GRID_COLS
    for col = min_col, max_col do
      local slot = head_head[row_offset + col] or 0
      while slot ~= 0 do
        local enemy = snakes[slot]
        if enemy ~= nil and is_valid_enemy(enemy, self_id)
          and matches_detector(detector, ox, oy, heading, enemy.x_m, enemy.y_m)
        then
          return true
        end
        slot = head_next[slot] or 0
      end
    end
  end
  if not detector.checks_segments then return false end
  local segment_head = grid.segment_head
  for row = min_row, max_row do
    local row_offset = (row - 1) * GRID_COLS
    for col = min_col, max_col do
      local entry = segment_head[row_offset + col] or 0
      while entry ~= 0 do
        local slot = assert(math.tointeger((entry - 1) // SEGMENT_STRIDE + 1))
        local seg_idx = assert(math.tointeger((entry - 1) % SEGMENT_STRIDE + 1))
        local enemy = snakes[slot]
        local seg_next = enemy ~= nil and enemy.segment_grid_next or nil
        local next_entry = seg_next ~= nil and (seg_next[seg_idx] or 0) or 0
        if enemy ~= nil and is_valid_enemy(enemy, self_id) and seg_idx <= (math.tointeger(enemy.segment_count) or 0) then
          local seg_x, seg_y = enemy.segment_x_m, enemy.segment_y_m
          local sx, sy = seg_x and seg_x[seg_idx] or nil, seg_y and seg_y[seg_idx] or nil
          if sx ~= nil and sy ~= nil and matches_detector(detector, ox, oy, heading, sx, sy) then return true end
        end
        entry = next_entry
      end
    end
  end
  return false
end

local function find_entity_by_id(list, count, require_in_use, entity_id)
  if list == nil then return nil end
  for i = 1, count do
    local e = list[i]
    if e ~= nil and (not require_in_use or e.in_use) and e.entity_id == entity_id then return e end
  end
  return nil
end

local function resolve_target(state, snake)
  local target_id = snake.ai_target_id or 0
  if target_id == 0 then return nil end
  local target
  if snake.ai_target_is_placed then
    local placed = state.placed
    target = find_entity_by_id(placed, placed ~= nil and #placed or 0, false, target_id)
  else
    local pickups = state.pickups
    target = find_entity_by_id(pickups and pickups.slots or nil, pickups and pickups.capacity or 0, true, target_id)
  end
  return (target ~= nil and visible_pickup_kind(snake, target) ~= nil) and target or nil
end

local function scan_bucket(
  list, head, next_links, cell, is_placed, snake, sx, sy, best_target, best_id, best_sq, best_placed
)
  if list == nil then return best_target, best_id, best_sq, best_placed end
  local idx = head[cell] or 0
  while idx ~= 0 do
    local e = list[idx]
    if e ~= nil and (is_placed or e.in_use) and (not is_placed or e.kind == DISGUISE_MINE_KIND)
      and visible_pickup_kind(snake, e) ~= nil
    then
      local dx, dy = e.x_m - sx, e.y_m - sy
      local d2 = dx * dx + dy * dy
      if d2 < best_sq or (d2 == best_sq and e.entity_id < best_id) then
        best_sq, best_id, best_target, best_placed = d2, e.entity_id, e, is_placed
      end
    end
    idx = next_links[idx] or 0
  end
  return best_target, best_id, best_sq, best_placed
end

local function append_row(cells, n, row, min_col, max_col)
  local off = (row - 1) * GRID_COLS
  for col = min_col, max_col do
    n = n + 1
    cells[n] = off + col
  end
  return n
end

local function collect_ring_cells(cells, snake_cell, cx, cy, ring)
  if ring == 0 then
    cells[1] = snake_cell
    return 1
  end
  local n = 0
  local min_col = cx - ring > 1 and (cx - ring) or 1
  local max_col = cx + ring < GRID_COLS and (cx + ring) or GRID_COLS
  local top_row, bottom_row = cy - ring, cy + ring
  if top_row >= 1 then n = append_row(cells, n, top_row, min_col, max_col) end
  if bottom_row <= GRID_ROWS and bottom_row ~= top_row then n = append_row(cells, n, bottom_row, min_col, max_col) end
  local min_row = top_row + 1 > 1 and (top_row + 1) or 1
  local max_row = bottom_row - 1 < GRID_ROWS and (bottom_row - 1) or GRID_ROWS
  local left_col, right_col = cx - ring, cx + ring
  for row = min_row, max_row do
    local off = (row - 1) * GRID_COLS
    if left_col >= 1 then
      n = n + 1
      cells[n] = off + left_col
    end
    if right_col <= GRID_COLS and right_col ~= left_col then
      n = n + 1
      cells[n] = off + right_col
    end
  end
  return n
end

local function select_target(state, snake, grid)
  local sx, sy = snake.x_m, snake.y_m
  local best_target, best_id, best_sq, best_placed = nil, 0, math.huge, false
  local pickup_slots = state.pickups ~= nil and state.pickups.slots or nil
  local pickup_head, pickup_next = grid.pickup_head, grid.pickup_next
  local placed, placed_head, placed_next = state.placed, grid.placed_head, grid.placed_next
  local perimeter = grid.perimeter_cells
  local snake_cell = SpatialGrid.cell_index(sx, sy)
  local cx, cy = (snake_cell - 1) % GRID_COLS + 1, (snake_cell - 1) // GRID_COLS + 1
  local max_ring = math.max(cx - 1, GRID_COLS - cx, cy - 1, GRID_ROWS - cy)
  for ring = 0, max_ring do
    if ring > 0 and best_id ~= 0 then
      local lower_m = (ring - 1) * CELL_SIZE_M
      if lower_m * lower_m > best_sq then break end
    end
    local count = collect_ring_cells(perimeter, snake_cell, cx, cy, ring)
    for i = 1, count do
      local cell = perimeter[i]
      best_target, best_id, best_sq, best_placed = scan_bucket(
        pickup_slots, pickup_head, pickup_next, cell, false, snake, sx, sy, best_target, best_id, best_sq, best_placed
      )
      best_target, best_id, best_sq, best_placed = scan_bucket(
        placed, placed_head, placed_next, cell, true, snake, sx, sy, best_target, best_id, best_sq, best_placed
      )
    end
  end
  snake.ai_target_id, snake.ai_target_is_placed = best_id, best_placed
  return best_target
end

local function step_snake(state, snake, events, tick, grid, placed_dirty)
  local held_skill = snake.held_skill
  if held_skill ~= nil and IMMEDIATE_SKILLS[held_skill] then
    if Skills.cast(state, snake, held_skill, events, tick + 1) and held_skill == SKILLS.DISGUISE_MINE then
      placed_dirty = true
    end
  end
  local next_decision_tick = snake.ai_next_decision_tick or 0
  local decision_due = next_decision_tick == 0 or tick >= next_decision_tick
  if decision_due then
    local phase = snake.ai_decision_phase or 0
    snake.ai_next_decision_tick = tick + (phase % 2 == 0 and DECISION_LONG_TICKS or DECISION_SHORT_TICKS)
    snake.ai_decision_phase = (phase + 1) % 2
    local attack = snake.held_skill
    if attack ~= nil and not IMMEDIATE_SKILLS[attack] and grid_should_cast(state, snake, attack, grid) then
      Skills.cast(state, snake, attack, events, tick + 1)
    end
  end
  local target = resolve_target(state, snake)
  local target_lost = target == nil and (snake.ai_target_id or 0) ~= 0
  if decision_due or target_lost then
    if placed_dirty then
      SpatialGrid.rebuild_placed(grid, state)
      placed_dirty = false
    end
    target = select_target(state, snake, grid)
  end
  if is_near_boundary(snake.x_m, snake.y_m) then
    Movement.set_direction_input(snake, -snake.x_m, -snake.y_m)
  elseif target ~= nil then
    local dx, dy = target.x_m - snake.x_m, target.y_m - snake.y_m
    if dx ~= 0 or dy ~= 0 then Movement.set_direction_input(snake, dx, dy) end
  elseif decision_due or target_lost then
    local wander = state.npc_rng:range_float(-math.pi, math.pi)
    Movement.set_direction_input(snake, math.cos(wander), math.sin(wander))
  end
  return placed_dirty
end

-- 每个批次惰性初始化空间网格；rebuild_snakes 紧邻 rebuild_pickups，再重建 placed 并在同批次放地雷时按脏位刷新。
local function run_npcs(state, events, only_pending)
  local snakes, tick = state.snakes, state.tick
  local grid, placed_dirty = nil, false
  for i = 1, state.snake_capacity do
    local snake = snakes[i]
    if snake ~= nil and snake.in_use and snake.kind == NPC_KIND
      and (not only_pending or (snake.ai_next_decision_tick or 0) == 0)
    then
      if grid == nil then
        grid = SpatialGrid.ensure(state)
        SpatialGrid.rebuild_snakes(grid, state)
        SpatialGrid.rebuild_pickups(grid, state)
        SpatialGrid.rebuild_placed(grid, state)
        placed_dirty = false
      end
      placed_dirty = step_snake(state, snake, events, tick, grid, placed_dirty)
    end
  end
end

local function count_npcs(state)
  local alive_count, leaving_count = 0, 0
  for i = 1, state.snake_capacity do
    local snake = state.snakes[i]
    if snake ~= nil and snake.in_use and snake.kind == NPC_KIND then
      alive_count = alive_count + 1
      if snake.leaving then leaving_count = leaving_count + 1 end
    end
  end
  return alive_count, leaving_count
end

function Npc.target_count(real_player_count)
  local count = math.tointeger(real_player_count)
  if count == nil or count < 1 then return 0 end
  local tiers = Config.NPC.TIERS
  for i = 1, #tiers do
    local tier = tiers[i]
    if count >= tier.MIN_REAL_PLAYERS and count <= tier.MAX_REAL_PLAYERS then return tier.TARGET_COUNT end
  end
  return 0
end

function Npc.step_ai(state, events)
  if state ~= nil then run_npcs(state, events, false) end
end

-- 本 tick 新补位 NPC 的即时初始化：全部生成完成后再消费随机流，避免扰动后续出生序列。
function Npc.initialize_pending(state, events)
  if state ~= nil then run_npcs(state, events, true) end
end

function Npc.step(state, events)
  if state.npc_enabled == false then return end
  local order, real_count = state.session_order, 0
  for i = 1, #order do
    local session = state.sessions[order[i]]
    if session ~= nil and session.entity_id ~= nil then real_count = real_count + 1 end
  end
  local target = Npc.target_count(real_count)
  local alive_count, leaving_count = count_npcs(state)
  local excess = alive_count - target
  while leaving_count < excess do
    ---@type table?
    local candidate = nil
    for i = 1, state.snake_capacity do
      local snake = state.snakes[i]
      if snake ~= nil and snake.in_use and snake.kind == NPC_KIND and not snake.leaving
        and (candidate == nil or snake.entity_id > candidate.entity_id)
      then
        candidate = snake
      end
    end
    if candidate == nil then break end
    candidate.leaving = true
    leaving_count = leaving_count + 1
  end
  -- 先标记待退场再做 AI 行动：待退场 NPC 继续移动，但 Skills.can_cast 会阻止其释放技能。
  Npc.step_ai(state, events)
  alive_count = count_npcs(state)
  for _ = 1, target - alive_count do
    if Commands.spawn_npc(state, state.tick + 1) == nil then break end
  end
  Npc.initialize_pending(state, events)
end

return Npc
