-- 客户端 UI 设计 Token 单一真源：4px 栅格、受控圆体字阶、单调递增 Z-Layer、方案 A 混合主调语义色与已核验资产元信息。
--
-- 硬约束：
--   1. 本文件位于面板层，禁止直接调用 Color.New 等引擎构造器；颜色一律以 RGBA 表下发，由宿主适配层转换。
--   2. 所有尺寸取 4 的整数倍；字号只取 FONT_SIZE 中的受控档位，禁止手写魔术字号。
--   3. Z 表严格单调递增，所有视图必须引用，禁止手写层级数字。
--   4. ASSET_META 只登记已在官方预设或 docs/design/asset-plan.md 核验过的资源 URI。
--   5. 方案 A 混合主调：战斗 HUD 采用半透冷暗 11081；弹窗采用浅白 31003 + 奶白 11081 子卡；弹窗按钮统一 11081 染色。
local Tokens = {}

local function stretch_eq(v) return { top = v, bottom = v, left = v, right = v } end

local function rgb(r, g, b) return { r, g, b, 255 } end

-- 4px 栅格间距、受控圆体字阶、全局单调递增 Z-Layer 与常用不透明度。
Tokens.GRID = 4
Tokens.SPACE = { XS = 4, SM = 8, MD = 12, LG = 16, XL = 20, XXL = 24, PANEL_PAD = 24, SAFE_EDGE = 16 }
Tokens.FONT_SIZE = { TITLE = 32, HEADING = 28, SUBTITLE = 24, BUTTON = 20, BODY = 20, CAPTION = 16 }
Tokens.Z = {
  HUD_BG = 10, HUD_CONTENT = 20, HUD_ACCENT = 24,
  PANEL_BG = 30, PANEL_CONTENT = 34, PANEL_LABEL = 38,
  MODAL_MASK = 100, MODAL_PANEL = 110, MODAL_CARD = 114, MODAL_CONTENT = 118, MODAL_LABEL = 122,
  TOAST = 200,
}
Tokens.OPACITY = { SOLID = 1.0, HUD_SURFACE = 0.86, GM_SURFACE = 0.90, MODAL_MASK = 0.56 }

-- 语义九宫格边距（top/bottom/left/right），由宿主适配层按节点尺寸 floor(dim * 0.4) 钳制后下发。
Tokens.STRETCH = {
  MODAL_PANEL = stretch_eq(60), HUD_CARD = stretch_eq(20),
  SUB_CARD = stretch_eq(16), BUTTON = stretch_eq(16), GM_BLOCK = stretch_eq(6),
}

-- 4 元素 RGBA 配色表（0~255）。深底配亮字，浅底配深字。
Tokens.COLOR = {
  TINT_WHITE = rgb(255, 255, 255), -- 贴图原色（不叠加染色）
  -- 战斗态半透冷暗 HUD
  HUD_SURFACE = rgb(20, 30, 48), HUD_SLOT = rgb(34, 48, 72),
  HUD_TEXT = rgb(240, 245, 255), HUD_LABEL = rgb(168, 184, 212), HUD_ACCENT = rgb(255, 214, 86),
  -- 明亮浅白弹窗与奶白子卡
  CARD_CREAM = rgb(255, 244, 220), CARD_WHITE = rgb(255, 255, 255),
  CARD_WARN = rgb(255, 236, 208), CARD_SELECTED = rgb(255, 224, 130),
  TEXT_DARK = rgb(45, 50, 62), TEXT_SUB = rgb(90, 96, 112),
  TEXT_GOLD = rgb(196, 120, 0), TEXT_DANGER = rgb(196, 56, 48), TEXT_SUCCESS = rgb(32, 136, 78),
  -- 统一 11081 圆角按钮三态与圆形技能键
  BTN_GOLD = rgb(255, 200, 80), BTN_GOLD_PRESS = rgb(232, 172, 48), BTN_GOLD_TEXT = rgb(58, 42, 0),
  BTN_BLUE = rgb(62, 138, 235), BTN_BLUE_PRESS = rgb(44, 112, 204), BTN_BLUE_TEXT = rgb(255, 255, 255),
  BTN_DISABLED = rgb(216, 211, 200), BTN_DISABLED_TEXT = rgb(139, 135, 128),
  SKILL_BTN_PRESS = rgb(230, 210, 170), SKILL_BTN_DISABLED = rgb(150, 150, 150),
  -- 开发期 GM 冷暗调试面板
  GM_SURFACE = rgb(18, 28, 46), GM_BTN = rgb(32, 46, 70), GM_BTN_PRESS = rgb(46, 66, 98),
  GM_TAB_ACTIVE = rgb(48, 70, 108), GM_TAB_INACTIVE = rgb(14, 20, 34),
  GM_TEXT = rgb(236, 242, 250), GM_SUB = rgb(164, 178, 204),
  GM_POS = rgb(110, 240, 160), GM_NEG = rgb(255, 140, 140),
}

-- 已核验资源 URI；所有条目都必须在 ASSET_META 中登记。
Tokens.ASSET = {
  BLOCK = "official://image/11017", CIRCLE = "official://image/11018",
  ROUND_RECT = "official://image/11081", SKILL_SLOT = "official://image/11084",
  SKILL_BTN = "official://image/10059", SKILL_BTN_PRESS = "official://image/10060",
  MODAL_MASK = "official://image/14588", MODAL_PANEL = "official://image/31003",
  ICON_INK_BOMB = "official://image/16577", ICON_FIRE_RING = "official://image/14008",
  ICON_MUD_SWAMP = "official://image/21675", ICON_AUTO_TURRET = "official://image/15178",
  ICON_SCALPEL = "official://image/15803", ICON_GOLDEN_BELL = "official://image/14095",
  ICON_VACUUM = "official://image/14122", ICON_SPEED_BOOTS = "official://image/14050",
  ICON_GIANTIZE = "official://image/14202", ICON_DISGUISE_MINE = "official://image/14107",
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
}

for key, uri in pairs(Tokens.ASSET) do
  if key:sub(1, 5) == "ICON_" then Tokens.ASSET_META[uri] = { w = 64, h = 64, icon = true } end
end

return Tokens
