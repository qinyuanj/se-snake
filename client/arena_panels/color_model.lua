-- 进房选色视图模型：只消费服务端快照确认已生效配色，不以本地点击判定出生或权威结果。
local Protocol = require("common.arena_messages.api").Protocol
local ReadOnly = require("client.arena_panels.read_only")
local ColorConfig = require("client.arena_panels.color_config")
local Spoke = require("common.packages.spoke.api")

local LIMITS = Protocol.LIMITS
local PLAYER_KIND = Protocol.ENTITY_KINDS.PLAYER
local COLORS = ColorConfig.COLORS
local COLOR_COUNT = ColorConfig.COLOR_COUNT

local function is_integer_in_range(value, lower, upper)
  return type(value) == "number"
    and value == value
    and value ~= math.huge
    and value ~= -math.huge
    and value == math.floor(value)
    and value >= lower
    and value <= upper
end

local function valid_request_id(request_id)
  return type(request_id) == "string" and #request_id > 0
end

local function find_local_snake(source, local_account_id)
  if type(source) ~= "table" then
    return nil
  end
  local snakes = source.snakes
  if type(snakes) ~= "table" then
    return nil
  end
  local local_entity_id = source.local_entity_id
  if local_entity_id == nil then
    local local_player = source.local_player
    if type(local_player) == "table" then
      local_entity_id = local_player.entity_id
      if local_account_id == nil then
        local_account_id = local_player.account_id
      end
    end
  end
  if local_entity_id ~= nil then
    for i = 1, #snakes do
      local snake = snakes[i]
      if snake ~= nil and snake.entity_id == local_entity_id then
        return snake
      end
    end
    return nil
  end
  if local_account_id == nil then
    return nil
  end
  for i = 1, #snakes do
    local snake = snakes[i]
    if snake ~= nil and snake.account_id == local_account_id then
      return snake
    end
  end
  return nil
end

local function selected_color(pending, confirmed)
  return pending or confirmed
end

local function status_text(pending, confirmed)
  if pending ~= nil then
    return ColorConfig.STATUS_PENDING
  end
  return confirmed and ColorConfig.CONFIRMED_TEXT[confirmed] or ColorConfig.STATUS_PROMPT
end

local function refresh_view(model)
  local backing = model._backing
  local pending = model._pending_state:now()
  local confirmed = model._confirmed_state:now()
  if backing.pending_color_index == pending and backing.confirmed_color_index == confirmed then
    return
  end
  backing.pending_color_index = pending
  backing.confirmed_color_index = confirmed
  local selected = selected_color(pending, confirmed)
  backing.selected_color_index = selected
  backing.visible = confirmed == nil
  backing.status_text = status_text(pending, confirmed)
  local enabled = backing.visible and pending == nil
  for i = 1, COLOR_COUNT do
    local entry = model._color_backings[i]
    entry.selected = selected == i
    entry.enabled = enabled
  end
end

---@class ClientColorModel
---@field _backing table
---@field _color_backings table[]
---@field _view table
---@field _local_account_id string?
---@field _pending_state SpokeState
---@field _confirmed_state SpokeState
local ColorModel = {}
ColorModel.__index = ColorModel
ColorModel.selected_color = selected_color
ColorModel.status_text = status_text

---@param options table?
---@return ClientColorModel
function ColorModel.new(options)
  local local_account_id = nil
  if type(options) == "table" then
    local_account_id = options.local_account_id
  end
  local color_backings = {}
  local color_views = {}
  for i = 1, COLOR_COUNT do
    local def = COLORS[i]
    ---@cast def ClientColorPaletteDef
    local entry = {
      index = i,
      label = def.label,
      r = def.r,
      g = def.g,
      b = def.b,
      selected = false,
      enabled = true,
    }
    color_backings[i] = entry
    color_views[i] = ReadOnly.wrap(entry)
  end
  local backing = {
    visible = true,
    selected_color_index = nil,
    pending_color_index = nil,
    confirmed_color_index = nil,
    status_text = ColorConfig.STATUS_PROMPT,
    colors = ReadOnly.wrap(color_views),
  }
  local self = setmetatable({
    _backing = backing,
    _color_backings = color_backings,
    _view = ReadOnly.wrap(backing),
    _local_account_id = local_account_id,
    _pending_state = Spoke.State.new(),
    _confirmed_state = Spoke.State.new(),
  }, ColorModel)
  return self
end

local function confirm(model, index)
  model._confirmed_state:set(index)
  if model._pending_state:now() == index then
    model._pending_state:set(nil)
  end
end

---@param source table?
---@return table
function ColorModel:update(source)
  local snake = find_local_snake(source, self._local_account_id)
  if snake ~= nil
    and snake.kind == PLAYER_KIND
    and is_integer_in_range(snake.color_index, LIMITS.MIN_COLOR_INDEX, LIMITS.MAX_COLOR_INDEX)
  then
    Spoke.batch(confirm, self, snake.color_index)
  end
  refresh_view(self)
  return self._view
end

---@param color_index integer
---@param request_id string
---@return boolean
function ColorModel:begin_select(color_index, request_id)
  if self._confirmed_state:now() ~= nil
    or self._pending_state:now() ~= nil
    or not valid_request_id(request_id)
    or not is_integer_in_range(color_index, LIMITS.MIN_COLOR_INDEX, LIMITS.MAX_COLOR_INDEX)
  then
    return false
  end
  Spoke.batch(self._pending_state.set, self._pending_state, color_index)
  refresh_view(self)
  return true
end

---@return table
function ColorModel:view()
  refresh_view(self)
  return self._view
end

return ColorModel
