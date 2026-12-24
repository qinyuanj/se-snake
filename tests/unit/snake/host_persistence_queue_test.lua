local FakeHost = require("tests.support.fake_host")
local HostTestHelpers = require("tests.support.host_test_helpers")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local ServerApp = require("server.gate.api")
local PersistenceHelpers = require("tests.support.persistence_helpers")

local Config = Kernel.Config
local Formulas = Kernel.Formulas
local DevConfig = Kernel.DevConfig
local FIXED_STEP_S = 1 / Config.TICK_RATE
local SNAPSHOT_STEP_S = FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS
local make_account_record = HostTestHelpers.make_account_record
local find_snake_by_account = HostTestHelpers.find_snake_by_account
local KILLS_BOARD = Protocol.LEADERBOARD_BOARDS.KILLS
local REVIVES_BOARD = Protocol.LEADERBOARD_BOARDS.REVIVES
local LEADERBOARD_META_KEY = "__snake_leaderboard_meta__"
local count_store_calls = PersistenceHelpers.count_store_calls
local send_command = PersistenceHelpers.send_command
local send_command_as = PersistenceHelpers.send_command_as
local spawn_board_player = PersistenceHelpers.spawn_board_player
local player_leaderboards = PersistenceHelpers.player_leaderboards
local leaderboard_broadcasts = PersistenceHelpers.leaderboard_broadcasts
local latest_snapshot_for = PersistenceHelpers.latest_snapshot_for
local has_purchase_error = PersistenceHelpers.has_purchase_error
local wait_until_revive_waiting = PersistenceHelpers.wait_until_revive_waiting
local install_deferred_task_queue = PersistenceHelpers.install_deferred_task_queue
local install_yielding_task = PersistenceHelpers.install_yielding_task

describe("server.gate Host 榜单档案持久化与写队列幂等归属", function()
  local fake
  local close_tasks
  local original_gm_enabled

  before_each(function()
    close_tasks = nil
    original_gm_enabled = DevConfig.GM_ENABLED
    DevConfig.GM_ENABLED = true
    fake = FakeHost.new()
    fake:install()
  end)

  after_each(function()
    ServerApp.Host.dispose()
    DevConfig.GM_ENABLED = original_gm_enabled
    if close_tasks ~= nil then
      close_tasks()
    end
    fake:uninstall()
  end)

  local function yielding_tasks()
    local resume
    resume, close_tasks = install_yielding_task(fake)
    return resume
  end

  local function prepare_paid_revives(ids)
    local store = fake:account_store()
    local players = {}
    local gm_enabled = DevConfig.GM_ENABLED
    DevConfig.GM_ENABLED = true
    local mounted, err = ServerApp.Host.mount()
    assert.is_true(mounted, err)
    for index, id in ipairs(ids) do
      local player = fake:make_player(id)
      players[index] = player
      store.data[id] = make_account_record(0, Config.REVIVE.PARADISE_COIN_REVIVE_PRICE)
      spawn_board_player(fake, player)
    end
    fake:advance_time(SNAPSHOT_STEP_S)
    local gm = fake:remote(DevConfig.GM_CHANNEL)
    for _, player in ipairs(players) do
      local message = assert(Protocol.new_message(Protocol.MESSAGE_TYPES.GM_COMMAND, 1, {
        request_id = "keeper-quick-kill", action = "quick.kill",
      }))
      gm.OnServerEvent:Fire(player, assert(Protocol.encode(message)))
    end
    fake:advance_time(SNAPSHOT_STEP_S)
    DevConfig.GM_ENABLED = gm_enabled
    for _, player in ipairs(players) do
      assert.is_not_nil(assert(latest_snapshot_for(fake, player)).local_player.revive)
    end
    return store, players
  end

  local function choose_paid_revive(player)
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 3, {
      request_id = "keeper-paid-revive",
      mode = Protocol.REVIVE_MODES.PARADISE_COIN,
    }))
    fake.commodity_service:complete_purchase("ayx0W1BQdmOAyYWH", 1, player)
  end

  local function check_deferred_leaderboard_leave(target)
    local tasks = install_deferred_task_queue(fake)
    local account_store = fake:account_store()
    local revives_store = fake:ordered_store("snake_revives")
    account_store.data["acc-1"] = make_account_record(
      0,
      Config.REVIVE.PARADISE_COIN_REVIVE_PRICE,
      nil,
      0,
      0
    )
    account_store.data["acc-2"] = make_account_record(
      0,
      Config.REVIVE.PARADISE_COIN_REVIVE_PRICE,
      nil,
      0,
      0
    )

    assert.is_true(ServerApp.Host.mount())
    local player_1 = fake:make_player("acc-1")
    local player_2 = fake:make_player("acc-2")
    fake:add_player(player_1)
    fake:add_player(player_2)
    assert.are.equal("loaded", ServerApp.Host.get_account_status("acc-1"))
    assert.are.equal("loaded", ServerApp.Host.get_account_status("acc-2"))

    send_command_as(fake, player_1, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "online-enter-1",
    }))
    send_command_as(fake, player_1, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
      request_id = "online-color-1",
      color_index = 1,
    }))
    send_command_as(fake, player_2, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "online-enter-2",
    }))
    send_command_as(fake, player_2, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
      request_id = "online-color-2",
      color_index = 2,
    }))

    wait_until_revive_waiting(fake, { player_1, player_2 })

    send_command_as(fake, player_1, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 3, {
      request_id = "online-revive-1",
      mode = Protocol.REVIVE_MODES.PARADISE_COIN,
    }))
    fake.commodity_service:complete_purchase("ayx0W1BQdmOAyYWH", 1, player_1)
    send_command_as(fake, player_2, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 3, {
      request_id = "online-revive-2",
      mode = Protocol.REVIVE_MODES.PARADISE_COIN,
    }))
    fake.commodity_service:complete_purchase("ayx0W1BQdmOAyYWH", 1, player_2)

    tasks.pause()
    fake:advance_time(FIXED_STEP_S)
    assert.are.equal(1, tasks.pending_count())
    assert.are.equal(0, account_store.data["acc-1"].lifetime_revive_count)
    assert.are.equal(0, account_store.data["acc-2"].lifetime_revive_count)

    if target == "离场" then
      fake:remove_player(player_1)
    else
      local replacement = fake:add_player(fake:make_player("acc-1"))
      assert.are.equal(1, replacement.LoseClient:listener_count())
    end
    assert.are.equal(0, player_1.LoseClient:listener_count())
    assert.are.equal("loaded", ServerApp.Host.get_account_status("acc-2"))
    assert.are.equal(1, tasks.flush())
    assert.are.equal(0, account_store.data["acc-1"].lifetime_revive_count)
    assert.is_nil(revives_store.data["acc-1"])
    assert.are.equal(1, account_store.data["acc-2"].lifetime_revive_count)
    assert.are.equal(1, revives_store.data["acc-2"])

    tasks.resume()
    local refresh_ok, message, refresh_err = ServerApp.Host.refresh_leaderboard(
      Protocol.LEADERBOARD_BOARDS.REVIVES
    )
    assert.is_true(refresh_ok, tostring(refresh_err))
    assert.are.equal(1, message.data_version)
    assert.are.same({
      { rank = 1, account_id = "acc-2", value = 1 },
    }, message.entries)
  end

  local function spawn_waiting_player(gold_beans, paradise_coins)
    local account_store = fake:account_store()
    account_store.data["acc-1"] = make_account_record(gold_beans, paradise_coins, nil, 2, 0)
    assert.is_true(ServerApp.Host.mount())
    local player = fake:make_player("acc-1")
    fake:set_player(player)
    fake:add_player(player)
    assert.are.equal("loaded", ServerApp.Host.get_account_status("acc-1"))

    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "paid-rev-enter",
    }))
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
      request_id = "paid-rev-color",
      color_index = 3,
    }))
    wait_until_revive_waiting(fake, player)
    return account_store, player
  end

  local function find_entry(entries, account_id)
    for _, entry in ipairs(entries) do
      if entry.account_id == account_id then
        return entry
      end
    end
    return nil
  end

  it("读档抛错重试耗尽后门控重载，快照同步余额、累计复活和五种永久等级", function()
    local host = ServerApp.Host
    local store = fake:account_store()
    local levels = { SNAKE_BODY = 2, SPEED = 1, SIZE = 1, MAGNET = 1, REVIVE_TIME_CARD = 1 }
    store.data["acc-1"] = make_account_record(73, 29, levels, 8, 0)
    local resume = yielding_tasks()
    store.get_failures = 4
    store.on_call = function(op, key)
      if op == "GetAsync" and key == "acc-1" then
        store.on_call = nil
        coroutine.yield()
      end
    end
    assert.is_true(host.mount())
    local player = fake:add_player(fake:make_player("acc-1"))
    assert.are.equal("loading", host.get_account_status("acc-1"))
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 90, {
      request_id = "while-loading",
    }))
    fake:advance_time(SNAPSHOT_STEP_S)
    assert.is_nil(assert(latest_snapshot_for(fake, player)).local_player)
    resume()
    assert.are.equal("load_failed", host.get_account_status("acc-1"))
    assert.are.equal(4, count_store_calls(store, "GetAsync", "acc-1"))
    local errors = host.get_account_errors().persistence
    assert.are.equal(4, #errors)
    for attempt, failure in ipairs(errors) do
      assert.are.equal("get_async", failure.op)
      assert.are.equal("acc-1", failure.account_id)
      assert.are.equal("acc-1", failure.key)
      assert.are.equal(attempt, failure.attempt)
      assert.are.equal(4, failure.max_attempts)
      assert.is_truthy(failure.error:find("simulated_get_error", 1, true))
    end
    errors[1].op = "changed"
    assert.are.equal("get_async", host.get_account_errors().persistence[1].op)

    spawn_board_player(fake, player)
    fake:advance_time(SNAPSHOT_STEP_S)
    assert.are.equal("loaded", host.get_account_status("acc-1"))
    assert.are.equal(5, count_store_calls(store, "GetAsync", "acc-1"))
    assert.are.equal(0, count_store_calls(store, "UpdateAsync", "acc-1"))
    local local_player = assert(assert(latest_snapshot_for(fake, player)).local_player)
    assert.are.equal(73, local_player.gold_beans)
    assert.are.equal(29, local_player.paradise_coins)
    assert.are.equal(8, local_player.lifetime_revive_count)
    assert.are.same(levels, local_player.upgrades)
    wait_until_revive_waiting(fake, player)
    assert.are.equal(5, count_store_calls(store, "GetAsync", "acc-1"))
    local waiting = assert(latest_snapshot_for(fake, player)).local_player.revive
    assert.are.equal(Formulas.reviveWaitTicks(0, 1), waiting.total_ticks)
    assert.is_true(waiting.total_ticks < Formulas.reviveWaitTicks(0, 0))
  end)

  for _, lifecycle in ipairs({ "离场重进", "销毁重挂", "同一纪元再重载" }) do
    it("丢弃迟到成功的旧读档结果：" .. lifecycle, function()
      local host = ServerApp.Host
      local store = fake:account_store()
      local resume = yielding_tasks()
      local read = store.GetAsync
      store.data["acc-1"] = make_account_record(7)
      store.GetAsync = function(self, key)
        local record = read(self, key)
        if key == "acc-1" then
          self.GetAsync = read
          coroutine.yield()
        end
        return record
      end
      assert.is_true(host.mount())
      local player = fake:add_player(fake:make_player("acc-1"))
      assert.are.equal("loading", host.get_account_status("acc-1"))
      store.data["acc-1"] = make_account_record(41, 0, { SNAKE_BODY = 2 })
      if lifecycle == "离场重进" then
        fake:remove_player(player)
        player = fake:add_player(fake:make_player("acc-1"))
      elseif lifecycle == "销毁重挂" then
        assert.is_true(host.dispose())
        assert.is_true(host.mount())
      else
        assert.is_true(host.load_account(player))
      end
      assert.are.equal("loaded", host.get_account_status("acc-1"))
      resume()
      assert.are.equal("loaded", host.get_account_status("acc-1"))
      assert.are.equal(2, count_store_calls(store, "GetAsync", "acc-1"))
      assert.are.equal(0, count_store_calls(store, "UpdateAsync", "acc-1"))
      assert.are.same({}, host.get_account_errors().persistence)
      spawn_board_player(fake, player)
      fake:advance_time(SNAPSHOT_STEP_S)
      local local_player = assert(assert(latest_snapshot_for(fake, player)).local_player)
      assert.are.equal(41, local_player.gold_beans)
      assert.are.equal(2, local_player.upgrades.SNAKE_BODY)
    end)
  end

  it("经 FakeHost 完整打通 校验→面板扣费→持久化成功→回执 与 request_id 幂等", function()
    local body_price = Config.PERMANENT_UPGRADES.SNAKE_BODY.PRICE_GOLD_BEANS
    local account_store = fake:account_store()
    account_store.data["acc-1"] = make_account_record(body_price * 2, 100, {
      SNAKE_BODY = 1,
      SPEED = 0,
      SIZE = 0,
      MAGNET = 0,
      REVIVE_TIME_CARD = 0,
    }, 3, 4)

    local receipts = {}
    fake:remote(Protocol.CHANNELS.SHOP).OnClientEvent:Connect(function(wire)
      receipts[#receipts + 1] = assert(Protocol.decode(wire))
    end)

    assert.is_true(ServerApp.Host.mount())
    local player = { UserId = "acc-1" }
    fake:set_player(player)
    assert.is_true(ServerApp.Host.load_account(player))
    assert.are.equal("loaded", ServerApp.Host.get_account_status("acc-1"))

    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "host-enter-1",
    }))
    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
      request_id = "host-color-1",
      color_index = 2,
    }))
    fake:advance_time(SNAPSHOT_STEP_S)

    -- 玩家先存活时购买，必须校验失败且不唤起平台面板。
    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 3, {
      request_id = "host-buy-alive",
      product = Protocol.UPGRADES.SNAKE_BODY,
    }))
    assert.are.equal(0, #fake.commodity_service.prompt_calls)
    assert.are.equal(1, #receipts)
    assert.is_false(receipts[1].ok)
    assert.are.equal(Protocol.REJECTION_REASONS.INVALID_STATE, receipts[1].reason)

    wait_until_revive_waiting(fake, player)
    local snapshots = fake:outbound(Protocol.CHANNELS.SNAPSHOT)
    local dead_snap = assert(Protocol.decode(snapshots[#snapshots].payload))
    assert.are.equal(1, #dead_snap.revive_waiting)

    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 4, {
      request_id = "host-buy-1",
      product = Protocol.UPGRADES.SNAKE_BODY,
    }))
    assert.are.equal(1, #fake.commodity_service.prompt_calls)
    assert.are.equal("ayx0SFBQdmOAyYV8", fake.commodity_service.prompt_calls[1].raw_goods_id)
    assert.are.equal(1, #receipts)

    -- 待支付期间相同 request_id 重发不重复弹面板或回执。
    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 45, {
      request_id = "host-buy-1",
      product = Protocol.UPGRADES.SNAKE_BODY,
    }))
    assert.are.equal(1, #fake.commodity_service.prompt_calls)
    assert.are.equal(1, #receipts)

    fake.commodity_service:complete_purchase("wrong-goods-id", 1, player)
    assert.are.equal(1, #receipts)
    assert.are.equal(1, account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    assert.is_true(has_purchase_error("unexpected_completion"))

    fake.commodity_service:complete_purchase("ayx0SFBQdmOAyYV8", 1, player)
    assert.are.equal(2, #receipts)
    assert.are.equal(Protocol.MESSAGE_TYPES.PURCHASE_RESULT, receipts[2].type)
    assert.are.equal(Protocol.CHANNELS.SHOP, receipts[2].channel)
    assert.is_true(receipts[2].ok)
    assert.are.equal(2, receipts[2].level)
    assert.are.equal(0, receipts[2].balance)
    assert.are.equal(2, account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    assert.are.equal(body_price * 2, account_store.data["acc-1"].gold_beans)

    -- 完成后的陈旧完成事件被忽略，不重复发货或回执。
    fake.commodity_service:complete_purchase("ayx0SFBQdmOAyYV8", 1, player)
    assert.are.equal(2, #receipts)
    assert.are.equal(2, account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    assert.are.equal(body_price * 2, account_store.data["acc-1"].gold_beans)

    -- 重复 request_id 幂等，不重复弹面板、不重复扣费、不重复回执。
    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 5, {
      request_id = "host-buy-1",
      product = Protocol.UPGRADES.SNAKE_BODY,
    }))
    assert.are.equal(1, #fake.commodity_service.prompt_calls)
    assert.are.equal(2, #receipts)
  end)

  it("真人复活事件经宿主更新账号 DataStore 与 OrderedDataStore 复活榜", function()
    local account_store = fake:account_store()
    local revives_store = fake:ordered_store("snake_revives")
    account_store.data["acc-1"] = make_account_record(0, Config.REVIVE.PARADISE_COIN_REVIVE_PRICE, {
      SNAKE_BODY = 0,
      SPEED = 0,
      SIZE = 0,
      MAGNET = 0,
      REVIVE_TIME_CARD = 0,
    }, 2, 0)

    assert.is_true(ServerApp.Host.mount())
    local player = { UserId = "acc-1" }
    fake:set_player(player)
    assert.is_true(ServerApp.Host.load_account(player))

    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "rev-enter-1",
    }))
    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
      request_id = "rev-color-1",
      color_index = 1,
    }))
    wait_until_revive_waiting(fake, player)

    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 3, {
      request_id = "rev-paradise-1",
      mode = Protocol.REVIVE_MODES.PARADISE_COIN,
    }))
    fake.commodity_service:complete_purchase("ayx0W1BQdmOAyYWH", 1, player)
    fake:advance_time(FIXED_STEP_S)

    assert.are.equal(3, account_store.data["acc-1"].lifetime_revive_count)
    assert.are.equal(3, revives_store.data["acc-1"])
  end)

  it("FakeHost 刷新集群复活榜按同分 account_id 升序确定性排序并携带数据版本", function()
    local account_store = fake:account_store()
    local revives_store = fake:ordered_store("snake_revives")
    account_store.data["acc-1"] = make_account_record(
      0,
      Config.REVIVE.PARADISE_COIN_REVIVE_PRICE,
      nil,
      2,
      0
    )
    revives_store.reverse_ties = true
    revives_store.max_page_size = 2

    local messages = {}
    fake:remote(Protocol.CHANNELS.LEADERBOARD).OnClientEvent:Connect(function(wire)
      messages[#messages + 1] = assert(Protocol.decode(wire))
    end)

    assert.is_true(ServerApp.Host.mount())
    local player = { UserId = "acc-1" }
    fake:set_player(player)
    assert.is_true(ServerApp.Host.load_account(player))

    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "lb-enter-1",
    }))
    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
      request_id = "lb-color-1",
      color_index = 1,
    }))
    wait_until_revive_waiting(fake, player)

    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 3, {
      request_id = "lb-revive-1",
      mode = Protocol.REVIVE_MODES.PARADISE_COIN,
    }))
    fake.commodity_service:complete_purchase("ayx0W1BQdmOAyYWH", 1, player)
    fake:advance_time(FIXED_STEP_S)
    assert.are.equal(3, account_store.data["acc-1"].lifetime_revive_count)
    assert.are.equal(3, revives_store.data["acc-1"])

    revives_store.data["acc-m"] = 5
    revives_store.data["acc-z"] = 3
    revives_store.data["acc-a"] = 3
    local count_before_refresh = #messages
    assert.is_true(count_before_refresh > 0, "复活前与复活后应已自动推送过榜单")
    local refresh_ok, refresh_message, refresh_err = ServerApp.Host.refresh_leaderboard(
      Protocol.LEADERBOARD_BOARDS.REVIVES
    )
    assert.is_true(refresh_ok, tostring(refresh_err))
    assert.are.equal(count_before_refresh + 1, #messages)
    local last_message = messages[#messages]
    assert.are.same(refresh_message, last_message)
    assert.are.equal(Protocol.MESSAGE_TYPES.LEADERBOARD, last_message.type)
    assert.are.equal(Protocol.CHANNELS.LEADERBOARD, last_message.channel)
    assert.are.equal(Protocol.LEADERBOARD_BOARDS.REVIVES, last_message.board)
    assert.are.equal(1, last_message.data_version)
    assert.are.same({
      { rank = 1, account_id = "acc-m", value = 5 },
      { rank = 2, account_id = "acc-1", value = 3 },
      { rank = 3, account_id = "acc-a", value = 3 },
      { rank = 4, account_id = "acc-z", value = 3 },
    }, last_message.entries)

    local keys = {}
    for key in pairs(revives_store.data) do
      keys[#keys + 1] = key
    end
    table.sort(keys)
    assert.are.same({ "acc-1", "acc-a", "acc-m", "acc-z" }, keys)

    local platform_ok, _, platform_err = ServerApp.Host.refresh_leaderboard("contribution")
    assert.is_false(platform_ok)
    assert.are.equal("unknown_leaderboard", platform_err)
  end)

  it("榜单普通边界及时停页并处理两千条中的跨页同分", function()
    local store = fake:ordered_store("snake_kills")
    store.reverse_ties = true
    for index = 1, 2000 do
      store.data[("acc-%04d"):format(index)] = 3000 - index
    end
    assert.is_true(ServerApp.Host.mount())

    local limit = 100
    local expected = {}
    for rank = 1, limit do
      expected[rank] = { rank = rank, account_id = ("acc-%04d"):format(rank), value = 3000 - rank }
    end
    local ok, message, err = ServerApp.Host.refresh_leaderboard(KILLS_BOARD, limit)
    assert.is_true(ok, err)
    assert.are.same(expected, message.entries)
    local page_size = store.calls[1].value.page_size
    assert.are.equal(math.ceil(limit / page_size) + 1, count_store_calls(store, "GetCurrentPage"))

    for index = 99, 225 do
      store.data[("acc-%04d"):format(index)] = 2901
    end
    expected[100].value = 2901
    local before = count_store_calls(store, "GetCurrentPage")
    local tied_ok, tied, tied_err = ServerApp.Host.refresh_leaderboard(KILLS_BOARD, limit)
    assert.is_true(tied_ok, tied_err)
    assert.are.same(expected, tied.entries)
    assert.are.equal(3, count_store_calls(store, "GetCurrentPage") - before)
  end)

  it("榜单翻页硬上限覆盖两千条全同分，超过预算时不广播未证实排名", function()
    local store = fake:ordered_store("snake_kills")
    store.reverse_ties = true
    for index = 1, 2000 do
      store.data[("acc-%05d"):format(index)] = 7
    end
    assert.is_true(ServerApp.Host.mount())
    local ok, message, err = ServerApp.Host.refresh_leaderboard(KILLS_BOARD, 2)
    assert.is_true(ok, err)
    assert.are.same({
      { rank = 1, account_id = "acc-00001", value = 7 },
      { rank = 2, account_id = "acc-00002", value = 7 },
    }, message.entries)
    assert.are.equal(20, count_store_calls(store, "GetCurrentPage"))

    for index = 2001, 7000 do
      store.data[("acc-%05d"):format(index)] = 7
    end
    local before = count_store_calls(store, "GetCurrentPage")
    local rejected, unavailable, cap_err = ServerApp.Host.refresh_leaderboard(KILLS_BOARD, 2)
    assert.is_false(rejected)
    assert.is_nil(unavailable)
    assert.are.equal("ordered_page_limit_exceeded", cap_err)
    assert.are.equal(64, count_store_calls(store, "GetCurrentPage") - before)
    assert.are.equal(2, count_store_calls(store, "GetSortedAsync"))
    assert.are.equal(1, #fake:outbound(Protocol.CHANNELS.LEADERBOARD))
  end)

  it("百人出生共享在途榜单读取和缓存报文，昵称更新不读库", function()
    local kills_store = fake:ordered_store("snake_kills")
    local revives_store = fake:ordered_store("snake_revives")
    local account_store = fake:account_store()
    kills_store.data["board-001"] = 9
    revives_store.data["offline"] = 4
    assert.is_true(ServerApp.Host.mount())

    local suspended
    fake.task_service.Spawn = function(_, fn)
      local task = coroutine.create(fn)
      assert(coroutine.resume(task))
      if coroutine.status(task) == "suspended" then
        assert.is_nil(suspended)
        suspended = task
      end
      return true
    end
    kills_store.on_call = function(op)
      if op == "GetCurrentPage" then
        kills_store.on_call = nil
        coroutine.yield()
      end
    end

    local players = {}
    for index = 1, 100 do
      local player = fake:make_player(("board-%03d"):format(index))
      players[index] = player
      if index == 1 then
        player.Name = "初\n始"
      end
      spawn_board_player(fake, player)
      if index % 10 == 0 then
        fake:advance_time(FIXED_STEP_S)
      end
    end
    assert.is_not_nil(suspended)
    assert.are.equal(1, count_store_calls(kills_store, "GetSortedAsync"))
    assert(coroutine.resume(suspended))
    assert.are.equal("dead", coroutine.status(suspended))
    assert.is_true(10 * FIXED_STEP_S < ServerApp.Host.LEADERBOARD.CACHE_TTL_S)

    local by_player = player_leaderboards(fake)
    local kills_seq = by_player[players[1]][KILLS_BOARD].seq
    local revives_seq = by_player[players[1]][REVIVES_BOARD].seq
    for _, player in ipairs(players) do
      local boards = assert(by_player[player])
      assert.are.equal(kills_seq, boards[KILLS_BOARD].seq)
      assert.are.equal(revives_seq, boards[REVIVES_BOARD].seq)
      assert.are.same({ { rank = 1, account_id = "board-001", value = 9, display_name = "初始" } },
        boards[KILLS_BOARD].entries)
      assert.are.same({ { rank = 1, account_id = "offline", value = 4 } }, boards[REVIVES_BOARD].entries)
    end
    assert.are.equal(200, #fake:outbound(Protocol.CHANNELS.LEADERBOARD))
    assert.are.equal(1, count_store_calls(kills_store, "GetSortedAsync"))
    assert.are.equal(1, count_store_calls(revives_store, "GetSortedAsync"))
    assert.are.equal(2, count_store_calls(account_store, "GetAsync", LEADERBOARD_META_KEY))

    fake:remove_player(players[100])
    players[1].Name = "新\t昵称"
    local newcomer = fake:make_player("board-newcomer")
    spawn_board_player(fake, newcomer)
    fake:advance_time(FIXED_STEP_S)
    local renamed = player_leaderboards(fake)[newcomer][KILLS_BOARD]
    assert.are.equal("新昵称", renamed.entries[1].display_name)
    assert.is_true(renamed.seq > kills_seq)
    assert.are.equal(1, count_store_calls(kills_store, "GetSortedAsync"))
    assert.are.equal(2, count_store_calls(account_store, "GetAsync", LEADERBOARD_META_KEY))

    fake:remove_player(players[1])
    fake:remove_player(players[99])
    kills_store.data["board-001"] = 10
    fake:advance_time(ServerApp.Host.LEADERBOARD.CACHE_TTL_S + FIXED_STEP_S)
    local later = fake:make_player("board-later")
    spawn_board_player(fake, later)
    fake:advance_time(FIXED_STEP_S)
    assert.are.same({ { rank = 1, account_id = "board-001", value = 10 } },
      player_leaderboards(fake)[later][KILLS_BOARD].entries)
    assert.are.equal(2, count_store_calls(kills_store, "GetSortedAsync"))
  end)

  it("榜单投影失败记录错误并可经 Host 幂等补写且数据版本只推进一次", function()
    local account_store = fake:account_store()
    local revives_store = fake:ordered_store("snake_revives")
    account_store.data["acc-1"] = make_account_record(
      0,
      Config.REVIVE.PARADISE_COIN_REVIVE_PRICE,
      nil,
      0,
      0
    )
    revives_store.set_failures = 10

    assert.is_true(ServerApp.Host.mount())
    local player = { UserId = "acc-1" }
    fake:set_player(player)
    assert.is_true(ServerApp.Host.load_account(player))

    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "retry-lb-enter-1",
    }))
    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
      request_id = "retry-lb-color-1",
      color_index = 2,
    }))
    wait_until_revive_waiting(fake, player)

    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 3, {
      request_id = "retry-lb-revive-1",
      mode = Protocol.REVIVE_MODES.PARADISE_COIN,
    }))
    fake.commodity_service:complete_purchase("ayx0W1BQdmOAyYWH", 1, player)
    fake:advance_time(FIXED_STEP_S)
    assert.are.equal(1, account_store.data["acc-1"].lifetime_revive_count)
    assert.is_nil(revives_store.data["acc-1"])
    assert.is_true(#ServerApp.Host.get_account_errors().persistence >= 4)

    revives_store.set_failures = 0
    local retry_ok, retry_err = ServerApp.Host.retry_pending_leaderboards()
    assert.is_true(retry_ok, tostring(retry_err))
    assert.are.equal(1, account_store.data["acc-1"].lifetime_revive_count)
    assert.are.equal(1, revives_store.data["acc-1"])

    local refresh_ok, message, refresh_err = ServerApp.Host.refresh_leaderboard(
      Protocol.LEADERBOARD_BOARDS.REVIVES
    )
    assert.is_true(refresh_ok, tostring(refresh_err))
    assert.are.equal(1, message.data_version)
    assert.are.same({
      { rank = 1, account_id = "acc-1", value = 1 },
    }, message.entries)
  end)

  it("补写按键排序遇首错停下，离线成功项仍广播并复用原增量 ID", function()
    local host = ServerApp.Host
    local account_store = fake:account_store()
    local store = fake:ordered_store("snake_revives")
    local players = {}
    assert.is_true(host.mount())
    for _, id in ipairs({ "acc-c", "acc-b", "acc-a" }) do
      account_store.data[id] = make_account_record(0, Config.REVIVE.PARADISE_COIN_REVIVE_PRICE)
      local player = fake:make_player(id)
      players[#players + 1] = player
      spawn_board_player(fake, player)
    end
    wait_until_revive_waiting(fake, players)
    for _, player in ipairs(players) do
      send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 3, {
        request_id = "retry-ordered-revive",
        mode = Protocol.REVIVE_MODES.PARADISE_COIN,
      }))
      fake.commodity_service:complete_purchase("ayx0W1BQdmOAyYWH", 1, player)
    end
    store.set_failures = 12
    fake:advance_time(FIXED_STEP_S)
    local ids = {}
    for _, player in ipairs(players) do
      local id = player.UserId
      local record = account_store.data[id]
      assert.are.equal(1, record.lifetime_revive_count)
      assert.are.equal(1, #record.processed_leaderboard_delta_order)
      ids[id] = record.processed_leaderboard_delta_order[1]
      assert.is_truthy(ids[id]:match("^ld:%d+:revives:%d+:" .. id:gsub("%-", "%%-") .. ":1$"))
      assert.is_nil(store.data[id])
    end
    local errors = host.get_account_errors().persistence
    assert.are.equal(12, #errors)
    for index, failure in ipairs(errors) do
      assert.are.equal("ordered_set_async", failure.op)
      assert.are.equal(failure.account_id, failure.key)
      assert.are.equal((index - 1) % 4 + 1, failure.attempt)
      assert.are.equal(4, failure.max_attempts)
      assert.is_truthy(failure.error:find("simulated_set_error", 1, true))
    end

    fake:remove_player(players[3])
    local calls = {}
    account_store.on_call = function(op, key)
      if op == "UpdateAsync" and key ~= LEADERBOARD_META_KEY then
        calls[#calls + 1] = key
        if key == "acc-b" then
          error("update-retry-failure")
        end
      end
    end
    local ok, err = host.retry_pending_leaderboards()
    assert.is_false(ok)
    assert.is_truthy(err:find("update-retry-failure", 1, true))
    assert.are.same({ "acc-a", "acc-b", "acc-b", "acc-b", "acc-b" }, calls)
    assert.are.equal(1, store.data["acc-a"])
    assert.is_nil(store.data["acc-b"])
    assert.is_nil(store.data["acc-c"])
    local broadcasts = leaderboard_broadcasts(fake, REVIVES_BOARD)
    assert.are.equal(1, #broadcasts)
    assert.are.equal(1, broadcasts[1].data_version)
    assert.are.same({ { rank = 1, account_id = "acc-a", value = 1 } }, broadcasts[1].entries)
    local update_error = host.get_account_errors().persistence[16]
    assert.are.equal("update_async", update_error.op)
    assert.are.equal("acc-b", update_error.account_id)
    assert.are.equal("acc-b", update_error.key)
    assert.are.equal(4, update_error.attempt)
    assert.are.equal(4, update_error.max_attempts)
    assert.is_truthy(update_error.error:find("update-retry-failure", 1, true))

    local before = assert(latest_snapshot_for(fake, players[1])).tick
    account_store.on_call = nil
    assert.is_true(host.retry_pending_leaderboards())
    local retry_calls = count_store_calls(account_store, "UpdateAsync")
    assert.is_true(host.retry_pending_leaderboards())
    assert.are.equal(retry_calls, count_store_calls(account_store, "UpdateAsync"))
    fake:advance_time(host.LEADERBOARD.REFRESH_COOLDOWN_S + SNAPSHOT_STEP_S)
    assert.is_true(assert(latest_snapshot_for(fake, players[1])).tick > before)
    for id, delta_id in pairs(ids) do
      assert.are.equal(1, account_store.data[id].lifetime_revive_count)
      assert.are.same({ delta_id }, account_store.data[id].processed_leaderboard_delta_order)
      assert.are.equal(1, store.data[id])
    end
    broadcasts = leaderboard_broadcasts(fake, REVIVES_BOARD)
    assert.are.equal(2, #broadcasts)
    assert.are.equal(3, broadcasts[2].data_version)
    assert.are.equal(3, #broadcasts[2].entries)
  end)

  it("前序写入让出期间另一账号重载，排队增量恢复后恰好入账一次", function()
    local host = ServerApp.Host
    local store, players = prepare_paid_revives({ "acc-1", "acc-2" })
    local projection = fake:ordered_store("snake_revives")
    local resume = yielding_tasks()
    store.on_call = function(op, key)
      if op == "UpdateAsync" and key == "acc-1" then
        coroutine.yield("write")
      elseif op == "GetAsync" and key == "acc-2" then
        coroutine.yield("read")
      end
    end
    choose_paid_revive(players[1])
    fake:advance_time(FIXED_STEP_S)
    assert.are.equal(1, count_store_calls(store, "UpdateAsync", "acc-1"))
    choose_paid_revive(players[2])
    fake:advance_time(FIXED_STEP_S)
    assert.is_true(host.load_account(players[2]))
    assert.are.equal("loading", host.get_account_status("acc-2"))

    resume("write")
    assert.are.equal(1, projection.data["acc-1"])
    assert.are.equal(0, count_store_calls(store, "UpdateAsync", "acc-2"))
    assert.are.equal(0, store.data["acc-2"].lifetime_revive_count)
    resume("read")
    assert.are.equal("loaded", host.get_account_status("acc-2"))
    assert.are.equal(2, count_store_calls(store, "GetAsync", "acc-2"))
    assert.are.equal(1, store.data["acc-2"].lifetime_revive_count)
    assert.are.equal(1, #store.data["acc-2"].processed_leaderboard_delta_order)
    assert.are.equal(1, projection.data["acc-2"])
    assert.is_true(host.retry_pending_leaderboards())
    assert.are.equal(1, count_store_calls(store, "UpdateAsync", "acc-2"))
  end)

  it("源写 transform 前离场，运维补写仍不得恢复旧增量", function()
    local host = ServerApp.Host
    local store, players = prepare_paid_revives({ "acc-1" })
    local projection = fake:ordered_store("snake_revives")
    local resume = yielding_tasks()
    store.on_call = function(op, key)
      if op == "UpdateAsync" and key == "acc-1" then
        store.on_call = nil
        coroutine.yield()
      end
    end
    choose_paid_revive(players[1])
    fake:advance_time(FIXED_STEP_S)
    assert.are.equal(1, count_store_calls(store, "UpdateAsync", "acc-1"))
    fake:remove_player(players[1])
    resume()
    local replacement = fake:add_player(fake:make_player("acc-1"))
    assert.is_true(host.load_account(replacement))
    assert.is_true(host.retry_pending_leaderboards())
    assert.are.equal(1, count_store_calls(store, "UpdateAsync", "acc-1"))
    assert.are.equal(0, store.data["acc-1"].lifetime_revive_count)
    assert.is_nil(projection.data["acc-1"])
    assert.are.equal(0, count_store_calls(store, "UpdateAsync", LEADERBOARD_META_KEY))
  end)

  it("同纪元重载后旧源写迟到，重进快照仍保持新余额与等级", function()
    local host = ServerApp.Host
    local store, players = prepare_paid_revives({ "acc-1" })
    local projection = fake:ordered_store("snake_revives")
    local resume = yielding_tasks()
    local update = store.UpdateAsync
    store.UpdateAsync = function(self, key, transform)
      local result = update(self, key, transform)
      if key == "acc-1" then
        self.UpdateAsync = update
        coroutine.yield()
      end
      return result
    end
    choose_paid_revive(players[1])
    fake:advance_time(FIXED_STEP_S)
    assert.are.equal(1, store.data["acc-1"].lifetime_revive_count)
    store.data["acc-1"].gold_beans = 47
    store.data["acc-1"].permanent_levels.SNAKE_BODY = 2
    assert.is_true(host.load_account(players[1]))
    assert.are.equal(2, count_store_calls(store, "GetAsync", "acc-1"))
    resume()
    assert.are.equal(1, projection.data["acc-1"])
    fake:remove_player(players[1])
    local replacement = fake:make_player("acc-1")
    spawn_board_player(fake, replacement)
    fake:advance_time(SNAPSHOT_STEP_S)
    local snapshot = assert(assert(latest_snapshot_for(fake, replacement)).local_player)
    assert.are.equal(2, count_store_calls(store, "GetAsync", "acc-1"))
    assert.are.equal(47, snapshot.gold_beans)
    assert.are.equal(2, snapshot.upgrades.SNAKE_BODY)
    assert.are.equal(1, snapshot.lifetime_revive_count)
  end)

  it("榜单任务 Spawn 派发失败可查询，运维恢复后原增量恰好写入一次", function()
    local host = ServerApp.Host
    local store, players = prepare_paid_revives({ "acc-1" })
    local projection = fake:ordered_store("snake_revives")
    choose_paid_revive(players[1])
    local spawn = fake.task_service.Spawn
    fake.task_service.Spawn = function() error("simulated_spawn_failure") end
    fake:advance_time(FIXED_STEP_S)
    assert.are.equal(0, count_store_calls(store, "UpdateAsync", "acc-1"))
    local errors = host.get_account_errors().persistence
    assert.are.equal(1, #errors)
    local failure = errors[1]
    assert.are.equal("leaderboard_spawn", failure.op)
    assert.are.equal("acc-1", failure.account_id)
    assert.are.equal("host_task_failed", failure.error)
    assert.are.equal(1, failure.attempt)
    assert.are.equal(1, failure.max_attempts)
    assert.is_truthy(failure.key:match("^ld:%d+:revives:%d+:acc%-1:1$"))

    fake.task_service.Spawn = spawn
    assert.is_true(host.retry_pending_leaderboards())
    assert.is_true(host.retry_pending_leaderboards())
    assert.are.equal(1, count_store_calls(store, "UpdateAsync", "acc-1"))
    assert.are.same({ failure.key }, store.data["acc-1"].processed_leaderboard_delta_order)
    assert.are.equal(1, store.data["acc-1"].lifetime_revive_count)
    assert.are.equal(1, projection.data["acc-1"])
  end)

  it("快照回调重入重载和补写，数据面结束前不派发榜单写入", function()
    local host = ServerApp.Host
    local store, players = prepare_paid_revives({ "acc-1" })
    local projection = fake:ordered_store("snake_revives")
    choose_paid_revive(players[1])
    local snapshots = fake:remote(Protocol.CHANNELS.SNAPSHOT)
    local send = snapshots.FireClient
    local observed
    local spawn_depth, max_spawn_depth = 0, 0
    local spawn = fake.task_service.Spawn
    fake.task_service.Spawn = function(self, work)
      spawn_depth = spawn_depth + 1
      max_spawn_depth = math.max(max_spawn_depth, spawn_depth)
      local result = spawn(self, work)
      spawn_depth = spawn_depth - 1
      return result
    end
    snapshots.FireClient = function(self, player, payload)
      snapshots.FireClient = send
      send(self, player, payload)
      local loaded = host.load_account(player)
      local retried = host.retry_pending_leaderboards()
      observed = {
        loaded, retried, count_store_calls(store, "GetAsync", "acc-1"),
        count_store_calls(store, "UpdateAsync", "acc-1"),
      }
    end
    fake:advance_time(SNAPSHOT_STEP_S)
    assert.are.same({ true, true, 1, 0 }, observed)
    assert.are.equal(2, count_store_calls(store, "GetAsync", "acc-1"))
    assert.are.equal(1, count_store_calls(store, "UpdateAsync", "acc-1"))
    assert.are.equal(1, projection.data["acc-1"])
    assert.are.equal(1, max_spawn_depth)
  end)

  it("接入连接重入首次命令，所有档案读取均处于宿主 Task 内", function()
    local host = ServerApp.Host
    local store = fake:account_store()
    local first, second = fake:make_player("acc-1"), fake:make_player("acc-2")
    store.data["acc-2"] = make_account_record(71, 12, { SNAKE_BODY = 2 }, 4)
    local reads = {}
    store.on_call = function(op, key)
      if op == "GetAsync" and key ~= LEADERBOARD_META_KEY then
        reads[#reads + 1] = { key, fake.task_service.depth > 0 }
      end
    end
    local connect = first.LoseClient.Connect
    first.LoseClient.Connect = function(self, callback)
      local connection = connect(self, callback)
      send_command_as(fake, second, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
        request_id = "connect-enter",
      }))
      send_command_as(fake, second, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
        request_id = "connect-color", color_index = 3,
      }))
      return connection
    end
    assert.is_true(host.mount())
    spawn_board_player(fake, first)
    fake:advance_time(SNAPSHOT_STEP_S)
    assert.are.equal("loaded", host.get_account_status("acc-2"))
    assert.are.equal(2, #reads)
    assert.are.same({ ["acc-1"] = true, ["acc-2"] = true }, {
      [reads[1][1]] = reads[1][2], [reads[2][1]] = reads[2][2],
    })
    local snapshot = assert(latest_snapshot_for(fake, second))
    assert.are.equal(3, assert(find_snake_by_account(snapshot, "acc-2")).color_index)
    local local_player = assert(snapshot.local_player)
    assert.are.equal(71, local_player.gold_beans)
    assert.are.equal(12, local_player.paradise_coins)
    assert.are.equal(4, local_player.lifetime_revive_count)
    assert.are.equal(2, local_player.upgrades.SNAKE_BODY)
  end)

  it("源写已提交后顶号，补写只恢复投影和版本且同批在线增量正常入账", function()
    local host = ServerApp.Host
    local account_store = fake:account_store()
    local store = fake:ordered_store("snake_revives")
    local first = fake:make_player("acc-1")
    local second = fake:make_player("acc-2")
    local players = { first, second }
    assert.is_true(host.mount())
    for _, player in ipairs(players) do
      account_store.data[player.UserId] = make_account_record(0, Config.REVIVE.PARADISE_COIN_REVIVE_PRICE)
      spawn_board_player(fake, player)
    end
    wait_until_revive_waiting(fake, players)
    for _, player in ipairs(players) do
      send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 3, {
        request_id = "stale-write-revive",
        mode = Protocol.REVIVE_MODES.PARADISE_COIN,
      }))
      fake.commodity_service:complete_purchase("ayx0W1BQdmOAyYWH", 1, player)
    end
    local resume = yielding_tasks()
    local update = account_store.UpdateAsync
    local suspended_id
    account_store.UpdateAsync = function(self, key, transform)
      local record = update(self, key, transform)
      if key ~= LEADERBOARD_META_KEY then
        self.UpdateAsync = update
        suspended_id = key
        coroutine.yield()
      end
      return record
    end
    fake:advance_time(FIXED_STEP_S)
    assert.is_not_nil(suspended_id)
    local other_id = suspended_id == "acc-1" and "acc-2" or "acc-1"
    assert.are.equal(1, account_store.data[suspended_id].lifetime_revive_count)
    assert.are.equal(0, account_store.data[other_id].lifetime_revive_count)

    local replacement = fake:make_player(suspended_id)
    account_store.data[suspended_id].gold_beans = 47
    fake:add_player(replacement)
    assert.is_true(host.load_account(replacement))
    assert.are.equal("loaded", host.get_account_status(suspended_id))
    resume()
    assert.is_nil(store.data[suspended_id])
    assert.are.equal(1, store.data[other_id])
    local broadcasts = leaderboard_broadcasts(fake, REVIVES_BOARD)
    assert.are.equal(1, #broadcasts)
    assert.are.equal(1, broadcasts[1].data_version)
    assert.are.same({ { rank = 1, account_id = other_id, value = 1 } }, broadcasts[1].entries)
    spawn_board_player(fake, replacement)
    fake:advance_time(SNAPSHOT_STEP_S)
    local player = assert(assert(latest_snapshot_for(fake, replacement)).local_player)
    assert.are.equal(47, player.gold_beans)
    assert.are.equal(1, player.lifetime_revive_count)
    assert.is_true(host.retry_pending_leaderboards())
    assert.are.equal(1, store.data[suspended_id])
    assert.are.equal(1, account_store.data[suspended_id].lifetime_revive_count)
    assert.are.equal(1, #account_store.data[suspended_id].processed_leaderboard_delta_order)
    local ok, refreshed = host.refresh_leaderboard(REVIVES_BOARD)
    assert.is_true(ok)
    assert.are.equal(2, assert(refreshed).data_version)
  end)

  it("无榜单事件的拍不调度榜单事务任务", function()
    local tasks = install_deferred_task_queue(fake)
    assert.is_true(ServerApp.Host.mount())
    local player = fake:make_player("acc-1")
    fake:add_player(player)
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "no-leaderboard-enter",
    }))
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
      request_id = "no-leaderboard-color",
      color_index = 1,
    }))

    fake:advance_time(FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)
    tasks.pause()
    fake:advance_time(FIXED_STEP_S)
    assert.are.equal(0, tasks.pending_count())
    tasks.resume()
  end)

  it("同账号同榜同拍两条不同增量 ID 经 Host 均被计入人屠榜与账号真源", function()
    local original_gm = DevConfig.GM_ENABLED
    DevConfig.GM_ENABLED = true
    local ok, err = pcall(function()
      local account_store = fake:account_store()
      local kills_store = fake:ordered_store("snake_kills")
      account_store.data["acc-killer"] = make_account_record(0, 0, {
        SNAKE_BODY = 5,
        SPEED = 0,
        SIZE = Config.PERMANENT_UPGRADES.SIZE.MAX_LEVELS,
        MAGNET = 0,
        REVIVE_TIME_CARD = 0,
      }, 0, 0)
      for i = 1, 2 do
        account_store.data["acc-victim-" .. i] = make_account_record(0, 0, {
          SNAKE_BODY = 0, SPEED = 0, SIZE = 0, MAGNET = 0, REVIVE_TIME_CARD = 0,
        }, 0, 0)
      end

      local event_packets = {}
      fake:remote(Protocol.CHANNELS.EVENT).OnClientEvent:Connect(function(wire)
        event_packets[#event_packets + 1] = assert(Protocol.decode(wire))
      end)

      assert.is_true(ServerApp.Host.mount())
      local gm_remote = assert(fake.remote_events[DevConfig.GM_CHANNEL])
      local players = {
        fake:make_player("acc-killer"),
        fake:make_player("acc-victim-1"),
        fake:make_player("acc-victim-2"),
      }
      for i = 1, 3 do
        fake:add_player(players[i])
        send_command_as(fake, players[i], Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
          request_id = "dk-enter-" .. tostring(i),
        }))
        send_command_as(fake, players[i], Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
          request_id = "dk-color-" .. tostring(i), color_index = i,
        }))
      end

      local seqs = { 2, 2, 2 }
      local gm_seq = 0
      local function send_gm(index, action, value)
        gm_seq = gm_seq + 1
        local payload = { request_id = "dk-gm-" .. tostring(gm_seq), action = action }
        if value ~= nil then
          payload.value = value
        end
        local message = Protocol.new_message(Protocol.MESSAGE_TYPES.GM_COMMAND, gm_seq, payload)
        gm_remote.OnServerEvent:Fire(players[index], assert(Protocol.encode(message)))
      end

      local function steer(index, from_x, from_y, to_x, to_y)
        local dx, dy = to_x - from_x, to_y - from_y
        local length = math.sqrt(dx * dx + dy * dy)
        if length <= 1e-6 then
          return
        end
        seqs[index] = seqs[index] + 1
        send_command_as(fake, players[index], Protocol.new_message(
          Protocol.MESSAGE_TYPES.DIRECTION_INPUT,
          seqs[index],
          { direction_x = dx / length, direction_y = dy / length }
        ))
      end

      local function distance(x1, y1, x2, y2)
        return math.sqrt((x1 - x2) ^ 2 + (y1 - y2) ^ 2)
      end
      local max_turn = math.rad(Config.MOVEMENT.TURN_RATE_DEG_PER_S) / Config.TICK_RATE
      local function predict_next(snake, target, speed_mps)
        local desired = math.atan(target.y_m - snake.y_m, target.x_m - snake.x_m)
        local diff = (desired - snake.heading_rad + math.pi) % (2 * math.pi) - math.pi
        local turn = math.max(-max_turn, math.min(max_turn, diff))
        local heading = snake.heading_rad + turn
        local step = speed_mps / Config.TICK_RATE
        return snake.x_m + math.cos(heading) * step, snake.y_m + math.sin(heading) * step
      end
      local function speed_of(snake)
        return Formulas.effectiveSpeedMps(
          0,
          snake.stat_pickup_counts.speed or 0,
          (snake.buffs.speed_boots_ticks or 0) > 0,
          false,
          false
        )
      end

      for i = 2, 3 do
        send_gm(i, "attr.speed.delta", 8)
      end
      local threshold_r = Formulas.effectiveDiameterM(
        Config.PERMANENT_UPGRADES.SIZE.MAX_LEVELS, 0, false
      ) / 2 + Formulas.effectiveDiameterM(0, 0, false) / 2
      local r_safe = threshold_r - 0.25
      local seg_first, seg_second = 2, 6
      local same_tick_double_kill_tick = nil

      for _ = 1, 600 do
        fake:advance_time(SNAPSHOT_STEP_S)
        local snap_k = latest_snapshot_for(fake, players[1])
        local snap_1 = latest_snapshot_for(fake, players[2])
        local snap_2 = latest_snapshot_for(fake, players[3])
        local tick = snap_k.tick
        local ks = find_snake_by_account(snap_k, "acc-killer")
        local v1 = find_snake_by_account(snap_1, "acc-victim-1")
        local v2 = find_snake_by_account(snap_2, "acc-victim-2")
        assert.is_not_nil(ks)
        assert.is_not_nil(v1)
        assert.is_not_nil(v2)

        for i = 1, 3 do
          local snake = (i == 1) and ks or (i == 2 and v1 or v2)
          if (snake.buffs.golden_bell_ticks or 0) < 120 then
            send_gm(i, "immortal.on", 20)
          end
        end

        local segs = ks.segments or {}
        local s1 = segs[seg_first] or ks
        local s2 = segs[seg_second] or segs[#segs] or ks
        local orbit_angle = math.atan(ks.y_m, ks.x_m) + 0.9
        local killer_target_x = math.cos(orbit_angle) * 22
        local killer_target_y = math.sin(orbit_angle) * 22
        steer(1, ks.x_m, ks.y_m, killer_target_x, killer_target_y)

        local function stirred_target(victim, segment, phase)
          local dx, dy = segment.x_m - victim.x_m, segment.y_m - victim.y_m
          local length = math.sqrt(dx * dx + dy * dy)
          if length < 1e-3 then
            return { x_m = segment.x_m, y_m = segment.y_m }
          end
          local offset = math.sin(tick * 0.13 + phase) * 2.0
          return {
            x_m = segment.x_m + (-dy / length) * offset,
            y_m = segment.y_m + (dx / length) * offset,
          }
        end
        local t1 = stirred_target(v1, s1, 0)
        local t2 = stirred_target(v2, s2, 1.7)
        steer(2, v1.x_m, v1.y_m, t1.x_m, t1.y_m)
        steer(3, v2.x_m, v2.y_m, t2.x_m, t2.y_m)

        local protection_clear = ks.buffs.protection_ticks == 0 and v1.buffs.protection_ticks == 0
          and v2.buffs.protection_ticks == 0 and tick >= 100
          and not ks.buffs.mud_slowed and not v1.buffs.mud_slowed and not v2.buffs.mud_slowed
        if protection_clear then
          local b_seg = speed_of(ks) / Config.TICK_RATE + 0.05
          local nxk, nyk = predict_next(
            ks, { x_m = killer_target_x, y_m = killer_target_y }, speed_of(ks)
          )
          local nx1, ny1 = predict_next(v1, t1, speed_of(v1))
          local nx2, ny2 = predict_next(v2, t2, speed_of(v2))
          local ok_zone = distance(nx1, ny1, s1.x_m, s1.y_m) + b_seg < r_safe
            and distance(nx2, ny2, s2.x_m, s2.y_m) + b_seg < r_safe
            and distance(nx1, ny1, nx2, ny2) > 3.5
            and distance(nx1, ny1, nxk, nyk) > 4
            and distance(nx2, ny2, nxk, nyk) > 4

          if ok_zone then
            local half_w = Config.ARENA.WIDTH_M / 2 - 6
            local half_h = Config.ARENA.HEIGHT_M / 2 - 6
            for _, p in ipairs({ { nxk, nyk }, { nx1, ny1 }, { nx2, ny2 } }) do
              if math.abs(p[1]) > half_w or math.abs(p[2]) > half_h then
                ok_zone = false
              end
            end
            for i = 1, #segs do
              if distance(segs[i].x_m, segs[i].y_m, ks.x_m, ks.y_m) > 38 then
                ok_zone = false
              end
            end
          end

          -- 排除 lethal tick 上第三方非无敌蛇抢归属、撞死杀手或撞死受害者的可能。
          -- 蛇身全部在杀手头 38m 内，相关第三方蛇头或蛇节距杀手头必小于 50m 快照裁剪半径。
          if ok_zone then
            for i = 1, #snap_k.snakes do
              local other = snap_k.snakes[i]
              if other.account_id ~= "acc-killer"
                and other.account_id ~= "acc-victim-1"
                and other.account_id ~= "acc-victim-2"
              then
                local invulnerable = (other.buffs.protection_ticks or 0) > 0
                  or (other.buffs.golden_bell_ticks or 0) > 0
                if not invulnerable then
                  if distance(other.x_m, other.y_m, nxk, nyk) < 6
                    or distance(other.x_m, other.y_m, nx1, ny1) < 6
                    or distance(other.x_m, other.y_m, nx2, ny2) < 6 then
                    ok_zone = false
                  end
                  for s = 1, #segs do
                    if distance(other.x_m, other.y_m, segs[s].x_m, segs[s].y_m) < 6.5 then
                      ok_zone = false
                    end
                  end
                  local other_segments = other.segments or {}
                  for s = 1, #other_segments do
                    if distance(other_segments[s].x_m, other_segments[s].y_m, nxk, nyk) < 5
                      or distance(other_segments[s].x_m, other_segments[s].y_m, nx1, ny1) < 4
                      or distance(other_segments[s].x_m, other_segments[s].y_m, nx2, ny2) < 4 then
                      ok_zone = false
                    end
                  end
                  if not ok_zone then
                    break
                  end
                end
              end
            end
          end

          if ok_zone then
            local targets = { { nxk, nyk }, { nx1, ny1 }, { nx2, ny2 } }
            for i = 1, #(snap_k.placed or {}) do
              local placed = snap_k.placed[i]
              for t = 1, 3 do
                local dd = distance(placed.x_m, placed.y_m, targets[t][1], targets[t][2])
                if (placed.kind == "MudSwamp" and dd < (placed.radius_m or 10) + 2)
                  or (placed.kind == "AutoTurret" and dd < 12 and (placed.cooldown_ticks or 0) <= 1)
                  or (placed.kind == "DisguiseMine" and dd < (placed.radius_m or 3) + 4) then
                  ok_zone = false
                end
              end
            end
            for i = 1, #(snap_k.projectiles or {}) do
              local projectile = snap_k.projectiles[i]
              for t = 1, 3 do
                if distance(projectile.x_m, projectile.y_m, targets[t][1], targets[t][2]) < 12
                  or distance(projectile.target_x_m, projectile.target_y_m, targets[t][1], targets[t][2]) < 9 then
                  ok_zone = false
                end
              end
            end
            for i = 1, #(snap_k.effects or {}) do
              local effect = snap_k.effects[i]
              for t = 1, 3 do
                if distance(effect.x_m, effect.y_m, targets[t][1], targets[t][2])
                  < (effect.radius_m or 10) + 10 then
                  ok_zone = false
                end
              end
            end
          end

          if ok_zone then
            for i = 1, 3 do
              send_gm(i, "immortal.off")
            end
            fake:advance_time(FIXED_STEP_S)
            break
          end
        end
      end

      fake:advance_time(SNAPSHOT_STEP_S * 3)
      local kills_by_tick = {}
      for packet_index = 1, #event_packets do
        local events = event_packets[packet_index].events
        for event_index = 1, #events do
          local ev = events[event_index]
          if ev.event_type == Protocol.EVENT_TYPES.LEADERBOARD_DELTA
            and ev.board == Protocol.LEADERBOARD_BOARDS.KILLS
            and ev.account_id == "acc-killer"
          then
            kills_by_tick[ev.tick] = (kills_by_tick[ev.tick] or 0) + 1
            if kills_by_tick[ev.tick] == 2 then
              same_tick_double_kill_tick = ev.tick
            end
          end
        end
      end

      assert.is_not_nil(same_tick_double_kill_tick)
      assert.are.equal(2, kills_by_tick[same_tick_double_kill_tick])
      assert.are.equal(2, account_store.data["acc-killer"].lifetime_kill_count)
      assert.are.equal(2, kills_store.data["acc-killer"])
      local distinct_delta_ids = 0
      for _ in pairs(account_store.data["acc-killer"].processed_leaderboard_deltas) do
        distinct_delta_ids = distinct_delta_ids + 1
      end
      assert.are.equal(2, distinct_delta_ids)

      local refresh_ok, message, refresh_err = ServerApp.Host.refresh_leaderboard(
        Protocol.LEADERBOARD_BOARDS.KILLS
      )
      assert.is_true(refresh_ok, tostring(refresh_err))
      assert.are.equal(2, message.data_version)
      assert.are.same({
        { rank = 1, account_id = "acc-killer", value = 2 },
      }, message.entries)
    end)
    DevConfig.GM_ENABLED = original_gm
    if not ok then
      error(err, 2)
    end
  end)

  it("异步榜单补写实际执行时校验会话有效性：dispose 或重建会话后旧任务不写回", function()
    local tasks = install_deferred_task_queue(fake)
    local account_store = fake:account_store()
    local revives_store = fake:ordered_store("snake_revives")
    account_store.data["acc-1"] = make_account_record(
      0,
      Config.REVIVE.PARADISE_COIN_REVIVE_PRICE * 2,
      nil,
      0,
      0
    )

    assert.is_true(ServerApp.Host.mount())
    local player = fake:make_player("acc-1")
    fake:set_player(player)
    fake:add_player(player)
    assert.are.equal("loaded", ServerApp.Host.get_account_status("acc-1"))

    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "async-sess-enter-1",
    }))
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
      request_id = "async-sess-color-1",
      color_index = 1,
    }))
    wait_until_revive_waiting(fake, player)

    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 3, {
      request_id = "async-sess-revive-1",
      mode = Protocol.REVIVE_MODES.PARADISE_COIN,
    }))
    fake.commodity_service:complete_purchase("ayx0W1BQdmOAyYWH", 1, player)
    tasks.pause()
    fake:advance_time(FIXED_STEP_S)
    assert.are.equal(1, tasks.pending_count())
    assert.are.equal(0, account_store.data["acc-1"].lifetime_revive_count)
    assert.is_nil(revives_store.data["acc-1"])

    tasks.resume()
    assert.is_true(ServerApp.Host.dispose())
    assert.is_true(ServerApp.Host.mount())
    assert.are.equal("loaded", ServerApp.Host.get_account_status("acc-1"))
    local calls_before_flush = #account_store.calls
    assert.are.equal(1, tasks.flush())
    assert.are.equal(calls_before_flush, #account_store.calls)
    assert.are.equal(0, account_store.data["acc-1"].lifetime_revive_count)
    assert.is_nil(revives_store.data["acc-1"])

    tasks.resume()
    revives_store.set_failures = 10
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "async-retry-enter-1",
    }))
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
      request_id = "async-retry-color-1",
      color_index = 2,
    }))
    wait_until_revive_waiting(fake, player)
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 3, {
      request_id = "async-retry-revive-1",
      mode = Protocol.REVIVE_MODES.PARADISE_COIN,
    }))
    fake.commodity_service:complete_purchase("ayx0W1BQdmOAyYWH", 1, player)
    fake:advance_time(FIXED_STEP_S)
    assert.are.equal(1, account_store.data["acc-1"].lifetime_revive_count)
    assert.is_nil(revives_store.data["acc-1"])

    revives_store.set_failures = 0
    tasks.pause()
    assert.is_true(ServerApp.Host.retry_pending_leaderboards())
    assert.are.equal(1, tasks.pending_count())
    assert.is_true(ServerApp.Host.dispose())
    assert.are.equal(1, tasks.flush())
    assert.is_nil(revives_store.data["acc-1"])
  end)

  for _, target in ipairs({ "离场", "顶号" }) do
    it("异步榜单补写按派发纪元筛掉被" .. target .. "玩家并保留同拍其他增量", function()
      check_deferred_leaderboard_leave(target)
    end)
  end

  it("离场后的延迟普通指令不得恢复在线资格并放行后续榜单写回", function()
    local tasks = install_deferred_task_queue(fake)
    local account_store = fake:account_store()
    local revives_store = fake:ordered_store("snake_revives")
    account_store.data["acc-1"] = make_account_record(
      0,
      Config.REVIVE.PARADISE_COIN_REVIVE_PRICE,
      nil,
      0,
      0
    )

    assert.is_true(ServerApp.Host.mount())
    local player = fake:make_player("acc-1")
    fake:add_player(player)
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "offline-command-enter-1",
    }))
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
      request_id = "offline-command-color-1",
      color_index = 1,
    }))
    wait_until_revive_waiting(fake, player)
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 3, {
      request_id = "offline-command-revive-1",
      mode = Protocol.REVIVE_MODES.PARADISE_COIN,
    }))
    fake.commodity_service:complete_purchase("ayx0W1BQdmOAyYWH", 1, player)

    tasks.pause()
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.DIRECTION_INPUT, 4, {
      direction_x = 1,
      direction_y = 0,
    }))
    fake:advance_time(FIXED_STEP_S)
    assert.are.equal(2, tasks.pending_count())
    fake:remove_player(player)
    assert.are.equal(2, tasks.flush())

    assert.are.equal(0, account_store.data["acc-1"].lifetime_revive_count)
    assert.is_nil(revives_store.data["acc-1"])
  end)

  it("玩家选色确认后服务端向该玩家推送已有榜单且非出生指令不触发推送", function()
    local revives_store = fake:ordered_store("snake_revives")
    local kills_store = fake:ordered_store("snake_kills")
    revives_store.data["acc-offline"] = 12
    kills_store.data["acc-offline"] = 4
    assert.is_true(ServerApp.Host.mount())
    local player = fake:make_player("acc-1")
    fake:add_player(player)

    local messages = {}
    fake:remote(Protocol.CHANNELS.LEADERBOARD).OnClientEvent:Connect(function(envelope)
      messages[#messages + 1] = assert(Protocol.decode_payload(envelope))
    end)

    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "auto-lb-enter-1",
    }))
    fake:advance_time(FIXED_STEP_S)
    assert.are.equal(0, #messages, "仅 ENTER_ROOM 尚未入场不应触发榜单推送")

    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 2, {
      request_id = "auto-lb-enter-repeat",
    }))
    fake:advance_time(FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)
    assert.are.equal(0, #messages, "重复 ENTER_ROOM 未产生玩家出生事件不得推送榜单")

    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 3, {
      request_id = "auto-lb-color-valid",
      color_index = 3,
    }))
    fake:advance_time(FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)

    local latest_by_board = {}
    for _, message in ipairs(messages) do
      assert.is_string(assert(Protocol.encode(message)))
      latest_by_board[message.board] = message
    end
    assert.is_not_nil(latest_by_board.revives, "入房后应收到复活榜推送")
    assert.is_not_nil(latest_by_board.kills, "入房后应收到人屠榜推送")
    assert.are.same({
      { rank = 1, account_id = "acc-offline", value = 12 },
    }, latest_by_board.revives.entries)
    assert.are.same({
      { rank = 1, account_id = "acc-offline", value = 4 },
    }, latest_by_board.kills.entries)
  end)

  it("空闲复活榜在首次增量落库后立即广播", function()
    local account_store = fake:account_store()
    local revives_store = fake:ordered_store("snake_revives")
    account_store.data["acc-1"] = make_account_record(
      0,
      Config.REVIVE.PARADISE_COIN_REVIVE_PRICE,
      nil,
      0,
      0
    )
    revives_store.data["acc-other"] = 5

    local tasks = install_deferred_task_queue(fake)
    assert.is_true(ServerApp.Host.mount())
    local player = fake:make_player("acc-1")
    fake:add_player(player)

    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "auto-delta-enter",
    }))
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
      request_id = "auto-delta-color",
      color_index = 1,
    }))
    wait_until_revive_waiting(fake, player)

    local messages = {}
    fake:remote(Protocol.CHANNELS.LEADERBOARD).OnClientEvent:Connect(function(envelope)
      messages[#messages + 1] = assert(Protocol.decode_payload(envelope))
    end)
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 3, {
      request_id = "auto-delta-revive",
      mode = Protocol.REVIVE_MODES.PARADISE_COIN,
    }))
    fake.commodity_service:complete_purchase("ayx0W1BQdmOAyYWH", 1, player)

    tasks.pause()
    fake:advance_time(FIXED_STEP_S)
    assert.are.equal(0, #messages)

    tasks.resume()
    tasks.flush()
    assert.are.equal(1, #messages, "复活增量落库后应立即收到复活榜广播")
    assert.are.equal(1, account_store.data["acc-1"].lifetime_revive_count)
    local last_message = messages[#messages]
    assert.is_string(assert(Protocol.encode(last_message)))
    assert.are.equal(Protocol.LEADERBOARD_BOARDS.REVIVES, last_message.board)
    assert.are.equal(1, last_message.data_version)
    assert.are.same({
      { rank = 1, account_id = "acc-other", value = 5 },
      { rank = 2, account_id = "acc-1", value = 1 },
    }, last_message.entries)
  end)

  it("二十次复活写榜在冷却窗口合批且末次读取保持单飞", function()
    local board = Protocol.LEADERBOARD_BOARDS.REVIVES
    local store = fake:ordered_store("snake_revives")
    local account_store = fake:account_store()
    local players = {}
    assert.is_true(ServerApp.Host.mount())
    for index = 1, 21 do
      local player = fake:make_player(("reviver-%02d"):format(index))
      players[index] = player
      spawn_board_player(fake, player)
    end
    wait_until_revive_waiting(fake, players)
    local remaining_ticks = 0
    for _, player in ipairs(players) do
      local waiting = latest_snapshot_for(fake, player).local_player.revive
      remaining_ticks = math.max(remaining_ticks, waiting.remaining_ticks)
    end
    fake:advance_time(remaining_ticks * FIXED_STEP_S)
    assert.is_true(ServerApp.Host.refresh_leaderboard(KILLS_BOARD))

    local function revive(index)
      send_command_as(fake, players[index], Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 3, {
        request_id = "board-revive",
        mode = Protocol.REVIVE_MODES.FREE,
      }))
    end
    local read_start = count_store_calls(store, "GetSortedAsync")
    local meta_start = count_store_calls(account_store, "GetAsync", LEADERBOARD_META_KEY)
    revive(1)
    fake:advance_time(FIXED_STEP_S)
    local first = leaderboard_broadcasts(fake, board)
    assert.are.equal(1, #first)
    assert.are.equal(1, first[1].data_version)
    assert.are.same({ { rank = 1, account_id = "reviver-01", value = 1 } }, first[1].entries)

    for index = 2, 20 do
      revive(index)
      if index % 2 == 1 or index == 20 then
        fake:advance_time(FIXED_STEP_S)
      end
    end
    assert.are.equal(1, #leaderboard_broadcasts(fake, board))
    assert.are.equal(1, count_store_calls(store, "GetSortedAsync") - read_start)
    for index = 1, 20 do
      assert.are.equal(1, store.data[players[index].UserId])
    end

    local newcomer = fake:make_player("revive-newcomer")
    spawn_board_player(fake, newcomer)
    fake:advance_time(FIXED_STEP_S)
    local on_spawn = player_leaderboards(fake)[newcomer][board]
    assert.are.equal(1, on_spawn.data_version)
    assert.are.same(first[1].entries, on_spawn.entries)

    local suspended
    local base_spawn = fake.task_service.Spawn
    fake.task_service.Spawn = function(_, fn)
      local task = coroutine.create(fn)
      assert(coroutine.resume(task))
      if coroutine.status(task) == "suspended" then
        assert.is_nil(suspended)
        suspended = task
      end
      return true
    end
    store.on_call = function(op)
      if op == "GetCurrentPage" then
        store.on_call = nil
        coroutine.yield()
      end
    end
    local cooldown = ServerApp.Host.LEADERBOARD.REFRESH_COOLDOWN_S
    fake:advance_time(cooldown)
    assert.is_not_nil(suspended)
    revive(21)
    fake:advance_time(cooldown)
    assert.are.equal(1, store.data[players[21].UserId])
    assert.are.equal(1, #leaderboard_broadcasts(fake, board))
    assert.are.equal(2, count_store_calls(store, "GetSortedAsync") - read_start)
    assert(coroutine.resume(suspended))
    assert.are.equal("dead", coroutine.status(suspended))
    fake.task_service.Spawn = base_spawn

    local batches = leaderboard_broadcasts(fake, board)
    assert.are.equal(2, #batches)
    assert.are.equal(20, batches[2].data_version)
    assert.is_true(batches[2].data_version > on_spawn.data_version)
    local expected = {}
    for rank = 1, 20 do
      expected[rank] = { rank = rank, account_id = players[rank].UserId, value = 1 }
    end
    assert.are.same(expected, batches[2].entries)
    assert.are.equal(2, count_store_calls(account_store, "GetAsync", LEADERBOARD_META_KEY) - meta_start)

    fake:advance_time(cooldown + FIXED_STEP_S)
    local after_in_flight = leaderboard_broadcasts(fake, board)
    assert.are.equal(3, #after_in_flight)
    assert.are.equal(21, after_in_flight[3].data_version)
    expected[21] = { rank = 21, account_id = players[21].UserId, value = 1 }
    assert.are.same(expected, after_in_flight[3].entries)
    assert.are.equal(3, count_store_calls(store, "GetSortedAsync") - read_start)

    store.data["external"] = 9
    local force_ok, force_message, force_err = ServerApp.Host.refresh_leaderboard(board)
    assert.is_true(force_ok, force_err)
    assert.are.equal(21, force_message.data_version)
    assert.are.same({ rank = 1, account_id = "external", value = 9 }, force_message.entries[1])
    assert.are.equal(4, #leaderboard_broadcasts(fake, board))
    assert.are.equal(4, count_store_calls(store, "GetSortedAsync") - read_start)
  end)

  for _, target in ipairs({ "离线", "顶号", "重挂" }) do
    it("排队的迟到平台完成按根会话归属结算：" .. target, function()
      local account_store, player = spawn_waiting_player(0, 0)
      local tasks = install_deferred_task_queue(fake)
      local commodity = fake.commodity_service
      send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 3, {
        request_id = "queued-platform", product = Protocol.UPGRADES.SNAKE_BODY,
      }))
      assert.are.equal(1, #commodity.prompt_calls)
      tasks.pause()
      commodity:complete_purchase("ayx0SFBQdmOAyYV8", 1, player)
      commodity:complete_purchase("ayx0SFBQdmOAyYV8", 1, player)
      assert.are.equal(2, tasks.pending_count())
      tasks.resume()
      local replacement
      if target == "离线" then
        fake:remove_player(player)
      elseif target == "顶号" then
        replacement = fake:add_player(fake:make_player("acc-1"))
      else
        assert.is_true(ServerApp.Host.dispose())
        assert.is_true(ServerApp.Host.mount())
      end
      local writes = count_store_calls(account_store, "UpdateAsync", "acc-1")
      assert.are.equal(2, tasks.flush())
      local expected = target == "重挂" and 0 or 1
      assert.are.equal(writes + expected, count_store_calls(account_store, "UpdateAsync", "acc-1"))
      local record = account_store.data["acc-1"]
      assert.are.equal(expected, record.permanent_levels.SNAKE_BODY)
      local results = fake:outbound(Protocol.CHANNELS.SHOP)
      if expected == 1 then
        assert.are.same({ "queued-platform" }, record.processed_request_order)
      end
      if replacement ~= nil then
        assert.are.equal(1, #results)
        assert.are.equal(replacement, results[1].player)
        local receipt = assert(Protocol.decode_payload(results[1].payload))
        assert.are.equal("queued-platform", receipt.request_id)
        assert.is_true(receipt.ok)
      else
        assert.are.equal(0, #results)
      end
    end)
  end

  it("平台零余额购买永久强化且跨重进保留", function()
    local account_store, player = spawn_waiting_player(0, 0)
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 3, {
      request_id = "platform-upgrade", product = Protocol.UPGRADES.SNAKE_BODY,
    }))
    local calls = fake.commodity_service.prompt_calls
    assert.are.equal(1, #calls)
    assert.are.equal("ayx0SFBQdmOAyYV8", calls[1].raw_goods_id)
    local info = fake.commodity_service:GetGoodsInfo(calls[1].raw_goods_id)
    assert.are.equal(5, info.Price[fake.enums.CurrencyType.GOLD])
    assert.are.equal(0, account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    local update_async = account_store.UpdateAsync
    local update_calls = 0
    account_store.UpdateAsync = function(store, key, transform)
      update_calls = update_calls + 1
      if update_calls == 1 then
        fake.commodity_service:complete_purchase("ayx0SFBQdmOAyYV8", 1, player)
      end
      return update_async(store, key, transform)
    end
    fake.commodity_service:complete_purchase("ayx0SFBQdmOAyYV8", 1, player)
    fake.commodity_service:complete_purchase("ayx0SFBQdmOAyYV8", 1, player)
    assert.are.equal(1, update_calls)
    assert.are.equal(1, account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    assert.are.equal(0, account_store.data["acc-1"].gold_beans)
    fake:remove_player(player)
    local rejoined = fake:make_player("acc-1")
    fake:add_player(rejoined)
    send_command_as(fake, rejoined, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "platform-reenter",
    }))
    send_command_as(fake, rejoined, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
      request_id = "platform-recolor", color_index = 3,
    }))
    fake:advance_time(SNAPSHOT_STEP_S)
    assert.are.equal(1, latest_snapshot_for(fake, rejoined).local_player.upgrades.SNAKE_BODY)
  end)

  for _, spec in ipairs({
    { mode = Protocol.REVIVE_MODES.KEEP_REVIVE, raw_id = "ayx0WlBQdmOAyYWG", currency = "GOLD", price = 5 },
    { mode = Protocol.REVIVE_MODES.PARADISE_COIN, raw_id = "ayx0W1BQdmOAyYWH", currency = "GALLERY", price = 100 },
  }) do
    it("平台零余额付费复活 " .. spec.raw_id, function()
      local account_store, player = spawn_waiting_player(0, 0)
      local receipts = {}
      fake:remote(Protocol.CHANNELS.REVIVE).OnClientEvent:Connect(function(envelope)
        receipts[#receipts + 1] = assert(Protocol.decode_payload(envelope))
      end)
      local commodity = fake.commodity_service
      local info = commodity:GetGoodsInfo(spec.raw_id)
      assert.are.equal(spec.price, info.Price[fake.enums.CurrencyType[spec.currency]])
      send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 3, {
        request_id = "platform-revive", mode = spec.mode,
      }))
      assert.are.equal(1, #commodity.prompt_calls)
      assert.are.equal(spec.raw_id, commodity.prompt_calls[1].raw_goods_id)
      fake:advance_time(SNAPSHOT_STEP_S)
      assert.is_not_nil(latest_snapshot_for(fake, player).local_player.revive)
      assert.are.equal(0, #receipts)
      assert.are.equal(2, account_store.data["acc-1"].lifetime_revive_count)
      commodity:complete_purchase(spec.raw_id, 1, player)
      commodity:complete_purchase(spec.raw_id, 1, player)
      fake:advance_time(SNAPSHOT_STEP_S)
      assert.are.equal(1, #receipts)
      assert.is_true(receipts[1].ok)
      assert.are.equal("platform-revive", receipts[1].request_id)
      assert.are.equal(spec.mode, receipts[1].mode)
      assert.is_nil(latest_snapshot_for(fake, player).local_player.revive)
      assert.are.equal(3, account_store.data["acc-1"].lifetime_revive_count)
      assert.are.equal(3, fake:ordered_store("snake_revives").data["acc-1"])
      assert.are.equal(0, account_store.data["acc-1"].gold_beans)
      assert.are.equal(0, account_store.data["acc-1"].paradise_coins)
      assert.is_true(ServerApp.Host.retry_pending_leaderboards())
      assert.are.equal(3, account_store.data["acc-1"].lifetime_revive_count)
      wait_until_revive_waiting(fake, player)
      commodity:complete_purchase(spec.raw_id, 1, player)
      fake:advance_time(SNAPSHOT_STEP_S)
      assert.is_not_nil(latest_snapshot_for(fake, player).local_player.revive)
      assert.are.equal(1, #receipts)
    end)
  end

  it("同商品连续失败面板后原单迟到恰好入账一次", function()
    local account_store, player = spawn_waiting_player(0, 0)
    local commodity = fake.commodity_service
    local function buy(seq, id)
      send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, seq, {
        request_id = id, product = Protocol.UPGRADES.SIZE,
      }))
    end
    buy(3, "original-size")
    fake:advance_time(15.05)
    commodity.on_prompt = function()
      coroutine.yield()
      error("failed prompt")
    end
    local prompt_a = coroutine.create(buy)
    assert(coroutine.resume(prompt_a, 4, "failed-a"))
    assert.are.equal("suspended", coroutine.status(prompt_a))
    fake:advance_time(15.05)
    local prompt_b = coroutine.create(buy)
    assert(coroutine.resume(prompt_b, 5, "failed-b"))
    assert.are.equal("suspended", coroutine.status(prompt_b))
    assert.are.equal(3, #commodity.prompt_calls)
    fake:advance_time(15.05)
    assert(coroutine.resume(prompt_a))
    assert(coroutine.resume(prompt_b))
    assert.are.equal("dead", coroutine.status(prompt_a))
    assert.are.equal("dead", coroutine.status(prompt_b))
    commodity.on_prompt = nil
    assert.is_true(has_purchase_error("prompt_purchase", "failed-a"))
    assert.is_true(has_purchase_error("prompt_purchase", "failed-b"))

    commodity:complete_purchase("ayx0SlBQdmOAyYV+", 1, player)
    local record = account_store.data["acc-1"]
    assert.are.equal(1, record.permanent_levels.SIZE)
    assert.are.same({ "original-size" }, record.processed_request_order)
    local results = fake:outbound(Protocol.CHANNELS.SHOP)
    assert.are.equal(4, #results)
    local receipt = assert(Protocol.decode_payload(results[4].payload))
    assert.are.equal("original-size", receipt.request_id)
    assert.is_true(receipt.ok)
    local writes = count_store_calls(account_store, "UpdateAsync", "acc-1")
    commodity:complete_purchase("ayx0SlBQdmOAyYV+", 1, player)
    assert.are.equal(writes, count_store_calls(account_store, "UpdateAsync", "acc-1"))
    assert.are.equal(4, #fake:outbound(Protocol.CHANNELS.SHOP))
    assert.is_false(has_purchase_error("unexpected_completion"))
    buy(6, "after-failed-chain")
    assert.are.equal(4, #commodity.prompt_calls)
    commodity:complete_purchase("ayx0SlBQdmOAyYV+", 1, player)
    record = account_store.data["acc-1"]
    assert.are.equal(2, record.permanent_levels.SIZE)
    assert.are.same({ "original-size", "after-failed-chain" }, record.processed_request_order)
  end)

  it("快照发送重入心跳时间计入购买超时钟", function()
    local _, player = spawn_waiting_player(0, 0)
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 3, {
      request_id = "reentrant-timeout", product = Protocol.UPGRADES.SNAKE_BODY,
    }))
    local calls = fake.commodity_service.prompt_calls
    assert.are.equal(1, #calls)
    -- 支付面板展示时间加五秒宽限期，离超时只差 0.15 秒。
    fake:advance_time(calls[1].show_time + 5 - 0.15)
    assert.are.equal(0, #fake:outbound(Protocol.CHANNELS.SHOP))
    local snapshots = fake:remote(Protocol.CHANNELS.SNAPSHOT)
    local send = snapshots.FireClient
    snapshots.FireClient = function(self, target, payload)
      snapshots.FireClient = send
      send(self, target, payload)
      fake.heartbeat:Fire(SNAPSHOT_STEP_S)
    end
    fake:advance_time(SNAPSHOT_STEP_S)
    local receipts = fake:outbound(Protocol.CHANNELS.SHOP)
    assert.are.equal(1, #receipts)
    assert.are.equal(player, receipts[1].player)
    local receipt = assert(Protocol.decode_payload(receipts[1].payload))
    assert.are.equal("reentrant-timeout", receipt.request_id)
    assert.are.equal(Protocol.REJECTION_REASONS.PURCHASE_TIMEOUT, receipt.reason)
    assert.is_false(receipt.ok)
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 4, {
      request_id = "reentrant-next", product = Protocol.UPGRADES.SPEED,
    }))
    assert.are.equal(2, #calls)
    assert.are.equal("ayx0SVBQdmOAyYV9", calls[2].raw_goods_id)
    fake.commodity_service:complete_purchase("ayx0SVBQdmOAyYV9", 1, player)
    assert.are.equal(2, #receipts)
    assert.are.equal("reentrant-next", assert(Protocol.decode_payload(receipts[2].payload)).request_id)
    assert.is_true(assert(Protocol.decode_payload(receipts[2].payload)).ok)
  end)

  it("迟到完成补入账且不影响当前不同商品订单", function()
    local account_store, player = spawn_waiting_player(0, 0)
    local commodity = fake.commodity_service
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 3, {
      request_id = "late-body", product = Protocol.UPGRADES.SNAKE_BODY,
    }))
    fake:advance_time(commodity.prompt_calls[1].show_time + 6)
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 4, {
      request_id = "active-speed", product = Protocol.UPGRADES.SPEED,
    }))
    commodity:complete_purchase("ayx0SFBQdmOAyYV8", 1, player)
    local record = account_store.data["acc-1"]
    assert.are.equal(1, record.permanent_levels.SNAKE_BODY)
    assert.is_true(record.processed_requests["late-body"].ok)
    local results = fake:outbound(Protocol.CHANNELS.SHOP)
    local receipt = assert(Protocol.decode_payload(results[#results].payload))
    assert.are.equal("late-body", receipt.request_id)
    assert.is_true(receipt.ok)
    assert.are.equal(2, #commodity.prompt_calls)
    commodity:complete_purchase("ayx0SVBQdmOAyYV9", 1, player)
    assert.are.equal(1, account_store.data["acc-1"].permanent_levels.SPEED)
  end)

  it("队列后续付款处理抛错进入复核并释放购买槽", function()
    local account_store, player = spawn_waiting_player(0, 0)
    local commodity = fake.commodity_service
    local function buy(seq, request_id, product)
      send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, seq, {
        request_id = request_id, product = product,
      }))
    end
    buy(3, "body-before-queue-fault", Protocol.UPGRADES.SNAKE_BODY)
    fake:advance_time(15.05)
    buy(4, "queued-fault", Protocol.UPGRADES.SPEED)
    assert.are.equal(2, #commodity.prompt_calls)
    local update_async = account_store.UpdateAsync
    account_store.UpdateAsync = function(store, key, transform)
      account_store.UpdateAsync = update_async
      commodity:complete_purchase("ayx0SVBQdmOAyYV9", 1, player)
      return update_async(store, key, transform)
    end
    local get_goods_info = commodity.GetGoodsInfo
    commodity.GetGoodsInfo = function(service, raw_goods_id)
      if raw_goods_id == "ayx0SVBQdmOAyYV9" then
        return setmetatable({}, { __index = function() error("queued goods fault") end })
      end
      return get_goods_info(service, raw_goods_id)
    end
    local ok, err = pcall(commodity.complete_purchase, commodity, "ayx0SFBQdmOAyYV8", 1, player)
    commodity.GetGoodsInfo = get_goods_info
    assert.is_true(ok, tostring(err))

    local errors = ServerApp.Host.get_account_errors().purchase
    assert.are.equal(1, #errors)
    assert.are.equal("process_purchase", errors[1].stage)
    assert.are.equal("queued-fault", errors[1].request_id)
    assert.are.equal("acc-1", errors[1].account_id)
    assert.are.equal(Protocol.UPGRADES.SPEED, errors[1].product)
    assert.matches("queued goods fault", errors[1].error, 1, true)
    assert.are.equal(0, account_store.data["acc-1"].permanent_levels.SPEED)
    assert.are.same({ "body-before-queue-fault" }, account_store.data["acc-1"].processed_request_order)
    commodity:complete_purchase("ayx0SVBQdmOAyYV9", 1, player)
    assert.are.equal(0, account_store.data["acc-1"].permanent_levels.SPEED)

    buy(5, "after-queue-fault", Protocol.UPGRADES.SIZE)
    assert.are.equal(3, #commodity.prompt_calls)
    commodity:complete_purchase("ayx0SlBQdmOAyYV+", 1, player)
    assert.are.equal(1, account_store.data["acc-1"].permanent_levels.SIZE)
    assert.are.same({ "body-before-queue-fault", "after-queue-fault" }, account_store.data["acc-1"].processed_request_order)
  end)

  it("迟到完成幂等去重同一请求只入账一次", function()
    local account_store, player = spawn_waiting_player(0, 0)
    local commodity = fake.commodity_service
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 3, {
      request_id = "late-duplicate", product = Protocol.UPGRADES.SNAKE_BODY,
    }))
    fake:advance_time(commodity.prompt_calls[1].show_time + 6)
    commodity:complete_purchase("ayx0SFBQdmOAyYV8", 1, player)
    local results = fake:outbound(Protocol.CHANNELS.SHOP)
    assert.are.equal(2, #results)
    local receipt = assert(Protocol.decode_payload(results[2].payload))
    assert.are.equal("late-duplicate", receipt.request_id)
    assert.is_true(receipt.ok)
    local writes = count_store_calls(account_store, "UpdateAsync", "acc-1")
    assert.is_true(writes > 0)
    commodity:complete_purchase("ayx0SFBQdmOAyYV8", 1, player)
    assert.are.equal(2, #fake:outbound(Protocol.CHANNELS.SHOP))
    assert.are.equal(writes, count_store_calls(account_store, "UpdateAsync", "acc-1"))
    assert.are.equal(1, account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    assert.are.same({ "late-duplicate" }, account_store.data["acc-1"].processed_request_order)
  end)

  it("先免费复活再付款永久强化仍可入账", function()
    local account_store, player = spawn_waiting_player(0, 0)
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 3, {
      request_id = "body-after-free", product = Protocol.UPGRADES.SNAKE_BODY,
    }))
    local remaining = latest_snapshot_for(fake, player).local_player.revive.remaining_ticks
    fake:advance_time(remaining * FIXED_STEP_S)
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 4, {
      request_id = "free-first", mode = Protocol.REVIVE_MODES.FREE,
    }))
    fake:advance_time(SNAPSHOT_STEP_S)
    assert.is_nil(latest_snapshot_for(fake, player).local_player.revive)
    fake.commodity_service:complete_purchase("ayx0SFBQdmOAyYV8", 1, player)
    fake.commodity_service:complete_purchase("ayx0SFBQdmOAyYV8", 1, player)
    fake:advance_time(SNAPSHOT_STEP_S)
    assert.are.equal(1, account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    assert.are.equal(1, latest_snapshot_for(fake, player).local_player.upgrades.SNAKE_BODY)
    assert.is_true(account_store.data["acc-1"].processed_requests["body-after-free"].ok)
  end)

  it("平台付款回调不复活已离开原等待态的玩家", function()
    local account_store, player = spawn_waiting_player(0, 0)
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 3, {
      request_id = "late-revive", mode = Protocol.REVIVE_MODES.KEEP_REVIVE,
    }))
    local remaining = latest_snapshot_for(fake, player).local_player.revive.remaining_ticks
    fake:advance_time(remaining * FIXED_STEP_S)
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 4, {
      request_id = "free-before-payment", mode = Protocol.REVIVE_MODES.FREE,
    }))
    fake:advance_time(SNAPSHOT_STEP_S)
    assert.is_nil(latest_snapshot_for(fake, player).local_player.revive)
    wait_until_revive_waiting(fake, player)
    fake.commodity_service:complete_purchase("ayx0WlBQdmOAyYWG", 1, player)
    fake:advance_time(SNAPSHOT_STEP_S)
    assert.is_not_nil(latest_snapshot_for(fake, player).local_player.revive)
    assert.are.equal(3, account_store.data["acc-1"].lifetime_revive_count)
    assert.is_true(has_purchase_error("post_charge_invalid", "late-revive"))
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 5, {
      request_id = "after-late-revive", product = Protocol.UPGRADES.SPEED,
    }))
    assert.are.equal(2, #fake.commodity_service.prompt_calls)
  end)

  it("先保级复活后迟到永久强化入账而减时卡进入复核", function()
    local account_store, player = spawn_waiting_player(0, 0)
    local commodity = fake.commodity_service
    local function buy(seq, id, product)
      send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, seq, {
        request_id = id, product = product,
      }))
    end
    buy(3, "keep-body", Protocol.UPGRADES.SNAKE_BODY)
    fake:advance_time(commodity.prompt_calls[1].show_time + 6)
    buy(4, "keep-card", Protocol.UPGRADES.REVIVE_TIME_CARD)
    fake:advance_time(commodity.prompt_calls[2].show_time + 6)
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 5, {
      request_id = "keep-first", mode = Protocol.REVIVE_MODES.KEEP_REVIVE,
    }))
    assert.are.equal(3, #commodity.prompt_calls)
    commodity:complete_purchase("ayx0WlBQdmOAyYWG", 1, player)
    commodity:complete_purchase("ayx0SFBQdmOAyYV8", 1, player)
    commodity:complete_purchase("ayx0SFBQdmOAyYV8", 1, player)
    commodity:complete_purchase("ayx0TFBQdmOAyYWA", 1, player)
    commodity:complete_purchase("ayx0TFBQdmOAyYWA", 1, player)
    fake:advance_time(SNAPSHOT_STEP_S)
    local record = account_store.data["acc-1"]
    assert.are.equal(1, record.permanent_levels.SNAKE_BODY)
    assert.are.equal(0, record.permanent_levels.REVIVE_TIME_CARD)
    assert.are.equal(3, record.lifetime_revive_count)
    assert.is_nil(latest_snapshot_for(fake, player).local_player.revive)
    local review_count = 0
    for _, entry in ipairs(ServerApp.Host.get_account_errors().purchase) do
      if entry.request_id == "keep-card" and entry.stage == "post_charge_invalid" then
        review_count = review_count + 1
        assert.are.equal("acc-1", entry.account_id)
        assert.are.equal("ayx0TFBQdmOAyYWA", entry.raw_goods_id)
        assert.are.equal(Protocol.REJECTION_REASONS.INVALID_STATE, entry.error)
      end
    end
    assert.are.equal(1, review_count)
    wait_until_revive_waiting(fake, player)
    buy(6, "after-card-review", Protocol.UPGRADES.MAGNET)
    assert.are.equal(4, #commodity.prompt_calls)
  end)

  it("同服离场重进释放槽位并接收旧商品迟到完成", function()
    local account_store, player = spawn_waiting_player(0, 0)
    local commodity = fake.commodity_service
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 3, {
      request_id = "before-leave", product = Protocol.UPGRADES.SNAKE_BODY,
    }))
    assert.are.equal(1, #commodity.prompt_calls)
    fake:remove_player(player)
    local rejoined = fake:make_player("acc-1")
    fake:set_player(rejoined)
    fake:add_player(rejoined)
    send_command_as(fake, rejoined, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "reenter-timeout",
    }))
    send_command_as(fake, rejoined, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
      request_id = "recolor-timeout", color_index = 3,
    }))
    wait_until_revive_waiting(fake, rejoined)
    send_command_as(fake, rejoined, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 3, {
      request_id = "after-rejoin", product = Protocol.UPGRADES.SPEED,
    }))
    assert.are.equal(2, #commodity.prompt_calls)
    commodity:complete_purchase("ayx0SFBQdmOAyYV8", 1, player)
    commodity:complete_purchase("ayx0SVBQdmOAyYV9", 1, rejoined)
    assert.are.equal(1, account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    assert.are.equal(1, account_store.data["acc-1"].permanent_levels.SPEED)
    local results = fake:outbound(Protocol.CHANNELS.SHOP)
    assert.are.equal(rejoined, results[#results - 1].player)
    assert.is_true(assert(Protocol.decode_payload(results[#results - 1].payload)).ok)
  end)

  it("平台预检阻止存活中付费复活与满级永久强化", function()
    local account_store, player = spawn_waiting_player(0, 0)
    account_store.data["acc-1"].permanent_levels.SNAKE_BODY = 20
    assert.is_true(ServerApp.Host.load_account(player))
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 3, {
      request_id = "platform-max-level", product = Protocol.UPGRADES.SNAKE_BODY,
    }))
    local shop_results = fake:outbound(Protocol.CHANNELS.SHOP)
    local max_level_result = assert(Protocol.decode_payload(shop_results[#shop_results].payload))
    assert.are.equal(Protocol.REJECTION_REASONS.MAX_LEVEL, max_level_result.reason)
    local remaining = latest_snapshot_for(fake, player).local_player.revive.remaining_ticks
    fake:advance_time(remaining * FIXED_STEP_S)
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 4, {
      request_id = "platform-free", mode = Protocol.REVIVE_MODES.FREE,
    }))
    fake:advance_time(SNAPSHOT_STEP_S)
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 5, {
      request_id = "platform-alive", mode = Protocol.REVIVE_MODES.KEEP_REVIVE,
    }))
    local revive_results = fake:outbound(Protocol.CHANNELS.REVIVE)
    local alive_result = assert(Protocol.decode_payload(revive_results[#revive_results].payload))
    assert.are.equal("platform-alive", alive_result.request_id)
    assert.are.equal(Protocol.REJECTION_REASONS.INVALID_STATE, alive_result.reason)
    assert.are.equal(0, #fake.commodity_service.prompt_calls)
  end)

  it("R2付费复活：乐园币平台付款后复活，档案重载后历史余额不变", function()
    local price = Config.REVIVE.PARADISE_COIN_REVIVE_PRICE
    local initial_coins = price + 40
    local initial_beans = 7
    local account_store, player = spawn_waiting_player(initial_beans, initial_coins)

    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 3, {
      request_id = "paradise-persist-1",
      mode = Protocol.REVIVE_MODES.PARADISE_COIN,
    }))
    fake.commodity_service:complete_purchase("ayx0W1BQdmOAyYWH", 1, player)
    fake:advance_time(FIXED_STEP_S)

    assert.are.equal(initial_coins, account_store.data["acc-1"].paradise_coins)
    assert.are.equal(initial_beans, account_store.data["acc-1"].gold_beans)
    assert.are.equal(3, account_store.data["acc-1"].lifetime_revive_count)
    assert.are.equal(3, fake:ordered_store("snake_revives").data["acc-1"])

    fake:advance_time(SNAPSHOT_STEP_S)
    local live = assert(latest_snapshot_for(fake, player))
    assert.are.equal(initial_coins, live.local_player.paradise_coins)
    assert.is_nil(live.local_player.revive)

    assert.is_true(ServerApp.Host.load_account(player))
    fake:advance_time(SNAPSHOT_STEP_S)
    local reloaded = assert(latest_snapshot_for(fake, player))
    assert.are.equal(initial_coins, reloaded.local_player.paradise_coins, "重载后历史乐园币不变")
    assert.are.equal(3, reloaded.local_player.lifetime_revive_count)
  end)

  it("R2付费复活：保级复活榜写后超时补写不重复计复活", function()
    local price = Config.REVIVE.KEEP_REVIVE_PRICE_GOLD_BEANS
    local initial_beans = price * 4
    local account_store, player = spawn_waiting_player(initial_beans, 100)

    account_store.update_failures = 3
    account_store.update_failures_after_write = 1
    send_command_as(fake, player, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 3, {
      request_id = "keep-persist-timeout-1",
      mode = Protocol.REVIVE_MODES.KEEP_REVIVE,
    }))
    fake.commodity_service:complete_purchase("ayx0WlBQdmOAyYWG", 1, player)
    fake:advance_time(FIXED_STEP_S)

    assert.are.equal(initial_beans, account_store.data["acc-1"].gold_beans, "第 4 次写入已落盘，历史金豆不变")
    assert.are.equal(3, account_store.data["acc-1"].lifetime_revive_count)

    assert.is_true(ServerApp.Host.retry_pending_leaderboards())
    assert.are.equal(initial_beans, account_store.data["acc-1"].gold_beans, "待决重试不更改历史金豆")
    assert.are.equal(3, account_store.data["acc-1"].lifetime_revive_count)
    assert.are.equal(3, fake:ordered_store("snake_revives").data["acc-1"])
  end)

  it("R4榜单昵称：在线玩家推送 player.Name，无名玩家不写 display_name，昵称按 UTF-8 与控制字符清洗", function()
    local revives_store = fake:ordered_store("snake_revives")
    assert.is_true(ServerApp.Host.mount())
    local player = { UserId = "uid-p1", Name = "一只小飘飘," }
    fake:set_player(player)
    assert.is_true(ServerApp.Host.load_account(player))
    local player_noname = { UserId = "uid-p2" }
    assert.is_true(ServerApp.Host.load_account(player_noname))

    local token1 = Kernel.AccountToken.encode("uid-p1")
    local token2 = Kernel.AccountToken.encode("uid-p2")
    revives_store.data[token1] = 7
    revives_store.data[token2] = 5
    revives_store.data["acc-offline"] = 3

    local ok, message, err = ServerApp.Host.refresh_leaderboard(Protocol.LEADERBOARD_BOARDS.REVIVES)
    assert.is_true(ok, tostring(err))
    assert.is_not_nil(message)
    local entry1 = find_entry(message.entries, token1)
    assert.is_not_nil(entry1)
    assert.are.equal("一只小飘飘,", entry1.display_name, "在线玩家条目应携带可读昵称 display_name")
    assert.is_nil(find_entry(message.entries, token2).display_name, "无 Name 的在线玩家不强写无效昵称")
    assert.is_nil(find_entry(message.entries, "acc-offline").display_name, "未知离线键不伪造昵称")

    local outbound = fake:outbound(Protocol.CHANNELS.LEADERBOARD)
    assert.is_true(#outbound >= 1)
    local decoded = assert(Protocol.decode(outbound[#outbound].payload))
    assert.are.equal("一只小飘飘,", find_entry(decoded.entries, token1).display_name, "display_name 须通过协议编解码保留")

    player.Name = string.rep("飘", 30)
    assert.is_true(ServerApp.Host.refresh_leaderboard(Protocol.LEADERBOARD_BOARDS.REVIVES))
    local _, long_message = ServerApp.Host.refresh_leaderboard(Protocol.LEADERBOARD_BOARDS.REVIVES)
    local long_name = find_entry(long_message.entries, token1).display_name
    assert.are.equal(string.rep("飘", 21), long_name, "90 字节昵称须按 UTF-8 字符边界截断到不超过 64 字节")
    assert.is_true(#long_name <= 64)

    player.Name = "小\n飘\t蛋"
    local _, clean_message = ServerApp.Host.refresh_leaderboard(Protocol.LEADERBOARD_BOARDS.REVIVES)
    assert.are.equal("小飘蛋", find_entry(clean_message.entries, token1).display_name, "换行与控制字符须剔除以防破坏行布局")

    player.Name = "\n\t  "
    local _, blank_message = ServerApp.Host.refresh_leaderboard(Protocol.LEADERBOARD_BOARDS.REVIVES)
    assert.is_nil(find_entry(blank_message.entries, token1).display_name, "清洗后为空则省略 display_name 由客户端回退")
  end)

end)
