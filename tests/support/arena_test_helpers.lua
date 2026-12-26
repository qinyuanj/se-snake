-- 竞技场公开门面单测共享夹具：仅依赖公开 rules/messages 门面与 FakeRng，供技能与模拟单测复用。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local FakeRng = require("tests.support.fake_rng")

local Config = Kernel.Config
local Formulas = Kernel.Formulas

local TICK_RATE = Config.TICK_RATE
local HALF_WIDTH_M = Config.ARENA.WIDTH_M / 2
local HALF_HEIGHT_M = Config.ARENA.HEIGHT_M / 2
local SPAWN_MARGIN_M = Config.SPAWN.BOUNDARY_MARGIN_M
local SPAWN_MIN_X_M = -HALF_WIDTH_M + SPAWN_MARGIN_M
local SPAWN_MAX_X_M = HALF_WIDTH_M - SPAWN_MARGIN_M
local SPAWN_MIN_Y_M = -HALF_HEIGHT_M + SPAWN_MARGIN_M
local SPAWN_MAX_Y_M = HALF_HEIGHT_M - SPAWN_MARGIN_M
local NATURAL_MARGIN_M = Config.NATURAL_SPAWN_POOL.BOUNDARY_MARGIN_M
local NATURAL_MIN_X_M = -HALF_WIDTH_M + NATURAL_MARGIN_M
local NATURAL_MAX_X_M = HALF_WIDTH_M - NATURAL_MARGIN_M
local NATURAL_MIN_Y_M = -HALF_HEIGHT_M + NATURAL_MARGIN_M
local NATURAL_MAX_Y_M = HALF_HEIGHT_M - NATURAL_MARGIN_M

local SPAWN_TICK = 1
local NATURAL_SPAWN_INTERVAL_TICKS = assert(math.tointeger(
  TICK_RATE / Config.NATURAL_SPAWN_POOL.RATE_PER_S
))
local BASE_STEP_M = Formulas.effectiveSpeedMps(0, 0, false, false, false) / TICK_RATE
local SPAWN_PROTECTION_TICKS = assert(math.tointeger(Config.SPAWN.PROTECTION_S * TICK_RATE))
local FOOD1_ROLL = 1

local Helpers = {
  EPSILON = 1e-9,
  SPAWN_TICK = SPAWN_TICK,
  TICK_RATE = TICK_RATE,
  NATURAL_SPAWN_INTERVAL_TICKS = NATURAL_SPAWN_INTERVAL_TICKS,
  BASE_STEP_M = BASE_STEP_M,
  SPAWN_PROTECTION_TICKS = SPAWN_PROTECTION_TICKS,
  FOOD1_ROLL = FOOD1_ROLL,
}

function Helpers.unit_for_heading(heading_rad)
  return (heading_rad + math.pi) / (math.pi * 2)
end

function Helpers.unit_for_spawn_x(x_m)
  return (x_m - SPAWN_MIN_X_M) / (SPAWN_MAX_X_M - SPAWN_MIN_X_M)
end

function Helpers.unit_for_spawn_y(y_m)
  return (y_m - SPAWN_MIN_Y_M) / (SPAWN_MAX_Y_M - SPAWN_MIN_Y_M)
end

function Helpers.unit_for_natural_x(x_m)
  return (x_m - NATURAL_MIN_X_M) / (NATURAL_MAX_X_M - NATURAL_MIN_X_M)
end

function Helpers.unit_for_natural_y(y_m)
  return (y_m - NATURAL_MIN_Y_M) / (NATURAL_MAX_Y_M - NATURAL_MIN_Y_M)
end

function Helpers.snake_position_after_moves(spawn, moves)
  return spawn.x_m + math.cos(spawn.heading_rad) * BASE_STEP_M * moves,
    spawn.y_m + math.sin(spawn.heading_rad) * BASE_STEP_M * moves
end

function Helpers.position_at_tick(spawn, tick)
  local moves = tick - SPAWN_TICK
  if moves < 0 then
    moves = 0
  end
  return Helpers.snake_position_after_moves(spawn, moves)
end

function Helpers.natural_spawn_point(spawn, spawn_index)
  local moves = spawn_index * NATURAL_SPAWN_INTERVAL_TICKS - 1
  return Helpers.snake_position_after_moves(spawn, moves)
end

function Helpers.spawn_for_position_at(account_id, x_m, y_m, heading_rad, tick)
  local moves = tick - SPAWN_TICK
  return {
    account_id = account_id,
    x_m = x_m - math.cos(heading_rad) * BASE_STEP_M * moves,
    y_m = y_m - math.sin(heading_rad) * BASE_STEP_M * moves,
    heading_rad = heading_rad,
  }
end

function Helpers.spawn_for_pickup_position(account_id, pickup_x_m, pickup_y_m, heading_rad, natural_spawn_tick)
  return Helpers.spawn_for_position_at(account_id, pickup_x_m, pickup_y_m, heading_rad, natural_spawn_tick + 1)
end

-- 支持按自然刷新序号映射（{ [idx] = { roll, x_m, y_m } }）或数组（{ { roll, at_spawn, x_m, y_m } }）。
function Helpers.build_rng(spawns, natural_pickups, options)
  local unit_values = {}
  for i = 1, #spawns do
    local spawn = spawns[i]
    local base = (i - 1) * 3
    unit_values[base + 1] = Helpers.unit_for_heading(spawn.heading_rad)
    unit_values[base + 2] = Helpers.unit_for_spawn_x(spawn.x_m)
    unit_values[base + 3] = Helpers.unit_for_spawn_y(spawn.y_m)
  end
  local int_values = {}
  if natural_pickups ~= nil then
    for natural_index, pickup in pairs(natural_pickups) do
      int_values[natural_index] = pickup.roll or FOOD1_ROLL
      local x_m = pickup.x_m
      local y_m = pickup.y_m
      if pickup.at_spawn ~= nil then
        x_m, y_m = Helpers.natural_spawn_point(pickup.at_spawn, natural_index)
      end
      local base = #spawns * 3 + (natural_index - 1) * 2
      unit_values[base + 1] = Helpers.unit_for_natural_x(x_m)
      unit_values[base + 2] = Helpers.unit_for_natural_y(y_m)
    end
  end
  return FakeRng.new({
    int_values = int_values,
    int_default = options and options.int_default or FOOD1_ROLL,
    unit_values = unit_values,
    unit_default = options and options.unit_default or 0.99,
  })
end

function Helpers.enter_message(seq, request_id)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, seq, {
    request_id = request_id,
  })
end

function Helpers.select_color_message(seq, request_id, color_index)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, seq, {
    request_id = request_id,
    color_index = color_index,
  })
end

function Helpers.cast_skill_message(seq, request_id, skill)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.CAST_SKILL, seq, {
    request_id = request_id,
    skill = skill,
  })
end

function Helpers.direction_message(seq, direction_x, direction_y)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.DIRECTION_INPUT, seq, {
    direction_x = direction_x,
    direction_y = direction_y,
  })
end

-- 通过生产账号上下文接缝注入永久等级，并提交进房与选色指令。
function Helpers.submit_spawns(sim, accounts_or_spawns, permanent_levels, spawn_tick)
  local target_tick = spawn_tick or SPAWN_TICK
  for i = 1, #accounts_or_spawns do
    local entry = accounts_or_spawns[i]
    local account_id = type(entry) == "table" and entry.account_id or entry
    local color_index = (type(entry) == "table" and entry.color_index) or ((i - 1) % 12) + 1
    if permanent_levels ~= nil and permanent_levels[account_id] ~= nil then
      local ok, err = sim:set_account_context(account_id, {
        permanent_levels = permanent_levels[account_id],
      })
      assert(ok == true, "注入永久等级失败: " .. tostring(err))
    end
    local enter_ok, enter_err = sim:submit(
      account_id,
      Helpers.enter_message(1, account_id .. ":enter"),
      target_tick
    )
    assert(enter_ok == true, "提交进房失败: " .. tostring(enter_err))
    local color_ok, color_err = sim:submit(
      account_id,
      Helpers.select_color_message(2, account_id .. ":color", color_index),
      target_tick
    )
    assert(color_ok == true, "提交选色失败: " .. tostring(color_err))
  end
end

function Helpers.submit_cast(sim, account_id, seq, skill, tick, request_id)
  return sim:submit(
    account_id,
    Helpers.cast_skill_message(
      seq,
      request_id or (account_id .. ":cast:" .. tostring(seq)),
      skill
    ),
    tick
  )
end

function Helpers.step_to(sim, target_tick)
  local tick = sim:snapshot().tick
  while tick < target_tick do
    tick = sim:step()
  end
  return tick
end

-- 用开发通道指定阵亡拍，独立于玩家指令序号；只在执行该拍期间开启 GM。
function Helpers.kill_at(sim, account_id, tick)
  Helpers.step_to(sim, tick - 1)
  local accounts = type(account_id) == "table" and account_id or { account_id }
  local before = sim:snapshot()
  for _, target in ipairs(accounts) do
    assert.is_not_nil(Helpers.find_snake(before, target), "阵亡前目标未在场：" .. target)
  end
  for _, target in ipairs(accounts) do
    assert(sim:submit_gm(target, Protocol.new_message(Protocol.MESSAGE_TYPES.GM_COMMAND, tick, {
      request_id = "kill-" .. target .. "-" .. tick,
      action = "quick.kill",
    }), tick))
  end
  local previous = Kernel.DevConfig.GM_ENABLED
  Kernel.DevConfig.GM_ENABLED = true
  local ok, result = pcall(sim.step, sim)
  Kernel.DevConfig.GM_ENABLED = previous
  assert(ok, result)
  assert.are.equal(tick, result)
  for _, target in ipairs(accounts) do
    local player = assert(sim:snapshot(target).local_player)
    assert.is_table(player.revive, "目标未进入复活等待：" .. target)
  end
end

function Helpers.find_snake(snapshot, account_id)
  for i = 1, #snapshot.snakes do
    if snapshot.snakes[i].account_id == account_id then
      return snapshot.snakes[i]
    end
  end
  return nil
end

function Helpers.drops_in_snapshot(snapshot)
  local drops = {}
  for i = 1, #snapshot.pickups do
    local pickup = snapshot.pickups[i]
    if pickup.pool == Protocol.PICKUP_POOLS.DROP then
      drops[#drops + 1] = pickup
    end
  end
  return drops
end

function Helpers.events_of_type(events, event_type)
  local matched = {}
  for i = 1, #events do
    if events[i].event_type == event_type then
      matched[#matched + 1] = events[i]
    end
  end
  return matched
end

function Helpers.round_trip_events(events, seq)
  local message = Protocol.new_message(Protocol.MESSAGE_TYPES.EVENT, seq or 1, {
    events = events,
  })
  local encoded, encode_err = Protocol.encode(message)
  assert(encode_err == nil, tostring(encode_err))
  local decoded, decode_err = Protocol.decode(encoded)
  assert(decode_err == nil, tostring(decode_err))
  return decoded.events
end

function Helpers.round_trip_snapshot(snapshot, seq)
  local message = Protocol.new_message(Protocol.MESSAGE_TYPES.SNAPSHOT, seq or 1, {
    tick = snapshot.tick,
    snakes = snapshot.snakes,
    pickups = snapshot.pickups,
    placed = snapshot.placed,
    projectiles = snapshot.projectiles,
    effects = snapshot.effects,
    local_player = snapshot.local_player,
  })
  local encoded, encode_err = Protocol.encode(message)
  assert(encode_err == nil, tostring(encode_err))
  local decoded, decode_err = Protocol.decode(encoded)
  assert(decode_err == nil, tostring(decode_err))
  return decoded
end

function Helpers.distance_between(first, second)
  local dx = first.x_m - second.x_m
  local dy = first.y_m - second.y_m
  return math.sqrt(dx * dx + dy * dy)
end

function Helpers.steer_to(sim, account_id, target_x_m, target_y_m, tick, seq)
  local snake = Helpers.find_snake(sim:snapshot(), account_id)
  assert(snake ~= nil, "转向目标蛇不存在: " .. tostring(account_id))
  local dx = target_x_m - snake.x_m
  local dy = target_y_m - snake.y_m
  local length = math.sqrt(dx * dx + dy * dy)
  if length <= 1e-9 then
    return
  end
  local ok, err = sim:submit(
    account_id,
    Helpers.direction_message(seq or (1000 + tick), dx / length, dy / length),
    tick
  )
  assert(ok == true, "提交转向失败: " .. tostring(err))
end

return Helpers
