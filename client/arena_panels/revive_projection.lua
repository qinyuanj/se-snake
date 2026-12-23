local Spoke = require("common.packages.spoke.api")
local PanelRuntime = require("client.arena_panels.panel_runtime")
local ReviveConfig = require("client.arena_panels.revive_config")
local ReviveModel = require("client.arena_panels.revive_model")

local MODE_ROWS = ReviveConfig.MODE_ROWS
local SHOP_ROWS = ReviveConfig.SHOP_ROWS
local state = Spoke.State.new
local expect = PanelRuntime.expect

---@class ClientReviveShopSignals
---@field level SpokeState
---@field max_level SpokeState
---@field price SpokeState
---@field at_max SpokeState
---@field pending SpokeState
---@field unavailable SpokeState

---@class ClientReviveProjection
---@field waiting SpokeState
---@field remaining SpokeState
---@field total SpokeState
---@field session_revive_count SpokeState
---@field pending_mode SpokeState
---@field feedback SpokeState
---@field modes SpokeState[]
---@field shop ClientReviveShopSignals[]
local ReviveProjection = {}
ReviveProjection.__index = ReviveProjection

function ReviveProjection.new()
  local modes, shop = {}, {}
  for index = 1, #MODE_ROWS do
    modes[index] = state(false)
  end
  for index, row in ipairs(SHOP_ROWS) do
    shop[index] = {
      level = state(0),
      max_level = state(row.default_max_level),
      price = state(row.default_price),
      at_max = state(false),
      pending = state(false),
      unavailable = state(false),
    }
  end
  return setmetatable({
    waiting = state(false),
    remaining = state(0),
    total = state(0),
    session_revive_count = state(0),
    pending_mode = state(),
    feedback = state(ReviveConfig.STATUS_EMPTY),
    modes = modes,
    shop = shop,
  }, ReviveProjection)
end

---@param model ClientReviveModel
function ReviveProjection:write(model, view)
  self.waiting:set(view.visible)
  self.remaining:set(view.remaining_ticks)
  self.total:set(view.total_ticks)
  self.session_revive_count:set(view.session_revive_count)
  self.feedback:set(view.feedback_text)
  local pending_mode
  for index, permission in ipairs(self.modes) do
    local row = assert(MODE_ROWS[index])
    permission:set(model:allows_mode(row.id))
    if view.modes[index].pending then pending_mode = row.id end
  end
  self.pending_mode:set(pending_mode)
  for index, signals in ipairs(self.shop) do
    local entry = view.shop[index]
    signals.level:set(entry.level)
    signals.max_level:set(entry.max_level)
    signals.price:set(entry.price_gold_beans)
    signals.at_max:set(entry.at_max_level)
    signals.pending:set(entry.pending)
    signals.unavailable:set(entry.unavailable)
  end
end

---@param builder ClientPanelScope
---@param mode_visible SpokeState
function ReviveProjection:attach(builder, mode_visible)
  local function memo(selector)
    return builder:call(Spoke.Memo.new(selector))
  end
  local visible = memo(function(read)
    local admitted = read:d(mode_visible)
    return read:d(self.waiting) and admitted ~= false
  end)
  local modes, shop = {}, {}
  for index, row in ipairs(MODE_ROWS) do
    local permission = self.modes[index]
    local allowed = memo(function(read)
      return read:d(self.waiting) and read:d(permission)
    end)
    local available = memo(function(read)
      return ReviveModel.mode_available(row.id, read:d(allowed), read:d(self.remaining))
    end)
    modes[index] = {
      disabled = memo(function(read)
        return not read:d(visible) or read:d(self.pending_mode) ~= nil or not read:d(available)
      end),
      status = memo(function(read)
        return ReviveModel.mode_status(row.id, read:d(allowed), read:d(available),
          read:d(self.pending_mode) == row.id, read:d(self.remaining))
      end),
    }
  end
  for index, signals in ipairs(self.shop) do
    shop[index] = {
      level = memo(function(read)
        return ReviveModel.level_text(read:d(signals.level), read:d(signals.max_level))
      end),
      price = memo(function(read)
        return ReviveModel.price_text(read:d(signals.price))
      end),
      disabled = memo(function(read)
        return not ReviveModel.shop_enabled(read:d(visible), read:d(signals.at_max),
          read:d(signals.pending), read:d(signals.unavailable))
      end),
      status = memo(function(read)
        return ReviveModel.shop_status(read:d(self.waiting), read:d(signals.at_max),
          read:d(signals.pending), read:d(signals.unavailable))
      end),
    }
  end
  return {
    visible = visible,
    countdown = memo(function(read) return ReviveModel.countdown_text(read:d(self.remaining)) end),
    feedback = memo(function(read)
      local text = read:d(self.feedback)
      if read:d(self.waiting) or text == ReviveConfig.STATUS_REVIVE_OK then return text end
      return ReviveConfig.STATUS_EMPTY
    end),
    modes = modes,
    shop = shop,
  }
end

local function button_disabled(panel, button, disabled)
  if button.set_disabled ~= nil then
    expect(panel, button, "set_disabled", disabled)
  end
end

---@param panel ClientRevivePanel
---@param effect SpokeEffectBuilder
function ReviveProjection.project(panel, effect, graph)
  local visible = effect:d(graph.visible)
  for _, node in ipairs(panel._visibility_nodes) do
    expect(panel, node, "set_visible", visible)
  end
  expect(panel, panel._countdown_value, "set_text", effect:d(graph.countdown))
  expect(panel, panel._feedback_text, "set_text", effect:d(graph.feedback))
  for index, row in ipairs(panel._mode_rows) do
    local entry = graph.modes[index]
    expect(panel, row.status, "set_text", effect:d(entry.status))
    button_disabled(panel, row.button, effect:d(entry.disabled))
  end
  for index, row in ipairs(panel._shop_rows) do
    local entry = graph.shop[index]
    expect(panel, row.price, "set_text", effect:d(entry.price))
    expect(panel, row.level, "set_text", effect:d(entry.level))
    expect(panel, row.button, "set_text", effect:d(entry.status))
    button_disabled(panel, row.button, effect:d(entry.disabled))
  end
end

return ReviveProjection
