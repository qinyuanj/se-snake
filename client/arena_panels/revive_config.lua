-- 复活等待与 ReviveShop 展示文案与目录定义；文案与数值分别来自 gameplay-spec.md 与 Config。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Tokens = require("client.arena_panels.ui_tokens")

local Config = Kernel.Config
local REVIVE = Config.REVIVE
local UPGRADES = Config.PERMANENT_UPGRADES
---@type table<string, string>
local REVIVE_MODES = Protocol.REVIVE_MODES
---@type table<string, string>
local UPGRADE_IDS = Protocol.UPGRADES
local REASONS = Protocol.REJECTION_REASONS

---@class ClientReviveModeDef
---@field id string
---@field label string
---@field price_icon string
---@field price_text string
---@field effect_text string

---@class ClientReviveShopDef
---@field id string
---@field label string
---@field effect_text string
---@field price_icon string
---@field default_price integer
---@field default_max_level integer

local ReviveConfig = {}

-- 三种复活方式的效果说明分别展示在各自区域（对齐 docs/design/gameplay-spec.md 第 5.4 节）。
ReviveConfig.COUNTDOWN_EFFECT_TEXT = "倒计时结束自动复活，重置本局成长属性，仅保留商城永久强化"

ReviveConfig.STATUS_EMPTY = ""
ReviveConfig.STATUS_PENDING = "待确认"
ReviveConfig.STATUS_UNAVAILABLE = "不可用"
ReviveConfig.STATUS_BUY = "购买"
ReviveConfig.STATUS_MAX_LEVEL = "已满级"
ReviveConfig.STATUS_PURCHASE_OK = "购买成功"
ReviveConfig.STATUS_PURCHASE_FAILED = "购买失败"
ReviveConfig.STATUS_REVIVE_OK = "复活成功"
ReviveConfig.STATUS_REVIVE_FAILED = "复活失败"
ReviveConfig.COUNTDOWN_CAPTION = "复活倒计时"
ReviveConfig.SHOP_TITLE = "复活商城"
-- 快照 price_gold_beans 由 count_spec 限定在 0 到 MAX_SCORE 之间。
ReviveConfig.SHOP_PRICE_DIGITS = #tostring(Protocol.LIMITS.MAX_SCORE)

-- 免费复活倒计时结束自动触发，不再作为界面选项卡片展示。
---@type ClientReviveModeDef[]
ReviveConfig.MODE_ROWS = {
  {
    id = REVIVE_MODES.PARADISE_COIN,
    label = "乐园币复活",
    price_icon = Tokens.ASSET.ICON_PARADISE_COIN,
    price_text = string.format("%d", REVIVE.PARADISE_COIN_REVIVE_PRICE),
    effect_text = "立即复活，重置本局成长属性，仅保留商城永久强化",
  },
  {
    id = REVIVE_MODES.KEEP_REVIVE,
    label = "保级复活",
    price_icon = Tokens.ASSET.ICON_GOLD_BEAN,
    price_text = string.format("%d", REVIVE.KEEP_REVIVE_PRICE_GOLD_BEANS),
    effect_text = "跳过倒计时立即复活，保留阵亡前全部状态",
  },
}

---@type ClientReviveShopDef[]
ReviveConfig.SHOP_ROWS = {
  {
    id = UPGRADE_IDS.SNAKE_BODY,
    label = "永久蛇身",
    effect_text = "出生蛇身 +1 节",
    price_icon = Tokens.ASSET.ICON_GOLD_BEAN,
    default_price = UPGRADES.SNAKE_BODY.PRICE_GOLD_BEANS,
    default_max_level = UPGRADES.SNAKE_BODY.MAX_LEVELS,
  },
  {
    id = UPGRADE_IDS.SIZE,
    label = "永久变大",
    effect_text = "体型间距 +10%",
    price_icon = Tokens.ASSET.ICON_GOLD_BEAN,
    default_price = UPGRADES.SIZE.PRICE_GOLD_BEANS,
    default_max_level = UPGRADES.SIZE.MAX_LEVELS,
  },
  {
    id = UPGRADE_IDS.SPEED,
    label = "永久加速",
    effect_text = "出生速度 +10%",
    price_icon = Tokens.ASSET.ICON_GOLD_BEAN,
    default_price = UPGRADES.SPEED.PRICE_GOLD_BEANS,
    default_max_level = UPGRADES.SPEED.MAX_LEVELS,
  },
  {
    id = UPGRADE_IDS.MAGNET,
    label = "永久吸力",
    effect_text = "吸收半径 +0.5m",
    price_icon = Tokens.ASSET.ICON_GOLD_BEAN,
    default_price = UPGRADES.MAGNET.PRICE_GOLD_BEANS,
    default_max_level = UPGRADES.MAGNET.MAX_LEVELS,
  },
  {
    id = UPGRADE_IDS.REVIVE_TIME_CARD,
    label = "减时卡",
    effect_text = "复活等待 -5s",
    price_icon = Tokens.ASSET.ICON_GOLD_BEAN,
    default_price = UPGRADES.REVIVE_TIME_CARD.PRICE_GOLD_BEANS,
    default_max_level = UPGRADES.REVIVE_TIME_CARD.MAX_LEVELS,
  },
}

local REASON_LABELS = {
  [REASONS.INVALID_STATE] = "当前状态不可操作",
  [REASONS.INSUFFICIENT_FUNDS] = "余额不足",
  [REASONS.MAX_LEVEL] = "已满级",
  [REASONS.NOT_FOUND] = "商品不存在",
  [REASONS.NOT_FOR_SALE] = "商品未在售",
  [REASONS.DUPLICATE] = "请勿重复提交",
  [REASONS.RATE_LIMITED] = "操作过快",
  [REASONS.CONFLICT] = "请求冲突",
  [REASONS.INVALID_PAYLOAD] = "请求参数无效",
  [REASONS.STALE_SEQUENCE] = "请求已过期",
  [REASONS.EXPIRED] = "请求已超时",
  [REASONS.PURCHASE_TIMEOUT] = "付款已超时",
}

ReviveConfig.PURCHASE_FAIL_TEXT = {}
ReviveConfig.REVIVE_FAIL_TEXT = {}
for reason, label in pairs(REASON_LABELS) do
  ReviveConfig.PURCHASE_FAIL_TEXT[reason] = ReviveConfig.STATUS_PURCHASE_FAILED .. ": " .. label
  ReviveConfig.REVIVE_FAIL_TEXT[reason] = ReviveConfig.STATUS_REVIVE_FAILED .. ": " .. label
end

return ReviveConfig
