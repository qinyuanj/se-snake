local dkjson = require("dkjson")
local editor_cli = require("tools.editor_cli")
local finalize = require("tools.editor_finalize")

local WS = "D:/fixture/host"
local EXE = "C:/fixture/editor-cli.exe"

local function respond(code, body, stderr)
  local stdout = type(body) == "table" and dkjson.encode(body) or (body or "")
  return editor_cli.parse_json_response(code, stdout, stderr or "")
end

local function validate_ok()
  return respond(0, { ok = true, data = { valid = true, is_se_map = true, issues = {} }, meta = { warnings = {} } })
end

local function changelist(t)
  return {
    ["only-local"] = t.only_local or {},
    differs = t.differs or {},
    ["only-on-map"] = t.map_only or {},
    unchanged = t.unchanged or 7,
  }
end

local function diff_ok(t, channel)
  return respond(0, {
    ok = true,
    data = { channel = channel or "editor", changelist = changelist(t or {}) },
    meta = { warnings = {} },
  })
end

local function cli_error(code, error_code, message)
  return respond(code, { ok = false, error = { code = error_code, message = message or error_code }, meta = { warnings = {} } })
end

local function push_ok(data)
  return respond(0, { ok = true, data = data or { deletions_skipped = {} }, meta = { warnings = {} } })
end

local function fake_cli(spec)
  spec = spec or {}
  local calls = { validate = 0, diff = 0, push = 0, push_opts = {}, workspaces = {} }
  local diffs = spec.diffs or { diff_ok() }
  return {
    calls = calls,
    locate = function()
      if spec.exe == false then return nil, "fixture 里没有 editor-cli" end
      return EXE
    end,
    has_project = function() return spec.project ~= false end,
    validate = function(_, ws)
      calls.validate = calls.validate + 1
      calls.workspaces[#calls.workspaces + 1] = ws
      return spec.validate or validate_ok()
    end,
    diff = function(_, ws)
      calls.diff = calls.diff + 1
      calls.workspaces[#calls.workspaces + 1] = ws
      return diffs[calls.diff] or diffs[#diffs]
    end,
    push = function(_, ws, opts)
      calls.push = calls.push + 1
      calls.push_opts[#calls.push_opts + 1] = opts
      calls.workspaces[#calls.workspaces + 1] = ws
      return spec.push or push_ok()
    end,
  }
end

local function adapter_calls(cli)
  return cli.calls.validate + cli.calls.diff + cli.calls.push
end

describe("editor_finalize 严格 validate", function()
  it("validate 退出 6 且 valid=false 时失败，且不再调用 diff", function()
    local cli = fake_cli({
      validate = respond(6, {
        ok = true,
        data = { valid = false, issues = { { code = "LUA_SYNTAX", message = "bad token" } } },
        meta = { warnings = {} },
      }),
    })
    local res = finalize.run(WS, {}, cli)
    assert.are.equal("failed", res.status)
    assert.are.equal("validate-failed", res.reason)
    assert.are.equal(6, res.exit)
    assert.matches("bad token", res.message, 1, true)
    assert.are.equal(0, cli.calls.diff)
    assert.are.equal(0, cli.calls.push)
  end)

  it("validate 退出 0 但 meta.warnings 非空时失败", function()
    local cli = fake_cli({
      validate = respond(0, {
        ok = true,
        data = { valid = true, issues = {} },
        meta = { warnings = { "workspace has dotted file" } },
      }),
    })
    local res = finalize.run(WS, {}, cli)
    assert.are.equal("failed", res.status)
    assert.are.equal("validate-failed", res.reason)
    assert.matches("meta.warnings", res.message, 1, true)
    assert.are.equal(0, cli.calls.diff)
  end)

  it("validate data.warnings 非空时失败", function()
    local cli = fake_cli({
      validate = respond(0, { ok = true, data = { valid = true, issues = {}, warnings = { "w" } }, meta = {} }),
    })
    local res = finalize.run(WS, {}, cli)
    assert.are.equal("validate-failed", res.reason)
    assert.matches("data.warnings", res.message, 1, true)
  end)

  it("validate 崩溃（非 0、空 stdout、非 JSON）时失败并带退出码", function()
    local cases = {
      { code = -1073741819, stdout = "", stderr = "Unhandled exception" },
      { code = 0, stdout = "", stderr = "" },
      { code = 1, stdout = "System.NullReferenceException at ...", stderr = "" },
      { code = 0, stdout = "[info] starting\n{\"ok\":true}", stderr = "" },
    }
    for _, case in ipairs(cases) do
      local cli = fake_cli({ validate = editor_cli.parse_json_response(case.code, case.stdout, case.stderr) })
      local res = finalize.run(WS, {}, cli)
      assert.are.equal("failed", res.status)
      assert.are.equal("validate-failed", res.reason)
      assert.are.equal(case.code, res.exit)
      assert.matches("退出码 " .. tostring(case.code), res.message, 1, true)
      assert.are.equal(0, cli.calls.diff)
    end
  end)

  it("validate 字符串里含花括号时整段 JSON 正确解析", function()
    local failing = fake_cli({
      validate = editor_cli.parse_json_response(6,
        '{"ok":true,"data":{"valid":false,"issues":[{"message":"unexpected } near {"}]},"meta":{"warnings":[]}}', ""),
    })
    local res = finalize.run(WS, {}, failing)
    assert.are.equal("validate-failed", res.reason)
    assert.matches("unexpected } near {", res.message, 1, true)

    local passing = fake_cli({
      validate = editor_cli.parse_json_response(0,
        '{"ok":true,"data":{"valid":true,"note":"a}b{c","issues":[]},"meta":{"warnings":[]}}', ""),
    })
    assert.are.equal("verified", finalize.run(WS, {}, passing).status)
  end)
end)

describe("editor_finalize diff 判定", function()
  it("MAP_NOT_FOUND / EDITOR_NOT_FOUND 时 preflight 与 run 均跳过 map-not-open", function()
    for _, code in ipairs({ "MAP_NOT_FOUND", "EDITOR_NOT_FOUND" }) do
      local pre = finalize.preflight(WS, {}, fake_cli({ diffs = { cli_error(4, code) } }))
      assert.are.equal("skipped", pre.status)
      assert.are.equal("map-not-open", pre.reason)
      assert.is_true(#pre.lines > 0)

      local cli = fake_cli({ diffs = { cli_error(4, code) } })
      local res = finalize.run(WS, {}, cli)
      assert.are.equal("skipped", res.status)
      assert.are.equal("map-not-open", res.reason)
      assert.are.equal(0, cli.calls.push)
    end
  end)

  it("channel=offline 时 preflight 与 run 均跳过 map-offline", function()
    local offline = diff_ok({ only_local = { "server/a.lua" } }, "offline")
    local pre = finalize.preflight(WS, {}, fake_cli({ diffs = { offline } }))
    assert.are.equal("skipped", pre.status)
    assert.are.equal("map-offline", pre.reason)

    local cli = fake_cli({ diffs = { offline } })
    local res = finalize.run(WS, {}, cli)
    assert.are.equal("skipped", res.status)
    assert.are.equal("map-offline", res.reason)
    assert.are.equal(0, cli.calls.push)
  end)

  it("退出 3 CODE_BINDING_INVALID 或 PATH_COLLISION 时 fail-closed", function()
    local cases = { { 3, "CODE_BINDING_INVALID" }, { 5, "PATH_COLLISION" } }
    for _, case in ipairs(cases) do
      local pre = finalize.preflight(WS, {}, fake_cli({ diffs = { cli_error(case[1], case[2]) } }))
      assert.are.equal("failed", pre.status)
      assert.are.equal("diff-failed", pre.reason)
      assert.are.equal(case[1], pre.exit)
      assert.are.equal(case[2], pre.error_code)

      local cli = fake_cli({ diffs = { cli_error(case[1], case[2]) } })
      local res = finalize.run(WS, {}, cli)
      assert.are.equal("diff-failed", res.reason)
      assert.are.equal(0, cli.calls.push)
    end
  end)

  it("diff 输出不是合法 JSON 时 fail-closed", function()
    local res = finalize.preflight(WS, {}, fake_cli({
      diffs = { editor_cli.parse_json_response(0, "changelist: only-local=0", "") },
    }))
    assert.are.equal("failed", res.status)
    assert.are.equal("diff-failed", res.reason)
  end)

  it("only-on-map 只有计数没有路径时 fail-closed", function()
    local res = finalize.preflight(WS, { allow_delete = true }, fake_cli({
      diffs = { respond(0, { ok = true, data = { channel = "editor", changelist = {
        ["only-local"] = 0, differs = 0, ["only-on-map"] = 2, unchanged = 3,
      } } }) },
    }))
    assert.are.equal("failed", res.status)
    assert.are.equal("diff-failed", res.reason)
  end)
end)

describe("editor_finalize 推送与删除", function()
  it("无差异时 verified 且不调用 push", function()
    local cli = fake_cli({ diffs = { diff_ok({ unchanged = 113 }) } })
    local res = finalize.run(WS, {}, cli)
    assert.are.equal("verified", res.status)
    assert.are.same({ upsert = 0, delete = 0 }, res.pushed)
    assert.are.equal(113, res.unchanged)
    assert.are.same({}, res.foreign)
    assert.are.equal(0, cli.calls.push)
    assert.are.equal(1, cli.calls.diff)
  end)

  it("仅 only-local / differs 时 push 不带 delete，复核通过后校验计数", function()
    local cli = fake_cli({
      diffs = {
        diff_ok({ only_local = { "server/new.lua" }, differs = { "client/a.lua", "common/b.lua" }, unchanged = 5 }),
        diff_ok({ unchanged = 8 }),
      },
    })
    local res = finalize.run(WS, {}, cli)
    assert.are.equal("verified", res.status)
    assert.are.same({ upsert = 3, delete = 0 }, res.pushed)
    assert.are.equal(8, res.unchanged)
    assert.are.equal(1, cli.calls.push)
    assert.are.same({ delete = false }, cli.calls.push_opts[1])
    assert.are.equal(2, cli.calls.diff)
    assert.matches("已推送 3 个", table.concat(res.lines, "\n"), 1, true)
  end)

  it("计数为数字且用下划线键名时同样可用", function()
    local cli = fake_cli({
      diffs = {
        respond(0, { ok = true, data = { channel = "editor", changelist = {
          only_local = 1, differs = 2, only_on_map = {}, unchanged = 4,
        } } }),
        diff_ok({ unchanged = 7 }),
      },
    })
    local res = finalize.run(WS, {}, cli)
    assert.are.equal("verified", res.status)
    assert.are.same({ upsert = 3, delete = 0 }, res.pushed)
  end)

  it("三端内 only-on-map 且 allow_delete 时 push 带 delete", function()
    local cli = fake_cli({
      diffs = {
        diff_ok({ map_only = { "server\\old.lua", "client/gone.lua" } }),
        diff_ok({ unchanged = 9 }),
      },
    })
    local res = finalize.run(WS, { allow_delete = true }, cli)
    assert.are.equal("verified", res.status)
    assert.are.same({ delete = true }, cli.calls.push_opts[1])
    assert.are.same({ upsert = 0, delete = 2 }, res.pushed)
  end)

  it("缺 allow_delete 时 preflight 与 run 均 refused", function()
    local map_only = diff_ok({ map_only = { "server/old.lua" } })
    local pre = finalize.preflight(WS, { allow_delete = false }, fake_cli({ diffs = { map_only } }))
    assert.are.equal("refused", pre.status)
    assert.are.equal("needs-allow-delete", pre.reason)
    assert.are.same({ "server/old.lua" }, pre.owned)
    assert.matches("--allow-delete", pre.message, 1, true)

    local cli = fake_cli({ diffs = { map_only } })
    local res = finalize.run(WS, {}, cli)
    assert.are.equal("refused", res.status)
    assert.are.equal("needs-allow-delete", res.reason)
    assert.are.equal(0, cli.calls.push)
  end)

  it("preflight 授权后通过", function()
    local res = finalize.preflight(WS, { allow_delete = true },
      fake_cli({ diffs = { diff_ok({ map_only = { "server/old.lua" } }) } }))
    assert.are.same({ status = "ok" }, res)
  end)

  it("三端内外混合时即使 allow_delete 也失败", function()
    local mixed = diff_ok({ map_only = { "server/old.lua", "temp/keep.lua" } })
    local pre = finalize.preflight(WS, { allow_delete = true }, fake_cli({ diffs = { mixed } }))
    assert.are.equal("failed", pre.status)
    assert.are.equal("mixed-map-only", pre.reason)
    assert.matches("temp/keep.lua", pre.message, 1, true)

    local cli = fake_cli({ diffs = { mixed } })
    assert.are.equal("mixed-map-only", finalize.run(WS, { allow_delete = true }, cli).reason)
    assert.are.equal(0, cli.calls.push)
  end)

  it("opts.realms 决定三端归属", function()
    local res = finalize.preflight(WS, { realms = { "server" } },
      fake_cli({ diffs = { diff_ok({ map_only = { "client/old.lua" } }) } }))
    assert.are.same({ status = "ok" }, res)
  end)

  it("仅三端外文件时 verified，记录 foreign 且不带 delete", function()
    local cli = fake_cli({ diffs = { diff_ok({ map_only = { "editor_gen/x.lua", "main.lua" } }) } })
    local res = finalize.run(WS, {}, cli)
    assert.are.equal("verified", res.status)
    assert.are.same({ "editor_gen/x.lua", "main.lua" }, res.foreign)
    assert.are.equal(0, cli.calls.push)
    assert.matches("三端外", table.concat(res.lines, "\n"), 1, true)
  end)

  it("三端外文件与本地变更并存时 push 不带 delete，预期跳过的三端外删除不算失败", function()
    local cli = fake_cli({
      diffs = {
        diff_ok({ only_local = { "server/new.lua" }, map_only = { "editor_gen/x.lua" } }),
        diff_ok({ map_only = { "editor_gen/x.lua" } }),
      },
      push = push_ok({ deletions_skipped = { "editor_gen/x.lua" } }),
    })
    local res = finalize.run(WS, {}, cli)
    assert.are.equal("verified", res.status)
    assert.are.same({ delete = false }, cli.calls.push_opts[1])
    assert.are.same({ "editor_gen/x.lua" }, res.foreign)
  end)

  it("push 退出 6 / 9 时失败并带错误码", function()
    for _, case in ipairs({ { 6, "LUA_RUNTIME_ERROR" }, { 9, "CODE_SYNC_CHANGED" } }) do
      local cli = fake_cli({
        diffs = { diff_ok({ differs = { "server/a.lua" } }) },
        push = cli_error(case[1], case[2]),
      })
      local res = finalize.run(WS, {}, cli)
      assert.are.equal("failed", res.status)
      assert.are.equal("push-failed", res.reason)
      assert.are.equal(case[1], res.exit)
      assert.are.equal(case[2], res.error_code)
      assert.are.equal(1, cli.calls.diff)
    end
  end)

  it("push 退出 0 但 deletions_skipped 非空时失败", function()
    local cli = fake_cli({
      diffs = { diff_ok({ map_only = { "server/_trigger/a.lua", "server/old.lua" } }) },
      push = push_ok({ deletions_skipped = { { path = "server/_trigger/a.lua", reason = "excluded" } } }),
    })
    local res = finalize.run(WS, { allow_delete = true }, cli)
    assert.are.equal("failed", res.status)
    assert.are.equal("deletions-skipped", res.reason)
    assert.matches("server/_trigger/a.lua", res.message, 1, true)
    assert.are.equal(1, cli.calls.diff)
  end)

  it("push 后复核仍有残留时失败并列出文件", function()
    local cli = fake_cli({
      diffs = {
        diff_ok({ differs = { "server/a.lua", "client/b.lua" } }),
        diff_ok({ differs = { "client/b.lua" } }),
      },
    })
    local res = finalize.run(WS, {}, cli)
    assert.are.equal("failed", res.status)
    assert.are.equal("post-push-unsynced", res.reason)
    assert.matches("client/b.lua", res.message, 1, true)
  end)

  it("push 后复核变为 offline 时失败", function()
    local cli = fake_cli({
      diffs = { diff_ok({ differs = { "server/a.lua" } }), diff_ok({}, "offline") },
    })
    local res = finalize.run(WS, {}, cli)
    assert.are.equal("failed", res.status)
    assert.are.equal("post-push-offline", res.reason)
  end)

  it("push 后复核报 MAP_NOT_FOUND 时失败而非跳过", function()
    local cli = fake_cli({
      diffs = { diff_ok({ differs = { "server/a.lua" } }), cli_error(4, "MAP_NOT_FOUND") },
    })
    local res = finalize.run(WS, {}, cli)
    assert.are.equal("failed", res.status)
    assert.are.equal("MAP_NOT_FOUND", res.error_code)
  end)
end)

describe("editor_finalize 前置探针", function()
  it("缺 editor-cli 或缺 eggy.json 时跳过且不调用任何命令", function()
    local cases = {
      { spec = { exe = false }, reason = "missing-editor-cli" },
      { spec = { project = false }, reason = "missing-eggy-json" },
    }
    for _, case in ipairs(cases) do
      for _, fn in ipairs({ finalize.preflight, finalize.run }) do
        local cli = fake_cli(case.spec)
        local res = fn(WS, { allow_delete = true }, cli)
        assert.are.equal("skipped", res.status)
        assert.are.equal(case.reason, res.reason)
        assert.is_true(#res.lines > 0)
        assert.are.equal(0, adapter_calls(cli))
      end
    end
  end)

  it("宿主路径反斜杠统一为正斜杠后传给 adapter", function()
    local cli = fake_cli()
    finalize.run("D:\\fixture\\host", {}, cli)
    assert.are.same({ WS, WS }, cli.calls.workspaces)
  end)

  it("preflight 与 run 不向全局 print 写任何东西", function()
    local printed = {}
    local real_print = _G.print
    _G.print = function(...) printed[#printed + 1] = table.concat({ ... }, "\t") end
    local ok, err = pcall(function()
      finalize.preflight(WS, {}, fake_cli({ exe = false }))
      finalize.preflight(WS, {}, fake_cli({ diffs = { diff_ok({ map_only = { "server/old.lua" } }) } }))
      finalize.run(WS, {}, fake_cli({ diffs = { cli_error(4, "MAP_NOT_FOUND") } }))
      finalize.run(WS, {}, fake_cli({
        diffs = { diff_ok({ differs = { "server/a.lua" }, map_only = { "x/y.lua" } }), diff_ok({ map_only = { "x/y.lua" } }) },
      }))
      finalize.run(WS, {}, fake_cli({ validate = respond(6, "") }))
    end)
    _G.print = real_print
    assert.is_true(ok, err)
    assert.are.same({}, printed)
  end)
end)

describe("editor_cli adapter", function()
  local function deps(vars, files)
    return {
      env = function(name) return vars[name] end,
      exists = function(path) return files[path] == true end,
    }
  end

  local DEFAULT = "C:/Users/me/" .. editor_cli.EDITOR_CLI_REL

  it("locate 按 EGGITOR_CLI > 默认路径 > PATH 的顺序查找", function()
    local vars = { EGGITOR_CLI = "E:\\tools\\editor-cli.exe", USERPROFILE = "C:\\Users\\me", PATH = "F:\\bin;G:\\bin" }
    local all = { ["E:/tools/editor-cli.exe"] = true, [DEFAULT] = true, ["G:/bin/editor-cli.exe"] = true }
    assert.are.equal("E:/tools/editor-cli.exe", editor_cli.locate(deps(vars, all)))

    all["E:/tools/editor-cli.exe"] = nil
    assert.are.equal(DEFAULT, editor_cli.locate(deps(vars, all)))

    all[DEFAULT] = nil
    assert.are.equal("G:/bin/editor-cli.exe", editor_cli.locate(deps(vars, all)))

    local exe, why = editor_cli.locate(deps(vars, {}))
    assert.is_nil(exe)
    assert.matches(editor_cli.EDITOR_CLI_ENV, why, 1, true)
    assert.matches(DEFAULT, why, 1, true)
  end)

  it("parse_json_response 只解析 stdout，stderr 原样保留", function()
    local res = editor_cli.parse_json_response(0,
      '\n{"ok":true,"data":{"valid":true},"meta":{"warnings":[]}}\r\n', "warn: slow disk {x}")
    assert.is_nil(res.json_err)
    assert.is_true(res.ok)
    assert.is_true(res.data.valid)
    assert.are.equal("warn: slow disk {x}", res.stderr)

    local err = editor_cli.parse_json_response(4, '{"ok":false,"error":{"code":"MAP_NOT_FOUND","message":"m"}}', "")
    assert.is_false(err.ok)
    assert.are.equal("MAP_NOT_FOUND", err.error.code)
    assert.are.equal(4, err.exit)
  end)

  it("parse_json_response 对空输出、日志混入、多余内容记 json_err", function()
    for _, stdout in ipairs({ "", "  \n", "log line\n{\"ok\":true}", "{\"ok\":true} trailing", "[1,2]" }) do
      local res = editor_cli.parse_json_response(0, stdout, "")
      assert.is_string(res.json_err)
      assert.is_false(res.ok)
      assert.is_nil(res.data)
    end
  end)

  it("build_argv 拼出三条命令", function()
    assert.are.same({ EXE, "code", "validate", "--strict", "--json", "--workspace", WS },
      editor_cli.build_argv("validate", EXE, WS))
    assert.are.same({ EXE, "code", "diff", "--json", "--workspace", WS }, editor_cli.build_argv("diff", EXE, WS))
    assert.are.same({ EXE, "code", "push", "--json", "--workspace", WS },
      editor_cli.build_argv("push", EXE, WS, { delete = false }))
    assert.are.same({ EXE, "code", "push", "--delete", "--yes", "--json", "--workspace", WS },
      editor_cli.build_argv("push", EXE, WS, { delete = true }))
  end)
end)
