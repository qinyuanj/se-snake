-- 百人贪吃蛇大战 v1.00 玩法配置、共享只读代理与账号协议编码的单一真源。
-- 单位语义写入字段名（_M、_MPS、_S、_DEG 等）；任意层级写入均报错，读取始终返回只读代理。

local DEFAULT_RO_PREFIX = "只读表，禁止修改字段: "
local CONFIG_RO_PREFIX = "Config 为只读配置，禁止修改字段: "

local function wrap_readonly(backing, prefix)
  return setmetatable({}, {
    __index = backing,
    __newindex = function(_, key) error(prefix .. tostring(key), 2) end,
    __len = function() return #backing end,
    __pairs = function() return function(_, key) return next(backing, key) end, nil, nil end,
    __metatable = false,
  })
end

-- 将表冻结为不可变只读代理；shallow=true 时零拷贝浅包装，否则递归深复制冻结。
---@generic T
---@param value T
---@param err_prefix string?
---@param shallow boolean?
---@return T
local function freeze(value, err_prefix, shallow)
  if type(value) ~= "table" then return value end
  local prefix = err_prefix or DEFAULT_RO_PREFIX
  if shallow then return wrap_readonly(value, prefix) end
  local backing = {}
  for key, item in pairs(value) do backing[key] = freeze(item, prefix, false) end
  return wrap_readonly(backing, prefix)
end

-- 多处派生的核心基准常量，确保依赖值同源一致。
local BASE_DIAMETER_M, BASE_FOLLOW_SPACING_M, BASE_SPEED_MPS = 1.0, 1.0, 10
local SCORE_INITIAL, SCORE_PER_SEGMENT, SCORE_MAX_SEGMENTS = 10, 10, 512
local SNAKE_BODY_MAX_LV, REVIVE_CARD_MAX_LV, REVIVE_CARD_REDUCE_S = 99, 12, 5
local MAX_BASE_TIERS, BASE_ATTR_PCT, PCT_PER_TIER, TEMP_BONUS_PCT = 30, 100, 10, 100
local BASE_CAP_PCT = BASE_ATTR_PCT + MAX_BASE_TIERS * PCT_PER_TIER
local TEMP_MAX_PCT = BASE_CAP_PCT + TEMP_BONUS_PCT
local MAGNET_STEP_M, VACUUM_BONUS_M = 0.5, 10.0
local MAGNET_BASE_CAP_M = MAX_BASE_TIERS * MAGNET_STEP_M
local INK_BOMB_CAST_M, INK_BOMB_RADIUS_M, FIRE_RING_RADIUS_M = 20, 5, 5
local SCALPEL_LENGTH_M, SCALPEL_WIDTH_M = 10, 2.0

---@type any
local Config = freeze({
  TICK_RATE = 30, -- 权威模拟拍频，单位 tick/s。
  EVENTS = { GM = "Snake_GM" },
  ARENA = { WIDTH_M = 200, HEIGHT_M = 200 },
  PALETTE = { COLOR_COUNT = 12 },
  SPAWN = { BOUNDARY_MARGIN_M = 10, SNAKE_CLEARANCE_M = 5, PROTECTION_S = 3 },
  SNAKE = {
    BASE_DIAMETER_M = BASE_DIAMETER_M, BASE_COLLISION_RADIUS_M = BASE_DIAMETER_M / 2,
    BASE_FOLLOW_SPACING_M = BASE_FOLLOW_SPACING_M,
  },
  MOVEMENT = { BASE_SPEED_MPS = BASE_SPEED_MPS, TURN_RATE_DEG_PER_S = 360 },
  CAMERA = { PITCH_DEG = 55 },
  SCORE = {
    INITIAL = SCORE_INITIAL, PER_SEGMENT = SCORE_PER_SEGMENT, MIN_ALIVE = 10,
    MAX_SEGMENTS = SCORE_MAX_SEGMENTS,
    MAX_LIVE_SCORE = SCORE_MAX_SEGMENTS * SCORE_PER_SEGMENT + (SCORE_PER_SEGMENT - 1),
  },
  FOOD = { Food1 = { SCORE = 1 }, Food3 = { SCORE = 3 }, Food5 = { SCORE = 5 }, Food10 = { SCORE = 10 } },
  PERMANENT_UPGRADES = {
    SNAKE_BODY = {
      PRICE_GOLD_BEANS = 5, MAX_LEVELS = SNAKE_BODY_MAX_LV,
      SEGMENTS_PER_LEVEL = 1, SCORE_PER_LEVEL = SCORE_PER_SEGMENT,
      MAX_INITIAL_SEGMENTS = SCORE_INITIAL / SCORE_PER_SEGMENT + SNAKE_BODY_MAX_LV,
      MAX_INITIAL_SCORE = SCORE_INITIAL + SNAKE_BODY_MAX_LV * SCORE_PER_SEGMENT,
    },
    SPEED = { PRICE_GOLD_BEANS = 15, MAX_LEVELS = 30, ATTRIBUTE = "SPEED", TIERS_PER_LEVEL = 1 },
    SIZE = { PRICE_GOLD_BEANS = 10, MAX_LEVELS = 30, ATTRIBUTE = "SIZE", TIERS_PER_LEVEL = 1 },
    MAGNET = { PRICE_GOLD_BEANS = 20, MAX_LEVELS = 30, ATTRIBUTE = "MAGNET", TIERS_PER_LEVEL = 1 },
    REVIVE_TIME_CARD = {
      PRICE_GOLD_BEANS = 5, MAX_LEVELS = REVIVE_CARD_MAX_LV,
      WAIT_REDUCTION_S_PER_LEVEL = REVIVE_CARD_REDUCE_S,
      MAX_WAIT_REDUCTION_S = REVIVE_CARD_MAX_LV * REVIVE_CARD_REDUCE_S,
    },
  },
  ATTRIBUTES = {
    SPEED = {
      BASE_PERCENT = BASE_ATTR_PCT, BASE_MPS = BASE_SPEED_MPS,
      PERCENT_PER_TIER = PCT_PER_TIER, MPS_PER_TIER = BASE_SPEED_MPS * PCT_PER_TIER / 100,
      MAX_BASE_TIERS = MAX_BASE_TIERS,
      BASE_CAP_PERCENT = BASE_CAP_PCT, BASE_CAP_MPS = BASE_SPEED_MPS * BASE_CAP_PCT / 100,
      TEMP_MAX_PERCENT = TEMP_MAX_PCT, TEMP_MAX_MPS = BASE_SPEED_MPS * TEMP_MAX_PCT / 100,
    },
    SIZE = {
      BASE_PERCENT = BASE_ATTR_PCT, PERCENT_PER_TIER = PCT_PER_TIER, MAX_BASE_TIERS = MAX_BASE_TIERS,
      BASE_CAP_PERCENT = BASE_CAP_PCT,
      BASE_CAP_DIAMETER_M = BASE_DIAMETER_M * BASE_CAP_PCT / 100,
      BASE_CAP_FOLLOW_SPACING_M = BASE_FOLLOW_SPACING_M * BASE_CAP_PCT / 100,
      TEMP_MAX_PERCENT = TEMP_MAX_PCT,
      TEMP_MAX_DIAMETER_M = BASE_DIAMETER_M * TEMP_MAX_PCT / 100,
      TEMP_MAX_FOLLOW_SPACING_M = BASE_FOLLOW_SPACING_M * TEMP_MAX_PCT / 100,
    },
    MAGNET = {
      BASE_RADIUS_M = 0, RADIUS_PER_TIER_M = MAGNET_STEP_M, MAX_BASE_TIERS = MAX_BASE_TIERS,
      BASE_CAP_RADIUS_M = MAGNET_BASE_CAP_M, TEMP_MAX_RADIUS_M = MAGNET_BASE_CAP_M + VACUUM_BONUS_M,
    },
  },
  STAT_PICKUPS = {
    SpeedPickup = { ATTRIBUTE = "SPEED", TIER_GAIN = 1 },
    SizePickup = { ATTRIBUTE = "SIZE", TIER_GAIN = 1 },
    MagnetPickup = { ATTRIBUTE = "MAGNET", TIER_GAIN = 1 },
  },
  ATTRIBUTE_PRIORITY = {
    -- 各属性修正按数组顺序从高到低结算。
    SPEED = { "ENEMY_MUD_SWAMP", "SPEED_BOOTS", "BASE" },
    SIZE = { "GIANTIZE", "BASE" },
    MAGNET = { "VACUUM", "BASE" },
  },
  SPECIAL_OVERRIDES = {
    ENEMY_MUD_SWAMP = { SPEED_MPS = 5, AFFECTS_OWNER = false, IMMUNE_DURING_GOLDEN_BELL = true },
  },
  NATURAL_SPAWN_POOL = {
    RATE_PER_S = 5, MAX_COUNT = 100, BOUNDARY_MARGIN_M = 3, TOTAL_WEIGHT = 1000, ITEM_EXPIRES = false,
    WEIGHTS = {
      Food1 = 350, Food3 = 200, Food5 = 100, Food10 = 0,
      SpeedPickup = 50, SizePickup = 50, MagnetPickup = 50,
      InkBomb = 20, FireRing = 20, MudSwamp = 20, AutoTurret = 20, Scalpel = 20,
      GoldenBell = 20, Vacuum = 20, SpeedBoots = 20, Giantize = 20, DisguiseMine = 20,
    },
  },
  DROP_POOL = {
    SOFT_CAP = 300, ITEM_LIFETIME_S = 60, EVICT_OLDEST = true,
    SEGMENT_FOOD10_COUNT_PER_SEGMENT = 1, MIN_SEGMENT_FOOD10_DROPS = 1,
    STAT_PICKUP_DROP_RATIO = 0.5, STAT_PICKUP_DROP_CAP_PER_TYPE = 5,
    STAT_PICKUP_SCATTER_RADIUS_M = 2.0, HELD_SKILL_DROP_COUNT = 1,
  },
  ABSORPTION = { FORWARD_ARC_DEG = 180, MIN_SPEED_MPS = 30, SPEED_BONUS_MPS = 20 },
  SKILLS = {
    InkBomb = { CAST_DISTANCE_M = INK_BOMB_CAST_M, FLIGHT_S = 0.6, RADIUS_M = INK_BOMB_RADIUS_M },
    FireRing = { RADIUS_M = FIRE_RING_RADIUS_M, EXPAND_EFFECT_DURATION_S = 0.3 },
    MudSwamp = { CAST_DISTANCE_M = 10, LANDING_S = 0.4, RADIUS_M = 10, DURATION_S = 30 },
    AutoTurret = {
      DURATION_S = 30, ATTACK_RADIUS_M = 10, ATTACK_INTERVAL_S = 0.25, MAX_ACTIVE_COUNT = 3,
      SCORE_DAMAGE = SCORE_PER_SEGMENT, DROP_FOOD10_COUNT = 1, VICTIM_PICKUP_COOLDOWN_S = 1.0,
    },
    Scalpel = {
      LENGTH_M = SCALPEL_LENGTH_M, WIDTH_M = SCALPEL_WIDTH_M,
      HALF_WIDTH_M = SCALPEL_WIDTH_M / 2, SLASH_EFFECT_DURATION_S = 0.3,
    },
    DisguiseMine = { PLACE_BEHIND_M = 2, DURATION_S = 60, MAX_ACTIVE_COUNT = 5, DISGUISE_AS = "Food5" },
    GoldenBell = { DURATION_S = 10 },
    Vacuum = { DURATION_S = 30, MAGNET_RADIUS_BONUS_M = VACUUM_BONUS_M, ATTRIBUTE = "MAGNET" },
    SpeedBoots = {
      DURATION_S = 30, SPEED_PERCENT_BONUS = TEMP_BONUS_PCT,
      SPEED_MPS_BONUS = BASE_SPEED_MPS * TEMP_BONUS_PCT / 100, ATTRIBUTE = "SPEED",
    },
    Giantize = {
      DURATION_S = 30, SIZE_PERCENT_BONUS = TEMP_BONUS_PCT,
      DIAMETER_BONUS_M = BASE_DIAMETER_M * TEMP_BONUS_PCT / 100,
      FOLLOW_SPACING_BONUS_M = BASE_FOLLOW_SPACING_M * TEMP_BONUS_PCT / 100, ATTRIBUTE = "SIZE",
    },
  },
  REVIVE = {
    -- 出生与复活的无敌保护共用 SPAWN.PROTECTION_S。
    WAIT_BASE_S = 8, WAIT_PER_SESSION_REVIVE_S = 2,
    WAIT_REDUCTION_PER_CARD_S = REVIVE_CARD_REDUCE_S, WAIT_MIN_S = 1, WAIT_MAX_S = 60,
    PARADISE_COIN_REVIVE_PRICE = 100, KEEP_REVIVE_PRICE_GOLD_BEANS = 5,
  },
  NPC = {
    TIERS = {
      { MIN_REAL_PLAYERS = 1, MAX_REAL_PLAYERS = 49, TARGET_COUNT = 50 },
      { MIN_REAL_PLAYERS = 50, MAX_REAL_PLAYERS = 59, TARGET_COUNT = 40 },
      { MIN_REAL_PLAYERS = 60, MAX_REAL_PLAYERS = 69, TARGET_COUNT = 30 },
      { MIN_REAL_PLAYERS = 70, MAX_REAL_PLAYERS = 79, TARGET_COUNT = 20 },
      { MIN_REAL_PLAYERS = 80, MAX_REAL_PLAYERS = 89, TARGET_COUNT = 10 },
      { MIN_REAL_PLAYERS = 90, MAX_REAL_PLAYERS = math.huge, TARGET_COUNT = 0 },
    },
    AI = {
      DECISION_INTERVAL_S = 0.25, BOUNDARY_AVOID_DISTANCE_M = 5,
      INK_BOMB_MIN_RANGE_M = INK_BOMB_CAST_M - INK_BOMB_RADIUS_M,
      INK_BOMB_MAX_RANGE_M = INK_BOMB_CAST_M + INK_BOMB_RADIUS_M, INK_BOMB_HALF_ANGLE_DEG = 30,
      MUD_SWAMP_MIN_RANGE_M = 5, MUD_SWAMP_MAX_RANGE_M = 15, MUD_SWAMP_HALF_ANGLE_DEG = 45,
      FIRE_RING_DETECT_RADIUS_M = FIRE_RING_RADIUS_M,
      SCALPEL_DETECT_LENGTH_M = SCALPEL_LENGTH_M, SCALPEL_DETECT_WIDTH_M = SCALPEL_WIDTH_M,
    },
  },
}, CONFIG_RO_PREFIX)

-- 账号标识协议安全编码：安全账号原样保留，真实 UserId 特殊字符映射到协议 token 字符集。
local ACCOUNT_MAX_BYTES, ACCOUNT_PREFIX = 64, "_b64_"
local ACCOUNT_SAFE_PATTERN = "^[A-Za-z0-9_.:@%-]+$"
local B64_ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"

local function b64_char(idx) return B64_ALPHABET:sub(idx + 1, idx + 1) end

local function base64url(text)
  local out = {}
  for i = 1, #text, 3 do
    local b1, b2, b3 = string.byte(text, i, i + 2)
    local combined = ((b1 or 0) << 16) | ((b2 or 0) << 8) | (b3 or 0)
    out[#out + 1] = b64_char((combined >> 18) & 63)
    out[#out + 1] = b64_char((combined >> 12) & 63)
    if b2 ~= nil then out[#out + 1] = b64_char((combined >> 6) & 63) end
    if b3 ~= nil then out[#out + 1] = b64_char(combined & 63) end
  end
  return table.concat(out)
end

local AccountToken = {}

---@param raw any
---@return string?
function AccountToken.encode(raw)
  if raw == nil then return nil end
  local text = tostring(raw)
  if #text == 0 then return nil end
  if #text <= ACCOUNT_MAX_BYTES and text:match(ACCOUNT_SAFE_PATTERN) ~= nil
    and text:sub(1, #ACCOUNT_PREFIX) ~= ACCOUNT_PREFIX
  then
    return text
  end
  local encoded = ACCOUNT_PREFIX .. base64url(text)
  return #encoded <= ACCOUNT_MAX_BYTES and encoded or nil
end

return { Config = Config, AccountToken = AccountToken, freeze = freeze }
