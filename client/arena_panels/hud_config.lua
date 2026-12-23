-- HUD 展示文案与官方图标映射；资源 URI 只来自 docs/design/asset-plan.md。
---@class ClientHudStatDef
---@field id string
---@field label string
---@field accent boolean

---@class ClientHudStatusDef
---@field id string
---@field kind string
---@field label string
---@field icon string?

---@class ClientHudConfig
---@field SKILL_NAMES table<string, string>
---@field SKILL_ICONS table<string, string>
---@field STAT_ROWS ClientHudStatDef[]
---@field STATUS_ROWS ClientHudStatusDef[]
local HudConfig = {}

HudConfig.SKILL_NAMES = {
  InkBomb = "墨汁炸弹",
  FireRing = "火环",
  MudSwamp = "泥巴沼泽",
  AutoTurret = "自动炮台",
  Scalpel = "手术刀",
  GoldenBell = "金钟罩",
  Vacuum = "吸尘器",
  SpeedBoots = "飞毛腿",
  Giantize = "巨大化",
  DisguiseMine = "伪装地雷",
}

HudConfig.SKILL_ICONS = {
  InkBomb = "official://image/16577",
  FireRing = "official://image/14008",
  MudSwamp = "official://image/21675",
  AutoTurret = "official://image/15178",
  Scalpel = "official://image/15803",
  GoldenBell = "official://image/14095",
  Vacuum = "official://image/14122",
  SpeedBoots = "official://image/14050",
  Giantize = "official://image/14202",
  DisguiseMine = "official://image/14107",
}

HudConfig.TITLE = "战斗 HUD"
HudConfig.SKILL_CAPTION = "头顶技能"

-- 展开 5 行常驻数值：积分、蛇身节与三项属性档位各自独立直读，热路径查表零拼接。
HudConfig.STAT_ROWS = {
  { id = "score", label = "积分", accent = false },
  { id = "segments", label = "蛇身节", accent = false },
  { id = "speed", label = "速度", accent = true },
  { id = "size", label = "体型", accent = true },
  { id = "magnet", label = "吸收", accent = true },
}

HudConfig.STATUS_ROWS = {
  {
    id = "speed_boots",
    kind = "buff",
    label = "飞毛腿",
    icon = "official://image/14050",
  },
  {
    id = "giantize",
    kind = "buff",
    label = "巨大化",
    icon = "official://image/14202",
  },
  {
    id = "vacuum",
    kind = "buff",
    label = "吸尘器",
    icon = "official://image/14122",
  },
  {
    id = "golden_bell",
    kind = "buff",
    label = "金钟罩",
    icon = "official://image/14095",
  },
  {
    id = "mud_swamp",
    kind = "debuff",
    label = "泥巴沼泽",
    icon = "official://image/21675",
  },
  {
    id = "protection",
    kind = "protection",
    label = "出生保护",
    icon = nil,
  },
}

return HudConfig
