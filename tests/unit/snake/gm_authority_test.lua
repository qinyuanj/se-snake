-- 开发期 GM 权威与传输防伪单测：Tick 内改写回显、生产关闭忽略、独立 GM 通道校验与 R1 事件分包。
local Core = require("tests.support.player_core")
local FakeHost = require("tests.support.fake_host")
local H = require("tests.support.arena_test_helpers")
local HostH = require("tests.support.host_test_helpers")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local ServerApp = require("server.gate.api")

local Config, DevConfig, Formulas, EV = Kernel.Config, Kernel.DevConfig, Kernel.Formulas, Protocol.EVENT_TYPES
local FIXED_SEED, FIXED_STEP_S = 20261221, 1 / Config.TICK_RATE

local function new_spawned_sim(opts, ctx)
  local sim = Core.Simulation.new(opts or { seed = FIXED_SEED })
  if ctx ~= nil then assert.is_true(sim:set_account_context("acc-1", ctx)) end
  sim:submit("acc-1", H.enter_message(1, "enter-1"), 1)
  sim:step()
  sim:submit("acc-1", H.select_color_message(2, "color-1", 3), 2)
  sim:step()
  sim:drain_events()
  return sim
end

local function apply_gm(sim, tick, action, fields)
  sim:submit_gm("acc-1", H.gm_message(tick, "gm-" .. tick, action, fields), tick)
  sim:step()
  return H.events_of_type(sim:drain_events(), EV.GM_INJECT)[1]
end

local function assert_score(sim, score, segs)
  local s = sim:snapshot().snakes[1]
  assert.is_true(s.score == score and #s.segments == segs)
end

local function count_food10_drops(events)
  local n = 0
  for _, ev in ipairs(H.events_of_type(events, EV.DROP)) do
    if ev.pickup_kind == Protocol.PICKUP_KINDS.FOOD10 then n = n + 1 end
  end
  return n
end

local function mount_gm_host(fake)
  assert.is_true(ServerApp.Host.mount())
  HostH.enter_and_select(fake, fake.local_player, 1, 3)
  HostH.advance_snapshots(fake, 1)
  return assert(fake.remote_events[DevConfig.GM_CHANNEL])
end

local function send_gm(gm_remote, seq, action, fields)
  gm_remote:FireServer(assert(Protocol.encode_envelope(H.gm_message(seq, "gm-" .. seq, action, fields))))
end

describe("开发期 GM 权威操作", function()
  local original_flag

  before_each(function()
    original_flag = DevConfig.GM_ENABLED
    DevConfig.GM_ENABLED = true
  end)

  after_each(function()
    DevConfig.GM_ENABLED = original_flag
  end)

  it("开发态：积分与蛇节在 Tick 内改写回显、夹紧到上限 5129 与 512 节封顶", function()
    local sim = new_spawned_sim()
    local ev = assert(apply_gm(sim, 3, "score.set", { value = 555 }))
    assert_score(sim, 555, 55)
    H.assert_fields(ev, { action = "score.set", value = 555 })
    assert.is_not_nil(ev.text)
    assert.are.equal("积分 → 5129", assert(apply_gm(sim, 4, "score.set", { value = 6000 })).text)
    assert_score(sim, 5129, 512)
    for i, c in ipairs({
      { "score.set", 5129, 5129, 512 }, { "score.set", 5128, 5128, 512 },
      { "score.set", 5120, 5120, 512 }, { "score.set", 5119, 5119, 511 },
      { "score.set", 10, 10, 1 }, { "score.set", 5129, 5129, 512 },
      { "score.delta", 1000, 5129, 512 }, { "score.delta", -5, 5124, 512 },
    }) do
      apply_gm(sim, 4 + i, c[1], { value = c[2] })
      assert_score(sim, c[3], c[4])
    end
  end)

  it("开发态：积分已到上限 5129 时拾取 Food 不再加分，蛇身保持 512 节", function()
    local spawns = { { account_id = "acc-1", x_m = 0, y_m = 0, heading_rad = 0 } }
    local sim = new_spawned_sim({ rng = H.build_rng(spawns, { { roll = H.FOOD1_ROLL, at_spawn = spawns[1] } }) })
    apply_gm(sim, 3, "score.set", { value = 5129 })
    H.step_to(sim, 11)
    local pickups = H.events_of_type(sim:drain_events(), EV.PICKUP)
    assert.are.equal(Protocol.PICKUP_KINDS.FOOD1, assert(pickups[#pickups]).pickup_kind)
    assert.are.equal(0, #sim:snapshot().pickups)
    assert_score(sim, 5129, 512)
  end)

  it("开发态：局内属性档位可增减与拉满且绝不污染永久商城等级", function()
    local U, max_s = Protocol.UPGRADES, Config.ATTRIBUTES.SIZE.MAX_BASE_TIERS
    local sim = new_spawned_sim(nil, { permanent_levels = { [U.SPEED] = 2, [U.SIZE] = 1, [U.MAGNET] = 0 } })
    for i, st in ipairs({
      { "attr.speed.delta", { value = 1 }, "speed_tier", 3, "speed", 1 },
      { "attr.speed.delta", { value = 2 }, "speed_tier", 5, "speed", 3 },
      { "attr.size.max", nil, "size_tier", max_s, "size", max_s - 1 },
      { "attr.magnet.delta", { value = 4 }, "magnet_tier", 4, "magnet", 4 },
      { "attr.speed.delta", { value = -10 }, "speed_tier", 2, "speed", 0 },
    }) do
      apply_gm(sim, 2 + i, st[1], st[2])
      local s = sim:snapshot().snakes[1]
      assert.is_true(s.attributes[st[3]] == st[4] and s.stat_pickup_counts[st[5]] == st[6])
    end
  end)

  it("开发态：10 种头顶技能均可授予并覆盖，开关关闭时 GM 被忽略且零改写", function()
    local sim, skills = new_spawned_sim(), {}
    for _, sk in pairs(Protocol.SKILLS) do skills[#skills + 1] = sk end
    table.sort(skills)
    assert.are.equal(10, #skills)
    for i, sk in ipairs(skills) do
      apply_gm(sim, 2 + i, "skill.grant", { skill = sk })
      assert.are.equal(sk, sim:snapshot().snakes[1].held_skill)
    end
    apply_gm(sim, 13, "skill.clear")
    assert.is_nil(sim:snapshot().snakes[1].held_skill)
    DevConfig.GM_ENABLED = false
    local before = sim:snapshot().snakes[1]
    assert.is_nil(apply_gm(sim, 14, "score.set", { value = 555 }))
    assert_score(sim, before.score, #before.segments)
  end)

  it("开发态：无敌锁只控制金钟罩且不混写出生保护，四条快捷指令均生效", function()
    local sim, max_t = new_spawned_sim(), Config.ATTRIBUTES.SPEED.MAX_BASE_TIERS
    local prot = sim:snapshot().snakes[1].buffs.protection_ticks
    assert.is_true(prot > 0)
    apply_gm(sim, 3, "immortal.on", { value = 10 })
    H.assert_fields(sim:snapshot().snakes[1].buffs, {
      golden_bell_ticks = 10 * Config.TICK_RATE, protection_ticks = prot - 1,
    })
    apply_gm(sim, 4, "immortal.off")
    H.assert_fields(sim:snapshot().snakes[1].buffs, { golden_bell_ticks = 0, protection_ticks = prot - 2 })
    apply_gm(sim, 5, "quick.max")
    H.assert_fields(sim:snapshot().snakes[1].attributes, { speed_tier = max_t, size_tier = max_t, magnet_tier = max_t })
    apply_gm(sim, 6, "quick.reset_score")
    assert.are.equal(Formulas.initialScore(0), sim:snapshot().snakes[1].score)
    apply_gm(sim, 7, "quick.clear")
    assert.is_true(sim:snapshot().snakes[1].attributes.speed_tier == 0 and sim:snapshot().snakes[1].held_skill == nil)
    assert.is_not_nil(apply_gm(sim, 8, "quick.kill"))
  end)
end)

describe("GM 传输层防伪造", function()
  local fake

  before_each(function()
    ServerApp.Host.dispose()
    fake = FakeHost.new()
    fake:install()
  end)

  after_each(function()
    ServerApp.Host.dispose()
    fake:uninstall()
  end)

  it("开发构建注册独立 GM 通道，指令在 Tick 内生效并回显", function()
    H.with_gm_enabled(function()
      local gm_remote, gm_events = mount_gm_host(fake), {}
      fake:remote(Protocol.CHANNELS.EVENT).OnClientEvent:Connect(function(payload)
        for _, ev in ipairs(H.events_of_type(assert(Protocol.decode(payload)).events, EV.GM_INJECT)) do
          gm_events[#gm_events + 1] = ev
        end
      end)
      send_gm(gm_remote, 1, "score.set", { value = 555 })
      HostH.advance_snapshots(fake, 1)
      assert.is_true(#gm_events == 1 and gm_events[1].action == "score.set")
      assert.are.equal(555, assert(HostH.latest_snapshot_any(fake, fake.local_player)).snakes[1].score)
      for _, wire in ipairs({
        { seq = 2, request_id = "bad-action", action = "bad action!" },
        { seq = 3, request_id = "bad-val", action = "score.set", value = Protocol.LIMITS.MAX_GM_VALUE_ABS + 100 },
        { seq = 4, request_id = "bad-field", action = "score.set", value = 100, unknown_field = true },
      }) do
        wire.version, wire.channel = Protocol.VERSION, Protocol.CHANNELS.COMMAND
        wire.type = Protocol.MESSAGE_TYPES.GM_COMMAND
        gm_remote:FireServer({ version = Protocol.VERSION, wire = wire })
      end
      HostH.advance_snapshots(fake, 1)
      assert.are.equal(1, #gm_events)
      assert.are.equal(555, assert(HostH.latest_snapshot_any(fake, fake.local_player)).snakes[1].score)
    end)
  end)
end)

describe("R1事件：权威事件队列与广播分包不丢事件", function()
  it("R1事件：24 条 12 节蛇同拍阵亡的全部领域事件均可从公开队列取走", function()
    H.with_gm_enabled(function()
      local count, spawns = 24, {}
      for i = 1, count do
        spawns[i] = {
          account_id = "acc-burst-" .. i, x_m = -80 + ((i - 1) % 6) * 8,
          y_m = -30 + ((i - 1) // 6) * 20, heading_rad = 0, color_index = (i % 12) + 1,
        }
      end
      local sim = Core.Simulation.new({ seed = FIXED_SEED, rng = H.build_rng(spawns), npc_enabled = false })
      H.spawn_all(sim, spawns)
      for i, sp in ipairs(spawns) do
        assert.is_true(sim:submit_gm(sp.account_id, H.gm_message(i, "gm-" .. i, "score.set", { value = 120 }), 2))
      end
      assert.are.equal(2, sim:step())
      assert.are.equal(count, #sim:drain_events())
      for i, sp in ipairs(spawns) do
        assert.is_true(sim:submit_gm(sp.account_id, H.gm_message(100 + i, "gm-k-" .. i, "quick.kill"), 3))
      end
      assert.are.equal(3, sim:step())
      local evs = sim:drain_events()
      assert.are.same({}, sim:snapshot().snakes)
      for _, sp in ipairs(spawns) do assert.is_not_nil(assert(sim:snapshot(sp.account_id).local_player).revive) end
      local exp_drops = count * Formulas.deathFood10DropCount(12, 0)
      assert.are.same(
        { count, count, exp_drops, count * 2 + exp_drops },
        { #H.events_of_type(evs, EV.DEATH), #H.events_of_type(evs, EV.GM_INJECT), count_food10_drops(evs), #evs }
      )
    end)
  end)

  it("R1事件：宿主把单拍超过 128 条事件拆成多条合法 EVENT 消息并递增 seq", function()
    local fake = FakeHost.new()
    ServerApp.Host.dispose()
    fake:install()
    local ok, err = pcall(H.with_gm_enabled, function()
      local gm_remote, iv = mount_gm_host(fake), Protocol.SNAPSHOT.INTERVAL_TICKS
      local snap_msg = assert(HostH.latest_snapshot_any(fake, fake.local_player))
      send_gm(gm_remote, 3, "score.set", { value = 2000 })
      fake:advance_time(FIXED_STEP_S * (((math.floor(snap_msg.tick / iv) + 1) * iv) - snap_msg.tick))
      local latest = assert(HostH.latest_snapshot_any(fake, fake.local_player))
      local out = fake:outbound(Protocol.CHANNELS.EVENT)
      assert.is_true(latest.snakes[1].score >= 2000 and #latest.snakes[1].segments >= 200)
      local base_n, decoded_n, last_seq, deaths, drops = #out, 0, nil, 0, 0
      send_gm(gm_remote, 4, "quick.kill")
      fake:advance_time(FIXED_STEP_S * 2)
      for i = base_n + 1, #out do
        local msg = assert(Protocol.decode(out[i].payload))
        assert.is_true(msg.type == Protocol.MESSAGE_TYPES.EVENT and #msg.events > 0
          and #msg.events <= Protocol.LIMITS.MAX_EVENTS and (last_seq == nil or msg.seq > last_seq))
        last_seq, decoded_n = msg.seq, decoded_n + 1
        deaths, drops = deaths + #H.events_of_type(msg.events, EV.DEATH), drops + count_food10_drops(msg.events)
      end
      assert.is_true(decoded_n >= 2 and deaths == 1
        and drops == Formulas.deathFood10DropCount(#latest.snakes[1].segments, 0))
    end)
    ServerApp.Host.dispose()
    fake:uninstall()
    if not ok then error(err, 2) end
  end)
end)
