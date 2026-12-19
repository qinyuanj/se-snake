local lfs = require("lfs")
local dkjson = require("dkjson")
local seam = require("tools.seam")

local M = {}

M.EDITOR_CLI_ENV = "EGGITOR_CLI"
M.EDITOR_CLI_REL = ".eggitor/cli/editor-cli.exe"
M.EDITOR_CLI_HINT = "启动一次蛋仔 PC 编辑器以准备 CLI，或设置环境变量 " .. M.EDITOR_CLI_ENV
  .. " 指向 editor-cli.exe"

local PATH_NAMES = { "editor-cli.exe", "editor-cli" }

local function is_file(path)
  return lfs.attributes(path, "mode") == "file"
end

-- 查找顺序：EGGITOR_CLI > 默认路径（USERPROFILE/HOME 下）> PATH。
function M.locate(deps)
  deps = deps or {}
  local env = deps.env or os.getenv
  local exists = deps.exists or is_file

  local explicit = env(M.EDITOR_CLI_ENV)
  if explicit and explicit ~= "" then
    explicit = seam.normalize(explicit)
    if exists(explicit) then return explicit end
  end

  local home = env("USERPROFILE") or env("HOME")
  local default
  if home and home ~= "" then
    default = seam.normalize(home):gsub("/+$", "") .. "/" .. M.EDITOR_CLI_REL
    if exists(default) then return default end
  end

  local found = seam.find_on_path(PATH_NAMES, env, exists)[1]
  if found then return found end

  return nil, string.format("找不到 editor-cli（已查 %s、默认路径 %s、PATH）：%s",
    M.EDITOR_CLI_ENV, default or "（USERPROFILE 未设置）", M.EDITOR_CLI_HINT)
end

function M.has_project(ws)
  return seam.exists(seam.normalize(ws) .. "/eggy.json")
end

local function decode_object(stdout)
  local body = seam.strip_utf8_bom(stdout or "")
  if not body:find("%S") then return nil, "stdout 为空" end
  local value, pos, err = dkjson.decode(body, 1, nil)
  if err then return nil, "JSON 解析失败: " .. tostring(err) end
  local mt = getmetatable(value)
  if type(value) ~= "table" or (mt and mt.__jsontype == "array") or value[1] ~= nil then
    return nil, "JSON 顶层不是对象"
  end
  if pos and body:find("%S", pos) then return nil, "JSON 对象之后还有多余内容" end
  return value
end

function M.parse_json_response(code, stdout, stderr)
  local parsed, json_err = decode_object(stdout)
  return {
    exit = code,
    ok = parsed ~= nil and parsed.ok == true,
    data = parsed and parsed.data or nil,
    meta = parsed and parsed.meta or nil,
    error = parsed and parsed.error or nil,
    json_err = json_err,
    stdout = stdout or "",
    stderr = stderr or "",
  }
end

function M.build_argv(command, exe, ws, opts)
  local argv
  if command == "validate" then
    argv = { exe, "code", "validate", "--strict", "--json" }
  elseif command == "diff" then
    argv = { exe, "code", "diff", "--json" }
  elseif command == "push" then
    if opts and opts.delete then
      argv = { exe, "code", "push", "--delete", "--yes", "--json" }
    else
      argv = { exe, "code", "push", "--json" }
    end
  else
    error("editor_cli: 未知命令 " .. tostring(command), 2)
  end
  argv[#argv + 1] = "--workspace"
  argv[#argv + 1] = ws
  return argv
end

local function call(command, exe, ws, opts)
  local code, stdout, stderr = seam.capture_split({ argv = M.build_argv(command, exe, ws, opts) })
  return M.parse_json_response(code, stdout, stderr)
end

function M.validate(exe, ws) return call("validate", exe, ws) end
function M.diff(exe, ws) return call("diff", exe, ws) end
function M.push(exe, ws, opts) return call("push", exe, ws, opts) end

return M
