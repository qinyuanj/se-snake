local lfs = require("lfs")

local M = {}

local BACKSLASH = string.char(92)

function M.normalize(path)
  if path == nil then return nil end
  return (tostring(path):gsub(BACKSLASH, "/"))
end

function M.exists(path)
  if path == nil then return false end
  return lfs.attributes(tostring(path)) ~= nil
end

local function is_dir(path)
  return lfs.attributes(tostring(path), "mode") == "directory"
end

function M.repo_root()
  if M._root then return M._root end
  local dir = M.normalize(lfs.currentdir())
  while dir and dir ~= "" do
    if M.exists(dir .. "/.busted") and M.exists(dir .. "/AGENTS.md") then
      M._root = dir
      return dir
    end
    local parent = dir:match("^(.*)/[^/]+$")
    if not parent or parent == dir then break end
    dir = parent
  end
  M._root = M.normalize(lfs.currentdir())
  return M._root
end

function M.slurp(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local body = f:read("a")
  f:close()
  return body
end

function M.mkdirp(path)
  path = M.normalize(path)
  if path == "" or is_dir(path) then return end
  if path:match("^%a:/?$") then return end
  local parent = path:match("^(.*)/[^/]*$")
  if parent and parent ~= "" and parent ~= path then M.mkdirp(parent) end
  lfs.mkdir(path)
end

function M.write_file(path, body)
  path = M.normalize(path)
  local dir = path:match("^(.*)/[^/]*$")
  if dir then M.mkdirp(dir) end
  local f = assert(io.open(path, "wb"), path .. " 建不出来")
  f:write(body)
  f:close()
end

local function rmrf(path)
  local mode = lfs.symlinkattributes(path, "mode")
  if mode == nil then return end
  if mode == "directory" then
    local names = {}
    local ok, iter, state, ctrl = pcall(lfs.dir, path)
    if ok then
      for name in iter, state, ctrl do
        if name ~= "." and name ~= ".." then names[#names + 1] = name end
      end
    end
    for _, name in ipairs(names) do rmrf(path .. "/" .. name) end
    lfs.rmdir(path)
  else
    os.remove(path)
  end
end

function M.rmrf(path)
  if path == nil then return end
  rmrf(M.normalize(path))
end

return M
