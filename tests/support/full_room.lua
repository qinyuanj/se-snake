-- 满员离线压测夹具：100 条蛇 + 100 自然拾取物 + 300 爆出物 + 60 放置物。
-- 业务负载数量由调用方在计量窗外经 sim:snapshot() 观察；内部 state 仅用于满载装填与网格/独立 NPC 热路径白盒。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Core = require("server.arena.api")
local FakeRng = require("tests.support.fake_rng")
local Spawn = require("server.arena.spawn")
local Skills = require("server.arena.skills")
local DropPool = require("server.arena.drop_pool")
local NpcAi = require("server.arena.npc_ai")

local Config = Kernel.Config
local Formulas = Kernel.Formulas
local NATURAL_POOL = Protocol.PICKUP_POOLS.NATURAL
local SNAKE_COUNT = 100
local SNAKE_COLS = 10
local NATURAL_COUNT = 100
local DROP_COUNT = 300
local PLACED_PER_KIND = 20
local BASE_STEP_M = Formulas.effectiveSpeedMps(0, 0, false, false, false) / Config.TICK_RATE
local SPAWN_MARGIN_M = Config.SPAWN.BOUNDARY_MARGIN_M
local SPAWN_MIN_X = -Config.ARENA.WIDTH_M / 2 + SPAWN_MARGIN_M
local SPAWN_MAX_X = Config.ARENA.WIDTH_M / 2 - SPAWN_MARGIN_M
local SPAWN_MIN_Y = -Config.ARENA.HEIGHT_M / 2 + SPAWN_MARGIN_M
local SPAWN_MAX_Y = Config.ARENA.HEIGHT_M / 2 - SPAWN_MARGIN_M
local PICKUP_KINDS = {
  Protocol.PICKUP_KINDS.FOOD1, Protocol.PICKUP_KINDS.FOOD3, Protocol.PICKUP_KINDS.FOOD5,
  Protocol.PICKUP_KINDS.SPEED_PICKUP, Protocol.PICKUP_KINDS.SIZE_PICKUP, Protocol.PICKUP_KINDS.MAGNET_PICKUP,
  Protocol.PICKUP_KINDS.INK_BOMB, Protocol.PICKUP_KINDS.FIRE_RING, Protocol.PICKUP_KINDS.MUD_SWAMP,
  Protocol.PICKUP_KINDS.AUTO_TURRET, Protocol.PICKUP_KINDS.SCALPEL, Protocol.PICKUP_KINDS.GOLDEN_BELL,
  Protocol.PICKUP_KINDS.VACUUM, Protocol.PICKUP_KINDS.SPEED_BOOTS, Protocol.PICKUP_KINDS.GIANTIZE,
  Protocol.PICKUP_KINDS.DISGUISE_MINE, Protocol.PICKUP_KINDS.FOOD10,
}

local FullRoom = {}
FullRoom.__index = FullRoom

local function snake_lane_position(index)
  local column = (index - 1) % SNAKE_COLS
  local row = math.floor((index - 1) / SNAKE_COLS)
  return -88 + column * 14, -85 + row * 18
end

local function corridor_position(index, per_row, x_start, x_step)
  local column = (index - 1) % per_row
  local row = math.floor((index - 1) / per_row) % 10
  return x_start + column * x_step, -76 + row * 18
end

local function make_spawn_rng()
  local unit_values = {}
  for i = 1, SNAKE_COUNT do
    local x_m, y_m = snake_lane_position(i)
    local base = (i - 1) * 3
    unit_values[base + 1] = 0.5
    unit_values[base + 2] = (x_m - SPAWN_MIN_X) / (SPAWN_MAX_X - SPAWN_MIN_X)
    unit_values[base + 3] = (y_m - SPAWN_MIN_Y) / (SPAWN_MAX_Y - SPAWN_MIN_Y)
  end
  return FakeRng.new({ unit_values = unit_values, unit_default = 0.37, int_default = 1 })
end

local function cast_skill(state, snake, skill)
  snake.held_skill = skill
  return Skills.cast(state, snake, skill, nil)
end

local function body_level_for_score(score)
  local score_per_level = Config.PERMANENT_UPGRADES.SNAKE_BODY.SCORE_PER_LEVEL
  return math.max(0, math.floor((score - Config.SCORE.INITIAL) / score_per_level))
end

function FullRoom.new(options)
  options = options or {}
  local sim = Core.Simulation.new({
    seed = options.seed or 424242,
    rng = make_spawn_rng(),
    npc_enabled = false,
  })
  -- 白盒仅限满载池/放置物直接装填；建房后所有负载观察均走公开 snapshot()/drain_events()。
  local state = sim._state
  local account_ids = {}
  local segment_scores = options.segment_scores or { 10, 30, 50, 80 }
  for i = 1, SNAKE_COUNT do
    local account_id = "acc-" .. tostring(i)
    account_ids[i] = account_id
    local score = segment_scores[((i - 1) % #segment_scores) + 1]
    assert(sim:set_account_context(account_id, {
      permanent_levels = { SNAKE_BODY = body_level_for_score(score) },
    }))
    local enter_msg = Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "full-enter-" .. i,
    })
    local color_msg = Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
      request_id = "full-color-" .. i, color_index = (i % 12) + 1,
    })
    assert(sim:submit(account_id, enter_msg, 1))
    assert(sim:submit(account_id, color_msg, 1))
  end
  sim:step()
  sim:drain_events()

  for i = 1, NATURAL_COUNT do
    local x_m, y_m = corridor_position(i, 10, -86, 19)
    state.pickups:add(state, PICKUP_KINDS[((i - 1) % 16) + 1], x_m, y_m, NATURAL_POOL)
  end
  for i = 1, DROP_COUNT do
    local x_m, y_m = corridor_position(i, 30, -90, 6.2)
    DropPool.spawn(state, nil, PICKUP_KINDS[((i - 1) % #PICKUP_KINDS) + 1], x_m, y_m, nil, 0, 0)
  end
  for i = 1, PLACED_PER_KIND do
    local x_m = -85 + (i - 1) * 9
    local placements = {
      { slot = i, skill = Protocol.SKILLS.AUTO_TURRET, y_m = 93 },
      { slot = PLACED_PER_KIND + i, skill = Protocol.SKILLS.MUD_SWAMP, y_m = -4 },
      { slot = PLACED_PER_KIND * 2 + i, skill = Protocol.SKILLS.DISGUISE_MINE, y_m = 14 },
    }
    for _, item in ipairs(placements) do
      cast_skill(state, state.snakes[item.slot], item.skill)
      state.placed[#state.placed].x_m = x_m
      state.placed[#state.placed].y_m = item.y_m
    end
  end
  for _ = 1, math.tointeger(options.npc_count) or 0 do
    if Spawn.spawn_npc(state) == nil then
      break
    end
  end
  sim:drain_events()
  return setmetatable({ sim = sim, state = state, account_ids = account_ids }, FullRoom)
end

function FullRoom:step()
  return self.sim:step()
end

function FullRoom:drain_events()
  return self.sim:drain_events()
end

function FullRoom:step_npc_ai()
  local state = self.state
  state.tick = state.tick + 1
  NpcAi.step(state, nil)
  return state.tick
end

-- 在非计量准备阶段将指定数量自动炮台移至非归属蛇头附近并清零冷却，供下一拍触发真实命中与掉落。
function FullRoom:stage_turret_hits(count)
  local staged = {}
  local turrets = {}
  -- 炮台坐标/冷却是被测热分支的布场参数，需内部装填；目标蛇位置取自公开快照。
  for i = 1, #self.state.placed do
    local placed = self.state.placed[i]
    if placed.kind == Protocol.PLACED_KINDS.AUTO_TURRET then
      turrets[#turrets + 1] = placed
    end
  end
  assert(#turrets >= count, "可用自动炮台数量不足")
  local snakes = self.sim:snapshot().snakes
  local target_cursor = 1
  for i = 1, count do
    local turret = turrets[i]
    local victim = nil
    while target_cursor <= #snakes do
      local candidate = snakes[target_cursor]
      target_cursor = target_cursor + 1
      if candidate.entity_id ~= turret.owner_id and candidate.score >= 20 then
        victim = candidate
        break
      end
    end
    assert(victim ~= nil, "可用受击目标蛇数量不足")
    turret.x_m = victim.x_m + 1
    turret.y_m = victim.y_m
    turret.cooldown_ticks = 0
    turret.remaining_ticks = 600
    staged[i] = {
      turret_id = turret.entity_id,
      victim_id = victim.entity_id,
    }
  end
  return staged
end

-- 在非计量准备阶段向指定数量存活蛇前方生成贴脸拾取物，供下一拍触发真实拾取事件。
function FullRoom:stage_head_pickups(count, pickup_kind)
  local staged = {}
  local snakes = self.sim:snapshot().snakes
  for i = 1, math.min(count, #snakes) do
    local snake = snakes[i]
    local x_m = snake.x_m + math.cos(snake.heading_rad) * BASE_STEP_M
    local y_m = snake.y_m + math.sin(snake.heading_rad) * BASE_STEP_M
    local pickup_id = assert(DropPool.spawn(self.state, nil, pickup_kind, x_m, y_m, nil, 0, 0))
    staged[#staged + 1] = { snake_id = snake.entity_id, pickup_id = pickup_id }
  end
  assert(#staged == count, "可用贴脸拾取目标蛇数量不足")
  return staged
end

function FullRoom:write_snapshot(seq, local_account_id, encoder)
  return self.sim:write_snapshot_wire(seq, local_account_id, encoder)
end

return FullRoom
