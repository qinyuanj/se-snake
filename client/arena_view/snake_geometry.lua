local Formulas = require("common.arena_rules.api").Formulas

local SnakeGeometry = {}

function SnakeGeometry.diameter_m(snake)
  local attributes = snake.attributes
  local buffs = snake.buffs
  return Formulas.effectiveDiameterM(
    attributes ~= nil and attributes.size_tier or 0,
    0,
    buffs ~= nil and (buffs.giantize_ticks or 0) > 0
  )
end

return SnakeGeometry
