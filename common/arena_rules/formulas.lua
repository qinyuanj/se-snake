-- 双端共享的纯规则公式；所有参数从 Config 唯一真源读取，不依赖任何引擎全局。

local Config = require("common.arena_rules.config")

local Formulas = {}

local function clamp(value, lower, upper)
  if value < lower then
    return lower
  end
  if value > upper then
    return upper
  end
  return value
end

-- 永久等级与局内拾取档位共用基础上限；负输入按 0 档处理。
function Formulas.effectiveBaseTier(permanentLevels, pickupCount, maxBaseTiers)
  return clamp((permanentLevels or 0) + (pickupCount or 0), 0, maxBaseTiers)
end

local function speedPercentFor(permanentSpeedLevels, speedPickupCount, hasSpeedBoots)
  local speed = Config.ATTRIBUTES.SPEED
  local tier = Formulas.effectiveBaseTier(
    permanentSpeedLevels,
    speedPickupCount,
    speed.MAX_BASE_TIERS
  )
  local percent = speed.BASE_PERCENT + tier * speed.PERCENT_PER_TIER
  if hasSpeedBoots then
    percent = percent + Config.SKILLS.SpeedBoots.SPEED_PERCENT_BONUS
  end
  return percent
end

local function sizePercentFor(permanentSizeLevels, sizePickupCount, hasGiantize)
  local size = Config.ATTRIBUTES.SIZE
  local tier = Formulas.effectiveBaseTier(
    permanentSizeLevels,
    sizePickupCount,
    size.MAX_BASE_TIERS
  )
  local percent = size.BASE_PERCENT + tier * size.PERCENT_PER_TIER
  if hasGiantize then
    percent = percent + Config.SKILLS.Giantize.SIZE_PERCENT_BONUS
  end
  return percent
end

function Formulas.segmentsFromScore(score)
  local segments = math.floor(score / Config.SCORE.PER_SEGMENT)
  return clamp(segments, 0, Config.SCORE.MAX_SEGMENTS)
end

function Formulas.clampLiveScore(score)
  if type(score) ~= "number" or score ~= score then
    return 0
  end
  return clamp(math.floor(score), 0, Config.SCORE.MAX_LIVE_SCORE)
end

function Formulas.initialScore(permanentBodyLevels)
  local levels = permanentBodyLevels or 0
  return Config.SCORE.INITIAL + levels * Config.PERMANENT_UPGRADES.SNAKE_BODY.SCORE_PER_LEVEL
end

function Formulas.isAliveAtScore(score)
  return score >= Config.SCORE.MIN_ALIVE
end

function Formulas.reviveWaitSeconds(sessionReviveCount, timeReduceCardCount)
  local raw = Config.REVIVE.WAIT_BASE_S
    + (sessionReviveCount or 0) * Config.REVIVE.WAIT_PER_SESSION_REVIVE_S
    - (timeReduceCardCount or 0) * Config.REVIVE.WAIT_REDUCTION_PER_CARD_S
  return clamp(raw, Config.REVIVE.WAIT_MIN_S, Config.REVIVE.WAIT_MAX_S)
end

function Formulas.reviveWaitTicks(sessionReviveCount, timeReduceCardCount)
  return Formulas.reviveWaitSeconds(sessionReviveCount, timeReduceCardCount) * Config.TICK_RATE
end

function Formulas.effectiveSpeedPercent(permanentSpeedLevels, speedPickupCount, hasSpeedBoots)
  return speedPercentFor(permanentSpeedLevels, speedPickupCount, hasSpeedBoots)
end

-- 速度优先级：敌方 MudSwamp 锁速（GoldenBell 免疫）> SpeedBoots 加算 > 永久与局内共用基础上限。
-- inEnemyMudSwamp 仅表示敌方泥坑；自身与己方泥坑由调用方传 false。
function Formulas.effectiveSpeedMps(permanentSpeedLevels, speedPickupCount, hasSpeedBoots, inEnemyMudSwamp, hasGoldenBell)
  local override = Config.SPECIAL_OVERRIDES.ENEMY_MUD_SWAMP
  if inEnemyMudSwamp and not (hasGoldenBell and override.IMMUNE_DURING_GOLDEN_BELL) then
    return override.SPEED_MPS
  end
  local percent = speedPercentFor(permanentSpeedLevels, speedPickupCount, hasSpeedBoots)
  return Config.ATTRIBUTES.SPEED.BASE_MPS * percent / 100
end

function Formulas.effectiveSizePercent(permanentSizeLevels, sizePickupCount, hasGiantize)
  return sizePercentFor(permanentSizeLevels, sizePickupCount, hasGiantize)
end

function Formulas.effectiveDiameterM(permanentSizeLevels, sizePickupCount, hasGiantize)
  local percent = sizePercentFor(permanentSizeLevels, sizePickupCount, hasGiantize)
  return Config.SNAKE.BASE_DIAMETER_M * percent / 100
end

function Formulas.effectiveFollowSpacingM(permanentSizeLevels, sizePickupCount, hasGiantize)
  local percent = sizePercentFor(permanentSizeLevels, sizePickupCount, hasGiantize)
  return Config.SNAKE.BASE_FOLLOW_SPACING_M * percent / 100
end

function Formulas.effectiveMagnetRadiusM(permanentMagnetLevels, magnetPickupCount, hasVacuum)
  local magnet = Config.ATTRIBUTES.MAGNET
  local tier = Formulas.effectiveBaseTier(
    permanentMagnetLevels,
    magnetPickupCount,
    magnet.MAX_BASE_TIERS
  )
  local radius = magnet.BASE_RADIUS_M + tier * magnet.RADIUS_PER_TIER_M
  if hasVacuum then
    radius = radius + Config.SKILLS.Vacuum.MAGNET_RADIUS_BONUS_M
  end
  return radius
end

function Formulas.absorptionSpeedMps(currentSnakeSpeedMps)
  return math.max(
    Config.ABSORPTION.MIN_SPEED_MPS,
    currentSnakeSpeedMps + Config.ABSORPTION.SPEED_BONUS_MPS
  )
end

-- 蛇身掉落仅计本局成长节与 1 节基础蛇身，即从实际节数中扣除永久蛇身等级，保底 1 个。
function Formulas.deathFood10DropCount(segmentCount, permanentBodyLevels)
  local segments = math.floor(segmentCount or 0)
  if segments < 0 then
    segments = 0
  end
  local permanent = math.floor(permanentBodyLevels or 0)
  if permanent < 0 then
    permanent = 0
  end
  local effective_segments = segments - permanent
  if effective_segments < 0 then
    effective_segments = 0
  elseif effective_segments > segments then
    effective_segments = segments
  end
  local drop_config = Config.DROP_POOL
  local count = math.floor(effective_segments * drop_config.SEGMENT_FOOD10_COUNT_PER_SEGMENT)
  local minimum = drop_config.MIN_SEGMENT_FOOD10_DROPS
  if count < minimum then
    count = minimum
  end
  return math.floor(count)
end

-- 每种局内属性道具按 min(上限, floor(局内拾取数 * 折损比例)) 爆出同类道具。
function Formulas.statPickupDropCount(pickupCount)
  local count = math.floor(pickupCount or 0)
  if count < 0 then
    return 0
  end
  local drop_config = Config.DROP_POOL
  local drops = math.floor(count * drop_config.STAT_PICKUP_DROP_RATIO)
  if drops > drop_config.STAT_PICKUP_DROP_CAP_PER_TYPE then
    drops = drop_config.STAT_PICKUP_DROP_CAP_PER_TYPE
  end
  if drops < 0 then
    drops = 0
  end
  return math.floor(drops)
end

return Formulas
