local HostTestHelpers = require("tests.support.host_test_helpers")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local ServerApp = require("server.gate.api")

local Config = Kernel.Config
local DevConfig = Kernel.DevConfig
local SNAPSHOT_STEP_S = (1 / Config.TICK_RATE) * Protocol.SNAPSHOT.INTERVAL_TICKS

local M = {}

function M.count_store_calls(store, op, key)
  local count = 0
  for _, call in ipairs(store.calls) do
    if call.op == op and (key == nil or call.key == key) then
      count = count + 1
    end
  end
  return count
end

function M.send_command(fake, message)
  local wire = assert(Protocol.encode(message))
  fake:remote(Protocol.CHANNELS.COMMAND):FireServer(wire)
end

function M.with_gm_enabled(fn)
  local previous = DevConfig.GM_ENABLED
  DevConfig.GM_ENABLED = true
  local results = { xpcall(fn, debug.traceback) }
  DevConfig.GM_ENABLED = previous
  if not results[1] then error(results[2], 0) end
  return table.unpack(results, 2)
end

-- 夹具专用：临时开启 GM 完成挂载（注册 GM 通道）后立即恢复原 GM_ENABLED。
function M.mount_with_gm()
  local ok, err
  M.with_gm_enabled(function()
    ok, err = ServerApp.Host.mount()
  end)
  assert.is_true(ok, err)
end

function M.spawn_board_player(fake, player)
  fake:add_player(player)
  HostTestHelpers.send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
    request_id = "board-enter",
  }))
  HostTestHelpers.send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
    request_id = "board-color",
    color_index = 1,
  }))
end

function M.player_leaderboards(fake)
  local by_player = {}
  for _, outbound in ipairs(fake:outbound(Protocol.CHANNELS.LEADERBOARD)) do
    if outbound.player ~= nil then
      local message = assert(Protocol.decode(outbound.payload))
      local boards = by_player[outbound.player] or {}
      boards[message.board] = message
      by_player[outbound.player] = boards
    end
  end
  return by_player
end

function M.leaderboard_broadcasts(fake, board)
  local messages = {}
  for _, outbound in ipairs(fake:outbound(Protocol.CHANNELS.LEADERBOARD)) do
    if outbound.broadcast then
      local message = assert(Protocol.decode(outbound.payload))
      if message.board == board then
        messages[#messages + 1] = message
      end
    end
  end
  return messages
end

function M.latest_snapshot_for(fake, player)
  return HostTestHelpers.latest_snapshot_for(fake, player, { include_broadcast = true })
end

function M.has_purchase_error(stage, request_id)
  for _, entry in ipairs(ServerApp.Host.get_account_errors().purchase) do
    if entry.stage == stage and (request_id == nil or entry.request_id == request_id) then
      return true
    end
  end
  return false
end

local function is_revive_waiting(snap)
  return snap ~= nil and snap.local_player ~= nil and snap.local_player.revive ~= nil
end

-- 经公开开发 GM 通道 quick.kill 进入复活等待：仅在夹具调用期间临时开启 GM_ENABLED，退出或异常均恢复原值。
function M.wait_until_revive_waiting(fake, players)
  M.with_gm_enabled(function()
    local targets = type(players) == "table" and players[1] ~= nil and players or { players }
    fake:advance_time(SNAPSHOT_STEP_S)
    local pending = {}
    for player_index = 1, #targets do
      if not is_revive_waiting(M.latest_snapshot_for(fake, targets[player_index])) then
        pending[#pending + 1] = targets[player_index]
      end
    end
    if #pending > 0 then
      local gm = fake:remote(DevConfig.GM_CHANNEL)
      for index, player in ipairs(pending) do
        local message = Protocol.new_message(Protocol.MESSAGE_TYPES.GM_COMMAND, index, {
          request_id = "persistence-quick-kill-" .. tostring(index),
          action = "quick.kill",
        })
        gm.OnServerEvent:Fire(player, assert(Protocol.encode(message)))
      end
      fake:advance_time(SNAPSHOT_STEP_S)
    end
    for _ = 1, 10 do
      local all_waiting = true
      for player_index = 1, #targets do
        if not is_revive_waiting(M.latest_snapshot_for(fake, targets[player_index])) then
          all_waiting = false
          break
        end
      end
      if all_waiting then
        break
      end
      fake:advance_time(SNAPSHOT_STEP_S)
    end
    for player_index = 1, #targets do
      local snap = M.latest_snapshot_for(fake, targets[player_index])
      assert.is_not_nil(snap)
      assert.is_not_nil(snap.local_player)
      assert.is_not_nil(snap.local_player.revive)
      assert.are.equal(#targets, #snap.revive_waiting)
    end
  end)
end

-- 共用付费复活等待夹具：默认 GM_ENABLED=false 下临时开启 GM 挂载并快速进入复活等待。
function M.spawn_waiting_player(fake, gold_beans, paradise_coins)
  local account_store = fake:account_store()
  account_store.data["acc-1"] = HostTestHelpers.make_account_record(gold_beans, paradise_coins, nil, 2, 0)
  M.mount_with_gm()
  local player = fake:make_player("acc-1")
  fake:set_player(player)
  fake:add_player(player)
  assert.are.equal("loaded", ServerApp.Host.get_account_status("acc-1"))
  HostTestHelpers.send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
    request_id = "paid-rev-enter",
  }))
  HostTestHelpers.send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
    request_id = "paid-rev-color",
    color_index = 3,
  }))
  M.wait_until_revive_waiting(fake, player)
  return account_store, player
end

function M.install_deferred_task_queue(fake)
  local base_spawn = fake.task_service.Spawn
  local deferred = false
  local queue = {}
  fake.task_service.Spawn = function(service, fn)
    if not deferred then
      return base_spawn(service, fn)
    end
    queue[#queue + 1] = fn
    return true
  end
  return {
    pause = function()
      deferred = true
    end,
    resume = function()
      deferred = false
    end,
    pending_count = function()
      return #queue
    end,
    flush = function()
      local prev = deferred
      deferred = false
      local executed = 0
      while #queue > 0 do
        local fn = table.remove(queue, 1)
        base_spawn(fake.task_service, fn)
        executed = executed + 1
      end
      deferred = prev
      return executed
    end,
  }
end

function M.install_yielding_task(fake)
  local suspended = {}
  local base_spawn = fake.task_service.Spawn
  fake.task_service.Spawn = function(_, fn)
    local task = coroutine.create(fn)
    local ok, label = coroutine.resume(task)
    assert(ok, label)
    if coroutine.status(task) == "suspended" then
      local key = label or "default"
      assert.is_nil(suspended[key])
      suspended[key] = task
    end
    return true
  end
  local function resume(label)
    local key = label or "default"
    local task = assert(suspended[key])
    local ok, err = coroutine.resume(task)
    if coroutine.status(task) == "dead" then
      suspended[key] = nil
    end
    assert(ok, err)
    assert.are.equal("dead", coroutine.status(task))
  end
  local function close()
    fake.task_service.Spawn = base_spawn
    for key, task in pairs(suspended) do
      coroutine.close(task)
      suspended[key] = nil
    end
  end
  return resume, close
end

return M
