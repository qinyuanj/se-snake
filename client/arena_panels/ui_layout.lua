-- 客户端 UI 统一布局模型：多画幅双轴缩放、CoreGui 顶部禁区与安全区、战斗区与模态区几何。
--
-- 约定：
--   1. 动态节点在运行期统一纯 Lua 原地重排，禁止依赖声明式适配字段。
--   2. 缩放取双轴最小值并做上下限钳制；CoreGui 顶部禁区按实机校准包络换算。
--   3. 统一左上角逻辑坐标原点（x 向右、y 向下）；引擎左下原点由宿主适配层换算：
--      顶层节点 y_eui = 屏高 - 逻辑 y - 节点高；容器子节点 y_eui = 父高 - 局部逻辑 y - 节点高。
--   4. 本模块为纯 Lua 计算层，禁止引用任何引擎全局。
local LayoutUtil = require("client.arena_panels.layout_util")
local ReviveConfig = require("client.arena_panels.revive_config")
local Tokens = require("client.arena_panels.ui_tokens")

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

---@class ClientReviveLayout
---@field viewport ClientUiLayoutFrame
---@field title_font integer
---@field body_font integer
---@field caption_font integer
---@field screen ClientUiRect
---@field countdown_card ClientUiRect
---@field countdown_caption ClientUiRect
---@field countdown_value ClientUiRect
---@field countdown_effect ClientUiRect
---@field shop_title ClientUiRect
---@field shop_card ClientUiRect
---@field shop_rows table<string, ClientUiRect>[]
---@field mode_rows table<string, ClientUiRect>[]
---@field feedback_text ClientUiRect

---@return ClientReviveLayout
function Layout.new_revive_frame()
  local rect = Layout.new_rect
  local shop_rows, mode_rows = {}, {}
  for i = 1, #ReviveConfig.SHOP_ROWS do
    shop_rows[i] = {
      name = rect(), price_icon = rect(), price = rect(), level = rect(), status = rect(), button = rect(),
    }
  end
  for i = 1, #ReviveConfig.MODE_ROWS do
    mode_rows[i] = {
      card = rect(), label = rect(), price_icon = rect(), price = rect(),
      effect = rect(), status = rect(), button = rect(),
    }
  end
  return {
    viewport = Layout.new_frame(),
    title_font = 0, body_font = 0, caption_font = 0,
    screen = rect(),
    countdown_card = rect(), countdown_caption = rect(), countdown_value = rect(), countdown_effect = rect(),
    shop_title = rect(), shop_card = rect(), shop_rows = shop_rows,
    mode_rows = mode_rows, feedback_text = rect(),
  }
end

local HEADER_HEIGHT = 36
local COUNTDOWN_EFFECT_HEIGHT = 28
local MODE_CARD_HEIGHT = 224
local MODE_TITLE_HEIGHT = 36
local MODE_PRICE_HEIGHT = 28
local MODE_EFFECT_HEIGHT = 28
local SHOP_TITLE_HEIGHT = 36
local SHOP_ROW_HEIGHT = 44
local FEEDBACK_HEIGHT = 32
local GAP_SM = 8
local GAP_MD = 12
local GAP_LG = 16
local CARD_PAD = 12
local CARD_GAP = 4
local BUTTON_HEIGHT = 44
local MIN_BUTTON_HEIGHT = 36
local SHOP_BUTTON_WIDTH = 220
local COUNTDOWN_CAPTION_WIDTH = 208
local COUNTDOWN_VALUE_WIDTH = 120
local INLINE_GAP = 8
local MIN_FONT_SIZE = 12
local DIGIT_WIDTH_EM = 0.6
-- #158 实测 1280×720 与 1345×1009 两张截图按 EUI 宽 1920 换算，原生购物车右缘约 136、底缘约 412。
local CART_RIGHT = 136
local CART_BOTTOM = 412

---@param sw number
---@param sh number
---@param out ClientReviveLayout
---@return boolean
function Layout.compute_revive_into(sw, sh, out)
  local frame = out.viewport
  if not Layout.compute_into(sw, sh, frame) then return false end
  local scale = frame.scale
  local scaled_font = LayoutUtil.scaled_font
  set_rect(out.screen, 0, 0, sw, sh)

  -- 复活界面字号整体上调两档受控字阶（4px 栅格：24->32、20->28、16->24）。
  local title_font = scaled_font(Tokens.FONT_SIZE.TITLE, scale, MIN_FONT_SIZE)
  local body_font = scaled_font(Tokens.FONT_SIZE.HEADING, scale, MIN_FONT_SIZE)
  local caption_font = scaled_font(Tokens.FONT_SIZE.SUBTITLE, scale, MIN_FONT_SIZE)

  out.title_font = title_font
  out.body_font = body_font
  out.caption_font = caption_font

  local gap_sm = math.max(8, round4(GAP_SM * scale))
  local gap_md = math.max(8, round4(GAP_MD * scale))
  local gap_lg = math.max(8, round4(GAP_LG * scale))
  local card_pad = math.max(8, round4(CARD_PAD * scale))
  local card_gap = math.max(4, round4(CARD_GAP * scale))
  local inline_gap = math.max(4, round4(INLINE_GAP * scale))

  local shop_title_h = math.max(round4(SHOP_TITLE_HEIGHT * scale), title_font + 4)
  local shop_row_h = math.max(MIN_BUTTON_HEIGHT, round4(SHOP_ROW_HEIGHT * scale), body_font + 12)
  local row_gap = card_gap
  local shop_card_h = card_pad * 2 + #out.shop_rows * shop_row_h + (#out.shop_rows - 1) * row_gap

  local countdown_header_h = math.max(round4(HEADER_HEIGHT * scale), title_font + 4)
  local countdown_effect_h = math.max(round4(COUNTDOWN_EFFECT_HEIGHT * scale), caption_font + 4)
  local countdown_card_h = card_pad * 2 + countdown_header_h + card_gap + countdown_effect_h

  local mode_title_h = math.max(round4(MODE_TITLE_HEIGHT * scale), title_font + 4)
  local mode_price_h = math.max(round4(MODE_PRICE_HEIGHT * scale), round4(caption_font + Tokens.GRID))
  local mode_effect_h = math.max(round4(MODE_EFFECT_HEIGHT * scale), caption_font + 4)
  local mode_status_h = mode_effect_h
  local button_h = math.max(MIN_BUTTON_HEIGHT, round4(BUTTON_HEIGHT * scale), body_font + 12)
  local mode_card_h = math.max(
    round4(MODE_CARD_HEIGHT * scale),
    card_pad * 2 + mode_title_h + mode_price_h + mode_effect_h + mode_status_h + button_h + card_gap * 4
  )
  local feedback_h = math.max(round4(FEEDBACK_HEIGHT * scale), body_font + 4)
  local content_h = countdown_card_h + gap_lg + shop_title_h + gap_sm + shop_card_h
    + gap_md + mode_card_h + gap_sm + feedback_h
  local avail_h = frame.modal_avail_height
  local content_top = frame.modal_top
  if avail_h > content_h then
    content_top = content_top + math.floor((avail_h - content_h) * 0.5)
  elseif sh > content_h then
    content_top = math.floor((sh - content_h) * 0.5)
  end

  local content_x = frame.margin
  local cart_scale = sw / Layout.REFERENCE_WIDTH
  if content_top < CART_BOTTOM * cart_scale + gap_sm then
    content_x = math.max(content_x, round4(CART_RIGHT * cart_scale) + gap_sm)
  end
  local inner_w = math.max(1, frame.modal_avail_width - (content_x - frame.margin))
  local countdown_y = content_top
  local shop_title_y = countdown_y + countdown_card_h + gap_lg
  local shop_card_y = shop_title_y + shop_title_h + gap_sm
  local mode_y = shop_card_y + shop_card_h + gap_md
  local feedback_y = mode_y + mode_card_h + gap_sm

  set_rect(out.shop_title, content_x, shop_title_y, inner_w, shop_title_h)
  set_rect(out.shop_card, content_x, shop_card_y, inner_w, shop_card_h)
  local shop_row_w = math.max(1, inner_w - card_pad * 2)
  local shop_button_w = math.min(math.floor(shop_row_w), math.max(64, math.floor(round4(SHOP_BUTTON_WIDTH * scale))))
  local col_gap = math.max(4, round4(GAP_SM * scale))
  local columns_rem = math.max(4, shop_row_w - shop_button_w - col_gap * 4)
  local shop_icon_size = round4(body_font + Tokens.GRID)
  local full_price_w = shop_icon_size + card_gap + round4(body_font * ReviveConfig.SHOP_PRICE_DIGITS) + Tokens.GRID
  local price_w = math.min(full_price_w, round4(columns_rem * 0.4))
  local other_w = columns_rem - price_w
  local name_w = round4(other_w * 0.32)
  local level_w = round4(other_w * 0.22)
  local status_w = other_w - name_w - level_w
  local name_x = card_pad
  local price_x = name_x + name_w + col_gap
  local amount_x = price_x + shop_icon_size + card_gap
  local level_x = price_x + price_w + col_gap
  local status_x = level_x + level_w + col_gap
  local shop_button_x = card_pad + shop_row_w - shop_button_w
  local shop_rows = out.shop_rows
  for i = 1, #shop_rows do
    local row = shop_rows[i]
    local row_y = card_pad + (i - 1) * (shop_row_h + row_gap)
    set_rect(row.name, name_x, row_y, name_w, shop_row_h)
    local icon_y = row_y + (shop_row_h - shop_icon_size) * 0.5
    set_rect(row.price_icon, price_x, icon_y, shop_icon_size, shop_icon_size)
    set_rect(row.price, amount_x, row_y, price_w - shop_icon_size - card_gap, shop_row_h)
    set_rect(row.level, level_x, row_y, level_w, shop_row_h)
    set_rect(row.status, status_x, row_y, status_w, shop_row_h)
    set_rect(row.button, shop_button_x, row_y, shop_button_w, shop_row_h)
  end

  set_rect(out.countdown_card, content_x, countdown_y, inner_w, countdown_card_h)
  local countdown_inner_w = math.max(1, math.floor(inner_w) - math.floor(card_pad * 2))
  local countdown_caption_w = math.floor(math.min(round4(COUNTDOWN_CAPTION_WIDTH * scale), countdown_inner_w))
  local countdown_value_w = math.floor(math.min(
    round4(COUNTDOWN_VALUE_WIDTH * scale),
    math.max(1, countdown_inner_w - countdown_caption_w - inline_gap)
  ))
  local countdown_value_x = card_pad + countdown_caption_w + inline_gap
  local countdown_effect_y = card_pad + countdown_header_h + card_gap
  set_rect(out.countdown_caption, card_pad, card_pad, countdown_caption_w, countdown_header_h)
  set_rect(out.countdown_value, countdown_value_x, card_pad, countdown_value_w, countdown_header_h)
  set_rect(out.countdown_effect, card_pad, countdown_effect_y, countdown_inner_w, countdown_effect_h)

  local mode_rows = out.mode_rows
  local mode_count = #mode_rows
  local mode_gap = gap_md
  local mode_card_w = math.max(1, math.floor((inner_w - mode_gap * (mode_count - 1)) / mode_count))
  local mode_inner_w = math.max(1, mode_card_w - card_pad * 2)
  local mode_card_x = content_x
  for i, def in ipairs(ReviveConfig.MODE_ROWS) do
    local row = assert(mode_rows[i])
    set_rect(row.card, mode_card_x, mode_y, mode_card_w, mode_card_h)
    set_rect(row.label, card_pad, card_pad, mode_inner_w, mode_title_h)
    local price_y = card_pad + mode_title_h + card_gap
    local digits_w = caption_font * #def.price_text
    local icon_x = round4((mode_card_w - mode_price_h - card_gap - digits_w * DIGIT_WIDTH_EM) * 0.5)
    set_rect(row.price_icon, icon_x, price_y, mode_price_h, mode_price_h)
    local amount_w = round4(digits_w) + Tokens.GRID
    set_rect(row.price, icon_x + mode_price_h + card_gap, price_y, amount_w, mode_price_h)
    local effect_y = price_y + mode_price_h + card_gap
    set_rect(row.effect, card_pad, effect_y, mode_inner_w, mode_effect_h)
    local status_y = effect_y + mode_effect_h + card_gap
    set_rect(row.status, card_pad, status_y, mode_inner_w, mode_status_h)
    local button_y = status_y + mode_status_h + card_gap
    set_rect(row.button, card_pad, button_y, mode_inner_w, button_h)
    mode_card_x = mode_card_x + mode_card_w + mode_gap
  end

  set_rect(out.feedback_text, content_x, feedback_y, inner_w, feedback_h)
  return true
end

return Layout
