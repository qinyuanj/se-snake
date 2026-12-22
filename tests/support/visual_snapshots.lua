local Protocol = require("common.arena_messages.api").Protocol

local VisualSnapshots = {}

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

return VisualSnapshots
