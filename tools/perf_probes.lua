-- SE 实机性能双端一次性探针源码生成：产物经 editor-cli exec 在对应 VM 同步求值。
local M = {}

local MAX_SAMPLES = 16384

local SAFE_HELPERS = table.concat({
  "local function safe_disconnect(conn)",
  "  if conn == nil then return end",
  "  pcall(function() conn:Disconnect() end)",
  "end",
  "local function safe_dispose(handle)",
  "  if handle == nil then return end",
  "  pcall(function() handle:dispose() end)",
  "end",
}, "\n")

local CLEAR_RESIDUAL = table.concat({
  "local prev = _G.__se_snake100_perf_probe_v1",
  "if type(prev) == 'table' then",
  "  prev.done = true",
  "  safe_disconnect(prev.connection)",
  "  safe_dispose(prev.listener)",
  "end",
  "_G.__se_snake100_perf_probe_v1 = nil",
}, "\n")

local CLEAR_KEEPALIVE = table.concat({
  "do",
  "  local prev_keepalive = _G.__se_snake100_perf_keepalive_v1",
  "  if type(prev_keepalive) == 'table' then",
  "    prev_keepalive.done = true",
  "    safe_disconnect(prev_keepalive.connection)",
  "  end",
  "  _G.__se_snake100_perf_keepalive_v1 = nil",
  "end",
}, "\n")

-- 采样期间通过公开输入接口沿以场心为圆心的轨道绕行，避免本地蛇在窗口内撞墙阵亡。
local KEEPALIVE_FN = table.concat({
  "local KEEPALIVE_INTERVAL_S = 0.1",
  "local KEEPALIVE_RADIUS_M = 30",
  "local function keepalive_step(Bootstrap)",
  "  local input = Bootstrap.input()",
  "  if input == nil or type(input.set_direction) ~= 'function' then return end",
  "  local view = Bootstrap.view()",
  "  if type(view) ~= 'table' then return end",
  "  local eid = view.local_entity_id",
  "  local snakes = view.snakes",
  "  local local_snake = nil",
  "  if eid ~= nil and type(snakes) == 'table' then",
  "    for i = 1, #snakes do",
  "      local s = snakes[i]",
  "      if type(s) == 'table' and s.entity_id == eid then local_snake = s; break end",
  "    end",
  "  end",
  "  if local_snake == nil then return end",
  "  local x, y = local_snake.x_m, local_snake.y_m",
  "  if type(x) ~= 'number' or type(y) ~= 'number' then return end",
  "  local d = (x * x + y * y) ^ 0.5",
  "  local tx, ty",
  "  if d < 0.001 then",
  "    local heading = local_snake.heading_rad",
  "    if type(heading) ~= 'number' then heading = 0 end",
  "    tx, ty = math.cos(heading), math.sin(heading)",
  "  else",
  "    local rx, ry = x / d, y / d",
  "    local err = (KEEPALIVE_RADIUS_M - d) * 0.1",
  "    tx, ty = -ry + rx * err, rx + ry * err",
  "    local len = (tx * tx + ty * ty) ^ 0.5",
  "    if len < 1e-6 then return end",
  "    tx, ty = tx / len, ty / len",
  "  end",
  "  input:set_direction(tx, ty)",
  "end",
}, "\n")

local function is_finite_number(value)
  return type(value) == "number" and value == value
    and value ~= math.huge and value ~= -math.huge
end

local function number_literal(value, label)
  if not is_finite_number(value) then
    error(label .. " 必须是有限数值", 3)
  end
  return string.format("%.17g", value)
end

local function token_literal(token)
  if type(token) == "string" then
    return string.format("%q", token)
  end
  if is_finite_number(token) then
    return string.format("%.17g", token)
  end
  error("token 必须是字符串或有限数值", 3)
end

local function check_platform(platform)
  if platform ~= "server" and platform ~= "client" then
    error("platform 仅支持 server 或 client", 3)
  end
end

local function build_server_start(token_lit, window_lit)
  return table.concat({
    SAFE_HELPERS,
    CLEAR_RESIDUAL,
    "local Players = game:GetService('Players')",
    "local RunService = game:GetService('RunService')",
    "local state = {",
    "  token = " .. token_lit .. ",",
    "  platform = 'server',",
    "  window_s = " .. window_lit .. ",",
    "  samples = {},",
    "  n = 0,",
    "  elapsed_s = 0,",
    "  invalid_count = 0,",
    "  overflow = false,",
    "  probe_error = nil,",
    "  disconnected = false,",
    "  done = false,",
    "  mid_done = false,",
    "  connection = nil,",
    "  listener = nil,",
    "  work = { player_start = 0, player_mid = 0, player_end = 0 },",
    "}",
    "local function read_player_count()",
    "  local list = Players:GetPlayers()",
    "  if type(list) ~= 'table' then return 0 end",
    "  local count = 0",
    "  for _ in pairs(list) do count = count + 1 end",
    "  return count",
    "end",
    "local function disconnect_now()",
    "  state.done = true",
    "  state.disconnected = true",
    "  safe_disconnect(state.connection)",
    "end",
    "local function observe(dt)",
    "  if state.done then return end",
    "  if type(dt) ~= 'number' or dt ~= dt or dt == math.huge or dt == -math.huge or dt <= 0 then",
    "    state.invalid_count = state.invalid_count + 1",
    "    return",
    "  end",
    "  if state.n >= " .. tostring(MAX_SAMPLES) .. " then",
    "    state.overflow = true",
    "    disconnect_now()",
    "    return",
    "  end",
    "  state.n = state.n + 1",
    "  state.samples[state.n] = dt * 1000",
    "  state.elapsed_s = state.elapsed_s + dt",
    "  if state.n == 1 then",
    "    local pc_start = read_player_count()",
    "    state.work.player_start = pc_start",
    "    state.work.player_end = pc_start",
    "  end",
    "  if not state.mid_done and state.elapsed_s >= state.window_s * 0.5 then",
    "    local pc_mid = read_player_count()",
    "    state.work.player_mid = pc_mid",
    "    state.mid_done = true",
    "  end",
    "  if state.elapsed_s >= state.window_s then",
    "    disconnect_now()",
    "  end",
    "end",
    "local function on_frame(dt)",
    "  local ok, err = pcall(observe, dt)",
    "  if not ok and state.probe_error == nil then",
    "    state.probe_error = tostring(err)",
    "  end",
    "end",
    "_G.__se_snake100_perf_probe_v1 = state",
    "state.connection = RunService.Heartbeat:Connect(on_frame)",
    "print('[SNAKE_PERF_V1] BEGIN ' .. tostring(state.token))",
    "return { ok = true, token = state.token }",
  }, "\n")
end

local function build_client_start(token_lit, window_lit)
  return table.concat({
    SAFE_HELPERS,
    CLEAR_RESIDUAL,
    CLEAR_KEEPALIVE,
    "local Bootstrap = require('client.gate.api').Bootstrap",
    "local RunService = game:GetService('RunService')",
    KEEPALIVE_FN,
    "local work = {",
    "  tick_start = 0, tick_mid = 0, tick_end = 0,",
    "  render_start = 0, render_mid = 0, render_end = 0,",
    "  tick_first_half_advances = 0, tick_second_half_advances = 0,",
    "  render_first_half_advances = 0, render_second_half_advances = 0,",
    "  interpolation_count = 0,",
    "  snapshot_count = 0,",
    "  max_snakes = 0, max_npcs = 0, max_pickups = 0,",
    "  local_present = false, local_seen_count = 0, local_observation_count = 0, local_missing_count = 0,",
    "  keepalive_calls = 0,",
    "  move_distance = 0,",
    "}",
    "local state = {",
    "  token = " .. token_lit .. ",",
    "  platform = 'client',",
    "  window_s = " .. window_lit .. ",",
    "  samples = {},",
    "  n = 0,",
    "  elapsed_s = 0,",
    "  frame_index = 0,",
    "  keepalive_elapsed = 0,",
    "  invalid_count = 0,",
    "  overflow = false,",
    "  probe_error = nil,",
    "  disconnected = false,",
    "  done = false,",
    "  start_done = false,",
    "  mid_done = false,",
    "  has_prev_tick = false,",
    "  prev_tick = 0,",
    "  prev_render = 0,",
    "  has_prev_pos = false,",
    "  prev_x = 0,",
    "  prev_y = 0,",
    "  connection = nil,",
    "  listener = nil,",
    "  work = work,",
    "}",
    "local function disconnect_now()",
    "  state.done = true",
    "  state.disconnected = true",
    "  safe_disconnect(state.connection)",
    "end",
    "local function observe_view()",
    "  local view = Bootstrap.view()",
    "  work.local_observation_count = work.local_observation_count + 1",
    "  if type(view) ~= 'table' then",
    "    work.local_present = false",
    "    work.local_missing_count = work.local_missing_count + 1",
    "    state.has_prev_pos = false",
    "    return",
    "  end",
    "  local lt = type(view.latest_tick) == 'number' and view.latest_tick or 0",
    "  local rt = type(view.render_tick) == 'number' and view.render_tick or 0",
    "  local snakes = view.snakes",
    "  local snake_count = type(snakes) == 'table' and #snakes or 0",
    "  local npc_count = 0",
    "  local eid = view.local_entity_id",
    "  local local_snake = nil",
    "  for i = 1, snake_count do",
    "    local s = snakes[i]",
    "    if type(s) == 'table' then",
    "      if s.kind == 'npc' then npc_count = npc_count + 1 end",
    "      if eid ~= nil and s.entity_id == eid then local_snake = s end",
    "    end",
    "  end",
    "  local pickup_count = type(view.pickups) == 'table' and #view.pickups or 0",
    "  if snake_count > work.max_snakes then work.max_snakes = snake_count end",
    "  if npc_count > work.max_npcs then work.max_npcs = npc_count end",
    "  if pickup_count > work.max_pickups then work.max_pickups = pickup_count end",
    "  if local_snake ~= nil then",
    "    work.local_present = true",
    "    work.local_seen_count = work.local_seen_count + 1",
    "    local sx = local_snake.x_m",
    "    local sy = local_snake.y_m",
    "    if type(sx) == 'number' and type(sy) == 'number' then",
    "      if state.has_prev_pos then",
    "        local dx = sx - state.prev_x",
    "        local dy = sy - state.prev_y",
    "        work.move_distance = work.move_distance + (dx * dx + dy * dy) ^ 0.5",
    "      end",
    "      state.prev_x = sx",
    "      state.prev_y = sy",
    "      state.has_prev_pos = true",
    "    end",
    "  else",
    "    work.local_present = false",
    "    work.local_missing_count = work.local_missing_count + 1",
    "    state.has_prev_pos = false",
    "  end",
    "  if state.has_prev_tick then",
    "    local tick_adv = lt > state.prev_tick",
    "    local render_adv = rt > state.prev_render",
    "    local first_half = state.elapsed_s < state.window_s * 0.5",
    "    if tick_adv then",
    "      if first_half then",
    "        work.tick_first_half_advances = work.tick_first_half_advances + 1",
    "      else",
    "        work.tick_second_half_advances = work.tick_second_half_advances + 1",
    "      end",
    "    end",
    "    if render_adv then",
    "      if first_half then",
    "        work.render_first_half_advances = work.render_first_half_advances + 1",
    "      else",
    "        work.render_second_half_advances = work.render_second_half_advances + 1",
    "      end",
    "    end",
    "    if lt == state.prev_tick and render_adv then",
    "      work.interpolation_count = work.interpolation_count + 1",
    "    end",
    "  end",
    "  state.has_prev_tick = true",
    "  state.prev_tick = lt",
    "  state.prev_render = rt",
    "  if not state.start_done then",
    "    work.tick_start = lt",
    "    work.render_start = rt",
    "    state.start_done = true",
    "  end",
    "  if not state.mid_done and state.elapsed_s >= state.window_s * 0.5 then",
    "    work.tick_mid = lt",
    "    work.render_mid = rt",
    "    state.mid_done = true",
    "  end",
    "  work.tick_end = lt",
    "  work.render_end = rt",
    "end",
    "local function observe(dt)",
    "  if state.done then return end",
    "  state.frame_index = state.frame_index + 1",
    "  if type(dt) ~= 'number' or dt ~= dt or dt == math.huge or dt == -math.huge or dt <= 0 then",
    "    state.invalid_count = state.invalid_count + 1",
    "    return",
    "  end",
    "  if state.n >= " .. tostring(MAX_SAMPLES) .. " then",
    "    state.overflow = true",
    "    disconnect_now()",
    "    return",
    "  end",
    "  state.n = state.n + 1",
    "  state.samples[state.n] = dt * 1000",
    "  state.elapsed_s = state.elapsed_s + dt",
    "  state.keepalive_elapsed = state.keepalive_elapsed + dt",
    "  if state.keepalive_elapsed >= KEEPALIVE_INTERVAL_S then",
    "    state.keepalive_elapsed = 0",
    "    work.keepalive_calls = work.keepalive_calls + 1",
    "    pcall(keepalive_step, Bootstrap)",
    "  end",
    "  if (state.frame_index - 1) % 15 == 0 then",
    "    observe_view()",
    "  end",
    "  if state.elapsed_s >= state.window_s then",
    "    disconnect_now()",
    "  end",
    "end",
    "local function on_frame(dt)",
    "  local ok, err = pcall(observe, dt)",
    "  if not ok and state.probe_error == nil then",
    "    state.probe_error = tostring(err)",
    "  end",
    "end",
    "local function on_message(msg)",
    "  if state.done or type(msg) ~= 'table' then return end",
    "  if msg.channel == 'snake:snapshot' or msg.type == 'snapshot' then",
    "    work.snapshot_count = work.snapshot_count + 1",
    "  end",
    "end",
    "_G.__se_snake100_perf_probe_v1 = state",
    "state.connection = RunService.FrameUpdate:Connect(on_frame)",
    "state.listener = Bootstrap.on_message(on_message)",
    "print('[SNAKE_PERF_V1] BEGIN ' .. tostring(state.token))",
    "return { ok = true, token = state.token }",
  }, "\n")
end

local function build_stop(platform, token_lit)
  local lines = {
    SAFE_HELPERS,
    "local token = " .. token_lit,
    "local state = _G.__se_snake100_perf_probe_v1",
  }
  if platform == "server" then
    lines[#lines + 1] = "local function read_end_players()"
    lines[#lines + 1] = "  local list = game:GetService('Players'):GetPlayers()"
    lines[#lines + 1] = "  if type(list) ~= 'table' then return 0 end"
    lines[#lines + 1] = "  local count = 0"
    lines[#lines + 1] = "  for _ in pairs(list) do count = count + 1 end"
    lines[#lines + 1] = "  return count"
    lines[#lines + 1] = "end"
  else
    lines[#lines + 1] = "local Bootstrap = require('client.gate.api').Bootstrap"
    lines[#lines + 1] = "local function read_end_view()"
    lines[#lines + 1] = "  local view = Bootstrap.view()"
    lines[#lines + 1] = "  if type(view) ~= 'table' then return nil, nil end"
    lines[#lines + 1] = "  local lt = type(view.latest_tick) == 'number' and view.latest_tick or nil"
    lines[#lines + 1] = "  local rt = type(view.render_tick) == 'number' and view.render_tick or nil"
    lines[#lines + 1] = "  return lt, rt"
    lines[#lines + 1] = "end"
  end
  lines[#lines + 1] = "local result = nil"
  lines[#lines + 1] = "if type(state) == 'table' and state.token == token then"
  lines[#lines + 1] = "  state.done = true"
  lines[#lines + 1] = "  safe_disconnect(state.connection)"
  lines[#lines + 1] = "  state.connection = nil"
  lines[#lines + 1] = "  safe_dispose(state.listener)"
  lines[#lines + 1] = "  state.listener = nil"
  lines[#lines + 1] = "  state.disconnected = true"
  lines[#lines + 1] = CLEAR_KEEPALIVE
  if platform == "server" then
    lines[#lines + 1] = "  local ok, pc = pcall(read_end_players)"
    lines[#lines + 1] = "  if ok and type(state.work) == 'table' then"
    lines[#lines + 1] = "    state.work.player_end = pc"
    lines[#lines + 1] = "    if not state.mid_done then state.work.player_mid = pc end"
    lines[#lines + 1] = "  elseif not ok and state.probe_error == nil then"
    lines[#lines + 1] = "    state.probe_error = tostring(pc)"
    lines[#lines + 1] = "  end"
  else
    lines[#lines + 1] = "  local ok, lt, rt = pcall(read_end_view)"
    lines[#lines + 1] = "  if ok and type(state.work) == 'table' then"
    lines[#lines + 1] = "    if lt ~= nil then state.work.tick_end = lt end"
    lines[#lines + 1] = "    if rt ~= nil then state.work.render_end = rt end"
    lines[#lines + 1] = "    if not state.mid_done then"
    lines[#lines + 1] = "      state.work.tick_mid = state.work.tick_end"
    lines[#lines + 1] = "      state.work.render_mid = state.work.render_end"
    lines[#lines + 1] = "    end"
    lines[#lines + 1] = "  elseif not ok and state.probe_error == nil then"
    lines[#lines + 1] = "    state.probe_error = tostring(lt)"
    lines[#lines + 1] = "  end"
  end
  local tail = {
    "  _G.__se_snake100_perf_probe_v1 = nil",
    "  result = {",
    "    token = state.token,",
    "    samples = state.samples or {},",
    "    elapsed_s = state.elapsed_s or 0,",
    "    work = state.work or {},",
    "    invalid_count = state.invalid_count or 0,",
    "    overflow = state.overflow == true,",
    "    probe_error = state.probe_error,",
    "    disconnected = state.disconnected == true,",
    "  }",
    "else",
    "  if state == nil then",
    "    result = {",
    "      token = token,",
    "      samples = {},",
    "      elapsed_s = 0,",
    "      work = {},",
    "      invalid_count = 0,",
    "      overflow = false,",
    "      probe_error = nil,",
    "      disconnected = true,",
    "    }",
    "  else",
    "    result = {",
    "      token = token,",
    "      samples = {},",
    "      elapsed_s = 0,",
    "      work = {},",
    "      invalid_count = 0,",
    "      overflow = false,",
    "      probe_error = 'token_mismatch',",
    "      disconnected = false,",
    "      token_mismatch = true,",
    "    }",
    "  end",
    "end",
    "if type(state) ~= 'table' or state.token == token then",
    "  print('[SNAKE_PERF_V1] END ' .. tostring(token))",
    "end",
    "return result",
  }
  for _, line in ipairs(tail) do
    lines[#lines + 1] = line
  end
  return table.concat(lines, "\n")
end

function M.prepare_client_code(seed_color)
  local color_lit = number_literal(seed_color, "seed_color")
  return table.concat({
    SAFE_HELPERS,
    "local Bootstrap = require('client.gate.api').Bootstrap",
    "local input = Bootstrap.input()",
    "if input == nil then return 'no_input' end",
    "local ok, err = input:select_color(" .. color_lit .. ")",
    "if ok ~= true then return tostring(err or 'rejected') end",
    CLEAR_KEEPALIVE,
    "local RunService = game:GetService('RunService')",
    "if RunService == nil or RunService.FrameUpdate == nil or RunService.FrameUpdate.Connect == nil then return true end",
    KEEPALIVE_FN,
    "local keepalive = { elapsed = 0, done = false, connection = nil }",
    "keepalive.connection = RunService.FrameUpdate:Connect(function(dt)",
    "  if keepalive.done then return end",
    "  if type(dt) ~= 'number' or dt ~= dt or dt <= 0 then return end",
    "  keepalive.elapsed = keepalive.elapsed + dt",
    "  if keepalive.elapsed < KEEPALIVE_INTERVAL_S then return end",
    "  keepalive.elapsed = 0",
    "  pcall(keepalive_step, Bootstrap)",
    "end)",
    "_G.__se_snake100_perf_keepalive_v1 = keepalive",
    "return true",
  }, "\n")
end

function M.start_code(platform, token, window_s)
  check_platform(platform)
  local token_lit = token_literal(token)
  local window_lit = number_literal(window_s, "window_s")
  if window_s <= 0 then
    error("window_s 必须为正数", 2)
  end
  if platform == "server" then
    return build_server_start(token_lit, window_lit)
  end
  return build_client_start(token_lit, window_lit)
end

function M.stop_code(platform, token)
  check_platform(platform)
  return build_stop(platform, token_literal(token))
end

function M.cleanup_code(platform, token)
  check_platform(platform)
  local token_lit = token_literal(token)
  return table.concat({
    SAFE_HELPERS,
    "local token = " .. token_lit,
    "local state = _G.__se_snake100_perf_probe_v1",
    "if type(state) == 'table' and state.token == token then",
    "  state.done = true",
    "  safe_disconnect(state.connection)",
    "  safe_dispose(state.listener)",
    "  _G.__se_snake100_perf_probe_v1 = nil",
    "end",
    CLEAR_KEEPALIVE,
    "return true",
  }, "\n")
end

return M
