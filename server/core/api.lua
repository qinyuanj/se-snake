-- 服务端纯核心门面，后续玩法规则不得在此引入引擎依赖。
local Simulation = require("server.core.simulation")
local Events = require("server.core.events")
local Phases = require("server.core.phases")
local Spawn = require("server.core.spawn")

return {
  Simulation = Simulation,
  Events = {
    build = Events.build,
  },
  PHASES = Phases,
  Spawn = {
    choose_safe_point = Spawn.choose_safe_point,
    is_invulnerable = Spawn.is_invulnerable,
  },
}
