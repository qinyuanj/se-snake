-- 战场视图内部投影：校验并消费权威快照，维护插值视图与相机目标。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Camera = require("client.arena_view.camera")
local Interpolation = require("client.arena_view.interpolation")
local ReadOnly = require("client.arena_view.read_only")

local Formulas = Kernel.Formulas
local ERRORS = Protocol.ERRORS

---@class ClientArenaProjection
---@field _interpolation ClientArenaInterpolationBuffer
---@field _camera ClientArenaCamera
---@field _latest_seq integer?
---@field _latest_tick integer?
---@field _view_backing table
---@field _view table
local Projection = {}
Projection.__index = Projection

Projection.ERRORS = {
  STALE_SNAPSHOT = "stale_snapshot",
}

local function validate_snapshot(message)
  local normalized, error_code = Protocol.validate_message(message)
  if normalized == nil then
    return false, error_code
  end
  if normalized.channel ~= Protocol.CHANNELS.SNAPSHOT then
    return false, ERRORS.CHANNEL_MISMATCH
  end
  if normalized.type ~= Protocol.MESSAGE_TYPES.SNAPSHOT then
    return false, ERRORS.INVALID_PAYLOAD
  end
  return true, nil, normalized
end

---@param options table?
---@return ClientArenaProjection
function Projection.new(options)
  options = options or {}
  local self = setmetatable({
    _interpolation = Interpolation.new(options),
    _camera = Camera.new(),
    _latest_seq = nil,
    _latest_tick = nil,
    _view_backing = {},
  }, Projection)
  self._view = ReadOnly.wrap(self._view_backing)
  self._view_backing.camera = self._camera:view()
  self:_refresh(0)
  return self
end

---@param delta_seconds number
function Projection:_refresh(delta_seconds)
  local sample = self._interpolation:sample()
  local view = self._view_backing
  view.latest_tick = sample.latest_tick
  view.render_tick = sample.render_tick
  view.alpha = sample.alpha
  view.snakes = sample.snakes
  view.pickups = sample.pickups
  view.local_entity_id = sample.local_entity_id
  view.local_player = sample.local_player
  view.revive_waiting = sample.revive_waiting

  ---@type table?
  local local_snake = nil
  if sample.local_entity_id ~= nil then
    local snakes = sample.snakes
    for i = 1, #snakes do
      if snakes[i].entity_id == sample.local_entity_id then
        local_snake = snakes[i]
        break
      end
    end
  end
  if local_snake ~= nil then
    local size_scale = Formulas.effectiveSizePercent(
      local_snake.attributes.size_tier,
      0,
      local_snake.buffs.giantize_ticks > 0
    ) / 100
    self._camera:follow(sample.local_entity_id, local_snake.x_m, local_snake.y_m, size_scale)
  else
    self._camera:lose_target()
  end
  self._camera:advance(delta_seconds)
end

function Projection:receive_message(message)
  local valid, error_code, normalized = validate_snapshot(message)
  if not valid then
    return false, error_code
  end
  return self:receive_normalized_message(normalized)
end

---@param normalized table 已归一化快照
function Projection:receive_normalized_message(normalized)
  if type(normalized) ~= "table" then
    return false, ERRORS.INVALID_PAYLOAD
  end
  if normalized.channel ~= Protocol.CHANNELS.SNAPSHOT then
    return false, ERRORS.CHANNEL_MISMATCH
  end
  if normalized.type ~= Protocol.MESSAGE_TYPES.SNAPSHOT then
    return false, ERRORS.INVALID_PAYLOAD
  end
  if (self._latest_seq ~= nil and normalized.seq <= self._latest_seq)
    or (self._latest_tick ~= nil and normalized.tick <= self._latest_tick)
  then
    return false, Projection.ERRORS.STALE_SNAPSHOT
  end
  self._interpolation:push(normalized)
  self._latest_seq = normalized.seq
  self._latest_tick = normalized.tick
  self:_refresh(0)
  return true, nil, normalized
end

function Projection:advance(delta_seconds)
  local render_tick = self._interpolation:advance(delta_seconds)
  self:_refresh(delta_seconds)
  return render_tick
end

function Projection:view()
  return self._view
end

---@param account_id string?
function Projection:set_local_account_id(account_id)
  self._interpolation:set_local_account_id(account_id)
  self:_refresh(0)
end

return Projection
