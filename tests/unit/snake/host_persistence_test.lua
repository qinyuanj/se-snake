local FakeHost = require("tests.support.fake_host")
local Kernel = require("common.kernel.api")
local Protocol = require("common.protocol.api").Protocol
local ServerApp = require("server.app.api")

local Config = Kernel.Config
local FIXED_STEP_S = 1 / Config.TICK_RATE
local SNAPSHOT_STEP_S = FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS

local function send_command(fake, message)
  local wire = assert(Protocol.encode(message))
  fake:remote(Protocol.CHANNELS.COMMAND):FireServer(wire)
end

local function make_account_record(gold_beans, paradise_coins, levels, revives, kills)
  return {
    schema_version = ServerApp.Persistence.SCHEMA_VERSION,
    gold_beans = gold_beans or 0,
    paradise_coins = paradise_coins or 0,
    lifetime_kill_count = kills or 0,
    lifetime_revive_count = revives or 0,
    permanent_levels = levels or {
      SNAKE_BODY = 0,
      SPEED = 0,
      SIZE = 0,
      MAGNET = 0,
      REVIVE_TIME_CARD = 0,
    },
  }
end

describe("server.app Host 持久化与商业化集成", function()
  local fake

  before_each(function()
    fake = FakeHost.new()
    fake:install()
  end)

  after_each(function()
    ServerApp.Host.dispose()
    fake:uninstall()
  end)

  it("mount/dispose 幂等管理 GoodsPurchaseCompleted 订阅且不依赖独立 OrderedDataStoreService", function()
    assert.is_nil(fake.game:GetService("OrderedDataStoreService"))
    assert.is_true(ServerApp.Host.mount())
    assert.is_true(ServerApp.Host.mount())
    assert.are.equal(1, fake.commodity_service.GoodsPurchaseCompleted:listener_count())
    assert.are.equal(1, fake.heartbeat:listener_count())
    assert.are.equal(1, fake:remote(Protocol.CHANNELS.COMMAND).OnServerEvent:listener_count())

    assert.is_true(ServerApp.Host.dispose())
    assert.is_true(ServerApp.Host.dispose())
    assert.are.equal(0, fake.commodity_service.GoodsPurchaseCompleted:listener_count())
    assert.are.equal(0, fake.heartbeat:listener_count())
    assert.are.equal(0, fake:remote(Protocol.CHANNELS.COMMAND).OnServerEvent:listener_count())
  end)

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

    -- 推进直至撞墙阵亡进入复活等待态（含 3 秒出生保护）。
    local max_wait_ticks = math.ceil((Config.ARENA.WIDTH_M / Config.MOVEMENT.BASE_SPEED_MPS + 10) * Config.TICK_RATE)
    local max_wait_rounds = math.ceil(max_wait_ticks / Protocol.SNAPSHOT.INTERVAL_TICKS)
    for _ = 1, max_wait_rounds do
      fake:advance_time(SNAPSHOT_STEP_S)
      local out = fake:outbound(Protocol.CHANNELS.SNAPSHOT)
      local snap = assert(Protocol.decode(out[#out].payload))
      if #snap.revive_waiting == 1 then
        break
      end
    end
    local snapshots = fake:outbound(Protocol.CHANNELS.SNAPSHOT)
    local dead_snap = assert(Protocol.decode(snapshots[#snapshots].payload))
    assert.are.equal(1, #dead_snap.revive_waiting)

    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 4, {
      request_id = "host-buy-1",
      product = Protocol.UPGRADES.SNAKE_BODY,
    }))
    assert.are.equal(1, #fake.commodity_service.prompt_calls)
    assert.are.equal("snake_body", fake.commodity_service.prompt_calls[1].raw_goods_id)
    assert.are.equal(1, #receipts)

    fake.commodity_service:complete_purchase("snake_body", 1, player)
    assert.are.equal(2, #receipts)
    assert.are.equal(Protocol.MESSAGE_TYPES.PURCHASE_RESULT, receipts[2].type)
    assert.are.equal(Protocol.CHANNELS.SHOP, receipts[2].channel)
    assert.is_true(receipts[2].ok)
    assert.are.equal(2, receipts[2].level)
    assert.are.equal(body_price, receipts[2].balance)
    assert.are.equal(2, account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    assert.are.equal(body_price, account_store.data["acc-1"].gold_beans)

    -- 重复 request_id 幂等，不重复弹面板、不重复扣费、不重复回执。
    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 5, {
      request_id = "host-buy-1",
      product = Protocol.UPGRADES.SNAKE_BODY,
    }))
    assert.are.equal(1, #fake.commodity_service.prompt_calls)
    assert.are.equal(2, #receipts)
  end)

  it("加载失败阻止写回并保留重试入口，持久化失败经 retry_pending_purchase 补完", function()
    local body_price = Config.PERMANENT_UPGRADES.SNAKE_BODY.PRICE_GOLD_BEANS
    local account_store = fake:account_store()
    account_store.data["acc-1"] = make_account_record(body_price * 2, 100, {
      SNAKE_BODY = 0,
      SPEED = 0,
      SIZE = 0,
      MAGNET = 0,
      REVIVE_TIME_CARD = 0,
    }, 0, 0)
    account_store.get_failures = 10

    local receipts = {}
    fake:remote(Protocol.CHANNELS.SHOP).OnClientEvent:Connect(function(wire)
      receipts[#receipts + 1] = assert(Protocol.decode(wire))
    end)

    assert.is_true(ServerApp.Host.mount())
    local player = { UserId = "acc-1" }
    fake:set_player(player)

    local load_ok = ServerApp.Host.load_account(player)
    assert.is_false(load_ok)
    assert.are.equal("load_failed", ServerApp.Host.get_account_status("acc-1"))
    assert.is_true(#ServerApp.Host.get_account_errors().persistence >= 1)

    account_store.get_failures = 0
    assert.is_true(ServerApp.Host.load_account(player))
    assert.are.equal("loaded", ServerApp.Host.get_account_status("acc-1"))

    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "retry-enter-1",
    }))
    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
      request_id = "retry-color-1",
      color_index = 3,
    }))
    local max_wait_ticks = math.ceil((Config.ARENA.WIDTH_M / Config.MOVEMENT.BASE_SPEED_MPS + 10) * Config.TICK_RATE)
    local max_wait_rounds = math.ceil(max_wait_ticks / Protocol.SNAPSHOT.INTERVAL_TICKS)
    for _ = 1, max_wait_rounds do
      fake:advance_time(SNAPSHOT_STEP_S)
      local out = fake:outbound(Protocol.CHANNELS.SNAPSHOT)
      local snap = assert(Protocol.decode(out[#out].payload))
      if #snap.revive_waiting == 1 then
        break
      end
    end

    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 3, {
      request_id = "retry-buy-1",
      product = Protocol.UPGRADES.SNAKE_BODY,
    }))
    account_store.update_failures = 10
    fake.commodity_service:complete_purchase("snake_body", 1, player)
    assert.are.equal(0, #receipts)
    assert.are.equal(0, account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    assert.is_true(#ServerApp.Host.get_account_errors().purchase >= 1)

    account_store.update_failures = 0
    assert.is_true(ServerApp.Host.retry_pending_purchase("acc-1"))
    assert.are.equal(1, #receipts)
    assert.is_true(receipts[1].ok)
    assert.are.equal(1, account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    assert.are.equal(body_price, account_store.data["acc-1"].gold_beans)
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
    local max_wait_ticks = math.ceil((Config.ARENA.WIDTH_M / Config.MOVEMENT.BASE_SPEED_MPS + 10) * Config.TICK_RATE)
    local max_wait_rounds = math.ceil(max_wait_ticks / Protocol.SNAPSHOT.INTERVAL_TICKS)
    for _ = 1, max_wait_rounds do
      fake:advance_time(SNAPSHOT_STEP_S)
      local out = fake:outbound(Protocol.CHANNELS.SNAPSHOT)
      local snap = assert(Protocol.decode(out[#out].payload))
      if #snap.revive_waiting == 1 then
        break
      end
    end

    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 3, {
      request_id = "rev-paradise-1",
      mode = Protocol.REVIVE_MODES.PARADISE_COIN,
    }))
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
    local max_wait_ticks = math.ceil(
      (Config.ARENA.WIDTH_M / Config.MOVEMENT.BASE_SPEED_MPS + 10) * Config.TICK_RATE
    )
    local max_wait_rounds = math.ceil(max_wait_ticks / Protocol.SNAPSHOT.INTERVAL_TICKS)
    for _ = 1, max_wait_rounds do
      fake:advance_time(SNAPSHOT_STEP_S)
      local out = fake:outbound(Protocol.CHANNELS.SNAPSHOT)
      local snap = assert(Protocol.decode(out[#out].payload))
      if #snap.revive_waiting == 1 then
        break
      end
    end

    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 3, {
      request_id = "lb-revive-1",
      mode = Protocol.REVIVE_MODES.PARADISE_COIN,
    }))
    fake:advance_time(FIXED_STEP_S)
    assert.are.equal(3, account_store.data["acc-1"].lifetime_revive_count)
    assert.are.equal(3, revives_store.data["acc-1"])

    revives_store.data["acc-m"] = 5
    revives_store.data["acc-z"] = 3
    revives_store.data["acc-a"] = 3
    local refresh_ok, refresh_message, refresh_err = ServerApp.Host.refresh_leaderboard(
      Protocol.LEADERBOARD_BOARDS.REVIVES
    )
    assert.is_true(refresh_ok, tostring(refresh_err))
    assert.are.equal(1, #messages)
    assert.are.same(refresh_message, messages[1])
    assert.are.equal(Protocol.MESSAGE_TYPES.LEADERBOARD, messages[1].type)
    assert.are.equal(Protocol.CHANNELS.LEADERBOARD, messages[1].channel)
    assert.are.equal(Protocol.LEADERBOARD_BOARDS.REVIVES, messages[1].board)
    assert.are.equal(1, messages[1].data_version)
    assert.are.same({
      { rank = 1, account_id = "acc-m", value = 5 },
      { rank = 2, account_id = "acc-1", value = 3 },
      { rank = 3, account_id = "acc-a", value = 3 },
      { rank = 4, account_id = "acc-z", value = 3 },
    }, messages[1].entries)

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
    local max_wait_ticks = math.ceil(
      (Config.ARENA.WIDTH_M / Config.MOVEMENT.BASE_SPEED_MPS + 10) * Config.TICK_RATE
    )
    local max_wait_rounds = math.ceil(max_wait_ticks / Protocol.SNAPSHOT.INTERVAL_TICKS)
    for _ = 1, max_wait_rounds do
      fake:advance_time(SNAPSHOT_STEP_S)
      local out = fake:outbound(Protocol.CHANNELS.SNAPSHOT)
      local snap = assert(Protocol.decode(out[#out].payload))
      if #snap.revive_waiting == 1 then
        break
      end
    end

    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 3, {
      request_id = "retry-lb-revive-1",
      mode = Protocol.REVIVE_MODES.PARADISE_COIN,
    }))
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
end)
