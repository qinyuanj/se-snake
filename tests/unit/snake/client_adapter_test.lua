local FakeHost = require("tests.support.fake_host")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Spoke = require("common.packages.spoke.api")
local ClientApp = require("client.gate.api")
local ServerApp = require("server.gate.api")

local FIXED_STEP_S = 1 / Kernel.Config.TICK_RATE

local function player_count(snapshot)
  local count = 0
  for i = 1, #snapshot.snakes do
    if snapshot.snakes[i].kind == Protocol.ENTITY_KINDS.PLAYER then
      count = count + 1
    end
  end
  return count
end
local SERVER_TO_CLIENT_CHANNELS = {
  Protocol.CHANNELS.SNAPSHOT,
  Protocol.CHANNELS.EVENT,
  Protocol.CHANNELS.REVIVE,
  Protocol.CHANNELS.SHOP,
  Protocol.CHANNELS.LEADERBOARD,
}

local function snapshot_message(seq, tick)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.SNAPSHOT, seq, {
    tick = tick,
    snakes = {},
    pickups = {},
    placed = {},
    projectiles = {},
    effects = {},
  })
end

local function event_message(seq)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.EVENT, seq, {
    events = {
      { event_type = Protocol.EVENT_TYPES.GM_INJECT, tick = 1, action = "inspect" },
    },
  })
end

local function enter_room_message(seq, request_id)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, seq, {
    request_id = request_id,
  })
end

local function select_color_message(seq, request_id, color_index)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, seq, {
    request_id = request_id,
    color_index = color_index,
  })
end

local function build_initial_shop()
  local upgrades = Kernel.Config.PERMANENT_UPGRADES
  local shop = {}
  for product, spec in pairs(upgrades) do
    shop[product] = {
      level = 0,
      max_level = spec.MAX_LEVELS,
      price_gold_beans = spec.PRICE_GOLD_BEANS,
      at_max_level = false,
    }
  end
  return shop
end

local function install_fake_ui(fake, account_id, resolution)
  local root = { kind = "EUIRootNode" }
  local nodes_by_name = {}
  fake.services.Players = {
    LocalPlayer = {
      UserId = account_id,
      PlayerGui = {
        EuiManager = {
          GetRootNode = function() return root end,
          GetDeviceResolution = function() return resolution end,
        },
      },
    },
  }
  local prev_world = _G.World
  local prev_vector2 = _G.Vector2
  _G.World = {
    CreateUnit = function(_, unit_type, values)
      local click_handlers = {}
      local node = {
        unit_type = unit_type,
        Name = values.Name,
        Parent = values.Parent,
        Text = values.Text,
        Visible = values.Visible,
        Position = values.Position,
        Size = values.Size,
        OnClicked = {
          Connect = function(_, callback)
            click_handlers[#click_handlers + 1] = callback
            return { Disconnect = function() end }
          end,
        },
        OnValueChanged = { Connect = function() return { Disconnect = function() end } end },
        RemoveFromParent = function() end,
        Destroy = function() end,
        fire_click = function()
          for i = 1, #click_handlers do
            click_handlers[i]()
          end
        end,
      }
      if values.Name ~= nil then
        nodes_by_name[values.Name] = node
      end
      return node
    end,
  }
  _G.Vector2 = { New = function(x, y) return { x = x, y = y } end }
  return nodes_by_name, function()
    _G.World = prev_world
    _G.Vector2 = prev_vector2
  end
end

describe("client.gate Bootstrap 消息通道", function()
  local fake

  before_each(function()
    fake = FakeHost.new()
    fake:install()
  end)

  after_each(function()
    ServerApp.Host.dispose()
    ClientApp.Bootstrap.dispose()
    fake:uninstall()
  end)

  it("init 与 dispose 幂等并释放全部网络订阅与监听器", function()
    local received = {}
    local handle = ClientApp.Bootstrap.on_message(function(message)
      received[#received + 1] = message
    end)

    local ok, err = ClientApp.Bootstrap.send(enter_room_message(1, "before-init"))
    assert.is_false(ok)
    assert.are.equal("not_initialized", err)

    assert.is_true(ClientApp.Bootstrap.init())
    assert.is_true(ClientApp.Bootstrap.init())
    for _, channel in ipairs(SERVER_TO_CLIENT_CHANNELS) do
      assert.are.equal(1, fake:remote(channel).OnClientEvent:listener_count(), channel)
    end
    assert.are.equal(0, fake:remote(Protocol.CHANNELS.COMMAND).OnClientEvent:listener_count())

    local wire = assert(Protocol.encode(snapshot_message(1, 3)))
    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(wire)
    assert.are.equal(1, #received)
    assert.are.equal(3, received[1].tick)

    assert.is_true(ClientApp.Bootstrap.dispose())
    assert.is_true(ClientApp.Bootstrap.dispose())
    for _, channel in ipairs(SERVER_TO_CLIENT_CHANNELS) do
      assert.are.equal(0, fake:remote(channel).OnClientEvent:listener_count(), channel)
    end
    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(wire)
    assert.are.equal(1, #received)
    handle:dispose()

    assert.is_true(ClientApp.Bootstrap.init())
    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(wire)
    assert.are.equal(1, #received)
    local fresh = {}
    ClientApp.Bootstrap.on_message(function(message)
      fresh[#fresh + 1] = message
    end)
    local next_wire = assert(Protocol.encode(snapshot_message(2, 4)))
    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(next_wire)
    assert.are.equal(1, #fresh)
    assert.are.equal(4, fresh[1].tick)
  end)

  it("消息通道仅分发当前版本的合法协议消息并隔离坏负载", function()
    assert.is_true(ClientApp.Bootstrap.init())
    local messages = {}
    ClientApp.Bootstrap.on_message(function(message)
      messages[#messages + 1] = message
    end)
    local after_error = 0
    ClientApp.Bootstrap.on_message(function()
      error("listener boom")
    end)
    ClientApp.Bootstrap.on_message(function()
      after_error = after_error + 1
    end)

    local snapshot_wire = assert(Protocol.encode(snapshot_message(1, 5)))
    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(snapshot_wire)
    assert.are.equal(1, #messages)
    assert.are.equal(5, messages[1].tick)
    assert.are.equal(1, after_error)

    local event_wire = assert(Protocol.encode(event_message(2)))
    fake:remote(Protocol.CHANNELS.EVENT):FireAllClients(event_wire)
    assert.are.equal(2, #messages)
    assert.are.equal(Protocol.MESSAGE_TYPES.EVENT, messages[2].type)

    local mismatched_wire = assert(snapshot_wire:gsub('"version":3', '"version":2', 1))
    assert.are_not.equal(snapshot_wire, mismatched_wire)
    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(mismatched_wire)
    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients("not-json")
    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients({ version = Protocol.VERSION + 1 })
    fake:remote(Protocol.CHANNELS.EVENT):FireAllClients(snapshot_wire)
    assert.are.equal(2, #messages)
    assert.are.equal(2, after_error)
  end)

  it("Bootstrap.send 仅编码并发送当前协议的指令消息", function()
    assert.is_true(ClientApp.Bootstrap.init())
    local sent = {}
    fake:remote(Protocol.CHANNELS.COMMAND).OnServerEvent:Connect(function(player, wire)
      sent[#sent + 1] = {
        player = player,
        message = assert(Protocol.decode(wire)),
      }
    end)

    assert.is_true(ClientApp.Bootstrap.send(enter_room_message(1, "enter-1")))
    assert.are.equal(1, #sent)
    assert.are.equal(fake.local_player, sent[1].player)
    assert.are.equal(Protocol.MESSAGE_TYPES.ENTER_ROOM, sent[1].message.type)
    assert.are.equal(1, sent[1].message.seq)

    local ok, err = ClientApp.Bootstrap.send("not-a-message")
    assert.is_false(ok)
    assert.are.equal(Protocol.ERRORS.INVALID_PAYLOAD, err)

    local mismatched = enter_room_message(2, "enter-version")
    mismatched.version = Protocol.VERSION + 1
    ok, err = ClientApp.Bootstrap.send(mismatched)
    assert.is_false(ok)
    assert.are.equal(Protocol.ERRORS.VERSION_MISMATCH, err)

    ok, err = ClientApp.Bootstrap.send(snapshot_message(3, 0))
    assert.is_false(ok)
    assert.are.equal(Protocol.ERRORS.CHANNEL_MISMATCH, err)
    assert.are.equal(1, #sent)

    assert.is_true(ClientApp.Bootstrap.dispose())
    ok, err = ClientApp.Bootstrap.send(enter_room_message(4, "after-dispose"))
    assert.is_false(ok)
    assert.are.equal("not_initialized", err)
  end)

  it("初始帧订阅失败后按接入顺序逆序释放远端和连接", function()
    local acquired, released = {}, {}
    local new_remote = fake.RemoteEvent.New
    fake.RemoteEvent.New = function(name)
      local remote = new_remote(name)
      acquired[#acquired + 1] = name
      remote.Destroy = function()
        released[#released + 1] = name
      end
      local signal = remote.OnClientEvent
      local connect = signal.Connect
      signal.Connect = function(self, callback)
        local connection = connect(self, callback)
        local disconnect = connection.Disconnect
        acquired[#acquired + 1] = name .. "订阅"
        connection.Disconnect = function(owner)
          released[#released + 1] = name .. "订阅"
          disconnect(owner)
        end
        return connection
      end
      return remote
    end
    local connect_frame = fake.frame_update.Connect
    fake.frame_update.Connect = function()
      error("帧订阅失败")
    end

    local ok, err = ClientApp.Bootstrap.init()
    assert.is_false(ok)
    assert.are.equal("frame_update_unavailable", err)
    assert.is_nil(ClientApp.Bootstrap.view())
    assert.are.equal(1 + 2 * #SERVER_TO_CLIENT_CHANNELS, #acquired)
    assert.are.equal(#acquired, #released)
    for index, resource in ipairs(acquired) do
      assert.are.equal(resource, released[#released + 1 - index])
    end
    for _, channel in ipairs(SERVER_TO_CLIENT_CHANNELS) do
      assert.are.equal(0, fake:remote(channel).OnClientEvent:listener_count())
    end

    fake.RemoteEvent.New = new_remote
    fake.frame_update.Connect = connect_frame
    assert.is_true(ClientApp.Bootstrap.init())
    assert.are.equal(1, fake.frame_update:listener_count())
  end)

  it("旧快照被门禁丢弃且低序号事件榜单和回执仍按到达顺序分发", function()
    assert.is_true(ClientApp.Bootstrap.init())
    local received = {}
    ClientApp.Bootstrap.on_message(function(message)
      received[#received + 1] = message.type
    end)
    local function fire(message)
      fake:remote(message.channel).OnClientEvent:Fire(assert(Protocol.encode(message)))
    end

    local types = Protocol.MESSAGE_TYPES
    fire(snapshot_message(12, 120))
    fire(snapshot_message(11, 121))
    fire(event_message(1))
    fire(Protocol.new_message(types.LEADERBOARD, 1, {
      board = Protocol.LEADERBOARD_BOARDS.KILLS,
      data_version = 1,
      entries = {},
    }))
    fire(Protocol.new_message(types.PURCHASE_RESULT, 1, {
      request_id = "buy-1",
      entity_id = 7,
      account_id = "acc-1",
      product = Protocol.UPGRADES.REVIVE_TIME_CARD,
      ok = true,
      level = 1,
      max_level = 12,
      cost = 5,
      currency = Protocol.CURRENCIES.GOLD_BEANS,
      balance = 15,
      revive_remaining_ticks = 30,
    }))
    fire(Protocol.new_message(types.REVIVE_RESULT, 1, {
      request_id = "revive-1",
      entity_id = 7,
      account_id = "acc-1",
      mode = Protocol.REVIVE_MODES.KEEP_REVIVE,
      ok = true,
    }))

    assert.are.same({ types.SNAPSHOT, types.EVENT, types.LEADERBOARD, types.PURCHASE_RESULT, types.REVIVE_RESULT }, received)
    assert.are.equal(120, ClientApp.Bootstrap.view().latest_tick)
  end)

  it("帧末按序消费固定批次且故障监听器不会中断下一帧消息", function()
    assert.is_true(ClientApp.Bootstrap.init({ auto_mount = true }))
    local trace = {}
    local snapshot = fake:remote(Protocol.CHANNELS.SNAPSHOT).OnClientEvent
    local event = fake:remote(Protocol.CHANNELS.EVENT).OnClientEvent
    local snapshot_wire = assert(Protocol.encode(snapshot_message(1, 30)))
    local event_wire = assert(Protocol.encode(event_message(1)))
    ClientApp.Bootstrap.on_message(function(message)
      if message.type == Protocol.MESSAGE_TYPES.SNAPSHOT then
        trace[#trace + 1] = "快照开始"
        event:Fire(event_wire)
        fake:advance_frame(1 / 60)
        trace[#trace + 1] = "快照结束"
        error("监听器故障")
      end
      trace[#trace + 1] = "事件"
    end)
    fake:remote(Protocol.CHANNELS.COMMAND).OnServerEvent:Connect(function()
      trace[#trace + 1] = "进房开始"
      snapshot:Fire(snapshot_wire)
      trace[#trace + 1] = "进房结束"
    end)

    fake:advance_frame(1)
    assert.are.same({ "进房开始", "进房结束", "快照开始", "快照结束" }, trace)
    fake:advance_frame(1 / 60)
    assert.are.same({ "进房开始", "进房结束", "快照开始", "快照结束", "事件" }, trace)
  end)

  it("只读投影先于监听通知更新，同消息多监听保持 Spoke.batch 批处理且拒绝重复快照", function()
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1" }))

    local first_state = Spoke.State.new(0)
    local second_state = Spoke.State.new(0)
    local effect_runs = 0
    local observed_pairs = {}
    local BatchProbe = Spoke.Epoch.extend("BatchProbe", {
      init = function(_, builder)
        builder:call(Spoke.Effect.new("probe_pair", function(effect)
          effect_runs = effect_runs + 1
          observed_pairs[#observed_pairs + 1] = { effect:d(first_state), effect:d(second_state) }
        end))
      end,
    })
    local probe_tree = Spoke.SpokeTree.spawn(BatchProbe.new())

    local observed_ticks = {}
    ClientApp.Bootstrap.on_message(function(message)
      observed_ticks[#observed_ticks + 1] = ClientApp.Bootstrap.view().latest_tick
      first_state:set(message.seq)
    end)
    ClientApp.Bootstrap.on_message(function(message)
      observed_ticks[#observed_ticks + 1] = ClientApp.Bootstrap.view().latest_tick
      second_state:set(message.seq * 10)
    end)

    assert.are.equal(1, effect_runs)

    local snapshot_remote = fake:remote(Protocol.CHANNELS.SNAPSHOT).OnClientEvent
    snapshot_remote:Fire(assert(Protocol.encode(snapshot_message(10, 300))))
    assert.are.same({ 300, 300 }, observed_ticks, "监听器触发时只读投影应已更新为最新拍号")
    assert.are.equal(2, effect_runs, "同一消息的多个监听器应在同一 Spoke.batch 批处理内合并刷新一次")
    assert.are.same({ 10, 100 }, observed_pairs[2])

    -- 相同 seq 的重复快照必须被拒绝：既不更新投影也不通知监听器。
    snapshot_remote:Fire(assert(Protocol.encode(snapshot_message(10, 330))))
    assert.are.equal(300, ClientApp.Bootstrap.view().latest_tick)
    assert.are.same({ 300, 300 }, observed_ticks)
    assert.are.equal(2, effect_runs)

    probe_tree:dispose()
  end)

  it("回执合并组先更新面板再通知监听，监听内重入消息延后至下一轮且销毁后零分发", function()
    local nodes_by_name, restore_ui = install_fake_ui(fake, "acc-1", { x = 1280, y = 720 })
    local time_card_spec = Kernel.Config.PERMANENT_UPGRADES.REVIVE_TIME_CARD
    local initial_gold_beans = 20

    local ok, err = pcall(function()
      assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1" }))
      local panel = assert(ClientApp.Bootstrap.create_revive_panel())

      local sent_requests = {}
      fake:remote(Protocol.CHANNELS.COMMAND).OnServerEvent:Connect(function(_, payload)
        sent_requests[#sent_requests + 1] = assert(Protocol.decode(payload))
      end)

      local waiting_snapshot = Protocol.new_message(Protocol.MESSAGE_TYPES.SNAPSHOT, 1, {
        tick = 100,
        snakes = {},
        pickups = {},
        placed = {},
        projectiles = {},
        effects = {},
        local_player = {
          entity_id = 7,
          account_id = "acc-1",
          gold_beans = initial_gold_beans,
          paradise_coins = 100,
          lifetime_revive_count = 0,
          session_revive_count = 0,
          upgrades = { SNAKE_BODY = 0, SPEED = 0, SIZE = 0, MAGNET = 0, REVIVE_TIME_CARD = 0 },
          shop = build_initial_shop(),
          revive = {
            death_x_m = 0,
            death_y_m = 0,
            remaining_ticks = 180,
            total_ticks = 240,
            available_modes = {
              Protocol.REVIVE_MODES.FREE,
              Protocol.REVIVE_MODES.PARADISE_COIN,
              Protocol.REVIVE_MODES.KEEP_REVIVE,
            },
          },
        },
      })
      fake:remote(Protocol.CHANNELS.SNAPSHOT).OnClientEvent:Fire(assert(Protocol.encode(waiting_snapshot)))
      panel:Update(ClientApp.Bootstrap.view())
      assert.is_true(panel:view().visible)
      assert.are.equal("6.0s", panel:view().countdown_text)

      assert(nodes_by_name.revive_shop_REVIVE_TIME_CARD_button).fire_click()
      assert(nodes_by_name.revive_mode_keep_revive_button).fire_click()
      assert.are.equal(2, #sent_requests)
      local buy_req = sent_requests[1]
      local revive_req = sent_requests[2]
      assert.are.equal(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, buy_req.type)
      assert.are.equal(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, revive_req.type)

      local shop_wire = assert(Protocol.encode(Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_RESULT, 1, {
        request_id = buy_req.request_id,
        entity_id = 7,
        account_id = "acc-1",
        product = Protocol.UPGRADES.REVIVE_TIME_CARD,
        ok = true,
        level = 1,
        max_level = time_card_spec.MAX_LEVELS,
        cost = time_card_spec.PRICE_GOLD_BEANS,
        currency = Protocol.CURRENCIES.GOLD_BEANS,
        balance = initial_gold_beans - time_card_spec.PRICE_GOLD_BEANS,
        revive_remaining_ticks = 30,
      })))
      local revive_wire = assert(Protocol.encode(Protocol.new_message(Protocol.MESSAGE_TYPES.REVIVE_RESULT, 1, {
        request_id = revive_req.request_id,
        entity_id = 7,
        account_id = "acc-1",
        mode = Protocol.REVIVE_MODES.KEEP_REVIVE,
        ok = true,
      })))

      local trace = {}
      local revive_remote = fake:remote(Protocol.CHANNELS.REVIVE).OnClientEvent
      ClientApp.Bootstrap.on_message(function(message)
        if message.type == Protocol.MESSAGE_TYPES.PURCHASE_RESULT then
          trace[#trace + 1] = "监听1:商店:" .. panel:view().countdown_text
          -- 在商店回执监听内重入复活回执，应排入队列延后至下一轮消费，不得打断当前监听序列。
          revive_remote:Fire(revive_wire)
        elseif message.type == Protocol.MESSAGE_TYPES.REVIVE_RESULT then
          trace[#trace + 1] = "监听1:复活:" .. tostring(panel:view().visible)
        end
      end)
      ClientApp.Bootstrap.on_message(function(message)
        if message.type == Protocol.MESSAGE_TYPES.PURCHASE_RESULT then
          trace[#trace + 1] = "监听2:商店:" .. tostring(panel:view().visible)
        elseif message.type == Protocol.MESSAGE_TYPES.REVIVE_RESULT then
          trace[#trace + 1] = "监听2:复活:" .. tostring(panel:view().visible)
        end
      end)

      fake:remote(Protocol.CHANNELS.SHOP).OnClientEvent:Fire(shop_wire)
      assert.are.same({ "监听1:商店:1.0s", "监听2:商店:true" }, trace)
      assert.is_true(panel:view().visible, "重入的复活回执在当前轮不应插队执行")

      fake:advance_frame(1 / 60)
      assert.are.same({ "监听1:商店:1.0s", "监听2:商店:true", "监听1:复活:false", "监听2:复活:false" }, trace)
      assert.is_false(panel:view().visible)

      assert.is_true(ClientApp.Bootstrap.dispose())
      fake:remote(Protocol.CHANNELS.SHOP).OnClientEvent:Fire(shop_wire)
      revive_remote:Fire(revive_wire)
      fake:remote(Protocol.CHANNELS.EVENT).OnClientEvent:Fire(assert(Protocol.encode(event_message(2))))
      assert.are.equal(4, #trace, "销毁后各下行通道均不得继续分发")
    end)

    restore_ui()
    assert.is_true(ok, err)
  end)

  it("零脏帧稳态堆增长不超过半 KB", function()
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1" }))
    local delta_seconds = 1 / 60
    for _ = 1, 300 do
      fake:advance_frame(delta_seconds)
    end
    collectgarbage("collect")
    collectgarbage("stop")
    local before_kb = collectgarbage("count")
    for _ = 1, 1000 do
      fake:advance_frame(delta_seconds)
    end
    local growth_kb = collectgarbage("count") - before_kb
    collectgarbage("restart")
    assert.is_true(growth_kb <= 0.5, string.format("1000 帧新增堆 %.3f KB", growth_kb))
  end)
end)

describe("双端宿主适配经 FakeHost 的最小链路", function()
  local fake

  before_each(function()
    fake = FakeHost.new()
    fake:install()
  end)

  after_each(function()
    ServerApp.Host.dispose()
    ClientApp.Bootstrap.dispose()
    fake:uninstall()
  end)

  it("客户端发送进房与选色指令，服务端步进后广播事件与快照并由客户端解码", function()
    assert.is_true(ServerApp.Host.mount())
    assert.is_true(ClientApp.Bootstrap.init())
    local received = {}
    local leaderboard_received = {}
    ClientApp.Bootstrap.on_message(function(message)
      if message.type == Protocol.MESSAGE_TYPES.LEADERBOARD then
        leaderboard_received[#leaderboard_received + 1] = message
      else
        received[#received + 1] = message
      end
    end)

    local request = enter_room_message(1, "enter-e2e")
    local valid_wire = assert(Protocol.encode(request))
    assert.is_true(ClientApp.Bootstrap.send(request))
    fake:advance_time(FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)

    assert.are.equal(1, #received)
    assert.are.equal(Protocol.MESSAGE_TYPES.SNAPSHOT, received[1].type)
    assert.are.equal(0, #received[1].snakes)

    local color_request = select_color_message(2, "color-e2e", 7)
    assert.is_true(ClientApp.Bootstrap.send(color_request))
    fake:advance_time(FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)

    assert.are.equal(3, #received)
    assert.are.equal(Protocol.MESSAGE_TYPES.EVENT, received[2].type)
    assert.are.equal(Protocol.EVENT_TYPES.SPAWN, received[2].events[1].event_type)
    assert.are.equal(Protocol.MESSAGE_TYPES.SNAPSHOT, received[3].type)
    assert.are.equal(1, player_count(received[3]))
    assert.are.equal("acc-1", received[3].snakes[1].account_id)
    assert.are.equal(7, received[3].snakes[1].color_index)
    assert.is_true(#leaderboard_received >= 2, "选色确认后应收到人屠榜与复活榜自动推送")

    local mismatched_wire = assert(valid_wire:gsub('"version":3', '"version":2', 1))
    assert.are_not.equal(valid_wire, mismatched_wire)
    fake:remote(Protocol.CHANNELS.COMMAND):FireServer(mismatched_wire)
    fake:advance_time(FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)
    assert.are.equal(4, #received)
    assert.are.equal(Protocol.MESSAGE_TYPES.SNAPSHOT, received[4].type)
    assert.are.equal(1, player_count(received[4]))

    assert.is_true(ServerApp.Host.dispose())
    assert.is_true(ClientApp.Bootstrap.dispose())
    assert.are.equal(0, fake.heartbeat:listener_count())
    assert.are.equal(0, fake:remote(Protocol.CHANNELS.COMMAND).OnServerEvent:listener_count())
    for _, channel in ipairs(SERVER_TO_CLIENT_CHANNELS) do
      assert.are.equal(0, fake:remote(channel).OnClientEvent:listener_count(), channel)
    end
  end)
end)
