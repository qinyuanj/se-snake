local Core = require("server.arena.api")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol

local Config = Kernel.Config
local DevConfig = Kernel.DevConfig

local FIXED_SEED = 20261220
local TICK_RATE = Config.TICK_RATE
local HALF_WIDTH_M = Config.ARENA.WIDTH_M / 2
local HALF_HEIGHT_M = Config.ARENA.HEIGHT_M / 2
local SAFE_MIN_X_M = -HALF_WIDTH_M + Config.SPAWN.BOUNDARY_MARGIN_M
local SAFE_MAX_X_M = HALF_WIDTH_M - Config.SPAWN.BOUNDARY_MARGIN_M
local SAFE_MIN_Y_M = -HALF_HEIGHT_M + Config.SPAWN.BOUNDARY_MARGIN_M
local SAFE_MAX_Y_M = HALF_HEIGHT_M - Config.SPAWN.BOUNDARY_MARGIN_M
local NAT_MIN_X_M = -HALF_WIDTH_M + Config.NATURAL_SPAWN_POOL.BOUNDARY_MARGIN_M
local NAT_MAX_X_M = HALF_WIDTH_M - Config.NATURAL_SPAWN_POOL.BOUNDARY_MARGIN_M
local NAT_MIN_Y_M = -HALF_HEIGHT_M + Config.NATURAL_SPAWN_POOL.BOUNDARY_MARGIN_M
local NAT_MAX_Y_M = HALF_HEIGHT_M - Config.NATURAL_SPAWN_POOL.BOUNDARY_MARGIN_M
local BASE_STEP_M = Config.MOVEMENT.BASE_SPEED_MPS / TICK_RATE
local PROTECTION_TICKS = assert(math.tointeger(Config.SPAWN.PROTECTION_S * TICK_RATE))
local GOLDEN_BELL_TICKS = assert(math.tointeger(Config.SKILLS.GoldenBell.DURATION_S * TICK_RATE))
local TURRET_TICKS = assert(math.tointeger(Config.SKILLS.AutoTurret.DURATION_S * TICK_RATE))
local MINE_TICKS = assert(math.tointeger(Config.SKILLS.DisguiseMine.DURATION_S * TICK_RATE))
local INK_FLIGHT_TICKS = assert(math.tointeger(Config.SKILLS.InkBomb.FLIGHT_S * TICK_RATE))
local INK_CAST_DISTANCE_M = Config.SKILLS.InkBomb.CAST_DISTANCE_M
local INK_RADIUS_M = Config.SKILLS.InkBomb.RADIUS_M

local GOLDEN_BELL_ROLL = 901
local AUTO_TURRET_ROLL = 861
local DISGUISE_MINE_ROLL = 981
local ANCHOR_ACCOUNT = "r7-world-anchor"
local INK_CASTER_ACCOUNT = "r7-ink-caster"

local function clamp(value, lower, upper)
  if value < lower then return lower end
  if value > upper then return upper end
  return value
end

local function to_unit(value, min_value, max_value)
  return (value - min_value) / (max_value - min_value)
end

local function boundary_dist(snake)
  return math.min(
    snake.x_m + HALF_WIDTH_M,
    HALF_WIDTH_M - snake.x_m,
    snake.y_m + HALF_HEIGHT_M,
    HALF_HEIGHT_M - snake.y_m
  )
end

local function new_script_rng()
  local rng = { floats = {}, ints = {}, float_default = 0.005, int_default = 1 }
  function rng:push_float(value)
    self.floats[#self.floats + 1] = value
  end
  function rng:push_int(value)
    self.ints[#self.ints + 1] = value
  end
  function rng:range_int(_min_value, _max_value)
    if #self.ints > 0 then return table.remove(self.ints, 1) end
    return self.int_default
  end
  function rng:range_float(min_value, max_value)
    local unit = #self.floats > 0 and table.remove(self.floats, 1) or self.float_default
    return min_value + (max_value - min_value) * unit
  end
  return rng
end

local function push_spawn(rng, x_m, y_m, heading_rad)
  rng:push_float(to_unit(heading_rad, -math.pi, math.pi))
  rng:push_float(to_unit(x_m, SAFE_MIN_X_M, SAFE_MAX_X_M))
  rng:push_float(to_unit(y_m, SAFE_MIN_Y_M, SAFE_MAX_Y_M))
end

local function new_driver(options)
  return {
    sim = Core.Simulation.new(options),
    rng = options.rng,
    seqs = {},
    tick = 0,
  }
end

local function send(driver, account_id, message_type, payload, tick, privileged)
  local seq = (driver.seqs[account_id] or 0) + 1
  driver.seqs[account_id] = seq
  if message_type ~= Protocol.MESSAGE_TYPES.DIRECTION_INPUT then
    payload.request_id = string.format("%s:r7:%d", account_id, seq)
  end
  local message = Protocol.new_message(message_type, seq, payload)
  local ok, err
  if privileged then
    ok, err = driver.sim:submit_gm(account_id, message, tick)
  else
    ok, err = driver.sim:submit(account_id, message, tick)
  end
  assert.is_true(ok, tostring(err))
end

local function submit_spawn(driver, account_id, tick, color_index)
  send(driver, account_id, Protocol.MESSAGE_TYPES.ENTER_ROOM, {}, tick, false)
  send(driver, account_id, Protocol.MESSAGE_TYPES.SELECT_COLOR, {
    color_index = color_index or 2,
  }, tick, false)
end

local function submit_gm(driver, account_id, action, fields, tick)
  local payload = { action = action }
  for key, value in pairs(fields or {}) do
    payload[key] = value
  end
  send(driver, account_id, Protocol.MESSAGE_TYPES.GM_COMMAND, payload, tick, true)
end

local function submit_cast(driver, account_id, skill, tick)
  send(driver, account_id, Protocol.MESSAGE_TYPES.CAST_SKILL, { skill = skill }, tick, false)
end

local function step(driver)
  local expected = driver.tick + 1
  assert.are.equal(expected, driver.sim:step())
  driver.tick = expected
  return driver.sim:drain_events()
end

local function find_snake_by_account(snapshot, account_id)
  for _, snake in ipairs(snapshot.snakes) do
    if snake.account_id == account_id then return snake end
  end
  return nil
end

local function find_snake_by_id(snapshot, entity_id)
  for _, snake in ipairs(snapshot.snakes) do
    if snake.entity_id == entity_id then return snake end
  end
  return nil
end

local function find_placed(snapshot, entity_id)
  for _, entity in ipairs(snapshot.placed) do
    if entity.entity_id == entity_id then return entity end
  end
  return nil
end

local function select_isolated_npc(snapshot)
  local best, best_min_sq = nil, -1
  for _, snake in ipairs(snapshot.snakes) do
    if snake.kind == Protocol.ENTITY_KINDS.NPC and boundary_dist(snake) >= 20 then
      local min_sq = math.huge
      for _, other in ipairs(snapshot.snakes) do
        if other.entity_id ~= snake.entity_id then
          local dx, dy = other.x_m - snake.x_m, other.y_m - snake.y_m
          min_sq = math.min(min_sq, dx * dx + dy * dy)
        end
      end
      if min_sq >= 400 and min_sq > best_min_sq then
        best, best_min_sq = snake, min_sq
      end
    end
  end
  assert.is_not_nil(best, "应找到场内隔离 NPC 作为计时观测对象")
  return best
end

local function new_phase8_world(natural_skill_roll)
  local rng = new_script_rng()
  local driver = new_driver({ seed = FIXED_SEED, rng = rng, npc_enabled = true })
  push_spawn(rng, -80, -80, 0)
  submit_spawn(driver, ANCHOR_ACCOUNT, 1, 1)
  step(driver)
  local tick1_snapshot = driver.sim:snapshot()

  for _ = 2, 5 do
    step(driver)
  end
  local tick5_snapshot = driver.sim:snapshot()
  local target = select_isolated_npc(tick5_snapshot)
  local npc_id = target.entity_id
  local tick1_npc = find_snake_by_id(tick1_snapshot, npc_id)
  assert.is_not_nil(tick1_npc, "阶段⑧出生的 NPC 在第 1 拍快照应可见")

  if natural_skill_roll ~= nil then
    local drop_x = clamp(
      target.x_m + math.cos(target.heading_rad) * BASE_STEP_M,
      NAT_MIN_X_M,
      NAT_MAX_X_M
    )
    local drop_y = clamp(
      target.y_m + math.sin(target.heading_rad) * BASE_STEP_M,
      NAT_MIN_Y_M,
      NAT_MAX_Y_M
    )
    rng:push_int(natural_skill_roll)
    rng:push_float(to_unit(drop_x, NAT_MIN_X_M, NAT_MAX_X_M))
    rng:push_float(to_unit(drop_y, NAT_MIN_Y_M, NAT_MAX_Y_M))
  end

  return driver, npc_id
end

local function run_ink_on_npc(natural_skill_roll, buff_key, settle_tick, probe_pos)
  local driver, npc_id = new_phase8_world(natural_skill_roll)
  local cast_tick = settle_tick - INK_FLIGHT_TICKS
  local saw_ink_cast = false
  local caster_id = nil
  local pre_ticks = nil
  local npc_before_pos = nil
  local target_x, target_y, proj_remaining = nil, nil, nil
  local alive_before = false
  local death_by_caster = nil

  while driver.tick < settle_tick do
    local t = driver.tick + 1
    if t == cast_tick - 1 then
      local sx = probe_pos.x - INK_CAST_DISTANCE_M - BASE_STEP_M
      local heading = 0
      if sx < SAFE_MIN_X_M + 1 then
        sx = probe_pos.x + INK_CAST_DISTANCE_M + BASE_STEP_M
        heading = math.pi
      end
      push_spawn(driver.rng, sx, probe_pos.y, heading)
      submit_spawn(driver, INK_CASTER_ACCOUNT, t, 3)
      submit_gm(driver, INK_CASTER_ACCOUNT, "skill.grant", { skill = Protocol.SKILLS.INK_BOMB }, t)
    end
    if t == cast_tick then
      submit_cast(driver, INK_CASTER_ACCOUNT, Protocol.SKILLS.INK_BOMB, t)
    end

    local events = step(driver)
    if t == cast_tick - 1 then
      local caster = find_snake_by_account(driver.sim:snapshot(), INK_CASTER_ACCOUNT)
      assert.is_not_nil(caster, "墨汁炸弹释放者必须在释放前一拍入场成功")
      caster_id = caster.entity_id
    end
    for _, event in ipairs(events) do
      if event.event_type == Protocol.EVENT_TYPES.SKILL_CAST
        and event.skill == Protocol.SKILLS.INK_BOMB
        and event.entity_id == caster_id then
        saw_ink_cast = true
      end
    end

    if t == settle_tick - 1 then
      local snap = driver.sim:snapshot()
      local npc = find_snake_by_id(snap, npc_id)
      assert.is_not_nil(npc, "炸弹落地前一拍目标 NPC 必须存活")
      assert.is_not_nil(caster_id)
      local projectile = nil
      for _, row in ipairs(snap.projectiles) do
        if row.kind == Protocol.PROJECTILE_KINDS.INK_BOMB and row.owner_id == caster_id then
          projectile = row
        end
      end
      assert.is_not_nil(projectile, "炸弹落地前一拍目标投射物必须仍在飞行")
      alive_before = true
      pre_ticks = npc.buffs[buff_key]
      npc_before_pos = { x = npc.x_m, y = npc.y_m }
      target_x, target_y = projectile.target_x_m, projectile.target_y_m
      proj_remaining = projectile.remaining_ticks
    elseif t == settle_tick then
      for _, event in ipairs(events) do
        if event.event_type == Protocol.EVENT_TYPES.DEATH
          and event.entity_id == npc_id
          and event.killer_id == caster_id then
          death_by_caster = event
        end
      end
    end
  end

  local final_snap = driver.sim:snapshot()
  local bomb_still_present = false
  for _, row in ipairs(final_snap.projectiles) do
    if row.owner_id == caster_id and row.kind == Protocol.PROJECTILE_KINDS.INK_BOMB then
      bomb_still_present = true
    end
  end
  local npc_after = find_snake_by_id(final_snap, npc_id)
  return {
    npc_id = npc_id,
    saw_ink_cast = saw_ink_cast,
    pre_ticks = pre_ticks,
    alive_before = alive_before,
    alive_after = npc_after ~= nil,
    npc_after = npc_after,
    death_by_caster = death_by_caster,
    bomb_still_present = bomb_still_present,
    proj_remaining = proj_remaining,
    target_x = target_x,
    target_y = target_y,
    npc_before_pos = npc_before_pos,
  }
end

local function probe_npc_positions(natural_skill_roll, ticks_to_record, skill_filter)
  local driver, npc_id = new_phase8_world(natural_skill_roll)
  local max_tick = ticks_to_record[#ticks_to_record]
  local positions = {}
  local skill_cast_tick = nil
  local wanted = {}
  for _, t in ipairs(ticks_to_record) do
    wanted[t] = true
  end
  while driver.tick < max_tick do
    local events = step(driver)
    for _, event in ipairs(events) do
      if skill_filter ~= nil and event.event_type == Protocol.EVENT_TYPES.SKILL_CAST
        and event.entity_id == npc_id and event.skill == skill_filter then
        skill_cast_tick = event.tick
      end
    end
    if wanted[driver.tick] then
      local npc = find_snake_by_id(driver.sim:snapshot(), npc_id)
      assert.is_not_nil(npc, "空跑探针中目标 NPC 在记录拍必须存活")
      positions[driver.tick] = { x = npc.x_m, y = npc.y_m }
    end
  end
  return npc_id, positions, skill_cast_tick
end

describe("R7 阶段⑧首效拍与计时边界", function()
  local original_gm

  before_each(function()
    original_gm = DevConfig.GM_ENABLED
    DevConfig.GM_ENABLED = true
  end)

  after_each(function()
    DevConfig.GM_ENABLED = original_gm
  end)

  it("NPC 第 1 拍阶段⑧出生的 3 秒出生保护覆盖第 2～91 拍并在第 92 拍解除", function()
    local duration_ticks = PROTECTION_TICKS
    local last_protected_tick = 1 + duration_ticks
    local first_unprotected_tick = last_protected_tick + 1
    local _, positions = probe_npc_positions(nil, { last_protected_tick, first_unprotected_tick }, nil)

    local inside = run_ink_on_npc(nil, "protection_ticks", last_protected_tick, positions[last_protected_tick])
    assert.is_true(inside.saw_ink_cast)
    assert.is_true(inside.alive_before)
    assert.are.equal(2, inside.pre_ticks, "第 90 拍末快照保护计数应为 2（第 2 拍首效）")
    assert.are.equal(1, inside.proj_remaining, "对照炸弹必须在第 91 拍爆炸")
    assert.is_false(inside.bomb_still_present, "对照炸弹必须在第 91 拍真实爆炸而非仍在飞行")
    assert.is_true(inside.alive_after, "第 2～91 共 90 个有效拍内 NPC 必须免疫墨汁炸弹")
    assert.is_nil(inside.death_by_caster, "第 91 拍不得被本测试的对照墨汁炸弹击杀")
    assert.is_not_nil(inside.npc_after)
    assert.is_true(
      math.sqrt((inside.npc_after.x_m - inside.target_x) ^ 2 + (inside.npc_after.y_m - inside.target_y) ^ 2)
        <= INK_RADIUS_M - 0.5,
      "对照炸弹爆炸中心必须覆盖目标 NPC 蛇头，排除未命中假阳性"
    )

    local outside = run_ink_on_npc(nil, "protection_ticks", first_unprotected_tick, positions[first_unprotected_tick])
    assert.is_true(outside.saw_ink_cast)
    assert.is_true(outside.alive_before)
    assert.are.equal(1, outside.pre_ticks, "第 91 拍末快照保护计数应恰好剩 1")
    assert.are.equal(1, outside.proj_remaining, "边界后炸弹必须在第 92 拍爆炸")
    assert.is_false(outside.bomb_still_present)
    assert.is_false(outside.alive_after, "满 90 个有效保护拍后第 92 拍必须已失去出生保护")
    assert.is_not_nil(outside.death_by_caster, "第 92 拍死亡必须来自本测试投放的墨汁炸弹")
    assert.are.equal(Protocol.DEATH_CAUSES.INK_BOMB, outside.death_by_caster.cause)
  end)

  it("NPC 阶段⑧释放的金钟罩在第 300 拍免疫阶段⑨墨汁炸弹并在第 301 拍解除", function()
    local probe_max = 7 + GOLDEN_BELL_TICKS + 1
    local npc_id, positions, gb_cast_tick = probe_npc_positions(
      GOLDEN_BELL_ROLL,
      { probe_max - 1, probe_max },
      Protocol.SKILLS.GOLDEN_BELL
    )
    assert.are.equal(7, gb_cast_tick, "NPC 必须在第 7 拍阶段⑧拾取即放金钟罩")
    local last_guarded_tick = gb_cast_tick + GOLDEN_BELL_TICKS
    assert.are.equal(probe_max - 1, last_guarded_tick)
    assert.is_not_nil(positions[last_guarded_tick])
    assert.is_not_nil(positions[last_guarded_tick + 1])

    local inside = run_ink_on_npc(GOLDEN_BELL_ROLL, "golden_bell_ticks", last_guarded_tick, positions[last_guarded_tick])
    assert.are.equal(npc_id, inside.npc_id)
    assert.is_true(inside.saw_ink_cast)
    assert.is_true(inside.alive_before)
    assert.are.equal(2, inside.pre_ticks, "金钟罩最后一个有效拍的前一拍末计数应为 2")
    assert.are.equal(1, inside.proj_remaining, "对照墨汁炸弹必须在第 307 拍落地")
    assert.is_false(inside.bomb_still_present, "墨汁炸弹必须在第 307 拍阶段⑨真实爆炸")
    assert.is_true(inside.alive_after, "金钟罩第 300 个有效拍必须免疫阶段⑨爆炸的墨汁炸弹")
    assert.is_nil(inside.death_by_caster)
    assert.is_not_nil(inside.npc_after)
    assert.are.equal(1, inside.npc_after.buffs.golden_bell_ticks, "最后一个有效拍末快照计数应为 1")
    assert.is_true(
      math.sqrt((inside.npc_after.x_m - inside.target_x) ^ 2 + (inside.npc_after.y_m - inside.target_y) ^ 2)
        <= INK_RADIUS_M - 0.5,
      "第 307 拍爆炸的墨汁炸弹中心必须覆盖 NPC 蛇头，排除未命中假阳性"
    )

    local outside = run_ink_on_npc(GOLDEN_BELL_ROLL, "golden_bell_ticks", last_guarded_tick + 1, positions[last_guarded_tick + 1])
    assert.is_true(outside.saw_ink_cast)
    assert.is_true(outside.alive_before, "金钟罩目标在第 307 拍末仍存活")
    assert.are.equal(1, outside.pre_ticks, "第 307 拍末快照金钟罩计数应为 1")
    assert.are.equal(1, outside.proj_remaining, "对照墨汁炸弹必须在第 308 拍爆炸")
    assert.is_false(outside.bomb_still_present)
    assert.is_false(outside.alive_after, "金钟罩满 300 拍后第 308 拍必须解除无敌")
    assert.is_not_nil(outside.death_by_caster, "第 308 拍死亡必须来自本测试投放的墨汁炸弹")
    assert.are.equal(Protocol.DEATH_CAUSES.INK_BOMB, outside.death_by_caster.cause)
    assert.is_true(
      math.sqrt((outside.npc_before_pos.x - outside.target_x) ^ 2 + (outside.npc_before_pos.y - outside.target_y) ^ 2)
        <= INK_RADIUS_M,
      "第 308 拍炸弹落点须覆盖 NPC 爆炸前位置，排除其他炸弹巧合击杀"
    )
  end)

  it("NPC 阶段⑧放置的自动炮台拥有完整 900 个有效拍寿命并在首个失效拍移除", function()
    local driver, npc_id = new_phase8_world(AUTO_TURRET_ROLL)
    local expected_cast_tick = 7
    local active_from_tick = expected_cast_tick + 1
    local last_active_tick = active_from_tick + TURRET_TICKS - 1
    local first_inactive_tick = last_active_tick + 1
    local cast_tick = nil
    local turret_id = nil
    local expire_ticks = {}

    for t = 6, first_inactive_tick do
      local events = step(driver)
      for _, event in ipairs(events) do
        if event.event_type == Protocol.EVENT_TYPES.SKILL_CAST
          and event.entity_id == npc_id
          and event.skill == Protocol.SKILLS.AUTO_TURRET then
          cast_tick = event.tick
        elseif event.event_type == Protocol.EVENT_TYPES.SKILL_EXPIRE
          and turret_id ~= nil
          and event.entity_id == turret_id then
          expire_ticks[#expire_ticks + 1] = event.tick
        end
      end
      if t == 7 then
        assert.are.equal(expected_cast_tick, cast_tick)
        for _, placed in ipairs(driver.sim:snapshot().placed) do
          if placed.owner_id == npc_id and placed.kind == Protocol.PLACED_KINDS.AUTO_TURRET then
            turret_id = placed.entity_id
            assert.are.equal(TURRET_TICKS, placed.remaining_ticks)
            assert.are.equal(0, placed.cooldown_ticks)
            break
          end
        end
        assert.is_not_nil(turret_id)
      elseif t == 8 then
        local row = find_placed(driver.sim:snapshot(), turret_id)
        assert.is_not_nil(row)
        assert.are.equal(8, row.cooldown_ticks, "首个有效拍阶段④炮台已执行开火节拍")
        assert.are.equal(TURRET_TICKS, row.remaining_ticks, "首个有效拍末炮台寿命应保持满值 900")
      elseif t == last_active_tick then
        local row = find_placed(driver.sim:snapshot(), turret_id)
        assert.is_not_nil(row, "第 900 个有效拍炮台必须在场")
        assert.are.equal(1, row.remaining_ticks)
        assert.are.same({}, expire_ticks, "最后一个有效拍不得提前发出炮台到期事件")
      elseif t == first_inactive_tick then
        assert.is_nil(find_placed(driver.sim:snapshot(), turret_id), "首个失效拍结束应移除炮台")
        assert.are.same({ first_inactive_tick }, expire_ticks)
      end
    end
  end)

  it("NPC 阶段⑧放置的伪装地雷计时从首个有效拍起推进", function()
    local driver, npc_id = new_phase8_world(DISGUISE_MINE_ROLL)
    local cast_tick = nil
    local mine_id = nil
    for t = 6, 9 do
      local events = step(driver)
      for _, event in ipairs(events) do
        if event.event_type == Protocol.EVENT_TYPES.SKILL_CAST
          and event.entity_id == npc_id
          and event.skill == Protocol.SKILLS.DISGUISE_MINE then
          cast_tick = event.tick
        end
        if mine_id ~= nil and event.event_type == Protocol.EVENT_TYPES.SKILL_EXPIRE and event.entity_id == mine_id then
          error("观测窗口内地雷不应提前到期或被移除: tick=" .. tostring(event.tick))
        end
      end
      if t == 7 then
        assert.are.equal(7, cast_tick)
        for _, placed in ipairs(driver.sim:snapshot().placed) do
          if placed.owner_id == npc_id and placed.kind == Protocol.PLACED_KINDS.DISGUISE_MINE then
            mine_id = placed.entity_id
            assert.are.equal(MINE_TICKS, placed.remaining_ticks)
            break
          end
        end
        assert.is_not_nil(mine_id)
      elseif t == 8 then
        local row = find_placed(driver.sim:snapshot(), mine_id)
        assert.is_not_nil(row, "第 8 拍地雷应存活未触发")
        assert.are.equal(MINE_TICKS, row.remaining_ticks, "首个有效拍末地雷剩余时间应保持满值")
      elseif t == 9 then
        local row = find_placed(driver.sim:snapshot(), mine_id)
        assert.is_not_nil(row)
        assert.are.equal(MINE_TICKS - 1, row.remaining_ticks, "第 9 拍末地雷才开始减一")
      end
    end
  end)
end)
