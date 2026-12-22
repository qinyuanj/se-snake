local core = require("tools.deploy_core")
local deploy = require("tools.deploy")

local ROOT = "/repo"
local WS = "/host"
local NOW = 1700000000

local function parent_of(path) return path:match("^(.*)/[^/]+$") end
local function base_of(path) return path:match("([^/]+)$") end

local function new_fs(opts)
  opts = opts or {}
  local nodes, ops, hooks = {}, {}, {}
  local fs = { ops = ops, hooks = hooks, nodes = nodes }
  local function key(path) return opts.ci and path:lower() or path end
  local function node(path) return path and nodes[key(path)] end

  local function mkdirs(path)
    if path == nil or path == "" then return end
    local n = node(path)
    if n then
      assert(n.dir, "不是目录: " .. path)
      return
    end
    local parent = parent_of(path)
    local real = path
    if parent and parent ~= "" then
      mkdirs(parent)
      real = node(parent).path .. "/" .. base_of(path)
    end
    nodes[key(path)] = { path = real, dir = true }
  end

  local function put(path, body, extra)
    local parent = parent_of(path)
    mkdirs(parent)
    local n = node(path)
    if n then
      assert(not n.dir, "目标是目录: " .. path)
      n.body = body
    else
      n = { path = (parent and parent ~= "" and node(parent).path or "") .. "/" .. base_of(path), body = body }
      nodes[key(path)] = n
    end
    n.mtime = (extra and extra.mtime) or NOW
    n.size = extra and extra.size or nil
  end

  function fs.file(path, body, extra) put(path, body, extra) end
  function fs.dir(path) mkdirs(path) end

  function fs.exists(path) return node(path) ~= nil end
  function fs.is_dir(path)
    local n = node(path)
    return n ~= nil and n.dir == true
  end
  function fs.list_entries(dir)
    local out = {}
    if not fs.is_dir(dir) then return out end
    local k = key(dir)
    for nk, n in pairs(nodes) do
      if parent_of(nk) == k then out[#out + 1] = { name = base_of(n.path), dir = n.dir == true } end
    end
    table.sort(out, function(a, b) return a.name < b.name end)
    return out
  end
  function fs.list_files(dir)
    if not fs.is_dir(dir) then return nil end
    local acc = {}
    local function walk(path, prefix)
      for _, e in ipairs(fs.list_entries(path)) do
        if e.dir then walk(path .. "/" .. e.name, prefix .. e.name .. "/") else acc[#acc + 1] = prefix .. e.name end
      end
    end
    walk(dir, "")
    table.sort(acc)
    return acc
  end
  function fs.read_file(path)
    local n = node(path)
    if not n or n.dir then return nil, "缺文件: " .. tostring(path) end
    return n.body
  end
  function fs.size(path)
    if hooks.size then return hooks.size(path) end
    local n = node(path)
    if not n or n.dir then return nil end
    return n.size or #n.body
  end
  function fs.mtime(path)
    local n = node(path)
    return n and n.mtime or nil
  end
  function fs.write_file(path, body)
    ops[#ops + 1] = "write " .. path
    if hooks.write then
      body = hooks.write(path, body)
      if body == nil then return true end
    end
    put(path, body)
    return true
  end
  function fs.ensure_dir(path)
    ops[#ops + 1] = "ensure_dir " .. path
    mkdirs(path)
  end
  function fs.remove(path)
    ops[#ops + 1] = "remove " .. path
    if hooks.remove then
      local ok, err = hooks.remove(path)
      if not ok then return nil, err end
    end
    local k = key(path)
    for nk in pairs(nodes) do
      if nk == k or nk:sub(1, #k + 1) == k .. "/" then nodes[nk] = nil end
    end
    return true
  end
  function fs.rmdir(path)
    if #fs.list_entries(path) > 0 then return nil, "目录非空" end
    ops[#ops + 1] = "rmdir " .. path
    nodes[key(path)] = nil
    return true
  end

  function fs.mutations()
    local n = 0
    for _, op in ipairs(ops) do
      if not op:match("^finalize%.") then n = n + 1 end
    end
    return n
  end
  function fs.real_name(path)
    local n = node(path)
    return n and base_of(n.path) or nil
  end

  mkdirs(ROOT .. "/client")
  mkdirs(ROOT .. "/common")
  mkdirs(ROOT .. "/server")
  mkdirs(WS)
  return fs
end

local function new_finalize(fs, script)
  script = script or {}
  local f = { calls = {} }
  function f.preflight(ws, o)
    f.calls[#f.calls + 1] = { name = "preflight", ws = ws, opts = o }
    fs.ops[#fs.ops + 1] = "finalize.preflight"
    return script.preflight or { status = "ok" }
  end
  function f.run(ws, o)
    f.calls[#f.calls + 1] = { name = "run", ws = ws, opts = o }
    fs.ops[#fs.ops + 1] = "finalize.run"
    return script.run or {
      status = "verified",
      lines = { "编辑器同步完成" },
      pushed = { upsert = 0, delete = 0 },
      unchanged = 0,
      foreign = {},
    }
  end
  return f
end

local function new_ctx(fs, script)
  return {
    root = ROOT,
    ws = WS,
    fs = fs,
    finalize = new_finalize(fs, script),
    clock = function() return NOW end,
  }
end

local function run_cli(ctx, opts)
  local out = { stdout = {}, stderr = {} }
  local code = deploy.run(opts or {}, ctx, {
    print = function(line) out.stdout[#out.stdout + 1] = line end,
    err = function(line) out.stderr[#out.stderr + 1] = line end,
  })
  out.text = table.concat(out.stdout, "\n")
  out.err = table.concat(out.stderr, "\n")
  return code, out
end

local function index_of(list, pred)
  for i, v in ipairs(list) do
    if pred(v) then return i end
  end
  return nil
end

local function deep_copy(v)
  if type(v) ~= "table" then return v end
  local out = {}
  for k, x in pairs(v) do out[k] = deep_copy(x) end
  return out
end

local function assert_converged(ctx)
  local after = assert(core.plan(ctx, { clean = false }))
  assert.same({ {}, {}, {} }, { after.changes.add, after.changes.change, after.changes.delete })
end

describe("deploy_core 计划与执行", function()
  it("顶层与嵌套只同步 .lua：大小写不敏感、排除裸 .lua 与非 .lua", function()
    local fs = new_fs()
    fs.file(ROOT .. "/client/main.lua", "m")
    fs.file(ROOT .. "/client/.lua", "bare")
    fs.file(ROOT .. "/client/README.md", "# r")
    fs.file(ROOT .. "/client/Boot.LUA", "b")
    fs.file(ROOT .. "/client/pkg/a.lua", "a")
    fs.file(ROOT .. "/client/pkg/b.txt", "t")
    fs.file(ROOT .. "/client/pkg/sub/.lua", "bare")
    fs.file(ROOT .. "/client/pkg/sub/C.LUA", "c")
    local ctx = new_ctx(fs)

    local p = assert(core.plan(ctx))
    assert.same({ "client/Boot.LUA", "client/main.lua", "client/pkg/a.lua", "client/pkg/sub/C.LUA" }, p.changes.add)
    assert.same({}, p.changes.delete)
    assert.are.equal(0, fs.mutations())

    local res = core.apply(p, ctx, {})
    assert.are.equal("ok", res.status, res.error)
    assert.are.equal(0, res.exit_code)
    assert.same({ "a.lua", "sub/C.LUA" }, fs.list_files(WS .. "/client/pkg"))
    assert.is_false(fs.exists(WS .. "/client/.lua"))
    assert.is_false(fs.exists(WS .. "/client/README.md"))
    assert.are.equal("b", fs.read_file(WS .. "/client/Boot.LUA"))
    assert_converged(ctx)
  end)

  it("清理宿主非 .lua 残留与变空子目录，建出空源目录，保留有源对应的空目录", function()
    local fs = new_fs()
    fs.file(ROOT .. "/client/pkg/a.lua", "a")
    fs.file(ROOT .. "/client/pkg/keep/readme.md", "# k")
    fs.file(ROOT .. "/client/assets/readme.md", "# only")
    fs.dir(ROOT .. "/server/blank")
    fs.file(WS .. "/client/pkg/a.lua", "a")
    fs.file(WS .. "/client/pkg/mock.html", "<html/>")
    fs.file(WS .. "/client/pkg/keep/z.txt", "z")
    fs.file(WS .. "/client/pkg/old/x.lua", "x")
    fs.file(WS .. "/client/pkg/old/deep/y.txt", "y")
    fs.file(WS .. "/client/notes.md", "n")
    local ctx = new_ctx(fs)

    local p = assert(core.plan(ctx))
    assert.same({ "client/assets/", "server/blank/" }, p.changes.add)
    assert.same({}, p.changes.change)
    assert.same({
      "client/notes.md",
      "client/pkg/keep/z.txt",
      "client/pkg/mock.html",
      "client/pkg/old/deep/y.txt",
      "client/pkg/old/x.lua",
    }, p.changes.delete)
    assert.are.equal(1, p.changes.unchanged)

    local res = core.apply(p, ctx, { allow_delete = true })
    assert.are.equal("ok", res.status, res.error)
    assert.is_false(fs.exists(WS .. "/client/pkg/old"))
    assert.is_true(fs.is_dir(WS .. "/client/pkg/keep"))
    assert.is_true(fs.is_dir(WS .. "/client/assets"))
    assert.same({}, fs.list_files(WS .. "/client/assets"))
    assert.is_true(fs.is_dir(WS .. "/server/blank"))
    assert.same({ "a.lua" }, fs.list_files(WS .. "/client/pkg"))
    assert_converged(ctx)
  end)

  it("文件与目录同名互换时替换宿主条目，且执行不修改计划", function()
    local fs = new_fs()
    fs.file(ROOT .. "/client/Mod/a.lua", "mod a")
    fs.file(ROOT .. "/client/Util.lua", "util")
    fs.file(WS .. "/client/Mod", "old file")
    fs.file(WS .. "/client/Util.lua/inner.lua", "old dir")
    local ctx = new_ctx(fs)

    local p = assert(core.plan(ctx))
    assert.same({ "client/Mod/a.lua", "client/Util.lua" }, p.changes.add)
    assert.same({ "client/Mod", "client/Util.lua/" }, p.changes.delete)
    assert.are.equal(0, fs.mutations())

    local snapshot = deep_copy(p)
    local res = core.apply(p, ctx, { allow_delete = true })
    assert.are.equal("ok", res.status, res.error)
    assert.same(snapshot, p)
    assert.is_true(fs.is_dir(WS .. "/client/Mod"))
    assert.are.equal("mod a", fs.read_file(WS .. "/client/Mod/a.lua"))
    assert.are.equal("util", fs.read_file(WS .. "/client/Util.lua"))
    assert_converged(ctx)
  end)

  it("大小写不敏感文件系统上的改名先删后写，内容相同也不会丢文件", function()
    local fs = new_fs({ ci = true })
    fs.file(ROOT .. "/client/a.lua", "same")
    fs.file(ROOT .. "/client/pkg/sub/x.lua", "x")
    fs.file(ROOT .. "/client/UI/b.lua", "b")
    fs.file(WS .. "/client/A.lua", "same")
    fs.file(WS .. "/client/pkg/Sub/X.lua", "x")
    fs.file(WS .. "/client/ui/b.lua", "b")
    local ctx = new_ctx(fs)

    local p = assert(core.plan(ctx))
    assert.same({ "client/UI/b.lua", "client/a.lua", "client/pkg/sub/x.lua" }, p.changes.add)
    assert.same({ "client/A.lua", "client/pkg/Sub/X.lua", "client/ui/" }, p.changes.delete)

    local res = core.apply(p, ctx, { allow_delete = true })
    assert.are.equal("ok", res.status, res.error)
    assert.are.equal("a.lua", fs.real_name(WS .. "/client/a.lua"))
    assert.are.equal("same", fs.read_file(WS .. "/client/a.lua"))
    assert.same({ "sub/x.lua" }, fs.list_files(WS .. "/client/pkg"))
    assert.are.equal("UI", fs.real_name(WS .. "/client/UI"))
    local removed = index_of(fs.ops, function(op) return op == "remove /host/client/A.lua" end)
    local written = index_of(fs.ops, function(op) return op == "write /host/client/a.lua" end)
    assert.is_truthy(removed and written and removed < written, table.concat(fs.ops, "\n"))
    assert_converged(ctx)
  end)

  it("写坏或漏写时事后逐字节校验失败，目录与单文件都不放过", function()
    local cases = {
      { hook = function(path, body) if path:match("pkg/a%.lua$") then return body .. "!" end return body end,
        expect = "内容不符: client/pkg/a.lua" },
      { hook = function(path, body) if path:match("main%.lua$") then return nil end return body end,
        expect = "缺: client/main.lua" },
      { hook = function(path, body) if path:match("main%.lua$") then return "" end return body end,
        expect = "内容不符: client/main.lua" },
    }
    for _, case in ipairs(cases) do
      local fs = new_fs()
      fs.file(ROOT .. "/client/pkg/a.lua", "a")
      fs.file(ROOT .. "/client/main.lua", "m")
      fs.hooks.write = case.hook
      local ctx = new_ctx(fs)
      local res = core.apply(assert(core.plan(ctx)), ctx, {})
      assert.are.equal("failed", res.status)
      assert.are.equal(1, res.exit_code)
      assert.matches("部署后校验失败", res.error, 1, true)
      assert.matches(case.expect, res.error, 1, true)
      assert.are.equal(1, #ctx.finalize.calls)
      assert.are.equal("preflight", ctx.finalize.calls[1].name)
    end
  end)

  it("三端根或宿主目录缺失时规划失败", function()
    local fs = new_fs()
    fs.remove(ROOT .. "/common")
    local p, err = core.plan(new_ctx(fs))
    assert.is_nil(p)
    assert.matches("本仓库缺部署根 common", err, 1, true)

    fs = new_fs()
    fs.remove(WS)
    p, err = core.plan(new_ctx(fs))
    assert.is_nil(p)
    assert.matches("编辑器宿主目录不存在", err, 1, true)

    local code, out = run_cli(new_ctx(fs), { apply = true })
    assert.are.equal(1, code)
    assert.matches("deploy: 编辑器宿主目录不存在", out.err, 1, true)
  end)
end)

describe("deploy CLI 薄壳", function()
  local function seeded(script)
    local fs = new_fs()
    fs.file(ROOT .. "/client/main.lua", "m")
    fs.file(ROOT .. "/server/Mgr/c.lua", "c")
    return fs, new_ctx(fs, script)
  end

  it("dry-run 零写入，apply 后再次规划幂等", function()
    local fs, ctx = seeded()
    local code, out = run_cli(ctx, {})
    assert.are.equal(0, code, out.err)
    assert.are.equal(0, fs.mutations())
    assert.same({}, ctx.finalize.calls)
    assert.matches("新增 2 项: client/main.lua, server/Mgr/c.lua", out.text, 1, true)
    assert.matches("deploy → /host: 2 新增, 0 修改, 0 删除, 0 未变", out.text, 1, true)
    assert.matches("deploy dry-run：未写入；使用 --apply 应用计划", out.text, 1, true)

    code, out = run_cli(ctx, { apply = true })
    assert.are.equal(0, code, out.err)
    assert.matches("deploy ok → /host", out.text, 1, true)
    assert.matches("编辑器同步完成", out.text, 1, true)
    assert.are.equal("editor_verified=true", out.stdout[#out.stdout])

    local before = fs.mutations()
    code, out = run_cli(ctx, {})
    assert.are.equal(0, code, out.err)
    assert.matches("deploy → /host: 0 新增, 0 修改, 0 删除, 2 未变", out.text, 1, true)
    code, out = run_cli(ctx, { apply = true })
    assert.are.equal(0, code, out.err)
    assert.matches("0 新增, 0 修改, 0 删除", out.text, 1, true)
    assert.are.equal(before, fs.mutations())
  end)

  it("--dev 只在宿主副本注入 GM 开关，工作树保持生产态；默认部署恢复关闭", function()
    local fs, ctx = seeded()
    fs.file(ROOT .. "/common/arena_rules/dev_config.lua", "local D = {}\nD.GM_ENABLED = false\nreturn D\n")
    fs.file(WS .. "/common/arena_rules/dev_config.lua", "local D = {}\nD.GM_ENABLED = false\nreturn D\n")

    local init_code, init_out = run_cli(ctx, { apply = true })
    assert.are.equal(0, init_code, init_out.err)

    local before_dev = assert(core.plan(ctx, { dev = true }))
    assert.same({ core.DEV_CONFIG_REL }, before_dev.changes.change)
    assert.are.equal(1, #before_dev.writes)

    local clean_dev = assert(core.plan(ctx, { dev = true, clean = true }))
    assert.are.equal(0, #clean_dev.writes)

    local code, out = run_cli(ctx, { dev = true, apply = true })
    assert.are.equal(0, code, out.err)
    assert.matches("D.GM_ENABLED = true", fs.read_file(WS .. "/common/arena_rules/dev_config.lua"), 1, true)
    assert.matches("D.GM_ENABLED = false", fs.read_file(ROOT .. "/common/arena_rules/dev_config.lua"), 1, true)

    local after_dev = assert(core.plan(ctx, { dev = true }))
    assert.same({}, after_dev.changes.change)
    assert.are.equal(0, #after_dev.writes)
    local after_prod = assert(core.plan(ctx, {}))
    assert.same({ core.DEV_CONFIG_REL }, after_prod.changes.change)

    code, out = run_cli(ctx, { apply = true })
    assert.are.equal(0, code, out.err)
    assert.matches("D.GM_ENABLED = false", fs.read_file(WS .. "/common/arena_rules/dev_config.lua"), 1, true)
    assert_converged(ctx)
  end)

  it("修改与删除计划逐项列出，dry-run 提示删除需要授权", function()
    local fs, ctx = seeded()
    fs.file(WS .. "/client/main.lua", "old")
    fs.file(WS .. "/client/stale.lua", "s")
    local code, out = run_cli(ctx, {})
    assert.are.equal(0, code, out.err)
    assert.matches("修改 1 项: client/main.lua", out.text, 1, true)
    assert.matches("删除 1 项: client/stale.lua", out.text, 1, true)
    assert.matches("删除项需要 --apply --allow-delete 才会执行", out.text, 1, true)
    assert.are.equal(0, fs.mutations())
  end)

  it("删除计划缺授权时退出 2 且零写入、不碰编辑器", function()
    local fs, ctx = seeded()
    fs.file(WS .. "/client/stale.lua", "s")
    local code, out = run_cli(ctx, { apply = true })
    assert.are.equal(2, code)
    assert.matches("计划包含 1 项删除", out.err, 1, true)
    assert.matches("--allow-delete", out.err, 1, true)
    assert.matches("未写入任何文件", out.err, 1, true)
    assert.are.equal(0, fs.mutations())
    assert.same({}, ctx.finalize.calls)
  end)


  it("编辑器预检拒绝退出 2、预检失败退出 1，均零写入", function()
    local fs, ctx = seeded({ preflight = {
      status = "refused", reason = "needs-allow-delete",
      message = "地图中有 1 个本地已删除的三端文件，需要 --allow-delete", owned = { "client/gone.lua" },
    } })
    local code, out = run_cli(ctx, { apply = true })
    assert.are.equal(2, code)
    assert.matches("需要 --allow-delete", out.err, 1, true)
    assert.are.equal(0, fs.mutations())
    assert.are.equal(1, #ctx.finalize.calls)
    assert.is_false(ctx.finalize.calls[1].opts.allow_delete)
    assert.same(core.REALMS, ctx.finalize.calls[1].opts.realms)
    assert.same({}, ctx.finalize.calls[1].opts.expected_owned)

    fs, ctx = seeded({ preflight = { status = "failed", reason = "code-diff", message = "code diff 输出无法解析" } })
    code, out = run_cli(ctx, { apply = true, allow_delete = true })
    assert.are.equal(1, code)
    assert.matches("code diff 输出无法解析", out.err, 1, true)
    assert.are.equal(0, fs.mutations())
    assert.is_true(ctx.finalize.calls[1].opts.allow_delete)
  end)

  it("apply 把计划删除传给 preflight；地图残留无授权时写宿主前即拒绝", function()
    local finalize = require("tools.editor_finalize")
    local function wire_preflight(ctx, map_only)
      local seen = {}
      ctx.finalize.preflight = function(ws, o)
        seen[#seen + 1] = o
        return finalize.preflight(ws, o, {
          locate = function() return "editor-cli.exe" end,
          has_project = function() return true end,
          diff = function()
            return {
              exit = 0, ok = true,
              data = { channel = "editor", changelist = {
                ["only-local"] = {}, differs = {}, ["only-on-map"] = map_only, unchanged = 3,
              } },
            }
          end,
        })
      end
      return seen
    end

    local fs, ctx = seeded()
    local seen = wire_preflight(ctx, { "client/gate/old.lua" })
    local p = assert(core.plan(ctx))
    assert.same({}, p.changes.delete)
    local res = core.apply(p, ctx, {})
    assert.are.equal("refused", res.status)
    assert.are.equal(2, res.exit_code)
    assert.are.equal(0, fs.mutations())
    assert.are.same({}, seen[1].expected_owned)

    fs.file(WS .. "/client/stale.lua", "s")
    local ok_ctx = new_ctx(fs)
    local ok_seen = wire_preflight(ok_ctx, {})
    local ok_p = assert(core.plan(ok_ctx))
    assert.same({ "client/stale.lua" }, ok_p.changes.delete)
    local ok_res = core.apply(ok_p, ok_ctx, { allow_delete = true })
    assert.are.equal("ok", ok_res.status, ok_res.error)
    assert.same({ "client/stale.lua" }, ok_seen[1].expected_owned)
    assert.is_false(fs.exists(WS .. "/client/stale.lua"))
  end)

  it("编辑器收尾跳过时输出原因，拒绝退出 2，失败退出 1", function()
    local _, ctx = seeded({ run = { status = "skipped", reason = "missing-editor-cli", lines = { "未找到 editor-cli" } } })
    local code, out = run_cli(ctx, { apply = true })
    assert.are.equal(0, code, out.err)
    assert.matches("未找到 editor-cli", out.text, 1, true)
    assert.are.equal("editor_verified=false reason=missing-editor-cli", out.stdout[#out.stdout])

    _, ctx = seeded({ run = { status = "refused", reason = "needs-allow-delete", message = "地图残留需要授权" } })
    code, out = run_cli(ctx, { apply = true })
    assert.are.equal(2, code)
    assert.matches("deploy ok → /host", out.text, 1, true)
    assert.matches("地图残留需要授权", out.err, 1, true)
    assert.is_nil(out.text:find("editor_verified=", 1, true))

    _, ctx = seeded({ run = { status = "failed", reason = "verify", message = "编辑器校验失败" } })
    code, out = run_cli(ctx, { apply = true })
    assert.are.equal(1, code)
    assert.matches("编辑器校验失败", out.err, 1, true)
  end)

  it("--clean 只列出并删除宿主现存的仓库拥有条目，受授权保护且不做编辑器收尾", function()
    local fs, ctx = seeded()
    fs.file(ROOT .. "/client/pkg/a.lua", "a")
    fs.file(WS .. "/client/main.lua", "m")
    fs.file(WS .. "/client/pkg/a.lua", "a")
    fs.file(WS .. "/client/stale.lua", "s")
    fs.file(WS .. "/unit_scripts/keep.lua", "k")

    local p = assert(core.plan(ctx, { clean = true }))
    assert.same({}, p.changes.add)
    assert.same({ "client/main.lua", "client/pkg/" }, p.changes.delete)
    assert.same({}, p.writes)

    local code, out = run_cli(ctx, { clean = true })
    assert.are.equal(0, code, out.err)
    assert.matches("deploy --clean → /host: 0 新增, 0 修改, 2 删除, 0 未变", out.text, 1, true)
    assert.are.equal(0, fs.mutations())

    code = run_cli(ctx, { clean = true, apply = true })
    assert.are.equal(2, code)
    assert.are.equal(0, fs.mutations())

    code, out = run_cli(ctx, { clean = true, apply = true, allow_delete = true })
    assert.are.equal(0, code, out.err)
    assert.matches("deploy --clean ok → /host", out.text, 1, true)
    assert.is_nil(out.text:find("editor_verified=", 1, true))
    assert.same({}, ctx.finalize.calls)
    assert.is_false(fs.exists(WS .. "/client/main.lua"))
    assert.is_false(fs.exists(WS .. "/client/pkg"))
    assert.is_true(fs.exists(WS .. "/client/stale.lua"))
    assert.is_true(fs.exists(WS .. "/unit_scripts/keep.lua"))
  end)
end)

describe("deploy 宿主日志清理", function()
  local LOG = WS .. "/log.txt"
  local MAX = 512 * 1024
  local AGE = 4 * 3600

  local function with_log(extra, body)
    local fs = new_fs()
    fs.file(ROOT .. "/client/main.lua", "m")
    if extra then fs.file(LOG, body or "log", extra) end
    return fs, new_ctx(fs)
  end

  local function apply(ctx, opts)
    local code, out = run_cli(ctx, opts or { apply = true, allow_delete = true })
    return code, out
  end

  it("超过 512KB 时删除，且按 镜像 → 日志 → 编辑器 的顺序执行", function()
    local fs, ctx = with_log({ size = MAX + 1 })
    local code, out = apply(ctx)
    assert.are.equal(0, code, out.err)
    assert.is_false(fs.exists(LOG))
    assert.matches("宿主日志已清理（超过 512KB，512.0 KB）", out.text, 1, true)
    assert.matches("0 删除", out.text, 1, true)
    local wrote = index_of(fs.ops, function(op) return op == "write /host/client/main.lua" end)
    local log = index_of(fs.ops, function(op) return op == "remove " .. LOG end)
    local fin = index_of(fs.ops, function(op) return op == "finalize.run" end)
    assert.is_truthy(wrote and log and fin and wrote < log and log < fin, table.concat(fs.ops, "\n"))
  end)

  it("超过 4 小时未写入时删除", function()
    local fs, ctx = with_log({ size = 100, mtime = NOW - AGE - 1 })
    local res = core.apply(assert(core.plan(ctx)), ctx, { allow_delete = true })
    assert.are.equal("ok", res.status, res.error)
    assert.are.equal("removed", res.log_cleanup.status)
    assert.are.equal("age", res.log_cleanup.reason)
    assert.is_false(fs.exists(LOG))
    assert.is_truthy(index_of(res.lines, function(l) return l:find("超过 4 小时未写入", 1, true) end))
  end)

  it("正好等于阈值时保留", function()
    local fs, ctx = with_log({ size = MAX, mtime = NOW - AGE })
    local code, out = apply(ctx)
    assert.are.equal(0, code, out.err)
    assert.is_true(fs.exists(LOG))
    assert.is_nil(out.text:find("宿主日志", 1, true))
  end)

  it("缺失或空日志直接跳过", function()
    local _, ctx = with_log(nil)
    local code, out = apply(ctx)
    assert.are.equal(0, code, out.err)
    assert.is_nil(out.text:find("宿主日志", 1, true))

    local fs
    fs, ctx = with_log({ mtime = NOW - AGE * 10 }, "")
    code, out = apply(ctx)
    assert.are.equal(0, code, out.err)
    assert.is_true(fs.exists(LOG))
    assert.is_nil(out.text:find("宿主日志", 1, true))
  end)

  it("删不掉（被编辑器占用）时提示并继续编辑器收尾", function()
    local fs, ctx = with_log({ size = MAX + 1 })
    fs.hooks.remove = function(path)
      if path == LOG then return nil, "Permission denied" end
      return true
    end
    local code, out = apply(ctx)
    assert.are.equal(0, code, out.err)
    assert.is_true(fs.exists(LOG))
    assert.matches("宿主日志清理跳过（log.txt 可能被编辑器占用：Permission denied）", out.text, 1, true)
    assert.are.equal("editor_verified=true", out.stdout[#out.stdout])
  end)

  it("内部异常被吞掉，部署仍成功并继续编辑器收尾", function()
    local fs, ctx = with_log({ size = MAX + 1 })
    fs.hooks.size = function() error("boom", 0) end
    local code, out = apply(ctx)
    assert.are.equal(0, code, out.err)
    assert.matches("宿主日志清理跳过（内部异常：boom）", out.text, 1, true)
    assert.are.equal("run", ctx.finalize.calls[#ctx.finalize.calls].name)
  end)

  it("不带 --allow-delete、dry-run 与 --clean 都不清理日志", function()
    for _, opts in ipairs({
      { apply = true },
      { allow_delete = true },
      { clean = true, apply = true, allow_delete = true },
    }) do
      local fs, ctx = with_log({ size = MAX + 1 })
      local code, out = apply(ctx, opts)
      assert.are.equal(0, code, out.err)
      assert.is_true(fs.exists(LOG))
      assert.is_nil(out.text:find("宿主日志", 1, true))
    end
  end)

  it("日志从不计入删除计划", function()
    local _, ctx = with_log({ size = MAX + 1 })
    local p = assert(core.plan(ctx))
    assert.same({}, p.changes.delete)
    assert.same({}, p.deletes)
  end)
end)
