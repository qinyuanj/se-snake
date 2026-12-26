-- 服务端纯核心门面，后续玩法规则不得在此引入引擎依赖。
local Simulation = require("server.arena.simulation")
local State = require("server.arena.state")

return {
  Simulation = Simulation,
  PHASES = State.PHASES,
}
