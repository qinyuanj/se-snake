-- 客户端 UI 设计 Token 单一真源：4px 栅格、受控圆体字阶、单调递增 Z-Layer、方案 A 混合主调语义色与已核验资产元信息。
--
-- 硬约束：
--   1. 本文件位于面板层，禁止直接调用 Color.New 等引擎构造器；颜色一律以 RGBA 表下发，由宿主适配层转换。
--   2. 所有尺寸取 4 的整数倍；字号只取 FONT_SIZE 中的受控档位，禁止手写魔术字号。
--   3. Z 表严格单调递增，所有视图必须引用，禁止手写层级数字。
--   4. ASSET_META 只登记已在官方预设或 docs/design/asset-plan.md 核验过的资源 URI。
--   5. 方案 A 混合主调：战斗 HUD 采用半透冷暗 11081；弹窗采用浅白 31003 + 奶白 11081 子卡；弹窗按钮统一 11081 染色。
local Tokens = {}

-- 4px 栅格间距与安全留白。
Tokens.GRID = 4
Tokens.SPACE = {
  XS = 4,
  SM = 8,
  MD = 12,
  LG = 16,
  XL = 20,
  XXL = 24,
  PANEL_PAD = 24,
  SAFE_EDGE = 16,
}

-- 受控字阶（全部为 4 的整数倍，仅使用内置圆体 YUANTI_REGULAR / YUANTI_BOLD）。
Tokens.FONT_SIZE = {
  TITLE = 32,
  HEADING = 28,
  SUBTITLE = 24,
  BUTTON = 20,
  BODY = 20,
  CAPTION = 16,
}

-- 全局单调递增 Z-Layer 分层表。
Tokens.Z = {
  HUD_BG = 10,
  HUD_CONTENT = 20,
  HUD_ACCENT = 24,
  PANEL_BG = 30,
  PANEL_CONTENT = 34,
  PANEL_LABEL = 38,
  MODAL_MASK = 100,
  MODAL_PANEL = 110,
  MODAL_CARD = 114,
  MODAL_CONTENT = 118,
  MODAL_LABEL = 122,
  TOAST = 200,
}

-- 常用不透明度（0~1，与 Color alpha 区分）。
Tokens.OPACITY = {
  SOLID = 1.0,
  HUD_SURFACE = 0.86,
  GM_SURFACE = 0.90,
  MODAL_MASK = 0.56,
}

-- 语义九宫格边距（top/bottom/left/right），由宿主适配层按节点尺寸 floor(dim * 0.4) 钳制后下发。
Tokens.STRETCH = {
  MODAL_PANEL = { top = 60, bottom = 60, left = 60, right = 60 },
  HUD_CARD = { top = 20, bottom = 20, left = 20, right = 20 },
  SUB_CARD = { top = 16, bottom = 16, left = 16, right = 16 },
  BUTTON = { top = 16, bottom = 16, left = 16, right = 16 },
  GM_BLOCK = { top = 6, bottom = 6, left = 6, right = 6 },
}

-- 4 元素 RGBA 配色表（0~255）。深底配亮字，浅底配深字。
Tokens.COLOR = {
  -- 贴图原色（不叠加染色）
  TINT_WHITE = { 255, 255, 255, 255 },
  -- 战斗态半透冷暗 HUD
  HUD_SURFACE = { 20, 30, 48, 255 },
  HUD_SLOT = { 34, 48, 72, 255 },
  HUD_TEXT = { 240, 245, 255, 255 },
  HUD_LABEL = { 168, 184, 212, 255 },
  HUD_ACCENT = { 255, 214, 86, 255 },
  -- 明亮浅白弹窗与奶白子卡
  CARD_CREAM = { 255, 244, 220, 255 },
  CARD_WHITE = { 255, 255, 255, 255 },
  CARD_WARN = { 255, 236, 208, 255 },
  CARD_SELECTED = { 255, 224, 130, 255 },
  TEXT_DARK = { 45, 50, 62, 255 },
  TEXT_SUB = { 90, 96, 112, 255 },
  TEXT_GOLD = { 196, 120, 0, 255 },
  TEXT_DANGER = { 196, 56, 48, 255 },
  TEXT_SUCCESS = { 32, 136, 78, 255 },
  -- 统一 11081 圆角按钮三态与圆形技能键
  BTN_GOLD = { 255, 200, 80, 255 },
  BTN_GOLD_PRESS = { 232, 172, 48, 255 },
  BTN_GOLD_TEXT = { 58, 42, 0, 255 },
  BTN_BLUE = { 62, 138, 235, 255 },
  BTN_BLUE_PRESS = { 44, 112, 204, 255 },
  BTN_BLUE_TEXT = { 255, 255, 255, 255 },
  BTN_DISABLED = { 216, 211, 200, 255 },
  BTN_DISABLED_TEXT = { 139, 135, 128, 255 },
  SKILL_BTN_PRESS = { 230, 210, 170, 255 },
  SKILL_BTN_DISABLED = { 150, 150, 150, 255 },
  -- 开发期 GM 冷暗调试面板
  GM_SURFACE = { 18, 28, 46, 255 },
  GM_BTN = { 32, 46, 70, 255 },
  GM_BTN_PRESS = { 46, 66, 98, 255 },
  GM_TAB_ACTIVE = { 48, 70, 108, 255 },
  GM_TAB_INACTIVE = { 14, 20, 34, 255 },
  GM_TEXT = { 236, 242, 250, 255 },
  GM_SUB = { 164, 178, 204, 255 },
  GM_POS = { 110, 240, 160, 255 },
  GM_NEG = { 255, 140, 140, 255 },
}

-- 已核验资源 URI；所有条目都必须在 ASSET_META 中登记。
Tokens.ASSET = {
  BLOCK = "official://image/11017",
  CIRCLE = "official://image/11018",
  ROUND_RECT = "official://image/11081",
  SKILL_SLOT = "official://image/11084",
  SKILL_BTN = "official://image/10059",
  SKILL_BTN_PRESS = "official://image/10060",
  MODAL_MASK = "official://image/14588",
  MODAL_PANEL = "official://image/31003",
  ICON_PARADISE_COIN = "official://image/15056",
  ICON_GOLD_BEAN = "official://image/15055",
  ICON_INK_BOMB = "official://image/16577",
  ICON_FIRE_RING = "official://image/14008",
  ICON_MUD_SWAMP = "official://image/21675",
  ICON_AUTO_TURRET = "official://image/15178",
  ICON_SCALPEL = "official://image/15803",
  ICON_GOLDEN_BELL = "official://image/14095",
  ICON_VACUUM = "official://image/14122",
  ICON_SPEED_BOOTS = "official://image/14050",
  ICON_GIANTIZE = "official://image/14202",
  ICON_DISGUISE_MINE = "official://image/14107",
}

-- 官方资产元信息真源：w/h 为原图尺寸，stretch 为九宫格（上、下、左、右），icon 表示只允许 1:1 方形使用。
Tokens.ASSET_META = {
  [Tokens.ASSET.BLOCK] = { w = 120, h = 120, stretch = { 6, 6, 6, 6 }, free_aspect = true },
  [Tokens.ASSET.CIRCLE] = { w = 120, h = 120, icon = true },
  [Tokens.ASSET.ROUND_RECT] = { w = 157, h = 156, stretch = { 20, 20, 20, 20 }, free_aspect = true },
  [Tokens.ASSET.SKILL_SLOT] = { w = 100, h = 100, icon = true },
  [Tokens.ASSET.SKILL_BTN] = { w = 130, h = 130, icon = true },
  [Tokens.ASSET.SKILL_BTN_PRESS] = { w = 130, h = 130, icon = true },
  [Tokens.ASSET.MODAL_MASK] = { w = 104, h = 174, free_aspect = true },
  [Tokens.ASSET.MODAL_PANEL] = { w = 1449, h = 906, stretch = { 60, 60, 60, 60 }, free_aspect = true },
  [Tokens.ASSET.ICON_PARADISE_COIN] = { w = 156, h = 156, icon = true },
  [Tokens.ASSET.ICON_GOLD_BEAN] = { w = 156, h = 156, icon = true },
  [Tokens.ASSET.ICON_INK_BOMB] = { w = 64, h = 64, icon = true },
  [Tokens.ASSET.ICON_FIRE_RING] = { w = 64, h = 64, icon = true },
  [Tokens.ASSET.ICON_MUD_SWAMP] = { w = 64, h = 64, icon = true },
  [Tokens.ASSET.ICON_AUTO_TURRET] = { w = 64, h = 64, icon = true },
  [Tokens.ASSET.ICON_SCALPEL] = { w = 64, h = 64, icon = true },
  [Tokens.ASSET.ICON_GOLDEN_BELL] = { w = 64, h = 64, icon = true },
  [Tokens.ASSET.ICON_VACUUM] = { w = 64, h = 64, icon = true },
  [Tokens.ASSET.ICON_SPEED_BOOTS] = { w = 64, h = 64, icon = true },
  [Tokens.ASSET.ICON_GIANTIZE] = { w = 64, h = 64, icon = true },
  [Tokens.ASSET.ICON_DISGUISE_MINE] = { w = 64, h = 64, icon = true },
}

return Tokens
