-- 竞技场单测共享夹具：仅依赖公开 rules/messages 与 FakeRng，严禁引入 server/client。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local FakeRng = require("tests.support.fake_rng")

local Config, Formulas, DevConfig = Kernel.Config, Kernel.Formulas, Kernel.DevConfig
local KINDS, MSG_TYPES, TWO_PI = Protocol.PICKUP_KINDS, Protocol.MESSAGE_TYPES, math.pi * 2

local TICK_RATE = Config.TICK_RATE
local HALF_W, HALF_H = Config.ARENA.WIDTH_M / 2, Config.ARENA.HEIGHT_M / 2
local SPAWN_M, NAT_M = Config.SPAWN.BOUNDARY_MARGIN_M, Config.NATURAL_SPAWN_POOL.BOUNDARY_MARGIN_M
local SPAWN_TICK, FOOD1_ROLL = 1, 1
local NAT_INTERVAL = assert(math.tointeger(TICK_RATE / Config.NATURAL_SPAWN_POOL.RATE_PER_S))
local BASE_STEP_M = Formulas.effectiveSpeedMps(0, 0, false, false, false) / TICK_RATE
local PROTECTION_TICKS = assert(math.tointeger(Config.SPAWN.PROTECTION_S * TICK_RATE))
local NIL, NEAR_TAG = {}, {}

-- 与 server/arena/pickups.lua 一致的自然刷新权重顺序，动态推导各类起始 roll。
local ROLLS, ROLL_BY_KIND = {}, {}
do
  local weights, acc = Config.NATURAL_SPAWN_POOL.WEIGHTS, 0
  for _, key in ipairs({
    "FOOD1", "FOOD3", "FOOD5", "SPEED_PICKUP", "SIZE_PICKUP", "MAGNET_PICKUP", "INK_BOMB", "FIRE_RING",
    "MUD_SWAMP", "AUTO_TURRET", "SCALPEL", "GOLDEN_BELL", "VACUUM", "SPEED_BOOTS", "GIANTIZE", "DISGUISE_MINE",
  }) do
    local kind = KINDS[key]
    local w = assert(math.tointeger(weights[kind]), "缺少权重: " .. tostring(kind))
    ROLLS[key], ROLL_BY_KIND[kind], acc = acc + 1, acc + 1, acc + w
  end
end

local H = {
  EPSILON = 1e-9, SPAWN_TICK = SPAWN_TICK, TICK_RATE = TICK_RATE,
  NATURAL_SPAWN_INTERVAL_TICKS = NAT_INTERVAL, BASE_STEP_M = BASE_STEP_M,
  SPAWN_PROTECTION_TICKS = PROTECTION_TICKS, FOOD1_ROLL = FOOD1_ROLL, NIL = NIL, ROLLS = ROLLS,
}

local function shallow_copy(src, base)
  local out = base or {}
  if type(src) == "table" then
    for k, v in pairs(src) do out[k] = v end
  end
  return out
end

local function make_unit(lo, hi)
  return function(v) return (v - lo) / (hi - lo) end
end

local function make_copy(tpl)
  return function() return shallow_copy(tpl) end
end

local function make_finder(list_key, field)
  return function(snapshot, value)
    local list = snapshot[list_key]
    if list == nil then return nil end
    for i = 1, #list do
      if list[i][field] == value then return list[i] end
    end
    return nil
  end
end

local function make_filter(list_key, field, fixed_value)
  return function(source, value)
    local list, target, matched = source, value, {}
    if list_key ~= nil then list = source[list_key] end
    if fixed_value ~= nil then target = fixed_value end
    for i = 1, #list do
      if list[i][field] == target then matched[#matched + 1] = list[i] end
    end
    return matched
  end
end

local function make_msg(msg_type, keys, defaults)
  return function(seq, ...)
    local fields = {}
    for i = 1, #keys do
      local v = select(i, ...)
      if v == nil and defaults ~= nil then v = defaults[keys[i]] end
      fields[keys[i]] = v
    end
    return Protocol.new_message(msg_type, seq, fields)
  end
end

local function round_trip_message(msg_type, seq, fields)
  local wire, e1 = Protocol.encode(Protocol.new_message(msg_type, seq or 1, fields))
  local msg, e2 = Protocol.decode(assert(wire, tostring(e1)))
  return assert(msg, tostring(e2))
end

H.unit_for_heading = make_unit(-math.pi, math.pi)
H.unit_for_spawn_x = make_unit(-HALF_W + SPAWN_M, HALF_W - SPAWN_M)
H.unit_for_spawn_y = make_unit(-HALF_H + SPAWN_M, HALF_H - SPAWN_M)
H.unit_for_natural_x = make_unit(-HALF_W + NAT_M, HALF_W - NAT_M)
H.unit_for_natural_y = make_unit(-HALF_H + NAT_M, HALF_H - NAT_M)

H.find_snake = make_finder("snakes", "account_id")
H.find_snake_by_id = make_finder("snakes", "entity_id")
H.find_pickup = make_finder("pickups", "entity_id")
H.find_placed = make_finder("placed", "entity_id")

H.pickups_in_pool = make_filter("pickups", "pool")
H.drops_in_snapshot = make_filter("pickups", "pool", Protocol.PICKUP_POOLS.DROP)
H.events_of_type = make_filter(nil, "event_type")

H.enter_message = make_msg(MSG_TYPES.ENTER_ROOM, { "request_id" })
H.select_color_message = make_msg(MSG_TYPES.SELECT_COLOR, { "request_id", "color_index" })
H.cast_skill_message = make_msg(MSG_TYPES.CAST_SKILL, { "request_id", "skill" })
H.direction_message = make_msg(MSG_TYPES.DIRECTION_INPUT, { "direction_x", "direction_y" })
H.choose_revive_message = make_msg(
  MSG_TYPES.CHOOSE_REVIVE, { "request_id", "mode" }, { mode = Protocol.REVIVE_MODES.FREE }
)

H.food5_pickup = make_copy({
  entity_id = 94, pickup_kind = KINDS.FOOD5, x_m = 6, y_m = 7, pool = Protocol.PICKUP_POOLS.NATURAL,
})
H.disguise_mine = make_copy({
  entity_id = 95, kind = Protocol.PLACED_KINDS.DISGUISE_MINE, owner_id = 7, color_index = 8,
  x_m = 6, y_m = 7, radius_m = 0, remaining_ticks = 1800, activation_ticks = 0, disguise_as = KINDS.FOOD5,
})

function H.gm_message(seq, rid, action, fields)
  return Protocol.new_message(MSG_TYPES.GM_COMMAND, seq, shallow_copy(fields, { request_id = rid, action = action }))
end

function H.boundary_dist(p) return math.min(p.x_m + HALF_W, HALF_W - p.x_m, p.y_m + HALF_H, HALF_H - p.y_m) end

function H.snake_position_after_moves(s, moves)
  local step = BASE_STEP_M * moves
  return s.x_m + math.cos(s.heading_rad) * step, s.y_m + math.sin(s.heading_rad) * step
end

function H.position_at_tick(s, tick) return H.snake_position_after_moves(s, math.max(0, tick - SPAWN_TICK)) end

function H.spawn_for_pickup_position(acc, x, y, rad, t) return H.spawn_for_position_at(acc, x, y, rad, t + 1) end

function H.round_trip_events(ev, seq) return round_trip_message(MSG_TYPES.EVENT, seq, { events = ev }).events end

function H.round_trip_snapshot(s, seq)
  return round_trip_message(MSG_TYPES.SNAPSHOT, seq, {
    tick = s.tick, snakes = s.snakes, pickups = s.pickups, placed = s.placed,
    projectiles = s.projectiles, effects = s.effects, local_player = s.local_player,
  })
end

function H.near(val, tol) return { [NEAR_TAG] = true, value = val, tol = tol or H.EPSILON } end

function H.submit_cast(sim, acc, seq, skill, tick, rid)
  return sim:submit(acc, H.cast_skill_message(seq, rid or (acc .. ":cast:" .. tostring(seq)), skill), tick)
end

function H.spawn_at_wall(sim, acc, color) H.spawn_all(sim, { { account_id = acc, color_index = color or 5 } }) end

function H.roll_for_pickup(k) return assert(ROLL_BY_KIND[k] or ROLLS[k], "未知自然刷新种类: " .. tostring(k)) end

function H.clamp(v, lo, hi) return math.max(lo, math.min(hi, v)) end

function H.normalize_angle(rad)
  local n = rad % TWO_PI
  if n > math.pi then return n - TWO_PI end
  return n
end

function H.spawn_for_position_at(acc, x_m, y_m, rad, tick)
  local d = BASE_STEP_M * (tick - SPAWN_TICK)
  return { account_id = acc, heading_rad = rad, x_m = x_m - math.cos(rad) * d, y_m = y_m - math.sin(rad) * d }
end

-- 支持按自然刷新序号映射（{ [idx] = { roll, x_m, y_m } }）或数组。
function H.build_rng(spawns, natural_pickups, options)
  local unit_values, int_values = {}, {}
  for i = 1, #spawns do
    local s, base = spawns[i], (i - 1) * 3
    unit_values[base + 1], unit_values[base + 2], unit_values[base + 3] =
      H.unit_for_heading(s.heading_rad), H.unit_for_spawn_x(s.x_m), H.unit_for_spawn_y(s.y_m)
  end
  for idx, p in pairs(natural_pickups or {}) do
    int_values[idx] = p.roll or FOOD1_ROLL
    local x_m, y_m = p.x_m, p.y_m
    if p.at_spawn ~= nil then x_m, y_m = H.snake_position_after_moves(p.at_spawn, idx * NAT_INTERVAL - 1) end
    local base = #spawns * 3 + (idx - 1) * 2
    unit_values[base + 1], unit_values[base + 2] = H.unit_for_natural_x(x_m), H.unit_for_natural_y(y_m)
  end
  local unit_default = 0.99
  if options ~= nil and options.unit_default ~= nil then unit_default = options.unit_default end
  return FakeRng.new({
    int_values = int_values, int_default = options and options.int_default or FOOD1_ROLL,
    unit_values = unit_values, unit_default = unit_default,
  })
end

-- 通过生产账号上下文接缝注入永久等级，并提交进房与选色指令。
function H.submit_spawns(sim, accounts_or_spawns, permanent_levels, spawn_tick)
  local target_tick = spawn_tick or SPAWN_TICK
  for i = 1, #accounts_or_spawns do
    local entry, is_tbl = accounts_or_spawns[i], type(accounts_or_spawns[i]) == "table"
    local acc = is_tbl and entry.account_id or entry
    local color = (is_tbl and entry.color_index) or ((i - 1) % 12) + 1
    if permanent_levels ~= nil and permanent_levels[acc] ~= nil then
      assert(sim:set_account_context(acc, { permanent_levels = permanent_levels[acc] }))
    end
    assert(sim:submit(acc, H.enter_message(1, acc .. ":enter"), target_tick))
    assert(sim:submit(acc, H.select_color_message(2, acc .. ":color", color), target_tick))
  end
end

function H.step_many(sim, count)
  local tick = sim:snapshot().tick
  for _ = 1, count do tick = sim:step() end
  return tick
end

function H.step_to(sim, target_tick) return H.step_many(sim, math.max(0, target_tick - sim:snapshot().tick)) end

function H.spawn_all(sim, spawns, permanent_levels, spawn_tick)
  local target_tick = spawn_tick or SPAWN_TICK
  H.submit_spawns(sim, spawns, permanent_levels, target_tick)
  assert.are.equal(target_tick, H.step_to(sim, target_tick))
  sim:drain_events()
  local snap = sim:snapshot()
  assert.are.equal(#spawns, #snap.snakes)
  return snap
end

-- 技能布场夹具：由调用方传入 sim_ctor，完成出生、拾取指定技能与可选施放。
function H.stage_skill_cast(sim_ctor, opts)
  local spawns, caster = {}, nil
  for i = 1, #assert(opts.spawns, "stage_skill_cast 需要 spawns") do
    local c = shallow_copy(opts.spawns[i])
    c.account_id = c.account_id or (opts.accounts and opts.accounts[i]) or ("acc-" .. tostring(i))
    spawns[i] = c
    if c.account_id == opts.caster_account then caster = c end
  end
  caster = caster or spawns[1]
  local acc, nat_idx = caster.account_id, opts.natural_index or 1
  local pickup_tick, pickups = nat_idx * NAT_INTERVAL + 1, shallow_copy(opts.pickups)
  if pickups[nat_idx] == nil then
    local px, py = H.snake_position_after_moves(caster, nat_idx * NAT_INTERVAL)
    pickups[nat_idx] = { roll = opts.roll or H.roll_for_pickup(opts.skill), x_m = px, y_m = py }
  end
  local sim = sim_ctor(shallow_copy(opts.sim_options, { rng = H.build_rng(spawns, pickups, opts.rng_options) }))
  H.spawn_all(sim, spawns, opts.permanent_levels, opts.spawn_tick)
  H.step_to(sim, pickup_tick)
  local holding = assert(H.find_snake(sim:snapshot(), acc), "施放者拾取拍应存活: " .. tostring(acc))
  assert.are.equal(opts.skill, holding.held_skill)
  sim:drain_events()
  local cast_tick, events = opts.cast_tick or (pickup_tick + 1), {}
  if opts.cast ~= false then
    assert.is_true(H.submit_cast(sim, acc, 3, opts.skill, cast_tick))
    assert.are.equal(cast_tick, H.step_to(sim, cast_tick))
    events = sim:drain_events()
  end
  return sim, {
    cast_tick = cast_tick, pickup_tick = pickup_tick, holding = holding, snapshot = sim:snapshot(), events = events,
  }
end

function H.wall_spawn_rng(extra_units, ints)
  local units = { 0.5, 1.0, 0.5 }
  for i = 1, extra_units and #extra_units or 0 do units[#units + 1] = extra_units[i] end
  return FakeRng.new({ unit_values = units, unit_default = 0.0, int_values = ints or {}, int_default = FOOD1_ROLL })
end

function H.step_until_revive(sim, account_id, max_ticks)
  local limit = max_ticks
  if limit == nil then
    local lp = sim:snapshot(account_id).local_player
    limit = assert(lp and lp.revive, "目标账号未处于复活等待态: " .. tostring(account_id)).remaining_ticks
  end
  for _ = 1, limit do
    local tick, snap = sim:step(), sim:snapshot(account_id)
    if snap.local_player ~= nil and snap.local_player.revive == nil then return tick end
  end
  assert(false, "超过最大步数仍未完成复活: " .. tostring(account_id))
end

function H.with_gm_enabled(fn)
  local previous = DevConfig.GM_ENABLED
  DevConfig.GM_ENABLED = true
  local results = table.pack(xpcall(fn, debug.traceback))
  DevConfig.GM_ENABLED = previous
  if not results[1] then error(results[2], 0) end
  return table.unpack(results, 2, results.n)
end

local REQ_ID_TYPES = {
  [MSG_TYPES.ENTER_ROOM] = true, [MSG_TYPES.SELECT_COLOR] = true, [MSG_TYPES.CAST_SKILL] = true,
  [MSG_TYPES.CHOOSE_REVIVE] = true, [MSG_TYPES.PURCHASE_REQUEST] = true, [MSG_TYPES.GM_COMMAND] = true,
}

local Driver = {}
Driver.__index = Driver

function Driver:send(acc, msg_type, payload, tick, privileged)
  local seq = (self.seqs[acc] or 0) + 1
  self.seqs[acc] = seq
  local body = shallow_copy(payload)
  if REQ_ID_TYPES[msg_type] and body.request_id == nil then body.request_id = string.format("%s:r:%d", acc, seq) end
  local fn = privileged and self.sim.submit_gm or self.sim.submit
  local ok, err = fn(self.sim, acc, Protocol.new_message(msg_type, seq, body), tick or (self.tick + 1))
  assert.is_true(ok, tostring(err))
  return seq
end

function Driver:spawn(acc, color, tick)
  self:send(acc, MSG_TYPES.ENTER_ROOM, {}, tick, false)
  self:send(acc, MSG_TYPES.SELECT_COLOR, { color_index = color or 1 }, tick, false)
end

function Driver:dir(acc, dx, dy, tick)
  local len = math.sqrt(dx * dx + dy * dy)
  dx, dy = len < 1e-12 and 1 or (dx / len), len < 1e-12 and 0 or (dy / len)
  self:send(acc, MSG_TYPES.DIRECTION_INPUT, { direction_x = dx, direction_y = dy }, tick, false)
end

function Driver:cast(acc, skill, tick) self:send(acc, MSG_TYPES.CAST_SKILL, { skill = skill }, tick, false) end

function Driver:gm(acc, act, f, t) self:send(acc, MSG_TYPES.GM_COMMAND, shallow_copy(f, { action = act }), t, true) end

function Driver:step()
  self.tick = self.sim:step()
  return self.tick
end

function Driver:push_spawn(x_m, y_m, heading_rad)
  local r = assert(self.rng, "driver 缺少脚本 RNG")
  r:push_float(H.unit_for_heading(heading_rad))
  r:push_float(H.unit_for_spawn_x(x_m))
  r:push_float(H.unit_for_spawn_y(y_m))
end

function Driver:push_natural(x_m, y_m, roll)
  local r = assert(self.rng, "driver 缺少脚本 RNG")
  if roll ~= nil then r:push_int(roll) end
  r:push_float(H.unit_for_natural_x(x_m))
  r:push_float(H.unit_for_natural_y(y_m))
end

function H.new_driver(sim, rng, opts)
  return setmetatable({ sim = sim, rng = rng, seqs = {}, tick = sim:snapshot().tick, opts = opts or {} }, Driver)
end

function H.count_by_kind(list, field)
  local key_field, counts = field or "pickup_kind", {}
  for i = 1, #list do counts[list[i][key_field]] = (counts[list[i][key_field]] or 0) + 1 end
  return counts
end

function H.distance_between(a, b, c, d)
  if type(a) == "table" then return math.sqrt((a.x_m - b.x_m) ^ 2 + (a.y_m - b.y_m) ^ 2) end
  return math.sqrt((a - c) ^ 2 + (b - d) ^ 2)
end

function H.steer_to(sim, account_id, target_x_m, target_y_m, tick, seq)
  local snake = assert(H.find_snake(sim:snapshot(), account_id), "转向目标蛇不存在: " .. tostring(account_id))
  local dx, dy = target_x_m - snake.x_m, target_y_m - snake.y_m
  local len = math.sqrt(dx * dx + dy * dy)
  if len <= 1e-9 then return end
  local ok, err = sim:submit(account_id, H.direction_message(seq or (1000 + tick), dx / len, dy / len), tick)
  assert(ok == true, "提交转向失败: " .. tostring(err))
end

-- 结构体字段断言原语：兼容只读代理物化、禁空表防 nil==nil 空转、按排序键抛标准 failure。
function H.assert_fields(actual, expected, msg)
  local prefix, keys = msg ~= nil and (tostring(msg) .. " -> ") or "", {}
  assert(type(actual) == "table", prefix .. "actual 必须为 table，实际为 " .. type(actual))
  assert(type(expected) == "table", prefix .. "expected 必须为 table，实际为 " .. type(expected))
  for key in pairs(expected) do keys[#keys + 1] = key end
  assert(#keys > 0, prefix .. "expected 不能为空表（断言 nil 请用 Helpers.NIL）")
  table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
  for _, key in ipairs(keys) do
    local exp, act, label = expected[key], actual[key], prefix .. "字段 [" .. tostring(key) .. "]"
    if exp == NIL then
      assert.is_nil(act, label .. " 期望 nil，实际 " .. tostring(act))
    elseif type(exp) == "table" and exp[NEAR_TAG] == true then
      assert(type(act) == "number", label .. " 期望 number，实际 " .. type(act))
      assert.is_near(exp.value, act, exp.tol, label)
    elseif type(exp) == "table" then
      assert.are.same(exp, act, label)
    else
      assert.are.equal(exp, act, label)
    end
  end
end

local function try_write(tbl, key, value)
  return pcall(function() tbl[key] = value end)
end

local function assert_key_immutable(tbl, k, altered, msg, check_raw)
  local before, raw_before = tbl[k], rawget(tbl, k)
  try_write(tbl, k, altered)
  assert.are.equal(before, tbl[k], msg)
  if check_raw then assert.are.equal(raw_before, rawget(tbl, k), "state 原始槽位不得被污染") end
end

local function collect_pairs(tbl)
  local out, count = {}, 0
  for k, v in pairs(tbl) do out[k], count = v, count + 1 end
  return out, count
end

-- 只读代理 __pairs 契约断言：校验不泄漏底表、state 拒写无污染、迭代一致且原始键为空。
function H.assert_read_only_pairs(proxy)
  local iter, state, var = pairs(proxy)
  assert.is_function(iter)
  local probe_key = "__pairs_probe_key"
  assert.is_nil(proxy[probe_key], "代理不得预先存在探针键")
  local _, before_count = collect_pairs(proxy)
  if type(state) == "table" then
    local write_ok = try_write(state, probe_key, {})
    local wrote = state[probe_key] ~= nil or rawget(state, probe_key) ~= nil
    if wrote then try_write(state, probe_key, nil) end
    assert.is_true(not write_ok or not wrote, "pairs 的 state 不得允许写入生效或暴露底表")
  end
  local manual, manual_count = {}, 0
  local key, value = iter(state, var)
  while key ~= nil do
    assert.is_nil(manual[key], "pairs 遍历不得重复返回键")
    manual[key], manual_count, var = value, manual_count + 1, key
    key, value = iter(state, var)
  end
  assert.is_nil(iter(state, var), "pairs 迭代结束后不得重新从头遍历")
  for k in pairs(manual) do
    local altered = { probe = k }
    assert_key_immutable(proxy, k, altered, "已有键不得经代理赋值改写", false)
    if type(state) == "table" then assert_key_immutable(state, k, altered, "已有键不得经 state 赋值改写", true) end
  end
  local iterated, iterated_count = collect_pairs(proxy)
  assert.are.equal(before_count, iterated_count, "写入尝试不得改变枚举键数量")
  assert.are.equal(manual_count, iterated_count, "手工迭代与泛型迭代键数不一致")
  for k, item in pairs(manual) do assert.are.equal(item, iterated[k]) end
  for k, item in pairs(iterated) do assert.are.equal(manual[k], item, "手工迭代与泛型迭代键集合或值不一致") end
  for _, tbl in ipairs({ proxy, manual, iterated }) do assert.is_nil(tbl[probe_key], "state 写入不得污染结果") end
  assert.is_nil(next(proxy), "外部写入 pairs 返回值不得给代理添加原始键")
  return manual, manual_count
end

function H.make_snake(overrides)
  local snake = {
    entity_id = 1, kind = Protocol.ENTITY_KINDS.PLAYER, account_id = "acc-1", color_index = 1,
    x_m = 0, y_m = 0, heading_rad = 0, score = 10, segments = {}, leaving = false,
    attributes = { speed_tier = 0, size_tier = 0, magnet_tier = 0 },
    buffs = {
      speed_boots_ticks = 0, giantize_ticks = 0, vacuum_ticks = 0,
      golden_bell_ticks = 0, protection_ticks = 0, mud_slowed = false,
    },
  }
  for k, v in pairs(overrides or {}) do
    if (k == "attributes" or k == "buffs") and type(v) == "table" then
      shallow_copy(v, snake[k])
    elseif v == NIL then
      snake[k] = nil
    else
      snake[k] = v
    end
  end
  return snake
end

function H.make_snapshot(o)
  o = o or {}
  return Protocol.new_message(MSG_TYPES.SNAPSHOT, o.seq or 1, {
    tick = o.tick or 1, snakes = o.snakes or {}, pickups = o.pickups or {}, placed = o.placed or {},
    projectiles = o.projectiles or {}, effects = o.effects or {}, local_player = o.local_player,
  })
end

return H
