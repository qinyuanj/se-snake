-- 客户端视觉反馈资产映射入口：资源 ID 只允许出现在此配置层，内核与协议保持零资源依赖。
local Kernel = require("common.arena_rules.api")
local TICK_RATE, freeze = Kernel.Config.TICK_RATE, Kernel.freeze

local function rgb(r, g, b)
  return { r = r, g = g, b = b }
end

local function uri_map(prefix, ids)
  local out = {}
  for key, id in pairs(ids) do out[key] = prefix .. id end
  return out
end

local function build_palette(rows)
  local out = {}
  for i = 1, #rows do
    local r = rows[i]
    out[i] = { index = i, name = r[1], rgb = rgb(r[2], r[3], r[4]) }
  end
  return out
end

local function build_mesh_specs(rows)
  local specs = {}
  for i = 1, #rows do
    local r = rows[i]
    specs["official://mesh/" .. r[1]] = {
      size = { x = r[2], y = r[3], z = r[4] },
      skin = "official://skin/" .. r[1] .. "_0",
      pivot = r[5],
      tint1 = rgb(r[6], r[7], r[8]),
    }
  end
  return specs
end

local function app(shape, diameter_m, color, alpha, tint_color, material_key, center_height_m, ground_m)
  local height_m = center_height_m
  if height_m == nil and diameter_m ~= nil then height_m = diameter_m / 2 end
  return {
    shape = shape, diameter_m = diameter_m, center_height_m = height_m, ground_m = ground_m,
    color = color, alpha = alpha, tint_color = tint_color, material_key = material_key,
  }
end

-- 仅表现层瞬态脉冲时长；权威飞行、持续、冷却与攻击间隔必须来自 Kernel.Config 或服务端事件。
local VISUAL_PULSE_TICKS = assert(math.tointeger(0.2 * TICK_RATE))

local VisualConfig = {
  PALETTE = build_palette({
    { "草莓红", 230, 57, 70 }, { "橘子橙", 247, 127, 0 }, { "柠檬黄", 252, 191, 73 },
    { "青柠绿", 138, 201, 38 }, { "薄荷绿", 42, 157, 143 }, { "湖水青", 0, 180, 216 },
    { "海盐蓝", 39, 125, 161 }, { "宝石蓝", 67, 97, 238 }, { "葡萄紫", 114, 9, 183 },
    { "莓果紫红", 181, 23, 158 }, { "樱花粉", 241, 91, 181 }, { "焦糖棕", 156, 102, 68 },
  }),
  -- 官方基础几何占位模型；缺省映射或资源不可用时的安全回退。
  SHAPES = {
    sphere = { mesh = "official://mesh/54402" }, disc = { mesh = "official://mesh/90003" },
    cube = { mesh = "official://mesh/90002" }, cylinder = { mesh = "official://mesh/90003" },
    ring = { mesh = "official://mesh/59269" }, trail = { mesh = "official://mesh/54402" },
    line = { mesh = "official://mesh/54402" },
  },
  -- SE 2026-12-22 实机测量：Scale=1 时 Size 为完整包围盒尺寸（米）；tint1 为 SetRenderMeshWithDefaultSkin 的槽 1 默认色。
  -- 原生染色约束（ADR-0004）：创建后只写 ModelColor1 立即生效；写 ModelColor2~4 会触发默认皮肤重载并把槽 1 重置回默认色。
  MESH_SPECS = build_mesh_specs({
    { "59274", 3, 3, 3, "center", 247, 161, 161 }, { "54402", 3.02, 2.88, 3.1, "center", 255, 255, 255 },
    { "59269", 3, 1, 3, "center", 247, 161, 161 }, { "90003", 3, 3, 3, "center", 255, 149, 160 },
    { "90002", 3, 3, 3, "center", 246, 161, 161 }, { "55702", 1, 1, 1, "bottom", 251, 52, 26 },
    { "58178", 10, 3.5, 10, "bottom", 229, 119, 169 }, { "58149", 6.5, 3.5, 6.5, "bottom", 100, 62, 48 },
    { "58068", 1.5, 1.54, 1.5, "bottom", 166, 236, 255 }, { "400808", 2, 2, 2, "bottom", 229, 10, 32 },
    { "57287", 2.5, 4, 4, "bottom", 210, 170, 123 }, { "58038", 1.5, 3, 2, "bottom", 235, 152, 152 },
    { "50299", 2, 3.5, 2, "bottom", 255, 225, 148 }, { "7000250", 1, 3.5, 1, "bottom", 220, 183, 135 },
    { "400807", 1.88, 1.42, 1.08, "bottom", 116, 142, 213 }, { "400895", 1.2, 1.8, 1.2, "bottom", 234, 149, 238 },
  }),
  FALLBACK_COLOR = rgb(255, 255, 255),
  FALLBACK_ICON = "official://image/11084",
  -- 逻辑外观到资源 ID 的可配置映射；缺项由 Appearance 回退到基础几何。
  MODELS = uri_map("official://mesh/", {
    SnakeHead = "59274", SnakeSegment = "59274",
    Food1 = "55702", Food3 = "58178", Food5 = "58149", Food10 = "58068",
    SpeedPickup = "59274", SizePickup = "59274", MagnetPickup = "59274",
    InkBomb = "400808", AutoTurret = "57287", Scalpel = "58038", GoldenBell = "50299",
    Vacuum = "7000250", SpeedBoots = "400807", Giantize = "400895",
    GoldenBellShield = "59274", SpawnProtection = "59274",
  }),
  EFFECTS = uri_map("official://effect/", {
    InkBombWarning = "7188", InkBombExplosion = "1530", FireRing = "1290",
    MudSwampLanding = "325", MudSwampPool = "4150", AutoTurret = "5219",
    ScalpelSlash = "2276", GoldenBellShield = "713", SpawnProtection = "3290", DisguiseMine = "326",
  }),
  AUDIO = uri_map("official://audio/", {
    InkBombExplosion = "10745", FireRing = "4881", MudSwamp = "10739", MudSwampLanding = "10739",
    AutoTurretAttack = "5128", ScalpelSlash = "10740", GoldenBellShield = "10741", DisguiseMine = "5078",
  }),
  ICONS = uri_map("official://image/", {
    InkBomb = "16577", InkBombWarning = "16577", InkBombProjectile = "16577", InkBombExplosion = "16577",
    FireRing = "14008", MudSwamp = "21675", MudSwampLanding = "21675", MudSwampPool = "21675",
    Scalpel = "15803", ScalpelSlash = "15803",
    GoldenBell = "14095", GoldenBellShield = "14095", DisguiseMine = "14107",
  }),
  APPEARANCE = {
    SnakeHead = app("sphere", 1.0, nil, 1, true, "solid", nil, 0),
    SnakeSegment = app("sphere", 1.0, nil, 0.42, true, "jelly", nil, 0),
    Food1 = app("sphere", 0.7, rgb(240, 96, 96), 1, nil, nil, nil, 0),
    Food3 = app("sphere", 1.2, rgb(250, 170, 80), 1, nil, nil, nil, 0),
    Food5 = app("sphere", 1.8, rgb(180, 130, 70), 1, nil, "solid", nil, 0),
    Food10 = app("sphere", 1.0, rgb(255, 215, 90), 1, nil, nil, nil, 0),
    SpeedPickup = app("sphere", 1.0, rgb(58, 154, 255), 1, true),
    SizePickup = app("sphere", 1.0, rgb(80, 200, 120), 1, true),
    MagnetPickup = app("sphere", 1.0, rgb(170, 120, 255), 1, true),
    InkBomb = app("sphere", 0.8, rgb(35, 35, 48), 1),
    MudSwamp = app("sphere", 0.8, rgb(92, 64, 42), 1, true),
    Scalpel = app("sphere", 0.8, rgb(220, 244, 255), 1),
    GoldenBell = app("sphere", 0.8, rgb(255, 205, 76), 1),
    Vacuum = app("sphere", 0.8, rgb(105, 210, 255), 1),
    SpeedBoots = app("sphere", 0.8, rgb(58, 154, 255), 1),
    Giantize = app("sphere", 0.8, rgb(80, 200, 120), 1),
    InkBombWarning = app("ring", nil, rgb(255, 72, 72), 0.55, true),
    InkBombProjectile = app("sphere", 0.9, rgb(35, 35, 48), 1, true),
    InkBombExplosion = app("disc", nil, rgb(255, 96, 32), 0.84, true),
    MudSwampLanding = app("ring", nil, rgb(139, 94, 52), 0.5, true),
    MudSwampPool = app("cylinder", nil, rgb(92, 64, 42), 0.72, true),
    FireRing = app("ring", nil, rgb(255, 92, 24), 0.85, true),
    AutoTurret = app("cylinder", 1.2, nil, 1, true),
    AutoTurretAttack = app("line", 0.45, rgb(255, 226, 122), 0.95, true, nil, 0.45),
    ScalpelSlash = app("trail", 1, rgb(220, 244, 255), 0.88, true),
    GoldenBellShield = app("sphere", nil, rgb(255, 205, 76), 0.2, true),
    SpawnProtection = app("sphere", nil, rgb(105, 210, 255), 0.2, true),
  },
  TIMING = {
    -- 墨汁炸弹的爆炸判定由服务端权威推进，0.2 s 只控制爆炸视觉淡出，不参与命中时序。
    InkBombExplosionTicks = VISUAL_PULSE_TICKS,
    -- 自动炮台权威间隔为 Config.SKILLS.AutoTurret.ATTACK_INTERVAL_S；30 Hz 以 7/8 tick 交替，
    -- 此处 0.2 s 仅控制命中连线的表现留存，不形成独立权威时序。
    AutoTurretAttackTicks = VISUAL_PULSE_TICKS,
  },
}

---@type any
local FrozenVisualConfig = freeze(VisualConfig, "VisualConfig 为只读配置，禁止修改字段: ")

return FrozenVisualConfig
