local dkjson = require("dkjson")
local smoke = require("tools.smoke")
local fake = require("tests.native.playtest_fake")

local has_arg = fake.has_arg
local arg_value = fake.arg_value

local function report_of(calls)
  local body = calls.files["D:/fake/repo/evidence/playtest-20261224-160000/report.json"]
  assert.is_string(body, "必须落盘 report.json")
  return dkjson.decode(body)
end

local function contains(list, value)
  for _, item in ipairs(list) do if item == value then return true end end
  return false
end

local function file_injections(calls)
  local out = {}
  for _, e in ipairs(calls.exec) do if e.file then out[#out + 1] = e end end
  return out
end

local SCENE_SUITES = {
  color = "color_panel", hud = "hud_panel", gm = "gm_panel",
  leaderboard = "leaderboard_panel", revive = "revive_panel",
}

local function end_pages(count, suffix, scenes)
  scenes = scenes or { "color", "hud", "gm", "leaderboard", "revive" }
  local pages = {}
  for i = 1, count do
    local suite = SCENE_SUITES[scenes[((i - 1) % #scenes) + 1]] or "color_panel"
    pages[#pages + 1] = {
      matches = {
        "[TEST:BEGIN] " .. suite,
        "[TEST:GEOM] geom_" .. i .. " w=1920",
        "[TEST:SCREENSHOT_REQUEST] shot_" .. i,
      },
      cursor = { fileIdentity = "win:matrix", offset = i * 200 },
    }
    pages[#pages + 1] = {
      matches = { "[TEST:END] " .. suite .. " | passed=" .. tostring(suffix or 12) .. " failed=0" },
      cursor = { fileIdentity = "win:matrix", offset = i * 200 + 100 },
    }
  end
  return pages
end

describe("smoke --tier matrix 参数契约", function()
  it("默认 5 场景与两档画幅，支持逗号子集且保留 quick/core 默认兼容", function()
    local opts = assert(smoke.parse_args({ "--tier", "matrix" }))
    assert.are.equal("matrix", opts.tier)
    assert.are.same({ "color", "hud", "gm", "leaderboard", "revive" }, opts.scenes)
    assert.are.equal(2, #opts.viewports)
    assert.are.equal("4x3", opts.viewports[1].label)
    assert.are.equal("Ratio4X3", opts.viewports[1].ratio)
    assert.are.equal("1280x720", opts.viewports[2].label)
    assert.are.equal(1280, opts.viewports[2].width)
    assert.is_false(opts.allow_warnings)

    local sub = assert(smoke.parse_args({
      "--tier", "matrix", "--scenes", "revive, color", "--viewports", "1920x1080,4x3", "--allow-warnings", "--expect-mode", "dev",
    }))
    assert.are.same({ "revive", "color" }, sub.scenes)
    assert.are.equal("1920x1080", sub.viewports[1].label)
    assert.are.equal("Free", sub.viewports[1].ratio)
    assert.is_true(sub.allow_warnings)
    assert.are.equal("dev", sub.expect_mode)

    local quick = assert(smoke.parse_args({}))
    assert.are.equal("quick", quick.tier)
    local core = assert(smoke.parse_args({ "--tier", "core" }))
    assert.are.equal("core", core.tier)
  end)

  it("未知场景、空列表、非法画幅、非正宽高、非 matrix 参数与 no-restart 冲突均返回用法错误", function()
    local bad = {
      { "--tier", "matrix", "--scenes", "unknown" },
      { "--tier", "matrix", "--scenes", "" },
      { "--tier", "matrix", "--scenes", "color,,hud" },
      { "--tier", "matrix", "--scenes", "color," },
      { "--tier", "matrix", "--viewports", "" },
      { "--tier", "matrix", "--viewports", "0x720" },
      { "--tier", "matrix", "--viewports", "1280x-1" },
      { "--tier", "matrix", "--viewports", "1280" },
      { "--tier", "matrix", "--viewports", "1280x720," },
      { "--tier", "matrix", "--viewports", "1.5x720" },
      { "--scenes", "color" },
      { "--viewports", "4x3" },
      { "--tier", "quick", "--scenes", "color" },
      { "--tier", "matrix", "--no-restart" },
      { "--tier", "matrix", "--scenes" },
      { "--tier", "matrix", "--viewports" },
      { "--clean-evidence", "../outside" },
      { "--clean-evidence" },
      { "--clean-evidence", "20261224-160000", "--tier", "matrix" },
      { "--clean-evidence", "20261224-160000", "--pointer-check" },
      { "--clean-evidence", "20261224-160000-2", "--pointer-check" },
      { "--pointer-check", "--pointer-check" },
      { "--clean-evidence", "20261224-160000-abc" },
      { "--tier", "matrix", "--expect-mode", "prod" },
      { "--tier", "matrix", "--scenes", "gm", "--expect-mode", "prod" },
      { "--tier", "matrix", "--scenes", "revive", "--expect-mode", "prod" },
      { "--tier", "matrix", "--release-check" },
      { "--tier", "matrix", "--screenshot" },
    }
    for _, argv in ipairs(bad) do
      local opts, err = smoke.parse_args(argv)
      assert.is_nil(opts, "应拒绝参数: " .. table.concat(argv, " "))
      assert.is_string(err)
      assert.are.equal(2, smoke.main(argv))
    end
  end)

  it("帮助文档说明 matrix、scenes、viewports、画幅语法、互斥、证据保留与显式清理", function()
    local help = smoke.usage()
    for _, needle in ipairs({ "--tier", "matrix", "--scenes", "--viewports", "Ratio4X3", "--no-restart", "--clean-evidence", "evidence/playtest-" }) do
      assert.is_truthy(help:find(needle, 1, true), "帮助缺少 " .. needle)
    end
    assert.are.equal(0, smoke.main({ "--help" }))
  end)
end)

describe("smoke --tier matrix 多画幅编排与证据汇总", function()
  it("默认 5 场景乘 2 画幅共 10 轮：逐轮先停再切画幅、独立新会话、游标轮询、截图在停止前、报告字段齐全", function()
    local pages = end_pages(10, 15)
    local deps, calls = fake.make({ log_pages_by_call = pages })
    local opts = assert(smoke.parse_args({ "--tier", "matrix", "--timeout", "5" }))
    assert.are.equal(0, smoke.run(deps, opts))

    local report = report_of(calls)
    assert.is_true(report.ok)
    assert.are.equal("matrix", report.tier)
    assert.are.equal("passed", report.status)
    assert.are.equal(10, #report.rounds)
    assert.is_true(#report.screenshots >= 10)
    assert.are.equal(0, report.summary.errorCount)
    assert.are.equal(0, report.summary.warningCount)

    local expected_scenes = { "color", "hud", "gm", "leaderboard", "revive" }
    local expected_vps = { "4x3", "4x3", "4x3", "4x3", "4x3", "1280x720", "1280x720", "1280x720", "1280x720", "1280x720" }
    local sessions = {}
    for i, round in ipairs(report.rounds) do
      assert.are.equal(expected_vps[i], round.viewport, "轮次画幅顺序 " .. i)
      assert.are.equal(expected_scenes[(i - 1) % 5 + 1], round.scene, "轮次场景顺序 " .. i)
      assert.is_true(round.ok, "轮次应通过 " .. i)
      assert.are.equal(15, round.passed)
      assert.are.equal(0, round.failed)
      assert.is_truthy(sessions[round.play_session] == nil, "每轮必须是新 play_session")
      sessions[round.play_session] = true
      assert.is_number(round.device_resolution.width)
      assert.is_number(round.root_size.width)
      assert.is_number(round.camera_viewport_size.width)
      assert.are.same(round.camera_viewport_size, round.screenshot_size)
      assert.are.same(round.device_resolution, round.root_size)
      assert.is_true(#round.geom >= 1)
      assert.is_true(#round.screenshots >= 1)
      assert.are.equal(0, round.summary.errorCount)
      assert.are.equal(0, round.summary.warningCount)
    end
    assert.are.equal(1166, report.rounds[1].camera_viewport_size.width)
    assert.are.equal(1280, report.rounds[6].camera_viewport_size.width)
    assert.are.equal(1920, report.rounds[1].device_resolution.width)
    assert.are.equal(1920, report.rounds[6].device_resolution.width)

    local injections = file_injections(calls)
    assert.are.equal(10, #injections)
    for i, inj in ipairs(injections) do
      assert.are.equal("client", inj.platform)
      assert.is_truthy(inj.file:find("client/test/ui/" .. expected_scenes[(i - 1) % 5 + 1] .. "_playtest.lua", 1, true))
    end

    assert.are.equal(20, #calls.greps)
    for i = 1, 10 do
      local first, second = calls.greps[2 * i - 1], calls.greps[2 * i]
      assert.are.equal(report.rounds[i].play_session, arg_value(first, "--play-session"))
      assert.is_true(has_arg(first, "grep"))
      assert.is_false(has_arg(second, "--play-session"), "游标续读不能带 --play-session")
      assert.are.equal("win:matrix@" .. tostring(i * 200), arg_value(second, "--cursor"))
    end

    for _, argv in ipairs(calls.screenshots) do
      assert.is_true(has_arg(argv, "game") and has_arg(argv, "--raw") and has_arg(argv, "--json"))
      assert.are.equal("30", arg_value(argv, "--timeout"))
    end
    for _, entry in ipairs(calls.exec) do
      if entry.platform == "editor" then assert.is_truthy(entry.code:find("GameViewService", 1, true)) end
      assert.is_false(entry.platform == "client" and entry.code ~= nil and entry.code:find("SetViewSize", 1, true) ~= nil)
    end
  end)

  it("每轮严格按 stop→切画幅→start→挂载→启动日志→分辨率→注入→游标→截图→终态日志→stop 顺序执行", function()
    local deps, calls = fake.make({ log_pages_by_call = end_pages(10, 9) })
    assert.are.equal(0, smoke.run(deps, { tier = "matrix", timeout = 5 }))
    assert.are.equal(20, calls.stops)
    local tags = {}
    local function push(tag) tags[#tags + 1] = tag end
    for _, argv in ipairs(calls.argv) do
      local last = type(argv[#argv]) == "string" and argv[#argv] or ""
      if has_arg(argv, "status") then push("status")
      elseif has_arg(argv, "play") and has_arg(argv, "stop") then push("stop")
      elseif has_arg(argv, "play") then push("start")
      elseif has_arg(argv, "exec") then
        local platform = arg_value(argv, "--platform")
        if platform == "editor" then push("viewport")
        elseif arg_value(argv, "--file") then push("inject")
        elseif last:find("B.view() ~= nil", 1, true) then push("mount")
        elseif last:find("GetDeviceResolution", 1, true) then push("resolution") end
      elseif has_arg(argv, "trace") then push("trace")
      elseif has_arg(argv, "grep") or has_arg(argv, "--cursor") then push("grep")
      elseif has_arg(argv, "screenshot") then push("shot") end
    end
    local stop_indices = {}
    for i, tag in ipairs(tags) do if tag == "stop" then stop_indices[#stop_indices + 1] = i end end
    assert.are.equal(20, #stop_indices)
    local expected_scenes = { "color", "hud", "gm", "leaderboard", "revive" }
    for r = 1, 10 do
      local lo, hi = stop_indices[2 * r - 1], stop_indices[2 * r]
      local segment = {}
      for i = lo, hi do segment[#segment + 1] = tags[i] end
      local function pos_of(tag, after)
        for i = (after or 1), #segment do if segment[i] == tag then return i end end
        return nil
      end
      local p_vp = assert(pos_of("viewport", 1))
      local p_start = assert(pos_of("start", p_vp))
      local p_mount = assert(pos_of("mount", p_start))
      local p_trace1 = assert(pos_of("trace", p_mount))
      local p_res = assert(pos_of("resolution", p_trace1))
      local p_inj = assert(pos_of("inject", p_res))
      local p_grep = assert(pos_of("grep", p_inj))
      local p_shot = assert(pos_of("shot", p_grep))
      local last_trace = nil
      for i = p_shot + 1, #segment - 1 do if segment[i] == "trace" then last_trace = i end end
      assert.is_not_nil(last_trace, "第 " .. r .. " 轮停止前必须有终态日志检查")
      assert.is_true(p_start < p_mount and p_res < p_inj)
      local file_entry = file_injections(calls)[r]
      assert.is_truthy(file_entry.file:find("/" .. expected_scenes[(r - 1) % 5 + 1] .. "_playtest.lua", 1, true))
    end
  end)

  it("指定场景与画幅子集严格按给定顺序执行", function()
    local deps, calls = fake.make({ grep_pages = end_pages(2, nil, { "revive", "color" }) })
    local opts = assert(smoke.parse_args({
      "--tier", "matrix", "--scenes", "revive,color", "--viewports", "1920x1080", "--timeout", "5",
    }))
    assert.are.equal(0, smoke.run(deps, opts))
    local report = report_of(calls)
    assert.are.equal(2, #report.rounds)
    assert.are.equal("revive", report.rounds[1].scene)
    assert.are.equal("color", report.rounds[2].scene)
    assert.are.equal("1920x1080", report.rounds[1].viewport)
    assert.are.equal(1920, report.rounds[1].device_resolution.width)
  end)

  it("画幅切换失败记当前轮失败但仍跑完其余轮次并落盘返回 1", function()
    local failed_once = false
    local deps, calls = fake.make({
      log_pages_by_call = end_pages(4, nil, { "color", "hud" }),
      exec_hook = function(code, platform)
        if platform == "editor" and code:find("Ratio4X3", 1, true) and not failed_once then
          failed_once = true
          return true, 1, dkjson.encode({ success = false, error = "viewport rejected" }), "bad viewport"
        end
        return false
      end,
    })
    local opts = assert(smoke.parse_args({
      "--tier", "matrix", "--scenes", "color,hud", "--viewports", "4x3,1280x720", "--timeout", "5",
    }))
    assert.are.equal(1, smoke.run(deps, opts))
    local report = report_of(calls)
    assert.is_false(report.ok)
    assert.are.equal(4, #report.rounds)
    assert.is_false(report.rounds[1].ok)
    assert.is_truthy(tostring(report.rounds[1].error):find("画幅", 1, true))
    assert.is_true(report.rounds[2].ok and report.rounds[3].ok and report.rounds[4].ok)
    assert.is_true(calls.stops >= 4)
  end)

  it("脚本超时未见 END 在超时预算内失败、截图留证并停止试玩", function()
    local deps, calls = fake.make({
      log_pages_by_call = { { matches = { "[TEST:BEGIN] color_panel" }, cursor = { fileIdentity = "w", offset = 5 } } },
    })
    local opts = assert(smoke.parse_args({ "--tier", "matrix", "--scenes", "color", "--viewports", "4x3", "--timeout", "2" }))
    assert.are.equal(1, smoke.run(deps, opts))
    assert.are.equal(2, #calls.greps)
    local round = report_of(calls).rounds[1]
    assert.is_false(round.ok)
    assert.is_truthy(tostring(round.error):find("超时", 1, true))
    assert.is_true(#round.screenshots >= 1)
  end)

  it("log grep 或游标非 0 退出码立即判本轮失败且绝不误当零匹配", function()
    local deps, calls = fake.make({ log_exit = 3 })
    assert.are.equal(1, smoke.run(deps, { tier = "matrix", scenes = { "color" }, viewports = "4x3", timeout = 5 }))
    assert.are.equal(1, #calls.greps)
    assert.is_false(report_of(calls).rounds[1].ok)

    local deps2, calls2 = fake.make({
      log_pages_by_call = {
        { matches = { "[TEST:BEGIN] c" }, cursor = { fileIdentity = "win:c", offset = 99 } },
        { exit = 2, raw = { success = false, error = "正则或游标错误" } },
      },
    })
    assert.are.equal(1, smoke.run(deps2, { tier = "matrix", scenes = { "color" }, viewports = "4x3", timeout = 5 }))
    assert.are.equal(2, #calls2.greps)
    assert.is_truthy(report_of(calls2).rounds[1].error)
  end)

  it("截图非零退出或空文件均判失败，仍在停止试玩前完成截图尝试并保留完整报告", function()
    local deps1, calls1 = fake.make({ shot_fail_times = 10, grep_pages = end_pages(1, nil, { "color" }) })
    assert.are.equal(1, smoke.run(deps1, { tier = "matrix", scenes = { "color" }, viewports = "4x3", timeout = 5 }))
    local r1 = report_of(calls1)
    assert.are.equal(1, #r1.rounds)
    assert.is_false(r1.rounds[1].ok)
    local deps2, calls2 = fake.make({ shot_no_file = true, grep_pages = end_pages(1, nil, { "color" }) })
    assert.are.equal(1, smoke.run(deps2, { tier = "matrix", scenes = { "color" }, viewports = "4x3", timeout = 5 }))
    assert.is_false(report_of(calls2).rounds[1].ok)
  end)

  it("失败断言、启动或终态日志超标（及 allow-warnings 语义）按契约判定并完整汇总", function()
    local bad_assert, c1 = fake.make({ log_pages_by_call = {
      { matches = { "[TEST:BEGIN] color_panel", "[TEST:FAIL] swatch_missing", "[TEST:END] color_panel | passed=3 failed=1" }, cursor = { fileIdentity = "f", offset = 1 } },
    } })
    assert.are.equal(1, smoke.run(bad_assert, { tier = "matrix", scenes = { "color" }, viewports = "4x3", timeout = 5 }))
    local rr = report_of(c1).rounds[1]
    assert.are.equal(3, rr.passed)
    assert.is_true(rr.failed >= 1)

    local startup_err, c2 = fake.make({ trace_sequence = { { error_count = 2, warning_count = 0 } } })
    assert.are.equal(1, smoke.run(startup_err, { tier = "matrix", scenes = { "color" }, viewports = "4x3", timeout = 5 }))
    assert.are.equal(0, #file_injections(c2), "启动日志不洁不得注入脚本")
    assert.is_true(#report_of(c2).rounds[1].screenshots == 0)

    local warn_deps = fake.make({ warning_count = 2, grep_pages = end_pages(1, nil, { "color" }) })
    assert.are.equal(1, smoke.run(warn_deps, { tier = "matrix", scenes = { "color" }, viewports = "4x3", timeout = 5 }))
    local allow_deps, ac = fake.make({ warning_count = 2, grep_pages = end_pages(1, nil, { "color" }) })
    assert.are.equal(0, smoke.run(allow_deps, { tier = "matrix", scenes = { "color" }, viewports = "4x3", timeout = 5, allow_warnings = true }))
    assert.are.equal(2, report_of(ac).rounds[1].summary.warningCount)
  end)

  it("显式 clean-evidence 仅删除精确证据目录且拒绝路径穿越", function()
    local deps, calls = fake.make({})
    deps.files = calls.files
    calls.files["D:/fake/repo/evidence/playtest-20261224-160000/report.json"] = "{}"
    calls.files["D:/fake/repo/evidence/playtest-20261224-160001/report.json"] = "{}"
    assert.are.equal(0, smoke.run(deps, { clean_evidence = "20261224-160000" }))
    assert.are.same({ "D:/fake/repo/evidence/playtest-20261224-160000" }, calls.removed)
    assert.is_nil(calls.files["D:/fake/repo/evidence/playtest-20261224-160000/report.json"])
    assert.is_string(calls.files["D:/fake/repo/evidence/playtest-20261224-160001/report.json"])
    assert.are.equal(2, smoke.run(deps, { clean_evidence = "../escape" }))
    assert.is_false(contains(calls.removed, "D:/fake/repo/evidence/escape"))
  end)

  it("H2/C11：matrix 严格 expected_suite、passed=0 判失败、中文截图标签与 END 后隔离", function()
    local zero_pass, zc = fake.make({
      log_pages_by_call = { {
        matches = { "[TEST:BEGIN] color_panel", "[TEST:END] color_panel | passed=0 failed=0" },
        cursor = { fileIdentity = "f", offset = 10 },
      } },
    })
    assert.are.equal(1, smoke.run(zero_pass, { tier = "matrix", scenes = { "color" }, viewports = "4x3", timeout = 5 }))
    assert.is_false(report_of(zc).rounds[1].ok)

    local wrong_suite = fake.make({
      grep_pages = { {
        matches = { "[TEST:BEGIN] hud_panel", "[TEST:END] hud_panel | passed=30 failed=0" },
        cursor = { fileIdentity = "f", offset = 10 },
      } },
    })
    assert.are.equal(1, smoke.run(wrong_suite, { tier = "matrix", scenes = { "color" }, viewports = "4x3", timeout = 2 }))

    local cn_deps, cn_calls = fake.make({
      log_pages_by_call = { {
        matches = {
          "[TEST:BEGIN] color_panel",
          "[TEST:SCREENSHOT_REQUEST] 中文面板甲",
          "[TEST:SCREENSHOT_REQUEST] 中文面板乙",
          "[TEST:END] color_panel | passed=4 failed=0",
          "[TEST:FAIL] same_page_after_end_noise",
          "[TEST:SCREENSHOT_REQUEST] ignored_after_end_shot",
        },
        cursor = { fileIdentity = "f", offset = 10 },
      } },
    })
    assert.are.equal(0, smoke.run(cn_deps, { tier = "matrix", scenes = { "color" }, viewports = "4x3", timeout = 5 }))
    local r = report_of(cn_calls).rounds[1]
    assert.is_true(r.ok)
    assert.are.equal(4, r.suite_passed)
    assert.are.equal(2, #r.screenshots)
    assert.are_not.equal(r.screenshots[1], r.screenshots[2])
  end)

  local function run_dimensions(viewport, resolution, png)
    local deps, calls = fake.make({
      preset_width = 1345, preset_height = 1009,
      log_pages_by_call = end_pages(1, 3, { "revive" }),
      exec_hook = function(code)
        if type(code) == "string" and code:find("GetDeviceResolution", 1, true) then
          return true, 0, dkjson.encode({ success = true, execution_mode = "sync_eval", result = resolution })
        end
      end,
    })
    if png then
      local read_file = deps.read_file
      deps.read_file = function(path)
        if calls.shot_files[path] then calls.shot_dims[path] = png end
        return read_file(path)
      end
    end
    local code = smoke.run(deps, { tier = "matrix", scenes = { "revive" }, viewports = viewport, timeout = 5 })
    return code, report_of(calls).rounds[1]
  end

  it("A3：实测两档复活画幅中 EUI 根用设计尺寸，截图匹配物理视口", function()
    for _, case in ipairs({
      { label = "1280x720", width = 1280, height = 720, root_h = 1080 },
      { label = "4x3", width = 1345, height = 1009, root_h = 1441 },
    }) do
      local code, round = run_dimensions(case.label, {
        device_width = 1920, device_height = case.root_h,
        root_width = 1920, root_height = case.root_h,
        camera_width = case.width, camera_height = case.height,
      })
      assert.are.equal(0, code, round.error)
      assert.is_true(round.ok)
      assert.are.equal(1920, round.device_resolution.width)
      assert.are.equal(case.root_h, round.root_size.height)
      assert.are.equal(case.width, round.screenshot_size.width)
      assert.are.equal(case.height, round.screenshot_size.height)
    end
  end)

  it("A3：相机偏离请求或 PNG 偏离相机时分别失败", function()
    local resolution = {
      device_width = 1920, device_height = 1080, root_width = 1920, root_height = 1080,
      camera_width = 640, camera_height = 360,
    }
    local code, round = run_dimensions("1280x720", resolution)
    assert.are.equal(1, code)
    assert.is_false(round.ok)
    assert.matches("A3 相机视口", round.error)
    resolution.camera_width, resolution.camera_height = 1280, 720
    code, round = run_dimensions("1280x720", resolution, { width = 1920, height = 1080 })
    assert.are.equal(1, code)
    assert.is_false(round.ok)
    assert.matches("A3 截图 PNG", round.error)
  end)

  it("A3：物理画幅正确时仍拒绝 EUI 比例错误、根尺寸不符和根缺失", function()
    local resolution = {
      device_width = 1920, device_height = 1440, root_width = 1920, root_height = 1440,
      camera_width = 1280, camera_height = 720,
    }
    local code, round = run_dimensions("1280x720", resolution)
    assert.are.equal(1, code)
    assert.matches("A3 EUI 比例", round.error)
    resolution.device_height = 1080
    for _, root_height in ipairs({ 1440, 0 }) do
      resolution.root_height = root_height
      code, round = run_dimensions("1280x720", resolution)
      assert.are.equal(1, code)
      assert.matches("A3 EUI 根尺寸", round.error)
    end
  end)

  it("A4：轮次 errors/warnings 标注 viewport/scene 合并到总报告顶层", function()
    local deps, calls = fake.make({
      trace_sequence = { { error_count = 2, warning_count = 0 } },
      errors = { { message = "boom1" }, { message = "boom2" } },
    })
    assert.are.equal(1, smoke.run(deps, { tier = "matrix", scenes = { "color" }, viewports = "4x3", timeout = 5 }))
    local report = report_of(calls)
    assert.is_true(#report.errors >= 2, "顶层 errors 应汇总轮次启动错误")
    assert.are.equal("4x3", report.errors[1].viewport)
    assert.are.equal("color", report.errors[1].scene)

    local warn_deps, wc = fake.make({ warning_count = 2, grep_pages = end_pages(1, nil, { "color" }) })
    assert.are.equal(0, smoke.run(warn_deps, { tier = "matrix", scenes = { "color" }, viewports = "4x3", timeout = 5, allow_warnings = true }))
    local wreport = report_of(wc)
    assert.is_true(#wreport.warnings >= 1)
    assert.are.equal("4x3", wreport.warnings[1].viewport)
    assert.are.equal("color", wreport.warnings[1].scene)
  end)

  it("C10：gm/revive 在生产构建未指定 expect-mode 时显式报开发构建要求；UI 未就绪不注入", function()
    local prod_deps, prod_calls = fake.make({ server_gm = false, client_gm = false })
    assert.are.equal(1, smoke.run(prod_deps, { tier = "matrix", scenes = { "gm" }, viewports = "4x3", timeout = 5 }))
    local round = report_of(prod_calls).rounds[1]
    assert.is_false(round.ok)
    assert.is_truthy(round.error and round.error:find("开发构建", 1, true), tostring(round.error))
    assert.are.equal(0, #file_injections(prod_calls))

    local cold_deps, cold_calls = fake.make({ empty_ui_root = true })
    assert.are.equal(1, smoke.run(cold_deps, { tier = "matrix", scenes = { "color" }, viewports = "4x3", timeout = 2 }))
    assert.is_false(report_of(cold_calls).rounds[1].ok)
    assert.are.equal(0, #file_injections(cold_calls))

    local allowed_prod_scenes = smoke.parse_args({ "--tier", "matrix", "--scenes", "color,hud", "--expect-mode", "prod" })
    assert.is_table(allowed_prod_scenes, "仅含 color,hud 的矩阵与 expect-mode prod 不冲突")
  end)

  it("J4/B2：同名秒级证据目录自动追加序号，--clean-evidence 缺 report.json 或带序号规则核验", function()
    local deps, calls = fake.make({
      existing_dirs = { ["D:/fake/repo/evidence/playtest-20261224-160000"] = true },
      log_pages_by_call = { {
        matches = { "[TEST:BEGIN] color_panel", "[TEST:END] color_panel | passed=2 failed=0" },
        cursor = { fileIdentity = "f", offset = 1 },
      } },
    })
    assert.are.equal(0, smoke.run(deps, { tier = "matrix", scenes = { "color" }, viewports = "4x3", timeout = 5 }))
    assert.is_string(calls.files["D:/fake/repo/evidence/playtest-20261224-160000-2/report.json"])
    assert.is_nil(calls.files["D:/fake/repo/evidence/playtest-20261224-160000/report.json"])

    local clean_deps, cc = fake.make({})
    assert.are.equal(1, smoke.run(clean_deps, { clean_evidence = "20261224-160000-2" }))
    assert.are.equal(0, #cc.removed, "目录内无 report.json 时拒绝删除")
    cc.files["D:/fake/repo/evidence/playtest-20261224-160000-2/report.json"] = "{}"
    assert.are.equal(0, smoke.run(clean_deps, { clean_evidence = "20261224-160000-2" }))
    assert.are.equal(1, #cc.removed)
  end)
end)
