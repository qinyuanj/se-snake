local lfs = require("lfs")
local seam = require("tools.seam")

local M = {}

M.SCHEMA_VERSION = 2

local CORE_FILES = {
  ".busted",
  "tests/native/helper.lua",
  "tools/exit_code.lua",
  "tools/fast_runner.lua",
  "tools/seam.lua",
  "tools/test.lua",
  "tools/test_cache.lua",
}

local IGNORED_DIR_ENTRIES = {
  ["."] = true,
  [".."] = true,
  [".git"] = true,
  ["tmp"] = true,
  [".toolcache"] = true,
}

local function hash_file_fnv64(abs_path)
  local body = seam.read_file(abs_path)
  if body == nil then return nil end
  local h = 0xcbf29ce484222325
  local prime = 0x100000001b3
  for i = 1, #body do
    h = (h ~ body:byte(i)) * prime
  end
  return string.format("%016x", h)
end

local function stat_file(root, rel)
  local abs = root .. "/" .. rel
  local attr = lfs.attributes(abs)
  if not attr or attr.mode ~= "file" then
    return nil
  end
  return attr.size or 0, attr.modification or 0
end

local function dir_fingerprint(root, rel)
  local abs = (rel == "." or rel == "") and root or (root .. "/" .. rel)
  if lfs.attributes(abs, "mode") ~= "directory" then
    return nil
  end
  local names = {}
  local ok, iter, state, ctrl = pcall(lfs.dir, abs)
  if not ok then
    return nil
  end
  for entry in iter, state, ctrl do
    if not IGNORED_DIR_ENTRIES[entry] then
      names[#names + 1] = entry
    end
  end
  table.sort(names)
  return table.concat(names, "\n")
end

local function current_meta(root, saved_at)
  local core = {}
  for _, rel in ipairs(CORE_FILES) do
    local sz, mt = stat_file(root, rel)
    if sz == nil then return nil end
    local hash = hash_file_fnv64(root .. "/" .. rel)
    if hash == nil then return nil end
    core[rel] = { size = sz, mtime = mt, hash = hash }
  end
  return {
    version = M.SCHEMA_VERSION,
    lua_version = _VERSION,
    perf_gate = os.getenv("SNAKE_PERF_GATE") or "",
    workspace = os.getenv("EGGY_WORKSPACE") or "",
    editor_cli = os.getenv("EGGITOR_CLI") or "",
    lua_path = os.getenv("LUA_PATH") or "",
    lua_cpath = os.getenv("LUA_CPATH") or "",
    saved_at = saved_at or os.time(),
    core = core,
  }
end

local function meta_matches(saved, cur)
  if type(saved) ~= "table" or type(cur) ~= "table" then return false end
  if saved.version ~= cur.version
    or saved.lua_version ~= cur.lua_version
    or saved.perf_gate ~= cur.perf_gate
    or saved.workspace ~= cur.workspace
    or saved.editor_cli ~= cur.editor_cli
    or saved.lua_path ~= cur.lua_path
    or saved.lua_cpath ~= cur.lua_cpath
  then
    return false
  end
  if type(saved.core) ~= "table" then return false end
  for rel, c in pairs(cur.core) do
    local s = saved.core[rel]
    if not s or s.size ~= c.size or s.mtime ~= c.mtime or s.hash ~= c.hash then
      return false
    end
  end
  return true
end

function M.cache_path(root)
  return root .. "/.toolcache/test-cache.lua"
end

function M.load(root)
  local cur = current_meta(root)
  local path = M.cache_path(root)
  if not seam.exists(path) then
    return { meta = cur, files = {}, meta_valid = false, saved_at = 0 }
  end
  local ok, data = pcall(dofile, path)
  if not ok or type(data) ~= "table" or type(data.files) ~= "table" then
    return { meta = cur, files = {}, meta_valid = false, saved_at = 0 }
  end
  local valid = meta_matches(data.meta, cur)
  if not valid then
    local timings_only = {}
    for file, entry in pairs(data.files) do
      if type(entry) == "table" and type(entry.ms) == "number" then
        timings_only[file] = { ms = entry.ms }
      end
    end
    return { meta = cur, files = timings_only, meta_valid = false, saved_at = 0 }
  end
  return {
    meta = cur,
    files = data.files,
    meta_valid = true,
    saved_at = (type(data.meta.saved_at) == "number") and data.meta.saved_at or 0,
  }
end

function M.check_hit(root, cache, rel_file, stat_memo, dir_memo)
  if not cache or not cache.meta_valid then
    return nil
  end
  local entry = cache.files[rel_file]
  if type(entry) ~= "table" then return nil end
  if entry.uncacheable == true then return nil end
  if (entry.failures or 0) ~= 0 or (entry.errors or 0) ~= 0 or (entry.successes or 0) <= 0 then
    return nil
  end
  if type(entry.deps) ~= "table" then return nil end

  local entry_ts = type(entry.run_at) == "number" and entry.run_at or (cache.saved_at or 0)
  local now_sec = os.time()
  local dep_count = 0
  for dep_path, saved in pairs(entry.deps) do
    dep_count = dep_count + 1
    local cur = stat_memo[dep_path]
    if cur == nil then
      local sz, mt = stat_file(root, dep_path)
      cur = sz ~= nil and { size = sz, mtime = mt } or false
      stat_memo[dep_path] = cur
    end
    if cur == false or cur.size ~= saved.size or cur.mtime ~= saved.mtime then
      return nil
    end
    -- Racy-git 保护：若文件 mtime 处于本次缓存生成同一秒或当前同一秒，必须校验内容哈希
    if cur.mtime >= entry_ts or cur.mtime >= now_sec then
      if type(saved.hash) ~= "string" then
        return nil
      end
      if cur.hash == nil then
        cur.hash = hash_file_fnv64(root .. "/" .. dep_path) or false
      end
      if cur.hash == false or cur.hash ~= saved.hash then
        return nil
      end
    end
  end
  if dep_count == 0 then return nil end

  if type(entry.scan_dirs) == "table" then
    for dir_path, saved_fp in pairs(entry.scan_dirs) do
      local cur_fp = dir_memo[dir_path]
      if cur_fp == nil then
        cur_fp = dir_fingerprint(root, dir_path) or false
        dir_memo[dir_path] = cur_fp
      end
      if cur_fp == false or cur_fp ~= saved_fp then
        return nil
      end
    end
  end
  return entry
end

-- run_started_at 必须早于测试执行开始，避免运行期间文件被改导致旧结果绑定新 stat 的竞态
function M.update_from_report(root, cache, reports, run_started_at)
  if not cache or type(reports) ~= "table" then return end
  local started_sec = run_started_at or os.time()
  local stat_memo = {}
  local dir_memo = {}
  for _, rep in ipairs(reports) do
    local file = rep.file
    if type(file) == "string" and file ~= "" then
      if (rep.failures or 0) == 0 and (rep.errors or 0) == 0 and not rep.uncacheable and (rep.successes or 0) > 0 then
        local deps_snap = {}
        local ok_all = true
        for _, dep in ipairs(rep.deps or {}) do
          local st = stat_memo[dep]
          if st == nil then
            local sz, mt = stat_file(root, dep)
            if sz == nil then
              st = false
            elseif mt > started_sec then
              st = "modified_during_run"
            else
              local h = (mt >= started_sec) and hash_file_fnv64(root .. "/" .. dep) or nil
              st = { size = sz, mtime = mt, hash = h }
            end
            stat_memo[dep] = st
          end
          if st == false or st == "modified_during_run" then
            ok_all = false
            break
          end
          deps_snap[dep] = st
        end
        local dirs_snap = {}
        if ok_all then
          for _, d in ipairs(rep.scan_dirs or {}) do
            local fp = dir_memo[d]
            if fp == nil then
              fp = dir_fingerprint(root, d) or false
              dir_memo[d] = fp
            end
            if fp == false then
              ok_all = false
              break
            end
            dirs_snap[d] = fp
          end
        end
        if ok_all then
          cache.files[file] = {
            successes = rep.successes,
            failures = 0,
            errors = 0,
            pending = rep.pending or 0,
            ms = rep.ms or 0,
            run_at = started_sec,
            uncacheable = false,
            deps = deps_snap,
            scan_dirs = dirs_snap,
          }
        else
          cache.files[file] = { ms = rep.ms or 0, uncacheable = true }
        end
      else
        cache.files[file] = { ms = rep.ms or 0, uncacheable = rep.uncacheable == true }
      end
    end
  end
  cache.meta = current_meta(root, started_sec)
  cache.saved_at = started_sec
  cache.meta_valid = (cache.meta ~= nil)
end

local function serialize_cache(cache)
  local out = { "return {\n" }
  local meta = cache.meta
  if meta then
    out[#out + 1] = string.format(
      "  meta = { version = %d, lua_version = %q, perf_gate = %q, workspace = %q, editor_cli = %q, lua_path = %q, lua_cpath = %q, saved_at = %d, core = {\n",
      meta.version, meta.lua_version, meta.perf_gate, meta.workspace, meta.editor_cli, meta.lua_path, meta.lua_cpath, meta.saved_at or 0
    )
    local ckeys = {}
    for k in pairs(meta.core) do ckeys[#ckeys + 1] = k end
    table.sort(ckeys)
    for _, k in ipairs(ckeys) do
      local c = meta.core[k]
      out[#out + 1] = string.format("    [%q] = { size = %d, mtime = %d, hash = %q },\n", k, c.size, c.mtime, c.hash or "")
    end
    out[#out + 1] = "  } },\n"
  end
  out[#out + 1] = "  files = {\n"
  local fkeys = {}
  for k in pairs(cache.files) do fkeys[#fkeys + 1] = k end
  table.sort(fkeys)
  for _, f in ipairs(fkeys) do
    local e = cache.files[f]
    if e.deps then
      out[#out + 1] = string.format(
        "    [%q] = { successes = %d, failures = 0, errors = 0, pending = %d, ms = %.2f, run_at = %d, uncacheable = false, deps = {",
        f, e.successes or 0, e.pending or 0, e.ms or 0, e.run_at or 0
      )
      local dkeys = {}
      for dk in pairs(e.deps) do dkeys[#dkeys + 1] = dk end
      table.sort(dkeys)
      for _, dk in ipairs(dkeys) do
        local dv = e.deps[dk]
        if dv.hash then
          out[#out + 1] = string.format(" [%q] = { size = %d, mtime = %d, hash = %q },", dk, dv.size, dv.mtime, dv.hash)
        else
          out[#out + 1] = string.format(" [%q] = { size = %d, mtime = %d },", dk, dv.size, dv.mtime)
        end
      end
      out[#out + 1] = " }, scan_dirs = {"
      local skeys = {}
      for sk in pairs(e.scan_dirs or {}) do skeys[#skeys + 1] = sk end
      table.sort(skeys)
      for _, sk in ipairs(skeys) do
        out[#out + 1] = string.format(" [%q] = %q,", sk, e.scan_dirs[sk])
      end
      out[#out + 1] = " } },\n"
    else
      out[#out + 1] = string.format(
        "    [%q] = { ms = %.2f, uncacheable = %s },\n",
        f, e.ms or 0, e.uncacheable and "true" or "false"
      )
    end
  end
  out[#out + 1] = "  },\n}\n"
  return table.concat(out)
end

function M.save(root, cache)
  if not cache or not cache.meta then return false end
  local path = M.cache_path(root)
  local tmp_path = string.format("%s.tmp.%d.%d", path, os.time(), math.floor(os.clock() * 1000000))
  local ok, err = seam.write_file(tmp_path, serialize_cache(cache))
  if not ok then
    seam.remove(tmp_path)
    return false, err
  end
  -- Windows os.rename 目标已存在时会失败，先移走再原子替换；失败则清理临时文件
  local renamed = os.rename(tmp_path, path)
  if not renamed then
    os.remove(path)
    renamed = os.rename(tmp_path, path)
  end
  if not renamed then
    seam.remove(tmp_path)
    return false, "无法原子替换缓存文件"
  end
  return true
end

return M
