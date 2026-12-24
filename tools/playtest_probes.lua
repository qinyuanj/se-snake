-- 实机探针 Lua 代码字符串：仅经 editor-cli exec 在对应平台沙箱同步求值。
local M = {}

M.MOUNT_CODE = "local B = require('client.gate.api').Bootstrap; return B.view() ~= nil and B.input() ~= nil"
M.TICK_CODE = "local v = require('client.gate.api').Bootstrap.view(); return v and v.latest_tick or nil"
M.BUILD_MODE_CODE = "return require('common.arena_rules.api').DevConfig.GM_ENABLED == true"

-- 同时读取 EUI 设备分辨率、根节点设计尺寸与相机视口尺寸，全部只读且不依赖新增导出。
M.RESOLUTION_CODE = [[
local eui = game:GetService('Players').LocalPlayer.PlayerGui.EuiManager
local function size_xy(v)
  if v == nil then return nil end
  return tonumber(v.x or v.X or v.Width), tonumber(v.y or v.Y or v.Height)
end
local dw, dh = size_xy(eui:GetDeviceResolution())
local rw, rh = size_xy(eui:GetRootNode().Size)
local vw, vh = nil, nil
local ok_cam, cam_svc = pcall(function() return game:GetService('CameraService') end)
if ok_cam and cam_svc ~= nil then vw, vh = size_xy(cam_svc.ViewportSize) end
if vw == nil or vh == nil then
  local ok_w, w = pcall(function() return game:GetService('World') end)
  if ok_w and w ~= nil and w.CurrentCamera ~= nil then vw, vh = size_xy(w.CurrentCamera.ViewportSize) end
end
return { device_width = dw, device_height = dh, root_width = rw, root_height = rh, camera_width = vw, camera_height = vh }
]]

M.GOODS_CODE = [[
local GoodsCatalog = require('server.gate.goods_catalog')
local CommodityService = game:GetService('CommodityService')
local entries = GoodsCatalog.list()
local items = {}
local all_ok = type(entries) == 'table' and #entries == 7
for _, entry in ipairs(entries or {}) do
  local ok, info = pcall(function() return CommodityService:GetGoodsInfo(entry.raw_id) end)
  local item = { product = tostring(entry.product), raw_id = tostring(entry.raw_id), ok = false }
  if not ok then
    item.reason = 'GetGoodsInfo 查询异常: ' .. tostring(info)
  elseif type(info) ~= 'table' then
    item.reason = '商品不存在或返回非表'
  elseif info.RawId ~= nil and info.RawId ~= entry.raw_id then
    item.reason = 'RawId 不匹配: ' .. tostring(info.RawId)
  elseif info.IsForSale ~= true then
    item.reason = '商品未在售 (IsForSale=' .. tostring(info.IsForSale) .. ')'
  else
    item.ok = true
  end
  if not item.ok then all_ok = false end
  items[#items + 1] = item
end
return { ok = all_ok and #items == 7, total = #items, items = items }
]]

M.PROD_SERVER_CODE = [[
local Kernel = require('common.arena_rules.api')
local Protocol = require('common.arena_messages.api').Protocol
local in_protocol_channels = false
for _, channel_name in pairs(Protocol.CHANNELS) do
  if channel_name == Kernel.DevConfig.GM_CHANNEL then in_protocol_channels = true end
end
return {
  gm_enabled = Kernel.DevConfig.GM_ENABLED == true,
  dev_channel_in_protocol_channels = in_protocol_channels,
  gm_channel = Kernel.DevConfig.GM_CHANNEL,
}
]]

local FIND_LOCAL_SNIPPET = table.concat({
  "local function find_local(view)",
  "  if type(view) ~= 'table' or type(view.snakes) ~= 'table' then return nil end",
  "  for _, s in ipairs(view.snakes) do",
  "    if s.entity_id == view.local_entity_id then return s end",
  "  end",
  "  return nil",
  "end",
}, "\n")

M.PROD_ENTER_CODE = table.concat({
  "local Bootstrap = require('client.gate.api').Bootstrap",
  FIND_LOCAL_SNIPPET,
  "local s = find_local(Bootstrap.view())",
  "if s == nil and Bootstrap.input() ~= nil then",
  "  pcall(function() Bootstrap.input():select_color(3) end)",
  "end",
  "s = find_local(Bootstrap.view())",
  "return { has_snake = s ~= nil, score = s and s.score or nil, heading_rad = s and s.heading_rad or nil }",
}, "\n")

M.PROD_PRECHECK_CODE = table.concat({
  "local Kernel = require('common.arena_rules.api')",
  "local Bootstrap = require('client.gate.api').Bootstrap",
  "local root = game:GetService('Players').LocalPlayer.PlayerGui.EuiManager:GetRootNode()",
  "local descendants = root:GetDescendants() or {}",
  "local gm_count = 0",
  "local gm_names = {}",
  "for _, node in ipairs(descendants) do",
  "  if type(node.Name) == 'string' and node.Name:sub(1, 3) == 'gm_' then",
  "    gm_count = gm_count + 1",
  "    if #gm_names < 8 then gm_names[#gm_names + 1] = node.Name end",
  "  end",
  "end",
  "local send_ok, send_err = Bootstrap.send_gm({ action = 'score.set', value = 99999 })",
  FIND_LOCAL_SNIPPET,
  "local view = Bootstrap.view()",
  "local s = find_local(view)",
  "return {",
  "  gm_enabled = Kernel.DevConfig.GM_ENABLED == true,",
  "  gm_node_count = gm_count, gm_names = gm_names,",
  "  send_gm_ok = send_ok == true, send_gm_err = send_err,",
  "  has_snake = s ~= nil, score = s and s.score or nil, heading_rad = s and s.heading_rad or nil,",
  "}",
}, "\n")

function M.build_prod_forge_code(target_value)
  return string.format([=[
local Kernel = require('common.arena_rules.api')
local Protocol = require('common.arena_messages.api').Protocol
local target_value = %.17g
local forged_seq = math.min(Protocol.LIMITS.MAX_SEQ - 1, 1000000)
local function send_one(channel_name, request_id)
  local msg = Protocol.new_message(Protocol.MESSAGE_TYPES.GM_COMMAND, forged_seq, {
    request_id = request_id, action = 'score.set', value = target_value,
  })
  if type(msg) ~= 'table' then return false, 'new_message 失败' end
  local envelope = Protocol.encode_envelope(msg)
  if type(envelope) ~= 'table' then return false, 'encode_envelope 失败' end
  local ok_new, remote = pcall(RemoteEvent.New, channel_name)
  if not ok_new or remote == nil then return false, 'RemoteEvent.New 失败: ' .. tostring(remote) end
  local ok, err = pcall(function() remote:FireServer(envelope) end)
  pcall(function() remote:Destroy() end)
  return ok, err
end
local ok_main, err_main = send_one(Protocol.CHANNELS.COMMAND, 'forge-main-134')
local ok_dev, err_dev = send_one(Kernel.DevConfig.GM_CHANNEL, 'forge-dev-134')
return {
  fired_main = ok_main == true, fired_dev = ok_dev == true,
  err_main = ok_main and nil or tostring(err_main), err_dev = ok_dev and nil or tostring(err_dev),
  target_value = target_value,
}
]=], target_value)
end

function M.build_prod_turn_code(expected_score)
  return string.format([=[
local Bootstrap = require('client.gate.api').Bootstrap
local expected_score = %.17g
local function find_local(view)
  if type(view) ~= 'table' or type(view.snakes) ~= 'table' then return nil end
  for _, s in ipairs(view.snakes) do
    if s.entity_id == view.local_entity_id then return s end
  end
  return nil
end
local s = find_local(Bootstrap.view())
local heading_at_turn = s and s.heading_rad or nil
local turn_sent = false
local send_err = nil
if s ~= nil and Bootstrap.input() ~= nil then
  local h = s.heading_rad or 0
  local dx = -math.sin(h)
  local dy = math.cos(h)
  local ok, err = Bootstrap.input():set_direction(dx, dy)
  turn_sent = ok == true
  send_err = err
end
return {
  has_snake = s ~= nil, score_unchanged = s ~= nil and s.score == expected_score,
  score = s and s.score or nil, heading_at_turn = heading_at_turn,
  turn_sent = turn_sent, send_err = send_err,
}
]=], expected_score)
end

function M.build_prod_verify_code(expected_score, heading_at_turn, restore_heading)
  return string.format([=[
local Bootstrap = require('client.gate.api').Bootstrap
local expected_score = %.17g
local heading_at_turn = %.17g
local restore_heading = %.17g
local v = Bootstrap.view()
local s = nil
if type(v) == 'table' and type(v.snakes) == 'table' then
  for _, item in ipairs(v.snakes) do
    if item.entity_id == v.local_entity_id then s = item break end
  end
end
local heading_now = s and s.heading_rad or heading_at_turn
local delta = heading_now - heading_at_turn
local heading_diff = math.abs(math.atan(math.sin(delta), math.cos(delta)))
local restored_ok, restore_err = false, nil
if Bootstrap.input() ~= nil then
  local ok, err = Bootstrap.input():set_direction(math.cos(restore_heading), math.sin(restore_heading))
  restored_ok = ok == true
  restore_err = err
end
return {
  score_unchanged = s ~= nil and s.score == expected_score,
  heading_now = heading_now, heading_diff = heading_diff, heading_changed = heading_diff > 0.05,
  restored_sent = restored_ok, restore_err = restore_err,
}
]=], expected_score, heading_at_turn, restore_heading)
end

-- 指针抽检只读状态探针：读取节点链坐标、摇杆圆点偏移、蛇头朝向与相机水平基底，不触发任何输入或点击。
M.POINTER_STATE_CODE = [[
local Kernel = require('common.arena_rules.api')
local Bootstrap = require('client.gate.api').Bootstrap
local eui = game:GetService('Players').LocalPlayer.PlayerGui.EuiManager
local function size_xy(v)
  if v == nil then return 0, 0 end
  return tonumber(v.x or v.X or v.Width) or 0, tonumber(v.y or v.Y or v.Height) or 0
end
local function visible_chain(n, root)
  local cur = n
  while cur ~= nil and cur ~= root do
    if cur.Visible == false then return false end
    cur = cur.Parent
  end
  return n ~= nil
end
local function node_geom(n, root)
  if n == nil then return { exists = false, visible = false, touch_enabled = false } end
  local cx, cy = 0, 0
  local cur = n
  local first = true
  while cur ~= nil and cur ~= root do
    local p = cur.Position or {}
    local sx, sy = size_xy(cur.Size)
    local a = cur.Anchor
    local ax = a and tonumber(a.x) or 0
    local ay = a and tonumber(a.y) or 0
    cx = cx + (tonumber(p.x) or 0) - ax * sx
    cy = cy + (tonumber(p.y) or 0) - ay * sy
    if first then cx = cx + sx * 0.5; cy = cy + sy * 0.5; first = false end
    cur = cur.Parent
  end
  local w, h = size_xy(n.Size)
  return {
    exists = true, name = tostring(n.Name), visible = visible_chain(n, root),
    own_visible = n.Visible == true, touch_enabled = n.TouchEnabled == true,
    w = w, h = h, cx = cx, cy = cy,
  }
end
local view = Bootstrap.view()
local root = eui:GetRootNode()
local by_name = {}
for _, n in ipairs(root:GetDescendants() or {}) do
  if n.Name ~= nil and by_name[n.Name] == nil then by_name[n.Name] = n end
end
local snake = nil
if type(view) == "table" and view.local_entity_id ~= nil and type(view.snakes) == "table" then
  for _, s in ipairs(view.snakes) do if s.entity_id == view.local_entity_id then snake = s break end end
end
local mode = "UNKNOWN"
if visible_chain(by_name.revive_modal_bg, root) then mode = 'ReviveWaiting'
elseif visible_chain(by_name.color_modal_bg, root) then mode = 'SelectColor'
elseif visible_chain(by_name.hud_card_bg, root) then mode = 'HUD' end
local dw, dh = size_xy(eui:GetDeviceResolution())
local rw, rh = size_xy(root.Size)
local vw, vh = dw, dh
local ok_cam, cam_svc = pcall(function() return game:GetService('CameraService') end)
if ok_cam and cam_svc ~= nil and cam_svc.ViewportSize ~= nil then
  local cw, ch = size_xy(cam_svc.ViewportSize)
  if cw > 0 and ch > 0 then vw, vh = cw, ch end
end
local basis = { right_x = -1, right_z = 0, look_x = 0, look_z = -1 }
local ok_w, wsvc = pcall(function() return game:GetService('World') end)
if ok_w and wsvc ~= nil and wsvc.CurrentCamera ~= nil and wsvc.CurrentCamera.CFrame ~= nil then
  local cf = wsvc.CurrentCamera.CFrame
  local rv, lv = cf.RightVector, cf.LookVector
  if rv ~= nil and lv ~= nil then
    local rx, rz, lx, lz = tonumber(rv.x), tonumber(rv.z), tonumber(lv.x), tonumber(lv.z)
    if rx and rz and lx and lz then
      local rl, ll = math.sqrt(rx * rx + rz * rz), math.sqrt(lx * lx + lz * lz)
      if rl > 1e-6 and ll > 1e-6 then basis = { right_x = rx / rl, right_z = rz / rl, look_x = lx / ll, look_z = lz / ll } end
    end
  end
end
local joy = node_geom(by_name.joystick_move, root)
local knob = node_geom(by_name.joystick_move_knob, root)
local remaining = nil
local has_free_mode = false
if type(view) == "table" and type(view.local_player) == "table" and type(view.local_player.revive) == "table" then
  local rv = view.local_player.revive
  remaining = tonumber(rv.remaining_ticks)
  if type(rv.available_modes) == "table" then
    for _, m in ipairs(rv.available_modes) do if m == "free" then has_free_mode = true end end
  end
end
return {
  root_w = rw, root_h = rh, vp_w = vw, vp_h = vh, device_w = dw, device_h = dh,
  mode = mode, gm_enabled = Kernel.DevConfig.GM_ENABLED == true,
  has_snake = snake ~= nil, heading_rad = snake and tonumber(snake.heading_rad) or nil,
  joystick = joy, knob = knob,
  color_button = node_geom(by_name.color_3_button, root),
  revive_free = node_geom(by_name.revive_mode_free_button, root),
  knob_dx = knob.cx - joy.cx, knob_dy = knob.cy - joy.cy,
  revive_remaining = remaining,
  revive_available_free = mode == "ReviveWaiting" and (has_free_mode or (remaining ~= nil and remaining <= 0)),
  camera_basis = basis,
}
]]

M.POINTER_IMMORTAL_CODE = "local ok, err = require('client.gate.api').Bootstrap.send_gm({ action = 'immortal.on', value = 120 }); return { sent = ok == true, err = err }"
M.POINTER_KILL_CODE = "local ok, err = require('client.gate.api').Bootstrap.send_gm({ action = 'quick.kill' }); return { sent = ok == true, err = err }"

return M
