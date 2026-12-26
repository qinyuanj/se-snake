local FakeHost = require("tests.support.fake_host")
local FakeWorld = require("tests.support.fake_world")
local ArenaHelpers = require("tests.support.arena_test_helpers")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Spoke = require("common.packages.spoke.api")
local ClientApp = require("client.gate.api")
local ServerApp = require("server.gate.api")

local FIXED_STEP_S, enter = 1 / Kernel.Config.TICK_RATE, ArenaHelpers.enter_message
local CH, MT, ERR = Protocol.CHANNELS, Protocol.MESSAGE_TYPES, Protocol.ERRORS
local S2C = { CH.SNAPSHOT, CH.EVENT, CH.REVIVE, CH.SHOP, CH.LEADERBOARD }
local BS, fields = ClientApp.Bootstrap, ArenaHelpers.assert_fields

local function player_count(snap)
  local n = 0
  for _, s in ipairs(snap.snakes) do
    if s.kind == Protocol.ENTITY_KINDS.PLAYER then n = n + 1 end
  end
  return n
end

local function snap_msg(seq, tick, lp)
  return ArenaHelpers.make_snapshot({ seq = seq, tick = tick, local_player = lp })
end

local function event_msg(seq)
  return Protocol.new_message(MT.EVENT, seq,
    { events = { { event_type = Protocol.EVENT_TYPES.GM_INJECT, tick = 1, action = "inspect" } } })
end

local function buy_res(req_id, cost, bal)
  return Protocol.new_message(MT.PURCHASE_RESULT, 1, {
    request_id = req_id, entity_id = 7, account_id = "acc-1", product = Protocol.UPGRADES.REVIVE_TIME_CARD, ok = true,
    level = 1, max_level = Kernel.Config.PERMANENT_UPGRADES.REVIVE_TIME_CARD.MAX_LEVELS, cost = cost or 5,
    currency = Protocol.CURRENCIES.GOLD_BEANS, balance = bal or 15, revive_remaining_ticks = 30,
  })
end

local function rev_res(req_id)
  return Protocol.new_message(MT.REVIVE_RESULT, 1, { request_id = req_id, entity_id = 7, account_id = "acc-1",
    mode = Protocol.REVIVE_MODES.KEEP_REVIVE, ok = true })
end

local function assert_s2c(fake, n)
  for _, ch in ipairs(S2C) do assert.are.equal(n, fake:remote(ch).OnClientEvent:listener_count(), ch) end
end

local function assert_send_err(msg, exp_err)
  local ok, err = BS.send(msg)
  assert.is_true(ok == false and err == exp_err)
end

describe("client.gate Bootstrap 消息通道与双端宿主链路", function()
  local fake, restore_ui

  local function fire(msg) fake:remote(msg.channel).OnClientEvent:Fire(assert(Protocol.encode(msg))) end

  local function raw(ch, payload) fake:remote(ch):FireAllClients(payload) end

  local function reboot(opts)
    assert.is_true(BS.dispose())
    assert.is_true(BS.init(opts))
  end

  before_each(function()
    fake = FakeHost.new()
    fake:install()
  end)

  after_each(function()
    ServerApp.Host.dispose()
    BS.dispose()
    if restore_ui ~= nil then restore_ui() end
    restore_ui = nil
    fake:uninstall()
  end)

  it("init/dispose 幂等、下行坏负载隔离与 Bootstrap.send 指令校验", function()
    local received, fresh, wire = {}, {}, assert(Protocol.encode(snap_msg(1, 3)))
    local handle = BS.on_message(function(m) received[#received + 1] = m end)
    assert_send_err(enter(1, "before-init"), "not_initialized")
    local i1, i2 = BS.init(), BS.init()
    assert.is_true(i1 and i2 and fake:remote(CH.COMMAND).OnClientEvent:listener_count() == 0)
    assert_s2c(fake, 1)
    raw(CH.SNAPSHOT, wire)
    assert.is_true(#received == 1 and received[1].tick == 3)
    local d1, d2 = BS.dispose(), BS.dispose()
    assert.is_true(d1 and d2)
    assert_s2c(fake, 0)
    raw(CH.SNAPSHOT, wire)
    assert.are.equal(1, #received)
    handle:dispose()
    assert.is_true(BS.init())
    raw(CH.SNAPSHOT, wire)
    BS.on_message(function(m) fresh[#fresh + 1] = m end)
    fire(snap_msg(2, 4))
    assert.is_true(#received == 1 and #fresh == 1 and fresh[1].tick == 4)

    reboot()
    local msgs, after_err, snap_wire = {}, 0, assert(Protocol.encode(snap_msg(1, 5)))
    BS.on_message(function(m) msgs[#msgs + 1] = m end)
    BS.on_message(function() error("listener boom") end)
    BS.on_message(function() after_err = after_err + 1 end)
    raw(CH.SNAPSHOT, snap_wire)
    assert.is_true(#msgs == 1 and msgs[1].tick == 5 and after_err == 1)
    fire(event_msg(2))
    local mismatched = assert(snap_wire:gsub('"version":3', '"version":2', 1))
    assert.is_true(#msgs == 2 and msgs[2].type == MT.EVENT and snap_wire ~= mismatched)
    for _, bad in ipairs({
      { CH.SNAPSHOT, mismatched }, { CH.SNAPSHOT, "not-json" },
      { CH.SNAPSHOT, { version = Protocol.VERSION + 1 } }, { CH.EVENT, snap_wire },
    }) do raw(bad[1], bad[2]) end
    assert.is_true(#msgs == 2 and after_err == 2)

    local sent = {}
    fake:remote(CH.COMMAND).OnServerEvent:Connect(function(p, w)
      sent[#sent + 1] = { player = p, message = assert(Protocol.decode(w)) }
    end)
    assert.is_true(BS.send(enter(1, "enter-1")))
    assert.is_true(#sent == 1 and sent[1].player == fake.local_player)
    fields(sent[1].message, { type = MT.ENTER_ROOM, seq = 1 })
    local bad_cmd = enter(2, "enter-version")
    bad_cmd.version = Protocol.VERSION + 1
    for _, c in ipairs({
      { "not-a-message", ERR.INVALID_PAYLOAD }, { bad_cmd, ERR.VERSION_MISMATCH },
      { snap_msg(3, 0), ERR.CHANNEL_MISMATCH },
    }) do assert_send_err(c[1], c[2]) end
    assert.are.equal(1, #sent)
    assert.is_true(BS.dispose())
    assert_send_err(enter(4, "after-dispose"), "not_initialized")
  end)

  it("初始帧订阅失败后按接入顺序逆序释放远端和连接", function()
    local acq, rel, new_remote, connect_frame = {}, {}, fake.RemoteEvent.New, fake.frame_update.Connect
    fake.RemoteEvent.New = function(name)
      local remote = new_remote(name)
      acq[#acq + 1] = name
      remote.Destroy = function() rel[#rel + 1] = name end
      local conn_fn = remote.OnClientEvent.Connect
      remote.OnClientEvent.Connect = function(self, cb)
        local conn = conn_fn(self, cb)
        local disc = conn.Disconnect
        acq[#acq + 1] = name .. "订阅"
        conn.Disconnect = function(owner)
          rel[#rel + 1] = name .. "订阅"
          disc(owner)
        end
        return conn
      end
      return remote
    end

    fake.frame_update.Connect = function() error("帧订阅失败") end

    local ok, err = BS.init()
    assert.is_true(ok == false and err == "frame_update_unavailable" and BS.view() == nil
      and #acq == 1 + 2 * #S2C and #rel == #acq)
    for i, res in ipairs(acq) do assert.are.equal(res, rel[#rel + 1 - i]) end
    assert_s2c(fake, 0)
    fake.RemoteEvent.New, fake.frame_update.Connect = new_remote, connect_frame
    assert.is_true(BS.init())
    assert.are.equal(1, fake.frame_update:listener_count())
  end)

  it("旧快照门禁、帧末固定批次隔离与只读投影先于监听 Spoke.batch", function()
    assert.is_true(BS.init())
    local received = {}
    BS.on_message(function(m) received[#received + 1] = m.type end)
    local lb = Protocol.new_message(MT.LEADERBOARD, 1,
      { board = Protocol.LEADERBOARD_BOARDS.KILLS, data_version = 1, entries = {} })
    for _, m in ipairs({
      snap_msg(12, 120), snap_msg(11, 121), event_msg(1), lb, buy_res("buy-1"), rev_res("revive-1"),
    }) do fire(m) end
    assert.are.same({ { MT.SNAPSHOT, MT.EVENT, MT.LEADERBOARD, MT.PURCHASE_RESULT, MT.REVIVE_RESULT }, 120 },
      { received, BS.view().latest_tick })

    reboot({ auto_mount = true })
    local trace, sw, ew = {}, assert(Protocol.encode(snap_msg(1, 30))), assert(Protocol.encode(event_msg(1)))
    BS.on_message(function(m)
      if m.type ~= MT.SNAPSHOT then
        trace[#trace + 1] = "事件"
        return
      end
      trace[#trace + 1] = "快照开始"
      fake:remote(CH.EVENT).OnClientEvent:Fire(ew)
      fake:advance_frame(1 / 60)
      trace[#trace + 1] = "快照结束"
      error("监听器故障")
    end)
    fake:remote(CH.COMMAND).OnServerEvent:Connect(function()
      trace[#trace + 1] = "进房开始"
      fake:remote(CH.SNAPSHOT).OnClientEvent:Fire(sw)
      trace[#trace + 1] = "进房结束"
    end)
    fake:advance_frame(1)
    assert.are.same({ "进房开始", "进房结束", "快照开始", "快照结束" }, trace)
    fake:advance_frame(1 / 60)
    assert.are.same({ "进房开始", "进房结束", "快照开始", "快照结束", "事件" }, trace)

    reboot({ local_account_id = "acc-1" })
    local s1, s2, runs, seen, ticks = Spoke.State.new(0), Spoke.State.new(0), 0, {}, {}
    local probe = Spoke.SpokeTree.spawn(Spoke.LambdaEpoch.new(function(b)
      b:call(Spoke.Effect.new("probe_pair", function(eff)
        runs = runs + 1
        seen[#seen + 1] = { eff:d(s1), eff:d(s2) }
      end))
    end))
    for _, obs in ipairs({ { s1, 1 }, { s2, 10 } }) do
      BS.on_message(function(m)
        ticks[#ticks + 1] = BS.view().latest_tick
        obs[1]:set(m.seq * obs[2])
      end)
    end
    assert.are.equal(1, runs)
    fire(snap_msg(10, 300))
    assert.are.same({ { 300, 300 }, 2, { 10, 100 } }, { ticks, runs, seen[2] })
    fire(snap_msg(10, 330))
    assert.are.same({ 300, { 300, 300 }, 2 }, { BS.view().latest_tick, ticks, runs })
    probe:dispose()
  end)

  it("回执合并组先更新面板再通知监听，监听内重入延后且销毁后零分发", function()
    local ui
    ui, restore_ui = FakeWorld.install_ui(
      fake, { account_id = "acc-1", resolution = { x = 1280, y = 720 }, track_writes = false, with_enums = false }
    )
    local tc_price, RM, shop, upg = Kernel.Config.PERMANENT_UPGRADES.REVIVE_TIME_CARD.PRICE_GOLD_BEANS,
      Protocol.REVIVE_MODES, {}, {}
    for p, s in pairs(Kernel.Config.PERMANENT_UPGRADES) do
      upg[p], shop[p] = 0, { level = 0, max_level = s.MAX_LEVELS, price_gold_beans = s.PRICE_GOLD_BEANS,
        at_max_level = false }
    end
    assert.is_true(BS.init({ local_account_id = "acc-1" }))
    local panel, sent, trace = assert(BS.create_revive_panel()), {}, {}
    fake:remote(CH.COMMAND).OnServerEvent:Connect(function(_, p) sent[#sent + 1] = assert(Protocol.decode(p)) end)
    fire(snap_msg(1, 100, { entity_id = 7, account_id = "acc-1", gold_beans = 20, paradise_coins = 100, shop = shop,
      lifetime_revive_count = 0, session_revive_count = 0, upgrades = upg,
      revive = { death_x_m = 0, death_y_m = 0, remaining_ticks = 180, total_ticks = 240,
        available_modes = { RM.FREE, RM.PARADISE_COIN, RM.KEEP_REVIVE } } }))
    panel:Update(BS.view())
    fields(panel:view(), { visible = true, countdown_text = "6.0s" })
    assert(ui.by_name.revive_shop_REVIVE_TIME_CARD_button).fire_click()
    assert(ui.by_name.revive_mode_keep_revive_button).fire_click()
    assert.is_true(#sent == 2 and sent[1].type == MT.PURCHASE_REQUEST and sent[2].type == MT.CHOOSE_REVIVE)
    local shop_m, rev_m = buy_res(sent[1].request_id, tc_price, 20 - tc_price), rev_res(sent[2].request_id)
    for _, c in ipairs({ { "监听1", true }, { "监听2", false } }) do
      BS.on_message(function(m)
        if m.type == MT.PURCHASE_RESULT then
          local val = tostring(panel:view().visible)
          if c[2] then val = panel:view().countdown_text end
          trace[#trace + 1] = c[1] .. ":商店:" .. val
          if c[2] then fire(rev_m) end
        elseif m.type == MT.REVIVE_RESULT then
          trace[#trace + 1] = c[1] .. ":复活:" .. tostring(panel:view().visible)
        end
      end)
    end
    fire(shop_m)
    assert.are.same({ { "监听1:商店:1.0s", "监听2:商店:true" }, true }, { trace, panel:view().visible })
    fake:advance_frame(1 / 60)
    assert.are.same({ { "监听1:商店:1.0s", "监听2:商店:true", "监听1:复活:false", "监听2:复活:false" }, false },
      { trace, panel:view().visible })
    assert.is_true(BS.dispose())
    for _, m in ipairs({ shop_m, rev_m, event_msg(2) }) do fire(m) end
    assert.are.equal(4, #trace)
  end)

  it("零脏帧稳态堆增长不超过半 KB 且双端最小链路拦截错版本", function()
    assert.is_true(BS.init({ local_account_id = "acc-1" }))
    for _ = 1, 300 do fake:advance_frame(1 / 60) end
    collectgarbage("collect")
    collectgarbage("stop")
    local before_kb = collectgarbage("count")
    for _ = 1, 1000 do fake:advance_frame(1 / 60) end
    local growth_kb = collectgarbage("count") - before_kb
    collectgarbage("restart")
    assert.is_true(growth_kb <= 0.5, string.format("1000 帧新增堆 %.3f KB", growth_kb))

    assert.is_true(ServerApp.Host.mount())
    reboot()
    local received, boards, step_s = {}, {}, FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS
    BS.on_message(function(m)
      local dst = received
      if m.type == MT.LEADERBOARD then dst = boards end
      dst[#dst + 1] = m
    end)
    local enter_req = enter(1, "enter-e2e")
    local valid_wire = assert(Protocol.encode(enter_req))
    assert.is_true(BS.send(enter_req))
    fake:advance_time(step_s)
    assert.is_true(#received == 1 and received[1].type == MT.SNAPSHOT and #received[1].snakes == 0)
    assert.is_true(BS.send(ArenaHelpers.select_color_message(2, "color-e2e", 7)))
    fake:advance_time(step_s)
    assert.is_true(#received == 3 and received[2].type == MT.EVENT
      and received[2].events[1].event_type == Protocol.EVENT_TYPES.SPAWN
      and received[3].type == MT.SNAPSHOT and player_count(received[3]) == 1 and #boards >= 2)
    fields(received[3].snakes[1], { account_id = "acc-1", color_index = 7 })
    local mismatched = assert(valid_wire:gsub('"version":3', '"version":2', 1))
    assert.are_not.equal(valid_wire, mismatched)
    fake:remote(CH.COMMAND):FireServer(mismatched)
    fake:advance_time(step_s)
    assert.is_true(#received == 4 and received[4].type == MT.SNAPSHOT and player_count(received[4]) == 1)
    local sd, cd = ServerApp.Host.dispose(), BS.dispose()
    assert.is_true(sd and cd and fake.heartbeat:listener_count() == 0
      and fake:remote(CH.COMMAND).OnServerEvent:listener_count() == 0)
    assert_s2c(fake, 0)
  end)
end)
