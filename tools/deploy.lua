-- 仓库三端（client/common/server）到编辑器宿主的镜像部署（含 dry-run、删除授权与编辑器收尾）。
package.path = "./?.lua;./?/init.lua;" .. package.path

local seam = require("tools.seam")
local exit_code = seam.exit_code

local M = {}

local REALMS, REALM_SET = { "client", "common", "server" }, { client = true, common = true, server = true }
local DEV_CONFIG_REL, LOG_MAX_BYTES, LOG_MAX_AGE_SEC = "common/arena_rules/dev_config.lua", 512 * 1024, 4 * 3600
local REASON_LABEL = { size = "超过 512KB", age = "超过 4 小时未写入" }
local FLAG_MAP = {
  ["--apply"] = "apply", ["--allow-delete"] = "allow_delete", ["--clean"] = "clean", ["--dev"] = "dev",
}

local function is_lua(name)
  local base = type(name) == "string" and (name:match("([^/\\]+)$") or name) or ""
  return #base > 4 and base:lower():sub(-4) == ".lua"
end

local function brief(paths)
  local head = {}
  for i = 1, math.min(#paths, 8) do head[i] = paths[i] end
  if #paths > #head then head[#head + 1] = "…" end
  return table.concat(head, ", ")
end

local function build_plan(ctx, clean, dev)
  local fs, root, ws = ctx.fs, ctx.root, ctx.ws
  if not fs.is_dir(ws) then error("编辑器宿主目录不存在（缺 " .. tostring(ws) .. "）", 0) end
  local ch = { add = {}, change = {}, delete = {}, unchanged = 0 }
  local p = { root = root, ws = ws, clean = clean, dev = dev == true, changes = ch,
    deletes = {}, writes = {}, ensure_dirs = {}, empty_dir_roots = {} }
  local function del(rel, path, dir)
    local d = rel .. (dir and "/" or "")
    p.deletes[#p.deletes + 1], ch.delete[#ch.delete + 1] = { rel = d, path = path, dir = dir == true }, d
  end
  if not clean and p.dev then
    local body = fs.read_file(root .. "/" .. DEV_CONFIG_REL)
    if body == nil then error("读不出开发期配置: " .. DEV_CONFIG_REL, 0) end
    local patched, n = body:gsub("GM_ENABLED = false", "GM_ENABLED = true", 1)
    if n ~= 1 then error("宿主配置缺少唯一的 GM_ENABLED = false 行", 0) end
    p.dev_body = patched
  end
  local function sync_file(rel, src, dst, exists)
    local ov = (p.dev and rel == DEV_CONFIG_REL) and p.dev_body or nil
    if exists then
      local sb, db = ov or fs.read_file(src), fs.read_file(dst)
      if sb == nil or db == nil then error("无法比较文件: " .. rel, 0) end
      if sb == db then
        ch.unchanged = ch.unchanged + 1
        return
      end
    end
    p.writes[#p.writes + 1] = { rel = rel, src = src, dst = dst, body = ov }
    table.insert(exists and ch.change or ch.add, rel)
  end
  for _, r in ipairs(REALMS) do
    local sr, dr, names, kept, doomed = root .. "/" .. r, ws .. "/" .. r, {}, {}, {}
    if not fs.is_dir(sr) then error("本仓库缺部署根 " .. r .. "（缺 " .. sr .. "）", 0) end
    for _, c in ipairs(fs.list_entries(sr)) do
      if c.dir or is_lua(c.name) then
        local dst = dr .. "/" .. c.name
        if clean and fs.exists(dst) then del(r .. "/" .. c.name, dst, fs.is_dir(dst))
        elseif not clean then names[c.name], kept[#kept + 1] = true, c end
      end
    end
    for _, c in ipairs(not clean and fs.list_entries(dr) or {}) do
      if not names[c.name] then
        local dst = dr .. "/" .. c.name
        del(r .. "/" .. c.name, dst, c.dir)
        doomed[dst:lower()] = true
      end
    end
    for _, c in ipairs(kept) do
      local rel, src, dst = r .. "/" .. c.name, sr .. "/" .. c.name, dr .. "/" .. c.name
      local exists = not doomed[dst:lower()] and fs.exists(dst)
      local dst_dir = exists and fs.is_dir(dst)
      if not c.dir then
        if dst_dir then del(rel, dst, true) end
        sync_file(rel, src, dst, exists and not dst_dir)
      else
        local raw = fs.list_files(src)
        if not raw then error("源目录读不出来: " .. src, 0) end
        local in_src, in_dst, del0 = {}, {}, #p.deletes
        for _, f in ipairs(raw) do
          if is_lua(f) then in_src[f] = true end
        end
        if exists and not dst_dir then del(rel, dst, false) end
        if not dst_dir and not next(in_src) then
          p.ensure_dirs[#p.ensure_dirs + 1], ch.add[#ch.add + 1] = dst, rel .. "/"
        end
        if dst_dir then
          local df = fs.list_files(dst)
          if not df then error("宿主目录读不出来: " .. dst, 0) end
          for _, f in ipairs(df) do
            in_dst[f] = true
            if not in_src[f] then del(rel .. "/" .. f, dst .. "/" .. f, false) end
          end
        end
        for _, f in ipairs(raw) do
          if in_src[f] then sync_file(rel .. "/" .. f, src .. "/" .. f, dst .. "/" .. f, in_dst[f] == true) end
        end
        if #p.deletes > del0 then p.empty_dir_roots[#p.empty_dir_roots + 1] = { src = src, dst = dst } end
      end
    end
  end
  for _, k in ipairs({ "add", "change", "delete" }) do table.sort(ch[k]) end
  return p
end

function M.plan(ctx, opts)
  local ok, res = pcall(build_plan, ctx, opts and opts.clean == true, opts and opts.dev == true)
  if not ok then return nil, tostring(res) end
  return res
end

-- 必须在源目录精确匹配大小写目录名：Windows 大小写不敏感 FS 下改名 Sub -> sub 时须清旧空目录。
local function prune_empty(fs, src, dst)
  for _, e in ipairs(fs.list_entries(dst)) do
    if e.dir then
      local sub = dst .. "/" .. e.name
      prune_empty(fs, src .. "/" .. e.name, sub)
      if #fs.list_entries(sub) == 0 then
        local keep = false
        for _, se in ipairs(fs.list_entries(src)) do
          if se.name == e.name and se.dir then keep = true end
        end
        if not keep then fs.rmdir(sub) end
      end
    end
  end
end

-- 按计划改动宿主：先删后写（兼容 Windows 大小写改名），写完逐字节复核。
local function mutate(p, ctx, lines)
  local fs, label = ctx.fs, p.clean and "清理宿主条目" or "删除宿主条目"
  for _, it in ipairs(p.deletes) do
    lines[#lines + 1] = label .. ": " .. it.rel
    local ok, err = fs.remove(it.path)
    if not ok or fs.exists(it.path) then
      error("删除失败: " .. it.rel .. "（" .. it.path .. "）" .. (err and ("：" .. tostring(err)) or ""), 0)
    end
  end
  if p.clean then return end
  for _, r in ipairs(p.empty_dir_roots) do prune_empty(fs, r.src, r.dst) end
  for _, dir in ipairs(p.ensure_dirs) do
    fs.ensure_dir(dir)
    if not fs.is_dir(dir) then error("建不出宿主目录: " .. dir, 0) end
  end
  for _, w in ipairs(p.writes) do
    local body, rerr = w.body, nil
    if body == nil then body, rerr = fs.read_file(w.src) end
    if body == nil then error("读不出源文件: " .. w.rel .. "（" .. tostring(rerr) .. "）", 0) end
    local ok, werr = fs.write_file(w.dst, body)
    if not ok then error("写入失败: " .. w.rel .. "（" .. tostring(werr) .. "）", 0) end
  end
  if #p.writes > 0 then lines[#lines + 1] = "已写入 " .. #p.writes .. " 个文件" end
  local after, err = M.plan(ctx, { clean = false, dev = p.dev == true })
  if not after then error("部署后校验失败：" .. tostring(err), 0) end
  local c = after.changes
  if #c.add + #c.change + #c.delete == 0 then return end
  local notes = { string.format("部署后校验失败：宿主仍与仓库不一致（%d 新增, %d 修改, %d 删除）", #c.add, #c.change, #c.delete) }
  for _, pair in ipairs({ { c.add, " 缺: " }, { c.change, " 内容不符: " }, { c.delete, " 多出: " } }) do
    if #pair[1] > 0 then notes[#notes + 1] = pair[2] .. brief(pair[1]) end
  end
  error(table.concat(notes, "\n"), 0)
end

local function stop(status, lines, msg, extra)
  local res = extra or {}
  res.status, res.exit_code, res.lines, res.error = status, (status == "refused" and 2 or 1), lines, msg
  return res
end

local function clean_host_log(ctx, lines)
  local ok, res = pcall(function()
    local fs, path = ctx.fs, ctx.ws .. "/log.txt"
    local size = fs.size(path)
    if not size or size <= 0 then return { status = "skipped", reason = "missing_or_empty", size = 0 } end
    local mt, now = fs.mtime(path), ctx.clock and ctx.clock() or os.time()
    local reason = size > LOG_MAX_BYTES and "size" or ((mt and (now - mt) > LOG_MAX_AGE_SEC) and "age" or nil)
    if not reason then return { status = "skipped", reason = "below_threshold", size = size } end
    local removed, rerr = fs.remove(path)
    if removed then
      lines[#lines + 1] = string.format("宿主日志已清理（%s，%.1f KB）", REASON_LABEL[reason], size / 1024)
      return { status = "removed", reason = reason, size = size }
    end
    local why = tostring(rerr or "文件被占用")
    lines[#lines + 1] = "宿主日志清理跳过（log.txt 可能被编辑器占用：" .. why .. "）"
    return { status = "locked", reason = why, size = size }
  end)
  if ok then return res end
  lines[#lines + 1] = "宿主日志清理跳过（内部异常：" .. tostring(res) .. "）"
  return { status = "error", reason = tostring(res) }
end

function M.apply(p, ctx, opts)
  local allow_del, lines, n_del = (opts and opts.allow_delete == true) or false, {}, #p.changes.delete
  if n_del > 0 and not allow_del then
    return stop("refused", lines, "计划包含 " .. n_del .. " 项删除；请复核后同时提供 --allow-delete，当前未写入任何文件")
  end
  local owned, seen = {}, {}
  for _, rel in ipairs(p.changes.delete or {}) do
    local path = tostring(rel):gsub("\\", "/"):gsub("/+$", "")
    if REALM_SET[path:match("^([^/]+)/") or ""] and not seen[path] then seen[path], owned[#owned + 1] = true, path end
  end
  local ed_opts = { allow_delete = allow_del, realms = REALMS, expected_owned = owned }
  local function ed_err(res, label, ok_set, extra)
    if type(res) ~= "table" then return stop("failed", lines, label .. "返回值无效", extra) end
    if not ok_set[res.status] then
      local st = res.status == "refused" and "refused" or "failed"
      return stop(st, lines, res.message or res.reason or (label .. "失败"), extra)
    end
  end
  if not p.clean then
    local perr = ed_err(ctx.finalize.preflight(p.ws, ed_opts), "编辑器预检", { ok = true, skipped = true })
    if perr then return perr end
  end
  local ok, err = pcall(mutate, p, ctx, lines)
  if not ok then return stop("failed", lines, tostring(err)) end
  lines[#lines + 1] = (p.clean and "deploy --clean ok → " or "deploy ok → ") .. p.ws
  if p.clean then return { status = "ok", exit_code = 0, lines = lines } end
  local log_c, fin = allow_del and clean_host_log(ctx, lines) or nil, ctx.finalize.run(p.ws, ed_opts)
  for _, l in ipairs(type(fin) == "table" and fin.lines or {}) do lines[#lines + 1] = l end
  local ferr = ed_err(fin, "编辑器收尾", { verified = true, skipped = true }, { log_cleanup = log_c })
  if ferr then return ferr end
  return { status = "ok", exit_code = 0, lines = lines, editor_verified = fin.status == "verified",
    editor_reason = fin.status == "skipped" and fin.reason or nil, log_cleanup = log_c }
end

function M.default_fs()
  return {
    exists = seam.exists, is_dir = seam.is_dir, list_entries = seam.list_entries, list_files = seam.list_files,
    read_file = seam.read_file, remove = seam.remove, rmdir = seam.rmdir, ensure_dir = seam.ensure_dir,
    size = seam.size, mtime = seam.mtime, write_file = function(p, b) return seam.write_file(p, b) end,
  }
end

function M.usage() return "用法: lua tools/cli.lua deploy [--clean] [--apply] [--allow-delete] [--dev]\n" end

function M.run(opts, ctx, out)
  local function fail_o(msg, code)
    out.err("deploy: " .. tostring(msg))
    return code
  end
  local plan, err = M.plan(ctx, { clean = opts.clean, dev = opts.dev })
  if not plan then return fail_o(err, exit_code.FAILURE) end
  local c = plan.changes
  for _, it in ipairs({ { c.add, "新增" }, { c.change, "修改" }, { c.delete, "删除" } }) do
    if #it[1] > 0 then out.print(it[2] .. " " .. #it[1] .. " 项: " .. brief(it[1])) end
  end
  out.print(string.format("%s → %s: %d 新增, %d 修改, %d 删除, %d 未变",
    plan.clean and "deploy --clean" or "deploy", plan.ws, #c.add, #c.change, #c.delete, c.unchanged))
  if not opts.apply then
    if #c.delete > 0 then out.print("删除项需要 --apply --allow-delete 才会执行") end
    out.print("deploy dry-run：未写入；使用 --apply 应用计划")
    return exit_code.OK
  end
  local res = M.apply(plan, ctx, { allow_delete = opts.allow_delete })
  for _, l in ipairs(res.lines or {}) do out.print(l) end
  if res.status ~= "ok" then
    return fail_o(res.error, res.status == "refused" and exit_code.USAGE or exit_code.FAILURE)
  end
  if not plan.clean then
    out.print(res.editor_verified and "editor_verified=true"
      or ("editor_verified=false reason=" .. tostring(res.editor_reason)))
  end
  return exit_code.OK
end

function M.main(args)
  local opts = {}
  local function bad(msg)
    io.stderr:write("deploy: " .. tostring(msg) .. "\n")
    return exit_code.USAGE
  end
  for _, a in ipairs(args or {}) do
    if a == "--help" or a == "-h" then
      io.write(M.usage())
      return exit_code.OK
    elseif FLAG_MAP[a] then opts[FLAG_MAP[a]] = true
    else return bad("未知参数: " .. a) end
  end
  return exit_code.protect(function()
    local root = assert(seam.absolute("."))
    local ws, ws_err = seam.resolve_workspace({ config_path = root .. "/" .. seam.WORKSPACE_CONFIG })
    if not ws then return bad(ws_err) end
    local ctx = { root = root, ws = ws, fs = M.default_fs(), finalize = require("tools.editor"), clock = os.time }
    return M.run(opts, ctx, { print = print, err = function(l) io.stderr:write(l .. "\n") end })
  end)
end

if ... == "tools.deploy" then return M end
os.exit(M.main(arg))
