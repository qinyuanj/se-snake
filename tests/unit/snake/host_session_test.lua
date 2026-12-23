local FakeHost = require("tests.support.fake_host")
local Helpers = require("tests.support.host_test_helpers")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Host = require("server.gate.api").Host

local STEP = 1 / Kernel.Config.TICK_RATE
local SNAPSHOT_STEP = STEP * Protocol.SNAPSHOT.INTERVAL_TICKS
local KILLS = Protocol.LEADERBOARD_BOARDS.KILLS

local function enter(fake, player, seq, color)
  Helpers.send_command_as(fake, player, assert(Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, seq, {
    request_id = "enter-" .. seq,
  })))
  Helpers.send_command_as(fake, player, assert(Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, seq + 1, {
    request_id = "color-" .. seq,
    color_index = color,
  })))
end

local function observe_connections(signal, on_disconnect)
  local records = {}
  local connect = signal.Connect
  signal.Connect = function(self, callback)
    local connection = connect(self, callback)
    local disconnect = connection.Disconnect
    local record = { callback = callback, releases = 0 }
    records[#records + 1] = record
    connection.Disconnect = function(handle)
      record.releases = record.releases + 1
      disconnect(handle)
      if on_disconnect ~= nil then
        on_disconnect()
      end
    end
    return connection
  end
  return records
end

describe("server.gate Host 会话与玩家归属", function()
  local fake
  local gm_enabled

  before_each(function()
    fake = FakeHost.new()
    fake:install()
    gm_enabled = Kernel.DevConfig.GM_ENABLED
    Kernel.DevConfig.GM_ENABLED = false
  end)

  after_each(function()
    Host.dispose()
    Kernel.DevConfig.GM_ENABLED = gm_enabled
    fake:uninstall()
  end)

  it("初始接入失败逆序释放每个宿主资源且可重试出包", function()
    Kernel.DevConfig.GM_ENABLED = true
    local acquired, released = {}, {}
    local function observe(signal, name)
      local connect = signal.Connect
      signal.Connect = function(self, callback)
        local connection = connect(self, callback)
        local disconnect = connection.Disconnect
        acquired[#acquired + 1] = name
        connection.Disconnect = function(handle)
          released[#released + 1] = name
          disconnect(handle)
          if name == "heartbeat" then
            error("heartbeat disconnect failed")
          end
        end
        return connection
      end
    end
    local new_remote = fake.RemoteEvent.New
    fake.RemoteEvent.New = function(name)
      local remote = new_remote(name)
      acquired[#acquired + 1] = "new:" .. name
      remote.Destroy = function()
        released[#released + 1] = "new:" .. name
        fake.remote_events[name] = nil
      end
      observe(remote.OnServerEvent, "connect:" .. name)
      return remote
    end
    observe(fake.heartbeat, "heartbeat")
    observe(fake.players_service.PlayerAdded, "added")
    observe(fake.players_service.PlayerRemoving, "removing")
    observe(fake.commodity_service.GoodsPurchaseCompleted, "completed")
    local first = fake.players_service:add_online(fake.local_player)
    observe(first.LoseClient, "first")
    observe(first:GetCustomEventSignal(Kernel.Config.EVENTS.GM), "first-gm")
    local second = fake.players_service:add_online(fake:make_player("acc-2"))
    local connect = second.LoseClient.Connect
    second.LoseClient.Connect = function()
      error("second connect failed")
    end

    local ok, err = Host.mount()
    assert.is_false(ok)
    assert.are.equal("initial_player_join_failed", err)
    assert.are.equal("first-gm", acquired[#acquired])
    assert.are.equal(#acquired, #released)
    for index = 1, #acquired do
      assert.are.equal(acquired[index], released[#acquired - index + 1])
    end
    assert.is_true(Host.dispose())
    assert.are.equal(#acquired, #released)
    assert.are.same({}, fake.remote_events)
    assert.are.equal(0, fake.heartbeat:listener_count())
    assert.are.equal(0, first.LoseClient:listener_count())
    second.LoseClient.Connect = connect
    assert.is_true(Host.mount())
    enter(fake, first, 1, 3)
    fake:advance_time(SNAPSHOT_STEP)
    assert.are.equal("acc-1", assert(Helpers.latest_snapshot_for(fake, first)).local_player.account_id)
  end)

  for _, fault in ipairs({ "Connect", "Spawn" }) do
    it("GetPlayers 重入加入的初始玩家失败时整根回滚：" .. fault, function()
      local player = fake.players_service:add_online(fake.local_player)
      local get = fake.players_service.GetPlayers
      fake.players_service.GetPlayers = function(self)
        self.PlayerAdded:Fire(player)
        -- 同时覆盖通知已到但枚举尚未包含该玩家的情况。
        return fault == "Connect" and get(self) or {}
      end
      local connect = player.LoseClient.Connect
      local spawn = fake.task_service.Spawn
      if fault == "Connect" then
        player.LoseClient.Connect = function() error("initial connect fault") end
      else
        fake.task_service.Spawn = function() error("initial spawn fault") end
      end
      local remotes = {}
      local new_remote = fake.RemoteEvent.New
      fake.RemoteEvent.New = function(name)
        local remote = new_remote(name)
        remotes[#remotes + 1] = remote
        remote.Destroy = function() fake.remote_events[name] = nil end
        return remote
      end

      local ok, err = Host.mount()
      assert.is_false(ok)
      assert.are.equal("initial_player_join_failed", err)
      assert.are.same({}, fake.remote_events)
      assert.are.equal(0, player.LoseClient:listener_count())
      assert.are.equal(0, fake.heartbeat:listener_count())
      assert.are.equal(0, fake.players_service.PlayerAdded:listener_count())
      assert.are.equal(0, fake.players_service.PlayerRemoving:listener_count())
      assert.are.equal(0, fake.commodity_service.GoodsPurchaseCompleted:listener_count())
      assert.is_true(#remotes > 0)
      for _, remote in ipairs(remotes) do
        assert.are.equal(0, remote.OnServerEvent:listener_count())
      end
      player.LoseClient.Connect = connect
      fake.task_service.Spawn = spawn
      assert.is_true(Host.mount())
      assert.are.equal(1, player.LoseClient:listener_count())
      assert.are.equal("loaded", Host.get_account_status("acc-1"))
      enter(fake, player, 1, 3)
      fake:advance_time(SNAPSHOT_STEP)
      assert.are.equal("acc-1", assert(Helpers.latest_snapshot_for(fake, player)).local_player.account_id)
    end)
  end

  it("GetPlayers 重入通知后又离场的玩家不会初始接入", function()
    local player = fake.players_service:add_online(fake.local_player)
    fake.players_service.GetPlayers = function(self)
      self.PlayerAdded:Fire(player)
      fake:remove_player(player)
      return { player }
    end
    assert.is_true(Host.mount())
    assert.are.equal(0, player.LoseClient:listener_count())
    assert.are.equal("unloaded", Host.get_account_status("acc-1"))
    local ok, err = Host.load_account(player)
    assert.is_false(ok)
    assert.are.equal("player_offline", err)
  end)

  it("心跳内待接入玩家离场时 UserId 缺失仍撤销接入", function()
    fake.players_service:add_online(fake.local_player)
    local player = fake:make_player("acc-2")
    assert.is_true(Host.mount())
    local snapshots = fake:remote(Protocol.CHANNELS.SNAPSHOT)
    local send = snapshots.FireClient
    snapshots.FireClient = function(self, target, payload)
      snapshots.FireClient = send
      send(self, target, payload)
      fake:add_player(player)
      player.UserId = nil
      fake:remove_player(player)
    end
    fake:advance_time(SNAPSHOT_STEP)
    assert.are.equal(0, player.LoseClient:listener_count())
    assert.are.equal("unloaded", Host.get_account_status("acc-2"))

    player.UserId = "acc-2"
    fake:advance_time(SNAPSHOT_STEP)
    assert.is_nil(Helpers.latest_snapshot_for(fake, player))
    local ok, err = Host.load_account(player)
    assert.is_false(ok)
    assert.are.equal("player_offline", err)

    fake:add_player(player)
    assert.are.equal(1, player.LoseClient:listener_count())
  end)

  it("重复加入通知后 LoseClient 撤销资格且旧命令不能复活玩家", function()
    local player = fake.players_service:add_online(fake.local_player)
    local observer = fake.players_service:add_online(fake:make_player("acc-2"))
    local connections = observe_connections(player.LoseClient)
    assert.is_true(Host.mount())
    enter(fake, player, 1, 3)
    local snapshots = fake:remote(Protocol.CHANNELS.SNAPSHOT)
    local send = snapshots.FireClient
    snapshots.FireClient = function(self, target, payload)
      send(self, target, payload)
      if target == player then
        snapshots.FireClient = send
        fake.players_service.PlayerAdded:Fire(player)
        player.LoseClient:Fire()
      end
    end
    fake:advance_time(SNAPSHOT_STEP)
    enter(fake, player, 10, 3)
    local ok, err = Host.load_account(player)
    assert.is_false(ok)
    assert.are.equal("player_offline", err)
    fake.sent[Protocol.CHANNELS.SNAPSHOT] = nil
    fake:advance_time(SNAPSHOT_STEP)
    assert.are.equal(1, #connections)
    assert.are.equal(1, connections[1].releases)
    assert.are.equal(0, player.LoseClient:listener_count())
    assert.is_nil(Helpers.latest_snapshot_for(fake, player))
    assert.is_nil(Helpers.find_snake_by_account(assert(Helpers.latest_snapshot_for(fake, observer)), "acc-1"))
  end)

  for _, entry in ipairs({ "load_account", "ENTER_ROOM" }) do
    it("最新加入声明先兼容接入后旧排队任务不清购买回执：" .. entry, function()
      local observer = fake.players_service:add_online(fake.local_player)
      local old = fake:make_player("acc-2")
      local latest = fake:make_player("acc-2")
      local connections = observe_connections(latest.LoseClient)
      assert.is_true(Host.mount())
      local snapshots = fake:remote(Protocol.CHANNELS.SNAPSHOT)
      local send = snapshots.FireClient
      local revive = fake:remote(Protocol.CHANNELS.REVIVE)
      local send_receipt = revive.FireClient
      revive.FireClient = function() error("receipt send fault") end
      local old_loaded, old_err, latest_loaded
      local receipt_error
      snapshots.FireClient = function(self, target, payload)
        snapshots.FireClient = send
        send(self, target, payload)
        fake:add_player(old)
        fake:add_player(latest)
        old_loaded, old_err = Host.load_account(old)
        if entry == "load_account" then
          latest_loaded = Host.load_account(latest)
        end
        enter(fake, latest, 1, 3)
        Helpers.send_command_as(fake, latest, assert(Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 3, {
          request_id = "queued-receipt", mode = Protocol.REVIVE_MODES.KEEP_REVIVE,
        })))
        for _, failure in ipairs(Host.get_account_errors().purchase) do
          if failure.stage == "send_receipt" and failure.request_id == "queued-receipt" then
            receipt_error = failure
          end
        end
      end
      fake:advance_time(SNAPSHOT_STEP)
      assert.is_false(old_loaded)
      assert.are.equal("player_offline", old_err)
      if entry == "load_account" then
        assert.is_true(latest_loaded)
      end
      assert.is_not_nil(receipt_error)
      assert.are.equal(0, old.LoseClient:listener_count())
      assert.are.equal(1, #connections)
      assert.are.equal(0, connections[1].releases)
      revive.FireClient = send_receipt
      fake:advance_time(1.1)
      local receipts = fake:outbound(Protocol.CHANNELS.REVIVE)
      assert.are.equal(1, #receipts)
      assert.are.equal(latest, receipts[1].player)
      local receipt = assert(Protocol.decode_payload(receipts[1].payload))
      assert.are.equal("queued-receipt", receipt.request_id)
      assert.are.equal(Protocol.REJECTION_REASONS.INVALID_STATE, receipt.reason)
      assert.are.equal(3, assert(Helpers.find_snake_by_account(
        Helpers.latest_snapshot_for(fake, latest), "acc-2")).color_index)
      assert.is_not_nil(Helpers.latest_snapshot_for(fake, observer))
    end)
  end

  for _, entry in ipairs({ "load_account", "ENTER_ROOM" }) do
    it("运行期 Connect 失败后在线玩家可以重新接入：" .. entry, function()
      assert.is_true(Host.mount())
      local player = fake.local_player
      local connect = player.LoseClient.Connect
      player.LoseClient.Connect = function() error("transient connect fault") end
      fake:add_player(player)
      assert.are.equal(0, player.LoseClient:listener_count())
      player.LoseClient.Connect = connect
      if entry == "load_account" then
        assert.is_true(Host.load_account(player))
      end
      enter(fake, player, 1, 3)
      fake:advance_time(SNAPSHOT_STEP)
      assert.are.equal(1, player.LoseClient:listener_count())
      assert.are.equal(3, assert(Helpers.find_snake_by_account(
        Helpers.latest_snapshot_for(fake, player), "acc-1")).color_index)
    end)
  end

  it("唯一账号心跳内顶号的空档不向全网广播快照", function()
    local player = fake.players_service:add_online(fake.local_player)
    local replacement = fake:make_player("acc-1")
    assert.is_true(Host.mount())
    local snapshots = fake:remote(Protocol.CHANNELS.SNAPSHOT)
    local send = snapshots.FireClient
    snapshots.FireClient = function(self, target, payload)
      snapshots.FireClient = send
      send(self, target, payload)
      fake:add_player(replacement)
    end
    fake:advance_time(2 * SNAPSHOT_STEP)
    local packets = fake:outbound(Protocol.CHANNELS.SNAPSHOT)
    assert.are.equal(1, #packets)
    assert.are.equal(player, packets[1].player)
    assert.are.equal(0, player.LoseClient:listener_count())
    assert.are.equal(1, replacement.LoseClient:listener_count())
    fake:advance_time(SNAPSHOT_STEP)
    assert.are.equal(2, #packets)
    assert.are.equal(replacement, packets[2].player)
    assert.are.equal(9, assert(Protocol.decode(packets[2].payload)).tick)
  end)

  it("快照发送重入心跳累计六拍并按序送达两次快照", function()
    local player = fake.players_service:add_online(fake.local_player)
    assert.is_true(Host.mount())
    enter(fake, player, 1, 3)
    local snapshots = fake:remote(Protocol.CHANNELS.SNAPSHOT)
    local send = snapshots.FireClient
    snapshots.FireClient = function(self, target, payload)
      snapshots.FireClient = send
      send(self, target, payload)
      fake.heartbeat:Fire(SNAPSHOT_STEP)
    end
    fake:advance_time(SNAPSHOT_STEP)
    local packets = fake:outbound(Protocol.CHANNELS.SNAPSHOT)
    assert.are.equal(2, #packets)
    assert.are.equal(player, packets[1].player)
    assert.are.equal(player, packets[2].player)
    assert.are.equal(3, assert(Protocol.decode(packets[1].payload)).tick)
    assert.are.equal(6, assert(Protocol.decode(packets[2].payload)).tick)
  end)

  it("持续快照反馈在八轮后让出心跳并在下一次消费余量", function()
    local player = fake.players_service:add_online(fake.local_player)
    assert.is_true(Host.mount())
    local snapshots = fake:remote(Protocol.CHANNELS.SNAPSHOT)
    local send = snapshots.FireClient
    local feedback_budget = 12
    snapshots.FireClient = function(self, target, payload)
      send(self, target, payload)
      if feedback_budget > 0 then
        feedback_budget = feedback_budget - 1
        fake.heartbeat:Fire(SNAPSHOT_STEP)
      end
    end

    fake:advance_time(SNAPSHOT_STEP)
    local packets = fake:outbound(Protocol.CHANNELS.SNAPSHOT)
    assert.are.equal(8, #packets)
    assert.are.equal(8 * Protocol.SNAPSHOT.INTERVAL_TICKS, assert(Protocol.decode(packets[8].payload)).tick)

    feedback_budget = 0
    fake:advance_time(SNAPSHOT_STEP)
    assert.are.equal(10, #packets)
    assert.are.equal(10 * Protocol.SNAPSHOT.INTERVAL_TICKS, assert(Protocol.decode(packets[10].payload)).tick)
    fake:advance_time(SNAPSHOT_STEP)
    assert.are.equal(11, #packets)
    assert.are.equal(11 * Protocol.SNAPSHOT.INTERVAL_TICKS, assert(Protocol.decode(packets[11].payload)).tick)
  end)

  it("重入心跳时间计入榜单失败后的刷新冷却", function()
    local player = fake.players_service:add_online(fake.local_player)
    local store = fake:ordered_store("snake_kills")
    local get = store.GetSortedAsync
    local attempts = 0
    local failing = true
    store.GetSortedAsync = function(self, ...)
      attempts = attempts + 1
      if failing then
        error("transient board fault")
      end
      return get(self, ...)
    end
    assert.is_true(Host.mount())
    enter(fake, player, 1, 3)
    fake:advance_time(SNAPSHOT_STEP)
    assert.is_true(attempts > 0)
    local failed_attempts = attempts
    failing = false
    fake:advance_time(Host.LEADERBOARD.REFRESH_COOLDOWN_S - 0.15)
    assert.are.equal(failed_attempts, attempts)
    local snapshots = fake:remote(Protocol.CHANNELS.SNAPSHOT)
    local send = snapshots.FireClient
    snapshots.FireClient = function(self, target, payload)
      snapshots.FireClient = send
      send(self, target, payload)
      fake.heartbeat:Fire(SNAPSHOT_STEP)
    end
    fake:advance_time(SNAPSHOT_STEP)
    assert.are.equal(failed_attempts + 1, attempts)
    local received = 0
    for _, packet in ipairs(fake:outbound(Protocol.CHANNELS.LEADERBOARD)) do
      if assert(Protocol.decode_payload(packet.payload)).board == KILLS then
        assert.are.equal(player, packet.player)
        received = received + 1
      end
    end
    assert.are.equal(1, received)
  end)

  it("顶号移到发送序列尾且旧对象的离场、GM 和档案入口不能抢回归属", function()
    Kernel.DevConfig.GM_ENABLED = true
    local first = fake.players_service:add_online(fake.local_player)
    local other = fake.players_service:add_online(fake:make_player("acc-2"))
    local old_connections = observe_connections(first.LoseClient)
    local old_gm = observe_connections(first:GetCustomEventSignal(Kernel.Config.EVENTS.GM))
    assert.is_true(Host.mount())
    enter(fake, first, 40, 1)
    fake:advance_time(SNAPSHOT_STEP)
    local old_snake = assert(Helpers.find_snake_by_account(Helpers.latest_snapshot_for(fake, first), "acc-1"))
    local replacement = fake:add_player(fake:make_player("acc-1"))
    fake.players_service.PlayerAdded:Fire(other)
    first.LoseClient:Fire()
    old_connections[1].callback()
    fake:remove_player(first)
    old_gm[1].callback({ action = "score.set", value = 555 })
    local gm = assert(Protocol.new_message(Protocol.MESSAGE_TYPES.GM_COMMAND, 1, {
      request_id = "old-gm", action = "score.set", value = 555,
    }))
    fake:remote(Kernel.DevConfig.GM_CHANNEL).OnServerEvent:Fire(first, assert(Protocol.encode(gm)))
    enter(fake, first, 70, 1)
    local loaded, err = Host.load_account(first)
    assert.is_false(loaded)
    assert.are.equal("player_offline", err)
    enter(fake, replacement, 1, 3)
    fake.sent[Protocol.CHANNELS.SNAPSHOT] = nil
    fake:advance_time(SNAPSHOT_STEP)
    local packets = fake:outbound(Protocol.CHANNELS.SNAPSHOT)
    assert.are.equal(2, #packets)
    assert.are.equal(other, packets[1].player)
    assert.are.equal(replacement, packets[2].player)
    local snake = assert(Helpers.find_snake_by_account(assert(Protocol.decode(packets[2].payload)), "acc-1"))
    assert.are_not.equal(old_snake.entity_id, snake.entity_id)
    assert.are_not.equal(555, snake.score)
    assert.are.equal(1, old_connections[1].releases)
    assert.are.equal(1, old_gm[1].releases)
    assert.are.equal(1, replacement.LoseClient:listener_count())
  end)

  for _, first_signal in ipairs({ "LoseClient", "PlayerRemoving" }) do
    it("同对象重入丢弃旧任务并只释放一次连接：" .. first_signal .. " 先触发", function()
      local player = fake:add_player(fake.local_player)
      local connections = observe_connections(player.LoseClient)
      assert.is_true(Host.mount())
      local tasks = {}
      local spawn = fake.task_service.Spawn
      fake.task_service.Spawn = function(_, task)
        tasks[#tasks + 1] = task
        return true
      end
      enter(fake, player, 80, 1)
      assert.are.equal(2, #tasks)
      fake.task_service.Spawn = spawn
      if first_signal == "LoseClient" then
        player.LoseClient:Fire()
        fake:remove_player(player)
      else
        fake:remove_player(player)
        connections[1].callback()
      end
      fake:add_player(player)
      connections[1].callback()
      for _, task in ipairs(tasks) do
        task()
      end
      enter(fake, player, 1, 3)
      fake:advance_time(SNAPSHOT_STEP)
      local snake = assert(Helpers.find_snake_by_account(Helpers.latest_snapshot_for(fake, player), "acc-1"))
      assert.are.equal(3, snake.color_index)
      assert.are.equal(2, #connections)
      assert.are.equal(1, connections[1].releases)
      assert.are.equal(0, connections[2].releases)
      assert.is_true(Host.dispose())
      assert.are.equal(1, connections[2].releases)
    end)
  end

  it("Connect 和 Disconnect 重入接入按序收口且后续心跳可用", function()
    local first = fake.local_player
    local second = fake:make_player("acc-2")
    local third = fake:make_player("acc-1")
    local store = fake:account_store()
    local connect = first.LoseClient.Connect
    first.LoseClient.Connect = function(self, callback)
      local connection = connect(self, callback)
      fake:add_player(second)
      callback()
      fake:add_player(third)
      local disconnect = connection.Disconnect
      connection.Disconnect = function(handle)
        disconnect(handle)
        fake.players_service.PlayerAdded:Fire(second)
        error("lose disconnect failed")
      end
      return connection
    end
    assert.is_true(Host.mount())
    fake:add_player(first)
    assert.are.equal(0, first.LoseClient:listener_count())
    assert.are.equal(1, second.LoseClient:listener_count())
    assert.are.equal(1, third.LoseClient:listener_count())
    local reads = {}
    for _, call in ipairs(store.calls) do
      if call.op == "GetAsync" then
        reads[#reads + 1] = call.key
      end
    end
    assert.are.same({ "acc-2", "acc-1" }, reads)
    fake:advance_time(SNAPSHOT_STEP)
    local packets = fake:outbound(Protocol.CHANNELS.SNAPSHOT)
    assert.are.equal(2, #packets)
    assert.are.equal(second, packets[1].player)
    assert.are.equal(third, packets[2].player)
  end)

  it("远程发送、任务派发和 Disconnect 抛错后其他玩家仍能出包和刷新榜单", function()
    local first = fake.players_service:add_online(fake.local_player)
    local second = fake.players_service:add_online(fake:make_player("acc-2"))
    local connections = observe_connections(first.LoseClient, function()
      error("disconnect failed")
    end)
    assert.is_true(Host.mount())
    assert.is_nil(fake.remote_events[Kernel.DevConfig.GM_CHANNEL])
    local snapshots = fake:remote(Protocol.CHANNELS.SNAPSHOT)
    local send = snapshots.FireClient
    snapshots.FireClient = function(self, player, payload)
      if player == first then
        error("snapshot send failed")
      end
      send(self, player, payload)
    end
    local event_remote = fake:remote(Protocol.CHANNELS.EVENT)
    event_remote.FireAllClients = function()
      error("event send failed")
    end
    local spawn = fake.task_service.Spawn
    fake.task_service.Spawn = function()
      error("task spawn failed")
    end
    enter(fake, first, 70, 3)
    local ok, message, err = Host.refresh_leaderboard(KILLS)
    assert.is_false(ok)
    assert.is_nil(message)
    assert.are.equal("host_task_failed", err)
    fake.task_service.Spawn = spawn
    enter(fake, second, 1, 3)
    fake:advance_time(SNAPSHOT_STEP)
    assert.are.equal(1, #fake:outbound(Protocol.CHANNELS.SNAPSHOT))
    assert.is_not_nil(Helpers.find_snake_by_account(Helpers.latest_snapshot_for(fake, second), "acc-2"))
    fake:remove_player(first)
    assert.are.equal(1, connections[1].releases)
    assert.is_true(Host.refresh_leaderboard(KILLS))
    fake:advance_time(SNAPSHOT_STEP)
    assert.are.equal(2, #fake:outbound(Protocol.CHANNELS.SNAPSHOT))
    assert.is_true(Host.dispose())
    assert.are.equal(1, connections[1].releases)
    assert.are.equal(0, second.LoseClient:listener_count())
  end)

  it("旧指令读档让出后顶号，旧档案和旧序号都不覆盖新玩家", function()
    local first = fake.local_player
    local second = fake:make_player("acc-1")
    local store = fake:account_store()
    local get = store.GetAsync
    store.data["acc-1"] = Helpers.make_account_record(7)
    store.GetAsync = function(self, key)
      local record = get(self, key)
      if key == "acc-1" then
        self.GetAsync = get
        coroutine.yield()
        error("old account read failed")
      end
      return record
    end
    assert.is_true(Host.mount())
    local old_task = coroutine.create(function()
      Helpers.send_command_as(fake, first, assert(Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 80, {
        request_id = "old-enter",
      })))
    end)
    assert(coroutine.resume(old_task))
    assert.are.equal("suspended", coroutine.status(old_task))
    assert.are.equal("loading", Host.get_account_status("acc-1"))
    store.data["acc-1"] = Helpers.make_account_record(17)
    fake:add_player(second)
    assert.are.equal("loaded", Host.get_account_status("acc-1"))
    assert(coroutine.resume(old_task))
    assert.are.equal("dead", coroutine.status(old_task))
    local reads = 0
    for _, call in ipairs(store.calls) do
      if call.op == "GetAsync" and call.key == "acc-1" then
        reads = reads + 1
      end
    end
    assert.are.equal(2, reads)
    enter(fake, second, 1, 3)
    fake:advance_time(SNAPSHOT_STEP)
    local snapshot = assert(Helpers.latest_snapshot_for(fake, second))
    assert.are.equal(17, snapshot.local_player.gold_beans)
    assert.is_nil(Helpers.latest_snapshot_for(fake, first))
  end)

  it("读榜途中重挂后旧任务不继续翻页或广播", function()
    local store = fake:ordered_store("snake_kills")
    store.data["ranked"] = 10
    assert.is_true(Host.mount())
    store.on_call = function(op)
      if op == "GetSortedAsync" then
        store.on_call = nil
        coroutine.yield()
      end
    end
    local result
    local task = coroutine.create(function()
      result = table.pack(Host.refresh_leaderboard(KILLS))
    end)
    assert(coroutine.resume(task))
    assert.are.equal("suspended", coroutine.status(task))
    assert.is_true(Host.dispose())
    assert.is_true(Host.mount())
    assert(coroutine.resume(task))
    assert.are.equal("dead", coroutine.status(task))
    assert.are.same({ false, nil, "not_mounted", n = 3 }, result)
    assert.are.equal(1, #store.calls)
    assert.are.equal(0, #fake:outbound(Protocol.CHANNELS.LEADERBOARD))
    local ok, message = Host.refresh_leaderboard(KILLS)
    assert.is_true(ok)
    assert.are.same({ { rank = 1, account_id = "ranked", value = 10 } }, message.entries)
    assert.are.equal(1, #fake:outbound(Protocol.CHANNELS.LEADERBOARD))
  end)

  it("千次零脏亚步长心跳分配不超过半 KB 且累加时间推进快照", function()
    local frame_count = 1000
    local delta = STEP / frame_count
    assert.is_true(Host.mount())
    fake:advance_time(100 * SNAPSHOT_STEP)
    local packets = fake:outbound(Protocol.CHANNELS.SNAPSHOT)
    local last_tick = assert(Protocol.decode(packets[#packets].payload)).tick
    assert.are.equal(300, last_tick)
    local before_count = #packets
    collectgarbage("collect")
    collectgarbage("stop")
    local before_kb = collectgarbage("count")
    for _ = 1, frame_count do
      fake:advance_time(delta)
    end
    local growth_kb = collectgarbage("count") - before_kb
    collectgarbage("restart")
    assert.is_true(growth_kb <= 0.5, string.format("1000 次心跳新增堆 %.3f KB", growth_kb))
    assert.are.equal(before_count, #packets)
    fake:advance_time(2 * STEP)
    assert.are.equal(before_count + 1, #packets)
    assert.are.equal(last_tick + 3, assert(Protocol.decode(packets[#packets].payload)).tick)
  end)
end)
