-- 实机试玩冒烟、核心深检、多画幅矩阵与指针抽检编排（仅依赖 dkjson、tools.seam、tools.playtest_pointer）。
local dkjson, seam, pointer = require("dkjson"), require("tools.seam"), require("tools.playtest_pointer")
local ton, fmt, max, str, enc = tonumber, string.format, math.max, tostring, dkjson.encode

local M = {
  POLL_INTERVAL_MS = 1000, MOUNT_POLL_INTERVAL_MS = 500, TICK_INTERVAL_MS = 1000,
  LOG_POLL_INTERVAL_MS = 1000, PLAY_COMMAND_TIMEOUT_MIN_S = 30, SCREENSHOT_RETRIES = 3,
  PROD_FORGE_SETTLE_MS = 1200, PROD_TURN_SETTLE_MS = 350,
  MARKER_PATTERN = "\\[TEST:", END_PATTERN = "\\[TEST:END\\]",
}

local TIERS, MODES = { quick = 1, core = 1, matrix = 1, pointer = 1 }, { dev = 1, prod = 1 }
local SCENES, DEV_ONLY = { "color", "hud", "gm", "leaderboard", "revive" }, { gm = 1, revive = 1 }
local SUITES = { color = "color_panel", hud = "hud_panel", gm = "gm_panel",
  leaderboard = "leaderboard_panel", revive = "revive_panel" }
local BFLAGS = { ["--help"] = "help", ["-h"] = "help", ["--no-restart"] = "no_restart",
  ["--allow-warnings"] = "allow_warnings", ["--release-check"] = "release_check", ["--screenshot"] = "screenshot" }

-- 实机沙箱探针公共底座与探针脚本（规范多行 Lua）。
local B_HDR = "local B = require('client.gate.api').Bootstrap\n"
local K_HDR = "local K = require('common.arena_rules.api')\n"
local P_HDR = "local P = require('common.arena_messages.api').Protocol\n"
local SAFE_HDR = [[
local function sf(f)
  local ok, v = pcall(f)
  if ok then return v end
end
local function sv(k) return sf(function() return game:GetService(k) end) end
]]
local ROOT_HDR = SAFE_HDR .. [[
local pl = sv('Players')
local eui = pl and pl.LocalPlayer and pl.LocalPlayer.PlayerGui and pl.LocalPlayer.PlayerGui.EuiManager
local rt = eui and sf(function() return eui:GetRootNode() end)
]]
local FIND_LOCAL = [[
local function fl(v)
  for _, s in ipairs(type(v) == 'table' and type(v.snakes) == 'table' and v.snakes or {}) do
    if v.local_entity_id ~= nil and s.entity_id == v.local_entity_id then return s end
  end
end
]]
local DISPOSE_FORGE = [[
local reg, gmc = B.__prod_gm_forge_probe, 0
if type(reg) == 'table' then
  gmc = tonumber(reg.st and reg.st[1]) or 0
  if reg.h then pcall(reg.h.dispose, reg.h) end
  B.__prod_gm_forge_probe = nil
end
]]
local TURN_HELPERS = [[
local function na(a)
  a = a % (2 * math.pi)
  return a > math.pi and a - 2 * math.pi or a
end
local function sdir(dx, dy)
  local inp, ok, err = B.input(), false, ''
  if not inp then return false end
  for i = 1, 4 do
    ok, err = inp:set_direction(dx, dy)
    if ok or i == 4 or not tostring(err):find('rate_limited', 1, true) then break end
    if inp.advance then pcall(inp.advance, inp, 0.05) end
  end
  return ok == true
end
]] .. FIND_LOCAL .. DISPOSE_FORGE

local MOUNT_CODE = B_HDR .. "return B.view() ~= nil and B.input() ~= nil\n"
local TICK_CODE = B_HDR .. "local v = B.view()\nreturn v and v.latest_tick or nil\n"
local BUILD_MODE_CODE = K_HDR .. "return K.DevConfig.GM_ENABLED == true\n"
local UI_ROOT_READY_CODE = ROOT_HDR
  .. "local d = rt and sf(function() return rt:GetDescendants() end)\nreturn rt ~= nil and type(d) == 'table' and #d > 0\n"
local PROD_ENTER_CODE = B_HDR .. FIND_LOCAL .. "local inp = B.input()\n"
  .. "if not fl(B.view()) and inp then pcall(inp.select_color, inp, 3) end\nreturn fl(B.view()) ~= nil\n"

local RESOLUTION_CODE = ROOT_HDR .. [[
local function xy(v)
  if not v then return 0, 0 end
  return tonumber(v.x or v.X or v.Width) or 0, tonumber(v.y or v.Y or v.Height) or 0
end
local dw, dh = xy(eui and eui:GetDeviceResolution())
local rw, rh = xy(rt and rt.Size)
local c, w = sv('CameraService'), sv('World')
local vw, vh = xy((c and c.ViewportSize) or (w and w.CurrentCamera and w.CurrentCamera.ViewportSize))
return { device_width = dw, device_height = dh, root_width = rw,
  root_height = rh, camera_width = vw, camera_height = vh }
]]

local GOODS_CODE = [[
local es, cs, items = require('server.gate.goods_catalog').list(), game:GetService('CommodityService'), {}
local all_ok = type(es) == 'table' and #es == 7
for _, e in ipairs(es or {}) do
  local ok, info = pcall(cs.GetGoodsInfo, cs, e.raw_id)
  local r = (not ok and 'GetGoodsInfo 异常: ' .. tostring(info)) or (type(info) ~= 'table' and '不存在')
    or (info.RawId ~= e.raw_id and 'RawId 不匹配: ' .. tostring(info.RawId))
    or (info.IsForSale ~= true and '未在售') or nil
  if r then all_ok = false end
  items[#items + 1] = { product = tostring(e.product), raw_id = tostring(e.raw_id), ok = r == nil, reason = r }
end
return { ok = all_ok and #items == 7, total = #items, items = items }
]]

-- 生产服务端只读探针：严禁新建通道，仅枚举容器子节点。
local PROD_SERVER_CODE = K_HDR .. P_HDR .. SAFE_HDR .. [[
local ch, in_p, cnt = K.DevConfig.GM_CHANNEL, false, 0
for _, name in pairs(P.CHANNELS) do
  if name == ch then in_p = true end
end
for _, sn in ipairs({ 'World', 'ReplicatedStorage', 'ReplicatedFirst', 'ServerStorage' }) do
  local s = sv(sn)
  for _, c in ipairs(s and sf(function() return s:GetChildren() end) or {}) do
    if sf(function() return c.Name end) == ch then cnt = cnt + 1 end
  end
end
return { gm = K.DevConfig.GM_ENABLED == true, in_p = in_p, found = cnt > 0 }
]]

local PROD_PRECHECK_CODE = B_HDR .. K_HDR .. ROOT_HDR .. FIND_LOCAL .. [[
local gm_n = 0
for _, n in ipairs(rt and rt:GetDescendants() or {}) do
  if type(n.Name) == 'string' and n.Name:sub(1, 3) == 'gm_' then gm_n = gm_n + 1 end
end
local ok_g, s = B.send_gm({ action = 'score.set', value = 99999 }), fl(B.view())
return { gm = K.DevConfig.GM_ENABLED == true, gm_n = gm_n, send = ok_g == true,
  has = s ~= nil, score = s and s.score, head = s and s.heading_rad }
]]

local PROD_FORGE_CODE = B_HDR .. K_HDR .. P_HDR .. [[
local seq, st = math.min(P.LIMITS.MAX_SEQ - 2, 1000000), { 0 }
local h = B.on_message(function(m)
  for _, ev in ipairs(type(m) == 'table' and type(m.events) == 'table' and m.events or {}) do
    if type(ev) == 'table' and ev.event_type == P.EVENT_TYPES.GM_INJECT then st[1] = st[1] + 1 end
  end
end)
B.__prod_gm_forge_probe = { h = h, st = st }
local function send(ch, sq, rid)
  local env = P.encode_envelope(P.new_message(P.MESSAGE_TYPES.GM_COMMAND, sq,
    { request_id = rid, action = 'score.add', value = 5000 }))
  local ok_n, r = pcall(function() return type(env) == 'table' and RemoteEvent.New(ch) or nil end)
  if not ok_n or not r then return false, tostring(r) end
  local ok, err = pcall(r.FireServer, r, env)
  if r.Destroy then pcall(r.Destroy, r) end
  return ok, err
end
local ok_m = send(P.CHANNELS.COMMAND, seq, 'forge-main-134')
local ok_d, err_d = send(K.DevConfig.GM_CHANNEL, seq + 1, 'forge-dev-134')
local low, unav = string.lower(tostring(err_d or '')), false
local kws = { 'not registered', 'unregistered', 'unavailable', 'not found',
  'unknown channel', '未注册', '不存在', '不可用' }
for _, k in ipairs(kws) do
  if low:find(k, 1, true) then unav = true end
end
return { main = ok_m == true, dev = ok_d == true, unav = not ok_d and unav }
]]

local function build_prod_step(turn, exp, h0, th)
  local hdr = fmt("local turn, exp, h0, th = %s, %.17g, %s, %s\n", str(turn),
    exp or 0, h0 and fmt("%.17g", h0) or "nil", th and fmt("%.17g", th) or "nil")
  return B_HDR .. hdr .. TURN_HELPERS .. [[
local s = fl(B.view())
local sn, h = s and tonumber(s.score) or exp, s and (tonumber(s.heading_rad) or h0 or 0) or (h0 or 0)
if turn then
  local g = na(h + math.pi / 2)
  return { h = h, g = g, sent = s ~= nil and sdir(math.cos(g), math.sin(g)), delta = sn - exp, gmc = gmc }
end
th = th or na(h0 + math.pi / 2)
local st, ed, ea = na(h - h0), na(th - h0), math.abs(na(th - h))
local conv = s ~= nil and math.abs(st) >= 0.25 and st * ed > 0 and ea < math.abs(ed) * 0.5 and ea < 0.75
return { delta = sn - exp, gmc = gmc, conv = conv, rest = sdir(math.cos(h0), math.sin(h0)) }
]]
end

local function build_viewport_code(sp)
  local cmd = sp.ratio == "Ratio4X3" and "s:SetViewRatio(Enums.GameViewRatio.Ratio4X3)"
    or fmt("s:SetViewRatio(Enums.GameViewRatio.Free)\ns:SetViewSize(%d, %d)", sp.width, sp.height)
  return "local ok, s = pcall(function() return editor:GetService('GameViewService') end)\n"
    .. "if not ok or not s then s = game:GetService('GameViewService') end\n" .. cmd
    .. "\nlocal z = s:GetViewSize()\nreturn { ratio = tostring(s:GetViewRatio()),"
    .. " width = z.Width or z.width or z.x, height = z.Height or z.height or z.y }\n"
end

function M.usage()
  return "用法: lua tools/cli.lua smoke [--no-restart] [--timeout <秒>] [--allow-warnings] [--expect-mode <dev|prod>]\n"
    .. "      [--release-check] [--tier <quick|core|matrix|pointer>] [--screenshot] [--pointer-check]\n"
    .. "      [--scenes <csv>] [--viewports <csv>] [--editor-instance <id>] | --clean-evidence <YYYYMMDD-HHMMSS[-序号]>\n"
    .. "说明：Ratio4X3/WxH；SendInput skipped 退出码 0；evidence/playtest-<时间戳>。\n"
end

-- 工具、CSV 解析与参数解析。
local function tbl(v) return type(v) == "table" and v or nil end
local function is_s(v) return type(v) == "string" end
local function is_n(v) return type(v) == "number" end
local function trim(s) return (str(s):gsub("^%s+", ""):gsub("%s+$", "")) end
local function non_empty(v) return is_s(v) and v ~= "" end
local function norm_root(p) return str(p or "."):gsub("\\", "/"):gsub("/+$", "") end
local function wh(w, h) return { width = ton(w), height = ton(h) } end
local function pos_wh(t) return tbl(t) and t.width and t.height and t.width > 0 and t.height > 0 end
local function near(a, b, tol) return a and b and math.abs(a - b) <= tol end
local function near_wh(a, b, tol) return near(a.width, b.width, tol) and near(a.height, b.height, tol) end
local function ratio_4x3(t) return t.height and t.height > 0 and near(t.width / t.height, 4 / 3, 0.02) end

local function valid_stamp(s)
  if not is_s(s) then return false end
  local b, t = s:match("^(%d%d%d%d%d%d%d%d%-%d%d%d%d%d%d)(.*)$")
  return b ~= nil and (t == "" or t:match("^%-%d+$") ~= nil)
end

local function has_item(list, t)
  for _, v in ipairs(list or {}) do
    if v == t then return true end
  end
  return false
end

local function log_fail(d, msg, ...)
  d.log("失败：" .. str(msg))
  return ...
end

local function new_report(extra)
  local r = { ok = false, passed = 0, failed = 0, geom = {}, screenshots = {},
    errors = {}, warnings = {}, summary = { errorCount = 0, warningCount = 0 } }
  for k, v in pairs(extra or {}) do r[k] = v end
  return r
end

local function unique_path(base, ext, taken)
  local i, path = 0
  repeat
    i = i + 1
    path = (i == 1 and base or base .. "-" .. i) .. ext
  until not taken(path)
  return path
end

local function parse_csv(val, kind)
  if val == nil then val = kind == "scenes" and SCENES or { "4x3", "1280x720" } end
  local raw = tbl(val)
  if is_s(val) and trim(val) ~= "" then
    raw = {}
    for tok in (val .. ","):gmatch("(.-),") do raw[#raw + 1] = trim(tok) end
  end
  if not raw or #raw == 0 then return nil, kind .. " 非法" end
  local out = {}
  for i, it in ipairs(raw) do
    local tok = is_s(it) and trim(it) or (tbl(it) and trim(it.label or "")) or ""
    if kind == "scenes" then
      if not SUITES[tok] then return nil, "未知场景 " .. str(it) end
      out[i] = tok
    elseif tok == "Ratio4X3" or tok == "4x3" then
      out[i] = { label = "4x3", ratio = "Ratio4X3" }
    else
      local w, h = tok:match("^(%d+)x(%d+)$")
      w, h = ton(w), ton(h)
      if not (w and h and w > 0 and h > 0) then return nil, "非法画幅 " .. tok end
      out[i] = { label = w .. "x" .. h, ratio = "Free", width = w, height = h }
    end
  end
  return out
end

function M.parse_args(args)
  local o = { timeout = 120, no_restart = false, tier = "quick", allow_warnings = false,
    release_check = false, screenshot = false }
  local seen, csv, ptr, dirty, i = {}, false, 0, false, 1
  while i <= #args do
    local a, v = args[i], args[i + 1]
    if BFLAGS[a] then
      o[BFLAGS[a]] = true
      if BFLAGS[a] ~= "help" then dirty = true end
    elseif a == "--pointer-check" then ptr, dirty = ptr + 1, true
    elseif a == "--timeout" then
      local s = ton(v)
      if not s or s <= 0 or s == math.huge or s ~= s then return nil, "--timeout 非法" end
      o.timeout, i = s, i + 1
    elseif a == "--tier" or a == "--expect-mode" then
      local k = a == "--tier" and "tier" or "expect_mode"
      local set = k == "tier" and TIERS or MODES
      if not v or not set[v] or (seen[k] and seen[k] ~= v) then return nil, a .. " 冲突" end
      seen[k], o[k], dirty, i = v, v, true, i + 1
    elseif a == "--scenes" or a == "--viewports" then
      if v == nil then return nil, a .. " 缺值" end
      local list, err = parse_csv(v, a:sub(3))
      if not list then return nil, str(err) end
      o[a:sub(3)], csv, dirty, i = list, true, true, i + 1
    elseif a == "--clean-evidence" and valid_stamp(v) then o.clean_evidence, i = v, i + 1
    elseif a == "--editor-instance" then
      if not non_empty(v) then return nil, "--editor-instance 不能为空" end
      o.editor_instance, i = v, i + 1
    else return nil, "参数非法: " .. str(a) end
    i = i + 1
  end
  if o.help then return o end
  if ptr == 1 and not seen.tier then o.tier = "pointer" end
  if ptr > 1 or (ptr == 1 and seen.tier and seen.tier ~= "pointer") then return nil, "pointer 冲突" end
  if (o.tier == "core" or o.tier == "pointer") and o.expect_mode == "prod" then return nil, "prod 冲突" end
  if (csv and o.tier ~= "matrix") or (o.clean_evidence and dirty) then return nil, "参数冲突" end
  if o.tier == "matrix" and (o.no_restart or o.release_check or o.screenshot) then return nil, "matrix 冲突" end
  if o.tier == "matrix" then
    o.scenes = o.scenes or assert(parse_csv(nil, "scenes"))
    o.viewports = o.viewports or assert(parse_csv(nil, "viewports"))
    if o.expect_mode == "prod" and (has_item(o.scenes, "gm") or has_item(o.scenes, "revive")) then
      return nil, "gm/revive 需开发构建"
    end
  end
  return o
end

function M.parse_viewports(value)
  return parse_csv(value, "viewports")
end

-- 依赖装配、CLI/JSON、轮询与会话起停。
local function make_deps(ov, env)
  ov = ov or {}
  local cap = ov.capture_split or (ov.capture and function(s)
    local c, o = ov.capture(s)
    return c, o, ""
  end) or seam.capture_split
  local d = { locate = ov.locate or seam.editor_cli, log = ov.log or function(m) print("smoke: " .. m) end,
    now = ov.now or function() return os.date("%Y%m%d-%H%M%S") end,
    locate_pwsh = ov.locate_pwsh or function() return seam.which("pwsh") end,
    repo_root = ov.repo_root or (env and env.repo_root) or seam.absolute("."),
    capture_split = cap, file_size = ov.file_size or seam.size, path_exists = ov.path_exists or seam.exists }
  for _, k in ipairs({ "sleep", "ensure_dir", "write_file", "read_file", "remove" }) do d[k] = ov[k] or seam[k] end
  return d
end

local function poll_until(ts, ms, d, fn)
  local n = max(1, math.ceil(ts * 1000 / ms))
  for i = 1, n do
    local done, a, b = fn(i)
    if done then return a, b end
    if i < n then d.sleep(ms) end
  end
end

local function decode_json(stdout)
  local body = seam.strip_utf8_bom(str(stdout or ""))
  local val, _, err = dkjson.decode(body:match("%b{}") or body, 1, nil)
  if not tbl(val) then return nil, err and ("JSON 失败: " .. str(err)) or "JSON 非对象" end
  if tbl(val.data) and val.ok ~= nil and val.in_game_runtime == nil and val.success == nil then return val.data end
  return val
end

local function call_cli(d, exe, tail)
  local argv = { exe }
  if non_empty(d.editor_instance) then
    argv[#argv + 1] = "--editor-instance"
    argv[#argv + 1] = str(d.editor_instance)
  end
  for i = 1, #tail do
    if tail[i] ~= nil then argv[#argv + 1] = tail[i] end
  end
  return d.capture_split({ argv = argv })
end

local function cli_json(d, exe, tail, label)
  local code, out, err = call_cli(d, exe, tail)
  local body, jerr = decode_json(out or "")
  if code ~= 0 or not body or body.success == false or body.ok == false then
    local det = str((err and err ~= "") and err or out or ""):sub(1, 200)
    return nil, fmt("%s失败：退出码 %s %s %s", label, str(code), det, str(jerr or ""))
  end
  return body
end
local function cli_status(d, exe) return cli_json(d, exe, { "--json", "status" }, "status") end

local function exec_plat(d, exe, plat, code, file)
  local res, err = cli_json(d, exe, { "exec", "--json", "--platform", plat, file and "--file" or code, file }, plat)
  if not res or res.error ~= nil or (res.execution_mode ~= nil and res.execution_mode ~= "sync_eval") then
    return nil, err or (plat .. " exec 失败")
  end
  return res.result
end
local function exec_client(d, exe, code) return exec_plat(d, exe, "client", code) end
local function poll_client(d, exe, ts, ms, code)
  return poll_until(ts, ms, d, function() return exec_client(d, exe, code) == true, true end) == true
end

local function is_outcome_unknown(value)
  if is_s(value) then value = decode_json(value) end
  return tbl(value) ~= nil and (value.outcome_certainty == "indeterminate"
    or (tbl(value.error) ~= nil and value.error.code == "OUTCOME_UNKNOWN"))
end

local function play_cmd(d, exe, act, ts)
  local t = str(max(M.PLAY_COMMAND_TIMEOUT_MIN_S, math.ceil(ts)))
  local code, out, err = call_cli(d, exe, { "play", act, "--json", "--timeout", t })
  if code == 0 or is_outcome_unknown(out) then return true end
  local msg = str((err and err ~= "") and err or out or ""):sub(1, 200)
  return log_fail(d, "play " .. act .. " 退出码 " .. str(code) .. " " .. msg, false, "play 失败")
end

local function wait_until_playing(d, exe, ts, prev)
  local saw, detail = not non_empty(prev), "无状态"
  local sid = poll_until(ts, M.POLL_INTERVAL_MS, d, function()
    local st, err = cli_status(d, exe)
    if not st then
      detail = err
      return false
    end
    local playing, valid = st.in_game_runtime == true and st.editor_state == "playing", non_empty(st.play_session)
    saw = saw or not playing or (valid and st.play_session ~= prev)
    detail = str(st.editor_state) .. "/" .. str(st.play_session) .. (not saw and "（仍在旧会话）" or "")
    return saw and playing and valid and (not non_empty(prev) or st.play_session ~= prev), st.play_session
  end)
  return sid, detail
end

local function start_session(d, exe, opts, init, ts)
  local in_rt, started, prev = init and init.in_game_runtime == true, false, nil
  if not (opts.no_restart and in_rt) then
    local ok, err = play_cmd(d, exe, in_rt and "restart" or "start", ts)
    if not ok then return nil, false, err end
    started, prev = true, init and init.play_session or nil
  end
  local sid, detail = wait_until_playing(d, exe, ts, prev)
  if not sid then return log_fail(d, "等待 playing 超时（" .. str(detail) .. "）", nil, started, "未进入会话") end
  if not poll_client(d, exe, ts, M.MOUNT_POLL_INTERVAL_MS, MOUNT_CODE) then
    return log_fail(d, "客户端未挂载", sid, started, "客户端未挂载")
  end
  d.log("客户端挂载检查通过")
  return sid, started
end

local function stop_play(d, exe, ts)
  if not play_cmd(d, exe, "stop", ts) then return false end
  local ok, st = poll_until(ton(ts) or 120, M.MOUNT_POLL_INTERVAL_MS, d, function()
    local s = cli_status(d, exe)
    return s ~= nil and s.edit_mode == true and s.in_game_runtime == false and s.editor_state == "idle", true, s
  end)
  return ok == true, st
end

-- 日志、构建模式、商品复核与生产边界。
local function sync_trace(rep, info)
  if not rep then return end
  rep.summary.errorCount, rep.summary.warningCount = info.errorCount, info.warningCount
  rep.errors, rep.warnings = info.errors, info.warnings
end

local function read_trace(d, exe, sid)
  local sarg = non_empty(sid) and sid or nil
  local tr, err = cli_json(d, exe, { "--json", "log", "trace", sarg and "--play-session" or nil, sarg }, "log trace ")
  if not tr then return nil, err end
  local sum, errs, warns = tbl(tr.summary) or {}, tbl(tr.errors), tbl(tr.warnings)
  local ec = is_n(sum.errorCount) and sum.errorCount or (errs and #errs or nil)
  local wc = is_n(sum.warningCount) and sum.warningCount or (warns and #warns or nil)
  if wc == nil then return nil, "log trace 缺少 summary.warningCount" end
  return { errorCount = max(ec or 0, errs and #errs or 0), warningCount = max(wc, warns and #warns or 0),
    errors = errs or {}, warnings = warns or {}, error_unknown = ec == nil }
end

local function check_logs(d, exe, sid, aw, rep)
  local info, err = read_trace(d, exe, sid)
  if not info then return log_fail(d, err, false) end
  sync_trace(rep, info)
  local has_err = info.error_unknown or info.errorCount > 0
  if has_err or info.warningCount > 0 then
    d.log(has_err and ("失败：log trace 存在错误（errorCount=" .. str(info.errorCount) .. "）")
      or ((aw and "放行告警（" or "失败：告警（") .. info.warningCount .. "）"))
    for _, g in ipairs({ { "错误", info.errors }, { "告警", info.warnings } }) do
      for i, it in ipairs(g[2]) do
        d.log("  " .. g[1] .. "[" .. i .. "] " .. (tbl(it) and enc(it) or str(it)))
      end
    end
  end
  return not has_err and (info.warningCount == 0 or aw == true)
end

local function check_build_mode(d, exe, opts, rep)
  local sv, se = exec_plat(d, exe, "server", BUILD_MODE_CODE)
  local cv, ce = exec_plat(d, exe, "client", BUILD_MODE_CODE)
  local exp = opts.expect_mode or (opts.tier == "core" and "dev" or nil)
  if se or ce or type(sv) ~= "boolean" or type(cv) ~= "boolean" then return false end
  rep.mode = { server_gm_enabled = sv, client_gm_enabled = cv }
  return sv == cv and (not exp or sv == (exp == "dev")), sv
end

local function check_goods(d, exe, rep)
  local val, err = exec_plat(d, exe, "server", GOODS_CODE)
  if err or not tbl(val) then return false end
  local items = tbl(val.items) or {}
  local all_ok = val.ok == true and #items == 7
  for _, it in ipairs(items) do
    local t = tbl(it)
    if not t or t.ok ~= true then
      all_ok = false
      d.log(fmt("失败：%s(RawId=%s): %s", str(t and t.product), str(t and t.raw_id), str(t and t.reason or "非法")))
    end
  end
  rep.goods = { ok = all_ok, total = #items, items = items }
  return all_ok
end

local function check_prod_boundary(d, exe, ts, rep)
  local function fail(msg, clean)
    if clean then pcall(exec_client, d, exe, B_HDR .. DISPOSE_FORGE) end
    return log_fail(d, msg, false)
  end
  local function cx(code) return tbl(exec_client(d, exe, code)) end
  local si, serr = exec_plat(d, exe, "server", PROD_SERVER_CODE)
  if serr or not tbl(si) or si.gm ~= false or si.in_p then return fail("生产服务端 GM 异常") end
  if si.found then return fail("生产服务端存在开发通道 snake_gm_dev") end
  if not poll_client(d, exe, math.min(ts, 30), 500, PROD_ENTER_CODE) then return fail("本地蛇未进入") end
  local pre = cx(PROD_PRECHECK_CODE)
  if not (pre and pre.gm == false and pre.gm_n == 0 and pre.send == false
    and pre.has and is_n(pre.score) and is_n(pre.head)) then return fail("预检失败（gm_ 节点或 send_gm）") end
  local fg = cx(PROD_FORGE_CODE)
  if not (fg and fg.main and (fg.dev or fg.unav)) then return fail("伪造发送异常", true) end
  d.sleep(M.PROD_FORGE_SETTLE_MS)
  local tn = cx(build_prod_step(true, pre.score))
  if not (tn and tn.gmc == 0 and is_n(tn.delta) and tn.delta < 5000 and tn.sent and is_n(tn.h)) then
    return fail("伪造后 score/转向异常", true)
  end
  d.sleep(M.PROD_TURN_SETTLE_MS)
  local v = cx(build_prod_step(false, pre.score, tn.h, tn.g))
  if not (v and v.delta and v.delta < 5000 and v.gmc == 0 and v.conv and v.rest) then
    return fail("转向收敛或恢复朝向失败", true)
  end
  rep.prod_boundary = { ok = true, score_delta = tn.delta }
  return true
end

-- 截图（中文 FNV-32 防碰撞）与试玩脚本游标轮询。
local function sanitize_name(val)
  local raw = str(val or "shot")
  local clean = raw:gsub("[^%w%-_]", "-"):gsub("%-+", "-"):gsub("^%-", ""):gsub("%-$", "")
  if raw:find("[\128-\255]") ~= nil or clean == "" or clean ~= raw then
    local h = 2166136261
    for i = 1, #raw do h = ((h ~ raw:byte(i)) * 16777619) & 0xffffffff end
    return (clean ~= "" and clean or "shot") .. "-" .. fmt("%08x", h)
  end
  return clean
end

local function capture_shot(d, exe, dir, label, rep, shots_out)
  local path = unique_path(dir .. "/" .. sanitize_name(label), ".png", function(p)
    return d.file_size(p) ~= nil or has_item(rep.screenshots, p)
  end)
  for att = 1, M.SCREENSHOT_RETRIES do
    local code, out = call_cli(d, exe, { "screenshot", "game", "--output", path,
      "--raw", "--timeout", "30", "--json" })
    local sz = code == 0 and d.file_size(path) or nil
    if code == 0 and is_n(sz) and sz > 0 then
      rep.screenshots[#rep.screenshots + 1] = path
      local dec = tbl(decode_json(out or ""))
      local inn = dec and (tbl(dec.data) or dec) or {}
      local shot = { path = path, width = ton(inn.width), height = ton(inn.height), bytes = sz }
      if shots_out then shots_out[#shots_out + 1] = shot end
      return true, shot
    end
    if att < M.SCREENSHOT_RETRIES then d.sleep(500) end
  end
  return false
end

local function run_playtest(d, exe, p)
  local rep, suite, sid, ts = p.rep, p.suite, p.sid, ton(p.ts) or 120
  local info = { shots = {} }
  local function fail(msg, cnt)
    info.err, rep.failed = str(msg), max(rep.failed or 0, ton(cnt) or 1)
    return log_fail(d, info.err, false, info)
  end
  local _, ierr = exec_plat(d, exe, "client", nil, p.script)
  if ierr then return fail("注入失败：" .. str(ierr), 1) end
  local cur, begun, ended, ep, ef, fn, seen = nil, false, false, 0, 0, 0, {}
  rep.scenes = {}
  local max_try = max(1, math.ceil(ts * 1000 / M.LOG_POLL_INTERVAL_MS))
  for att = 1, max_try do
    local argv = cur == nil
      and { "--json", "log", "grep", M.MARKER_PATTERN, "--play-session", sid, "--context", "0" }
      or { "--json", "log", "--cursor", str(cur.fileIdentity) .. "@" .. str(cur.offset),
        "--pattern", M.MARKER_PATTERN, "--context", "0" }
    local body, jerr = cli_json(d, exe, argv, "log 游标")
    cur = body and tbl(body.cursor) or nil
    if not body or not cur or not non_empty(cur.fileIdentity) or ton(cur.offset) == nil then
      return fail(jerr or "缺游标", 1)
    end
    for _, ent in ipairs(tbl(body.matches) or {}) do
      local line = tbl(ent) and ent.text or ent
      local tag, rest = (is_s(line) and line or ""):match("%[TEST:([A-Z_]+)%]%s*(.*)")
      if tag == "BEGIN" and not begun and rest:match("^([^%s]+)") == suite then begun = true
      elseif begun and tag == "SCENE" then rep.scenes[#rep.scenes + 1] = rest:gsub("^=+%s*", ""):gsub("%s*=+$", "")
      elseif begun and tag == "GEOM" then rep.geom[#rep.geom + 1] = line
      elseif begun and tag == "FAIL" then fn = fn + 1
      elseif begun and tag == "SCREENSHOT_REQUEST" then
        local lb = trim(rest) ~= "" and trim(rest) or "checkpoint"
        if not seen[lb] then
          seen[lb] = true
          if not capture_shot(d, exe, p.ev_dir, lb, rep, info.shots) then return fail("检查点截图失败", 1) end
        end
      elseif begun and not ended and tag == "END" then
        local es, pt, ft = rest:match("^([^%s]+)%s*|%s*passed=(%d+)%s+failed=(%d+)")
        if es == suite then
          ended, ep, ef = true, ton(pt) or 0, ton(ft) or 1
          break
        end
      end
    end
    if ended then break end
    local ti, terr = read_trace(d, exe, sid)
    if not ti then return fail("log trace 失败：" .. str(terr), 1) end
    sync_trace(rep, ti)
    if ti.error_unknown or ti.errorCount > 0 then return fail("运行期错误", max(ti.errorCount, 1)) end
    if att < max_try then d.sleep(M.LOG_POLL_INTERVAL_MS) end
  end
  if not ended then
    capture_shot(d, exe, p.ev_dir, p.to_lb or "core_timeout", rep, info.shots)
    return fail("等待超时未收到 [TEST:END]", 1)
  end
  rep.passed, rep.suite_passed = ep, ep
  local logs_ok = true
  if not p.skip_logs then logs_ok = check_logs(d, exe, sid, p.aw, rep) end
  rep.failed = max(ef, fn, ep > 0 and 0 or 1, logs_ok and 0 or 1)
  if #rep.screenshots == 0 then
    if not capture_shot(d, exe, p.ev_dir, p.end_lb or "core_end", rep, info.shots) then
      return fail("兜底截图未落盘", 1)
    end
  end
  if not logs_ok or rep.failed > 0 then return fail("套件未通过（" .. suite .. "）", rep.failed) end
  return true, info
end

-- 多画幅矩阵编排与 PNG 尺寸校验（A3）。
local function check_a3(d, r, vp, shots)
  local first
  for _, s in ipairs(shots or {}) do
    local b = d.read_file and d.read_file(s.path)
    local png = is_s(b) and #b >= 24 and b:sub(2, 4) == "PNG"
    first = png and wh(string.unpack(">I4I4", b, 17)) or (ton(s.width) and ton(s.height) and wh(s.width, s.height))
    if first then break end
  end
  if not first then return false, "缺 PNG 尺寸" end
  r.screenshot_size = first
  local dev, cam = r.device_resolution or {}, r.camera_viewport_size or {}
  local vp_ok = vp.ratio == "Free" and near_wh(dev, vp, 1) and near_wh(cam, vp, 2)
    or (vp.ratio ~= "Free" and ratio_4x3(dev) and ratio_4x3(cam))
  if not vp_ok then return false, "A3 视口不符" end
  if not (near_wh(first, dev, 2) and near_wh(first, cam, 2)) then return false, "A3 PNG 不符" end
  return true
end

local function run_matrix(d, exe, opts, rep, ev_dir, ts)
  local scenes, serr = parse_csv(opts.scenes, "scenes")
  local viewports, verr = parse_csv(opts.viewports, "viewports")
  if not scenes or not viewports then return log_fail(d, "参数错误：" .. str(serr or verr), 2) end
  local rounds, passed_r, root_p, aw = {}, 0, norm_root(d.repo_root), opts.allow_warnings == true
  rep.rounds, rep.scenes, rep.viewports = rounds, scenes, viewports

  local function run_round(vp, sc, r)
    local stopped, idle = stop_play(d, exe, ts)
    if not stopped or not idle then return "stop/空闲失败" end
    local sr, set_err = exec_plat(d, exe, "editor", build_viewport_code(vp))
    local vwh, rt = tbl(sr) and wh(sr.width, sr.height), tbl(sr) and str(sr.ratio or "") or ""
    if set_err or not pos_wh(vwh) or (vp.ratio == "Ratio4X3" and not rt:find("Ratio4X3", 1, true))
      or (vp.ratio == "Free" and not near_wh(vwh, vp, 1)) then return "画幅切换失败：" .. vp.label end
    local sid, _, st_err = start_session(d, exe, { no_restart = false }, idle, ts)
    r.play_session = sid
    if st_err then return st_err end
    if not check_logs(d, exe, sid, aw, r) then return "启动期日志未通过" end
    local mode_ok, s_gm = check_build_mode(d, exe, opts, r)
    local ri = tbl(exec_client(d, exe, RESOLUTION_CODE))
    if ri then
      r.device_resolution, r.root_size = wh(ri.device_width, ri.device_height), wh(ri.root_width, ri.root_height)
      r.camera_viewport_size = wh(ri.camera_width, ri.camera_height)
    end
    if not mode_ok then return "双端构建开关失败" end
    if s_gm == false and DEV_ONLY[sc] then return "场景 " .. sc .. " 需开发构建" end
    if not (pos_wh(r.device_resolution) and pos_wh(r.camera_viewport_size)) then return "分辨率读取失败" end
    if not poll_client(d, exe, math.min(max(ts, 0.2), 10), 200, UI_ROOT_READY_CODE) then return "UI 根未就绪" end
    local sok, sinfo = run_playtest(d, exe, { script = root_p .. "/client/test/ui/" .. sc .. "_playtest.lua",
      sid = sid, suite = SUITES[sc], ts = ts, aw = aw, rep = r, ev_dir = ev_dir, skip_logs = true,
      end_lb = vp.label .. "-" .. sc .. "-end", to_lb = vp.label .. "-" .. sc .. "-timeout" })
    if not sok then return sinfo and sinfo.err or "自测失败" end
    local a3_ok, a3_err = check_a3(d, r, vp, sinfo and sinfo.shots)
    if not a3_ok then return a3_err end
  end

  for _, vp in ipairs(viewports) do
    for _, sc in ipairs(scenes) do
      local r = new_report({ viewport = vp.label, scene = sc, status = "running" })
      rounds[#rounds + 1] = r
      r.error = run_round(vp, sc, r)
      r.final_logs_ok = false
      if r.play_session then r.final_logs_ok = check_logs(d, exe, r.play_session, aw, r) end
      if r.play_session and not r.final_logs_ok and not r.error then r.error = "终态日志超标" end
      r.stop_ok = stop_play(d, exe, ts)
      local ok = r.error == nil and r.stop_ok and r.final_logs_ok and r.failed == 0
      r.failed, r.ok, r.status = ok and 0 or max(r.failed, 1), ok, ok and "passed" or "failed"
      if ok then passed_r = passed_r + 1 end
      rep.passed, rep.failed = rep.passed + r.passed, rep.failed + r.failed
      rep.summary.errorCount = rep.summary.errorCount + (r.summary.errorCount or 0)
      rep.summary.warningCount = rep.summary.warningCount + (r.summary.warningCount or 0)
      for _, k in ipairs({ "geom", "screenshots" }) do
        for _, v in ipairs(r[k]) do rep[k][#rep[k] + 1] = v end
      end
      for _, k in ipairs({ "errors", "warnings" }) do
        for _, it in ipairs(r[k]) do
          local e = { viewport = r.viewport, scene = r.scene }
          if tbl(it) then
            for fk, fv in pairs(it) do e[fk] = fv end
          else
            e.message = str(it)
          end
          rep[k][#rep[k] + 1] = e
        end
      end
    end
  end
  return (passed_r == #rounds and #rounds > 0 and rep.failed == 0) and 0 or 1
end

function M.create_perf_host()
  return {
    call_cli = call_cli,
    decode_json = decode_json,
    query_status = cli_status,
    is_outcome_unknown = is_outcome_unknown,
    wait_until_playing = wait_until_playing,
    wait_until_mounted = function(d, exe, ts)
      return poll_client(d, exe, ton(ts) or 120, M.MOUNT_POLL_INTERVAL_MS, MOUNT_CODE)
    end,
    exec_platform = exec_plat,
    sample_tick = function(d, exe)
      local tick, err = exec_client(d, exe, TICK_CODE)
      if is_n(tick) then return tick end
      return nil, err or "latest_tick 非数字"
    end,
    read_trace = read_trace,
    capture_screenshot = capture_shot,
    stop_play = stop_play,
  }
end

function M.run(d, opts, env)
  opts = opts or {}
  local ts, aw = ton(opts.timeout) or 120, opts.allow_warnings == true
  d = make_deps(d, env)
  if opts.editor_instance ~= nil then d.editor_instance = opts.editor_instance end
  local repo_root = norm_root(d.repo_root)
  if opts.clean_evidence ~= nil then
    if not valid_stamp(opts.clean_evidence) then return 2 end
    local target = repo_root .. "/evidence/playtest-" .. opts.clean_evidence
    if not non_empty(d.read_file(target .. "/report.json")) then return 1 end
    return d.remove(target) == true and 0 or 1
  end

  local ev_dir = unique_path(repo_root .. "/evidence/playtest-" .. sanitize_name(d.now()), "", function(p)
    return d.path_exists(p) or d.file_size(p .. "/report.json") ~= nil
  end)
  d.ensure_dir(ev_dir)
  local rep = new_report({ schema = "se-snake100.smoke-report/v1", tier = opts.tier or "quick" })

  local function mark(ok_flag)
    if ok_flag then
      rep.passed = rep.passed + 1
    else
      rep.failed = rep.failed + 1
    end
    return ok_flag
  end
  local function step_if(cond, fn, ...)
    if not cond then return true end
    return mark(fn(...))
  end

  local function finish(code)
    rep.status = rep.status == "skipped" and "skipped" or (code == 0 and "passed" or "failed")
    rep.ok = code == 0 and rep.status ~= "skipped"
    d.ensure_dir(ev_dir)
    if d.write_file(ev_dir .. "/report.json", enc(rep)) ~= true then
      code, rep.ok = code == 0 and 1 or code, false
    end
    return code
  end

  local ok_loc, exe = pcall(d.locate)
  if not ok_loc or not non_empty(exe) then return 3 end
  local initial, status_err = cli_status(d, exe)
  if not initial then return log_fail(d, status_err, finish(1)) end

  local started_by_run, code = false
  local function run_standard()
    local sid, started, start_err = start_session(d, exe, opts, initial, ts)
    started_by_run, rep.play_session = started, sid
    if not mark(start_err == nil) then return 1 end
    local t1 = exec_client(d, exe, TICK_CODE)
    if not mark(is_n(t1)) then return 1 end
    d.sleep(M.TICK_INTERVAL_MS)
    local t2 = exec_client(d, exe, TICK_CODE)
    if not mark(is_n(t2) and t2 > t1) then return 1 end
    rep.geom[#rep.geom + 1] = "latest_tick " .. str(t1) .. " -> " .. str(t2)
    local mode_ok, s_gm = check_build_mode(d, exe, opts, rep)
    if not mark(mode_ok) then return 1 end
    if not step_if(s_gm == false, check_prod_boundary, d, exe, ts, rep) then return 1 end
    if not step_if(opts.release_check, check_goods, d, exe, rep) then return 1 end
    if opts.tier == "core" then
      local sok = run_playtest(d, exe, { script = repo_root .. "/client/test/ui/core_live_playtest.lua",
        sid = sid, suite = "core_live_playtest", ts = ts, aw = aw, rep = rep, ev_dir = ev_dir })
      return sok and 0 or 1
    end
    if not step_if(opts.screenshot, capture_shot, d, exe, ev_dir, "quick_gate", rep) then return 1 end
    if not mark(check_logs(d, exe, sid, aw, rep)) then return 1 end
    d.log("实机试玩冒烟通过")
    return 0
  end

  if opts.tier == "pointer" then
    local host = { start_session = start_session, stop_play = stop_play, exec_client = exec_client,
      check_logs = check_logs, check_build_mode = check_build_mode,
      decode_json = decode_json, poll_until = poll_until }
    local pctx = { report = rep, evidence_dir = ev_dir, timeout = ts, exe = exe, initial = initial }
    code = pointer.run(d, opts, host, pctx)
  elseif opts.tier == "matrix" then
    code = run_matrix(d, exe, opts, rep, ev_dir, ts)
  else
    code = run_standard()
  end

  if opts.tier == "core" and started_by_run then
    rep.stop_ok = stop_play(d, exe, ts)
    if not rep.stop_ok and code == 0 then code = 1 end
  end
  return finish(code)
end

function M.main(args, env)
  local opts, err = M.parse_args(args or {})
  if not opts then
    io.stderr:write("smoke: " .. str(err) .. "\n" .. M.usage())
    return 2
  end
  if opts.help then
    io.write(M.usage())
    return 0
  end
  return M.run(nil, opts, env)
end

return M
