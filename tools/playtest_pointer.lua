-- 桌面真实指针抽检：纯函数负责坐标/路径/朝向与松手判定，外部 pwsh 脚本负责真实 Win32 输入。
local dkjson = require("dkjson")
local probes = require("tools.playtest_probes")

local M = {}

M.DEFAULT_BASIS = { right_x = -1, right_z = 0, look_x = 0, look_z = -1 }
M.POLL_INTERVAL_MS = 250
M.TURN_SETTLE_MS = 450
M.RELEASE_SETTLE_MS = 350
M.RELEASE_CONFIRM_MS = 250

local SKIP_CODES = {
  "CROSS_DESKTOP_UNREACHABLE", "VIRTUAL_DISPLAY_NO_SURFACE", "NO_CLIENT_WINDOW",
  "WINDOW_MINIMIZED", "ZERO_VIEWPORT",
}
local SKIP_CODE_SET = {}
for _, code in ipairs(SKIP_CODES) do SKIP_CODE_SET[code] = true end

local function is_finite(value)
  return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function clamp(value, lo, hi)
  return math.max(lo, math.min(hi, value))
end

local function round_int(value)
  return math.floor(value + 0.5)
end

function M.wrap_angle(angle)
  if not is_finite(angle) then return nil end
  while angle > math.pi do angle = angle - 2 * math.pi end
  while angle < -math.pi do angle = angle + 2 * math.pi end
  return angle
end

function M.signed_angle_diff(from_rad, to_rad)
  if not is_finite(from_rad) or not is_finite(to_rad) then return nil end
  return M.wrap_angle(to_rad - from_rad)
end

function M.ui_to_viewport(ui_x, ui_y, geom)
  local vx = ui_x * (geom.vp_w / geom.root_w)
  local vy = (geom.root_h - ui_y) * (geom.vp_h / geom.root_h)
  return vx, vy
end

function M.viewport_to_screen(vx, vy, viewport_screen, dpi_scale)
  local scale_x, scale_y = 1, 1
  if type(dpi_scale) == "number" then
    scale_x, scale_y = dpi_scale, dpi_scale
  elseif type(dpi_scale) == "table" then
    scale_x = tonumber(dpi_scale.x) or 1
    scale_y = tonumber(dpi_scale.y) or 1
  end
  return (viewport_screen.left or 0) + vx * scale_x, (viewport_screen.top or 0) + vy * scale_y
end

function M.ui_to_screen(ui_x, ui_y, geom)
  local vx, vy = M.ui_to_viewport(ui_x, ui_y, geom)
  local rect = geom.viewport_screen
  local scale_x = tonumber(geom.dpi_scale_x) or ((rect.width and geom.vp_w) and (rect.width / geom.vp_w)) or 1
  local scale_y = tonumber(geom.dpi_scale_y) or ((rect.height and geom.vp_h) and (rect.height / geom.vp_h)) or 1
  return M.viewport_to_screen(vx, vy, rect, { x = scale_x, y = scale_y })
end

-- 官方 ConvertUIToScreenPosition 分数坐标优先；缺失时回退 UI 左下原点像素坐标 + 显式 DPI 比例。
function M.ui_to_screen_point(ui_x, ui_y, geom, node)
  local fx = type(node) == "table" and tonumber(node.ui_fx) or nil
  local fy = type(node) == "table" and tonumber(node.ui_fy) or nil
  if fx and fy then
    local rect = geom.viewport_screen or {}
    return (tonumber(rect.left) or 0) + fx * (tonumber(rect.width) or 0),
      (tonumber(rect.top) or 0) + fy * (tonumber(rect.height) or 0)
  end
  return M.ui_to_screen(ui_x, ui_y, geom)
end

function M.screen_to_sendinput(screen_x, screen_y, virtual_screen)
  local w = math.max(2, tonumber(virtual_screen.width) or 1)
  local h = math.max(2, tonumber(virtual_screen.height) or 1)
  local nx = round_int((screen_x - (virtual_screen.left or 0)) * 65535 / (w - 1))
  local ny = round_int((screen_y - (virtual_screen.top or 0)) * 65535 / (h - 1))
  return clamp(nx, 0, 65535), clamp(ny, 0, 65535)
end

function M.sendinput_path(screen_points, virtual_screen)
  local out = {}
  for i, point in ipairs(screen_points or {}) do
    local nx, ny = M.screen_to_sendinput(point.x, point.y, virtual_screen)
    out[i] = { x = nx, y = ny }
  end
  return out
end

function M.build_drag_path(center_x, center_y, radius, dir_x, dir_y, opts)
  opts = opts or {}
  local len = math.sqrt(dir_x * dir_x + dir_y * dir_y)
  local ux, uy = (len > 1e-9 and dir_x / len or 1), (len > 1e-9 and dir_y / len or 0)
  local distance = tonumber(opts.distance) or radius * (tonumber(opts.distance_factor) or 0.7)
  local start_x = center_x + (tonumber(opts.start_offset_x) or 0)
  local start_y = center_y + (tonumber(opts.start_offset_y) or 0)
  local steps = math.max(1, math.floor(tonumber(opts.steps) or 10))
  local points = {}
  for i = 0, steps do
    local t = i / steps
    points[#points + 1] = { x = start_x + ux * distance * t, y = start_y + uy * distance * t }
  end
  return points
end

local function joystick_metrics(joystick)
  local w = tonumber(joystick.size or joystick.w) or 120
  local cx = tonumber(joystick.cx)
  if cx == nil and joystick.x ~= nil then cx = tonumber(joystick.x) + w * 0.5 end
  local cy = tonumber(joystick.cy)
  if cy == nil and joystick.y ~= nil then cy = tonumber(joystick.y) + w * 0.5 end
  return cx or 0, cy or 0, w
end

function M.orthogonal_drag_paths(joystick, opts)
  local cx, cy, size = joystick_metrics(joystick)
  local radius = size * 0.5
  return {
    right = M.build_drag_path(cx, cy, radius, 1, 0, opts),
    up = M.build_drag_path(cx, cy, radius, 0, 1, opts),
  }
end

function M.alternate_drag_path(joystick, dir_x, dir_y, opts)
  local cx, cy, size = joystick_metrics(joystick)
  local radius = size * 0.5
  local merged = {}
  for k, v in pairs(opts or {}) do merged[k] = v end
  merged.start_offset_x = merged.start_offset_x or (-0.25 * radius)
  merged.start_offset_y = merged.start_offset_y or (0.2 * radius)
  merged.distance = merged.distance or (0.5 * radius)
  return M.build_drag_path(cx, cy, radius, dir_x or 1, dir_y or 0, merged)
end

function M.expected_drag_heading(drag_dx, drag_dy, basis)
  local b = basis or M.DEFAULT_BASIS
  local wx = (tonumber(b.right_x) or -1) * drag_dx + (tonumber(b.look_x) or 0) * drag_dy
  local wz = (tonumber(b.right_z) or 0) * drag_dx + (tonumber(b.look_z) or -1) * drag_dy
  return math.atan(wz, wx), wx, wz
end

function M.evaluate_drag_turn(before_heading, after_heading, drag_dx, drag_dy, basis, opts)
  if not is_finite(before_heading) or not is_finite(after_heading) then
    return false, { reason = "缺少有效蛇头朝向" }
  end
  opts = opts or {}
  local min_turn = tonumber(opts.min_turn_rad) or 0.2
  -- C4：最终朝向与目标相机投影方向的角差必须有硬上限，禁止“只朝对的方向偏一点”蒙混过关。
  local max_final_error = tonumber(opts.max_final_error_rad) or 0.75
  local expected_heading = M.expected_drag_heading(drag_dx, drag_dy, basis)
  local delta = M.signed_angle_diff(before_heading, after_heading)
  local expected_delta = M.signed_angle_diff(before_heading, expected_heading)
  local error_before = math.abs(expected_delta)
  local error_after = math.abs(M.signed_angle_diff(after_heading, expected_heading))
  local final_ok = error_after <= max_final_error
  local moved_ok = math.abs(delta) >= min_turn
    or (error_before <= max_final_error and error_after <= error_before + 0.03)
  local ok = final_ok and moved_ok
  return ok, {
    signed_diff = delta, expected_heading = expected_heading, expected_delta = expected_delta,
    error_before = error_before, error_after = error_after, max_final_error_rad = max_final_error,
  }
end

local function sample_knob(sample)
  local dx = tonumber(sample.knob_dx or sample.knob_offset_x)
  local dy = tonumber(sample.knob_dy or sample.knob_offset_y)
  local size = tonumber(sample.joystick_size) or (type(sample.joystick) == "table" and tonumber(sample.joystick.w)) or 120
  return dx, dy, size
end

function M.check_release_centering(sample_a, sample_b, opts)
  if type(sample_a) ~= "table" or type(sample_b) ~= "table" then return false, "缺少松手后的两次采样" end
  opts = opts or {}
  local ax, ay, size_a = sample_knob(sample_a)
  local bx, by = sample_knob(sample_b)
  if ax == nil or ay == nil or bx == nil or by == nil then return false, "缺少摇杆圆点位置" end
  local size = size_a > 0 and size_a or (tonumber(opts.joystick_size) or 120)
  local tolerance = tonumber(opts.knob_tolerance_ui) or math.max(2, size * 0.04)
  if math.sqrt(ax * ax + ay * ay) > tolerance or math.sqrt(bx * bx + by * by) > tolerance then
    return false, "松手后摇杆圆点未回到居中容差内"
  end
  local ha, hb = tonumber(sample_a.heading_rad), tonumber(sample_b.heading_rad)
  if ha == nil or hb == nil then return false, "松手后缺少连续朝向采样" end
  if math.abs(M.signed_angle_diff(ha, hb)) > (tonumber(opts.heading_still_rad) or 0.04) then
    return false, "松手后蛇头朝向仍持续偏转"
  end
  return true
end

function M.is_revive_joystick_hidden(state)
  return type(state) == "table" and state.mode == "ReviveWaiting"
    and type(state.joystick) == "table" and state.joystick.visible == false
end

function M.judge_revive_drag(revive_sample, held_sample, drag_dx, drag_dy, basis, opts)
  opts = opts or {}
  if not M.is_revive_joystick_hidden(revive_sample) then return false, { reason = "阵亡等待期摇杆未隐藏" } end
  if type(held_sample) ~= "table" or type(held_sample.joystick) ~= "table" or not held_sample.joystick.visible then
    return false, { reason = "复活回 HUD 后摇杆未显示" }
  end
  local kx, ky, size = sample_knob(held_sample)
  local knob_offset = kx and ky and math.sqrt(kx * kx + ky * ky) or 0
  if knob_offset < (tonumber(opts.min_knob_offset_ui) or math.max(2, size * 0.03)) then
    return false, { reason = "另一落点拖拽后摇杆圆点未响应" }
  end
  local before = tonumber(opts.before_heading) or tonumber(held_sample.heading_before_rad)
  local ok, detail = M.evaluate_drag_turn(before, tonumber(held_sample.heading_rad), drag_dx, drag_dy, basis, opts)
  detail.knob_offset = knob_offset
  return ok, detail
end

local function skip_decision(diag, reason)
  return { status = "skipped", diagnostic = tostring(diag), reason = tostring(reason or diag) }
end

local function code_from_text(text)
  local s = tostring(text or "")
  for _, candidate in ipairs(SKIP_CODES) do
    if s:find(candidate, 1, true) then return candidate end
  end
  return nil
end

local function fail_decision(diag, reason)
  return { status = "failed", diagnostic = tostring(diag), reason = tostring(reason or diag) }
end

function M.evaluate_probe(probe, exit_code, stderr)
  local non_zero = type(exit_code) == "number" and exit_code ~= 0
  if type(probe) == "string" then
    local diag = code_from_text(probe .. " " .. tostring(stderr or ""))
    if diag then return skip_decision(diag, probe) end
    return fail_decision("PROBE_INVALID_JSON", "probe 未返回合法 JSON 或脚本异常（退出码 " .. tostring(exit_code) .. "）")
  end
  if type(probe) ~= "table" then
    return fail_decision("PROBE_INVALID_JSON", "probe 返回为空或非表")
  end
  local code = (type(probe.code) == "string" and probe.code) or (type(probe.diagnostic) == "string" and probe.diagnostic)
  -- J6/C16：只有白名单环境不可达码允许 skipped（退出码 0）；POINTER_SCRIPT_ERROR/崩溃/非零退出必须失败。
  if code and SKIP_CODE_SET[code] then
    return skip_decision(code, probe.reason or probe.error or stderr or code)
  end
  if non_zero then
    return fail_decision(code or "PROBE_NONZERO_EXIT", "probe 非零退出（退出码 " .. tostring(exit_code) .. "）：" .. tostring(stderr or probe.reason or ""))
  end
  if probe.ok ~= true then
    return fail_decision(code or "POINTER_SCRIPT_ERROR", probe.reason or probe.error or stderr or "probe 返回 ok~=true")
  end
  if probe.minimized == true or probe.is_iconic == true then
    return skip_decision("WINDOW_MINIMIZED", probe.reason or "桌面编辑器主窗口已最小化")
  end
  if probe.visible == false then
    return skip_decision("NO_CLIENT_WINDOW", probe.reason or "编辑器主窗口当前不可见")
  end
  local vp = probe.viewport_screen
  if type(vp) ~= "table" or (tonumber(vp.width) or 0) <= 0 or (tonumber(vp.height) or 0) <= 0 then
    return skip_decision("ZERO_VIEWPORT", probe.reason or "未找到非零尺寸的可见游戏视口矩形")
  end
  vp.left = tonumber(vp.left) or 0
  vp.top = tonumber(vp.top) or 0
  local vs = probe.virtual_screen
  if type(vs) ~= "table" or (tonumber(vs.width) or 0) <= 0 then vs = { left = 0, top = 0, width = 65535, height = 65535 } end
  return { status = "ready", viewport = vp, virtual_screen = vs, hwnd = tonumber(probe.hwnd), probe = probe }
end

local function node_ok_for_click(node)
  return type(node) == "table" and node.exists ~= false and node.visible == true and is_finite(tonumber(node.cx)) and is_finite(tonumber(node.cy))
end

local function knob_distance(sample)
  if type(sample) ~= "table" then return 0 end
  local kx, ky = sample_knob(sample)
  return (kx and ky) and math.sqrt(kx * kx + ky * ky) or 0
end

function M.run(deps, opts, host, ctx)
  opts = opts or {}
  local report = ctx.report
  local pointer_report = { status = "running", steps = {}, actions = {}, allow_warnings = opts.allow_warnings == true }
  report.pointer = pointer_report
  local timeout_seconds = tonumber(opts.timeout) or tonumber(ctx.timeout) or 120
  local root_path = tostring(deps.repo_root or "."):gsub("\\", "/"):gsub("/+$", "")
  local script_path = root_path .. "/tools/pointer_input.ps1"

  local function mark_skipped(diag, reason)
    pointer_report.status = "skipped"
    pointer_report.diagnostic = diag
    pointer_report.reason = reason
    report.status = "skipped"
    report.skipped = true
    deps.log("桌面真实指针抽检跳过（" .. tostring(diag) .. "）：" .. tostring(reason) .. "；不回退任何信号直调")
    return 0
  end

  local ok_pw, pwsh = pcall(deps.locate_pwsh)
  if not ok_pw or type(pwsh) ~= "string" or pwsh == "" then
    return mark_skipped("PWSH_UNAVAILABLE", "找不到 pwsh，无法运行外部桌面窗口探针")
  end

  local probe_code, probe_out, probe_err = deps.capture_split({
    argv = { pwsh, "-NoProfile", "-File", script_path, "probe" },
  })
  local probe_body = type(probe_out) == "string" and host.decode_json(probe_out) or nil
  local decision = M.evaluate_probe(probe_body or probe_out, probe_code, probe_err)
  if decision.status == "skipped" then return mark_skipped(decision.diagnostic, decision.reason) end
  if decision.status == "failed" then
    pointer_report.status = "failed"
    pointer_report.diagnostic = decision.diagnostic
    pointer_report.reason = decision.reason
    report.failed = math.max(report.failed, 1)
    deps.log("桌面真实指针抽检探针失败（非环境白名单）：" .. tostring(decision.reason))
    return 1
  end

  pointer_report.viewport_screen = decision.viewport
  pointer_report.virtual_screen = decision.virtual_screen
  local ok_loc, exe = pcall(deps.locate)
  if not ok_loc or type(exe) ~= "string" or exe == "" then
    pointer_report.status = "failed"
    pointer_report.reason = "找不到 editor-cli"
    return 3
  end

  local session_id = nil
  local started_by_run = false
  local mouse_held = false

  local function call_external(action, screen_points, no_release)
    local argv = { pwsh, "-NoProfile", "-File", script_path, action }
    if decision.hwnd and decision.hwnd > 0 then
      argv[#argv + 1] = "-Hwnd"
      argv[#argv + 1] = tostring(round_int(decision.hwnd))
    end
    if screen_points then
      local pixel_points = {}
      for i, p in ipairs(screen_points) do pixel_points[i] = { x = round_int(p.x), y = round_int(p.y) } end
      argv[#argv + 1] = "-PointsJson"
      argv[#argv + 1] = dkjson.encode(pixel_points)
      argv[#argv + 1] = "-NormPointsJson"
      argv[#argv + 1] = dkjson.encode(M.sendinput_path(pixel_points, decision.virtual_screen))
    end
    if no_release then argv[#argv + 1] = "-NoRelease" end
    local code, out = deps.capture_split({ argv = argv })
    local decoded = type(out) == "string" and host.decode_json(out) or nil
    -- J7/C1：外部动作必须返回合法 JSON table 且 decoded.ok == true，非 JSON 输出绝不视为成功。
    local ok = code == 0 and type(decoded) == "table" and decoded.ok == true
    pointer_report.actions[#pointer_report.actions + 1] = {
      action = action, ok = ok, point_count = screen_points and #screen_points or 0,
    }
    return ok, decoded
  end

  local function release_pointer()
    if not mouse_held then return true end
    local ok = call_external("release", nil, false)
    if ok then mouse_held = false end
    return ok
  end

  local function sample_state()
    local value = host.exec_client(deps, exe, probes.POINTER_STATE_CODE)
    return type(value) == "table" and value or nil
  end

  local function wait_state(predicate)
    local max_attempts = math.max(1, math.ceil(timeout_seconds * 1000 / M.POLL_INTERVAL_MS))
    local last = nil
    for attempt = 1, max_attempts do
      local state = sample_state()
      if state then
        last = state
        if predicate(state) then return state end
      end
      if attempt < max_attempts then deps.sleep(M.POLL_INTERVAL_MS) end
    end
    return nil, last
  end

  local function mark_step(name, ok, detail)
    local entry = { ok = ok == true }
    if type(detail) == "table" then
      for k, v in pairs(detail) do
        if type(v) ~= "table" then entry[k] = v end
      end
    elseif detail ~= nil then
      entry.reason = tostring(detail)
    end
    pointer_report.steps[name] = entry
    if ok then report.passed = report.passed + 1 else report.failed = report.failed + 1 end
    deps.log(string.format("指针抽检步骤 %s：%s%s", name, ok and "通过" or "失败", entry.reason and ("（" .. entry.reason .. "）") or ""))
    return entry
  end

  local function map_geom(state)
    return {
      root_w = state.root_w, root_h = state.root_h, vp_w = state.vp_w, vp_h = state.vp_h,
      viewport_screen = decision.viewport,
      dpi_scale_x = state.dpi_scale_x or decision.probe.dpi_scale_x,
      dpi_scale_y = state.dpi_scale_y or decision.probe.dpi_scale_y,
    }
  end

  local function ui_to_screen_point(ui_x, ui_y, state, node)
    local sx, sy = M.ui_to_screen_point(ui_x, ui_y, map_geom(state), node)
    return { x = sx, y = sy }
  end

  local function ui_path_to_screen(ui_points, state)
    local out = {}
    for i, p in ipairs(ui_points) do out[i] = ui_to_screen_point(p.x, p.y, state) end
    return out
  end

  local function basis_of(state)
    if type(state) == "table" and type(state.camera_basis) == "table" then return state.camera_basis end
    return M.DEFAULT_BASIS
  end

  local function execute_flow()
    local initial = host.query_status(deps, exe)
    if not initial then pointer_report.reason = "status 查询失败"; return 1 end
    local in_runtime = initial.in_game_runtime == true
    if opts.no_restart and in_runtime then
      session_id = host.wait_until_playing(deps, exe, timeout_seconds, nil)
    else
      local action = in_runtime and "restart" or "start"
      local play_timeout = tostring(math.max(30, math.ceil(timeout_seconds)))
      local code, out, err = host.call_cli(deps, exe, { "play", action, "--json", "--timeout", play_timeout })
      if code ~= 0 and not host.is_outcome_unknown(out) then
        pointer_report.reason = "play 启动失败：" .. tostring(err or out)
        report.failed = math.max(report.failed, 1)
        return 1
      end
      started_by_run = true
      session_id = host.wait_until_playing(deps, exe, timeout_seconds, initial.play_session)
    end
    if not session_id then pointer_report.reason = "未确认新 play_session"; report.failed = math.max(report.failed, 1); return 1 end
    report.play_session = session_id
    pointer_report.play_session = session_id
    if not host.wait_until_mounted(deps, exe, timeout_seconds) then
      pointer_report.reason = "客户端未挂载"; report.failed = math.max(report.failed, 1); return 1
    end
    if not host.check_logs(deps, exe, session_id, opts.allow_warnings == true, report) then
      pointer_report.reason = "启动期日志检查失败"; report.failed = math.max(report.failed, 1); return 1
    end

    local mode_holder = {}
    local mode_ok = host.check_build_mode(deps, exe, { expect_mode = opts.expect_mode or "dev", tier = "pointer" }, mode_holder)
    pointer_report.mode = mode_holder.mode
    if not mode_ok then pointer_report.reason = "指针抽检需要双端开发构建 DevGM（quick.kill 依赖）"; report.failed = math.max(report.failed, 1); return 1 end

    local s0 = sample_state()
    if not s0 or not node_ok_for_click(s0.color_button) then
      mark_step("color_click", false, "选色按钮不可见或无几何"); return 1
    end
    local color_point = ui_to_screen_point(s0.color_button.cx, s0.color_button.cy, s0, s0.color_button)
    local clicked = call_external("click", { color_point }, false)
    local entered = clicked and wait_state(function(s) return s.mode == "HUD" and s.has_snake == true end)
    if not entered then mark_step("color_click", false, "真实指针点击选色后未进入 HUD"); return 1 end
    mark_step("color_click", true, { mode = entered.mode, has_snake = entered.has_snake })
    local immortal = host.exec_client(deps, exe, probes.POINTER_IMMORTAL_CODE)
    pointer_report.immortal_sent = type(immortal) == "table" and immortal.sent == true
    if not pointer_report.immortal_sent then
      mark_step("immortal_preset", false, "无敌预置 GM 发送失败（POINTER_IMMORTAL_CODE sent~=true）")
      return 1
    end
    mark_step("immortal_preset", true, { sent = true })
    -- 桌面单鼠标边界声明：仅验证单指针换落点重拖，不声称覆盖多指 TouchID 硬件隔离。
    pointer_report.input_boundary = "Win32 单一系统鼠标指针（非多 TouchID 硬件触点测试）"

    local joy_state = sample_state() or entered
    local joy_geo = joy_state.joystick
    local joy_desc = { cx = joy_geo.cx, cy = joy_geo.cy, size = joy_geo.w }
    local ortho = M.orthogonal_drag_paths(joy_desc, { steps = 10, distance_factor = 0.7 })
    local plan = {
      { turn_step = "turn_right", release_step = "release_right", key = "right", dx = 1, dy = 0 },
      { turn_step = "turn_up", release_step = "release_up", key = "up", dx = 0, dy = 1 },
    }
    for _, item in ipairs(plan) do
      local before = sample_state()
      if not before or before.heading_rad == nil then mark_step(item.turn_step, false, "拖拽前缺少朝向"); return 1 end
      local screen_pts = ui_path_to_screen(ortho[item.key], before)
      if not call_external("drag", screen_pts, true) then mark_step(item.turn_step, false, "外部拖拽命令失败"); return 1 end
      mouse_held = true
      deps.sleep(M.TURN_SETTLE_MS)
      local held = sample_state()
      local turn_ok, info = M.evaluate_drag_turn(before.heading_rad, held and held.heading_rad, item.dx, item.dy, basis_of(held or before))
      info.knob_offset = knob_distance(held)
      info.before_heading = before.heading_rad
      info.after_heading = held and held.heading_rad or nil
      if not turn_ok then mark_step(item.turn_step, false, info); return 1 end
      mark_step(item.turn_step, true, info)
      if not release_pointer() then mark_step(item.release_step, false, "外部鼠标抬起命令失败"); return 1 end
      deps.sleep(M.RELEASE_SETTLE_MS)
      local r1 = sample_state()
      deps.sleep(M.RELEASE_CONFIRM_MS)
      local r2 = sample_state()
      local center_ok, center_reason = M.check_release_centering(r1 or {}, r2 or {})
      mark_step(item.release_step, center_ok, center_reason or { knob_offset = knob_distance(r2) })
      if not center_ok then return 1 end
    end

    local kill_res = host.exec_client(deps, exe, probes.POINTER_KILL_CODE)
    if type(kill_res) ~= "table" or kill_res.sent ~= true then
      mark_step("revive_hidden", false, "GM quick.kill 指令发送失败"); return 1
    end
    local revive_sample = wait_state(M.is_revive_joystick_hidden)
    mark_step("revive_hidden", revive_sample ~= nil, { mode = revive_sample and revive_sample.mode or nil })
    if not revive_sample then return 1 end

    local free_sample = wait_state(function(s)
      return s.revive_available_free == true and node_ok_for_click(s.revive_free) and s.revive_free.touch_enabled == true
    end)
    if not free_sample then mark_step("revive_return", false, "免费复活等待超时"); return 1 end
    local free_point = ui_to_screen_point(free_sample.revive_free.cx, free_sample.revive_free.cy, free_sample, free_sample.revive_free)
    local free_clicked = call_external("click", { free_point }, false)
    local revived = free_clicked and wait_state(function(s) return s.mode == "HUD" and s.has_snake == true end) or nil
    mark_step("revive_return", revived ~= nil, { mode = revived and revived.mode or nil })
    if not revived then return 1 end

    local hud_before = sample_state()
    if not hud_before or hud_before.heading_rad == nil or not node_ok_for_click(hud_before.joystick) then
      mark_step("alternate_drag", false, "复活后缺少摇杆几何或朝向"); return 1
    end
    local alt_ui = M.alternate_drag_path({ cx = hud_before.joystick.cx, cy = hud_before.joystick.cy, size = hud_before.joystick.w }, 1, 0, { steps = 10 })
    local alt_screen = ui_path_to_screen(alt_ui, hud_before)
    if not call_external("drag", alt_screen, true) then mark_step("alternate_drag", false, "换点拖拽外部命令失败"); return 1 end
    mouse_held = true
    deps.sleep(M.TURN_SETTLE_MS)
    local alt_held = sample_state()
    local alt_ok, alt_info = M.judge_revive_drag(revive_sample, alt_held, 1, 0, basis_of(alt_held or hud_before), { before_heading = hud_before.heading_rad })
    alt_info.before_heading = hud_before.heading_rad
    alt_info.after_heading = alt_held and alt_held.heading_rad or nil
    mark_step("alternate_drag", alt_ok, alt_info)
    if not alt_ok then return 1 end

    local last_release_ok = release_pointer()
    deps.sleep(M.RELEASE_SETTLE_MS)
    local rr1 = sample_state()
    deps.sleep(M.RELEASE_CONFIRM_MS)
    local rr2 = sample_state()
    local rr_ok, rr_reason = M.check_release_centering(rr1 or {}, rr2 or {})
    if not last_release_ok then rr_reason = "最后一次外部 release_pointer 命令失败" end
    mark_step("revive_release", rr_ok and last_release_ok, rr_reason)
    return (rr_ok and last_release_ok) and 0 or 1
  end

  local code = execute_flow()
  if session_id then
    local logs_ok = host.check_logs(deps, exe, session_id, opts.allow_warnings == true, report)
    pointer_report.final_logs_ok = logs_ok
    if not logs_ok and code == 0 then code = 1 end
  end
  local released_ok = release_pointer()
  pointer_report.mouse_released = released_ok and not mouse_held
  local stop_ok = true
  if started_by_run then stop_ok = host.stop_play(deps, exe, timeout_seconds); pointer_report.stop_ok = stop_ok end
  if (not released_ok or not stop_ok) and code == 0 then code = 1 end
  if code ~= 0 then report.failed = math.max(report.failed, 1) end
  pointer_report.status = code == 0 and "passed" or "failed"
  deps.log(string.format("桌面真实指针抽检结束：status=%s session=%s 步骤通过/失败=%d/%d",
    pointer_report.status, tostring(session_id), report.passed, report.failed))
  return code
end

return M
