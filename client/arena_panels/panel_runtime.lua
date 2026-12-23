local Spoke = require("common.packages.spoke.api")

---@class ClientPanelScope
---@field call fun(self: ClientPanelScope, epoch: any): any
local PanelRuntime = {}

function PanelRuntime.ensure_attached(panel)
  if not panel._spoke_attached then
    local root = Spoke.LambdaEpoch.new(function(builder)
      panel:attach_spoke(builder)
    end)
    Spoke.SpokeTree.spawn(root)
  end
end

function PanelRuntime.set_resolution(panel, width, height)
  panel._width:set(width)
  panel._height:set(height)
end

return PanelRuntime
