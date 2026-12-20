local FakeHost = require("tests.support.fake_host")
local Kernel = require("common.kernel.api")
local Protocol = require("common.protocol.api").Protocol
local ServerApp = require("server.app.api")

local Config = Kernel.Config
local FIXED_STEP_S = 1 / Config.TICK_RATE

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
    fake:advance_time(FIXED_STEP_S)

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
    for _ = 1, max_wait_ticks do
      fake:advance_time(FIXED_STEP_S)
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
    for _ = 1, max_wait_ticks do
      fake:advance_time(FIXED_STEP_S)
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
    for _ = 1, max_wait_ticks do
      fake:advance_time(FIXED_STEP_S)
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
end)
