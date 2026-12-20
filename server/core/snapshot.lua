-- 只读快照：从内部预分配实体复制独立表，再递归冻结，避免泄露可变引用。
local Revive = require("server.core.revive")
local Attributes = require("server.core.attributes")

local READ_ONLY_ERROR_PREFIX = "快照为只读副本，禁止修改字段: "

local Snapshot = {}

local function freeze_copy(value)
  if type(value) ~= "table" then
    return value
  end
  local backing = {}
  for key, item in pairs(value) do
    backing[key] = freeze_copy(item)
  end
  return setmetatable({}, {
    __index = backing,
    __newindex = function(_, key)
      error(READ_ONLY_ERROR_PREFIX .. tostring(key), 2)
    end,
    __len = function()
      return #backing
    end,
    __pairs = function()
      return next, backing, nil
    end,
    __metatable = false,
  })
end

---@param state SimulationState
function Snapshot.finalize(state)
  state.snapshot_tick = state.tick
end

---@param state SimulationState
---@param local_account_id string?
---@return table
function Snapshot.create(state, local_account_id)
  local snakes = {}
  local snake_count = 0
  for i = 1, state.snake_capacity do
    local snake = state.snakes[i]
    if snake ~= nil and snake.in_use then
      snake_count = snake_count + 1
      local segments = {}
      local segment_x_m = snake.segment_x_m or {}
      local segment_y_m = snake.segment_y_m or {}
      for segment_index = 1, snake.segment_count do
        segments[segment_index] = {
          x_m = segment_x_m[segment_index],
          y_m = segment_y_m[segment_index],
        }
      end
      snakes[snake_count] = {
        entity_id = snake.entity_id,
        kind = snake.kind,
        account_id = snake.account_id,
        color_index = snake.color_index,
        x_m = snake.x_m,
        y_m = snake.y_m,
        heading_rad = snake.heading_rad,
        score = snake.score,
        segments = segments,
        attributes = {
          speed_tier = Attributes.speed_tier(snake),
          size_tier = Attributes.size_tier(snake),
          magnet_tier = Attributes.magnet_tier(snake),
        },
        stat_pickup_counts = {
          speed = snake.speed_pickup_count,
          size = snake.size_pickup_count,
          magnet = snake.magnet_pickup_count,
        },
        buffs = {
          speed_boots_ticks = snake.speed_boots_ticks,
          giantize_ticks = snake.giantize_ticks,
          vacuum_ticks = snake.vacuum_ticks,
          golden_bell_ticks = snake.golden_bell_ticks,
          protection_ticks = snake.protection_ticks,
          mud_slowed = snake.mud_slowed,
        },
        held_skill = snake.held_skill,
        leaving = snake.leaving,
      }
    end
  end

  local placed = {}
  local placed_count = 0
  local source_placed = state.placed
  if source_placed ~= nil then
    for i = 1, #source_placed do
      local entity = source_placed[i]
      if entity ~= nil then
        placed_count = placed_count + 1
        local placed_entry = {
          entity_id = entity.entity_id,
          kind = entity.kind,
          owner_id = entity.owner_id,
          color_index = entity.color_index,
          x_m = entity.x_m,
          y_m = entity.y_m,
          radius_m = entity.radius_m,
          remaining_ticks = entity.remaining_ticks,
          activation_ticks = entity.activation_ticks,
        }
        if entity.cooldown_ticks ~= nil then
          placed_entry.cooldown_ticks = entity.cooldown_ticks
        end
        if entity.disguise_as ~= nil then
          placed_entry.disguise_as = entity.disguise_as
        end
        placed[placed_count] = placed_entry
      end
    end
  end

  local snapshot = {
    tick = state.snapshot_tick,
    snakes = snakes,
    pickups = state.pickups:snapshot(),
    placed = placed,
    projectiles = state.projectiles:snapshot(),
    effects = state.effects:snapshot(),
    revive_waiting = Revive.collect_waiting(state),
  }
  if local_account_id ~= nil then
    local session = state.sessions[local_account_id]
    local local_player = Revive.build_local_player(state, local_account_id, session)
    if local_player ~= nil then
      snapshot.local_player = local_player
    end
  end
  return freeze_copy(snapshot)
end

return Snapshot
