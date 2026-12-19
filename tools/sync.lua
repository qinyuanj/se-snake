package.path = "./?.lua;./?/init.lua;" .. package.path

local workspace = require("tools.eggy_workspace")
local plan = require("tools.sync_plan")
local seam = require("tools.seam")
local exit_code = require("tools.exit_code")

local M = {}

local function fail(msg)
  error("sync: " .. msg, 0)
end

function M.usage()
  return table.concat({
    "用法: lua tools/cli.lua sync [--apply] [--allow-delete]",
    "",
    "把宿主的 " .. table.concat(plan.ROOT_FILES, " / ") .. "（及可选的 " .. table.concat(plan.OPTIONAL_ROOT_FILES, " / ") .. "）与 data/ 回同步进仓库。",
    "默认只显示计划；--apply 才写入，存在删除时必须同时给 --allow-delete，否则预检失败且零写入。",
    "文本 CRLF/CR 归一为 LF，二进制保持不变；内容未变的文件不重写。",
    "data/.gitkeep 是仓库元数据，不参与比较或删除。",
    "eggy.json 与三端 packages/ 不回灌；全部源读成功后才可能落盘。",
    "宿主路径按 EGGY_WORKSPACE 环境变量 > 仓库根 .eggy-workspace 解析，必须为绝对路径，没有隐式默认宿主。",
    "",
  }, "\n") .. "\n"
end

local function read_sources(ws)
  local missing = {}
  local write_order, contents = {}, {}
  local function take(rel, path)
    local body = seam.read_file(path)
    if body == nil then
      missing[#missing + 1] = rel
    else
      write_order[#write_order + 1] = rel
      contents[rel] = plan.normalize_eol(body)
    end
  end
  for _, rel in ipairs(plan.ROOT_FILES) do take(rel, ws .. "/" .. rel) end
  for _, rel in ipairs(plan.OPTIONAL_ROOT_FILES or {}) do
    local body = seam.read_file(ws .. "/" .. rel)
    if body ~= nil then
      write_order[#write_order + 1] = rel
      contents[rel] = plan.normalize_eol(body)
    end
  end
  local host_files = seam.list_files(ws .. "/" .. plan.DATA_DIR)
  if host_files == nil then
    missing[#missing + 1] = plan.DATA_DIR .. "/"
    host_files = {}
  end
  local data_files = {}
  for _, file in ipairs(host_files) do
    if not plan.is_repo_metadata(file) then
      data_files[#data_files + 1] = file
      take(plan.DATA_DIR .. "/" .. file, ws .. "/" .. plan.DATA_DIR .. "/" .. file)
    end
  end
  if #missing > 0 then
    fail("宿主目录缺回同步源，整体未落盘（缺 " .. table.concat(missing, ", ") .. "）")
  end
  return write_order, contents, data_files
end

local function run_sync(opts)
  local ws, ws_err = workspace.resolve()
  if not ws then
    io.stderr:write("sync: " .. tostring(ws_err) .. "\n")
    return exit_code.USAGE
  end
  if not seam.is_dir(ws) then fail("编辑器宿主目录不存在（缺 " .. ws .. "）") end

  local write_order, contents, data_files = read_sources(ws)
  local repo_files = seam.list_files(plan.DATA_DIR)
  if repo_files == nil then fail("仓库目录无法枚举 data/；sync 须在仓库根执行") end

  local writes, deletes, unchanged = {}, {}, 0
  for _, rel in ipairs(write_order) do
    if seam.read_file(rel) == contents[rel] then
      unchanged = unchanged + 1
    else
      writes[#writes + 1] = rel
    end
  end
  for _, rel in ipairs(plan.stale_files(data_files, repo_files)) do
    deletes[#deletes + 1] = plan.DATA_DIR .. "/" .. rel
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
    io.stderr:write("sync: 计划包含 " .. #deletes
      .. " 项删除；请复核后同时提供 --allow-delete，当前未写入任何文件\n")
    return exit_code.USAGE
  end

  for _, rel in ipairs(writes) do
    local ok, err = seam.write_file(rel, contents[rel])
    if not ok then fail(err) end
    print("write " .. rel)
  end
  for _, dst in ipairs(deletes) do
    if not seam.remove(dst) then fail("stale 文件删不掉: " .. dst) end
    print("delete " .. dst)
  end
  print(string.format("sync ok ← %s: %d 写入, %d 删除, %d 未变", ws, #writes, #deletes, unchanged))
  return exit_code.OK
end

function M.main(args)
  local opts = { apply = false, allow_delete = false }
  for _, arg in ipairs(args or {}) do
    if arg == "--help" or arg == "-h" then
      io.write(M.usage())
      return exit_code.OK
    elseif arg == "--apply" then
      opts.apply = true
    elseif arg == "--allow-delete" then
      opts.allow_delete = true
    else
      io.stderr:write("sync: 未知参数: " .. arg .. "\n")
      return exit_code.USAGE
    end
  end
  return exit_code.protect(run_sync, opts)
end

if ... == "tools.sync" then return M end
os.exit(M.main(arg))
