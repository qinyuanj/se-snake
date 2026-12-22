local interpreter = require("tests.support.interpreter")
local fs = require("tests.support.fs_fixture")
local seam = require("tools.seam")

local REPO = fs.repo_root()
local ROOT = REPO .. "/tmp/sync-transport-test"
local HOST = ROOT .. "/宿主 目录！"
local FAKE_REPO = ROOT .. "/repo"
local OUT = REPO .. "/tmp/sync-transport-test.out"
local CLI = REPO .. "/tools/cli.lua"

local function write_host(rel, body) fs.write_file(HOST .. "/" .. rel, body) end
local function write_repo(rel, body) fs.write_file(FAKE_REPO .. "/" .. rel, body) end

local function run_sync(args, workspace)
  fs.mkdirp(ROOT)
  fs.mkdirp(FAKE_REPO)
  os.remove(OUT)
  local argv = { interpreter.path(), CLI, "sync" }
  for _, arg in ipairs(args or {}) do argv[#argv + 1] = arg end
  local code = seam.spawn({
    argv = argv,
    cwd = FAKE_REPO,
    env = { EGGY_WORKSPACE = workspace == nil and HOST or workspace },
    stdout = OUT,
    stderr = OUT,
  })
  return fs.slurp(OUT) or "", code
end

local function seed()
  write_host("eggy.json", '{\r\n  "projectName": "fixture"\r\n}\r\n')
  write_host("EggyAPI.lua", "-- 运行时 API\r\n")
  write_host("EggyEditorAPI.lua", "-- 编辑时 API\r\n")
  write_host("data/FontData.lua", "-- 字体\r\n")
  write_host("data/Prefab.lua", "-- 预制\r\n")
  write_host("data/sub/Nested.lua", "-- 嵌套\r\n")
  write_host("data/.gitkeep", "host metadata\n")
  write_host("unit_scripts/keep.lua", "-- 宿主自有内容\r\n")
  write_host("server/packages/fixture/api.lua", "-- 不回灌\r\n")

  write_repo("eggy.json", "old-binding\n")
  write_repo("EggyAPI.lua", "-- 仓库旧运行时 API\n")
  write_repo("data/Prefab.lua", "-- 旧预制\n")
  write_repo("data/Stale.lua", "-- 待删除\n")
  write_repo("data/.gitkeep", "")
  write_repo("server/main.lua", "-- 仓库自有内容\n")
  write_repo("server/packages/old/stale.lua", "-- 仓库包不动\n")
end

describe("sync CLI transport", function()
  before_each(function()
    fs.rmrf(ROOT)
    fs.mkdirp(FAKE_REPO)
    seed()
  end)
  after_each(function()
    fs.rmrf(ROOT)
    os.remove(OUT)
  end)

  it("默认 dry-run 不写仓库", function()
    local out, code = run_sync({})
    assert.are.equal(0, code, out)
    assert.matches("sync dry-run", out, 1, true)
    assert.matches("would write data/Prefab.lua", out, 1, true)
    assert.matches("would delete data/Stale.lua", out, 1, true)
    assert.are.equal("-- 旧预制\n", fs.slurp(FAKE_REPO .. "/data/Prefab.lua"))
    assert.is_true(fs.exists(FAKE_REPO .. "/data/Stale.lua"))
    assert.is_false(fs.exists(FAKE_REPO .. "/EggyEditorAPI.lua"))
  end)

  it("删除计划缺少授权时退出 2 且零写入", function()
    local out, code = run_sync({ "--apply" })
    assert.are.equal(2, code, out)
    assert.matches("--allow-delete", out, 1, true)
    assert.are.equal("-- 旧预制\n", fs.slurp(FAKE_REPO .. "/data/Prefab.lua"))
    assert.is_true(fs.exists(FAKE_REPO .. "/data/Stale.lua"))
    assert.is_false(fs.exists(FAKE_REPO .. "/EggyEditorAPI.lua"))
  end)

  it("授权后递归回同步并保留 gitkeep", function()
    local out, code = run_sync({ "--apply", "--allow-delete" })
    assert.are.equal(0, code, out)
    assert.matches("sync ok", out, 1, true)
    assert.are.equal("-- 运行时 API\n", fs.slurp(FAKE_REPO .. "/EggyAPI.lua"))
    assert.are.equal("-- 编辑时 API\n", fs.slurp(FAKE_REPO .. "/EggyEditorAPI.lua"))
    assert.are.equal("-- 字体\n", fs.slurp(FAKE_REPO .. "/data/FontData.lua"))
    assert.are.equal("-- 预制\n", fs.slurp(FAKE_REPO .. "/data/Prefab.lua"))
    assert.are.equal("-- 嵌套\n", fs.slurp(FAKE_REPO .. "/data/sub/Nested.lua"))
    assert.is_false(fs.exists(FAKE_REPO .. "/data/Stale.lua"))
    assert.are.equal("", fs.slurp(FAKE_REPO .. "/data/.gitkeep"))
  end)

  it("文本与二进制字节保真、stale 排序删除且嵌套 gitkeep 回灌", function()
    local binary = "PNG\r\n\0\r\n\0\r"
    write_host("data/eol.txt", "a\r\nb\rc\n")
    write_host("data/no_trailing_eol.txt", "a\r\nb\rc")
    write_host("data/blob.bin", binary)
    write_host("data/sub/.gitkeep", "nested gitkeep\n")
    write_repo("data/ZzzStale.lua", "-- 后删除\n")
    write_repo("data/AaaStale.lua", "-- 先删除\n")

    local out, code = run_sync({ "--apply", "--allow-delete" })
    assert.are.equal(0, code, out)
    assert.are.equal("a\nb\nc\n", fs.slurp(FAKE_REPO .. "/data/eol.txt"))
    assert.are.equal("a\nb\nc", fs.slurp(FAKE_REPO .. "/data/no_trailing_eol.txt"))
    assert.are.equal(binary, fs.slurp(FAKE_REPO .. "/data/blob.bin"))
    assert.are.equal("nested gitkeep\n", fs.slurp(FAKE_REPO .. "/data/sub/.gitkeep"))
    assert.are.equal("", fs.slurp(FAKE_REPO .. "/data/.gitkeep"))
    local first_stale = out:find("delete data/AaaStale.lua", 1, true)
    local last_stale = out:find("delete data/ZzzStale.lua", 1, true)
    assert.is_true(first_stale ~= nil and last_stale ~= nil and first_stale < last_stale, out)
  end)

  it("第二次 apply 无变化且不需要删除授权", function()
    local out, code = run_sync({ "--apply", "--allow-delete" })
    assert.are.equal(0, code, out)
    out, code = run_sync({ "--apply" })
    assert.are.equal(0, code, out)
    assert.matches("0 写入, 0 删除", out, 1, true)
  end)

  it("完整夹具宿主 preview 保持零写入、零删除且未变文件一致", function()
    fs.write_file(HOST .. "/EggyAPI.lua", "-- 运行时 API\n")
    fs.write_file(HOST .. "/EggyEditorAPI.lua", "-- 编辑时 API\n")
    fs.write_file(HOST .. "/data/FontData.lua", "-- 字体\n")
    fs.write_file(HOST .. "/data/Prefab.lua", "-- 预制\n")
    fs.write_file(HOST .. "/data/sub/Nested.lua", "-- 嵌套\n")
    fs.write_file(FAKE_REPO .. "/EggyAPI.lua", "-- 运行时 API\n")
    fs.write_file(FAKE_REPO .. "/EggyEditorAPI.lua", "-- 编辑时 API\n")
    fs.write_file(FAKE_REPO .. "/data/FontData.lua", "-- 字体\n")
    fs.write_file(FAKE_REPO .. "/data/Prefab.lua", "-- 预制\n")
    fs.write_file(FAKE_REPO .. "/data/sub/Nested.lua", "-- 嵌套\n")
    fs.rmrf(FAKE_REPO .. "/data/Stale.lua")
    fs.write_file(FAKE_REPO .. "/data/.gitkeep", "")

    local out, code = run_sync({})
    assert.are.equal(0, code, out)
    assert.matches("sync dry-run", out, 1, true)
    assert.matches("0 待写入, 0 待删除, 5 未变", out, 1, true)
    assert.is_nil(out:find("would write", 1, true))
    assert.is_nil(out:find("would delete", 1, true))
    assert.is_nil(out:find("删除项需要", 1, true))
    assert.are.equal("-- 运行时 API\n", fs.slurp(FAKE_REPO .. "/EggyAPI.lua"))
    assert.is_false(fs.exists(FAKE_REPO .. "/data/Stale.lua"))
  end)

  it("缺可选编辑时 API 存根时仍正常回灌必选来源", function()
    fs.rmrf(HOST .. "/EggyEditorAPI.lua")
    local out, code = run_sync({ "--apply", "--allow-delete" })
    assert.are.equal(0, code, out)
    assert.is_false(fs.exists(FAKE_REPO .. "/EggyEditorAPI.lua"))
    assert.are.equal("-- 字体\n", fs.slurp(FAKE_REPO .. "/data/FontData.lua"))
    assert.are.equal("-- 预制\n", fs.slurp(FAKE_REPO .. "/data/Prefab.lua"))
  end)

  for _, missing_case in ipairs({
    { source = "EggyAPI.lua" },
    { source = "data/" },
  }) do
    it("缺宿主必选来源 " .. missing_case.source .. " 时整体不写且保留仓库哨兵", function()
      fs.rmrf(HOST .. "/" .. missing_case.source)
      write_repo("EggyAPI.lua", "-- 仓库旧运行时哨兵\n")
      local out, code = run_sync({ "--apply", "--allow-delete" })
      assert.are.equal(1, code, out)
      assert.is_truthy(out:find("宿主目录缺回同步源", 1, true), out)
      assert.is_truthy(out:find("（缺 " .. missing_case.source .. "）", 1, true), out)
      assert.is_false(fs.exists(FAKE_REPO .. "/data/FontData.lua"))
      assert.are.equal("-- 待删除\n", fs.slurp(FAKE_REPO .. "/data/Stale.lua"))
      assert.are.equal("-- 旧预制\n", fs.slurp(FAKE_REPO .. "/data/Prefab.lua"))
      assert.are.equal("-- 仓库旧运行时哨兵\n", fs.slurp(FAKE_REPO .. "/EggyAPI.lua"))
      assert.is_true(fs.exists(HOST .. "/unit_scripts/keep.lua"))
      if missing_case.source == "data/" then
        assert.is_true(fs.exists(HOST .. "/EggyAPI.lua"))
      else
        assert.is_true(fs.exists(HOST .. "/data/FontData.lua"))
      end
    end)
  end

  it("不回灌 eggy json packages 或宿主其他目录", function()
    local out, code = run_sync({ "--apply", "--allow-delete" })
    assert.are.equal(0, code, out)
    assert.are.equal("old-binding\n", fs.slurp(FAKE_REPO .. "/eggy.json"))
    assert.are.equal("-- 仓库包不动\n", fs.slurp(FAKE_REPO .. "/server/packages/old/stale.lua"))
    assert.is_false(fs.exists(FAKE_REPO .. "/server/packages/fixture"))
    assert.is_false(fs.exists(FAKE_REPO .. "/unit_scripts"))
    assert.matches('"projectName": "fixture"', fs.slurp(HOST .. "/eggy.json"), 1, true)
  end)

  it("缺仓库 data 目录时失败而不擅自创建", function()
    fs.rmrf(FAKE_REPO .. "/data")
    local out, code = run_sync({})
    assert.are.equal(1, code, out)
    assert.matches("仓库根", out, 1, true)
    assert.is_false(fs.exists(FAKE_REPO .. "/data"))
  end)

  it("宿主不存在是业务失败", function()
    local out, code = run_sync({}, HOST .. "-missing")
    assert.are.equal(1, code, out)
    assert.matches("宿主目录不存在", out, 1, true)
  end)

  it("空或相对宿主配置是用法错误", function()
    for _, workspace in ipairs({ "", "relative/host" }) do
      local out, code = run_sync({}, workspace)
      assert.are.equal(2, code, out)
    end
  end)

  it("未知参数仍是用法错误", function()
    local out, code = run_sync({ "--packages" })
    assert.are.equal(2, code, out)
    assert.matches("未知参数", out, 1, true)
  end)
end)
