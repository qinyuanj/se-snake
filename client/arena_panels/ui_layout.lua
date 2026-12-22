-- 客户端 UI 统一布局模型：多画幅双轴缩放、CoreGui 顶部禁区与安全区、战斗区与模态区几何。
--
-- 约定：
--   1. 动态节点在运行期统一纯 Lua 原地重排，禁止依赖声明式适配字段。
--   2. 缩放取双轴最小值并做上下限钳制；CoreGui 顶部禁区按实机校准包络换算。
--   3. 统一左上角逻辑坐标原点（x 向右、y 向下）；引擎左下原点由宿主适配层换算：
--      顶层节点 y_eui = 屏高 - 逻辑 y - 节点高；容器子节点 y_eui = 父高 - 局部逻辑 y - 节点高。
--   4. 本模块为纯 Lua 计算层，禁止引用任何引擎全局。
local LayoutUtil = require("client.arena_panels.layout_util")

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

local Layout = {}

local round4 = LayoutUtil.round4
local valid_resolution = LayoutUtil.valid_resolution

Layout.REFERENCE_WIDTH = 1920
Layout.REFERENCE_HEIGHT = 1080
Layout.MIN_SCALE = 0.55
Layout.MAX_SCALE = 1.35
Layout.WIDE_ASPECT = 1.95
Layout.WIDE_SIDE_RATIO = 0.045
Layout.NARROW_SIDE_RATIO = 0.025
-- CoreGui 顶部实机校准包络：左上 196px、右上 148px，并按屏高比例兜底。
Layout.CORE_LEFT_TOP_INSET = 196
Layout.CORE_RIGHT_TOP_INSET = 148
Layout.CORE_LEFT_TOP_RATIO = 0.18
Layout.CORE_RIGHT_TOP_RATIO = 0.135
-- 战斗区设计尺寸（基准 1920x1080）。
Layout.HUD_WIDTH = 264
Layout.HUD_STAT_ROWS = 5
Layout.HUD_PAD = 12
Layout.HUD_ROW_HEIGHT = 28
Layout.HUD_ROW_GAP = 8
Layout.HUD_STATUS_ROWS = 6
Layout.HUD_STATUS_HEIGHT = 28
Layout.HUD_STATUS_GAP = 4
Layout.SKILL_CARD_WIDTH = 168
Layout.SKILL_CARD_HEIGHT = 152
Layout.SKILL_CARD_MIN_WIDTH = 104
Layout.SKILL_CARD_MIN_HEIGHT = 108
Layout.TOGGLE_WIDTH = 128
Layout.TOGGLE_HEIGHT = 48
Layout.TOGGLE_MIN_WIDTH = 80
Layout.TOGGLE_MIN_HEIGHT = 36
Layout.JOYSTICK_SIZE = 160
Layout.JOYSTICK_MIN_SIZE = 120
Layout.SKILL_BUTTON_SIZE = 108
Layout.SKILL_BUTTON_MIN_SIZE = 80
Layout.GM_WIDTH = 380
Layout.GM_PORTRAIT_MIN_WIDTH = 280
Layout.GM_HEIGHT = 520
Layout.GM_TOGGLE_WIDTH = 112
Layout.GM_TOGGLE_HEIGHT = 44
Layout.GM_TOGGLE_MIN_HEIGHT = 32
Layout.GAP = 12

---@param value number
---@param lower number
---@param upper number
---@return number
local function clamp(value, lower, upper)
  if value < lower then
    return lower
  end
  if value > upper then
    return upper
  end
  return value
end

---@param rect ClientUiRect
---@param x number
---@param y number
---@param width number
---@param height number
---@return ClientUiRect
local function set_rect(rect, x, y, width, height)
  rect.x = x
  rect.y = y
  rect.w = width
  rect.h = height
  return rect
end

---@return ClientUiRect
function Layout.new_rect()
  return { x = 0, y = 0, w = 0, h = 0 }
end

---@param rect ClientUiRect
---@return number
function Layout.rect_right(rect)
  return rect.x + rect.w
end

---@param rect ClientUiRect
---@return number
function Layout.rect_bottom(rect)
  return rect.y + rect.h
end

---@return ClientUiLayoutFrame
function Layout.new_frame()
  return {
    scale = 1,
    core_scale = 1,
    is_wide = false,
    is_portrait = false,
    safe_x = 0,
    safe_bottom = 0,
    margin = 0,
    bottom_margin = 0,
    top_left_inset = 0,
    top_right_inset = 0,
    modal_top = 0,
    modal_avail_width = 0,
    modal_avail_height = 0,
    hud_top = 0,
    hud_pad = 12,
    hud_row_height = 28,
    hud_row_gap = 8,
    status_pad = 12,
    status_row_height = 28,
    status_row_gap = 4,
    hud_card = Layout.new_rect(),
    hud_status = Layout.new_rect(),
    hud_skill = Layout.new_rect(),
    leaderboard_toggle = Layout.new_rect(),
    joystick = Layout.new_rect(),
    skill_button = Layout.new_rect(),
    gm_drawer = Layout.new_rect(),
    gm_toggle = Layout.new_rect(),
    core_top_left = Layout.new_rect(),
    core_top_right = Layout.new_rect(),
  }
end

---按视口尺寸计算全部 UI 几何并写入调用方预分配的 frame，避免热路径临时表。
---@param sw number
---@param sh number
---@param frame ClientUiLayoutFrame
---@return boolean
function Layout.compute_into(sw, sh, frame)
  if not valid_resolution(sw) or not valid_resolution(sh) then
    return false
  end
  if type(frame) ~= "table" then
    return false
  end
  local scale = clamp(
    math.min(sh / Layout.REFERENCE_HEIGHT, sw / 1728),
    Layout.MIN_SCALE,
    Layout.MAX_SCALE
  )
  local core_scale = math.min(
    sh / Layout.REFERENCE_HEIGHT,
    sw / Layout.REFERENCE_WIDTH,
    1.0
  )
  local aspect = sw / sh
  local is_wide = aspect >= Layout.WIDE_ASPECT
  local is_portrait = sw < sh
  local safe_x = round4(is_wide and (sw * Layout.WIDE_SIDE_RATIO) or (sw * Layout.NARROW_SIDE_RATIO))
  local safe_bottom = round4(is_wide and (18 * scale) or 0)
  local top_left_inset = round4(math.max(
    Layout.CORE_LEFT_TOP_INSET * core_scale,
    sh * Layout.CORE_LEFT_TOP_RATIO
  ))
  local top_right_inset = round4(math.max(
    Layout.CORE_RIGHT_TOP_INSET * core_scale,
    sh * Layout.CORE_RIGHT_TOP_RATIO
  ))
  local margin = round4(math.max(safe_x, 24 * scale))
  local bottom_margin = round4(math.max(24 * scale, 16 * scale + safe_bottom))
  local gap = math.max(8, round4(Layout.GAP * scale))

  frame.scale = scale
  frame.core_scale = core_scale
  frame.is_wide = is_wide
  frame.is_portrait = is_portrait
  frame.safe_x = safe_x
  frame.safe_bottom = safe_bottom
  frame.margin = margin
  frame.bottom_margin = bottom_margin
  frame.top_left_inset = top_left_inset
  frame.top_right_inset = top_right_inset

  -- 模态区安全带：避开顶部左右 CoreGui 禁区与底部边距。
  local modal_top = math.max(top_left_inset, top_right_inset) + math.max(4, round4(8 * scale))
  frame.modal_top = modal_top
  frame.modal_avail_width = sw - margin * 2
  frame.modal_avail_height = sh - modal_top - bottom_margin

  -- 左侧核心 HUD：展开 5 行（积分、蛇身节、速度、体型、吸收），由行高与内边距精确派生卡高。
  local hud_top = top_left_inset + math.max(4, round4(8 * scale))
  local hud_width = round4(Layout.HUD_WIDTH * scale)
  local hud_pad = math.max(8, round4(Layout.HUD_PAD * scale))
  local hud_row_height = math.max(16, round4(Layout.HUD_ROW_HEIGHT * scale))
  local hud_row_gap = math.max(4, round4(Layout.HUD_ROW_GAP * scale))
  local hud_core_height = hud_pad * 2
    + Layout.HUD_STAT_ROWS * hud_row_height
    + (Layout.HUD_STAT_ROWS - 1) * hud_row_gap
  local status_pad = math.max(8, round4(Layout.HUD_PAD * scale))
  local status_height = math.max(16, round4(Layout.HUD_STATUS_HEIGHT * scale))
  local status_gap = math.max(4, round4(Layout.HUD_STATUS_GAP * scale))
  local status_total = status_pad * 2
    + Layout.HUD_STATUS_ROWS * status_height
    + (Layout.HUD_STATUS_ROWS - 1) * status_gap
  frame.hud_top = hud_top
  frame.hud_pad = hud_pad
  frame.hud_row_height = hud_row_height
  frame.hud_row_gap = hud_row_gap
  frame.status_pad = status_pad
  frame.status_row_height = status_height
  frame.status_row_gap = status_gap
  set_rect(frame.hud_card, margin, hud_top, hud_width, hud_core_height)
  set_rect(
    frame.hud_status,
    margin,
    hud_top + hud_core_height + gap,
    hud_width,
    status_total
  )

  -- 右上布局：榜单开关固定在右上 CoreGui 禁区正下方，头顶技能卡在其下方，避免无技能隐藏时按钮位移。
  local right_top = top_right_inset + math.max(4, round4(8 * scale))
  local toggle_width = math.max(Layout.TOGGLE_MIN_WIDTH, round4(Layout.TOGGLE_WIDTH * scale))
  local toggle_height = math.max(Layout.TOGGLE_MIN_HEIGHT, round4(Layout.TOGGLE_HEIGHT * scale))
  set_rect(
    frame.leaderboard_toggle,
    sw - margin - toggle_width,
    right_top,
    toggle_width,
    toggle_height
  )
  local skill_width = math.max(Layout.SKILL_CARD_MIN_WIDTH, round4(Layout.SKILL_CARD_WIDTH * scale))
  local skill_height = math.max(Layout.SKILL_CARD_MIN_HEIGHT, round4(Layout.SKILL_CARD_HEIGHT * scale))
  set_rect(
    frame.hud_skill,
    sw - margin - skill_width,
    right_top + toggle_height + gap,
    skill_width,
    skill_height
  )

  -- 左下摇杆与右下圆形技能键（统一左上角逻辑坐标，由宿主换算到引擎左下原点）。
  local joystick_size = round4(math.max(
    Layout.JOYSTICK_MIN_SIZE,
    Layout.JOYSTICK_SIZE * scale
  ))
  set_rect(
    frame.joystick,
    margin,
    sh - bottom_margin - joystick_size,
    joystick_size,
    joystick_size
  )
  local skill_button_size = round4(math.max(
    Layout.SKILL_BUTTON_MIN_SIZE,
    Layout.SKILL_BUTTON_SIZE * core_scale
  ))
  set_rect(
    frame.skill_button,
    sw - margin - skill_button_size,
    sh - bottom_margin - skill_button_size,
    skill_button_size,
    skill_button_size
  )

  -- GM 抽屉：锚在左侧 HUD 卡片右侧同顶对齐；避让右侧榜单/技能卡与左下摇杆独占热区。
  local right_hud_left = math.min(frame.leaderboard_toggle.x, frame.hud_skill.x)
  local gm_x = round4(Layout.rect_right(frame.hud_card) + gap)
  local avail_between = right_hud_left - gap - gm_x
  local gm_width
  if is_portrait then
    local upper = math.max(Layout.GM_PORTRAIT_MIN_WIDTH, math.min(avail_between, sw - margin * 2))
    gm_width = round4(clamp(Layout.GM_WIDTH * scale, Layout.GM_PORTRAIT_MIN_WIDTH, upper))
    if gm_x + gm_width > sw - margin then
      gm_x = round4(math.max(margin, sw - margin - gm_width))
    end
  else
    gm_width = round4(math.min(Layout.GM_WIDTH * scale, math.max(160, avail_between)))
  end
  local gm_max_height = sh - bottom_margin - hud_top
  local gm_height = round4(math.min(Layout.GM_HEIGHT * scale, gm_max_height))
  local gm_toggle_width = math.max(80, round4(Layout.GM_TOGGLE_WIDTH * scale))
  local gm_toggle_height = math.max(Layout.GM_TOGGLE_MIN_HEIGHT, round4(Layout.GM_TOGGLE_HEIGHT * scale))
  set_rect(frame.gm_drawer, gm_x, hud_top, gm_width, gm_height)
  set_rect(frame.gm_toggle, gm_x, hud_top, gm_toggle_width, gm_toggle_height)

  -- 顶部 CoreGui 禁区包络（模态与 HUD 必须避让）。
  local core_left_width = math.min(sw * 0.4, math.max(416 * core_scale, sw * 0.22))
  local core_right_width = math.min(sw * 0.4, math.max(280 * core_scale, sw * 0.16))
  set_rect(frame.core_top_left, 0, 0, core_left_width, top_left_inset)
  set_rect(frame.core_top_right, sw - core_right_width, 0, core_right_width, top_right_inset)
  return true
end

---按视口尺寸计算全部 UI 几何并返回新表（供离线测试与工具使用）。
---@param sw number
---@param sh number
---@return ClientUiLayoutFrame?
function Layout.compute(sw, sh)
  local frame = Layout.new_frame()
  if not Layout.compute_into(sw, sh, frame) then
    return nil
  end
  return frame
end

---模态面板外框：按可用安全区居中并钳制尺寸，写入独立输出矩形 out（不覆写 frame 字段）。
---@param frame ClientUiLayoutFrame
---@param design_width number
---@param design_height number
---@param out ClientUiRect
---@return ClientUiRect
function Layout.modal_frame(frame, design_width, design_height, out)
  local scale = frame.scale
  local width = math.min(round4(design_width * scale), frame.modal_avail_width)
  if width < 1 then
    width = 1
  end
  local height = math.min(round4(design_height * scale), frame.modal_avail_height)
  if height < 1 then
    height = 1
  end
  local x = round4((frame.modal_avail_width - width) * 0.5 + frame.margin)
  local y = frame.modal_top
  if frame.modal_avail_height > height then
    y = frame.modal_top + round4((frame.modal_avail_height - height) * 0.5)
  end
  return set_rect(out, x, y, width, height)
end

return Layout
