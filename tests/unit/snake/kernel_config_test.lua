local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol

local SKILL_IDS = {
  "InkBomb",
  "FireRing",
  "MudSwamp",
  "AutoTurret",
  "Scalpel",
  "GoldenBell",
  "Vacuum",
  "SpeedBoots",
  "Giantize",
  "DisguiseMine",
}

describe("common.arena_rules 公开门面：Config 只读与基础战场配置", function()
  it("Config 对外只读：顶层与嵌套表写入被拒绝且原值不变", function()
    assert.are.equal(30, Kernel.Config.TICK_RATE)
    assert.are.equal("Snake_GM", Kernel.Config.EVENTS.GM)

    local ok, err = pcall(function()
      Kernel.Config.TICK_RATE = 60
    end)
    assert.is_false(ok)
    assert.is_truthy(tostring(err):find("只读", 1, true))
    assert.are.equal(30, Kernel.Config.TICK_RATE)

    local nestedOk, nestedErr = pcall(function()
      Kernel.Config.EVENTS.GM = "Other_Event"
    end)
    assert.is_false(nestedOk)
    assert.is_truthy(tostring(nestedErr):find("只读", 1, true))
    assert.are.equal("Snake_GM", Kernel.Config.EVENTS.GM)

    local metaOk = pcall(function()
      setmetatable(Kernel.Config, {})
    end)
    assert.is_false(metaOk)
  end)

  it("Config 的 pairs 迭代 state 不泄漏底表引用且不可篡改", function()
    local pairs_ok, iter_fn, state, first_key = pcall(pairs, Kernel.Config.EVENTS)
    assert.is_true(pairs_ok)
    assert.is_function(iter_fn)
    assert.is_nil(state)

    local key, value = iter_fn(nil, first_key)
    assert.are.equal("GM", key)
    assert.are.equal("Snake_GM", value)

    local write_ok = pcall(function()
      state.GM = "Hacked"
    end)
    assert.is_false(write_ok)
    assert.are.equal("Snake_GM", Kernel.Config.EVENTS.GM)

    local count = 0
    for key_name, item in pairs(Kernel.Config.SCORE) do
      count = count + 1
      assert.is_truthy(type(key_name) == "string")
      assert.is_number(item)
    end
    assert.are.equal(5, count)
  end)

  it("Arena / 战场尺寸为 200 m × 200 m", function()
    assert.are.equal(200, Kernel.Config.ARENA.WIDTH_M)
    assert.are.equal(200, Kernel.Config.ARENA.HEIGHT_M)
  end)

  it("蛇体基础运动、尺寸、出生保护与相机参数符合 v1.00", function()
    assert.are.equal(12, Kernel.Config.PALETTE.COLOR_COUNT)
    assert.are.equal(10, Kernel.Config.SPAWN.BOUNDARY_MARGIN_M)
    assert.are.equal(5, Kernel.Config.SPAWN.SNAKE_CLEARANCE_M)
    assert.are.equal(3, Kernel.Config.SPAWN.PROTECTION_S)
    assert.are.equal(1.0, Kernel.Config.SNAKE.BASE_DIAMETER_M)
    assert.are.equal(0.5, Kernel.Config.SNAKE.BASE_COLLISION_RADIUS_M)
    assert.are.equal(1.0, Kernel.Config.SNAKE.BASE_FOLLOW_SPACING_M)
    assert.are.equal(10, Kernel.Config.MOVEMENT.BASE_SPEED_MPS)
    assert.are.equal(360, Kernel.Config.MOVEMENT.TURN_RATE_DEG_PER_S)
    assert.are.equal(55, Kernel.Config.CAMERA.PITCH_DEG)
  end)

  it("Score / 积分与 Food / 食物分值符合 v1.00", function()
    assert.are.equal(10, Kernel.Config.SCORE.INITIAL)
    assert.are.equal(10, Kernel.Config.SCORE.PER_SEGMENT)
    assert.are.equal(10, Kernel.Config.SCORE.MIN_ALIVE)
    assert.are.equal(1, Kernel.Config.FOOD.Food1.SCORE)
    assert.are.equal(3, Kernel.Config.FOOD.Food3.SCORE)
    assert.are.equal(5, Kernel.Config.FOOD.Food5.SCORE)
    assert.are.equal(10, Kernel.Config.FOOD.Food10.SCORE)
  end)

  it("蛇身槽位上限 512 节与活体积分上限 5129 分同源，协议槽位上限与规则配置一致", function()
    -- 协议蛇身槽位上限：一条蛇最多 512 节。
    assert.are.equal(512, Kernel.Config.SCORE.MAX_SEGMENTS)
    assert.are.equal(512, Protocol.LIMITS.MAX_SEGMENTS)
    -- 活体积分上限：512 节 × 10 分 + 最多 9 分未满一节余数 = 5129 分。
    assert.are.equal(5129, Kernel.Config.SCORE.MAX_LIVE_SCORE)
  end)

  it("PermanentUpgrade 售价、限购与满级效果符合 v1.00", function()
    local body = Kernel.Config.PERMANENT_UPGRADES.SNAKE_BODY
    assert.are.equal(5, body.PRICE_GOLD_BEANS)
    assert.are.equal(99, body.MAX_LEVELS)
    assert.are.equal(1, body.SEGMENTS_PER_LEVEL)
    assert.are.equal(10, body.SCORE_PER_LEVEL)
    assert.are.equal(100, body.MAX_INITIAL_SEGMENTS)
    assert.are.equal(1000, body.MAX_INITIAL_SCORE)

    local speed = Kernel.Config.PERMANENT_UPGRADES.SPEED
    assert.are.equal(15, speed.PRICE_GOLD_BEANS)
    assert.are.equal(30, speed.MAX_LEVELS)
    assert.are.equal("SPEED", speed.ATTRIBUTE)
    assert.are.equal(1, speed.TIERS_PER_LEVEL)

    local size = Kernel.Config.PERMANENT_UPGRADES.SIZE
    assert.are.equal(10, size.PRICE_GOLD_BEANS)
    assert.are.equal(30, size.MAX_LEVELS)
    assert.are.equal("SIZE", size.ATTRIBUTE)
    assert.are.equal(1, size.TIERS_PER_LEVEL)

    local magnet = Kernel.Config.PERMANENT_UPGRADES.MAGNET
    assert.are.equal(20, magnet.PRICE_GOLD_BEANS)
    assert.are.equal(30, magnet.MAX_LEVELS)
    assert.are.equal("MAGNET", magnet.ATTRIBUTE)
    assert.are.equal(1, magnet.TIERS_PER_LEVEL)

    local timeCard = Kernel.Config.PERMANENT_UPGRADES.REVIVE_TIME_CARD
    assert.are.equal(5, timeCard.PRICE_GOLD_BEANS)
    assert.are.equal(12, timeCard.MAX_LEVELS)
    assert.are.equal(5, timeCard.WAIT_REDUCTION_S_PER_LEVEL)
    assert.are.equal(60, timeCard.MAX_WAIT_REDUCTION_S)
  end)

  it("三层属性档位、基础上限与临时突破上限符合 v1.00", function()
    local speed = Kernel.Config.ATTRIBUTES.SPEED
    assert.are.equal(100, speed.BASE_PERCENT)
    assert.are.equal(10, speed.BASE_MPS)
    assert.are.equal(10, speed.PERCENT_PER_TIER)
    assert.are.equal(1, speed.MPS_PER_TIER)
    assert.are.equal(30, speed.MAX_BASE_TIERS)
    assert.are.equal(400, speed.BASE_CAP_PERCENT)
    assert.are.equal(40, speed.BASE_CAP_MPS)
    assert.are.equal(500, speed.TEMP_MAX_PERCENT)
    assert.are.equal(50, speed.TEMP_MAX_MPS)

    local size = Kernel.Config.ATTRIBUTES.SIZE
    assert.are.equal(100, size.BASE_PERCENT)
    assert.are.equal(10, size.PERCENT_PER_TIER)
    assert.are.equal(30, size.MAX_BASE_TIERS)
    assert.are.equal(400, size.BASE_CAP_PERCENT)
    assert.are.equal(4.0, size.BASE_CAP_DIAMETER_M)
    assert.are.equal(4.0, size.BASE_CAP_FOLLOW_SPACING_M)
    assert.are.equal(500, size.TEMP_MAX_PERCENT)
    assert.are.equal(5.0, size.TEMP_MAX_DIAMETER_M)
    assert.are.equal(5.0, size.TEMP_MAX_FOLLOW_SPACING_M)

    local magnet = Kernel.Config.ATTRIBUTES.MAGNET
    assert.are.equal(0, magnet.BASE_RADIUS_M)
    assert.are.equal(0.5, magnet.RADIUS_PER_TIER_M)
    assert.are.equal(30, magnet.MAX_BASE_TIERS)
    assert.are.equal(15.0, magnet.BASE_CAP_RADIUS_M)
    assert.are.equal(25.0, magnet.TEMP_MAX_RADIUS_M)

    assert.are.equal("SPEED", Kernel.Config.STAT_PICKUPS.SpeedPickup.ATTRIBUTE)
    assert.are.equal(1, Kernel.Config.STAT_PICKUPS.SpeedPickup.TIER_GAIN)
    assert.are.equal("SIZE", Kernel.Config.STAT_PICKUPS.SizePickup.ATTRIBUTE)
    assert.are.equal(1, Kernel.Config.STAT_PICKUPS.SizePickup.TIER_GAIN)
    assert.are.equal("MAGNET", Kernel.Config.STAT_PICKUPS.MagnetPickup.ATTRIBUTE)
    assert.are.equal(1, Kernel.Config.STAT_PICKUPS.MagnetPickup.TIER_GAIN)
  end)

  it("属性优先级与敌方 MudSwamp 覆写符合 v1.00", function()
    local priority = Kernel.Config.ATTRIBUTE_PRIORITY
    assert.are.equal(3, #priority.SPEED)
    assert.are.equal("ENEMY_MUD_SWAMP", priority.SPEED[1])
    assert.are.equal("SPEED_BOOTS", priority.SPEED[2])
    assert.are.equal("BASE", priority.SPEED[3])
    assert.are.equal(2, #priority.SIZE)
    assert.are.equal("GIANTIZE", priority.SIZE[1])
    assert.are.equal("BASE", priority.SIZE[2])
    assert.are.equal(2, #priority.MAGNET)
    assert.are.equal("VACUUM", priority.MAGNET[1])
    assert.are.equal("BASE", priority.MAGNET[2])

    local mudSwamp = Kernel.Config.SPECIAL_OVERRIDES.ENEMY_MUD_SWAMP
    assert.are.equal(5, mudSwamp.SPEED_MPS)
    assert.is_false(mudSwamp.AFFECTS_OWNER)
    assert.is_true(mudSwamp.IMMUNE_DURING_GOLDEN_BELL)
  end)

  it("NaturalSpawnPool 刷新速率、上限、边界与权重表符合 v1.00", function()
    local pool = Kernel.Config.NATURAL_SPAWN_POOL
    assert.are.equal(5, pool.RATE_PER_S)
    assert.are.equal(100, pool.MAX_COUNT)
    assert.are.equal(3, pool.BOUNDARY_MARGIN_M)
    assert.are.equal(1000, pool.TOTAL_WEIGHT)
    assert.is_false(pool.ITEM_EXPIRES)

    local weights = pool.WEIGHTS
    assert.are.equal(350, weights.Food1)
    assert.are.equal(200, weights.Food3)
    assert.are.equal(100, weights.Food5)
    assert.are.equal(50, weights.SpeedPickup)
    assert.are.equal(50, weights.SizePickup)
    assert.are.equal(50, weights.MagnetPickup)
    for _, skillId in ipairs(SKILL_IDS) do
      assert.are.equal(20, weights[skillId], skillId)
    end
    assert.are.equal(0, weights.Food10)

    local total = 0
    for _, weight in pairs(pool.WEIGHTS) do
      total = total + weight
    end
    assert.are.equal(1000, total)
  end)

  it("DropPool 上限、存活时长与阵亡掉落参数符合 v1.00", function()
    local pool = Kernel.Config.DROP_POOL
    assert.are.equal(300, pool.SOFT_CAP)
    assert.are.equal(60, pool.ITEM_LIFETIME_S)
    assert.is_true(pool.EVICT_OLDEST)
    assert.are.equal(1, pool.SEGMENT_FOOD10_COUNT_PER_SEGMENT)
    assert.are.equal(1, pool.MIN_SEGMENT_FOOD10_DROPS)
    assert.are.equal(0.5, pool.STAT_PICKUP_DROP_RATIO)
    assert.are.equal(5, pool.STAT_PICKUP_DROP_CAP_PER_TYPE)
    assert.are.equal(1, pool.HELD_SKILL_DROP_COUNT)
    assert.are.equal(2.0, pool.STAT_PICKUP_SCATTER_RADIUS_M)
  end)

  it("吸附半圆与吸附速度基础参数符合 v1.00", function()
    local absorption = Kernel.Config.ABSORPTION
    assert.are.equal(180, absorption.FORWARD_ARC_DEG)
    assert.are.equal(30, absorption.MIN_SPEED_MPS)
    assert.are.equal(20, absorption.SPEED_BONUS_MPS)
  end)

  it("10 种 SkillPickup 的几何、时长与 Buff 数值符合 v1.00", function()
    local skills = Kernel.Config.SKILLS

    assert.are.equal(20, skills.InkBomb.CAST_DISTANCE_M)
    assert.are.equal(0.6, skills.InkBomb.FLIGHT_S)
    assert.are.equal(5, skills.InkBomb.RADIUS_M)

    assert.are.equal(5, skills.FireRing.RADIUS_M)
    assert.are.equal(0.3, skills.FireRing.EXPAND_EFFECT_DURATION_S)

    assert.are.equal(10, skills.MudSwamp.CAST_DISTANCE_M)
    assert.are.equal(0.4, skills.MudSwamp.LANDING_S)
    assert.are.equal(10, skills.MudSwamp.RADIUS_M)
    assert.are.equal(30, skills.MudSwamp.DURATION_S)

    assert.are.equal(30, skills.AutoTurret.DURATION_S)
    assert.are.equal(10, skills.AutoTurret.ATTACK_RADIUS_M)
    assert.are.equal(0.25, skills.AutoTurret.ATTACK_INTERVAL_S)
    assert.are.equal(3, skills.AutoTurret.MAX_ACTIVE_COUNT)
    assert.are.equal(10, skills.AutoTurret.SCORE_DAMAGE)
    assert.are.equal(1, skills.AutoTurret.DROP_FOOD10_COUNT)
    assert.are.equal(1.0, skills.AutoTurret.VICTIM_PICKUP_COOLDOWN_S)

    assert.are.equal(10, skills.Scalpel.LENGTH_M)
    assert.are.equal(2.0, skills.Scalpel.WIDTH_M)
    assert.are.equal(1.0, skills.Scalpel.HALF_WIDTH_M)
    assert.are.equal(0.3, skills.Scalpel.SLASH_EFFECT_DURATION_S)

    assert.are.equal(2, skills.DisguiseMine.PLACE_BEHIND_M)
    assert.are.equal(60, skills.DisguiseMine.DURATION_S)
    assert.are.equal(5, skills.DisguiseMine.MAX_ACTIVE_COUNT)
    assert.are.equal("Food5", skills.DisguiseMine.DISGUISE_AS)

    assert.are.equal(10, skills.GoldenBell.DURATION_S)

    assert.are.equal(30, skills.Vacuum.DURATION_S)
    assert.are.equal(10.0, skills.Vacuum.MAGNET_RADIUS_BONUS_M)
    assert.are.equal("MAGNET", skills.Vacuum.ATTRIBUTE)

    assert.are.equal(30, skills.SpeedBoots.DURATION_S)
    assert.are.equal(100, skills.SpeedBoots.SPEED_PERCENT_BONUS)
    assert.are.equal(10, skills.SpeedBoots.SPEED_MPS_BONUS)
    assert.are.equal("SPEED", skills.SpeedBoots.ATTRIBUTE)

    assert.are.equal(30, skills.Giantize.DURATION_S)
    assert.are.equal(100, skills.Giantize.SIZE_PERCENT_BONUS)
    assert.are.equal(1.0, skills.Giantize.DIAMETER_BONUS_M)
    assert.are.equal(1.0, skills.Giantize.FOLLOW_SPACING_BONUS_M)
    assert.are.equal("SIZE", skills.Giantize.ATTRIBUTE)
  end)

  it("复活等待参数与复活方式价格符合 v1.00", function()
    local revive = Kernel.Config.REVIVE
    assert.are.equal(8, revive.WAIT_BASE_S)
    assert.are.equal(2, revive.WAIT_PER_SESSION_REVIVE_S)
    assert.are.equal(5, revive.WAIT_REDUCTION_PER_CARD_S)
    assert.are.equal(1, revive.WAIT_MIN_S)
    assert.are.equal(60, revive.WAIT_MAX_S)
    assert.are.equal(100, revive.PARADISE_COIN_REVIVE_PRICE)
    assert.are.equal(5, revive.KEEP_REVIVE_PRICE_GOLD_BEANS)
  end)

  it("NPC 六档目标数量符合 v1.00，且只读数组可经门面遍历", function()
    local tiers = Kernel.Config.NPC.TIERS
    assert.are.equal(6, #tiers)
    local expected = {
      { 1, 49, 50 },
      { 50, 59, 40 },
      { 60, 69, 30 },
      { 70, 79, 20 },
      { 80, 89, 10 },
      { 90, math.huge, 0 },
    }
    for index, row in ipairs(expected) do
      assert.are.equal(row[1], tiers[index].MIN_REAL_PLAYERS)
      assert.are.equal(row[2], tiers[index].MAX_REAL_PLAYERS)
      assert.are.equal(row[3], tiers[index].TARGET_COUNT)
    end

    local mutationOk = pcall(function()
      tiers[1].TARGET_COUNT = 0
    end)
    assert.is_false(mutationOk)
    assert.are.equal(50, tiers[1].TARGET_COUNT)
  end)

  it("NPC AI 决策频次、边界规避与技能检测参数符合 v1.00", function()
    local ai = Kernel.Config.NPC.AI
    assert.are.equal(0.25, ai.DECISION_INTERVAL_S)
    assert.are.equal(5, ai.BOUNDARY_AVOID_DISTANCE_M)
    assert.are.equal(15, ai.INK_BOMB_MIN_RANGE_M)
    assert.are.equal(25, ai.INK_BOMB_MAX_RANGE_M)
    assert.are.equal(30, ai.INK_BOMB_HALF_ANGLE_DEG)
    assert.are.equal(5, ai.MUD_SWAMP_MIN_RANGE_M)
    assert.are.equal(15, ai.MUD_SWAMP_MAX_RANGE_M)
    assert.are.equal(45, ai.MUD_SWAMP_HALF_ANGLE_DEG)
    assert.are.equal(5, ai.FIRE_RING_DETECT_RADIUS_M)
    assert.are.equal(10, ai.SCALPEL_DETECT_LENGTH_M)
    assert.are.equal(2.0, ai.SCALPEL_DETECT_WIDTH_M)
  end)
end)
