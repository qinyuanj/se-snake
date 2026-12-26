-- 试玩自测公共辅助（Studio 专用，供 client/test/ui/*_playtest.lua 共用）。
---@type any
local RunService = game:GetService("RunService")
local Helpers = {}
if RunService == nil or not RunService:IsStudio() then return Helpers end

local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local UiKit = require("client.arena_panels.api")
local Bootstrap = require("client.gate.api").Bootstrap
local TF = require("client.test.ui.ui_playtest_framework")

function Helpers.eui_manager()
  ---@type any
  local eui = TF.euiManager
  assert(eui ~= nil, "TF.euiManager unavailable")
  return eui
end

function Helpers.root_node()
  ---@type any
  local root = TF.rootNode
  assert(root ~= nil, "TF.rootNode unavailable")
  return root
end

-- 实机 GetDescendants 每次返回新 Lua 包装表，以稳定 UnitId 做前后差集隔离手动实例节点。
function Helpers.snapshot_nodes()
  local list = Helpers.root_node():GetDescendants()
  assert(type(list) == "table", "GetDescendants must return table")
  local by_id = {}
  for _, node in ipairs(list) do
    assert(node.UnitId ~= nil, "EUI node missing UnitId")
    by_id[node.UnitId] = node
  end
  return by_id
end

function Helpers.diff_nodes(before)
  local after = Helpers.snapshot_nodes()
  local by_name = {}
  for unit_id, node in pairs(after) do
    if before[unit_id] == nil and type(node.Name) == "string" then
      by_name[node.Name] = node
    end
  end
  return by_name
end

function Helpers.must_node(by_name, name)
  local node = by_name[name]
  assert(node ~= nil, "missing manual node " .. tostring(name))
  return node
end

function Helpers.assert_inside(r, child, parent, name)
  r:assertNotNil(name .. "_exists", child)
  r:assertNotNil(name .. "_parent_exists", parent)
  if child == nil or parent == nil then return end
  local pos, size, psize = child.Position, child.Size, parent.Size
  r:assert(name .. "_inside_x",
    pos.x >= -1 and pos.x + size.x <= psize.x + 1,
    "x=" .. tostring(pos.x) .. " w=" .. tostring(size.x) .. " pw=" .. tostring(psize.x))
  r:assert(name .. "_inside_y",
    pos.y >= -1 and pos.y + size.y <= psize.y + 1,
    "y=" .. tostring(pos.y) .. " h=" .. tostring(size.y) .. " ph=" .. tostring(psize.y))
end

-- 按 ui_layout.lua 的 CoreGui 顶/底/左右模态安全带断言底板几何（EUI 原点在左下角）。
function Helpers.assert_modal_safe_area(r, bg, name)
  local eui = Helpers.eui_manager()
  local root_size = Helpers.root_node().Size
  local dev = eui:GetDeviceResolution()
  local frame = UiKit.Layout.new_frame()
  local ok = UiKit.Layout.compute_into(root_size.x, root_size.y, frame)
  r:assert(name .. "_layout_computed", ok == true, "compute_into failed")
  local pos, size = bg.Position, bg.Size
  local top_y = root_size.y - (pos.y + size.y)
  r:assert(name .. "_safe_left",
    pos.x >= frame.margin - 1,
    "x=" .. tostring(pos.x) .. " margin=" .. tostring(frame.margin))
  r:assert(name .. "_safe_right",
    pos.x + size.x <= root_size.x - frame.margin + 1,
    "right=" .. tostring(pos.x + size.x) .. " limit=" .. tostring(root_size.x - frame.margin))
  r:assert(name .. "_safe_top_coregui",
    top_y >= frame.modal_top - 1,
    "top=" .. tostring(top_y) .. " modal_top=" .. tostring(frame.modal_top))
  r:assert(name .. "_safe_bottom",
    pos.y >= frame.bottom_margin - 1,
    "bottom_y=" .. tostring(pos.y) .. " bottom_margin=" .. tostring(frame.bottom_margin))
  print("[TEST:GEOM] " .. name
    .. " resolution=" .. tostring(dev.x) .. "x" .. tostring(dev.y)
    .. " root=" .. tostring(root_size.x) .. "x" .. tostring(root_size.y)
    .. " rect=" .. tostring(pos.x) .. "," .. tostring(pos.y) .. " " .. tostring(size.x) .. "x" .. tostring(size.y)
    .. " top=" .. tostring(top_y) .. " safe_top=" .. tostring(frame.modal_top)
    .. " safe_bottom=" .. tostring(frame.bottom_margin) .. " margin=" .. tostring(frame.margin))
  return frame, root_size, dev
end

function Helpers.assert_font_min(r, name, node, min_size)
  r:assertNotNil(name .. "_exists", node)
  if node == nil then return end
  local font = node.FontSize
  r:assert(name .. "_font_ok", type(font) == "number" and font >= (min_size or 12),
    "font=" .. tostring(font) .. " min=" .. tostring(min_size or 12))
end

-- 色块按钮可用/禁用态必须同时核对 TouchEnabled 与 Color（ADR-0004）。
function Helpers.assert_button_color(r, name, node, expected_rgba)
  r:assertNotNil(name .. "_exists", node)
  if node == nil then return end
  local c = node.Color
  r:assertNotNil(name .. "_color_exists", c)
  if c == nil then return end
  local cr, cg, cb = c.r, c.g, c.b
  local valid = type(cr) == "number" and type(cg) == "number" and type(cb) == "number"
  local match = valid
    and math.abs(cr - expected_rgba[1]) <= 2
    and math.abs(cg - expected_rgba[2]) <= 2
    and math.abs(cb - expected_rgba[3]) <= 2
  r:assert(name .. "_color_match", match,
    "expected=" .. tostring(expected_rgba[1]) .. "," .. tostring(expected_rgba[2]) .. "," .. tostring(expected_rgba[3])
      .. " actual=" .. tostring(cr) .. "," .. tostring(cg) .. "," .. tostring(cb))
end

function Helpers.find_local_snake()
  local view = Bootstrap.view()
  if type(view) ~= "table" or view.local_entity_id == nil or type(view.snakes) ~= "table" then
    return nil, view
  end
  local target_id = view.local_entity_id
  for _, snake in ipairs(view.snakes) do
    if snake.entity_id == target_id and snake.kind == Protocol.ENTITY_KINDS.PLAYER then
      return snake, view
    end
  end
  return nil, view
end

-- 开发构建下经公开门面为无操控试玩蛇续无敌，防止多步观察期间遇敌阵亡中断。
function Helpers.ensure_dev_immortal(seconds)
  if Kernel.DevConfig.GM_ENABLED == true then
    return Bootstrap.send_gm({ action = "immortal.on", value = seconds or 120 })
  end
  return false
end

function Helpers.log_node_geom(tag, node)
  if node == nil then return end
  local pos, size = node.Position, node.Size
  local font = node.FontSize
  print("[TEST:GEOM] node=" .. tag
    .. " pos=" .. tostring(pos.x) .. "," .. tostring(pos.y)
    .. " size=" .. tostring(size.x) .. "x" .. tostring(size.y)
    .. (font ~= nil and (" font=" .. tostring(font)) or ""))
end

return Helpers
