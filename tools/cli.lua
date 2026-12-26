-- tools/cli.lua —— 仓库日常检查的唯一公开工具入口（保持 Lua 5.1 可解析语法）。
if _VERSION ~= "Lua 5.4" then
  io.stderr:write("tools/cli.lua 需要 Lua 5.4，当前是 " .. tostring(_VERSION)
    .. "；请用 lua tools/cli.lua --help 查看用法\n")
  os.exit(1)
end

local M = {}

M.commands = {
  { name = "test", mod = "tools.test",
    summary = "运行测试：test [fast|full] [--jobs N] [--engine auto|fast|busted] [--no-cache] [--compact]" },
  { name = "deploy", mod = "tools.deploy", summary = "预览或应用仓库三端到编辑器宿主的镜像部署" },
  { name = "sync", mod = "tools.sync", summary = "预览或应用 API 存根与 data/ 从编辑器宿主到仓库的回同步" },
  { name = "docs", mod = "tools.docs",
    summary = "同步并离线检索 SE 手册与 API 存根：docs sync / search / get / stub <类型[.成员]>" },
  { name = "editor", mod = "tools.editor",
    summary = "编辑器与地图操作：editor [open|status|stop|code-diff|code-push] [--map] [--workspace] [--editor-instance]" },
  { name = "smoke", mod = "tools.smoke",
    summary = "实机试玩门禁：smoke [--tier <quick|core|matrix|pointer>] [--no-restart] [--timeout <秒>]" },
  { name = "perf", mod = "tools.perf",
    summary = "实机性能采样与对照：perf sample / perf compare（支持 --editor-instance）" },
  { name = "screenshot", mod = "tools.screenshot",
    summary = "抓画面存 PNG（缺省后台 PrintWindow）；--info 只报显示路径与选中的窗口" },
  { name = "emmylua", mod = "tools.emmylua",
    summary = "EmmyLua 诊断门禁：emmylua [--update-baseline]（基线外诊断失败）" },
  { name = "git-hook-init", mod = "tools.git_hooks",
    summary = "安装本地 pre-commit（提交前运行 test fast --compact 与 emmylua；幂等不覆盖其他 hook）" },
  { name = "worktree-init", mod = "tools.git_hooks",
    summary = "把新 worktree 补齐到能跑 test full（安装 pre-commit；幂等）" },
}

-- 被 require（如测试读路由表）时只交出路由表，不执行入口流程。
if (...) == "tools.cli" then return M end

-- 由入口脚本推导仓库根（不读 MSYS PWD）；相对路径通过 lfs.currentdir() 绝对化。
local function repo_root()
  local script = (arg and arg[0] or "tools/cli.lua"):gsub("\\", "/")
  local dir = script:match("^(.*)/[^/]*$") or "."
  local root = (dir == ".") and ".." or (dir:match("^(.*)/[^/]*$") or ".")
  if root == "" then root = "/" end
  local is_abs = root:match("^%a:/") ~= nil or root:sub(1, 2) == "//" or root:sub(1, 1) == "/"
  if not is_abs then
    local cwd = require("lfs").currentdir()
    if cwd then
      cwd = cwd:gsub("\\", "/")
      root = (root == ".") and cwd or (cwd .. "/" .. root)
    end
  end
  return (root:gsub("\\", "/"))
end

local ROOT = repo_root()
package.path = ROOT .. "/?.lua;" .. ROOT .. "/?/init.lua;" .. package.path

local function usage()
  local lines = { "用法: lua tools/cli.lua <子命令> [args...]", "", "必须在 se-snake100 仓库根运行。子命令：" }
  for _, c in ipairs(M.commands) do
    lines[#lines + 1] = string.format("  %-15s %s", c.name, c.summary)
  end
  lines[#lines + 1] = [[

退出码：
  0 成功
  1 业务失败（含测试失败：busted 的任何非 0 退出码都收成 1）
  2 用法错误（未知子命令、模块加载失败、未知参数）
  3 外部工具不可用（busted / editor-cli / robocopy / curl / emmylua_check 缺失）

  lua tools/cli.lua <子命令> --help   子命令帮助]]
  return table.concat(lines, "\n") .. "\n"
end

local name = arg[1]
if name == nil or name == "--help" or name == "-h" then
  io.write(usage())
  os.exit(0)
end

local entry
for _, c in ipairs(M.commands) do
  if c.name == name then entry = c end
end
if not entry then
  io.stderr:write("未知子命令: " .. name .. "\n\n" .. usage())
  os.exit(2)
end

local ok, mod = pcall(require, entry.mod)
if not ok or type(mod) ~= "table" or type(mod.main) ~= "function" then
  io.stderr:write("子命令加载失败: " .. name .. " (" .. entry.mod .. ")\n"
    .. (tostring(mod):match("^[^\r\n]*") or "") .. "\n")
  os.exit(2)
end

local rest = {}
for i = 2, #arg do rest[#rest + 1] = arg[i] end
local code = mod.main(rest, { repo_root = ROOT, command = name })
os.exit(type(code) == "number" and code or 0)
