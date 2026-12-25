-- 开发期 GM 权威单测：正例验证 Tick 内状态改写与回显，负例验证生产关闭与普通通道伪造被拒。
local Core = require("tests.support.player_core")
local FakeHost = require("tests.support.fake_host")
local Helpers = require("tests.support.arena_test_helpers")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local ServerApp = require("server.gate.api")

local DevConfig = Kernel.DevConfig
local Config = Kernel.Config
local FIXED_SEED = 20261221
local FIXED_STEP_S = 1 / Config.TICK_RATE

---@param seq integer
---@param action string
---@param fields table?
---@return table
local function gm_message(seq, action, fields)
  local payload = { request_id = "gm-" .. tostring(seq), action = action }
  if fields ~= nil then
    for key, value in pairs(fields) do
      payload[key] = value
    end
  end
  return Protocol.new_message(Protocol.MESSAGE_TYPES.GM_COMMAND, seq, payload)
end

local function spawn_player(sim)
  sim:submit("acc-1", Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
    request_id = "enter-1",
  }), 1)
  sim:step()
  sim:submit("acc-1", Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
    request_id = "color-1",
    color_index = 3,
  }), 2)
  sim:step()
  sim:drain_events()
end

---@param sim table
---@param tick integer
---@param action string
---@param fields table?
---@return table[]
local function apply_gm(sim, tick, action, fields)
  sim:submit_gm("acc-1", gm_message(tick, action, fields), tick)
  sim:step()
  return sim:drain_events()
end

---@param events table[]
---@return table?
local function find_gm_event(events)
  for i = 1, #events do
    local event = events[i]
    if event ~= nil and event.event_type == Protocol.EVENT_TYPES.GM_INJECT then
      return event
    end
  end
  return nil
end

---@return string[]
local function skill_list()
  local names = {}
  for _, skill in pairs(Protocol.SKILLS) do
    names[#names + 1] = skill
  end
  table.sort(names)
  return names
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

  it("开发态：积分与蛇节在 Tick 内真实改写并回显", function()
    local sim = Core.Simulation.new({ seed = FIXED_SEED })
    spawn_player(sim)
    local events = apply_gm(sim, 3, "score.set", { value = 555 })
    local snake = sim:snapshot().snakes[1]
    assert.are.equal(555, snake.score)
    assert.are.equal(55, #snake.segments)
    local event = find_gm_event(events)
    assert.is_not_nil(event)
    assert.are.equal("score.set", event.action)
    assert.are.equal(555, event.value)
    assert.is_not_nil(event.text)
  end)

  it("开发态：GM 写入积分夹紧到上限 5129 且蛇身封顶 512 节，边界内值不被误夹", function()
    local sim = Core.Simulation.new({ seed = FIXED_SEED })
    spawn_player(sim)

    -- 超上限写入：积分停在 5129 分（512 节 × 10 分 + 9 分未满一节余数），蛇身恰为 512 节。
    local over_events = apply_gm(sim, 3, "score.set", { value = 6000 })
    local over = sim:snapshot().snakes[1]
    assert.are.equal(5129, over.score)
    assert.are.equal(512, #over.segments)
    local over_event = find_gm_event(over_events)
    assert.is_not_nil(over_event)
    assert.are.equal("积分 → 5129", over_event.text)

    -- 边界内写入：上限本身、上限 - 1、满第 512 节的最小积分、旧文档误写的 5119 与出生基线均原样保留。
    local in_range = {
      { value = 5129, score = 5129, segments = 512 },
      { value = 5128, score = 5128, segments = 512 },
      { value = 5120, score = 5120, segments = 512 },
      { value = 5119, score = 5119, segments = 511 },
      { value = 10, score = 10, segments = 1 },
    }
    for index = 1, #in_range do
      local sample = in_range[index]
      apply_gm(sim, 3 + index, "score.set", { value = sample.value })
      local snake = sim:snapshot().snakes[1]
      assert.are.equal(sample.score, snake.score)
      assert.are.equal(sample.segments, #snake.segments)
    end

    -- 加分通道同样夹紧：已到上限再加 1000 分仍停在 5129 分，再减 5 分回到 5124 分。
    apply_gm(sim, 3 + #in_range + 1, "score.set", { value = 5129 })
    apply_gm(sim, 3 + #in_range + 2, "score.delta", { value = 1000 })
    local after_delta = sim:snapshot().snakes[1]
    assert.are.equal(5129, after_delta.score)
    assert.are.equal(512, #after_delta.segments)
    apply_gm(sim, 3 + #in_range + 3, "score.delta", { value = -5 })
    local after_minus = sim:snapshot().snakes[1]
    assert.are.equal(5124, after_minus.score)
    assert.are.equal(512, #after_minus.segments)
  end)

  it("开发态：积分已到上限 5129 时拾取 Food 不再加分，蛇身保持 512 节", function()
    local spawns = { { account_id = "acc-1", x_m = 0, y_m = 0, heading_rad = 0 } }
    -- 首个自然刷新物（Food1）生成在该蛇刷新拍的蛇头位置，随即被拾取；第二拍刷新前结束观察。
    local sim = Core.Simulation.new({
      rng = Helpers.build_rng(spawns, { { roll = Helpers.FOOD1_ROLL, at_spawn = spawns[1] } }),
    })
    spawn_player(sim)
    apply_gm(sim, 3, "score.set", { value = 5129 })
    assert.are.equal(5129, sim:snapshot().snakes[1].score)

    local tick = sim:snapshot().tick
    while tick < 11 do
      tick = sim:step()
    end
    local pickup_event = nil
    local events = sim:drain_events()
    for i = 1, #events do
      local event = events[i]
      if event ~= nil and event.event_type == Protocol.EVENT_TYPES.PICKUP then
        pickup_event = event
      end
    end
    assert.is_not_nil(pickup_event)
    assert.are.equal(Protocol.PICKUP_KINDS.FOOD1, pickup_event.pickup_kind)

    local snapshot = sim:snapshot()
    assert.are.equal(0, #snapshot.pickups)
    assert.are.equal(5129, snapshot.snakes[1].score)
    assert.are.equal(512, #snapshot.snakes[1].segments)
  end)

  it("开发态：局内属性档位可增减与拉满且绝不污染永久商城等级", function()
    local sim = Core.Simulation.new({
      seed = FIXED_SEED,
    })
    assert.is_true(sim:set_account_context("acc-1", {
      permanent_levels = {
          [Protocol.UPGRADES.SPEED] = 2,
          [Protocol.UPGRADES.SIZE] = 1,
          [Protocol.UPGRADES.MAGNET] = 0,
      },
    }))
    spawn_player(sim)
    apply_gm(sim, 3, "attr.speed.delta", { value = 1 })
    local after_plus = sim:snapshot().snakes[1]
    assert.are.equal(3, after_plus.attributes.speed_tier)
    assert.are.equal(1, after_plus.stat_pickup_counts.speed)
    apply_gm(sim, 4, "attr.speed.delta", { value = 2 })
    local after_plus2 = sim:snapshot().snakes[1]
    assert.are.equal(5, after_plus2.attributes.speed_tier)
    assert.are.equal(3, after_plus2.stat_pickup_counts.speed)
    apply_gm(sim, 5, "attr.size.max")
    local after_size_max = sim:snapshot().snakes[1]
    assert.are.equal(Config.ATTRIBUTES.SIZE.MAX_BASE_TIERS, after_size_max.attributes.size_tier)
    assert.are.equal(Config.ATTRIBUTES.SIZE.MAX_BASE_TIERS - 1, after_size_max.stat_pickup_counts.size)
    apply_gm(sim, 6, "attr.magnet.delta", { value = 4 })
    assert.are.equal(4, sim:snapshot().snakes[1].stat_pickup_counts.magnet)
    apply_gm(sim, 7, "attr.speed.delta", { value = -10 })
    local floored = sim:snapshot().snakes[1]
    assert.are.equal(2, floored.attributes.speed_tier)
    assert.are.equal(0, floored.stat_pickup_counts.speed)
  end)

  it("开发态：10 种头顶技能均可授予并覆盖", function()
    local sim = Core.Simulation.new({ seed = FIXED_SEED })
    spawn_player(sim)
    local skills = skill_list()
    assert.are.equal(10, #skills)
    for index = 1, #skills do
      local tick = 2 + index
      apply_gm(sim, tick, "skill.grant", { skill = skills[index] })
      assert.are.equal(skills[index], sim:snapshot().snakes[1].held_skill)
    end
    apply_gm(sim, 13, "skill.clear")
    assert.is_nil(sim:snapshot().snakes[1].held_skill)
  end)

  it("开发态：无敌锁只控制金钟罩且不混写出生保护", function()
    local sim = Core.Simulation.new({ seed = FIXED_SEED })
    spawn_player(sim)
    local protection_before = sim:snapshot().snakes[1].buffs.protection_ticks
    assert.is_true(protection_before > 0)
    apply_gm(sim, 3, "immortal.on", { value = 10 })
    local buffs = sim:snapshot().snakes[1].buffs
    assert.are.equal(10 * Config.TICK_RATE, buffs.golden_bell_ticks)
    assert.are.equal(protection_before - 1, buffs.protection_ticks)
    apply_gm(sim, 4, "immortal.off")
    local buffs_off = sim:snapshot().snakes[1].buffs
    assert.are.equal(0, buffs_off.golden_bell_ticks)
    assert.are.equal(protection_before - 2, buffs_off.protection_ticks)
  end)

  it("开发态：四条快捷指令均生效", function()
    local sim = Core.Simulation.new({ seed = FIXED_SEED })
    spawn_player(sim)
    apply_gm(sim, 3, "quick.max")
    local max_tier = Config.ATTRIBUTES.SPEED.MAX_BASE_TIERS
    local snake = sim:snapshot().snakes[1]
    assert.are.equal(max_tier, snake.attributes.speed_tier)
    assert.are.equal(max_tier, snake.attributes.size_tier)
    assert.are.equal(max_tier, snake.attributes.magnet_tier)
    apply_gm(sim, 4, "quick.reset_score")
    assert.are.equal(Kernel.Formulas.initialScore(0), sim:snapshot().snakes[1].score)
    apply_gm(sim, 5, "quick.clear")
    local cleared = sim:snapshot().snakes[1]
    assert.are.equal(0, cleared.attributes.speed_tier)
    assert.is_nil(cleared.held_skill)
    local events = apply_gm(sim, 6, "quick.kill")
    assert.is_not_nil(find_gm_event(events))
  end)

  it("负例：开发开关关闭时 GM 指令被忽略，状态零改写且不回显", function()
    DevConfig.GM_ENABLED = false
    local sim = Core.Simulation.new({ seed = FIXED_SEED })
    spawn_player(sim)
    local before = sim:snapshot().snakes[1]
    local events = apply_gm(sim, 3, "score.set", { value = 555 })
    local after = sim:snapshot().snakes[1]
    assert.are.equal(before.score, after.score)
    assert.are.equal(#before.segments, #after.segments)
    assert.is_nil(find_gm_event(events))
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
    local original_flag = Kernel.DevConfig.GM_ENABLED
    Kernel.DevConfig.GM_ENABLED = true
    assert.is_true(ServerApp.Host.mount())
    local gm_remote = fake.remote_events[Kernel.DevConfig.GM_CHANNEL]
    assert.is_not_nil(gm_remote)

    local function send_command(message)
      local payload = assert(Protocol.encode_envelope(message))
      fake:remote(Protocol.CHANNELS.COMMAND):FireServer(payload)
    end

    send_command(Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "enter-1",
    }))
    send_command(Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
      request_id = "color-1",
      color_index = 3,
    }))
    fake:advance_time(FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)

    local gm_events = {}
    fake:remote(Protocol.CHANNELS.EVENT).OnClientEvent:Connect(function(payload)
      local message = assert(Protocol.decode(payload))
      for i = 1, #message.events do
        local event = message.events[i]
        if event.event_type == Protocol.EVENT_TYPES.GM_INJECT then
          gm_events[#gm_events + 1] = event
        end
      end
    end)

    local gm_payload = assert(Protocol.encode_envelope(gm_message(1, "score.set", {
      value = 555,
    })))
    gm_remote:FireServer(gm_payload)
    fake:advance_time(FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)

    assert.are.equal(1, #gm_events)
    assert.are.equal("score.set", gm_events[1].action)
    local snapshots = fake:outbound(Protocol.CHANNELS.SNAPSHOT)
    local latest = assert(Protocol.decode(snapshots[#snapshots].payload))
    assert.are.equal(555, latest.snakes[1].score)

    -- 开发通道同样受严格白名单校验：非法动作、越界数值或未知字段均被拒绝。
    gm_remote:FireServer({
      version = Protocol.VERSION,
      wire = {
        version = Protocol.VERSION,
        channel = Protocol.CHANNELS.COMMAND,
        type = Protocol.MESSAGE_TYPES.GM_COMMAND,
        seq = 2,
        request_id = "bad-action",
        action = "bad action!",
      },
    })
    gm_remote:FireServer({
      version = Protocol.VERSION,
      wire = {
        version = Protocol.VERSION,
        channel = Protocol.CHANNELS.COMMAND,
        type = Protocol.MESSAGE_TYPES.GM_COMMAND,
        seq = 3,
        request_id = "bad-val",
        action = "score.set",
        value = Protocol.LIMITS.MAX_GM_VALUE_ABS + 100,
      },
    })
    gm_remote:FireServer({
      version = Protocol.VERSION,
      wire = {
        version = Protocol.VERSION,
        channel = Protocol.CHANNELS.COMMAND,
        type = Protocol.MESSAGE_TYPES.GM_COMMAND,
        seq = 4,
        request_id = "bad-field",
        action = "score.set",
        value = 100,
        unknown_field = true,
      },
    })
    fake:advance_time(FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)
    assert.are.equal(1, #gm_events)
    snapshots = fake:outbound(Protocol.CHANNELS.SNAPSHOT)
    latest = assert(Protocol.decode(snapshots[#snapshots].payload))
    assert.are.equal(555, latest.snakes[1].score)
    Kernel.DevConfig.GM_ENABLED = original_flag
  end)
end)

describe("R1事件：权威事件队列与广播分包不丢事件", function()
  local function spawn_accounts(sim, spawns)
    local count = #spawns
    for i = 1, count do
      local account_id = spawns[i].account_id
      assert.is_true(sim:submit(account_id, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
        request_id = "enter-burst-" .. tostring(i),
      }), 1))
      assert.is_true(sim:submit(account_id, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
        request_id = "color-burst-" .. tostring(i),
        color_index = (i % 12) + 1,
      }), 1))
    end
    assert.are.equal(1, sim:step())
    sim:drain_events()
    assert.are.equal(count, #sim:snapshot().snakes, "突发死亡夹具应全部成功出生")
  end

  it("R1事件：24 条 12 节蛇同拍阵亡的全部领域事件均可从公开队列取走", function()
    local original_flag = Kernel.DevConfig.GM_ENABLED
    Kernel.DevConfig.GM_ENABLED = true
    local ok, err = pcall(function()
      local count = 24
      local spawns = {}
      for i = 1, count do
        local column = (i - 1) % 6
        local row = (i - 1) // 6
        spawns[i] = {
          account_id = "acc-burst-" .. tostring(i),
          x_m = -80 + column * 8,
          y_m = -30 + row * 20,
          heading_rad = 0,
        }
      end
      local sim = Core.Simulation.new({
        seed = FIXED_SEED,
        rng = Helpers.build_rng(spawns),
        npc_enabled = false,
      })
      spawn_accounts(sim, spawns)

      for i = 1, count do
        local account_id = "acc-burst-" .. tostring(i)
        assert.is_true(sim:submit_gm(account_id, gm_message(i, "score.set", { value = 120 }), 2))
      end
      assert.are.equal(2, sim:step())
      assert.are.equal(count, #sim:drain_events())
      assert.are.equal(count, #sim:snapshot().snakes)

      for i = 1, count do
        local account_id = "acc-burst-" .. tostring(i)
        assert.is_true(sim:submit_gm(account_id, gm_message(100 + i, "quick.kill"), 3))
      end
      assert.are.equal(3, sim:step())
      local events = sim:drain_events()
      local snapshot = sim:snapshot()
      assert.are.same({}, snapshot.snakes)
      local waiting_count = 0
      for i = 1, count do
        local player = sim:snapshot("acc-burst-" .. tostring(i)).local_player
        if player ~= nil and player.revive ~= nil then
          waiting_count = waiting_count + 1
        end
      end
      assert.are.equal(count, waiting_count)

      local deaths, gm_events, drops = 0, 0, 0
      for i = 1, #events do
        local event = events[i]
        if event.event_type == Protocol.EVENT_TYPES.DEATH then
          deaths = deaths + 1
        elseif event.event_type == Protocol.EVENT_TYPES.GM_INJECT then
          gm_events = gm_events + 1
        elseif event.event_type == Protocol.EVENT_TYPES.DROP and event.pickup_kind == Protocol.PICKUP_KINDS.FOOD10 then
          drops = drops + 1
        end
      end
      local expected_drops = count * Kernel.Formulas.deathFood10DropCount(12, 0)
      assert.are.equal(count, deaths)
      assert.are.equal(count, gm_events)
      assert.are.equal(expected_drops, drops)
      assert.are.equal(count + count + expected_drops, #events)
    end)
    Kernel.DevConfig.GM_ENABLED = original_flag
    if not ok then
      error(err, 2)
    end
  end)

  it("R1事件：宿主把单拍超过 128 条事件拆成多条合法 EVENT 消息并递增 seq", function()
    local original_flag = Kernel.DevConfig.GM_ENABLED
    local fake = FakeHost.new()
    ServerApp.Host.dispose()
    fake:install()
    Kernel.DevConfig.GM_ENABLED = true
    local ok, err = pcall(function()
      assert.is_true(ServerApp.Host.mount())
      local gm_remote = fake.remote_events[Kernel.DevConfig.GM_CHANNEL]
      assert.is_not_nil(gm_remote)

      local function send_command(message)
        fake:remote(Protocol.CHANNELS.COMMAND):FireServer(assert(Protocol.encode_envelope(message)))
      end
      local function send_gm(message)
        gm_remote:FireServer(assert(Protocol.encode_envelope(message)))
      end

      send_command(Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, { request_id = "burst-enter" }))
      send_command(Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
        request_id = "burst-color", color_index = 3,
      }))
      fake:advance_time(FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)

      local snap_out = fake:outbound(Protocol.CHANNELS.SNAPSHOT)
      local snap_message = assert(Protocol.decode(snap_out[#snap_out].payload))
      send_gm(gm_message(3, "score.set", { value = 2000 }))
      local interval_ticks = Protocol.SNAPSHOT.INTERVAL_TICKS
      local next_snapshot_tick = (math.floor(snap_message.tick / interval_ticks) + 1) * interval_ticks
      fake:advance_time(FIXED_STEP_S * (next_snapshot_tick - snap_message.tick))
      snap_out = fake:outbound(Protocol.CHANNELS.SNAPSHOT)
      local latest = assert(Protocol.decode(snap_out[#snap_out].payload))
      assert.is_true(latest.snakes[1].score >= 2000)
      assert.is_true(#latest.snakes[1].segments >= 200)

      local event_out = fake:outbound(Protocol.CHANNELS.EVENT)
      local baseline_count = #event_out
      send_gm(gm_message(4, "quick.kill"))
      fake:advance_time(FIXED_STEP_S * 2)

      local decoded_count = 0
      local last_seq = nil
      local deaths, food10_drops = 0, 0
      for index = baseline_count + 1, #event_out do
        local message = assert(Protocol.decode(event_out[index].payload))
        assert.are.equal(Protocol.MESSAGE_TYPES.EVENT, message.type)
        assert.is_true(#message.events <= Protocol.LIMITS.MAX_EVENTS)
        assert.is_true(#message.events > 0)
        if last_seq ~= nil then
          assert.is_true(message.seq > last_seq, "EVENT seq 必须严格递增")
        end
        last_seq = message.seq
        decoded_count = decoded_count + 1
        for i = 1, #message.events do
          local event = message.events[i]
          if event.event_type == Protocol.EVENT_TYPES.DEATH then
            deaths = deaths + 1
          elseif event.event_type == Protocol.EVENT_TYPES.DROP
            and event.pickup_kind == Protocol.PICKUP_KINDS.FOOD10 then
            food10_drops = food10_drops + 1
          end
        end
      end
      local expected_drops = Kernel.Formulas.deathFood10DropCount(#latest.snakes[1].segments, 0)
      assert.is_true(decoded_count >= 2, "单拍超过 128 条事件至少拆成两条 EVENT 消息")
      assert.are.equal(1, deaths)
      assert.are.equal(expected_drops, food10_drops)
    end)
    ServerApp.Host.dispose()
    fake:uninstall()
    Kernel.DevConfig.GM_ENABLED = original_flag
    if not ok then
      error(err, 2)
    end
  end)
end)
