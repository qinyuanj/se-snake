local seam = require("tools.seam")

local M = {}

M.CONFIG_FILE = ".eggy-workspace"

local function parse_config(body)
  if body == nil or body == "" then return nil end
  body = seam.strip_utf8_bom(body)
  for line in (body .. "\n"):gmatch("(.-)\n") do
    local trimmed = line:gsub("^%s+", ""):gsub("%s+$", "")
    if trimmed ~= "" and trimmed:sub(1, 1) ~= "#" then
      return trimmed
    end
  end
  return nil
end

function M.resolve(deps)
  deps = deps or {}
  local get_env = deps.env or seam.windows_env
  local read_file = deps.read_file or seam.read_file
  local config_path = deps.config_path or M.CONFIG_FILE

  local override = get_env("EGGY_WORKSPACE")
  if override ~= nil and override ~= "" then
    override = seam.normalize(override)
    if not seam.is_absolute(override) then
      return nil, "EGGY_WORKSPACE 必须是绝对路径: " .. tostring(override)
    end
    return override
  end

  local configured = parse_config(read_file(config_path))
  if configured ~= nil and configured ~= "" then
    configured = seam.normalize(configured)
    if not seam.is_absolute(configured) then
      return nil, config_path .. " 必须是绝对路径: " .. tostring(configured)
    end
    return configured
  end

  return nil, "必须显式设置 EGGY_WORKSPACE 或在仓库根配置 " .. config_path .. " 为当前地图 LuaSource 工程的绝对路径"
end

return M
