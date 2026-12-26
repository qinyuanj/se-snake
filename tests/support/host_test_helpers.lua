-- 服务端宿主单测共享夹具：指令、档案、队列、复活等待与通道采集（禁 client.*）。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local ServerApp = require("server.gate.api")
local GateHarness = require("tests.support.server_gate_harness")
local ArenaHelpers = require("tests.support.arena_test_helpers")

local Config, DevConfig = Kernel.Config, Kernel.DevConfig
local SNAPSHOT_STEP_S = (1 / Config.TICK_RATE) * Protocol.SNAPSHOT.INTERVAL_TICKS

local H = { with_gm_enabled = ArenaHelpers.with_gm_enabled }

function H.send_command_as(fake_host, player, message, opts)
  local wire, cmd = assert(Protocol.encode(message)), fake_host:remote(Protocol.CHANNELS.COMMAND)
  if opts ~= nil and opts.via_fire_server == true then
    local prev = fake_host.local_player
    fake_host:set_player(player)
    cmd:FireServer(wire)
    fake_host:set_player(prev)
    return
  end
  cmd.OnServerEvent:Fire(player, wire)
end

function H.send_command(fake, msg) H.send_command_as(fake, fake.local_player, msg, { via_fire_server = true }) end

function H.find_snake_by_account(snap, acc)
  if snap == nil or type(snap.snakes) ~= "table" then return nil end
  return ArenaHelpers.find_snake(snap, acc)
end

function H.advance_snapshots(fake, count) fake:advance_time((count or 1) * SNAPSHOT_STEP_S) end

function H.make_account_record(gold, coins, levels, revives, kills)
  return {
    schema_version = GateHarness.Persistence.SCHEMA_VERSION, gold_beans = gold or 0, paradise_coins = coins or 0,
    lifetime_kill_count = kills or 0, lifetime_revive_count = revives or 0,
    permanent_levels = levels or { SNAKE_BODY = 0, SPEED = 0, SIZE = 0, MAGNET = 0, REVIVE_TIME_CARD = 0 },
  }
end

-- 默认仅查单播快照（include_broadcast = false）；包含广播请用 latest_snapshot_any。
function H.latest_snapshot_for(fake_host, player, opts)
  local include_broadcast = opts ~= nil and opts.include_broadcast == true
  local outbound = fake_host:outbound(Protocol.CHANNELS.SNAPSHOT)
  for index = #outbound, 1, -1 do
    local entry = outbound[index]
    if entry.player == player or (include_broadcast and entry.broadcast == true) then
      return assert(Protocol.decode(entry.payload)), entry
    end
  end
  return nil, nil
end

function H.latest_snapshot_any(f, p) return H.latest_snapshot_for(f, p, { include_broadcast = true }) end

function H.count_store_calls(store, op, key)
  local count = 0
  for _, call in ipairs(store.calls) do
    if call.op == op and (key == nil or call.key == key) then count = count + 1 end
  end
  return count
end

function H.enter_and_select(fake, player, seq, color_index)
  local s, pfx = seq or 1, tostring(player.UserId) .. ":" .. tostring(seq or 1)
  H.send_command_as(fake, player, ArenaHelpers.enter_message(s, pfx .. ":enter"))
  H.send_command_as(fake, player, ArenaHelpers.select_color_message(s + 1, pfx .. ":color", color_index or 1))
end

function H.spawn_board_player(fake, player)
  fake:add_player(player)
  H.enter_and_select(fake, player, 1, 1)
end

function H.mount_with_gm()
  local ok, err
  H.with_gm_enabled(function() ok, err = ServerApp.Host.mount() end)
  assert.is_true(ok, err)
end

function H.choose_revive(fake, player, mode, seq, req_id)
  local s = seq or 3
  H.send_command_as(
    fake, player, ArenaHelpers.choose_revive_message(s, req_id or (tostring(player.UserId) .. ":revive:" .. s), mode)
  )
end

function H.complete_paid_revive(fake, player, mode, seq, req_id)
  H.choose_revive(fake, player, mode, seq, req_id)
  if not fake.commodity_service.auto_complete then
    local raw_id = assert(GateHarness.GoodsCatalog.get_raw_id(mode), "付费复活缺少 RawId: " .. tostring(mode))
    fake.commodity_service:complete_purchase(raw_id, 1, player)
  end
end

function H.collect_channel(fake, channel, filter_fn)
  local messages = {}
  for _, entry in ipairs(fake:outbound(channel)) do
    local decoded = assert(Protocol.decode(entry.payload))
    if filter_fn == nil or filter_fn(decoded, entry) then messages[#messages + 1] = decoded end
  end
  return messages
end

function H.leaderboard_broadcasts(fake, board)
  return H.collect_channel(fake, Protocol.CHANNELS.LEADERBOARD, function(msg, entry)
    return entry.broadcast == true and msg.board == board
  end)
end

function H.has_purchase_error(stage, request_id)
  for _, entry in ipairs(ServerApp.Host.get_account_errors().purchase) do
    if entry.stage == stage and (request_id == nil or entry.request_id == request_id) then return true end
  end
  return false
end

function H.observe_signal(signal, opts)
  local records, transform = {}, opts and opts.transform
  local conn = signal:Connect(function(...)
    if transform ~= nil then
      records[#records + 1] = transform(...)
    else
      records[#records + 1] = table.pack(...)
    end
  end)

  return records, function() conn:Disconnect() end
end

function H.mount_and_spawn(fake, specs, opts)
  opts = opts or {}
  local store, players, resolved = fake:account_store(), {}, {}
  for i = 1, #specs do
    local sp = type(specs[i]) == "table" and specs[i] or { account_id = specs[i] }
    local acc = sp.account_id or ("acc-" .. tostring(i))
    resolved[i] = { acc, sp }
    if sp.record ~= nil then
      store.data[acc] = sp.record
    elseif sp.gold_beans or sp.paradise_coins or sp.levels or sp.revives or sp.kills then
      store.data[acc] = H.make_account_record(sp.gold_beans, sp.paradise_coins, sp.levels, sp.revives, sp.kills)
    end
  end
  if opts.gm then
    H.mount_with_gm()
  else
    assert.is_true(ServerApp.Host.mount())
  end
  for i = 1, #resolved do
    local acc, sp = resolved[i][1], resolved[i][2]
    local player = fake:make_player(acc)
    if i == 1 then fake:set_player(player) end
    fake:add_player(player)
    if sp.spawn ~= false then H.enter_and_select(fake, player, 1, sp.color_index or ((i - 1) % 12) + 1) end
    players[i] = player
  end
  if opts.advance then H.advance_snapshots(fake, type(opts.advance) == "number" and opts.advance or 1) end
  return players
end

function H.player_leaderboards(fake)
  local by_player = {}
  for _, out in ipairs(fake:outbound(Protocol.CHANNELS.LEADERBOARD)) do
    if out.player ~= nil then
      local msg = assert(Protocol.decode(out.payload))
      by_player[out.player] = by_player[out.player] or {}
      by_player[out.player][msg.board] = msg
    end
  end
  return by_player
end

-- 经开发 GM 通道 quick.kill 进入复活等待：仅调用期间开启 GM_ENABLED，退出必恢复。
function H.wait_until_revive_waiting(fake, players)
  H.with_gm_enabled(function()
    local targets = type(players) == "table" and players[1] ~= nil and players or { players }
    local gm, sent = fake:remote(DevConfig.GM_CHANNEL), false

    local function is_waiting(p)
      local snap = H.latest_snapshot_any(fake, p)
      return snap ~= nil and snap.local_player ~= nil and snap.local_player.revive ~= nil
    end

    H.advance_snapshots(fake, 1)
    for i = 1, #targets do
      if not is_waiting(targets[i]) then
        local msg = ArenaHelpers.gm_message(i, "persistence-quick-kill-" .. tostring(i), "quick.kill")
        gm.OnServerEvent:Fire(targets[i], assert(Protocol.encode(msg)))
        sent = true
      end
    end
    for step = 0, sent and 11 or 10 do
      local all_ok = true
      for i = 1, #targets do all_ok = all_ok and is_waiting(targets[i]) end
      if all_ok and (not sent or step >= 1) then return end
      H.advance_snapshots(fake, 1)
    end
    assert.is_true(false, "等待进入复活等待态超时")
  end)
end

-- 共用付费复活等待夹具：临时开启 GM 挂载并快速进入复活等待。
function H.spawn_waiting_player(fake, g, c)
  local sp = { account_id = "acc-1", gold_beans = g or 0, paradise_coins = c or 0, revives = 2, color_index = 3 }
  local players = H.mount_and_spawn(fake, { sp }, { gm = true })
  assert.are.equal("loaded", ServerApp.Host.get_account_status("acc-1"))
  H.wait_until_revive_waiting(fake, players[1])
  return fake:account_store(), players[1]
end

function H.install_deferred_task_queue(fake)
  local base_spawn, deferred, queue, ctrl = fake.task_service.Spawn, false, {}, {}

  function fake.task_service.Spawn(service, fn)
    if not deferred then return base_spawn(service, fn) end
    queue[#queue + 1] = fn
    return true
  end

  function ctrl.pause() deferred = true end

  function ctrl.resume() deferred = false end

  function ctrl.pending_count() return #queue end

  function ctrl.flush()
    local prev, executed = deferred, 0
    deferred = false
    while #queue > 0 do
      base_spawn(fake.task_service, table.remove(queue, 1))
      executed = executed + 1
    end
    deferred = prev
    return executed
  end

  return ctrl
end

function H.install_yielding_task(fake)
  local suspended, base_spawn = {}, fake.task_service.Spawn

  function fake.task_service.Spawn(_, fn)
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
    if coroutine.status(task) == "dead" then suspended[key] = nil end
    assert(ok, err)
    assert.are.equal("dead", coroutine.status(task))
  end

  local function restore()
    fake.task_service.Spawn = base_spawn
    for _, task in pairs(suspended) do coroutine.close(task) end
    suspended = {}
  end

  return resume, restore
end

return H
