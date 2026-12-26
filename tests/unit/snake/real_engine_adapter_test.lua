-- 真实引擎宿主适配测试：入口启动、Players 生命周期、GM 事件、Task 异步与 UI/摇杆挂载。
local FakeHost = require("tests.support.fake_host")
local FakeServices = require("tests.support.fake_services")
local FakeWorld = require("tests.support.fake_world")
local H = require("tests.support.arena_test_helpers")
local HH = require("tests.support.host_test_helpers")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Host = require("server.gate.api").Host
local Boot = require("client.gate.api").Bootstrap
local Spoke = require("common.packages.spoke.api")
local UiKit = require("client.arena_panels.api")

local Config, DevConfig, UiLayout, UiTokens = Kernel.Config, Kernel.DevConfig, UiKit.Layout, UiKit.Tokens
local MSG, CH, SKILLS = Protocol.MESSAGE_TYPES, Protocol.CHANNELS, Protocol.SKILLS
local SNAP_TICKS, DT = Protocol.SNAPSHOT.INTERVAL_TICKS, 1 / Config.TICK_RATE
local SNAP_DT, ACC, AUTO = DT * SNAP_TICKS, { local_account_id = "acc-1" }, { auto_mount = true }
local ACC_AUTO = { local_account_id = "acc-1", auto_mount = true }
local ZUP = { SNAKE_BODY = 0, SPEED = 0, SIZE = 0, MAGNET = 0, REVIVE_TIME_CARD = 0 }
local VT_ON, VT_OFF = { Visible = true, TouchEnabled = true }, { Visible = false, TouchEnabled = false }
local V_ONLY = { Visible = true, TouchEnabled = false }
local with_gm, assert_fields, enc_env = H.with_gm_enabled, H.assert_fields, Protocol.encode_envelope

local function eq(a, b, m) assert.are.equal(a, b, m) end

local function same(a, b, m) assert.are.same(a, b, m) end

local function ok_t(v, m) assert.is_true(v, m) end

local function lcounts(...)
  local r = {}
  for i = 1, select("#", ...) do r[i] = select(i, ...):listener_count() end
  return r
end

local function rect(node, exp, sh, lbl)
  local x, y, cur, d, s = 0, 0, assert(node, lbl), 0, node.Size
  while cur ~= nil and d < 32 do
    if cur.Position ~= nil then x, y = x + (cur.Position.x or 0), y + (cur.Position.y or 0) end
    cur, d = cur.Parent, d + 1
  end
  local a = { x = x, y = y, w = s and s.x or 0, h = s and s.y or 0 }
  if exp == nil then return a end
  local ey = exp.y
  if sh ~= nil then ey = sh - exp.y - exp.h end
  local e = { x = exp.x, y = ey, w = exp.w, h = exp.h }
  for _, k in ipairs({ "x", "y", "w", "h" }) do ok_t(math.abs(e[k] - a[k]) <= 0.51, lbl .. "." .. k) end
end

local function make_snap(seq, state, skill, score, x, y, omit)
  local s, snakes, lp, rev = seq or 1, {}, nil, nil
  if state ~= "revive" and state ~= "left" then
    snakes[1] = H.make_snake({
      entity_id = 7, color_index = 3, x_m = x or 0, y_m = y or 0, score = score or 5, held_skill = skill,
    })
  end
  if state == "revive" then
    rev = {
      remaining_ticks = 90, total_ticks = 180, death_x_m = x or 0, death_y_m = y or 0, available_modes = { "free" },
    }
  end
  if not omit and state ~= "left" then
    lp = {
      entity_id = 7, account_id = "acc-1", gold_beans = 0, paradise_coins = 0,
      lifetime_revive_count = 0, session_revive_count = 0, upgrades = ZUP, revive = rev,
    }
  end
  return H.make_snapshot({ seq = s, tick = s * SNAP_TICKS, snakes = snakes, local_player = lp })
end

local function intercept(node, fn, field)
  local b = {}
  for k, v in pairs(node) do b[k], node[k] = v, nil end
  setmetatable(node, { __index = b, __newindex = function(_, k, v)
    if field == nil or k == field then fn(k, v, b) end
    b[k] = v
  end })
  return b
end

local function fail_on(node, field, mode, err_msg)
  local refuse, st = true, { n = 0 }
  st.allow = function() refuse = false end
  intercept(node, function(_, v)
    if mode == "hide" and v ~= false then return end
    st.n = st.n + 1
    if (mode == "once" and st.n == 1) or (mode ~= "once" and mode ~= "count" and refuse) then
      error(err_msg or "引擎拒绝写入")
    end
  end, field)
  return st
end

local function patch(owner, key, val, is_err)
  local orig, v = owner[key], val
  if is_err then
    v = function() error(val) end
  end
  owner[key] = v
  return function() owner[key] = orig end
end

local function count_color_new()
  local orig, col = _G.Color.New, { calls = 0 }
  col.restore = patch(_G.Color, "New", function(r, g, b, a)
    col.calls = col.calls + 1
    return orig(r, g, b, a)
  end)
  return col
end

local function measure_gc_kb(fn, ...)
  collectgarbage("collect")
  collectgarbage("collect")
  collectgarbage("stop")
  local before, ran, failure = collectgarbage("count"), pcall(fn, ...)
  local growth = collectgarbage("count") - before
  collectgarbage("restart")
  ok_t(ran, tostring(failure))
  return growth
end

local function observe_flushes(on_check)
  local spawn, obs = Spoke.SpokeTree.spawn_manual, { flushes = 0, depth = 0 }
  obs.stop = patch(Spoke.SpokeTree, "spawn_manual", function(...)
    local tree, fault = spawn(...)
    if on_check ~= nil then
      local op = tree.has_pending
      tree.has_pending = function(self)
        on_check()
        return op(self)
      end
    end
    local of = tree.flush
    tree.flush = function(self)
      obs.flushes, obs.depth = obs.flushes + 1, obs.depth + 1
      local ok, err = pcall(of, self)
      obs.depth = obs.depth - 1
      if not ok then error(err, 0) end
    end
    return tree, fault
  end)
  return obs
end

local function rgba_t(c) return { r = c[1], g = c[2], b = c[3], a = c[4] or 255 } end

describe("真实引擎宿主接入与入口启动", function()
  local fake, engine, restore_engine, cur_joy, ps, rs

  before_each(function()
    Host.dispose()
    Boot.dispose()
    fake = FakeHost.new()
    fake:install()
    ps, rs = fake.players_service, fake.run_service
  end)

  after_each(function()
    if restore_engine ~= nil then restore_engine() end
    restore_engine, engine, cur_joy = nil, nil, nil
    Host.dispose()
    Boot.dispose()
    fake:uninstall()
    package.loaded["server.main"], package.loaded["client.main"] = nil, nil
  end)

  local function boot(opts, hook, cfg)
    if type(hook) == "table" and hook[1] == nil then cfg, hook = hook, nil end
    cfg = cfg or {}
    Boot.dispose()
    if restore_engine ~= nil then restore_engine() end
    engine, restore_engine = FakeWorld.install_engine(fake, cfg.res)
    -- 保持无 _G.CFrame 语义以走内部预分配复用路径，守住 600 帧与 10 Hz <= 0.5 KB 堆预算。
    _G.CFrame = nil
    local unhook
    if hook ~= nil then
      local raw, t = _G.World.CreateUnit, nil
      if type(hook) == "table" then t = hook[1] end
      unhook = patch(_G.World, "CreateUnit", function(w, ut, vals)
        if t == nil then return hook(raw, w, ut, vals) end
        local n, nm = raw(w, ut, vals), nil
        if type(vals) == "table" then nm = vals.Name end
        if type(n) == "table" and (ut == t or (type(t) == "table" and nm ~= nil and t[nm] ~= nil) or nm == t) then
          hook[2](n, vals)
        end
        return n
      end)
    end
    if cfg.host then
      ok_t(Host.mount())
      fake:add_player(fake.local_player)
    end
    if opts == false then return engine, unhook end
    local ok, err
    if cfg.gm then
      ok, err = with_gm(function() return Boot.init(opts) end)
    else
      ok, err = Boot.init(opts)
    end
    ok_t(ok, err)
    cur_joy = engine.joysticks[1]
    return engine, unhook
  end

  local function adv(dt, n)
    local d = dt or DT
    for _ = 1, n or 1 do fake:advance_frame(d) end
  end

  local function send_cmd(msg, dt)
    fake:remote(CH.COMMAND):FireServer(assert(enc_env(msg)))
    if dt ~= nil then fake:advance_time(dt) end
  end

  local function latest_snap() return assert(HH.latest_snapshot_any(fake, fake.local_player)) end

  local function enter_select(color)
    send_cmd(H.enter_message(1, "enter-1"))
    send_cmd(H.select_color_message(2, "color-1", color or 3), SNAP_DT)
    return latest_snap()
  end

  local function drive_revive(wait_alive)
    local lim = Config.ARENA.WIDTH_M / Config.MOVEMENT.BASE_SPEED_MPS + 10
    if wait_alive then lim = Config.REVIVE.WAIT_MAX_S end
    for _ = 1, math.ceil(lim * Config.TICK_RATE / SNAP_TICKS) do
      fake:advance_time(SNAP_DT)
      local s = latest_snap()
      if s.local_player ~= nil and ((s.local_player.revive == nil) == (wait_alive == true)) then return s end
    end
    error("玩家未在预期时间内切换复活状态")
  end

  local function snap(seq, state, skill, score, dt, x, y, omit)
    fake:remote(CH.SNAPSHOT):FireAllClients(assert(enc_env(make_snap(seq, state, skill, score, x, y, omit))))
    if dt ~= nil then fake:advance_frame(dt) end
  end

  local function push_board(seq, board, ver, value)
    local w = assert(Protocol.encode(Protocol.new_message(MSG.LEADERBOARD, seq, {
      board = board, data_version = ver, entries = { { rank = 1, account_id = "acc-1", value = value } },
    })))
    fake:remote(CH.LEADERBOARD).OnClientEvent:Fire(w)
    return w
  end

  local function assert_no_subs()
    eq(0, rs.FrameUpdate:listener_count())
    for ch, rem in pairs(fake.remote_events) do
      if ch ~= CH.COMMAND then eq(0, rem.OnClientEvent:listener_count(), ch) end
    end
  end

  local function req(name, live)
    local n = engine:find(name)
    if live then n = engine:find_live(name) end
    return (assert(n, name))
  end

  local function click(name, live, mode)
    req(name, live).OnClicked:Fire(fake.local_player)
    if mode == "snap" then fake:advance_time(SNAP_DT) end
    if type(mode) == "number" then fake:advance_frame(mode) end
  end

  local function expect_ui(flat, live)
    for i = 1, #flat, 2 do
      local ref, exp = flat[i], flat[i + 1]
      local n, lbl = ref, tostring(ref)
      if type(ref) == "string" then n = engine:find(ref) end
      if type(ref) == "string" and live then n = engine:find_live(ref) end
      if exp == H.NIL then assert.is_nil(n, lbl) end
      if exp == "*" then assert.is_not_nil(n, lbl) end
      if type(exp) == "table" and exp ~= H.NIL then assert_fields(assert(n, lbl), exp, lbl) end
      if type(exp) == "boolean" then eq(exp, assert(n, lbl).Visible, lbl) end
      if type(exp) == "string" and exp ~= "*" then eq(exp, assert(n, lbl).Text, lbl) end
    end
  end

  local function collect_cmds(msg_type)
    local out = {}
    fake:remote(CH.COMMAND).OnServerEvent:Connect(function(_, payload)
      local m = Protocol.decode(payload)
      if m ~= nil and (msg_type == nil or m.type == msg_type) then out[#out + 1] = m end
    end)
    return out
  end

  local function mount_joystick(with_snap)
    local dirs = {}
    boot(false)
    fake:remote(CH.COMMAND).OnServerEvent:Connect(function(_, payload)
      local m = assert(Protocol.decode(payload))
      if m.type == MSG.DIRECTION_INPUT then dirs[#dirs + 1] = { m.direction_x, m.direction_y } end
    end)
    ok_t(Boot.init(ACC_AUTO))
    cur_joy = assert(engine.joysticks[1])
    assert.is_false(cur_joy.Visible)
    if with_snap then snap(1) end
    return cur_joy, dirs, req("joystick_move_knob")
  end

  local OPS = {
    b = boot, s = snap, c = click, a = adv, u = expect_ui, p = push_board, e = enter_select, r = drive_revive,
    cmd = send_cmd, hd = Host.dispose, bd = Boot.dispose,
  }

  local function go(...)
    for i = 1, select("#", ...) do
      local op = select(i, ...)
      local k, j = op[1], cur_joy
      if OPS[k] ~= nil then OPS[k](table.unpack(op, 2, 9)) end
      if k == "hm" then ok_t(Host.mount()) end
      if k == "bi" then ok_t(Boot.init(op[2])) end
      if k == "t" then fake:advance_time(op[2]) end
      if k == "add" then fake:add_player(op[2]) end
      if k == "rem" then fake:remove_player(op[2]) end
      if k == "f" then op[2]:Fire(table.unpack(op, 3, 5)) end
      if k == "m" then op[2][op[3]](op[2], table.unpack(op, 4, 6)) end
      if k == "td" or k == "tb" then
        j.OnTouchBegan:Fire({ TouchID = op[2], BeganPosition = { x = op[3] or 100, y = op[4] or 100 } })
      end
      if k == "td" or k == "tm" then
        local mx = op[3] or (100 + j.Size.x * 0.5)
        j.OnTouchMoved:Fire({ TouchID = op[2], MovedPosition = { x = mx, y = op[4] or 100 } })
      end
      if k == "te" then j.OnTouchEnded:Fire(op[2]) end
    end
  end

  it("入口挂载、envelope 拒错版本、ENTER_ROOM 重试、Host 生命周期、LOADING/Task/零 GM 与复活闭环", function()
    boot(false)
    package.loaded["server.main"], package.loaded["client.main"] = nil, nil
    ok_t(require("server.main"))
    same({ 1, 0 }, lcounts(fake.heartbeat, rs.FrameUpdate))
    ok_t(require("client.main"))
    same({ 1, 1, "EUIImage", true, true }, {
      rs.FrameUpdate:listener_count(), #engine.joysticks,
      engine.joysticks[1].unit_type, Boot.view() ~= nil, Boot.input() ~= nil,
    })
    go(
      { "u", { "color_title", "*", "stat_score_caption", "*" } },
      { "hd" }, { "b", ACC, { host = true } }, { "e", 5 }, { "t", SNAP_DT }
    )
    local out = fake:outbound(CH.SNAPSHOT)
    local env, view = out[#out].payload, assert(Boot.view())
    local t0 = view.latest_tick
    same({ "table", Protocol.VERSION, "string", MSG.SNAPSHOT }, {
      type(env), env.version, type(env.wire), assert(Protocol.decode(env)).type,
    })
    fake:remote(CH.SNAPSHOT):FireAllClients({ version = Protocol.VERSION + 1, wire = env.wire })
    ok_t(view.latest_tick == t0 and engine.camera ~= nil)

    local orig_lp, store = fake.local_player, fake:account_store()

    local function remount(p, rec)
      go({ "hd" }, { "bd" })
      if p ~= nil then
        fake:set_player(p)
        ps.LocalPlayer = p
      end
      if rec ~= nil then store.data["acc-1"] = rec end
      ok_t(Host.mount())
    end

    local function join_as(acc, color)
      local p = fake:make_player(acc)
      fake:set_player(p)
      fake:add_player(p)
      eq(acc, assert(enter_select(color).local_player).account_id)
      return p
    end

    go({ "hd" }, { "bd" }, { "rem", orig_lp }, { "bi", AUTO }, { "add", orig_lp }, { "hm" })
    local v2, enters = assert(Boot.view()), collect_cmds(MSG.ENTER_ROOM)
    assert.is_nil(v2.local_player)
    for _, st in ipairs({ { 0.5, 0 }, { 0.2, 1 } }) do
      adv(st[1])
      eq(st[2], #enters)
    end
    ok_t(assert(Boot.input()):select_color(4))
    go({ "t", SNAP_DT }, { "a", 0.7, 2 })
    ok_t(assert(v2.local_player).account_id == "acc-1" and #v2.snakes >= 1 and #enters == 1)

    remount(nil, HH.make_account_record(20, 100, nil, 0, 0))
    eq("loaded", Host.get_account_status("acc-1"))
    local first, n0 = enter_select(2), #fake:outbound(CH.SNAPSHOT)
    ok_t(first.local_player ~= nil and first.local_player.revive == nil and H.find_snake(latest_snap(), "acc-1") ~= nil)
    go({ "f", orig_lp.LoseClient }, { "rem", orig_lp }, { "t", SNAP_DT })
    ok_t(#fake:outbound(CH.SNAPSHOT) > n0 and H.find_snake(latest_snap(), "acc-1") == nil)
    local gm_s = orig_lp:GetCustomEventSignal(Config.EVENTS.GM)
    same({ 1, 1, 0, 0 }, lcounts(fake.heartbeat, ps.PlayerAdded, orig_lp.LoseClient, gm_s))
    local p_new = join_as("acc-new", 5)
    ok_t(Host.mount())
    eq(1, fake.heartbeat:listener_count())
    Host.dispose()
    eq(0, fake.heartbeat:listener_count())

    local cold = fake:make_player("cold-first")
    go({ "rem", p_new }, { "hm" }, { "add", cold }, { "f", cold.LoseClient }, { "rem", cold })
    same({ 1, 1, 0 }, lcounts(fake.heartbeat, ps.PlayerAdded, cold.LoseClient))
    fake:remove_player(join_as("cold-late-joiner", 8))

    local ep = coroutine.create(function() end)
    debug.setmetatable(ep, { __index = {
      UserId = "aV4hRPE8g+TBOOTX", LoseClient = FakeServices.Signal.new(),
      GetCustomEventSignal = function() return FakeServices.Signal.new() end,
    } })
    same({ "thread", "aV4hRPE8g+TBOOTX" }, { type(ep), ep.UserId })
    remount(ep)
    go({ "add", ep }, { "bi" })
    local sp, tok = enter_select(4), "_b64_YVY0aFJQRThnK1RCT09UWA"
    eq(tok, assert(sp.local_player).account_id)
    local ep_sn = assert(H.find_snake(sp, tok))
    assert_fields(ep_sn, { kind = Protocol.ENTITY_KINDS.PLAYER, entity_id = sp.local_player.entity_id })
    local v3 = assert(Boot.view())
    ok_t(#v3.snakes >= 1 and v3.local_player ~= nil)

    local sent = false
    store.on_call = function(op)
      if op == "GetAsync" and not sent then
        sent = true
        go(
          { "cmd", H.enter_message(1, "enter-during-loading") },
          { "cmd", H.select_color_message(2, "color-during-loading", 3) }
        )
      end
    end
    fake:remove_player(ep)
    remount(orig_lp)
    fake:add_player(orig_lp)
    same({ true, "loaded" }, { sent, Host.get_account_status("acc-1") })
    store.on_call = nil
    fake:advance_time(SNAP_DT)
    local during, loaded = latest_snap(), enter_select(3)
    ok_t(during.local_player == nil and #during.snakes == 0 and loaded.local_player ~= nil and #loaded.snakes >= 1)

    local rev_s, min_depth, calls = fake:ordered_store("snake_revives"), math.huge, 0

    local function obs() calls, min_depth = calls + 1, math.min(min_depth, fake.task_service.depth) end
    store.on_call, rev_s.on_call = obs, obs
    remount(nil, HH.make_account_record(0, Config.REVIVE.PARADISE_COIN_REVIVE_PRICE, nil, 0, 0))
    go({ "e", 4 }, { "r" }, { "cmd", H.choose_revive_message(3, "revive-1", Protocol.REVIVE_MODES.PARADISE_COIN), DT })
    ok_t(calls > 0 and fake.task_service.spawn_calls > 0 and min_depth >= 1)

    store.on_call, rev_s.on_call = nil, nil
    fake:remove_player(orig_lp)
    remount(nil, HH.make_account_record(20, 100, nil, 0, 0))
    fake:add_player(orig_lp)
    local s0 = enter_select(7)
    local eid, score0, events, revives = s0.snakes[1].entity_id, s0.snakes[1].score, {}, {}
    fake:remote(CH.EVENT).OnClientEvent:Connect(function(p)
      for _, ev in ipairs(assert(Protocol.decode(p)).events) do events[#events + 1] = ev end
    end)
    fake:remote(CH.REVIVE).OnClientEvent:Connect(function(p) revives[#revives + 1] = assert(Protocol.decode(p)) end)
    assert.is_nil(fake.remote_events[DevConfig.GM_CHANNEL])
    for _, pl in ipairs({
      { action = "score.set", target_id = eid, x_m = 12.5, y_m = -4.5, value = 999, text = "GM" },
      "not-a-table", { action = "score.set", unknown = 1 },
      { action = "bad action!" }, { action = "score.set", x_m = 101 }, {},
    }) do gm_s:Fire(pl) end
    fake:advance_time(DT)
    same({ 0, score0 }, { #events, latest_snap().snakes[1].score })
    send_cmd(H.gm_message(3, "forged-gm", "score.set", { target_id = eid, value = 999 }), DT)
    local s_forge = assert(HH.find_snake_by_account(latest_snap(), "acc-1"))
    local h0 = s_forge.heading_rad
    same({ 0, score0 }, { #events, s_forge.score })
    send_cmd(H.direction_message(3, -math.sin(h0), math.cos(h0)), SNAP_DT)
    local latest = latest_snap()
    ok_t(latest.type == MSG.SNAPSHOT and assert(HH.find_snake_by_account(latest, "acc-1")).heading_rad ~= h0)

    local dead = drive_revive()
    ok_t(assert(dead.local_player).account_id == "acc-1" and dead.local_player.revive ~= nil)
    for _, c in ipairs({ { 4, "revive-free-1", false }, { 5, "revive-after-auto", true } }) do
      if c[3] then
        assert.is_not_nil(drive_revive(true))
        eq(1, #revives)
      end
      send_cmd(H.choose_revive_message(c[1], c[2], Protocol.REVIVE_MODES.FREE), DT)
      assert_fields(revives[#revives], {
        type = MSG.REVIVE_RESULT, request_id = c[2], mode = Protocol.REVIVE_MODES.FREE,
        ok = false, reason = Protocol.REJECTION_REASONS.INVALID_STATE,
      })
    end
  end)

  it("摇杆生命周期/限频归零、5 种相机映射、10 技能中文名幂等与 7 档画幅圆钮内弦", function()
    local joy, dirs, knob = mount_joystick(true)
    local center, vis, fired = knob.Position, {}, false
    go({ "td", 7 })
    Boot.on_message(function() vis[#vis + 1] = joy.Visible end)
    intercept(engine.camera, function()
      if not fired then
        fired = true
        go({ "s", 2, "revive" }, { "s", 3 })
      end
    end, "Pitch")
    adv()
    same({ { true, true }, { { -1, 0 }, { 0, 0 } }, center }, { vis, dirs, knob.Position })
    go({ "tm", 7, 20, 100 }, { "te", { TouchID = 7 } }, { "td", 8 })
    same({ { -1, 0 }, { 0, 0 }, { -1, 0 } }, dirs)

    joy, dirs = mount_joystick(true)
    go(
      { "td", 7 }, { "s", 2, "revive", nil, nil, DT * 2 }, { "u", { joy, false } }, { "s", 3 },
      { "tb", 8, 120, 90 }, { "tm", 8, 120, 90 + joy.Size.y },
      { "tm", 7, 20, 90 }, { "te", { TouchID = 7 } }, { "tm", 8, 20, 90 }
    )
    same({ true, { { -1, 0 }, { 0, 0 }, { 0, -1 }, { 1, 0 } } }, { joy.Visible, dirs })

    joy, dirs, knob = mount_joystick(false)
    go({ "td", 7 })
    eq(0, #dirs)
    snap(1)
    center = knob.Position
    go({ "td", 8 })
    ok_t(Boot.dispose())
    ok_t(Boot.dispose())
    same({ { { -1, 0 }, { 0, 0 } }, center }, { dirs, knob.Position })
    ok_t(Boot.init(ACC_AUTO))
    cur_joy = engine.joysticks[2]
    go({ "s", 1 }, { "td", 9 }, { "f", joy.OnTouchEnded, { TouchID = 8 } })
    same({ { -1, 0 }, { 0, 0 }, { -1, 0 } }, dirs)

    for _, st in ipairs({ "revive", "left" }) do
      joy, dirs, knob = mount_joystick(true)
      center = knob.Position
      go({ "td", 7 })
      ok_t(knob.Position.x > center.x, st)
      snap(2, st)
      same({ false, { { -1, 0 }, { 0, 0 } }, center }, { joy.Visible, dirs, knob.Position }, st)
      go({ "a", DT * 2 }, { "tm", 7, 10, 100 }, { "te", { TouchID = 7 } }, { "s", 3, st })
      same({ 2, center }, { #dirs, knob.Position }, st)
      go({ "s", 4 }, { "td", 8 })
      same({ true, { -1, 0 } }, { joy.Visible, dirs[3] }, st)
    end

    for _, c in ipairs({
      { "同拍限频", { { -1, 0 }, { 0, -1 } }, { { -1, 0 }, { 0, -1 }, { 0, 0 } },
        { { "td", 7 }, { "tm", 7, 100, 200 }, { "tm", 7, 10, 100 }, { "s", 2, "revive" } } },
      { "松手排队", { { -1, 0 }, { 0, -1 } }, { { -1, 0 }, { 0, -1 }, { 0, 0 } }, {
        { "td", 7 }, { "tm", 7, 100, 200 }, { "te", { TouchID = 7 } },
        { "s", 2, "revive" }, { "te", { TouchID = 7 } },
      } },
      { "无 TouchID", nil, { { -1, 0 }, { 0, 0 } },
        { { "td", nil }, { "te", nil }, { "te", {} }, { "s", 2, "revive" } } },
    }) do
      joy, dirs = mount_joystick(true)
      go(table.unpack(c[4]))
      if c[2] ~= nil then same(c[2], dirs, c[1]) end
      adv()
      same(c[3], dirs, c[1])
      adv()
      eq(#c[3], #dirs, c[1])
    end

    go({ "b", false }, { "hm" })
    local sent, enters = collect_cmds(), 0
    ok_t(Boot.init(AUTO))
    joy = assert(engine.joysticks[1])
    assert_fields(joy, { unit_type = "EUIImage", TouchEnabled = false, SwallowTouchEnabled = true })
    eq(joy, req("joystick_move_knob").Parent)
    for _, m in ipairs(sent) do
      if m.type == MSG.ENTER_ROOM then enters = enters + 1 end
    end
    eq(1, enters)
    go({ "s", 1 }, { "u", { joy, VT_ON } })

    local function last_of(t)
      for i = #sent, 1, -1 do
        if sent[i].type == t then return sent[i] end
      end
    end

    local cx, cy, rad = joy.Position.x + joy.Size.x * 0.5, joy.Position.y + joy.Size.y * 0.5, joy.Size.x * 0.5

    local function fire_touch(sig, f)
      for _, k in ipairs({ "BeganPosition", "MovedPosition", "EndedPosition" }) do
        if f[k] ~= nil then fake:tag_engine_type(f[k], "FVector2") end
      end
      fake:tag_engine_type(f, "EUITouchInfo")
      fake:with_engine_type(function() sig:Fire(f) end)
    end

    fire_touch(joy.OnTouchBegan, { BeganPosition = { x = cx, y = cy }, TouchID = 7 })
    local rot_cf = { RightVector = { x = 0, y = 0, z = -1 }, LookVector = { x = -0.8, y = -0.6, z = 0 } }
    local bad_cf = { RightVector = { x = math.huge, y = 0, z = 0 }, LookVector = { x = 0, y = -0.8, z = -0.6 } }
    for _, c in ipairs({
      { rad, 0, -1, 0, false }, { 0, rad, 0, -1, true },
      { rad, 0, 0, -1, true, rot_cf }, { 0, rad, -1, 0, true, rot_cf }, { 0, rad, 0, -1, true, bad_cf, true },
    }) do
      if c[5] then adv() end
      if c[7] then
        for i = #sent, 1, -1 do sent[i] = nil end
      end
      if c[6] ~= nil then engine.camera.CFrame = c[6] end
      fire_touch(joy.OnTouchMoved, {
        BeganPosition = { x = cx, y = cy }, MovedPosition = { x = cx + c[1], y = cy + c[2] }, TouchID = 7,
      })
      local dm = assert(last_of(MSG.DIRECTION_INPUT))
      assert_fields(dm, { direction_x = H.near(c[3], 1e-6), direction_y = H.near(c[4], 1e-6) })
    end
    adv()
    fire_touch(joy.OnTouchEnded, { EndedPosition = { x = cx, y = cy + rad }, TouchID = 7 })
    assert_fields(assert(last_of(MSG.DIRECTION_INPUT)), { direction_x = 0, direction_y = 0 })

    expect_ui({
      "btn_cast_skill", {
        unit_type = "EUIImage", Anchor = { x = 0, y = 0 }, Image = "official://image/10059",
        Position = { x = 1168, y = 16 }, Size = { x = 80, y = 80 }, TouchEnabled = false,
      },
      "btn_cast_skill_text", { Text = "无技能", FontSize = 16 },
    })
    local sp = make_snap(2, nil, SKILLS.INK_BOMB, 10)
    sp.pickups, sp.local_player.gold_beans, sp.local_player.paradise_coins = { H.food5_pickup() }, 20, 50
    fake:remote(CH.SNAPSHOT):FireAllClients(assert(enc_env(sp)))
    go(
      { "a" }, { "u", { "btn_cast_skill", { TouchEnabled = true }, "btn_cast_skill_text", "释放\n墨汁炸弹" } },
      { "c", "btn_cast_skill" }
    )
    eq(SKILLS.INK_BOMB, assert(last_of(MSG.CAST_SKILL)).skill)
    ok_t(#engine.render_units >= 2 and engine.camera.CFrame ~= nil)

    local counts = {}
    local _, unhook = boot(AUTO, { "btn_cast_skill_text", function(n)
      intercept(n, function(k) counts[k] = (counts[k] or 0) + 1 end)
    end })
    unhook()
    local btn, lbl, seq = req("btn_cast_skill"), req("btn_cast_skill_text"), 10
    same({ false, "无技能" }, { btn.TouchEnabled, lbl.Text })
    for _, c in ipairs({
      { nil, "无技能", false, 0 }, { SKILLS.INK_BOMB, "释放\n墨汁炸弹", true, 1 }, { SKILLS.FIRE_RING, "释放\n火环", true, 1 },
      { SKILLS.MUD_SWAMP, "释放\n泥巴沼泽", true, 1 }, { SKILLS.AUTO_TURRET, "释放\n自动炮台", true, 1 },
      { SKILLS.SCALPEL, "释放\n手术刀", true, 1 }, { SKILLS.GOLDEN_BELL, "释放\n金钟罩", true, 1 },
      { SKILLS.VACUUM, "释放\n吸尘器", true, 1 }, { SKILLS.SPEED_BOOTS, "释放\n飞毛腿", true, 1 },
      { SKILLS.GIANTIZE, "释放\n巨大化", true, 1 }, { SKILLS.DISGUISE_MINE, "释放\n伪装地雷", true, 1 },
      { nil, "无技能", false, 1 },
    }) do
      local before = counts.Text or 0
      for i = 1, 3 do
        seq = seq + 1
        snap(seq, nil, c[1], 10, DT)
        same({ c[3], c[2], before + c[4] }, { btn.TouchEnabled, lbl.Text, counts.Text or 0 }, c[2] .. i)
      end
    end

    local valid = {}
    for _, sz in pairs(UiTokens.FONT_SIZE) do valid[sz] = true end
    for _, vp in ipairs({
      { 1920, 1080 }, { 1920, 1440 }, { 1920, 1199 }, { 2280, 1080 }, { 2402, 1080 }, { 720, 1280 }, { 1280, 720 },
    }) do
      engine.resolution.x, engine.resolution.y = vp[1], vp[2]
      adv(DT, 30)
      local fs, r = lbl.FontSize, math.min(btn.Size.x, btn.Size.y) * 0.5
      ok_t(valid[fs] == true and fs >= 16 and fs * 4 <= 2 * math.sqrt(r * r - fs * fs))
    end
  end)

  it("EUI 左下原点/九宫格、4 档视口重排、按钮流/#101、五态互斥与手动榜单", function()
    boot()
    assert.is_not_nil(Boot.create_hud())
    local first, frame = engine.nodes[1], UiLayout.new_frame()
    ok_t(UiLayout.compute_into(1280, 720, frame))
    assert_fields(frame.hud_card, { x = 32, y = 136, w = 176, h = 132 })
    assert_fields(first, { unit_type = "EUIImage", Anchor = { x = 0, y = 0 } })
    rect(first, frame.hud_card, 720, "HUD 底板")
    assert.is_not_nil(Boot.create_color_panel())
    expect_ui({ "color_1_swatch", { Color = rgba_t({ 230, 57, 70 }) }, "color_1_button", { TouchEnabled = true } })
    for _, n in ipairs(engine.nodes) do
      if n.Anchor ~= nil then same({ x = 0, y = 0 }, n.Anchor, n.Name) end
      if n.StretchArea ~= nil then
        assert.is_false(n.StretchAreaPercentEnabled, n.Name)
        ok_t(n.StretchArea.x + n.StretchArea.y <= math.floor(n.Size.y * 0.8), n.Name)
        ok_t(n.StretchArea.z + n.StretchArea.w <= math.floor(n.Size.x * 0.8), n.Name)
      end
    end
    local hud_card = req("hud_card_bg")
    local m = math.min(UiTokens.STRETCH.HUD_CARD.top, math.floor(hud_card.Size.y * 0.4))
    assert_fields(hud_card.StretchArea, { x = m, y = m })

    boot(ACC_AUTO, { res = { x = 0, y = 0 } })
    local init_n, vf = #engine.nodes, UiLayout.new_frame()
    local rects = {
      "joystick_move", "joystick", "btn_cast_skill", "skill_button", "btn_toggle_leaderboard", "leaderboard_toggle",
      "hud_card_bg", "hud_card", "hud_status_bg", "hud_status", "hud_skill_bg", "hud_skill",
    }
    local inside = {
      "stat_score_caption", "hud_card_bg", "revive_countdown_caption", "revive_modal_bg",
      "color_1_button", "color_modal_bg", "color_4_button", "color_modal_bg",
      "leaderboard_kills_title", "leaderboard_modal_bg", "leaderboard_revives_title", "leaderboard_modal_bg",
    }
    for _, vp in ipairs({
      { 1280, 720, false, 12 }, { 1920, 1080, false, 16 }, { 720, 1280, true, 12 }, { 960, 540, false, 12 },
    }) do
      local sw, sh, portrait, font = vp[1], vp[2], vp[3], vp[4]
      engine.resolution.x, engine.resolution.y = sw, sh
      adv(DT, 30)
      eq(init_n, #engine.nodes)
      ok_t(UiLayout.compute_into(sw, sh, vf))
      ok_t(vf.scale >= UiLayout.MIN_SCALE and vf.scale <= UiLayout.MAX_SCALE and vf.is_portrait == portrait)
      for i = 1, #rects, 2 do rect(engine:find(rects[i]), vf[rects[i + 1]], sh, rects[i]) end
      local cap = req("stat_score_caption")
      ok_t(cap.FontSize == font and req("revive_countdown_caption").FontSize >= 12)
      ok_t(math.abs(rect(cap).x - (vf.hud_card.x + vf.hud_pad)) <= 0.51)
      for i = 1, #inside, 2 do
        local a, b = rect(req(inside[i])), rect(req(inside[i + 1]))
        ok_t(a.x >= b.x - 0.51 and a.y >= b.y - 0.51, inside[i])
        ok_t(a.x + a.w <= b.x + b.w + 0.51 and a.y + a.h <= b.y + b.h + 0.51, inside[i])
      end
      for _, pair in ipairs({
        { "color_1_button", "color_4_button" }, { "leaderboard_kills_title", "leaderboard_revives_title" },
      }) do
        local r1, r2 = rect(req(pair[1])), rect(req(pair[2]))
        if portrait then
          ok_t(math.abs(r1.x - r2.x) <= 0.51 and r2.y < r1.y)
        else
          ok_t(math.abs(r1.y - r2.y) <= 0.51 and r2.x > r1.x)
        end
      end
    end

    fake:account_store().data["acc-1"] = HH.make_account_record(50, 100, nil, 0, 0)
    fake.commodity_service.auto_complete = true
    boot(AUTO, { host = true })
    local n_init = #engine.nodes
    go(
      { "u", { "leaderboard_title", false, "hud_card_bg", false, "btn_cast_skill", false,
        "joystick_move", false, "hud_status_bg", false } },
      { "c", "color_3_button", false, "snap" }
    )
    eq(n_init, #engine.nodes)
    go(
      { "u", { "color_title", false, "stat_score_caption", true, "leaderboard_title", false,
        "btn_toggle_leaderboard", true, "hud_card_bg", true, "btn_cast_skill", true,
        "joystick_move", true, "hud_status_bg", true,
        "status_protection_name", true, "status_protection_time", true } },
      { "c", "btn_toggle_leaderboard", false, DT }, { "u", { "leaderboard_title", true } },
      { "r" }, { "a" },
      { "u", { "revive_countdown_caption", true, "leaderboard_title", false,
        "btn_toggle_leaderboard", false, "revive_shop_SNAKE_BODY_button", { TouchEnabled = true } } },
      { "c", "revive_shop_SNAKE_BODY_button", false, "snap" },
      { "u", { "revive_shop_SNAKE_BODY_level", "1/99", "revive_gold_beans_value", H.NIL,
        "revive_mode_paradise_coin_button", { TouchEnabled = true } } },
      { "c", "revive_mode_paradise_coin_button", false, "snap" },
      { "u", { "revive_countdown_caption", false } }
    )
    ok_t(Host.refresh_leaderboard(Protocol.LEADERBOARD_BOARDS.REVIVES))
    go(
      { "c", "btn_toggle_leaderboard" }, { "c", "leaderboard_tab_revives" },
      { "u", { "leaderboard_revives_row_1_value", "1" } }, { "hd" }, { "rem", fake.local_player }
    )

    local max_up = {
      SNAKE_BODY = Config.PERMANENT_UPGRADES.SNAKE_BODY.MAX_LEVELS,
      SPEED = 0, SIZE = 0, MAGNET = 0, REVIVE_TIME_CARD = 0,
    }
    fake:account_store().data["acc-1"] = HH.make_account_record(50, 100, max_up, 0, 0)
    boot(AUTO, { host = true })
    local purchases = collect_cmds(MSG.PURCHASE_REQUEST)
    go(
      { "e", 6 }, { "r" },
      { "u", { "revive_shop_SNAKE_BODY_button", { TouchEnabled = false }, "revive_shop_SNAKE_BODY_level", "99/99" } },
      { "c", "revive_shop_SNAKE_BODY_button" }, { "t", DT }
    )
    eq(0, #purchases)

    boot(ACC_AUTO, { gm = true })
    local joy, skill = req("joystick_move"), req("btn_cast_skill")
    local modals = { "color_modal_mask", "revive_modal_mask", "hud_card_bg", "leaderboard_modal_mask", "gm_drawer" }
    local sent, nodes = collect_cmds(), #engine.nodes

    local function assert_mode(expected)
      for i, name in ipairs(modals) do eq(i == expected, req(name).Visible, name) end
      local st = VT_OFF
      if expected == 3 then st = VT_ON end
      expect_ui({ joy, st, skill, st })
      if expected ~= 3 then
        local n0 = #sent
        go({ "tb", 42, 0, 0 }, { "tm", 42, 200, 0 }, { "f", skill.OnClicked, fake.local_player })
        eq(n0, #sent)
      end
    end

    assert_mode(1)
    for _, step in ipairs({
      { 3, { "s", 1, nil, SKILLS.INK_BOMB } }, { 5, { "c", "gm_toggle" } },
      { 4, { "c", "btn_toggle_leaderboard" } }, { 4, { "c", "gm_toggle" } },
      { 2, { "s", 2, "revive" } }, { 2, { "c", "btn_toggle_leaderboard" } },
      { 3, { "s", 3, nil, SKILLS.INK_BOMB } },
    }) do
      go(step[2])
      assert_mode(step[1])
    end
    eq(nodes, #engine.nodes)

    go({ "c", "gm_toggle" }, { "u", { "gm_drawer", true } })
    for _, blk in ipairs({
      { "gm_drawer", "leaderboard_modal_mask", { "c", "btn_toggle_leaderboard" } },
      { "leaderboard_modal_mask", "revive_modal_mask", { "s", 4, "revive" } },
    }) do
      local fh = fail_on(req(blk[1]), "Visible", "hide")
      go(blk[3], { "u", { blk[1], true, blk[2], false } })
      fh.allow()
      go({ "a", 1 / 60 }, { "u", { blk[1], false, blk[2], true } })
    end

    boot(ACC_AUTO)
    local auto_mask, count = req("leaderboard_modal_mask"), #engine.nodes
    local manual = assert(Boot.create_leaderboard_panel(engine.root))
    local manual_mask = engine.nodes[count + 1]
    assert_fields(manual_mask, { Name = "leaderboard_modal_mask", Visible = false })
    go({ "s", 1 }, { "c", "btn_toggle_leaderboard" }, { "p", 1, "kills", 2, 17 })
    same({ true, "17", 17, false }, {
      auto_mask.Visible, req("leaderboard_kills_row_1_value").Text,
      manual:view().boards_by_id.kills.entries[1].value, manual_mask.Visible,
    })
    go(
      { "c", "btn_toggle_leaderboard" }, { "m", manual, "set_visible", true },
      { "u", { manual_mask, true, auto_mask, false } }, { "s", 2 },
      { "u", { manual_mask, true, auto_mask, false } }
    )
    ok_t(Boot.dispose())
    for _, n in ipairs(engine.nodes) do ok_t(n.removed_from_parent) end
    manual:set_visible(false)
    ok_t(manual:view().visible)
  end)

  it("五面板自动挂载后 600 个 60 Hz 零脏帧累计堆增长不超过半 KB", function()
    boot(ACC_AUTO, { gm = true })
    local count, accepted = #engine.nodes, 0
    expect_ui({ "color_modal_mask", true })
    assert(Boot.on_message(function(m)
      if m.type == MSG.SNAPSHOT then accepted = accepted + 1 end
    end))
    for i = 1, 30 do
      snap(i, nil, nil, i, nil, 7, 9)
      adv(1 / 60, 6)
    end
    same({ 30, "30" }, { accepted, req("stat_score_value").Text })
    go(
      { "c", "gm_toggle" }, { "c", "gm_tab_body" }, { "u", { "gm_page_body", true, "gm_body_score_value", "30" } },
      { "c", "btn_toggle_leaderboard" }, { "p", 1, "kills", 1, 11 },
      { "u", { "leaderboard_kills_row_1_value", { Visible = true, Text = "11" } } },
      { "s", 31, "revive", nil, nil, nil, 7, 9 }, { "u", { "revive_modal_mask", true } },
      { "s", 32, nil, nil, 42, nil, 7, 9 }, { "u", { "stat_score_value", { Visible = true, Text = "42" } } }
    )
    same({ 32, count }, { accepted, #engine.nodes })

    local cam_w = fail_on(engine.camera, "Pitch", "count")
    adv(1 / 60, 600)
    local b_frames = cam_w.n
    local growth_kb = measure_gc_kb(adv, 1 / 60, 600)
    same({ b_frames + 600, 32, count, "42" }, { cam_w.n, accepted, #engine.nodes, req("stat_score_value").Text })
    ok_t(#engine.render_units > 0)
    ok_t(growth_kb <= 0.5, string.format("600 个零脏帧累计新增堆 %.3f KB", growth_kb))
  end)

  it("真实 10 Hz 快照在帧出口被接受并按需冲刷且面板零冗余写入", function()
    local accepted, checked_acc, checked_exits = 0, 0, 0
    local obs = observe_flushes(function()
      if accepted > checked_acc then checked_acc, checked_exits = accepted, checked_exits + 1 end
    end)
    boot(ACC_AUTO, { gm = true })
    obs.stop()
    local frame, wire_idx, in_frame, in_cam = 0, 0, 0, false
    assert(Boot.on_message(function(m)
      if m.type == MSG.SNAPSHOT then
        accepted = accepted + 1
        if in_cam then in_frame = in_frame + 1 end
      end
    end))
    local snap_n, warm_n, wires, ui_writes = 100, 10, {}, 0
    local remote, get_service = fake:remote(CH.SNAPSHOT).OnClientEvent, _G.game.GetService
    _G.World.CurrentCamera = nil
    local r_gs = patch(_G.game, "GetService", function(self, name)
      if name == "World" and #wires > 0 then
        frame = frame + 1
        if frame % 6 == 0 then
          wire_idx, in_cam = wire_idx + 1, true
          remote:Fire(wires[wire_idx])
          in_cam = false
        end
      end
      return get_service(self, name)
    end)
    local col, decode = count_color_new(), Protocol.decode

    local function bump_ui() ui_writes = ui_writes + 1 end
    for _, n in ipairs(engine.nodes) do intercept(n, bump_ui) end

    local function measure(revive, seq0)
      frame, wire_idx = 0, 0
      local state = nil
      if revive then state = "revive" end
      for i = 1, snap_n + warm_n do
        local sp = make_snap(seq0 + i, state, nil, 42, 7, 9)
        if revive then sp.local_player.revive.remaining_ticks = 89 - i % 2 end
        wires[i] = assert(enc_env(sp))
      end
      adv(1 / 60, warm_n * 6)
      local b_acc, b_exit, b_flush = accepted, checked_exits, obs.flushes
      local b_ui, b_col, b_nodes, b_ren, dec_kb = ui_writes, col.calls, #engine.nodes, #engine.render_units, 0
      Protocol.decode = function(wire)
        local b = collectgarbage("count")
        local msg, e = decode(wire)
        dec_kb = dec_kb + (collectgarbage("count") - b)
        return msg, e
      end
      local total_kb = measure_gc_kb(adv, 1 / 60, snap_n * 6)
      Protocol.decode = decode
      local exp_flush = 0
      if revive then exp_flush = snap_n end
      same(
        { snap_n, snap_n, exp_flush, (seq0 + snap_n + warm_n) * SNAP_TICKS, 0 },
        { accepted - b_acc, checked_exits - b_exit, obs.flushes - b_flush, Boot.view().latest_tick, in_frame }
      )
      same({ b_ui, b_col, b_nodes, b_ren }, { ui_writes, col.calls, #engine.nodes, #engine.render_units })
      local residual = total_kb - dec_kb
      ok_t(residual <= 0.5, string.format("总 %.3f / 解码 %.3f / 剩 %.3f KB", total_kb, dec_kb, residual))
      return string.format("%.3f / %.3f / %.3f", total_kb, dec_kb, residual)
    end

    snap(1, nil, nil, 42, nil, 7, 9)
    local stable = measure(false, 1)
    expect_ui({ "stat_score_value", "42", "gm_body_score_value", "42" })
    local rev_start = 2 + snap_n + warm_n
    snap(rev_start, "revive", nil, nil, nil, 7, 9)
    local flushed = measure(true, rev_start)
    expect_ui({ "revive_countdown_value", { Visible = true, Text = "3.0s" } })
    col.restore()
    r_gs()

    local summary_path = os.getenv("GITHUB_STEP_SUMMARY")
    if summary_path ~= nil then
      local summary = assert(io.open(summary_path, "a"))
      summary:write("\n10 Hz 堆增长 KB（总量 / 协议解码 / 其余）\n\n- 标量不变：", stable, "\n- 同文案冲刷：", flushed, "\n")
      summary:close()
    end
  end)

  it("技能文字与榜单触摸首次拒写后在下一帧恢复，同值快照不重复写入", function()
    boot(ACC_AUTO)
    local label, toggle = req("btn_cast_skill_text"), req("btn_toggle_leaderboard")
    local text = fail_on(label, "Text", "once")
    local touch = fail_on(toggle, "TouchEnabled", "once")
    snap(1, nil, SKILLS.INK_BOMB)
    same({ "无技能", false, 1, 1 }, { label.Text, toggle.TouchEnabled, text.n, touch.n })
    adv()
    same({ "释放\n墨汁炸弹", true, 2, 2 }, { label.Text, toggle.TouchEnabled, text.n, touch.n })
    snap(2, nil, SKILLS.INK_BOMB)
    same({ "释放\n墨汁炸弹", true, 2, 2 }, { label.Text, toggle.TouchEnabled, text.n, touch.n })
  end)

  it("拾取技能只更新技能键，榜单按钮和标签不重复写入", function()
    boot(ACC_AUTO)
    snap(1)
    local writes = {}
    local function record(field) writes[#writes + 1] = field end
    intercept(req("btn_toggle_leaderboard"), record)
    intercept(req("btn_toggle_leaderboard_text"), record)
    snap(2, nil, SKILLS.INK_BOMB)
    expect_ui({ "btn_cast_skill_text", "释放\n墨汁炸弹", "btn_toggle_leaderboard", VT_ON })
    same({}, writes)
    click("btn_toggle_leaderboard")
    eq("关闭榜单", req("btn_toggle_leaderboard_text").Text)
    same({ "Text" }, writes)
  end)

  it("技能文字写入失败期间切换技能，恢复时只应用最新值", function()
    boot(ACC_AUTO)
    snap(1)
    local label = req("btn_cast_skill_text")
    local text = fail_on(label, "Text", "once")
    snap(2, nil, SKILLS.INK_BOMB)
    eq("无技能", label.Text)
    snap(3, nil, SKILLS.FIRE_RING)
    adv()
    same({ "释放\n火环", 2 }, { label.Text, text.n })
  end)

  it("写拦截/重入/幂等缓存与恢复（14 项场景）", function()
    boot(ACC)
    local hud, color = assert(Boot.create_hud()), assert(Boot.create_color_panel())
    local score, cmask, ls, ss, sc = req("stat_score_value"), req("color_modal_mask"), nil, nil, nil

    local function src(v) return { local_entity_id = 7, snakes = { { entity_id = 7, score = v } } } end

    assert(Boot.on_message(function()
      hud:Update(src(41))
      ls = score.Text
    end))
    snap(1, nil, nil, nil, nil, 10, 20)
    same({ "41", "41" }, { ls, score.Text })
    intercept(engine.camera, function()
      hud:Update(src(42))
      color:set_visible(false)
      ss, sc = score.Text, cmask.Visible
    end, "Pitch")
    adv(1 / 60)
    same({ "42", false, "42", false }, { ss, sc, score.Text, cmask.Visible })
    ok_t(Boot.dispose())
    local writes = 0
    for _, n in ipairs(engine.nodes) do
      ok_t(n.removed_from_parent)
      intercept(n, function() writes = writes + 1 end)
    end
    for _, p in ipairs({ hud, color }) do
      p:Update(src(99))
      p:set_visible(p == color)
      ok_t(p:Relayout(720, 1280))
    end
    go({ "bi", ACC }, { "a", 1 / 60 })
    eq(0, writes)

    boot(ACC)
    local r1, disposed = {}, false
    assert(Boot.on_message(function(m)
      r1[#r1 + 1] = m.seq
      if m.seq == 1 then snap(2) end
      if m.seq ~= 1 then disposed = Boot.dispose() end
    end))
    snap(1)
    same({ 1 }, r1)
    local panel, err = Boot.create_hud()
    same({ { 1, 2 }, true, true, "panel_disposed", nil }, {
      r1, disposed, req("hud_card_bg").removed_from_parent, err, panel,
    })

    go({ "b", ACC_AUTO }, { "u", { "color_modal_mask", true, "hud_card_bg", false, "joystick_move", false } })
    local parent, manual = {}, nil
    local mhud = assert(Boot.create_hud(parent))
    for _, n in ipairs(engine.nodes) do
      if n.Name == "hud_card_bg" and n.Parent == parent then manual = n end
    end
    go({ "m", mhud, "set_visible", true }, { "a", 1 / 60 }, { "u", { assert(manual), true } })
    local fh = fail_on(manual, "Visible", "hide", "引擎拒绝隐藏独立 HUD")
    go(
      { "m", mhud, "set_visible", false }, { "a", 1 / 60 }, { "s", 1, nil, nil, nil, 1 / 60 },
      { "u", { "color_modal_mask", false, "hud_card_bg", true, "joystick_move", VT_ON, manual, true } }
    )
    ok_t(fh.n > 0)
    fh.allow()
    go({ "m", mhud, "set_visible", false }, { "u", { manual, false } })

    boot(ACC)
    local r2 = {}
    assert(Boot.on_message(function(m)
      r2[#r2 + 1] = m.seq
      if m.seq == 1 then
        for s = 1, 3 do snap(s) end
      elseif m.seq == 2 then
        for s = 4, 5 do snap(s) end
      elseif m.seq == 4 then
        Boot.dispose()
      end
    end))
    snap(1)
    for _, exp in ipairs({ { 1 }, { 1, 2, 3 }, { 1, 2, 3, 4 } }) do
      same(exp, r2)
      if #exp < 4 then adv(1 / 60) end
    end
    assert.is_nil(Boot.view())
    ok_t(Boot.init(ACC))
    assert(Boot.on_message(function(m) r2[#r2 + 1] = m.seq end))
    adv(1 / 60)
    same({ 1, 2, 3, 4 }, r2)

    local allow = false
    boot(ACC_AUTO, function(raw, w, ut, vals)
      if vals.Name == "hud_card_bg" or (vals.Name == "btn_cast_skill" and not allow) then return nil end
      return raw(w, ut, vals)
    end)
    go({ "u", { "btn_cast_skill", H.NIL } }, { "s", 1, nil, SKILLS.INK_BOMB }, { "c", "btn_toggle_leaderboard" })
    allow = true
    go(
      { "a", 1.01 },
      { "u", { "hud_card_bg", H.NIL, "btn_cast_skill", VT_OFF, "btn_cast_skill_text", "释放\n墨汁炸弹" } },
      { "c", "btn_toggle_leaderboard" },
      { "u", { "btn_cast_skill", VT_ON, "btn_cast_skill_text", "释放\n墨汁炸弹" } }
    )

    for _, cancel in ipairs({ false, true }) do
      go({ "b", ACC_AUTO }, { "s", 1 })
      local jfh = fail_on(req("joystick_move"), "Visible", "hide", "引擎拒绝隐藏摇杆")
      go({ "s", 2, "revive" }, { "u", { "joystick_move", V_ONLY, "hud_card_bg", false, "revive_modal_mask", false } })
      eq(1, jfh.n)
      if cancel then
        go(
          { "s", 3 },
          { "u", { "hud_card_bg", true, "btn_cast_skill", true, "revive_modal_mask", false, "joystick_move", VT_ON } }
        )
        local b0 = jfh.n
        adv(1 / 60)
        eq(b0, jfh.n)
      else
        jfh.allow()
        go({ "a", 1 / 60 }, { "u", { "joystick_move", VT_OFF, "hud_card_bg", false, "revive_modal_mask", true } })
        eq(2, jfh.n)
      end
    end

    local function with_obs(fn, ...)
      local obs = observe_flushes()
      local res = table.pack(pcall(fn, ...))
      obs.stop()
      ok_t(res[1], tostring(res[2]))
      return obs, table.unpack(res, 2, res.n)
    end

    local obs, joy, dirs, knob = with_obs(mount_joystick, true)
    local center, jw = knob.Position, {}
    go({ "td", 7 })
    intercept(joy, function(k, v)
      if k == "Visible" or k == "TouchEnabled" then jw[#jw + 1] = { k, v, obs.depth } end
    end)
    Boot.on_message(function(m)
      if m.seq == 2 then go({ "s", 3, "revive" }, { "s", 4 }) end
    end)
    snap(2)
    local b = obs.flushes
    go({ "a" }, { "u", { "revive_modal_mask", false, "joystick_move", VT_ON } })
    same({ b + 1, {}, center, { { -1, 0 }, { 0, 0 } } }, { obs.flushes, jw, knob.Position, dirs })
    go({ "tm", 7, 20, 100 })
    eq(2, #dirs)
    go({ "td", 8 }, { "s", 5, "revive" }, { "u", { "revive_modal_mask", true, "joystick_move", VT_OFF } })
    same({ b + 2, { { "Visible", false, 1 }, { "TouchEnabled", false, 1 } } }, { obs.flushes, jw })

    local obs2, score_d, rev_d = with_obs(boot, ACC_AUTO), {}, {}
    intercept(req("stat_score_value"), function(_, v)
      if v == "5" then score_d[#score_d + 1] = obs2.depth end
    end, "Text")
    intercept(req("revive_modal_mask"), function(_, v)
      if v == true then rev_d[#rev_d + 1] = obs2.depth end
    end, "Visible")
    local fb = obs2.flushes
    for _, c in ipairs({ { 1, nil, 1, score_d }, { 2, nil, 1, score_d }, { 3, "revive", 2, rev_d } }) do
      snap(c[1], c[2])
      same({ fb + c[3], { 1 } }, { obs2.flushes, c[4] })
    end

    boot(ACC_AUTO)
    local j2, s2, rec = req("joystick_move"), req("stat_score_value"), {}
    local old_s, sw, vw = s2.Text, fail_on(s2, "Text", "once"), fail_on(j2, "Visible", "once")
    assert.is_false(j2.Visible)
    Boot.on_message(function(m) rec[#rec + 1] = m.seq end)
    snap(1)
    same({ 1, 1, old_s, { 1 } }, { vw.n, sw.n, s2.Text, rec })
    snap(2, nil, nil, nil, nil, 11, 20)
    same({ 2, 2, "5", true, { 1, 2 } }, { vw.n, sw.n, s2.Text, j2.Visible, rec })

    local restore_gm = patch(DevConfig, "GM_ENABLED", false)
    go({ "b", ACC_AUTO }, { "u", { "gm_toggle", H.NIL, "gm_drawer", H.NIL } })
    same({ nil, false, "gm_disabled" }, {
      fake.remote_events[DevConfig.GM_CHANNEL], Boot.send_gm({ action = "quick.max" }),
    })
    for _, n in ipairs(engine.nodes) do assert.is_nil(string.match(n.Name, "^gm_"), n.Name) end
    restore_gm()

    local tracked = {
      "stat_score_value", "color_1_card", "gm_tab_attr", "gm_tab_attr_text",
      "gm_body_score_value", "gm_status", "leaderboard_tab_kills", "leaderboard_kills_row_1_value",
    }
    local counts, score_tw = {}, 0
    for _, n in ipairs(tracked) do counts[n] = 0 end
    local _, unhook_cu = boot(false, { counts, function(n, vals)
      local name = vals.Name
      intercept(n, function(k)
        counts[name] = counts[name] + 1
        if name == "stat_score_value" and k == "Text" then score_tw = score_tw + 1 end
      end)
    end })
    local col = count_color_new()
    local gm_ok, gm_err = pcall(with_gm, function()
      go(
        { "bi", ACC_AUTO }, { "u", { "gm_toggle", "*", "gm_drawer", "*" } },
        { "s", 1, nil, SKILLS.INK_BOMB, 10, DT }, { "s", 2, nil, SKILLS.INK_BOMB, 10, DT },
        { "c", "btn_toggle_leaderboard" }
      )
      assert.is_not_nil(fake.remote_events[DevConfig.GM_CHANNEL])
      local wire, before_c, tab = push_board(1, "kills", 1, 8), {}, req("leaderboard_tab_kills")
      expect_ui({ "leaderboard_kills_row_1_value", "8" })
      for _, k in ipairs(tracked) do before_c[k] = counts[k] end
      local cb = col.calls
      go(
        { "s", 3, nil, SKILLS.INK_BOMB, 10, DT }, { "s", 4, nil, SKILLS.INK_BOMB, 10, DT },
        { "f", fake:remote(CH.LEADERBOARD).OnClientEvent, wire },
        { "f", tab.OnClicked, fake.local_player }, { "f", tab.OnTouchEnded }
      )
      same({ before_c, cb }, { counts, col.calls })
      click("btn_toggle_leaderboard")
      local sb = score_tw
      go(
        { "s", 5, nil, SKILLS.INK_BOMB, 42, DT },
        { "u", { "stat_score_value", "42", "gm_body_score_value", "42" } }
      )
      eq(sb + 1, score_tw)
    end)
    unhook_cu()
    col.restore()
    ok_t(gm_ok, tostring(gm_err))

    boot(ACC_AUTO)
    col = count_color_new()
    local pal = UiTokens.COLOR
    local blue, press, dis = rgba_t(pal.BTN_BLUE), rgba_t(pal.BTN_BLUE_PRESS), rgba_t(pal.BTN_DISABLED)
    local sel, shop = req("color_1_button"), req("revive_shop_" .. Protocol.UPGRADES.SNAKE_BODY .. "_button")
    assert_fields(sel, { TouchEnabled = true, Color = blue })
    local sel_w, bc = fail_on(sel, "Color", "once"), col.calls
    sel.OnTouchBegan:Fire()
    same({ 1, blue }, { sel_w.n, sel.Color })
    sel.OnTouchBegan:Fire()
    same({ 2, bc + 2, press }, { sel_w.n, col.calls, sel.Color })
    snap(1, "revive")
    assert_fields(sel, { TouchEnabled = false, Color = dis })
    bc = col.calls
    sel.OnTouchEnded:Fire()
    same({ 3, bc }, { sel_w.n, col.calls })
    expect_ui({
      "revive_mode_keep_revive_button", { TouchEnabled = false, Color = dis },
      shop, { TouchEnabled = true, Color = blue },
    })
    local shop_w = fail_on(shop, "Color", "count")
    go({ "f", shop.OnTouchBegan }, { "f", shop.OnTouchEnded }, { "f", shop.OnTouchEnded })
    same({ 0, bc, blue }, { shop_w.n, col.calls, shop.Color })
    col.restore()

    local tw = { revive_countdown_caption = 0, revive_shop_title = 0 }
    boot(ACC_AUTO, { tw, function(n, vals)
      local name = vals.Name
      if n.Text ~= nil and n.Text ~= "" then tw[name] = tw[name] + 1 end
      intercept(n, function()
        tw[name] = tw[name] + 1
        if name == "revive_shop_title" and tw[name] == 1 then error("引擎拒绝文案") end
      end, "Text")
    end })
    expect_ui({ "revive_countdown_caption", "复活倒计时", "revive_shop_title", "" })
    same({ revive_countdown_caption = 1, revive_shop_title = 1 }, tw)
    go({ "a", 1 / 60 }, { "u", { "revive_shop_title", "复活商城" } })
    same({ revive_countdown_caption = 1, revive_shop_title = 2 }, tw)
  end)

  it("缺 UI/World 降级，Players 兼容，SE RemoteEvent、3D 渲染容错与 Host.mount 11 项故障矩阵", function()
    boot(AUTO)
    ok_t(Boot.dispose())
    ok_t(Boot.dispose())
    assert.is_nil(Boot.view())
    assert_no_subs()
    local removed = 0
    for _, n in ipairs(engine.nodes) do
      if n.removed_from_parent or n.destroyed then removed = removed + 1 end
    end
    ok_t(removed > 0)
    restore_engine()
    restore_engine, engine, fake.local_player.PlayerGui = nil, nil, nil
    ok_t(Boot.init(AUTO))
    assert.is_not_nil(Boot.view())
    Boot.dispose()

    local function test_get_players(list, ret, verify)
      for _, p in ipairs(list) do ps:add_online(p) end
      local r_gp = patch(ps, "GetPlayers", function() return ret end)
      ok_t(Host.mount())
      verify()
      ok_t(Host.dispose())
      r_gp()
      for _, p in ipairs(list) do fake:remove_player(p) end
    end

    local p1, p2 = fake:make_player("dict-1"), fake:make_player("dict-2")
    test_get_players({ p1, p2 }, { second_key = p2, first_key = p1 }, function()
      for _, p in ipairs({ p1, p2 }) do
        eq("loaded", Host.get_account_status(p.UserId))
        HH.enter_and_select(fake, p, 1, 4)
      end
      fake:advance_time(SNAP_DT)
      for _, p in ipairs({ p1, p2 }) do
        eq(p.UserId, assert(assert(HH.latest_snapshot_for(fake, p)).local_player).account_id)
      end
    end)

    local players, expected, call_base = {}, {}, #fake:account_store().calls
    for i = 1, 12 do
      players[i] = fake:make_player("arr-user-" .. i)
      expected[i] = players[i].UserId
    end
    test_get_players(players, players, function()
      local loaded = {}
      for i = call_base + 1, #fake:account_store().calls do
        local call = fake:account_store().calls[i]
        if call.op == "GetAsync" then loaded[#loaded + 1] = call.key end
      end
      same(expected, loaded)
    end)

    local orig_new = fake.RemoteEvent.New
    local r_new = patch(fake.RemoteEvent, "New", function(name)
      local r = orig_new(name)
      fake:tag_engine_type(r, "RemoteEvent")
      return r
    end)
    fake:with_engine_type(function() go({ "hm" }, { "bi", ACC }) end)
    r_new()
    go({ "bd" }, { "hd" })

    local function has_near(x, z)
      for _, u in ipairs(engine.render_units) do
        if u.Position ~= nil and math.abs(u.Position.x - x) < 1 and math.abs(u.Position.z - z) < 1 then return true end
      end
      return false
    end

    boot(false)
    _G.Vector3 = { New = function(x, y, z)
      return setmetatable({}, {
        __index = { x = x, y = y, z = z },
        __newindex = function() error("Vector3 component is read-only") end,
      })
    end }
    go({ "hm" }, { "add", fake.local_player }, { "bi", ACC_AUTO }, { "s", 1, nil, nil, nil, nil, 12, -8 })
    ok_t(pcall(adv, 1 / 60, 61))
    ok_t(has_near(12, -8))
    assert_fields(assert(engine.camera.Focus), { x = H.near(12, 5), z = H.near(-8, 5) })

    Host.dispose()
    local destroyed = 0
    boot(ACC_AUTO, { "RenderUnit", function(u)
      local b = intercept(u, function() error("render position rejected") end, "Position")
      local rd = b.Destroy
      b.Destroy = function()
        destroyed = destroyed + 1
        rd()
      end
    end }, { host = true })
    snap(1, nil, nil, nil, nil, 12, -8)
    ok_t(pcall(adv, 1 / 60, 10))
    ok_t(math.abs(assert(engine.camera.Focus).x - 12) < 5 and #engine.render_units > 0)
    eq(#engine.render_units, destroyed)

    local fail_pos, in_rec, rec_w = false, false, 0
    boot(ACC_AUTO, { "RenderUnit", function(u)
      intercept(u, function()
        if fail_pos then error("transient position failure") end
        if in_rec then rec_w = rec_w + 1 end
      end, "Position")
    end })
    go(
      { "s", 1, nil, nil, nil, nil, 3, 4 }, { "a", 1 / 30, 30 }, { "s", 2, nil, nil, nil, nil, 20, -5 },
      { "f", rs.FrameUpdate, 0 }
    )
    fail_pos = true
    rs.FrameUpdate:Fire(1)
    fail_pos, in_rec = false, true
    for _ = 1, 5 do rs.FrameUpdate:Fire(0) end
    in_rec = false
    ok_t(rec_w > 0 and has_near(20, -5))

    local function assert_counts(n, with_lose, label)
      same({ n, n, n, n, n }, lcounts(
        fake.heartbeat, ps.PlayerAdded, ps.PlayerRemoving,
        fake:remote(CH.COMMAND).OnServerEvent, fake.commodity_service.GoodsPurchaseCompleted
      ), label)
      if with_lose then eq(n, fake.local_player.LoseClient:listener_count(), label) end
    end

    local function arrange_case(c)
      if c[6] then ps:add_online(fake.local_player) end
      if c[3] == "prop" then
        if c[4] == fake.remote_events then fake:remote(c[5]) end
        local orig = c[4][c[5]]
        return patch(c[4], c[5], setmetatable({}, { __index = function(_, k)
          if k == c[8] then error("prop fault") end
          return orig[k]
        end }))
      elseif c[3] == "err" then
        return patch(c[4], c[5], "sim_fault", true)
      end
      local orig, n = fake.RemoteEvent.New, 0
      return patch(fake.RemoteEvent, "New", function(name)
        n = n + 1
        if c[3] == "new4" and n == 4 then error("sim_new_fail") end
        if c[3] == "no_srv" and name == CH.COMMAND then
          return { FireAllClients = function() end }
        end
        return orig(name)
      end)
    end

    local function chk_loaded() eq("loaded", Host.get_account_status("acc-1")) end

    local function chk_lose() eq(1, fake.local_player.LoseClient:listener_count()) end

    local function chk_enter()
      fake:add_player(fake.local_player)
      assert.is_not_nil(enter_select(3).local_player)
    end

    local cases = {
      { "GetPlayers 属性", "players_unavailable", "prop", fake.services, "Players", nil, nil, "GetPlayers" },
      { "Task.Spawn 属性", "task_service_unavailable", "prop", fake.services, "Task", nil, nil, "Spawn" },
      { "初始 Task:Spawn", "initial_player_join_failed", "err", fake.task_service, "Spawn", true, chk_loaded },
      { "初始 LoseClient:Connect", "initial_player_join_failed", "err",
        fake.local_player.LoseClient, "Connect", true, chk_lose },
      { "GetPlayers 调用", "get_players_failed", "err", ps, "GetPlayers" },
      { "RemoteEvent.New 第 4 次", "remote_event_unavailable", "new4" },
      { "RemoteEvent 缺 OnServerEvent", "remote_event_unavailable", "no_srv" },
      { "GetDataStore 调用", "data_store_unavailable", "err", fake.data_store_service, "GetDataStore" },
      { "GoodsPurchase Connect", "host_connect_failed", "err",
        fake.commodity_service.GoodsPurchaseCompleted, "Connect", false, chk_enter },
      { "FireClient 属性", "remote_event_unavailable", "prop", fake.remote_events, CH.SNAPSHOT, nil, nil, "FireClient" },
      { "FireAllClients 属性", "remote_event_unavailable", "prop", fake.remote_events, CH.SNAPSHOT, nil, nil,
        "FireAllClients" },
    }
    eq(11, #cases)
    for _, c in ipairs(cases) do
      go({ "hd" }, { "rem", fake.local_player })
      local restore = arrange_case(c)
      same({ false, c[2] }, { Host.mount() }, c[1])
      assert_counts(0, true, c[1])
      restore()
      ok_t(Host.mount(), c[1])
      assert_counts(1, false, c[1])
      if c[7] ~= nil then c[7]() end
      ok_t(Host.dispose(), c[1])
      fake:remove_player(fake.local_player)
    end
  end)

  it("Bootstrap.init 7 项故障矩阵与 auto_mount 迟挂/限频/榜单/非法 dt/三阶段冷启动", function()
    boot(false)

    local function arrange_boot(kind)
      local orig, n, created = fake.RemoteEvent.New, 0, {}
      if kind == "fu_nil" then return patch(rs, "FrameUpdate", { Connect = nil }) end
      if kind == "fu_err" then return patch(rs.FrameUpdate, "Connect", "sim_frame_fail", true) end
      if kind == "fire" then
        return patch(fake:remote(CH.COMMAND), "FireServer", "sim_enter_fail", true), #engine.nodes
      end
      local orphan = { destroyed = false, used = false, FireAllClients = function() end }
      orphan.Destroy = function() orphan.destroyed = true end
      local r1 = patch(fake.RemoteEvent, "New", function(name)
        n = n + 1
        if kind == "new3" and n == 3 then error("sim_client_new_fail") end
        if kind == "ev_bad" and name == CH.EVENT then return { OnClientEvent = {} } end
        if kind == "orphan" and name == CH.EVENT and not orphan.used then
          orphan.used = true
          return orphan
        end
        local rem = orig(name)
        if kind == "ev_conn" then
          rem.Destroy = function(self) self.remote_destroyed = true end
          created[#created + 1] = rem
        end
        return rem
      end)
      if kind ~= "ev_conn" then return r1, orphan end
      local r2 = patch(fake:remote(CH.EVENT).OnClientEvent, "Connect", "fail_after_remotes", true)
      return function()
        r2()
        r1()
      end, created
    end

    local cases = {
      { "RemoteEvent.New 第 3 次", ACC, "new3" },
      { "EVENT Connect 销毁已建实例", AUTO, "ev_conn", function(created)
        ok_t(#created > 0)
        for _, rem in ipairs(created) do ok_t(rem.remote_destroyed == true) end
      end },
      { "EVENT 缺 Connect", ACC, "ev_bad" },
      { "EVENT 缺 OnClientEvent 销毁孤儿", AUTO, "orphan", function(o) ok_t(o.destroyed) end },
      { "FrameUpdate 缺 Connect", AUTO, "fu_nil" },
      { "首发 FireServer 抛错回滚 UI 与信号", AUTO, "fire", function(n0)
        ok_t(#engine.nodes > n0)
        for i = n0 + 1, #engine.nodes do
          local nd = engine.nodes[i]
          ok_t(nd.removed_from_parent, nd.Name)
          same({ 0, 0, 0, 0 }, lcounts(nd.OnClicked, nd.OnTouchBegan, nd.OnTouchMoved, nd.OnTouchEnded), nd.Name)
        end
      end },
      { "FrameUpdate.Connect 抛错", AUTO, "fu_err" },
    }
    eq(7, #cases)
    for _, c in ipairs(cases) do
      Boot.dispose()
      local restore, ctx = arrange_boot(c[3])
      local ok, err = Boot.init(c[2])
      same({ false, "string", nil }, { ok, type(err), Boot.view() }, c[1])
      if c[4] ~= nil then c[4](ctx) end
      restore()
      assert_no_subs()
      ok_t(Boot.init(c[2]), c[1])
      assert.is_not_nil(Boot.view(), c[1])
      ok_t(Boot.dispose(), c[1])
    end

    local res, jcalls = { x = 1280, y = 720 }, 0
    local _, unhook = boot(false, { "joystick_move", function(n)
      jcalls = jcalls + 1
      if jcalls == 1 then
        n.OnTouchBegan = { Connect = function() error("sim_joy_fail") end }
      end
    end }, { res = res })
    local dirs = collect_cmds(MSG.DIRECTION_INPUT)
    ok_t(Boot.init(AUTO))
    assert.is_not_nil(Boot.view())
    local c_t, s_b, l_b = req("color_title"), req("btn_cast_skill"), req("btn_toggle_leaderboard")
    ok_t(engine.joysticks[1].removed_from_parent or engine.joysticks[1].destroyed)
    res.x, res.y = 720, 1280
    unhook()
    adv(0.5)
    eq(1, #engine.joysticks)
    adv(0.6)
    same({ 2, c_t, s_b, l_b }, {
      #engine.joysticks, req("color_title"), req("btn_cast_skill"), req("btn_toggle_leaderboard"),
    })
    local joy, active_n, layout = req("joystick_move", true), 0, UiLayout.new_frame()
    for _, j in ipairs(engine.joysticks) do
      if not j.removed_from_parent and not j.destroyed then active_n = active_n + 1 end
    end
    eq(1, active_n)
    ok_t(UiLayout.compute_into(720, 1280, layout))
    rect(joy, layout.joystick, 1280, "迟挂摇杆")
    rect(s_b, layout.skill_button, 1280, "既有技能键")
    cur_joy = joy
    local cx, cy = joy.Position.x + joy.Size.x * 0.5, joy.Position.y + joy.Size.y * 0.5
    go({ "s", 1 }, { "tb", 3, cx, cy }, { "tm", 3, cx + joy.Size.x * 0.5, cy }, { "a", DT })
    ok_t(joy.Visible and #dirs > 0)

    local creates = 0
    boot(AUTO, function(raw, w, ut, vals)
      local n = raw(w, ut, vals)
      if ut ~= "RenderUnit" then creates = creates + 1 end
      if type(n) == "table" and type(vals) == "table" and tostring(vals.Name or ""):match("^hud_") then
        intercept(n, function() error("hud size fail") end, "Size")
      end
      return n
    end)
    adv(1 / 30)
    local after_first = creates
    adv(0.5)
    eq(after_first, creates)

    local missing = true
    boot(AUTO, { "btn_toggle_leaderboard", function(n)
      if missing then n.OnClicked = nil end
    end }, { host = true })
    enter_select(3)
    local first_t = req("btn_toggle_leaderboard")
    ok_t(first_t.removed_from_parent or first_t.destroyed)
    missing = false
    go(
      { "a", 1.2 }, { "c", "btn_toggle_leaderboard", true },
      { "u", { "btn_toggle_leaderboard_text", "关闭榜单" }, true }
    )

    local refuse = true
    boot(ACC_AUTO, { "leaderboard_tab_revives", function(n)
      if refuse then
        n.OnClicked.Connect = function() error("拒绝连接复活榜签") end
      end
    end })
    local ftab = req("leaderboard_tab_kills")
    same({ true, true, 0 }, {
      req("leaderboard_modal_mask").removed_from_parent, ftab.removed_from_parent, ftab.OnClicked:listener_count(),
    })
    expect_ui({ "leaderboard_modal_mask", H.NIL }, true)
    refuse = false
    go(
      { "a", 1.2 }, { "u", { "leaderboard_modal_mask", false }, true }, { "s", 1 },
      { "c", "btn_toggle_leaderboard", true }, { "u", { "leaderboard_modal_mask", true }, true },
      { "p", 1, "kills", 1, 17 }, { "p", 2, "revives", 1, 23 }
    )
    local boards = {
      { "kills", "leaderboard_kills_row_1_value", "17" },
      { "revives", "leaderboard_revives_row_1_value", "23" },
      { "contribution", "leaderboard_platform_contribution_source", nil, "平台默认" },
      { "coins", "leaderboard_platform_coins_source", nil, "不自建" },
    }
    for i = 1, #boards do
      local sel = boards[i % #boards + 1]
      click("leaderboard_tab_" .. sel[1], true)
      for _, b in ipairs(boards) do
        local act, tab, ct = b[1] == sel[1], req("leaderboard_tab_" .. b[1], true), req(b[2], true)
        local tint = UiTokens.COLOR.CARD_WHITE
        if act then tint = UiTokens.COLOR.CARD_SELECTED end
        same({ rgba_t(tint), act }, { tab.Color, ct.Visible }, b[1])
        if act and b[3] ~= nil then
          eq(b[3], ct.Text)
        elseif act then
          assert.is_not_nil(ct.Text:find(b[4], 1, true))
        end
      end
    end

    local failed = 0
    boot(ACC_AUTO, function(raw, w, ut, vals)
      if vals.Name == "leaderboard_modal_mask" and failed == 0 then
        failed = failed + 1
        error("拒绝首次自动榜单遮罩")
      end
      return raw(w, ut, vals)
    end)
    eq(1, failed)
    expect_ui({ "leaderboard_modal_mask", H.NIL }, true)
    local cmask, manual = req("color_modal_mask", true), assert(Boot.create_leaderboard_panel())
    local mmask, before, amask = req("leaderboard_modal_mask", true), #engine.nodes, nil
    expect_ui({ cmask, true, mmask, false })
    adv(1.2)
    for i = before + 1, #engine.nodes do
      if engine.nodes[i].Name == "leaderboard_modal_mask" then amask = engine.nodes[i] end
    end
    go(
      { "u", { cmask, true, assert(amask), false, mmask, false } },
      { "s", 1 }, { "c", "btn_toggle_leaderboard", true }, { "u", { amask, true, cmask, false, mmask, false } },
      { "c", "btn_toggle_leaderboard", true }, { "m", manual, "set_visible", true }, { "u", { mmask, true } },
      { "s", 2 }, { "u", { mmask, true } },
      { "m", manual, "set_visible", false }, { "u", { mmask, false, amask, false } }
    )

    go({ "bd" }, { "bi", AUTO })
    local cmd_rem, sent = fake:remote(CH.COMMAND), 0
    local orig = cmd_rem.FireServer
    local r_fs = patch(cmd_rem, "FireServer", function(r, p)
      sent = sent + 1
      return orig(r, p)
    end)
    local base = sent
    fake:advance_frame(nil)
    for _, dt in ipairs({ 0 / 0, math.huge, -math.huge }) do fake:advance_frame(dt) end
    eq(base, sent)
    adv(0.7)
    ok_t(sent > base)
    r_fs()

    go({ "bd" }, { "bi", ACC })
    r_fs = patch(cmd_rem, "FireServer", "simulated_network_down", true)
    local ok_e, err_e = assert(Boot.input()):enter_room()
    same({ false, "string" }, { ok_e, type(err_e) })
    assert.is_false(Boot.send(H.enter_message(9, "send-after-net-down")))
    r_fs()

    boot(false)
    local lp = fake.local_player
    local gui, eui = lp.PlayerGui, lp.PlayerGui.EuiManager
    ps.LocalPlayer, lp.PlayerGui = nil, nil
    go({ "hm" }, { "bi", AUTO })
    local view = assert(Boot.view())
    go({ "u", { "color_title", H.NIL } }, { "a", 1 / 60 }, { "s", 1, nil, nil, nil, 1 / 60, 12, -8, true })
    ok_t(#engine.joysticks == 0 and view.local_entity_id == nil)
    for _, st in ipairs({
      { function() ps.LocalPlayer = lp end, true },
      { function() lp.PlayerGui = { EuiManager = nil } end, false },
    }) do
      st[1]()
      go({ "a", 1 / 60 }, { "u", { "color_title", H.NIL } })
      if st[2] then
        eq(7, view.local_entity_id)
        snap(2, nil, nil, nil, 1 / 60, 12, -8, true)
        eq(7, view.local_entity_id)
      end
    end
    lp.PlayerGui.EuiManager = eui
    go(
      { "a", 1 / 60 },
      { "u", { "color_title", "*", "stat_score_caption", "*", "revive_countdown_caption", "*",
        "leaderboard_title", "*", "btn_cast_skill", "*", "btn_toggle_leaderboard", "*" } }
    )
    local after_mount = #engine.nodes
    adv(1 / 60, 60)
    same({ after_mount, 1, true }, { #engine.nodes, #engine.joysticks, engine.joysticks[1].Size.x > 0 })
    assert.is_not_nil(gui)
  end)
end)
