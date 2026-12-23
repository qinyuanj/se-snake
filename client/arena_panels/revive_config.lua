-- 复活等待与 ReviveShop 展示文案与目录定义；文案与数值分别来自 gameplay-spec.md 与 Config。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol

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
---@field price_text string

---@class ClientReviveShopDef
---@field id string
---@field label string
---@field effect_text string
---@field default_price integer
---@field default_max_level integer

local ReviveConfig = {}

-- 逐字对齐 docs/design/gameplay-spec.md 第 5.1 节惩罚提示真源。
ReviveConfig.PENALTY_TEXT = "免费复活或乐园币复活将重置本局成长属性，仅保留商城永久强化；保级复活可保留阵亡前全部状态。"

ReviveConfig.STATUS_EMPTY = ""
ReviveConfig.STATUS_PENDING = "待确认"
ReviveConfig.STATUS_READY = "可复活"
ReviveConfig.STATUS_WAITING = "等待中"
ReviveConfig.STATUS_UNAVAILABLE = "不可用"
ReviveConfig.STATUS_BUY = "购买"
ReviveConfig.STATUS_MAX_LEVEL = "已满级"
ReviveConfig.STATUS_PURCHASE_OK = "购买成功"
ReviveConfig.STATUS_PURCHASE_FAILED = "购买失败"
ReviveConfig.STATUS_REVIVE_OK = "复活成功"
ReviveConfig.STATUS_REVIVE_FAILED = "复活失败"
ReviveConfig.GOLD_BEAN_UNIT = " 金豆"
ReviveConfig.PARADISE_COIN_UNIT = " 乐园币"
ReviveConfig.FREE_PRICE_TEXT = "免费"
ReviveConfig.GOLD_BEAN_LABEL = "金豆"
ReviveConfig.PARADISE_COIN_LABEL = "乐园币"
ReviveConfig.COUNTDOWN_CAPTION = "复活倒计时"
ReviveConfig.SHOP_TITLE = "复活商城"

---@type ClientReviveModeDef[]
ReviveConfig.MODE_ROWS = {
  {
    id = REVIVE_MODES.FREE,
    label = "免费复活",
    price_text = ReviveConfig.FREE_PRICE_TEXT,
  },
  {
    id = REVIVE_MODES.PARADISE_COIN,
    label = "乐园币复活",
    price_text = tostring(REVIVE.PARADISE_COIN_REVIVE_PRICE) .. ReviveConfig.PARADISE_COIN_UNIT,
  },
  {
    id = REVIVE_MODES.KEEP_REVIVE,
    label = "保级复活",
    price_text = tostring(REVIVE.KEEP_REVIVE_PRICE_GOLD_BEANS) .. ReviveConfig.GOLD_BEAN_UNIT,
  },
}

---@type ClientReviveShopDef[]
ReviveConfig.SHOP_ROWS = {
  {
    id = UPGRADE_IDS.SNAKE_BODY,
    label = "永久蛇身",
    effect_text = "出生蛇身 +1 节",
    default_price = UPGRADES.SNAKE_BODY.PRICE_GOLD_BEANS,
    default_max_level = UPGRADES.SNAKE_BODY.MAX_LEVELS,
  },
  {
    id = UPGRADE_IDS.SPEED,
    label = "永久加速",
    effect_text = "出生速度 +10%",
    default_price = UPGRADES.SPEED.PRICE_GOLD_BEANS,
    default_max_level = UPGRADES.SPEED.MAX_LEVELS,
  },
  {
    id = UPGRADE_IDS.SIZE,
    label = "永久变大",
    effect_text = "体型间距 +10%",
    default_price = UPGRADES.SIZE.PRICE_GOLD_BEANS,
    default_max_level = UPGRADES.SIZE.MAX_LEVELS,
  },
  {
    id = UPGRADE_IDS.MAGNET,
    label = "永久吸力",
    effect_text = "吸收半径 +0.5m",
    default_price = UPGRADES.MAGNET.PRICE_GOLD_BEANS,
    default_max_level = UPGRADES.MAGNET.MAX_LEVELS,
  },
  {
    id = UPGRADE_IDS.REVIVE_TIME_CARD,
    label = "减时卡",
    effect_text = "复活等待 -5s",
    default_price = UPGRADES.REVIVE_TIME_CARD.PRICE_GOLD_BEANS,
    default_max_level = UPGRADES.REVIVE_TIME_CARD.MAX_LEVELS,
  },
}

local REASON_LABELS = {
  [REASONS.INVALID_STATE] = "当前状态不可操作",
  [REASONS.INSUFFICIENT_FUNDS] = "余额不足",
  [REASONS.MAX_LEVEL] = "已满级",
  [REASONS.NOT_FOUND] = "商品不存在",
  [REASONS.DUPLICATE] = "请勿重复提交",
  [REASONS.RATE_LIMITED] = "操作过快",
  [REASONS.CONFLICT] = "请求冲突",
  [REASONS.INVALID_PAYLOAD] = "请求参数无效",
  [REASONS.STALE_SEQUENCE] = "请求已过期",
  [REASONS.EXPIRED] = "请求已超时",
}

ReviveConfig.PURCHASE_FAIL_TEXT = {}
ReviveConfig.REVIVE_FAIL_TEXT = {}
for reason, label in pairs(REASON_LABELS) do
  ReviveConfig.PURCHASE_FAIL_TEXT[reason] = ReviveConfig.STATUS_PURCHASE_FAILED .. ": " .. label
  ReviveConfig.REVIVE_FAIL_TEXT[reason] = ReviveConfig.STATUS_REVIVE_FAILED .. ": " .. label
end

return ReviveConfig
