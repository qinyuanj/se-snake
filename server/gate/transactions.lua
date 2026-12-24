-- 账号档案与榜单事务协作：统一状态门控、上下文同步和稳定增量身份。
local Protocol = require("common.arena_messages.api").Protocol
local Spoke = require("common.packages.spoke.api")
local Persistence = require("server.gate.persistence")

---@class SnakeAccountTransactions
---@field _persistence SnakePersistence
---@field _arena SnakeRuntime
local AccountTransactions = {}
AccountTransactions.__index = AccountTransactions

---@class SnakeAccountGate
---@field needs_load fun(): boolean
---@field reload fun(): boolean, string?
---@field when_ready fun(work: fun(): boolean, string?): boolean, string?

---@class SnakeAccountRequest
---@field ok boolean?
---@field err string?
---@field waiting (fun(): boolean, string?)[]?

---@param options table
---@return SnakeAccountTransactions
function AccountTransactions.new(options)
  assert(type(options) == "table", "AccountTransactions.new 需要 options 表")
  assert(options.persistence ~= nil, "AccountTransactions.new 缺少 persistence")
  assert(options.arena ~= nil, "AccountTransactions.new 缺少 arena")
  return setmetatable({
    _persistence = options.persistence,
    _arena = options.arena,
  }, AccountTransactions)
end

function AccountTransactions:needs_load(account_id)
  local status = self._persistence:get_status(account_id)
  return status == Persistence.STATUS.UNLOADED or status == Persistence.STATUS.LOAD_FAILED
end

function AccountTransactions:sync_context(account_id)
  local context = self._persistence:get_account_context(account_id)
  if context == nil then
    return false, "account_context_unavailable"
  end
  return self._arena:sync_account_context(account_id, context)
end

---@param account_id string
---@param is_current fun(): boolean
---@param ports SnakeTransactionPorts
---@return SnakeAccountGate
function AccountTransactions:bind(builder, account_id, is_current, ports)
  local persistence = self._persistence
  local context_synced = Spoke.State.new("AccountContextSynced", false)
  local pulse = Spoke.Trigger.new("AccountWork")
  ---@type fun()[]
  local queue = {}
  ---@type SnakeAccountRequest?
  local loading

  local function submit(work)
    queue[#queue + 1] = work
    pulse:invoke()
    ports.flush()
  end

  local function sync_context()
    local called, ok, err = pcall(self.sync_context, self, account_id)
    if not called then
      return false, "account_context_unavailable"
    end
    context_synced:set(ok)
    return ok, err
  end

  local function dispatch_commands(waiting)
    if waiting == nil then
      return
    end
    ports.defer(function()
      ports.spawn(function()
        for _, work in ipairs(waiting) do
          if is_current() then
            work()
          end
        end
        return true
      end)
    end)
  end

  ---@param request SnakeAccountRequest
  local function start_load(request)
    context_synced:set(false)
    local load, err = persistence:begin_load(account_id, is_current)
    if load == nil then
      request.ok, request.err = false, err
      return
    end
    if loading ~= nil and request.waiting == nil then
      request.waiting = loading.waiting
    end
    loading = request
    local function complete(ok, raw, read_err)
      if not is_current() then
        request.ok, request.err = false, "stale_task"
        return
      end
      submit(function()
        local loaded, _, load_err = persistence:finish_load(load, ok, raw, read_err)
        if loading == request then
          loading = nil
        end
        request.ok, request.err = loaded, load_err
        if loaded then
          request.ok, request.err = sync_context()
          ports.resume_leaderboards(account_id)
          if request.ok then
            dispatch_commands(request.waiting)
          end
        elseif load_err ~= "stale_task" then
          persistence:discard_waiting_leaderboard_deltas(account_id)
        end
      end)
    end
    local function read()
      complete(persistence:read_load(load))
      return request.ok ~= false, request.err
    end
    ports.defer(function()
      local ok, spawn_err = ports.spawn(read)
      if not ok and request.ok == nil then
        complete(false, nil, spawn_err)
      end
    end)
  end

  builder:call(Spoke.Reaction.new("AccountGate", function()
    local work = queue
    queue = {}
    for index = 1, #work do
      if is_current() then
        work[index]()
      end
    end
  end, { pulse }))
  builder:on_cleanup(function()
    queue = {}
    loading = nil
  end)

  return {
    needs_load = function()
      return self:needs_load(account_id)
    end,
    reload = function()
      ---@type SnakeAccountRequest
      local result = {}
      submit(function()
        start_load(result)
      end)
      return result.ok ~= false, result.err
    end,
    when_ready = function(work)
      local status = persistence:get_status(account_id)
      if status == Persistence.STATUS.LOADING then
        return false, "account_loading"
      end
      if status == Persistence.STATUS.LOADED and context_synced:now() then
        return work()
      end
      submit(function()
        if self:needs_load(account_id) then
          start_load({ waiting = { work } })
        elseif loading ~= nil then
          local waiting = loading.waiting or {}
          waiting[#waiting + 1] = work
          loading.waiting = waiting
        elseif context_synced:now() or sync_context() then
          dispatch_commands({ work })
        end
      end)
      return true, nil
    end,
  }
end

---@class SnakeTransactionPorts
---@field flush fun()
---@field defer fun(work: fun())
---@field spawn fun(work: fun(): boolean, string?): boolean, string?
---@field resume_leaderboards fun(account_id: string)

---@class SnakeLeaderboardWork
---@field run fun(): boolean, string?, string[]
---@field after (fun())?
---@field deltas SnakePendingLeaderboardDelta[]?
---@field ok boolean?
---@field err string?

---@class SnakeLeaderboardTransactions
---@field _pulse SpokeTrigger
---@field _busy SpokeState
---@field _queue SnakeLeaderboardWork[]
---@field _head integer
---@field _tail integer
---@field _ports SnakeTransactionPorts
---@field _persistence SnakePersistence
---@field _run_nonce string
---@field _is_session_active fun(): boolean
---@field _player_epoch fun(account_id: string): ServerPlayerEpoch?
---@field _account_guard fun(account_id: string): fun(): boolean
---@field _on_boards_changed fun(boards: string[])
---@field _on_player_spawn fun(epoch: ServerPlayerEpoch)
local LeaderboardTransactions = {}
LeaderboardTransactions.__index = LeaderboardTransactions

---@param options table
---@return SnakeLeaderboardTransactions
function LeaderboardTransactions.new(builder, options)
  local pulse = Spoke.Trigger.new("LeaderboardWork")
  local transactions = setmetatable({
    _persistence = options.persistence,
    _run_nonce = options.run_nonce,
    _ports = options.ports,
    _is_session_active = options.is_session_active,
    _player_epoch = options.player_epoch,
    _account_guard = options.account_guard,
    _on_boards_changed = options.on_boards_changed,
    _on_player_spawn = options.on_player_spawn,
    _pulse = pulse,
    _busy = Spoke.State.new("LeaderboardWriting", false),
    _queue = {},
    _head = 1,
    _tail = 0,
  }, LeaderboardTransactions)
  builder:call(Spoke.Reaction.new("LeaderboardWrites", function()
    transactions:_dispatch()
  end, { pulse }))
  builder:on_cleanup(function()
    transactions._queue = {}
  end)
  return transactions
end

---@param work SnakeLeaderboardWork
function LeaderboardTransactions:_enqueue(work)
  self._tail = self._tail + 1
  self._queue[self._tail] = work
  self._pulse:invoke()
end

function LeaderboardTransactions:_dispatch()
  if self._busy:now() or not self._is_session_active() or self._head > self._tail then
    return
  end
  local work = assert(self._queue[self._head])
  self._queue[self._head] = nil
  if self._head == self._tail then
    self._head, self._tail = 1, 0
  else
    self._head = self._head + 1
  end
  self._busy:set(true)
  self._ports.defer(function()
    local function complete(ok, err)
      work.ok, work.err = ok, err
      if self._is_session_active() then
        self._busy:set(false)
        self._pulse:invoke()
      end
    end
    local function release_unstarted(err)
      for _, entry in ipairs(work.deltas or {}) do
        if entry.queued then
          entry.queued = false
          self._persistence:record_leaderboard_dispatch_error(entry.account_id, entry.delta_id, err)
        end
      end
    end
    local ok, err = self._ports.spawn(function()
      local called, wrote, write_err, boards = pcall(work.run)
      if not called then
        wrote, write_err = false, "host_task_failed"
        release_unstarted(write_err)
      end
      complete(wrote, write_err)
      if self._is_session_active() then
        if boards ~= nil and #boards > 0 then
          self._on_boards_changed(boards)
        end
        local after = work.after
        if after ~= nil then
          after()
        end
      end
      return wrote, write_err
    end)
    if not ok and work.ok == nil then
      release_unstarted(err)
      complete(false, err)
    end
  end)
end

---@return boolean, string?
function LeaderboardTransactions:retry_pending()
  ---@type SnakeLeaderboardWork
  local work = { run = function()
    return self._persistence:retry_pending_leaderboards(self._account_guard)
  end }
  self:_enqueue(work)
  self._ports.flush()
  return work.ok ~= false, work.err
end

function LeaderboardTransactions:_stage_deltas(events, epochs)
  ---@type SnakePendingLeaderboardDelta[]
  local deltas = {}
  local delta_ordinals = {}
  for i = 1, #events do
    local event = events[i]
    if event.event_type == Protocol.EVENT_TYPES.LEADERBOARD_DELTA then
      local account_id = event.account_id
      local board = event.board
      local delta = event.delta
      local epoch = epochs[account_id]
      if epoch ~= nil then
        local status = self._persistence:get_status(account_id)
        if status == Persistence.STATUS.LOADED or status == Persistence.STATUS.LOADING then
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
          local entry, _, created = self._persistence:stage_leaderboard_delta(
            board, account_id, delta, delta_id, epoch.is_current
          )
          if entry ~= nil and created then
            entry.initial_owner = epoch.is_current
            entry.queued = true
            deltas[#deltas + 1] = entry
          end
        end
      end
    end
  end
  return deltas
end

function LeaderboardTransactions:_consume(deltas)
  local changed_boards = {}
  for _, entry in ipairs(deltas) do
    if not self._is_session_active() then
      break
    end
    local ok = self._persistence:write_pending_leaderboard_delta(entry)
    if ok then
      changed_boards[entry.board] = true
    end
  end
  local boards = {}
  if self._is_session_active() then
    if changed_boards[Protocol.LEADERBOARD_BOARDS.KILLS] then
      boards[#boards + 1] = Protocol.LEADERBOARD_BOARDS.KILLS
    end
    if changed_boards[Protocol.LEADERBOARD_BOARDS.REVIVES] then
      boards[#boards + 1] = Protocol.LEADERBOARD_BOARDS.REVIVES
    end
  end
  return boards
end

---@param deltas SnakePendingLeaderboardDelta[]
---@param after (fun())?
function LeaderboardTransactions:_enqueue_deltas(deltas, after)
  self:_enqueue({
    deltas = deltas,
    run = function()
      return true, nil, self:_consume(deltas)
    end,
    after = after,
  })
end

function LeaderboardTransactions:resume_after_load(account_id)
  local deltas = self._persistence:take_waiting_leaderboard_deltas(account_id)
  if #deltas > 0 then
    self:_enqueue_deltas(deltas)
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
  self:_enqueue_deltas(self:_stage_deltas(events, epochs), function()
    self:_sync_spawns(events, epochs)
  end)
end

return {
  Account = AccountTransactions,
  Leaderboard = LeaderboardTransactions,
}
