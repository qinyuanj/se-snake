local M = {}

M.REALMS = { "client", "common", "server" }
M.DEV_CONFIG_REL = "common/arena_rules/dev_config.lua"
M.GM_ENABLED_FALSE = "GM_ENABLED = false"
M.GM_ENABLED_TRUE = "GM_ENABLED = true"

local LOG_NAME = "log.txt"
local LOG_MAX_BYTES = 512 * 1024
local LOG_MAX_AGE_SEC = 4 * 3600

local function is_lua(name)
  if type(name) ~= "string" then return false end
  local base = name:match("([^/\\]+)$") or name
  return #base > 4 and base:lower():sub(-4) == ".lua"
end

local function filter_lua(files)
  local out = {}
  for _, file in ipairs(files or {}) do
    if is_lua(file) then out[#out + 1] = file end
  end
  return out
end

local function fail(msg)
  error(msg, 0)
end

local function brief(paths)
  local head = {}
  for i = 1, math.min(#paths, 8) do head[i] = paths[i] end
  if #paths > #head then head[#head + 1] = "…" end
  return table.concat(head, ", ")
end

local function set_of(list)
  local set = {}
  for _, item in ipairs(list) do set[item] = true end
  return set
end

local function owned(entry)
  return entry.dir == true or is_lua(entry.name)
end

local function collect(fs, root, ws)
  local targets, stale = {}, {}
  for _, realm in ipairs(M.REALMS) do
    local names = {}
    for _, child in ipairs(fs.list_entries(root .. "/" .. realm)) do
      if owned(child) then
        local rel = realm .. "/" .. child.name
        names[child.name] = true
        targets[#targets + 1] = {
          rel = rel,
          dir = child.dir == true,
          src = root .. "/" .. rel,
          dst = ws .. "/" .. rel,
        }
      end
    end
    for _, child in ipairs(fs.list_entries(ws .. "/" .. realm)) do
      if not names[child.name] then
        local rel = realm .. "/" .. child.name
        stale[#stale + 1] = { rel = rel, dir = child.dir == true, dst = ws .. "/" .. rel }
      end
    end
  end
  return targets, stale
end

local function new_plan(root, ws, clean)
  return {
    root = root,
    ws = ws,
    clean = clean,
    changes = { add = {}, change = {}, delete = {}, unchanged = 0 },
    deletes = {},
    writes = {},
    ensure_dirs = {},
    empty_dir_roots = {},
  }
end

local function plan_delete(p, display, path, dir)
  p.deletes[#p.deletes + 1] = { rel = display, path = path, dir = dir == true }
  p.changes.delete[#p.changes.delete + 1] = display
end

local function plan_write(p, kind, rel, src, dst, body)
  p.writes[#p.writes + 1] = { rel = rel, src = src, dst = dst, body = body }
  p.changes[kind][#p.changes[kind] + 1] = rel
end

local function plan_ensure_dir(p, rel, dst)
  p.ensure_dirs[#p.ensure_dirs + 1] = dst
  p.changes.add[#p.changes.add + 1] = rel .. "/"
end

local function expected_body(p, fs, rel, src)
  if p.dev and rel == M.DEV_CONFIG_REL then
    return p.dev_body, p.dev_body
  end
  return fs.read_file(src), nil
end

local function same_bytes(p, fs, src, dst, rel)
  local src_body, override_body = expected_body(p, fs, rel, src)
  local dst_body = fs.read_file(dst)
  if src_body == nil or dst_body == nil then fail("无法比较文件: " .. rel) end
  return src_body == dst_body, override_body
end

local function compare_file(p, fs, rel, src, dst)
  local matched, override_body = same_bytes(p, fs, src, dst, rel)
  if matched then
    p.changes.unchanged = p.changes.unchanged + 1
  else
    plan_write(p, "change", rel, src, dst, override_body)
  end
end

local function compare_dir_target(p, fs, t, dst_scheduled_for_delete)
  local raw = fs.list_files(t.src)
  if not raw then fail("源目录读不出来: " .. t.src) end
  local src_files = filter_lua(raw)
  local dst_exists = not dst_scheduled_for_delete and fs.exists(t.dst)
  local dst_dir = dst_exists and fs.is_dir(t.dst)
  if dst_exists and not dst_dir then plan_delete(p, t.rel, t.dst, false) end
  if not dst_dir then
    if #src_files == 0 then plan_ensure_dir(p, t.rel, t.dst) end
    for _, file in ipairs(src_files) do
      local rel = t.rel .. "/" .. file
      local override_body = p.dev and rel == M.DEV_CONFIG_REL and p.dev_body or nil
      plan_write(p, "add", rel, t.src .. "/" .. file, t.dst .. "/" .. file, override_body)
    end
    return
  end

  local dst_files = fs.list_files(t.dst)
  if not dst_files then fail("宿主目录读不出来: " .. t.dst) end
  local in_src, in_dst = set_of(src_files), set_of(dst_files)
  for _, file in ipairs(src_files) do
    local rel, src, dst = t.rel .. "/" .. file, t.src .. "/" .. file, t.dst .. "/" .. file
    if in_dst[file] then
      compare_file(p, fs, rel, src, dst)
    else
      local override_body = p.dev and rel == M.DEV_CONFIG_REL and p.dev_body or nil
      plan_write(p, "add", rel, src, dst, override_body)
    end
  end
  local pruned = false
  for _, file in ipairs(dst_files) do
    if not in_src[file] then
      plan_delete(p, t.rel .. "/" .. file, t.dst .. "/" .. file, false)
      pruned = true
    end
  end
  if pruned then p.empty_dir_roots[#p.empty_dir_roots + 1] = { src = t.src, dst = t.dst } end
end

local function compare_file_target(p, fs, t, dst_scheduled_for_delete)
  local dst_exists = not dst_scheduled_for_delete and fs.exists(t.dst)
  if dst_exists and fs.is_dir(t.dst) then
    plan_delete(p, t.rel .. "/", t.dst, true)
    local override_body = p.dev and t.rel == M.DEV_CONFIG_REL and p.dev_body or nil
    plan_write(p, "add", t.rel, t.src, t.dst, override_body)
  elseif not dst_exists then
    local override_body = p.dev and t.rel == M.DEV_CONFIG_REL and p.dev_body or nil
    plan_write(p, "add", t.rel, t.src, t.dst, override_body)
  else
    compare_file(p, fs, t.rel, t.src, t.dst)
  end
end

-- 开发期部署：仅改写宿主副本中的构建开关，工作树保持生产态 false。
local function dev_config_body(fs, root, dev)
  local path = root .. "/" .. M.DEV_CONFIG_REL
  local body = fs.read_file(path)
  if body == nil then fail("读不出开发期配置: " .. M.DEV_CONFIG_REL) end
  if dev then
    local patched, count = body:gsub(M.GM_ENABLED_FALSE, M.GM_ENABLED_TRUE, 1)
    if count ~= 1 then fail("宿主配置缺少唯一的 GM_ENABLED = false 行") end
    return patched
  end
  return body
end

local function build(ctx, clean, dev)
  local fs, root, ws = ctx.fs, ctx.root, ctx.ws
  for _, realm in ipairs(M.REALMS) do
    local path = root .. "/" .. realm
    if not fs.is_dir(path) then fail("本仓库缺部署根 " .. realm .. "（缺 " .. path .. "）") end
  end
  if not fs.is_dir(ws) then fail("编辑器宿主目录不存在（缺 " .. tostring(ws) .. "）") end

  local p = new_plan(root, ws, clean)
  p.dev = dev == true
  p.dev_body = (not clean and p.dev) and dev_config_body(fs, root, true) or nil
  local targets, stale = collect(fs, root, ws)
  if clean then
    for _, t in ipairs(targets) do
      if fs.exists(t.dst) then
        local dir = fs.is_dir(t.dst)
        plan_delete(p, t.rel .. (dir and "/" or ""), t.dst, dir)
      end
    end
  else
    local doomed = {}
    for _, s in ipairs(stale) do
      plan_delete(p, s.rel .. (s.dir and "/" or ""), s.dst, s.dir)
      doomed[s.dst:lower()] = true
    end
    for _, t in ipairs(targets) do
      if t.dir then
        compare_dir_target(p, fs, t, doomed[t.dst:lower()])
      else
        compare_file_target(p, fs, t, doomed[t.dst:lower()])
      end
    end
  end
  table.sort(p.changes.add)
  table.sort(p.changes.change)
  table.sort(p.changes.delete)
  return p
end

-- 只读规划：不改宿主、不改入参；失败返回 nil, err。
function M.plan(ctx, opts)
  opts = opts or {}
  local ok, res = pcall(build, ctx, opts.clean == true, opts.dev == true)
  if not ok then return nil, tostring(res) end
  return res
end

local function has_exact_dir(fs, parent, name)
  for _, entry in ipairs(fs.list_entries(parent)) do
    if entry.name == name and entry.dir then return true end
  end
  return false
end

local function prune_empty(fs, src, dst)
  for _, entry in ipairs(fs.list_entries(dst)) do
    if entry.dir then
      local sub_dst = dst .. "/" .. entry.name
      prune_empty(fs, src .. "/" .. entry.name, sub_dst)
      if #fs.list_entries(sub_dst) == 0 and not has_exact_dir(fs, src, entry.name) then
        fs.rmdir(sub_dst)
      end
    end
  end
end

local function remove_checked(fs, item)
  local ok, err = fs.remove(item.path)
  if not ok or fs.exists(item.path) then
    fail("删除失败: " .. item.rel .. "（" .. item.path .. "）" .. (err and ("：" .. tostring(err)) or ""))
  end
end

local function verify_after(ctx, dev)
  local after, err = M.plan(ctx, { clean = false, dev = dev == true })
  if not after then fail("部署后校验失败：" .. tostring(err)) end
  local c = after.changes
  if #c.add > 0 or #c.change > 0 or #c.delete > 0 then
    local notes = { string.format("部署后校验失败：宿主仍与仓库不一致（%d 新增, %d 修改, %d 删除）",
      #c.add, #c.change, #c.delete) }
    if #c.add > 0 then notes[#notes + 1] = " 缺: " .. brief(c.add) end
    if #c.change > 0 then notes[#notes + 1] = " 内容不符: " .. brief(c.change) end
    if #c.delete > 0 then notes[#notes + 1] = " 多出: " .. brief(c.delete) end
    fail(table.concat(notes, "\n"))
  end
end

-- 按计划改动宿主：先删后写（Windows 大小写不敏感，A.lua → a.lua 若先写后删会误删新文件）。
local function mutate(p, ctx, lines)
  local fs = ctx.fs
  local label = p.clean and "清理宿主条目" or "删除宿主条目"
  for _, item in ipairs(p.deletes) do
    lines[#lines + 1] = label .. ": " .. item.rel
    remove_checked(fs, item)
  end
  if p.clean then return end

  for _, root in ipairs(p.empty_dir_roots) do prune_empty(fs, root.src, root.dst) end
  for _, dir in ipairs(p.ensure_dirs) do
    fs.ensure_dir(dir)
    if not fs.is_dir(dir) then fail("建不出宿主目录: " .. dir) end
  end
  for _, w in ipairs(p.writes) do
    local body = w.body
    if body == nil then
      local read_err
      body, read_err = fs.read_file(w.src)
      if body == nil then fail("读不出源文件: " .. w.rel .. "（" .. tostring(read_err) .. "）") end
    end
    local ok, write_err = fs.write_file(w.dst, body)
    if not ok then fail("写入失败: " .. w.rel .. "（" .. tostring(write_err) .. "）") end
  end
  if #p.writes > 0 then lines[#lines + 1] = "已写入 " .. #p.writes .. " 个文件" end
  verify_after(ctx, p.dev)
end

local REASON_LABEL = { size = "超过 512KB", age = "超过 4 小时未写入" }

local function inspect_log(ctx, path)
  local fs = ctx.fs
  local size = fs.size(path)
  if not size or size <= 0 then return { status = "skipped", reason = "missing_or_empty", size = 0 } end
  local reason
  if size > LOG_MAX_BYTES then
    reason = "size"
  else
    local mtime = fs.mtime(path)
    local now = ctx.clock and ctx.clock() or os.time()
    if mtime and (now - mtime) > LOG_MAX_AGE_SEC then reason = "age" end
  end
  if not reason then return { status = "skipped", reason = "below_threshold", size = size } end
  local ok, err = fs.remove(path)
  if not ok then return { status = "locked", reason = tostring(err or "文件被占用"), size = size } end
  return { status = "removed", reason = reason, size = size }
end

local function clean_host_log(ctx, lines)
  local ok, res = pcall(inspect_log, ctx, ctx.ws .. "/" .. LOG_NAME)
  if not ok then
    lines[#lines + 1] = "宿主日志清理跳过（内部异常：" .. tostring(res) .. "）"
    return { status = "error", reason = tostring(res) }
  end
  if res.status == "removed" then
    lines[#lines + 1] = string.format("宿主日志已清理（%s，%.1f KB）", REASON_LABEL[res.reason], res.size / 1024)
  elseif res.status == "locked" then
    lines[#lines + 1] = "宿主日志清理跳过（log.txt 可能被编辑器占用：" .. res.reason .. "）"
  end
  return res
end

local function append(lines, more)
  for _, line in ipairs(more or {}) do lines[#lines + 1] = line end
end

local function planned_realm_deletes(p)
  local realms, out, seen = set_of(M.REALMS), {}, {}
  for _, rel in ipairs(p.changes.delete or {}) do
    local path = tostring(rel):gsub("\\", "/"):gsub("/+$", "")
    local realm = path:match("^([^/]+)/")
    if realm and realms[realm] and not seen[path] then
      seen[path] = true
      out[#out + 1] = path
    end
  end
  return out
end

local function stop(status, lines, msg, extra)
  local res = extra or {}
  res.status = status
  res.exit_code = status == "refused" and 2 or 1
  res.lines = lines
  res.error = msg
  return res
end

local function editor_stop(res, lines, what, extra)
  local msg = res.message or res.reason or (what .. "失败")
  if res.status == "refused" then return stop("refused", lines, msg, extra) end
  return stop("failed", lines, msg, extra)
end

-- 执行计划。返回 { status = "ok"|"refused"|"failed", exit_code, lines, error, editor_verified, editor_reason, log_cleanup }。
function M.apply(p, ctx, opts)
  opts = opts or {}
  local allow_delete = opts.allow_delete == true
  local lines = {}
  local n_delete = #p.changes.delete
  if n_delete > 0 and not allow_delete then
    return stop("refused", lines, "计划包含 " .. n_delete
      .. " 项删除；请复核后同时提供 --allow-delete，当前未写入任何文件")
  end

  local editor_opts = {
    allow_delete = allow_delete,
    realms = M.REALMS,
    expected_owned = planned_realm_deletes(p),
  }
  if not p.clean then
    local pre = ctx.finalize.preflight(p.ws, editor_opts)
    if type(pre) ~= "table" then return stop("failed", lines, "编辑器预检返回值无效，未写入任何文件") end
    if pre.status == "refused" or pre.status == "failed" then return editor_stop(pre, lines, "编辑器预检") end
  end

  local ok, err = pcall(mutate, p, ctx, lines)
  if not ok then return stop("failed", lines, tostring(err)) end
  lines[#lines + 1] = (p.clean and "deploy --clean ok → " or "deploy ok → ") .. p.ws
  if p.clean then return { status = "ok", exit_code = 0, lines = lines } end

  local log_cleanup = allow_delete and clean_host_log(ctx, lines) or nil
  local fin = ctx.finalize.run(p.ws, editor_opts)
  if type(fin) ~= "table" then
    return stop("failed", lines, "编辑器收尾返回值无效", { log_cleanup = log_cleanup })
  end
  append(lines, fin.lines)
  if fin.status == "verified" or fin.status == "skipped" then
    return {
      status = "ok",
      exit_code = 0,
      lines = lines,
      editor_verified = fin.status == "verified",
      editor_reason = fin.status == "skipped" and fin.reason or nil,
      log_cleanup = log_cleanup,
    }
  end
  return editor_stop(fin, lines, "编辑器收尾", { log_cleanup = log_cleanup })
end

function M.default_fs()
  local seam = require("tools.seam")
  return {
    exists = seam.exists,
    is_dir = seam.is_dir,
    list_entries = seam.list_entries,
    list_files = seam.list_files,
    read_file = seam.read_file,
    write_file = function(path, body) return seam.write_file(path, body) end,
    remove = seam.remove,
    rmdir = seam.rmdir,
    ensure_dir = seam.ensure_dir,
    size = seam.size,
    mtime = seam.mtime,
  }
end

return M
