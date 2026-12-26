-- 满员离线压测夹具：100 蛇 + 100 自然拾取物 + 300 爆出物 + 60 放置物。
-- 负载观察走 sim:snapshot()；内部 state 仅用于满载装填与网格/NPC 热路径白盒。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Core = require("server.arena.api")
local FakeRng = require("tests.support.fake_rng")
local Helpers = require("tests.support.arena_test_helpers")
local Commands = require("server.arena.commands")
local Skills = require("server.arena.skills")
local Pickups = require("server.arena.pickups")
local Npc = require("server.arena.npc")

local Config, KINDS = Kernel.Config, Protocol.PICKUP_KINDS
local NATURAL_POOL = Protocol.PICKUP_POOLS.NATURAL
local SNAKE_COUNT, NATURAL_COUNT, DROP_COUNT, PLACED_PER_KIND = 100, 100, 300, 20
local PICKUP_KINDS = {
  KINDS.FOOD1, KINDS.FOOD3, KINDS.FOOD5, KINDS.SPEED_PICKUP, KINDS.SIZE_PICKUP, KINDS.MAGNET_PICKUP,
  KINDS.INK_BOMB, KINDS.FIRE_RING, KINDS.MUD_SWAMP, KINDS.AUTO_TURRET, KINDS.SCALPEL, KINDS.GOLDEN_BELL,
  KINDS.VACUUM, KINDS.SPEED_BOOTS, KINDS.GIANTIZE, KINDS.DISGUISE_MINE, KINDS.FOOD10,
}

local FullRoom = {}
FullRoom.__index = FullRoom

local function corridor_pos(index, per_row, x_start, x_step)
  return x_start + ((index - 1) % per_row) * x_step, -76 + (math.floor((index - 1) / per_row) % 10) * 18
end

local function make_spawn_rng()
  local unit_values = {}
  for i = 1, SNAKE_COUNT do
    local x_m, y_m, base = -88 + ((i - 1) % 10) * 14, -85 + math.floor((i - 1) / 10) * 18, (i - 1) * 3
    unit_values[base + 1] = 0.5
    unit_values[base + 2], unit_values[base + 3] = Helpers.unit_for_spawn_x(x_m), Helpers.unit_for_spawn_y(y_m)
  end
  return FakeRng.new({ unit_values = unit_values, unit_default = 0.37, int_default = 1 })
end

function FullRoom.new(options)
  options = options or {}
  local sim = Core.Simulation.new({ seed = options.seed or 424242, rng = make_spawn_rng(), npc_enabled = false })
  -- 白盒仅限满载池/放置物装填；建房后负载观察均走公开 snapshot()/drain_events()。
  local state, account_ids, spawns, perm_levels = sim._state, {}, {}, {}
  local segment_scores = options.segment_scores or { 10, 30, 50, 80 }
  local per_level = Config.PERMANENT_UPGRADES.SNAKE_BODY.SCORE_PER_LEVEL
  for i = 1, SNAKE_COUNT do
    local acc, score = "acc-" .. tostring(i), segment_scores[((i - 1) % #segment_scores) + 1]
    account_ids[i], spawns[i] = acc, { account_id = acc, color_index = (i % 12) + 1 }
    perm_levels[acc] = { SNAKE_BODY = math.max(0, math.floor((score - Config.SCORE.INITIAL) / per_level)) }
  end
  Helpers.spawn_all(sim, spawns, perm_levels, 1)

  for i = 1, NATURAL_COUNT do
    local x_m, y_m = corridor_pos(i, 10, -86, 19)
    state.pickups:add(state, PICKUP_KINDS[((i - 1) % 16) + 1], x_m, y_m, NATURAL_POOL)
  end
  for i = 1, DROP_COUNT do
    local x_m, y_m = corridor_pos(i, 30, -90, 6.2)
    Pickups.spawn(state, nil, PICKUP_KINDS[((i - 1) % #PICKUP_KINDS) + 1], x_m, y_m, nil, 0, 0)
  end
  local placed_specs = {
    { 0, Protocol.SKILLS.AUTO_TURRET, 93 }, { PLACED_PER_KIND, Protocol.SKILLS.MUD_SWAMP, -4 },
    { PLACED_PER_KIND * 2, Protocol.SKILLS.DISGUISE_MINE, 14 },
  }
  for i = 1, PLACED_PER_KIND do
    local x_m = -85 + (i - 1) * 9
    for _, item in ipairs(placed_specs) do
      local snake = state.snakes[item[1] + i]
      snake.held_skill = item[2]
      Skills.cast(state, snake, item[2], nil)
      state.placed[#state.placed].x_m, state.placed[#state.placed].y_m = x_m, item[3]
    end
  end
  for _ = 1, math.tointeger(options.npc_count) or 0 do
    if Commands.spawn_npc(state) == nil then break end
  end
  sim:drain_events()
  return setmetatable({ sim = sim, state = state, account_ids = account_ids }, FullRoom)
end

-- 将指定数量自动炮台移至非归属蛇头附近并清零冷却，供下一拍触发真实命中与掉落。
function FullRoom:stage_turret_hits(count)
  local staged, turrets, snakes, cursor = {}, {}, self.sim:snapshot().snakes, 1
  for i = 1, #self.state.placed do
    local p = self.state.placed[i]
    if p.kind == Protocol.PLACED_KINDS.AUTO_TURRET then turrets[#turrets + 1] = p end
  end
  assert(#turrets >= count, "可用自动炮台数量不足")
  for i = 1, count do
    local turret, victim = turrets[i], nil
    while cursor <= #snakes and victim == nil do
      local c = snakes[cursor]
      cursor = cursor + 1
      if c.entity_id ~= turret.owner_id and c.score >= 20 then victim = c end
    end
    assert(victim ~= nil, "可用受击目标蛇数量不足")
    turret.x_m, turret.y_m, turret.cooldown_ticks, turret.remaining_ticks = victim.x_m + 1, victim.y_m, 0, 600
    staged[i] = { turret_id = turret.entity_id, victim_id = victim.entity_id }
  end
  return staged
end

-- 向指定数量存活蛇前方生成贴脸拾取物，供下一拍触发真实拾取事件。
function FullRoom:stage_head_pickups(count, pickup_kind)
  local staged, snakes, step = {}, self.sim:snapshot().snakes, Helpers.BASE_STEP_M
  for i = 1, math.min(count, #snakes) do
    local s = snakes[i]
    local x_m, y_m = s.x_m + math.cos(s.heading_rad) * step, s.y_m + math.sin(s.heading_rad) * step
    local pid = assert(Pickups.spawn(self.state, nil, pickup_kind, x_m, y_m, nil, 0, 0))
    staged[i] = { snake_id = s.entity_id, pickup_id = pid }
  end
  assert(#staged == count, "可用贴脸拾取目标蛇数量不足")
  return staged
end

function FullRoom:step() return self.sim:step() end

function FullRoom:drain_events() return self.sim:drain_events() end

function FullRoom:write_snapshot(seq, acc, enc) return self.sim:write_snapshot_wire(seq, acc, enc) end

function FullRoom:step_npc_ai()
  self.state.tick = self.state.tick + 1
  Npc.step_ai(self.state, nil)
  return self.state.tick
end

return FullRoom
