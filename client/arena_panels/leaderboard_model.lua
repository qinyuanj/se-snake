-- 榜单视图模型：只读投影服务端 leaderboard 消息的 entries/rank/value，不本地重排或计入 NPC。
local Protocol = require("common.arena_messages.api").Protocol
local ReadOnly = require("client.arena_panels.read_only")
local LeaderboardConfig = require("client.arena_panels.leaderboard_config")

local LIMITS = Protocol.LIMITS
local ERRORS = Protocol.ERRORS
local BOARDS = Protocol.LEADERBOARD_BOARDS
local MESSAGE_TYPES = Protocol.MESSAGE_TYPES
local PLAYER_KIND = Protocol.ENTITY_KINDS.PLAYER
local NPC_KIND = Protocol.ENTITY_KINDS.NPC
local MAX_ENTRIES = LIMITS.MAX_LEADERBOARD_ENTRIES
local MAX_RANK = LIMITS.MAX_RANK
local MAX_SCORE = LIMITS.MAX_SCORE
local MAX_ACCOUNT_ID_BYTES = LIMITS.MAX_ACCOUNT_ID_BYTES
local MAX_DISPLAY_NAME_BYTES = LIMITS.MAX_DISPLAY_NAME_BYTES
local NUMBER_PRECOMPUTE_MAX = 256

local NUMBER_TEXT = {}
local NUMBER_CACHE = {}
for value = 0, NUMBER_PRECOMPUTE_MAX do
  NUMBER_TEXT[value] = tostring(value)
end

local function number_text(value)
  local text = NUMBER_TEXT[value]
  if text ~= nil then
    return text
  end
  text = NUMBER_CACHE[value]
  if text == nil then
    text = tostring(value)
    NUMBER_CACHE[value] = text
  end
  return text
end

local function is_integer_in_range(value, lower, upper)
  return type(value) == "number"
    and value == value
    and value ~= math.huge
    and value ~= -math.huge
    and value == math.floor(value)
    and value >= lower
    and value <= upper
end

local function valid_account_id(account_id)
  return type(account_id) == "string"
    and #account_id >= 1
    and #account_id <= MAX_ACCOUNT_ID_BYTES
end

local function build_board_state(definition)
  local pool_backings = {}
  local pool_views = {}
  for i = 1, MAX_ENTRIES do
    local entry = {
      rank = 0,
      account_id = "",
      value = 0,
      rank_text = "",
      value_text = "",
      display_text = "",
    }
    pool_backings[i] = entry
    pool_views[i] = ReadOnly.wrap(entry)
  end
  local entries = {}
  local backing = {
    id = definition.id,
    title = definition.title,
    rank_caption = LeaderboardConfig.RANK_CAPTION,
    player_caption = LeaderboardConfig.PLAYER_CAPTION,
    value_caption = definition.value_caption,
    empty_text = LeaderboardConfig.EMPTY_TEXT,
    data_version = nil,
    has_data = false,
    entry_count = 0,
    entries = ReadOnly.wrap(entries),
  }
  return {
    backing = backing,
    view = ReadOnly.wrap(backing),
    entries = entries,
    pool_backings = pool_backings,
    pool_views = pool_views,
  }
end

---@class ClientLeaderboardModel
---@field _backing table
---@field _board_states table<string, table>
---@field _view table
local LeaderboardModel = {}
LeaderboardModel.__index = LeaderboardModel
LeaderboardModel.ERRORS = {
  STALE_DATA_VERSION = "stale_leaderboard_version",
}

---@return ClientLeaderboardModel
function LeaderboardModel.new()
  local board_states = {}
  local board_views = {}
  local board_views_by_id = {}
  for i = 1, #LeaderboardConfig.BOARDS do
    local definition = LeaderboardConfig.BOARDS[i]
    local state = build_board_state(definition)
    board_states[definition.id] = state
    board_views[i] = state.view
    board_views_by_id[definition.id] = state.view
  end
  local platform_views = {}
  for i = 1, #LeaderboardConfig.PLATFORM_BOARDS do
    local row = LeaderboardConfig.PLATFORM_BOARDS[i]
    local meta = row.meta
    platform_views[i] = ReadOnly.wrap({
      id = meta.id,
      title = row.title,
      source = meta.source,
      self_hosted = meta.self_hosted,
      capability_text = row.capability_text,
    })
  end
  local backing = {
    visible = true,
    selected_board = BOARDS.KILLS,
    boards = ReadOnly.wrap(board_views),
    boards_by_id = ReadOnly.wrap(board_views_by_id),
    platform_boards = ReadOnly.wrap(platform_views),
  }
  return setmetatable({
    _backing = backing,
    _board_states = board_states,
    _view = ReadOnly.wrap(backing),
  }, LeaderboardModel)
end

---@param visible boolean
---@return table
function LeaderboardModel:set_visible(visible)
  self._backing.visible = visible == true
  return self._view
end

function LeaderboardModel:set_selected(board_id)
  self._backing.selected_board = board_id
end

---@param message table?
---@return boolean, string?, boolean?
function LeaderboardModel:apply_message(message)
  if type(message) ~= "table" then
    return false, ERRORS.INVALID_PAYLOAD
  end
  if message.version ~= nil and message.version ~= Protocol.VERSION then
    return false, ERRORS.VERSION_MISMATCH
  end
  if message.channel ~= nil and message.channel ~= Protocol.CHANNELS.LEADERBOARD then
    return false, ERRORS.CHANNEL_MISMATCH
  end
  if message.type ~= nil and message.type ~= MESSAGE_TYPES.LEADERBOARD then
    return false, ERRORS.INVALID_PAYLOAD
  end
  local board_id = message.board
  if board_id ~= BOARDS.KILLS and board_id ~= BOARDS.REVIVES then
    return false, ERRORS.INVALID_FIELD
  end
  local data_version = message.data_version
  if not is_integer_in_range(data_version, 0, MAX_SCORE) then
    return false, ERRORS.INVALID_FIELD
  end
  local raw_entries = message.entries
  if type(raw_entries) ~= "table" or #raw_entries > MAX_ENTRIES then
    return false, ERRORS.INVALID_FIELD
  end
  local state = self._board_states[board_id]
  if state == nil then
    return false, ERRORS.INVALID_FIELD
  end
  local current_version = state.backing.data_version
  if current_version ~= nil and data_version < current_version then
    return false, LeaderboardModel.ERRORS.STALE_DATA_VERSION
  end
  for i = 1, #raw_entries do
    local raw = raw_entries[i]
    if type(raw) ~= "table"
      or not is_integer_in_range(raw.rank, 1, MAX_RANK)
      or not valid_account_id(raw.account_id)
      or not is_integer_in_range(raw.value, 0, MAX_SCORE)
    then
      return false, ERRORS.INVALID_FIELD
    end
    if raw.kind ~= nil and raw.kind ~= PLAYER_KIND and raw.kind ~= NPC_KIND then
      return false, ERRORS.INVALID_FIELD
    end
    if raw.display_name ~= nil
      and (type(raw.display_name) ~= "string"
        or #raw.display_name < 1
        or #raw.display_name > MAX_DISPLAY_NAME_BYTES
        or raw.display_name:find("\0", 1, true) ~= nil)
    then
      return false, ERRORS.INVALID_FIELD
    end
  end

  local entries = state.entries
  local old_count = #entries
  local changed = false
  local accepted = 0
  local pool_backings = state.pool_backings
  local pool_views = state.pool_views
  for i = 1, #raw_entries do
    local raw = raw_entries[i]
    if raw.kind ~= NPC_KIND then
      accepted = accepted + 1
      local entry = pool_backings[accepted]
      local display = raw.display_name or raw.account_id
      if accepted <= LeaderboardConfig.MAX_VISIBLE_ENTRIES
        and (accepted > old_count or entry.rank ~= raw.rank or entry.value ~= raw.value
          or entry.display_text ~= display) then
        changed = true
      end
      entry.rank = raw.rank
      entry.account_id = raw.account_id
      entry.value = raw.value
      entry.rank_text = number_text(raw.rank)
      entry.value_text = number_text(raw.value)
      entry.display_text = display
      entries[accepted] = pool_views[accepted]
    end
  end
  for i = accepted + 1, old_count do
    entries[i] = nil
  end
  changed = changed or math.min(old_count, LeaderboardConfig.MAX_VISIBLE_ENTRIES)
    ~= math.min(accepted, LeaderboardConfig.MAX_VISIBLE_ENTRIES)
  state.backing.data_version = data_version
  state.backing.entry_count = accepted
  state.backing.has_data = true
  return true, nil, changed
end

---@param source table?
---@return boolean
function LeaderboardModel.is_message(source)
  if type(source) == "table" then
    if source.type == MESSAGE_TYPES.LEADERBOARD
      or (source.type == nil and source.board ~= nil and source.entries ~= nil)
    then
      return true
    end
  end
  return false
end

---@return table
function LeaderboardModel:view()
  return self._view
end

return LeaderboardModel
