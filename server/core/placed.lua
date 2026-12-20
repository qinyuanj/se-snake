-- 放置物清理：按所有者移除场景实体，供离房与待退场 NPC 阵亡流程共用。
local Placed = {}

---@param state SimulationState
---@param owner_id integer
---@return integer
function Placed.clear_by_owner(state, owner_id)
  local placed = state ~= nil and state.placed or nil
  if placed == nil then
    return 0
  end
  local removed = 0
  local write_index = 0
  local count = #placed
  for read_index = 1, count do
    local entity = placed[read_index]
    if entity ~= nil then
      if entity.owner_id == owner_id then
        removed = removed + 1
      else
        write_index = write_index + 1
        placed[write_index] = entity
      end
    end
  end
  for i = write_index + 1, count do
    placed[i] = nil
  end
  return removed
end

return Placed
