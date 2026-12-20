-- 自然刷新池：按固定 tick 累加刷新额度，经注入随机源选择拾取物类型与坐标。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol

local Config = Kernel.Config

local POOL_CONFIG = Config.NATURAL_SPAWN_POOL
---@type integer
local TICK_RATE = assert(math.tointeger(Config.TICK_RATE))
---@type integer
local RATE_PER_S = assert(math.tointeger(POOL_CONFIG.RATE_PER_S))
---@type integer
local MAX_COUNT = assert(math.tointeger(POOL_CONFIG.MAX_COUNT))
---@type integer
local TOTAL_WEIGHT = assert(math.tointeger(POOL_CONFIG.TOTAL_WEIGHT))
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

---@class NaturalSpawnState
---@field _rng SnakeRng
---@field _accumulator integer
local NaturalSpawn = {}
NaturalSpawn.__index = NaturalSpawn

---@param options { rng: SnakeRng }
---@return NaturalSpawnState
function NaturalSpawn.new(options)
  return setmetatable({
    _rng = options.rng,
    _accumulator = 0,
  }, NaturalSpawn)
end

---@return string
function NaturalSpawn:_pick_kind()
  local roll = self._rng:range_int(1, TOTAL_WEIGHT)
  for i = 1, #CUMULATIVE_WEIGHTS do
    local kind = ITEM_ORDER[i]
    if kind ~= nil and roll <= CUMULATIVE_WEIGHTS[i] then
      return kind
    end
  end
  return ITEM_ORDER[#ITEM_ORDER]
end

---@param state SimulationState
function NaturalSpawn:step(state)
  self._accumulator = self._accumulator + RATE_PER_S
  while self._accumulator >= TICK_RATE do
    self._accumulator = self._accumulator - TICK_RATE
    if state.pickups.natural_count < MAX_COUNT then
      local half_width_m = Config.ARENA.WIDTH_M / 2
      local half_height_m = Config.ARENA.HEIGHT_M / 2
      local margin_m = POOL_CONFIG.BOUNDARY_MARGIN_M
      local pickup_kind = self:_pick_kind()
      local x_m = self._rng:range_float(-half_width_m + margin_m, half_width_m - margin_m)
      local y_m = self._rng:range_float(-half_height_m + margin_m, half_height_m - margin_m)
      state.pickups:add(state, pickup_kind, x_m, y_m, NATURAL_POOL)
    end
  end
end

return NaturalSpawn
