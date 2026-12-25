-- 四级 Fail-Closed 改动范围分类与静态 require 依赖闭包：仅供工具链与 CI 调度使用。
-- 作为脚本直接运行时也允许不经过 luarocks 的裸 Lua 5.4（scope Job 尚未安装工具链）。
local script_root = nil
if type(arg) == "table" and type(arg[0]) == "string" then
  local sdir = arg[0]:gsub("\\", "/"):match("^(.*)/ci_scope%.lua$")
  if sdir and sdir:sub(-5) == "tools" then script_root = sdir .. "/.." end
end
if script_root then
  package.path = script_root .. "/?.lua;" .. script_root .. "/?/init.lua;" .. package.path
end
local lua_scan = require("tools.lua_scan")

local function read_text(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local ok, body = pcall(function() return f:read("*a") end)
  f:close()
  if not ok or type(body) ~= "string" then return nil end
  return body
end

local function file_exists(path)
  local f = io.open(path, "rb")
  if not f then return false end
  f:close()
  return true
end

local M = {}
M.SCOPES = { "full", "client", "gate", "arena", "native" }
M.OUTPUT_KEYS = { "tier", "scope", "run_unit", "native_mode", "unit_shards", "unit_shard_count", "reason" }

local VALID_SCOPES = {}
for _, sc in ipairs(M.SCOPES) do VALID_SCOPES[sc] = true end

local function scope_list_pattern()
  return table.concat(M.SCOPES, "|")
end
M.scope_list_pattern = scope_list_pattern
M.scope_list_csv = function()
  return table.concat(M.SCOPES, ", ")
end

-- 测试执行、分桶与路由核心文件：改动它们必须走 T3 全量，不能走 T1 裁剪门禁。
local CORE_TOOLS = {
  ["tools/test.lua"] = true,
  ["tools/fast_runner.lua"] = true,
  ["tools/seam.lua"] = true,
  ["tools/test_cache.lua"] = true,
  ["tools/test_weights.lua"] = true,
  ["tools/ci_scope.lua"] = true,
  ["tools/lua_scan.lua"] = true,
  ["tools/cli.lua"] = true,
  ["tools/exit_code.lua"] = true,
}

-- 合法路由元组唯一真源：tier ↔ scope / run_unit / native_mode / unit_shards。
M.ROUTES = {
  T0 = { tier = "T0", scope = "docs", run_unit = false, native_mode = "docs-contract", unit_shards = {} },
  T1 = { tier = "T1", scope = "tools", run_unit = false, native_mode = "native-with-slow", unit_shards = {} },
  T2a = { tier = "T2a", scope = "client", run_unit = true, native_mode = "native-only", unit_shards = { 1, 2 } },
  T2b = { tier = "T2b", scope = "gate", run_unit = true, native_mode = "native-only", unit_shards = { 1, 2 } },
  T2c = { tier = "T2c", scope = "arena", run_unit = true, native_mode = "native-only", unit_shards = { 1, 2, 3 } },
  T3 = { tier = "T3", scope = "full", run_unit = true, native_mode = "native-with-slow", unit_shards = { 1, 2, 3, 4 } },
}
local T2_PLAN = { client = M.ROUTES.T2a, gate = M.ROUTES.T2b, arena = M.ROUTES.T2c }
local T3_PLAN = M.ROUTES.T3

local scan_lua = lua_scan.scan
local skip_lua_space = lua_scan.skip_space
local read_static_string_literal = lua_scan.read_string_literal

-- 归一化相对路径并解析点段；越出根目录或含绝对盘符时返回 nil（调用方按 Fail-Closed 处理）。
local function normalize_rel(path)
  if type(path) ~= "string" then return nil end
  local p = path:gsub("\\", "/")
  while p:sub(1, 2) == "./" do p = p:sub(3) end
  if p == "" or p:sub(1, 1) == "/" or p:match("^%a:") then return nil end
  local parts = {}
  for seg in p:gmatch("[^/]+") do
    if seg == ".." then
      if #parts == 0 then return nil end
      parts[#parts] = nil
    elseif seg ~= "." then
      parts[#parts + 1] = seg
    end
  end
  if #parts == 0 then return nil end
  return table.concat(parts, "/")
end

local function resolve_module(root, modname)
  if type(modname) ~= "string" or modname == "" then return nil end
  local norm = modname:gsub("\\", "/"):gsub("^%./", "")
  local dotted = norm:gsub("%.", "/")
  local candidates = { dotted .. ".lua", dotted .. "/init.lua" }
  if norm:match("%.lua$") then candidates[#candidates + 1] = norm end
  for _, cand in ipairs(candidates) do
    local rel = normalize_rel(cand)
    if rel and file_exists(root .. "/" .. rel) then return rel end
  end
  return nil
end

local function resolve_script_path(root, name)
  if type(name) ~= "string" or name == "" then return nil end
  local rel = normalize_rel(name)
  if rel and file_exists(root .. "/" .. rel) then return rel end
  return nil
end

local LOADERS = { require = true, dofile = true, loadfile = true }
local CODE_LOADERS = { load = true, loadstring = true }
local INTERESTING_WORDS = {
  require = true, dofile = true, loadfile = true,
  load = true, loadstring = true,
  _G = true, _ENV = true,
}
-- 这些工具链依赖由 CI 工具链安装，不是仓库内模块；同名仓库文件仍优先解析。
local EXTERNAL_MODULES = {
  lfs = true, dkjson = true, luacheck = true, ["luacheck.config"] = true,
  luassert = true, ["luassert.util"] = true, system = true,
}

-- 紧邻非空白字符为 . 或 : 且其前是表达式结尾（字母数字下划线、]、)、引号）才算成员访问；
-- 前一行以 ... 结尾不会误判为成员点号。
local function is_member_access(code, first)
  local pos = first - 1
  while pos >= 1 and code:sub(pos, pos):match("%s") do pos = pos - 1 end
  if pos < 1 then return false end
  local ch = code:sub(pos, pos)
  if ch ~= "." and ch ~= ":" then return false end
  local p2 = pos - 1
  while p2 >= 1 and code:sub(p2, p2):match("%s") do p2 = p2 - 1 end
  local prev = p2 >= 1 and code:sub(p2, p2) or ""
  return prev:match("%w") ~= nil or prev == "_" or prev == "]" or prev == ")" or prev == '"' or prev == "'"
end

-- 提取单个文件的直接静态依赖：动态参数、拼接实参、无法定位模块或词法异常一律标 uncertain。
local function scan_direct_deps(root, rel_file, src, depth)
  local scanned = scan_lua(src)
  if scanned.unclosed then
    return { deps = {}, uncertain = true, reason = "字符串或块注释未闭合" }
  end
  local code, no_comments = scanned.code, scanned.noComments
  local deps, seen = {}, {}
  local uncertain, reason = false, nil
  local function mark_uncertain(msg)
    uncertain = true
    reason = reason or msg
  end
  local function add_dep(rel)
    if not seen[rel] then
      seen[rel] = true
      deps[#deps + 1] = rel
    end
  end

  local shadowed = {}
  for name in code:gmatch("local%s+([%a_][%w_]*)%s*[,=]") do shadowed[name] = true end
  local aliases, alias_name_pos, alias_rhs_pos = {}, {}, {}
  for _, lname in ipairs({ "require", "loadfile", "dofile" }) do
    local init = 1
    while true do
      local a, b, name = code:find("local%s+([%a_][%w_]*)%s*=%s*" .. lname .. "%f[^%w_]", init)
      if not a then break end
      local first_tok = no_comments:match("^[ \t]*(%S)", b + 1)
      if first_tok ~= "(" and first_tok ~= "'" and first_tok ~= '"' and no_comments:find("^[ \t]*%[", b + 1) == nil then
        aliases[name] = lname
        shadowed[name] = true
        local _, name_last = code:find("local%s+" .. name, a)
        alias_name_pos[name_last - #name + 1] = true
        alias_rhs_pos[b - #lname + 1] = true
      end
      init = b + 1
    end
  end

  local function classify_call(loader_name, call_word, last_pos)
    local p = skip_lua_space(no_comments, last_pos + 1)
    local parenthesized = code:sub(p, p) == "("
    local literal_pos = parenthesized and skip_lua_space(no_comments, p + 1) or p
    local first_arg_char = no_comments:sub(literal_pos, literal_pos)
    local looks_call = parenthesized or first_arg_char == '"' or first_arg_char == "'"
      or no_comments:sub(literal_pos, literal_pos + 1):match("^%[=*%[") ~= nil
    if loader_name == "load" or loader_name == "loadstring" then
      local code_arg = looks_call and read_static_string_literal(src, literal_pos) or nil
      if code_arg ~= nil and (depth or 0) < 4 then
        local ok_inner, inner = pcall(scan_direct_deps, root, rel_file, code_arg, (depth or 0) + 1)
        if ok_inner and type(inner) == "table" then
          for _, dep in ipairs(inner.deps or {}) do add_dep(dep) end
          if inner.uncertain then mark_uncertain("load 代码块内存在动态加载: " .. call_word) end
        else
          mark_uncertain("load 代码块扫描异常: " .. call_word)
        end
      else
        mark_uncertain("load 代码字符串非静态字面量: " .. call_word)
      end
      return
    end
    if not looks_call then
      mark_uncertain("加载器被用作函数值传递或赋别名: " .. call_word)
      return
    end
    local arg, next_position = read_static_string_literal(src, literal_pos)
    local static_call = false
    if arg ~= nil and next_position ~= nil then
      if parenthesized then
        local trailing = skip_lua_space(no_comments, next_position)
        local delim = no_comments:sub(trailing, trailing)
        static_call = delim == ")" or delim == ","
        if delim == ")" then
          local after_close = skip_lua_space(no_comments, trailing + 1)
          if no_comments:sub(after_close, after_close) == "(" then static_call = false end
        end
      else
        local _, h_last = no_comments:find("^[ \t]*", next_position)
        local after_ch = no_comments:sub(h_last + 1, h_last + 1)
        static_call = after_ch ~= "." and after_ch ~= ":" and after_ch ~= "("
      end
    end
    if not static_call or arg == nil then
      mark_uncertain("存在无法静态确定模块名的 " .. call_word .. " 调用")
      return
    end
    if loader_name == "require" then
      local target = resolve_module(root, arg)
      if target then
        add_dep(target)
      elseif not EXTERNAL_MODULES[arg] then
        mark_uncertain("静态模块无法定位: " .. arg)
      end
    else
      local target = resolve_script_path(root, arg)
      if target then
        add_dep(target)
      else
        mark_uncertain("加载脚本路径不存在或越界: " .. arg)
      end
    end
  end

  local pos = 1
  while pos <= #code do
    local first, last, word = code:find("([%a_][%w_]*)", pos)
    if not first then break end
    pos = last + 1
    if INTERESTING_WORDS[word] or aliases[word] then
      local is_member = is_member_access(code, first)
      if not is_member and aliases[word] and not alias_name_pos[first] then
        classify_call(aliases[word], word, last)
      elseif not is_member and (word == "_G" or word == "_ENV") then
        local p = skip_lua_space(no_comments, last + 1)
        local ch = no_comments:sub(p, p)
        if ch == "." then
          local member = code:match("^%.%s*([%a_][%w_]*)", p)
          if LOADERS[member] then mark_uncertain("间接访问加载器: " .. word .. "." .. member) end
        elseif ch == "[" then
          local key = read_static_string_literal(src, skip_lua_space(no_comments, p + 1))
          if key == nil or LOADERS[key] then mark_uncertain("动态索引 _G/_ENV 加载器") end
        else
          mark_uncertain("环境表作为值传递: " .. word)
        end
      elseif not is_member and LOADERS[word] and not shadowed[word] and not alias_rhs_pos[first] then
        classify_call(word, word, last)
      elseif not is_member and CODE_LOADERS[word] and not shadowed[word] then
        classify_call(word, word, last)
      end
    end
  end
  return { deps = deps, uncertain = uncertain, reason = reason }
end

-- 创建绑定仓库根的依赖图实例，闭包与单文件分析在实例内记忆化；跨次调用不共享旧缓存。
function M.new_graph(root)
  local base = (root or "."):gsub("\\", "/"):gsub("/+$", "")
  if base == "" then base = "." end
  local memo = {}
  local graph = { root = base }

  function graph.direct(rel_file)
    local rel = normalize_rel(rel_file) or tostring(rel_file)
    local hit = memo[rel]
    if hit ~= nil then return hit end
    local entry
    local src = read_text(base .. "/" .. rel)
    if not src then
      entry = { deps = {}, uncertain = true, reason = "无法读取文件 " .. rel }
    else
      local ok, res = pcall(scan_direct_deps, base, rel, src)
      if ok and type(res) == "table" then
        entry = res
      else
        entry = { deps = {}, uncertain = true, reason = "词法扫描异常: " .. tostring(res) }
      end
    end
    memo[rel] = entry
    return entry
  end

  function graph.closure(rel_file)
    local start_rel = normalize_rel(rel_file) or tostring(rel_file):gsub("\\", "/")
    local visited = {}
    local stack = { start_rel }
    local c = {
      client = false, gate = false, arena = false, server = false, common = false,
      native = start_rel:sub(1, 13) == "tests/native/",
      uncertain = false, paths = visited, reason = nil,
    }
    while #stack > 0 do
      local cur = stack[#stack]
      stack[#stack] = nil
      if not visited[cur] then
        visited[cur] = true
        if cur:sub(1, 7) == "client/" then c.client = true end
        if cur:sub(1, 7) == "server/" then c.server = true end
        if cur:sub(1, 12) == "server/gate/" or cur == "server/main.lua" then c.gate = true end
        if cur:sub(1, 13) == "server/arena/" then c.arena = true end
        if cur:sub(1, 7) == "common/" then c.common = true end
        local d = graph.direct(cur)
        if d.uncertain then
          c.uncertain = true
          c.reason = c.reason or (cur .. ": " .. tostring(d.reason or "依赖不确定"))
        end
        for _, dep in ipairs(d.deps) do
          if not visited[dep] then stack[#stack + 1] = dep end
        end
      end
    end
    return c
  end

  return graph
end

function M.closure(rel_file, opts)
  local o = opts or {}
  local graph = o.graph or M.new_graph(o.root or ".")
  return graph.closure(rel_file)
end

-- 作用域匹配：full 全选；任一作用域对 uncertain 闭包均 Fail-Closed 选入。
-- gate 触及门面或客户端与服务端跨端；client 触及客户端；arena 触及战场目录（纯客户端不含服务端战场目录）。
function M.matches_scope(closure, scope)
  if type(closure) ~= "table" or not VALID_SCOPES[scope] then return false end
  if scope == "full" then return true end
  if closure.uncertain then return true end
  if scope == "client" then
    return closure.client == true
  elseif scope == "gate" then
    return closure.gate == true or (closure.client == true and closure.server == true)
  elseif scope == "arena" then
    return closure.arena == true
  end
  return closure.native == true
end

-- 按作用域过滤已发现的测试文件列表（保持输入顺序，供先缩全集再做全局分桶）。
function M.filter_files(files, scope, opts)
  if not VALID_SCOPES[scope] then return nil, "未知作用域: " .. tostring(scope) end
  if scope == "full" then
    local copy = {}
    for i, f in ipairs(files) do copy[i] = f end
    return copy
  end
  local graph = (opts and opts.graph) or M.new_graph((opts and opts.root) or ".")
  local out = {}
  for _, file in ipairs(files) do
    local c = graph.closure(file)
    if M.matches_scope(c, scope) then out[#out + 1] = file end
  end
  return out
end

local T3_PREFIXES = { ".github/", "common/", "data/", "types/", "tests/support/", "tests/native/slow/" }
local function is_forced_full(rel)
  if rel == ".busted" or rel == ".luacheckrc" or rel == ".emmyrc.json" or CORE_TOOLS[rel] then return true end
  for _, prefix in ipairs(T3_PREFIXES) do
    if rel:sub(1, #prefix) == prefix or rel == prefix:sub(1, -2) then return true end
  end
  return false
end

local function is_docs_file(rel)
  return rel:sub(1, 5) == "docs/" or rel:match("%.md$") ~= nil or rel:sub(1, 9) == "evidence/"
end

local function is_t1_file(rel)
  if rel:sub(1, 6) == "tools/" and #rel > 6 then
    return not CORE_TOOLS[rel]
  end
  if rel:sub(1, 13) == "tests/native/" and #rel > 13 then
    return rel:sub(1, 18) ~= "tests/native/slow/"
  end
  return false
end

-- 显式可审查的 T2 纯单端单测白名单：修改未列入白名单或跨端单测一律走 T3，
-- 避免改动测试自身时因改动后的 require 闭包漂移而降级到被裁剪车道。
M.T2_UNIT_TEST_ALLOWLIST = {
  ["tests/unit/snake/arena_view_projection_test.lua"] = "client",
  ["tests/unit/snake/arena_view_session_test.lua"] = "client",
  ["tests/unit/snake/client_input_test.lua"] = "client",
  ["tests/unit/snake/color_host_test.lua"] = "client",
  ["tests/unit/snake/color_panel_test.lua"] = "client",
  ["tests/unit/snake/gm_panel_test.lua"] = "client",
  ["tests/unit/snake/hud_host_test.lua"] = "client",
  ["tests/unit/snake/hud_panel_test.lua"] = "client",
  ["tests/unit/snake/layout_util_test.lua"] = "client",
  ["tests/unit/snake/leaderboard_host_test.lua"] = "client",
  ["tests/unit/snake/leaderboard_panel_test.lua"] = "client",
  ["tests/unit/snake/revive_host_test.lua"] = "client",
  ["tests/unit/snake/revive_panel_test.lua"] = "client",
  ["tests/unit/snake/ui_contract_guard_test.lua"] = "client",
  ["tests/unit/snake/visual_feedback_test.lua"] = "client",
  ["tests/unit/snake/gm_authority_test.lua"] = "gate",
  ["tests/unit/snake/host_persistence_queue_test.lua"] = "gate",
  ["tests/unit/snake/host_purchase_timeout_test.lua"] = "gate",
  ["tests/unit/snake/host_session_test.lua"] = "gate",
  ["tests/unit/snake/persistence_test.lua"] = "gate",
  ["tests/unit/snake/purchase_test.lua"] = "gate",
  ["tests/unit/snake/absorption_test.lua"] = "arena",
  ["tests/unit/snake/area_skills_test.lua"] = "arena",
  ["tests/unit/snake/attributes_test.lua"] = "arena",
  ["tests/unit/snake/auto_turret_test.lua"] = "arena",
  ["tests/unit/snake/collision_test.lua"] = "arena",
  ["tests/unit/snake/disguise_mine_test.lua"] = "arena",
  ["tests/unit/snake/drop_pool_test.lua"] = "arena",
  ["tests/unit/snake/mud_swamp_test.lua"] = "arena",
  ["tests/unit/snake/natural_spawn_test.lua"] = "arena",
  ["tests/unit/snake/npc_ai_test.lua"] = "arena",
  ["tests/unit/snake/npc_test.lua"] = "arena",
  ["tests/unit/snake/r5_phase_boundary_test.lua"] = "arena",
  ["tests/unit/snake/r6_phase_boundary_test.lua"] = "arena",
  ["tests/unit/snake/r7_phase_boundary_test.lua"] = "arena",
  ["tests/unit/snake/revive_shop_test.lua"] = "arena",
  ["tests/unit/snake/revive_test.lua"] = "arena",
  ["tests/unit/snake/scalpel_test.lua"] = "arena",
  ["tests/unit/snake/server_core_test.lua"] = "arena",
  ["tests/unit/snake/skills_test.lua"] = "arena",
  ["tests/unit/snake/tick_timers_test.lua"] = "arena",
}

local function unit_test_owner(graph, rel)
  local static_owner = M.T2_UNIT_TEST_ALLOWLIST[rel]
  if not static_owner then return nil end
  local c = graph.closure(rel)
  if c.uncertain then return nil end
  local closure_owner = nil
  if c.client and not c.server then closure_owner = "client"
  elseif c.gate and not c.client then closure_owner = "gate"
  elseif c.arena and not c.gate and not c.client then closure_owner = "arena" end
  if closure_owner ~= static_owner then return nil end
  return static_owner
end

local function t2_file_target(graph, rel)
  if rel:sub(1, 7) == "client/" and #rel > 7 then return "client" end
  if rel:sub(1, 12) == "server/gate/" and #rel > 12 then return "gate" end
  if rel == "server/main.lua" then return "gate" end
  if rel:sub(1, 13) == "server/arena/" and #rel > 13 then return "arena" end
  return unit_test_owner(graph, rel)
end

local function make_result(plan, reason)
  local shards = {}
  for i, v in ipairs(plan.unit_shards) do shards[i] = v end
  return {
    tier = plan.tier,
    scope = plan.scope,
    run_unit = plan.run_unit,
    native_mode = plan.native_mode,
    unit_shards = shards,
    reason = reason,
  }
end

function M.is_valid_route(r)
  if type(r) ~= "table" then return false end
  local expected = M.ROUTES[r.tier]
  if not expected or r.scope ~= expected.scope or r.native_mode ~= expected.native_mode
    or r.run_unit ~= expected.run_unit then
    return false
  end
  local shards = type(r.unit_shards) == "table" and r.unit_shards or nil
  if not shards or #shards ~= #expected.unit_shards then return false end
  for i, v in ipairs(expected.unit_shards) do if shards[i] ~= v then return false end end
  return type(r.reason) == "string" and r.reason ~= "" and r.reason:find("[\r\n]") == nil
end

local function t3_result(reason)
  return make_result(T3_PLAN, reason)
end

-- 四级 Fail-Closed 分类纯函数：仅 PR 非空变更且全部命中同一白名单等级才裁剪，其余一律 T3。
function M.classify(event_name, changed_files, opts)
  if event_name ~= "pull_request" then
    return t3_result("非 pull_request 事件（" .. tostring(event_name) .. "），按 T3 全量验证")
  end
  if type(changed_files) ~= "table" or #changed_files == 0 then
    return t3_result("变更文件列表为空或非法，Fail-Closed 走 T3 全量")
  end

  local rels, docs = {}, 0
  for i = 1, #changed_files do
    local raw = changed_files[i]
    local rel = normalize_rel(raw)
    if not rel or raw:find("%c") then
      return t3_result("变更路径无法安全归一化或越界")
    end
    if is_forced_full(rel) then return t3_result("变更触及强制全量路径，走 T3 全量") end
    if is_docs_file(rel) then docs = docs + 1 end
    rels[i] = rel
  end

  if docs == #rels then
    return make_result(M.ROUTES.T0,
      "全部 " .. #rels .. " 个变更文件均命中纯文档白名单，走 T0 文档契约车道")
  end

  if docs > 0 then return t3_result("文档与其他等级混改，走 T3 全量") end

  local all_t1 = true
  for _, rel in ipairs(rels) do
    if not is_t1_file(rel) then all_t1 = false break end
  end
  if all_t1 then
    return make_result(M.ROUTES.T1,
      "全部 " .. #rels .. " 个变更文件均落在非核心 tools 或 tests/native（不含 slow），走 T1 工具门禁")
  end

  local graph = M.new_graph((opts and opts.root) or ".")
  for _, target in ipairs({ "client", "gate", "arena" }) do
    local all_match = true
    for _, rel in ipairs(rels) do
      if t2_file_target(graph, rel) ~= target then
        all_match = false
        break
      end
    end
    if all_match then
      local plan = T2_PLAN[target]
      return make_result(plan,
        "全部 " .. #rels .. " 个变更文件均归属 " .. target .. " 单端闭包，走 " .. plan.tier)
    end
  end

  return t3_result("变更集合跨等级、触及共享核心/配置或白名单外路径，兜底 T3 全量")
end

-- 纯标准库 JSON 字符串编码，避免在裸 lua5.4 环境依赖 luarocks 的 dkjson。
local function json_quote(s)
  local escaped = tostring(s):gsub('[%z\1-\31\\"]', function(ch)
    if ch == "\\" then return "\\\\" end
    if ch == '"' then return '\\"' end
    return string.format("\\u%04x", string.byte(ch))
  end)
  return '"' .. escaped .. '"'
end

local function json_shards(shards)
  local parts = {}
  for i, n in ipairs(shards) do parts[i] = tostring(n) end
  return "[" .. table.concat(parts, ",") .. "]"
end

function M.encode_json_result(r)
  return table.concat({
    '{"tier":', json_quote(r.tier),
    ',"scope":', json_quote(r.scope),
    ',"run_unit":', r.run_unit and "true" or "false",
    ',"native_mode":', json_quote(r.native_mode),
    ',"unit_shards":', json_shards(r.unit_shards),
    ',"unit_shard_count":', tostring(#r.unit_shards),
    ',"reason":', json_quote(r.reason),
    "}",
  })
end

function M.usage()
  return table.concat({
    "用法: lua tools/ci_scope.lua --event <事件名> [--files-file <路径> | --files-nul <路径>] [--root <目录>] [--github-output <路径>]",
    "",
    "按四级 Fail-Closed 规则计算 CI 路由：stdout 输出 JSON，可选向 GITHUB_OUTPUT 追加键值对。",
    "非 PR、空文件列表或读取失败均安全降级为 T3 full。参数错误退出码 2。",
  }, "\n") .. "\n"
end

local function read_changed_files(path)
  if not path then return {} end
  local f = io.open(path, "rb")
  if not f then return {} end
  local body = f:read("*a")
  f:close()
  local files = {}
  for line in tostring(body or ""):gmatch("([^\n]*)\n?") do
    local trimmed = line:gsub("\r$", ""):gsub("^%s+", ""):gsub("%s+$", "")
    if trimmed ~= "" then files[#files + 1] = trimmed end
  end
  return files
end

-- NUL 分隔二进制清单：不按换行拆分、不裁剪首尾空格，保留文件名原貌供 classify 校验。
local function read_nul_files(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local ok, body = pcall(function() return f:read("*a") end)
  f:close()
  if not ok or type(body) ~= "string" then return nil end
  if body == "" then return {} end
  local files, start_pos = {}, 1
  while true do
    local z = body:find("\0", start_pos, true)
    if not z then
      files[#files + 1] = body:sub(start_pos)
      break
    end
    files[#files + 1] = body:sub(start_pos, z - 1)
    start_pos = z + 1
  end
  return files
end

function M.main(args)
  local opts = {}
  local i = 1
  while i <= #args do
    local a = args[i]
    if a == "--help" or a == "-h" then
      io.stdout:write(M.usage())
      return 0
    elseif a == "--event" or a == "--files-file" or a == "--files-nul" or a == "--root" or a == "--github-output" then
      local value = args[i + 1]
      if value == nil or value:sub(1, 2) == "--" then
        io.stderr:write("ci_scope: " .. a .. " 后面缺少参数值\n")
        return 2
      end
      opts[a:sub(3):gsub("-", "_")] = value
      i = i + 2
    elseif a:match("^%-%-[%w%-]+=") then
      local key, value = a:match("^%-%-([%w%-]+)=(.*)$")
      key = key:gsub("-", "_")
      if (key ~= "event" and key ~= "files_file" and key ~= "files_nul" and key ~= "root" and key ~= "github_output")
        or value == "" then
        io.stderr:write("ci_scope: 未知或空值参数 " .. a .. "\n")
        return 2
      end
      opts[key] = value
      i = i + 1
    else
      io.stderr:write("ci_scope: 未知参数 " .. tostring(a) .. "\n")
      return 2
    end
  end

  if not opts.event or opts.event == "" then
    io.stderr:write("ci_scope: 必须指定 --event 事件名\n")
    return 2
  end

  local files = opts.files_nul and read_nul_files(opts.files_nul) or read_changed_files(opts.files_file)
  local root = opts.root or script_root or "."
  local r = M.classify(opts.event, files, { root = root })
  local run_unit_str = r.run_unit and "true" or "false"
  local shards_str = json_shards(r.unit_shards)

  if opts.github_output then
    local out = io.open(opts.github_output, "ab")
    if not out then
      io.stderr:write("ci_scope: 无法写入 --github-output 文件 " .. opts.github_output .. "\n")
      return 1
    end
    local text = table.concat({
      "tier=" .. r.tier,
      "scope=" .. r.scope,
      "run_unit=" .. run_unit_str,
      "native_mode=" .. r.native_mode,
      "unit_shards=" .. shards_str,
      "unit_shard_count=" .. tostring(#r.unit_shards),
      "reason=" .. r.reason:gsub("[\r\n]", " "),
      "",
    }, "\n")
    local ok_write = out:write(text)
    local ok_close = out:close()
    if not ok_write or not ok_close then
      io.stderr:write("ci_scope: 写入 --github-output 文件失败 " .. opts.github_output .. "\n")
      return 1
    end
  end

  io.stdout:write(M.encode_json_result(r) .. "\n")
  return 0
end

local invoked_as_script = type(arg) == "table" and type(arg[0]) == "string"
  and arg[0]:gsub("\\", "/"):match("tools/ci_scope%.lua$") ~= nil
if invoked_as_script then
  local script_args = {}
  for idx = 1, #arg do script_args[idx] = arg[idx] end
  os.exit(M.main(script_args))
end

return M
