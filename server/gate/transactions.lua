-- 账号档案与榜单事务协作：统一状态门控、上下文同步和稳定增量身份。
local Protocol = require("common.arena_messages.api").Protocol
local Persistence = require("server.gate.persistence")

local AccountTransactions = {}
AccountTransactions.__index = AccountTransactions

---@param options table
function AccountTransactions.new(options)
  assert(type(options) == "table", "AccountTransactions.new 需要 options 表")
  assert(options.persistence ~= nil, "AccountTransactions.new 缺少 persistence")
  assert(options.arena ~= nil, "AccountTransactions.new 缺少 arena")
  return setmetatable({
    _persistence = options.persistence,
    _arena = options.arena,
    _context_synced = {},
  }, AccountTransactions)
end

function AccountTransactions:needs_load(account_id)
  local status = self._persistence:get_status(account_id)
  return status == Persistence.STATUS.UNLOADED or status == Persistence.STATUS.LOAD_FAILED
end

function AccountTransactions:sync_context(account_id)
  local context = self._persistence:get_account_context(account_id)
  if context == nil then
    self._context_synced[account_id] = nil
    return false, "account_context_unavailable"
  end
  local ok, err = self._arena:sync_account_context(account_id, context)
  self._context_synced[account_id] = ok and true or nil
  return ok, err
end

function AccountTransactions:reload(account_id)
  self._context_synced[account_id] = nil
  local ok, _, err = self._persistence:load_account(account_id)
  if not ok then
    return false, err
  end
  return self:sync_context(account_id)
end

function AccountTransactions:ensure_ready(account_id)
  if self:needs_load(account_id) then
    return self:reload(account_id)
  end
  if self._persistence:get_status(account_id) ~= Persistence.STATUS.LOADED then
    self._context_synced[account_id] = nil
    return false, "account_loading"
  end
  if not self._context_synced[account_id] then
    return self:sync_context(account_id)
  end
  return true, nil
end

local LeaderboardTransactions = {}
LeaderboardTransactions.__index = LeaderboardTransactions

---@param options table
function LeaderboardTransactions.new(options)
  assert(type(options) == "table", "LeaderboardTransactions.new 需要 options 表")
  assert(options.persistence ~= nil, "LeaderboardTransactions.new 缺少 persistence")
  assert(type(options.run_nonce) == "string", "LeaderboardTransactions.new 缺少 run_nonce")
  assert(type(options.spawn) == "function", "LeaderboardTransactions.new 缺少 spawn")
  assert(type(options.is_session_active) == "function", "LeaderboardTransactions.new 缺少 is_session_active")
  assert(type(options.is_player_online) == "function", "LeaderboardTransactions.new 缺少 is_player_online")
  return setmetatable({
    _persistence = options.persistence,
    _run_nonce = options.run_nonce,
    _spawn = options.spawn,
    _is_session_active = options.is_session_active,
    _is_player_online = options.is_player_online,
  }, LeaderboardTransactions)
end

function LeaderboardTransactions:_consume(events)
  if not self._is_session_active() then
    return
  end
  local delta_ordinals = {}
  for i = 1, #events do
    local event = events[i]
    if event.event_type == Protocol.EVENT_TYPES.LEADERBOARD_DELTA then
      local account_id = event.account_id
      local board = event.board
      local delta = event.delta
      if type(account_id) == "string"
        and self._is_player_online(account_id)
        and self._persistence:get_status(account_id) == Persistence.STATUS.LOADED
        and (board == Protocol.LEADERBOARD_BOARDS.KILLS
          or board == Protocol.LEADERBOARD_BOARDS.REVIVES)
        and math.type(delta) == "integer"
        and delta >= 1
      then
        local ordinal_key = board .. "\0" .. tostring(event.tick) .. "\0" .. account_id
        local ordinal = (delta_ordinals[ordinal_key] or 0) + 1
        delta_ordinals[ordinal_key] = ordinal
        local delta_id = "ld:"
          .. self._run_nonce
          .. ":"
          .. board
          .. ":"
          .. tostring(event.tick)
          .. ":"
          .. account_id
          .. ":"
          .. tostring(ordinal)
        self._persistence:record_leaderboard_delta(board, account_id, delta, delta_id)
      end
    end
  end
end

function LeaderboardTransactions:observe(events)
  local has_leaderboard_delta = false
  for i = 1, #events do
    if events[i].event_type == Protocol.EVENT_TYPES.LEADERBOARD_DELTA then
      has_leaderboard_delta = true
      break
    end
  end
  if not has_leaderboard_delta then
    return
  end
  self._spawn(function()
    self:_consume(events)
  end)
end

return {
  Account = AccountTransactions,
  Leaderboard = LeaderboardTransactions,
}
