package.path = "./?.lua;./?/init.lua;" .. package.path
local lfs = require("lfs")

local function normalize_path(p)
  if type(p) ~= "string" then return nil end
  p = p:gsub("\\", "/")
  p = p:gsub("^%./", "")
  return p
end

local REPO_ROOT = normalize_path(lfs.currentdir() or ".")
local REPO_ROOT_LOWER = REPO_ROOT:lower()

local function collapse_rel(p)
  local segs = {}
  for seg in p:gmatch("[^/]+") do
    if seg == ".." then
      if #segs > 0 then segs[#segs] = nil else return nil end
    elseif seg ~= "." then
      segs[#segs + 1] = seg
    end
  end
  if #segs == 0 then return "." end
  return table.concat(segs, "/")
end

local function to_repo_rel(path)
  if type(path) ~= "string" or path == "" then return nil end
  local p = normalize_path(path)
  if not p then return nil end
  local pl = p:lower()
  if pl == REPO_ROOT_LOWER then
    return "."
  end
  if pl:sub(1, #REPO_ROOT_LOWER + 1) == REPO_ROOT_LOWER .. "/" then
    p = p:sub(#REPO_ROOT_LOWER + 2)
  elseif p:match("^%a:/") or p:sub(1, 2) == "//" or p:sub(1, 1) == "/" then
    return nil
  end
  p = collapse_rel(p)
  if not p then return nil end
  if p:sub(1, 4) == "tmp/" or p == "tmp" or p:sub(1, 11) == ".toolcache/" or p == ".toolcache" then
    return nil
  end
  return p
end

local tracker = {
  enabled = false,
  active_file = nil,
  mod_file = {},
  mod_children = {},
  mod_reads = {},
  mod_dirs = {},
  mod_stack = {},
  file_mods = {},
  file_reads = {},
  file_dirs = {},
  file_uncacheable = {},
}

local function tracker_record_read(path)
  local parent = tracker.mod_stack[#tracker.mod_stack]
  local af = tracker.active_file
  if not parent and not af then return end
  local rel = to_repo_rel(path)
  if not rel or rel == "." then return end
  if lfs.attributes(rel, "mode") == "file" then
    if parent then
      local mset = tracker.mod_reads[parent]
      if not mset then mset = {}; tracker.mod_reads[parent] = mset end
      mset[rel] = true
    elseif af then
      local set = tracker.file_reads[af]
      if not set then set = {}; tracker.file_reads[af] = set end
      set[rel] = true
    end
  end
end

local function tracker_record_dir(path)
  local parent = tracker.mod_stack[#tracker.mod_stack]
  local af = tracker.active_file
  if not parent and not af then return end
  local rel = to_repo_rel(path)
  if not rel then return end
  if parent then
    local mset = tracker.mod_dirs[parent]
    if not mset then mset = {}; tracker.mod_dirs[parent] = mset end
    mset[rel] = true
  elseif af then
    local set = tracker.file_dirs[af]
    if not set then set = {}; tracker.file_dirs[af] = set end
    set[rel] = true
  end
end

local function tracker_mark_uncacheable()
  local af = tracker.active_file
  if af then
    tracker.file_uncacheable[af] = true
  end
end

local function record_tools_lua_deps(af)
  if not af then return end
  local set = tracker.file_reads[af]
  if not set then set = {}; tracker.file_reads[af] = set end
  local ok, iter, state, ctrl = pcall(lfs.dir, "tools")
  if ok then
    for entry in iter, state, ctrl do
      if entry:match("%.lua$") then
        local rel = "tools/" .. entry
        if lfs.attributes(rel, "mode") == "file" then
          set[rel] = true
        end
      end
    end
  end
  tracker_record_dir("tools")
  if lfs.attributes(".busted", "mode") == "file" then
    set[".busted"] = true
  end
end

local function is_cacheable_cli_help_cmd(cmd)
  if type(cmd) ~= "string" then return false end
  local norm = cmd:gsub("\\", "/")
  return norm:find("tools/cli.lua", 1, true) ~= nil and norm:find("--help", 1, true) ~= nil
end

local function tracker_on_exec(cmd)
  local af = tracker.active_file
  if not af then return end
  if is_cacheable_cli_help_cmd(cmd) then
    record_tools_lua_deps(af)
  else
    tracker_mark_uncacheable()
  end
end

local function install_tracker_hooks()
  tracker.enabled = true

  local raw_require = _G.require
  _G.require = function(modname)
    local af = tracker.active_file
    local parent = tracker.mod_stack[#tracker.mod_stack]
    if parent and type(modname) == "string" then
      local ch = tracker.mod_children[parent]
      if not ch then ch = {}; tracker.mod_children[parent] = ch end
      ch[modname] = true
    elseif af and type(modname) == "string" then
      local fm = tracker.file_mods[af]
      if not fm then fm = {}; tracker.file_mods[af] = fm end
      fm[modname] = true
    end

    if package.loaded[modname] ~= nil then
      return raw_require(modname)
    end

    local resolved = type(modname) == "string" and package.searchpath(modname, package.path) or nil
    if resolved then
      local rel = to_repo_rel(resolved)
      if rel then
        tracker.mod_file[modname] = rel
      end
    end

    tracker.mod_stack[#tracker.mod_stack + 1] = modname
    local ok, res, extra = pcall(raw_require, modname)
    tracker.mod_stack[#tracker.mod_stack] = nil
    if not ok then
      error(res, 0)
    end
    return res, extra
  end

  local raw_open = io.open
  io.open = function(path, mode)
    if mode == nil or (type(mode) == "string" and mode:sub(1, 1) == "r") then
      tracker_record_read(path)
    end
    return raw_open(path, mode)
  end

  local raw_dofile = _G.dofile
  _G.dofile = function(path)
    tracker_record_read(path)
    return raw_dofile(path)
  end

  local raw_loadfile = _G.loadfile
  _G.loadfile = function(path, ...)
    tracker_record_read(path)
    return raw_loadfile(path, ...)
  end

  local raw_dir = lfs.dir
  lfs.dir = function(path)
    tracker_record_dir(path)
    return raw_dir(path)
  end

  local raw_execute = os.execute
  os.execute = function(cmd, ...)
    tracker_on_exec(cmd)
    return raw_execute(cmd, ...)
  end

  local raw_popen = io.popen
  io.popen = function(cmd, ...)
    tracker_on_exec(cmd)
    return raw_popen(cmd, ...)
  end
end

local function collect_file_deps(file_path)
  local deps_set = {}
  local dirs_set = {}
  local rel_self = to_repo_rel(file_path)
  if rel_self then deps_set[rel_self] = true end

  local reads = tracker.file_reads[file_path]
  if reads then
    for p in pairs(reads) do deps_set[p] = true end
  end
  local fd = tracker.file_dirs[file_path]
  if fd then
    for d in pairs(fd) do dirs_set[d] = true end
  end

  local visited_mods = {}
  local queue = {}
  local fm = tracker.file_mods[file_path]
  if fm then
    for m in pairs(fm) do
      visited_mods[m] = true
      queue[#queue + 1] = m
    end
  end
  local qi = 1
  while qi <= #queue do
    local m = queue[qi]
    qi = qi + 1
    local mf = tracker.mod_file[m]
    if mf then deps_set[mf] = true end
    local mr = tracker.mod_reads[m]
    if mr then
      for p in pairs(mr) do deps_set[p] = true end
    end
    local md = tracker.mod_dirs[m]
    if md then
      for d in pairs(md) do dirs_set[d] = true end
    end
    local ch = tracker.mod_children[m]
    if ch then
      for cm in pairs(ch) do
        if not visited_mods[cm] then
          visited_mods[cm] = true
          queue[#queue + 1] = cm
        end
      end
    end
  end

  local deps = {}
  for p in pairs(deps_set) do deps[#deps + 1] = p end
  table.sort(deps)

  local dirs = {}
  for d in pairs(dirs_set) do dirs[#dirs + 1] = d end
  table.sort(dirs)
  return deps, dirs, tracker.file_uncacheable[file_path] == true
end

local function deep_equal(a, b, seen)
  if a == b then return true end
  if type(a) ~= "table" or type(b) ~= "table" then return false end
  seen = seen or {}
  if seen[a] == b then return true end
  seen[a] = b
  local n = 0
  for k, v in pairs(a) do
    n = n + 1
    if not deep_equal(v, b[k], seen) then return false end
  end
  local m = 0
  for _ in pairs(b) do m = m + 1 end
  return n == m
end

local function fmt_val(v)
  if type(v) == "string" then return string.format("%q", v) end
  return tostring(v)
end

local function fail_assert(msg, default_msg)
  error(msg ~= nil and (tostring(msg) .. " (" .. default_msg .. ")") or default_msg, 3)
end

local function make_assert()
  local raw_assert = assert
  local A = {}

  A.are = {
    equal = function(expected, actual, msg)
      if expected ~= actual then
        fail_assert(msg, "expected equal: " .. fmt_val(expected) .. ", got: " .. fmt_val(actual))
      end
    end,
    same = function(expected, actual, msg)
      if not deep_equal(expected, actual) then
        fail_assert(msg, "expected same: " .. fmt_val(expected) .. ", got: " .. fmt_val(actual))
      end
    end,
  }
  A.same = A.are.same
  A.equal = A.are.equal

  A.are_not = {
    equal = function(expected, actual, msg)
      if expected == actual then
        fail_assert(msg, "expected not equal: " .. fmt_val(actual))
      end
    end,
    same = function(expected, actual, msg)
      if deep_equal(expected, actual) then
        fail_assert(msg, "expected not same")
      end
    end,
  }

  A.is_true = function(v, msg)
    if v ~= true then fail_assert(msg, "expected true, got: " .. fmt_val(v)) end
  end
  A.is_false = function(v, msg)
    if v ~= false then fail_assert(msg, "expected false, got: " .. fmt_val(v)) end
  end
  A.is_nil = function(v, msg)
    if v ~= nil then fail_assert(msg, "expected nil, got: " .. fmt_val(v)) end
  end
  A.is_not_nil = function(v, msg)
    if v == nil then fail_assert(msg, "expected not nil") end
  end
  A.is_truthy = function(v, msg)
    if not v then fail_assert(msg, "expected truthy, got: " .. fmt_val(v)) end
  end
  A.is_falsy = function(v, msg)
    if v then fail_assert(msg, "expected falsy, got: " .. fmt_val(v)) end
  end
  A.is_boolean = function(v, msg)
    if type(v) ~= "boolean" then fail_assert(msg, "expected boolean, got: " .. type(v)) end
  end
  A.is_number = function(v, msg)
    if type(v) ~= "number" then fail_assert(msg, "expected number, got: " .. type(v)) end
  end
  A.is_string = function(v, msg)
    if type(v) ~= "string" then fail_assert(msg, "expected string, got: " .. type(v)) end
  end
  A.is_table = function(v, msg)
    if type(v) ~= "table" then fail_assert(msg, "expected table, got: " .. type(v)) end
  end
  A.is_function = function(v, msg)
    if type(v) ~= "function" then fail_assert(msg, "expected function, got: " .. type(v)) end
  end
  A.is_near = function(expected, actual, tol, msg)
    if type(expected) ~= "number" or type(actual) ~= "number" or type(tol) ~= "number"
      or expected ~= expected or actual ~= actual or tol ~= tol
      or math.abs(expected - actual) > tol
    then
      fail_assert(msg, string.format("expected %s near %s (tol %s)", fmt_val(actual), fmt_val(expected), fmt_val(tol)))
    end
  end
  A.matches = function(pattern, actual, init, plain, msg)
    if type(actual) ~= "string" or not string.find(actual, pattern, init, plain) then
      fail_assert(msg, string.format("expected %s to match %s", fmt_val(actual), fmt_val(pattern)))
    end
  end
  A.has_error = function(fn, expected)
    local ok, err = pcall(fn)
    if ok then
      fail_assert(nil, "expected function to error, but it succeeded")
    end
    if expected ~= nil then
      local es = tostring(err)
      if type(expected) == "string" and not es:find(expected, 1, true) and not es:find(expected) then
        fail_assert(nil, string.format("error %q did not match %q", es, expected))
      end
    end
  end

  return setmetatable(A, {
    __call = function(_, cond, ...)
      return raw_assert(cond, ...)
    end,
  })
end

local function parse_args(argv)
  local opts = {
    lane = "fast",
    filters = {},
    filter_outs = {},
    compact = false,
    targets = {},
    profile = false,
    report_out = nil,
  }
  local i = 1
  while i <= #argv do
    local a = argv[i]
    if a == "--compact" then
      opts.compact = true
    elseif a == "--profile" then
      opts.profile = true
    elseif a == "--run" then
      opts.lane, i = argv[i + 1], i + 1
    elseif a:sub(1, 6) == "--run=" then
      opts.lane = a:sub(7)
    elseif a == "--filter" then
      opts.filters[#opts.filters + 1] = argv[i + 1]
      i = i + 1
    elseif a:sub(1, 9) == "--filter=" then
      opts.filters[#opts.filters + 1] = a:sub(10)
    elseif a == "--filter-out" then
      opts.filter_outs[#opts.filter_outs + 1] = argv[i + 1]
      i = i + 1
    elseif a:sub(1, 13) == "--filter-out=" then
      opts.filter_outs[#opts.filter_outs + 1] = a:sub(14)
    elseif a == "--report-out" then
      opts.report_out, i = argv[i + 1], i + 1
    elseif a:sub(1, 13) == "--report-out=" then
      opts.report_out = a:sub(14)
    elseif a:sub(1, 1) == "-" then
      io.stderr:write("fast_runner: 未知选项 " .. a .. "\n")
      os.exit(2)
    else
      opts.targets[#opts.targets + 1] = a
    end
    i = i + 1
  end
  return opts
end

local function collect_dir_files(dir, pattern, recursive, out)
  local mode = lfs.attributes(dir, "mode")
  if mode == "file" then
    out[#out + 1] = dir
    return
  end
  if mode ~= "directory" then
    error("找不到测试路径: " .. tostring(dir), 0)
  end
  local names = {}
  local subdirs = {}
  for entry in lfs.dir(dir) do
    if entry ~= "." and entry ~= ".." then
      local full = dir .. "/" .. entry
      local emode = lfs.attributes(full, "mode")
      if emode == "file" then
        if entry:find(pattern) and entry:match("%.lua$") then
          names[#names + 1] = full
        end
      elseif emode == "directory" and recursive then
        subdirs[#subdirs + 1] = full
      end
    end
  end
  table.sort(names)
  for _, p in ipairs(names) do out[#out + 1] = p end
  if recursive then
    table.sort(subdirs)
    for _, sd in ipairs(subdirs) do collect_dir_files(sd, pattern, true, out) end
  end
end

local function matches_filters(full_name, filters, filter_outs)
  if #filters > 0 then
    local matched = false
    for i = 1, #filters do
      if full_name:find(filters[i]) then
        matched = true
        break
      end
    end
    if not matched then return false end
  end
  for i = 1, #filter_outs do
    if full_name:find(filter_outs[i]) then
      return false
    end
  end
  return true
end

local function serialize_report(entries)
  local out = { "return {\n" }
  for _, e in ipairs(entries) do
    out[#out + 1] = string.format(
      "  { file = %q, successes = %d, failures = %d, errors = %d, pending = %d, ms = %.2f, uncacheable = %s, deps = {",
      e.file, e.successes, e.failures, e.errors, e.pending, e.ms, e.uncacheable and "true" or "false"
    )
    for i = 1, #e.deps do
      out[#out + 1] = (i > 1 and ", " or " ") .. string.format("%q", e.deps[i])
    end
    out[#out + 1] = " }, scan_dirs = {"
    for i = 1, #e.scan_dirs do
      out[#out + 1] = (i > 1 and ", " or " ") .. string.format("%q", e.scan_dirs[i])
    end
    out[#out + 1] = " } },\n"
  end
  out[#out + 1] = "}\n"
  return table.concat(out)
end

local opts = parse_args(arg or {})
local cfg = dofile(".busted")
local all = cfg._all or {}
local task = cfg[opts.lane] or cfg.default or {}
local pattern = task.pattern or all.pattern or "_test"
local recursive = (task.recursive ~= nil and task.recursive or all.recursive) == true

local helper_path = task.helper or all.helper
if helper_path then
  local hf = assert(loadfile(helper_path))
  hf()
end

local roots = (#opts.targets > 0) and opts.targets or (task.ROOT or {})
local files = {}
for _, r in ipairs(roots) do
  collect_dir_files(r, pattern, recursive, files)
end

if opts.report_out then
  install_tracker_hooks()
end

local t_start = os.clock()
local successes, failures, errors_cnt, pending_cnt = 0, 0, 0, 0
local fail_reports = {}
local file_reports = {}

local current_suite = nil
_G.assert = make_assert()

local function define_describe(name, fn)
  local s = {
    kind = "describe",
    name = name,
    parent = current_suite,
    children = {},
    before_each = {},
    after_each = {},
    setup = {},
    teardown = {},
  }
  current_suite.children[#current_suite.children + 1] = s
  local prev = current_suite
  current_suite = s
  fn()
  current_suite = prev
end

_G.describe = define_describe
_G.context = define_describe

function _G.it(name, fn)
  current_suite.children[#current_suite.children + 1] = {
    kind = "it",
    name = name,
    fn = fn,
    parent = current_suite,
  }
end

function _G.pending(name)
  current_suite.children[#current_suite.children + 1] = {
    kind = "pending",
    name = name,
    parent = current_suite,
  }
end

function _G.before_each(fn) current_suite.before_each[#current_suite.before_each + 1] = fn end
function _G.after_each(fn) current_suite.after_each[#current_suite.after_each + 1] = fn end
function _G.setup(fn) current_suite.setup[#current_suite.setup + 1] = fn end
function _G.teardown(fn) current_suite.teardown[#current_suite.teardown + 1] = fn end

local function collect_hooks(suite, field, out)
  if suite.parent then collect_hooks(suite.parent, field, out) end
  for i = 1, #suite[field] do out[#out + 1] = suite[field][i] end
end

local function run_suite(suite, prefix, file_path)
  local full_prefix = prefix == "" and suite.name or (prefix .. " " .. suite.name)
  for i = 1, #suite.setup do
    local ok, err = xpcall(suite.setup[i], debug.traceback)
    if not ok then
      errors_cnt = errors_cnt + 1
      fail_reports[#fail_reports + 1] = string.format("Error -> %s\n%s (setup)\n%s", file_path, full_prefix, tostring(err))
      return
    end
  end
  for i = 1, #suite.children do
    local child = suite.children[i]
    if child.kind == "describe" then
      run_suite(child, full_prefix, file_path)
    elseif child.kind == "pending" then
      pending_cnt = pending_cnt + 1
    else
      local full_name = full_prefix == "" and child.name or (full_prefix .. " " .. child.name)
      if matches_filters(full_name, opts.filters, opts.filter_outs) then
        local befores, afters = {}, {}
        collect_hooks(suite, "before_each", befores)
        collect_hooks(suite, "after_each", afters)
        local ok, err = true, nil
        for bi = 1, #befores do
          ok, err = xpcall(befores[bi], debug.traceback)
          if not ok then break end
        end
        if ok then
          ok, err = xpcall(child.fn, debug.traceback)
        end
        for ai = #afters, 1, -1 do
          local aok, aerr = xpcall(afters[ai], debug.traceback)
          if ok and not aok then ok, err = false, aerr end
        end
        if ok then
          successes = successes + 1
        else
          failures = failures + 1
          fail_reports[#fail_reports + 1] = string.format("Failure -> %s\n%s\n%s", file_path, full_name, tostring(err))
        end
      end
    end
  end
  for i = #suite.teardown, 1, -1 do
    local ok, err = xpcall(suite.teardown[i], debug.traceback)
    if not ok then
      errors_cnt = errors_cnt + 1
      fail_reports[#fail_reports + 1] = string.format("Error -> %s\n%s (teardown)\n%s", file_path, full_prefix, tostring(err))
    end
  end
end

for _, f in ipairs(files) do
  local norm_f = normalize_path(f)
  local ft0 = os.clock()
  local s0, f0, e0, p0 = successes, failures, errors_cnt, pending_cnt
  if tracker.enabled then
    tracker.active_file = norm_f
  end
  local file_suite = { name = "", children = {}, before_each = {}, after_each = {}, setup = {}, teardown = {} }
  current_suite = file_suite
  local chunk, lerr = loadfile(f)
  if not chunk then
    errors_cnt = errors_cnt + 1
    fail_reports[#fail_reports + 1] = string.format("Error -> %s\n%s", f, tostring(lerr))
  else
    local ok, rerr = xpcall(chunk, debug.traceback)
    if not ok then
      errors_cnt = errors_cnt + 1
      fail_reports[#fail_reports + 1] = string.format("Error -> %s\n%s", f, tostring(rerr))
    else
      run_suite(file_suite, "", f)
    end
  end
  local dt_ms = (os.clock() - ft0) * 1000.0
  if tracker.enabled then
    tracker.active_file = nil
    local deps, scan_dirs, uncacheable = collect_file_deps(norm_f)
    file_reports[#file_reports + 1] = {
      file = norm_f,
      successes = successes - s0,
      failures = failures - f0,
      errors = errors_cnt - e0,
      pending = pending_cnt - p0,
      ms = dt_ms,
      deps = deps,
      scan_dirs = scan_dirs,
      uncacheable = uncacheable,
    }
  elseif opts.profile then
    file_reports[#file_reports + 1] = { file = norm_f, ms = dt_ms }
  end
end

if opts.report_out then
  local rf = assert(io.open(opts.report_out, "wb"))
  rf:write(serialize_report(file_reports))
  rf:close()
end

local elapsed = os.clock() - t_start
if #fail_reports > 0 then
  for _, rep in ipairs(fail_reports) do
    io.stdout:write("\n" .. rep .. "\n")
  end
end
io.stdout:write(string.format("%d successes / %d failures / %d errors / %d pending : %.3f seconds\n",
  successes, failures, errors_cnt, pending_cnt, elapsed))

if opts.profile then
  table.sort(file_reports, function(a, b) return a.ms > b.ms end)
  for k = 1, math.min(20, #file_reports) do
    io.stdout:write(string.format("%2d. %7.1fms  %s\n", k, file_reports[k].ms, file_reports[k].file))
  end
end

os.exit((failures + errors_cnt) == 0 and 0 or 1)
