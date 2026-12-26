local dkjson = require("dkjson")
local lfs = require("lfs")
local smoke = require("tools.smoke")
local pointer = require("tools.playtest_pointer")
local fake = require("tests.native.playtest_fake")

local function report_of(calls)
  local body = calls.files["D:/fake/repo/evidence/playtest-20261224-160000/report.json"]
  assert.is_string(body, "指针抽检必须落盘 report.json")
  return dkjson.decode(body)
end

local function near(a, b, eps)
  assert.is_true(math.abs(a - b) <= (eps or 1e-6), tostring(a) .. " 应接近 " .. tostring(b))
end

local function make_pointer_fake(extra)
  local state = { initial_pointer_mode = "SelectColor", has_local_snake = false }
  for k, v in pairs(extra or {}) do state[k] = v end
  return fake.make(state)
end

describe("真实桌面指针抽检参数与纯函数映射", function()
  it("CLI 支持 --tier pointer 与 --pointer-check 别名，拒绝生产模式与档位冲突并在帮助中写明语义", function()
    local a = assert(smoke.parse_args({ "--tier", "pointer", "--timeout", "60" }))
    assert.are.equal("pointer", a.tier)
    local b = assert(smoke.parse_args({ "--pointer-check", "--allow-warnings" }))
    assert.are.equal("pointer", b.tier)
    assert.is_true(b.allow_warnings)
    assert.is_nil(smoke.parse_args({ "--tier", "pointer", "--expect-mode", "prod" }))
    assert.is_nil(smoke.parse_args({ "--pointer-check", "--tier", "matrix" }))
    local help = smoke.usage()
    for _, needle in ipairs({ "--tier <quick|core|matrix|pointer>", "--pointer-check", "skipped", "SendInput", "退出码 0" }) do
      assert.is_truthy(help:find(needle, 1, true), "帮助缺少 " .. needle)
    end
  end)

  it("UI 左下原点坐标经视口像素映射到屏幕与 Win32 SendInput 归一化坐标（含 4:3、16:9、多屏负偏移、DPI 与边界）", function()
    local vx, vy = pointer.ui_to_viewport(960, 720, { root_w = 1920, root_h = 1440, vp_w = 1166, vp_h = 874 })
    near(vx, 583); near(vy, 437)
    vx, vy = pointer.ui_to_viewport(480, 540, { root_w = 1920, root_h = 1080, vp_w = 1280, vp_h = 720 })
    near(vx, 320); near(vy, 360)

    local sx, sy = pointer.viewport_to_screen(320, 180, { left = -1920, top = -100 }, 1.5)
    near(sx, -1440); near(sy, 170)
    sx, sy = pointer.ui_to_screen(960, 720, {
      root_w = 1920, root_h = 1440, vp_w = 1166, vp_h = 874,
      viewport_screen = { left = 200, top = 100, width = 1749, height = 1311 },
    })
    near(sx, 200 + 1166 * 1.5 / 2, 0.01); near(sy, 100 + 874 * 1.5 / 2, 0.01)

    local vs = { left = -1920, top = -200, width = 5760, height = 2360 }
    local nx, ny = pointer.screen_to_sendinput(-1920, -200, vs)
    assert.are.equal(0, nx); assert.are.equal(0, ny)
    nx, ny = pointer.screen_to_sendinput(-1920 + 5759, -200 + 2359, vs)
    assert.are.equal(65535, nx); assert.are.equal(65535, ny)
    nx, ny = pointer.screen_to_sendinput(-99999, 99999, vs)
    assert.are.equal(0, nx); assert.are.equal(65535, ny)
    local norm = pointer.sendinput_path({ { x = -1920, y = -200 }, { x = 3840, y = 2160 } }, vs)
    assert.are.equal(2, #norm)
    assert.are.equal(0, norm[1].x)
    assert.is_true(norm[2].x >= 0 and norm[2].x <= 65535)
  end)

  it("正交拖拽与阵亡后另一落点拖拽路径离散插值正确且落点不同", function()
    local joy = { cx = 140, cy = 140, size = 180 }
    local ortho = pointer.orthogonal_drag_paths(joy, { steps = 8, distance_factor = 0.7 })
    assert.are.equal(9, #ortho.right)
    assert.are.equal(9, #ortho.up)
    near(ortho.right[1].x, 140); near(ortho.right[1].y, 140)
    near(ortho.right[#ortho.right].x, 140 + 63); near(ortho.right[#ortho.right].y, 140)
    near(ortho.up[#ortho.up].x, 140); near(ortho.up[#ortho.up].y, 140 + 63)

    local alt = pointer.alternate_drag_path(joy, 1, 0, { steps = 10 })
    assert.is_true(math.abs(alt[1].x - ortho.right[1].x) > 10, "换点起点 x 必须偏离盘心")
    assert.is_true(math.abs(alt[1].y - ortho.right[1].y) > 5, "换点起点 y 也必须偏离盘心")
    assert.is_true(alt[#alt].x > alt[1].x, "换点后仍沿指定方向移动")
  end)

  it("最小有符号角差、相机水平基底预期方向与转向显著性判定", function()
    near(pointer.wrap_angle(3 * math.pi), math.pi)
    near(pointer.signed_angle_diff(3.0, -3.0), -6.0 + 2 * math.pi)
    near(pointer.signed_angle_diff(0, -math.pi / 2), -math.pi / 2)

    local basis = { right_x = -1, right_z = 0, look_x = 0, look_z = -1 }
    local expected_right = pointer.expected_drag_heading(1, 0, basis)
    near(math.abs(expected_right), math.pi)
    near(pointer.expected_drag_heading(0, 1, basis), -math.pi / 2)

    local ok = pointer.evaluate_drag_turn(0.2, math.pi - 0.1, 1, 0, basis)
    assert.is_true(ok)
    assert.is_false(pointer.evaluate_drag_turn(0.2, 0.21, 1, 0, basis), "朝向几乎未变必须失败")
    local rotated_basis = { right_x = 0, right_z = -1, look_x = 1, look_z = 0 }
    near(pointer.expected_drag_heading(1, 0, rotated_basis), -math.pi / 2)
    assert.is_true(pointer.evaluate_drag_turn(0, -math.pi / 2 + 0.05, 1, 0, rotated_basis))

    assert.is_false(pointer.evaluate_drag_turn(0, 0.2, 1, 0, basis), "目标在 pi 仅转到 0.2 rad（离目标仍超 150 度）绝不可通过")
    assert.is_true(pointer.evaluate_drag_turn(0, math.pi - 0.6, 1, 0, basis))
    assert.is_false(pointer.evaluate_drag_turn(0, math.pi - 0.6, 1, 0, basis, { max_final_error_rad = 0.5 }))
    assert.is_true(pointer.evaluate_drag_turn(math.pi - 0.1, math.pi - 0.08, 1, 0, basis))
    local missing_basis_ok = pointer.expected_drag_heading(1, 0, nil)
    near(missing_basis_ok, math.pi)

    local rv = { mode = "ReviveWaiting", joystick = { visible = false } }
    local held = { mode = "HUD", joystick = { visible = true, w = 180 }, knob_dx = 40, knob_dy = 0, heading_rad = math.pi - 0.05 }
    assert.is_true(pointer.is_revive_joystick_hidden(rv))
    assert.is_true(pointer.judge_revive_drag(rv, held, 1, 0, basis, { before_heading = 0.2 }))
    held.knob_dx = 0
    assert.is_false(pointer.judge_revive_drag(rv, held, 1, 0, basis, { before_heading = 0.2 }))
  end)

  it("松手归零要求圆点回中且连续两次朝向采样稳定", function()
    local a = { knob_dx = 1, knob_dy = -1, joystick_size = 180, heading_rad = 0.5 }
    local b = { knob_dx = -1, knob_dy = 0.5, joystick_size = 180, heading_rad = 0.51 }
    assert.is_true(pointer.check_release_centering(a, b))
    assert.is_false(pointer.check_release_centering(a, { knob_dx = 25, knob_dy = 0, joystick_size = 180, heading_rad = 0.5 }))
    assert.is_false(pointer.check_release_centering(a, { knob_dx = 0, knob_dy = 0, joystick_size = 180, heading_rad = 0.7 }))
  end)

  it("环境判定纯函数区分无窗口、跨桌面、虚拟屏无表面、最小化与零视口", function()
    for _, code in ipairs({ "CROSS_DESKTOP_UNREACHABLE", "VIRTUAL_DISPLAY_NO_SURFACE", "NO_CLIENT_WINDOW" }) do
      local d = pointer.evaluate_probe({ ok = false, code = code, reason = "测试诊断" }, 0, "")
      assert.are.equal("skipped", d.status)
      assert.are.equal(code, d.diagnostic)
    end
    assert.are.equal("skipped", pointer.evaluate_probe({ ok = true, minimized = true, visible = true }, 0, "").status)
    assert.are.equal("skipped", pointer.evaluate_probe({ ok = true, visible = true, viewport_screen = { width = 0, height = 0 } }, 0, "").status)
    assert.are.equal("skipped", pointer.evaluate_probe({ ok = false, code = "WINDOW_MINIMIZED" }, 1, "").status)
    assert.are.equal("skipped", pointer.evaluate_probe({ ok = false, code = "ZERO_VIEWPORT" }, 1, "").status)
    assert.are.equal("CROSS_DESKTOP_UNREACHABLE", pointer.evaluate_probe("INFO 诊断 CROSS_DESKTOP_UNREACHABLE", 1, "").diagnostic)
    assert.are.equal("failed", pointer.evaluate_probe({ ok = false, code = "POINTER_SCRIPT_ERROR" }, 0, "").status)
    assert.are.equal("failed", pointer.evaluate_probe("broken json not code", 1, "").status)
    assert.are.equal("failed", pointer.evaluate_probe(nil, 1, "crash").status)
    assert.are.equal("skipped", pointer.evaluate_probe({ ok = false, code = "NO_CLIENT_WINDOW" }, 1, "").status)
    assert.are.equal("failed", pointer.evaluate_probe({ ok = true, viewport_screen = { width = 100, height = 100 } }, 2, "exit 2").status)
    local ok_probe = {
      ok = true, visible = true, minimized = false,
      viewport_screen = { left = 10, top = 20, width = 1280, height = 720 },
    }
    assert.are.equal("ready", pointer.evaluate_probe(ok_probe, 0, "").status)
  end)
end)

describe("真实桌面指针抽检编排", function()
  it("完整流程仅经外部 pwsh SendInput：选色点击、两正交拖拽与松手归零、阵亡隐藏自动复活后换点重拖，零信号直调", function()
    local deps, calls, prod = make_pointer_fake({})
    local opts = assert(smoke.parse_args({ "--tier", "pointer", "--timeout", "5" }))
    assert.are.equal(0, smoke.run(deps, opts))
    local report = report_of(calls)
    assert.is_true(report.ok)
    assert.are.equal("pointer", report.tier)
    assert.are.equal("passed", report.pointer.status)
    assert.is_string(report.play_session)
    for _, step in ipairs({
      "color_click", "turn_right", "release_right", "turn_up", "release_up",
      "revive_hidden", "revive_return", "alternate_drag", "revive_release",
    }) do
      assert.is_table(report.pointer.steps[step], "缺少步骤 " .. step)
      assert.is_true(report.pointer.steps[step].ok, "步骤应通过 " .. step)
    end

    local drags, clicks, releases = {}, 0, 0
    for _, ev in ipairs(calls.pointer_events) do
      if ev.action == "drag" then
        drags[#drags + 1] = ev
        assert.is_true(ev.no_release, "拖拽应支持保持按住以便观察摇杆圆点")
      elseif ev.action == "click" then clicks = clicks + 1
      elseif ev.action == "release" then releases = releases + 1 end
    end
    assert.are.equal(1, clicks, "仅真实点击选色一次，免费复活由倒计时归零自动触发")
    assert.are.equal(3, #drags)
    assert.is_true(releases >= 3)
    assert.is_true(math.abs(drags[1].points[1].x - drags[3].points[1].x) > 3, "复活后换点拖拽起点应与初次拖拽不同")
    assert.are.equal(0, #calls.directions, "绝不调用 Bootstrap.input():set_direction 充数")
    assert.is_true(prod.has_snake, "最终应已复活回到场内")
    for _, e in ipairs(calls.exec) do
      if e.code then
        assert.is_nil(e.code:find("OnClicked", 1, true), "禁止 OnClicked:Fire 信号直调")
        assert.is_nil(e.code:find("set_direction", 1, true), "禁止 set_direction 信号直调")
      end
    end
    assert.is_true(calls.stops >= 1)
    assert.are.equal(0, report.summary.errorCount)
    assert.are.equal(0, report.summary.warningCount)
  end)

  for _, tc in ipairs({
    { name = "拖拽后朝向不变", opt = { pointer_drag_no_turn = true }, step = "turn_right" },
    { name = "拖拽后朝向朝反方向偏转", opt = { pointer_drag_wrong_sign = true }, step = "turn_right" },
    { name = "松手后摇杆圆点未归零", opt = { pointer_release_sticky = true }, step = "release_right" },
    { name = "GM 阵亡后未进入摇杆隐藏态", opt = { pointer_kill_noop = true }, step = "revive_hidden" },
  }) do
    it("失败注入：" .. tc.name .. " 时返回 1、释放鼠标并落盘失败报告", function()
      local deps, calls, prod = make_pointer_fake(tc.opt)
      assert.are.equal(1, smoke.run(deps, { tier = "pointer", timeout = 3 }))
      local report = report_of(calls)
      assert.is_false(report.ok)
      assert.are.equal("failed", report.pointer.status)
      assert.is_false(report.pointer.steps[tc.step].ok, "失败步骤 " .. tc.step)
      assert.is_false(prod.pointer_held, "失败后不能遗留按住状态")
      assert.is_true(calls.stops >= 1)
      assert.are.equal(0, #calls.directions)
    end)
  end

  it("日志错误零容忍、--allow-warnings 放宽告警，最终日志检查在 play stop 前", function()
    local err_deps, err_calls = make_pointer_fake({ error_count = 2 })
    assert.are.equal(1, smoke.run(err_deps, { tier = "pointer", timeout = 3 }))
    local er = report_of(err_calls)
    assert.is_falsy(er.pointer.steps.color_click and er.pointer.steps.color_click.ok)
    assert.is_true(er.summary.errorCount >= 2)
    for _, argv in ipairs(err_calls.traces) do assert.is_string(fake.arg_value(argv, "--play-session")) end

    local warn_deps = make_pointer_fake({ warning_count = 2 })
    assert.are.equal(1, smoke.run(warn_deps, { tier = "pointer", timeout = 3 }))
    local allow_deps, allow_calls = make_pointer_fake({ warning_count = 2 })
    assert.are.equal(0, smoke.run(allow_deps, { tier = "pointer", timeout = 3, allow_warnings = true }))
    assert.are.equal(2, report_of(allow_calls).summary.warningCount)
  end)

  for _, probe_fixture in ipairs({
    { ok = false, code = "CROSS_DESKTOP_UNREACHABLE", reason = "隔离桌面" },
    { ok = false, code = "VIRTUAL_DISPLAY_NO_SURFACE", reason = "虚拟屏无表面" },
    { ok = false, code = "NO_CLIENT_WINDOW", reason = "无编辑器窗口" },
    { ok = true, visible = true, minimized = true, viewport_screen = { left = 0, top = 0, width = 100, height = 100 } },
    { ok = true, visible = true, minimized = false, viewport_screen = { left = 0, top = 0, width = 0, height = 0 } },
  }) do
    it("probe 返回 " .. tostring(probe_fixture.code or "不可见/最小化") .. " 时显式 skipped 且零拖拽零信号直调", function()
      local deps, calls = make_pointer_fake({ pointer_probe = probe_fixture })
      assert.are.equal(0, smoke.run(deps, { tier = "pointer", timeout = 3 }))
      local report = report_of(calls)
      assert.are.equal("skipped", report.status)
      assert.are.equal("skipped", report.pointer.status)
      assert.is_string(report.pointer.reason)
      assert.is_true(report.skipped == true)
      assert.are.equal(0, #calls.pointer_events, "跳过时不应发送任何点击或拖拽")
      assert.are.equal(0, calls.plays, "probe 不可用时不应启动新试玩轮")
      assert.are.equal(0, #calls.directions)
      for _, e in ipairs(calls.exec) do
        if e.code then
          assert.is_nil(e.code:find("OnClicked", 1, true))
          assert.is_nil(e.code:find("set_direction", 1, true))
        end
      end
    end)
  end

  it("J6/C3/J7/J8：脚本错误/非零退出/非法 JSON 返回 1，环境白名单跳过 0；immortal 与外部动作严格核验", function()
    local script_err, script_err_calls = make_pointer_fake({ pointer_probe = { ok = false, code = "POINTER_SCRIPT_ERROR", reason = "ps1 exception" } })
    assert.are.equal(1, smoke.run(script_err, { tier = "pointer", timeout = 3 }))
    local sr = report_of(script_err_calls)
    assert.are.equal("failed", sr.pointer.status)
    assert.is_false(sr.ok)

    local crash_deps, crash_calls = make_pointer_fake({ pwsh_exit = 1, pointer_probe = { ok = false, code = "POINTER_SCRIPT_ERROR" } })
    assert.are.equal(1, smoke.run(crash_deps, { tier = "pointer", timeout = 3 }))
    assert.is_false(report_of(crash_calls).ok)

    local json_deps, json_calls = make_pointer_fake({ pointer_probe = "not-a-json-and-no-skip-code" })
    assert.are.equal(1, smoke.run(json_deps, { tier = "pointer", timeout = 3 }))
    assert.are.equal("failed", report_of(json_calls).pointer.status)

    local immortal_deps, immortal_calls = make_pointer_fake({ immortal_gm_fail = true })
    assert.are.equal(1, smoke.run(immortal_deps, { tier = "pointer", timeout = 3 }))
    local ir = report_of(immortal_calls).pointer
    assert.is_false(ir.immortal_sent)

    local auto_deps, auto_calls = make_pointer_fake({ pointer_auto_revive_noop = true })
    assert.are.equal(1, smoke.run(auto_deps, { tier = "pointer", timeout = 3 }))
    local ar = report_of(auto_calls)
    assert.is_true(ar.pointer.steps.revive_hidden.ok)
    assert.is_false(ar.pointer.steps.revive_return.ok)

    local click_json_deps = make_pointer_fake({ pointer_click_bad_json = true })
    assert.are.equal(1, smoke.run(click_json_deps, { tier = "pointer", timeout = 3 }))

    local rel_deps, rel_calls = make_pointer_fake({ pointer_release_fail = true })
    assert.are.equal(1, smoke.run(rel_deps, { tier = "pointer", timeout = 3 }))
    assert.are.equal("failed", report_of(rel_calls).pointer.status)
  end)

  it("C2/S3：map_geom 透传 probe 的 dpi_scale 且官方分数坐标优先映射节点落点", function()
    local geom = {
      root_w = 1166, root_h = 874, vp_w = 1166, vp_h = 874,
      dpi_scale_x = 1.5, dpi_scale_y = 1.5,
      viewport_screen = { left = 100, top = 60, width = 1749, height = 1311 },
    }
    local sx, sy = pointer.ui_to_screen(200, 300, geom)
    near(sx, 100 + 200 * 1.5)
    near(sy, 60 + (874 - 300) * 1.5)
    local node_sx, node_sy = pointer.ui_to_screen_point(200, 300, geom, { ui_fx = 0.5, ui_fy = 0.25 })
    near(node_sx, 100 + 1749 * 0.5)
    near(node_sy, 60 + 1311 * 0.25)

    local deps, calls = make_pointer_fake({
      pointer_probe = {
        ok = true, visible = true, minimized = false, hwnd = 123456, pid = 4242,
        viewport_screen = { left = 100, top = 60, width = 1920, height = 1080 },
        virtual_screen = { left = 0, top = 0, width = 2560, height = 1440 },
        dpi_scale_x = 1.25, dpi_scale_y = 1.25, viewport_source = "child_client",
      },
    })
    assert.are.equal(0, smoke.run(deps, { tier = "pointer", timeout = 5 }))
    assert.is_true(#calls.pointer_events >= 4)
    local first_click = calls.pointer_events[1]
    assert.is_true(first_click.points[1].x > 100 and first_click.points[1].y > 60)
  end)

  it("C1：POINTER_STATE_CODE 暴露倒计时剩余 tick 且不再依赖免费复活按钮", function()
    local path = lfs.currentdir() .. "/tools/playtest_pointer.lua"
    local f = assert(io.open(path, "rb"))
    local body = f:read("a")
    f:close()
    assert.is_truthy(body:find("revive_remaining", 1, true))
    assert.is_nil(body:find("revive_mode_free_button", 1, true))
    assert.is_nil(body:find("revive_available_free", 1, true))
  end)

  it("pointer_input.ps1 具备 Win32 SendInput 真实指针与窗口/视口枚举实现且无 CRLF/BOM", function()
    local path = lfs.currentdir() .. "/tools/pointer_input.ps1"
    local f = io.open(path, "rb")
    assert.is_not_nil(f, "缺少 tools/pointer_input.ps1")
    local body = f and f:read("a") or ""
    if f then f:close() end
    assert.is_nil(body:find("\r", 1, true))
    assert.is_false(body:sub(1, 3) == "\239\187\191")
    for _, token in ipairs({ "SendInput", "SetForegroundWindow", "EnumChildWindows", "GetWindowRect", "GetClientRect", "ClientToScreen", "IsIconic", "MOUSEEVENTF_ABSOLUTE", "MOUSEEVENTF_VIRTUALDESK" }) do
      assert.is_truthy(body:find(token, 1, true), "脚本缺少 " .. token)
    end
    for _, token in ipairs({ "SetProcessDPIAware", "SetProcessDpiAwarenessContext", "VpWidth", "VpHeight" }) do
      assert.is_truthy(body:find(token, 1, true), "脚本缺少 " .. token)
    end
    assert.is_nil(body:match("MoveNorm%b() | Out%-Null"), "MoveNorm 返回值不得丢弃")
    assert.is_nil(body:find("OnClicked", 1, true))
    assert.is_nil(body:find("Bootstrap.input", 1, true))
  end)
end)
