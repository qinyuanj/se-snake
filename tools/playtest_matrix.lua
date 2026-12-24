-- 多画幅界面矩阵编排：复用运行器注入的会话、脚本轮询、日志游标、日志洁净与截图接缝。
local probes = require("tools.playtest_probes")

local M = {}

M.SCENES = { "color", "hud", "gm", "leaderboard", "revive" }
M.VIEWPORT_PRESETS = { ["4x3"] = "Ratio4X3" }
M.DEFAULT_VIEWPORTS_CSV = "4x3,1280x720"

local SCENE_SET = {}
for _, name in ipairs(M.SCENES) do SCENE_SET[name] = true end

-- 场景脚本与精确 [TEST:END] 套件名一一对应，禁止错套件或 passed=0 蒙混过关。
local SCENE_SUITE = {
  color = "color_panel", hud = "hud_panel", gm = "gm_panel",
  leaderboard = "leaderboard_panel", revive = "revive_panel",
}

-- 强依赖 DevGM 面板控件的场景：生产构建下无 gm_* 节点，必须显式报开发构建要求。
local DEV_ONLY_SCENE = { gm = true, revive = true }

local function trim(text)
  return (tostring(text):gsub("^%s+", ""):gsub("%s+$", ""))
end

local function split_csv(text)
  if type(text) ~= "string" then return nil, "CSV 参数必须是字符串" end
  if trim(text) == "" then return nil, "CSV 参数不能为空" end
  local out = {}
  for token in (text .. ","):gmatch("(.-),") do
    local clean = trim(token)
    if clean == "" then return nil, "CSV 列表含空项或末尾逗号: " .. text end
    out[#out + 1] = clean
  end
  return out
end

function M.parse_scenes(value)
  local raw
  if value == nil then
    raw = {}
    for i, name in ipairs(M.SCENES) do raw[i] = name end
  elseif type(value) == "string" then
    local list, err = split_csv(value)
    if not list then return nil, "场景列表非法：" .. tostring(err) end
    raw = list
  elseif type(value) == "table" then
    raw = value
  else
    return nil, "场景列表必须是逗号字符串或数组"
  end
  if #raw == 0 then return nil, "场景列表不能为空" end
  local out = {}
  for i, item in ipairs(raw) do
    local name = type(item) == "string" and trim(item) or ""
    if not SCENE_SET[name] then
      return nil, "未知界面场景 " .. tostring(item) .. "（仅支持 color,hud,gm,leaderboard,revive）"
    end
    out[i] = name
  end
  return out
end

local function viewport_from_text(text)
  local token = trim(text)
  if token == M.VIEWPORT_PRESETS["4x3"] or token == "4x3" then
    return { label = "4x3", kind = "ratio", ratio = "Ratio4X3", preset = "4x3" }
  end
  local w_text, h_text = token:match("^(%d+)x(%d+)$")
  if not w_text then return nil, "非法画幅格式 " .. token .. "（支持 4x3 或 WxH 如 1280x720）" end
  local width, height = tonumber(w_text), tonumber(h_text)
  if not width or not height or width <= 0 or height <= 0 or width % 1 ~= 0 or height % 1 ~= 0 then
    return nil, "画幅宽高必须是正整数 " .. token
  end
  return { label = tostring(width) .. "x" .. tostring(height), kind = "free", ratio = "Free", width = width, height = height }
end

function M.parse_viewports(value)
  local raw
  if value == nil then
    raw = { "4x3", "1280x720" }
  elseif type(value) == "string" then
    local list, err = split_csv(value)
    if not list then return nil, "画幅列表非法：" .. tostring(err) end
    raw = list
  elseif type(value) == "table" then
    raw = value
  else
    return nil, "画幅列表必须是逗号字符串或数组"
  end
  if #raw == 0 then return nil, "画幅列表不能为空" end
  local out = {}
  for i, item in ipairs(raw) do
    local spec
    if type(item) == "string" then
      local parsed, err = viewport_from_text(item)
      if not parsed then return nil, err end
      spec = parsed
    elseif type(item) == "table" then
      local parsed, err = viewport_from_text(tostring(item.label or ""))
      if not parsed then return nil, err end
      spec = parsed
    else
      return nil, "画幅条目格式非法"
    end
    out[i] = spec
  end
  return out
end

function M.build_viewport_code(spec)
  local lines = {
    "local ok_g, s = pcall(function() return editor:GetService('GameViewService') end)",
    "if not ok_g or s == nil then s = game:GetService('GameViewService') end",
  }
  if spec.ratio == "Ratio4X3" then
    lines[#lines + 1] = "s:SetViewRatio(Enums.GameViewRatio.Ratio4X3)"
  else
    lines[#lines + 1] = "s:SetViewRatio(Enums.GameViewRatio.Free)"
    lines[#lines + 1] = string.format("s:SetViewSize(%d, %d)", spec.width, spec.height)
  end
  lines[#lines + 1] = "local z = s:GetViewSize()"
  lines[#lines + 1] = "return { ratio = tostring(s:GetViewRatio()), width = z.Width or z.width or z.x, height = z.Height or z.height or z.y }"
  return table.concat(lines, "\n")
end

local function png_dimensions(deps, path)
  local body = deps.read_file and deps.read_file(path) or nil
  if type(body) ~= "string" or #body < 24 or body:sub(2, 4) ~= "PNG" then return nil end
  local function be_u32(pos)
    return ((body:byte(pos) * 256 + body:byte(pos + 1)) * 256 + body:byte(pos + 2)) * 256 + body:byte(pos + 3)
  end
  return { width = be_u32(17), height = be_u32(21) }
end

local function pair_from(res, prefix)
  local w = tonumber(res[prefix .. "_width"])
  local h = tonumber(res[prefix .. "_height"])
  return { width = w, height = h }
end

local function positive_pair(pair)
  return pair.width ~= nil and pair.height ~= nil and pair.width > 0 and pair.height > 0
end

-- 停止试玩并确认回到编辑态空闲（host.stop_play 内部已做 wait_until_idle 闭环核实）。
local function ensure_idle(deps, exe, timeout_seconds, host, status)
  if not host.stop_play(deps, exe, timeout_seconds) then
    return nil, "play stop 失败，无法回到编辑态空闲"
  end
  local current = host.query_status(deps, exe) or status
  if current and (current.in_game_runtime == false) then
    return current
  end
  return nil, "停止试玩后未回到编辑态空闲"
end

local function start_fresh_play(deps, exe, timeout_seconds, host, previous_session)
  local play_timeout = tostring(math.max(30, math.ceil(timeout_seconds)))
  local code, stdout, stderr = host.call_cli(deps, exe, { "play", "start", "--json", "--timeout", play_timeout })
  if code ~= 0 and not host.is_outcome_unknown(stdout) then
    return nil, "play start 命令失败（退出码 " .. tostring(code) .. "）：" .. tostring(stderr ~= "" and stderr or stdout):sub(1, 200)
  end
  local session_id = host.wait_until_playing(deps, exe, timeout_seconds, previous_session)
  if not session_id then return nil, "play start 后未进入新 play_session 的 playing 状态" end
  return session_id
end

-- 注入前确认 UI 根节点已生成子节点，避免冷启动面板未建好时点击空节点必败。
local function wait_ui_root_ready(deps, exe, timeout_seconds, host)
  local interval_ms = 200
  local budget_s = math.min(math.max(tonumber(timeout_seconds) or 10, 0.2), 10)
  local max_attempts = math.max(1, math.ceil(budget_s * 1000 / interval_ms))
  local last
  for attempt = 1, max_attempts do
    local res = host.exec_platform(deps, exe, "client", probes.UI_ROOT_READY_CODE)
    last = res
    if type(res) == "table" and res.ok == true then return true end
    if attempt < max_attempts then deps.sleep(interval_ms) end
  end
  return false, last
end

local function near_aspect(w, h, target)
  if not w or not h or w <= 0 or h <= 0 then return false end
  return math.abs((w / h) - target) <= 0.02
end

local function merge_annotated(target_list, source_list, round)
  for _, item in ipairs(source_list or {}) do
    local entry = {}
    if type(item) == "table" then
      for k, v in pairs(item) do entry[k] = v end
    else
      entry.message = tostring(item)
    end
    entry.viewport = round.viewport
    entry.scene = round.scene
    target_list[#target_list + 1] = entry
  end
end

local function merge_report(report, round)
  report.passed = report.passed + (round.passed or 0)
  report.failed = report.failed + (round.failed or 0)
  report.summary.errorCount = report.summary.errorCount + (round.summary.errorCount or 0)
  report.summary.warningCount = report.summary.warningCount + (round.summary.warningCount or 0)
  for _, line in ipairs(round.geom) do report.geom[#report.geom + 1] = line end
  for _, path in ipairs(round.screenshots) do report.screenshots[#report.screenshots + 1] = path end
  merge_annotated(report.errors, round.errors, round)
  merge_annotated(report.warnings, round.warnings, round)
end

local function check_a3_dimensions(deps, round, vp, shots)
  round.screenshot_details = {}
  local first_dims = nil
  for _, shot in ipairs(shots or {}) do
    local dims = png_dimensions(deps, shot.path)
      or ((tonumber(shot.width) and tonumber(shot.height)) and { width = tonumber(shot.width), height = tonumber(shot.height) } or nil)
    if dims then
      round.screenshot_details[#round.screenshot_details + 1] = { path = shot.path, width = dims.width, height = dims.height }
      if first_dims == nil then first_dims = dims end
    else
      round.screenshot_details[#round.screenshot_details + 1] = { path = shot.path }
    end
  end
  if first_dims == nil then
    return false, "未获取到截图 PNG 实测尺寸"
  end
  round.screenshot_size = { width = first_dims.width, height = first_dims.height }
  local dev = round.device_resolution or {}
  local cam = round.camera_viewport_size or {}
  if vp.ratio == "Free" then
    if math.abs(dev.width - vp.width) > 1 or math.abs(dev.height - vp.height) > 1 then
      return false, string.format("A3 画幅不符：请求 %s，实测 device_resolution=%sx%s", vp.label, tostring(dev.width), tostring(dev.height))
    end
    if math.abs(cam.width - vp.width) > 2 or math.abs(cam.height - vp.height) > 2 then
      return false, string.format("A3 相机视口与请求画幅不符：请求 %s，camera_viewport_size=%sx%s", vp.label, tostring(cam.width), tostring(cam.height))
    end
  else
    if not near_aspect(dev.width, dev.height, 4 / 3) or not near_aspect(cam.width, cam.height, 4 / 3) then
      return false, string.format("A3 画幅比例偏离 4x3：device=%sx%s camera=%sx%s", tostring(dev.width), tostring(dev.height), tostring(cam.width), tostring(cam.height))
    end
  end
  if math.abs(first_dims.width - dev.width) > 2 or math.abs(first_dims.height - dev.height) > 2
    or math.abs(first_dims.width - cam.width) > 2 or math.abs(first_dims.height - cam.height) > 2 then
    return false, string.format("A3 截图 PNG 尺寸与运行时视口不一致：png=%sx%s device=%sx%s camera=%sx%s",
      tostring(first_dims.width), tostring(first_dims.height), tostring(dev.width), tostring(dev.height), tostring(cam.width), tostring(cam.height))
  end
  return true
end

function M.run(deps, opts, host, ctx)
  local scenes, scene_err = M.parse_scenes(opts.scenes)
  if not scenes then deps.log("参数错误：" .. tostring(scene_err)); return 2 end
  local viewports, viewport_err = M.parse_viewports(opts.viewports)
  if not viewports then deps.log("参数错误：" .. tostring(viewport_err)); return 2 end

  local report = ctx.report
  local timeout_seconds = tonumber(opts.timeout) or tonumber(ctx.timeout) or 120
  local rounds = {}
  report.rounds = rounds
  report.scenes = scenes
  report.viewports = viewports
  local passed_rounds = 0
  local root_path = tostring(deps.repo_root or "."):gsub("\\", "/"):gsub("/+$", "")

  for _, vp in ipairs(viewports) do
    for _, scene_name in ipairs(scenes) do
      local round = {
        viewport = vp.label, viewport_spec = vp, scene = scene_name, ok = false, status = "running",
        play_session = nil, passed = 0, failed = 0, geom = {}, screenshots = {},
        errors = {}, warnings = {}, summary = { errorCount = 0, warningCount = 0 },
      }
      rounds[#rounds + 1] = round
      local initial_status = host.query_status(deps, ctx.exe)
      deps.log(string.format("矩阵轮次开始：viewport=%s scene=%s", vp.label, scene_name))

      local idle_status, idle_err = ensure_idle(deps, ctx.exe, timeout_seconds, host, initial_status)
      if not idle_status then
        round.error = idle_err
        round.failed = 1
      else
        local set_res, set_err = host.exec_platform(deps, ctx.exe, "editor", M.build_viewport_code(vp))
        local view_w = type(set_res) == "table" and tonumber(set_res.width) or nil
        local view_h = type(set_res) == "table" and tonumber(set_res.height) or nil
        local ratio_text = type(set_res) == "table" and tostring(set_res.ratio or "") or ""
        local viewport_ok = set_err == nil and view_w ~= nil and view_h ~= nil and view_w > 0 and view_h > 0
        if viewport_ok and vp.ratio == "Ratio4X3" and not ratio_text:find("Ratio4X3", 1, true) then viewport_ok = false end
        if viewport_ok and vp.ratio == "Free" and (math.abs(view_w - vp.width) > 1 or math.abs(view_h - vp.height) > 1) then viewport_ok = false end
        if not viewport_ok then
          round.error = "画幅切换失败（目标 " .. vp.label .. "）：" .. tostring(set_err or ratio_text)
          round.failed = 1
        else
          round.editor_view_size = { width = view_w, height = view_h, ratio = ratio_text }
          local session_id, start_err = start_fresh_play(deps, ctx.exe, timeout_seconds, host, idle_status.play_session)
          round.play_session = session_id
          if not session_id then
            round.error = start_err
            round.failed = 1
          elseif not host.wait_until_mounted(deps, ctx.exe, timeout_seconds) then
            round.error = "客户端 Bootstrap.view/input 未在超时内挂载"
            round.failed = 1
          else
            local startup_logs_ok = host.check_logs(deps, ctx.exe, session_id, opts.allow_warnings == true, round)
            round.startup_logs_ok = startup_logs_ok
            round.startup_summary = { errorCount = round.summary.errorCount, warningCount = round.summary.warningCount }
            if not startup_logs_ok then
              round.error = "启动期 log trace 洁净检查未通过"
              round.failed = math.max(round.failed, 1)
            else
              local mode_ok, server_gm = host.check_build_mode(deps, ctx.exe, opts, round)
              local res_info, res_err = host.exec_platform(deps, ctx.exe, "client", host.resolution_code)
              if type(res_info) == "table" then
                round.resolution = {
                  device = pair_from(res_info, "device"),
                  root = pair_from(res_info, "root"),
                  camera_viewport = pair_from(res_info, "camera"),
                }
                round.device_resolution = round.resolution.device
                round.root_size = round.resolution.root
                round.camera_viewport_size = round.resolution.camera_viewport
              end
              local script_path = root_path .. "/client/test/ui/" .. scene_name .. "_playtest.lua"
              local script_ok, script_info
              if not mode_ok then
                round.error = "双端构建开关或 --expect-mode 检查失败"
                round.failed = math.max(round.failed, 1)
              elseif server_gm == false and DEV_ONLY_SCENE[scene_name] then
                round.error = "场景 " .. scene_name .. " 需要开发构建（GM_ENABLED=true），当前为生产构建，拒绝硬点不存在的 gm_* 控件"
                round.failed = math.max(round.failed, 1)
              elseif not positive_pair(round.device_resolution or {}) or not positive_pair(round.camera_viewport_size or {}) then
                round.error = "运行时设备分辨率或相机视口读取失败：" .. tostring(res_err or res_info)
                round.failed = math.max(round.failed, 1)
              else
                local ui_ready, ui_detail = wait_ui_root_ready(deps, ctx.exe, timeout_seconds, host)
                if not ui_ready then
                  round.error = "注入前 UI 根/面板未就绪：" .. tostring(type(ui_detail) == "table" and ui_detail.reason or ui_detail)
                  round.failed = math.max(round.failed, 1)
                else
                  script_ok, script_info = host.run_playtest_script(deps, ctx.exe, {
                    script_path = script_path,
                    session_id = session_id,
                    expected_suite = SCENE_SUITE[scene_name],
                    timeout_seconds = timeout_seconds,
                    allow_warnings = opts.allow_warnings == true,
                    report = round,
                    evidence_dir = ctx.evidence_dir,
                    fallback_end_label = vp.label .. "-" .. scene_name .. "-end",
                    fallback_timeout_label = vp.label .. "-" .. scene_name .. "-timeout",
                    skip_final_logs = true,
                  })
                  local a3_ok, a3_err = check_a3_dimensions(deps, round, vp, script_info and script_info.shots)
                  if not script_ok then
                    round.error = (script_info and script_info.failure_reason) or "界面自测脚本未通过"
                  elseif not a3_ok then
                    round.error = a3_err
                  end
                  if not script_ok or not a3_ok then round.failed = math.max(round.failed, 1) end
                end
              end
            end
          end
        end
      end

      if round.play_session then
        local final_logs_ok = host.check_logs(deps, ctx.exe, round.play_session, opts.allow_warnings == true, round)
        round.final_logs_ok = final_logs_ok
        if not final_logs_ok and not round.error then round.error = "终态 log trace 错误/告警超标" end
      else
        round.final_logs_ok = false
      end
      local stopped = host.stop_play(deps, ctx.exe, timeout_seconds)
      round.stop_ok = stopped
      local passed = round.error == nil and stopped and round.final_logs_ok and round.failed == 0
      if not passed then round.failed = math.max(round.failed, 1) end
      round.ok = passed
      round.status = passed and "passed" or "failed"
      round.assertions = { passed = round.passed, failed = round.failed }
      if passed then passed_rounds = passed_rounds + 1 end
      merge_report(report, round)
      deps.log(string.format("矩阵轮次结束：viewport=%s scene=%s result=%s session=%s passed=%d failed=%d errors=%d warnings=%d device=%sx%s screenshots=%d",
        vp.label, scene_name, round.status, tostring(round.play_session), round.passed, round.failed,
        round.summary.errorCount, round.summary.warningCount,
        tostring(round.device_resolution and round.device_resolution.width), tostring(round.device_resolution and round.device_resolution.height),
        #round.screenshots))
    end
  end

  report.matrix = {
    total_rounds = #rounds, passed_rounds = passed_rounds, failed_rounds = #rounds - passed_rounds,
    scene_order = scenes, viewport_order = viewports,
  }
  local all_ok = passed_rounds == #rounds and #rounds > 0 and report.failed == 0
  deps.log(string.format("多画幅矩阵汇总：共 %d 轮，通过 %d 轮，失败 %d 轮（断言 passed=%d failed=%d）",
    #rounds, passed_rounds, #rounds - passed_rounds, report.passed, report.failed))
  return all_ok and 0 or 1
end

return M
