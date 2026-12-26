-- 四级 Fail-Closed 改动范围分类与静态 require 依赖闭包（零 luarocks 依赖，支持裸 Lua 5.4 直跑）。
local script_root = type(arg) == "table" and type(arg[0]) == "string"
  and arg[0]:gsub("\\", "/"):match("^(.*)/tools/ci_scope%.lua$") or nil
if script_root then
  script_root = script_root == "" and "." or script_root
  package.path = script_root .. "/?.lua;" .. script_root .. "/?/init.lua;" .. package.path
end
local lua_scan = require("tools.lua_scan")

local function read_text(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local ok, body = pcall(f.read, f, "*a")
  f:close()
  return (ok and type(body) == "string") and body or nil
end

local function starts(s, p) return s:sub(1, #p) == p end
local function route(tier, scope, run_unit, mode, shards)
  return { tier = tier, scope = scope, run_unit = run_unit, native_mode = mode, unit_shards = shards }
end

local M = {
  SCOPES = { "full", "client", "gate", "arena", "native" },
  OUTPUT_KEYS = { "tier", "scope", "run_unit", "native_mode", "unit_shards", "unit_shard_count", "reason" },
  ROUTES = {
    T0 = route("T0", "docs", false, "docs-contract", {}),
    T1 = route("T1", "tools", false, "native-with-slow", {}),
    T2a = route("T2a", "client", true, "native-only", { 1, 2 }),
    T2b = route("T2b", "gate", true, "native-only", { 1, 2 }),
    T2c = route("T2c", "arena", true, "native-only", { 1, 2, 3 }),
    T3 = route("T3", "full", true, "native-with-slow", { 1, 2, 3, 4 }),
  },
  T2_UNIT_TEST_ALLOWLIST = {},
}
local VALID_SCOPES = {}
for _, sc in ipairs(M.SCOPES) do VALID_SCOPES[sc] = true end
function M.scope_list_pattern() return table.concat(M.SCOPES, "|") end
function M.scope_list_csv() return table.concat(M.SCOPES, ", ") end

-- 测试执行、分桶与路由核心文件：改动它们必须走 T3 全量，不能走 T1 裁剪门禁。
local CORE_TOOLS = {
  ["tools/test.lua"] = true, ["tools/fast_runner.lua"] = true, ["tools/seam.lua"] = true,
  ["tools/ci_scope.lua"] = true, ["tools/lua_scan.lua"] = true, ["tools/cli.lua"] = true,
}
local T2_PLAN = { client = M.ROUTES.T2a, gate = M.ROUTES.T2b, arena = M.ROUTES.T2c }
local WORDS = {
  require = "loader", dofile = "loader", loadfile = "loader",
  load = "code", loadstring = "code", _G = "env", _ENV = "env",
}
local EXTERNAL_MODS = {
  lfs = true, dkjson = true, luacheck = true, ["luacheck.config"] = true,
  luassert = true, ["luassert.util"] = true, system = true,
}

-- 显式可审查的 T2 纯单端单测白名单（41 条）：未列入或跨端单测一律走 T3。
for owner, list in pairs({
  client = "arena_view_projection arena_view_session client_input color_host color_panel gm_panel "
    .. "hud_host hud_panel layout_util leaderboard_host leaderboard_panel revive_host revive_panel "
    .. "ui_contract_guard visual_feedback",
  gate = "gm_authority host_persistence_queue host_purchase_timeout host_session persistence purchase",
  arena = "absorption area_skills attributes auto_turret collision disguise_mine drop_pool mud_swamp "
    .. "natural_spawn npc_ai npc r5_phase_boundary r6_phase_boundary r7_phase_boundary revive_shop "
    .. "revive scalpel server_core skills tick_timers",
}) do
  for name in list:gmatch("%S+") do M.T2_UNIT_TEST_ALLOWLIST["tests/unit/snake/" .. name .. "_test.lua"] = owner end
end

local scan_lua, skip_space, read_str = lua_scan.scan, lua_scan.skip_space, lua_scan.read_string_literal
local function uncertain_dep(msg) return { deps = {}, uncertain = true, reason = msg } end

local function normalize_rel(path)
  if type(path) ~= "string" then return nil end
  local p = path:gsub("\\", "/")
  while starts(p, "./") do p = p:sub(3) end
  if p == "" or starts(p, "/") or p:match("^%a:") then return nil end
  local parts = {}
  for seg in p:gmatch("[^/]+") do
    if seg == ".." then
      if #parts == 0 then return nil end
      parts[#parts] = nil
    elseif seg ~= "." then parts[#parts + 1] = seg end
  end
  return #parts > 0 and table.concat(parts, "/") or nil
end

local function resolve_target(root, name, is_mod)
  if type(name) ~= "string" or name == "" then return nil end
  local cands = { name }
  if is_mod then
    local norm = name:gsub("\\", "/"):gsub("^%./", "")
    local dot = norm:gsub("%.", "/")
    cands = { dot .. ".lua", dot .. "/init.lua", norm:match("%.lua$") and norm or nil }
  end
  for _, cand in ipairs(cands) do
    local rel = normalize_rel(cand)
    local f = rel and io.open(root .. "/" .. rel, "rb") or nil
    if f then
      f:close()
      return rel
    end
  end
  return nil
end

local function is_member_access(code, first)
  local pos = first - 1
  while pos >= 1 and code:sub(pos, pos):match("%s") do pos = pos - 1 end
  if pos < 1 or not code:sub(pos, pos):match("^[%.:]$") then return false end
  pos = pos - 1
  while pos >= 1 and code:sub(pos, pos):match("%s") do pos = pos - 1 end
  return pos >= 1 and code:sub(pos, pos):match("[%w_%]%)%\"']") ~= nil
end

-- 提取单文件直接静态依赖：动态实参、无法定位模块或词法异常一律标 uncertain。
local function scan_direct_deps(root, rel_file, src, depth)
  local scanned = scan_lua(src)
  if scanned.unclosed then return uncertain_dep("字符串或块注释未闭合") end
  local code, nc = scanned.code, scanned.noComments
  local deps, seen, uncertain, reason = {}, {}, false, nil
  local function mark(msg) uncertain, reason = true, reason or msg end
  local function add_dep(rel)
    if not seen[rel] then seen[rel], deps[#deps + 1] = true, rel end
  end

  local shadowed, aliases, skip_pos = {}, {}, {}
  for name in code:gmatch("local%s+([%a_][%w_]*)%s*[,=]") do shadowed[name] = true end
  local init = 1
  while true do
    local a, b, name, rhs = code:find("local%s+([%a_][%w_]*)%s*=%s*([%a_][%w_]*)%f[^%w_]", init)
    if not a then break end
    if WORDS[rhs] == "loader" and not nc:find("^[ \t]*[('\"%[]", b + 1) then
      local _, nl = code:find("local%s+" .. name, a)
      aliases[name], shadowed[name], skip_pos[nl - #name + 1], skip_pos[b - #rhs + 1] = rhs, true, true, true
    end
    init = b + 1
  end

  local function classify_call(loader, word, last_pos)
    local p = skip_space(nc, last_pos + 1)
    local parens = code:sub(p, p) == "("
    local lit = parens and skip_space(nc, p + 1) or p
    if WORDS[loader] == "code" then
      local code_arg = read_str(src, lit)
      if not code_arg or (depth or 0) >= 4 then return mark("load 非静态: " .. word) end
      local ok_in, inner = pcall(scan_direct_deps, root, rel_file, code_arg, (depth or 0) + 1)
      if not ok_in or type(inner) ~= "table" then return mark("load 异常: " .. word) end
      for _, dep in ipairs(inner.deps or {}) do add_dep(dep) end
      if inner.uncertain then mark("load 动态: " .. word) end
      return
    end
    if not parens and not nc:find("^['\"]", lit) and not nc:find("^%[=*%[", lit) then
      return mark("加载器别名: " .. word)
    end
    local arg_str, next_pos = read_str(src, lit)
    if not arg_str then return mark("动态 " .. word) end
    if parens then
      local tr = skip_space(nc, next_pos)
      local d, nxt = nc:sub(tr, tr), skip_space(nc, tr + 1)
      if d ~= "," and not (d == ")" and nc:sub(nxt, nxt) ~= "(") then return mark("动态 " .. word) end
    else
      local after = nc:match("^[ \t]*(.)", next_pos)
      if after and after:match("^[%.:%(]$") then return mark("动态 " .. word) end
    end
    local is_mod = loader == "require"
    local target = resolve_target(root, arg_str, is_mod)
    if target then add_dep(target)
    elseif not (is_mod and EXTERNAL_MODS[arg_str]) then mark("未找到: " .. arg_str) end
  end

  local pos = 1
  while pos <= #code do
    local first, last, word = code:find("([%a_][%w_]*)", pos)
    if not first then break end
    pos = last + 1
    local kind = WORDS[word]
    if (kind or aliases[word]) and not skip_pos[first] and not is_member_access(code, first) then
      local loader = aliases[word] or ((kind == "loader" or kind == "code") and not shadowed[word] and word)
      if loader then classify_call(loader, word, last)
      elseif kind == "env" then
        local p = skip_space(nc, last + 1)
        local ch = nc:sub(p, p)
        if ch == "." then
          local member = code:match("^%.%s*([%a_][%w_]*)", p)
          if WORDS[member] == "loader" then mark("间接加载: " .. word .. "." .. member) end
        elseif ch == "[" then
          local key = read_str(src, skip_space(nc, p + 1))
          if key == nil or WORDS[key] == "loader" then mark("动态索引加载") end
        else mark("环境传递: " .. word) end
      end
    end
  end
  return { deps = deps, uncertain = uncertain, reason = reason }
end

function M.new_graph(root)
  local base = (root or "."):gsub("\\", "/"):gsub("/+$", "")
  base = base == "" and "." or base
  local memo, graph = {}, { root = base }

  function graph.direct(rel_file)
    local rel = normalize_rel(rel_file) or tostring(rel_file)
    if memo[rel] ~= nil then return memo[rel] end
    local src = read_text(base .. "/" .. rel)
    if not src then memo[rel] = uncertain_dep("无法读取 " .. rel)
    else
      local ok, res = pcall(scan_direct_deps, base, rel, src)
      memo[rel] = (ok and type(res) == "table") and res or uncertain_dep("扫描异常: " .. tostring(res))
    end
    return memo[rel]
  end

  function graph.closure(rel_file)
    local start_rel = normalize_rel(rel_file) or tostring(rel_file):gsub("\\", "/")
    local visited, stack = {}, { start_rel }
    local c = {
      client = false, gate = false, arena = false, server = false, common = false,
      native = starts(start_rel, "tests/native/"), uncertain = false, paths = visited,
    }
    while #stack > 0 do
      local cur = table.remove(stack)
      if not visited[cur] then
        visited[cur] = true
        c.client, c.server = c.client or starts(cur, "client/"), c.server or starts(cur, "server/")
        c.gate = c.gate or starts(cur, "server/gate/") or cur == "server/main.lua"
        c.arena, c.common = c.arena or starts(cur, "server/arena/"), c.common or starts(cur, "common/")
        local d = graph.direct(cur)
        if d.uncertain then c.uncertain, c.reason = true, c.reason or (cur .. ": " .. tostring(d.reason)) end
        for _, dep in ipairs(d.deps) do
          if not visited[dep] then stack[#stack + 1] = dep end
        end
      end
    end
    return c
  end
  return graph
end

local function get_graph(opts) return (opts and opts.graph) or M.new_graph((opts and opts.root) or ".") end
function M.closure(rel_file, opts) return get_graph(opts).closure(rel_file) end

-- 作用域匹配：full 全选；uncertain 闭包对任意作用域均 Fail-Closed 选入。
function M.matches_scope(c, scope)
  if type(c) ~= "table" or not VALID_SCOPES[scope] then return false end
  if scope == "full" or c.uncertain then return true end
  if scope == "client" then return c.client == true end
  if scope == "gate" then return c.gate == true or (c.client == true and c.server == true) end
  if scope == "arena" then return c.arena == true end
  return c.native == true
end

function M.filter_files(files, scope, opts)
  if not VALID_SCOPES[scope] then return nil, "未知作用域: " .. tostring(scope) end
  if scope == "full" then return { table.unpack(files) } end
  local graph, out = get_graph(opts), {}
  for _, file in ipairs(files) do
    if M.matches_scope(graph.closure(file), scope) then out[#out + 1] = file end
  end
  return out
end

local T3_PREFIXES = { ".github/", "common/", "data/", "types/", "tests/support/", "tests/native/slow/" }

local function is_forced_full(rel)
  if rel == ".busted" or rel == ".luacheckrc" or rel == ".emmyrc.json" or CORE_TOOLS[rel] then return true end
  for _, p in ipairs(T3_PREFIXES) do
    if starts(rel, p) or rel == p:sub(1, -2) then return true end
  end
  return false
end

local function t2_file_target(graph, rel)
  if starts(rel, "client/") and #rel > 7 then return "client" end
  if (starts(rel, "server/gate/") and #rel > 12) or rel == "server/main.lua" then return "gate" end
  if starts(rel, "server/arena/") and #rel > 13 then return "arena" end
  local owner = M.T2_UNIT_TEST_ALLOWLIST[rel]
  local c = owner and graph.closure(rel) or nil
  if not c or c.uncertain then return nil end
  local actual = (c.client and not c.server and "client") or (c.gate and not c.client and "gate")
    or (c.arena and not c.gate and not c.client and "arena") or nil
  return actual == owner and owner or nil
end

local function make_result(plan, reason)
  return {
    tier = plan.tier, scope = plan.scope, run_unit = plan.run_unit,
    native_mode = plan.native_mode, unit_shards = { table.unpack(plan.unit_shards) }, reason = reason,
  }
end

function M.is_valid_route(r)
  local exp = type(r) == "table" and M.ROUTES[r.tier] or nil
  if not exp or r.scope ~= exp.scope or r.native_mode ~= exp.native_mode then return false end
  if r.run_unit ~= exp.run_unit or type(r.unit_shards) ~= "table" or #r.unit_shards ~= #exp.unit_shards then
    return false
  end
  for i, v in ipairs(exp.unit_shards) do
    if r.unit_shards[i] ~= v then return false end
  end
  return type(r.reason) == "string" and r.reason ~= "" and not r.reason:find("[\r\n]")
end

-- 四级 Fail-Closed 分类纯函数：仅 PR 非空变更且全部命中同一白名单等级才裁剪，其余一律 T3。
function M.classify(event_name, changed_files, opts)
  local function t3(msg) return make_result(M.ROUTES.T3, msg) end
  if event_name ~= "pull_request" then return t3("非 PR 事件: " .. tostring(event_name)) end
  if type(changed_files) ~= "table" or #changed_files == 0 then return t3("变更列表为空") end
  local rels, docs, all_t1 = {}, 0, true
  for i = 1, #changed_files do
    local raw = changed_files[i]
    local rel = normalize_rel(raw)
    if not rel or raw:find("%c") then return t3("路径非法或越界") end
    if is_forced_full(rel) then return t3("触及强制全量路径") end
    if starts(rel, "docs/") or rel:match("%.md$") or starts(rel, "evidence/") then docs = docs + 1 end
    local is_t1 = (starts(rel, "tools/") and #rel > 6 and not CORE_TOOLS[rel])
      or (starts(rel, "tests/native/") and #rel > 13 and not starts(rel, "tests/native/slow/"))
    if not is_t1 then all_t1 = false end
    rels[i] = rel
  end
  if docs == #rels then return make_result(M.ROUTES.T0, "纯文档变更") end
  if docs > 0 then return t3("文档混改") end
  if all_t1 then return make_result(M.ROUTES.T1, "非核心 tools/native") end
  local graph = M.new_graph((opts and opts.root) or ".")
  local target = t2_file_target(graph, rels[1])
  for i = 2, #rels do
    if not target or t2_file_target(graph, rels[i]) ~= target then target = nil end
  end
  if target then return make_result(T2_PLAN[target], "单端 " .. target .. " 闭包") end
  return t3("跨等级或白名单外")
end

local function json_quote(s)
  return '"' .. tostring(s):gsub('[%z\1-\31\\"]', function(ch)
    if ch == "\\" then return "\\\\" end
    if ch == '"' then return '\\"' end
    return string.format("\\u%04x", string.byte(ch))
  end) .. '"'
end

local function fmt_route(r, tpl, q)
  return string.format(
    tpl, q(r.tier), q(r.scope), r.run_unit and "true" or "false",
    q(r.native_mode), table.concat(r.unit_shards, ","), #r.unit_shards, q(r.reason)
  )
end

local JSON_TPL = '{"tier":%s,"scope":%s,"run_unit":%s,"native_mode":%s,'
  .. '"unit_shards":[%s],"unit_shard_count":%d,"reason":%s}'
local GH_TPL = "tier=%s\nscope=%s\nrun_unit=%s\nnative_mode=%s\n"
  .. "unit_shards=[%s]\nunit_shard_count=%d\nreason=%s\n"

function M.encode_json_result(r) return fmt_route(r, JSON_TPL, json_quote) end

function M.usage()
  return "用法: lua tools/ci_scope.lua --event <事件> [--files-file <路径> | --files-nul <路径>]"
    .. " [--root <目录>] [--github-output <路径>]\n四级 Fail-Closed CI 路由，参数错误退 2。\n"
end

local function read_file_list(path, nul_mode)
  local body = path and read_text(path) or nil
  if not body or body == "" then return (not body and nul_mode) and nil or {} end
  local files = {}
  if nul_mode then
    for item in (body .. "\0"):gmatch("([^\0]*)\0") do files[#files + 1] = item end
    return files
  end
  for line in body:gmatch("[^\r\n]+") do
    local t = line:gsub("^%s+", ""):gsub("%s+$", "")
    if t ~= "" then files[#files + 1] = t end
  end
  return files
end

local CLI_OPTS = { event = true, files_file = true, files_nul = true, root = true, github_output = true }

function M.main(args)
  local function fail(code, msg)
    io.stderr:write("ci_scope: " .. msg .. "\n")
    return code
  end
  local opts, i = {}, 1
  while i <= #args do
    local a = args[i]
    if a == "--help" or a == "-h" then
      io.stdout:write(M.usage())
      return 0
    end
    local eq_k, eq_v = a:match("^%-%-([%w%-]+)=(.*)$")
    local key = (eq_k or (starts(a, "--") and a:sub(3) or "")):gsub("-", "_")
    if not CLI_OPTS[key] then return fail(2, "未知参数 " .. tostring(a)) end
    local val = eq_k and eq_v or args[i + 1]
    if val == nil or val == "" or (not eq_k and starts(val, "--")) then return fail(2, a .. " 缺值") end
    opts[key], i = val, i + (eq_k and 1 or 2)
  end
  if not opts.event then return fail(2, "必须指定 --event") end
  local files = read_file_list(opts.files_nul or opts.files_file, opts.files_nul ~= nil)
  local r = M.classify(opts.event, files, { root = opts.root or script_root or "." })
  if opts.github_output then
    local out = io.open(opts.github_output, "ab")
    if not out then return fail(1, "无法写入 " .. opts.github_output) end
    local ok_w = out:write(fmt_route(r, GH_TPL, function(s) return tostring(s):gsub("[\r\n]", " ") end))
    local ok_c = out:close()
    if not ok_w or not ok_c then return fail(1, "写入失败 " .. opts.github_output) end
  end
  io.stdout:write(M.encode_json_result(r) .. "\n")
  return 0
end

if type(arg) == "table" and type(arg[0]) == "string" and arg[0]:gsub("\\", "/"):match("tools/ci_scope%.lua$") then
  os.exit(M.main({ table.unpack(arg, 1, #arg) }))
end

return M
