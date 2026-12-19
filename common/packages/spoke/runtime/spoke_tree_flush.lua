local SpokeException = require("common.packages.spoke.runtime.spoke_exception")
local EpochFrame = require("common.packages.spoke.runtime.epoch_frame")

---@class Spoke.TreeFlush
local TreeFlush = {}

---@generic T
---@param value T
---@return T
local function identity(value)
  return value
end

---@param tree Spoke.SpokeTreeInternal
---@param fault Spoke.SpokeException
---@param message string
local function halt(tree, fault, message)
  tree.fault = fault
  tree:_clear_pending()
  tree:_log_error(message, fault)
end

---@param tree Spoke.SpokeTreeInternal
local function flush_all(tree)
  tree:_flush_all_pending()
end

---@param tree Spoke.SpokeTreeInternal
local function tick_single(tree)
  tree:tick_next()
end

---@param tree Spoke.SpokeTreeInternal
---@param context Spoke.TickContext
function TreeFlush.drive(tree, context)
  local _ = context
  local cmd = tree._command
  if not cmd or not tree:has_pending() then
    return
  end
  local runner = cmd == "tick" and tick_single or flush_all
  local ok, error_value = xpcall(runner, identity, tree)
  if not ok then
    local fault = SpokeException.is(error_value)
      and (error_value --[[@as Spoke.SpokeException]])
      or EpochFrame.wrap_fault(tree, "Tick", error_value)
    halt(tree, fault, "[SpokeTree] flush error")
  end
end

return TreeFlush
