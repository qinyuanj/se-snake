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
  elseif command == "pull" then
    argv = { exe, "code", "pull", "--json" }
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
-- pull 绝不传 --yes：把地图侧 only-on-map 文件拉回本地（含本地已删的 owned），不覆盖 differs。
function M.pull(exe, ws) return call("pull", exe, ws) end
function M.push(exe, ws, opts) return call("push", exe, ws, opts) end

local function safe_relative_file(rel)
  if type(rel) ~= "string" then return nil, "文件路径必须是字符串" end
  local p = seam.normalize(rel)
  if p == "" or p:sub(1, 1) == "/" or seam.is_absolute(p) or p:find(":", 1, true) then
    return nil, "拒绝绝对路径或非法路径: " .. p
  end
  if p:sub(-1) == "/" then return nil, "拒绝目录路径: " .. p end
  for seg in (p .. "/"):gmatch("(.-)/") do
    if seg == "" or seg == "." or seg == ".." then
      return nil, "拒绝路径穿越或非法段: " .. p
    end
  end
  return p
end

-- 先整体校验再删除，避免路径穿越条目造成部分删除或删到 ws 外；已不存在的文件幂等视为成功。
function M.remove_local_files(ws, paths)
  if type(ws) ~= "string" or ws == "" or not seam.is_absolute(ws) then
    return nil, "宿主工作区必须是绝对路径: " .. tostring(ws)
  end
  if type(paths) ~= "table" then return nil, "待删文件列表必须是数组" end
  local base = assert(seam.absolute(ws)):gsub("/+$", "")
  local targets = {}
  for i, rel in ipairs(paths) do
    local clean, rel_err = safe_relative_file(rel)
    if not clean then return nil, "第 " .. i .. " 项不合法：" .. tostring(rel_err) end
    local full = assert(seam.absolute(base .. "/" .. clean))
    if full:sub(1, #base + 1) ~= base .. "/" then
      return nil, "路径越出宿主工作区: " .. tostring(rel)
    end
    if seam.is_dir(full) then return nil, "拒绝删除目录: " .. clean end
    targets[#targets + 1] = full
  end
  for _, full in ipairs(targets) do
    if seam.exists(full) then
      local ok, err = seam.remove(full)
      if ok ~= true or seam.exists(full) then
        return nil, "删除本地文件失败: " .. full .. "（" .. tostring(err) .. "）"
      end
    end
  end
  return true, targets
end

-- 成功返回 tbl, raw；第二个返回值供临时改配置后核对字节与精确恢复。
function M.read_eggy_json(ws)
  local path = seam.normalize(ws):gsub("/+$", "") .. "/eggy.json"
  local raw, err = seam.read_file(path)
  if raw == nil then return nil, tostring(err) end
  local body = seam.strip_utf8_bom(raw)
  local value, _, decode_err = dkjson.decode(body, 1, nil)
  if decode_err or type(value) ~= "table" then
    return nil, "eggy.json 解析失败: " .. tostring(decode_err or "顶层不是对象")
  end
  return value, raw
end

-- value 为 table 时编码为 LF JSON；为 string 时按原字节写入（用于恢复）。
function M.write_eggy_json(ws, value)
  local path = seam.normalize(ws):gsub("/+$", "") .. "/eggy.json"
  local body
  if type(value) == "string" then
    body = value
  else
    local ok, encoded = pcall(dkjson.encode, value)
    if not ok or type(encoded) ~= "string" then
      return nil, "eggy.json 编码失败: " .. tostring(encoded)
    end
    body = (encoded:gsub("\r\n", "\n")) .. "\n"
  end
  local ok, err = seam.write_file(path, body)
  if ok ~= true then return nil, tostring(err or "写入 eggy.json 失败") end
  return true, body
end

return M
