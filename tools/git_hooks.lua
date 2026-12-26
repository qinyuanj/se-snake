-- 安装本地 pre-commit 与 worktree-init 初始化；Git 自行解析 hooksPath，兼容普通检出与 worktree。
local seam = require("tools.seam")
local exit_code = seam.exit_code

local M = {}

M.MANAGED_HEADER = "# 由 lua tools/cli.lua git-hook-init 安装"

M.HOOK_BODY = table.concat({
  "#!/bin/sh",
  M.MANAGED_HEADER .. "；不同内容的既有 hook 不会被覆盖。",
  "repo_root=$(git rev-parse --show-toplevel) || exit 1",
  'cd "$repo_root" || exit 1',
  "lua tools/cli.lua test fast --compact || exit $?",
  "exec lua tools/cli.lua emmylua",
  "",
}, "\n")

local USAGE_TEXT = {
  ["worktree-init"] = [[用法: lua tools/cli.lua worktree-init [--root <检出根>]
  把 worktree 补齐到能跑 lua tools/cli.lua test full；重复执行只跳过已有条目。
  --root  目标检出根，默认当前目录；安装/升级 pre-commit，已有其他 hook 时拒绝覆盖。
  不为质量工具做准备；质量工具由 dsh-uml-viewer 插件自带。
]],
  ["git-hook-init"] = [[用法: lua tools/cli.lua git-hook-init [--root <检出根>]
  安装本地 pre-commit，提交前依次运行 lua tools/cli.lua test fast --compact 与 lua tools/cli.lua emmylua。
  --root  目标检出根，默认当前仓库；重复执行幂等，自家旧版 hook 自动升级，不覆盖其他 hook。
]],
}

local LABELS = { unchanged = "跳过 pre-commit（已安装）: ", updated = "升级 pre-commit: ", installed = "安装 pre-commit: " }

function M.usage(cmd)
  return USAGE_TEXT[cmd] or USAGE_TEXT["git-hook-init"]
end

function M.hook_path(root)
  local git = seam.which("git")
  if not git then return nil, "PATH 上找不到 git", exit_code.UNAVAILABLE end
  local code, output = seam.capture({
    argv = { git, "rev-parse", "--path-format=absolute", "--git-path", "hooks/pre-commit" },
    cwd = root,
  })
  local trimmed = tostring(output or ""):match("^%s*(.-)%s*$")
  if code ~= 0 then return nil, "git rev-parse 解析 pre-commit 路径失败: " .. trimmed, 1 end
  if trimmed == "" then return nil, "git rev-parse 返回了空 pre-commit 路径", 1 end
  return seam.normalize(trimmed)
end

local function is_managed(body)
  for line in tostring(body or ""):gmatch("[^\r\n]+") do
    if line:sub(1, #M.MANAGED_HEADER) == M.MANAGED_HEADER then return true end
  end
  return false
end

function M.install(root)
  local path, err, code = M.hook_path(root)
  if not path then return nil, err, code end
  local existing = seam.read_file(path)
  if existing ~= nil then
    if existing == M.HOOK_BODY then return path, "unchanged", 0 end
    if not is_managed(existing) then return nil, "已有不同的 pre-commit，拒绝覆盖: " .. path, 1 end
  end
  local ok, werr = seam.write_file(path, M.HOOK_BODY)
  if not ok then return nil, (existing and "升级" or "安装") .. " pre-commit 失败: " .. tostring(werr), 1 end
  return path, existing and "updated" or "installed", 0
end

function M.main(args, env)
  args, env = args or {}, env or {}
  local cmd = (env.command == "worktree-init") and "worktree-init" or "git-hook-init"
  local root, i = nil, 1
  while i <= #args do
    local a = args[i]
    if a == "--help" or a == "-h" then
      io.stdout:write(M.usage(cmd))
      return 0
    elseif a == "--root" and args[i + 1] then
      root, i = args[i + 1], i + 2
    else
      io.stderr:write(cmd .. ": 无法识别的参数: " .. tostring(a) .. "\n" .. M.usage(cmd))
      return 2
    end
  end
  local absolute, err = seam.absolute(root or ((cmd == "worktree-init") and "." or (env.repo_root or ".")))
  if not absolute then
    io.stderr:write(cmd .. ": 检出根无效: " .. tostring(err) .. "\n")
    return 1
  end
  local path, result, code = M.install(absolute)
  if not path then
    io.stderr:write(cmd .. ": " .. tostring(result) .. "\n")
    return code or 1
  end
  io.stdout:write((LABELS[result] or LABELS.installed) .. path .. "\n")
  return 0
end

return M
