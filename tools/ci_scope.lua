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
local lua_literal = require("tools.lua_literal")

local M = {}
local VALID_SCOPES = { full = true, client = true, gate = true, arena = true, native = true }

-- 测试执行、分桶与路由核心文件：改动它们必须走 T3 全量，不能走 T1 裁剪门禁。
local CORE_TOOLS = {
  ["tools/test.lua"] = true,
  ["tools/fast_runner.lua"] = true,
  ["tools/seam.lua"] = true,
  ["tools/test_cache.lua"] = true,
  ["tools/test_weights.lua"] = true,
  ["tools/ci_scope.lua"] = true,
  ["tools/cli.lua"] = true,
  ["tools/exit_code.lua"] = true,
}

local T2_PLAN = {
  client = { tier = "T2a", scope = "client", shards = { 1, 2 } },
  gate = { tier = "T2b", scope = "gate", shards = { 1, 2 } },
  arena = { tier = "T2c", scope = "arena", shards = { 1, 2, 3 } },
}
local T3_PLAN = { tier = "T3", scope = "full", shards = { 1, 2, 3, 4 } }

local BYTE_DASH = string.byte("-")
local BYTE_DQUOTE = string.byte('"')
local BYTE_SQUOTE = string.byte("'")
local BYTE_BACKSLASH = string.byte("\\")
local BYTE_LBRACKET = string.byte("[")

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

-- 词法扫描：把注释和字符串内容用空格掩码（保留换行与字节偏移），供精确查找加载调用点。
local function scan_lua(src)
  local both = {}
  local no_comments = {}
  local i, n = 1, #src
  local plain = 1
  local unclosed = false

  local function flush(upto)
    if upto >= plain then
      local text = src:sub(plain, upto)
      both[#both + 1] = text
      no_comments[#no_comments + 1] = text
    end
  end

  while i <= n do
    local b = src:byte(i)
    if b == BYTE_DASH and i < n and src:byte(i + 1) == BYTE_DASH then
      flush(i - 1)
      local eq = src:match("^%-%-%[(=*)%[", i)
      local e
      if eq ~= nil then
        local close = "]" .. eq .. "]"
        local _, found = src:find(close, i + 4 + #eq, true)
        if not found then unclosed = true end
        e = found or n
      else
        local nl = src:find("\n", i, true)
        e = nl and (nl - 1) or n
      end
      local raw = src:sub(i, e)
      local masked = raw:gsub("[^\n]", " ")
      both[#both + 1] = masked
      no_comments[#no_comments + 1] = masked
      i = e + 1
      plain = i
    elseif b == BYTE_DQUOTE or b == BYTE_SQUOTE then
      flush(i - 1)
      local j = i + 1
      local closed = false
      while j <= n do
        local sb = src:byte(j)
        if sb == BYTE_BACKSLASH then
          j = j + 2
        elseif sb == b then
          closed = true
          break
        else
          j = j + 1
        end
      end
      if not closed then unclosed = true end
      local stop = closed and j or n
      both[#both + 1] = src:sub(i, stop):gsub("[^\n]", " ")
      no_comments[#no_comments + 1] = src:sub(i, stop)
      i = stop + 1
      plain = i
    elseif b == BYTE_LBRACKET then
      local eq = src:match("^%[(=*)%[", i)
      if eq ~= nil then
        flush(i - 1)
        local close = "]" .. eq .. "]"
        local _, e = src:find(close, i + 2 + #eq, true)
        if not e then unclosed = true end
        local stop = e or n
        both[#both + 1] = src:sub(i, stop):gsub("[^\n]", " ")
        no_comments[#no_comments + 1] = src:sub(i, stop)
        i = stop + 1
        plain = i
      else
        i = i + 1
      end
    else
      i = i + 1
    end
  end
  flush(n)
  return { code = table.concat(both), noComments = table.concat(no_comments), unclosed = unclosed }
end

local function skip_lua_space(src, position)
  local _, last = src:find("^[ \t\r\n]*", position)
  return last + 1
end

local function read_static_string_literal(src, position)
  local first = src:byte(position)
  if first == BYTE_DQUOTE or first == BYTE_SQUOTE then
    local cursor = position + 1
    while cursor <= #src do
      local current = src:byte(cursor)
      if current == BYTE_BACKSLASH then
        cursor = cursor + 2
      elseif current == first then
        local decoded = lua_literal.decode_short_string(src:sub(position + 1, cursor - 1))
        if decoded == nil then return nil, position end
        return decoded, cursor + 1
      else
        cursor = cursor + 1
      end
    end
    return nil, position
  end
  local equals = src:match("^%[(=*)%[", position)
  if equals ~= nil then
    local close = "]" .. equals .. "]"
    local close_start, close_end = src:find(close, position + 2 + #equals, true)
    if close_start ~= nil then
      local value = src:sub(position + 2 + #equals, close_start - 1)
      if value:sub(1, 1) == "\n" then value = value:sub(2) end
      return value, close_end + 1
    end
  end
  return nil, position
end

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

local function is_global_name_at(code, first, last, name)
  local before = first > 1 and code:sub(first - 1, first - 1) or ""
  local after = code:sub(last + 1, last + 1)
  local owner_ok = before == "" or before:match("[%w_%.:]") == nil
  if before == "." and name == "require" then
    local prefix = code:sub(1, first - 1)
    local owner_start, owner = prefix:match("()([%a_][%w_]*)%s*%.$")
    owner_ok = owner == "_G" and (owner_start == 1 or prefix:sub(owner_start - 1, owner_start - 1):match("[%w_%.]") == nil)
  end
  return owner_ok and after:match("[%w_]") == nil
end

-- 提取单个文件的直接静态依赖：动态参数、拼接实参、无法定位模块或词法异常一律标 uncertain。
local function scan_direct_deps(root, _rel_file, src)
  local scanned = scan_lua(src)
  if scanned.unclosed then
    return { deps = {}, uncertain = true, reason = "字符串或块注释未闭合" }
  end
  local code, no_comments = scanned.code, scanned.noComments
  local deps = {}
  local seen = {}
  local uncertain = false
  local reason = nil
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

  local pos = 1
  while pos <= #code do
    local first, last, word = code:find("(%a+)", pos)
    if not first then break end
    pos = last + 1
    if (word == "require" or word == "loadfile" or word == "dofile") and is_global_name_at(code, first, last, word) then
      local p = skip_lua_space(no_comments, last + 1)
      local parenthesized = code:sub(p, p) == "("
      local literal_pos = parenthesized and skip_lua_space(no_comments, p + 1) or p
      local first_arg_char = no_comments:sub(literal_pos, literal_pos)
      local looks_call = parenthesized or first_arg_char == '"' or first_arg_char == "'"
        or no_comments:sub(literal_pos, literal_pos + 1):match("^%[=*%[") ~= nil
      if looks_call then
        local arg, next_position = read_static_string_literal(src, literal_pos)
        local static_call = false
        if arg ~= nil and next_position ~= nil then
          if parenthesized then
            local trailing = skip_lua_space(no_comments, next_position)
            local delim = no_comments:sub(trailing, trailing)
            static_call = delim == ")" or delim == ","
          else
            local _, h_last = no_comments:find("^[ \t]*", next_position)
            local after_ch = no_comments:sub(h_last + 1, h_last + 1)
            static_call = after_ch ~= "." and after_ch ~= ":"
          end
        end
        if not static_call or arg == nil then
          mark_uncertain("存在无法静态确定模块名的 " .. word .. " 调用")
        elseif word == "require" then
          local target = resolve_module(root, arg)
          if target then
            add_dep(target)
          else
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
  local graph = M.new_graph((opts and opts.root) or ".")
  local out = {}
  for _, file in ipairs(files) do
    local c = graph.closure(file)
    if M.matches_scope(c, scope) then out[#out + 1] = file end
  end
  return out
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

local function unit_test_owner(graph, rel)
  if not rel:match("^tests/unit/snake/[^/]+_test%.lua$") then return nil end
  local c = graph.closure(rel)
  if c.uncertain then return nil end
  if c.client and not c.server then return "client" end
  if c.gate and not c.client then return "gate" end
  if c.arena and not c.gate and not c.client then return "arena" end
  return nil
end

local function t2_file_target(graph, rel)
  if rel:sub(1, 7) == "client/" and #rel > 7 then return "client" end
  if rel:sub(1, 12) == "server/gate/" and #rel > 12 then return "gate" end
  if rel == "server/main.lua" then return "gate" end
  if rel:sub(1, 13) == "server/arena/" and #rel > 13 then return "arena" end
  return unit_test_owner(graph, rel)
end

local function make_result(plan, run_unit, native_mode, reason)
  return {
    tier = plan.tier,
    scope = plan.scope,
    run_unit = run_unit,
    native_mode = native_mode,
    unit_shards = plan.shards,
    reason = reason,
  }
end

local function t3_result(reason)
  return make_result(T3_PLAN, true, "native-with-slow", reason)
end

-- 四级 Fail-Closed 分类纯函数：仅 PR 非空变更且全部命中同一白名单等级才裁剪，其余一律 T3。
function M.classify(event_name, changed_files, opts)
  if event_name ~= "pull_request" then
    return t3_result("非 pull_request 事件（" .. tostring(event_name) .. "），按 T3 全量验证")
  end
  if type(changed_files) ~= "table" or #changed_files == 0 then
    return t3_result("变更文件列表为空或非法，Fail-Closed 走 T3 全量")
  end

  local rels = {}
  for i, raw in ipairs(changed_files) do
    local rel = normalize_rel(raw)
    if not rel then
      return t3_result("变更路径无法安全归一化或越界: " .. tostring(raw))
    end
    rels[i] = rel
  end

  local all_docs = true
  for _, rel in ipairs(rels) do
    if not is_docs_file(rel) then all_docs = false break end
  end
  if all_docs then
    return make_result({ tier = "T0", scope = "docs", shards = {} }, false, "docs-contract",
      "全部 " .. #rels .. " 个变更文件均命中纯文档白名单，走 T0 文档契约车道")
  end

  local all_t1 = true
  for _, rel in ipairs(rels) do
    if not is_t1_file(rel) then all_t1 = false break end
  end
  if all_t1 then
    return make_result({ tier = "T1", scope = "tools", shards = {} }, false, "native-with-slow",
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
      return make_result(plan, true, "native-only",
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
    "用法: lua tools/ci_scope.lua --event <事件名> [--files-file <路径>] [--github-output <路径>]",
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

function M.main(args)
  local opts = {}
  local i = 1
  while i <= #args do
    local a = args[i]
    if a == "--help" or a == "-h" then
      io.stdout:write(M.usage())
      return 0
    elseif a == "--event" or a == "--files-file" or a == "--github-output" then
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
      if (key ~= "event" and key ~= "files_file" and key ~= "github_output") or value == "" then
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

  local files = read_changed_files(opts.files_file)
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
    out:write(table.concat({
      "tier=" .. r.tier,
      "scope=" .. r.scope,
      "run_unit=" .. run_unit_str,
      "native_mode=" .. r.native_mode,
      "unit_shards=" .. shards_str,
      "unit_shard_count=" .. tostring(#r.unit_shards),
      "reason=" .. r.reason:gsub("[\r\n]", " "),
      "",
    }, "\n"))
    out:close()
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

