local Protocol = require("common.arena_messages.api").Protocol

local VisualSnapshots = {}

function VisualSnapshots.food_row()
  local kinds = Protocol.PICKUP_KINDS
  local pools = Protocol.PICKUP_POOLS
  return {
    { entity_id = 11, pickup_kind = kinds.FOOD1, x_m = 2, y_m = 0, pool = pools.NATURAL },
    { entity_id = 12, pickup_kind = kinds.FOOD3, x_m = 4, y_m = 0, pool = pools.NATURAL },
    { entity_id = 13, pickup_kind = kinds.FOOD5, x_m = 6, y_m = 0, pool = pools.NATURAL },
    { entity_id = 14, pickup_kind = kinds.FOOD10, x_m = 8, y_m = 0, pool = pools.DROP },
  }
end

function VisualSnapshots.food5_pickup()
  return {
    entity_id = 94,
    pickup_kind = Protocol.PICKUP_KINDS.FOOD5,
    x_m = 6,
    y_m = 7,
    pool = Protocol.PICKUP_POOLS.NATURAL,
  }
end

function VisualSnapshots.disguise_mine()
  return {
    entity_id = 95,
    kind = Protocol.PLACED_KINDS.DISGUISE_MINE,
    owner_id = 7,
    color_index = 8,
    x_m = 6,
    y_m = 7,
    radius_m = 0,
    remaining_ticks = 1800,
    activation_ticks = 0,
    disguise_as = Protocol.PICKUP_KINDS.FOOD5,
  }
end

function VisualSnapshots.mine_states(snake)
  snake.held_skill = Protocol.SKILLS.DISGUISE_MINE
  return {
    snakes = { snake },
    pickups = {
      { entity_id = 96, pickup_kind = Protocol.PICKUP_KINDS.DISGUISE_MINE, x_m = 8, y_m = 7, pool = Protocol.PICKUP_POOLS.NATURAL },
    },
    placed = { VisualSnapshots.disguise_mine() },
  }
end

return VisualSnapshots
