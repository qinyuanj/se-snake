-- 玩家机制单测门面：仅覆盖 Simulation.new 以关闭 NPC 补位，其余字段原样转发 server.arena。
local Core = require("server.arena.api")

local PlayerCore = {}
for key, value in pairs(Core) do PlayerCore[key] = value end

PlayerCore.Simulation = {}

function PlayerCore.Simulation.new(options)
  local merged = { npc_enabled = false }
  if options ~= nil then
    for key, value in pairs(options) do merged[key] = value end
    merged.npc_enabled = false
  end
  return Core.Simulation.new(merged)
end

return PlayerCore
