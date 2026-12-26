-- editor 子命令：打开、查看、停止编辑器与地图，统一走 editor-cli。
-- 不为某张地图或某类启动失败做特殊分支；失败时只报告 status 摘要和通用下一步。
local seam = require("tools.seam")
local dkjson = require("dkjson")
local workspace = require("tools.eggy_workspace")

local M = {}

function M.usage()
  return table.concat({
    "用法: lua tools/cli.lua editor [open|status|stop|code-diff|code-push] [选项]",
    "",
    "  open              启动编辑器并打开地图（缺省动作）；已打开时直接返回",
    "  status            查看编辑器与地图是否就绪",
    "  stop <target>     停止实例，target 为 pid 或 http port",
    "  code-diff         对宿主工作区执行 code diff --json",
    "  code-push         对宿主工作区执行安全的 code push --json（不带 --delete，删除走 deploy）",
    "  --workspace <路径> 指定宿主 LuaSource 工程绝对路径（优先于 EGGY_WORKSPACE 与 .eggy-workspace）",
    "  --map <id|目录>   指定地图；省略时取 map_ledger 中最近更新的 SE 地图",
    "  --editor-instance <id> 指定目标编辑器实例（地图名、pid 或 HTTP 端口）；多实例并存时必填",
    "  --wait <秒>       open 等待就绪的秒数，默认 120",
    "示例: lua tools/cli.lua editor open --map 6aab8e60ee615830184f4963",
    "      lua tools/cli.lua editor code-diff",
  }, "\n") .. "\n"
end

-- CLI 输出前面可能有 warning，取第一个 JSON 对象即可。
function M.parse_json(out)
  if type(out) ~= "string" then return nil, "没有输出" end
  local body = out:match("%b{}")
  if not body then return nil, "输出不含 JSON 对象" end
  local ok, value = pcall(dkjson.decode, body)
  if not ok or type(value) ~= "table" then return nil, "JSON 解析失败" end
  return value
end

-- map_ledger.json 里取 updated_at 最大的 SE 地图；只给 open 当缺省目标。
function M.parse_map_ledger(text)
  local ok, ledger = pcall(dkjson.decode, text)
  if not ok or type(ledger) ~= "table" then return nil end
  local best, best_time
  for id, item in pairs(ledger) do
    if type(item) == "table" and item.is_se and type(item.updated_at) == "number"
      and (not best_time or item.updated_at > best_time) then
      best, best_time = { id = id, dir = item.map_dir }, item.updated_at
    end
  end
  return best
end

function M.default_map()
  local home = seam.windows_env("USERPROFILE")
  if not home then return nil end
  local file = io.open(home .. "/.eggitor/cli/map_ledger.json", "rb")
  if not file then return nil end
  local text = file:read("a")
  file:close()
  return M.parse_map_ledger(text)
end

-- seam.editor_cli 已按 EGGITOR_CLI → 默认路径 → PATH 解析并给出可操作原因；
-- 这里不再二次猜路径，缺工具的原因直接透给调用方。
local function editor_cli()
  return seam.editor_cli()
end

local function describe_cli_error(parsed)
  local e = parsed.error
  if type(e) ~= "table" then return "editor-cli 返回失败" end
  local parts = {}
  if e.code ~= nil then parts[#parts + 1] = tostring(e.code) end
  if e.message ~= nil then parts[#parts + 1] = tostring(e.message) end
  local text = table.concat(parts, "：")
  if text == "" then text = "editor-cli 返回失败" end
  if e.hint ~= nil and e.hint ~= "" then text = text .. "（" .. tostring(e.hint) .. "）" end
  return text
end

function M.status(instance)
  local exe, err = editor_cli()
  if not exe then return nil, err end
  local argv = { exe, "--json" }
  if instance ~= nil and instance ~= "" then
    argv[#argv + 1] = "--editor-instance"
    argv[#argv + 1] = tostring(instance)
  end
  argv[#argv + 1] = "status"
  local _, out = seam.capture({ argv = argv })
  local parsed, json_err = M.parse_json(out)
  if not parsed then return nil, json_err end
  if parsed.ok == false and parsed.error ~= nil then
    return nil, describe_cli_error(parsed)
  end
  return parsed
end

function M.summary(s)
  if type(s) ~= "table" or not s.running then return "没有运行中的编辑器实例" end
  if s.ready and s.role == "editor" and s.map_name and s.map_name ~= "" then
    return "地图已打开：" .. s.map_name .. "（" .. tostring(s.editor_mode)
      .. "，map_id=" .. tostring(s.map_id) .. "）"
  end
  return "编辑器在运行但未进图：role=" .. tostring(s.role)
    .. " lifecycle=" .. tostring(s.lifecycle)
    .. " mode=" .. tostring(s.editor_mode) .. " ready=" .. tostring(s.ready)
end

local function is_open(s)
  return type(s) == "table" and s.ready and s.role == "editor"
    and s.map_name ~= nil and s.map_name ~= ""
end

function M.open(target, wait, instance)
  local exe, err = editor_cli()
  if not exe then io.stderr:write("editor: " .. err .. "\n"); return 1 end
  local current, current_err = M.status(instance)
  if not current then
    io.stderr:write("editor: 无法确认编辑器状态：" .. tostring(current_err) .. "\n")
    return 1
  end
  if is_open(current) then
    print("无需启动，" .. M.summary(current))
    return 0
  end
  if not target then
    local map = M.default_map()
    if not map then
      io.stderr:write("editor: 无法从 map_ledger 确定地图，请用 --map <id|目录>\n")
      return 1
    end
    target = map.id or map.dir
  end
  local argv = { exe, "--json", "start", "--map", target,
    "--wait-timeout", tostring(wait or 120), "--keep-on-timeout" }
  local _, out = seam.capture({ argv = argv })
  local result, json_err = M.parse_json(out)
  if not result then
    io.stderr:write("editor: start 没返回可用结果：" .. tostring(json_err) .. "\n")
    return 1
  end
  if result.error then
    io.stderr:write("editor: start 失败 " .. tostring(result.error.code) .. "："
      .. tostring(result.error.message) .. "\n")
    return 1
  end
  local after, after_err = M.status(instance)
  if not after then
    io.stderr:write("editor: 启动后无法确认编辑器状态：" .. tostring(after_err) .. "\n")
    return 1
  end
  print(M.summary(after))
  if is_open(after) then return 0 end
  io.stderr:write("editor: start 已提交但地图未就绪；用 editor status 查看后重试 open。\n")
  return 1
end

function M.stop(target)
  local exe, err = editor_cli()
  if not exe then io.stderr:write("editor: " .. err .. "\n"); return 1 end
  if not target then io.stderr:write("editor: stop 需要 pid 或 http port\n" .. M.usage()); return 2 end
  local code, out = seam.spawn({ argv = { exe, "stop", target } })
  if code ~= 0 then io.stderr:write("editor: stop 失败（退出码 " .. tostring(code) .. "）："
    .. tostring(out) .. "\n"); return 1 end
  print("已停止：" .. target)
  return 0
end

local function resolve_code_workspace(override, repo_root)
  local ws
  if override ~= nil then
    ws = tostring(override):match("^%s*(.-)%s*$")
    if ws == "" then return nil, "--workspace 路径不能为空" end
    ws = seam.normalize(ws)
    if not seam.is_absolute(ws) then return nil, "--workspace 必须是绝对路径: " .. ws end
  else
    local root = seam.normalize(repo_root or seam.absolute(".") or ".")
    if not root:match("^%a:/$") and root ~= "/" then root = root:gsub("/+$", "") end
    local err
    ws, err = workspace.resolve({ config_path = root .. "/" .. workspace.CONFIG_FILE })
    if not ws then return nil, err end
    ws = seam.normalize(ws)
  end
  if not ws:match("^%a:/$") and ws ~= "/" then ws = ws:gsub("/+$", "") end
  local manifest = ws .. "/eggy.json"
  if not seam.exists(manifest) or seam.is_dir(manifest) then
    return nil, "宿主工作区缺少 eggy.json（或不是编辑器绑定的 Lua 工程）: " .. ws
  end
  return ws
end

local function run_code_command(subcommand, opts)
  opts = opts or {}
  local ws, ws_err = resolve_code_workspace(opts.workspace, opts.repo_root)
  if not ws then
    io.stderr:write("editor: " .. tostring(ws_err) .. "\n")
    return 2
  end
  local exe, err = editor_cli()
  if not exe then
    io.stderr:write("editor: " .. tostring(err) .. "\n")
    return 1
  end
  local code, out, err_out = seam.capture_split({
    argv = { exe, "--json", "code", subcommand, "--workspace", ws },
  })
  if out and out ~= "" then
    io.write(out)
    if not out:match("\n$") then io.write("\n") end
  end
  if err_out and err_out ~= "" then io.stderr:write(err_out) end
  return tonumber(code) or 1
end

function M.code_diff(opts) return run_code_command("diff", opts) end
function M.code_push(opts) return run_code_command("push", opts) end

function M.main(args, env)
  args = args or {}
  local action, target, wait, ws_override, instance = "open", nil, 120, nil, nil
  local i = 1
  while i <= #args do
    local a = args[i]
    if a == "--help" or a == "-h" then io.write(M.usage()); return 0
    elseif a == "open" or a == "status" or a == "stop"
      or a == "code-diff" or a == "code-push" then
      action = a
    elseif a == "--workspace" then
      i = i + 1
      if i > #args then io.stderr:write(M.usage()); return 2 end
      ws_override = args[i]
    elseif a == "--map" then
      i = i + 1
      if i > #args then io.stderr:write(M.usage()); return 2 end
      target = args[i]
    elseif a == "--editor-instance" then
      i = i + 1
      if i > #args or args[i] == "" then io.stderr:write(M.usage()); return 2 end
      instance = args[i]
    elseif a == "--wait" then
      i = i + 1
      if i > #args then io.stderr:write(M.usage()); return 2 end
      wait = tonumber(args[i])
      if not wait or wait <= 0 then io.stderr:write("editor: --wait 必须是正数\n"); return 2 end
    elseif action == "stop" and target == nil then target = a
    else
      io.stderr:write("editor: 未知参数 " .. a .. "\n" .. M.usage())
      return 2
    end
    i = i + 1
  end
  if action == "status" then
    local s, err = M.status(instance)
    if not s then io.stderr:write("editor: " .. err .. "\n"); return 1 end
    print(M.summary(s))
    return is_open(s) and 0 or 1
  elseif action == "stop" then
    return M.stop(target)
  elseif action == "code-diff" then
    return M.code_diff({ workspace = ws_override, repo_root = env and env.repo_root })
  elseif action == "code-push" then
    return M.code_push({ workspace = ws_override, repo_root = env and env.repo_root })
  end
  return M.open(target, wait, instance)
end

return M
