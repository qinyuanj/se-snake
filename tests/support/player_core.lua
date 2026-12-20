-- 玩家机制单测门面：仅覆盖 Simulation.new 以关闭 NPC 补位，其余字段原样转发 server.core。
local Core = require("server.core.api")

local PlayerCore = {}
for key, value in pairs(Core) do
  PlayerCore[key] = value
end

PlayerCore.Simulation = {
  new = function(options)
    local merged = {}
    if options ~= nil then
      for key, value in pairs(options) do
        merged[key] = value
      end
    end
    merged.npc_enabled = false
    return Core.Simulation.new(merged)
  end,
}

return PlayerCore
