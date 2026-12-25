-- 实机探针 Lua 代码字符串：仅经 editor-cli exec 在对应平台沙箱同步求值。
local M = {}

M.MOUNT_CODE = "local B = require('client.gate.api').Bootstrap; return B.view() ~= nil and B.input() ~= nil"
M.TICK_CODE = "local v = require('client.gate.api').Bootstrap.view(); return v and v.latest_tick or nil"
M.BUILD_MODE_CODE = "return require('common.arena_rules.api').DevConfig.GM_ENABLED == true"

-- 探针内共享的尺寸与本地蛇查找片段：全模块各只定义一份，统一缺省为 0 与 entity_id 优先匹配。
local SIZE_XY_SNIPPET = table.concat({
  "local function size_xy(v)",
  "  if v == nil then return 0, 0 end",
  "  local x = tonumber(v.x or v.X or v.Width) or 0",
  "  local y = tonumber(v.y or v.Y or v.Height) or 0",
  "  return x, y",
  "end",
}, "\n")

local FIND_LOCAL_SNIPPET = table.concat({
  "local function find_local(view)",
  "  if type(view) ~= 'table' or type(view.snakes) ~= 'table' then return nil end",
  "  local eid = view.local_entity_id",
  "  for _, s in ipairs(view.snakes) do",
  "    if eid ~= nil and s.entity_id == eid then return s end",
  "  end",
  "  return nil",
  "end",
}, "\n")

-- 同时读取 EUI 设备分辨率、根节点设计尺寸与相机视口尺寸，全部只读且不依赖新增导出。
M.RESOLUTION_CODE = table.concat({
  "local eui = game:GetService('Players').LocalPlayer.PlayerGui.EuiManager",
  SIZE_XY_SNIPPET,
  "local dw, dh = size_xy(eui:GetDeviceResolution())",
  "local rw, rh = size_xy(eui:GetRootNode().Size)",
  "local vw, vh = 0, 0",
  "local ok_cam, cam_svc = pcall(function() return game:GetService('CameraService') end)",
  "if ok_cam and cam_svc ~= nil then vw, vh = size_xy(cam_svc.ViewportSize) end",
  "if (vw == 0 or vh == 0) then",
  "  local ok_w, w = pcall(function() return game:GetService('World') end)",
  "  if ok_w and w ~= nil and w.CurrentCamera ~= nil then vw, vh = size_xy(w.CurrentCamera.ViewportSize) end",
  "end",
  "return { device_width = dw, device_height = dh, root_width = rw, root_height = rh, camera_width = vw, camera_height = vh }",
}, "\n")

-- UI 根节点与面板就绪只读探针：供矩阵在注入场景脚本前确认冷启动 EUI 已生成面板子节点。
M.UI_ROOT_READY_CODE = [[
local ok_p, players = pcall(function() return game:GetService('Players') end)
if not ok_p or players == nil or players.LocalPlayer == nil then return { ok = false, reason = 'no_local_player' } end
local pg = players.LocalPlayer.PlayerGui
local eui = pg and pg.EuiManager or nil
local root = eui and eui:GetRootNode() or nil
if root == nil then return { ok = false, reason = 'no_root' } end
local ok_d, desc = pcall(function() return root:GetDescendants() end)
local count = (ok_d and type(desc) == 'table') and #desc or 0
return { ok = count > 0, descendants = count }
]]

-- 商品目录在 #133 规格裁决中只挂在 server.gate.goods_catalog 供宿主与实机只读探针共用，
-- 刻意不导出到 server.gate.api.lua，因此服务端沙箱探针直接 require 该单一真源只读模块。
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
  elseif info.RawId ~= entry.raw_id then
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

-- 生产服务端探针严格只读：核对 GM 开关与协议通道表，并只读枚举已知容器子节点查找是否误挂载同名开发通道；
-- 严禁新建 RemoteEvent 或读取自定义事件信号，避免探测本身在引擎侧注册新通道或事件。
M.PROD_SERVER_CODE = [[
local Kernel = require('common.arena_rules.api')
local Protocol = require('common.arena_messages.api').Protocol
local gm_channel = Kernel.DevConfig.GM_CHANNEL
local in_protocol_channels = false
for _, channel_name in pairs(Protocol.CHANNELS) do
  if channel_name == gm_channel then in_protocol_channels = true end
end
local node_count = 0
local node_parents = {}
local service_names = { 'World', 'ReplicatedStorage', 'ReplicatedFirst', 'ServerStorage' }
for _, svc_name in ipairs(service_names) do
  local ok_svc, svc = pcall(function() return game:GetService(svc_name) end)
  if ok_svc and svc ~= nil then
    local ok_ch, children = pcall(function() return svc:GetChildren() end)
    if ok_ch and type(children) == 'table' then
      for _, child in ipairs(children) do
        local ok_name, child_name = pcall(function() return child.Name end)
        if ok_name and child_name == gm_channel then
          node_count = node_count + 1
          node_parents[#node_parents + 1] = svc_name
        end
      end
    end
  end
end
return {
  gm_enabled = Kernel.DevConfig.GM_ENABLED == true,
  dev_channel_in_protocol_channels = in_protocol_channels,
  gm_channel = gm_channel,
  dev_channel_node_found = node_count > 0,
  dev_channel_node_count = node_count,
  dev_channel_node_parents = node_parents,
}
]]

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

-- 生产转向与恢复共享的方向公式：前进向量为 (cos(h), sin(h))，目标角统一归一化到 (-pi, pi]。
local NORMALIZE_ANGLE_SNIPPET = table.concat({
  "local function normalize_angle(a)",
  "  while a > math.pi do a = a - 2 * math.pi end",
  "  while a < -math.pi do a = a + 2 * math.pi end",
  "  return a",
  "end",
}, "\n")

-- 客户端 Input 方向限频桶容量为 2、每拍补 1；遇到 rate_limited 时推进一拍后重试，避免偶发限频误伤。
local SEND_DIR_SNIPPET = table.concat({
  "local function send_dir(dx, dy)",
  "  local input = Bootstrap.input()",
  "  if input == nil then return false, 'no_input' end",
  "  local ok, err = input:set_direction(dx, dy)",
  "  local tries = 0",
  "  while not ok and tostring(err):find('rate_limited', 1, true) and tries < 3 do",
  "    tries = tries + 1",
  "    if type(input.advance) == 'function' then pcall(function() input:advance(0.05) end) end",
  "    ok, err = input:set_direction(dx, dy)",
  "  end",
  "  return ok == true, err",
  "end",
}, "\n")

-- 伪造监听句柄挂在客户端模块表临时字段上，跨 exec 共享；轮询结束后在 turn/清理探针中统一 dispose。
local DISPOSE_FORGE_LISTENER_SNIPPET = table.concat({
  "local probe_reg = Bootstrap.__prod_gm_forge_probe",
  "local gm_inject_count = 0",
  "if type(probe_reg) == 'table' then",
  "  local ok_r, reg_state = pcall(function() return probe_reg.state and probe_reg.state.count end)",
  "  gm_inject_count = (ok_r and tonumber(reg_state)) or tonumber(probe_reg.count) or 0",
  "  if probe_reg.handle ~= nil then pcall(function() probe_reg.handle:dispose() end) end",
  "  Bootstrap.__prod_gm_forge_probe = nil",
  "end",
  "local listener_disposed = Bootstrap.__prod_gm_forge_probe == nil",
}, "\n")

M.PROD_FORGE_CLEANUP_CODE = table.concat({
  "local Bootstrap = require('client.gate.api').Bootstrap",
  DISPOSE_FORGE_LISTENER_SNIPPET,
  "return { listener_disposed = listener_disposed, gm_inject_count = gm_inject_count }",
}, "\n")

function M.build_prod_forge_code()
  return table.concat({
    "local Kernel = require('common.arena_rules.api')",
    "local Protocol = require('common.arena_messages.api').Protocol",
    "local Bootstrap = require('client.gate.api').Bootstrap",
    "local target_value = 5000",
    "local forged_seq = math.min(Protocol.LIMITS.MAX_SEQ - 2, 1000000)",
    "local state = { count = 0 }",
    "local handle = Bootstrap.on_message(function(msg)",
    "  if type(msg) ~= 'table' then return end",
    "  local events = msg.events",
    "  if type(events) == 'table' then",
    "    for _, ev in ipairs(events) do",
    "      if type(ev) == 'table' and ev.event_type == Protocol.EVENT_TYPES.GM_INJECT then",
    "        state.count = state.count + 1",
    "      end",
    "    end",
    "  end",
    "end)",
    "Bootstrap.__prod_gm_forge_probe = { handle = handle, state = state, count = 0 }",
    "local probe_entry = Bootstrap.__prod_gm_forge_probe",
    "local function is_channel_unavailable(err)",
    "  local s = string.lower(tostring(err or ''))",
    "  return s:find('not registered', 1, true) ~= nil or s:find('unregistered', 1, true) ~= nil",
    "    or s:find('unavailable', 1, true) ~= nil or s:find('not found', 1, true) ~= nil",
    "    or s:find('unknown channel', 1, true) ~= nil or s:find('未注册', 1, true) ~= nil",
    "    or s:find('不存在', 1, true) ~= nil or s:find('不可用', 1, true) ~= nil",
    "end",
    "local function send_one(channel_name, seq, request_id)",
    "  -- 与 server/gate/host.lua dispatch_command 对齐的合法 GM_COMMAND 信封（信封 channel 为 COMMAND，RemoteEvent 走目标通道）。",
    "  local msg = Protocol.new_message(Protocol.MESSAGE_TYPES.GM_COMMAND, seq, {",
    "    request_id = request_id, action = 'score.add', value = target_value,",
    "  })",
    "  if type(msg) ~= 'table' then return false, 'new_message 失败' end",
    "  local envelope = Protocol.encode_envelope(msg)",
    "  if type(envelope) ~= 'table' then return false, 'encode_envelope 失败' end",
    "  local ok_new, remote = pcall(RemoteEvent.New, channel_name)",
    "  if not ok_new or remote == nil then return false, 'RemoteEvent.New 失败: ' .. tostring(remote) end",
    "  local ok, err = pcall(function() remote:FireServer(envelope) end)",
    "  pcall(function() if remote.Destroy then remote:Destroy() end end)",
    "  return ok, err",
    "end",
    "local ok_main, err_main = send_one(Protocol.CHANNELS.COMMAND, forged_seq, 'forge-main-134')",
    "local ok_dev, err_dev = send_one(Kernel.DevConfig.GM_CHANNEL, forged_seq + 1, 'forge-dev-134')",
    "probe_entry.count = state.count",
    "local dev_unavailable = (not ok_dev) and is_channel_unavailable(err_dev)",
    "return {",
    "  fired_main = ok_main == true, fired_dev = ok_dev == true,",
    "  err_main = ok_main and nil or tostring(err_main), err_dev = ok_dev and nil or tostring(err_dev),",
    "  dev_unavailable = dev_unavailable == true, target_value = target_value,",
    "}",
  }, "\n")
end

function M.build_prod_turn_code(expected_score)
  return table.concat({
    "local Bootstrap = require('client.gate.api').Bootstrap",
    "local expected_score = " .. string.format("%.17g", expected_score or 0),
    NORMALIZE_ANGLE_SNIPPET,
    SEND_DIR_SNIPPET,
    FIND_LOCAL_SNIPPET,
    DISPOSE_FORGE_LISTENER_SNIPPET,
    "local view = Bootstrap.view()",
    "local s = find_local(view)",
    "local h0 = s and (tonumber(s.heading_rad) or 0) or 0",
    "local target_heading = normalize_angle(h0 + math.pi / 2)",
    "local score_now = s and tonumber(s.score) or expected_score",
    "local sent, send_err = false, 'no_snake'",
    "if s ~= nil then sent, send_err = send_dir(math.cos(target_heading), math.sin(target_heading)) end",
    "return {",
    "  has_snake = s ~= nil, heading_at_turn = h0, target_heading = target_heading,",
    "  turn_sent = sent == true, turn_err = (sent and nil) or tostring(send_err),",
    "  score = score_now, score_delta = score_now - expected_score,",
    "  gm_inject_count = gm_inject_count, listener_disposed = listener_disposed,",
    "}",
  }, "\n")
end

function M.build_prod_verify_code(expected_score, heading_at_turn, target_heading)
  return table.concat({
    "local Bootstrap = require('client.gate.api').Bootstrap",
    "local expected_score = " .. string.format("%.17g", expected_score or 0),
    "local h0 = " .. string.format("%.17g", heading_at_turn or 0),
    "local target_heading = " .. (target_heading ~= nil and string.format("%.17g", target_heading) or "nil"),
    NORMALIZE_ANGLE_SNIPPET,
    SEND_DIR_SNIPPET,
    FIND_LOCAL_SNIPPET,
    DISPOSE_FORGE_LISTENER_SNIPPET,
    "if target_heading == nil then target_heading = normalize_angle(h0 + math.pi / 2) end",
    "local view = Bootstrap.view()",
    "local s = find_local(view)",
    "local heading_now = s and (tonumber(s.heading_rad) or h0) or h0",
    "local score_now = s and tonumber(s.score) or expected_score",
    "local signed_turn = normalize_angle(heading_now - h0)",
    "local expected_delta = normalize_angle(target_heading - h0)",
    "local turn_amount = math.abs(signed_turn)",
    "local err_before = math.abs(expected_delta)",
    "local err_after = math.abs(normalize_angle(target_heading - heading_now))",
    "local sign_ok = (signed_turn * expected_delta) > 0",
    "local converged = s ~= nil and turn_amount >= 0.25 and sign_ok and err_after < err_before * 0.5 and err_after < 0.75",
    "local restored_ok, restore_err = send_dir(math.cos(h0), math.sin(h0))",
    "return {",
    "  has_snake = s ~= nil, heading_now = heading_now, heading_at_turn = h0, target_heading = target_heading,",
    "  heading_turn_rad = turn_amount, heading_err_before = err_before, heading_err_after = err_after,",
    "  heading_sign_ok = sign_ok, heading_converged = converged,",
    "  restored_sent = restored_ok == true, restore_err = (restored_ok and nil) or tostring(restore_err),",
    "  score = score_now, score_delta = score_now - expected_score, gm_inject_count = gm_inject_count,",
    "}",
  }, "\n")
end

-- 桌面真实指针抽检状态只读探针：坐标优先走官方 GetWorldPosition + ConvertUIToScreenPosition，失败回退父链累加（含 Scale）。
M.POINTER_STATE_CODE = table.concat({
  "local Bootstrap = require('client.gate.api').Bootstrap",
  "local Protocol = require('common.arena_messages.api').Protocol",
  "local view = Bootstrap.view() or {}",
  "local root = game:GetService('Players').LocalPlayer.PlayerGui.EuiManager:GetRootNode()",
  "local descendants = root:GetDescendants() or {}",
  "local by_name = {}",
  "for _, n in ipairs(descendants) do if type(n.Name) == 'string' then by_name[n.Name] = n end end",
  SIZE_XY_SNIPPET,
  FIND_LOCAL_SNIPPET,
  "local function visible_chain(n, stop)",
  "  local cur = n",
  "  local guard = 0",
  "  while cur ~= nil and guard < 64 do",
  "    local ok_v, vis = pcall(function() return cur.Visible end)",
  "    if not ok_v or vis ~= true then return false end",
  "    if cur == stop then return true end",
  "    local ok_p, parent = pcall(function() return cur.Parent end)",
  "    cur = ok_p and parent or nil",
  "    guard = guard + 1",
  "  end",
  "  return cur ~= nil",
  "end",
  "local ok_uis, uis = pcall(function() return game:GetService('UserInputService') end)",
  "local dev0_x, dev0_y = 0, 0",
  "if ok_uis and uis ~= nil then",
  "  local ok_root, root_wp = pcall(function() return root:GetWorldPosition() end)",
  "  if ok_root and root_wp ~= nil then",
  "    local ok_c0, c0 = pcall(function() return uis:ConvertUIToScreenPosition(root_wp) end)",
  "    if ok_c0 and c0 ~= nil then dev0_x = tonumber(c0.x or c0.X) or 0; dev0_y = tonumber(c0.y or c0.Y) or 0 end",
  "  end",
  "end",
  "local rw, rh = size_xy(root.Size)",
  "local root_w, root_h = rw, rh",
  "local eui = game:GetService('Players').LocalPlayer.PlayerGui.EuiManager",
  "local ok_dw, dw, ok_dh, dh = pcall(function() local w, h = size_xy(eui:GetDeviceResolution()); return w, h end)",
  "local dev_w = (ok_dw and ok_dh and dw) or 0",
  "local dev_h = (ok_dw and ok_dh and dh) or 0",
  "local vp_w, vp_h = size_xy(nil)",
  "local ok_cam, cam_svc = pcall(function() return game:GetService('CameraService') end)",
  "if ok_cam and cam_svc ~= nil then vp_w, vp_h = size_xy(cam_svc.ViewportSize) end",
  "if vp_w == 0 or vp_h == 0 then",
  "  local ok_w, w = pcall(function() return game:GetService('World') end)",
  "  if ok_w and w ~= nil and w.CurrentCamera ~= nil then vp_w, vp_h = size_xy(w.CurrentCamera.ViewportSize) end",
  "end",
  "local function node_geom(n)",
  "  if n == nil then return nil end",
  "  local cx, cy = 0, 0",
  "  local acc_sx, acc_sy = 1, 1",
  "  local cur = n",
  "  local guard = 0",
  "  while cur ~= nil and cur ~= root and guard < 64 do",
  "    local ok_p, p = pcall(function() return cur.Position end)",
  "    local ok_s, sz = pcall(function() return cur.Size end)",
  "    local ok_a, a = pcall(function() return cur.Anchor end)",
  "    local ok_sc, sc = pcall(function() return cur.Scale end)",
  "    local w, h = size_xy(ok_s and sz or nil)",
  "    local ax = (ok_a and a and tonumber(a.x)) or 0",
  "    local ay = (ok_a and a and tonumber(a.y)) or 0",
  "    local scx = (ok_sc and sc and tonumber(sc.x)) or 1",
  "    local scy = (ok_sc and sc and tonumber(sc.y)) or 1",
  "    local ox = ((ok_p and p and tonumber(p.x)) or 0) - ax * w",
  "    local oy = ((ok_p and p and tonumber(p.y)) or 0) - ay * h",
  "    if cur == n then ox = ox + w * 0.5; oy = oy + h * 0.5 end",
  "    cx = cx + ox * acc_sx",
  "    cy = cy + oy * acc_sy",
  "    acc_sx = acc_sx * scx",
  "    acc_sy = acc_sy * scy",
  "    local ok_par, par = pcall(function() return cur.Parent end)",
  "    cur = ok_par and par or nil",
  "    guard = guard + 1",
  "  end",
  "  local w, h = size_xy(n.Size)",
  "  local ui_fx, ui_fy = nil, nil",
  "  if ok_uis and uis ~= nil then",
  "    local ok_wp, wp = pcall(function() return n:GetWorldPosition() end)",
  "    if ok_wp and wp ~= nil then",
  "      local ok_c, conv = pcall(function() return uis:ConvertUIToScreenPosition(wp) end)",
  "      if ok_c and conv ~= nil and vp_w > 0 and vp_h > 0 then",
  "        local dx_px = (tonumber(conv.x or conv.X) or 0) - dev0_x",
  "        local dy_up_px = dev0_y - (tonumber(conv.y or conv.Y) or 0)",
  "        ui_fx = dx_px / vp_w",
  "        ui_fy = dy_up_px / vp_h",
  "      end",
  "    end",
  "  end",
  "  local ok_t, touch = pcall(function() return n.TouchEnabled end)",
  "  local ok_n, name = pcall(function() return n.Name end)",
  "  return {",
  "    name = ok_n and name or nil, cx = cx, cy = cy, w = w, h = h,",
  "    visible = visible_chain(n, root), touch_enabled = (ok_t and touch == true),",
  "    ui_fx = ui_fx, ui_fy = ui_fy,",
  "  }",
  "end",
  "local s = find_local(view)",
  "local mode = tostring(view.mode or (s ~= nil and 'HUD' or (view.local_player and view.local_player.revive ~= nil and 'ReviveWaiting' or 'SelectColor')))",
  "local joy = node_geom(by_name.joystick_move or by_name.joystick_move_button)",
  "local knob = node_geom(by_name.joystick_move_knob)",
  "local revive_free = node_geom(by_name.revive_mode_free_button)",
  "local remaining = view.local_player and view.local_player.revive and view.local_player.revive.remaining_ticks or nil",
  "local has_free_mode = false",
  "local modes = view.local_player and view.local_player.revive and view.local_player.revive.available_modes",
  "for _, m in ipairs(modes or {}) do if m == Protocol.REVIVE_MODES.FREE or m == 'free' then has_free_mode = true end end",
  "local right_x, right_z, look_x, look_z = -1, 0, 0, -1",
  "local ok_cam2, cam2 = pcall(function() return game:GetService('World').CurrentCamera end)",
  "if ok_cam2 and cam2 ~= nil and cam2.CFrame ~= nil then",
  "  local ok_r, rvec = pcall(function() return cam2.CFrame.RightVector end)",
  "  local ok_l, lvec = pcall(function() return cam2.CFrame.LookVector end)",
  "  if ok_r and rvec ~= nil and ok_l and lvec ~= nil then",
  "    local rx, rz = tonumber(rvec.x), tonumber(rvec.z)",
  "    local lx, lz = tonumber(lvec.x), tonumber(lvec.z)",
  "    if rx and rz and lx and lz then",
  "      local rlen = math.sqrt(rx * rx + rz * rz)",
  "      local llen = math.sqrt(lx * lx + lz * lz)",
  "      if rlen > 1e-6 and llen > 1e-6 then right_x, right_z, look_x, look_z = rx / rlen, rz / rlen, lx / llen, lz / llen end",
  "    end",
  "  end",
  "end",
  "local knob_dx = knob and joy and (knob.cx - joy.cx) or 0",
  "local knob_dy = knob and joy and (knob.cy - joy.cy) or 0",
  "return {",
  "  root_w = root_w, root_h = root_h, vp_w = vp_w, vp_h = vp_h, device_w = dev_w, device_h = dev_h,",
  "  mode = mode, has_snake = s ~= nil, heading_rad = s and tonumber(s.heading_rad) or nil,",
  "  joystick = joy, knob = knob,",
  "  color_button = node_geom(by_name.color_3_button),",
  "  revive_free = revive_free,",
  "  knob_dx = knob_dx, knob_dy = knob_dy,",
  "  revive_remaining = remaining,",
  "  has_free_mode = has_free_mode,",
  "  revive_available_free = mode == 'ReviveWaiting' and remaining ~= nil and remaining <= 0 and revive_free ~= nil and revive_free.touch_enabled == true,",
  "  camera_basis = { right_x = right_x, right_z = right_z, look_x = look_x, look_z = look_z },",
  "}",
}, "\n")

M.POINTER_IMMORTAL_CODE = "local ok, err = require('client.gate.api').Bootstrap.send_gm({ action = 'immortal.on', value = 120 }); return { sent = ok == true, err = err }"
M.POINTER_KILL_CODE = "local ok, err = require('client.gate.api').Bootstrap.send_gm({ action = 'quick.kill' }); return { sent = ok == true, err = err }"

return M