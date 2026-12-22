-- 固定十阶段顺序是权威模拟不变式，后续票只能在既有阶段内接入规则。
local PHASE_NAMES = {
  "commands",
  "movement",
  "absorption_pickup_growth",
  "entity_settlement",
  "collision_kill",
  "death_drop",
  "refresh",
  "npc",
  "timers",
  "snapshot_events",
}

local READ_ONLY_ERROR = "PHASES 为只读顺序表，禁止修改"
local backing = {}
for i = 1, #PHASE_NAMES do
  backing[i] = PHASE_NAMES[i]
end

---@type string[]
local Phases = setmetatable({}, {
  __index = backing,
  __newindex = function()
    error(READ_ONLY_ERROR, 2)
  end,
  __len = function()
    return #backing
  end,
  __pairs = function()
    return function(_, key)
      return next(backing, key)
    end, nil, nil
  end,
  __metatable = false,
})

return Phases
