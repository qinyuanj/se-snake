local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local H = require("tests.support.arena_test_helpers")

local Config = Kernel.Config

local SKILL_SPECS = {
  { "InkBomb", { CAST_DISTANCE_M = 20, FLIGHT_S = 0.6, RADIUS_M = 5 } },
  { "FireRing", { RADIUS_M = 5, EXPAND_EFFECT_DURATION_S = 0.3 } },
  { "MudSwamp", { CAST_DISTANCE_M = 10, LANDING_S = 0.4, RADIUS_M = 10, DURATION_S = 30 } },
  { "AutoTurret", {
    DURATION_S = 30, ATTACK_RADIUS_M = 10, ATTACK_INTERVAL_S = 0.25, MAX_ACTIVE_COUNT = 3,
    SCORE_DAMAGE = 10, DROP_FOOD10_COUNT = 1, VICTIM_PICKUP_COOLDOWN_S = 1.0,
  } },
  { "Scalpel", { LENGTH_M = 10, WIDTH_M = 2.0, HALF_WIDTH_M = 1.0, SLASH_EFFECT_DURATION_S = 0.3 } },
  { "DisguiseMine", { PLACE_BEHIND_M = 2, DURATION_S = 60, MAX_ACTIVE_COUNT = 5, DISGUISE_AS = "Food5" } },
  { "GoldenBell", { DURATION_S = 10 } },
  { "Vacuum", { DURATION_S = 30, MAGNET_RADIUS_BONUS_M = 10.0, ATTRIBUTE = "MAGNET" } },
  { "SpeedBoots", { DURATION_S = 30, SPEED_PERCENT_BONUS = 100, SPEED_MPS_BONUS = 10, ATTRIBUTE = "SPEED" } },
  { "Giantize", {
    DURATION_S = 30, SIZE_PERCENT_BONUS = 100,
    DIAMETER_BONUS_M = 1.0, FOLLOW_SPACING_BONUS_M = 1.0, ATTRIBUTE = "SIZE",
  } },
}

local FIELD_GROUPS = {
  { "Arena / 战场尺寸为 200 m × 200 m", Config.ARENA, { WIDTH_M = 200, HEIGHT_M = 200 } },
  { "蛇体基础运动、尺寸、出生保护与相机参数符合 v1.00", Config, {
    PALETTE = { COLOR_COUNT = 12 }, CAMERA = { PITCH_DEG = 55 },
    SPAWN = { BOUNDARY_MARGIN_M = 10, SNAKE_CLEARANCE_M = 5, PROTECTION_S = 3 },
    SNAKE = { BASE_DIAMETER_M = 1.0, BASE_COLLISION_RADIUS_M = 0.5, BASE_FOLLOW_SPACING_M = 1.0 },
    MOVEMENT = { BASE_SPEED_MPS = 10, TURN_RATE_DEG_PER_S = 360 },
  } },
  { "Score / 积分与 Food / 食物分值符合 v1.00", Config, {
    SCORE = { INITIAL = 10, PER_SEGMENT = 10, MIN_ALIVE = 10 },
    FOOD = { Food1 = { SCORE = 1 }, Food3 = { SCORE = 3 }, Food5 = { SCORE = 5 }, Food10 = { SCORE = 10 } },
  } },
  { "PermanentUpgrade 售价、限购与满级效果符合 v1.00", Config.PERMANENT_UPGRADES, {
    SNAKE_BODY = {
      PRICE_GOLD_BEANS = 5, MAX_LEVELS = 99, SEGMENTS_PER_LEVEL = 1,
      SCORE_PER_LEVEL = 10, MAX_INITIAL_SEGMENTS = 100, MAX_INITIAL_SCORE = 1000,
    },
    SPEED = { PRICE_GOLD_BEANS = 15, MAX_LEVELS = 30, ATTRIBUTE = "SPEED", TIERS_PER_LEVEL = 1 },
    SIZE = { PRICE_GOLD_BEANS = 10, MAX_LEVELS = 30, ATTRIBUTE = "SIZE", TIERS_PER_LEVEL = 1 },
    MAGNET = { PRICE_GOLD_BEANS = 20, MAX_LEVELS = 30, ATTRIBUTE = "MAGNET", TIERS_PER_LEVEL = 1 },
    REVIVE_TIME_CARD = {
      PRICE_GOLD_BEANS = 5, MAX_LEVELS = 12, WAIT_REDUCTION_S_PER_LEVEL = 5, MAX_WAIT_REDUCTION_S = 60,
    },
  } },
  { "三层属性档位、基础上限与临时突破上限符合 v1.00", Config, {
    ATTRIBUTES = {
      SPEED = {
        BASE_PERCENT = 100, BASE_MPS = 10, PERCENT_PER_TIER = 10, MPS_PER_TIER = 1,
        MAX_BASE_TIERS = 30, BASE_CAP_PERCENT = 400, BASE_CAP_MPS = 40, TEMP_MAX_PERCENT = 500, TEMP_MAX_MPS = 50,
      },
      SIZE = {
        BASE_PERCENT = 100, PERCENT_PER_TIER = 10, MAX_BASE_TIERS = 30, BASE_CAP_PERCENT = 400,
        BASE_CAP_DIAMETER_M = 4.0, BASE_CAP_FOLLOW_SPACING_M = 4.0,
        TEMP_MAX_PERCENT = 500, TEMP_MAX_DIAMETER_M = 5.0, TEMP_MAX_FOLLOW_SPACING_M = 5.0,
      },
      MAGNET = {
        BASE_RADIUS_M = 0, RADIUS_PER_TIER_M = 0.5, MAX_BASE_TIERS = 30,
        BASE_CAP_RADIUS_M = 15.0, TEMP_MAX_RADIUS_M = 25.0,
      },
    },
    STAT_PICKUPS = {
      SpeedPickup = { ATTRIBUTE = "SPEED", TIER_GAIN = 1 },
      SizePickup = { ATTRIBUTE = "SIZE", TIER_GAIN = 1 },
      MagnetPickup = { ATTRIBUTE = "MAGNET", TIER_GAIN = 1 },
    },
  } },
  { "属性优先级与敌方 MudSwamp 覆写符合 v1.00", Config, {
    ATTRIBUTE_PRIORITY = {
      SPEED = { "ENEMY_MUD_SWAMP", "SPEED_BOOTS", "BASE" },
      SIZE = { "GIANTIZE", "BASE" }, MAGNET = { "VACUUM", "BASE" },
    },
    SPECIAL_OVERRIDES = {
      ENEMY_MUD_SWAMP = { SPEED_MPS = 5, AFFECTS_OWNER = false, IMMUNE_DURING_GOLDEN_BELL = true },
    },
  } },
  { "DropPool 上限、存活时长与阵亡掉落参数符合 v1.00", Config.DROP_POOL, {
    SOFT_CAP = 300, ITEM_LIFETIME_S = 60, EVICT_OLDEST = true,
    SEGMENT_FOOD10_COUNT_PER_SEGMENT = 1, MIN_SEGMENT_FOOD10_DROPS = 1,
    STAT_PICKUP_DROP_RATIO = 0.5, STAT_PICKUP_DROP_CAP_PER_TYPE = 5,
    HELD_SKILL_DROP_COUNT = 1, STAT_PICKUP_SCATTER_RADIUS_M = 2.0,
  } },
  { "吸附半圆与吸附速度基础参数符合 v1.00", Config.ABSORPTION,
    { FORWARD_ARC_DEG = 180, MIN_SPEED_MPS = 30, SPEED_BONUS_MPS = 20 } },
  { "复活等待参数与复活方式价格符合 v1.00", Config.REVIVE, {
    WAIT_BASE_S = 8, WAIT_PER_SESSION_REVIVE_S = 2, WAIT_REDUCTION_PER_CARD_S = 5,
    WAIT_MIN_S = 1, WAIT_MAX_S = 60, PARADISE_COIN_REVIVE_PRICE = 100, KEEP_REVIVE_PRICE_GOLD_BEANS = 5,
  } },
  { "NPC AI 决策频次、边界规避与技能检测参数符合 v1.00", Config.NPC.AI, {
    DECISION_INTERVAL_S = 0.25, BOUNDARY_AVOID_DISTANCE_M = 5,
    INK_BOMB_MIN_RANGE_M = 15, INK_BOMB_MAX_RANGE_M = 25, INK_BOMB_HALF_ANGLE_DEG = 30,
    MUD_SWAMP_MIN_RANGE_M = 5, MUD_SWAMP_MAX_RANGE_M = 15, MUD_SWAMP_HALF_ANGLE_DEG = 45,
    FIRE_RING_DETECT_RADIUS_M = 5, SCALPEL_DETECT_LENGTH_M = 10, SCALPEL_DETECT_WIDTH_M = 2.0,
  } },
}

local function check_nested(actual, expected)
  for k, v in pairs(expected) do
    if type(v) == "table" and v[1] == nil then
      check_nested(actual[k], v)
    else
      assert.are.same(v, actual[k], k)
    end
  end
end

describe("common.arena_rules 公开门面：Config 只读与基础战场配置", function()
  it("Config 对外只读：顶层与嵌套表写入被拒绝且原值不变", function()
    for _, c in ipairs({
      { target = Config, key = "TICK_RATE", val = 60, expect = 30 },
      { target = Config.EVENTS, key = "GM", val = "Other_Event", expect = "Snake_GM" },
    }) do
      assert.are.equal(c.expect, c.target[c.key])
      local ok, err = pcall(function() c.target[c.key] = c.val end)
      assert.is_false(ok)
      assert.is_truthy(tostring(err):find("只读", 1, true))
      assert.are.equal(c.expect, c.target[c.key])
    end
    assert.is_false(pcall(function() setmetatable(Config, {}) end))
  end)

  it("Config 的 pairs 迭代 state 不泄漏底表引用且不可篡改", function()
    local pairs_ok, iter_fn, state, first_key = pcall(pairs, Config.EVENTS)
    assert.is_true(pairs_ok and type(iter_fn) == "function" and state == nil)
    local key, value = iter_fn(nil, first_key)
    assert.are.equal("GM", key)
    assert.are.equal("Snake_GM", value)
    assert.is_false(pcall(function() state.GM = "Hacked" end))
    assert.are.equal("Snake_GM", Config.EVENTS.GM)
    H.assert_read_only_pairs(Config.EVENTS)
    local score_map, score_count = H.assert_read_only_pairs(Config.SCORE)
    assert.are.equal(5, score_count)
    for k, item in pairs(score_map) do
      assert.is_true(type(k) == "string" and type(item) == "number")
    end
  end)

  it("蛇身槽位上限 512 节与活体积分上限 5129 分同源，协议槽位上限与规则配置一致", function()
    assert.are.equal(512, Config.SCORE.MAX_SEGMENTS)
    assert.are.equal(512, Protocol.LIMITS.MAX_SEGMENTS)
    assert.are.equal(5129, Config.SCORE.MAX_LIVE_SCORE)
  end)

  for _, g in ipairs(FIELD_GROUPS) do
    it(g[1], function()
      check_nested(g[2], g[3])
    end)
  end

  it("NaturalSpawnPool 刷新速率、上限、边界与权重表符合 v1.00", function()
    local pool = Config.NATURAL_SPAWN_POOL
    H.assert_fields(pool, {
      RATE_PER_S = 5, MAX_COUNT = 100, BOUNDARY_MARGIN_M = 3, TOTAL_WEIGHT = 1000, ITEM_EXPIRES = false,
    })
    H.assert_fields(pool.WEIGHTS, {
      Food1 = 350, Food3 = 200, Food5 = 100, SpeedPickup = 50, SizePickup = 50, MagnetPickup = 50, Food10 = 0,
    })
    for _, spec in ipairs(SKILL_SPECS) do
      assert.are.equal(20, pool.WEIGHTS[spec[1]], spec[1])
    end
    local total = 0
    for _, w in pairs(pool.WEIGHTS) do
      total = total + w
    end
    assert.are.equal(1000, total)
  end)

  it("10 种 SkillPickup 的几何、时长与 Buff 数值符合 v1.00", function()
    for _, spec in ipairs(SKILL_SPECS) do
      H.assert_fields(Config.SKILLS[spec[1]], spec[2], spec[1])
    end
  end)

  it("NPC 六档目标数量符合 v1.00，且只读数组可经门面遍历", function()
    local tiers = Config.NPC.TIERS
    local expected = {
      { 1, 49, 50 }, { 50, 59, 40 }, { 60, 69, 30 }, { 70, 79, 20 }, { 80, 89, 10 }, { 90, math.huge, 0 },
    }
    assert.are.equal(#expected, #tiers)
    for i, row in ipairs(expected) do
      H.assert_fields(tiers[i], { MIN_REAL_PLAYERS = row[1], MAX_REAL_PLAYERS = row[2], TARGET_COUNT = row[3] })
    end
    assert.is_false(pcall(function() tiers[1].TARGET_COUNT = 0 end))
    assert.are.equal(50, tiers[1].TARGET_COUNT)
  end)
end)
