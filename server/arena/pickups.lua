-- 拾取物业务：爆出物池（软上限淘汰、过期与拾取冷却、阵亡掉落）与自然刷新池（按拍直驱）。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local State = require("server.arena.state")

local Config, Formulas = Kernel.Config, Kernel.Formulas
local Events, clamp = State.Events, State.clamp
local DROP_CFG, NAT_CFG = Config.DROP_POOL, Config.NATURAL_SPAWN_POOL
local DROP_POOL, NATURAL_POOL = Protocol.PICKUP_POOLS.DROP, Protocol.PICKUP_POOLS.NATURAL
local KINDS = Protocol.PICKUP_KINDS
local FOOD10 = KINDS.FOOD10
local HALF_WIDTH_M, HALF_HEIGHT_M = Config.ARENA.WIDTH_M / 2, Config.ARENA.HEIGHT_M / 2
local MARGIN_M = NAT_CFG.BOUNDARY_MARGIN_M
local SAFE_MIN_X_M, SAFE_MAX_X_M = -HALF_WIDTH_M + MARGIN_M, HALF_WIDTH_M - MARGIN_M
local SAFE_MIN_Y_M, SAFE_MAX_Y_M = -HALF_HEIGHT_M + MARGIN_M, HALF_HEIGHT_M - MARGIN_M

local SOFT_CAP = assert(math.tointeger(DROP_CFG.SOFT_CAP))
local EVICT_OLDEST = DROP_CFG.EVICT_OLDEST
local LIFETIME_TICKS = assert(math.tointeger(DROP_CFG.ITEM_LIFETIME_S * Config.TICK_RATE))
local STAT_SCATTER_RADIUS_M = DROP_CFG.STAT_PICKUP_SCATTER_RADIUS_M
local HELD_SKILL_DROP_COUNT = assert(math.tointeger(DROP_CFG.HELD_SKILL_DROP_COUNT))
local GOLDEN_ANGLE_RAD = math.pi * (3 - math.sqrt(5))
local STAT_DROP_SPECS = {
  { field = "speed_pickup_count", kind = KINDS.SPEED_PICKUP },
  { field = "size_pickup_count", kind = KINDS.SIZE_PICKUP },
  { field = "magnet_pickup_count", kind = KINDS.MAGNET_PICKUP },
}

-- 自然刷新池速率与权重在加载期校验；固定抽取顺序保证同一随机序列跨运行可复现。
local TICK_RATE = assert(math.tointeger(Config.TICK_RATE), "NaturalSpawnPool 权威拍频必须为正整数")
assert(TICK_RATE > 0, "NaturalSpawnPool 权威拍频必须为正整数")
local RATE_PER_S = assert(math.tointeger(NAT_CFG.RATE_PER_S), "NaturalSpawnPool 每秒刷新速率必须为正整数")
assert(RATE_PER_S > 0, "NaturalSpawnPool 每秒刷新速率必须为正整数")
assert(TICK_RATE % RATE_PER_S == 0, "NaturalSpawnPool 每秒刷新速率必须整除权威拍频")
local TICKS_PER_SPAWN = assert(math.tointeger(TICK_RATE // RATE_PER_S))
local NATURAL_MAX_COUNT = assert(math.tointeger(NAT_CFG.MAX_COUNT))
local TOTAL_WEIGHT = assert(math.tointeger(NAT_CFG.TOTAL_WEIGHT))

local ITEM_ORDER = {
  KINDS.FOOD1, KINDS.FOOD3, KINDS.FOOD5,
  KINDS.SPEED_PICKUP, KINDS.SIZE_PICKUP, KINDS.MAGNET_PICKUP,
  KINDS.INK_BOMB, KINDS.FIRE_RING, KINDS.MUD_SWAMP, KINDS.AUTO_TURRET,
  KINDS.SCALPEL, KINDS.GOLDEN_BELL, KINDS.VACUUM, KINDS.SPEED_BOOTS,
  KINDS.GIANTIZE, KINDS.DISGUISE_MINE,
}
local CUMULATIVE_WEIGHTS = {}
do
  local weights, cumulative = NAT_CFG.WEIGHTS, 0
  for i = 1, #ITEM_ORDER do
    local kind = ITEM_ORDER[i]
    local weight = math.tointeger(weights[kind])
    if weight == nil or weight <= 0 then error("NaturalSpawnPool 权重非法: " .. tostring(kind)) end
    cumulative = cumulative + weight
    CUMULATIVE_WEIGHTS[i] = cumulative
  end
  if cumulative ~= TOTAL_WEIGHT then
    error("NaturalSpawnPool 权重总和不等于 TOTAL_WEIGHT: " .. tostring(cumulative))
  end
end

local Pickups = {}

function Pickups.food10_drop_count(segment_count, permanent_body_levels)
  return assert(math.tointeger(Formulas.deathFood10DropCount(segment_count, permanent_body_levels)))
end

function Pickups.stat_pickup_drop_count(pickup_count)
  return assert(math.tointeger(Formulas.statPickupDropCount(pickup_count)))
end

function Pickups.is_in_cooldown(pickup, entity_id)
  if pickup == nil or entity_id == nil then return false end
  local target_id = pickup.cooldown_entity_id
  if target_id == nil or target_id == 0 or target_id ~= entity_id then return false end
  return (pickup.cooldown_ticks or 0) > 0
end

function Pickups.spawn(
  state, events, pickup_kind, x_m, y_m, source_entity_id, cooldown_entity_id, cooldown_ticks
)
  local pool = state.pickups
  if pool.drop_count >= SOFT_CAP then
    if not EVICT_OLDEST or pool:evict_oldest(DROP_POOL) == nil then return nil end
  end
  local slot = pool:add(
    state, pickup_kind,
    clamp(x_m, -HALF_WIDTH_M, HALF_WIDTH_M), clamp(y_m, -HALF_HEIGHT_M, HALF_HEIGHT_M),
    DROP_POOL, LIFETIME_TICKS, cooldown_entity_id, cooldown_ticks
  )
  if slot == nil then return nil end
  if events ~= nil then
    local event = Events.push(events, Protocol.EVENT_TYPES.DROP, state.tick)
    if event ~= nil then
      event.pickup_id, event.pickup_kind = slot.entity_id, pickup_kind
      event.x_m, event.y_m = slot.x_m, slot.y_m
      local source = math.tointeger(source_entity_id) or 0
      if source > 0 then event.source_entity_id = source end
    end
  end
  return slot.entity_id
end

function Pickups.spawn_food10(
  state, events, x_m, y_m, source_entity_id, cooldown_entity_id, cooldown_ticks
)
  return Pickups.spawn(
    state, events, FOOD10, x_m, y_m, source_entity_id, cooldown_entity_id, cooldown_ticks
  )
end

-- 在第⑨阶段推进过期与冷却；同 tick 新建的拾取物（spawn_tick == tick）跳过首拍，保证完整生命周期。
function Pickups.advance_timers(state, tick)
  local pool = state.pickups
  for i = 1, pool.capacity do
    local slot = pool.slots[i]
    if slot ~= nil and slot.in_use and (tick == nil or slot.spawn_tick ~= tick) then
      local removed = false
      if slot.pool == DROP_POOL then
        local remaining = slot.expires_in_ticks - 1
        if remaining <= 0 then
          pool:remove_at(i)
          removed = true
        else
          slot.expires_in_ticks = remaining
        end
      end
      if not removed and slot.cooldown_ticks > 0 then
        local cooldown = slot.cooldown_ticks - 1
        slot.cooldown_ticks = cooldown
        if cooldown <= 0 then slot.cooldown_entity_id = 0 end
      end
    end
  end
end

local function spawn_death_drop(state, events, pickup_kind, x_m, y_m, source_entity_id)
  local id = Pickups.spawn(
    state, events, pickup_kind,
    clamp(x_m, SAFE_MIN_X_M, SAFE_MAX_X_M), clamp(y_m, SAFE_MIN_Y_M, SAFE_MAX_Y_M),
    source_entity_id, 0, 0
  )
  return id ~= nil and 1 or 0
end

-- 阵亡掉落：蛇身折损为 Food10，局内属性道具按折损公式爆出同类，永久强化不参与。
function Pickups.settle_death(state, events, snake)
  if snake == nil then return 0 end
  local seg_count = math.tointeger(snake.segment_count) or 0
  local food10_count = Pickups.food10_drop_count(seg_count, math.tointeger(snake.permanent_body_levels) or 0)
  local spawned, seg_x, seg_y = 0, snake.segment_x_m, snake.segment_y_m
  for i = 1, food10_count do
    local has_seg = seg_x ~= nil and seg_y ~= nil and i <= seg_count and seg_x[i] ~= nil and seg_y[i] ~= nil
    spawned = spawned + spawn_death_drop(
      state, events, FOOD10, has_seg and seg_x[i] or snake.x_m, has_seg and seg_y[i] or snake.y_m, snake.entity_id
    )
  end
  local scatter_index = 0
  for i = 1, #STAT_DROP_SPECS do
    local spec = STAT_DROP_SPECS[i]
    local drop_count = Pickups.stat_pickup_drop_count(math.tointeger(snake[spec.field]) or 0)
    for _ = 1, drop_count do
      scatter_index = scatter_index + 1
      local angle = scatter_index * GOLDEN_ANGLE_RAD
      spawned = spawned + spawn_death_drop(
        state, events, spec.kind,
        snake.x_m + math.cos(angle) * STAT_SCATTER_RADIUS_M,
        snake.y_m + math.sin(angle) * STAT_SCATTER_RADIUS_M,
        snake.entity_id
      )
    end
  end
  if snake.held_skill ~= nil then
    for _ = 1, HELD_SKILL_DROP_COUNT do
      spawned = spawned + spawn_death_drop(state, events, snake.held_skill, snake.x_m, snake.y_m, snake.entity_id)
    end
  end
  return spawned
end

-- 自然刷新池：在权威拍刷新阶段按拍号取模直驱，直接消费权威状态随机数流。
function Pickups.step_natural_spawn(state)
  if state.tick % TICKS_PER_SPAWN ~= 0 or state.pickups.natural_count >= NATURAL_MAX_COUNT then return end
  local rng = state.rng
  local roll = rng:range_int(1, TOTAL_WEIGHT)
  local kind = ITEM_ORDER[#ITEM_ORDER]
  for i = 1, #CUMULATIVE_WEIGHTS do
    if roll <= CUMULATIVE_WEIGHTS[i] then
      kind = ITEM_ORDER[i] or kind
      break
    end
  end
  state.pickups:add(
    state, kind, rng:range_float(SAFE_MIN_X_M, SAFE_MAX_X_M), rng:range_float(SAFE_MIN_Y_M, SAFE_MAX_Y_M), NATURAL_POOL
  )
end

return Pickups
