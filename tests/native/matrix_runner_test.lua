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

local function end_pages(count, suffix)
  local pages = {}
  for i = 1, count do
    pages[#pages + 1] = {
      matches = {
        "[TEST:BEGIN] suite_" .. i,
        "[TEST:GEOM] geom_" .. i .. " w=1920",
        "[TEST:SCREENSHOT_REQUEST] shot_" .. i,
      },
      cursor = { fileIdentity = "win:matrix", offset = i * 200 },
    }
    pages[#pages + 1] = {
      matches = { "[TEST:END] suite_" .. i .. " | passed=" .. tostring(suffix or 12) .. " failed=0" },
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
      assert.are.equal(round.device_resolution.width, round.screenshot_size.width)
      assert.are.equal(round.device_resolution.height, round.screenshot_size.height)
      assert.is_true(#round.geom >= 1)
      assert.is_true(#round.screenshots >= 1)
      assert.are.equal(0, round.summary.errorCount)
      assert.are.equal(0, round.summary.warningCount)
    end
    assert.are.equal(1166, report.rounds[1].device_resolution.width)
    assert.are.equal(1280, report.rounds[6].device_resolution.width)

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
    local deps, calls = fake.make({ grep_pages = end_pages(4) })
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
      log_pages_by_call = end_pages(4),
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
    local deps1, calls1 = fake.make({ shot_fail_times = 10, grep_pages = end_pages(1) })
    assert.are.equal(1, smoke.run(deps1, { tier = "matrix", scenes = { "color" }, viewports = "4x3", timeout = 5 }))
    local r1 = report_of(calls1)
    assert.are.equal(1, #r1.rounds)
    assert.is_false(r1.rounds[1].ok)
    local deps2, calls2 = fake.make({ shot_no_file = true, grep_pages = end_pages(1) })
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

    local warn_deps = fake.make({ warning_count = 2, grep_pages = end_pages(1) })
    assert.are.equal(1, smoke.run(warn_deps, { tier = "matrix", scenes = { "color" }, viewports = "4x3", timeout = 5 }))
    local allow_deps, ac = fake.make({ warning_count = 2, grep_pages = end_pages(1) })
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
end)
