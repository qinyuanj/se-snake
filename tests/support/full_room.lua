-- 满员离线压测夹具：100 条蛇 + 100 自然拾取物 + 300 爆出物 + 60 放置物。
-- 仅用于性能与分配压测，不承载业务规则断言；通过 core 内部模块直接构造确定性场景。
local Protocol = require("common.arena_messages.api").Protocol
local State = require("server.arena.state")
local Session = require("server.arena.session")
local Spawn = require("server.arena.spawn")
local Skills = require("server.arena.skills")
local DropPool = require("server.arena.drop_pool")
local Snapshot = require("server.arena.snapshot")
local Commands = require("server.arena.commands")
local Events = require("server.arena.events")
local Tick = require("server.arena.tick")
local NpcAi = require("server.arena.npc_ai")
local Revive = require("server.arena.revive")

local NATURAL_POOL = Protocol.PICKUP_POOLS.NATURAL
local SNAKE_COUNT = 100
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

local function grid_position(index, span)
  local column = (index - 1) % 20
  local row = math.floor((index - 1) / 20)
  return -95 + column * (span / 20) + 2.5, -95 + row * (span / 10) + 2.5
end

local function cast_skill(state, snake, skill)
  snake.held_skill = skill
  return Skills.cast(state, snake, skill, nil)
end

function FullRoom.new(options)
  options = options or {}
  local state = State.new({
    seed = options.seed or 424242,
    npc_enabled = false,
  })
  local account_ids = {}
  local segment_scores = options.segment_scores or { 10, 30, 50, 80 }
  for i = 1, SNAKE_COUNT do
    local account_id = "acc-" .. tostring(i)
    account_ids[i] = account_id
    Session.enter(state, account_id)
    local color_index = (i % 12) + 1
    local snake = Session.select_color(state, account_id, color_index)
    local score = segment_scores[((i - 1) % #segment_scores) + 1]
    Spawn.place_player(state, snake, account_id, color_index, {
      score = score,
      speed_pickup_count = 0,
      size_pickup_count = 0,
      magnet_pickup_count = 0,
      held_skill = nil,
    })
  end

  for i = 1, NATURAL_COUNT do
    local x_m, y_m = grid_position(i, 180)
    state.pickups:add(state, PICKUP_KINDS[((i - 1) % 16) + 1], x_m, y_m, NATURAL_POOL)
  end
  for i = 1, DROP_COUNT do
    local x_m, y_m = grid_position(i, 170)
    DropPool.spawn(state, nil, PICKUP_KINDS[((i - 1) % #PICKUP_KINDS) + 1], x_m, y_m, nil, 0, 0)
  end

  for i = 1, PLACED_PER_KIND do
    local turret_owner = state.snakes[i]
    cast_skill(state, turret_owner, Protocol.SKILLS.AUTO_TURRET)
    local mud_owner = state.snakes[PLACED_PER_KIND + i]
    cast_skill(state, mud_owner, Protocol.SKILLS.MUD_SWAMP)
    local mine_owner = state.snakes[PLACED_PER_KIND * 2 + i]
    cast_skill(state, mine_owner, Protocol.SKILLS.DISGUISE_MINE)
  end

  local npc_count = math.tointeger(options.npc_count) or 0
  for _ = 1, npc_count do
    if Spawn.spawn_npc(state) == nil then
      break
    end
  end

  return setmetatable({
    state = state,
    commands = Commands.new(),
    events = Events.new_queue(),
    account_ids = account_ids,
  }, FullRoom)
end

function FullRoom:step()
  return Tick.step(self.state, self.commands, self.events)
end

function FullRoom:step_npc_ai()
  self.state.tick = self.state.tick + 1
  NpcAi.step(self.state, self.events)
  return self.state.tick
end

function FullRoom:begin_revive_waiting(account_id)
  local snake = assert(self.state:find_snake_by_account(account_id))
  local entity_id = snake.entity_id
  assert(Revive.begin_waiting(self.state, snake))
  for i = 1, self.state.snake_capacity do
    if self.state.snakes[i] == snake then
      assert(self.state:release_snake_at(i))
      return entity_id
    end
  end
  error("复活等待蛇必须占用蛇槽")
end

function FullRoom:write_snapshot(seq, local_account_id, encoder)
  return Snapshot.write_wire(self.state, seq, local_account_id, encoder)
end

return FullRoom
