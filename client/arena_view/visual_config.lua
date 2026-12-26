-- 客户端视觉反馈资产映射入口：资源 ID 只允许出现在此配置层，内核与协议保持零资源依赖。
local Kernel = require("common.arena_rules.api")

local TICK_RATE = Kernel.Config.TICK_RATE
local BASE_DIAMETER_M = Kernel.Config.SNAKE.BASE_DIAMETER_M
local VisualConfig = {}

VisualConfig.PALETTE = {
  { index = 1, name = "草莓红", rgb = { r = 230, g = 57, b = 70 } },
  { index = 2, name = "橘子橙", rgb = { r = 247, g = 127, b = 0 } },
  { index = 3, name = "柠檬黄", rgb = { r = 252, g = 191, b = 73 } },
  { index = 4, name = "青柠绿", rgb = { r = 138, g = 201, b = 38 } },
  { index = 5, name = "薄荷绿", rgb = { r = 42, g = 157, b = 143 } },
  { index = 6, name = "湖水青", rgb = { r = 0, g = 180, b = 216 } },
  { index = 7, name = "海盐蓝", rgb = { r = 39, g = 125, b = 161 } },
  { index = 8, name = "宝石蓝", rgb = { r = 67, g = 97, b = 238 } },
  { index = 9, name = "葡萄紫", rgb = { r = 114, g = 9, b = 183 } },
  { index = 10, name = "莓果紫红", rgb = { r = 181, g = 23, b = 158 } },
  { index = 11, name = "樱花粉", rgb = { r = 241, g = 91, b = 181 } },
  { index = 12, name = "焦糖棕", rgb = { r = 156, g = 102, b = 68 } },
}

-- 官方基础几何占位模型；缺省映射或资源不可用时的安全回退。
VisualConfig.SHAPES = {
  sphere = { mesh = "official://mesh/54402" },
  disc = { mesh = "official://mesh/90003" },
  cube = { mesh = "official://mesh/90002" },
  cylinder = { mesh = "official://mesh/90003" },
  ring = { mesh = "official://mesh/59269" },
  trail = { mesh = "official://mesh/54402" },
  line = { mesh = "official://mesh/54402" },
}

-- SE 2026-12-22 实机测量：Scale=1 时 Size 为完整包围盒尺寸（米）；tint1 为 SetRenderMeshWithDefaultSkin 的槽 1 默认色。
-- 原生染色约束（ADR-0004）：创建后只写 ModelColor1 立即生效；写 ModelColor2~4 会触发默认皮肤重载并把槽 1 重置回默认色。
VisualConfig.MESH_SPECS = {
  ["official://mesh/59274"] = {
    size = { x = 3, y = 3, z = 3 },
    skin = "official://skin/59274_0",
    pivot = "center",
    tint1 = { r = 247, g = 161, b = 161 },
  },
  ["official://mesh/54402"] = {
    size = { x = 3.02, y = 2.88, z = 3.1 },
    skin = "official://skin/54402_0",
    pivot = "center",
    tint1 = { r = 255, g = 255, b = 255 },
  },
  ["official://mesh/59269"] = {
    size = { x = 3, y = 1, z = 3 },
    skin = "official://skin/59269_0",
    pivot = "center",
    tint1 = { r = 247, g = 161, b = 161 },
  },
  ["official://mesh/90003"] = {
    size = { x = 3, y = 3, z = 3 },
    skin = "official://skin/90003_0",
    pivot = "center",
    tint1 = { r = 255, g = 149, b = 160 },
  },
  ["official://mesh/90002"] = {
    size = { x = 3, y = 3, z = 3 },
    skin = "official://skin/90002_0",
    pivot = "center",
    tint1 = { r = 246, g = 161, b = 161 },
  },
  ["official://mesh/55702"] = {
    size = { x = 1, y = 1, z = 1 },
    skin = "official://skin/55702_0",
    pivot = "bottom",
    tint1 = { r = 251, g = 52, b = 26 },
  },
  ["official://mesh/58178"] = {
    size = { x = 10, y = 3.5, z = 10 },
    skin = "official://skin/58178_0",
    pivot = "bottom",
    tint1 = { r = 229, g = 119, b = 169 },
  },
  ["official://mesh/58149"] = {
    size = { x = 6.5, y = 3.5, z = 6.5 },
    skin = "official://skin/58149_0",
    pivot = "bottom",
    tint1 = { r = 100, g = 62, b = 48 },
  },
  ["official://mesh/58068"] = {
    size = { x = 1.5, y = 1.54, z = 1.5 },
    skin = "official://skin/58068_0",
    pivot = "bottom",
    tint1 = { r = 166, g = 236, b = 255 },
  },
  ["official://mesh/400808"] = {
    size = { x = 2, y = 2, z = 2 },
    skin = "official://skin/400808_0",
    pivot = "bottom",
    tint1 = { r = 229, g = 10, b = 32 },
  },
  ["official://mesh/57287"] = {
    size = { x = 2.5, y = 4, z = 4 },
    skin = "official://skin/57287_0",
    pivot = "bottom",
    tint1 = { r = 210, g = 170, b = 123 },
  },
  ["official://mesh/58038"] = {
    size = { x = 1.5, y = 3, z = 2 },
    skin = "official://skin/58038_0",
    pivot = "bottom",
    tint1 = { r = 235, g = 152, b = 152 },
  },
  ["official://mesh/50299"] = {
    size = { x = 2, y = 3.5, z = 2 },
    skin = "official://skin/50299_0",
    pivot = "bottom",
    tint1 = { r = 255, g = 225, b = 148 },
  },
  ["official://mesh/7000250"] = {
    size = { x = 1, y = 3.5, z = 1 },
    skin = "official://skin/7000250_0",
    pivot = "bottom",
    tint1 = { r = 220, g = 183, b = 135 },
  },
  ["official://mesh/400807"] = {
    size = { x = 1.88, y = 1.42, z = 1.08 },
    skin = "official://skin/400807_0",
    pivot = "bottom",
    tint1 = { r = 116, g = 142, b = 213 },
  },
  ["official://mesh/400895"] = {
    size = { x = 1.2, y = 1.8, z = 1.2 },
    skin = "official://skin/400895_0",
    pivot = "bottom",
    tint1 = { r = 234, g = 149, b = 238 },
  },
}

VisualConfig.FALLBACK_COLOR = { r = 255, g = 255, b = 255 }
VisualConfig.FALLBACK_ICON = "official://image/11084"

-- 逻辑外观到资源 ID 的可配置映射；缺项由 Appearance 回退到基础几何。
VisualConfig.MODELS = {
  SnakeHead = "official://mesh/59274",
  SnakeSegment = "official://mesh/59274",
  Food1 = "official://mesh/55702",
  Food3 = "official://mesh/58178",
  Food5 = "official://mesh/58149",
  Food10 = "official://mesh/58068",
  SpeedPickup = "official://mesh/59274",
  SizePickup = "official://mesh/59274",
  MagnetPickup = "official://mesh/59274",
  InkBomb = "official://mesh/400808",
  AutoTurret = "official://mesh/57287",
  Scalpel = "official://mesh/58038",
  GoldenBell = "official://mesh/50299",
  Vacuum = "official://mesh/7000250",
  SpeedBoots = "official://mesh/400807",
  Giantize = "official://mesh/400895",
  GoldenBellShield = "official://mesh/59274",
  SpawnProtection = "official://mesh/59274",
}

VisualConfig.EFFECTS = {
  InkBombWarning = "official://effect/7188",
  InkBombExplosion = "official://effect/1530",
  FireRing = "official://effect/1290",
  MudSwampLanding = "official://effect/325",
  MudSwampPool = "official://effect/4150",
  AutoTurret = "official://effect/5219",
  ScalpelSlash = "official://effect/2276",
  GoldenBellShield = "official://effect/713",
  SpawnProtection = "official://effect/3290",
  DisguiseMine = "official://effect/326",
}

VisualConfig.AUDIO = {
  InkBombExplosion = "official://audio/10745",
  FireRing = "official://audio/4881",
  MudSwamp = "official://audio/10739",
  MudSwampLanding = "official://audio/10739",
  AutoTurretAttack = "official://audio/5128",
  ScalpelSlash = "official://audio/10740",
  GoldenBellShield = "official://audio/10741",
  DisguiseMine = "official://audio/5078",
}

VisualConfig.ICONS = {
  InkBomb = "official://image/16577",
  InkBombWarning = "official://image/16577",
  InkBombProjectile = "official://image/16577",
  InkBombExplosion = "official://image/16577",
  FireRing = "official://image/14008",
  MudSwamp = "official://image/21675",
  MudSwampLanding = "official://image/21675",
  MudSwampPool = "official://image/21675",
  Scalpel = "official://image/15803",
  ScalpelSlash = "official://image/15803",
  GoldenBell = "official://image/14095",
  GoldenBellShield = "official://image/14095",
  DisguiseMine = "official://image/14107",
}

VisualConfig.APPEARANCE = {
  SnakeHead = {
    shape = "sphere",
    diameter_m = 1.0,
    center_height_m = 0.5,
    ground_m = 0,
    alpha = 1,
    tint_color = true,
    material_key = "solid",
  },
  SnakeSegment = {
    shape = "sphere",
    diameter_m = 1.0,
    center_height_m = 0.5,
    ground_m = 0,
    alpha = 0.42,
    tint_color = true,
    material_key = "jelly",
  },
  Food1 = {
    shape = "sphere",
    diameter_m = BASE_DIAMETER_M,
    center_height_m = BASE_DIAMETER_M / 2,
    ground_m = 0,
    color = { r = 240, g = 96, b = 96 },
    alpha = 1,
  },
  Food3 = {
    shape = "sphere",
    diameter_m = BASE_DIAMETER_M,
    center_height_m = BASE_DIAMETER_M / 2,
    ground_m = 0,
    color = { r = 250, g = 170, b = 80 },
    alpha = 1,
  },
  Food5 = {
    shape = "sphere",
    diameter_m = BASE_DIAMETER_M,
    center_height_m = BASE_DIAMETER_M / 2,
    ground_m = 0,
    color = { r = 180, g = 130, b = 70 },
    alpha = 1,
    material_key = "solid",
  },
  Food10 = {
    shape = "sphere",
    diameter_m = BASE_DIAMETER_M,
    center_height_m = BASE_DIAMETER_M / 2,
    ground_m = 0,
    color = { r = 255, g = 215, b = 90 },
    alpha = 1,
  },
  SpeedPickup = {
    shape = "sphere",
    diameter_m = 1.0,
    center_height_m = 0.5,
    color = { r = 58, g = 154, b = 255 },
    alpha = 1,
    tint_color = true,
  },
  SizePickup = {
    shape = "sphere",
    diameter_m = 1.0,
    center_height_m = 0.5,
    color = { r = 80, g = 200, b = 120 },
    alpha = 1,
    tint_color = true,
  },
  MagnetPickup = {
    shape = "sphere",
    diameter_m = 1.0,
    center_height_m = 0.5,
    color = { r = 170, g = 120, b = 255 },
    alpha = 1,
    tint_color = true,
  },
  InkBomb = {
    shape = "sphere",
    diameter_m = 0.8,
    center_height_m = 0.4,
    color = { r = 35, g = 35, b = 48 },
    alpha = 1,
  },
  MudSwamp = {
    shape = "sphere",
    diameter_m = 0.8,
    center_height_m = 0.4,
    color = { r = 92, g = 64, b = 42 },
    alpha = 1,
    tint_color = true,
  },
  Scalpel = {
    shape = "sphere",
    diameter_m = 0.8,
    center_height_m = 0.4,
    color = { r = 220, g = 244, b = 255 },
    alpha = 1,
  },
  GoldenBell = {
    shape = "sphere",
    diameter_m = 0.8,
    center_height_m = 0.4,
    color = { r = 255, g = 205, b = 76 },
    alpha = 1,
  },
  Vacuum = {
    shape = "sphere",
    diameter_m = 0.8,
    center_height_m = 0.4,
    color = { r = 105, g = 210, b = 255 },
    alpha = 1,
  },
  SpeedBoots = {
    shape = "sphere",
    diameter_m = 0.8,
    center_height_m = 0.4,
    color = { r = 58, g = 154, b = 255 },
    alpha = 1,
  },
  Giantize = {
    shape = "sphere",
    diameter_m = 0.8,
    center_height_m = 0.4,
    color = { r = 80, g = 200, b = 120 },
    alpha = 1,
  },
  InkBombWarning = {
    shape = "ring",
    color = { r = 255, g = 72, b = 72 },
    alpha = 0.55,
    tint_color = true,
  },
  InkBombProjectile = {
    shape = "sphere",
    diameter_m = 0.9,
    center_height_m = 0.45,
    color = { r = 35, g = 35, b = 48 },
    alpha = 1,
    tint_color = true,
  },
  InkBombExplosion = {
    shape = "disc",
    color = { r = 255, g = 96, b = 32 },
    alpha = 0.84,
    tint_color = true,
  },
  MudSwampLanding = {
    shape = "ring",
    color = { r = 139, g = 94, b = 52 },
    alpha = 0.5,
    tint_color = true,
  },
  MudSwampPool = {
    shape = "cylinder",
    color = { r = 92, g = 64, b = 42 },
    alpha = 0.72,
    tint_color = true,
  },
  FireRing = {
    shape = "ring",
    color = { r = 255, g = 92, b = 24 },
    alpha = 0.85,
    tint_color = true,
  },
  AutoTurret = {
    shape = "cylinder",
    diameter_m = 1.2,
    center_height_m = 0.6,
    alpha = 1,
    tint_color = true,
  },
  AutoTurretAttack = {
    shape = "line",
    diameter_m = 0.45,
    center_height_m = 0.45,
    color = { r = 255, g = 226, b = 122 },
    alpha = 0.95,
    tint_color = true,
  },
  ScalpelSlash = {
    shape = "trail",
    diameter_m = 1,
    center_height_m = 0.5,
    color = { r = 220, g = 244, b = 255 },
    alpha = 0.88,
    tint_color = true,
  },
  GoldenBellShield = {
    shape = "sphere",
    color = { r = 255, g = 205, b = 76 },
    alpha = 0.2,
    tint_color = true,
  },
  SpawnProtection = {
    shape = "sphere",
    color = { r = 105, g = 210, b = 255 },
    alpha = 0.2,
    tint_color = true,
  },
}

-- 仅表现层瞬态脉冲时长；权威飞行、持续、冷却与攻击间隔必须来自 Kernel.Config 或服务端事件。
local VISUAL_PULSE_S = 0.2
VisualConfig.TIMING = {
  -- 墨汁炸弹的爆炸判定由服务端权威推进，0.2 s 只控制爆炸视觉淡出，不参与命中时序。
  InkBombExplosionTicks = assert(math.tointeger(VISUAL_PULSE_S * TICK_RATE)),
  -- 自动炮台权威间隔为 Config.SKILLS.AutoTurret.ATTACK_INTERVAL_S；30 Hz 以 7/8 tick 交替，
  -- 此处 0.2 s 仅控制命中连线的表现留存，不形成独立权威时序。
  AutoTurretAttackTicks = assert(math.tointeger(VISUAL_PULSE_S * TICK_RATE)),
}

return VisualConfig
