-- 服务端运行编排：固定步长累加驱动权威模拟并产出协议消息，不访问引擎全局。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Core = require("server.arena.api")

local FIXED_STEP_S = 1 / Kernel.Config.TICK_RATE
local ACCUMULATOR_EPSILON_S = 1e-9
local SNAPSHOT_INTERVAL_TICKS = Protocol.SNAPSHOT.INTERVAL_TICKS

---@class SnakeRuntimeTransport
---@field broadcast fun(channel_name: string, wire: string): boolean, string?
---@field send_snapshot (fun(): boolean, string?)?
---@field recipient fun(account_id: string): any
---@field deliver fun(recipient: any, message: table): boolean, string?

---@class SnakeRuntime
---@field _simulation SnakeSimulation?
---@field _accumulator_s number
---@field _outbound_seq integer
---@field _transport SnakeRuntimeTransport?
---@field _purchase_handler (fun(account_id: string, message: table): boolean, string?)?
---@field _event_observer (fun(events: table[]))?
---@field _snapshot_encoder table?
local Runtime = {}
Runtime.__index = Runtime

---@param options table?
---@return SnakeRuntime
function Runtime.new(options)
  local simulation = Core.Simulation.new(options)
  ---@cast simulation SnakeSimulation
  return setmetatable({
    _simulation = simulation,
    _accumulator_s = 0,
    _outbound_seq = 0,
    _transport = nil,
    _purchase_handler = nil,
    _event_observer = nil,
    _snapshot_encoder = Protocol.SnapshotEncoder.new(),
  }, Runtime)
end

---@param transport SnakeRuntimeTransport
function Runtime:bind_transport(transport)
  self._transport = transport
end

---@param handler (fun(account_id: string, message: table): boolean, string?)?
function Runtime:bind_purchase_handler(handler)
  self._purchase_handler = handler
end

---@param observer (fun(events: table[]))?
function Runtime:bind_event_observer(observer)
  self._event_observer = observer
end

---@return integer
function Runtime:_next_seq()
  self._outbound_seq = self._outbound_seq + 1
  return self._outbound_seq
end

---@return integer
function Runtime:next_outbound_seq()
  return self:_next_seq()
end

---@param account_id string
---@param context table
---@return boolean, string?
function Runtime:sync_account_context(account_id, context)
  local simulation = self._simulation
  if simulation == nil then
    return false, "not_mounted"
  end
  return simulation:set_account_context(account_id, context)
end

---@param account_id string
---@param product string
---@return table?
function Runtime:validate_purchase(account_id, product)
  local simulation = self._simulation
  if simulation == nil then
    return nil
  end
  return simulation:validate_purchase(account_id, product)
end

---@param account_id string
---@param product string
---@param request_id string
---@return table?
function Runtime:apply_purchase(account_id, product, request_id)
  local simulation = self._simulation
  if simulation == nil then
    return nil
  end
  return simulation:apply_purchase(account_id, product, request_id)
end

function Runtime:validate_revive(account_id)
  return self._simulation ~= nil and self._simulation:validate_revive(account_id) or nil
end

function Runtime:set_unavailable_products(products)
  if self._simulation ~= nil then
    self._simulation:set_unavailable_products(products)
  end
end

function Runtime:apply_paid_revive(account_id, mode, request_id)
  return self._simulation ~= nil and self._simulation:apply_paid_revive(account_id, mode, request_id) or nil
end

---@param message_type string
---@param fields table
---@return string?, string?
function Runtime:_encode_outbound(message_type, fields)
  local message, message_err = Protocol.new_message(message_type, self:_next_seq(), fields)
  if message == nil then
    return nil, message_err
  end
  return Protocol.encode(message)
end

---@param events table[]
---@return boolean, string?
function Runtime:_send_events(events)
  local transport = self._transport
  local total = #events
  if total == 0 or transport == nil then
    return true
  end
  local max_events = Protocol.LIMITS.MAX_EVENTS
  local chunk = {}
  local fields = { events = chunk }
  local first = 1
  while first <= total do
    local count = total - first + 1
    if count > max_events then
      count = max_events
    end
    for i = 1, count do
      chunk[i] = events[first + i - 1]
    end
    for i = count + 1, #chunk do
      chunk[i] = nil
    end
    local wire, encode_err = self:_encode_outbound(Protocol.MESSAGE_TYPES.EVENT, fields)
    if wire == nil then
      return false, encode_err
    end
    transport.broadcast(Protocol.CHANNELS.EVENT, wire)
    first = first + count
  end
  return true
end

---@return boolean, string?
function Runtime:_send_snapshot()
  local simulation = self._simulation
  if simulation == nil then
    return false, "not_mounted"
  end
  local transport = self._transport
  if transport == nil then
    return true
  end
  if transport.send_snapshot ~= nil then
    return transport.send_snapshot()
  end
  local wire, encode_err = self:snapshot_wire(nil)
  if wire == nil then
    return false, encode_err
  end
  return transport.broadcast(Protocol.CHANNELS.SNAPSHOT, wire)
end

---@param local_account_id string?
---@return string?, string?
function Runtime:snapshot_wire(local_account_id)
  local simulation = self._simulation
  if simulation == nil then
    return nil, "not_mounted"
  end
  local seq = self:_next_seq()
  local encoder = self._snapshot_encoder
  if encoder == nil then
    return nil, "not_mounted"
  end
  local wire = simulation:write_snapshot_wire(seq, local_account_id, encoder)
  if #wire > Protocol.LIMITS.MAX_WIRE_BYTES then
    return nil, Protocol.ERRORS.MESSAGE_TOO_LARGE
  end
  return wire, nil
end

---@return boolean, string?, string?
function Runtime:_deliver_command_results(transport, results)
  for i = 1, #results do
    local result = results[i]
    if result.recipient == nil then
      goto continue
    end
    local fields = {
      request_id = result.request_id,
      entity_id = result.entity_id,
      account_id = result.account_id,
      mode = result.mode,
      ok = result.ok,
    }
    if result.reason ~= nil then
      fields.reason = result.reason
    end
    local message, message_err = Protocol.new_message(
      Protocol.MESSAGE_TYPES.REVIVE_RESULT,
      self:_next_seq(),
      fields
    )
    if message == nil then
      return false, message_err
    end
    transport.deliver(result.recipient, message)
    ::continue::
  end
  return true
end

---@return boolean, string?
function Runtime:_step_once()
  local simulation = self._simulation
  if simulation == nil then
    return false, "not_mounted"
  end
  local tick = simulation:step()
  local events = simulation:drain_events()
  local transport = self._transport
  local results = simulation:drain_command_results()
  if transport ~= nil then
    for index = 1, #results do
      local result = results[index]
      result.recipient = transport.recipient(result.account_id)
    end
  end
  local observer = self._event_observer
  if #events > 0 and observer ~= nil then
    observer(events)
  end
  local events_ok, events_err = self:_send_events(events)
  if not events_ok then
    return false, events_err
  end
  if self._simulation ~= nil and transport ~= nil then
    local results_ok, results_err = self:_deliver_command_results(transport, results)
    if not results_ok then
      return false, results_err
    end
  end
  if tick % SNAPSHOT_INTERVAL_TICKS == 0 then
    return self:_send_snapshot()
  end
  return true
end

---@param account_id string
---@param wire any
---@return boolean, string?
function Runtime:receive_wire(account_id, wire)
  local simulation = self._simulation
  if simulation == nil then
    return false, "not_mounted"
  end
  local message, decode_err = Protocol.decode_payload(wire)
  if message == nil then
    return false, decode_err
  end
  if message.channel ~= Protocol.CHANNELS.COMMAND then
    return false, Protocol.ERRORS.CHANNEL_MISMATCH
  end
  if message.type == Protocol.MESSAGE_TYPES.GM_COMMAND then
    return false, Protocol.ERRORS.INVALID_PAYLOAD
  end
  if self._purchase_handler ~= nil and (message.type == Protocol.MESSAGE_TYPES.PURCHASE_REQUEST
    or (message.type == Protocol.MESSAGE_TYPES.CHOOSE_REVIVE and message.mode ~= Protocol.REVIVE_MODES.FREE)) then
    return self._purchase_handler(account_id, message)
  end
  return simulation:submit(account_id, message)
end

-- 仅宿主 GM 自定义事件经严格校验后调用，不走 RemoteEvent 指令通道。
---@param account_id string
---@param message table
---@return boolean, string?
function Runtime:submit_gm(account_id, message)
  local simulation = self._simulation
  if simulation == nil then
    return false, "not_mounted"
  end
  if type(message) ~= "table" or message.type ~= Protocol.MESSAGE_TYPES.GM_COMMAND then
    return false, Protocol.ERRORS.INVALID_PAYLOAD
  end
  return simulation:submit_gm(account_id, message)
end

---@param account_id string
---@return boolean
function Runtime:leave(account_id)
  local simulation = self._simulation
  if simulation == nil then
    return false
  end
  return simulation:leave(account_id)
end

---@param delta_seconds number
---@return integer 本次累加推进的 tick 数
function Runtime:advance(delta_seconds)
  if self._simulation == nil then
    return 0
  end
  if type(delta_seconds) ~= "number"
    or delta_seconds ~= delta_seconds
    or delta_seconds <= 0
    or delta_seconds == math.huge
  then
    return 0
  end

  self._accumulator_s = self._accumulator_s + delta_seconds
  local steps = 0
  while self._simulation ~= nil and self._accumulator_s + ACCUMULATOR_EPSILON_S >= FIXED_STEP_S do
    self._accumulator_s = self._accumulator_s - FIXED_STEP_S
    if self._accumulator_s < 0 then
      self._accumulator_s = 0
    end
    self:_step_once()
    steps = steps + 1
  end
  return steps
end

function Runtime:dispose()
  self._transport = nil
  self._purchase_handler = nil
  self._event_observer = nil
  self._simulation = nil
  self._accumulator_s = 0
  self._snapshot_encoder = nil
end

return Runtime
