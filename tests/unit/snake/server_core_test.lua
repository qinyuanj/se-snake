local Core = require("server.core.api")
local Kernel = require("common.kernel.api")
local Protocol = require("common.protocol.api").Protocol

local Config = Kernel.Config
local Formulas = Kernel.Formulas
local FIXED_SEED = 20261220

local function enterMessage(seq, request_id)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, seq, {
    request_id = request_id,
  })
end

local function fields_of(event)
  local fields = {}
  for key, value in pairs(event) do
    if key ~= "event_type" and key ~= "tick" then
      fields[key] = value
    end
  end
  return fields
end

describe("server.core 公开门面：权威模拟骨架", function()
  it("提交进房指令并推进 tick 后产出存活蛇只读快照与出生事件", function()
    local sim = Core.Simulation.new({ seed = FIXED_SEED })
    assert.are.equal(0, sim:snapshot().tick)

    assert.are.equal(true, sim:submit("acc-1", enterMessage(1, "enter-1"), 1))
    assert.are.equal(1, sim:step())

    local snap = sim:snapshot()
    assert.are.equal(1, snap.tick)
    assert.are.equal(1, #snap.snakes)

    local snake = snap.snakes[1]
    assert.are.equal(1, snake.entity_id)
    assert.are.equal(Protocol.ENTITY_KINDS.PLAYER, snake.kind)
    assert.are.equal("acc-1", snake.account_id)
    assert.are.equal(Config.SCORE.INITIAL, snake.score)
    assert.are.equal(Formulas.initialScore(0), snake.score)
    assert.are.equal(Formulas.segmentsFromScore(snake.score), #snake.segments)
    assert.is_true(snake.color_index >= Protocol.LIMITS.MIN_COLOR_INDEX)
    assert.is_true(snake.color_index <= Config.PALETTE.COLOR_COUNT)
    assert.is_true(snake.x_m >= -Config.ARENA.WIDTH_M / 2)
    assert.is_true(snake.x_m <= Config.ARENA.WIDTH_M / 2)
    assert.is_true(snake.y_m >= -Config.ARENA.HEIGHT_M / 2)
    assert.is_true(snake.y_m <= Config.ARENA.HEIGHT_M / 2)
    assert.is_false(snake.leaving)
    assert.is_false(snake.buffs.mud_slowed)
    assert.are.same({}, snap.pickups)
    assert.are.same({}, snap.placed)
    assert.are.same({}, snap.projectiles)
    assert.are.same({}, snap.effects)
    assert.are.same({}, snap.revive_waiting)

    local events = sim:drain_events()
    assert.are.same({
      {
        event_type = Protocol.EVENT_TYPES.SPAWN,
        tick = 1,
        entity_id = snake.entity_id,
        kind = snake.kind,
        account_id = snake.account_id,
        color_index = snake.color_index,
        x_m = snake.x_m,
        y_m = snake.y_m,
        heading_rad = snake.heading_rad,
        protection_ticks = snake.buffs.protection_ticks,
      },
    }, events)
    assert.are.same({}, sim:drain_events())
  end)

  it("GM 指令在指令阶段产出对齐协议的 GM 注入事件且不改变玩法状态", function()
    local sim = Core.Simulation.new({ seed = FIXED_SEED })
    assert.are.equal(true, sim:submit("acc-1", enterMessage(1, "enter-1"), 1))
    local gm = Protocol.new_message(Protocol.MESSAGE_TYPES.GM_COMMAND, 2, {
      request_id = "gm-1",
      action = "set_score",
      target_id = 1,
      x_m = 12.5,
      y_m = -4.5,
      value = Config.SCORE.INITIAL,
      text = "GM",
    })
    assert.are.equal(true, sim:submit("acc-1", gm, 1))
    assert.are.equal(1, sim:step())

    local events = sim:drain_events()
    assert.are.equal(2, #events)
    assert.are.equal(Protocol.EVENT_TYPES.SPAWN, events[1].event_type)
    assert.are.same({
      event_type = Protocol.EVENT_TYPES.GM_INJECT,
      tick = 1,
      action = "set_score",
      entity_id = 1,
      x_m = 12.5,
      y_m = -4.5,
      value = Config.SCORE.INITIAL,
      text = "GM",
    }, events[2])
    assert.are.equal(Config.SCORE.INITIAL, sim:snapshot().snakes[1].score)
  end)

  it("事件构建覆盖击杀、阵亡、掉落、复活、购买、榜单增量与 GM 注入并与协议 schema 对齐", function()
    local sample_events = {
      {
        event_type = Protocol.EVENT_TYPES.KILL,
        tick = 90,
        killer_id = 1,
        victim_id = 2,
        cause = Protocol.DEATH_CAUSES.SNAKE_BODY,
      },
      {
        event_type = Protocol.EVENT_TYPES.DEATH,
        tick = 90,
        entity_id = 2,
        cause = Protocol.DEATH_CAUSES.WALL,
        x_m = 0,
        y_m = 0,
      },
      {
        event_type = Protocol.EVENT_TYPES.DROP,
        tick = 91,
        pickup_id = 10,
        pickup_kind = Protocol.PICKUP_KINDS.FOOD10,
        x_m = 1,
        y_m = -1,
        source_entity_id = 2,
      },
      {
        event_type = Protocol.EVENT_TYPES.REVIVE,
        tick = 92,
        entity_id = 2,
        account_id = "acc-2",
        mode = Protocol.REVIVE_MODES.KEEP_REVIVE,
        x_m = 0,
        y_m = 0,
        heading_rad = 0,
        protection_ticks = Config.SPAWN.PROTECTION_S * Config.TICK_RATE,
        score = Formulas.initialScore(0),
        session_revive_count = 1,
        lifetime_revive_count = 1,
      },
      {
        event_type = Protocol.EVENT_TYPES.PURCHASE_RESULT,
        tick = 93,
        entity_id = 2,
        account_id = "acc-2",
        request_id = "buy-1",
        product = Protocol.UPGRADES.REVIVE_TIME_CARD,
        ok = true,
        level = 1,
        max_level = Config.PERMANENT_UPGRADES.REVIVE_TIME_CARD.MAX_LEVELS,
      },
      {
        event_type = Protocol.EVENT_TYPES.LEADERBOARD_DELTA,
        tick = 94,
        board = Protocol.LEADERBOARD_BOARDS.KILLS,
        account_id = "acc-1",
        delta = 1,
      },
      {
        event_type = Protocol.EVENT_TYPES.GM_INJECT,
        tick = 95,
        action = "set_score",
        entity_id = 1,
        x_m = 0,
        y_m = 0,
        value = Config.SCORE.INITIAL,
        text = "GM",
      },
    }

    for index, expected in ipairs(sample_events) do
      local event, err = Core.Events.build(expected.event_type, expected.tick, fields_of(expected))
      assert.is_nil(err, tostring(err))
      assert.are.same(expected, event)

      local message = Protocol.new_message(Protocol.MESSAGE_TYPES.EVENT, index, {
        events = { event },
      })
      local encoded, encode_err = Protocol.encode(message)
      assert.is_string(encoded, tostring(encode_err))
      local decoded = assert(Protocol.decode(encoded))
      assert.are.same(expected, decoded.events[1])
    end
  end)

  it("公开固定十阶段顺序且顺序表不可修改", function()
    local expected = {
      "commands",
      "movement",
      "absorption_pickup_growth",
      "entity_settlement",
      "collision_kill",
      "death_drop",
      "refresh",
      "npc",
      "timers",
      "snapshot_events",
    }
    assert.are.equal(#expected, #Core.PHASES)
    for i = 1, #expected do
      assert.are.equal(expected[i], Core.PHASES[i])
    end

    local ok = pcall(function()
      Core.PHASES[1] = "changed"
    end)
    assert.is_false(ok)
    assert.are.equal("commands", Core.PHASES[1])
  end)

  it("相同输入与种子产生完全一致的快照和事件序列，且整数 tick 不依赖浮点累加", function()
    local function run(seed)
      local sim = Core.Simulation.new({ seed = seed })
      assert.are.equal(true, sim:submit("acc-1", enterMessage(1, "enter-1"), 1))
      assert.are.equal(true, sim:submit("acc-2", enterMessage(1, "enter-2"), 1))
      local gm = Protocol.new_message(Protocol.MESSAGE_TYPES.GM_COMMAND, 2, {
        request_id = "gm-1",
        action = "inspect",
        target_id = 1,
      })
      assert.are.equal(true, sim:submit("acc-1", gm, 2))

      local events = {}
      local total_steps = Config.TICK_RATE * 2
      for _ = 1, total_steps do
        local advanced = sim:step()
        assert.are.equal("integer", math.type(advanced))
        for _, event in ipairs(sim:drain_events()) do
          events[#events + 1] = event
        end
      end
      local snapshot = sim:snapshot()
      assert.are.equal(total_steps, snapshot.tick)
      assert.are.equal("integer", math.type(snapshot.tick))
      return snapshot, events
    end

    local snap_a, events_a = run(FIXED_SEED)
    local snap_b, events_b = run(FIXED_SEED)
    assert.are.same(events_a, events_b)
    assert.are.equal(3, #events_a)

    local encoded_a = assert(Protocol.encode(Protocol.new_message(
      Protocol.MESSAGE_TYPES.SNAPSHOT,
      1,
      snap_a
    )))
    local encoded_b = assert(Protocol.encode(Protocol.new_message(
      Protocol.MESSAGE_TYPES.SNAPSHOT,
      1,
      snap_b
    )))
    assert.are.equal(encoded_a, encoded_b)

    local snap_c = run(FIXED_SEED + 1)
    local encoded_c = assert(Protocol.encode(Protocol.new_message(
      Protocol.MESSAGE_TYPES.SNAPSHOT,
      1,
      snap_c
    )))
    assert.are_not.equal(encoded_a, encoded_c)
    assert.are.equal(1, snap_a.snakes[1].entity_id)
    assert.are.equal(2, snap_a.snakes[2].entity_id)
  end)

  it("指令按绝对 tick 与提交顺序结算，并复用协议网关拒绝重复和过期请求", function()
    local sim = Core.Simulation.new({ seed = FIXED_SEED })
    assert.are.equal(true, sim:submit("acc-1", enterMessage(1, "enter-1"), 2))
    assert.are.equal(true, sim:submit("acc-1", enterMessage(1, "enter-1"), 2))
    assert.are.equal(1, sim:step())
    assert.are.equal(0, #sim:snapshot().snakes)
    assert.are.same({}, sim:drain_events())

    assert.are.equal(true, sim:submit("acc-2", enterMessage(1, "enter-2")))
    local past_ok, past_err = sim:submit("acc-3", enterMessage(1, "enter-3"), 1)
    assert.is_false(past_ok)
    assert.is_string(past_err)

    assert.are.equal(2, sim:step())
    local snap = sim:snapshot()
    assert.are.equal(2, #snap.snakes)
    assert.are.equal("acc-1", snap.snakes[1].account_id)
    assert.are.equal("acc-2", snap.snakes[2].account_id)
    assert.are.equal(1, snap.snakes[1].entity_id)
    assert.are.equal(2, snap.snakes[2].entity_id)
    local events = sim:drain_events()
    assert.are.equal(2, #events)
    assert.are.equal(2, events[1].tick)
    assert.are.equal(2, events[2].tick)

    local stale_gm = Protocol.new_message(Protocol.MESSAGE_TYPES.GM_COMMAND, 1, {
      request_id = "gm-stale",
      action = "inspect",
    })
    assert.are.equal(true, sim:submit("acc-1", stale_gm, 3))
    assert.are.equal(3, sim:step())
    assert.are.same({}, sim:drain_events())

    local fresh_gm = Protocol.new_message(Protocol.MESSAGE_TYPES.GM_COMMAND, 2, {
      request_id = "gm-fresh",
      action = "inspect",
    })
    assert.are.equal(true, sim:submit("acc-1", fresh_gm, 4))
    assert.are.equal(4, sim:step())
    local fresh_events = sim:drain_events()
    assert.are.equal(1, #fresh_events)
    assert.are.equal(Protocol.EVENT_TYPES.GM_INJECT, fresh_events[1].event_type)
  end)

  it("公开快照为递归只读副本，事件与快照的外部修改不污染内部状态", function()
    local sim = Core.Simulation.new({ seed = FIXED_SEED })
    assert.are.equal(true, sim:submit("acc-1", enterMessage(1, "enter-1")))
    assert.are.equal(1, sim:step())

    local snapshot = sim:snapshot()
    local original_x = snapshot.snakes[1].x_m
    local mutations = {
      function() snapshot.tick = 99 end,
      function() snapshot.snakes[1].score = 0 end,
      function() snapshot.snakes[1].attributes.speed_tier = 3 end,
      function() snapshot.snakes[1].segments[1].x_m = 0 end,
    }
    for _, mutate in ipairs(mutations) do
      local ok = pcall(mutate)
      assert.is_false(ok)
    end

    local fresh = sim:snapshot()
    assert.are.equal(1, fresh.tick)
    assert.are.equal(Config.SCORE.INITIAL, fresh.snakes[1].score)
    assert.are.equal(0, fresh.snakes[1].attributes.speed_tier)
    assert.are.equal(original_x, fresh.snakes[1].x_m)

    local events = sim:drain_events()
    assert.are.equal(1, #events)
    events[1].entity_id = 999
    events[1].x_m = -99
    local gm = Protocol.new_message(Protocol.MESSAGE_TYPES.GM_COMMAND, 2, {
      request_id = "gm-after-copy",
      action = "inspect",
    })
    assert.are.equal(true, sim:submit("acc-1", gm))
    assert.are.equal(2, sim:step())
    local next_events = sim:drain_events()
    assert.are.equal(1, #next_events)
    assert.are.equal(Protocol.EVENT_TYPES.GM_INJECT, next_events[1].event_type)
    assert.are.equal("inspect", next_events[1].action)
    assert.are.equal(1, sim:snapshot().snakes[1].entity_id)
    assert.are.equal(original_x, sim:snapshot().snakes[1].x_m)
  end)

  it("指令入队拒绝非法账号、非法消息与越界 tick", function()
    local sim = Core.Simulation.new({ seed = FIXED_SEED })
    local overlong_account = string.rep("a", Protocol.LIMITS.MAX_ACCOUNT_ID_BYTES + 1)
    local cases = {
      { "", enterMessage(1, "enter-empty") },
      { overlong_account, enterMessage(1, "enter-long") },
      { "acc-1", "not-a-message" },
      { "acc-1", enterMessage(1, "enter-overflow"), Protocol.LIMITS.MAX_TICK + 1 },
    }
    for _, case in ipairs(cases) do
      local ok, err = sim:submit(case[1], case[2], case[3])
      assert.is_false(ok)
      assert.is_string(err)
    end
  end)

  it("事件构建拒绝未知类型、非法 tick 与保留字段覆盖", function()
    local event, err = Core.Events.build("unknown_event", 0, {})
    assert.is_nil(event)
    assert.are.equal(Protocol.ERRORS.INVALID_FIELD, err)

    event, err = Core.Events.build(Protocol.EVENT_TYPES.KILL, -1, {})
    assert.is_nil(event)
    assert.are.equal(Protocol.ERRORS.INVALID_FIELD, err)

    event, err = Core.Events.build(Protocol.EVENT_TYPES.KILL, 1, { tick = 2 })
    assert.is_nil(event)
    assert.are.equal(Protocol.ERRORS.INVALID_FIELD, err)
  end)
end)
