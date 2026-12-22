-- 开发期 GM 权威单测：正例验证 Tick 内状态改写与回显，负例验证生产关闭与普通通道伪造被拒。
local Core = require("tests.support.player_core")
local FakeHost = require("tests.support.fake_host")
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

  it("开发态：局内属性档位可增减与拉满且绝不污染永久商城等级", function()
    local sim = Core.Simulation.new({
      seed = FIXED_SEED,
      permanent_upgrades = {
        ["acc-1"] = {
          [Protocol.UPGRADES.SPEED] = 2,
          [Protocol.UPGRADES.SIZE] = 1,
          [Protocol.UPGRADES.MAGNET] = 0,
        },
      },
    })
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

  it("生产构建不注册开发通道，普通通道伪造 gm_command 被拒且不破坏正常指令流", function()
    local original_flag = Kernel.DevConfig.GM_ENABLED
    Kernel.DevConfig.GM_ENABLED = false
    assert.is_true(ServerApp.Host.mount())
    assert.is_nil(fake.remote_events[Kernel.DevConfig.GM_CHANNEL])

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
    local snapshots = fake:outbound(Protocol.CHANNELS.SNAPSHOT)
    local before = assert(Protocol.decode(snapshots[#snapshots].payload))

    send_command(Protocol.new_message(Protocol.MESSAGE_TYPES.GM_COMMAND, 3, {
      request_id = "forged-gm",
      action = "score.set",
      value = 9999,
    }))
    fake:advance_time(FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)
    snapshots = fake:outbound(Protocol.CHANNELS.SNAPSHOT)
    local after = assert(Protocol.decode(snapshots[#snapshots].payload))
    assert.are.equal(before.snakes[1].score, after.snakes[1].score)

    send_command(Protocol.new_message(Protocol.MESSAGE_TYPES.DIRECTION_INPUT, 4, {
      direction_x = 1,
      direction_y = 0,
    }))
    fake:advance_time(FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)
    snapshots = fake:outbound(Protocol.CHANNELS.SNAPSHOT)
    local latest = assert(Protocol.decode(snapshots[#snapshots].payload))
    assert.are.equal(Protocol.MESSAGE_TYPES.SNAPSHOT, latest.type)
    Kernel.DevConfig.GM_ENABLED = original_flag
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
