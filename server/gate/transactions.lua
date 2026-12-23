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

function AccountTransactions:reload(account_id, is_current)
  self._context_synced[account_id] = nil
  local ok, _, err = self._persistence:load_account(account_id, is_current)
  if not ok then
    return false, err
  end
  return self:sync_context(account_id)
end

function AccountTransactions:ensure_ready(account_id, is_current)
  if self:needs_load(account_id) then
    return self:reload(account_id, is_current)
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
  assert(type(options.player_epoch) == "function", "LeaderboardTransactions.new 缺少 player_epoch")
  if options.on_boards_changed ~= nil then
    assert(type(options.on_boards_changed) == "function", "on_boards_changed 必须是函数")
  end
  if options.on_player_spawn ~= nil then
    assert(type(options.on_player_spawn) == "function", "on_player_spawn 必须是函数")
  end
  return setmetatable({
    _persistence = options.persistence,
    _run_nonce = options.run_nonce,
    _spawn = options.spawn,
    _is_session_active = options.is_session_active,
    _player_epoch = options.player_epoch,
    _on_boards_changed = options.on_boards_changed,
    _on_player_spawn = options.on_player_spawn,
  }, LeaderboardTransactions)
end

function LeaderboardTransactions:_consume(events, epochs)
  if not self._is_session_active() then
    return
  end
  local delta_ordinals = {}
  local changed_boards = nil
  for i = 1, #events do
    if not self._is_session_active() then
      break
    end
    local event = events[i]
    if event.event_type == Protocol.EVENT_TYPES.LEADERBOARD_DELTA then
      local account_id = event.account_id
      local board = event.board
      local delta = event.delta
      if type(account_id) == "string"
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
        local epoch = epochs[account_id]
        if epoch ~= nil and epoch.is_current() then
          local ok = self._persistence:record_leaderboard_delta(
            board,
            account_id,
            delta,
            delta_id,
            epoch.is_current
          )
          if ok then
            if changed_boards == nil then
              changed_boards = {}
            end
            changed_boards[board] = true
          end
        end
      end
    end
  end
  if changed_boards ~= nil and self._on_boards_changed ~= nil and self._is_session_active() then
    local boards = {}
    if changed_boards[Protocol.LEADERBOARD_BOARDS.KILLS] then
      boards[#boards + 1] = Protocol.LEADERBOARD_BOARDS.KILLS
    end
    if changed_boards[Protocol.LEADERBOARD_BOARDS.REVIVES] then
      boards[#boards + 1] = Protocol.LEADERBOARD_BOARDS.REVIVES
    end
    if #boards > 0 then
      self._on_boards_changed(boards)
    end
  end
end

function LeaderboardTransactions:_sync_spawns(events, epochs)
  if self._on_player_spawn == nil or not self._is_session_active() then
    return
  end
  for i = 1, #events do
    local event = events[i]
    if event.event_type == Protocol.EVENT_TYPES.SPAWN
      and event.kind == Protocol.ENTITY_KINDS.PLAYER
      and type(event.account_id) == "string"
    then
      local epoch = epochs[event.account_id]
      if epoch ~= nil and epoch.is_current() then
        self._on_player_spawn(epoch)
      end
    end
  end
end

function LeaderboardTransactions:observe(events)
  local epochs
  for i = 1, #events do
    local event = events[i]
    if event.event_type == Protocol.EVENT_TYPES.LEADERBOARD_DELTA
      or (event.event_type == Protocol.EVENT_TYPES.SPAWN
        and event.kind == Protocol.ENTITY_KINDS.PLAYER)
    then
      local epoch = self._player_epoch(event.account_id)
      if epoch ~= nil and epoch.is_current() then
        epochs = epochs or {}
        epochs[event.account_id] = epoch
      end
    end
  end
  if epochs == nil then
    return
  end
  self._spawn(function()
    self:_consume(events, epochs)
    self:_sync_spawns(events, epochs)
  end)
end

return {
  Account = AccountTransactions,
  Leaderboard = LeaderboardTransactions,
}
