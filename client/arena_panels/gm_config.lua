-- 开发期 GM 面板配置：Tab、属性档位、技能清单与快捷指令的静态真源。
--
-- 本文件只描述业务意图与文案；按钮外观与坐标一律由 ui_tokens 与 ui_layout 决定。
local HudConfig = require("client.arena_panels.hud_config")

---@class ClientGmTabDef
---@field id string
---@field label string

---@class ClientGmAttrDef
---@field id string
---@field label string
---@field action string
---@field max_action string

---@class ClientGmSkillDef
---@field id string
---@field label string

---@class ClientGmQuickDef
---@field id string
---@field label string
---@field action string

---@class ClientGmConfig
---@field TABS [ClientGmTabDef, ClientGmTabDef, ClientGmTabDef, ClientGmTabDef, ClientGmTabDef]
---@field ATTRIBUTES [ClientGmAttrDef, ClientGmAttrDef, ClientGmAttrDef]
---@field SKILLS [ClientGmSkillDef, ClientGmSkillDef, ClientGmSkillDef, ClientGmSkillDef, ClientGmSkillDef, ClientGmSkillDef, ClientGmSkillDef, ClientGmSkillDef, ClientGmSkillDef, ClientGmSkillDef]
---@field QUICK [ClientGmQuickDef, ClientGmQuickDef, ClientGmQuickDef, ClientGmQuickDef]
local GmConfig = {}

GmConfig.TITLE = "开发 GM"
GmConfig.TOGGLE_TEXT = "GM"
GmConfig.COLLAPSE_TEXT = "收起"
GmConfig.IDLE_STATUS = "就绪：等待指令"

-- 五个 Tab 的固定顺序；面板在 Init 阶段一次性建好全部节点，运行时只切换可见性。
---@type [ClientGmTabDef, ClientGmTabDef, ClientGmTabDef, ClientGmTabDef, ClientGmTabDef]
GmConfig.TABS = {
  { id = "attr", label = "属性" },
  { id = "body", label = "蛇体" },
  { id = "skill", label = "技能" },
  { id = "immortal", label = "无敌" },
  { id = "quick", label = "快捷" },
}

GmConfig.TAB_COUNT = 5

-- 属性档位行：每行一个减档按钮、一个加档按钮，另有整列拉满按钮。
---@type [ClientGmAttrDef, ClientGmAttrDef, ClientGmAttrDef]
GmConfig.ATTRIBUTES = {
  { id = "speed", label = "速度", action = "attr.speed.delta", max_action = "attr.speed.max" },
  { id = "size", label = "体型", action = "attr.size.delta", max_action = "attr.size.max" },
  { id = "magnet", label = "吸收", action = "attr.magnet.delta", max_action = "attr.magnet.max" },
}

GmConfig.ATTRIBUTE_COUNT = 3
GmConfig.ATTR_MAX_TEXT = "拉满"

-- 蛇体行：积分与蛇身节只读展示，积分可增减与直设。
GmConfig.BODY_SCORE_LABEL = "积分"
GmConfig.BODY_SEGMENT_LABEL = "节数"
GmConfig.BODY_SCORE_MINUS_TEXT = "-100"
GmConfig.BODY_SCORE_PLUS_TEXT = "+100"
GmConfig.BODY_SCORE_SET_TEXT = "9999"

-- 10 种头顶技能：与协议 SKILLS 枚举一一对应。
---@type [ClientGmSkillDef, ClientGmSkillDef, ClientGmSkillDef, ClientGmSkillDef, ClientGmSkillDef, ClientGmSkillDef, ClientGmSkillDef, ClientGmSkillDef, ClientGmSkillDef, ClientGmSkillDef]
GmConfig.SKILLS = {
  { id = "InkBomb", label = HudConfig.SKILL_NAMES.InkBomb },
  { id = "FireRing", label = HudConfig.SKILL_NAMES.FireRing },
  { id = "MudSwamp", label = HudConfig.SKILL_NAMES.MudSwamp },
  { id = "AutoTurret", label = HudConfig.SKILL_NAMES.AutoTurret },
  { id = "Scalpel", label = HudConfig.SKILL_NAMES.Scalpel },
  { id = "GoldenBell", label = HudConfig.SKILL_NAMES.GoldenBell },
  { id = "Vacuum", label = HudConfig.SKILL_NAMES.Vacuum },
  { id = "SpeedBoots", label = HudConfig.SKILL_NAMES.SpeedBoots },
  { id = "Giantize", label = HudConfig.SKILL_NAMES.Giantize },
  { id = "DisguiseMine", label = HudConfig.SKILL_NAMES.DisguiseMine },
}

GmConfig.SKILL_COUNT = 10
GmConfig.SKILL_CLEAR_TEXT = "清除技能"

-- 无敌锁行。
GmConfig.IMMORTAL_ON_TEXT = "无敌 10s"
GmConfig.IMMORTAL_OFF_TEXT = "关闭无敌"
GmConfig.IMMORTAL_LABEL = "无敌锁"

-- 快捷指令：一期固定四条。
---@type [ClientGmQuickDef, ClientGmQuickDef, ClientGmQuickDef, ClientGmQuickDef]
GmConfig.QUICK = {
  { id = "max", label = "开局满配", action = "quick.max" },
  { id = "reset_score", label = "重置积分", action = "quick.reset_score" },
  { id = "kill", label = "触发阵亡", action = "quick.kill" },
  { id = "clear", label = "清空状态", action = "quick.clear" },
}

GmConfig.QUICK_COUNT = 4

-- 面板内部几何基准值（实际尺寸按画幅缩放后取 4 的整数倍）。
GmConfig.PANEL_PAD = 12
GmConfig.HEADER_HEIGHT = 32
GmConfig.STATUS_HEIGHT = 24
GmConfig.TAB_HEIGHT = 32
GmConfig.ROW_HEIGHT = 32
GmConfig.GAP = 8
GmConfig.SECTION_GAP = 8
GmConfig.COLLAPSE_WIDTH = 88
GmConfig.ATTR_LABEL_WIDTH = 44
GmConfig.ATTR_VALUE_WIDTH = 40
GmConfig.ATTR_BUTTON_WIDTH = 56
GmConfig.BODY_LABEL_WIDTH = 44
GmConfig.SKILL_COLUMNS = 2

return GmConfig
