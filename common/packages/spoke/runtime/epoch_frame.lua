local SpokeException = require("common.packages.spoke.runtime.spoke_exception")
local SpokeRuntime = require("common.packages.spoke.runtime.spoke_runtime")
local RuntimeFrames = require("common.packages.spoke.runtime.runtime_frames")
local EpochBuilder = require("common.packages.spoke.runtime.epoch_builder")

---@class Spoke.EpochFrame
local EpochFrame = {}

---@generic T
---@param value T
---@return T
local function identity_error(value)
  return value
end

---@param epoch Spoke.Epoch
---@param phase string
---@param error_value any
---@return Spoke.SpokeException
function EpochFrame.wrap_fault(epoch, phase, error_value)
  if SpokeException.is(error_value) then
    return error_value
  end
  return SpokeException.new(
    "Uncaught Exception in " .. phase,
    error_value,
    epoch,
    phase,
    SpokeRuntime.snapshot_frames())
end

---@param epoch Spoke.EpochInternal
---@param phase Spoke.FrameKind
---@param body fun(builder: Spoke.EpochBuilderInternal, arg?: any): any
---@param arg? any
---@return boolean ok
---@return any result
---@return Spoke.FrameHandle frame
function EpochFrame.run(epoch, phase, body, arg)
  local depth = epoch._frame_depth + 1
  epoch._frame_depth = depth
  local frame_obj
  local reuse
  if depth == 1 then
    reuse = epoch._reusable_handle
    frame_obj = epoch._reusable_frame
    if frame_obj == nil then
      frame_obj = { type = phase, epoch = epoch }
      epoch._reusable_frame = frame_obj
    else
      frame_obj.type = phase
    end
  else
    frame_obj = { type = phase, epoch = epoch }
  end
  local frame = RuntimeFrames.push(SpokeRuntime, frame_obj, reuse)
  if depth == 1 and reuse == nil then
    epoch._reusable_handle = frame
  end
  local prev_frame_handle = epoch._frame_handle
  epoch._frame_handle = frame
  local builder
  if phase == "Tick" then
    local reuse_builder = depth == 1 and epoch._tick_builder or nil
    local make_builder = epoch._make_tick_builder
    if make_builder ~= nil then
      builder = make_builder(epoch, frame, reuse_builder)
    elseif reuse_builder then
      builder = reuse_builder
      builder._frame_handle = frame
      builder._active = true
    else
      builder = EpochBuilder.new(epoch, frame)
    end
    if depth == 1 then
      epoch._tick_builder = builder
    end
  else
    builder = EpochBuilder.new(epoch, frame)
  end
  local ok, result = xpcall(body, identity_error, builder, arg)
  builder._active = false
  if depth > 1 then
    epoch._frame_handle = prev_frame_handle
  end
  if epoch._is_ticker and phase == "Tick" then
    epoch._is_ticking = false
  end
  epoch._frame_depth = depth - 1
  return ok, result, frame
end

---@param epoch Spoke.EpochInternal
---@param frame Spoke.FrameHandle
---@return boolean
function EpochFrame.settle_detach_request(epoch, frame)
  if not epoch._detach_requested or epoch._frame_depth > 0 then
    return false
  end
  frame:on_pop_self(function()
    epoch:_perform_detach()
  end)
  return true
end

---@param epoch Spoke.EpochInternal
---@param phase string
---@param frame Spoke.FrameHandle
---@param error_value any
function EpochFrame.fail(epoch, phase, frame, error_value)
  epoch.fault = EpochFrame.wrap_fault(epoch, phase, error_value)
  EpochFrame.settle_detach_request(epoch, frame)
  SpokeRuntime.pop()
  error(epoch.fault, 0)
end

return EpochFrame
