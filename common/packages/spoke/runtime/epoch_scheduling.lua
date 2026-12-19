local SpokeRuntime = require("common.packages.spoke.runtime.spoke_runtime")

---@class Spoke.EpochScheduling
local EpochScheduling = {}

---@param epoch Spoke.EpochInternal
function EpochScheduling.request_tick_now(epoch)
  if epoch._is_pending
    or epoch.is_detached
    or epoch._detaching
    or epoch.fault ~= nil
    or epoch._detach_requested then
    return
  end
  epoch._is_pending = true
  local ticker = epoch._ticker
  if ticker ~= nil and ticker._schedule ~= nil then
    ticker:_schedule(epoch)
  elseif epoch._is_tree then
    if not epoch._is_manual then
      ---@cast epoch Spoke.SpokeTreeInternal
      SpokeRuntime.schedule(epoch)
    end
  else
    local tree = epoch._tree
    if tree ~= nil and tree._schedule ~= nil then
      (tree --[[@as Spoke.TickerInternal]]):_schedule(epoch)
    end
  end
end

---@param epoch Spoke.EpochInternal
function EpochScheduling.request_tick_deferred(epoch)
  local frame = epoch._frame_handle
  if frame ~= nil then
    local rt = frame._runtime
    local idx = frame._index
    if idx <= rt._frame_count and rt._frame_versions[idx] == frame._version then
      local fn = epoch._request_tick
      if fn then
        frame:on_pop_self(fn)
      end
      return
    end
  end
  EpochScheduling.request_tick_now(epoch)
end

---@param epoch Spoke.EpochInternal
---@return fun()
function EpochScheduling.make_request_tick(epoch)
  return function()
    EpochScheduling.request_tick_now(epoch)
  end
end

return EpochScheduling
