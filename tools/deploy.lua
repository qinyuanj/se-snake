package.path = "./?.lua;./?/init.lua;" .. package.path

local core = require("tools.deploy_core")
local exit_code = require("tools.exit_code")

local M = {}

function M.usage()
  return table.concat({
    "用法: lua tools/cli.lua deploy [--clean] [--apply] [--allow-delete] [--dev]",
    "",
    "把仓库 client/common/server 三端根下的 .lua 文件与目录精确同步到编辑器宿主目录（自动排除非 .lua 文件）。",
    "默认只显示新增、修改、删除与未变计划，不写宿主，也不连接编辑器。",
    "--apply 按计划先删后写，写完逐字节复核宿主与仓库一致，再做编辑器收尾；",
    "计划含删除时必须同时给 --allow-delete，否则预检失败且零写入。",
    "编辑器地图中本地已删除的三端文件也受 --allow-delete 保护。",
    "宿主路径按 EGGY_WORKSPACE 环境变量 > 仓库根 .eggy-workspace 解析，必须为绝对路径，没有隐式默认宿主。",
    "editor-cli 缺失、宿主未绑定或地图未打开时跳过编辑器收尾，并输出 editor_verified=false reason=<原因>。",
    "",
    "选项：",
    "  --apply          应用计划；缺省仅 dry-run。",
    "  --allow-delete   授权删除计划中的宿主文件及编辑器地图中的三端残留；同时清理过大或过旧的宿主 log.txt。",
    "  --clean          只清理仓库拥有的宿主三端条目，不复制、不做编辑器收尾；同样受上述两项保护。",
    "  --dev            开发期部署：仅宿主副本的 DevConfig.GM_ENABLED 注入 true，工作树保持生产态 false。",
    "  --help, -h       显示帮助。",
    "",
  }, "\n") .. "\n"
end

local function brief(paths)
  local head = {}
  for i = 1, math.min(#paths, 8) do head[i] = paths[i] end
  if #paths > #head then head[#head + 1] = "…" end
  return table.concat(head, ", ")
end

local function report(plan, say)
  local changes = plan.changes
  for _, item in ipairs({
    { key = "add", label = "新增" },
    { key = "change", label = "修改" },
    { key = "delete", label = "删除" },
  }) do
    local paths = changes[item.key]
    if #paths > 0 then say(item.label .. " " .. #paths .. " 项: " .. brief(paths)) end
  end
  say(string.format("%s → %s: %d 新增, %d 修改, %d 删除, %d 未变",
    plan.clean and "deploy --clean" or "deploy", plan.ws,
    #changes.add, #changes.change, #changes.delete, changes.unchanged))
end

function M.run(opts, ctx, out)
  local plan, plan_err = core.plan(ctx, { clean = opts.clean, dev = opts.dev })
  if not plan then
    out.err("deploy: " .. tostring(plan_err))
    return exit_code.FAILURE
  end
  report(plan, out.print)
  if not opts.apply then
    if #plan.changes.delete > 0 then out.print("删除项需要 --apply --allow-delete 才会执行") end
    out.print("deploy dry-run：未写入；使用 --apply 应用计划")
    return exit_code.OK
  end

  local res = core.apply(plan, ctx, { allow_delete = opts.allow_delete })
  for _, line in ipairs(res.lines or {}) do out.print(line) end
  if res.status ~= "ok" then
    out.err("deploy: " .. tostring(res.error))
    return res.status == "refused" and exit_code.USAGE or exit_code.FAILURE
  end
  if not plan.clean then
    if res.editor_verified then
      out.print("editor_verified=true")
    else
      out.print("editor_verified=false reason=" .. tostring(res.editor_reason))
    end
  end
  return exit_code.OK
end

local STDIO = {
  print = print,
  err = function(line) io.stderr:write(line .. "\n") end,
}

local function run_deploy(opts)
  local seam = require("tools.seam")
  local workspace = require("tools.eggy_workspace")
  local root = assert(seam.absolute("."))
  local ws, ws_err = workspace.resolve({ config_path = root .. "/" .. workspace.CONFIG_FILE })
  if not ws then
    STDIO.err("deploy: " .. tostring(ws_err))
    return exit_code.USAGE
  end
  local ctx = {
    root = root,
    ws = ws,
    fs = core.default_fs(),
    finalize = require("tools.editor_finalize"),
    clock = os.time,
  }
  return M.run(opts, ctx, STDIO)
end

function M.main(args)
  local opts = { apply = false, allow_delete = false, clean = false, dev = false }
  for _, arg in ipairs(args or {}) do
    if arg == "--help" or arg == "-h" then
      io.write(M.usage())
      return exit_code.OK
    elseif arg == "--apply" then
      opts.apply = true
    elseif arg == "--allow-delete" then
      opts.allow_delete = true
    elseif arg == "--clean" then
      opts.clean = true
    elseif arg == "--dev" then
      opts.dev = true
    else
      io.stderr:write("deploy: 未知参数: " .. arg .. "\n")
      return exit_code.USAGE
    end
  end
  return exit_code.protect(run_deploy, opts)
end

if ... == "tools.deploy" then return M end
os.exit(M.main(arg))
