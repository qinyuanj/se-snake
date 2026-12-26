-- 客户端 UI 统一布局模型：多画幅双轴缩放、CoreGui 顶部禁区与安全区、战斗区与模态区几何及布局工具。
--
-- 约定：
--   1. 动态节点在运行期统一纯 Lua 原地重排，禁止依赖声明式适配字段。
--   2. 缩放取双轴最小值并做上下限钳制；CoreGui 顶部禁区按实机校准包络换算。
--   3. 统一左上角逻辑坐标原点（x 向右、y 向下）；引擎左下原点由宿主适配层换算：
--      顶层节点 y_eui = 屏高 - 逻辑 y - 节点高；容器子节点 y_eui = 父高 - 局部逻辑 y - 节点高。
--   4. 本模块为纯 Lua 计算层，禁止引用任何引擎全局。

---@class ClientUiRect
---@field x number
---@field y number
---@field w number
---@field h number

---@class ClientUiLayoutFrame
---@field scale number
---@field core_scale number
---@field is_wide boolean
---@field is_portrait boolean
---@field safe_x number
---@field safe_bottom number
---@field margin number
---@field bottom_margin number
---@field top_left_inset number
---@field top_right_inset number
---@field modal_top number
---@field modal_avail_width number
---@field modal_avail_height number
---@field hud_top number
---@field hud_pad number
---@field hud_row_height number
---@field hud_row_gap number
---@field status_pad number
---@field status_row_height number
---@field status_row_gap number
---@field hud_card ClientUiRect
---@field hud_status ClientUiRect
---@field hud_skill ClientUiRect
---@field leaderboard_toggle ClientUiRect
---@field joystick ClientUiRect
---@field skill_button ClientUiRect
---@field gm_drawer ClientUiRect
---@field gm_toggle ClientUiRect
---@field core_top_left ClientUiRect
---@field core_top_right ClientUiRect

local LayoutUtil = {}

---@param v unknown
---@return boolean
function LayoutUtil.valid_resolution(v) return type(v) == "number" and v == v and v > 0 and v ~= math.huge end

---@param base_size number
---@param scale number
---@param min_font_size integer
---@return integer
function LayoutUtil.scaled_font(base_size, scale, min_font_size)
  local size = math.floor(base_size * scale + 0.5)
  return size < min_font_size and min_font_size or size
end

---@param value number
---@return integer
function LayoutUtil.round4(value) return math.floor(value / 4 + 0.5) * 4 end

local round4, valid_resolution = LayoutUtil.round4, LayoutUtil.valid_resolution

local Layout = {
  Util = LayoutUtil,
  REFERENCE_WIDTH = 1920, REFERENCE_HEIGHT = 1080, MIN_SCALE = 0.55, MAX_SCALE = 1.35,
  WIDE_ASPECT = 1.95, WIDE_SIDE_RATIO = 0.045, NARROW_SIDE_RATIO = 0.025,
  -- CoreGui 顶部实机校准包络：左上 196px、右上 148px，并按屏高比例兜底。
  CORE_LEFT_TOP_INSET = 196, CORE_RIGHT_TOP_INSET = 148,
  CORE_LEFT_TOP_RATIO = 0.18, CORE_RIGHT_TOP_RATIO = 0.135,
  -- 战斗区设计尺寸（基准 1920x1080）。
  HUD_WIDTH = 264, HUD_STAT_ROWS = 5, HUD_PAD = 12, HUD_ROW_HEIGHT = 28, HUD_ROW_GAP = 8,
  HUD_STATUS_ROWS = 6, HUD_STATUS_HEIGHT = 28, HUD_STATUS_GAP = 4,
  SKILL_CARD_WIDTH = 168, SKILL_CARD_HEIGHT = 152, SKILL_CARD_MIN_WIDTH = 104, SKILL_CARD_MIN_HEIGHT = 108,
  TOGGLE_WIDTH = 128, TOGGLE_HEIGHT = 48, TOGGLE_MIN_WIDTH = 80, TOGGLE_MIN_HEIGHT = 36,
  JOYSTICK_SIZE = 160, JOYSTICK_MIN_SIZE = 120, SKILL_BUTTON_SIZE = 108, SKILL_BUTTON_MIN_SIZE = 80,
  GM_WIDTH = 380, GM_PORTRAIT_MIN_WIDTH = 280, GM_HEIGHT = 520,
  GM_TOGGLE_WIDTH = 112, GM_TOGGLE_HEIGHT = 44, GM_TOGGLE_MIN_HEIGHT = 32, GAP = 12,
}

local function s4(base, scale, min_v) return math.max(min_v, round4(base * scale)) end

local function set_rect(rect, x, y, width, height)
  rect.x, rect.y, rect.w, rect.h = x, y, width, height
  return rect
end

---@return ClientUiRect
function Layout.new_rect() return { x = 0, y = 0, w = 0, h = 0 } end

---@param rect ClientUiRect
---@return number
function Layout.rect_right(rect) return rect.x + rect.w end

---@param rect ClientUiRect
---@return number
function Layout.rect_bottom(rect) return rect.y + rect.h end

---@return ClientUiLayoutFrame
function Layout.new_frame()
  return {
    scale = 1, core_scale = 1, is_wide = false, is_portrait = false,
    safe_x = 0, safe_bottom = 0, margin = 0, bottom_margin = 0, top_left_inset = 0, top_right_inset = 0,
    modal_top = 0, modal_avail_width = 0, modal_avail_height = 0,
    hud_top = 0, hud_pad = 12, hud_row_height = 28, hud_row_gap = 8,
    status_pad = 12, status_row_height = 28, status_row_gap = 4,
    hud_card = Layout.new_rect(), hud_status = Layout.new_rect(), hud_skill = Layout.new_rect(),
    leaderboard_toggle = Layout.new_rect(), joystick = Layout.new_rect(), skill_button = Layout.new_rect(),
    gm_drawer = Layout.new_rect(), gm_toggle = Layout.new_rect(),
    core_top_left = Layout.new_rect(), core_top_right = Layout.new_rect(),
  }
end

---按视口尺寸计算全部 UI 几何并写入调用方预分配的 frame，避免热路径临时表。
---@param sw number
---@param sh number
---@param frame ClientUiLayoutFrame
---@return boolean
function Layout.compute_into(sw, sh, frame)
  if not valid_resolution(sw) or not valid_resolution(sh) or type(frame) ~= "table" then return false end
  local raw_scale = math.min(sh / Layout.REFERENCE_HEIGHT, sw / 1728)
  local scale = math.max(Layout.MIN_SCALE, math.min(Layout.MAX_SCALE, raw_scale))
  local core_scale = math.min(sh / Layout.REFERENCE_HEIGHT, sw / Layout.REFERENCE_WIDTH, 1.0)
  local is_wide, is_portrait = (sw / sh) >= Layout.WIDE_ASPECT, sw < sh
  local safe_x = round4(is_wide and (sw * Layout.WIDE_SIDE_RATIO) or (sw * Layout.NARROW_SIDE_RATIO))
  local safe_bottom = round4(is_wide and (18 * scale) or 0)
  local tl = round4(math.max(Layout.CORE_LEFT_TOP_INSET * core_scale, sh * Layout.CORE_LEFT_TOP_RATIO))
  local tr = round4(math.max(Layout.CORE_RIGHT_TOP_INSET * core_scale, sh * Layout.CORE_RIGHT_TOP_RATIO))
  local margin, bmargin = round4(math.max(safe_x, 24 * scale)), round4(math.max(24 * scale, 16 * scale + safe_bottom))
  local gap, ipad = s4(Layout.GAP, scale, 8), s4(8, scale, 4)

  frame.scale, frame.core_scale, frame.is_wide, frame.is_portrait = scale, core_scale, is_wide, is_portrait
  frame.safe_x, frame.safe_bottom, frame.margin, frame.bottom_margin = safe_x, safe_bottom, margin, bmargin
  frame.top_left_inset, frame.top_right_inset = tl, tr
  frame.modal_top = math.max(tl, tr) + ipad
  frame.modal_avail_width, frame.modal_avail_height = sw - margin * 2, sh - frame.modal_top - bmargin

  -- 左侧核心 HUD（5 行常驻数值 + 6 行状态卡）与右上榜单开关/头顶技能卡（避免无技能隐藏时按钮位移）。
  local hud_top, hud_w, hpad = tl + ipad, round4(Layout.HUD_WIDTH * scale), s4(Layout.HUD_PAD, scale, 8)
  local rh, rgap = s4(Layout.HUD_ROW_HEIGHT, scale, 16), s4(Layout.HUD_ROW_GAP, scale, 4)
  local core_h = hpad * 2 + Layout.HUD_STAT_ROWS * rh + (Layout.HUD_STAT_ROWS - 1) * rgap
  local sth, stg = s4(Layout.HUD_STATUS_HEIGHT, scale, 16), s4(Layout.HUD_STATUS_GAP, scale, 4)
  local st_total = hpad * 2 + Layout.HUD_STATUS_ROWS * sth + (Layout.HUD_STATUS_ROWS - 1) * stg
  frame.hud_top, frame.hud_pad, frame.hud_row_height, frame.hud_row_gap = hud_top, hpad, rh, rgap
  frame.status_pad, frame.status_row_height, frame.status_row_gap = hpad, sth, stg
  set_rect(frame.hud_card, margin, hud_top, hud_w, core_h)
  set_rect(frame.hud_status, margin, hud_top + core_h + gap, hud_w, st_total)

  local L, rtop = Layout, tr + ipad
  local tw, th = s4(L.TOGGLE_WIDTH, scale, L.TOGGLE_MIN_WIDTH), s4(L.TOGGLE_HEIGHT, scale, L.TOGGLE_MIN_HEIGHT)
  set_rect(frame.leaderboard_toggle, sw - margin - tw, rtop, tw, th)
  local skw = s4(L.SKILL_CARD_WIDTH, scale, L.SKILL_CARD_MIN_WIDTH)
  local skh = s4(L.SKILL_CARD_HEIGHT, scale, L.SKILL_CARD_MIN_HEIGHT)
  set_rect(frame.hud_skill, sw - margin - skw, rtop + th + gap, skw, skh)

  -- 左下摇杆、右下圆形技能键、GM 抽屉（锚在 HUD 右侧同顶对齐）与顶部 CoreGui 禁区包络。
  local joy = round4(math.max(L.JOYSTICK_MIN_SIZE, L.JOYSTICK_SIZE * scale))
  local sbtn = round4(math.max(L.SKILL_BUTTON_MIN_SIZE, L.SKILL_BUTTON_SIZE * core_scale))
  set_rect(frame.joystick, margin, sh - bmargin - joy, joy, joy)
  set_rect(frame.skill_button, sw - margin - sbtn, sh - bmargin - sbtn, sbtn, sbtn)

  local gm_x = round4(L.rect_right(frame.hud_card) + gap)
  local avail = math.min(frame.leaderboard_toggle.x, frame.hud_skill.x) - gap - gm_x
  local gm_w
  if is_portrait then
    local upper = math.max(L.GM_PORTRAIT_MIN_WIDTH, math.min(avail, sw - margin * 2))
    gm_w = round4(math.max(L.GM_PORTRAIT_MIN_WIDTH, math.min(upper, L.GM_WIDTH * scale)))
    if gm_x + gm_w > sw - margin then gm_x = round4(math.max(margin, sw - margin - gm_w)) end
  else
    gm_w = round4(math.min(L.GM_WIDTH * scale, math.max(160, avail)))
  end
  set_rect(frame.gm_drawer, gm_x, hud_top, gm_w, round4(math.min(L.GM_HEIGHT * scale, sh - bmargin - hud_top)))
  local gmw, gmh = s4(L.GM_TOGGLE_WIDTH, scale, 80), s4(L.GM_TOGGLE_HEIGHT, scale, L.GM_TOGGLE_MIN_HEIGHT)
  set_rect(frame.gm_toggle, gm_x, hud_top, gmw, gmh)
  local clw = math.min(sw * 0.4, math.max(416 * core_scale, sw * 0.22))
  local crw = math.min(sw * 0.4, math.max(280 * core_scale, sw * 0.16))
  set_rect(frame.core_top_left, 0, 0, clw, tl)
  set_rect(frame.core_top_right, sw - crw, 0, crw, tr)
  return true
end

---模态面板外框：按可用安全区居中并钳制尺寸，写入独立输出矩形 out（不覆写 frame 字段）。
---@param frame ClientUiLayoutFrame
---@param design_width number
---@param design_height number
---@param out ClientUiRect
---@return ClientUiRect
function Layout.modal_frame(frame, design_width, design_height, out)
  local width = math.max(1, math.min(round4(design_width * frame.scale), frame.modal_avail_width))
  local height = math.max(1, math.min(round4(design_height * frame.scale), frame.modal_avail_height))
  local x = round4((frame.modal_avail_width - width) * 0.5 + frame.margin)
  local y = frame.modal_top
  if frame.modal_avail_height > height then y = y + round4((frame.modal_avail_height - height) * 0.5) end
  return set_rect(out, x, y, width, height)
end

return Layout
