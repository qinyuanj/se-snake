local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Host = require("server.gate.api").Host
local ClientApp = require("client.gate.api")
local H = require("tests.support.arena_test_helpers")
local FakeHost = require("tests.support.fake_host")
local HH = require("tests.support.host_test_helpers")

local CH, MT = Protocol.CHANNELS, Protocol.MESSAGE_TYPES
local STEP_S, SNAP_INT = 1 / Kernel.Config.TICK_RATE, Protocol.SNAPSHOT.INTERVAL_TICKS
local SNAP_S, CLIP_R, CLIP_TOL = STEP_S * SNAP_INT, Protocol.SNAPSHOT.CLIP_RADIUS_M, 0.01
local SEP_TARGET, CORNER = CLIP_R + 10, 80
local eq, same, fields, ok_t = assert.are.equal, assert.are.same, H.assert_fields, assert.is_true

local function send_as(fake_host, p, msg)
  HH.send_command_as(fake_host, p, msg, { via_fire_server = true })
end

local function min_dist_snake(cx, cy, snake)
  local best = H.distance_between(cx, cy, snake.x_m, snake.y_m)
  for _, seg in ipairs(snake.segments) do
    local d = H.distance_between(cx, cy, seg.x_m, seg.y_m)
    if d < best then best = d end
  end
  return best
end

local function player_count(snap)
  local n = 0
  for _, s in ipairs(snap.snakes) do
    if s.kind == Protocol.ENTITY_KINDS.PLAYER then n = n + 1 end
  end
  return n
end

describe("server.gate Host 宿主适配", function()
  local fake

  local function reset()
    if fake ~= nil then
      Host.dispose()
      ClientApp.Bootstrap.dispose()
      fake:uninstall()
    end
    fake = FakeHost.new()
    fake:install()
  end

  before_each(reset)

  after_each(function()
    Host.dispose()
    ClientApp.Bootstrap.dispose()
    fake:uninstall()
    fake = nil
  end)

  local function observe(ch, check_env)
    return HH.observe_signal(fake:remote(ch).OnClientEvent, {
      transform = function(wire)
        if check_env then
          assert.is_table(wire)
          same({ Protocol.VERSION, "string" }, { wire.version, type(wire.wire) })
        end
        return assert(Protocol.decode(wire))
      end,
    })
  end

  local function snap_for(p)
    return assert(HH.latest_snapshot_for(fake, p))
  end

  local function run_cmds(steps, target_fake)
    local f = target_fake or fake
    for _, s in ipairs(steps) do
      local op = s[1]
      if op == "en" then
        send_as(f, s[2], H.enter_message(s[3], s[4]))
      elseif op == "co" then
        send_as(f, s[2], H.select_color_message(s[3], s[4], s[5]))
      elseif op == "di" then
        send_as(f, s[2], H.direction_message(s[3], s[4], s[5]))
      elseif op == "rv" then
        send_as(f, s[2], H.choose_revive_message(s[3], s[4]))
      elseif op == "bu" then
        send_as(f, s[2], Protocol.new_message(MT.PURCHASE_REQUEST, s[3], { request_id = s[4], product = s[5] }))
      elseif op == "ad" then
        f:advance_time(s[2] or SNAP_S)
      elseif op == "rm" then
        f:remove_player(s[2])
      end
    end
  end

  local function assert_listeners(expected)
    for _, sig in ipairs({
      fake.heartbeat, fake:remote(CH.COMMAND).OnServerEvent, fake.commodity_service.GoodsPurchaseCompleted,
      fake.players_service.PlayerAdded, fake.players_service.PlayerRemoving,
    }) do
      eq(expected, sig:listener_count())
    end
  end

  it("固定步长推进、跨心跳余数与非法时间忽略，mount 与 dispose 幂等释放订阅", function()
    for _, c in ipairs({
      {
        pre = { STEP_S / 2, STEP_S / 2 }, dt = STEP_S, n = Kernel.Config.TICK_RATE - SNAP_INT,
        en = Kernel.Config.TICK_RATE / SNAP_INT, et = Kernel.Config.TICK_RATE, chk1 = true,
      },
      { pre = { STEP_S / 2, STEP_S / 4, STEP_S / 4, 0, -1, 0 / 0, math.huge }, dt = 0.5, n = 1, en = 6, et = 18 },
    }) do
      reset()
      local snaps = observe(CH.SNAPSHOT)
      ok_t(Host.mount())
      for _, dt in ipairs(c.pre) do
        fake:advance_time(dt)
        eq(0, #snaps)
      end
      fake:advance_time(STEP_S * (SNAP_INT - 1))
      eq(1, #snaps)
      if c.chk1 then fields(snaps[1], { type = MT.SNAPSHOT, channel = CH.SNAPSHOT, tick = SNAP_INT }) end
      for _ = 1, c.n do fake:advance_time(c.dt) end
      same({ c.en, c.et }, { #snaps, snaps[#snaps].tick })
    end

    reset()
    local s3 = HH.observe_signal(fake:remote(CH.SNAPSHOT).OnClientEvent)
    assert.is_nil(fake.game:GetService("OrderedDataStoreService"))
    local m1, m2 = Host.mount(), Host.mount()
    same({ true, true }, { m1, m2 })
    assert_listeners(1)
    fake:advance_time(SNAP_S)
    eq(1, #s3)
    local d1, d2 = Host.dispose(), Host.dispose()
    same({ true, true }, { d1, d2 })
    assert_listeners(0)
    fake:advance_time(STEP_S * Kernel.Config.TICK_RATE)
    eq(1, #s3)
    local m3 = Host.mount()
    same({ true, 1, 1 }, {
      m3, fake.heartbeat:listener_count(), fake.commodity_service.GoodsPurchaseCompleted:listener_count(),
    })
    fake:advance_time(SNAP_S)
    local out = fake:outbound(CH.SNAPSHOT)
    same({ 2, SNAP_INT }, { #s3, assert(Protocol.decode(out[#out].payload)).tick })
  end)

  it("指令进房选色广播、拒绝非法负载版本玩家，显式广播单播与释放后拒发", function()
    local events, snaps, cmd = observe(CH.EVENT, true), observe(CH.SNAPSHOT, true), fake:remote(CH.COMMAND)
    ok_t(Host.mount())
    cmd:FireServer(assert(Protocol.encode(H.enter_message(1, "enter-1"))))
    fake:advance_time(SNAP_S)
    same({ 0, 1, 0 }, { #events, #snaps, #snaps[1].snakes })
    fields(snaps[1], { type = MT.SNAPSHOT, tick = SNAP_INT })
    cmd:FireServer(assert(Protocol.encode(H.select_color_message(2, "color-1", 7))))
    fake:advance_time(SNAP_S)
    same({ 1, 1, 2, 1, true }, {
      #events, #events[1].events, #snaps, player_count(snaps[2]), snaps[2].seq > events[1].seq,
    })
    fields(events[1], { type = MT.EVENT, channel = CH.EVENT })
    fields(events[1].events[1], { event_type = Protocol.EVENT_TYPES.SPAWN, account_id = "acc-1" })
    fields(snaps[2], { type = MT.SNAPSHOT, tick = SNAP_INT * 2 })
    fields(snaps[2].snakes[1], { account_id = "acc-1", color_index = 7 })

    reset()
    local ev2, sn2, c2 = observe(CH.EVENT), observe(CH.SNAPSHOT), fake:remote(CH.COMMAND)
    ok_t(Host.mount())
    local wire = assert(Protocol.encode(H.enter_message(1, "enter-version")))
    local bad_ver = assert(wire:gsub('"version":3', '"version":2', 1))
    assert.are_not.equal(wire, bad_ver)
    local bad_snap = assert(Protocol.encode(H.make_snapshot({ seq = 99, tick = 0 })))
    for _, bad in ipairs({ bad_ver, "not-json", 123, bad_snap }) do c2:FireServer(bad) end
    fake:set_player({})
    c2:FireServer(wire)
    fake:set_player({ UserId = "acc-1" })
    fake:advance_time(SNAP_S)
    same({ 0, 1, 0 }, { #ev2, #sn2, #sn2[1].snakes })
    c2:FireServer(wire)
    fake:advance_time(SNAP_S)
    same({ 0, 2, 0 }, { #ev2, #sn2, #sn2[2].snakes })
    c2:FireServer(assert(Protocol.encode(H.select_color_message(2, "color-version", 5))))
    fake:advance_time(SNAP_S)
    same({ 1, 1, Protocol.EVENT_TYPES.SPAWN }, { player_count(sn2[3]), #ev2, ev2[1].events[1].event_type })
    fields(sn2[3].snakes[1], { account_id = "acc-1", color_index = 5 })

    reset()
    local rec, target, msg = observe(CH.SNAPSHOT), { UserId = "acc-2" }, H.make_snapshot({ seq = 7, tick = 0 })
    ok_t(Host.mount())
    same({ true, n = 1 }, table.pack(Host.broadcast(msg)))
    local sent_ok = Host.send_to(target, msg)
    local out = fake:outbound(CH.SNAPSHOT)
    same({ 7, true, 2, target }, { rec[1].seq, sent_ok, #rec, out[#out].player })
    local bad = H.make_snapshot({ seq = 8, tick = 0 })
    bad.version = Protocol.VERSION + 1
    local ok1, err1 = Host.broadcast(bad)
    local ok2, err2 = Host.broadcast(H.enter_message(1, "not-outbound"))
    local disposed = Host.dispose()
    local ok3, err3 = Host.broadcast(msg)
    local ok4, err4 = Host.send_to(target, msg)
    same({
      false, Protocol.ERRORS.VERSION_MISMATCH, false, Protocol.ERRORS.CHANNEL_MISMATCH, 2,
      true, false, "not_mounted", false, "not_mounted",
    }, { ok1, err1, ok2, err2, #rec, disposed, ok3, err3, ok4, err4 })
  end)

  it("一次宿主回调补多拍时每拍当拍交付事件与定向回执，且空拍不发事件", function()
    fake:ordered_store("snake_kills").data["acc-history"] = 6
    ok_t(Host.mount())
    local p1, p2 = fake:add_player(fake:make_player("acc-1")), fake:add_player(fake:make_player("acc-2"))
    run_cmds({ { "en", p1, 1, "batch-enter-p1" }, { "en", p2, 1, "batch-enter-p2" }, { "ad", STEP_S } })
    local timeline, all_seqs, fired_t3 = {}, {}, false
    for _, ch in ipairs({ CH.EVENT, CH.REVIVE, CH.SNAPSHOT }) do
      fake:remote(ch).OnClientEvent:Connect(function(env)
        local out = fake:outbound(ch)
        local last, dec = out[#out], assert(Protocol.decode_payload(env))
        all_seqs[#all_seqs + 1] = dec.seq
        timeline[#timeline + 1] = { ch = ch, player = last.player, bc = last.broadcast == true, msg = dec }
        if ch == CH.REVIVE and dec.request_id == "batch-revive-p2" then
          send_as(fake, p2, H.select_color_message(3, "batch-color-p2", 8))
        elseif ch == CH.SNAPSHOT and dec.tick == SNAP_INT and not fired_t3 then
          fired_t3 = true
          p1:GetCustomEventSignal(Kernel.Config.EVENTS.GM):Fire({ action = "ping", text = "tick-4" })
          send_as(fake, p1, H.choose_revive_message(3, "batch-revive-p1"))
        end
      end)
    end
    run_cmds({
      { "co", p1, 2, "batch-color-p1", 3 }, { "rv", p2, 2, "batch-revive-p2" },
      { "ad", STEP_S * (SNAP_INT * 2 - 1) },
    })

    local expected = {
      { CH.EVENT, nil, true, { event_type = Protocol.EVENT_TYPES.SPAWN, tick = 2, account_id = "acc-1" } },
      {
        CH.REVIVE, p2, false, nil,
        { request_id = "batch-revive-p2", ok = false, reason = Protocol.REJECTION_REASONS.INVALID_STATE },
      },
      { CH.EVENT, nil, nil, { event_type = Protocol.EVENT_TYPES.SPAWN, tick = 3, account_id = "acc-2" } },
      { CH.SNAPSHOT, p1, nil, nil, { tick = 3 } }, { CH.SNAPSHOT, p2, nil, nil, { tick = 3 } },
      { CH.REVIVE, p1, false, nil, { request_id = "batch-revive-p1", ok = false } },
      { CH.SNAPSHOT, p1, nil, nil, { tick = 6 } }, { CH.SNAPSHOT, p2, nil, nil, { tick = 6 } },
    }
    eq(#expected, #timeline)
    for i, e in ipairs(expected) do
      local item = timeline[i]
      eq(e[1], item.ch)
      if e[2] ~= nil then eq(e[2], item.player) end
      if e[3] ~= nil then eq(e[3], item.bc) end
      if e[4] ~= nil then
        eq(1, #item.msg.events)
        fields(item.msg.events[1], e[4])
      end
      if e[5] ~= nil then fields(item.msg, e[5]) end
    end

    local by_p = HH.player_leaderboards(fake)
    local kills, revives = Protocol.LEADERBOARD_BOARDS.KILLS, Protocol.LEADERBOARD_BOARDS.REVIVES
    same({ 4, by_p[p2] }, { #fake:outbound(CH.LEADERBOARD), by_p[p1] })
    fields(by_p[p1][kills], { data_version = 0, entries = { { rank = 1, account_id = "acc-history", value = 6 } } })
    fields(by_p[p1][revives], { data_version = 0, entries = {} })
    all_seqs[#all_seqs + 1], all_seqs[#all_seqs + 2] = by_p[p1][kills].seq, by_p[p1][revives].seq
    table.sort(all_seqs)
    for i, seq in ipairs(all_seqs) do eq(i, seq) end
    local ev_cnt = #fake:outbound(CH.EVENT)
    fake:advance_time(Host.LEADERBOARD.REFRESH_COOLDOWN_S)
    same({ ev_cnt, 4 }, { #fake:outbound(CH.EVENT), #fake:outbound(CH.LEADERBOARD) })
  end)

  it("双玩家定向裁剪与无本地蛇退化全量，购买分流独立于普通指令序列且离场重入隔离", function()
    local store = fake:account_store()
    store.data["acc-1"] = HH.make_account_record(120, 310, { SNAKE_BODY = 2 }, 4, 1)
    store.data["acc-2"] = HH.make_account_record(45, 680, { SPEED = 3 }, 9, 2)
    store.data["acc-3"] = HH.make_account_record(15, 50, nil, 1, 0)
    ok_t(Host.mount())
    local p1, p2 = fake:add_player(fake:make_player("acc-1")), fake:add_player(fake:make_player("acc-2"))
    local obs = fake:add_player(fake:make_player("acc-3"))
    run_cmds({
      { "en", p1, 1, "iso-enter-1" }, { "en", p2, 1, "iso-enter-2" }, { "en", obs, 1, "iso-enter-3" },
      { "co", p1, 2, "iso-color-1", 2 }, { "co", p2, 2, "iso-color-2", 9 }, { "ad" },
    })
    local full0 = snap_for(obs)
    for _, st in ipairs({ { p1, "acc-1", -CORNER }, { p2, "acc-2", CORNER } }) do
      local s = assert(HH.find_snake_by_account(full0, st[2]))
      local dx, dy = st[3] - s.x_m, st[3] - s.y_m
      local d = math.sqrt(dx * dx + dy * dy)
      send_as(fake, st[1], H.direction_message(3, dx / d, dy / d))
    end
    local separated = false
    for _ = 1, math.ceil((Kernel.Config.SPAWN.PROTECTION_S * Kernel.Config.TICK_RATE) / SNAP_INT) - 1 do
      local full = snap_for(obs)
      local c1, c2 = assert(HH.find_snake_by_account(full, "acc-1")), assert(HH.find_snake_by_account(full, "acc-2"))
      if min_dist_snake(c1.x_m, c1.y_m, c2) > SEP_TARGET and min_dist_snake(c2.x_m, c2.y_m, c1) > SEP_TARGET then
        separated = true
        break
      end
      fake:advance_time(SNAP_S)
    end
    ok_t(separated, "双玩家应在出生保护期内拉开超过 50m 裁剪半径")

    local out, snaps = fake:outbound(CH.SNAPSHOT), {}
    local batch = { out[#out - 2], out[#out - 1], out[#out] }
    for i, target in ipairs({ p1, p2, obs }) do
      eq(target, batch[i].player)
      assert.is_nil(batch[i].broadcast)
      snaps[i] = assert(Protocol.decode_payload(batch[i].payload))
    end
    same({ snaps[1].tick, snaps[1].tick, snaps[1].seq + 1, snaps[2].seq + 1 }, {
      snaps[2].tick, snaps[3].tick, snaps[2].seq, snaps[3].seq,
    })
    for i, exp in ipairs({
      { acc = "acc-1", excl = "acc-2", gold = 120, coins = 310, rev = 4, body = 2, speed = 0 },
      { acc = "acc-2", excl = "acc-1", gold = 45, coins = 680, rev = 9, body = 0, speed = 3 },
    }) do
      assert.is_not_nil(snaps[i].local_player)
      fields(snaps[i].local_player, {
        account_id = exp.acc, gold_beans = exp.gold, paradise_coins = exp.coins, lifetime_revive_count = exp.rev,
      })
      fields(snaps[i].local_player.upgrades, { SNAKE_BODY = exp.body, SPEED = exp.speed })
      local self_s = assert(HH.find_snake_by_account(snaps[i], exp.acc))
      assert.is_nil(HH.find_snake_by_account(snaps[i], exp.excl))
      assert.is_nil(batch[i].payload.wire:find('"' .. exp.excl .. '"', 1, true))
      for _, s in ipairs(snaps[i].snakes) do ok_t(min_dist_snake(self_s.x_m, self_s.y_m, s) <= CLIP_R + CLIP_TOL) end
      for _, pk in ipairs(snaps[i].pickups) do ok_t(H.distance_between(self_s, pk) <= CLIP_R + CLIP_TOL) end
    end
    assert.is_nil(snaps[3].local_player)
    assert.is_not_nil(HH.find_snake_by_account(snaps[3], "acc-1"))
    assert.is_not_nil(HH.find_snake_by_account(snaps[3], "acc-2"))

    reset()
    fake:account_store().data["acc-1"] = HH.make_account_record(100, 100)
    local shop_r = HH.observe_signal(fake:remote(CH.SHOP).OnClientEvent, {
      transform = function(env)
        local so = fake:outbound(CH.SHOP)
        return { player = so[#so].player, message = assert(Protocol.decode_payload(env)) }
      end,
    })
    ok_t(Host.mount())
    local r1, r_obs = fake:add_player(fake:make_player("acc-1")), fake:add_player(fake:make_player("acc-2"))
    run_cmds({
      { "en", r1, 1, "route-enter-1" }, { "en", r_obs, 1, "route-enter-2" },
      { "co", r1, 2, "route-color-1", 4 }, { "ad" },
    })
    local s0 = assert(HH.find_snake_by_account(snap_for(r1), "acc-1"))
    run_cmds({ { "bu", r1, 50, "split-buy-high-seq", Protocol.UPGRADES.SNAKE_BODY } })
    same({ 0, 1, r1 }, { #fake.commodity_service.prompt_calls, #shop_r, shop_r[1].player })
    fields(shop_r[1].message, {
      request_id = "split-buy-high-seq", ok = false, reason = Protocol.REJECTION_REASONS.INVALID_STATE,
    })
    run_cmds({
      { "di", r1, 3, -math.sin(s0.heading_rad), math.cos(s0.heading_rad) }, { "ad" },
      { "bu", r1, 1, "split-buy-low-seq", Protocol.UPGRADES.SPEED },
    })
    assert.are_not.equal(s0.heading_rad, assert(HH.find_snake_by_account(snap_for(r1), "acc-1")).heading_rad)
    same({ 2, "split-buy-low-seq" }, { #shop_r, shop_r[2].message.request_id })

    local function cnt_r1()
      return #HH.collect_channel(fake, CH.SNAPSHOT, function(_, e)
        return e.player == r1
      end)
    end

    local before = cnt_r1()
    run_cmds({ { "rm", r1 }, { "ad" } })
    eq(before, cnt_r1())
    assert.is_nil(HH.find_snake_by_account(snap_for(r_obs), "acc-1"))
    local r1_re = fake:add_player(fake:make_player("acc-1"))
    run_cmds({ { "en", r1_re, 1, "rejoin-enter-1" }, { "co", r1_re, 2, "rejoin-color-1", 11 }, { "ad" } })
    eq(11, assert(HH.find_snake_by_account(snap_for(r_obs), "acc-1")).color_index)
    fields(assert(snap_for(r1_re).local_player), { account_id = "acc-1", session_revive_count = 0 })
    fake:remove_player(r1_re)
    eq(1, fake.heartbeat:listener_count())
    fake:remove_player(r_obs)
    eq(1, fake.heartbeat:listener_count())
    local disp = Host.dispose()
    same({ true, 0 }, { disp, fake.heartbeat:listener_count() })
  end)

  it("宿主全通道出站保持协议 v3、全局递增出站序号与重编码字节一致", function()
    local channels = { CH.EVENT, CH.REVIVE, CH.SHOP, CH.SNAPSHOT, CH.LEADERBOARD }

    local function run_capture(host_fake)
      host_fake:account_store().data["acc-1"] = HH.make_account_record(50, 100, nil, 1, 0)
      local cap, seen = {}, {}
      for _, ch in ipairs(channels) do
        host_fake:remote(ch).OnClientEvent:Connect(function(env)
          assert.is_table(env)
          same({ Protocol.VERSION, "string" }, { env.version, type(env.wire) })
          cap[#cap + 1] = { ch = ch, wire = env.wire, msg = assert(Protocol.decode_payload(env)) }
          seen[ch] = (seen[ch] or 0) + 1
        end)
      end
      ok_t(Host.mount())
      local p1 = host_fake:add_player(host_fake:make_player("acc-1"))
      run_cmds({
        { "en", p1, 1, "seq-enter-1" }, { "co", p1, 2, "seq-color-1", 5 }, { "rv", p1, 3, "seq-revive-1" },
        { "ad" }, { "bu", p1, 4, "seq-buy-1", Protocol.UPGRADES.SNAKE_BODY },
      }, host_fake)
      local ok, _, err = Host.refresh_leaderboard(Protocol.LEADERBOARD_BOARDS.REVIVES)
      ok_t(ok, tostring(err))
      return cap, seen
    end

    local stream, seen = run_capture(fake)
    for _, ch in ipairs(channels) do ok_t((seen[ch] or 0) >= 1, "缺少出站通道: " .. ch) end
    local max_dec = Protocol.SNAPSHOT.POSITION_DECIMALS
    for i, item in ipairs(stream) do
      fields(item.msg, { version = Protocol.VERSION, channel = item.ch, seq = i })
      if item.ch == CH.SNAPSHOT then
        local matched = 0
        for _, fn in ipairs({ "x_m", "y_m", "heading_rad" }) do
          for frac in item.wire:gmatch('"' .. fn .. '":%-?%d+%.(%d+)') do
            matched = matched + 1
            ok_t(#frac <= max_dec, fn .. " 小数位超出三位定标")
          end
        end
        ok_t(matched > 0)
        same(item.msg, assert(Protocol.decode(assert(Protocol.encode(item.msg)))))
      else
        eq(item.wire, assert(Protocol.encode(item.msg)))
      end
    end
    reset()
    local replay = run_capture(fake)
    eq(#stream, #replay)
    for i = 1, #stream do same({ stream[i].ch, stream[i].wire }, { replay[i].ch, replay[i].wire }) end
  end)
end)
