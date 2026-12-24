local fs = require("tests.support.fs_fixture")
local ci_scope = require("tools.ci_scope")

local REPO = fs.repo_root()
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

  it("T1 仅含非执行器核心 tools 与非 slow tests/native，核心执行器与 slow 触发 T3", function()
    expect_tier("pull_request", { "tools/deploy.lua", "tests/native/foo_test.lua" },
      "T1", "tools", false, "native-with-slow", {})
    local core_tools = {
      "tools/test.lua", "tools/fast_runner.lua", "tools/seam.lua", "tools/test_cache.lua",
      "tools/test_weights.lua", "tools/ci_scope.lua",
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
    local cset = to_set(assert(ci_scope.filter_files(unit_files, "client", { root = REPO })))
    local gset = to_set(assert(ci_scope.filter_files(unit_files, "gate", { root = REPO })))
    local aset = to_set(assert(ci_scope.filter_files(unit_files, "arena", { root = REPO })))

    assert.is_true(cset["real_engine_adapter_test.lua"] == true, "client 漏选 real_engine_adapter_test")
    assert.is_true(cset["client_adapter_test.lua"] == true)
    assert.is_true(cset["hud_panel_test.lua"] == true)
    assert.is_nil(cset["collision_test.lua"], "client 混入纯 arena collision_test")
    assert.is_nil(cset["npc_test.lua"], "client 混入纯 arena npc_test")
    assert.is_nil(cset["gm_authority_test.lua"], "client 混入纯 gate gm_authority_test")

    assert.is_true(gset["real_engine_adapter_test.lua"] == true, "gate 漏选跨端联调")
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

  it("--scope 与 --shard 正交：先缩全集再分桶不重不漏", function()
    local files = {}
    for _, entry in ipairs(seam.list_entries(REPO .. "/tests/unit/snake")) do
      if not entry.dir and entry.name:match("_test%.lua$") then
        files[#files + 1] = "tests/unit/snake/" .. entry.name
      end
    end
    table.sort(files)
    local scoped = assert(ci_scope.filter_files(files, "client", { root = REPO }))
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

describe("test CLI --scope 参数与执行器端到端筛选", function()
  local SANDBOX = REPO .. "/tmp/ci-scope-runner-test-" .. PROC_TAG
  local function run_cli(args)
    local argv = { interpreter.path(), REPO .. "/tools/cli.lua", "test" }
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    return seam.capture({ argv = argv, cwd = REPO, tmp_dir = REPO .. "/tmp" })
  end

  before_each(function()
    fs.rmrf(SANDBOX)
    fs.mkdirp(SANDBOX)
  end)

  after_each(function()
    fs.rmrf(SANDBOX)
  end)

  it("非法 --scope（未知值、缺失值、空值、重复指定）返回退出码 2 与中文错误，help 列出 --scope", function()
    local bad_cases = {
      { "--scope", "bogus" },
      { "--scope=bogus" },
      { "--scope" },
      { "--scope=" },
      { "--scope", "--compact" },
      { "--scope", "client", "--scope", "gate" },
      { "--scope=client", "--scope=client" },
      { "--scope", "client", "--scope=gate" },
    }
    for _, extra in ipairs(bad_cases) do
      local args = { "unit", "--no-cache", "--compact" }
      for _, a in ipairs(extra) do args[#args + 1] = a end
      local code, out = run_cli(args)
      assert.are.equal(2, code, "应退 2: " .. table.concat(args, " ") .. "\n" .. out)
      assert.is_not_nil(out:find("--scope", 1, true), out)
      assert.is_not_nil(out:find("[\228-\233][\128-\191][\128-\191]"), "错误信息应含中文: " .. out)
    end
    local code_mix = run_cli({ "unit", "--scope", "client", "--", "tests/unit/snake/hud_panel_test.lua" })
    assert.are.equal(2, code_mix)

    local hcode, hout = run_cli({ "--help" })
    assert.are.equal(0, hcode)
    assert.is_not_nil(hout:find("--scope", 1, true))
    for _, sc in ipairs({ "full", "client", "gate", "arena", "native" }) do
      assert.is_not_nil(hout:find(sc, 1, true), "usage 缺少作用域 " .. sc)
    end
  end)

  it("非 full --scope 在 lane ROOT 发现后过滤、与 --shard 组合且空子集优雅退 0 不写缓存", function()
    local cache_file = REPO .. "/.toolcache/test-cache.lua"
    local before_cache = seam.read_file(cache_file)

    -- unit 车道文件均不在 tests/native 下，native 作用域过滤后为空，应优雅退 0 且为 0 successes。
    for _, extra in ipairs({
      { "unit", "--scope", "native" },
      { "unit", "--scope=native", "--shard", "1/2" },
    }) do
      local args = { extra[1], "--engine", "fast", "--jobs", "2", "--compact" }
      for i = 2, #extra do args[#args + 1] = extra[i] end
      local code, out = run_cli(args)
      assert.are.equal(0, code, out)
      assert.is_not_nil(out:find("0 successes / 0 failures / 0 errors / 0 pending", 1, true), out)
    end

    -- 非空作用域 + 匹配不到的过滤名 + 不带 --no-cache：实际走执行器，但绝不能写部分结果进缓存。
    local code2, out2 = run_cli({
      "unit", "--scope", "client", "--jobs", "2", "--compact", "--", "--filter=缓存不写坏探针名xyz",
    })
    assert.are.equal(0, code2, out2)
    assert.are.equal(before_cache, seam.read_file(cache_file), "非 full --scope 不得覆盖写测试缓存")
  end)

  it("沙箱车道经 test.main 按 --scope 只执行命中闭包的测试文件，动态 require 文件在各 scope 均执行", function()
    local rt = SANDBOX .. "/rt"
    fs.write_file(rt .. "/.busted", table.concat({
      "return {",
      "  _all = { pattern = '_test', recursive = false, output = 'plainTerminal' },",
      "  unit = { ROOT = { 'tests/unit/snake' } },",
      "  other = { ROOT = { 'tests/native/slow' } },",
      "}",
    }, "\n") .. "\n")
    local function write_mod(path, body)
      fs.write_file(rt .. "/" .. path, body)
    end
    write_mod("client/view.lua", "return { side = 'client' }\n")
    write_mod("server/gate/mod.lua", "return { side = 'gate' }\n")
    write_mod("server/arena/mod.lua", "return { side = 'arena' }\n")

    local names = { "pure_client", "pure_gate", "pure_arena", "dyn_uncertain" }
    local function write_probe(name, req_line)
      local marker = rt .. "/ran-" .. name .. ".txt"
      write_mod("tests/unit/snake/" .. name .. "_test.lua", table.concat({
        req_line,
        "local f = io.open(" .. string.format("%q", marker) .. ", 'wb')",
        "if f then f:write('1'); f:close() end",
        "describe('" .. name .. "', function()",
        "  it('ok', function() assert.is_true(true) end)",
        "end)",
      }, "\n") .. "\n")
    end
    write_probe("pure_client", "require('client.view')")
    write_probe("pure_gate", "require('server.gate.mod')")
    write_probe("pure_arena", "require('server.arena.mod')")
    write_probe("dyn_uncertain", "local x = 'client.view'; require(x .. '')")

    local driver = SANDBOX .. "/drive_scope.lua"
    fs.write_file(driver, table.concat({
      "package.path = " .. string.format("%q", REPO .. "/?.lua;") .. " .. package.path",
      "local test = require('tools.test')",
      "local args = { 'unit', '--engine', 'busted', '--jobs', '1', '--no-cache', '--compact' }",
      "for i = 1, #arg do args[#args + 1] = arg[i] end",
      "local code = test.main(args, { repo_root = " .. string.format("%q", rt) .. " })",
      "os.exit(code)",
    }, "\n") .. "\n")

    -- 先按 scope 缩全集再分桶：入选文件跨两个分桶恰好执行一次，未入选文件零次。
    local expect_map = {
      client = { pure_client = 1, pure_gate = 0, pure_arena = 0, dyn_uncertain = 1 },
      gate = { pure_client = 0, pure_gate = 1, pure_arena = 0, dyn_uncertain = 1 },
      arena = { pure_client = 0, pure_gate = 0, pure_arena = 1, dyn_uncertain = 1 },
      full = { pure_client = 1, pure_gate = 1, pure_arena = 1, dyn_uncertain = 1 },
    }
    for _, sc in ipairs({ "client", "gate", "arena", "full" }) do
      local counts = { pure_client = 0, pure_gate = 0, pure_arena = 0, dyn_uncertain = 0 }
      for k = 1, 2 do
        for _, name in ipairs(names) do os.remove(rt .. "/ran-" .. name .. ".txt") end
        local code, out = seam.capture({
          argv = { interpreter.path(), driver, "--scope", sc, "--shard", k .. "/2" },
          cwd = rt, tmp_dir = rt,
        })
        assert.are.equal(0, code, "driver 失败 scope=" .. sc .. " k=" .. k .. ":\n" .. out)
        for _, name in ipairs(names) do
          if fs.exists(rt .. "/ran-" .. name .. ".txt") then counts[name] = counts[name] + 1 end
        end
      end
      local e = expect_map[sc]
      for name, want in pairs(e) do
        assert.are.equal(want, counts[name], string.format("scope=%s 文件 %s 执行桶次数不符", sc, name))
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

  it("空文件列表、非 PR 事件和缺失文件列表均 Fail-Closed 输出 T3 且退出 0；非法参数退 2", function()
    local empty_path = SANDBOX .. "/empty.txt"
    fs.write_file(empty_path, "")
    for _, args in ipairs({
      { "--event", "pull_request", "--files-file", empty_path },
      { "--event", "push", "--files-file", empty_path },
      { "--event", "pull_request", "--files-file", SANDBOX .. "/does-not-exist.txt" },
    }) do
      local code, out = run_scope_cli(args)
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
      local code, out = run_scope_cli(bad)
      assert.are.equal(2, code, out)
      assert.is_not_nil(out:find("[\228-\233][\128-\191][\128-\191]"), out)
    end
  end)
end)

