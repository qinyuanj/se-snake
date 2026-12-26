-- server.gate Host 会话与玩家归属单测：挂载回滚、重入顶号、异常隔离与千次零脏心跳分配。
local FakeHost = require("tests.support.fake_host")
local Helpers = require("tests.support.host_test_helpers")
local H = require("tests.support.arena_test_helpers")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Host = require("server.gate.api").Host

local STEP, SNAP_CH = 1 / Kernel.Config.TICK_RATE, Protocol.CHANNELS.SNAPSHOT
local SNAP_STEP, KILLS = STEP * Protocol.SNAPSHOT.INTERVAL_TICKS, Protocol.LEADERBOARD_BOARDS.KILLS
local adv, es, snap_of, snake_of = Helpers.advance_snapshots, Helpers.enter_and_select,
  Helpers.latest_snapshot_for, Helpers.find_snake_by_account

local function fail_on(obj, key, err_msg)
  local orig = obj[key]
  obj[key] = function() error(err_msg) end
  return function() obj[key] = orig end
end

local function hook_conn(sig, on_conn, on_disc)
  local recs, orig = {}, sig.Connect
  sig.Connect = function(self, cb)
    local conn = orig(self, cb)
    local disc, rec = conn.Disconnect, { callback = cb, releases = 0 }
    recs[#recs + 1] = rec
    if on_conn ~= nil then on_conn(conn, cb, rec) end

    conn.Disconnect = function(h)
      rec.releases = rec.releases + 1
      disc(h)
      if on_disc ~= nil then on_disc(rec) end
    end
    return conn
  end
  return recs
end

local function lc(p) return p.LoseClient:listener_count() end

local function pkt_tick(pkt) return assert(Protocol.decode(pkt.payload)).tick end

local function yield_store(store, target_op, task_fn, mid_fn, post_yield)
  store.on_call = function(op)
    if op == target_op then
      store.on_call = nil
      coroutine.yield()
      if post_yield ~= nil then post_yield() end
    end
  end
  local co = coroutine.create(task_fn)
  assert.is_true(coroutine.resume(co))
  assert.are.equal("suspended", coroutine.status(co))
  mid_fn()
  assert.is_true(coroutine.resume(co))
  assert.are.equal("dead", coroutine.status(co))
end

describe("server.gate Host 会话与玩家归属", function()
  local fake, gm_enabled

  local function reset_fake()
    assert.is_true(Host.dispose())
    fake:uninstall()
    fake = FakeHost.new()
    fake:install()
  end

  local function online(acc, mount)
    local p = fake.players_service:add_online(acc == nil and fake.local_player or fake:make_player(acc))
    if mount then assert.is_true(Host.mount()) end
    return p
  end

  local function hook_snap(fn, once)
    local snaps = fake:remote(SNAP_CH)
    local send = snaps.FireClient
    snaps.FireClient = function(self, target, payload)
      if once == nil then return fn(self, send, target, payload) end
      local hit = once == true or target == once
      if hit then snaps.FireClient = send end
      send(self, target, payload)
      if hit then fn(target, payload) end
    end
  end

  local function hook_remotes(on_new, on_destroy)
    local new_r = fake.RemoteEvent.New
    fake.RemoteEvent.New = function(name)
      local r = new_r(name)
      if on_new ~= nil then on_new(r, name) end

      r.Destroy = function()
        if on_destroy ~= nil then on_destroy(r, name) end
        fake.remote_events[name] = nil
      end
      return r
    end
  end

  local function assert_snaps(players, ticks)
    local pkts = fake:outbound(SNAP_CH)
    assert.are.equal(#players, #pkts)
    for i, p in ipairs(players) do
      assert.is_true(pkts[i].player == p and (ticks == nil or ticks[i] == nil or pkt_tick(pkts[i]) == ticks[i]))
    end
    return pkts
  end

  local function spawn_color(player, acc, seq, color)
    es(fake, player, seq, color)
    adv(fake, 1)
    local snap = assert(snap_of(fake, player))
    assert.are.same({ color, acc }, { assert(snake_of(snap, acc)).color_index, snap.local_player.account_id })
    return snap
  end

  local function assert_mount_rollback(player, restore, verify_mid)
    assert.are.same({ false, "initial_player_join_failed" }, { Host.mount() })
    assert.are.same({}, fake.remote_events)
    for _, sig in ipairs({
      player.LoseClient, fake.heartbeat, fake.players_service.PlayerAdded,
      fake.players_service.PlayerRemoving, fake.commodity_service.GoodsPurchaseCompleted,
    }) do assert.are.equal(0, sig:listener_count()) end
    verify_mid()
    restore()
    assert.is_true(Host.mount())
    assert.are.same({ 1, "loaded" }, { lc(player), Host.get_account_status("acc-1") })
    spawn_color(player, "acc-1", 1, 3)
  end

  local function reenter_hb()
    hook_snap(function() fake.heartbeat:Fire(SNAP_STEP) end, true)
  end

  before_each(function()
    fake, gm_enabled = FakeHost.new(), Kernel.DevConfig.GM_ENABLED
    fake:install()
    Kernel.DevConfig.GM_ENABLED = false
  end)

  after_each(function()
    Host.dispose()
    Kernel.DevConfig.GM_ENABLED = gm_enabled
    fake:uninstall()
  end)

  it("初始接入失败逆序释放每个宿主资源且可重试出包", function()
    Kernel.DevConfig.GM_ENABLED = true
    local acq, rel = {}, {}
    local track = function(sig, name)
      hook_conn(sig,
        function() acq[#acq + 1] = name end,
        function()
          rel[#rel + 1] = name
          if name == "heartbeat" then error("heartbeat disconnect failed") end
        end)
    end
    hook_remotes(function(r, n)
      acq[#acq + 1] = "new:" .. n
      track(r.OnServerEvent, "connect:" .. n)
    end, function(_, n) rel[#rel + 1] = "new:" .. n end)
    local first, second = online(), online("acc-2")
    for _, row in ipairs({
      { fake.heartbeat, "heartbeat" }, { fake.players_service.PlayerAdded, "added" },
      { fake.players_service.PlayerRemoving, "removing" },
      { fake.commodity_service.GoodsPurchaseCompleted, "completed" },
      { first.LoseClient, "first" }, { first:GetCustomEventSignal(Kernel.Config.EVENTS.GM), "first-gm" },
    }) do track(row[1], row[2]) end
    assert_mount_rollback(first, fail_on(second.LoseClient, "Connect", "second connect failed"), function()
      assert.is_true(acq[#acq] == "first-gm" and #acq == #rel)
      for i = 1, #acq do assert.are.equal(acq[i], rel[#acq - i + 1]) end
      assert.is_true(Host.dispose())
      assert.are.equal(#acq, #rel)
    end)
  end)

  for _, fault in ipairs({ "Connect", "Spawn" }) do
    it("GetPlayers 重入加入的初始玩家失败时整根回滚：" .. fault, function()
      local player, get, remotes = online(), fake.players_service.GetPlayers, {}
      fake.players_service.GetPlayers = function(self)
        self.PlayerAdded:Fire(player)
        return fault == "Connect" and get(self) or {}
      end
      local restore = fault == "Connect" and fail_on(player.LoseClient, "Connect", "initial connect fault")
        or fail_on(fake.task_service, "Spawn", "initial spawn fault")
      hook_remotes(function(r) remotes[#remotes + 1] = r end)
      assert_mount_rollback(player, restore, function()
        assert.is_true(#remotes > 0)
        for _, r in ipairs(remotes) do assert.are.equal(0, r.OnServerEvent:listener_count()) end
      end)
    end)
  end

  it("待接入玩家离场（GetPlayers 重入离场与心跳内缺失 UserId 离场）均撤销接入", function()
    local p1, orig_get = online(), fake.players_service.GetPlayers
    fake.players_service.GetPlayers = function(self)
      self.PlayerAdded:Fire(p1)
      fake:remove_player(p1)
      return { p1 }
    end
    assert.is_true(Host.mount())
    assert.are.same({ 0, "unloaded" }, { lc(p1), Host.get_account_status("acc-1") })
    assert.are.same({ false, "player_offline" }, { Host.load_account(p1) })
    fake.players_service.GetPlayers = orig_get
    assert.is_true(Host.dispose())
    assert.is_not_nil(online(nil, true))
    local p2 = fake:make_player("acc-2")
    hook_snap(function()
      fake:add_player(p2)
      p2.UserId = nil
      fake:remove_player(p2)
    end, true)
    adv(fake, 1)
    assert.is_true(lc(p2) == 0 and Host.get_account_status("acc-2") == "unloaded")
    p2.UserId = "acc-2"
    adv(fake, 1)
    assert.are.same({ nil, false, "player_offline" }, { snap_of(fake, p2), Host.load_account(p2) })
    assert.is_not_nil(fake:add_player(p2))
    assert.are.equal(1, lc(p2))
  end)

  it("唯一账号心跳内顶号空档不广播，重复加入通知后 LoseClient 撤销资格且旧命令不能复活", function()
    local player, repl = online(nil, true), fake:make_player("acc-1")
    hook_snap(function() fake:add_player(repl) end, true)
    adv(fake, 2)
    assert.is_not_nil(assert_snaps({ player }))
    assert.are.same({ 0, 1 }, { lc(player), lc(repl) })
    adv(fake, 1)
    assert_snaps({ player, repl }, { nil, 9 })

    reset_fake()
    local p1, obs = online(), online("acc-2")
    local conns = hook_conn(p1.LoseClient)
    assert.is_true(Host.mount())
    es(fake, p1, 1, 3)
    hook_snap(function()
      fake.players_service.PlayerAdded:Fire(p1)
      p1.LoseClient:Fire()
    end, p1)
    adv(fake, 1)
    es(fake, p1, 10, 3)
    assert.are.same({ false, "player_offline" }, { Host.load_account(p1) })
    fake.sent[SNAP_CH] = nil
    adv(fake, 1)
    assert.is_true(#conns == 1 and conns[1].releases == 1 and lc(p1) == 0
      and snap_of(fake, p1) == nil and snake_of(assert(snap_of(fake, obs)), "acc-1") == nil)
  end)

  for _, entry in ipairs({ "load_account", "ENTER_ROOM" }) do
    it("最新加入声明先兼容接入后旧排队任务不清购买回执，Connect 失败后可重接：" .. entry, function()
      local observer, old, latest = online(nil, true), fake:make_player("acc-2"), fake:make_player("acc-2")
      local conns = hook_conn(latest.LoseClient)
      local restore = fail_on(fake:remote(Protocol.CHANNELS.REVIVE), "FireClient", "receipt send fault")
      local old_ok, old_err, latest_ok
      hook_snap(function()
        fake:add_player(old)
        fake:add_player(latest)
        old_ok, old_err = Host.load_account(old)
        if entry == "load_account" then latest_ok = Host.load_account(latest) end
        es(fake, latest, 1, 3)
        Helpers.choose_revive(fake, latest, Protocol.REVIVE_MODES.KEEP_REVIVE, 3, "queued-receipt")
      end, true)
      adv(fake, 1)
      assert.are.same({ false, "player_offline" }, { old_ok, old_err })
      assert.is_true((entry ~= "load_account" or latest_ok) and lc(old) == 0 and #conns == 1
        and conns[1].releases == 0 and Helpers.has_purchase_error("send_receipt", "queued-receipt"))
      restore()
      fake:advance_time(1.1)
      local rcpts = fake:outbound(Protocol.CHANNELS.REVIVE)
      assert.is_true(#rcpts == 1 and rcpts[1].player == latest and snap_of(fake, observer) ~= nil
        and assert(snake_of(snap_of(fake, latest), "acc-2")).color_index == 3)
      H.assert_fields(assert(Protocol.decode_payload(rcpts[1].payload)), {
        request_id = "queued-receipt", reason = Protocol.REJECTION_REASONS.INVALID_STATE,
      })
      local p3 = fake:make_player("acc-3")
      local restore_c = fail_on(p3.LoseClient, "Connect", "transient connect fault")
      fake:add_player(p3)
      assert.are.equal(0, lc(p3))
      restore_c()
      if entry == "load_account" then assert.is_true(Host.load_account(p3)) end
      assert.is_not_nil(spawn_color(p3, "acc-3", 1, 3))
      assert.are.equal(1, lc(p3))
    end)
  end

  it("快照发送重入心跳按序送达，持续反馈在八轮后让出并在下一次消费余量", function()
    local player = online(nil, true)
    es(fake, player, 1, 3)
    reenter_hb()
    adv(fake, 1)
    assert_snaps({ player, player }, { 3, 6 })

    reset_fake()
    online(nil, true)
    local budget, iv = 12, Protocol.SNAPSHOT.INTERVAL_TICKS
    hook_snap(function(self, send, target, payload)
      send(self, target, payload)
      if budget > 0 then
        budget = budget - 1
        fake.heartbeat:Fire(SNAP_STEP)
      end
    end)
    adv(fake, 1)
    local pkts = fake:outbound(SNAP_CH)
    assert.are.same({ 8, 8 * iv }, { #pkts, pkt_tick(pkts[8]) })
    budget = 0
    for _, n in ipairs({ 10, 11 }) do
      adv(fake, 1)
      assert.are.same({ n, n * iv }, { #pkts, pkt_tick(pkts[n]) })
    end
  end)

  it("重入心跳时间计入榜单失败后的刷新冷却", function()
    local store, failing = fake:ordered_store("snake_kills"), true
    store.on_call = function(op)
      if op == "GetSortedAsync" and failing then error("transient board fault") end
    end
    local player = online(nil, true)
    es(fake, player, 1, 3)
    adv(fake, 1)
    local failed = Helpers.count_store_calls(store, "GetSortedAsync")
    failing = false
    fake:advance_time(Host.LEADERBOARD.REFRESH_COOLDOWN_S - 0.15)
    assert.is_true(failed > 0 and Helpers.count_store_calls(store, "GetSortedAsync") == failed)
    reenter_hb()
    adv(fake, 1)
    local boards = Helpers.collect_channel(fake, Protocol.CHANNELS.LEADERBOARD, function(msg, entry)
      return msg.board == KILLS and entry.player == player
    end)
    assert.are.same({ failed + 1, 1 }, { Helpers.count_store_calls(store, "GetSortedAsync"), #boards })
  end)

  it("顶号移到发送序列尾且旧对象的离场、GM 和档案入口不能抢回归属", function()
    Kernel.DevConfig.GM_ENABLED = true
    local first, other = online(), online("acc-2")
    local old_conns = hook_conn(first.LoseClient)
    local old_gm = hook_conn(first:GetCustomEventSignal(Kernel.Config.EVENTS.GM))
    assert.is_true(Host.mount())
    local old_snake = assert(snake_of(spawn_color(first, "acc-1", 40, 1), "acc-1"))
    local repl = fake:add_player(fake:make_player("acc-1"))
    fake.players_service.PlayerAdded:Fire(other)
    first.LoseClient:Fire()
    old_conns[1].callback()
    fake:remove_player(first)
    old_gm[1].callback({ action = "score.set", value = 555 })
    local wire = assert(Protocol.encode(H.gm_message(1, "old-gm", "score.set", { value = 555 })))
    fake:remote(Kernel.DevConfig.GM_CHANNEL).OnServerEvent:Fire(first, wire)
    es(fake, first, 70, 1)
    assert.are.same({ false, "player_offline" }, { Host.load_account(first) })
    es(fake, repl, 1, 3)
    fake.sent[SNAP_CH] = nil
    adv(fake, 1)
    local snake = assert(snake_of(assert(Protocol.decode(assert_snaps({ other, repl })[2].payload)), "acc-1"))
    assert.is_true(old_snake.entity_id ~= snake.entity_id and snake.score ~= 555
      and old_conns[1].releases == 1 and old_gm[1].releases == 1 and lc(repl) == 1)
  end)

  for _, sig in ipairs({ "LoseClient", "PlayerRemoving" }) do
    it("同对象重入丢弃旧任务并只释放一次连接：" .. sig .. " 先触发", function()
      local player = fake:add_player(fake.local_player)
      local conns = hook_conn(player.LoseClient)
      assert.is_true(Host.mount())
      local queue = Helpers.install_deferred_task_queue(fake)
      queue.pause()
      es(fake, player, 80, 1)
      assert.are.equal(2, queue.pending_count())
      queue.resume()
      if sig == "LoseClient" then
        player.LoseClient:Fire()
        fake:remove_player(player)
      else
        fake:remove_player(player)
        conns[1].callback()
      end
      fake:add_player(player)
      conns[1].callback()
      queue.flush()
      assert.is_not_nil(spawn_color(player, "acc-1", 1, 3))
      assert.are.same({ 2, 1, 0 }, { #conns, conns[1].releases, conns[2].releases })
      assert.is_true(Host.dispose())
      assert.are.equal(1, conns[2].releases)
    end)
  end

  it("Connect 和 Disconnect 重入按序收口，且远程发送/派发/Disconnect 抛错不影响他人出包与刷榜", function()
    local first, second, third = fake.local_player, fake:make_player("acc-2"), fake:make_player("acc-1")
    local store, reads = fake:account_store(), {}
    hook_conn(first.LoseClient, function(_, cb)
      fake:add_player(second)
      cb()
      fake:add_player(third)
    end, function()
      fake.players_service.PlayerAdded:Fire(second)
      error("lose disconnect failed")
    end)
    assert.is_true(Host.mount())
    fake:add_player(first)
    for _, c in ipairs(store.calls) do
      if c.op == "GetAsync" then reads[#reads + 1] = c.key end
    end
    assert.are.same({ 0, 1, 1, { "acc-2", "acc-1" } }, { lc(first), lc(second), lc(third), reads })
    adv(fake, 1)
    assert_snaps({ second, third })
    reset_fake()
    local p1, p2 = online(), online("acc-2")
    local conns = hook_conn(p1.LoseClient, nil, function() error("disconnect failed") end)
    assert.is_true(Host.mount())
    assert.is_nil(fake.remote_events[Kernel.DevConfig.GM_CHANNEL])
    hook_snap(function(self, send, player, payload)
      if player == p1 then error("snapshot send failed") end
      send(self, player, payload)
    end)
    fail_on(fake:remote(Protocol.CHANNELS.EVENT), "FireAllClients", "event send failed")
    local restore_spawn = fail_on(fake.task_service, "Spawn", "task spawn failed")
    es(fake, p1, 70, 3)
    assert.are.same({ false, nil, "host_task_failed" }, { Host.refresh_leaderboard(KILLS) })
    restore_spawn()
    assert.is_not_nil(spawn_color(p2, "acc-2", 1, 3))
    assert.are.equal(1, #fake:outbound(SNAP_CH))
    fake:remove_player(p1)
    assert.are.equal(1, conns[1].releases)
    assert.is_true(Host.refresh_leaderboard(KILLS))
    adv(fake, 1)
    assert.are.equal(2, #fake:outbound(SNAP_CH))
    assert.is_true(Host.dispose())
    assert.are.same({ 1, 0 }, { conns[1].releases, lc(p2) })
  end)

  it("旧指令读档让出后顶号，旧档案和旧序号都不覆盖新玩家", function()
    local first, second, store = fake.local_player, fake:make_player("acc-1"), fake:account_store()
    store.data["acc-1"] = Helpers.make_account_record(7)
    assert.is_true(Host.mount())
    yield_store(store, "GetAsync", function()
      Helpers.send_command_as(fake, first, H.enter_message(80, "old-enter"))
    end, function()
      assert.are.equal("loading", Host.get_account_status("acc-1"))
      store.data["acc-1"] = Helpers.make_account_record(17)
      fake:add_player(second)
      assert.are.equal("loaded", Host.get_account_status("acc-1"))
    end, function() error("old account read failed") end)
    assert.are.equal(2, Helpers.count_store_calls(store, "GetAsync", "acc-1"))
    assert.are.equal(17, spawn_color(second, "acc-1", 1, 3).local_player.gold_beans)
    assert.is_nil(snap_of(fake, first))
  end)

  it("读榜途中重挂后旧任务不继续翻页或广播，千次零脏心跳分配不超半 KB", function()
    local store, result = fake:ordered_store("snake_kills"), nil
    store.data["ranked"] = 10
    assert.is_true(Host.mount())
    yield_store(store, "GetSortedAsync", function() result = table.pack(Host.refresh_leaderboard(KILLS)) end,
      function()
        assert.is_true(Host.dispose())
        assert.is_true(Host.mount())
      end)
    assert.are.same({ { false, nil, "not_mounted", n = 3 }, 1, 0 },
      { result, #store.calls, #fake:outbound(Protocol.CHANNELS.LEADERBOARD) })
    local ok, msg = Host.refresh_leaderboard(KILLS)
    assert.are.same({ true, 1 }, { ok, #fake:outbound(Protocol.CHANNELS.LEADERBOARD) })
    assert.is_true(Host.dispose())
    assert.is_true(Host.mount())
    assert.are.same({ { rank = 1, account_id = "ranked", value = 10 } }, msg.entries)
    fake.sent[SNAP_CH] = nil
    adv(fake, 100)
    local pkts = fake:outbound(SNAP_CH)
    local last_tick, before_count, delta = pkt_tick(pkts[#pkts]), #pkts, STEP / 1000
    assert.are.equal(300, last_tick)
    collectgarbage("collect")
    collectgarbage("stop")
    local before_kb = collectgarbage("count")
    for _ = 1, 1000 do fake:advance_time(delta) end
    local growth_kb = collectgarbage("count") - before_kb
    collectgarbage("restart")
    assert.is_true(growth_kb <= 0.5 and #pkts == before_count, string.format("1000 次心跳新增堆 %.3f KB", growth_kb))
    fake:advance_time(2 * STEP)
    assert.are.same({ before_count + 1, last_tick + 3 }, { #pkts, pkt_tick(pkts[#pkts]) })
  end)
end)
