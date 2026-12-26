local fs = require("tests.support.fs_fixture")
local ci_scope = require("tools.ci_scope")

local REPO = fs.repo_root()
local repo_graph_cache = nil
local function get_repo_graph()
  if not repo_graph_cache then repo_graph_cache = ci_scope.new_graph(REPO) end
  return repo_graph_cache
end
-- 进程级唯一沙箱标签：避免嵌套 test 子进程与外层并行分片同时跑本文件时互相清理沙箱。
local PROC_TAG = tostring({}):gsub("[^%w]", "") .. "-" .. tostring(os.getenv("SE_TEST_PROCESS") or "solo"):gsub("[^%w%-]", "_")
describe("ci_scope 四级 Fail-Closed 改动范围分类", function()
  local function expect_tier(event_name, files, tier, scope, run_unit, native_mode, shards)
    local r = ci_scope.classify(event_name, files, { root = REPO })
    assert.are.equal(tier, r.tier, "tier 不符: " .. tostring(r.reason))
    assert.are.equal(scope, r.scope)
    assert.are.equal(run_unit, r.run_unit)
    assert.are.equal(native_mode, r.native_mode)
    assert.are.same(shards, r.unit_shards)
    assert.is_string(r.reason)
    assert.is_true(#r.reason > 0)
    assert.is_nil(r.reason:find("\n", 1, true))
  end

  it("T0 纯文档白名单覆盖 docs、任意目录 md 与 evidence，其他等级文件不混入", function()
    expect_tier("pull_request", { "docs/a.md", "AGENTS.md", "CODING_STANDARD.md", "evidence/x.txt" },
      "T0", "docs", false, "docs-contract", {})
    expect_tier("pull_request", { "docs/assets/diagram.svg", "sub/dir/notes.md" },
      "T0", "docs", false, "docs-contract", {})
    expect_tier("pull_request", { "docs/a.md", "tools/deploy.lua" }, "T3", "full", true, "native-with-slow", { 1, 2, 3, 4 })
    expect_tier("pull_request", { "docs/a.md", "README.md.bak" }, "T3", "full", true, "native-with-slow", { 1, 2, 3, 4 })
  end)

  it("保留目录优先于文档白名单，文档和同端源码混合仍走 T3", function()
    for _, path in ipairs({ ".github/a.md", "common/a.md", "data/a.md", "types/a.md",
      "tests/support/a.md", "tests/native/slow/a.md" }) do
      expect_tier("pull_request", { path }, "T3", "full", true, "native-with-slow", { 1, 2, 3, 4 })
    end
    expect_tier("pull_request", { "client/a.md", "client/b.lua" },
      "T3", "full", true, "native-with-slow", { 1, 2, 3, 4 })
  end)

  it("T1 仅含非执行器核心 tools 与非 slow tests/native，核心执行器与 slow 触发 T3", function()
    expect_tier("pull_request", { "tools/deploy.lua", "tests/native/foo_test.lua" },
      "T1", "tools", false, "native-with-slow", {})
    local core_tools = {
      "tools/test.lua", "tools/fast_runner.lua", "tools/seam.lua",
      "tools/ci_scope.lua", "tools/lua_scan.lua", "tools/cli.lua",
    }
    for _, path in ipairs(core_tools) do
      expect_tier("pull_request", { path }, "T3", "full", true, "native-with-slow", { 1, 2, 3, 4 })
      expect_tier("pull_request", { "tools/deploy.lua", path }, "T3", "full", true, "native-with-slow", { 1, 2, 3, 4 })
    end
    expect_tier("pull_request", { "tests/native/slow/sync_transport_test.lua" },
      "T3", "full", true, "native-with-slow", { 1, 2, 3, 4 })
    expect_tier("pull_request", { "tests/native/a_test.lua", "tests/native/slow/deploy_transport_test.lua" },
      "T3", "full", true, "native-with-slow", { 1, 2, 3, 4 })
  end)

  it("T2a/T2b/T2c 单端目录与闭包纯归属单测各自走对应车道与分片数", function()
    expect_tier("pull_request", { "client/gate/api.lua", "tests/unit/snake/hud_panel_test.lua" },
      "T2a", "client", true, "native-only", { 1, 2 })
    expect_tier("pull_request", { "server/gate/host.lua", "server/main.lua" },
      "T2b", "gate", true, "native-only", { 1, 2 })
    expect_tier("pull_request", { "tests/unit/snake/purchase_test.lua", "tests/unit/snake/host_session_test.lua" },
      "T2b", "gate", true, "native-only", { 1, 2 })
    expect_tier("pull_request", { "server/arena/npc.lua", "tests/unit/snake/collision_test.lua" },
      "T2c", "arena", true, "native-only", { 1, 2, 3 })
    expect_tier("pull_request", { "tests/unit/snake/npc_test.lua" },
      "T2c", "arena", true, "native-only", { 1, 2, 3 })
  end)

  it("未入显式白名单的单测及沙箱内新增跨端引用的白名单单测均兜底 T3", function()
    local sb = REPO .. "/tmp/ci-scope-allowlist-" .. PROC_TAG
    fs.rmrf(sb)
    fs.write_file(sb .. "/client/v.lua", "return {}\n")
    fs.write_file(sb .. "/server/gate/g.lua", "return {}\n")
    fs.write_file(sb .. "/tests/unit/snake/unlisted_pure_client_test.lua", 'require("client.v")\n')
    fs.write_file(sb .. "/tests/unit/snake/hud_panel_test.lua", 'require("client.v")\nrequire("server.gate.g")\n')
    local r_unlisted = ci_scope.classify("pull_request", { "tests/unit/snake/unlisted_pure_client_test.lua" }, { root = sb })
    local r_drift = ci_scope.classify("pull_request", { "tests/unit/snake/hud_panel_test.lua" }, { root = sb })
    fs.rmrf(sb)
    assert.are.equal("T3", r_unlisted.tier, "未入静态白名单的纯端单测不得降级 T2: " .. tostring(r_unlisted.reason))
    assert.are.equal("T3", r_drift.tier, "白名单单测新增跨端引用必须升级 T3: " .. tostring(r_drift.reason))
  end)

  it("跨端归属单测与混合改动、共享目录、配置与白名单外路径统一兜底 T3", function()
    local t3_lists = {
      { "tests/unit/snake/real_engine_adapter_test.lua" },
      { "client/a.lua", "server/arena/npc.lua" },
      { "client/a.lua", "server/gate/host.lua" },
      { "server/gate/host.lua", "server/arena/npc.lua" },
      { "client/a.lua", "common/arena_rules/api.lua" },
      { "common/arena_rules/api.lua" },
      { "data/items.json" },
      { "types/EggyAPI.lua" },
      { "tests/support/fake_host.lua" },
      { ".busted" },
      { ".luacheckrc" },
      { ".emmyrc.json" },
      { ".github/workflows/test.yml" },
      { "tools/ci_scope_test_helper.lua", "tools/../client/main.lua" },
      { "README" },
      { "unknown/file.txt" },
    }
    for _, files in ipairs(t3_lists) do
      expect_tier("pull_request", files, "T3", "full", true, "native-with-slow", { 1, 2, 3, 4 })
    end
    expect_tier("pull_request", { "client\\gate\\api.lua", "client\\main.lua" },
      "T2a", "client", true, "native-only", { 1, 2 })
  end)

  it("非 PR 事件、空变更列表与未知事件一律 T3 全量", function()
    for _, ev in ipairs({ "push", "workflow_dispatch", "schedule", "unknown_event", "" }) do
      expect_tier(ev, { "docs/a.md" }, "T3", "full", true, "native-with-slow", { 1, 2, 3, 4 })
    end
    expect_tier("pull_request", {}, "T3", "full", true, "native-with-slow", { 1, 2, 3, 4 })
  end)
end)
local json = require("dkjson")
local seam = require("tools.seam")
local interpreter = require("tests.support.interpreter")
local test_mod = require("tools.test")

describe("ci_scope 静态依赖闭包与 matches_scope", function()
  local SANDBOX = REPO .. "/tmp/ci-scope-closure-test-" .. PROC_TAG

  before_each(function()
    fs.rmrf(SANDBOX)
    fs.mkdirp(SANDBOX)
  end)

  after_each(function()
    fs.rmrf(SANDBOX)
  end)

  it("matches_scope 纯表契约：full 全选、uncertain 任意公开作用域 Fail-Closed 选入", function()
    local empty_closure = { client = false, gate = false, arena = false, server = false, uncertain = false }
    assert.is_true(ci_scope.matches_scope(empty_closure, "full"))
    assert.is_false(ci_scope.matches_scope(empty_closure, "client"))
    assert.is_false(ci_scope.matches_scope(empty_closure, "gate"))
    assert.is_false(ci_scope.matches_scope(empty_closure, "arena"))

    local uncertain_closure = { uncertain = true }
    for _, sc in ipairs({ "client", "gate", "arena", "native" }) do
      assert.is_true(ci_scope.matches_scope(uncertain_closure, sc), sc)
    end

    local cross_arena_client = { client = true, server = true, arena = true, gate = false }
    assert.is_true(ci_scope.matches_scope(cross_arena_client, "arena"))
    assert.is_true(ci_scope.matches_scope(cross_arena_client, "gate"))
    assert.is_true(ci_scope.matches_scope(cross_arena_client, "client"))

    local pure_gate = { client = false, server = true, gate = true, arena = true }
    assert.is_true(ci_scope.matches_scope(pure_gate, "gate"))
    assert.is_false(ci_scope.matches_scope(pure_gate, "client"))
  end)

  it("真实仓库 unit 测试闭包：client/gate/arena 各取所需且不串纯端", function()
    local unit_files = {}
    for _, entry in ipairs(seam.list_entries(REPO .. "/tests/unit/snake")) do
      if not entry.dir and entry.name:match("_test%.lua$") then
        unit_files[#unit_files + 1] = "tests/unit/snake/" .. entry.name
      end
    end
    table.sort(unit_files)

    local function to_set(list)
      local s = {}
      for _, f in ipairs(list) do s[f:match("([^/]+)$")] = true end
      return s
    end
    local graph = get_repo_graph()
    local cset = to_set(assert(ci_scope.filter_files(unit_files, "client", { root = REPO, graph = graph })))
    local gset = to_set(assert(ci_scope.filter_files(unit_files, "gate", { root = REPO, graph = graph })))
    local aset = to_set(assert(ci_scope.filter_files(unit_files, "arena", { root = REPO, graph = graph })))

    assert.is_true(cset["real_engine_adapter_test.lua"] == true, "client 漏选 real_engine_adapter_test")
    assert.is_true(cset["host_purchase_receipt_test.lua"] == true, "client 漏选 host_purchase_receipt_test")
    assert.is_true(cset["client_adapter_test.lua"] == true)
    assert.is_true(cset["hud_panel_test.lua"] == true)
    assert.is_nil(cset["collision_test.lua"], "client 混入纯 arena collision_test")
    assert.is_nil(cset["npc_test.lua"], "client 混入纯 arena npc_test")
    assert.is_nil(cset["gm_authority_test.lua"], "client 混入纯 gate gm_authority_test")

    assert.is_true(gset["real_engine_adapter_test.lua"] == true, "gate 漏选跨端联调")
    assert.is_true(gset["host_purchase_receipt_test.lua"] == true, "gate 漏选 host_purchase_receipt_test")
    assert.is_true(gset["gm_authority_test.lua"] == true)
    assert.is_true(gset["purchase_test.lua"] == true)
    assert.is_nil(gset["hud_panel_test.lua"], "gate 混入纯 client hud_panel_test")
    assert.is_nil(gset["collision_test.lua"], "gate 混入纯 arena collision_test")

    assert.is_true(aset["collision_test.lua"] == true)
    assert.is_true(aset["npc_test.lua"] == true)
    assert.is_nil(aset["hud_panel_test.lua"], "arena 混入纯 client hud_panel_test")
  end)

  it("沙箱动态拼接 require、变量 require、不可解析模块与 dofile/loadfile 全部 Fail-Closed 选入", function()
    fs.write_file(SANDBOX .. "/client/a.lua", "return { name = 'a' }\n")
    fs.write_file(SANDBOX .. "/server/gate/api.lua", "return { name = 'g' }\n")
    fs.write_file(SANDBOX .. "/server/arena/api.lua", "return { name = 'ar' }\n")
    fs.write_file(SANDBOX .. "/common/x.lua", "return { name = 'c' }\n")
    fs.write_file(SANDBOX .. "/tests/support/dyn_helper.lua", "local m = ...\nrequire(m)\nreturn {}\n")

    local cases = {
      { "concat_test.lua", "local a='client'; local b='a'; require(a .. '.' .. b)\n" },
      { "var_test.lua", "local mod = 'client.a'; require(mod)\n" },
      { "lit_concat_test.lua", "require('client.' .. 'a')\n" },
      { "paren_concat_test.lua", "require(('client.a') .. '')\n" },
      { "missing_mod_test.lua", "require('totally.missing.module_xyz')\n" },
      { "dofile_dyn_test.lua", "local p = 'client/a.lua'; dofile(p)\n" },
      { "loadfile_miss_test.lua", "loadfile('no_such_script_abc.lua')\n" },
      { "indirect_dyn_test.lua", "require('tests.support.dyn_helper')('client.a')\n" },
    }
    for _, item in ipairs(cases) do
      local rel = "tests/unit/snake/" .. item[1]
      fs.write_file(SANDBOX .. "/" .. rel, item[2])
    end
    fs.write_file(SANDBOX .. "/tests/unit/snake/static_client_test.lua",
      "-- require('bogus..dyn') 注释里的动态字样不算调用\nlocal s = \"require(a .. b)\"\nlocal a = require [[client.a]]\nrequire 'client.a'\nlocal b = obj.require(x)\nreturn { a, s }\n")

    local graph = ci_scope.new_graph(SANDBOX)
    for _, item in ipairs(cases) do
      local c = graph.closure("tests/unit/snake/" .. item[1])
      assert.is_true(c.uncertain, item[1] .. " 应标记 uncertain")
      for _, sc in ipairs({ "client", "gate", "arena" }) do
        assert.is_true(ci_scope.matches_scope(c, sc), item[1] .. " 应在 " .. sc .. " 选入")
      end
    end

    local sc = graph.closure("tests/unit/snake/static_client_test.lua")
    assert.is_false(sc.uncertain, "注释/字符串/拼接干扰或长串静态 require 误判: " .. tostring(sc.reason))
    assert.is_true(sc.client)

    local filtered = assert(ci_scope.filter_files({
      "tests/unit/snake/static_client_test.lua",
      "tests/unit/snake/var_test.lua",
    }, "arena", { root = SANDBOX }))
    assert.are.same({ "tests/unit/snake/var_test.lua" }, filtered)

    local t3 = ci_scope.classify("pull_request", { "tests/unit/snake/var_test.lua" }, { root = SANDBOX })
    assert.are.equal("T3", t3.tier)
  end)

  it("公开选测保留间接加载与函数值传参，精确解析字面量别名且不损害外部模块与良性用法", function()
    fs.write_file(SANDBOX .. "/client/view.lua", "return {}\n")
    local indirect = {
      "local r = require; r(mod_name)",
      "pcall(require, mod_name)",
      "xpcall(require, mod_name, debug.traceback)",
      "local f = loadfile; f(path)",
      "local function run(f) return f('client/view.lua') end; run(dofile)",
      "_ENV.require('client.view')",
      "_G . require ('client.view')",
      "_G['re\\113uire']('client.view')",
      "local k = 'require'; _ENV[k]('client.view')",
      "local ls = loadstring; ls(code_str)",
      "load(code_str)()",
      "require('tests.support.dyn_helper')('client.view')",
    }
    local files = {}
    for i, body in ipairs(indirect) do
      files[i] = "tests/unit/snake/indirect_" .. i .. "_test.lua"
      fs.write_file(SANDBOX .. "/" .. files[i], body)
    end
    local expected = { table.unpack(files) }
    files[#files + 1] = "tests/unit/snake/literal_alias_test.lua"
    fs.write_file(SANDBOX .. "/" .. files[#files],
      "local r = require; local v = r('client.view')\nreturn v\n")
    files[#files + 1] = "tests/unit/snake/literal_load_test.lua"
    fs.write_file(SANDBOX .. "/" .. files[#files],
      "return load([[return require('client.view')]])()\n")
    files[#files + 1] = "tests/unit/snake/client_only_test.lua"
    fs.write_file(SANDBOX .. "/" .. files[#files], [[
      -- _G['require']('server.arena.api')
      local text = "local r = require"
      local pure = function() end
      pure("require")
      require('client.view')
      require('lfs'); require('dkjson'); require('luacheck'); require('luacheck.config')
      require('luassert'); require('luassert.util'); require('system')
      local dbg = _ENV["debug"]
      local m = _G["math"].floor(1.2)
      return text, dbg, m
    ]])
    assert.are.same({ table.unpack(expected) }, assert(ci_scope.filter_files(
      { table.unpack(expected) }, "gate", { root = SANDBOX })))
    for _, scope in ipairs({ "client", "gate", "arena" }) do
      local sel = assert(ci_scope.filter_files(files, scope, { root = SANDBOX }))
      for _, rel in ipairs(expected) do
        local found = false
        for _, s in ipairs(sel) do if s == rel then found = true break end end
        assert.is_true(found, scope .. " 漏选间接加载文件 " .. rel)
      end
    end
    local arena_sel = assert(ci_scope.filter_files(files, "arena", { root = SANDBOX }))
    assert.are.same(expected, arena_sel, "arena 不应混入仅依赖 client.view 的字面量别名/静态测试")
    local client_sel = assert(ci_scope.filter_files(files, "client", { root = SANDBOX }))
    assert.are.same(files, client_sel, "client 应选入所有 client 相关与不确定测试")
  end)

  it("--scope 与 --shard 正交：先缩全集再分桶不重不漏", function()
    local files = {}
    for _, entry in ipairs(seam.list_entries(REPO .. "/tests/unit/snake")) do
      if not entry.dir and entry.name:match("_test%.lua$") then
        files[#files + 1] = "tests/unit/snake/" .. entry.name
      end
    end
    table.sort(files)
    local scoped = assert(ci_scope.filter_files(files, "client", { root = REPO, graph = get_repo_graph() }))
    assert.is_true(#scoped > 5 and #scoped < #files)

    local buckets = test_mod.plan_global_shards(REPO, scoped, 3)
    local union, seen = {}, {}
    for k = 1, 3 do
      for _, f in ipairs(buckets[k].files) do
        assert.is_nil(seen[f], "scope 分桶重复: " .. f)
        seen[f] = true
        union[#union + 1] = f
      end
    end
    table.sort(union)
    assert.are.same(scoped, union)
  end)
end)

local function run_driver_json(dir, tag, body)
  local driver = dir .. "/driver_" .. tag .. ".lua"
  local src = "package.path = " .. string.format("%q", REPO .. "/?.lua;" .. REPO .. "/?/init.lua;") .. " .. package.path\n"
    .. "local json = require('dkjson')\n" .. body
  fs.write_file(driver, src)
  local code, out = seam.capture({ argv = { interpreter.path(), driver }, cwd = REPO, tmp_dir = dir })
  assert.are.equal(0, code, "子驱动执行失败: " .. tostring(out))
  return assert(json.decode(out))
end

describe("test CLI --scope 与 --shard 参数边界及沙箱筛选", function()
  local SANDBOX = REPO .. "/tmp/ci-scope-runner-test-" .. PROC_TAG

  before_each(function()
    fs.rmrf(SANDBOX)
    fs.mkdirp(SANDBOX)
  end)

  after_each(function()
    fs.rmrf(SANDBOX)
  end)

  it("非法 --scope 与越界/超限 --shard 进程内解析均返回 2 和中文错误，保留真实 CLI 冒烟", function()
    local rt_dir = SANDBOX .. "/rt-arg"
    local cases_src = [[
local test = require("tools.test")
local root = ]] .. string.format("%q", rt_dir) .. [[
local bad_cases = {
  { args = { "--scope", "bogus" }, needle = "--scope" },
  { args = { "--scope=bogus" }, needle = "--scope" },
  { args = { "--scope" }, needle = "--scope" },
  { args = { "--scope=" }, needle = "--scope" },
  { args = { "--scope", "--compact" }, needle = "--scope" },
  { args = { "--scope", "client", "--scope", "gate" }, needle = "--scope" },
  { args = { "--scope=client", "--scope=client" }, needle = "--scope" },
  { args = { "--shard", "0/4" }, needle = "越界" },
  { args = { "--shard", "5/4" }, needle = "越界" },
  { args = { "--shard", "a/4" }, needle = "格式" },
  { args = { "--shard", "1" }, needle = "格式" },
  { args = { "--shard", "1/4/2" }, needle = "格式" },
  { args = { "--shard", "1/10001" }, needle = "越界" },
  { args = { "--shard", "10000/10001" }, needle = "越界" },
  { args = { "--shard", "99999999999999999999999/2" }, needle = "越界" },
  { args = { "--shard", "1/99999999999999999999999" }, needle = "越界" },
  { args = { "--shard", "1.5/4" }, needle = "格式" },
  { args = { "--shard", "1/2", "--", "tests/unit/snake/no_such_explicit_xyz_test.lua" }, needle = "混用" },
  { args = { "--shard", "1/2", "--", "does-not-exist-dir" }, needle = "混用" },
}
local chunks = {}
local fake_err = { write = function(_, s) chunks[#chunks + 1] = tostring(s) return fake_err end }
local real_err = io.stderr
local out = {}
for _, c in ipairs(bad_cases) do
  local args = { "unit" }
  for _, a in ipairs(c.args) do args[#args + 1] = a end
  chunks = {}
  io.stderr = fake_err
  local code = test.main(args, { repo_root = root })
  io.stderr = real_err
  out[#out + 1] = { code = code, err = table.concat(chunks), needle = c.needle }
end
chunks = {}
io.stderr = fake_err
local mix = test.main({ "unit", "--scope", "client", "--", "tests/unit/snake/x.lua" }, { repo_root = root })
io.stderr = real_err
io.stdout:write(json.encode({ cases = out, mix_code = mix }))
]]
    local res = run_driver_json(SANDBOX, "args", cases_src)
    for idx, item in ipairs(res.cases) do
      assert.are.equal(2, item.code, "用例 " .. idx .. " 应退 2: " .. item.err)
      assert.is_not_nil(item.err:find(item.needle, 1, true), "用例 " .. idx .. " 错误信息: " .. item.err)
      assert.is_not_nil(item.err:find("[\228-\233][\128-\191][\128-\191]"), "错误信息应含中文: " .. item.err)
    end
    assert.are.equal(2, res.mix_code)

    local argv_bad = { interpreter.path(), REPO .. "/tools/cli.lua", "test", "unit", "--shard", "10001/10001" }
    local cli_code, cli_out = seam.capture({ argv = argv_bad, cwd = REPO, tmp_dir = SANDBOX })
    assert.are.equal(2, cli_code, cli_out)
    assert.is_not_nil(cli_out:find("越界", 1, true), cli_out)
    local argv_help = { interpreter.path(), REPO .. "/tools/cli.lua", "test", "--help" }
    local hcode, hout = seam.capture({ argv = argv_help, cwd = REPO, tmp_dir = SANDBOX })
    assert.are.equal(0, hcode, hout)
    assert.is_not_nil(hout:find("--scope", 1, true))
    for _, sc in ipairs(ci_scope.SCOPES) do
      assert.is_not_nil(hout:find(sc, 1, true), "usage 缺少作用域 " .. sc)
    end
  end)

  local function write_probe_file(root, rel, req_line, marker_name)
    local marker = root .. "/ran-" .. marker_name .. ".txt"
    fs.write_file(root .. "/" .. rel, table.concat({
      req_line,
      "local f = io.open(" .. string.format("%q", marker) .. ", 'wb')",
      "if f then f:write('1'); f:close() end",
      "describe('" .. marker_name .. "', function()",
      "  it('ok', function() assert.is_true(true) end)",
      "end)",
    }, "\n") .. "\n")
  end

  it("沙箱内空 scope 非零 Fail-Closed、单空桶优雅退 0、scope 与 shard 按标记不重不漏且不写缓存", function()
    local rt = SANDBOX .. "/rt"
    fs.write_file(rt .. "/.busted", [[
return {
  _all = { pattern = "_test", recursive = false, output = "plainTerminal" },
  unit = { ROOT = { "tests/unit/snake" } },
  other = { ROOT = { "tests/native/slow" } },
}
]])
    fs.mkdirp(rt .. "/tools")
    fs.write_file(rt .. "/tools/fast_runner.lua", assert(seam.read_file(REPO .. "/tools/fast_runner.lua")))
    fs.write_file(rt .. "/client/view.lua", "return { side = 'client' }\n")
    fs.write_file(rt .. "/server/gate/mod.lua", "return { side = 'gate' }\n")
    fs.write_file(rt .. "/server/arena/mod.lua", "return { side = 'arena' }\n")
    local names = { "pure_client", "pure_gate", "pure_arena", "dyn_uncertain" }
    write_probe_file(rt, "tests/unit/snake/pure_client_test.lua", 'require("client.view")', "pure_client")
    write_probe_file(rt, "tests/unit/snake/pure_gate_test.lua", 'require("server.gate.mod")', "pure_gate")
    write_probe_file(rt, "tests/unit/snake/pure_arena_test.lua", 'require("server.arena.mod")', "pure_arena")
    write_probe_file(rt, "tests/unit/snake/dyn_uncertain_test.lua", 'local x = "client.view"; require(x .. "")', "dyn_uncertain")

    local rt_empty = SANDBOX .. "/rt-empty"
    fs.write_file(rt_empty .. "/.busted", [[
return {
  _all = { pattern = "_test", recursive = false, output = "plainTerminal" },
  native = { ROOT = { "tests/gate_only" } },
  other = { ROOT = { "tests/native/slow" } },
}
]])
    fs.mkdirp(rt_empty .. "/tools")
    fs.write_file(rt_empty .. "/tools/fast_runner.lua", assert(seam.read_file(REPO .. "/tools/fast_runner.lua")))
    fs.write_file(rt_empty .. "/server/gate/mod.lua", "return { side = 'gate' }\n")
    write_probe_file(rt_empty, "tests/gate_only/only_gate_test.lua", 'require("server.gate.mod")', "only_gate")

    local body = [[
local test = require("tools.test")
local rt = ]] .. string.format("%q", rt) .. [[
local rt_empty = ]] .. string.format("%q", rt_empty) .. [[
local function run_in(rt_dir, lane, extra, no_cache)
  local args = { lane, "--engine", "fast", "--jobs", "1", "--compact" }
  if no_cache ~= false then args[#args + 1] = "--no-cache" end
  for _, a in ipairs(extra or {}) do args[#args + 1] = a end
  local out_chunks = {}
  local fake_out = { write = function(_, s) out_chunks[#out_chunks + 1] = tostring(s) return fake_out end }
  local real_out, real_err = io.stdout, io.stderr
  io.stdout, io.stderr = fake_out, fake_out
  local ok, code = pcall(test.main, args, { repo_root = rt_dir })
  io.stdout, io.stderr = real_out, real_err
  if not ok then error(tostring(code)) end
  return { code = code, out = table.concat(out_chunks) }
end
local r = {}
r.empty_scope = run_in(rt_empty, "native", { "--scope", "client" }, true)
r.empty_scope_shard = run_in(rt_empty, "native", { "--scope", "arena" }, true)
r.empty_bucket = run_in(rt, "unit", { "--scope", "client", "--shard", "200/200" }, true)
r.filter_miss = run_in(rt, "unit", { "--scope", "client", "--", "--filter", "no-such-test-name-xyz" }, false)
local scopes = { "client", "gate", "arena", "full" }
local names = { "pure_client", "pure_gate", "pure_arena", "dyn_uncertain" }
r.matrix = {}
for _, sc in ipairs(scopes) do
  r.matrix[sc] = {}
  for k = 1, 2 do
    for _, n in ipairs(names) do os.remove(rt .. "/ran-" .. n .. ".txt") end
    local rr = run_in(rt, "unit", { "--scope", sc, "--shard", k .. "/2" }, true)
    local m = {}
    for _, n in ipairs(names) do
      local f = io.open(rt .. "/ran-" .. n .. ".txt", "rb")
      if f then m[#m + 1] = n; f:close() end
    end
    table.sort(m)
    r.matrix[sc][k] = { code = rr.code, markers = m, out = rr.out }
  end
end
io.stdout:write(json.encode(r))
]]
    local res = run_driver_json(SANDBOX, "scope_rt", body)

    assert.are_not.equal(0, res.empty_scope.code, "空 scope 不得退 0: " .. res.empty_scope.out)
    assert.is_not_nil(res.empty_scope.out:find("--scope", 1, true), res.empty_scope.out)
    assert.are_not.equal(0, res.empty_scope_shard.code, "空 scope + shard 也必须 Fail-Closed: " .. res.empty_scope_shard.out)
    assert.are.equal(0, res.empty_bucket.code, res.empty_bucket.out)
    assert.is_not_nil(res.empty_bucket.out:find("0 successes / 0 failures / 0 errors / 0 pending", 1, true), res.empty_bucket.out)
    assert.are_not.equal(0, res.filter_miss.code, "不匹配 --filter 的 0 用例不得退 0: " .. res.filter_miss.out)
    assert.is_not_nil(res.filter_miss.out:find("一条用例都没有跑到", 1, true), res.filter_miss.out)
    assert.is_false(fs.exists(rt .. "/.toolcache/test-cache.lua"), "部分过滤跑不得写沙箱缓存")

    local expect_map = {
      client = { "dyn_uncertain", "pure_client" },
      gate = { "dyn_uncertain", "pure_gate" },
      arena = { "dyn_uncertain", "pure_arena" },
      full = { "dyn_uncertain", "pure_arena", "pure_client", "pure_gate" },
    }
    for _, sc in ipairs({ "client", "gate", "arena", "full" }) do
      local counts = {}
      for k = 1, 2 do
        local bucket = res.matrix[sc][k]
        assert.are.equal(0, bucket.code, "scope=" .. sc .. " 桶退出码不符: " .. bucket.out)
        for _, n in ipairs(bucket.markers) do counts[n] = (counts[n] or 0) + 1 end
      end
      for _, n in ipairs(names) do
        local want = 0
        for _, en in ipairs(expect_map[sc]) do if en == n then want = 1 end end
        assert.are.equal(want, counts[n] or 0, string.format("scope=%s 标记 %s 累计执行次数不符", sc, n))
      end
    end
  end)
end)

describe("tools/ci_scope.lua 命令行入口", function()
  local SANDBOX = REPO .. "/tmp/ci-scope-cli-test-" .. PROC_TAG

  before_each(function()
    fs.rmrf(SANDBOX)
    fs.mkdirp(SANDBOX)
  end)

  after_each(function()
    fs.rmrf(SANDBOX)
  end)

  local function run_scope_cli(args)
    local argv = { interpreter.path(), REPO .. "/tools/ci_scope.lua" }
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    return seam.capture({ argv = argv, cwd = REPO, tmp_dir = SANDBOX })
  end

  local function run_scope_inproc(args)
    local chunks = {}
    local sink = { write = function(self, s) chunks[#chunks + 1] = tostring(s); return self end }
    local real_out, real_err = io.stdout, io.stderr
    -- luacheck: push ignore 122
    io.stdout, io.stderr = sink, sink
    local ok, code = pcall(ci_scope.main, args)
    io.stdout, io.stderr = real_out, real_err
    -- luacheck: pop
    if not ok then error(tostring(code), 0) end
    return code, table.concat(chunks)
  end

  it("读取文件列表输出 JSON 与 GITHUB_OUTPUT 全部约定键", function()
    local files_path = SANDBOX .. "/files.txt"
    local out_path = SANDBOX .. "/gh-out.txt"
    fs.write_file(files_path, "server/arena/npc.lua\r\nserver/arena/collision.lua\n")

    local code, out = run_scope_cli({
      "--event", "pull_request", "--files-file", files_path, "--github-output", out_path,
    })
    assert.are.equal(0, code, out)
    local decoded = assert(json.decode(out))
    assert.are.equal("T2c", decoded.tier)
    assert.are.equal("arena", decoded.scope)
    assert.are.equal(true, decoded.run_unit)
    assert.are.equal("native-only", decoded.native_mode)
    assert.are.same({ 1, 2, 3 }, decoded.unit_shards)

    local gh = assert(fs.slurp(out_path))
    local kv = {}
    for line in gh:gmatch("([^\n]+)\n?") do
      local k, v = line:match("^([^=]+)=(.*)$")
      if k then kv[k] = v end
    end
    assert.are.equal("T2c", kv.tier)
    assert.are.equal("arena", kv.scope)
    assert.are.equal("true", kv.run_unit)
    assert.are.equal("native-only", kv.native_mode)
    assert.are.equal("[1,2,3]", kv.unit_shards)
    assert.are.equal("3", kv.unit_shard_count)
    assert.is_string(kv.reason)
    assert.is_true(#kv.reason > 0)
  end)

  it("NUL 文件清单保留首尾空格与中文，含换行控制字符或空段时兜底 T3，不可写 github-output 退 1", function()
    local nul_path = SANDBOX .. "/files.bin"
    local out_path = SANDBOX .. "/gh-out-nul.txt"
    local f = assert(io.open(nul_path, "wb"))
    f:write("docs/ 带空格.md\0docs/中文.md")
    f:close()
    local code, out = run_scope_cli({
      "--event", "pull_request", "--files-nul", nul_path, "--github-output", out_path,
    })
    assert.are.equal(0, code, out)
    assert.are.equal("T0", assert(json.decode(out)).tier)

    for _, bad_body in ipairs({ "docs/a.md\0\0README.md", "docs/a.md\0docs/换\n行.md" }) do
      f = assert(io.open(nul_path, "wb"))
      f:write(bad_body)
      f:close()
      code, out = run_scope_inproc({ "--event", "pull_request", "--files-nul", nul_path })
      assert.are.equal(0, code, out)
      assert.are.equal("T3", assert(json.decode(out)).tier)
    end

    code, out = run_scope_inproc({
      "--event", "pull_request", "--files-nul", nul_path,
      "--github-output", SANDBOX .. "/missing-dir/out.txt",
    })
    assert.are.equal(1, code, out)
  end)

  it("client 与 gate 闭包均选中拆分后的客户端购买回执测试", function()
    local files = { "tests/unit/snake/host_purchase_receipt_test.lua" }
    local graph = get_repo_graph()
    assert.are.same(files, assert(ci_scope.filter_files(files, "client", { root = REPO, graph = graph })))
    assert.are.same(files, assert(ci_scope.filter_files(files, "gate", { root = REPO, graph = graph })))
  end)

  it("空文件列表、非 PR 事件和缺失文件列表均 Fail-Closed 输出 T3 且退出 0；非法参数退 2", function()
    local empty_path = SANDBOX .. "/empty.txt"
    fs.write_file(empty_path, "")
    for _, args in ipairs({
      { "--event", "pull_request", "--files-file", empty_path },
      { "--event", "push", "--files-file", empty_path },
      { "--event", "pull_request", "--files-file", SANDBOX .. "/does-not-exist.txt" },
    }) do
      local code, out = run_scope_inproc(args)
      assert.are.equal(0, code, out)
      local decoded = assert(json.decode(out))
      assert.are.equal("T3", decoded.tier)
      assert.are.equal("full", decoded.scope)
      assert.are.equal(true, decoded.run_unit)
      assert.are.equal("native-with-slow", decoded.native_mode)
      assert.are.same({ 1, 2, 3, 4 }, decoded.unit_shards)
      assert.are.equal(4, decoded.unit_shard_count)
    end

    for _, bad in ipairs({ { "--unknown" }, { "--event" }, {} }) do
      local code, out = run_scope_inproc(bad)
      assert.are.equal(2, code, out)
      assert.is_not_nil(out:find("[\228-\233][\128-\191][\128-\191]"), out)
    end

    -- 保留真实 CLI 子进程冒烟验证参数转发与退出码 2。
    local cli_code, cli_out = run_scope_cli({ "--unknown" })
    assert.are.equal(2, cli_code, cli_out)
    assert.is_not_nil(cli_out:find("[\228-\233][\128-\191][\128-\191]"), cli_out)
  end)
end)


describe("scope Job 路由脚本 ci-scope.ps1 真实行为", function()
  local SANDBOX = REPO .. "/tmp/ci-scope-ps1-test-" .. PROC_TAG
  local PS1 = REPO .. "/.github/scripts/ci-scope.ps1"
  local cached_batch = nil

  teardown(function()
    cached_batch = nil
    fs.rmrf(SANDBOX)
  end)

  local T0 = { tier = "T0", scope = "docs", run_unit = "false", native_mode = "docs-contract", unit_shards = "[]", unit_shard_count = "0" }
  local T3 = { tier = "T3", scope = "full", run_unit = "true", native_mode = "native-with-slow", unit_shards = "[1,2,3,4]", unit_shard_count = "4" }

  local function build_all_specs()
    local doc = '[[{"filename":"docs/a.md","status":"modified"}]]'
    return {
      { id = "docs", real_proc = true, pages = '[[{"filename":"docs/a.md","status":"modified"},{"filename":"docs/ 新 文档.md","status":"added"}]]', changed_files = 2 },
      { id = "multipage", pages = '[[{"filename":"docs/a.md","status":"modified"}],[{"filename":"evidence/b.txt","status":"modified"}]]', changed_files = 2 },
      -- 新路径是文档但旧路径在 client：必须纳入旧路径，否则漏旧路径会误判 T0。
      { id = "rename_from_client", pages = '[[{"filename":"docs/new.md","previous_filename":"client/old.lua","status":"renamed"}]]', changed_files = 1 },
      -- 旧路径在文档而新路径在 client：必须纳入新路径升级，否则只按旧路径误判 T0。
      { id = "rename_to_client", pages = '[[{"filename":"client/new.lua","previous_filename":"docs/old.md","status":"renamed"}]]', changed_files = 1 },
      { id = "push", event = "push", pages = "[]", changed_files = 0, meta_exit = 1 },
      { id = "meta_fail", pages = doc, meta_exit = 1 },
      { id = "files_fail", real_proc = true, pages = doc, files_exit = 1 },
      { id = "broken_json", pages = "not json", changed_files = 1 },
      { id = "count_mismatch", pages = doc, changed_files = 2 },
      { id = "over_3000", pages = "[]", changed_files = 3001 },
      { id = "dup_filename", pages = '[[{"filename":"docs/a.md"},{"filename":"docs/a.md"}]]', changed_files = 2 },
      { id = "rename_missing_old", pages = '[[{"filename":"docs/a.md","status":"renamed"}]]', changed_files = 1 },
      { id = "newline_name", pages = '[[{"filename":"docs/a\\nb.md","status":"modified"}]]', changed_files = 1 },
      { id = "escape_path", pages = '[[{"filename":"../docs/a.md","status":"modified"}]]', changed_files = 1 },
      { id = "lua_fail", pages = doc, lua_mode = "fail" },
      { id = "lua_empty", pages = doc, lua_mode = "empty" },
      { id = "lua_partial", pages = doc, lua_mode = "partial" },
      { id = "io_missing_gh_out", real_proc = true, pages = doc, gh_out_mode = "missing" },
      { id = "io_dir_gh_out", pages = doc, gh_out_mode = "dir" },
      { id = "io_bad_runner_temp", pages = doc, bad_temp = true },
    }
  end

  local IS_POSIX = package.config:sub(1, 1) == "/"
  local PATH_SEP = IS_POSIX and ":" or ";"

  local function prepare_case(shared_lua_bin, spec)
    local base = SANDBOX .. "/" .. spec.id
    local path_prefix = spec.lua_mode and (shared_lua_bin .. PATH_SEP) or ""
    local meta_path = base .. "/meta.json"
    local files_path = base .. "/files.json"
    fs.write_file(meta_path, json.encode({ changed_files = spec.changed_files or 1 }))
    fs.write_file(files_path, spec.pages)

    local out_path = base .. "/github-output"
    if spec.gh_out_mode == "dir" then
      fs.mkdirp(out_path)
    elseif spec.gh_out_mode == "missing" then
      out_path = ""
    end
    local runner_temp = base .. "/rtmp"
    if spec.bad_temp then
      fs.write_file(runner_temp, "file-not-dir\n")
    else
      fs.mkdirp(runner_temp)
    end
    return {
      id = spec.id,
      real_proc = spec.real_proc == true,
      out_path = out_path,
      env = {
        PATH = path_prefix .. tostring(os.getenv("PATH") or ""),
        GH_TOKEN = "dummy",
        EVENT_NAME = spec.event or "pull_request",
        REPOSITORY = "test/repo",
        PR_NUMBER = "42",
        RUNNER_TEMP = runner_temp,
        GITHUB_OUTPUT = out_path,
        STUB_META_FILE = IS_POSIX and meta_path or meta_path:gsub("/", "\\"),
        STUB_FILES_FILE = IS_POSIX and files_path or files_path:gsub("/", "\\"),
        STUB_META_EXIT = tostring(spec.meta_exit or 0),
        STUB_FILES_EXIT = tostring(spec.files_exit or 0),
        STUB_LUA_MODE = spec.lua_mode or "",
      },
    }
  end

  -- 共享 1 份 gh 桩与 1 份 lua5.4 桩，单次启动主 pwsh 并直接并发拉起 3 个独立 pwsh 子进程
  -- （共 4 个 pwsh，无中间 powershell.exe / cmd.exe 壳，无 Start-Process），主进程原地跑完其余 17 个用例。
  local function ensure_ps1_batch()
    if cached_batch then return cached_batch end
    fs.rmrf(SANDBOX)
    fs.mkdirp(SANDBOX)
    local shared_bin = SANDBOX .. "/shared-bin"
    local shared_lua_bin = SANDBOX .. "/shared-lua-bin"
    fs.mkdirp(shared_bin)
    fs.mkdirp(shared_lua_bin)
    if IS_POSIX then
      fs.write_file(shared_bin .. "/gh", table.concat({
        "#!/bin/sh",
        'joined="$*"',
        'if [ "$joined" = "api repos/test/repo/pulls/42" ]; then',
        '  if [ "$STUB_META_EXIT" != "0" ]; then exit "$STUB_META_EXIT"; fi',
        '  cat "$STUB_META_FILE" || exit 96',
        "  exit 0",
        "fi",
        'if [ "$joined" = "api --paginate --slurp repos/test/repo/pulls/42/files?per_page=100" ]; then',
        '  if [ "$STUB_FILES_EXIT" != "0" ]; then exit "$STUB_FILES_EXIT"; fi',
        '  cat "$STUB_FILES_FILE" || exit 96',
        "  exit 0",
        "fi",
        "exit 97",
      }, "\n") .. "\n")
      fs.write_file(shared_lua_bin .. "/lua5.4", table.concat({
        "#!/bin/sh",
        'if [ "$1" = "-e" ]; then exit 0; fi',
        'if [ "$STUB_LUA_MODE" = "fail" ]; then exit 7; fi',
        'if [ "$STUB_LUA_MODE" = "empty" ]; then exit 0; fi',
        'if [ "$STUB_LUA_MODE" = "partial" ]; then',
        '  printf "tier=T0\\n" > "$9"',
        "  exit 0",
        "fi",
        "exit 98",
      }, "\n") .. "\n")
      assert(seam.spawn({
        argv = { "chmod", "+x", shared_bin .. "/gh", shared_lua_bin .. "/lua5.4" },
        cwd = REPO,
      }) == 0)
    else
      fs.write_file(shared_bin .. "/gh.cmd", table.concat({
        "@echo off",
        'if "%*"=="api repos/test/repo/pulls/42" goto meta',
        'if "%*"=="api --paginate --slurp repos/test/repo/pulls/42/files?per_page=100" goto files',
        "exit /b 97",
        ":meta",
        'if not "%STUB_META_EXIT%"=="0" exit /b %STUB_META_EXIT%',
        'type "%STUB_META_FILE%"',
        "if errorlevel 1 exit /b 96",
        "exit /b 0",
        ":files",
        'if not "%STUB_FILES_EXIT%"=="0" exit /b %STUB_FILES_EXIT%',
        'type "%STUB_FILES_FILE%"',
        "if errorlevel 1 exit /b 96",
        "exit /b 0",
      }, "\r\n") .. "\r\n")
      fs.write_file(shared_lua_bin .. "/lua5.4.cmd", table.concat({
        "@echo off",
        'if "%~1"=="-e" exit /b 0',
        'if "%STUB_LUA_MODE%"=="fail" exit /b 7',
        'if "%STUB_LUA_MODE%"=="empty" exit /b 0',
        'if "%STUB_LUA_MODE%"=="partial" echo tier=T0 > "%~9" & exit /b 0',
        "exit /b 98",
      }, "\r\n") .. "\r\n")
    end

    local prepared = {}
    for _, spec in ipairs(build_all_specs()) do
      local item = prepare_case(shared_lua_bin, spec)
      if item.real_proc then
        item.env.PATH = shared_bin .. PATH_SEP .. item.env.PATH
      end
      prepared[#prepared + 1] = item
    end

    local manifest_path = SANDBOX .. "/batch-manifest.json"
    local result_path = SANDBOX .. "/batch-result.json"
    fs.write_file(manifest_path, json.encode({ ps1 = PS1, cwd = REPO, cases = prepared }))
    local runner_path = SANDBOX .. "/run-batch.ps1"
    fs.write_file(runner_path, table.concat({
      "param([string]$ManifestPath, [string]$ResultPath)",
      "$ErrorActionPreference = 'Stop'",
      "$cfg = Get-Content -LiteralPath $ManifestPath -Raw -Encoding utf8 | ConvertFrom-Json",
      "$pwshExe = (Get-Process -Id $PID).Path",
      "$results = @{}",
      "$procs = [System.Collections.Generic.List[object]]::new()",
      "foreach ($c in $cfg.cases) {",
      "  if ($c.real_proc) {",
      "    $psi = [System.Diagnostics.ProcessStartInfo]::new()",
      "    $psi.FileName = $pwshExe",
      "    $psi.WorkingDirectory = $cfg.cwd",
      "    $psi.UseShellExecute = $false",
      "    $psi.CreateNoWindow = $true",
      "    $psi.RedirectStandardOutput = $true",
      "    $psi.RedirectStandardError = $true",
      "    $psi.ArgumentList.Add('-NoProfile')",
      "    $psi.ArgumentList.Add('-NonInteractive')",
      "    $psi.ArgumentList.Add('-File')",
      "    $psi.ArgumentList.Add([string]$cfg.ps1)",
      "    foreach ($prop in $c.env.PSObject.Properties) {",
      "      $psi.Environment[$prop.Name] = [string]$prop.Value",
      "    }",
      "    $p = [System.Diagnostics.Process]::Start($psi)",
      "    $procs.Add([pscustomobject]@{ id = $c.id; proc = $p; outTask = $p.StandardOutput.ReadToEndAsync(); errTask = $p.StandardError.ReadToEndAsync() })",
      "  }",
      "}",
      "function global:gh {",
      "  $joined = $args -join ' '",
      "  if ($joined -eq 'api repos/test/repo/pulls/42') {",
      "    if ($env:STUB_META_EXIT -ne '0') { $global:LASTEXITCODE = [int]$env:STUB_META_EXIT; return }",
      "    [System.IO.File]::ReadAllText($env:STUB_META_FILE)",
      "    $global:LASTEXITCODE = 0; return",
      "  }",
      "  if ($joined -eq 'api --paginate --slurp repos/test/repo/pulls/42/files?per_page=100') {",
      "    if ($env:STUB_FILES_EXIT -ne '0') { $global:LASTEXITCODE = [int]$env:STUB_FILES_EXIT; return }",
      "    [System.IO.File]::ReadAllText($env:STUB_FILES_FILE)",
      "    $global:LASTEXITCODE = 0; return",
      "  }",
      "  $global:LASTEXITCODE = 97",
      "}",
      "$keys = @('PATH','GH_TOKEN','EVENT_NAME','REPOSITORY','PR_NUMBER','RUNNER_TEMP','GITHUB_OUTPUT','STUB_META_FILE','STUB_FILES_FILE','STUB_META_EXIT','STUB_FILES_EXIT','STUB_LUA_MODE')",
      "$saved = @{}",
      "foreach ($k in $keys) { $saved[$k] = [System.Environment]::GetEnvironmentVariable($k) }",
      "try {",
      "  foreach ($c in $cfg.cases) {",
      "    if ($c.real_proc) { continue }",
      "    foreach ($prop in $c.env.PSObject.Properties) {",
      "      [System.Environment]::SetEnvironmentVariable($prop.Name, [string]$prop.Value)",
      "    }",
      "    $global:LASTEXITCODE = 0",
      "    $out = (& ([string]$cfg.ps1) *>&1 | Out-String)",
      "    $code = if ($null -ne $LASTEXITCODE) { [int]$LASTEXITCODE } else { 0 }",
      "    $results[$c.id] = @{ code = $code; out = $out }",
      "  }",
      "} finally {",
      "  Remove-Item Function:\\global:gh -ErrorAction SilentlyContinue",
      "  foreach ($k in $keys) { [System.Environment]::SetEnvironmentVariable($k, $saved[$k]) }",
      "}",
      "foreach ($item in $procs) {",
      "  $item.proc.WaitForExit()",
      "  $results[$item.id] = @{ code = $item.proc.ExitCode; out = ($item.outTask.GetAwaiter().GetResult() + $item.errTask.GetAwaiter().GetResult()) }",
      "  $item.proc.Dispose()",
      "}",
      "$results | ConvertTo-Json -Depth 4 -Compress | Set-Content -LiteralPath $ResultPath -Encoding utf8 -NoNewline",
    }, "\n") .. "\n")

    local code, out = seam.capture({
      argv = { "pwsh", "-NoProfile", "-NonInteractive", "-File", runner_path, manifest_path, result_path },
      cwd = REPO, tmp_dir = SANDBOX,
    })
    assert.are.equal(0, code, "batch 驱动失败: " .. tostring(out))
    local decoded = assert(json.decode(assert(fs.slurp(result_path))))
    local by_id = {}
    for _, item in ipairs(prepared) do
      local r = assert(decoded[item.id], "缺少 batch 结果: " .. item.id)
      by_id[item.id] = {
        code = r.code,
        out = r.out or "",
        gh = (item.out_path ~= "" and fs.slurp(item.out_path)) or nil,
      }
    end
    cached_batch = by_id
    return by_id
  end

  local function check_valid_tuple(gh_text, expected)
    assert.is_string(gh_text, "GITHUB_OUTPUT 必须存在且非空")
    local kv, count = {}, 0
    for line in gh_text:gmatch("([^\r\n]+)") do
      local k, v = line:match("^([^=]+)=(.*)$")
      assert.is_not_nil(k, "非法输出行: " .. line)
      assert.is_nil(kv[k], "重复输出键: " .. k)
      kv[k] = v
      count = count + 1
    end
    assert.are.equal(#ci_scope.OUTPUT_KEYS, count, "输出键总数不符: " .. gh_text)
    for _, k in ipairs(ci_scope.OUTPUT_KEYS) do
      assert.is_string(kv[k], "缺少键 " .. k)
      assert.is_true(#kv[k] > 0, "空值键 " .. k)
    end
    for k, want in pairs(expected) do
      assert.are.equal(want, kv[k], "键 " .. k .. " 不符，完整输出: " .. gh_text)
    end
  end

  it("纯文档多页 T0、双向跨目录重命名升 T3、非 PR 退 0 写 T3，输出恰好 7 键", function()
    local res = ensure_ps1_batch()
    for _, pair in ipairs({ { "docs", T0 }, { "multipage", T0 }, { "rename_from_client", T3 }, { "rename_to_client", T3 }, { "push", T3 } }) do
      local r = res[pair[1]]
      assert.are.equal(0, r.code, pair[1] .. ": " .. r.out)
      check_valid_tuple(r.gh, pair[2])
    end
  end)

  it("API/分页/重命名/路径奇异损坏与 Lua 异常一律写 T3 退 0，而内部文件写入失败非零退出", function()
    local t3_ids = {
      "meta_fail", "files_fail", "broken_json", "count_mismatch", "over_3000",
      "dup_filename", "rename_missing_old", "newline_name", "escape_path",
      "lua_fail", "lua_empty", "lua_partial",
    }
    local io_ids = { "io_missing_gh_out", "io_dir_gh_out", "io_bad_runner_temp" }
    local res = ensure_ps1_batch()
    for _, id in ipairs(t3_ids) do
      local r = res[id]
      assert.are.equal(0, r.code, id .. " 应兜底 T3 退 0: " .. r.out)
      check_valid_tuple(r.gh, T3)
    end
    for _, id in ipairs(io_ids) do
      local r = res[id]
      assert.are_not.equal(0, r.code, id .. " 内部写入失败必须非零退出: " .. r.out)
    end
  end)
end)
