local Kernel = require("common.arena_rules.api")
local F, MAX_TIERS = Kernel.Formulas, Kernel.Config.ATTRIBUTES.SPEED.MAX_BASE_TIERS

local function check(fn, rows)
  for _, row in ipairs(rows) do
    assert.are.equal(row[1], fn(table.unpack(row, 2, row.n or #row)))
  end
end

local SUITES = {
  { "蛇身节数按 floor(Score / 10) 换算并覆盖进位边界", F.segmentsFromScore,
    { { 0, 0 }, { 0, 9 }, { 1, 10 }, { 1, 19 }, { 2, 20 }, { 100, 1000 } } },
  { "蛇身节数在 512 节封顶：5129 分刚好满 512 节，5119 分只有 511 节，超限积分不再加节", F.segmentsFromScore,
    { { 512, 5129 }, { 512, 5120 }, { 511, 5119 }, { 512, 5128 }, { 512, 5130 }, { 512, 6000 }, { 512, 1000000 } } },
  { "活体积分夹紧到 0 ~ 5129：上限与上限-1 原样保留，超限与负值被夹到边界", F.clampLiveScore, {
    { 5129, 5129 }, { 5128, 5128 }, { 5119, 5119 }, { 10, 10 }, { 5129, 5130 }, { 5129, 6000 },
    { 5129, 5129.9 }, { 5129, 1000000 }, { 0, 0 }, { 0, -1 }, { 0, 0 / 0 }, { 0, nil, n = 2 },
  } },
  { "活体积分上限 5129 恰对应协议蛇身槽位上限 512 节",
    function(s) return F.segmentsFromScore(F.clampLiveScore(s)) end, { { 512, 6000 }, { 512, 5129 }, { 511, 5119 } } },
  { "初始积分基线为 10，永久蛇身每级额外 +10，满级为 1000", F.initialScore,
    { { 10, 0 }, { 20, 1 }, { 30, 2 }, { 1000, 99 } } },
  { "存活下限由 Score 决定：小于 10 判死，大于等于 10 存活", F.isAliveAtScore,
    { { false, 0 }, { false, 9 }, { true, 10 }, { true, 1000 } } },
  { "基础档位按永久等级与局内拾取相加并按基础上限夹取", F.effectiveBaseTier, {
    { 0, 0, 0, MAX_TIERS }, { 7, 3, 4, MAX_TIERS }, { 30, 15, 25, MAX_TIERS },
    { 30, 30, 5, MAX_TIERS }, { 0, -3, 0, MAX_TIERS }, { 0, 0, -2, MAX_TIERS },
  } },
  { "复活等待按 clamp(8 + 会话复活次数 * 2 - 减时卡 * 5, 1, 60) 计算", F.reviveWaitSeconds, {
    { 8, 0, 0 }, { 10, 1, 0 }, { 56, 24, 0 }, { 60, 26, 0 }, { 60, 27, 0 },
    { 3, 0, 1 }, { 1, 0, 2 }, { 1, 0, 12 }, { 13, 5, 1 }, { 18, 10, 2 },
  } },
  { "复活等待 tick 换算为整数拍", F.reviveWaitTicks,
    { { 240, 0, 0 }, { 300, 1, 0 }, { 30, 0, 12 }, { 1800, 30, 0 }, { 1800, 26, 0 }, { 1800, 27, 0 } },
    function() assert.are.equal("integer", math.type(F.reviveWaitTicks(0, 12))) end },
  { "移动速度按永久与局内共用 30 档上限换算，并支持 SpeedBoots 突破", {
    { F.effectiveSpeedPercent, {
      { 100, -3, 0, false }, { 100, 0, 0, false }, { 170, 3, 4, false }, { 400, 10, 20, false },
      { 400, 15, 25, false }, { 400, 30, 5, false }, { 500, 10, 20, true }, { 500, 30, 0, true },
    } },
    { F.effectiveSpeedMps, {
      { 10, -3, 0, false, false, false }, { 10, 0, 0, false, false, false },
      { 17, 3, 4, false, false, false }, { 40, 10, 20, false, false, false }, { 50, 30, 0, true, false, false },
    } },
  } },
  { "敌方 MudSwamp 锁速 5 m/s 且优先级高于 SpeedBoots，GoldenBell 免疫", F.effectiveSpeedMps, {
    { 5, 0, 0, false, true, false }, { 5, 30, 0, true, true, false },
    { 50, 30, 0, true, true, true }, { 50, 30, 0, true, false, false },
  } },
  { "体型与跟随间距按永久与局内共用上限换算，并支持 Giantize 突破", {
    { F.effectiveSizePercent, {
      { 100, 0, 0, false }, { 170, 3, 4, false }, { 400, 10, 20, false }, { 400, 15, 25, false }, { 500, 30, 0, true },
    } },
    { F.effectiveDiameterM, {
      { 1.0, 0, 0, false }, { 1.7, 3, 4, false }, { 4.0, 10, 20, false },
      { 4.0, 30, 10, false }, { 5.0, 30, 0, true }, { 1.0, -2, 0, false },
    } },
    { F.effectiveFollowSpacingM, {
      { 1.0, 0, 0, false }, { 1.7, 3, 4, false }, { 4.0, 10, 20, false }, { 5.0, 30, 0, true }, { 1.0, 0, -2, false },
    } },
  } },
  { "吸收半径按永久与局内共用 30 档上限换算，并支持 Vacuum 突破", F.effectiveMagnetRadiusM, {
    { 0, 0, 0, false }, { 3.5, 3, 4, false }, { 15.0, 10, 20, false }, { 15.0, 10, 25, false },
    { 15.0, 30, 5, false }, { 10.0, 0, 0, true }, { 25.0, 30, 0, true }, { 25.0, 30, 30, true }, { 0, -3, 0, false },
  } },
  { "吸附速度取 max(30 m/s, 当前蛇速 + 20 m/s)", F.absorptionSpeedMps,
    { { 30, 0 }, { 30, 5 }, { 30, 10 }, { 40, 20 }, { 70, 50 } } },
  { "阵亡蛇身 Food10 掉落按本局成长加基础节扣除永久蛇身等级，并保底 1 个", F.deathFood10DropCount,
    { { 1, 1, 0 }, { 5, 5, 0 }, { 1, 21, 20 }, { 1, 9, 20 }, { 2, 22, 20 }, { 2, 3, 1 }, { 5, 5, -2 }, { 1, 0, 0 } },
    function() assert.are.equal("integer", math.type(F.deathFood10DropCount(4, 1))) end },
  { "局内属性道具掉落按 min(5, floor(n * 0.5)) 折损", F.statPickupDropCount,
    { { 0, 0 }, { 0, 1 }, { 1, 2 }, { 1, 3 }, { 2, 4 }, { 4, 9 }, { 5, 10 }, { 5, 11 }, { 5, 30 }, { 0, -3 } },
    function() assert.are.equal("integer", math.type(F.statPickupDropCount(4))) end },
}

describe("common.arena_rules 公开门面：Formulas 共享纯公式", function()
  for _, suite in ipairs(SUITES) do
    it(suite[1], function()
      if type(suite[2]) == "function" then
        check(suite[2], suite[3])
        if suite[4] ~= nil then
          suite[4]()
        end
      else
        for _, blk in ipairs(suite[2]) do
          check(blk[1], blk[2])
        end
      end
    end)
  end
end)
