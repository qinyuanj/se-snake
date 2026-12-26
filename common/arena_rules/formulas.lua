-- 双端共享的纯规则公式；所有参数从 Config 唯一真源读取，不依赖任何引擎全局。
local Config = require("common.arena_rules.config").Config
local SCORE, REVIVE, ATTRS, SKILLS, DROP = Config.SCORE, Config.REVIVE, Config.ATTRIBUTES, Config.SKILLS, Config.DROP_POOL

local Formulas = {}

---@generic T
---@param value T
---@param lower number
---@param upper number
---@return T
local function clamp(value, lower, upper)
  if value < lower then return lower end
  if value > upper then return upper end
  return value
end

-- 永久等级与局内拾取档位共用基础上限；负输入按 0 档处理。
function Formulas.effectiveBaseTier(permanentLevels, pickupCount, maxBaseTiers)
  return clamp((permanentLevels or 0) + (pickupCount or 0), 0, maxBaseTiers)
end

local function attr_percent(attr_cfg, permanentLevels, pickupCount, hasBuff, buffBonus)
  local tier = Formulas.effectiveBaseTier(permanentLevels, pickupCount, attr_cfg.MAX_BASE_TIERS)
  local percent = attr_cfg.BASE_PERCENT + tier * attr_cfg.PERCENT_PER_TIER
  return hasBuff and (percent + buffBonus) or percent
end

function Formulas.segmentsFromScore(score) return clamp(math.floor(score / SCORE.PER_SEGMENT), 0, SCORE.MAX_SEGMENTS) end
function Formulas.clampLiveScore(score)
  if type(score) ~= "number" or score ~= score then return 0 end
  return clamp(math.floor(score), 0, SCORE.MAX_LIVE_SCORE)
end
function Formulas.initialScore(permanentBodyLevels)
  return SCORE.INITIAL + (permanentBodyLevels or 0) * Config.PERMANENT_UPGRADES.SNAKE_BODY.SCORE_PER_LEVEL
end
function Formulas.isAliveAtScore(score) return score >= SCORE.MIN_ALIVE end

function Formulas.reviveWaitSeconds(sessionReviveCount, timeReduceCardCount)
  local raw = REVIVE.WAIT_BASE_S + (sessionReviveCount or 0) * REVIVE.WAIT_PER_SESSION_REVIVE_S
    - (timeReduceCardCount or 0) * REVIVE.WAIT_REDUCTION_PER_CARD_S
  return clamp(raw, REVIVE.WAIT_MIN_S, REVIVE.WAIT_MAX_S)
end
function Formulas.reviveWaitTicks(sessionReviveCount, timeReduceCardCount)
  return Formulas.reviveWaitSeconds(sessionReviveCount, timeReduceCardCount) * Config.TICK_RATE
end

function Formulas.effectiveSpeedPercent(permanentSpeedLevels, speedPickupCount, hasSpeedBoots)
  return attr_percent(ATTRS.SPEED, permanentSpeedLevels, speedPickupCount, hasSpeedBoots, SKILLS.SpeedBoots.SPEED_PERCENT_BONUS)
end
-- 速度优先级：敌方 MudSwamp 锁速（GoldenBell 免疫）> SpeedBoots 加算 > 永久与局内共用基础上限。
-- inEnemyMudSwamp 仅表示敌方泥坑；自身与己方泥坑由调用方传 false。
function Formulas.effectiveSpeedMps(permanentSpeedLevels, speedPickupCount, hasSpeedBoots, inEnemyMudSwamp, hasGoldenBell)
  local override = Config.SPECIAL_OVERRIDES.ENEMY_MUD_SWAMP
  if inEnemyMudSwamp and not (hasGoldenBell and override.IMMUNE_DURING_GOLDEN_BELL) then return override.SPEED_MPS end
  return ATTRS.SPEED.BASE_MPS * Formulas.effectiveSpeedPercent(permanentSpeedLevels, speedPickupCount, hasSpeedBoots) / 100
end

function Formulas.effectiveSizePercent(permanentSizeLevels, sizePickupCount, hasGiantize)
  return attr_percent(ATTRS.SIZE, permanentSizeLevels, sizePickupCount, hasGiantize, SKILLS.Giantize.SIZE_PERCENT_BONUS)
end
function Formulas.effectiveDiameterM(permanentSizeLevels, sizePickupCount, hasGiantize)
  return Config.SNAKE.BASE_DIAMETER_M * Formulas.effectiveSizePercent(permanentSizeLevels, sizePickupCount, hasGiantize) / 100
end
function Formulas.effectiveFollowSpacingM(permanentSizeLevels, sizePickupCount, hasGiantize)
  return Config.SNAKE.BASE_FOLLOW_SPACING_M * Formulas.effectiveSizePercent(permanentSizeLevels, sizePickupCount, hasGiantize) / 100
end

function Formulas.effectiveMagnetRadiusM(permanentMagnetLevels, magnetPickupCount, hasVacuum)
  local magnet = ATTRS.MAGNET
  local tier = Formulas.effectiveBaseTier(permanentMagnetLevels, magnetPickupCount, magnet.MAX_BASE_TIERS)
  local radius = magnet.BASE_RADIUS_M + tier * magnet.RADIUS_PER_TIER_M
  return hasVacuum and (radius + SKILLS.Vacuum.MAGNET_RADIUS_BONUS_M) or radius
end

function Formulas.absorptionSpeedMps(currentSnakeSpeedMps)
  return math.max(Config.ABSORPTION.MIN_SPEED_MPS, currentSnakeSpeedMps + Config.ABSORPTION.SPEED_BONUS_MPS)
end

-- 蛇身掉落仅计本局成长节与 1 节基础蛇身，即从实际节数中扣除永久蛇身等级，保底 1 个。
function Formulas.deathFood10DropCount(segmentCount, permanentBodyLevels)
  local segments = math.max(0, math.floor(segmentCount or 0))
  local permanent = math.max(0, math.floor(permanentBodyLevels or 0))
  local count = math.floor(math.max(0, segments - permanent) * DROP.SEGMENT_FOOD10_COUNT_PER_SEGMENT)
  return math.floor(math.max(DROP.MIN_SEGMENT_FOOD10_DROPS, count))
end

-- 每种局内属性道具按 min(上限, floor(局内拾取数 * 折损比例)) 爆出同类道具。
function Formulas.statPickupDropCount(pickupCount)
  local count = math.floor(pickupCount or 0)
  if count < 0 then return 0 end
  return math.floor(clamp(math.floor(count * DROP.STAT_PICKUP_DROP_RATIO), 0, DROP.STAT_PICKUP_DROP_CAP_PER_TYPE))
end

return Formulas
