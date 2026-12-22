-- 满员离线压测夹具：100 条蛇 + 100 自然拾取物 + 300 爆出物 + 60 放置物。
-- 仅用于性能与分配压测，不承载业务规则断言；基于公开 Simulation 构造确定性无碰撞稳态场景。
local Protocol = require("common.arena_messages.api").Protocol
local Core = require("server.arena.api")
local Spawn = require("server.arena.spawn")
local Skills = require("server.arena.skills")
local DropPool = require("server.arena.drop_pool")
local NpcAi = require("server.arena.npc_ai")

local NATURAL_POOL = Protocol.PICKUP_POOLS.NATURAL
local SNAKE_COUNT = 100
local SNAKE_COLS = 10
local NATURAL_COUNT = 100
local DROP_COUNT = 300
local PLACED_PER_KIND = 20
local PICKUP_KINDS = {
  Protocol.PICKUP_KINDS.FOOD1,
  Protocol.PICKUP_KINDS.FOOD3,
  Protocol.PICKUP_KINDS.FOOD5,
  Protocol.PICKUP_KINDS.SPEED_PICKUP,
  Protocol.PICKUP_KINDS.SIZE_PICKUP,
  Protocol.PICKUP_KINDS.MAGNET_PICKUP,
  Protocol.PICKUP_KINDS.INK_BOMB,
  Protocol.PICKUP_KINDS.FIRE_RING,
  Protocol.PICKUP_KINDS.MUD_SWAMP,
  Protocol.PICKUP_KINDS.AUTO_TURRET,
  Protocol.PICKUP_KINDS.SCALPEL,
  Protocol.PICKUP_KINDS.GOLDEN_BELL,
  Protocol.PICKUP_KINDS.VACUUM,
  Protocol.PICKUP_KINDS.SPEED_BOOTS,
  Protocol.PICKUP_KINDS.GIANTIZE,
  Protocol.PICKUP_KINDS.DISGUISE_MINE,
  Protocol.PICKUP_KINDS.FOOD10,
}

local FullRoom = {}
FullRoom.__index = FullRoom

-- 10×10 蛇道布局：行距 18 m、列距 14 m、全部沿 +X 匀速前进，保护到期后仍保持 100 蛇零碰撞稳态。
local function snake_lane_position(index)
  local column = (index - 1) % SNAKE_COLS
  local row = math.floor((index - 1) / SNAKE_COLS)
  return -88 + column * 14, -85 + row * 18
end

-- 拾取物布置在蛇道中线之间（距蛇行线 9 m），既全量参与网格查询与快照，又不扰动满员稳态计数。
local function corridor_position(index, per_row, x_start, x_step)
  local column = (index - 1) % per_row
  local row = math.floor((index - 1) / per_row) % 10
  return x_start + column * x_step, -76 + row * 18
end

local function make_spawn_rng(seed)
  local state_word = (seed or 424242) % 2147483647
  if state_word <= 0 then
    state_word = 1
  end
  local queue = {}
  for i = 1, SNAKE_COUNT do
    local x_m, y_m = snake_lane_position(i)
    queue[#queue + 1] = 0
    queue[#queue + 1] = x_m
    queue[#queue + 1] = y_m
  end
  local cursor = 0
  local rng = {}
  function rng:next_float()
    state_word = (state_word * 48271) % 2147483647
    return (state_word - 1) / 2147483646
  end
  function rng:range_float(min_value, max_value)
    cursor = cursor + 1
    local preset = queue[cursor]
    if preset ~= nil then
      return preset
    end
    return min_value + (max_value - min_value) * self:next_float()
  end
  function rng:range_int(min_value, max_value)
    local span = max_value - min_value + 1
    return min_value + math.floor(self:next_float() * span) % span
  end
  return rng
end

local function cast_skill(state, snake, skill)
  snake.held_skill = skill
  return Skills.cast(state, snake, skill, nil)
end

local function body_level_for_score(score)
  local levels = math.floor((score - 10) / 10)
  if levels < 0 then
    return 0
  end
  return levels
end

function FullRoom.new(options)
  options = options or {}
  local sim = Core.Simulation.new({
    seed = options.seed or 424242,
    rng = make_spawn_rng(options.seed or 424242),
    npc_enabled = false,
  })
  local state = sim._state
  local account_ids = {}
  local segment_scores = options.segment_scores or { 10, 30, 50, 80 }
  for i = 1, SNAKE_COUNT do
    local account_id = "acc-" .. tostring(i)
    account_ids[i] = account_id
    local color_index = (i % 12) + 1
    local score = segment_scores[((i - 1) % #segment_scores) + 1]
    assert(sim:set_account_context(account_id, {
      permanent_levels = {
        SNAKE_BODY = body_level_for_score(score),
      },
    }))
    assert(sim:submit(account_id, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "full-enter-" .. tostring(i),
    }), 1))
    assert(sim:submit(account_id, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
      request_id = "full-color-" .. tostring(i),
      color_index = color_index,
    }), 1))
  end
  sim:step()
  sim._events._count = 0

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
    local turret_owner = state.snakes[i]
    cast_skill(state, turret_owner, Protocol.SKILLS.AUTO_TURRET)
    state.placed[#state.placed].x_m = x_m
    state.placed[#state.placed].y_m = 93

    local mud_owner = state.snakes[PLACED_PER_KIND + i]
    cast_skill(state, mud_owner, Protocol.SKILLS.MUD_SWAMP)
    state.placed[#state.placed].x_m = x_m
    state.placed[#state.placed].y_m = -4

    local mine_owner = state.snakes[PLACED_PER_KIND * 2 + i]
    cast_skill(state, mine_owner, Protocol.SKILLS.DISGUISE_MINE)
    state.placed[#state.placed].x_m = x_m
    state.placed[#state.placed].y_m = 14
  end

  local npc_count = math.tointeger(options.npc_count) or 0
  for _ = 1, npc_count do
    if Spawn.spawn_npc(state) == nil then
      break
    end
  end

  return setmetatable({
    sim = sim,
    state = state,
    events = sim._events,
    account_ids = account_ids,
    last_event_count = 0,
    event_overflow_count = 0,
  }, FullRoom)
end

function FullRoom:step()
  local tick = self.sim:step()
  local event_count = self.events._count
  self.last_event_count = event_count
  if event_count >= self.events._capacity then
    self.event_overflow_count = self.event_overflow_count + 1
  end
  -- 模拟宿主每拍排空事件队列，避免跨拍积压溢出同时保持热循环零分配。
  self.events._count = 0
  return tick
end

function FullRoom:step_npc_ai()
  self.state.tick = self.state.tick + 1
  NpcAi.step(self.state, self.events)
  self.events._count = 0
  return self.state.tick
end

function FullRoom:alive_snake_count()
  local count = 0
  for i = 1, self.state.snake_capacity do
    local snake = self.state.snakes[i]
    if snake ~= nil and snake.in_use then
      count = count + 1
    end
  end
  return count
end

function FullRoom:protected_snake_count()
  local count = 0
  for i = 1, self.state.snake_capacity do
    local snake = self.state.snakes[i]
    if snake ~= nil and snake.in_use and (snake.protection_ticks or 0) > 0 then
      count = count + 1
    end
  end
  return count
end

function FullRoom:pickup_count()
  local count = 0
  for i = 1, self.state.pickups.capacity do
    local slot = self.state.pickups.slots[i]
    if slot ~= nil and slot.in_use then
      count = count + 1
    end
  end
  return count
end

function FullRoom:placed_count()
  return #self.state.placed
end

function FullRoom:write_snapshot(seq, local_account_id, encoder)
  return self.sim:write_snapshot_wire(seq, local_account_id, encoder)
end

return FullRoom
