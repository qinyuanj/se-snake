-- 实机探针 Lua 代码字符串：仅经 editor-cli exec 在对应平台沙箱同步求值。
local M = {}

M.MOUNT_CODE = "local B = require('client.gate.api').Bootstrap; return B.view() ~= nil and B.input() ~= nil"
M.TICK_CODE = "local v = require('client.gate.api').Bootstrap.view(); return v and v.latest_tick or nil"
M.BUILD_MODE_CODE = "return require('common.arena_rules.api').DevConfig.GM_ENABLED == true"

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

return M
