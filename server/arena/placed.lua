-- 放置物清理：仅供主动退房/掉线按所有者移除；阵亡与 NPC 待退场均保留放置物至到期或触发。
local Placed = {}

---@param state SimulationState
---@param owner_id integer?
---@param owner_account_id string?
---@return integer
function Placed.clear_by_owner(state, owner_id, owner_account_id)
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
      local matches_owner = entity.owner_id == owner_id
        or (owner_account_id ~= nil
          and entity.owner_account_id == owner_account_id)
      if matches_owner then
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
