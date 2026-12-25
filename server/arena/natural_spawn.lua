-- 自然刷新池：在权威拍刷新阶段按拍号取模直驱，直接消费权威状态随机数流。
-- 前提：当前权威拍驱动与自然刷新同拍推进，无暂停自然刷新的独立状态机。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol

local Config = Kernel.Config

local POOL_CONFIG = Config.NATURAL_SPAWN_POOL
---@type integer
local TICK_RATE = assert(math.tointeger(Config.TICK_RATE), "NaturalSpawnPool 权威拍频必须为正整数")
assert(TICK_RATE > 0, "NaturalSpawnPool 权威拍频必须为正整数")
---@type integer
local RATE_PER_S = assert(math.tointeger(POOL_CONFIG.RATE_PER_S), "NaturalSpawnPool 每秒刷新速率必须为正整数")
assert(RATE_PER_S > 0, "NaturalSpawnPool 每秒刷新速率必须为正整数")
assert(TICK_RATE % RATE_PER_S == 0, "NaturalSpawnPool 每秒刷新速率必须整除权威拍频")
---@type integer
local TICKS_PER_SPAWN = assert(math.tointeger(TICK_RATE // RATE_PER_S))
---@type integer
local MAX_COUNT = assert(math.tointeger(POOL_CONFIG.MAX_COUNT))
---@type integer
local TOTAL_WEIGHT = assert(math.tointeger(POOL_CONFIG.TOTAL_WEIGHT))
---@type number
local HALF_WIDTH_M = Config.ARENA.WIDTH_M / 2
---@type number
local HALF_HEIGHT_M = Config.ARENA.HEIGHT_M / 2
---@type number
local BOUNDARY_MARGIN_M = POOL_CONFIG.BOUNDARY_MARGIN_M
---@type number
local MIN_X_M = -HALF_WIDTH_M + BOUNDARY_MARGIN_M
---@type number
local MAX_X_M = HALF_WIDTH_M - BOUNDARY_MARGIN_M
---@type number
local MIN_Y_M = -HALF_HEIGHT_M + BOUNDARY_MARGIN_M
---@type number
local MAX_Y_M = HALF_HEIGHT_M - BOUNDARY_MARGIN_M
---@type string
local NATURAL_POOL = Protocol.PICKUP_POOLS.NATURAL
-- 固定抽取顺序，避免依赖无序哈希遍历，保证同一随机序列跨运行可复现。
---@type string[]
local ITEM_ORDER = {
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
}
local CUMULATIVE_WEIGHTS = {}

do
  local weights = POOL_CONFIG.WEIGHTS
  local cumulative = 0
  for i = 1, #ITEM_ORDER do
    local kind = ITEM_ORDER[i]
    local weight = math.tointeger(weights[kind])
    if weight == nil or weight <= 0 then
      error("NaturalSpawnPool 权重非法: " .. tostring(kind))
    end
    cumulative = cumulative + weight
    CUMULATIVE_WEIGHTS[i] = cumulative
  end
  if cumulative ~= TOTAL_WEIGHT then
    error("NaturalSpawnPool 权重总和不等于 TOTAL_WEIGHT: " .. tostring(cumulative))
  end
end

local NaturalSpawn = {}

---@param rng SnakeRng
---@return string
local function pick_kind(rng)
  local roll = rng:range_int(1, TOTAL_WEIGHT)
  for i = 1, #CUMULATIVE_WEIGHTS do
    local kind = ITEM_ORDER[i]
    if kind ~= nil and roll <= CUMULATIVE_WEIGHTS[i] then
      return kind
    end
  end
  return ITEM_ORDER[#ITEM_ORDER]
end

---@param state SimulationState
function NaturalSpawn.step(state)
  if state.tick % TICKS_PER_SPAWN ~= 0 then
    return
  end
  if state.pickups.natural_count >= MAX_COUNT then
    return
  end
  local rng = state.rng
  local pickup_kind = pick_kind(rng)
  local x_m = rng:range_float(MIN_X_M, MAX_X_M)
  local y_m = rng:range_float(MIN_Y_M, MAX_Y_M)
  state.pickups:add(state, pickup_kind, x_m, y_m, NATURAL_POOL)
end

return NaturalSpawn
