local lfs = require("lfs")
local fs = require("tests.support.fs_fixture")
local interpreter = require("tests.support.interpreter")
local seam = require("tools.seam")

local REPO = fs.repo_root()
local SANDBOX_REL = "tmp/seam-spawn-unit"
local SANDBOX = REPO .. "/" .. SANDBOX_REL
local CHILD_CWD = SANDBOX .. "/child-cwd"

describe("tools.seam M.spawn 重定向路径解析", function()
  local orig_cwd

  before_each(function()
    orig_cwd = lfs.currentdir()
    assert(lfs.chdir(REPO))
    fs.rmrf(SANDBOX)
    fs.mkdirp(CHILD_CWD)
  end)

  after_each(function()
    if orig_cwd then lfs.chdir(orig_cwd) end
    fs.rmrf(SANDBOX)
  end)

  it("同时传入 spec.cwd 与相对 stdout/stderr 时按调用方工作目录绝对化而非落入 spec.cwd", function()
    local rel_out = SANDBOX_REL .. "/out.log"
    local rel_err = SANDBOX_REL .. "/err.log"
    local script = "local lfs = require('lfs'); io.stdout:write(lfs.currentdir()); io.stderr:write('err-token')"

    local code = seam.spawn({
      argv = { interpreter.path(), "-e", script },
      cwd = CHILD_CWD,
      stdout = rel_out,
      stderr = rel_err,
    })

    assert.are.equal(0, code)
    assert.are.equal(seam.normalize(CHILD_CWD), seam.normalize(fs.slurp(SANDBOX .. "/out.log")))
    assert.are.equal("err-token", fs.slurp(SANDBOX .. "/err.log"))
    assert.is_false(fs.exists(CHILD_CWD .. "/" .. rel_out))
    assert.is_false(fs.exists(CHILD_CWD .. "/" .. rel_err))
  end)

  it("等价相对路径的 stdout 与 stderr 经绝对化后合并为单文件 2>&1 重定向", function()
    local rel_merged = SANDBOX_REL .. "/merged.log"
    local script = "io.stdout:write('out-part|'); io.stdout:flush(); io.stderr:write('err-part')"

    local code = seam.spawn({
      argv = { interpreter.path(), "-e", script },
      cwd = CHILD_CWD,
      stdout = rel_merged,
      stderr = "./" .. rel_merged,
    })

    assert.are.equal(0, code)
    local body = fs.slurp(SANDBOX .. "/merged.log") or ""
    assert.matches("out%-part|", body)
    assert.matches("err%-part", body)
  end)

  it("空字符串 stdout 或 stderr 立即断言失败而非拼出非法重定向", function()
    local function capture_error(fn)
      local ok, err = pcall(fn)
      assert.is_false(ok)
      return tostring(err)
    end
    assert.are.equal("spawn.stdout 无效: 路径为空", capture_error(function()
      seam.spawn({ argv = { interpreter.path(), "-e", "" }, stdout = "" })
    end))
    assert.are.equal("spawn.stderr 无效: 路径为空", capture_error(function()
      seam.spawn({ argv = { interpreter.path(), "-e", "" }, stderr = "" })
    end))
  end)
end)
