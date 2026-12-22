local dkjson = require("dkjson")
local editor_cli = require("tools.editor_cli")
local finalize = require("tools.editor_finalize")
local seam = require("tools.seam")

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
  local calls = {
    validate = 0, diff = 0, push = 0, pull = 0, pull_extra_args = 0,
    push_opts = {}, eggy_writes = {}, local_removals = {}, workspaces = {},
  }
  local diffs = spec.diffs or { diff_ok() }
  local eggy_raw = spec.eggy_raw
    or '{\n  "isSEMap": true,\n  "excludePatterns": [\n    "data"\n  ]\n}\n'
  local model = spec.map_only_model and {
    active = {},
    local_present = {},
    extra_local = spec.only_local or {},
  } or nil
  if model then
    for _, p in ipairs(spec.map_only_model) do model.active[#model.active + 1] = p end
  end

  local function excluded(path)
    local tbl = dkjson.decode(eggy_raw)
    for _, pat in ipairs((type(tbl) == "table" and tbl.excludePatterns) or {}) do
      local base = pat:gsub("^%./", ""):gsub("/%*$", ""):gsub("/+$", "")
      if path == base or path:sub(1, #base + 1) == base .. "/" then return true end
    end
    return false
  end

  local function model_diff()
    local map_only = {}
    for _, item in ipairs(model.active) do
      -- 实机约束：被 excludePatterns 命中的地图文件忽略本地状态，仍列为 only-on-map。
      if excluded(item) or not model.local_present[item] then map_only[#map_only + 1] = item end
    end
    return diff_ok({ only_local = model.extra_local, map_only = map_only, unchanged = spec.unchanged or 7 })
  end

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
      if model then return model_diff() end
      return diffs[calls.diff] or diffs[#diffs]
    end,
    push = function(_, ws, opts)
      calls.push = calls.push + 1
      calls.push_opts[#calls.push_opts + 1] = opts
      calls.workspaces[#calls.workspaces + 1] = ws
      if type(spec.push) == "function" then return spec.push(ws, opts) end
      if model and not spec.push then
        local deleted = {}
        for i = #model.active, 1, -1 do
          local item = model.active[i]
          if not model.local_present[item] and not excluded(item) then
            table.insert(deleted, 1, item)
            table.remove(model.active, i)
          end
        end
        model.extra_local = {}
        return push_ok({ deleted = deleted, deletions_skipped = {} })
      end
      return spec.push or push_ok()
    end,
    pull = function(_, _, ...)
      calls.pull = calls.pull + 1
      calls.pull_extra_args = calls.pull_extra_args + select("#", ...)
      if model then
        for _, item in ipairs(model.active) do model.local_present[item] = true end
        for _, extra in ipairs(spec.after_pull_extra or {}) do model.active[#model.active + 1] = extra end
      end
      if spec.on_pull then
        local next_raw = spec.on_pull(eggy_raw)
        if type(next_raw) == "string" then eggy_raw = next_raw end
      end
      return spec.pull or respond(0, { ok = true, data = { created = {} }, meta = { warnings = {} } })
    end,
    remove_local_files = function(ws, paths)
      calls.local_removals[#calls.local_removals + 1] = { ws = ws, paths = paths }
      if spec.remove_local_error then return nil, spec.remove_local_error end
      if model then
        for _, p in ipairs(paths) do model.local_present[p] = nil end
      end
      return true
    end,
    read_eggy_json = function()
      local tbl = dkjson.decode(eggy_raw)
      if type(tbl) ~= "table" then return nil, "假 eggy.json 不是合法 JSON" end
      return tbl, eggy_raw
    end,
    write_eggy_json = function(_, value)
      calls.eggy_writes[#calls.eggy_writes + 1] = value
      if type(value) == "string" then
        eggy_raw = value
      else
        eggy_raw = (dkjson.encode(value):gsub("\r\n", "\n")) .. "\n"
      end
      return true, eggy_raw
    end,
    get_eggy_raw = function() return eggy_raw end,
    local_exists = function(path) return model ~= nil and model.local_present[path] == true end,
    map_exists = function(path)
      if not model then return false end
      for _, item in ipairs(model.active) do if item == path then return true end end
      return false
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

  it("preflight 把 expected_owned 与地图侧 owned 合并，未授权时提前拒绝", function()
    local pre = finalize.preflight(WS, {
      allow_delete = false,
      expected_owned = { "client/gate/camera.lua", "data/ignore.lua", "server/old.lua" },
    }, fake_cli({ diffs = { diff_ok({ map_only = { "server/old.lua" } }) } }))
    assert.are.equal("refused", pre.status)
    assert.are.equal("needs-allow-delete", pre.reason)
    assert.are.same({ "client/gate/camera.lua", "server/old.lua" }, pre.owned)
    assert.matches("client/gate/camera.lua", pre.message, 1, true)

    local ok_pre = finalize.preflight(WS, {
      allow_delete = true,
      expected_owned = { "client/gate/camera.lua" },
    }, fake_cli({ diffs = { diff_ok({}) } }))
    assert.are.same({ status = "ok" }, ok_pre)
  end)

  it("三端内外混合时不再报 mixed-map-only：preflight 按 allow_delete 判定", function()
    local mixed = diff_ok({ map_only = { "server/old.lua", "temp/keep.lua" } })
    local pre = finalize.preflight(WS, { allow_delete = true }, fake_cli({ diffs = { mixed } }))
    assert.are.same({ status = "ok" }, pre)

    local pre_refused = finalize.preflight(WS, { allow_delete = false }, fake_cli({ diffs = { mixed } }))
    assert.are.equal("refused", pre_refused.status)
    assert.are.equal("needs-allow-delete", pre_refused.reason)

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

describe("editor_finalize 混合 map-only 精确删除", function()
  local RAW = '{\n  "isSEMap": true,\n  "excludePatterns": [\n    ".git",\n    "data"\n  ]\n}\n'
  local OWNED = { "client/gate/camera.lua", "server/old.lua" }
  local FOREIGN = { "data/CustomAsset.lua", "data/FontData.lua" }

  local function all_map_only()
    return { "server/old.lua", "data/CustomAsset.lua", "client/gate/camera.lua", "data/FontData.lua" }
  end

  it("pull 拉回 owned 后清本地副本再 --delete：owned 地图与本地均无，foreign 地图与本地均保留", function()
    local cli = fake_cli({
      eggy_raw = RAW,
      map_only_model = all_map_only(),
      only_local = { "client/new.lua" },
      unchanged = 8,
    })
    local res = finalize.run(WS, { allow_delete = true }, cli)
    assert.are.equal("verified", res.status, res.message)
    assert.are.same({ upsert = 1, delete = 2 }, res.pushed)
    assert.are.same(FOREIGN, res.foreign)
    assert.are.same({ delete = true }, cli.calls.push_opts[1])
    assert.are.equal(1, cli.calls.pull)
    assert.are.equal(0, cli.calls.pull_extra_args)
    assert.are.equal(3, cli.calls.diff)
    assert.are.equal(1, #cli.calls.local_removals)
    assert.are.same({ "server/old.lua", "client/gate/camera.lua" }, cli.calls.local_removals[1].paths)
    assert.is_table(cli.calls.eggy_writes[1])
    assert.are.same({ ".git" }, cli.calls.eggy_writes[1].excludePatterns)
    assert.are.equal(RAW, cli.calls.eggy_writes[#cli.calls.eggy_writes])
    assert.are.equal(RAW, cli.get_eggy_raw())
    for _, p in ipairs(OWNED) do
      assert.is_false(cli.map_exists(p))
      assert.is_false(cli.local_exists(p))
    end
    for _, p in ipairs(FOREIGN) do
      assert.is_true(cli.map_exists(p))
      assert.is_true(cli.local_exists(p))
    end
    assert.matches("三端外地图文件全部保留", table.concat(res.lines, "\n"), 1, true)
  end)

  it("清理拉回本地副本后 only-on-map 仍不等于预期 owned 时拒绝 --delete 并恢复 eggy.json", function()
    local cli = fake_cli({
      eggy_raw = RAW,
      map_only_model = all_map_only(),
      after_pull_extra = { "server/unexpected.lua" },
    })
    local res = finalize.run(WS, { allow_delete = true }, cli)
    assert.are.equal("failed", res.status)
    assert.are.equal("map-only-mismatch", res.reason)
    assert.are.equal(1, cli.calls.pull)
    assert.are.equal(1, #cli.calls.local_removals)
    assert.are.equal(0, cli.calls.push)
    assert.are.equal(RAW, cli.get_eggy_raw())
  end)

  it("pull 后本地清理失败时不执行 --delete 并恢复 eggy.json", function()
    local cli = fake_cli({
      eggy_raw = RAW,
      map_only_model = all_map_only(),
      remove_local_error = "模拟文件被占用",
    })
    local res = finalize.run(WS, { allow_delete = true }, cli)
    assert.are.equal("failed", res.status)
    assert.are.equal("local-cleanup-failed", res.reason)
    assert.matches("模拟文件被占用", res.message, 1, true)
    assert.are.equal(0, cli.calls.push)
    assert.are.equal(RAW, cli.get_eggy_raw())
  end)

  it("pull 改动了临时 eggy.json 时立即用原字节恢复并失败", function()
    local cli = fake_cli({
      eggy_raw = RAW,
      map_only_model = all_map_only(),
      on_pull = function() return '{"excludePatterns":[]}' end,
    })
    local res = finalize.run(WS, { allow_delete = true }, cli)
    assert.are.equal("failed", res.status)
    assert.are.equal("pull-modified-eggy-json", res.reason)
    assert.are.equal(0, cli.calls.push)
    assert.are.equal(0, #cli.calls.local_removals)
    assert.are.equal(RAW, cli.get_eggy_raw())
  end)

  it("混合流程中 push 失败也会恢复原 eggy.json 字节", function()
    local cli = fake_cli({
      eggy_raw = RAW,
      map_only_model = all_map_only(),
      push = cli_error(9, "CODE_SYNC_CHANGED"),
    })
    local res = finalize.run(WS, { allow_delete = true }, cli)
    assert.are.equal("failed", res.status)
    assert.are.equal("push-failed", res.reason)
    assert.are.equal(RAW, cli.get_eggy_raw())
  end)

  it("剩余通配 excludePatterns 仍可能覆盖 foreign 时 fail-closed", function()
    local raw = '{"excludePatterns":["data","data/**/CustomAsset.lua"]}'
    local cli = fake_cli({
      eggy_raw = raw,
      diffs = { diff_ok({ map_only = { "server/old.lua", "data/sub/CustomAsset.lua" } }) },
    })
    local res = finalize.run(WS, { allow_delete = true }, cli)
    assert.are.equal("failed", res.status)
    assert.are.equal("eggy-exclude-unsupported", res.reason)
    assert.are.equal(0, cli.calls.pull)
    assert.are.equal(0, cli.calls.push)
    assert.are.equal(raw, cli.get_eggy_raw())
  end)

  it("owned-only --delete 返回非预期 deleted 条目时判失败", function()
    local cli = fake_cli({
      diffs = { diff_ok({ map_only = { "server/old.lua" } }) },
      push = push_ok({ deleted = { "server/old.lua", "data/Prefab.lua" } }),
    })
    local res = finalize.run(WS, { allow_delete = true }, cli)
    assert.are.equal("failed", res.status)
    assert.are.equal("unexpected-deletion", res.reason)
    assert.matches("data/Prefab.lua", res.message, 1, true)
    assert.are.equal(1, cli.calls.diff)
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
    assert.are.same({ EXE, "code", "pull", "--json", "--workspace", WS },
      editor_cli.build_argv("pull", EXE, WS))
    assert.are.same({ EXE, "code", "push", "--json", "--workspace", WS },
      editor_cli.build_argv("push", EXE, WS, { delete = false }))
    assert.are.same({ EXE, "code", "push", "--delete", "--yes", "--json", "--workspace", WS },
      editor_cli.build_argv("push", EXE, WS, { delete = true }))
  end)

  it("read/write eggy.json：表编码为 LF，字符串恢复原字节且 pull 不经 --yes", function()
    local old_read, old_write = seam.read_file, seam.write_file
    local raw = '{\n  "excludePatterns": ["data"]\n}\n'
    local written_path, written_body
    seam.read_file = function() return raw end
    seam.write_file = function(path, body) written_path, written_body = path, body; return true end
    local ok, err = pcall(function()
      local tbl, got_raw = editor_cli.read_eggy_json("D:\\ws\\")
      assert.are.same({ "data" }, tbl.excludePatterns)
      assert.are.equal(raw, got_raw)

      assert.is_true(editor_cli.write_eggy_json("D:/ws", { excludePatterns = {} }))
      assert.are.equal("D:/ws/eggy.json", written_path)
      assert.is_nil(written_body:find("\r", 1, true))

      assert.is_true(editor_cli.write_eggy_json("D:/ws", raw))
      assert.are.equal(raw, written_body)
    end)
    seam.read_file, seam.write_file = old_read, old_write
    assert.is_true(ok, err)
  end)

  it("remove_local_files 拒绝路径穿越、绝对路径与目录，且批量先校验不部分删除", function()
    local old_exists, old_is_dir, old_remove = seam.exists, seam.is_dir, seam.remove
    local removed = {}
    local gone = {}
    seam.exists = function(path) return not gone[path] end
    seam.is_dir = function(path) return path:sub(-5) == "/dir" end
    seam.remove = function(path) removed[#removed + 1] = path; gone[path] = true; return true end
    local ok, err = pcall(function()
      for _, paths in ipairs({
        { "../outside.lua" },
        { "client/../../outside.lua" },
        { "..\\escape.lua" },
        { "client/./a.lua" },
        { "D:/abs.lua" },
        { "/abs.lua" },
        { "//server/share.lua" },
        { "C:foo.lua" },
        { "client/dir/" },
        { "" },
        { "client/good.lua", "../outside.lua" },
      }) do
        local ok_rm = editor_cli.remove_local_files(WS, paths)
        assert.is_nil(ok_rm)
      end
      assert.is_nil(editor_cli.remove_local_files("relative/ws", { "client/a.lua" }))
      assert.are.equal(0, #removed)

      assert.is_true(editor_cli.remove_local_files(WS, { "client/good.lua", "server/old.lua" }))
      assert.are.same({ WS .. "/client/good.lua", WS .. "/server/old.lua" }, removed)
    end)
    seam.exists, seam.is_dir, seam.remove = old_exists, old_is_dir, old_remove
    assert.is_true(ok, err)
  end)
end)
