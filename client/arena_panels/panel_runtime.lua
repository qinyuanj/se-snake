local Spoke = require("common.packages.spoke.api")

---@class ClientPanelRuntime
---@field _spoke_attached boolean?
---@field _owned_spoke_tree SpokeTreeInstance?
---@field _syncing boolean?
---@field _disposed boolean?
---@field _factory ClientPanelFactory
---@field attach_spoke fun(self: any, builder: ClientPanelScope)
---@class ClientPanelFactory
---@field _for_panel (fun(self: table): any)?
---@field _retry_panel_writes (fun(self: table): boolean)?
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
---@return boolean
local function maintain(panel)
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
  local tree = panel._owned_spoke_tree
  if tree ~= nil and tree:has_pending() then
    tree:flush()
  end
  if tree ~= nil and tree.fault ~= nil then
    error(tostring(tree.fault), 0)
  end
  local factory = panel._factory
  return not panel._disposed and (factory._retry_panel_writes == nil or factory:_retry_panel_writes())
end

local function sync_projection(panel, project)
  project(panel)
  return maintain(panel)
end

---@param panel ClientPanelRuntime
---@param project fun(panel: any)
function PanelRuntime.sync(panel, project)
  if panel._disposed then
    return false
  end
  if panel._syncing then
    project(panel)
    return not panel._disposed
  end
  panel._syncing = true
  local ok, projected = pcall(sync_projection, panel, project)
  panel._syncing = false
  if not ok then
    PanelRuntime.dispose(panel)
    error(projected, 0)
  end
  return projected
end

function PanelRuntime.attach(panel, builder, observe, project)
  panel._spoke_attached = true
  builder:call(Spoke.Effect.new(function(effect)
    if not panel._disposed then
      effect:d(panel._visible)
      effect:d(panel._width)
      effect:d(panel._height)
      observe(panel._model, effect)
      project(panel)
    end
  end))
end

return PanelRuntime
