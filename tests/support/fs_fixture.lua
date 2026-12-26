-- 离线文件系统夹具：提供跨平台路径规范化、临时目录创建与递归清理。
local lfs = require("lfs")

local M, BACKSLASH = {}, string.char(92)

local function normalize(path)
  if path == nil then return nil end
  return (tostring(path):gsub(BACKSLASH, "/"))
end

function M.exists(path) return path ~= nil and lfs.attributes(tostring(path)) ~= nil end

function M.repo_root()
  if M._root then return M._root end
  local dir = normalize(lfs.currentdir())
  while dir and dir ~= "" do
    if M.exists(dir .. "/.busted") and M.exists(dir .. "/AGENTS.md") then
      M._root = dir
      return dir
    end
    local parent = dir:match("^(.*)/[^/]+$")
    if not parent or parent == dir then break end
    dir = parent
  end
  M._root = normalize(lfs.currentdir())
  return M._root
end

function M.slurp(path)
  local file = io.open(path, "rb")
  if not file then return nil end
  local body = file:read("a")
  file:close()
  return body
end

function M.mkdirp(path)
  path = normalize(path)
  if path == "" or lfs.attributes(path, "mode") == "directory" or path:match("^%a:/?$") then return end
  local parent = path:match("^(.*)/[^/]*$")
  if parent and parent ~= "" and parent ~= path then M.mkdirp(parent) end
  lfs.mkdir(path)
end

function M.write_file(path, body)
  path = normalize(path)
  local dir = path:match("^(.*)/[^/]*$")
  if dir then M.mkdirp(dir) end
  local file = assert(io.open(path, "wb"), path .. " 建不出来")
  file:write(body)
  file:close()
end

local function rmrf(path)
  local mode = lfs.symlinkattributes(path, "mode")
  if mode == nil then return end
  if mode ~= "directory" then return os.remove(path) end
  local names, ok, iter, state, ctrl = {}, pcall(lfs.dir, path)
  if ok then
    for name in iter, state, ctrl do
      if name ~= "." and name ~= ".." then names[#names + 1] = name end
    end
  end
  for _, name in ipairs(names) do rmrf(path .. "/" .. name) end
  lfs.rmdir(path)
end

function M.rmrf(path)
  if path ~= nil then rmrf(normalize(path)) end
end

return M
