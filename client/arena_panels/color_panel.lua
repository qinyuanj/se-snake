-- 进房选色面板：全屏 14588 遮罩 + 明亮 31003 底板 + 12 张 11081 奶白子卡。
-- 单击圆形色块或配色按钮均即刻发送 SELECT_COLOR，只消费服务端快照确认生效配色。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local ArenaViewApi = require("client.arena_view.api")
local Spoke = require("common.packages.spoke.api")
local Tokens = require("client.arena_panels.ui_tokens")
local Layout = require("client.arena_panels.ui_layout")
local PanelBase = require("client.arena_panels.panel_base")

local COLOR_COUNT, SHARED_PALETTE = Kernel.Config.PALETTE.COLOR_COUNT, ArenaViewApi.Config.PALETTE
local LIMITS, PLAYER_KIND = Protocol.LIMITS, Protocol.ENTITY_KINDS.PLAYER
local expect, place, s4, font, max1 = PanelBase.expect, PanelBase.place, PanelBase.s4, PanelBase.font, PanelBase.max1
local round4, set_visible_list = Layout.Util.round4, PanelBase.set_visible_list
local REQUIRED_METHODS = { "create_label", "create_image", "create_button" }
local STATUS_PROMPT, STATUS_PENDING = "请选择蛇体配色", "已提交配色，等待服务端确认"

local COLORS, CONFIRMED_TEXT, seen_rgb = {}, {}, {}
if #SHARED_PALETTE ~= COLOR_COUNT then error("共享配色数量必须与 Config.PALETTE.COLOR_COUNT 一致", 2) end
for i = 1, COLOR_COUNT do
  local src = SHARED_PALETTE[i]
  local rgb = type(src) == "table" and src.rgb or nil
  if type(src) ~= "table" or src.index ~= i or type(src.name) ~= "string" or #src.name == 0
    or type(rgb) ~= "table" or math.type(rgb.r) ~= "integer"
    or math.type(rgb.g) ~= "integer" or math.type(rgb.b) ~= "integer"
  then
    error("共享配色第 " .. tostring(i) .. " 项格式无效", 2)
  end
  local r, g, b = rgb.r, rgb.g, rgb.b
  local key = tostring(r) .. "," .. tostring(g) .. "," .. tostring(b)
  if r < 0 or r > 255 or g < 0 or g > 255 or b < 0 or b > 255 or seen_rgb[key] then
    error("共享配色须为 0-255 的彼此可区分颜色: " .. tostring(src.name), 2)
  end
  seen_rgb[key], COLORS[i] = true, { label = src.name, r = r, g = g, b = b }
  CONFIRMED_TEXT[i] = "当前配色：" .. src.name
end

---@class ClientColorPanel: ClientPanelRuntime
---@field _m table
---@field _revision SpokeState
---@field _visible SpokeState
---@field _modal_rect ClientUiRect
---@field _chrome ClientPanelNode[]
---@field _options table[]
local ColorPanel = {}
ColorPanel.__index = ColorPanel
PanelBase.bind_runtime(ColorPanel)

local function write_selection(panel, pending, confirmed)
  local m = panel._m
  local b = m.backing
  if b.pending_color_index == pending and b.confirmed_color_index == confirmed then return false end
  local selected = pending or confirmed
  b.pending_color_index, b.confirmed_color_index, b.selected_color_index = pending, confirmed, selected
  b.visible = confirmed == nil
  b.status_text = pending ~= nil and STATUS_PENDING or (confirmed and CONFIRMED_TEXT[confirmed] or STATUS_PROMPT)
  local enabled = b.visible and pending == nil
  for i = 1, COLOR_COUNT do m.colors[i].selected, m.colors[i].enabled = selected == i, enabled end
  PanelBase.bump(panel._revision)
  return true
end

---@param factory ClientPanelFactory
---@param options table?
---@return ClientColorPanel
function ColorPanel.new(factory, options)
  local colors, views = {}, {}
  for i, def in ipairs(COLORS) do
    local e = { index = i, label = def.label, r = def.r, g = def.g, b = def.b, selected = false, enabled = true }
    colors[i], views[i] = e, PanelBase.readonly(e)
  end
  local backing = {
    visible = true, selected_color_index = nil, pending_color_index = nil, confirmed_color_index = nil,
    status_text = STATUS_PROMPT, colors = PanelBase.readonly(views),
  }
  return PanelBase.base(factory, "ColorPanel", REQUIRED_METHODS, {
    _m = {
      backing = backing, colors = colors,
      account_id = type(options) == "table" and options.local_account_id or nil,
      on_select = type(options) == "table" and options.on_select or nil,
    },
    _view = PanelBase.readonly(backing), _revision = Spoke.State.new(0), _visible = Spoke.State.new(),
    _modal_rect = Layout.new_rect(), _chrome = {}, _options = {},
  }, ColorPanel)
end

---@return ClientColorPanel
function ColorPanel:Init()
  if not PanelBase.begin_init(self) then return self end
  local mask, bg = PanelBase.modal_shell(self, "color", nil, "direct")
  local Z, F, C, cl = Tokens.Z.MODAL_LABEL, Tokens.FONT_SIZE, Tokens.COLOR, PanelBase.create_label
  self._chrome = {
    mask, bg,
    cl(self, "color_title", bg, C.TEXT_DARK, true, F.TITLE, "center", Z, "选择蛇体配色", "direct"),
    cl(self, "color_hint", bg, C.TEXT_SUB, false, F.CAPTION, "center", Z,
      "选好配色后由服务端确认入场，同一会话复活沿用所选配色", "direct"),
    cl(self, "color_status", bg, C.TEXT_GOLD, true, F.CAPTION, "center", Z, "", "direct_text"),
  }
  for i, def in ipairs(COLORS) do
    local p = "color_" .. tostring(i)
    local card = PanelBase.create_image(self, p .. "_card", PanelBase.card_opts(bg, C.CARD_CREAM), "direct")
    local swatch = PanelBase.create_image(self, p .. "_swatch", {
      parent = card, image = Tokens.ASSET.CIRCLE, touch_enabled = true,
      swallow_touch = true, z_order = Tokens.Z.MODAL_CONTENT,
    }, "direct")
    if swatch.set_color ~= nil then swatch:set_color(def.r, def.g, def.b) end
    if swatch.set_disabled ~= nil then swatch:set_disabled(true) end
    local btn = PanelBase.create_button(self, p .. "_button", {
      parent = card, image = Tokens.ASSET.ROUND_RECT, color = C.BTN_BLUE, press_color = C.BTN_BLUE_PRESS,
      disable_color = C.BTN_DISABLED, text = def.label, text_color = C.BTN_BLUE_TEXT, bold = true,
      font_size = F.BUTTON, stretch = Tokens.STRETCH.BUTTON, z_order = Tokens.Z.MODAL_CONTENT, disabled = true,
    }, def.label, "direct", false)
    if btn.set_disabled ~= nil then btn:set_disabled(true) end
    local idx = i

    local function trigger()
      local e = self._view.colors[idx]
      if not self._disposed and self._visible:now() and e ~= nil and e.enabled and self._m.on_select ~= nil then
        self._m.on_select(idx)
      end
    end
    if swatch.on_click ~= nil then swatch:on_click(trigger) end
    if btn.on_click ~= nil then btn:on_click(trigger) end
    self._options[i] = { card = card, swatch = swatch, button = btn, nodes = { card, swatch, btn } }
  end
  self._initialized = true
  return self
end

local function layout_nodes(self, sw, sh)
  Layout.compute_into(sw, sh, self._frame)
  local f, portrait, ch = self._frame, sw < sh, self._chrome
  local scale = f.scale
  local modal = Layout.modal_frame(f, portrait and 680 or 1080, 600, self._modal_rect)
  local pad, tf, hf = s4(32, scale, 16), font(Tokens.FONT_SIZE.TITLE, scale), font(Tokens.FONT_SIZE.CAPTION, scale)
  local bf, th, hh = font(Tokens.FONT_SIZE.BUTTON, scale), s4(44, scale, tf + 8), s4(28, scale, hf + 6)
  local sth, sgap, cgap, cpad = s4(32, scale, hf + 8), s4(16, scale, 8), s4(12, scale, 8), s4(8, scale, 4)
  local cols = portrait and 3 or 4
  local rows = math.floor((COLOR_COUNT + cols - 1) / cols)
  local fixed_h = pad * 2 + th + hh + sgap * 2 + sth + (rows - 1) * cgap
  local cell_h = math.min(s4(68, scale, 44), math.max(44, math.floor((f.modal_avail_height - fixed_h) / rows)))
  local panel_h, panel_y = fixed_h + rows * cell_h, f.modal_top
  if f.modal_avail_height > panel_h then panel_y = panel_y + round4((f.modal_avail_height - panel_h) * 0.5) end
  expect(self, ch[1], "set_size", sw, sh)
  expect(self, ch[1], "set_position", 0, 0, sh)
  place(self, ch[2], modal.x, panel_y, modal.w, panel_h, nil, sh)

  local inner_w = max1(modal.w - pad * 2)
  place(self, ch[3], pad, pad, inner_w, th, tf)
  place(self, ch[4], pad, pad + th, inner_w, hh, hf)
  local grid_y, cell_w = pad + th + hh + sgap, math.floor((inner_w - cgap * (cols - 1)) / cols)
  local cin_h = math.max(24, cell_h - cpad * 2)
  local sw_sz, sw_gap = math.max(20, math.min(round4(40 * scale), cin_h)), s4(8, scale, 4)
  local btn_h, btn_w = math.max(28, math.min(round4(44 * scale), cin_h)), max1(cell_w - cpad * 2 - sw_sz - sw_gap)
  for i = 1, #self._options do
    local opt, col, row = self._options[i], (i - 1) % cols, math.floor((i - 1) / cols)
    place(self, opt.card, pad + col * (cell_w + cgap), grid_y + row * (cell_h + cgap), cell_w, cell_h)
    place(self, opt.swatch, cpad, math.floor((cell_h - sw_sz) * 0.5), sw_sz, sw_sz)
    place(self, opt.button, cpad + sw_sz + sw_gap, math.floor((cell_h - btn_h) * 0.5), btn_w, btn_h, bf)
  end
  place(self, ch[5], pad, panel_h - pad - sth, inner_w, sth, hf)
end

local function project(self, width, height, visible)
  if width == nil then
    width, height = self._width:now(), self._height:now()
    visible = self._visible:now() == true and self._view.confirmed_color_index == nil
  end
  PanelBase.apply_layout(self, width, height, layout_nodes)
  local view = self._view
  local disabled, selected = not visible or view.pending_color_index ~= nil, view.selected_color_index
  set_visible_list(self, self._chrome, visible)
  for i = 1, #self._options do
    local opt = self._options[i]
    set_visible_list(self, opt.nodes, visible)
    if opt.swatch.set_disabled ~= nil then expect(self, opt.swatch, "set_disabled", disabled) end
    if opt.button.set_disabled ~= nil then expect(self, opt.button, "set_disabled", disabled) end
    if opt.card.set_rgba ~= nil then
      expect(self, opt.card, "set_rgba", i == selected and Tokens.COLOR.CARD_SELECTED or Tokens.COLOR.CARD_CREAM)
    end
  end
  expect(self, self._chrome[5], "set_text", view.status_text)
end

---@param source table?
---@return table
function ColorPanel:Update(source)
  if self._disposed then return self._view end
  PanelBase.assert_init(self, "ColorPanel")
  local snake = PanelBase.find_local_snake(source, self._m.account_id)
  if snake ~= nil and snake.kind == PLAYER_KIND
    and PanelBase.is_int_range(snake.color_index, LIMITS.MIN_COLOR_INDEX, LIMITS.MAX_COLOR_INDEX)
  then
    local pending = self._m.backing.pending_color_index
    if pending == snake.color_index then pending = nil end
    write_selection(self, pending, snake.color_index)
  end
  if self._visible:now() == nil then self._visible:set(true) end
  PanelBase.sync(self, project)
  return self._view
end

---@param color_index integer
---@param request_id string
---@return boolean
function ColorPanel:begin_select(color_index, request_id)
  if self._disposed then return false end
  PanelBase.assert_init(self, "ColorPanel")
  local b = self._m.backing
  if self._visible:now() == false or b.confirmed_color_index ~= nil or b.pending_color_index ~= nil
    or type(request_id) ~= "string" or #request_id == 0
    or not PanelBase.is_int_range(color_index, LIMITS.MIN_COLOR_INDEX, LIMITS.MAX_COLOR_INDEX)
  then
    return false
  end
  write_selection(self, color_index, b.confirmed_color_index)
  self._visible:set(true)
  PanelBase.sync(self, project)
  return true
end

---@param visible boolean
---@return boolean
function ColorPanel:set_visible(visible) return PanelBase.set_visible(self, "ColorPanel", visible, project) end

---@param sw number
---@param sh number
---@return boolean
function ColorPanel:Relayout(sw, sh) return PanelBase.relayout(self, sw, sh, project, "ColorPanel", true) end

---@param builder ClientPanelScope
function ColorPanel:attach_spoke(builder)
  PanelBase.assert_init(self, "ColorPanel", "选色面板")
  local visible = builder:call(Spoke.Memo.new(function(memo)
    memo:d(self._revision)
    return memo:d(self._visible) == true and self._view.confirmed_color_index == nil
  end))
  PanelBase.effect(self, builder, function(panel, effect)
    effect:d(panel._revision)
    project(panel, effect:d(panel._width), effect:d(panel._height), effect:d(visible))
  end)
end

return ColorPanel
