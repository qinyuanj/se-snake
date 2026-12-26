-- API 存根与 data/ 从编辑器宿主到仓库的安全回同步（含默认 dry-run 与删除授权保护）。
package.path = "./?.lua;./?/init.lua;" .. package.path

local seam = require("tools.seam")
local exit_code = seam.exit_code

local M = {
  ROOT_FILES = { "EggyAPI.lua" }, OPTIONAL_ROOT_FILES = { "EggyEditorAPI.lua" },
  DATA_DIR = "data", REPO_METADATA = { [".gitkeep"] = true },
}

function M.normalize_eol(text)
  return text:find("\0", 1, true) and text or (text:gsub("\r\n", "\n"):gsub("\r", "\n"))
end

function M.is_repo_metadata(rel)
  return M.REPO_METADATA[rel] == true
end

function M.stale_files(host_files, repo_files)
  local host, stale = {}, {}
  for _, f in ipairs(host_files) do
    if not M.is_repo_metadata(f) then host[f] = true end
  end
  for _, f in ipairs(repo_files) do
    if not M.is_repo_metadata(f) and not host[f] then stale[#stale + 1] = f end
  end
  table.sort(stale)
  return stale
end

function M.usage()
  return "用法: lua tools/cli.lua sync [--apply] [--allow-delete]\n回同步宿主 EggyAPI.lua 与 data/（默认 dry-run）。\n"
end

local function run_sync(opts)
  local ws, ws_err = seam.resolve_workspace()
  if not ws then
    io.stderr:write("sync: " .. tostring(ws_err) .. "\n")
    return exit_code.USAGE
  end
  if not seam.is_dir(ws) then error("sync: 编辑器宿主目录不存在（缺 " .. ws .. "）", 0) end
  local missing, order, contents = {}, {}, {}
  local function load_source(rel, optional)
    local body = seam.read_file(ws .. "/" .. rel)
    if body ~= nil then
      order[#order + 1], contents[rel] = rel, M.normalize_eol(body)
    elseif not optional then
      missing[#missing + 1] = rel
    end
  end
  for _, rel in ipairs(M.ROOT_FILES) do load_source(rel, false) end
  for _, rel in ipairs(M.OPTIONAL_ROOT_FILES) do load_source(rel, true) end
  local host_files = seam.list_files(ws .. "/" .. M.DATA_DIR)
  if host_files == nil then
    missing[#missing + 1] = M.DATA_DIR .. "/"
  else
    for _, f in ipairs(host_files) do
      if not M.is_repo_metadata(f) then load_source(M.DATA_DIR .. "/" .. f, false) end
    end
  end
  if #missing > 0 then error("sync: 宿主目录缺回同步源，整体未落盘（缺 " .. table.concat(missing, ", ") .. "）", 0) end
  local repo_files = seam.list_files(M.DATA_DIR)
  if repo_files == nil then error("sync: 仓库目录无法枚举 data/；sync 须在仓库根执行", 0) end
  local writes, deletes, unchanged = {}, {}, 0
  for _, rel in ipairs(order) do
    if seam.read_file(rel) == contents[rel] then unchanged = unchanged + 1 else writes[#writes + 1] = rel end
  end
  for _, rel in ipairs(M.stale_files(host_files, repo_files)) do
    deletes[#deletes + 1] = M.DATA_DIR .. "/" .. rel
  end
  if not opts.apply then
    for _, rel in ipairs(writes) do print("would write " .. rel) end
    for _, rel in ipairs(deletes) do print("would delete " .. rel) end
    print(string.format("sync dry-run ← %s: %d 待写入, %d 待删除, %d 未变", ws, #writes, #deletes, unchanged))
    if #deletes > 0 then print("删除项需要 --apply --allow-delete 才会执行") end
    print("未写入；使用 --apply 应用计划")
    return exit_code.OK
  end
  if #deletes > 0 and not opts.allow_delete then
    io.stderr:write("sync: 计划包含 " .. #deletes .. " 项删除；请复核后同时提供 --allow-delete，当前未写入任何文件\n")
    return exit_code.USAGE
  end
  for _, rel in ipairs(writes) do
    local ok, err = seam.write_file(rel, contents[rel])
    if not ok then error("sync: " .. tostring(err), 0) end
    print("write " .. rel)
  end
  for _, dst in ipairs(deletes) do
    if not seam.remove(dst) then error("sync: stale 文件删不掉: " .. dst, 0) end
    print("delete " .. dst)
  end
  print(string.format("sync ok ← %s: %d 写入, %d 删除, %d 未变", ws, #writes, #deletes, unchanged))
  return exit_code.OK
end

function M.main(args)
  local opts = { apply = false, allow_delete = false }
  for _, a in ipairs(args or {}) do
    if a == "--help" or a == "-h" then
      io.write(M.usage())
      return exit_code.OK
    elseif a == "--apply" or a == "--allow-delete" then
      opts[a == "--apply" and "apply" or "allow_delete"] = true
    else
      io.stderr:write("sync: 未知参数: " .. a .. "\n")
      return exit_code.USAGE
    end
  end
  return exit_code.protect(run_sync, opts)
end

if ... == "tools.sync" then return M end
os.exit(M.main(arg))
