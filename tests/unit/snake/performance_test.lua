-- 满员性能、快照定标与热路径零新增分配契约。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Core = require("server.arena.api")
local ClientApp = require("client.gate.api")
local ArenaViewApi = require("client.arena_view.api")
local FakeHost = require("tests.support.fake_host")
local FullRoom = require("tests.support.full_room")
local NoAllocVisualFactory = require("tests.support.no_alloc_visual_factory")
local FakeRng = require("tests.support.fake_rng")
local SpatialGrid = require("server.arena.spatial_grid")
local ServerApp = require("server.gate.api")

local Config = Kernel.Config
local FIXED_STEP_S = 1 / Config.TICK_RATE
local SPAWN_PROTECTION_TICKS = Config.SPAWN.PROTECTION_S * Config.TICK_RATE
local NATURAL_SPAWN_INTERVAL_TICKS = assert(math.tointeger(
  Config.TICK_RATE / Config.NATURAL_SPAWN_POOL.RATE_PER_S
))
local KB = 1024
local CLIENT_WARMUP_FRAMES = 8
local CLIENT_MEASURED_FRAMES = 120

local function heap_kb()
  return collectgarbage("count")
end

local function select_color_message(seq, request_id, color_index)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, seq, {
    request_id = request_id,
    color_index = color_index,
  })
end

local function enter_room_message(seq, request_id)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, seq, {
    request_id = request_id,
  })
end

local function scripted_rng(values)
  local state_word = 777
  local index = 0
  local rng = {}
  function rng:next_float()
    state_word = (state_word * 48271) % 2147483647
    return (state_word - 1) / 2147483646
  end
  function rng:range_float(min_value, max_value)
    index = index + 1
    local value = values[index]
    if value ~= nil then
      return value
    end
    return min_value + (max_value - min_value) * self:next_float()
  end
  function rng:range_int(min_value, max_value)
    index = index + 1
    local value = values[index]
    if value ~= nil then
      return value
    end
    local span = max_value - min_value + 1
    return min_value + math.floor(self:next_float() * span) % span
  end
  return rng
end

local function find_snake_by_account(snapshot, account_id)
  for i = 1, #snapshot.snakes do
    if snapshot.snakes[i].account_id == account_id then
      return snapshot.snakes[i]
    end
  end
  return nil
end

local function count_protected_snakes(snapshot)
  local count = 0
  for i = 1, #snapshot.snakes do
    local protection = snapshot.snakes[i].buffs and snapshot.snakes[i].buffs.protection_ticks or 0
    if protection > 0 then
      count = count + 1
    end
  end
  return count
end

local function assert_full_room_load(snapshot, context)
  assert.are.equal(100, #snapshot.snakes, context .. " 存活蛇数必须为 100")
  assert.are.equal(0, count_protected_snakes(snapshot), context .. " 不应残留出生保护")
  assert.are.equal(400, #snapshot.pickups, context .. " 拾取物数必须为 400")
  assert.are.equal(60, #snapshot.placed, context .. " 放置物数必须为 60")
end

-- 真人攻击者绕中心切向巡航，真人受害者以更高永久速度追尾蛇身中后段，形成确定性 snake_body 致死拍。
local function new_player_kill_sim()
  local margin_m = Config.SPAWN.BOUNDARY_MARGIN_M
  local min_x_m = -Config.ARENA.WIDTH_M / 2 + margin_m
  local max_x_m = Config.ARENA.WIDTH_M / 2 - margin_m
  local min_y_m = -Config.ARENA.HEIGHT_M / 2 + margin_m
  local max_y_m = Config.ARENA.HEIGHT_M / 2 - margin_m
  local function ux(x_m) return (x_m - min_x_m) / (max_x_m - min_x_m) end
  local function uy(y_m) return (y_m - min_y_m) / (max_y_m - min_y_m) end
  local function uh(h) return (h + math.pi) / (math.pi * 2) end
  local rng = FakeRng.new({
    unit_values = {
      uh(math.pi / 2), ux(25), uy(0),
      uh(math.pi / 2), ux(25), uy(-12),
    },
    unit_default = 0.37,
    int_default = 1,
  })
  local sim = Core.Simulation.new({ seed = 20261221, rng = rng, npc_enabled = false })
  assert(sim:set_account_context("atk-player", { permanent_levels = { SNAKE_BODY = 10 } }))
  assert(sim:set_account_context("vic-player", { permanent_levels = { SNAKE_BODY = 6, SPEED = 4 } }))
  for index, account_id in ipairs({ "atk-player", "vic-player" }) do
    assert(sim:submit(account_id, enter_room_message(1, account_id .. "-enter"), 1))
    assert(sim:submit(account_id, select_color_message(2, account_id .. "-color", index), 1))
  end
  assert(sim:step() == 1)
  sim:drain_events()
  local snapshot = sim:snapshot()
  local attacker = assert(find_snake_by_account(snapshot, "atk-player"))
  local victim = assert(find_snake_by_account(snapshot, "vic-player"))
  assert.are.equal(Protocol.ENTITY_KINDS.PLAYER, attacker.kind)
  assert.are.equal(Protocol.ENTITY_KINDS.PLAYER, victim.kind)
  return sim, attacker.entity_id, victim.entity_id
end

local function steer_kill_pair(sim, tick, policy_state)
  if tick <= SPAWN_PROTECTION_TICKS + 1 then
    return
  end
  policy_state.seq = policy_state.seq + 1
  local snapshot = sim:snapshot()
  local attacker = assert(find_snake_by_account(snapshot, "atk-player"))
  local victim = assert(find_snake_by_account(snapshot, "vic-player"))
  local radius_m = math.sqrt(attacker.x_m * attacker.x_m + attacker.y_m * attacker.y_m)
  sim:submit("atk-player", Protocol.new_message(Protocol.MESSAGE_TYPES.DIRECTION_INPUT, policy_state.seq * 2, {
    direction_x = -attacker.y_m / radius_m,
    direction_y = attacker.x_m / radius_m,
  }), tick)
  local segments = attacker.segments
  local target = segments[math.max(2, math.min(#segments, math.floor(#segments * 0.6)))]
    or { x_m = attacker.x_m, y_m = attacker.y_m }
  local dx, dy = target.x_m - victim.x_m, target.y_m - victim.y_m
  local length_m = math.sqrt(dx * dx + dy * dy)
  if length_m > 1e-6 then
    sim:submit("vic-player", Protocol.new_message(Protocol.MESSAGE_TYPES.DIRECTION_INPUT, policy_state.seq * 2 + 1, {
      direction_x = dx / length_m,
      direction_y = dy / length_m,
    }), tick)
  end
end

local function find_player_kill_tick(sim, victim_id)
  local policy_state = { seq = 0 }
  for tick = 2, 400 do
    steer_kill_pair(sim, tick, policy_state)
    assert(sim:step() == tick)
    for _, event in ipairs(sim:drain_events()) do
      if event.event_type == Protocol.EVENT_TYPES.DEATH and event.entity_id == victim_id then
        return tick
      end
    end
  end
  error("未在 400 拍内观测到真人头撞身致死")
end

local function prepare_kill_boundary_tick(sim, kill_tick)
  local policy_state = { seq = 0 }
  for tick = 2, kill_tick - 1 do
    steer_kill_pair(sim, tick, policy_state)
    assert(sim:step() == tick)
    sim:drain_events()
  end
  steer_kill_pair(sim, kill_tick, policy_state)
  assert.are.same({}, sim:drain_events(), "致死计量拍之前不得残留未排空事件")
end

describe("满员性能与热路径契约", function()
  it("30 Hz 主循环在 100 蛇 + 400 拾取物 + 60 放置物下稳态零新增堆分配", function()
    local room = FullRoom.new()
    -- 预热越过 90 tick 出生保护期，确保计量窗内 100 蛇处于无保护实战稳态且每拍事件队列清空。
    for _ = 1, SPAWN_PROTECTION_TICKS + 5 do
      room:step()
      room:drain_events()
    end
    -- 业务前置条件只经计量窗外的公开快照观察，snapshot 分配不进入计量窗。
    assert_full_room_load(room.sim:snapshot(), "计量前")
    assert.are.same({}, room:drain_events())

    collectgarbage("collect")
    collectgarbage("collect")
    collectgarbage("stop")
    local before_kb = heap_kb()
    local steps = 60
    for _ = 1, steps do
      room:step()
    end
    local delta_kb = heap_kb() - before_kb
    collectgarbage("restart")
    assert_full_room_load(room.sim:snapshot(), "计量后")
    assert.are.same({}, room:drain_events(), "稳态窗口结束后真实排空应无残留事件")
    assert.are.same({}, room:drain_events(), "重复排空必须返回空队列")
    assert.is_true(
      delta_kb <= 0.5,
      "主循环稳态堆增长应接近 0 KB，实际 " .. tostring(delta_kb) .. " KB"
    )
  end)

  it("满载炮台命中与爆出掉落热分支在单拍步进下零新增堆分配并产出完整事件", function()
    local room = FullRoom.new({ segment_scores = { 80 } })
    for _ = 1, SPAWN_PROTECTION_TICKS + 5 do
      room:step()
      room:drain_events()
    end
    local pre_snapshot = room.sim:snapshot()
    assert.are.equal(100, #pre_snapshot.snakes)
    assert.are.equal(0, count_protected_snakes(pre_snapshot))

    -- 预热一拍炮台命中与掉落，排除首次事件/掉落槽扩容干扰。
    room:stage_turret_hits(10)
    room:step()
    assert.is_true(#room:drain_events() >= 20)
    assert.are.same({}, room:drain_events())

    local total_delta_kb = 0
    for _ = 1, 6 do
      local staged = room:stage_turret_hits(10)
      assert.are.same({}, room:drain_events())
      collectgarbage("collect")
      collectgarbage("collect")
      collectgarbage("stop")
      local before_kb = heap_kb()
      room:step()
      total_delta_kb = total_delta_kb + (heap_kb() - before_kb)
      collectgarbage("restart")

      local drained = room:drain_events()
      local hit_by_turret = {}
      local drop_by_victim = {}
      local hit_count = 0
      local drop_count = 0
      for i = 1, #drained do
        local event = drained[i]
        if event.event_type == Protocol.EVENT_TYPES.SKILL_HIT then
          hit_count = hit_count + 1
          hit_by_turret[event.entity_id] = event
        elseif event.event_type == Protocol.EVENT_TYPES.DROP then
          drop_count = drop_count + 1
          drop_by_victim[event.source_entity_id] = event
        end
      end
      assert.are.equal(10, hit_count, "每拍应产出 10 条炮台命中事件")
      assert.are.equal(10, drop_count, "每拍应产出 10 条受击爆出掉落事件")
      for i = 1, #staged do
        local pair = staged[i]
        local hit = assert(hit_by_turret[pair.turret_id], "缺少预期炮台命中事件")
        assert.are.equal(pair.victim_id, hit.victim_id)
        assert.are.equal(Protocol.SKILLS.AUTO_TURRET, hit.skill)
        assert.are.equal(-10, hit.score_delta)
        local drop = assert(drop_by_victim[pair.victim_id], "缺少预期受击爆出掉落事件")
        assert.are.equal(Protocol.PICKUP_KINDS.FOOD10, drop.pickup_kind)
        assert.is_true(drop.pickup_id > 0)
        assert.are.equal(pair.victim_id, drop.source_entity_id)
      end
      assert.are.same({}, room:drain_events(), "真实排空后事件队列必须清空")
    end
    assert.are.equal(100, #room.sim:snapshot().snakes)
    assert.is_true(
      total_delta_kb <= 0.5,
      "满载炮台命中与掉落热分支累计堆增长应接近 0 KB，实际 " .. tostring(total_delta_kb) .. " KB"
    )
  end)

  it("满载贴脸拾取热分支在单拍步进下零新增堆分配并产出完整事件", function()
    local room = FullRoom.new()
    for _ = 1, SPAWN_PROTECTION_TICKS + 5 do
      room:step()
      room:drain_events()
    end
    assert.are.equal(100, #room.sim:snapshot().snakes)

    room:stage_head_pickups(10, Protocol.PICKUP_KINDS.FOOD10)
    room:step()
    assert.are.equal(10, #room:drain_events())
    assert.are.same({}, room:drain_events())

    local total_delta_kb = 0
    for _ = 1, 6 do
      local staged = room:stage_head_pickups(10, Protocol.PICKUP_KINDS.FOOD10)
      assert.are.same({}, room:drain_events())
      collectgarbage("collect")
      collectgarbage("collect")
      collectgarbage("stop")
      local before_kb = heap_kb()
      room:step()
      total_delta_kb = total_delta_kb + (heap_kb() - before_kb)
      collectgarbage("restart")

      local drained = room:drain_events()
      local pickup_by_snake = {}
      local pickup_count = 0
      for i = 1, #drained do
        local event = drained[i]
        if event.event_type == Protocol.EVENT_TYPES.PICKUP then
          pickup_count = pickup_count + 1
          pickup_by_snake[event.entity_id] = event
        end
      end
      assert.are.equal(10, pickup_count, "每拍应产出 10 条贴脸拾取事件")
      for i = 1, #staged do
        local pair = staged[i]
        local event = assert(pickup_by_snake[pair.snake_id], "缺少预期拾取事件")
        assert.are.equal(pair.pickup_id, event.pickup_id)
        assert.are.equal(Protocol.PICKUP_KINDS.FOOD10, event.pickup_kind)
        assert.are.equal(10, event.score_delta)
      end
      assert.are.same({}, room:drain_events(), "真实排空后事件队列必须清空")
    end
    assert.are.equal(100, #room.sim:snapshot().snakes)
    assert.is_true(
      total_delta_kb <= 0.5,
      "满载贴脸拾取热分支累计堆增长应接近 0 KB，实际 " .. tostring(total_delta_kb) .. " KB"
    )
  end)

  it("致死撞墙与死亡掉落边界拍在单拍步进下零新增堆分配并产出完整事件", function()
    local sim = Core.Simulation.new({
      npc_enabled = false,
      rng = scripted_rng({ 0, 88, 0 }),
    })
    assert(sim:submit("wall-victim", enter_room_message(1, "wall-enter"), 1))
    assert(sim:submit("wall-victim", select_color_message(2, "wall-color", 1), 1))
    sim:step()
    local snake = assert(find_snake_by_account(sim:snapshot(), "wall-victim"))
    local snake_id = snake.entity_id
    sim:drain_events()

    for _ = 2, SPAWN_PROTECTION_TICKS do
      sim:step()
      sim:drain_events()
    end
    assert.is_not_nil(find_snake_by_account(sim:snapshot(), "wall-victim"))
    assert.are.same({}, sim:drain_events())

    collectgarbage("collect")
    collectgarbage("collect")
    collectgarbage("stop")
    local before_kb = heap_kb()
    sim:step()
    local delta_kb = heap_kb() - before_kb
    collectgarbage("restart")

    local drained = sim:drain_events()
    local death_event = nil
    local drop_event = nil
    for i = 1, #drained do
      local event = drained[i]
      if event.event_type == Protocol.EVENT_TYPES.DEATH then
        death_event = event
      elseif event.event_type == Protocol.EVENT_TYPES.DROP then
        drop_event = event
      end
    end
    assert.is_not_nil(death_event, "撞墙边界拍必须产出死亡事件")
    assert.are.equal(snake_id, death_event.entity_id)
    assert.are.equal(Protocol.DEATH_CAUSES.WALL, death_event.cause)
    assert.is_not_nil(drop_event, "撞墙死亡边界拍必须产出死亡掉落事件")
    assert.are.equal(Protocol.PICKUP_KINDS.FOOD10, drop_event.pickup_kind)
    assert.are.equal(snake_id, drop_event.source_entity_id)
    assert.are.same({}, sim:drain_events(), "真实排空后事件队列必须清空")
    assert.is_true(
      delta_kb <= 0.5,
      "致死撞墙边界拍堆增长应接近 0 KB，实际 " .. tostring(delta_kb) .. " KB"
    )
  end)

  it("真人有主头撞身致死、归属、击杀与榜单热分支在边界拍零新增堆分配", function()
    local discovery_sim = new_player_kill_sim()
    local discovery_victim = find_snake_by_account(discovery_sim:snapshot(), "vic-player")
    local kill_tick = find_player_kill_tick(discovery_sim, discovery_victim.entity_id)
    assert.is_true(kill_tick > SPAWN_PROTECTION_TICKS + 1, "致死拍必须位于出生保护期之外")

    -- 先完整预热多条相同致死轨迹，排除首次字符串驻留/事件槽冷启动；所有快照与布场均在计量窗外。
    for _ = 1, 3 do
      local warmup_sim = new_player_kill_sim()
      prepare_kill_boundary_tick(warmup_sim, kill_tick)
      warmup_sim:step()
      warmup_sim:drain_events()
    end

    local total_delta_kb = 0
    for _ = 1, 4 do
      local sim, attacker_id, victim_id = new_player_kill_sim()
      assert(attacker_id > 0)
      prepare_kill_boundary_tick(sim, kill_tick)
      local before_snapshot = sim:snapshot()
      assert.is_not_nil(find_snake_by_account(before_snapshot, "atk-player"))
      assert.is_not_nil(find_snake_by_account(before_snapshot, "vic-player"))

      collectgarbage("collect")
      collectgarbage("collect")
      collectgarbage("stop")
      local before_kb = heap_kb()
      assert(sim:step() == kill_tick)
      local delta_kb = heap_kb() - before_kb
      collectgarbage("restart")
      total_delta_kb = total_delta_kb + delta_kb

      local drained = sim:drain_events()
      assert.are.equal(4, #drained, "真人致死边界拍应恰好产出 DEATH/DROP/KILL/LEADERBOARD_DELTA 各一条")
      local by_type = {}
      for i = 1, #drained do
        by_type[drained[i].event_type] = drained[i]
      end
      local death = assert(by_type[Protocol.EVENT_TYPES.DEATH])
      local drop = assert(by_type[Protocol.EVENT_TYPES.DROP])
      local kill = assert(by_type[Protocol.EVENT_TYPES.KILL])
      local leaderboard = assert(by_type[Protocol.EVENT_TYPES.LEADERBOARD_DELTA])
      assert.are.equal(victim_id, death.entity_id)
      assert.are.equal(attacker_id, death.killer_id)
      assert.are.equal(Protocol.DEATH_CAUSES.SNAKE_BODY, death.cause)
      assert.are.equal(attacker_id, kill.killer_id)
      assert.are.equal(victim_id, kill.victim_id)
      assert.are.equal(Protocol.DEATH_CAUSES.SNAKE_BODY, kill.cause)
      assert.are.equal(Protocol.LEADERBOARD_BOARDS.KILLS, leaderboard.board)
      assert.are.equal("atk-player", leaderboard.account_id)
      assert.are.equal(1, leaderboard.delta)
      assert.are.equal(victim_id, drop.source_entity_id)
      assert.are.equal(Protocol.PICKUP_KINDS.FOOD10, drop.pickup_kind)
      assert.is_true(drop.pickup_id > 0)
      assert.is_not_nil(find_snake_by_account(sim:snapshot(), "atk-player"), "击杀归属者应保持存活")
      assert.are.same({}, sim:drain_events(), "真实排空后事件队列必须清空")
    end
    assert.is_true(
      total_delta_kb <= 0.5,
      "真人有主致死/击杀/榜单热分支累计堆增长应接近 0 KB，实际 " .. tostring(total_delta_kb) .. " KB"
    )
  end)

  it("三头同拍互撞结算边界拍复用预分配缓冲，零新增堆分配并产出完整事件", function()
    local Helpers = require("tests.support.arena_test_helpers")
    local collision_tick = 95
    local spawns = {
      Helpers.spawn_for_position_at("acc-a", 0, 0, 0, collision_tick),
      Helpers.spawn_for_position_at("acc-b", 0.3, 0.8, -math.pi / 2, collision_tick),
      Helpers.spawn_for_position_at("acc-c", -0.1, -0.8, math.pi / 2, collision_tick),
    }
    local function new_cluster_sim()
      local sim = Core.Simulation.new({
        rng = FakeRng.new({
          unit_values = {
            Helpers.unit_for_heading(spawns[1].heading_rad),
            Helpers.unit_for_spawn_x(spawns[1].x_m),
            Helpers.unit_for_spawn_y(spawns[1].y_m),
            Helpers.unit_for_heading(spawns[2].heading_rad),
            Helpers.unit_for_spawn_x(spawns[2].x_m),
            Helpers.unit_for_spawn_y(spawns[2].y_m),
            Helpers.unit_for_heading(spawns[3].heading_rad),
            Helpers.unit_for_spawn_x(spawns[3].x_m),
            Helpers.unit_for_spawn_y(spawns[3].y_m),
          },
          unit_default = 0.0,
          int_default = 1,
        }),
        npc_enabled = false,
      })
      for index, account_id in ipairs({ "acc-a", "acc-b", "acc-c" }) do
        assert(sim:submit(account_id, enter_room_message(1, account_id .. "-enter"), 1))
        assert(sim:submit(account_id, select_color_message(2, account_id .. "-color", index), 1))
      end
      assert(sim:step() == 1)
      sim:drain_events()
      for tick = 2, collision_tick - 1 do
        assert(sim:step() == tick)
        sim:drain_events()
      end
      assert.are.equal(3, #sim:snapshot().snakes)
      return sim
    end

    for _ = 1, 3 do
      local warmup_sim = new_cluster_sim()
      assert(warmup_sim:step() == collision_tick)
      warmup_sim:drain_events()
    end

    local total_delta_kb = 0
    for _ = 1, 4 do
      local sim = new_cluster_sim()
      collectgarbage("collect")
      collectgarbage("collect")
      collectgarbage("stop")
      local before_kb = heap_kb()
      assert(sim:step() == collision_tick)
      local delta_kb = heap_kb() - before_kb
      collectgarbage("restart")
      total_delta_kb = total_delta_kb + delta_kb

      local counts = {}
      for _, event in ipairs(sim:drain_events()) do
        counts[event.event_type] = (counts[event.event_type] or 0) + 1
      end
      assert.are.equal(3, counts[Protocol.EVENT_TYPES.DEATH])
      assert.are.equal(3, counts[Protocol.EVENT_TYPES.KILL])
      assert.are.equal(3, counts[Protocol.EVENT_TYPES.LEADERBOARD_DELTA])
      assert.are.equal(3, counts[Protocol.EVENT_TYPES.DROP])
      assert.are.same({}, sim:snapshot().snakes)
    end
    assert.is_true(
      total_delta_kb <= 0.5,
      "三头同拍互撞结算拍累计堆增长应接近 0 KB，实际 " .. tostring(total_delta_kb) .. " KB"
    )
  end)

  it("NPC 决策热路径在满员拾取物与放置物场景稳态零新增堆分配", function()
    local room = FullRoom.new({ npc_count = 20 })
    for _ = 1, 30 do
      room:step_npc_ai()
      room:drain_events()
    end
    collectgarbage("collect")
    collectgarbage("collect")
    collectgarbage("stop")
    local before_kb = heap_kb()
    for _ = 1, 60 do
      room:step_npc_ai()
    end
    local delta_kb = heap_kb() - before_kb
    collectgarbage("restart")
    room:drain_events()
    assert.are.same({}, room:drain_events())
    assert.is_true(delta_kb <= 0.5,
      "NPC 决策稳态堆增长应接近 0 KB，实际 " .. tostring(delta_kb) .. " KB"
    )
  end)

  it("NPC AI 常规与新生批次仅在遇到首条候选时按需重建空间网格且不跨批次复用", function()
    local original_rebuild_snakes = SpatialGrid.rebuild_snakes
    local original_rebuild_pickups = SpatialGrid.rebuild_pickups
    local ops = {}
    local snakes_count = 0
    local pickups_count = 0

    local function reset_counts()
      ops = {}
      snakes_count = 0
      pickups_count = 0
    end

    local function count_npcs(snapshot)
      local total = 0
      for i = 1, #snapshot.snakes do
        if snapshot.snakes[i].kind == Protocol.ENTITY_KINDS.NPC then
          total = total + 1
        end
      end
      return total
    end

    SpatialGrid.rebuild_snakes = function(grid, state)
      snakes_count = snakes_count + 1
      ops[#ops + 1] = "snakes"
      return original_rebuild_snakes(grid, state)
    end
    SpatialGrid.rebuild_pickups = function(grid, state)
      pickups_count = pickups_count + 1
      ops[#ops + 1] = "pickups"
      return original_rebuild_pickups(grid, state)
    end

    local ok, err = pcall(function()
      -- 先以关闭 NPC 的空场确定非 NPC 阶段的蛇网格重建基数（避免耦合其他阶段是否跳过空放置物）。
      local no_npc_sim = Core.Simulation.new({ seed = 20261220, npc_enabled = false })
      reset_counts()
      assert.are.equal(1, no_npc_sim:step())
      assert.are.equal(0, pickups_count, "关闭 NPC 时不应执行拾取物网格重建")
      local base_snakes_count = snakes_count

      -- 1. 空场无真人无 NPC：常规批次与新生批次均跳过网格重建。
      local sim = Core.Simulation.new({ seed = 20261220 })
      reset_counts()
      assert.are.equal(1, sim:step())
      assert.are.equal(0, count_npcs(sim:snapshot()))
      assert.are.equal(0, pickups_count, "空场拍不应执行 NPC 拾取物网格重建")
      assert.are.equal(base_snakes_count, snakes_count, "空场拍 NPC 阶段不应额外重建蛇网格")

      -- 2. 首位真人选色入场并首次补位 50 条 NPC：常规批次跳过，新生批次仅重建一次。
      assert.is_true(sim:submit("solo-lazy-1", enter_room_message(1, "lazy-enter-1"), 2))
      assert.is_true(sim:submit("solo-lazy-1", select_color_message(2, "lazy-color-1", 1), 2))
      reset_counts()
      assert.are.equal(2, sim:step())
      assert.are.equal(50, count_npcs(sim:snapshot()))
      assert.are.equal(1, pickups_count, "首次补位拍应仅在新生批次首条候选处重建一次拾取物网格")
      assert.are.equal(base_snakes_count + 1, snakes_count, "首次补位拍 NPC 阶段应仅额外重建一次蛇网格")
      assert.are.equal("snakes", ops[#ops - 1])
      assert.are.equal("pickups", ops[#ops])

      -- 3. 稳态 50 条 NPC 存活、无新补位：常规批次重建一次，新生批次跳过。
      reset_counts()
      assert.are.equal(3, sim:step())
      assert.are.equal(50, count_npcs(sim:snapshot()))
      assert.are.equal(1, pickups_count, "稳态无新生拍应仅在常规批次首条候选处重建一次拾取物网格")
      assert.are.equal(base_snakes_count + 1, snakes_count, "稳态无新生拍 NPC 阶段应仅额外重建一次蛇网格")
      assert.are.equal("snakes", ops[#ops - 1])
      assert.are.equal("pickups", ops[#ops])

      -- 4. 保护期后发生 NPC 阵亡且同拍补位：常规批次与新生批次各自独立重建一次（不跨批次复用）。
      sim:drain_events()
      local saw_refill_tick = false
      for tick = 4, SPAWN_PROTECTION_TICKS + 40 do
        reset_counts()
        assert.are.equal(tick, sim:step())
        local saw_npc_death = false
        for _, event in ipairs(sim:drain_events()) do
          if event.event_type == Protocol.EVENT_TYPES.DEATH and event.account_id == nil then
            saw_npc_death = true
            break
          end
        end
        if saw_npc_death then
          saw_refill_tick = true
          assert.are.equal(50, count_npcs(sim:snapshot()))
          assert.are.equal(2, pickups_count, "原有 NPC 行动并同拍阵亡回补时，两批次应各独立重建一次网格")
          local paired_pickups = 0
          for idx = 2, #ops do
            if ops[idx] == "pickups" and ops[idx - 1] == "snakes" then
              paired_pickups = paired_pickups + 1
            end
          end
          assert.are.equal(2, paired_pickups, "每次 NPC 批次重建都应独立成对执行 snakes 与 pickups 重建")
          break
        end
      end
      assert.is_true(saw_refill_tick, "固定种子在保护期后窗口内应观测到 NPC 阵亡回补拍")

      -- 5. 100 真人满房无 NPC（开启 npc_enabled）：常规与新生批次均无候选，零次 NPC 网格重建。
      local full_sim = Core.Simulation.new({ seed = 20261220 })
      for i = 1, 100 do
        local account_id = "full-lazy-" .. tostring(i)
        assert.is_true(full_sim:submit(account_id, enter_room_message(1, account_id .. ":enter"), 1))
        assert.is_true(full_sim:submit(account_id, select_color_message(2, account_id .. ":color", (i % 12) + 1), 1))
      end
      reset_counts()
      assert.are.equal(1, full_sim:step())
      assert.are.equal(0, count_npcs(full_sim:snapshot()))
      assert.are.equal(0, pickups_count, "满房无 NPC 拍不应执行 NPC 拾取物网格重建")
      assert.are.equal(base_snakes_count, snakes_count, "满房无 NPC 拍 NPC 阶段不应额外重建蛇网格")
    end)

    SpatialGrid.rebuild_snakes = original_rebuild_snakes
    SpatialGrid.rebuild_pickups = original_rebuild_pickups
    if not ok then
      error(err, 0)
    end
  end)

  it("初始化阶段预分配空间网格、候选缓冲与蛇节网格索引，首拍复用同一网格", function()
    local room = FullRoom.new()
    local state = room.state
    local grid = assert(state.spatial_grid)
    assert.are.equal(grid, SpatialGrid.ensure(state))
    local cell_count = SpatialGrid.GRID_COLS * SpatialGrid.GRID_ROWS
    assert.are.equal(cell_count, #grid.head_head)
    assert.are.equal(cell_count, #grid.segment_head)
    assert.are.equal(cell_count, #grid.pickup_head)
    assert.are.equal(cell_count, #grid.placed_head)
    assert.are.equal(cell_count, #grid.perimeter_cells)
    assert.are.equal(Protocol.LIMITS.MAX_SNAKES, #grid.head_next)
    assert.are.equal(Protocol.LIMITS.MAX_PICKUPS, #grid.pickup_next)
    assert.are.equal(Protocol.LIMITS.MAX_PLACED, #grid.placed_next)
    assert.are.equal(Protocol.LIMITS.MAX_SNAKES, #grid.candidate_stamp)
    assert.are.equal(Protocol.LIMITS.MAX_SNAKES, #grid.candidate_slots)
    assert.are.equal(Protocol.LIMITS.MAX_SNAKES, #grid.head_death_flag)
    assert.are.equal(Protocol.LIMITS.MAX_SNAKES, #grid.head_best_distance_sq)
    assert.are.equal(Protocol.LIMITS.MAX_SNAKES, #grid.head_best_killer_id)
    assert.are.equal(Protocol.LIMITS.MAX_SNAKES, #grid.head_best_killer_slot)
    for i = 1, state.snake_capacity do
      local snake = state.snakes[i]
      assert.is_not_nil(snake.segment_grid_next)
      assert.are.equal(SpatialGrid.SEGMENT_STRIDE, #snake.segment_grid_next)
    end

    room:step()
    assert.are.equal(grid, state.spatial_grid)
    assert.are.equal(grid, SpatialGrid.ensure(state))
  end)

  it("流式快照编码复用缓冲，稳态堆分配不超过最终线格式字符串体积", function()
    local room = FullRoom.new()
    local encoder = Protocol.SnapshotEncoder.new()
    local local_account_id = room.account_ids[1]
    assert.is_string(room:write_snapshot(1, local_account_id, encoder))
    collectgarbage("collect")
    collectgarbage("collect")
    collectgarbage("stop")
    local before_kb = heap_kb()
    local total_bytes = 0
    local iterations = 20
    local non_string_count = 0
    for i = 1, iterations do
      local wire = room:write_snapshot(10 + i, local_account_id, encoder)
      if type(wire) == "string" then
        total_bytes = total_bytes + #wire
      else
        non_string_count = non_string_count + 1
      end
    end
    local growth_kb = heap_kb() - before_kb
    collectgarbage("restart")
    assert.are.equal(0, non_string_count, "快照编码每帧都必须返回线格式字符串")
    local wire_kb = total_bytes / KB
    local budget_kb = wire_kb * 1.25 + 8
    assert.is_true(
      growth_kb <= budget_kb,
      "快照编码堆增长应主要来自最终字符串，实际 " .. tostring(growth_kb)
        .. " KB，预算 " .. tostring(budget_kb) .. " KB"
    )
  end)

  it("客户端帧路径插值与实体描述同步稳态零新增堆分配", function()
    local room = FullRoom.new()
    local encoder = Protocol.SnapshotEncoder.new()
    local local_account_id = room.account_ids[1]
    local wire = room:write_snapshot(1, local_account_id, encoder)
    local message = assert(Protocol.decode(wire))
    local factory = NoAllocVisualFactory.new()
    local arena_view = ArenaViewApi.ArenaView.new({
      local_account_id = local_account_id,
      factory = factory,
    })
    assert.is_true(arena_view:receive_message(message))
    for _ = 1, CLIENT_WARMUP_FRAMES do
      arena_view:advance(1 / 60)
    end
    assert.is_true(factory.create_count > 0, "帧性能夹具必须创建实体渲染句柄")
    assert.is_true(factory.update_count > 0, "预热必须实际执行实体描述同步")
    collectgarbage("collect")
    collectgarbage("collect")
    collectgarbage("stop")
    local before_kb = heap_kb()
    local updates_before = factory.update_count
    for _ = 1, CLIENT_MEASURED_FRAMES do
      arena_view:advance(1 / 60)
    end
    local updates_after = factory.update_count
    local delta_kb = heap_kb() - before_kb
    collectgarbage("restart")
    assert.is_true(updates_after > updates_before, "计量帧必须实际执行实体描述同步")
    assert.is_true(
      delta_kb <= 0.5,
      "客户端帧路径稳态堆增长应接近 0 KB，实际 " .. tostring(delta_kb) .. " KB"
    )
  end)
end)

describe("宿主快照广播定标行为", function()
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

  it("宿主按协议配置的 10 Hz 节拍广播快照，而不是每 tick 发送", function()
    local snapshots = {}
    fake:remote(Protocol.CHANNELS.SNAPSHOT).OnClientEvent:Connect(function(wire)
      snapshots[#snapshots + 1] = assert(Protocol.decode(wire))
    end)
    assert.is_true(ServerApp.Host.mount())
    fake:advance_time(FIXED_STEP_S)
    assert.are.equal(0, #snapshots)
    fake:advance_time(FIXED_STEP_S)
    assert.are.equal(0, #snapshots)
    fake:advance_time(FIXED_STEP_S)
    assert.are.equal(1, #snapshots)
    assert.are.equal(Protocol.SNAPSHOT.INTERVAL_TICKS, snapshots[1].tick)
    fake:advance_time(FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)
    assert.are.equal(2, #snapshots)
    assert.are.equal(Protocol.SNAPSHOT.INTERVAL_TICKS * 2, snapshots[2].tick)
  end)

  it("客户端快照按本地蛇头裁剪实体并保留本地玩家", function()
    local snapshots = {}
    fake:remote(Protocol.CHANNELS.SNAPSHOT).OnClientEvent:Connect(function(wire)
      snapshots[#snapshots + 1] = assert(Protocol.decode(wire))
    end)
    assert.is_true(ServerApp.Host.mount())
    fake:remote(Protocol.CHANNELS.COMMAND):FireServer(assert(Protocol.encode(
      enter_room_message(1, "clip-enter")
    )))
    fake:remote(Protocol.CHANNELS.COMMAND):FireServer(assert(Protocol.encode(
      select_color_message(2, "clip-color", 3)
    )))
    for _ = 1, Protocol.SNAPSHOT.INTERVAL_TICKS * 4 do
      fake:advance_time(FIXED_STEP_S)
    end
    local snapshot = snapshots[#snapshots]
    assert.is_not_nil(snapshot)
    local local_snake = nil
    for i = 1, #snapshot.snakes do
      if snapshot.snakes[i].account_id == "acc-1" then
        local_snake = snapshot.snakes[i]
        break
      end
    end
    assert.is_not_nil(local_snake)
    local radius_m = Protocol.SNAPSHOT.CLIP_RADIUS_M + 0.01
    local radius_sq = radius_m * radius_m
    for i = 1, #snapshot.snakes do
      local snake = snapshot.snakes[i]
      if snake.account_id ~= "acc-1" then
        local dx_m = snake.x_m - local_snake.x_m
        local dy_m = snake.y_m - local_snake.y_m
        local in_range = dx_m * dx_m + dy_m * dy_m <= radius_sq
        for j = 1, #snake.segments do
          local sx_m = snake.segments[j].x_m - local_snake.x_m
          local sy_m = snake.segments[j].y_m - local_snake.y_m
          if sx_m * sx_m + sy_m * sy_m <= radius_sq then
            in_range = true
            break
          end
        end
        assert.is_true(in_range, "裁剪后的非本地蛇必须位于裁剪半径内")
      end
    end
    for i = 1, #snapshot.pickups do
      local pickup = snapshot.pickups[i]
      local dx_m = pickup.x_m - local_snake.x_m
      local dy_m = pickup.y_m - local_snake.y_m
      assert.is_true(dx_m * dx_m + dy_m * dy_m <= radius_sq, "裁剪后的拾取物必须位于裁剪半径内")
    end
  end)

  it("确定性快照裁剪保留近处实体与拾取物，并剔除远处实体与拾取物", function()
    local radius_m = Protocol.SNAPSHOT.CLIP_RADIUS_M
    local sim = Core.Simulation.new({
      npc_enabled = false,
      rng = scripted_rng({
        -- 第 6 拍与第 12 拍生成近处与远处自然拾取物（权重 1 = Food1，错开蛇头避免出生即被拾取）
        1, 4, 0,
        1, radius_m + 15, 10,
        -- 第 13 拍依次出生本地蛇、近处蛇与远处蛇
        0, 0, 0,
        0, radius_m - 5, 0,
        0, radius_m + 15, 0,
      }),
    })
    for _ = 1, NATURAL_SPAWN_INTERVAL_TICKS * 2 do
      sim:step()
    end
    local spawn_tick = NATURAL_SPAWN_INTERVAL_TICKS * 2 + 1
    assert(sim:submit("acc-local", enter_room_message(1, "clip-local-enter"), spawn_tick))
    assert(sim:submit("acc-local", select_color_message(2, "clip-local-color", 1), spawn_tick))
    assert(sim:submit("acc-near", enter_room_message(1, "clip-near-enter"), spawn_tick))
    assert(sim:submit("acc-near", select_color_message(2, "clip-near-color", 2), spawn_tick))
    assert(sim:submit("acc-far", enter_room_message(1, "clip-far-enter"), spawn_tick))
    assert(sim:submit("acc-far", select_color_message(2, "clip-far-color", 3), spawn_tick))
    sim:step()

    local full_snapshot = sim:snapshot()
    local local_snake = assert(find_snake_by_account(full_snapshot, "acc-local"))
    local near_snake = assert(find_snake_by_account(full_snapshot, "acc-near"))
    local far_snake = assert(find_snake_by_account(full_snapshot, "acc-far"))
    assert.are.equal(2, #full_snapshot.pickups)
    local near_pickup = full_snapshot.pickups[1]
    local far_pickup = full_snapshot.pickups[2]

    local encoder = Protocol.SnapshotEncoder.new()
    local wire = sim:write_snapshot_wire(1, "acc-local", encoder)
    local snapshot = assert(Protocol.decode(wire))
    local snake_ids = {}
    for i = 1, #snapshot.snakes do
      snake_ids[snapshot.snakes[i].entity_id] = true
    end
    assert.is_true(snake_ids[local_snake.entity_id], "本地蛇头必须保留")
    assert.is_true(snake_ids[near_snake.entity_id], "确定性近处蛇头必须保留")
    assert.is_nil(snake_ids[far_snake.entity_id], "确定性远处蛇头必须剔除")

    local pickup_ids = {}
    for i = 1, #snapshot.pickups do
      pickup_ids[snapshot.pickups[i].entity_id] = true
    end
    assert.is_true(#snapshot.pickups > 0, "裁剪快照必须包含近处拾取物")
    assert.is_true(pickup_ids[near_pickup.entity_id], "确定性近处拾取物必须保留")
    assert.is_nil(pickup_ids[far_pickup.entity_id], "确定性远处拾取物必须剔除")
  end)

  it("复活等待快照以死亡坐标裁剪并移除本地蛇", function()
    local sim = Core.Simulation.new({
      npc_enabled = false,
      rng = scripted_rng({
        -- 本地蛇在右侧贴墙出生，保护到期即撞右墙进入真实复活等待
        0, 88, 0,
        -- 近处蛇沿 +X 行进 90 拍后约在 (60, -20)，距死亡点 (99.5, 0) 约 44 m < 50 m
        0, 30, -20,
        -- 远处蛇沿 -X 行进，距死亡点超过 150 m > 50 m
        math.pi, -40, -20,
      }),
    })
    assert(sim:submit("acc-local", enter_room_message(1, "rev-local-enter"), 1))
    assert(sim:submit("acc-local", select_color_message(2, "rev-local-color", 1), 1))
    assert(sim:submit("acc-near", enter_room_message(1, "rev-near-enter"), 1))
    assert(sim:submit("acc-near", select_color_message(2, "rev-near-color", 2), 1))
    assert(sim:submit("acc-far", enter_room_message(1, "rev-far-enter"), 1))
    assert(sim:submit("acc-far", select_color_message(2, "rev-far-color", 3), 1))
    sim:step()

    local initial = sim:snapshot()
    local local_entity_id = assert(find_snake_by_account(initial, "acc-local")).entity_id
    local near_entity_id = assert(find_snake_by_account(initial, "acc-near")).entity_id
    local far_entity_id = assert(find_snake_by_account(initial, "acc-far")).entity_id

    for _ = 1, SPAWN_PROTECTION_TICKS + 1 do
      sim:step()
    end
    local waiting_full = sim:snapshot("acc-local")
    assert.is_not_nil(waiting_full.local_player.revive)
    assert.is_number(waiting_full.local_player.revive.death_x_m)
    assert.is_number(waiting_full.local_player.revive.death_y_m)
    assert.is_not_nil(find_snake_by_account(waiting_full, "acc-near"))
    assert.is_not_nil(find_snake_by_account(waiting_full, "acc-far"))

    local encoder = Protocol.SnapshotEncoder.new()
    local wire = sim:write_snapshot_wire(1, "acc-local", encoder)
    local snapshot = assert(Protocol.decode(wire))
    local snake_ids = {}
    for i = 1, #snapshot.snakes do
      snake_ids[snapshot.snakes[i].entity_id] = true
    end
    assert.is_nil(snake_ids[local_entity_id], "复活等待期间本地蛇必须不存在")
    assert.is_true(snake_ids[near_entity_id], "死亡坐标附近的其他蛇必须保留")
    assert.is_nil(snake_ids[far_entity_id], "死亡坐标远处的其他蛇必须剔除")
  end)
end)
