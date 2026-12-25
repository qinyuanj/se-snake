local Spoke = require("common.packages.spoke.api")
local LayoutUtil = require("client.arena_panels.layout_util")

local valid_resolution = LayoutUtil.valid_resolution

---@class ClientPanelWriteSlot
---@field node table
---@field method string
---@field v1 any
---@field v2 any
---@field vversion integer
---@field in_version integer?
---@field depth integer
---@field last1 any
---@field last2 any
---@field has_ok boolean?
---@field dirty boolean
---@field attempted_version integer?
---@field root_height number?

---@class ClientPanelRuntime
---@field _spoke_attached boolean?
---@field _owned_spoke_tree SpokeTreeInstance?
---@field _projection { by_node: table, slots: ClientPanelWriteSlot[] }
---@field _height SpokeState
---@field _layout_height number?
---@field _layout_width number?
---@field _width SpokeState
---@field _initialized boolean?
---@field _retry_state SpokeState
---@field _retry_revision integer?
---@field _retry_ports ClientPanelTickPorts?
---@field _in_projection boolean?
---@field _in_own_flush boolean?
---@field _projection_error any
---@field _disposed boolean?
---@field _factory ClientPanelFactory
---@field attach_spoke fun(self: any, builder: ClientPanelScope)

---@class ClientPanelFactory
---@field _for_panel (fun(self: table): any)?
---@field _manage_panel_writes (fun(self: table))?
---@field _slot_key string?
---@field _panel_projected (fun(self: table))?
---@field _flush_panel (fun(self: table))?
---@field _stop_panel_writes (fun(self: table))?
local PanelRuntime = {}

function PanelRuntime.factory(factory)
  return factory._for_panel and factory:_for_panel() or factory
end

function PanelRuntime.init(panel)
  if panel._factory._manage_panel_writes ~= nil then
    panel._factory:_manage_panel_writes()
  end
end

---@param panel ClientPanelRuntime
function PanelRuntime.dispose(panel)
  panel._disposed = true
  if panel._factory._stop_panel_writes ~= nil then
    panel._factory:_stop_panel_writes()
  end
  local tree = panel._owned_spoke_tree
  panel._owned_spoke_tree = nil
  if tree ~= nil then
    tree:dispose()
  end
end

function PanelRuntime.new_projection()
  return { by_node = {}, slots = {} }
end

function PanelRuntime.expect(panel, node, method, first, second, root_height)
  local projection = panel._projection
  local fields = projection.by_node[node]
  if fields == nil then
    fields = {}
    projection.by_node[node] = fields
  end
  local slot = fields[method]
  if slot == nil then
    slot = { node = node, method = method, depth = 0, vversion = 0, dirty = true }
    fields[method] = slot
    projection.slots[#projection.slots + 1] = slot
  end
  if slot.v1 ~= first or slot.v2 ~= second or slot.root_height ~= root_height then
    slot.v1, slot.v2, slot.root_height = first, second, root_height
    slot.vversion = slot.vversion + 1
    slot.dirty = true
  end
end

local function write_slot(panel, slot)
  repeat
    local version = slot.vversion
    if slot.in_version == version then
      return
    end
    local previous = slot.in_version
    slot.in_version = version
    slot.depth = slot.depth + 1
    slot.attempted_version = version
    local first, second = slot.v1, slot.v2
    local ok, result = pcall(slot.node[slot.method], slot.node, first, second)
    slot.depth = slot.depth - 1
    slot.in_version = previous
    local current = version == slot.vversion
    slot.has_ok = current and ok and result ~= false
    slot.dirty = not slot.has_ok
    if slot.has_ok then
      slot.last1, slot.last2 = first, second
    end
    if current then
      return
    end
  until panel._disposed
end

function PanelRuntime.init_field(panel, node, method, value)
  PanelRuntime.expect(panel, node, method, value)
  write_slot(panel, panel._projection.by_node[node][method])
end

function PanelRuntime.init_text(panel, node, text)
  PanelRuntime.init_field(panel, node, "set_text", text)
end

---@param node any
---@param name string
---@return any
function PanelRuntime.require_node(node, name)
  if node == nil then
    error("UI 工厂创建节点失败: " .. name, 3)
  end
  return node
end

-- 原地几何投影：仅按非空参数写入对应字段，不构造临时表。
function PanelRuntime.place(panel, node, x, y, w, h, font_size, root_height)
  if node == nil then return end
  if x ~= nil and y ~= nil then
    PanelRuntime.expect(panel, node, "set_position", x, y, root_height)
  end
  if w ~= nil and h ~= nil then
    PanelRuntime.expect(panel, node, "set_size", w, h)
  end
  if font_size ~= nil then
    PanelRuntime.expect(panel, node, "set_font_size", font_size)
  end
end

local function init_projected_node(panel, node, text)
  if text ~= nil then
    PanelRuntime.init_text(panel, node, text)
  end
  PanelRuntime.init_field(panel, node, "set_visible", false)
end

function PanelRuntime.label(panel, name, options, text)
  local node = PanelRuntime.require_node(panel._factory:create_label(name, options), name)
  init_projected_node(panel, node, text)
  return node
end

function PanelRuntime.button(panel, name, options, text)
  local node = PanelRuntime.require_node(panel._factory:create_button(name, options), name)
  init_projected_node(panel, node, text)
  return node
end

local function write_resolution(panel, width, height)
  panel._width:set(width)
  panel._height:set(height)
end

function PanelRuntime.set_resolution(panel, width, height)
  Spoke.batch(write_resolution, panel, width, height)
end

-- disposed_first 区分两组既有边界契约：选色/HUD 释放后不检查初始化直接校验画幅，其余先检查初始化。
function PanelRuntime.relayout(panel, sw, sh, fallback, message, disposed_first)
  if disposed_first and panel._disposed then
    return valid_resolution(sw) and valid_resolution(sh)
  end
  if not panel._initialized then
    error(message, 3)
  end
  if not valid_resolution(sw) or not valid_resolution(sh) then
    return false
  end
  if panel._disposed then
    return true
  end
  PanelRuntime.set_resolution(panel, sw, sh)
  return PanelRuntime.sync(panel, fallback)
end

function PanelRuntime.apply_layout(panel, width, height, layout_fn, extra)
  if not valid_resolution(width) or not valid_resolution(height) then
    return false
  end
  if width == panel._layout_width and height == panel._layout_height then
    return false
  end
  if panel._factory.set_layout_size ~= nil then
    panel._factory:set_layout_size(width, height)
  end
  layout_fn(panel, width, height, extra)
  panel._layout_width, panel._layout_height = width, height
  return true
end

local function reconcile(panel, retry)
  for _, slot in ipairs(panel._projection.slots) do
    if panel._disposed then return end
    local cached = slot.depth == 0 and not slot.dirty and slot.has_ok
      and slot.last1 == slot.v1 and slot.last2 == slot.v2
    if not cached and (retry or slot.depth > 0 or slot.attempted_version ~= slot.vversion) then
      write_slot(panel, slot)
    end
  end
end

function PanelRuntime.clean(panel)
  if panel._disposed or panel._projection_error ~= nil then return false end
  for _, slot in ipairs(panel._projection.slots) do
    if slot.dirty and slot.depth == 0 then return false end
  end
  return true
end

function PanelRuntime.hidden(panel)
  local has_visibility = false
  for _, slot in ipairs(panel._projection.slots) do
    if slot.method == "set_visible" then
      if slot.v1 ~= false or slot.dirty or slot.depth > 0 then return false end
      has_visibility = true
    end
  end
  return has_visibility
end

function PanelRuntime.request_retry(panel)
  if panel._retry_ports ~= nil and not panel._disposed and not PanelRuntime.clean(panel) then
    panel._retry_state:set(panel._retry_state:now() + 1)
    panel._retry_ports:request_tick()
  end
end

local function project_slots(panel, derive, input, retry)
  derive(panel, input)
  reconcile(panel, retry)
end

local function project(panel, derive, input, retry)
  local notify = panel._factory._panel_projected
  local hidden = notify ~= nil and PanelRuntime.hidden(panel)
  local previous = panel._in_projection
  panel._in_projection = true
  local ok, err = pcall(project_slots, panel, derive, input, retry)
  panel._in_projection = previous
  panel._projection_error = not ok and err or nil
  if notify ~= nil and not panel._disposed and not hidden and PanelRuntime.hidden(panel) then
    notify(panel._factory)
  end
end

local function flush_owned(panel, tree)
  local previous = panel._in_own_flush
  panel._in_own_flush = true
  local ok, err = pcall(tree.flush, tree)
  panel._in_own_flush = previous
  if not ok or tree.fault ~= nil then error(tostring(tree.fault or err), 0) end
end

function PanelRuntime.sync(panel, fallback)
  if panel._disposed then return false end
  if panel._in_projection or panel._in_own_flush then
    if fallback == nil then return true end
    project(panel, fallback, nil, true)
    return PanelRuntime.clean(panel)
  end
  if not panel._spoke_attached then
    local tree, fault = Spoke.SpokeTree.spawn_manual(Spoke.LambdaEpoch.new(function(builder)
      panel:attach_spoke(builder)
    end), nil, { rollback_on_error = true })
    if fault ~= nil then error(tostring(fault), 0) end
    panel._owned_spoke_tree = tree
  end
  local tree = panel._owned_spoke_tree
  if tree == nil then
    if panel._factory._slot_key == nil then PanelRuntime.request_retry(panel) end
    return true
  end
  if fallback == nil or panel._projection_error ~= nil then PanelRuntime.request_retry(panel) end
  if tree:has_pending() then
    flush_owned(panel, tree)
  end
  if fallback == nil then
    if not PanelRuntime.clean(panel) and not panel._disposed then
      PanelRuntime.request_retry(panel)
      if tree:has_pending() then flush_owned(panel, tree) end
    end
    return PanelRuntime.clean(panel)
  end
  if not PanelRuntime.clean(panel) and not panel._disposed and panel._projection_error == nil then
    local previous = panel._in_projection
    panel._in_projection = true
    local ok, err = pcall(reconcile, panel, true)
    panel._in_projection = previous
    if not ok then error(err, 0) end
  end
  return PanelRuntime.clean(panel)
end

function PanelRuntime.effect(panel, builder, derive)
  panel._spoke_attached = true
  panel._retry_ports = builder:ports()
  panel._retry_revision = panel._retry_state:now()
  local first = true
  builder:call(Spoke.Effect.new(function(effect)
    if panel._disposed then return end
    local revision = effect:d(panel._retry_state)
    local retry = revision ~= panel._retry_revision
      or (first and panel._owned_spoke_tree == nil and panel._factory._slot_key == nil)
    first = false
    panel._retry_revision = revision
    project(panel, derive, effect, retry)
  end))
end

return PanelRuntime
