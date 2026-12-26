local lfs = require("lfs")
local fs = require("tests.support.fs_fixture")
local interpreter = require("tests.support.interpreter")
local child_meter = require("tests.support.measure_child")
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

describe("tests.support.measure_child 隐藏窗口子进程采样", function()
  local measure_sandbox = REPO .. "/tmp/seam-measure-unit"
  local orig_cwd

  before_each(function()
    orig_cwd = lfs.currentdir()
    assert(lfs.chdir(REPO))
    fs.rmrf(measure_sandbox)
    fs.mkdirp(measure_sandbox)
  end)

  after_each(function()
    if orig_cwd then lfs.chdir(orig_cwd) end
    fs.rmrf(measure_sandbox)
  end)

  it("隐藏窗口运行子进程返回退出码与墙钟时间，含空格引号尾反斜杠参数不丢转义", function()
    local out_path = measure_sandbox .. "/arg_out.txt"
    local script_path = measure_sandbox .. "/arg_probe.lua"
    fs.write_file(script_path, table.concat({
      "package.path = " .. string.format("%q", REPO .. "/?.lua;") .. " .. package.path",
      "local f = assert(io.open(" .. string.format("%q", out_path) .. ", 'wb'))",
      "f:write(tostring(arg[1]) .. '|' .. tostring(arg[2]) .. '|' .. tostring(arg[3]))",
      "f:close()",
      "require('tools.seam').sleep(600)",
      "os.exit(7)",
    }, "\n") .. "\n")

    local m = assert(child_meter.measure_child({
      argv = { interpreter.path(), script_path, "hello world", 'quo"te', "trail\\" },
      sample_ms = 100,
      cwd = REPO,
      tmp_dir = measure_sandbox,
    }))

    assert.are.equal(7, m.exit_code)
    assert.is_true(m.wall_ms >= 500, "wall_ms 异常偏小: " .. tostring(m.wall_ms))
    assert.is_true(type(m.cpu_ms) == "number")
    assert.are.equal('hello world|quo"te|trail\\', fs.slurp(out_path))

    for _, entry in ipairs(seam.list_entries(measure_sandbox)) do
      assert.is_nil(entry.name:match("^seam%-measure%-"), "采样临时目录未清理: " .. entry.name)
      assert.is_nil(entry.name:match("^seam%-capture%-"), "capture 临时目录未清理: " .. entry.name)
    end
  end)

  it("无额外参数分支同样正确返回退出码与存活期 CPU 采样", function()
    local script_path = measure_sandbox .. "/noarg_probe.lua"
    fs.write_file(script_path, table.concat({
      "package.path = " .. string.format("%q", REPO .. "/?.lua;") .. " .. package.path",
      "require('tools.seam').sleep(400)",
      "os.exit(0)",
    }, "\n") .. "\n")

    local m = assert(child_meter.measure_child({
      argv = { interpreter.path(), script_path },
      sample_ms = 80,
      cwd = REPO,
      tmp_dir = measure_sandbox,
    }))
    assert.are.equal(0, m.exit_code)
    assert.is_true(m.wall_ms >= 300, "wall_ms 异常偏小: " .. tostring(m.wall_ms))
    assert.is_true(type(m.cpu_ms) == "number")
  end)

  it("空 argv、非正 sample_ms 或参数含换行符立即断言失败", function()
    assert.is_false(pcall(child_meter.measure_child, { argv = {}, sample_ms = 10 }))
    assert.is_false(pcall(child_meter.measure_child, { argv = { "lua" }, sample_ms = 0 }))
    assert.is_false(pcall(child_meter.measure_child, { argv = { "lua\nbad" }, sample_ms = 10 }))
  end)
end)
