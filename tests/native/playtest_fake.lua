-- 实机编排离线测试共享的假 editor-cli 驱动器：只模拟外部命令与宿主沙箱，不访问真实编辑器。
local dkjson = require("dkjson")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol

local M = {}

local GOODS_FIXTURE = {
  { product = "SNAKE_BODY", raw_id = "ayx0SFBQdmOAyYV8" },
  { product = "SPEED", raw_id = "ayx0SVBQdmOAyYV9" },
  { product = "SIZE", raw_id = "ayx0SlBQdmOAyYV+" },
  { product = "MAGNET", raw_id = "ayx0S1BQdmOAyYV/" },
  { product = "REVIVE_TIME_CARD", raw_id = "ayx0TFBQdmOAyYWA" },
  { product = "keep_revive", raw_id = "ayx0WlBQdmOAyYWG" },
  { product = "paradise_coin", raw_id = "ayx0W1BQdmOAyYWH" },
}
M.GOODS_FIXTURE = GOODS_FIXTURE

local function copy_value(value)
  if type(value) ~= "table" then return value end
  local out = {}
  for k, v in pairs(value) do out[k] = copy_value(v) end
  return out
end

local function has_arg(argv, expected)
  for _, value in ipairs(argv) do
    if value == expected then return true end
  end
  return false
end
M.has_arg = has_arg

local function arg_value(argv, flag)
  for index, value in ipairs(argv) do
    if value == flag then return argv[index + 1] end
  end
  return nil
end
M.arg_value = arg_value

local function default_goods()
  local goods = {}
  for _, entry in ipairs(GOODS_FIXTURE) do
    goods[entry.raw_id] = { RawId = entry.raw_id, IsForSale = true, Name = entry.product }
  end
  return goods
end

local function sandbox_require(state, platform, bootstrap)
  return function(name)
    if name == "common.arena_rules.api" then
      local enabled = state.client_gm
      if platform == "server" then enabled = state.server_gm end
      return { DevConfig = { GM_ENABLED = enabled, GM_CHANNEL = "snake_gm_dev" }, Config = Kernel.Config }
    end
    if name == "common.arena_messages.api" then
      return { Protocol = Protocol }
    end
    if name == "client.gate.api" then
      return { Bootstrap = bootstrap, Input = {} }
    end
    if name == "server.gate.goods_catalog" then
      local catalog = {}
      function catalog.list() return copy_value(GOODS_FIXTURE) end
      function catalog.get_raw_id(product)
        for _, entry in ipairs(GOODS_FIXTURE) do
          if entry.product == product then return entry.raw_id end
        end
        return nil
      end
      return catalog
    end
    error("探针意外 require: " .. tostring(name))
  end
end

function M.make(state)
  state = state or {}
  if state.server_gm == nil then state.server_gm = true end
  if state.client_gm == nil then state.client_gm = state.server_gm end
  local prod = {
    score = state.initial_score or 120,
    heading = state.initial_heading or 0.4,
    held_skill = nil,
    golden_ticks = 0,
  }
  local goods = state.goods or default_goods()
  local calls = {
    argv = {}, exec = {}, sleeps = {}, logs = {}, status = 0, traces = {},
    greps = {}, screenshots = {}, directions = {}, remote_fires = {},
    files = {}, dirs = {}, shot_files = {}, goods_queries = {},
    prompt_calls = 0, get_goods_calls = 0, forged_applied = 0, stops = 0, plays = 0,
  }
  local ticks = state.ticks or { 10, 12 }
  local tick_reads = 0
  local view_calls = 0
  local prod_state = { score = prod.score, heading = prod.heading, has_snake = state.has_local_snake ~= false }

  local input_node = {}
  input_node.select_color = function(self_or_idx, maybe_idx)
    local idx = type(self_or_idx) == "number" and self_or_idx or maybe_idx
    prod_state.has_snake = true
    prod_state.color_index = idx
    return true
  end
  input_node.set_direction = function(self_or_x, a, b)
    local dx, dy
    if type(self_or_x) == "number" then dx, dy = self_or_x, a else dx, dy = a, b end
    calls.directions[#calls.directions + 1] = { dx = dx, dy = dy }
    if state.normal_turn_works == false then return false, "rate_limited" end
    if state.direction_noop ~= true and type(dx) == "number" and type(dy) == "number" then
      prod_state.heading = math.atan(dy, dx)
    end
    return true
  end

  local ui_root = {
    GetDescendants = function() return state.ui_nodes or {} end,
    FindFirstChild = function(_, name)
      for _, node in ipairs(state.ui_nodes or {}) do
        if node.Name == name then return node end
      end
      return nil
    end,
  }

  local commodity_service = {}
  function commodity_service:GetGoodsInfo(raw_id)
    calls.goods_queries[#calls.goods_queries + 1] = raw_id
    if state.goods_query_error and state.goods_query_error[raw_id] then
      error(state.goods_query_error[raw_id])
    end
    return copy_value(goods[raw_id])
  end
  function commodity_service:GetGoods()
    calls.get_goods_calls = calls.get_goods_calls + 1
    error("禁止调用 GetGoods 全量接口")
  end
  function commodity_service:ShowGoodsPurchasePanel()
    calls.prompt_calls = calls.prompt_calls + 1
    error("禁止唤起支付面板")
  end

  local game = {
    GetService = function(_, service_name)
      if service_name == "CommodityService" then return commodity_service end
      if service_name == "Players" then
        return { LocalPlayer = { PlayerGui = { EuiManager = { GetRootNode = function() return ui_root end } } } }
      end
      error("探针意外服务: " .. tostring(service_name))
    end,
  }

  local bootstrap = {}
  bootstrap.view = function()
    view_calls = view_calls + 1
    if state.view_missing then return nil end
    if view_calls <= (state.mount_failures or 0) then return nil end
    local snakes = {}
    if prod_state.has_snake then
      snakes[1] = {
        entity_id = 101, kind = "player", account_id = "acc-local", color_index = prod_state.color_index or 3,
        x_m = 2, y_m = 3, heading_rad = prod_state.heading, score = prod_state.score,
        held_skill = prod_state.held_skill, attributes = { speed_tier = 1, size_tier = 1, magnet_tier = 1 },
        buffs = { golden_bell_ticks = prod_state.golden_ticks }, segments = {},
      }
    end
    local view_table = { local_entity_id = prod_state.has_snake and 101 or nil, snakes = snakes }
    return setmetatable(view_table, {
      __index = function(_, key)
        if key == "latest_tick" then
          tick_reads = tick_reads + 1
          return ticks[math.min(tick_reads, #ticks)]
        end
        return nil
      end,
    })
  end
  bootstrap.input = function()
    if view_calls <= (state.mount_failures or 0) then return nil end
    if state.input_missing then return nil end
    return input_node
  end
  bootstrap.send_gm = function(fields)
    calls.last_send_gm = fields
    if state.send_gm_ok ~= nil then
      if state.send_gm_ok then return true end
      return false, state.send_gm_err or "gm_disabled"
    end
    if state.client_gm ~= true then return false, "gm_disabled" end
    if type(fields) == "table" and fields.action == "score.set" then prod_state.score = fields.value or prod_state.score end
    return true
  end

  local remote_event = {
    New = function(channel_name)
      if channel_name == Protocol.CHANNELS.COMMAND and state.remote_new_fail_main then
        error("客户端主通道 RemoteEvent.New 失败")
      end
      local remote = { channel_name = channel_name, destroyed = false }
      remote.FireServer = function(_, payload)
        calls.remote_fires[#calls.remote_fires + 1] = { name = channel_name, payload = payload }
        local decoded_ok, message = pcall(Protocol.decode_payload, payload)
        local on_main = channel_name == Protocol.CHANNELS.COMMAND
        local mode = state.accept_forged_on or (state.accept_forged_gm == true and "both" or "none")
        local should_apply = mode == "both" or (mode == "main" and on_main) or (mode == "dev" and not on_main)
        if should_apply and decoded_ok and type(message) == "table" and message.type == "gm_command" then
          if message.action == "score.set" and type(message.value) == "number" then
            prod_state.score = message.value
            calls.forged_applied = calls.forged_applied + 1
          end
        end
        return true
      end
      remote.Destroy = function() remote.destroyed = true end
      calls.created_remotes = calls.created_remotes or {}
      calls.created_remotes[#calls.created_remotes + 1] = remote
      return remote
    end,
  }

  local function exec_sandbox(code_text, platform)
    local sandbox = {
      require = sandbox_require(state, platform, bootstrap),
      game = game, RemoteEvent = remote_event,
      type = type, tostring = tostring, tonumber = tonumber, pcall = pcall,
      ipairs = ipairs, pairs = pairs, next = next, select = select,
      string = string, table = table, math = math,
      print = function(...) calls.last_probe_print = select("#", ...) end,
    }
    local chunk, load_err = load(code_text, "smoke_probe", "t", sandbox)
    if not chunk then return nil, tostring(load_err) end
    local ok, result = pcall(chunk)
    if not ok then return nil, tostring(result) end
    return result, nil
  end

  local deps = {
    locate = function()
      if state.locate_missing then return nil, "找不到 editor-cli" end
      return "C:/fake/editor-cli.exe"
    end,
    sleep = function(ms) calls.sleeps[#calls.sleeps + 1] = ms end,
    log = function(message) calls.logs[#calls.logs + 1] = tostring(message) end,
    now = function() return state.now or "20261224-160000" end,
    repo_root = state.repo_root or "D:/fake/repo",
    ensure_dir = function(path) calls.dirs[#calls.dirs + 1] = path; return true end,
    write_file = function(path, body) calls.files[path] = body; return true end,
    read_file = function(path)
      if state.inline_files and state.inline_files[path] then return state.inline_files[path] end
      local f = io.open(path, "rb")
      if not f then return nil, "missing file" end
      local body = f:read("a")
      f:close()
      return body
    end,
    file_size = function(path)
      if calls.shot_files[path] then return calls.shot_files[path] end
      if state.existing_sizes and state.existing_sizes[path] then return state.existing_sizes[path] end
      return nil
    end,
    capture_split = function(spec)
      local argv = spec.argv
      calls.argv[#calls.argv + 1] = argv
      if has_arg(argv, "status") then
        calls.status = calls.status + 1
        local value
        if calls.status == 1 and state.initial_status then
          value = state.initial_status
        elseif state.statuses then
          local idx = calls.status - (state.initial_status and 1 or 0)
          value = state.statuses[idx] or state.ready_status
          if value == nil and #state.statuses > 0 then value = state.statuses[#state.statuses] end
        else
          value = state.ready_status
        end
        if calls.status == 1 and state.initial_status == nil and state.statuses == nil and state.ready_status == nil then
          value = { in_game_runtime = false, editor_state = "idle", play_session = "ps-0" }
        end
        if value == nil and state.initial_status and state.initial_status.in_game_runtime == true
          and state.initial_status.editor_state == "playing" then
          value = state.initial_status
        end
        value = value or { in_game_runtime = true, editor_state = "playing", play_session = "ps-1" }
        return 0, dkjson.encode(value), ""
      end
      if has_arg(argv, "play") then
        if has_arg(argv, "stop") then
          calls.stops = calls.stops + 1
          return state.stop_exit or 0, dkjson.encode({ ok = state.stop_exit == nil }), ""
        end
        calls.plays = calls.plays + 1
        calls.play_argv = argv
        if state.play_unknown then
          return 1, dkjson.encode({
            ok = false, outcome_certainty = "indeterminate",
            error = { code = "OUTCOME_UNKNOWN", message = "Timeout waiting for response" },
          }), ""
        end
        return state.play_exit or 0, dkjson.encode({ ok = state.play_exit == nil }), ""
      end
      if has_arg(argv, "screenshot") and has_arg(argv, "game") then
        local output = arg_value(argv, "--output")
        calls.screenshots[#calls.screenshots + 1] = argv
        local fail_budget = state.shot_fail_times or 0
        if fail_budget > 0 then
          state.shot_fail_times = fail_budget - 1
          return 1, "shot failed", "boom"
        end
        if state.shot_no_file ~= true then calls.shot_files[output] = 4096 end
        return 0, dkjson.encode({ ok = true, width = 1280, height = 720 }), ""
      end
      if has_arg(argv, "trace") then
        calls.traces[#calls.traces + 1] = argv
        local trace_index = #calls.traces
        local override = state.trace_sequence and state.trace_sequence[math.min(trace_index, #state.trace_sequence)]
        if state.trace_exit then return state.trace_exit, "trace failed", "trace_err" end
        local ec = override and override.error_count or state.error_count or 0
        local wc = override and override.warning_count or state.warning_count or 0
        local errs = (override and override.errors) or state.errors or (ec > 0 and { { message = "boom" } } or {})
        local warns = (override and override.warnings) or state.warnings
        if warns == nil then
          warns = {}
          for i = 1, wc do warns[i] = { message = "warn-" .. i, rule = "asset_fallback", count = 1 } end
        end
        return 0, dkjson.encode({
          success = true, playSession = arg_value(argv, "--play-session"),
          summary = { errorCount = ec, warningCount = #warns },
          errors = errs, warnings = warns,
        }), ""
      end
      if has_arg(argv, "grep") or has_arg(argv, "--cursor") then
        calls.greps[#calls.greps + 1] = argv
        if state.log_exit then return state.log_exit, "", "log failed" end
        local idx = math.min(#calls.greps, #(state.grep_pages or {}))
        local page = state.grep_pages and state.grep_pages[idx]
        if state.log_pages_by_call then page = state.log_pages_by_call[#calls.greps] end
        if page == nil then
          page = { matches = {} }
        end
        if page.raw then return page.exit or 0, dkjson.encode(page.raw), "" end
        local matches = {}
        for i, entry in ipairs(page.matches or {}) do
          matches[i] = type(entry) == "table" and entry or { text = entry }
        end
        local cursor = page.cursor or { fileIdentity = "win:log0", offset = 1000 + #calls.greps * 100 }
        return page.exit or 0, dkjson.encode({
          success = true, summary = { matchCount = page.matchCount or #matches },
          matches = matches, cursor = cursor,
        }), ""
      end
      if has_arg(argv, "exec") then
        local platform = arg_value(argv, "--platform") or "client"
        local file_path = arg_value(argv, "--file")
        local inline_code = file_path == nil and argv[#argv] or nil
        calls.exec[#calls.exec + 1] = { argv = argv, platform = platform, file = file_path, code = inline_code }
        if file_path then
          if state.file_exec_result ~= nil then
            return 0, dkjson.encode({ success = true, execution_mode = "sync_eval", result = state.file_exec_result }), ""
          end
          return 0, dkjson.encode({ success = true, execution_mode = "sync_eval", result = nil }), ""
        end
        local code_text = argv[#argv]
        if state.exec_hook then
          local handled, hc, hout, herr = state.exec_hook(code_text, platform, argv)
          if handled then return hc, hout, herr or "" end
        end
        local result, probe_err = exec_sandbox(code_text, platform)
        if probe_err then
          return 0, dkjson.encode({ success = false, error = probe_err }), ""
        end
        return 0, dkjson.encode({ success = true, execution_mode = "sync_eval", result = result }), ""
      end
      error("未预期的命令：" .. table.concat(argv, " "))
    end,
  }
  return deps, calls, prod_state
end

return M
