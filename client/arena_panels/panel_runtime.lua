local Spoke = require("common.packages.spoke.api")

---@class ClientPanelRuntime
---@field _spoke_attached boolean?
---@field _owned_spoke_tree SpokeTreeInstance?
---@field _flushing_spoke boolean?
---@field _disposed boolean?
---@field _factory { _retry_panel_writes: (fun(self: table): boolean)? }
---@field attach_spoke fun(self: any, builder: ClientPanelScope)
local PanelRuntime = {}

---@param panel ClientPanelRuntime
function PanelRuntime.dispose(panel)
  panel._disposed = true
  local tree = panel._owned_spoke_tree
  panel._owned_spoke_tree = nil
  if tree ~= nil then
    tree:dispose()
  end
end

local function project(panel, tree)
  if tree:has_pending() then
    tree:flush()
  end
  if panel._disposed or tree.fault ~= nil then
    return false
  end
  local factory = panel._factory
  return factory._retry_panel_writes == nil or factory:_retry_panel_writes()
end

---@param panel ClientPanelRuntime
---@return boolean
function PanelRuntime.flush(panel)
  if panel._disposed then
    return false
  end
  if not panel._spoke_attached then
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
  if tree == nil or panel._flushing_spoke then
    return true
  end
  panel._flushing_spoke = true
  local ok, projected = pcall(project, panel, tree)
  panel._flushing_spoke = false
  if not ok or tree.fault ~= nil then
    PanelRuntime.dispose(panel)
    error(tostring(tree.fault or projected), 0)
  end
  return projected and not panel._disposed
end

return PanelRuntime
