local Core = require("server.arena.api")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol

local Config = Kernel.Config
local FIXED_SEED = 20261220
local HALF_WIDTH_M = Config.ARENA.WIDTH_M / 2
local HALF_HEIGHT_M = Config.ARENA.HEIGHT_M / 2
local SPAWN_MARGIN_M = Config.SPAWN.BOUNDARY_MARGIN_M
local NATURAL_MIN_X_M = -HALF_WIDTH_M + Config.NATURAL_SPAWN_POOL.BOUNDARY_MARGIN_M
local NATURAL_MAX_X_M = HALF_WIDTH_M - Config.NATURAL_SPAWN_POOL.BOUNDARY_MARGIN_M
local NATURAL_MIN_Y_M = -HALF_HEIGHT_M + Config.NATURAL_SPAWN_POOL.BOUNDARY_MARGIN_M
local NATURAL_MAX_Y_M = HALF_HEIGHT_M - Config.NATURAL_SPAWN_POOL.BOUNDARY_MARGIN_M
local BASE_STEP_M = Config.MOVEMENT.BASE_SPEED_MPS / Config.TICK_RATE
local CLEARANCE_SQ = Config.SPAWN.SNAKE_CLEARANCE_M * Config.SPAWN.SNAKE_CLEARANCE_M
local PROTECTION_TICKS = Config.SPAWN.PROTECTION_S * Config.TICK_RATE

local function new_spawn_override_rng()
  local queue = {}
  local rng = {
    queue = queue,
  }
  function rng:enqueue_unit(unit)
    queue[#queue + 1] = unit
  end
  function rng:range_int(min_value, _max_value)
    return min_value
  end
  function rng:range_float(min_value, max_value)
    local unit = 0.5
    if #queue > 0 then
      unit = table.remove(queue, 1)
    end
    return min_value + (max_value - min_value) * unit
  end
  return rng
end

local function new_script_rng()
  local rng = {
    floats = {},
    ints = {},
    float_default = 0.005,
    int_default = 1,
  }
  function rng:push_float(value)
    self.floats[#self.floats + 1] = value
  end
  function rng:push_int(value)
    self.ints[#self.ints + 1] = value
  end
  function rng:range_int(_min_value, _max_value)
    if #self.ints > 0 then
      return table.remove(self.ints, 1)
    end
    return self.int_default
  end
  function rng:range_float(min_value, max_value)
    local unit = self.float_default
    if #self.floats > 0 then
      unit = table.remove(self.floats, 1)
    end
    return min_value + (max_value - min_value) * unit
  end
  return rng
end

local function to_unit(value, min_value, max_value)
  local unit = (value - min_value) / (max_value - min_value)
  if unit < 0 then
    return 0
  end
  if unit > 1 then
    return 1
  end
  return unit
end

local function enter_message(seq, request_id)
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

local function add_players(sim, account_ids, tick)
  for _, account_id in ipairs(account_ids) do
    assert.are.equal(true, sim:submit(
      account_id,
      enter_message(1, account_id .. ":enter"),
      tick
    ))
    assert.are.equal(true, sim:submit(
      account_id,
      select_color_message(2, account_id .. ":color", 1),
      tick
    ))
  end
end

local function remove_players(sim, ids)
  for _, account_id in ipairs(ids) do
    assert.is_true(sim:leave(account_id))
  end
end

local function account_ids(prefix, count)
  local result = {}
  for index = 1, count do
    result[index] = prefix .. index
  end
  return result
end

local function snakes_of_kind(snapshot, kind)
  local matched = {}
  for _, snake in ipairs(snapshot.snakes) do
    if snake.kind == kind then
      matched[#matched + 1] = snake
    end
  end
  return matched
end

local function find_snake(snapshot, entity_id)
  for _, snake in ipairs(snapshot.snakes) do
    if snake.entity_id == entity_id then
      return snake
    end
  end
  return nil
end

local function npc_partition(snapshot)
  local alive = 0
  local leaving = 0
  local active = 0
  for _, snake in ipairs(snakes_of_kind(snapshot, Protocol.ENTITY_KINDS.NPC)) do
    alive = alive + 1
    if snake.leaving then
      leaving = leaving + 1
    else
      active = active + 1
    end
  end
  return alive, active, leaving
end

local function distance_sq(ax, ay, bx, by)
  local dx = ax - bx
  local dy = ay - by
  return dx * dx + dy * dy
end

describe("server.arena 公开门面：NPC 数量档位与生命周期", function()
  it("无人时不生成 NPC，有真人时按目标档位补足 NPC（含 1 人与 49 人边界）", function()
    local idle = Core.Simulation.new({ seed = FIXED_SEED })
    for _ = 1, 5 do
      idle:step()
    end
    assert.are.same({}, idle:snapshot().snakes)

    local single = Core.Simulation.new({ seed = FIXED_SEED })
    add_players(single, account_ids("solo-", 1), 1)
    assert.are.equal(1, single:step())
    local single_snapshot = single:snapshot()
    local single_npcs = snakes_of_kind(single_snapshot, Protocol.ENTITY_KINDS.NPC)
    assert.are.equal(50, #single_npcs)
    assert.are.equal(1, #snakes_of_kind(single_snapshot, Protocol.ENTITY_KINDS.PLAYER))
    for _, npc in ipairs(single_npcs) do
      assert.is_nil(npc.account_id)
      assert.is_false(npc.leaving)
      assert.are.equal(Config.SCORE.INITIAL, npc.score)
      assert.are.equal(Config.SPAWN.PROTECTION_S * Config.TICK_RATE, npc.buffs.protection_ticks)
      assert.are.equal(0, npc.attributes.speed_tier)
      assert.are.equal(0, npc.attributes.size_tier)
      assert.are.equal(0, npc.attributes.magnet_tier)
      assert.is_nil(npc.held_skill)
    end

    local boundary = Core.Simulation.new({ seed = FIXED_SEED })
    add_players(boundary, account_ids("edge-", 49), 1)
    assert.are.equal(1, boundary:step())
    local boundary_snapshot = boundary:snapshot()
    assert.are.equal(49, #snakes_of_kind(boundary_snapshot, Protocol.ENTITY_KINDS.PLAYER))
    assert.are.equal(50, #snakes_of_kind(boundary_snapshot, Protocol.ENTITY_KINDS.NPC))

    local full = Core.Simulation.new({ seed = FIXED_SEED })
    add_players(full, account_ids("full-", 100), 1)
    assert.are.equal(1, full:step())
    local full_snapshot = full:snapshot()
    assert.are.equal(100, #snakes_of_kind(full_snapshot, Protocol.ENTITY_KINDS.PLAYER))
    assert.are.equal(0, #snakes_of_kind(full_snapshot, Protocol.ENTITY_KINDS.NPC))
  end)

  it("真人增加跨档时把多余 NPC 标记为待退场，覆盖 49/50 至 89/90 全部边界", function()
    local sim = Core.Simulation.new({ seed = FIXED_SEED })
    local added = 49
    add_players(sim, account_ids("edge-", 49), 1)
    assert.are.equal(1, sim:step())
    local alive, active, leaving = npc_partition(sim:snapshot())
    assert.are.equal(50, alive)
    assert.are.equal(50, active)
    assert.are.equal(0, leaving)

    local steps = {
      { add = 1, active = 40, leaving = 10 },
      { add = 10, active = 30, leaving = 20 },
      { add = 10, active = 20, leaving = 30 },
      { add = 10, active = 10, leaving = 40 },
      { add = 10, active = 0, leaving = 50 },
    }
    for _, step_case in ipairs(steps) do
      local ids = {}
      for i = 1, step_case.add do
        added = added + 1
        ids[i] = "edge-" .. added
      end
      local tick = sim:snapshot().tick + 1
      add_players(sim, ids, tick)
      assert.are.equal(tick, sim:step())
      local snapshot = sim:snapshot()
      alive, active, leaving = npc_partition(snapshot)
      assert.are.equal(50, alive)
      assert.are.equal(step_case.active, active)
      assert.are.equal(step_case.leaving, leaving)
    end

    -- 59/69/79/89 档内上界：独立开局避免跨档微步进中自然阵亡干扰计数。
    local upper_bounds = {
      { players = 59, active = 40, leaving = 10 },
      { players = 69, active = 30, leaving = 20 },
      { players = 79, active = 20, leaving = 30 },
      { players = 89, active = 10, leaving = 40 },
    }
    for index, bound in ipairs(upper_bounds) do
      local fresh = Core.Simulation.new({ seed = FIXED_SEED })
      add_players(fresh, account_ids("ub-" .. index .. "-a-", 49), 1)
      assert.are.equal(1, fresh:step())
      add_players(fresh, account_ids("ub-" .. index .. "-b-", bound.players - 49), 2)
      assert.are.equal(2, fresh:step())
      local alive_now, active_now, leaving_now = npc_partition(fresh:snapshot())
      assert.are.equal(50, alive_now)
      assert.are.equal(bound.active, active_now)
      assert.are.equal(bound.leaving, leaving_now)
    end
  end)

  it("12 色调色板随机分配可复现，固定种子首屏 50 NPC 覆盖全部 12 色", function()
    local function collect_colors()
      local sim = Core.Simulation.new({ seed = FIXED_SEED })
      add_players(sim, account_ids("color-", 1), 1)
      assert.are.equal(1, sim:step())
      local colors = {}
      for _, npc in ipairs(snakes_of_kind(sim:snapshot(), Protocol.ENTITY_KINDS.NPC)) do
        colors[#colors + 1] = npc.color_index
      end
      return colors
    end

    local first = collect_colors()
    local second = collect_colors()
    assert.are.same(first, second)
    assert.are.equal(50, #first)

    local seen = {}
    local distinct = 0
    for _, color_index in ipairs(first) do
      assert.is_true(color_index >= Protocol.LIMITS.MIN_COLOR_INDEX)
      assert.is_true(color_index <= Config.PALETTE.COLOR_COUNT)
      if not seen[color_index] then
        seen[color_index] = true
        distinct = distinct + 1
      end
    end
    assert.are.equal(Config.PALETTE.COLOR_COUNT, distinct)
  end)

  it("NPC 满足安全出生边界、与真人净空、3 秒保护且可正常移动", function()
    local sim = Core.Simulation.new({ seed = FIXED_SEED })
    add_players(sim, account_ids("safe-", 1), 1)
    assert.are.equal(1, sim:step())
    local spawn_snap = sim:snapshot()
    local player = snakes_of_kind(spawn_snap, Protocol.ENTITY_KINDS.PLAYER)[1]
    assert.is_not_nil(player)

    local min_x = -HALF_WIDTH_M + SPAWN_MARGIN_M
    local max_x = HALF_WIDTH_M - SPAWN_MARGIN_M
    local min_y = -HALF_HEIGHT_M + SPAWN_MARGIN_M
    local max_y = HALF_HEIGHT_M - SPAWN_MARGIN_M
    local npcs = snakes_of_kind(spawn_snap, Protocol.ENTITY_KINDS.NPC)
    assert.are.equal(50, #npcs)

    local initial_positions = {}
    for _, npc in ipairs(npcs) do
      assert.is_true(npc.x_m >= min_x and npc.x_m <= max_x)
      assert.is_true(npc.y_m >= min_y and npc.y_m <= max_y)
      assert.is_true(distance_sq(npc.x_m, npc.y_m, player.x_m, player.y_m) >= CLEARANCE_SQ)
      for _, segment in ipairs(player.segments) do
        assert.is_true(distance_sq(npc.x_m, npc.y_m, segment.x_m, segment.y_m) >= CLEARANCE_SQ)
      end
      initial_positions[npc.entity_id] = { x_m = npc.x_m, y_m = npc.y_m }
    end

    -- 下一 tick 所有 NPC 均应开始沿航向移动。
    assert.are.equal(2, sim:step())
    local moved_snap = sim:snapshot()
    for _, npc in ipairs(snakes_of_kind(moved_snap, Protocol.ENTITY_KINDS.NPC)) do
      local before = initial_positions[npc.entity_id]
      assert.is_true(distance_sq(npc.x_m, npc.y_m, before.x_m, before.y_m) > 0)
    end

    -- 3 秒保护期内（含第 90 tick）不会出现死亡事件。
    sim:drain_events()
    for tick = 3, PROTECTION_TICKS do
      assert.are.equal(tick, sim:step())
      for _, event in ipairs(sim:drain_events()) do
        assert.are_not.equal(Protocol.EVENT_TYPES.DEATH, event.event_type)
      end
    end
  end)

  it("NPC 自然阵亡按 DropPool 掉落且不触发复活与榜单意图，待退场 NPC 阵亡后不再复活", function()
    local sim = Core.Simulation.new({ seed = FIXED_SEED })
    add_players(sim, account_ids("drop-", 1), 1)
    assert.are.equal(1, sim:step())
    sim:drain_events()

    local npc_deaths = {}
    local npc_kills = 0
    for tick = 2, PROTECTION_TICKS + 25 do
      assert.are.equal(tick, sim:step())
      for _, event in ipairs(sim:drain_events()) do
        assert.are_not.equal(Protocol.EVENT_TYPES.REVIVE, event.event_type)
        assert.are_not.equal(Protocol.EVENT_TYPES.LEADERBOARD_DELTA, event.event_type)
        if event.event_type == Protocol.EVENT_TYPES.DEATH then
          npc_deaths[#npc_deaths + 1] = event
        elseif event.event_type == Protocol.EVENT_TYPES.KILL then
          npc_kills = npc_kills + 1
        end
      end
    end
    assert.is_true(#npc_deaths > 0)
    assert.is_true(npc_kills > 0)

    local snap = sim:snapshot()
    -- 1 名真人仍在场，目标仍为 50，非待退场 NPC 阵亡后应立即补位回 50。
    assert.are.equal(50, #snakes_of_kind(snap, Protocol.ENTITY_KINDS.NPC))
    local first_death = npc_deaths[1]
    local found_drop = false
    for _, pickup in ipairs(snap.pickups) do
      if pickup.pool == Protocol.PICKUP_POOLS.DROP
        and pickup.pickup_kind == Protocol.PICKUP_KINDS.FOOD10
        and distance_sq(pickup.x_m, pickup.y_m, first_death.x_m, first_death.y_m) <= 9.0
      then
        found_drop = true
        break
      end
    end
    assert.is_true(found_drop)

    -- 真人全部离开后目标归 0；离场同 tick 仍可能发生自然碰撞死亡，幸存 NPC 全部标记为待退场。
    local pre_leave_npc_ids = {}
    local pre_leave_npcs = snakes_of_kind(snap, Protocol.ENTITY_KINDS.NPC)
    for _, npc in ipairs(pre_leave_npcs) do
      pre_leave_npc_ids[npc.entity_id] = true
    end
    local leave_tick = snap.tick + 1
    remove_players(sim, { "drop-1" })
    assert.are.equal(leave_tick, sim:step())
    local leave_npc_deaths = 0
    for _, event in ipairs(sim:drain_events()) do
      if event.event_type == Protocol.EVENT_TYPES.DEATH
        and pre_leave_npc_ids[event.entity_id]
      then
        leave_npc_deaths = leave_npc_deaths + 1
      end
    end
    local after_leave = sim:snapshot()
    local alive_after_leave, active_after_leave, leaving_after_leave = npc_partition(after_leave)
    assert.are.equal(#pre_leave_npcs, alive_after_leave + leave_npc_deaths)
    assert.is_true(alive_after_leave > 0)
    assert.are.equal(0, active_after_leave)
    assert.are.equal(alive_after_leave, leaving_after_leave)
    local leaving_ids = {}
    for _, npc in ipairs(snakes_of_kind(after_leave, Protocol.ENTITY_KINDS.NPC)) do
      leaving_ids[npc.entity_id] = true
    end

    local leaving_died = 0
    sim:drain_events()
    for tick = leave_tick + 1, leave_tick + 80 do
      assert.are.equal(tick, sim:step())
      for _, event in ipairs(sim:drain_events()) do
        if event.event_type == Protocol.EVENT_TYPES.DEATH and leaving_ids[event.entity_id] then
          leaving_died = leaving_died + 1
        end
      end
      if leaving_died > 0 then
        break
      end
    end
    assert.is_true(leaving_died > 0)
    local after_leaving_death = sim:snapshot()
    assert.are.equal(
      alive_after_leave - leaving_died,
      #snakes_of_kind(after_leaving_death, Protocol.ENTITY_KINDS.NPC)
    )
  end)

  it("真人离开跌档且当前 NPC 低于目标时按安全出生逻辑补足", function()
    local sim = Core.Simulation.new({ seed = FIXED_SEED })
    local players = account_ids("tier-", 90)
    add_players(sim, players, 1)
    assert.are.equal(1, sim:step())
    assert.are.equal(0, #snakes_of_kind(sim:snapshot(), Protocol.ENTITY_KINDS.NPC))

    -- 离开 10 名真人跌入 80~89 档（目标 10），立即按安全出生逻辑补足 10 名 NPC。
    local leaving_ids = {}
    for i = 81, 90 do
      leaving_ids[#leaving_ids + 1] = players[i]
    end
    remove_players(sim, leaving_ids)
    assert.are.equal(2, sim:step())
    local snap = sim:snapshot()
    assert.are.equal(80, #snakes_of_kind(snap, Protocol.ENTITY_KINDS.PLAYER))
    local alive, active, leaving = npc_partition(snap)
    assert.are.equal(10, alive)
    assert.are.equal(10, active)
    assert.are.equal(0, leaving)
  end)

  it("真人击杀 NPC 产生 KILL 归属与真人 KILLS leaderboard_delta 意图", function()
    local rng = new_spawn_override_rng()
    local sim = Core.Simulation.new({ seed = FIXED_SEED, rng = rng })
    add_players(sim, { "observer" }, 1)
    assert.are.equal(1, sim:step())

    for tick = 2, PROTECTION_TICKS + 1 do
      assert.are.equal(tick, sim:step())
    end
    local snap_at_91 = sim:snapshot()
    local target_npc = find_snake(snap_at_91, 51)
    assert.is_not_nil(target_npc)
    assert.are.equal(Protocol.ENTITY_KINDS.NPC, target_npc.kind)
    local target_id = target_npc.entity_id

    -- 规格 2.1/2.5：出生保护期间碰撞按穿过处理且不产生击杀；改用 6m 安全距离外手术刀斩首验证击杀归属。
    local spawn_distance_m = 6.0
    local heading_to_npc = target_npc.heading_rad + math.pi
    if heading_to_npc > math.pi then
      heading_to_npc = heading_to_npc - 2 * math.pi
    end
    local killer_x = target_npc.x_m + math.cos(target_npc.heading_rad) * spawn_distance_m
    local killer_y = target_npc.y_m + math.sin(target_npc.heading_rad) * spawn_distance_m
    local min_x = -HALF_WIDTH_M + SPAWN_MARGIN_M
    local max_x = HALF_WIDTH_M - SPAWN_MARGIN_M
    local min_y = -HALF_HEIGHT_M + SPAWN_MARGIN_M
    local max_y = HALF_HEIGHT_M - SPAWN_MARGIN_M
    rng:enqueue_unit(to_unit(heading_to_npc, -math.pi, math.pi))
    rng:enqueue_unit(to_unit(killer_x, min_x, max_x))
    rng:enqueue_unit(to_unit(killer_y, min_y, max_y))

    local join_tick = PROTECTION_TICKS + 2
    add_players(sim, { "killer" }, join_tick)
    assert.are.equal(join_tick, sim:step())
    local killer_entity_id = nil
    for _, snake in ipairs(snakes_of_kind(sim:snapshot(), Protocol.ENTITY_KINDS.PLAYER)) do
      if snake.account_id == "killer" then
        killer_entity_id = snake.entity_id
        break
      end
    end
    assert.is_not_nil(killer_entity_id)

    local previous_gm_enabled = Kernel.DevConfig.GM_ENABLED
    Kernel.DevConfig.GM_ENABLED = true
    assert.is_true(sim:submit_gm("killer", Protocol.new_message(
      Protocol.MESSAGE_TYPES.GM_COMMAND,
      1,
      {
        request_id = "grant-scalpel-kill",
        action = "skill.grant",
        skill = Protocol.SKILLS.SCALPEL,
      }
    ), join_tick + 1))
    assert.is_true(sim:submit("killer", Protocol.new_message(
      Protocol.MESSAGE_TYPES.CAST_SKILL,
      3,
      {
        request_id = "cast-scalpel-kill",
        skill = Protocol.SKILLS.SCALPEL,
      }
    ), join_tick + 2))

    local saw_kill = false
    local saw_leaderboard_delta = false
    sim:drain_events()
    local ok, err = pcall(function()
      for tick = join_tick + 1, join_tick + 40 do
        assert.are.equal(tick, sim:step())
        for _, event in ipairs(sim:drain_events()) do
          if event.event_type == Protocol.EVENT_TYPES.KILL
            and event.killer_id == killer_entity_id
            and event.victim_id == target_id
          then
            saw_kill = true
          elseif event.event_type == Protocol.EVENT_TYPES.LEADERBOARD_DELTA
            and event.board == Protocol.LEADERBOARD_BOARDS.KILLS
            and event.account_id == "killer"
            and event.delta == 1
          then
            saw_leaderboard_delta = true
          end
        end
        if saw_kill and saw_leaderboard_delta then
          break
        end
      end
      assert.is_true(saw_kill)
      assert.is_true(saw_leaderboard_delta)
    end)
    Kernel.DevConfig.GM_ENABLED = previous_gm_enabled
    if not ok then
      error(err, 2)
    end
  end)

  it("空场、选色入场、首次补位、阵亡回补、离场退场与重进全过程的 NPC 行为与随机轨迹保持确定性一致", function()
    local function run_lifecycle()
      local sim = Core.Simulation.new({ seed = FIXED_SEED })
      local encoder = Protocol.SnapshotEncoder.new()
      local wires = {}
      local all_events = {}
      local refill_deaths = 0
      local leaving_deaths = 0
      local checkpoints = {}

      local function record(tick, observer_account)
        local wire = assert(sim:write_snapshot_wire(tick, observer_account, encoder))
        wires[tick] = wire
        local events = sim:drain_events()
        all_events[tick] = events
        for i = 1, #events do
          local event = events[i]
          if event.event_type == Protocol.EVENT_TYPES.DEATH and event.account_id == nil then
            if tick >= 8 and tick <= 130 then
              refill_deaths = refill_deaths + 1
            elseif tick >= 131 and tick <= 190 then
              leaving_deaths = leaving_deaths + 1
            end
          end
        end
        return sim:snapshot()
      end

      -- 1. 空场阶段：无真人、无 NPC。
      for tick = 1, 5 do
        assert.are.equal(tick, sim:step())
        local snap = record(tick, nil)
        assert.are.equal(0, #snap.snakes)
      end

      -- 2. 仅 ENTER_ROOM 处于选色等待态：仍不生成 NPC。
      assert.is_true(sim:submit("cycle-p1", enter_message(1, "cycle-p1:enter"), 6))
      assert.are.equal(6, sim:step())
      local snap6 = record(6, "cycle-p1")
      local alive6, active6, leaving6 = npc_partition(snap6)
      assert.are.same({ 0, 0, 0 }, { alive6, active6, leaving6 })

      -- 3. SelectColor 选色入场并首次补位 50 条 NPC。
      assert.is_true(sim:submit("cycle-p1", select_color_message(2, "cycle-p1:color", 3), 7))
      assert.are.equal(7, sim:step())
      local snap7 = record(7, "cycle-p1")
      local alive7, active7, leaving7 = npc_partition(snap7)
      assert.are.same({ 50, 50, 0 }, { alive7, active7, leaving7 })

      -- 4. 保护期后自然阵亡并持续回补至目标 50 条。
      for tick = 8, 130 do
        assert.are.equal(tick, sim:step())
        record(tick, "cycle-p1")
      end
      checkpoints.t130 = { npc_partition(sim:snapshot()) }

      -- 5. 真人离场：幸存 NPC 全部转为待退场，阵亡后不再回补。
      assert.is_true(sim:leave("cycle-p1"))
      for tick = 131, 190 do
        assert.are.equal(tick, sim:step())
        record(tick, nil)
      end
      checkpoints.t190 = { npc_partition(sim:snapshot()) }

      -- 6. 真人重进选色：再次按缺口补足至 50 条并继续稳定运行。
      assert.is_true(sim:submit("cycle-p1", enter_message(3, "cycle-p1:reenter"), 191))
      assert.is_true(sim:submit("cycle-p1", select_color_message(4, "cycle-p1:recolor", 7), 191))
      for tick = 191, 220 do
        assert.are.equal(tick, sim:step())
        record(tick, "cycle-p1")
      end
      local snap220 = sim:snapshot()
      checkpoints.t220 = { npc_partition(snap220) }

      local npcs220 = snakes_of_kind(snap220, Protocol.ENTITY_KINDS.NPC)
      return {
        wires = wires,
        events = all_events,
        refill_deaths = refill_deaths,
        leaving_deaths = leaving_deaths,
        checkpoints = checkpoints,
        first_npc = npcs220[1],
        last_npc = npcs220[#npcs220],
      }
    end

    local run_a = run_lifecycle()
    local run_b = run_lifecycle()

    -- 双同种子实例 220 拍快照线格式与事件流逐拍完全一致。
    assert.are.same(run_a.wires, run_b.wires)
    assert.are.same(run_a.events, run_b.events)

    -- 基线固定种子确定性轨迹核对（与按需延迟建网前一致）。
    assert.are.equal(4, run_a.refill_deaths)
    assert.are.equal(10, run_a.leaving_deaths)
    assert.are.same({ 50, 50, 0 }, run_a.checkpoints.t130)
    assert.are.same({ 40, 0, 40 }, run_a.checkpoints.t190)
    assert.are.same({ 50, 18, 32 }, run_a.checkpoints.t220)
    assert.are.equal(52, run_a.first_npc.entity_id)
    assert.are.equal(3, run_a.first_npc.color_index)
    assert.are.equal(15, run_a.first_npc.score)
    assert.is_near(57.171893, run_a.first_npc.x_m, 1e-5)
    assert.is_near(-9.561399, run_a.first_npc.y_m, 1e-5)
    assert.is_near(-0.649932, run_a.first_npc.heading_rad, 1e-5)
    assert.is_true(run_a.first_npc.leaving)
    assert.are.equal(77, run_a.last_npc.entity_id)
    assert.are.equal(10, run_a.last_npc.color_index)
    assert.are.equal(13, run_a.last_npc.score)
    assert.is_near(49.856516, run_a.last_npc.x_m, 1e-5)
    assert.is_near(90.309915, run_a.last_npc.y_m, 1e-5)
    assert.is_near(-0.976621, run_a.last_npc.heading_rad, 1e-5)
    assert.is_true(run_a.last_npc.leaving)
  end)
end)

describe("server.arena.collision：放置物随阵亡与离房的生命周期", function()
  it("活跃与待退场 NPC 阵亡后其放置物均留场，只有离开房间才按所有者清理", function()
    local function placed_ids_by_owner(snapshot, min_remaining, exclude_mines)
      local result = {}
      for _, placed in ipairs(snapshot.placed) do
        if (placed.remaining_ticks or 0) > min_remaining
          and (not exclude_mines or placed.kind ~= Protocol.PLACED_KINDS.DISGUISE_MINE)
        then
          local owner_id = placed.owner_id
          result[owner_id] = result[owner_id] or {}
          result[owner_id][#result[owner_id] + 1] = placed.entity_id
        end
      end
      return result
    end

    local function present_placed_ids(snapshot)
      local ids = {}
      for _, placed in ipairs(snapshot.placed) do
        ids[placed.entity_id] = true
      end
      return ids
    end

    -- 1. 非待退场活跃 NPC 真实阵亡后，其放置物继续保留。
    local active_sim = Core.Simulation.new({ seed = FIXED_SEED })
    add_players(active_sim, account_ids("keep-", 1), 1)
    assert.are.equal(1, active_sim:step())
    active_sim:drain_events()
    for _ = 2, 601 do
      active_sim:step()
      active_sim:drain_events()
    end
    add_players(active_sim, account_ids("keep-extra-", 49), 602)
    assert.are.equal(602, active_sim:step())
    active_sim:drain_events()

    -- 地雷可被触发提前自爆，属于合法消失原因，预先排除；非地雷放置物仅自然到期或清理 owner 时移除。
    local qualified_active_cases = 0
    for tick = 603, 2000 do
      local before = active_sim:snapshot()
      local npc_by_id = {}
      for _, snake in ipairs(snakes_of_kind(before, Protocol.ENTITY_KINDS.NPC)) do
        npc_by_id[snake.entity_id] = snake
      end
      local owned_by = placed_ids_by_owner(before, 5, true)
      assert.are.equal(tick, active_sim:step())
      local after = active_sim:snapshot()
      local present = present_placed_ids(after)
      for _, event in ipairs(active_sim:drain_events()) do
        if event.event_type == Protocol.EVENT_TYPES.DEATH then
          local npc = npc_by_id[event.entity_id]
          local owned = owned_by[event.entity_id]
          if npc ~= nil and not npc.leaving and owned ~= nil then
            for _, placed_id in ipairs(owned) do
              assert.is_true(
                present[placed_id],
                "活跃非待退场 NPC 阵亡后其非自爆放置物必须保留: " .. tostring(placed_id)
              )
            end
            qualified_active_cases = qualified_active_cases + 1
          end
        end
      end
    end
    assert.is_true(qualified_active_cases >= 1, "应观测到活跃 NPC 阵亡后其放置物保留的真实案例")

    -- 2. 真人全部退房使幸存 NPC 全部进入待退场；待退场不是离开房间，阵亡后放置物仍须留场。
    local leave_sim = Core.Simulation.new({ seed = FIXED_SEED })
    add_players(leave_sim, account_ids("leave-solo-", 1), 1)
    assert.are.equal(1, leave_sim:step())
    leave_sim:drain_events()
    for _ = 2, 601 do
      leave_sim:step()
      leave_sim:drain_events()
    end
    assert.is_true(leave_sim:leave("leave-solo-1"))
    assert.are.equal(602, leave_sim:step())
    local after_leave = leave_sim:snapshot()
    local _, active_after, leaving_after = npc_partition(after_leave)
    assert.is_true(leaving_after > 0)
    assert.are.equal(0, active_after)
    leave_sim:drain_events()

    local retained_leaving = 0
    for tick = 603, 2000 do
      local before = leave_sim:snapshot()
      local npc_by_id = {}
      for _, snake in ipairs(snakes_of_kind(before, Protocol.ENTITY_KINDS.NPC)) do
        npc_by_id[snake.entity_id] = snake
      end
      local owned_by = placed_ids_by_owner(before, 5, true)
      assert.are.equal(tick, leave_sim:step())
      local after = leave_sim:snapshot()
      local present = present_placed_ids(after)
      for _, event in ipairs(leave_sim:drain_events()) do
        if event.event_type == Protocol.EVENT_TYPES.DEATH then
          local npc = npc_by_id[event.entity_id]
          local owned = owned_by[event.entity_id]
          if npc ~= nil and npc.leaving and owned ~= nil then
            for _, placed_id in ipairs(owned) do
              assert.is_true(
                present[placed_id],
                "待退场 NPC 阵亡后其非自爆放置物必须继续留场: " .. tostring(placed_id)
              )
            end
            retained_leaving = retained_leaving + 1
          end
        end
      end
      if retained_leaving >= 1 then
        break
      end
    end
    assert.is_true(retained_leaving >= 1, "应观测到待退场 NPC 阵亡后其放置物保留的真实案例")
  end)

  it("待退场 NPC 合法拾取即用技能后在存活期间不得施放，而活跃对照同拍立即施放", function()
    local function boundary_dist(snake)
      return math.min(
        snake.x_m + HALF_WIDTH_M,
        HALF_WIDTH_M - snake.x_m,
        snake.y_m + HALF_HEIGHT_M,
        HALF_HEIGHT_M - snake.y_m
      )
    end

    local function find_isolated_npc(snapshot)
      local best = nil
      local best_sq = -1
      for _, snake in ipairs(snakes_of_kind(snapshot, Protocol.ENTITY_KINDS.NPC)) do
        if boundary_dist(snake) >= 20 then
          local min_sq = math.huge
          for _, other in ipairs(snapshot.snakes) do
            if other.entity_id ~= snake.entity_id then
              local dsq = distance_sq(snake.x_m, snake.y_m, other.x_m, other.y_m)
              if dsq < min_sq then
                min_sq = dsq
              end
            end
          end
          if min_sq >= 400 and min_sq > best_sq then
            best = snake
            best_sq = min_sq
          end
        end
      end
      return best
    end

    local function run_immediate_skill_case(skill, roll, make_leaving)
      local rng = new_script_rng()
      local sim = Core.Simulation.new({ seed = FIXED_SEED, rng = rng })
      add_players(sim, { "solo-1" }, 1)
      for _ = 1, 5 do
        sim:step()
        sim:drain_events()
      end
      local actor5 = assert(find_isolated_npc(sim:snapshot()))
      local npc_id = actor5.entity_id
      local target_x_m = actor5.x_m + math.cos(actor5.heading_rad) * BASE_STEP_M
      local target_y_m = actor5.y_m + math.sin(actor5.heading_rad) * BASE_STEP_M
      rng:push_int(roll)
      rng:push_float(to_unit(target_x_m, NATURAL_MIN_X_M, NATURAL_MAX_X_M))
      rng:push_float(to_unit(target_y_m, NATURAL_MIN_Y_M, NATURAL_MAX_Y_M))
      assert.are.equal(6, sim:step())
      sim:drain_events()

      if make_leaving then
        assert.is_true(sim:leave("solo-1"))
      end
      assert.are.equal(7, sim:step())
      local events7 = sim:drain_events()
      local snap7 = sim:snapshot()
      local actor7 = assert(find_snake(snap7, npc_id), "目标 NPC 在第 7 拍必须仍存活")

      local saw_pickup = false
      local saw_cast = false
      for _, event in ipairs(events7) do
        if event.event_type == Protocol.EVENT_TYPES.PICKUP
          and event.entity_id == npc_id
          and event.pickup_kind == skill
        then
          saw_pickup = true
        elseif event.event_type == Protocol.EVENT_TYPES.SKILL_CAST
          and event.entity_id == npc_id
          and event.skill == skill
        then
          saw_cast = true
        end
      end
      assert.is_true(saw_pickup, "对照组与待退场组都必须真实合法拾取 " .. skill)

      local owned_placed = 0
      for _, placed in ipairs(snap7.placed) do
        if placed.owner_id == npc_id then
          owned_placed = owned_placed + 1
        end
      end

      if make_leaving then
        assert.is_true(actor7.leaving, "最后一名真人退房后该 NPC 必须处于待退场态")
        assert.is_false(saw_cast, "待退场 NPC 持有 " .. skill .. " 时不得触发 SKILL_CAST")
        assert.are.equal(skill, actor7.held_skill, "待退场 NPC 未施放时应继续持有技能")
        assert.are.equal(0, owned_placed, "待退场 NPC 不得生成新放置物")
        if skill == Protocol.SKILLS.GOLDEN_BELL then
          assert.are.equal(0, actor7.buffs.golden_bell_ticks)
        end
        -- 下一存活拍同样不得施放。
        assert.are.equal(8, sim:step())
        local events8 = sim:drain_events()
        for _, event in ipairs(events8) do
          assert.is_false(
            event.event_type == Protocol.EVENT_TYPES.SKILL_CAST and event.entity_id == npc_id,
            "待退场 NPC 后续存活拍仍不得触发 SKILL_CAST"
          )
        end
        local actor8 = assert(find_snake(sim:snapshot(), npc_id))
        assert.is_true(actor8.leaving)
        assert.are.equal(skill, actor8.held_skill)
      else
        assert.is_false(actor7.leaving, "活跃对照 NPC 必须保持非待退场态")
        assert.is_true(saw_cast, "活跃对照 NPC 拾取 " .. skill .. " 后应同拍立即施放")
        assert.is_nil(actor7.held_skill, "活跃对照施放后应消耗技能")
        if skill == Protocol.SKILLS.DISGUISE_MINE then
          assert.are.equal(1, owned_placed, "活跃对照施放 DisguiseMine 后应生成放置物")
        elseif skill == Protocol.SKILLS.GOLDEN_BELL then
          assert.is_true(actor7.buffs.golden_bell_ticks > 0, "活跃对照施放 GoldenBell 后应生效 Buff")
        end
      end
    end

    for _, case in ipairs({
      { skill = Protocol.SKILLS.DISGUISE_MINE, roll = 990 },
      { skill = Protocol.SKILLS.GOLDEN_BELL, roll = 901 },
    }) do
      run_immediate_skill_case(case.skill, case.roll, false)
      run_immediate_skill_case(case.skill, case.roll, true)
    end
  end)
end)
