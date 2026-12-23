-- NPC 数量档位维持与退场生命周期：目标人数只从 Config.NPC.TIERS 推导。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Spawn = require("server.arena.spawn")
local NpcAi = require("server.arena.npc_ai")

local Config = Kernel.Config
local NPC_KIND = Protocol.ENTITY_KINDS.NPC

local Npc = {}

---@param real_player_count number?
---@return integer
function Npc.target_count(real_player_count)
  local count = math.tointeger(real_player_count)
  if count == nil or count < 1 then
    return 0
  end
  local tiers = Config.NPC.TIERS
  for i = 1, #tiers do
    local tier = tiers[i]
    if count >= tier.MIN_REAL_PLAYERS and count <= tier.MAX_REAL_PLAYERS then
      return tier.TARGET_COUNT
    end
  end
  return 0
end

---@param state SimulationState
---@return integer
local function entered_real_player_count(state)
  local order = state.session_order
  local count = 0
  for i = 1, #order do
    local session = state.sessions[order[i]]
    if session ~= nil and session.entity_id ~= nil then
      count = count + 1
    end
  end
  return count
end

---@param state SimulationState
---@param events SnakeEventQueue?
function Npc.step(state, events)
  if state.npc_enabled == false then
    return
  end
  local target = Npc.target_count(entered_real_player_count(state))
  local alive_count = 0
  local leaving_count = 0
  for i = 1, state.snake_capacity do
    local snake = state.snakes[i]
    if snake ~= nil and snake.in_use and snake.kind == NPC_KIND then
      alive_count = alive_count + 1
      if snake.leaving then
        leaving_count = leaving_count + 1
      end
    end
  end

  local excess = alive_count - target
  while leaving_count < excess do
    ---@type table?
    local candidate = nil
    for i = 1, state.snake_capacity do
      local snake = state.snakes[i]
      if snake ~= nil
        and snake.in_use
        and snake.kind == NPC_KIND
        and not snake.leaving
        and (candidate == nil or snake.entity_id > candidate.entity_id)
      then
        candidate = snake
      end
    end
    if candidate == nil then
      break
    end
    candidate.leaving = true
    leaving_count = leaving_count + 1
  end

  -- 先标记待退场再做 AI 行动：待退场 NPC 继续移动，但 Skills.can_cast 会阻止其释放技能。
  NpcAi.step(state, events)

  alive_count = 0
  for i = 1, state.snake_capacity do
    local snake = state.snakes[i]
    if snake ~= nil and snake.in_use and snake.kind == NPC_KIND then
      alive_count = alive_count + 1
    end
  end
  local missing = target - alive_count
  for _ = 1, missing do
    if Spawn.spawn_npc(state, state.tick + 1) == nil then
      break
    end
  end
  NpcAi.initialize_pending(state, events)
end

return Npc
