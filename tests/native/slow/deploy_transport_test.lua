local interpreter = require("tests.support.interpreter")
local fs = require("tests.support.fs_fixture")
local seam = require("tools.seam")

local REPO = fs.repo_root()
local ROOT = REPO .. "/tmp/deploy-transport-test"
local HOST = ROOT .. "/宿主 目录！"
local FAKE_REPO = ROOT .. "/repo"
local EMPTY_BIN = ROOT .. "/empty-bin"
local OUT = REPO .. "/tmp/deploy-transport-test.out"
local CLI = REPO .. "/tools/cli.lua"

local function run_deploy(args, workspace, env_override)
  local env = { EGGY_WORKSPACE = workspace }
  for key, value in pairs(env_override or {}) do env[key] = value end
  local argv = { interpreter.path(), CLI, "deploy" }
  for _, arg in ipairs(args or {}) do argv[#argv + 1] = arg end
  fs.mkdirp(ROOT)
  os.remove(OUT)
  local code = seam.spawn({ argv = argv, cwd = FAKE_REPO, env = env, stdout = OUT, stderr = OUT })
  return fs.slurp(OUT) or "", code
end

local function seed_repo()
  fs.mkdirp(FAKE_REPO)
  fs.write_file(FAKE_REPO .. "/client/UI/a.lua", "-- 客户端 A\n")
  fs.write_file(FAKE_REPO .. "/client/UI/sub/b.lua", "-- 客户端 B\n")
  fs.write_file(FAKE_REPO .. "/common/game_cfg.lua", "-- 共享配置\n")
  fs.write_file(FAKE_REPO .. "/server/Mgr/c.lua", "-- 服务端 C\n")
end

local function seed_host()
  fs.mkdirp(HOST)
  fs.write_file(HOST .. "/client/UI/stale.lua", "-- 待删除\n")
  fs.write_file(HOST .. "/client/AttrAPI.lua", "-- 端根残留\n")
  fs.write_file(HOST .. "/server/Proto/old.lua", "-- 子树残留\n")
  fs.write_file(HOST .. "/unit_scripts/keep.lua", "-- 宿主自有内容\n")
  fs.write_file(HOST .. "/temp/keep.lua", "-- 编辑器生成物\n")
end

local function empty_host()
  fs.rmrf(HOST)
  fs.mkdirp(HOST)
end

describe("deploy CLI transport", function()
  before_each(function()
    fs.rmrf(ROOT)
    seed_repo()
    seed_host()
    fs.mkdirp(EMPTY_BIN)
  end)
  after_each(function()
    fs.rmrf(ROOT)
    os.remove(OUT)
  end)

  it("默认 dry-run 不写宿主，也不需要 robocopy", function()
    local out, code = run_deploy({}, HOST, { PATH = EMPTY_BIN })
    assert.are.equal(0, code, out)
    assert.matches("deploy dry-run", out, 1, true)
    assert.matches("删除", out, 1, true)
    assert.matches("删除 3 项:", out, 1, true)
    assert.matches("删除项需要 --apply --allow-delete 才会执行", out, 1, true)
    assert.is_false(fs.exists(HOST .. "/client/UI/a.lua"))
    assert.is_true(fs.exists(HOST .. "/client/UI/stale.lua"))
    assert.is_nil(out:find("editor_verified=", 1, true))
  end)

  it("删除计划缺少 allow-delete 时退出 2 且零写入", function()
    local out, code = run_deploy({ "--apply" }, HOST)
    assert.are.equal(2, code, out)
    assert.matches("--allow-delete", out, 1, true)
    assert.matches("未写入任何文件", out, 1, true)
    assert.is_false(fs.exists(HOST .. "/client/UI/a.lua"))
    assert.are.equal("-- 待删除\n", fs.slurp(HOST .. "/client/UI/stale.lua"))
    assert.is_true(fs.exists(HOST .. "/client/AttrAPI.lua"))
    assert.is_nil(out:find("editor_verified=", 1, true))
  end)

  it("授权后镜像并删除计划项，保留三端外内容", function()
    local out, code = run_deploy({ "--apply", "--allow-delete" }, HOST)
    assert.are.equal(0, code, out)
    assert.matches("deploy ok", out, 1, true)
    assert.is_truthy(
      out:find("editor_verified=false reason=missing-eggy-json", 1, true)
        or out:find("editor_verified=false reason=missing-editor-cli", 1, true),
      out
    )
    assert.are.equal("-- 客户端 A\n", fs.slurp(HOST .. "/client/UI/a.lua"))
    assert.are.equal("-- 客户端 B\n", fs.slurp(HOST .. "/client/UI/sub/b.lua"))
    assert.are.equal("-- 共享配置\n", fs.slurp(HOST .. "/common/game_cfg.lua"))
    assert.are.equal("-- 服务端 C\n", fs.slurp(HOST .. "/server/Mgr/c.lua"))
    assert.is_false(fs.exists(HOST .. "/client/UI/stale.lua"))
    assert.is_false(fs.exists(HOST .. "/client/AttrAPI.lua"))
    assert.is_false(fs.exists(HOST .. "/server/Proto"))
    assert.are.equal("-- 宿主自有内容\n", fs.slurp(HOST .. "/unit_scripts/keep.lua"))
    assert.are.equal("-- 编辑器生成物\n", fs.slurp(HOST .. "/temp/keep.lua"))
  end)

  it("无删除计划时 apply 不需要删除授权", function()
    empty_host()
    local out, code = run_deploy({ "--apply" }, HOST)
    assert.are.equal(0, code, out)
    assert.are.equal("-- 客户端 A\n", fs.slurp(HOST .. "/client/UI/a.lua"))
  end)

  it("第二次 apply 幂等且不需要删除授权", function()
    local out, code = run_deploy({ "--apply", "--allow-delete" }, HOST)
    assert.are.equal(0, code, out)
    out, code = run_deploy({ "--apply" }, HOST)
    assert.are.equal(0, code, out)
    assert.matches("0 新增, 0 修改, 0 删除", out, 1, true)
  end)

  it("反斜杠宿主路径可用", function()
    empty_host()
    local backslash = HOST:gsub("/", "\\")
    local out, code = run_deploy({ "--apply" }, backslash)
    assert.are.equal(0, code, out)
    assert.are.equal("-- 客户端 A\n", fs.slurp(HOST .. "/client/UI/a.lua"))
  end)

  it("clean 也受 dry-run 与删除授权保护", function()
    local out, code = run_deploy({ "--apply", "--allow-delete" }, HOST)
    assert.are.equal(0, code, out)
    fs.write_file(HOST .. "/client/stale.lua", "-- 非仓库同名条目\n")
    out, code = run_deploy({ "--clean" }, HOST)
    assert.are.equal(0, code, out)
    assert.matches("deploy --clean → ", out, 1, true)
    assert.is_truthy(out:find("删除 3 项: client/UI/, common/game_cfg.lua, server/Mgr/", 1, true), out)
    assert.is_truthy(out:find("0 新增, 0 修改, 3 删除, 0 未变", 1, true), out)
    assert.are.equal("-- 客户端 A\n", fs.slurp(HOST .. "/client/UI/a.lua"))
    out, code = run_deploy({ "--clean", "--apply" }, HOST)
    assert.are.equal(2, code, out)
    assert.is_truthy(out:find("0 新增, 0 修改, 3 删除", 1, true), out)
    assert.is_truthy(out:find("计划包含 3 项删除", 1, true), out)
    assert.is_truthy(out:find("当前未写入任何文件", 1, true), out)
    assert.are.equal("-- 客户端 A\n", fs.slurp(HOST .. "/client/UI/a.lua"))
    assert.are.equal("-- 客户端 B\n", fs.slurp(HOST .. "/client/UI/sub/b.lua"))
    assert.are.equal("-- 共享配置\n", fs.slurp(HOST .. "/common/game_cfg.lua"))
    assert.are.equal("-- 服务端 C\n", fs.slurp(HOST .. "/server/Mgr/c.lua"))
    assert.is_nil(out:find("deploy --clean ok →", 1, true), out)

    out, code = run_deploy({ "--clean", "--apply", "--allow-delete" }, HOST)
    assert.are.equal(0, code, out)
    assert.is_truthy(out:find("deploy --clean ok → ", 1, true), out)
    assert.is_nil(out:find("deploy ok →", 1, true), out)
    assert.is_truthy(out:find("0 新增, 0 修改, 3 删除", 1, true), out)
    local cleanup_count = 0
    for _ in out:gmatch("清理宿主条目:") do cleanup_count = cleanup_count + 1 end
    assert.are.equal(3, cleanup_count, out)
    assert.is_false(fs.exists(HOST .. "/client/UI"))
    assert.is_false(fs.exists(HOST .. "/common/game_cfg.lua"))
    assert.is_false(fs.exists(HOST .. "/server/Mgr"))
    assert.is_true(fs.exists(HOST .. "/client/stale.lua"))
    assert.is_true(fs.exists(HOST .. "/unit_scripts/keep.lua"))
    assert.is_nil(out:find("editor_verified=", 1, true))
  end)

  it("空 PATH 下 --apply 不依赖外部 robocopy 仍成功", function()
    empty_host()
    local out, code = run_deploy({ "--apply" }, HOST, { PATH = EMPTY_BIN })
    assert.are.equal(0, code, out)
    assert.matches("deploy ok", out, 1, true)
    assert.are.equal("-- 客户端 A\n", fs.slurp(HOST .. "/client/UI/a.lua"))
    assert.are.equal("-- 服务端 C\n", fs.slurp(HOST .. "/server/Mgr/c.lua"))
  end)

  it("空宿主配置是用法错误且不会落到文件系统根", function()
    local out, code = run_deploy({}, "")
    assert.are.equal(2, code, out)
    assert.matches("必须显式设置", out, 1, true)
  end)

  it("未设环境变量时从仓库根 .eggy-workspace 读取宿主路径", function()
    fs.write_file(FAKE_REPO .. "/.eggy-workspace", "# 本地宿主\r\n" .. HOST:gsub("/", "\\") .. "\r\n")
    local out, code = run_deploy({}, "", { PATH = EMPTY_BIN })
    assert.are.equal(0, code, out)
    assert.matches("deploy dry-run", out, 1, true)
  end)

  it("部署时排除源目录非 lua 文件并清理宿主已有非 lua 残留", function()
    fs.write_file(FAKE_REPO .. "/client/UI/mock.html", "<html>mock</html>\n")
    fs.write_file(FAKE_REPO .. "/client/readme.md", "# doc\n")
    fs.write_file(HOST .. "/client/UI/mock.html", "<html>old</html>\n")
    fs.write_file(HOST .. "/client/readme.md", "# old\n")

    local out, code = run_deploy({}, HOST, { PATH = EMPTY_BIN })
    assert.are.equal(0, code, out)
    assert.matches("client/UI/mock.html", out, 1, true)
    assert.matches("client/readme.md", out, 1, true)

    out, code = run_deploy({ "--apply", "--allow-delete" }, HOST)
    assert.are.equal(0, code, out)
    assert.is_false(fs.exists(HOST .. "/client/UI/mock.html"))
    assert.is_false(fs.exists(HOST .. "/client/readme.md"))
    assert.are.equal("-- 客户端 A\n", fs.slurp(HOST .. "/client/UI/a.lua"))

    out, code = run_deploy({ "--apply" }, HOST)
    assert.are.equal(0, code, out)
    assert.matches("0 新增, 0 修改, 0 删除", out, 1, true)
  end)
end)
