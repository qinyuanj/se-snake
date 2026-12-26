local Core = require("server.arena.api")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol

local Config = Kernel.Config
local DevConfig = Kernel.DevConfig

local FIXED_SEED = 20261220
local TICK_RATE = Config.TICK_RATE
local TWO_PI = math.pi * 2
local BASE_STEP_M = Config.MOVEMENT.BASE_SPEED_MPS / TICK_RATE
local MAX_TURN_RAD = math.rad(Config.MOVEMENT.TURN_RATE_DEG_PER_S) / TICK_RATE
local BASE_RADIUS_M = Config.SNAKE.BASE_COLLISION_RADIUS_M
local HALF_WIDTH_M = Config.ARENA.WIDTH_M / 2
local HALF_HEIGHT_M = Config.ARENA.HEIGHT_M / 2
local SAFE_MIN_X_M = -HALF_WIDTH_M + Config.SPAWN.BOUNDARY_MARGIN_M
local SAFE_MAX_X_M = HALF_WIDTH_M - Config.SPAWN.BOUNDARY_MARGIN_M
local SAFE_MIN_Y_M = -HALF_HEIGHT_M + Config.SPAWN.BOUNDARY_MARGIN_M
local SAFE_MAX_Y_M = HALF_HEIGHT_M - Config.SPAWN.BOUNDARY_MARGIN_M
local NATURAL_MIN_X_M = -HALF_WIDTH_M + Config.NATURAL_SPAWN_POOL.BOUNDARY_MARGIN_M
local NATURAL_MAX_X_M = HALF_WIDTH_M - Config.NATURAL_SPAWN_POOL.BOUNDARY_MARGIN_M
local NATURAL_MIN_Y_M = -HALF_HEIGHT_M + Config.NATURAL_SPAWN_POOL.BOUNDARY_MARGIN_M
local NATURAL_MAX_Y_M = HALF_HEIGHT_M - Config.NATURAL_SPAWN_POOL.BOUNDARY_MARGIN_M
local PLACE_BEHIND_M = Config.SKILLS.DisguiseMine.PLACE_BEHIND_M
local MINE_DURATION_TICKS = assert(math.tointeger(
  Config.SKILLS.DisguiseMine.DURATION_S * TICK_RATE
))
local TURRET_DURATION_TICKS = assert(math.tointeger(
  Config.SKILLS.AutoTurret.DURATION_S * TICK_RATE
))
local GOLDEN_BELL_DURATION_TICKS = assert(math.tointeger(
  Config.SKILLS.GoldenBell.DURATION_S * TICK_RATE
))

local function clamp(value, lower, upper)
  if value < lower then
    return lower
  elseif value > upper then
    return upper
  end
  return value
end

local function normalize_angle(rad)
  local normalized = rad % TWO_PI
  if normalized > math.pi then
    normalized = normalized - TWO_PI
  end
  return normalized
end

local function boundary_dist(snake)
  return math.min(
    snake.x_m + HALF_WIDTH_M,
    HALF_WIDTH_M - snake.x_m,
    snake.y_m + HALF_HEIGHT_M,
    HALF_HEIGHT_M - snake.y_m
  )
end

local function to_unit(value, min_value, max_value)
  return (value - min_value) / (max_value - min_value)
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

local function push_player_spawn(rng, x_m, y_m, heading_rad)
  rng:push_float(to_unit(heading_rad, -math.pi, math.pi))
  rng:push_float(to_unit(x_m, SAFE_MIN_X_M, SAFE_MAX_X_M))
  rng:push_float(to_unit(y_m, SAFE_MIN_Y_M, SAFE_MAX_Y_M))
end

local function new_driver(options)
  return {
    sim = Core.Simulation.new(options),
    seqs = {},
    rng = options ~= nil and options.rng or nil,
    tick = 0,
  }
end

local function next_seq(driver, account_id)
  local seq = (driver.seqs[account_id] or 0) + 1
  driver.seqs[account_id] = seq
  return seq
end

local function send_protocol(driver, account_id, message_type, payload, tick, privileged)
  local seq = next_seq(driver, account_id)
  if message_type == Protocol.MESSAGE_TYPES.ENTER_ROOM
    or message_type == Protocol.MESSAGE_TYPES.SELECT_COLOR
    or message_type == Protocol.MESSAGE_TYPES.CAST_SKILL
    or message_type == Protocol.MESSAGE_TYPES.GM_COMMAND
  then
    payload.request_id = string.format("%s:r:%d", account_id, seq)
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

local function add_player_at(driver, account_id, color_index, tick)
  send_protocol(driver, account_id, Protocol.MESSAGE_TYPES.ENTER_ROOM, {}, tick, false)
  send_protocol(driver, account_id, Protocol.MESSAGE_TYPES.SELECT_COLOR, {
    color_index = color_index,
  }, tick, false)
end

local function submit_dir(driver, account_id, direction_x, direction_y, tick)
  local length = math.sqrt(direction_x * direction_x + direction_y * direction_y)
  if length < 1e-12 then
    direction_x, direction_y = 1, 0
  else
    direction_x, direction_y = direction_x / length, direction_y / length
  end
  send_protocol(driver, account_id, Protocol.MESSAGE_TYPES.DIRECTION_INPUT, {
    direction_x = direction_x,
    direction_y = direction_y,
  }, tick, false)
end

local function submit_cast(driver, account_id, skill, tick)
  send_protocol(driver, account_id, Protocol.MESSAGE_TYPES.CAST_SKILL, {
    skill = skill,
  }, tick, false)
end

local function submit_gm(driver, account_id, action, fields, tick)
  local payload = {
    action = action,
  }
  for key, value in pairs(fields or {}) do
    payload[key] = value
  end
  send_protocol(driver, account_id, Protocol.MESSAGE_TYPES.GM_COMMAND, payload, tick, true)
end

local function step_one(driver)
  local expected = driver.tick + 1
  assert.are.equal(expected, driver.sim:step())
  driver.tick = expected
  return driver.sim:snapshot(), driver.sim:drain_events()
end

local function find_snake_by_id(snapshot, entity_id)
  for _, snake in ipairs(snapshot.snakes) do
    if snake.entity_id == entity_id then
      return snake
    end
  end
  return nil
end

local function find_snake_by_account(snapshot, account_id)
  for _, snake in ipairs(snapshot.snakes) do
    if snake.account_id == account_id then
      return snake
    end
  end
  return nil
end

local function step_kinematics(x, y, heading, target_heading, step_m)
  local delta = normalize_angle(target_heading - heading)
  if delta > MAX_TURN_RAD then
    heading = heading + MAX_TURN_RAD
  elseif delta < -MAX_TURN_RAD then
    heading = heading - MAX_TURN_RAD
  else
    heading = target_heading
  end
  heading = normalize_angle(heading)
  return x + math.cos(heading) * step_m, y + math.sin(heading) * step_m, heading
end

local function homing_steps_to_mine(x, y, heading, mine_x, mine_y, radius_m, step_m)
  for step_count = 1, 300 do
    local nx, ny, nh = step_kinematics(
      x,
      y,
      heading,
      math.atan(mine_y - y, mine_x - x),
      step_m
    )
    local dx, dy = nx - mine_x, ny - mine_y
      if dx * dx + dy * dy <= radius_m * radius_m then
      return step_count
    end
    x, y, heading = nx, ny, nh
  end
  return 999
end

describe("R5技能与放置物节拍边界", function()
  local original_flag

  before_each(function()
    original_flag = DevConfig.GM_ENABLED
    DevConfig.GM_ENABLED = true
  end)

  after_each(function()
    DevConfig.GM_ENABLED = original_flag
  end)

  it("R5炮台到期边界：AutoTurret 第 899 拍后到期拍不再打出第 121 枪并按时移除", function()
    local rng = new_script_rng()
    push_player_spawn(rng, 0, 0, 0)
    push_player_spawn(rng, 8, 0, 0)
    local driver = new_driver({ seed = FIXED_SEED, rng = rng, npc_enabled = false })
    add_player_at(driver, "r5-turret-caster", 1, 1)
    add_player_at(driver, "r5-turret-victim", 2, 1)
    local snap1 = step_one(driver)
    local caster_id = find_snake_by_account(snap1, "r5-turret-caster").entity_id
    local victim_id = find_snake_by_account(snap1, "r5-turret-victim").entity_id

    submit_gm(driver, "r5-turret-caster", "immortal.on", { value = 300 }, 2)
    submit_gm(driver, "r5-turret-caster", "skill.grant", {
      skill = Protocol.SKILLS.AUTO_TURRET,
    }, 2)
    submit_gm(driver, "r5-turret-victim", "score.set", { value = 300 }, 2)
    local cast_tick = 3
    submit_cast(driver, "r5-turret-caster", Protocol.SKILLS.AUTO_TURRET, cast_tick)

    local turret_id = nil
    local turret_x, turret_y = nil, nil
    local hits_before_expiry = 0
    local last_hit_tick = nil
    local cooldown_at_last_tick = nil
    local remaining_at_last_tick = nil
    local expiry_hits = {}
    local expiry_events = {}
    local turret_removed_at_expiry = false

    local expiry_tick = cast_tick + TURRET_DURATION_TICKS
    local prev_snap = snap1
    for tick = 2, expiry_tick do
      if tick > cast_tick and tick % 60 == 0 and tick < expiry_tick then
        submit_gm(driver, "r5-turret-victim", "score.set", { value = 300 }, tick)
      end
      local victim = find_snake_by_id(prev_snap, victim_id)
      local caster = find_snake_by_id(prev_snap, caster_id)
      if tick <= cast_tick and victim ~= nil then
        submit_dir(driver, "r5-turret-victim", -1, 0, tick)
      elseif victim ~= nil and turret_x ~= nil then
        local angle = math.atan(victim.y_m - turret_y, victim.x_m - turret_x)
        local tx = turret_x + 2.5 * math.cos(angle + 0.85)
        local ty = turret_y + 2.5 * math.sin(angle + 0.85)
        submit_dir(driver, "r5-turret-victim", tx - victim.x_m, ty - victim.y_m, tick)
      end
      if caster ~= nil and tick > cast_tick then
        submit_dir(driver, "r5-turret-caster", -1, -1, tick)
      end

      local snap, events = step_one(driver)
      if tick == cast_tick then
        assert.are.equal(1, #snap.placed, "施放拍应生成 1 座炮台")
        turret_id = snap.placed[1].entity_id
        turret_x, turret_y = snap.placed[1].x_m, snap.placed[1].y_m
      end
      for _, event in ipairs(events) do
        if event.event_type == Protocol.EVENT_TYPES.SKILL_HIT
          and event.skill == Protocol.SKILLS.AUTO_TURRET
          and event.victim_id == victim_id
        then
          if tick == expiry_tick then
            expiry_hits[#expiry_hits + 1] = event
          elseif tick > cast_tick then
            hits_before_expiry = hits_before_expiry + 1
            last_hit_tick = tick
          end
        elseif event.event_type == Protocol.EVENT_TYPES.SKILL_EXPIRE and tick == expiry_tick then
          expiry_events[#expiry_events + 1] = event
        end
      end
      if tick == expiry_tick - 1 then
        assert.are.equal(1, #snap.placed, "到期前一拍炮台仍应在场")
        cooldown_at_last_tick = snap.placed[1].cooldown_ticks
        remaining_at_last_tick = snap.placed[1].remaining_ticks
      elseif tick == expiry_tick then
        turret_removed_at_expiry = #snap.placed == 0
      end
      prev_snap = snap
    end

    assert.is_true(cooldown_at_last_tick ~= nil and cooldown_at_last_tick <= 1,
      "到期拍开始前炮台冷却必须已就绪，确保红测击中冷却与到期竞争根因")
    assert.are.equal(1, remaining_at_last_tick)
    assert.is_true(hits_before_expiry >= 80,
      "到期前受害蛇应持续处于炮台射程内并承受真实命中，实际命中 " .. tostring(hits_before_expiry))
    assert.is_true(last_hit_tick ~= nil and expiry_tick - last_hit_tick <= 8,
      "到期前最后一个攻击周期内必须仍有真实命中，证明目标未脱离射程")
    assert.are.equal(0, #expiry_hits, "AutoTurret 30s 到期拍不得多打第 121 枪")
    assert.is_true(turret_removed_at_expiry, "AutoTurret 应在到期拍快照移除")
    assert.are.equal(1, #expiry_events, "AutoTurret 到期拍应产生唯一 skill_expire 事件")
    assert.are.equal(turret_id, expiry_events[1].entity_id)
  end)

  local function simulate_mine_run(target_tick, orbit_gain, orbit_radius)
    local rng = new_script_rng()
    push_player_spawn(rng, -40, -40, 0)
    push_player_spawn(rng, 40, 40, math.pi)
    local driver = new_driver({ seed = FIXED_SEED, rng = rng, npc_enabled = false })
    add_player_at(driver, "r5-mine-caster", 1, 1)
    add_player_at(driver, "r5-mine-victim", 2, 1)
    local snap1 = step_one(driver)
    local caster_id = find_snake_by_account(snap1, "r5-mine-caster").entity_id
    local victim_id = find_snake_by_account(snap1, "r5-mine-victim").entity_id

    submit_gm(driver, "r5-mine-caster", "immortal.on", { value = 300 }, 2)
    submit_gm(driver, "r5-mine-caster", "skill.grant", {
      skill = Protocol.SKILLS.DISGUISE_MINE,
    }, 2)
    local cast_tick = 20

    local mine_id, mine_x, mine_y = nil, nil, nil
    local mine_hits = {}
    local death_event = nil
    local expire_ticks = {}
    local clean_attributes = true
    local victim_alive_at_end = false
    local final_victim_dist = nil
    local touch_tick = nil
    local committed = false

    local prev_snap = snap1
    for tick = 2, target_tick do
      local prev_tick = prev_snap.tick
      local caster = find_snake_by_id(prev_snap, caster_id)
      local victim = find_snake_by_id(prev_snap, victim_id)
      if caster ~= nil then
        if tick <= cast_tick then
          submit_dir(driver, "r5-mine-caster", 1, 0, tick)
        else
          submit_dir(driver, "r5-mine-caster", -1, -1, tick)
        end
        if tick == cast_tick then
          submit_cast(driver, "r5-mine-caster", Protocol.SKILLS.DISGUISE_MINE, tick)
        end
      end
      if victim ~= nil and tick > cast_tick and mine_x ~= nil then
        if tick > 100 and (victim.attributes.size_tier ~= 0
            or victim.buffs.giantize_ticks ~= 0
            or victim.buffs.speed_boots_ticks ~= 0
            or victim.buffs.mud_slowed
            or victim.buffs.protection_ticks > 0)
        then
          clean_attributes = false
        end
        local dir_x, dir_y
        if committed then
          dir_x, dir_y = mine_x - victim.x_m, mine_y - victim.y_m
        else
          local eta = homing_steps_to_mine(
            victim.x_m,
            victim.y_m,
            victim.heading_rad,
            mine_x,
            mine_y,
            BASE_RADIUS_M,
            BASE_STEP_M
          )
          if prev_tick + eta >= target_tick then
            committed = true
            dir_x, dir_y = mine_x - victim.x_m, mine_y - victim.y_m
          else
            local angle = math.atan(victim.y_m - mine_y, victim.x_m - mine_x)
            local tx = mine_x + orbit_radius * math.cos(angle + orbit_gain)
            local ty = mine_y + orbit_radius * math.sin(angle + orbit_gain)
            dir_x, dir_y = tx - victim.x_m, ty - victim.y_m
          end
        end
        submit_dir(driver, "r5-mine-victim", dir_x, dir_y, tick)
      end

      local snap, events = step_one(driver)
      if tick == cast_tick then
        assert.are.equal(1, #snap.placed, "施放拍应生成 1 颗地雷")
        mine_id = snap.placed[1].entity_id
        mine_x, mine_y = snap.placed[1].x_m, snap.placed[1].y_m
      end
      local victim_after_step = find_snake_by_id(snap, victim_id)
      if touch_tick == nil and tick > cast_tick and mine_x ~= nil and victim_after_step ~= nil then
        local dx, dy = victim_after_step.x_m - mine_x, victim_after_step.y_m - mine_y
        if dx * dx + dy * dy <= BASE_RADIUS_M * BASE_RADIUS_M then
          touch_tick = tick
        end
      end
      for _, event in ipairs(events) do
        if event.event_type == Protocol.EVENT_TYPES.SKILL_HIT
          and event.skill == Protocol.SKILLS.DISGUISE_MINE
          and event.victim_id == victim_id
        then
          mine_hits[#mine_hits + 1] = event.tick
          if touch_tick == nil then
            touch_tick = event.tick
          end
        elseif event.event_type == Protocol.EVENT_TYPES.DEATH and event.entity_id == victim_id then
          death_event = { tick = event.tick, cause = event.cause }
        elseif event.event_type == Protocol.EVENT_TYPES.SKILL_EXPIRE
          and event.entity_id == mine_id
        then
          expire_ticks[#expire_ticks + 1] = event.tick
        end
      end
      if tick == target_tick then
        local victim_after = find_snake_by_id(snap, victim_id)
        victim_alive_at_end = victim_after ~= nil
        if victim_after ~= nil then
          final_victim_dist = math.sqrt(
            (victim_after.x_m - mine_x) ^ 2 + (victim_after.y_m - mine_y) ^ 2
          )
        end
      end
      prev_snap = snap
    end

    return {
      touch_tick = touch_tick,
      mine_hits = mine_hits,
      death_event = death_event,
      expire_ticks = expire_ticks,
      clean_attributes = clean_attributes,
      victim_alive_at_end = victim_alive_at_end,
      final_victim_dist = final_victim_dist,
      victim_radius = BASE_RADIUS_M,
    }
  end

  local function run_mine_touch_case(target_tick)
    local gains = { 0.6, 0.5, 0.7, 0.4, 0.8, 0.9, 0.3 }
    local radii = { 24, 30, 20, 36 }
    local first_run = nil
    for _, radius in ipairs(radii) do
      for _, gain in ipairs(gains) do
        local run = simulate_mine_run(target_tick, gain, radius)
        first_run = first_run or run
        if run.touch_tick == target_tick and run.clean_attributes then
          return run
        end
      end
    end
    error("地雷夹具未能在目标拍首次触达地雷：target_tick=" .. tostring(target_tick)
      .. " observed_touch_tick=" .. tostring(first_run.touch_tick)
      .. " clean=" .. tostring(first_run.clean_attributes))
  end

  it("R5地雷到期边界：60s 最后一有效拍触雷仍引爆，第 1800 拍到期拍触雷不再引爆且按时到期", function()
    local last_valid_target = 20 + MINE_DURATION_TICKS - 1
    local control = run_mine_touch_case(last_valid_target)
    assert.is_true(control.clean_attributes, "地雷夹具受害蛇不得拾取改变速度/体型/无敌的道具")
    assert.are.same({ last_valid_target }, control.mine_hits, "最后一有效拍触雷必须真实引爆")
    assert.is_not_nil(control.death_event)
    assert.are.equal(last_valid_target, control.death_event.tick)
    assert.are.equal(Protocol.DEATH_CAUSES.DISGUISE_MINE, control.death_event.cause)
    assert.is_false(control.victim_alive_at_end)
    assert.are.same({}, control.expire_ticks, "触雷引爆的地雷不应再走自然到期事件")

    local expiry_target = 20 + MINE_DURATION_TICKS
    local boundary = run_mine_touch_case(expiry_target)
    assert.is_true(boundary.clean_attributes, "到期边界夹具受害蛇属性应保持基准")
    assert.are.same({}, boundary.mine_hits, "伪装地雷 60s 到期拍不得再触发击杀引爆")
    assert.is_true(boundary.victim_alive_at_end, "到期拍踏入地雷的敌方蛇头应安全存活")
    assert.is_not_nil(boundary.final_victim_dist)
    assert.is_true(
      boundary.final_victim_dist <= boundary.victim_radius + 1e-6,
      "到期拍受害蛇头必须确实踏入地雷触发半径，实测距离 " .. tostring(boundary.final_victim_dist)
    )
    assert.are.same({ expiry_target }, boundary.expire_ticks)
  end)

  local function is_clean_target_snake(snake)
    return snake.in_use ~= false
      and snake.buffs.protection_ticks == 0
      and snake.buffs.golden_bell_ticks == 0
      and snake.buffs.speed_boots_ticks == 0
      and snake.buffs.giantize_ticks == 0
      and snake.buffs.mud_slowed == false
      and snake.attributes.size_tier == 0
      and boundary_dist(snake) >= 12
  end

  local function pick_isolated_target(snapshot, caster_id, want_leaving)
    local best, best_dist_sq = nil, math.huge
    local caster = find_snake_by_id(snapshot, caster_id)
    for _, snake in ipairs(snapshot.snakes) do
      if snake.kind == Protocol.ENTITY_KINDS.NPC
        and snake.leaving == want_leaving
        and is_clean_target_snake(snake)
      then
        local isolated = true
        for _, pickup in ipairs(snapshot.pickups) do
          local dx, dy = pickup.x_m - snake.x_m, pickup.y_m - snake.y_m
          if dx * dx + dy * dy < 36 then
            isolated = false
            break
          end
        end
        if isolated then
          for _, other in ipairs(snapshot.snakes) do
            if other.entity_id ~= snake.entity_id then
              local dx, dy = other.x_m - snake.x_m, other.y_m - snake.y_m
              if dx * dx + dy * dy < 36 then
                isolated = false
                break
              end
            end
          end
        end
        if isolated and caster ~= nil then
          local dx, dy = caster.x_m - snake.x_m, caster.y_m - snake.y_m
          local dist_sq = dx * dx + dy * dy
          if dist_sq < best_dist_sq then
            best, best_dist_sq = snake, dist_sq
          end
        end
      end
    end
    return best
  end

  local function try_mine_on_leaving_mode(driver, caster_account, caster_id, want_leaving, max_ticks)
    local attempts = 0
    local cast_count = 0
    local global_min_dist = math.huge
    local tick = driver.tick
    local current_snap = nil
    while tick < max_ticks do
      local snap = current_snap or driver.sim:snapshot()
      current_snap = nil
      local caster = find_snake_by_id(snap, caster_id)
      assert.is_not_nil(caster, "布雷者必须存活")
      local target = pick_isolated_target(snap, caster_id, want_leaving)
      if target == nil then
        submit_dir(driver, caster_account, -caster.x_m, -caster.y_m, tick + 1)
        local next_snap = step_one(driver)
        current_snap = next_snap
        tick = tick + 1
      else
        attempts = attempts + 1
        local target_id = target.entity_id
        local placed_mine_id = nil
        local killed_by_mine = false
        local cast_done = false
        local window_end = math.min(max_ticks, tick + 80)
        local before = snap
        for next_tick = tick + 1, window_end do
          tick = before.tick
          local caster_now = find_snake_by_id(before, caster_id)
          local target_now = find_snake_by_id(before, target_id)
          if target_now == nil or caster_now == nil then
            break
          end
          if caster_now ~= nil then
            if target_now ~= nil and not cast_done then
              local lead_x = target_now.x_m + math.cos(target_now.heading_rad) * 1.5
              local lead_y = target_now.y_m + math.sin(target_now.heading_rad) * 1.5
              submit_dir(driver, caster_account, lead_x - caster_now.x_m, lead_y - caster_now.y_m, next_tick)
              local mine_x = clamp(
                caster_now.x_m - math.cos(caster_now.heading_rad) * PLACE_BEHIND_M,
                -HALF_WIDTH_M,
                HALF_WIDTH_M
              )
              local mine_y = clamp(
                caster_now.y_m - math.sin(caster_now.heading_rad) * PLACE_BEHIND_M,
                -HALF_HEIGHT_M,
                HALF_HEIGHT_M
              )
              local dx, dy = mine_x - target_now.x_m, mine_y - target_now.y_m
              if dx * dx + dy * dy <= 2.5 * 2.5 then
                submit_gm(driver, caster_account, "skill.grant", {
                  skill = Protocol.SKILLS.DISGUISE_MINE,
                }, next_tick)
                submit_cast(driver, caster_account, Protocol.SKILLS.DISGUISE_MINE, next_tick)
                cast_done = true
                cast_count = cast_count + 1
              end
            else
              submit_dir(driver, caster_account, -caster_now.x_m, -caster_now.y_m, next_tick)
            end
          end
          local after, events = step_one(driver)
          tick = next_tick
          before = after
          if target_now ~= nil and cast_done then
            for _, placed in ipairs(after.placed) do
              if placed.kind == Protocol.PLACED_KINDS.DISGUISE_MINE and placed.owner_id == caster_id then
                local target_after = find_snake_by_id(after, target_id)
                if target_after ~= nil then
                  local mdx, mdy = placed.x_m - target_after.x_m, placed.y_m - target_after.y_m
                  local mdist = math.sqrt(mdx * mdx + mdy * mdy)
                  if mdist < global_min_dist then
                    global_min_dist = mdist
                  end
                end
              end
            end
          end
          for _, event in ipairs(events) do
            if event.event_type == Protocol.EVENT_TYPES.SKILL_CAST
              and event.entity_id == caster_id
              and event.skill == Protocol.SKILLS.DISGUISE_MINE
            then
              for _, placed in ipairs(after.placed) do
                if placed.owner_id == caster_id then
                  placed_mine_id = placed.entity_id
                end
              end
            elseif event.event_type == Protocol.EVENT_TYPES.SKILL_HIT
              and event.skill == Protocol.SKILLS.DISGUISE_MINE
              and event.victim_id == target_id
            then
              killed_by_mine = true
            end
          end
          if killed_by_mine then
            assert.is_nil(find_snake_by_id(after, target_id), "被地雷引爆击杀的 NPC 当拍应离场")
            return true, attempts, 0
          end
          if target_now ~= nil and not is_clean_target_snake(target_now) and not target_now.leaving then
            break
          end
          if cast_done and placed_mine_id ~= nil then
            local mine_still_present = false
            for _, placed in ipairs(after.placed) do
              if placed.entity_id == placed_mine_id then
                mine_still_present = true
                break
              end
            end
            if not mine_still_present then
              break
            end
          end
        end
        if attempts >= 8 then
          break
        end
      end
    end
    return false, string.format(
      "attempts=%d casts=%d min_dist=%.3f",
      attempts,
      cast_count,
      global_min_dist
    ), global_min_dist
  end

  it("R5地雷与待退场 NPC：敌方待退场 NPC 触碰伪装地雷同样引爆击杀，不享触雷豁免", function()
    local rng = new_script_rng()
    push_player_spawn(rng, 0, 0, 0)
    local driver = new_driver({ seed = FIXED_SEED, rng = rng, npc_enabled = true })
    add_player_at(driver, "r5-leave-caster", 1, 1)
    local snap1 = step_one(driver)
    local caster_id = find_snake_by_account(snap1, "r5-leave-caster").entity_id

    submit_gm(driver, "r5-leave-caster", "immortal.on", { value = 300 }, 2)
    submit_gm(driver, "r5-leave-caster", "attr.speed.max", {}, 2)
    local pre_snap = snap1
    for tick = 2, 95 do
      local snap = pre_snap
      local caster = find_snake_by_id(snap, caster_id)
      if caster ~= nil then
        local angle = math.atan(caster.y_m, caster.x_m) + 0.35
        submit_dir(driver, "r5-leave-caster", math.cos(angle) * 20 - caster.x_m,
          math.sin(angle) * 20 - caster.y_m, tick)
      end
      pre_snap = step_one(driver)
    end

    local control_ok, control_attempts, control_min_dist = try_mine_on_leaving_mode(
      driver,
      "r5-leave-caster",
      caster_id,
      false,
      260
    )
    assert.is_true(control_min_dist <= BASE_RADIUS_M,
      "活跃对照必须实际触达地雷半径内，实测最小距离 " .. tostring(control_min_dist))
    assert.is_true(control_ok, "活跃非待退场对照 NPC 必须能被同一布雷流程触雷击杀，尝试次数 "
      .. tostring(control_attempts))

    local add_tick = driver.tick + 1
    for index = 2, 50 do
      local account_id = "r5-extra-player-" .. tostring(index)
      add_player_at(driver, account_id, (index % 12) + 1, add_tick)
    end
    local after_add = step_one(driver)
    local leaving_count = 0
    for _, snake in ipairs(after_add.snakes) do
      if snake.kind == Protocol.ENTITY_KINDS.NPC and snake.leaving then
        leaving_count = leaving_count + 1
      end
    end
    assert.is_true(leaving_count >= 1, "真人跨档后必须存在待退场 NPC")

    local leaving_ok, leaving_attempts, leaving_min_dist = try_mine_on_leaving_mode(
      driver,
      "r5-leave-caster",
      caster_id,
      true,
      after_add.tick + 900
    )
    assert.is_true(leaving_min_dist <= BASE_RADIUS_M,
      "待退场夹具目标 NPC 蛇头必须实际踏入地雷触发半径，实测最小距离 " .. tostring(leaving_min_dist))
    assert.is_true(leaving_ok,
      "待退场 NPC 作为敌方蛇头触碰非己地雷应按规格 1.3/4.2 自然阵亡并引爆地雷；规格与术语均未给予地雷触雷豁免，尝试次数 "
        .. tostring(leaving_attempts))
  end)

  it("R5 NPC 金钟罩时长：阶段⑧拾取即放的 10s 金钟罩在第 300 拍仍免伤、第 301 拍解除", function()
    local function build_buff_sim()
      local rng = new_script_rng()
      local driver = new_driver({ seed = FIXED_SEED, rng = rng, npc_enabled = true })
      add_player_at(driver, "r5-gb-caster", 3, 1)
      step_one(driver)
      submit_gm(driver, "r5-gb-caster", "immortal.on", { value = 300 }, 2)
      submit_gm(driver, "r5-gb-caster", "attr.speed.max", {}, 2)
      return driver
    end

    local drivers = { build_buff_sim(), build_buff_sim(), build_buff_sim() }
    for _ = 1, 4 do
      for _, driver in ipairs(drivers) do
        step_one(driver)
      end
    end
    local base_snap = drivers[1].sim:snapshot()
    assert.are.equal(5, base_snap.tick)
    local best, best_min_sq = nil, -1
    for _, snake in ipairs(base_snap.snakes) do
      if snake.kind == Protocol.ENTITY_KINDS.NPC and boundary_dist(snake) >= 20 then
        local min_sq = math.huge
        for _, other in ipairs(base_snap.snakes) do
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
    assert.is_not_nil(best, "应找到场内隔离 NPC 作为技能时长观测对象")
    local npc_id = best.entity_id
    local target_x_m = best.x_m + math.cos(best.heading_rad) * BASE_STEP_M
    local target_y_m = best.y_m + math.sin(best.heading_rad) * BASE_STEP_M

    for _, driver in ipairs(drivers) do
      driver.rng:push_int(901)
      driver.rng:push_float(to_unit(target_x_m, NATURAL_MIN_X_M, NATURAL_MAX_X_M))
      driver.rng:push_float(to_unit(target_y_m, NATURAL_MIN_Y_M, NATURAL_MAX_Y_M))
    end
    for tick = 6, 7 do
      for _, driver in ipairs(drivers) do
        assert.are.equal(tick - 1, driver.sim:snapshot().tick)
        local _, events = step_one(driver)
        if tick == 7 then
          local saw_pickup = false
          local saw_cast = false
          for _, event in ipairs(events) do
            if event.event_type == Protocol.EVENT_TYPES.PICKUP
              and event.entity_id == npc_id
              and event.pickup_kind == Protocol.SKILLS.GOLDEN_BELL
            then
              saw_pickup = true
            elseif event.event_type == Protocol.EVENT_TYPES.SKILL_CAST
              and event.entity_id == npc_id
              and event.skill == Protocol.SKILLS.GOLDEN_BELL
            then
              saw_cast = true
            end
          end
          assert.is_true(saw_pickup and saw_cast, "目标 NPC 必须在第 7 拍合法拾取并在阶段⑧释放金钟罩")
        end
      end
    end

    local cast_tick = 7
    local chase_slowdown_tick = 250
    local fire_range_speed_tier = 5
    local chase_speed_delta = fire_range_speed_tier - Config.ATTRIBUTES.SPEED.MAX_BASE_TIERS
    local function run_fire_at(driver, fire_tick)
      local npc_death = nil
      local cast_event_tick = nil
      local caster_npc_dist_at_cast = nil
      local before = driver.sim:snapshot()
      local caster_entity_id = find_snake_by_account(before, "r5-gb-caster").entity_id
      for next_tick = cast_tick + 1, fire_tick do
        assert.are.equal(next_tick - 1, before.tick)
        local npc = find_snake_by_id(before, npc_id)
        local caster_row = find_snake_by_account(before, "r5-gb-caster")
        if next_tick == fire_tick then
          assert.is_not_nil(caster_row, "释放火环的 caster 在释放拍必须存活")
          assert.is_not_nil(npc, "火环结算前目标 NPC 应仍存活至本拍判定")
          caster_npc_dist_at_cast = math.sqrt(
            (caster_row.x_m - npc.x_m) ^ 2 + (caster_row.y_m - npc.y_m) ^ 2
          )
        end
        if npc ~= nil and caster_row ~= nil then
          submit_dir(driver, "r5-gb-caster", npc.x_m - caster_row.x_m, npc.y_m - caster_row.y_m, next_tick)
        end
        if next_tick == chase_slowdown_tick then
          submit_gm(driver, "r5-gb-caster", "attr.speed.delta", { value = chase_speed_delta }, next_tick)
        elseif next_tick == fire_tick - 1 then
          submit_gm(driver, "r5-gb-caster", "skill.grant", {
            skill = Protocol.SKILLS.FIRE_RING,
          }, next_tick)
        elseif next_tick == fire_tick then
          submit_cast(driver, "r5-gb-caster", Protocol.SKILLS.FIRE_RING, next_tick)
        end
        local after, events = step_one(driver)
        if next_tick == chase_slowdown_tick then
          local caster = assert(find_snake_by_account(after, "r5-gb-caster"))
          assert.are.equal(fire_range_speed_tier, caster.attributes.speed_tier, "追击减速后须维持火环覆盖")
        end
        before = after
        for _, event in ipairs(events) do
          if event.event_type == Protocol.EVENT_TYPES.SKILL_CAST
            and event.entity_id == caster_entity_id
            and event.skill == Protocol.SKILLS.FIRE_RING
          then
            cast_event_tick = event.tick
          elseif event.event_type == Protocol.EVENT_TYPES.DEATH and event.entity_id == npc_id then
            npc_death = { tick = event.tick, cause = event.cause }
          end
        end
      end
      return {
        npc_death = npc_death,
        cast_event_tick = cast_event_tick,
        caster_npc_dist_at_cast = caster_npc_dist_at_cast,
        npc_alive_after = find_snake_by_id(driver.sim:snapshot(), npc_id) ~= nil,
      }
    end
    local fire_radius = Config.SKILLS.FireRing.RADIUS_M

    local before_expiry_tick = cast_tick + GOLDEN_BELL_DURATION_TICKS - 1
    local before_expiry = run_fire_at(drivers[1], before_expiry_tick)
    assert.are.equal(before_expiry_tick, before_expiry.cast_event_tick, "前置对照火环必须真实释放")
    assert.is_true(before_expiry.caster_npc_dist_at_cast <= fire_radius - 0.5,
      "前置对照释放火环时目标 NPC 必须处于半径内，实测距离 "
        .. tostring(before_expiry.caster_npc_dist_at_cast))
    assert.is_nil(before_expiry.npc_death, "金钟罩第 299 拍必须免疫火环")
    assert.is_true(before_expiry.npc_alive_after)

    local boundary_tick = cast_tick + GOLDEN_BELL_DURATION_TICKS
    local boundary = run_fire_at(drivers[2], boundary_tick)
    assert.are.equal(boundary_tick, boundary.cast_event_tick, "到期边界火环必须真实释放")
    assert.is_true(boundary.caster_npc_dist_at_cast <= fire_radius - 0.5,
      "到期边界释放火环时目标 NPC 必须处于半径内，实测距离 "
        .. tostring(boundary.caster_npc_dist_at_cast))
    assert.is_nil(boundary.npc_death, "NPC 在阶段⑧释放的 10s 金钟罩应完整覆盖第 300 个有效拍")
    assert.is_true(boundary.npc_alive_after, "金钟罩第 300 拍目标 NPC 不应被火环击杀")

    local after_expiry_tick = cast_tick + GOLDEN_BELL_DURATION_TICKS + 1
    local after_expiry = run_fire_at(drivers[3], after_expiry_tick)
    assert.are.equal(after_expiry_tick, after_expiry.cast_event_tick, "到期后对照火环必须真实释放")
    assert.is_true(after_expiry.caster_npc_dist_at_cast <= fire_radius - 0.5,
      "到期后对照释放火环时目标 NPC 必须处于半径内，实测距离 "
        .. tostring(after_expiry.caster_npc_dist_at_cast))
    assert.is_not_nil(after_expiry.npc_death, "金钟罩满 300 拍后第 301 拍必须已解除无敌")
    assert.are.equal(after_expiry_tick, after_expiry.npc_death.tick)
    assert.are.equal(Protocol.DEATH_CAUSES.FIRE_RING, after_expiry.npc_death.cause)
    assert.is_false(after_expiry.npc_alive_after)
  end)
end)
