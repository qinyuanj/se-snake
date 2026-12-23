local Spoke = require("common.packages.spoke.api")

---@class ClientPanelRuntime
---@field _spoke_attached boolean?
---@field _owned_spoke_tree SpokeTreeInstance?
---@field _projection table
---@field _revision integer
---@field _height SpokeState
---@field _retry_state SpokeState
---@field _retry_ports ClientPanelTickPorts?
---@field _in_effect boolean?
---@field _sync_depth integer?
---@field _disposed boolean?
---@field _factory ClientPanelFactory
---@field attach_spoke fun(self: any, builder: ClientPanelScope)
---@class ClientPanelFactory
---@field _for_panel (fun(self: table): any)?
---@field _retry_panel_writes (fun(self: table): boolean)?
---@field _panel_writes_clean (fun(self: table): boolean)?
---@field _slot_key string?
---@field _stop_panel_writes (fun(self: table))?
local PanelRuntime = {}

function PanelRuntime.factory(factory)
  return factory._for_panel and factory:_for_panel() or factory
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

---@param panel ClientPanelRuntime
local function ensure_tree(panel)
  if not panel._spoke_attached and not panel._disposed then
    local tree, fault = Spoke.SpokeTree.spawn_manual(Spoke.LambdaEpoch.new(function(builder)
      panel:attach_spoke(builder)
    end), nil, { rollback_on_error = true })
    if fault ~= nil then
      PanelRuntime.dispose(panel)
      error(tostring(fault), 0)
    end
    panel._owned_spoke_tree = tree
  end
end

function PanelRuntime.new_projection()
  return { by_node = {}, slots = {} }
end

function PanelRuntime.expect(panel, node, method, first, second)
  local projection = panel._projection
  local fields = projection.by_node[node]
  if fields == nil then
    fields = {}
    projection.by_node[node] = fields
  end
  local slot = fields[method]
  if slot == nil then
    slot = { node = node, method = method }
    fields[method] = slot
    projection.slots[#projection.slots + 1] = slot
  end
  local layout_height = method == "set_position" and panel._height:now() or nil
  if slot.first ~= first or slot.second ~= second or slot.layout_height ~= layout_height then
    slot.first, slot.second = first, second
    slot.layout_height = layout_height
    slot.pending = true
    panel._revision = panel._revision + 1
  end
end

local function reconcile(panel, derive, retry, partition)
  (partition or derive)(panel)
  repeat
    local revision = panel._revision
    for _, slot in ipairs(panel._projection.slots) do
      if panel._disposed then
        return
      end
      local first, second = slot.first, slot.second
      local layout_height = slot.layout_height
      local current = slot.written and slot.last_first == first and slot.last_second == second
        and slot.last_layout_height == layout_height
      local in_flight = slot.writing and slot.in_first == first and slot.in_second == second
        and slot.in_layout_height == layout_height
      if not current and not in_flight and (retry or slot.pending) then
        local writing, in_first, in_second, in_layout_height =
          slot.writing, slot.in_first, slot.in_second, slot.in_layout_height
        slot.writing, slot.in_first, slot.in_second, slot.in_layout_height = true, first, second, layout_height
        local ok, result = pcall(slot.node[slot.method], slot.node, first, second)
        slot.writing, slot.in_first, slot.in_second, slot.in_layout_height =
          writing, in_first, in_second, in_layout_height
        if slot.first == first and slot.second == second and slot.layout_height == layout_height then
          slot.pending = false
          slot.written = ok and result ~= false
          if slot.written then
            slot.last_first, slot.last_second, slot.last_layout_height = first, second, layout_height
          end
        elseif ok and result ~= false then
          slot.written, slot.pending = false, true
        end
      end
      if revision ~= panel._revision then
        break
      end
    end
    if revision == panel._revision then
      return
    end
    derive(panel)
  until panel._disposed
end

local function clean(panel)
  if panel._disposed then
    return false
  end
  if panel._factory._panel_writes_clean ~= nil then
    return panel._factory:_panel_writes_clean()
  end
  for _, slot in ipairs(panel._projection.slots) do
    if not slot.written and not slot.writing then
      return false
    end
  end
  return true
end

function PanelRuntime.sync(panel, derive)
  if panel._disposed then
    return false
  end
  ensure_tree(panel)
  local depth = panel._sync_depth or 0
  panel._sync_depth = depth + 1
  reconcile(panel, derive, panel._factory._slot_key == nil)
  panel._sync_depth = depth
  if depth > 0 then
    return clean(panel)
  end
  if not clean(panel) and not panel._disposed and not panel._in_effect and panel._factory._slot_key == nil then
    panel._retry_state:set(panel._retry_state:now() + 1)
    if panel._retry_ports ~= nil then
      panel._retry_ports:request_tick()
    end
  end
  local tree = panel._owned_spoke_tree
  if tree ~= nil and tree:has_pending() and not panel._in_effect then
    tree:flush()
  end
  if tree ~= nil and tree.fault ~= nil then
    error(tostring(tree.fault), 0)
  end
  return clean(panel)
end

function PanelRuntime.effect(panel, builder, observe, derive, partition)
  builder:call(Spoke.Effect.new(function(effect)
    if not panel._disposed then
      observe(effect)
      panel._in_effect = true
      reconcile(panel, derive, false, partition)
      panel._in_effect = false
    end
  end))
end

function PanelRuntime.attach(panel, builder, derive)
  panel._spoke_attached = true
  panel._retry_ports = builder:ports()
  if panel._factory._slot_key ~= nil then
    return
  end
  local retry_revision = panel._retry_state:now()
  builder:call(Spoke.Effect.new(function(effect)
    local revision = effect:d(panel._retry_state)
    if not panel._disposed and retry_revision ~= revision then
      retry_revision = revision
      panel._in_effect = true
      if panel._factory._retry_panel_writes ~= nil then
        panel._factory:_retry_panel_writes()
      else
        reconcile(panel, derive, true)
      end
      panel._in_effect = false
    end
  end))
end

return PanelRuntime
