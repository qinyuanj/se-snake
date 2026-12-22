local Core = require("tests.support.player_core")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local FakeRng = require("tests.support.fake_rng")

local Config = Kernel.Config
local Formulas = Kernel.Formulas
local FIXED_SEED = 20261220

local function enterMessage(seq, request_id)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, seq, {
    request_id = request_id,
  })
end

local function selectColorMessage(seq, request_id, color_index)
  local fields = { request_id = request_id }
  if color_index ~= nil then
    fields.color_index = color_index
  end
  return Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, seq, fields)
end

local function chooseReviveMessage(seq, request_id)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, seq, {
    request_id = request_id,
    mode = Protocol.REVIVE_MODES.FREE,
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

local function assert_read_only_pairs(proxy)
  local iter, state, var = pairs(proxy)
  assert.is_function(iter)
  assert.are_not.equal("table", type(state), "pairs 的 state 不得暴露可变表")
  if type(var) == "table" then
    pcall(rawset, var, "__pairs_probe", true)
  end

  local manual = {}
  local manual_keys = {}
  local key, value = iter(state, var)
  while key ~= nil do
    assert.is_nil(manual[key], "pairs 遍历不得重复返回键")
    manual[key] = value
    manual_keys[#manual_keys + 1] = key
    var = key
    key, value = iter(state, var)
  end
  assert.is_nil(iter(state, var), "pairs 迭代结束后不得重新从头遍历")

  local iterated = {}
  local iterated_keys = {}
  for iterated_key, iterated_value in pairs(proxy) do
    iterated[iterated_key] = iterated_value
    iterated_keys[#iterated_keys + 1] = iterated_key
  end
  assert.are.equal(#manual_keys, #iterated_keys)
  for index = 1, #manual_keys do
    assert.are.equal(manual_keys[index], iterated_keys[index])
  end
  for key_name, item in pairs(manual) do
    assert.are.equal(item, iterated[key_name])
  end
  assert.is_nil(manual.__pairs_probe, "var 写入不得污染 pairs 遍历结果")
  assert.is_nil(next(proxy), "外部写入 pairs 返回值不得给代理添加原始键")
  return manual, manual_keys
end

local function constant_rng(unit)
  return {
    range_float = function(_, min_value, max_value)
      return min_value + (max_value - min_value) * unit
    end,
  }
end

local function distance_between(ax, ay, bx, by)
  local dx = ax - bx
  local dy = ay - by
  return math.sqrt(dx * dx + dy * dy)
end

describe("server.arena 公开门面：权威模拟骨架", function()
  it("进入房间先安全等待，合法选色后才出生并产出出生事件", function()
    local sim = Core.Simulation.new({ seed = FIXED_SEED })
    assert.are.equal(0, sim:snapshot().tick)

    assert.are.equal(true, sim:submit("acc-1", enterMessage(1, "enter-1"), 1))
    assert.are.equal(1, sim:step())
    assert.are.equal(0, #sim:snapshot().snakes)
    assert.are.same({}, sim:drain_events())

    assert.are.equal(true, sim:submit("acc-1", selectColorMessage(2, "color-1", 5), 2))
    assert.are.equal(2, sim:step())

    local snap = sim:snapshot()
    assert.are.equal(2, snap.tick)
    assert.are.equal(1, #snap.snakes)

    local snake = snap.snakes[1]
    assert.are.equal(1, snake.entity_id)
    assert.are.equal(Protocol.ENTITY_KINDS.PLAYER, snake.kind)
    assert.are.equal("acc-1", snake.account_id)
    assert.are.equal(Config.SCORE.INITIAL, snake.score)
    assert.are.equal(Formulas.initialScore(0), snake.score)
    assert.are.equal(Formulas.segmentsFromScore(snake.score), #snake.segments)
    assert.are.equal(5, snake.color_index)
    local half_width_m = Config.ARENA.WIDTH_M / 2
    local half_height_m = Config.ARENA.HEIGHT_M / 2
    local margin_m = Config.SPAWN.BOUNDARY_MARGIN_M
    assert.is_true(snake.x_m >= -half_width_m + margin_m)
    assert.is_true(snake.x_m <= half_width_m - margin_m)
    assert.is_true(snake.y_m >= -half_height_m + margin_m)
    assert.is_true(snake.y_m <= half_height_m - margin_m)
    local protection_ticks = Config.SPAWN.PROTECTION_S * Config.TICK_RATE
    assert.are.equal(protection_ticks, snake.buffs.protection_ticks)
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
        tick = 2,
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

  it("未进房、未选色或非法颜色选择均被拒绝且不生成实体", function()
    local no_enter = Core.Simulation.new({ seed = FIXED_SEED })
    assert.are.equal(true, no_enter:submit("acc-1", selectColorMessage(1, "color-no-enter", 3), 1))
    assert.are.equal(1, no_enter:step())
    assert.are.equal(0, #no_enter:snapshot().snakes)
    assert.are.same({}, no_enter:drain_events())

    local invalid_colors = {
      Protocol.LIMITS.MIN_COLOR_INDEX - 1,
      Config.PALETTE.COLOR_COUNT + 1,
      2.5,
      "3",
    }
    for _, invalid_color in ipairs(invalid_colors) do
      local sim = Core.Simulation.new({ seed = FIXED_SEED })
      assert.are.equal(true, sim:submit("acc-1", enterMessage(1, "enter-invalid"), 1))
      assert.are.equal(1, sim:step())
      assert.are.equal(true, sim:submit("acc-1", selectColorMessage(2, "color-invalid", invalid_color), 2))
      assert.are.equal(2, sim:step())
      assert.are.equal(0, #sim:snapshot().snakes)
      assert.are.same({}, sim:drain_events())
    end

    local missing = Core.Simulation.new({ seed = FIXED_SEED })
    assert.are.equal(true, missing:submit("acc-1", enterMessage(1, "enter-missing"), 1))
    assert.are.equal(1, missing:step())
    assert.are.equal(true, missing:submit("acc-1", selectColorMessage(2, "color-missing", nil), 2))
    assert.are.equal(2, missing:step())
    assert.are.equal(0, #missing:snapshot().snakes)
    assert.are.same({}, missing:drain_events())

    for color_index = Protocol.LIMITS.MIN_COLOR_INDEX, Config.PALETTE.COLOR_COUNT do
      local sim = Core.Simulation.new({ seed = FIXED_SEED })
      assert.are.equal(true, sim:submit("acc-1", enterMessage(1, "enter-all"), 1))
      assert.are.equal(true, sim:submit("acc-1", selectColorMessage(2, "color-all", color_index), 1))
      assert.are.equal(1, sim:step())
      assert.are.equal(color_index, sim:snapshot().snakes[1].color_index)
    end

    local recover = Core.Simulation.new({ seed = FIXED_SEED })
    assert.are.equal(true, recover:submit("acc-1", enterMessage(1, "enter-recover"), 1))
    assert.are.equal(1, recover:step())
    assert.are.equal(true, recover:submit("acc-1", selectColorMessage(2, "color-recover-bad", 0), 2))
    assert.are.equal(2, recover:step())
    assert.are.equal(0, #recover:snapshot().snakes)
    assert.are.equal(true, recover:submit("acc-1", selectColorMessage(3, "color-recover-ok", 6), 3))
    assert.are.equal(3, recover:step())
    assert.are.equal(1, #recover:snapshot().snakes)
    assert.are.equal(6, recover:snapshot().snakes[1].color_index)

    local active = Core.Simulation.new({ seed = FIXED_SEED })
    assert.are.equal(true, active:submit("acc-1", enterMessage(1, "enter-active"), 1))
    assert.are.equal(true, active:submit("acc-1", selectColorMessage(2, "color-active", 4), 1))
    assert.are.equal(1, active:step())
    assert.are.equal(1, #active:drain_events())
    assert.are.equal(true, active:submit("acc-1", selectColorMessage(3, "color-again", 9), 2))
    assert.are.equal(2, active:step())
    assert.are.equal(1, #active:snapshot().snakes)
    assert.are.equal(4, active:snapshot().snakes[1].color_index)
    assert.are.same({}, active:drain_events())
  end)

  it("安全出生点满足边界净空并避开全部蛇头蛇身阻挡点", function()
    local half_width_m = Config.ARENA.WIDTH_M / 2
    local half_height_m = Config.ARENA.HEIGHT_M / 2
    local margin_m = Config.SPAWN.BOUNDARY_MARGIN_M
    local clearance_m = Config.SPAWN.SNAKE_CLEARANCE_M
    local safe_x, safe_y = Core.Spawn.choose_safe_point(constant_rng(0.5), {
      { x_m = half_width_m - margin_m, y_m = half_height_m - margin_m },
    })
    assert.are.equal(0, safe_x)
    assert.are.equal(0, safe_y)

    local blockers = {
      { x_m = clearance_m - 1, y_m = 0 },
      { x_m = 0, y_m = clearance_m - 1 },
    }
    local fallback_x, fallback_y = Core.Spawn.choose_safe_point(constant_rng(0.5), blockers)
    assert.is_true(fallback_x >= -half_width_m + margin_m)
    assert.is_true(fallback_x <= half_width_m - margin_m)
    assert.is_true(fallback_y >= -half_height_m + margin_m)
    assert.is_true(fallback_y <= half_height_m - margin_m)
    for _, blocker in ipairs(blockers) do
      assert.is_true(distance_between(fallback_x, fallback_y, blocker.x_m, blocker.y_m) >= clearance_m)
    end
  end)

  it("随机候选全部不可用时兜底选择安全区内的最远可用点", function()
    local half_width_m = Config.ARENA.WIDTH_M / 2
    local half_height_m = Config.ARENA.HEIGHT_M / 2
    local margin_m = Config.SPAWN.BOUNDARY_MARGIN_M
    local max_safe_x_m = half_width_m - margin_m
    local max_safe_y_m = half_height_m - margin_m
    local max_clearance_m = distance_between(max_safe_x_m, max_safe_y_m, 0, 0)

    local chosen_x_m, chosen_y_m = Core.Spawn.choose_safe_point(constant_rng(0.5), {
      { x_m = 0, y_m = 0 },
    })
    assert.is_true(chosen_x_m >= -max_safe_x_m)
    assert.is_true(chosen_x_m <= max_safe_x_m)
    assert.is_true(chosen_y_m >= -max_safe_y_m)
    assert.is_true(chosen_y_m <= max_safe_y_m)
    local clearance_m = distance_between(chosen_x_m, chosen_y_m, 0, 0)
    assert.is_true(clearance_m >= max_clearance_m - 1e-9)
  end)

  it("安全出生点为初始蛇身节同时预留净空", function()
    local clearance_m = Config.SPAWN.SNAKE_CLEARANCE_M
    local blockers = { { x_m = 0, y_m = -clearance_m } }
    local head_x_m, head_y_m = Core.Spawn.choose_safe_point(constant_rng(0.5), blockers)
    assert.are.equal(0, head_x_m)
    assert.are.equal(0, head_y_m)

    local body_offset_m = -1
    local chosen_x_m, chosen_y_m = Core.Spawn.choose_safe_point(
      constant_rng(0.5),
      blockers,
      0,
      body_offset_m
    )
    assert.is_true(distance_between(chosen_x_m, chosen_y_m, 0, 0) > 0)
    assert.is_true(distance_between(
      chosen_x_m,
      chosen_y_m + body_offset_m,
      blockers[1].x_m,
      blockers[1].y_m
    ) >= clearance_m)
  end)

  it("连续出生点在固定种子下可复现且满足边界与所有存活蛇头蛇身净空", function()
    local player_count = 100
    local function run(seed)
      local sim = Core.Simulation.new({ seed = seed })
      for index = 1, player_count do
        local account_id = "acc-" .. index
        assert.are.equal(true, sim:submit(account_id, enterMessage(1, account_id .. ":enter"), 1))
        assert.are.equal(true, sim:submit(account_id, selectColorMessage(2, account_id .. ":color", (index % Config.PALETTE.COLOR_COUNT) + 1), 1))
      end
      assert.are.equal(1, sim:step())
      local snap = sim:snapshot()
      assert.are.equal(player_count, #snap.snakes)

      local half_width_m = Config.ARENA.WIDTH_M / 2
      local half_height_m = Config.ARENA.HEIGHT_M / 2
      local margin_m = Config.SPAWN.BOUNDARY_MARGIN_M
      local clearance_m = Config.SPAWN.SNAKE_CLEARANCE_M
      for _, snake in ipairs(snap.snakes) do
        assert.is_true(snake.x_m >= -half_width_m + margin_m)
        assert.is_true(snake.x_m <= half_width_m - margin_m)
        assert.is_true(snake.y_m >= -half_height_m + margin_m)
        assert.is_true(snake.y_m <= half_height_m - margin_m)
      end
      for i = 1, #snap.snakes do
        local snake = snap.snakes[i]
        for j = 1, #snap.snakes do
          if i ~= j then
            local other = snap.snakes[j]
            assert.is_true(distance_between(snake.x_m, snake.y_m, other.x_m, other.y_m) >= clearance_m - 1e-9)
            for _, segment in ipairs(other.segments) do
              assert.is_true(distance_between(snake.x_m, snake.y_m, segment.x_m, segment.y_m) >= clearance_m - 1e-9)
            end
          end
        end
      end
      return snap
    end

    local snap_a = run(FIXED_SEED)
    local snap_b = run(FIXED_SEED)
    assert.are.same(snap_a, snap_b)
  end)

  it("出生保护为 3 秒整数 tick，逐 tick 递减并在到期后解除", function()
    local sim = Core.Simulation.new({ seed = FIXED_SEED })
    assert.are.equal(true, sim:submit("acc-1", enterMessage(1, "enter-protect"), 1))
    assert.are.equal(true, sim:submit("acc-1", selectColorMessage(2, "color-protect", 3), 1))
    assert.are.equal(1, sim:step())

    local initial_ticks = Config.SPAWN.PROTECTION_S * Config.TICK_RATE
    local initial = sim:snapshot().snakes[1]
    assert.are.equal(initial_ticks, initial.buffs.protection_ticks)
    assert.are.equal("integer", math.type(initial.buffs.protection_ticks))
    assert.is_true(Core.Collision.is_invulnerable(initial))
    local events = sim:drain_events()
    assert.are.equal(1, #events)
    assert.are.equal(initial_ticks, events[1].protection_ticks)

    for remaining = initial_ticks - 1, 1, -1 do
      sim:step()
      local current = sim:snapshot().snakes[1]
      assert.are.equal(remaining, current.buffs.protection_ticks)
      assert.is_true(Core.Collision.is_invulnerable(current))
    end

    sim:step()
    local expired = sim:snapshot().snakes[1]
    assert.are.equal(0, expired.buffs.protection_ticks)
    assert.is_false(Core.Collision.is_invulnerable(expired))
    sim:step()
    assert.are.equal(0, sim:snapshot().snakes[1].buffs.protection_ticks)
  end)

  it("统一无敌判定同时覆盖出生保护与金钟罩，并支持权威态与快照态", function()
    assert.is_true(Core.Collision.is_invulnerable({ protection_ticks = 1, golden_bell_ticks = 0 }))
    assert.is_true(Core.Collision.is_invulnerable({ protection_ticks = 0, golden_bell_ticks = 1 }))
    assert.is_false(Core.Collision.is_invulnerable({ protection_ticks = 0, golden_bell_ticks = 0 }))
    assert.is_true(Core.Collision.is_invulnerable({
      buffs = { protection_ticks = 1, golden_bell_ticks = 0 },
    }))
    assert.is_true(Core.Collision.is_invulnerable({
      buffs = { protection_ticks = 0, golden_bell_ticks = 1 },
    }))
    assert.is_false(Core.Collision.is_invulnerable({
      buffs = { protection_ticks = 0, golden_bell_ticks = 0 },
    }))
    assert.is_false(Core.Collision.is_invulnerable(nil))
  end)

  it("同一会话复活沿用已选配色，并在其他存活蛇净空之外重新出生", function()
    local half_width_m = Config.ARENA.WIDTH_M / 2
    local half_height_m = Config.ARENA.HEIGHT_M / 2
    local margin_m = Config.SPAWN.BOUNDARY_MARGIN_M
    local safe_min_x_m = -half_width_m + margin_m
    local safe_max_x_m = half_width_m - margin_m
    local second_x_unit = (-60 - safe_min_x_m) / (safe_max_x_m - safe_min_x_m)
    local rng = FakeRng.new({
      unit_values = { 0.5, 1.0, 0.5, 0.5, second_x_unit, 0.5 },
      unit_default = 0.0,
      int_default = 1,
    })
    local sim = Core.Simulation.new({ rng = rng })
    assert.are.equal(true, sim:submit("acc-1", enterMessage(1, "enter-r1"), 1))
    assert.are.equal(true, sim:submit("acc-1", selectColorMessage(2, "color-r1", 9), 1))
    assert.are.equal(true, sim:submit("acc-2", enterMessage(1, "enter-r2"), 1))
    assert.are.equal(true, sim:submit("acc-2", selectColorMessage(2, "color-r2", 3), 1))
    assert.are.equal(1, sim:step())
    sim:drain_events()

    local death_tick = 1 + Config.SPAWN.PROTECTION_S * Config.TICK_RATE
    for tick = 2, death_tick do
      assert.are.equal(tick, sim:step())
    end
    sim:drain_events()
    local waiting_entry = nil
    for _, entry in ipairs(sim:snapshot().revive_waiting) do
      if entry.account_id == "acc-1" then
        waiting_entry = entry
        break
      end
    end
    assert.is_not_nil(waiting_entry)
    for _ = 1, waiting_entry.remaining_ticks do
      sim:step()
    end
    local ready_tick = sim:snapshot().tick
    assert.are.equal(true, sim:submit(
      "acc-1",
      chooseReviveMessage(3, "free-r1"),
      ready_tick + 1
    ))
    assert.are.equal(ready_tick + 1, sim:step())

    local snap = sim:snapshot()
    assert.are.equal(2, #snap.snakes)
    local revived = snap.snakes[1]
    local other = snap.snakes[2]
    assert.are.equal(9, revived.color_index)
    assert.are.equal(Config.SPAWN.PROTECTION_S * Config.TICK_RATE, revived.buffs.protection_ticks)
    assert.is_true(Core.Collision.is_invulnerable(revived))

    local clearance_m = Config.SPAWN.SNAKE_CLEARANCE_M
    assert.is_true(revived.x_m >= -half_width_m + margin_m)
    assert.is_true(revived.x_m <= half_width_m - margin_m)
    assert.is_true(revived.y_m >= -half_height_m + margin_m)
    assert.is_true(revived.y_m <= half_height_m - margin_m)
    assert.is_true(distance_between(revived.x_m, revived.y_m, other.x_m, other.y_m) >= clearance_m - 1e-9)
    for _, segment in ipairs(other.segments) do
      assert.is_true(distance_between(revived.x_m, revived.y_m, segment.x_m, segment.y_m) >= clearance_m - 1e-9)
    end

    assert.is_false(sim:leave("acc-unknown"))
    local waiting = Core.Simulation.new({ seed = FIXED_SEED })
    assert.are.equal(true, waiting:submit("acc-wait", enterMessage(1, "enter-wait"), 1))
    assert.are.equal(1, waiting:step())
    assert.are.equal(true, waiting:submit("acc-wait", chooseReviveMessage(2, "free-wait"), 2))
    assert.are.equal(2, waiting:step())
    assert.are.equal(0, #waiting:snapshot().snakes)
    assert.are.same({}, waiting:drain_events())
  end)

  it("生产构建下 GM 指令被忽略：不产出事件也不改变玩法状态", function()
    local sim = Core.Simulation.new({ seed = FIXED_SEED })
    assert.are.equal(true, sim:submit("acc-1", enterMessage(1, "enter-1"), 1))
    assert.are.equal(true, sim:submit("acc-1", selectColorMessage(2, "color-1", 7), 1))
    local gm = Protocol.new_message(Protocol.MESSAGE_TYPES.GM_COMMAND, 3, {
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
    assert.are.equal(1, #events)
    assert.are.equal(Protocol.EVENT_TYPES.SPAWN, events[1].event_type)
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

    local phase_values, phase_keys = assert_read_only_pairs(Core.PHASES)
    assert.are.equal(#expected, #phase_keys)
    for index = 1, #expected do
      assert.are.equal(index, phase_keys[index])
      assert.are.equal(expected[index], phase_values[index])
    end
    assert.are.same(expected, Core.PHASES)
  end)

  it("相同输入与种子产生完全一致的快照和事件序列，且整数 tick 不依赖浮点累加", function()
    local function run(seed)
      local sim = Core.Simulation.new({ seed = seed })
      assert.are.equal(true, sim:submit("acc-1", enterMessage(1, "enter-1"), 1))
      assert.are.equal(true, sim:submit("acc-1", selectColorMessage(2, "color-1", 4), 1))
      assert.are.equal(true, sim:submit("acc-2", enterMessage(1, "enter-2"), 1))
      assert.are.equal(true, sim:submit("acc-2", selectColorMessage(2, "color-2", 8), 1))
      local gm = Protocol.new_message(Protocol.MESSAGE_TYPES.GM_COMMAND, 3, {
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
    assert.are.equal(2, #events_a)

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
    assert.are.equal(true, sim:submit("acc-1", selectColorMessage(2, "color-1", 5), 2))
    assert.are.equal(1, sim:step())
    assert.are.equal(0, #sim:snapshot().snakes)
    assert.are.same({}, sim:drain_events())

    assert.are.equal(true, sim:submit("acc-2", enterMessage(1, "enter-2")))
    assert.are.equal(true, sim:submit("acc-2", selectColorMessage(2, "color-2", 6)))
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

    local fresh_gm = Protocol.new_message(Protocol.MESSAGE_TYPES.GM_COMMAND, 3, {
      request_id = "gm-fresh",
      action = "inspect",
    })
    assert.are.equal(true, sim:submit("acc-1", fresh_gm, 4))
    assert.are.equal(4, sim:step())
    local fresh_events = sim:drain_events()
    -- 生产构建下 GM 指令被忽略，既不产出事件也不影响后续指令流。
    assert.are.equal(0, #fresh_events)
  end)

  it("公开快照为递归只读副本，事件与快照的外部修改不污染内部状态", function()
    local sim = Core.Simulation.new({ seed = FIXED_SEED })
    assert.are.equal(true, sim:submit("acc-1", enterMessage(1, "enter-1")))
    assert.are.equal(true, sim:submit("acc-1", selectColorMessage(2, "color-1", 5)))
    assert.are.equal(1, sim:step())

    local snapshot = sim:snapshot()
    local original_x = snapshot.snakes[1].x_m
    local original_heading = snapshot.snakes[1].heading_rad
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

    local snapshot_fields, snapshot_keys = assert_read_only_pairs(snapshot)
    assert.are.equal(7, #snapshot_keys)
    for _, field in ipairs({
      "tick", "snakes", "pickups", "placed", "projectiles", "effects", "revive_waiting",
    }) do
      assert.is_not_nil(snapshot_fields[field], "pairs 缺少快照字段: " .. field)
      assert.are.equal(snapshot[field], snapshot_fields[field])
    end
    local snake_fields = assert_read_only_pairs(snapshot.snakes[1])
    assert.are.equal(original_x, snake_fields.x_m)
    assert_read_only_pairs(snapshot.snakes[1].segments[1])
    local attribute_fields = assert_read_only_pairs(snapshot.snakes[1].attributes)
    assert.are.equal(0, attribute_fields.speed_tier)
    assert.are.equal(1, snapshot.tick)
    assert.are.equal(Config.SCORE.INITIAL, snapshot.snakes[1].score)
    assert.are.same(
      { speed_tier = 0, size_tier = 0, magnet_tier = 0 },
      snapshot.snakes[1].attributes
    )

    local events = sim:drain_events()
    assert.are.equal(1, #events)
    events[1].entity_id = 999
    events[1].x_m = -99
    assert.are.equal(true, sim:submit("acc-2", enterMessage(1, "enter-2")))
    assert.are.equal(true, sim:submit("acc-2", selectColorMessage(2, "color-2", 6)))
    assert.are.equal(2, sim:step())
    local next_events = sim:drain_events()
    assert.are.equal(1, #next_events)
    assert.are.equal(Protocol.EVENT_TYPES.SPAWN, next_events[1].event_type)
    assert.are.equal(2, next_events[1].entity_id)
    assert.are.equal("acc-2", next_events[1].account_id)
    assert.are.equal(1, sim:snapshot().snakes[1].entity_id)
    local moved = sim:snapshot().snakes[1]
    local step_m = Formulas.effectiveSpeedMps(0, 0, false, false, false) / Config.TICK_RATE
    assert.is_near(original_x + math.cos(original_heading) * step_m, moved.x_m, 1e-9)
  end)

  it("生产构建下 GM 指令即使直接入队也不产出事件", function()
    local sim = Core.Simulation.new({ seed = FIXED_SEED })
    assert.are.equal(true, sim:submit("acc-1", enterMessage(1, "enter-1")))
    assert.are.equal(true, sim:submit("acc-1", selectColorMessage(2, "color-1", 5)))
    assert.are.equal(1, sim:step())
    sim:drain_events()
    local gm = Protocol.new_message(Protocol.MESSAGE_TYPES.GM_COMMAND, 3, {
      request_id = "gm-after-copy",
      action = "inspect",
    })
    assert.are.equal(true, sim:submit("acc-1", gm))
    assert.are.equal(2, sim:step())
    local next_events = sim:drain_events()
    assert.are.equal(0, #next_events)
    assert.are.equal(1, sim:snapshot().snakes[1].entity_id)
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
