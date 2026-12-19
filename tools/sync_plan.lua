local M = {}

M.ROOT_FILES = { "EggyAPI.lua" }
M.OPTIONAL_ROOT_FILES = { "EggyEditorAPI.lua" }
M.DATA_DIR = "data"
M.REPO_METADATA = { [".gitkeep"] = true }

function M.normalize_eol(text)
  if text:find("\0", 1, true) then return text end
  return (text:gsub("\r\n", "\n"):gsub("\r", "\n"))
end

function M.is_repo_metadata(rel)
  return M.REPO_METADATA[rel] == true
end

function M.stale_files(host_files, repo_files)
  local host = {}
  for _, file in ipairs(host_files) do
    if not M.is_repo_metadata(file) then host[file] = true end
  end
  local stale = {}
  for _, file in ipairs(repo_files) do
    if not M.is_repo_metadata(file) and not host[file] then stale[#stale + 1] = file end
  end
  table.sort(stale)
  return stale
end

return M
