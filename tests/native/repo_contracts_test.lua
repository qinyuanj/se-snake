-- 仓库机械契约：只验证通用的工程结构与边界，不引用任何业务模块或业务符号。
local lfs = require("lfs")
local json = require("dkjson")
local sha256 = require("tools.sha256")
local lua_literal = require("tools.lua_literal")
local lua_scan = require("tools.lua_scan")

local textCache = {}
local scan_lua = lua_scan.scan
local skip_lua_space = lua_scan.skip_space
local read_static_string_literal = lua_scan.read_string_literal
local decode_short_string = lua_literal.decode_short_string

local function read_text(path)
  local cached = textCache[path]
  if cached ~= nil then
    return cached
  end
  local f, err = io.open(path, "rb")
  assert(f, "无法读取文件 " .. path .. ": " .. tostring(err))
  local content = f:read("*a")
  f:close()
  textCache[path] = content
  return content
end

local function find_static_requires(src)
  local scanned = scan_lua(src)
  local code = scanned.code
  local no_comments = scanned.noComments
  local requires = {}
  local position = 1
  while true do
    local first, last = code:find("require", position, true)
    if first == nil then
      break
    end
    local before = first > 1 and code:sub(first - 1, first - 1) or ""
    local after = code:sub(last + 1, last + 1)
    local is_global_require = false
    if before == "." then
      local prefix = code:sub(1, first - 1)
      local owner_start, owner = prefix:match("()([%a_][%w_]*)%s*%.$")
      is_global_require = owner == "_G"
        and (owner_start == 1 or prefix:sub(owner_start - 1, owner_start - 1):match("[%w_%.]") == nil)
    end
    if (before:match("[%w_%.]") == nil or is_global_require) and after:match("[%w_]") == nil then
      local literal_position = skip_lua_space(no_comments, last + 1)
      local parenthesized = code:sub(literal_position, literal_position) == "("
      if parenthesized then
        literal_position = skip_lua_space(no_comments, literal_position + 1)
      end
      local module_name, next_position = read_static_string_literal(src, literal_position)
      if module_name ~= nil then
        local trailing = skip_lua_space(no_comments, next_position)
        local static_call = true
        if parenthesized then
          local delimiter = no_comments:sub(trailing, trailing)
          static_call = delimiter == ")" or delimiter == ","
        end
        if static_call then
          requires[#requires + 1] = module_name
        end
      end
    end
    position = last + 1
  end
  return requires
end

local function walk_files_recursive(root, opts)
  opts = opts or {}
  local out = {}
  local function visit(path)
    local attr = lfs.attributes(path)
    if not attr then
      return
    end
    if attr.mode == "file" then
      local name = path:match("[^/]+$")
      if not opts.extension or name:match(opts.extension) then
        if opts.relative_to then
          out[#out + 1] = path:sub(#opts.relative_to + 2)
        else
          out[#out + 1] = path
        end
      end
      return
    end
    if attr.mode ~= "directory" then
      return
    end
    for entry in lfs.dir(path) do
      if entry ~= "." and entry ~= ".." then
        visit(path .. "/" .. entry)
      end
    end
  end
  visit(root)
  table.sort(out)
  return out
end

local function list_lua_files_recursive(root)
  return walk_files_recursive(root, { extension = "%.lua$" })
end

local SANDBOX_LIBRARIES = { "os", "io", "package", "debug" }
local UTF8_BOM = string.char(239, 187, 191)

local function find_sandbox_library_violations(path, src)
  local scanned = scan_lua(src)
  local violations = {}
  for _, lib in ipairs(SANDBOX_LIBRARIES) do
    if scanned.code:find("%f[%w_]" .. lib .. "%s*%.") then
      violations[#violations + 1] = path .. ": 禁止调用沙箱裁剪库 " .. lib
    end
    if scanned.noComments:find('require%s*%(?%s*["\']' .. lib .. '["\']') then
      violations[#violations + 1] = path .. ": 禁止 require 沙箱裁剪库 " .. lib
    end
  end
  return violations
end

-- 宿主适配层禁止用 type(...) 与 "userdata" 比较做引擎对象白名单（SE 重写 type 后返回类名）。
-- 通过 code（注释与字符串均已等长遮蔽）定位 type() 调用与比较符，避免注释或字符串文本误报。
local function find_engine_type_userdata_violations(path, src)
  local scanned = scan_lua(src)
  local code = scanned.code
  local no_comments = scanned.noComments
  local violations = {}
  for start_pos, end_pos in code:gmatch("()type%s*%b()%s*[~=]=?()") do
    local before = start_pos > 1 and code:sub(start_pos - 1, start_pos - 1) or ""
    local lit_pos = skip_lua_space(no_comments, end_pos)
    local literal = read_static_string_literal(no_comments, lit_pos)
    if before:match("[%w_%.:]") == nil and literal == "userdata" then
      violations[#violations + 1] = path .. ": 禁止以 type(...) 与 \"userdata\" 比较过滤引擎对象"
    end
  end
  for op_pos, type_pos in code:gmatch("()[~=]=?%s*()type%s*%b()") do
    local before_type = type_pos > 1 and code:sub(type_pos - 1, type_pos - 1) or ""
    local head = no_comments:sub(1, op_pos - 1)
    if before_type:match("[%w_%.:]") == nil and head:match("(['\"])userdata%1%s*$") ~= nil then
      violations[#violations + 1] = path .. ": 禁止以 \"userdata\" 与 type(...) 比较过滤引擎对象"
    end
  end
  return violations
end

local function collect_host_adapter_lua_files()
  local files = {}
  for _, root in ipairs({ "client/gate", "server/gate" }) do
    for _, path in ipairs(list_lua_files_recursive(root)) do
      if not path:match("/packages/") and not path:match("/_trigger/") then
        files[#files + 1] = path
      end
    end
  end
  table.sort(files)
  return files
end

-- 子进程可见窗口机械契约（Issue #136）：PowerShell Start-Process 默认 ShellExecute 会触发
-- Windows 11 默认终端委派弹出可见 Windows Terminal 窗口，必须显式 -WindowStyle Hidden 或 -NoNewWindow。
-- 本文件含负例样本字面量，与 SPOKE_SCAN_EXCLUDED 同理跳过全仓字面量扫描，改由正负例自测覆盖。
local START_PROCESS_SCAN_EXCLUDED = { ["tests/native/repo_contracts_test.lua"] = true }
local START_PROCESS_EXEMPT_MARKER = "allow%-visible%-start%-process:%s*%S"

-- 将 PowerShell 注释与（可选）字符串字面量等长替换为空格（保留换行），避免注释或引号内的伪参数误判。
local function mask_powershell_noncode(text, mask_strings)
  local out = {}
  local i, n = 1, #text
  local plain = 1

  local function emit_masked(from_idx, to_idx)
    out[#out + 1] = text:sub(from_idx, to_idx):gsub("[^\n]", " ")
  end

  while i <= n do
    local two = text:sub(i, i + 1)
    local b = text:byte(i)
    if two == "<#" then
      out[#out + 1] = text:sub(plain, i - 1)
      local _, close_end = text:find("#>", i + 2, true)
      local stop = close_end or n
      emit_masked(i, stop)
      i = stop + 1
      plain = i
    elseif b == 35 then -- 注释符 #
      out[#out + 1] = text:sub(plain, i - 1)
      local nl = text:find("\n", i, true)
      local stop = nl and (nl - 1) or n
      emit_masked(i, stop)
      i = stop + 1
      plain = i
    elseif mask_strings and b == 39 then -- 单引号字符串，两个单引号为转义
      out[#out + 1] = text:sub(plain, i - 1)
      local j = i + 1
      while j <= n do
        if text:byte(j) == 39 then
          if text:byte(j + 1) == 39 then
            j = j + 2
          else
            break
          end
        else
          j = j + 1
        end
      end
      local stop = j <= n and j or n
      emit_masked(i, stop)
      i = stop + 1
      plain = i
    elseif mask_strings and b == 34 then -- 双引号字符串，反引号为转义前缀
      out[#out + 1] = text:sub(plain, i - 1)
      local j = i + 1
      while j <= n do
        local cj = text:byte(j)
        if cj == 96 then
          j = j + 2
        elseif cj == 34 then
          break
        else
          j = j + 1
        end
      end
      local stop = j <= n and j or n
      emit_masked(i, stop)
      i = stop + 1
      plain = i
    else
      i = i + 1
    end
  end
  out[#out + 1] = text:sub(plain, n)
  return table.concat(out)
end

local function split_lines(text)
  local lines = {}
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    lines[#lines + 1] = line
  end
  return lines
end

local function find_ps_start_process_violations(label, src)
  local joined = src:gsub("\r\n", "\n"):gsub("`[ \t]*\n", " ")
  local code_lines = split_lines(mask_powershell_noncode(joined, true))
  local raw_lines = split_lines(joined)
  local violations = {}

  for line_no, line in ipairs(code_lines) do
    local c = line:lower()
    if c:find("start-process", 1, true) then
      local exempt = raw_lines[line_no]:lower():find(START_PROCESS_EXEMPT_MARKER) ~= nil
      local pos = 1
      while true do
        local s, e = c:find("start-process", pos, true)
        if s == nil then break end
        local before = s > 1 and c:sub(s - 1, s - 1) or ""
        local after = c:sub(e + 1, e + 1)
        if before:match("[%w_%-]") == nil and after:match("[%w_%-]") == nil then
          local stop = c:find("[;|]", e + 1)
          local seg = c:sub(e + 1, stop and (stop - 1) or #c)
          local has_hidden = seg:find("%-windowstyle%s+hidden%f[^%a]") ~= nil
            or seg:find("%-windowstyle%s*=%s*hidden%f[^%a]") ~= nil
            or seg:find("%-nonewwindow%f[^%a]") ~= nil
          if not has_hidden and not exempt then
            violations[#violations + 1] = string.format(
              "%s:%d: Start-Process 必须带 -WindowStyle Hidden（或 -NoNewWindow）", label, line_no
            )
          end
        end
        pos = e + 1
      end
    end
  end
  return violations
end

local function find_start_process_violations(path, src)
  if path:match("%.ps1$") or path:match("%.psm1$") then
    return find_ps_start_process_violations(path, src)
  end
  local violations = {}
  for _, literal in ipairs(scan_lua(src).literals) do
    if literal:lower():find("start-process", 1, true) then
      for _, message in ipairs(find_ps_start_process_violations(path, literal)) do
        violations[#violations + 1] = message
      end
    end
  end
  return violations
end

local function should_scan_start_process(path)
  local in_root = path:match("^tools/") ~= nil or path:match("^tests/") ~= nil
  local right_ext = path:match("%.lua$") ~= nil or path:match("%.ps1$") ~= nil or path:match("%.psm1$") ~= nil
  return in_root and right_ext and not path:match("/packages/") and START_PROCESS_SCAN_EXCLUDED[path] == nil
end

local function collect_start_process_violations()
  local files = {}
  for _, root in ipairs({ "tools", "tests" }) do
    for _, path in ipairs(walk_files_recursive(root)) do
      if should_scan_start_process(path) then
        files[#files + 1] = path
      end
    end
  end
  local violations = {}
  for _, path in ipairs(files) do
    for _, message in ipairs(find_start_process_violations(path, read_text(path))) do
      violations[#violations + 1] = message
    end
  end
  table.sort(violations)
  return files, violations
end

local function find_text_format_violations(path, content)
  local violations = {}
  if content:sub(1, 3) == UTF8_BOM then
    violations[#violations + 1] = path .. ": 不得包含 UTF-8 BOM"
  end
  if content:find(string.char(13), 1, true) then
    violations[#violations + 1] = path .. ": 必须使用 LF，不得包含 CR 或 CRLF"
  end
  return violations
end

local OLD_PROJECT_CODENAME = "se" .. "-snake"
local NEW_PROJECT_CODENAME = OLD_PROJECT_CODENAME .. "100"
local NEW_PROJECT_CODENAME_PATTERN = NEW_PROJECT_CODENAME:gsub("%-", "%%-")
local CODENAME_GUARD_SELF_PATH = "tests/native/repo_contracts_test.lua"

local function find_legacy_codename_violations(path, content)
  local stripped = content:gsub(NEW_PROJECT_CODENAME_PATTERN, " ")
  if stripped:find(OLD_PROJECT_CODENAME, 1, true) ~= nil then
    return { path .. ": 不得残留旧工程代号 " .. OLD_PROJECT_CODENAME }
  end
  return {}
end

local function should_scan_codename(path)
  return not path:match("^common/packages/spoke/") and path ~= CODENAME_GUARD_SELF_PATH
end

local function is_git_tracked_binary(content)
  return content:find("\0", 1, true) ~= nil
end

local function list_git_tracked_files()
  local pipe = assert(io.popen('git ls-files -z 2>nul', "r"))
  local raw = pipe:read("*a") or ""
  local ok = pipe:close()
  assert(ok == true or ok == 0, "git ls-files 枚举失败，无法执行工程代号守卫")
  local files = {}
  for entry in raw:gmatch("[^%z]+") do
    entry = entry:gsub("\\", "/")
    files[#files + 1] = entry
  end
  table.sort(files)
  return files
end

local function collect_codename_violations(tracked_files)
  local violations = {}
  for _, path in ipairs(tracked_files) do
    if should_scan_codename(path) then
      local f = assert(io.open(path, "rb"))
      local content = f:read("*a")
      f:close()
      if not is_git_tracked_binary(content) then
        for _, message in ipairs(find_legacy_codename_violations(path, content)) do
          violations[#violations + 1] = message
        end
      end
    end
  end
  table.sort(violations)
  return violations
end

local function is_text_format_path(path)
  return path == ".busted"
    or path == ".luacheckrc"
    or path:match("%.lua$") ~= nil
    or path:match("%.md$") ~= nil
    or path:match("%.json$") ~= nil
end

local function should_scan_text_format(path)
  return is_text_format_path(path)
    and not path:match("^server/_trigger/")
    and not path:match("/packages/")
end

local function collect_text_format_files()
  local files = {}
  for _, root in ipairs({ "common", "server", "client", "tests", "tools", "docs", "data", "types" }) do
    for _, path in ipairs(walk_files_recursive(root)) do
      if should_scan_text_format(path) then
        files[#files + 1] = path
      end
    end
  end
  for entry in lfs.dir(".") do
    if entry ~= "." and entry ~= ".." then
      local attr = lfs.attributes(entry)
      if attr and attr.mode == "file" and should_scan_text_format(entry) then
        files[#files + 1] = entry
      end
    end
  end
  table.sort(files)
  return files
end

local function collect_first_party_lua_files()
  local files = {}
  for _, root in ipairs({ "common", "server", "client", "tests", "tools" }) do
    for _, path in ipairs(list_lua_files_recursive(root)) do
      if not path:match("/packages/") and not path:match("^server/_trigger/") then
        files[#files + 1] = path
      end
    end
  end
  table.sort(files)
  return files
end

local function collect_runtime_lua_files()
  local files = {}
  for _, root in ipairs({ "common", "server", "client" }) do
    for _, path in ipairs(list_lua_files_recursive(root)) do
      if not path:match("/packages/") and not path:match("^server/_trigger/") then
        files[#files + 1] = path
      end
    end
  end
  table.sort(files)
  return files
end

local LUACHECK_REQUIRED_EXCLUDES = { "**/packages/**", "server/_trigger/**" }

local function find_luacheck_config_violations(src)
  local violations = {}
  local env = { files = {} }
  local chunk, load_err = load(src, "@.luacheckrc", "t", env)
  if not chunk then
    return { ".luacheckrc: 配置语法错误: " .. tostring(load_err) }
  end
  local ok, run_err = pcall(chunk)
  if not ok then
    return { ".luacheckrc: 沙箱执行失败: " .. tostring(run_err) }
  end
  if env.std ~= "lua54" then
    violations[#violations + 1] = ".luacheckrc: std 必须为 lua54"
  end
  local excluded = {}
  if type(env.exclude_files) == "table" then
    for _, pattern in ipairs(env.exclude_files) do
      if type(pattern) == "string" then excluded[pattern] = true end
    end
  end
  for _, pattern in ipairs(LUACHECK_REQUIRED_EXCLUDES) do
    if not excluded[pattern] then
      violations[#violations + 1] = ".luacheckrc: exclude_files 缺 " .. pattern
    end
  end
  return violations
end

local function is_comment_directive(raw)
  local trimmed = raw:gsub("^%s+", "")
  return trimmed:match("^%-%-%-+%s*@") ~= nil
    or trimmed:match("^%-%-%s*luacheck:") ~= nil
end

local function has_cjk_utf8(text)
  return text:find("[\228-\233][\128-\191][\128-\191]") ~= nil
end

local function find_comment_language_violations(path, src)
  local comments = scan_lua(src).comments
  local blocks = {}
  for _, c in ipairs(comments) do
    if not is_comment_directive(c.raw) then
      local prev = blocks[#blocks]
      if prev and (not prev.block) and (not c.block) and c.line == prev.endLine + 1 then
        prev.endLine = c.endLine
        prev.texts[#prev.texts + 1] = c.text
      else
        blocks[#blocks + 1] = {
          line = c.line,
          endLine = c.endLine,
          block = c.block,
          texts = { c.text },
        }
      end
    end
  end

  local violations = {}
  for _, blk in ipairs(blocks) do
    local combined = table.concat(blk.texts, "\n"):gsub("^%s+", ""):gsub("%s+$", "")
    if #combined > 0 and (not has_cjk_utf8(combined)) and combined:match("%a%a%a") then
      violations[#violations + 1] = string.format("%s:%d: 注释须使用中文", path, blk.line)
    end
  end
  return violations
end

local UI_INPLACE_REFLOW_FILES = {
  "client/arena_panels/color_panel.lua",
  "client/arena_panels/gm_panel.lua",
  "client/arena_panels/hud_panel.lua",
  "client/arena_panels/leaderboard_panel.lua",
  "client/arena_panels/revive_panel.lua",
}

local UI_REFLOW_CREATION_PATTERNS = {
  "%f[%w_]create_label%f[^%w_]",
  "%f[%w_]create_image%f[^%w_]",
  "%f[%w_]create_button%f[^%w_]",
  "%f[%w_]create_unit%f[^%w_]",
  "%f[%w_]CreateLabel%f[^%w_]",
  "%f[%w_]CreateImage%f[^%w_]",
  "%f[%w_]CreateButton%f[^%w_]",
  "%f[%w_]CreateUnit%f[^%w_]",
}

local UI_REFLOW_FORBIDDEN_CALLS = {
  { pattern = "%f[%w_]CreateUnit%f[^%w_]", label = "CreateUnit" },
  { pattern = "%f[%w_]FindFirstChild%f[^%w_]", label = "FindFirstChild" },
  { pattern = "%f[%w_]GetNodesByType%f[^%w_]", label = "GetNodesByType" },
  { pattern = "%f[%w_]create_unit%f[^%w_]", label = "create_unit" },
  { pattern = "%f[%w_]create_label%f[^%w_]", label = "create_label" },
  { pattern = "%f[%w_]create_image%f[^%w_]", label = "create_image" },
  { pattern = "%f[%w_]create_button%f[^%w_]", label = "create_button" },
  { pattern = "%f[%w_]CreateLabel%f[^%w_]", label = "CreateLabel" },
  { pattern = "%f[%w_]CreateImage%f[^%w_]", label = "CreateImage" },
  { pattern = "%f[%w_]CreateButton%f[^%w_]", label = "CreateButton" },
  { pattern = "%f[%w_]find_first_child%f[^%w_]", label = "find_first_child" },
  { pattern = "%f[%w_]get_nodes_by_type%f[^%w_]", label = "get_nodes_by_type" },
  { pattern = "%f[%w_]string%s*%.%s*format%f[^%w_]", label = "string.format" },
}

local UI_REFLOW_ADAPT_TOKENS = {
  { token = "AdaptMode", label = "声明式适配字段 AdaptMode" },
  { token = "Adaption", label = "声明式适配字段 Adaption" },
  { token = "Adaptive", label = "声明式适配字段 Adaptive" },
}

local function find_matching_paren(code, open_position)
  local depth = 0
  for i = open_position, #code do
    local ch = code:sub(i, i)
    if ch == "(" then
      depth = depth + 1
    elseif ch == ")" then
      depth = depth - 1
      if depth == 0 then return i end
    end
  end
  return nil
end

local function find_block_end(code, body_start)
  local depth = 1
  local pos = body_start
  while pos <= #code do
    local s, e = code:find("[%a_][%w_]*", pos)
    if not s then return nil end
    local word = code:sub(s, e)
    -- Lua 的 for/while 块由 do 开块、end 闭块；计 do 可覆盖循环与裸 do 且不重复计数。
    if word == "function" or word == "if" or word == "repeat" or word == "do" then
      depth = depth + 1
    elseif word == "end" or word == "until" then
      depth = depth - 1
      if depth == 0 then return s end
    end
    pos = e + 1
  end
  return nil
end

local function collect_named_functions(code)
  local definitions = {}
  local seen_open = {}
  local patterns = {
    "function%s+([%a_][%w_%.:]*)%s*%(",
    "([%a_][%w_%.]*)%s*=%s*function%s*%(",
  }
  local function add(full_name, open_paren)
    if seen_open[open_paren] then return end
    local close_paren = find_matching_paren(code, open_paren)
    local block_end = close_paren and find_block_end(code, close_paren + 1)
    if block_end then
      seen_open[open_paren] = true
      local short_name = full_name:match("([^%.:]+)$")
      definitions[#definitions + 1] = {
        name = short_name,
        is_method = full_name:find(":", 1, true) ~= nil,
        is_qualified = full_name:find("[%.:]") ~= nil,
        body = code:sub(close_paren + 1, block_end - 1),
      }
    end
  end
  for _, pattern in ipairs(patterns) do
    local position = 1
    while true do
      local s, e, name = code:find(pattern, position)
      if not s then break end
      add(name, e)
      position = e + 1
    end
  end
  return definitions
end

local function index_callable_helpers(definitions)
  local by_name = { method = {}, func = {} }
  for _, def in ipairs(definitions) do
    local bucket = def.is_method and by_name.method or by_name.func
    bucket[def.name] = bucket[def.name] or {}
    bucket[def.name][#bucket[def.name] + 1] = def
  end
  return by_name
end

local function find_lifecycle_function(definitions, function_name)
  for _, def in ipairs(definitions) do
    if def.name == function_name and def.is_qualified then return def end
  end
  return nil
end

local function reachable_function_bodies(root_def, by_name)
  local queue = { root_def }
  local seen = { [root_def] = true }
  local index = 1
  while index <= #queue do
    local current = queue[index]
    index = index + 1
    for callee in current.body:gmatch("([%a_][%w_%.:]*)%s*%(") do
      local short_name = callee:match("([^%.:]+)$")
      local is_method_call = callee:find(":", 1, true) ~= nil
      local candidates = (is_method_call and by_name.method or by_name.func)[short_name]
      for _, candidate in ipairs(candidates or {}) do
        if not seen[candidate] then
          seen[candidate] = true
          queue[#queue + 1] = candidate
        end
      end
    end
  end
  return queue
end

local function find_ui_reflow_violations(path, src)
  local code = scan_lua(src).code
  local violations = {}
  for _, item in ipairs(UI_REFLOW_ADAPT_TOKENS) do
    if code:find(item.token, 1, true) then
      violations[#violations + 1] = path .. ": 禁止" .. item.label
    end
  end

  local definitions = collect_named_functions(code)
  local by_name = index_callable_helpers(definitions)
  local init_def = find_lifecycle_function(definitions, "Init")
  if init_def == nil then
    violations[#violations + 1] = path .. ": 缺少 Init 生命周期函数"
  else
    local creates_node = false
    for _, pattern in ipairs(UI_REFLOW_CREATION_PATTERNS) do
      if init_def.body:find(pattern) then
        creates_node = true
        break
      end
    end
    if not creates_node then
      violations[#violations + 1] = path .. ": Init 未创建节点"
    end
  end

  for _, function_name in ipairs({ "Update", "Relayout" }) do
    local root_def = find_lifecycle_function(definitions, function_name)
    if root_def == nil then
      violations[#violations + 1] = path .. ": 缺少 " .. function_name .. " 生命周期函数"
    else
      for _, reachable in ipairs(reachable_function_bodies(root_def, by_name)) do
        local body = reachable.body
        for _, item in ipairs(UI_REFLOW_FORBIDDEN_CALLS) do
          if body:find(item.pattern) then
            violations[#violations + 1] = path .. ": " .. function_name .. " 禁止 " .. item.label
          end
        end
        if body:find("{", 1, true) then
          violations[#violations + 1] = path .. ": " .. function_name .. " 禁止热路径临时表"
        end
        if body:find("..", 1, true) then
          violations[#violations + 1] = path .. ": " .. function_name .. " 禁止热路径字符串拼接"
        end
      end
    end
  end
  return violations
end

local SPOKE_API = "common.packages.spoke.api"
local SPOKE_PREFIX = "common.packages.spoke."
local SPOKE_SCAN_EXCLUDED = { ["tests/native/repo_contracts_test.lua"] = true }

local SPOKE_IMPORTER_FILES = {
  ["server/gate/host.lua"] = true,
  ["server/gate/runtime.lua"] = true,
  ["server/gate/purchase.lua"] = true,
  ["server/gate/persistence.lua"] = true,
  ["server/gate/transactions.lua"] = true,
  ["client/gate/bootstrap.lua"] = true,
  ["client/gate/channel.lua"] = true,
}

local function is_spoke_panel_module(path)
  local name = path:match("^client/arena_panels/([%w_]+)%.lua$")
  return name ~= nil and name ~= "init"
end

local function is_spoke_importer(path)
  return SPOKE_IMPORTER_FILES[path] == true
    or is_spoke_panel_module(path)
    or path:match("^tests/") ~= nil
end

local function find_spoke_reference_violations(path, src)
  local violations = {}
  for _, raw_dst in ipairs(find_static_requires(src)) do
    local dst = raw_dst:gsub("/", ".")
    if dst == SPOKE_API then
      if not is_spoke_importer(path) then
        violations[#violations + 1] = path .. ": 只有 ADR-0005 白名单内低频控制面、面板深模块与 tests/ 可引用 " .. SPOKE_API
      end
    elseif dst:sub(1, #SPOKE_PREFIX) == SPOKE_PREFIX then
      violations[#violations + 1] = path .. ": 禁止绕过 api.lua 深层引用 " .. dst
    end
  end
  return violations
end

local function collect_spoke_reference_violations()
  local violations = {}
  for _, path in ipairs(collect_first_party_lua_files()) do
    if not SPOKE_SCAN_EXCLUDED[path] then
      for _, message in ipairs(find_spoke_reference_violations(path, read_text(path))) do
        violations[#violations + 1] = message
      end
    end
  end
  table.sort(violations)
  return violations
end

local UNIT_FACADE_WHITELIST = {
  ["tests/unit/snake/tick_timers_test.lua"] = {
    invariant = "固定十阶段调度顺序必须直接替换各阶段处理器并精确断言调用次序。",
    modules = {
      ["server.arena.movement"] = true,
      ["server.arena.absorption"] = true,
      ["server.arena.auto_turret"] = true,
      ["server.arena.disguise_mine"] = true,
      ["server.arena.collision"] = true,
      ["server.arena.natural_spawn"] = true,
      ["server.arena.npc"] = true,
      ["server.arena.skills"] = true,
      ["server.arena.spawn"] = true,
      ["server.arena.drop_pool"] = true,
      ["server.arena.mud_swamp"] = true,
      ["server.arena.area_skills"] = true,
      ["server.arena.snapshot"] = true,
    },
  },
  ["tests/unit/snake/performance_test.lua"] = {
    invariant = "空间网格与候选缓冲预分配容量及首拍身份复用无法由公开业务输出等价证明。",
    modules = {
      ["server.arena.spatial_grid"] = true,
    },
  },
}

local UNIT_FACADE_MODULE_PREFIXES = {
  "common.arena_rules.",
  "common.arena_messages.",
  "server.arena.",
  "server.gate.",
  "client.gate.",
  "client.arena_view.",
  "client.arena_panels.",
}

local function validate_unit_facade_whitelist(whitelist)
  local violations = {}
  for path, entry in pairs(whitelist) do
    if path:match("^tests/unit/") == nil or path:match("%.lua$") == nil or path:find("*", 1, true) then
      violations[#violations + 1] = path .. ": 白名单键必须是精确 tests/unit Lua 文件路径"
    end
    if type(entry.invariant) ~= "string" or entry.invariant == "" then
      violations[#violations + 1] = path .. ": 白名单必须说明守护的实现不变量"
    end
    if type(entry.modules) ~= "table" then
      violations[#violations + 1] = path .. ": 白名单 modules 必须是精确模块集合"
    else
      for module_name in pairs(entry.modules) do
        if type(module_name) ~= "string" or module_name:find("*", 1, true) then
          violations[#violations + 1] = path .. ": 白名单禁止目录通配目标 " .. tostring(module_name)
        end
      end
    end
  end
  table.sort(violations)
  return violations
end

local function find_unit_facade_violations(path, src, whitelist)
  local violations = {}
  if path:match("^tests/unit/") == nil then
    return violations
  end
  local allowed = (whitelist or UNIT_FACADE_WHITELIST)[path]
  local allowed_modules = allowed and allowed.modules or nil
  for _, raw_dst in ipairs(find_static_requires(src)) do
    local dst = raw_dst:gsub("/", ".")
    for _, prefix in ipairs(UNIT_FACADE_MODULE_PREFIXES) do
      if dst:sub(1, #prefix) == prefix and dst ~= prefix .. "api"
        and not (allowed_modules and allowed_modules[dst])
      then
        violations[#violations + 1] = path .. ": 单测禁止绕过 api.lua 深层引用 " .. dst
      end
    end
  end
  return violations
end

local function collect_unit_facade_violations()
  local violations = validate_unit_facade_whitelist(UNIT_FACADE_WHITELIST)
  for _, path in ipairs(list_lua_files_recursive("tests/unit")) do
    for _, message in ipairs(find_unit_facade_violations(path, read_text(path))) do
      violations[#violations + 1] = message
    end
  end
  table.sort(violations)
  return violations
end

local function tarjan_cycles(nodes, adj)
  local index, stack, onStack, indices, lowlink, cycles = 0, {}, {}, {}, {}, {}
  local function strongconnect(v)
    index = index + 1
    indices[v] = index
    lowlink[v] = index
    stack[#stack + 1] = v
    onStack[v] = true
    for _, w in ipairs(adj[v] or {}) do
      if not indices[w] then
        strongconnect(w)
        if lowlink[w] < lowlink[v] then lowlink[v] = lowlink[w] end
      elseif onStack[w] then
        if indices[w] < lowlink[v] then lowlink[v] = indices[w] end
      end
    end
    if lowlink[v] == indices[v] then
      local comp = {}
      while true do
        local w = table.remove(stack)
        onStack[w] = false
        comp[#comp + 1] = w
        if w == v then break end
      end
      if #comp > 1 then
        table.sort(comp)
        cycles[#cycles + 1] = comp
      else
        local only = comp[1]
        for _, w in ipairs(adj[only] or {}) do
          if w == only then cycles[#cycles + 1] = comp end
        end
      end
    end
  end
  table.sort(nodes)
  for _, v in ipairs(nodes) do
    if not indices[v] then strongconnect(v) end
  end
  return cycles
end

local function realm_of(module_name)
  return module_name:match("^([^.]+)%.") or module_name
end

local FORBIDDEN_MODULE_EDGES = {
  ["common.arena_rules->common.arena_messages"] = true,
  ["server.arena->server.gate"] = true,
  ["client.arena_view->client.gate"] = true,
  ["client.arena_panels->client.gate"] = true,
  ["client.arena_view->client.arena_panels"] = true,
}

-- 过渡白名单：以下支撑层夹具仍直接构造内部状态，待支撑层门面收敛后逐条删除。
-- 只放行已核实的精确文件与模块集合；文件内新增其他深 require 或任何白名单外文件深 require 均立即报错。
local SUPPORT_DEEP_REQUIRE_ALLOWLIST = {
  ["tests/support/full_room.lua"] = {
    reason = "满房性能夹具经公开 Simulation 建房，仅保留满载掉落、放置物与 NPC 压测装配所需的最小内部依赖。",
    modules = {
      ["server.arena.spawn"] = true,
      ["server.arena.skills"] = true,
      ["server.arena.drop_pool"] = true,
      ["server.arena.npc_ai"] = true,
    },
  },
  ["tests/support/server_gate_harness.lua"] = {
    reason = "服务端门 harness 仅向既有测试支撑层与单测转发 Persistence 与正式商品目录真源 GoodsCatalog。",
    modules = {
      ["server.gate.persistence"] = true,
      ["server.gate.goods_catalog"] = true,
    },
  },
}

-- 深模块边界：跨目录只能经 api.lua 门面；禁止 server<->client 与 common 反向依赖；文件级与模块级零环。
local function check_module_boundaries(edges, module_of)
  local violations = {}
  local fileNodesSet, modNodesSet = {}, {}
  local fileAdj, modAdj, modEdgeSeen = {}, {}, {}

  local function ensure_node(set, adj, n)
    if not set[n] then set[n] = true; adj[n] = {} end
  end

  for _, e in ipairs(edges) do
    local src, dst = e.src, e.dst
    local sm = e.src_module or module_of[src]
    local dm = e.dst_module or module_of[dst]
    if sm and dm then
      ensure_node(fileNodesSet, fileAdj, src)
      ensure_node(fileNodesSet, fileAdj, dst)
      fileAdj[src][#fileAdj[src] + 1] = dst

      if not e.file_only then
        ensure_node(modNodesSet, modAdj, sm)
        ensure_node(modNodesSet, modAdj, dm)

        if sm ~= dm then
          if not e.facade_exempt and dst ~= dm .. ".api" then
            violations[#violations + 1] = string.format(
              "facade_bypass: %s -> %s (must require %s.api)", src, dst, dm
            )
          end
          local sr, dr = realm_of(sm), realm_of(dm)
          local forbidden_realm = (sr == "server" and dr == "client")
            or (sr == "client" and dr == "server")
            or (sr == "common" and dr ~= "common")
          if forbidden_realm then
            violations[#violations + 1] = string.format(
              "forbidden_realm: %s (%s) -> %s (%s)", src, sm, dst, dm
            )
          end
          local mkey = sm .. "->" .. dm
          if FORBIDDEN_MODULE_EDGES[mkey] then
            violations[#violations + 1] = string.format(
              "forbidden_direction: %s (%s) -> %s (%s)", src, sm, dst, dm
            )
          end
          if not modEdgeSeen[mkey] then
            modEdgeSeen[mkey] = true
            modAdj[sm][#modAdj[sm] + 1] = dm
          end
        end
      end
    end
  end

  local fileNodes, modNodes = {}, {}
  for n in pairs(fileNodesSet) do fileNodes[#fileNodes + 1] = n end
  for n in pairs(modNodesSet) do modNodes[#modNodes + 1] = n end

  for _, c in ipairs(tarjan_cycles(fileNodes, fileAdj)) do
    violations[#violations + 1] = "file_cycle: " .. table.concat(c, " <-> ")
  end
  for _, c in ipairs(tarjan_cycles(modNodes, modAdj)) do
    violations[#violations + 1] = "module_cycle: " .. table.concat(c, " <-> ")
  end
  table.sort(violations)
  return violations
end

local function resolve_target_module(module_name, module_of, module_prefixes)
  if module_of[module_name] then return module_of[module_name] end
  for _, mod_name in ipairs(module_prefixes) do
    if module_name == mod_name or module_name:sub(1, #mod_name + 1) == mod_name .. "." then
      return mod_name
    end
  end
  return nil
end

local function collect_module_require_edges(
  sources, module_of, module_prefixes, support_allowlist, support_targets
)
  local edges = {}
  for _, item in ipairs(sources) do
    local src_key = item.path:gsub("%.lua$", ""):gsub("/", ".")
    local whitelist_entry = support_allowlist and support_allowlist[item.path]
    local allowed_modules = whitelist_entry and whitelist_entry.modules
    for _, raw_dst in ipairs(find_static_requires(item.src)) do
      local dst = raw_dst:gsub("/", ".")
      local is_support_target = support_targets ~= nil and support_targets[dst] == true
      local target_module = is_support_target and dst
        or resolve_target_module(dst, module_of, module_prefixes)
      if target_module then
        edges[#edges + 1] = {
          src = src_key,
          dst = dst,
          src_module = item.src_module or src_key,
          dst_module = target_module,
          file_only = is_support_target,
          facade_exempt = not is_support_target
            and allowed_modules ~= nil and allowed_modules[dst] == true,
        }
      end
    end
  end
  return edges
end

describe("repo mechanical contracts", function()
  it("工程配置契约：eggy.json / policy.edn / uml-quality.json / .busted / .gitignore / .emmyrc.json 自洽", function()
    local eggy = assert(json.decode(read_text("eggy.json")))
    local eggyKeys = {}
    for key in pairs(eggy) do eggyKeys[#eggyKeys + 1] = key end
    table.sort(eggyKeys)
    assert.are.same({ "isSEMap" }, eggyKeys)
    assert.is_true(eggy.isSEMap)

    local policy = read_text("policy.edn")
    for _, root in ipairs({ "client", "common", "server" }) do
      assert.is_not_nil(policy:find(':root "' .. root .. '"', 1, true), "policy.edn 缺 :root " .. root)
    end
    assert.is_not_nil(policy:find(':out "docs/uml/se-snake100.edn"', 1, true))

    local uq = assert(json.decode(read_text("uml-quality.json")))
    assert.are.same({ "client", "common", "server" }, uq.standardTools.sourceRoots)
    local exclude = {}
    for _, item in ipairs(uq.standardTools.exclude) do exclude[item] = true end
    for _, item in ipairs({ "server/_trigger", "client/packages", "common/packages", "server/packages" }) do
      assert.is_true(exclude[item] == true, "uml-quality.json 缺 exclude: " .. item)
    end

    local bustedCfg = dofile(".busted")
    assert.is_false(bustedCfg._all.recursive)
    assert.are.equal("tests/native/helper.lua", bustedCfg._all.helper)
    for _, lane in ipairs({ "default", "fast", "mutate", "full" }) do
      local hasUnit, hasSlow = false, false
      for _, root in ipairs(bustedCfg[lane].ROOT) do
        if root == "tests/unit/snake" then hasUnit = true end
        if root == "tests/native/slow" then hasSlow = true end
      end
      assert.is_true(hasUnit, lane .. " 车道缺 tests/unit/snake")
      if lane == "fast" or lane == "mutate" then
        assert.is_false(hasSlow, lane .. " 车道不得包含 slow 测试")
      else
        assert.is_true(hasSlow, lane .. " 车道应包含 slow 测试")
      end
    end

    local gitignore = read_text(".gitignore")
    for _, entry in ipairs({ "/.eggy-workspace", "/EggyEditorAPI.lua", "/docs/uml/", "/.metrics/", "/target/", "/.toolcache/" }) do
      assert.is_not_nil(gitignore:find(entry, 1, true), ".gitignore 必须忽略 " .. entry)
    end

    local emmy = assert(json.decode(read_text(".emmyrc.json")))
    assert.are.equal("Lua5.4", emmy.runtime.version)
    local libs = {}
    for _, item in ipairs(emmy.workspace.library) do libs[item] = true end
    assert.is_true(libs.types == true, ".emmyrc.json 的 workspace.library 必须包含 types")
    local ignoreDir = {}
    for _, item in ipairs(emmy.workspace.ignoreDir) do ignoreDir[item] = true end
    for _, item in ipairs({ "tests", "data", "docs", "tools", "common/packages", "server/packages", "server/_trigger" }) do
      assert.is_true(ignoreDir[item] == true, ".emmyrc.json ignoreDir 缺 " .. item)
    end
    local ignoreGlobs = {}
    for _, item in ipairs(emmy.workspace.ignoreGlobs) do ignoreGlobs[item] = true end
    for _, item in ipairs({ "tests/**", "common/packages/**", "server/packages/**", "client/packages/**", "**/_trigger/**" }) do
      assert.is_true(ignoreGlobs[item] == true, ".emmyrc.json ignoreGlobs 缺 " .. item)
    end

    local luacheckrc = read_text(".luacheckrc")
    local luacheck_violations = find_luacheck_config_violations(luacheckrc)
    assert.are.same({}, luacheck_violations, table.concat(luacheck_violations, "\n"))

    local clean_luacheck = table.concat({
      "-- std = 'lua51' 注释不得干扰",
      'std="lua54"',
      "exclude_files = {",
      '  "tmp/**", "**/packages/**",',
      '  "server/_trigger/**", -- 必需排除项',
      "}",
    }, "\n")
    assert.are.same({}, find_luacheck_config_violations(clean_luacheck))
    for _, bad_luacheck in ipairs({
      'std = "lua53"\nexclude_files = { "**/packages/**", "server/_trigger/**" }',
      'std = "lua54"\nexclude_files = { "**/packages/**" }',
      'std = "lua54"\nexclude_files = { "server/_trigger/**" }',
      '-- std = "lua54"\nexclude_files = { "**/packages/**", "server/_trigger/**" }',
      'std = "lua54"\nexclude_files = {',
    }) do
      assert.is_true(#find_luacheck_config_violations(bad_luacheck) > 0, bad_luacheck)
    end
  end)

  it("工程代号契约：入库文本不再残留旧工程代号", function()
    local tracked = list_git_tracked_files()
    assert.is_true(#tracked > 0, "git tracked 清单为空")
    local violations = collect_codename_violations(tracked)
    assert.are.same({}, violations, table.concat(violations, "\n"))
  end)

  it("工程代号契约正负例自测：拦截旧代号及变体路径，放行新代号与豁免路径", function()
    local legacy = OLD_PROJECT_CODENAME
    local current = NEW_PROJECT_CODENAME
    for _, bad in ipairs({
      legacy,
      legacy .. "-wt",
      "https://github.com/qinyuanj/" .. legacy .. "/pull/33",
      current .. " 与 " .. legacy,
    }) do
      assert.are.equal(1, #find_legacy_codename_violations("docs/fixture.md", bad), bad)
    end
    assert.are.same({}, find_legacy_codename_violations("docs/fixture.md", "se-" .. current .. "snake"))
    assert.are.same({}, find_legacy_codename_violations("docs/fixture.md", current .. "-wt"))
    assert.are.same({}, find_legacy_codename_violations("docs/fixture.md", "LuaSource_百人贪吃蛇大战"))
    assert.is_true(should_scan_codename("docs/fixture.md"))
    assert.is_true(should_scan_codename("common/arena_rules/config.lua"))
    assert.is_false(should_scan_codename("common/packages/spoke/api.lua"))
    assert.is_false(should_scan_codename(CODENAME_GUARD_SELF_PATH))
    assert.is_true(is_git_tracked_binary("a\0b"))
    assert.is_false(is_git_tracked_binary("普通文本\n"))
  end)

  it("测试车道契约：native 与 unit 专用车道在 .busted 与 tools.test 注册且不重不漏拼成 full", function()
    local bustedCfg = dofile(".busted")
    local function root_set(lane)
      assert.is_table(bustedCfg[lane], "缺少 .busted 车道 " .. lane)
      local set = {}
      for _, dir in ipairs(bustedCfg[lane].ROOT) do set[dir] = true end
      return set
    end
    assert.are.same({ ["tests/native"] = true, ["tests/native/slow"] = true }, root_set("native"))
    assert.are.same({ ["tests/unit/snake"] = true }, root_set("unit"))
    local nativeRoots, unitRoots = root_set("native"), root_set("unit")
    for dir in pairs(nativeRoots) do
      assert.is_nil(unitRoots[dir], "native 与 unit 车道 ROOT 重叠: " .. dir)
    end
    local union = {}
    for dir in pairs(nativeRoots) do union[dir] = true end
    for dir in pairs(unitRoots) do union[dir] = true end
    assert.are.same(root_set("full"), union, "native + unit 的 ROOT 并集必须等于 full")

    local test_mod = require("tools.test")
    local lanes = {}
    for _, l in ipairs(test_mod.LANES) do lanes[l.name] = true end
    assert.is_true(lanes.native == true, "tools.test.LANES 缺少 native 车道")
    assert.is_true(lanes.unit == true, "tools.test.LANES 缺少 unit 车道")
    local usage = test_mod.usage()
    assert.is_not_nil(usage:find("fast|full|native|unit", 1, true), "usage 用法行需列出全部车道: " .. usage)
    assert.is_not_nil(usage:find("native", 1, true))
    assert.is_not_nil(usage:find("unit", 1, true))
  end)
  it("CI 工作流契约：test.yml 四级 scope 路由、三档原生门禁、弹性 unit 矩阵与 gate 汇聚且工具链单一真源", function()
    local ci_scope = require("tools.ci_scope")
    local wf = read_text(".github/workflows/test.yml")
    local action_path = ".github/actions/setup-ci-toolchain/action.yml"
    local act = read_text(action_path)
    local scope_script_path = ".github/scripts/ci-scope.ps1"
    local scope_ps1 = read_text(scope_script_path)

    local function count_sub(hay, needle)
      local n, pos = 0, 1
      while true do
        local s, e = hay:find(needle, pos, true)
        if not s then break end
        n = n + 1
        pos = e + 1
      end
      return n
    end

    for _, raw in ipairs({ wf, act, scope_ps1 }) do
      assert.is_true(raw:sub(1, 3) ~= UTF8_BOM, "CI 配置文件不得含 UTF-8 BOM")
      assert.is_nil(raw:find("\r", 1, true), "CI 配置文件必须使用 LF 换行")
      assert.are.equal("\n", raw:sub(-1), "CI 配置文件末尾必须有换行")
      assert.is_nil(raw:find("[ \t]\n"), "CI 配置文件不得有行尾空白")
    end

    -- 防回流守卫：严禁 $${ 双美元误展开和 set +e 静默吞错。
    assert.is_nil(wf:find("$${", 1, true), "test.yml 严禁出现 $${（bash 会展开 $$ 为 PID）")
    assert.is_nil(wf:find("set +e", 1, true), "test.yml 严禁使用 set +e 静默吞掉写入错误")
    assert.is_nil(scope_ps1:find("$${", 1, true), "ci-scope.ps1 严禁出现 $${")
    assert.is_nil(scope_ps1:find("set +e", 1, true), "ci-scope.ps1 严禁使用 set +e")

    assert.is_true(wf:sub(1, #"name: test\n") == "name: test\n")
    assert.are.equal(0, count_sub(wf, "paths-ignore"), "严禁保留 paths-ignore 跳过必需检查")
    assert.is_not_nil(wf:find("  pull_request:\n", 1, true))
    assert.is_not_nil(wf:find("  push:\n    branches:\n      - main\n  workflow_dispatch:\n", 1, true))
    assert.is_not_nil(wf:find("permissions:\n  contents: read\n  pull-requests: read\n", 1, true))
    assert.is_not_nil(wf:find("group: ${{ github.workflow }}-${{ github.event_name == 'pull_request' && github.ref || github.run_id }}", 1, true))
    assert.is_not_nil(wf:find("cancel-in-progress: ${{ github.event_name == 'pull_request' }}", 1, true))

    assert.are.equal(4, count_sub(wf, "runs-on:"), "只应有 scope、static-and-native、unit、gate 四个 Job")
    assert.is_not_nil(wf:find("\n  scope:\n    name: scope\n    runs-on: ubuntu-latest", 1, true))
    assert.is_not_nil(wf:find("\n  static-and-native:\n", 1, true))
    assert.is_not_nil(wf:find("name: static-and-native\n    needs: [scope]\n    runs-on: windows-latest", 1, true))
    assert.is_not_nil(wf:find("\n  unit:\n", 1, true))
    assert.is_not_nil(wf:find("needs: [scope]\n    if: needs.scope.outputs.run_unit == 'true'", 1, true))
    assert.is_not_nil(wf:find("name: unit (${{ needs.scope.outputs.scope }} ${{ matrix.shard }}/${{ needs.scope.outputs.unit_shard_count }})", 1, true))
    assert.is_not_nil(wf:find("fail-fast: false", 1, true))
    assert.is_not_nil(wf:find("shard: ${{ fromJSON(needs.scope.outputs.unit_shards) }}", 1, true))
    assert.is_not_nil(wf:find("\n  gate:\n    name: gate\n    runs-on: ubuntu-latest\n    needs: [scope, static-and-native, unit]", 1, true))
    assert.is_not_nil(wf:find("if: always()", 1, true))
    assert.is_nil(wf:find("test-full", 1, true))
    assert.is_nil(wf:lower():find("mutat", 1, true), "工作流严禁接入变异测试或对应车道")

    -- 路由 7 键单一真源核对：ci_scope.OUTPUT_KEYS 全部在 scope.outputs 与 ci-scope.ps1 中声明。
    local scope_start = assert(wf:find("\n  scope:\n", 1, true))
    local static_start = assert(wf:find("\n  static-and-native:\n", 1, true))
    local scope_block = wf:sub(scope_start, static_start)
    for _, key in ipairs(ci_scope.OUTPUT_KEYS) do
      assert.is_not_nil(scope_block:find(key .. ": ${{ steps.route.outputs." .. key .. " }}", 1, true), "scope.outputs 缺少键 " .. key)
      assert.is_not_nil(scope_ps1:find('"' .. key .. '"', 1, true), "ci-scope.ps1 缺少键 " .. key)
    end

    assert.are.equal(3, count_sub(wf, "actions/checkout@v7"))
    assert.are.equal(3, count_sub(wf, "persist-credentials: false"))
    assert.are.equal(2, count_sub(wf, "uses: ./.github/actions/setup-ci-toolchain"))
    assert.are.equal(2, count_sub(wf, "token: ${{ github.token }}"))
    local sha = "38565382384631F419BCC2C55CB97A43D0780F6658D1EFC7EEDAD3039BBCC792"
    assert.is_nil(wf:find(sha, 1, true), "test.yml 不得重复粘贴工具链 SHA-256")
    assert.is_nil(wf:find("gh release download", 1, true), "下载工具链逻辑必须收敛到复合 Action")
    assert.are.equal(1, count_sub(act, sha))
    assert.are.equal(1, count_sub(act, "gh release download ci-toolchain-v1"))
    assert.is_nil(act:find("\njobs:", 1, true), "必须是复合 Action 而非工作流")
    assert.is_not_nil(act:find("using: composite", 1, true))
    assert.is_not_nil(act:find("token:", 1, true))
    assert.is_not_nil(act:find("required: true", 1, true))
    assert.is_not_nil(act:find("shell: pwsh", 1, true))
    for _, token in ipairs({ "GH_TOKEN", "GITHUB_PATH", "GITHUB_ENV", "LUA_HOME", "LUA_PATH", "LUA_CPATH", "Get-FileHash", "Expand-Archive", "emmylua_check" }) do
      assert.is_not_nil(act:find(token, 1, true), "复合 Action 缺少 " .. token)
    end

    assert.is_not_nil(wf:find("& ./.github/scripts/ci-scope.ps1", 1, true), "scope Job 必须调用 .github/scripts/ci-scope.ps1")
    for _, token in ipairs({ "--paginate", "--slurp", "previous_filename", "changed_files", "--files-nul", "GITHUB_OUTPUT", "tools/ci_scope.lua" }) do
      assert.is_not_nil(scope_ps1:find(token, 1, true), "ci-scope.ps1 缺少 " .. token)
    end
    assert.is_nil(wf:find("$${", 1, true), "工作流脚本严禁写 $${VAR}")
    assert.is_not_nil(wf:find("docs-contract", 1, true))
    assert.is_not_nil(wf:find("native-only", 1, true))
    assert.is_not_nil(wf:find("native-with-slow", 1, true))
    assert.is_not_nil(wf:find("lua tools/cli.lua emmylua", 1, true))
    assert.is_not_nil(wf:find("lua tools/cli.lua test native --jobs 2 --shard-timeout 120 --no-cache --compact", 1, true))
    assert.is_not_nil(wf:find("lua tools/cli.lua test fast --no-cache --compact -- tests/native\n", 1, true))
    assert.is_not_nil(wf:find("tests/native/repo_contracts_test.lua --filter=工程", 1, true))
    assert.is_not_nil(wf:find("tests/native/lint_test.lua --filter=配置文件语法契约", 1, true))
    assert.is_not_nil(wf:find("lua tools/cli.lua test unit --scope ${{ needs.scope.outputs.scope }} --shard ${{ matrix.shard }}/${{ needs.scope.outputs.unit_shard_count }} --jobs 2 --no-cache --compact", 1, true))

    assert.is_not_nil(wf:find("uses: actions/cache@v4", 1, true))
    assert.are.equal(1, count_sub(wf, "actions/cache@"), "只缓存 Luacheck 静态文件哈希缓存")
    assert.is_not_nil(wf:find("path: .toolcache/luacheck-lint-cache.lua", 1, true))
    assert.is_not_nil(wf:find("key: ${{ runner.os }}-luacheck-1.2.0-1-${{ hashFiles('.luacheckrc') }}-${{ github.sha }}", 1, true))
    assert.is_not_nil(wf:find("restore-keys:", 1, true))
    assert.is_nil(wf:find("test-cache", 1, true), "行为测试跳过缓存绝不入 CI 缓存")

    local gate_start = assert(wf:find("\n  gate:\n", 1, true))
    local gate_block = wf:sub(gate_start + 1)
    for _, token in ipairs({
      "needs.scope.result", "needs.static-and-native.result", "needs.unit.result",
      "needs.scope.outputs.run_unit", "needs.scope.outputs.tier",
      "needs.scope.outputs.scope", "needs.scope.outputs.native_mode",
      "'T0'", "'T1'", "'T2a'", "'T2b'", "'T2c'", "'T3'",
    }) do
      assert.is_not_nil(gate_block:find(token, 1, true), "gate 缺少 " .. token)
    end
  end)

  it("CI gate 脚本行为：单次 pwsh 循环校验 6 档完整矩阵与所有错配/意外跳过/上游失败组合", function()
    local fs = require("tests.support.fs_fixture")
    local seam = require("tools.seam")
    local wf = read_text(".github/workflows/test.yml")
    local gate_start = assert(wf:find("\n  gate:\n", 1, true))
    local gate_block = wf:sub(gate_start + 1)
    local _, run_end = assert(gate_block:find("run: |\n", 1, true))
    local lines = {}
    for line in gate_block:sub(run_end + 1):gmatch("([^\n]*)\n") do
      if line:sub(1, 8) == "        " then
        lines[#lines + 1] = line:sub(9)
      else
        break
      end
    end
    assert.is_true(#lines > 20, "gate run 脚本提取失败")

    local proc_tag = tostring({}):gsub("[^%w]", "") .. "-" .. tostring(os.getenv("SE_TEST_PROCESS") or "solo"):gsub("[^%w%-]", "_")
    local dir = fs.repo_root() .. "/tmp/ci-gate-contract-" .. proc_tag
    fs.rmrf(dir)
    fs.mkdirp(dir)
    local gate_ps1 = dir .. "/gate.ps1"
    fs.write_file(gate_ps1, table.concat(lines, "\n") .. "\n")

    local valid = {
      T0  = { tier = "T0",  scope = "docs",   nm = "docs-contract",    ru = "false", r2 = "skipped" },
      T1  = { tier = "T1",  scope = "tools",  nm = "native-with-slow", ru = "false", r2 = "skipped" },
      T2a = { tier = "T2a", scope = "client", nm = "native-only",      ru = "true",  r2 = "success" },
      T2b = { tier = "T2b", scope = "gate",   nm = "native-only",      ru = "true",  r2 = "success" },
      T2c = { tier = "T2c", scope = "arena",  nm = "native-only",      ru = "true",  r2 = "success" },
      T3  = { tier = "T3",  scope = "full",   nm = "native-with-slow", ru = "true",  r2 = "success" },
    }
    local function mk(base_tier, overrides, expected, label)
      local b = valid[base_tier] or valid.T3
      local c = { label = label, sr = "success", r1 = "success", tier = b.tier, scope = b.scope, nm = b.nm, ru = b.ru, r2 = b.r2, expected = expected }
      for k, v in pairs(overrides or {}) do c[k] = v end
      return c
    end
    local cases = {
      -- 全部 6 档合法元组必须退出 0
      mk("T0",  nil, 0, "valid_T0"),
      mk("T1",  nil, 0, "valid_T1"),
      mk("T2a", nil, 0, "valid_T2a"),
      mk("T2b", nil, 0, "valid_T2b"),
      mk("T2c", nil, 0, "valid_T2c"),
      mk("T3",  nil, 0, "valid_T3"),
      -- 上游 scope / static-and-native 异常必须退出 1
      mk("T3",  { sr = "failure", r1 = "skipped", r2 = "skipped" }, 1, "scope_fail"),
      mk("T3",  { sr = "cancelled" }, 1, "scope_cancel"),
      mk("T0",  { sr = "skipped" }, 1, "scope_skip"),
      mk("T0",  { r1 = "failure" }, 1, "native_fail_T0"),
      mk("T1",  { r1 = "cancelled" }, 1, "native_cancel_T1"),
      mk("T2b", { r1 = "failure" }, 1, "native_fail_T2b"),
      mk("T3",  { r1 = "skipped" }, 1, "native_skip_T3"),
      -- 独立变换 TIER 非法/空/大小写错
      mk("T3",  { tier = "" }, 1, "tier_empty"),
      mk("T3",  { tier = "T4" }, 1, "tier_unknown"),
      mk("T0",  { tier = "t0" }, 1, "tier_case"),
      -- 独立变换 ROUTE_SCOPE 错配（防止硬编码 test 蒙混）
      mk("T0",  { scope = "test" }, 1, "scope_bogus_T0"),
      mk("T1",  { scope = "docs" }, 1, "scope_mismatch_T1"),
      mk("T2a", { scope = "gate" }, 1, "scope_mismatch_T2a"),
      mk("T3",  { scope = "" }, 1, "scope_empty_T3"),
      -- 独立变换 NATIVE_MODE 错配（防止越权使用 docs-contract 或空值跳过原生测试）
      mk("T0",  { nm = "native-only" }, 1, "nm_mismatch_T0"),
      mk("T1",  { nm = "docs-contract" }, 1, "nm_downgrade_T1"),
      mk("T2b", { nm = "docs-contract" }, 1, "nm_downgrade_T2b"),
      mk("T3",  { nm = "native-only" }, 1, "nm_downgrade_T3"),
      mk("T3",  { nm = "" }, 1, "nm_empty_T3"),
      mk("T2c", { nm = "test" }, 1, "nm_bogus_T2c"),
      -- 独立变换 RUN_UNIT 错配与大小写
      mk("T0",  { ru = "true", r2 = "success" }, 1, "ru_mismatch_T0"),
      mk("T3",  { ru = "false", r2 = "skipped" }, 1, "ru_mismatch_T3"),
      mk("T3",  { ru = "True" }, 1, "ru_case_T3"),
      mk("T3",  { ru = "" }, 1, "ru_empty_T3"),
      -- 独立变换 UNIT_RESULT 意外跳过/意外运行/失败/取消/空
      mk("T0",  { r2 = "success" }, 1, "unit_ran_T0"),
      mk("T1",  { r2 = "failure" }, 1, "unit_fail_T1"),
      mk("T0",  { r2 = "cancelled" }, 1, "unit_cancel_T0"),
      mk("T1",  { r2 = "" }, 1, "unit_empty_T1"),
      mk("T2a", { r2 = "skipped" }, 1, "unit_skip_T2a"),
      mk("T3",  { r2 = "skipped" }, 1, "unit_skip_T3"),
      mk("T2b", { r2 = "failure" }, 1, "unit_fail_T2b"),
      mk("T3",  { r2 = "cancelled" }, 1, "unit_cancel_T3"),
      mk("T2c", { r2 = "" }, 1, "unit_empty_T2c"),
    }

    -- 在单个 pwsh 进程内直接循环调用 & $gate_ps1（捕获 Information 流与真实 $LASTEXITCODE），将 39 次进程启动缩为 1 次。
    local manifest_path = dir .. "/gate-cases.json"
    local result_path = dir .. "/gate-results.json"
    fs.write_file(manifest_path, json.encode({ script = gate_ps1, cases = cases }))
    local driver_ps1 = dir .. "/gate-driver.ps1"
    fs.write_file(driver_ps1, table.concat({
      "param([string]$ManifestPath, [string]$ResultPath)",
      "$ErrorActionPreference = 'Stop'",
      "$cfg = Get-Content -LiteralPath $ManifestPath -Raw -Encoding utf8 | ConvertFrom-Json",
      "$outList = @()",
      "foreach ($c in $cfg.cases) {",
      "  $env:SCOPE_RESULT = [string]$c.sr",
      "  $env:STATIC_AND_NATIVE_RESULT = [string]$c.r1",
      "  $env:UNIT_RESULT = [string]$c.r2",
      "  $env:RUN_UNIT = [string]$c.ru",
      "  $env:TIER = [string]$c.tier",
      "  $env:ROUTE_SCOPE = [string]$c.scope",
      "  $env:NATIVE_MODE = [string]$c.nm",
      "  $global:LASTEXITCODE = 0",
      "  $captured = & $cfg.script 6>&1 2>&1 | Out-String",
      "  $code = [int]$LASTEXITCODE",
      "  $outList += [pscustomobject]@{ label = $c.label; code = $code; out = $captured }",
      "}",
      "$outList | ConvertTo-Json -Depth 4 -Compress | Set-Content -LiteralPath $ResultPath -Encoding utf8 -NoNewline",
    }, "\n") .. "\n")

    local dcode, dout = seam.capture({
      argv = { "pwsh", "-NoProfile", "-NonInteractive", "-File", driver_ps1, manifest_path, result_path },
      cwd = dir, tmp_dir = dir,
    })
    assert.are.equal(0, dcode, "gate driver 执行失败: " .. tostring(dout))
    local results = assert(json.decode(assert(fs.slurp(result_path))))
    assert.are.equal(#cases, #results)
    for i, c in ipairs(cases) do
      local r = results[i]
      assert.are.equal(c.expected, r.code, string.format(
        "case=%s tier=%s scope=%s nm=%s sr=%s r1=%s ru=%s r2=%s 期望退出 %d，实际 %s:\n%s",
        c.label, c.tier, c.scope, c.nm, c.sr, c.r1, c.ru, c.r2, c.expected, tostring(r.code), tostring(r.out)))
      assert.is_not_nil(r.out:find(c.tier, 1, true), c.label .. ": " .. r.out)
      assert.is_not_nil(r.out:find(c.r2, 1, true), c.label .. ": " .. r.out)
    end
    fs.rmrf(dir)
  end)
  it("spoke 供应链契约：0538aeb 的 35 文件字节数与 SHA-256 账实相符、LF 无 BOM、零幽灵文件", function()
    local manifest = assert(json.decode(read_text("docs/spoke_vendor_manifest.json")))
    assert.is_string(manifest.upstream_commit)
    assert.is_not_nil(manifest.upstream_commit:match("^[0-9a-f]+$"))
    assert.are.equal(40, #manifest.upstream_commit)
    assert.are.equal("0538aeb09c608bc9944808d8cfb98fcfc32ec4a1", manifest.upstream_commit)
    assert.are.equal("https://github.com/qinyuanj/spoke.git", manifest.upstream_repo)
    assert.are.equal("common/packages/spoke", manifest.package_root)
    assert.are.equal(35, manifest.file_count)
    assert.are.equal(35, #manifest.files)

    local expectedFiles, byPath = {}, {}
    for _, item in ipairs(manifest.files) do
      expectedFiles[#expectedFiles + 1] = item.path
      byPath[item.path] = item
      assert.is_false(item.path == "init.lua" or item.path:match("/init%.lua$") ~= nil, "spoke 包内禁止 init.lua: " .. item.path)
    end
    table.sort(expectedFiles)

    local actualFiles = walk_files_recursive(manifest.package_root, { relative_to = manifest.package_root })
    assert.are.same(expectedFiles, actualFiles)

    local violations = {}
    for _, rel in ipairs(actualFiles) do
      local raw = read_text(manifest.package_root .. "/" .. rel)
      if raw:find("\r", 1, true) then violations[#violations + 1] = rel .. ": spoke 文件必须使用 LF" end
      if raw:sub(1, 3) == UTF8_BOM then violations[#violations + 1] = rel .. ": spoke 文件不得包含 UTF-8 BOM" end
      if #raw ~= byPath[rel].bytes then
        violations[#violations + 1] = rel .. ": 字节数与 manifest 不一致 " .. tostring(#raw) .. " != " .. tostring(byPath[rel].bytes)
      end
      if sha256.hex(raw) ~= byPath[rel].sha256 then
        violations[#violations + 1] = rel .. ": SHA-256 与 manifest 不一致"
      end
    end
    assert.are.same({}, violations, table.concat(violations, "\n"))
  end)

  it("spoke 引用边界契约：仅 ADR-0005 白名单低频控制面、面板深模块与 tests/ 可 require spoke.api，禁止深层引用内部模块", function()
    assert.are.same({}, collect_spoke_reference_violations())
  end)

  it("spoke 引用边界契约正负例自测：精确放行白名单文件，拦截共享端、战场模拟、视图数据面与绕过 api.lua 的深层引用", function()
    local allowed = 'local s = require("common.packages.spoke.api")\nreturn s\n'

    local authorized = {
      "server/gate/host.lua",
      "server/gate/runtime.lua",
      "server/gate/purchase.lua",
      "server/gate/persistence.lua",
      "server/gate/transactions.lua",
      "client/gate/bootstrap.lua",
      "client/gate/channel.lua",
      "client/arena_panels/api.lua",
      "client/arena_panels/hud_model.lua",
      "client/arena_panels/leaderboard_model.lua",
      "client/arena_panels/ui_layout.lua",
      "tests/unit/snake/probe_test.lua",
    }
    for _, path in ipairs(authorized) do
      assert.is_true(is_spoke_importer(path), path)
      assert.are.same({}, find_spoke_reference_violations(path, allowed), path)
    end

    local forbidden = {
      "common/arena_rules/api.lua",
      "common/arena_rules/config.lua",
      "common/arena_messages/api.lua",
      "common/arena_messages/protocol.lua",
      "server/arena/api.lua",
      "server/arena/simulation.lua",
      "server/arena/snapshot.lua",
      "server/gate/api.lua",
      "client/gate/api.lua",
      "client/gate/input.lua",
      "client/arena_view/api.lua",
      "client/arena_view/interpolation.lua",
      "client/arena_view/entity_model.lua",
      "client/arena_panels/init.lua",
      "client/arena_panels/nested/hud_model.lua",
      "client/arena_panels_extra/hud_model.lua",
    }
    for _, path in ipairs(forbidden) do
      assert.is_false(is_spoke_importer(path), path)
      local leaked = find_spoke_reference_violations(path, allowed)
      assert.are.equal(1, #leaked, path)
      assert.is_truthy(leaked[1]:find("spoke.api", 1, true), leaked[1])
      assert.is_truthy(leaked[1]:find("ADR-0005", 1, true), leaked[1])
    end

    for _, importer in ipairs({
      "server/gate/host.lua",
      "server/gate/runtime.lua",
      "server/gate/transactions.lua",
      "client/gate/bootstrap.lua",
      "client/gate/channel.lua",
      "client/arena_panels/hud_model.lua",
      "tests/unit/snake/probe_test.lua",
    }) do
      local deep = find_spoke_reference_violations(importer,
        'local s = require("common.packages.spoke.runtime.epoch")\nreturn s\n')
      assert.are.equal(1, #deep)
      assert.is_truthy(deep[1]:find("深层引用", 1, true), deep[1])
      local stateDeep = find_spoke_reference_violations(importer,
        'local s = require("common.packages.spoke.reactive.state")\nreturn s\n')
      assert.are.equal(1, #stateDeep)
      assert.is_truthy(stateDeep[1]:find("深层引用", 1, true), stateDeep[1])
    end

    local slashDeep = find_spoke_reference_violations("server/gate/host.lua",
      [=[local s = require("common\x2fpackages\x2fspoke\x2fruntime\x2fepoch")]=])
    assert.are.equal(1, #slashDeep)
    assert.is_truthy(slashDeep[1]:find("深层引用", 1, true), slashDeep[1])
    assert.is_truthy(slashDeep[1]:find("common.packages.spoke.runtime.epoch", 1, true), slashDeep[1])

    local panelDeep = find_spoke_reference_violations("client/arena_panels/hud_model.lua",
      [=[local s = require("common\x2fpackages\x2fspoke\x2freactive\x2fstate")]=])
    assert.are.equal(1, #panelDeep, table.concat(panelDeep, "\n"))
    assert.is_truthy(panelDeep[1]:find("深层引用", 1, true), panelDeep[1])
    assert.is_truthy(panelDeep[1]:find("common.packages.spoke.reactive.state", 1, true), panelDeep[1])
  end)

  it("短字符串解码共用实现处理合法转义并拒绝畸形输入", function()
    assert.are.equal("A\x41\n\46", decode_short_string("\\x41\\x41\\n\\046"))
    assert.are.equal("中", decode_short_string("\\u{4e2d}"))
    assert.are.equal("ab", decode_short_string("a\\z \t\n b"))
    assert.is_nil(decode_short_string("\\xG1"))
    assert.is_nil(decode_short_string("\\256"))
    assert.is_nil(decode_short_string("\\u{D800}"))
    assert.is_nil(decode_short_string("\\q"))
    assert.is_nil(decode_short_string("abc\\"))
  end)

  it("显式 _G.require 参与跨端、门面与环诊断而 obj.require 不成边", function()
    local sample = table.concat({
      'local a = _G.require("server.arena.api")',
      'local b = _G.require ("client.gate.inner")',
      'local c = obj.require("server.arena.inner")',
      'local d = factory.require("server.gate.inner")',
    }, "\n")
    assert.are.same({ "server.arena.api", "client.gate.inner" }, find_static_requires(sample))

    local module_of = {
      ["server.alpha.api"] = "server.alpha",
      ["server.alpha.inner"] = "server.alpha",
      ["server.beta.api"] = "server.beta",
      ["server.beta.inner"] = "server.beta",
      ["client.gamma.api"] = "client.gamma",
    }
    local prefixes = { "server.alpha", "server.beta", "client.gamma" }

    local realm_edges = collect_module_require_edges({
      { path = "server/alpha/probe.lua", src = '_G.require("client.gamma.api")', src_module = "server.alpha.inner" },
      { path = "server/alpha/other.lua", src = 'obj.require("client.gamma.inner")', src_module = "server.alpha.inner" },
    }, module_of, prefixes)
    local realm_violations = check_module_boundaries(realm_edges, module_of)
    assert.are.equal(1, #realm_violations)
    assert.is_truthy(realm_violations[1]:find("forbidden_realm:", 1, true))

    local facade_edges = collect_module_require_edges({
      { path = "server/alpha/probe.lua", src = '_G.require("server.beta.inner")', src_module = "server.alpha.inner" },
    }, module_of, prefixes)
    local facade_violations = check_module_boundaries(facade_edges, module_of)
    assert.is_true(#facade_violations >= 1)
    assert.is_truthy(facade_violations[1]:find("facade_bypass:", 1, true))

    local cycle_edges = collect_module_require_edges({
      { path = "server/alpha/api.lua", src = '_G.require("server.beta.api")', src_module = "server.alpha" },
      { path = "server/beta/api.lua", src = '_G.require("server.alpha.api")', src_module = "server.beta" },
    }, module_of, prefixes)
    local cycle_violations = check_module_boundaries(cycle_edges, module_of)
    local found_module_cycle = false
    for _, message in ipairs(cycle_violations) do
      if message:find("module_cycle:", 1, true) then
        found_module_cycle = true
      end
    end
    assert.is_true(found_module_cycle)

    local unit_hits = find_unit_facade_violations(
      "tests/unit/snake/probe_test.lua",
      'local deep = _G.require("server.arena.state")'
    )
    assert.are.equal(1, #unit_hits)
  end)

  it("竞技场门面不再暴露仅供测试的规则与状态后门", function()
    local arena = require("server.arena.api")
    local exports = {}
    for key in pairs(arena) do
      exports[#exports + 1] = key
    end
    table.sort(exports)
    assert.are.same({ "PHASES", "Simulation" }, exports)
    for _, method in ipairs({ "set_permanent_levels", "remove_pickup" }) do
      assert.is_nil(arena.Simulation[method], method)
    end
    local options = setmetatable({}, {
      __index = function(_, key)
        assert.are_not.equal("permanent_upgrades", key)
      end,
    })
    assert.is_table(arena.Simulation.new(options))
    assert.is_nil(require("server.arena.events").build)
    assert.is_nil(require("server.arena.attributes").segment_collision_radius_m)
    assert.is_nil(require("server.arena.collision").head_on_body_contact)
    local drop_pool = require("server.arena.drop_pool")
    assert.is_nil(drop_pool.lifetime_ticks)
    assert.is_nil(drop_pool.set_pickup_cooldown)
    assert.is_nil(require("server.arena.pickups").apply_cooldown)
    local accounts = require("server.arena.accounts")
    assert.is_nil(accounts.from_permanent_upgrades)
    assert.is_nil(accounts.set_permanent_levels)
    local absorption = require("server.arena.absorption")
    for _, removed in ipairs({
      "can_absorb",
      "effective_radius_m",
      "is_in_forward_semicircle",
      "attraction_speed_mps",
      "advance_absorbed_pickup",
    }) do
      assert.is_nil(absorption[removed], removed)
    end
    local absorption_exports = {}
    for key in pairs(absorption) do
      absorption_exports[#absorption_exports + 1] = key
    end
    table.sort(absorption_exports)
    assert.are.same({ "step" }, absorption_exports)
    local ai_exports = {}
    for key in pairs(require("server.arena.npc_ai")) do
      ai_exports[#ai_exports + 1] = key
    end
    table.sort(ai_exports)
    assert.are.same({ "initialize_pending", "step" }, ai_exports)
  end)

  it("服务端门面仅转发 Host 的宿主与运维入口", function()
    local app = require("server.gate.api")
    local exports = {}
    for key in pairs(app) do
      exports[#exports + 1] = key
    end
    assert.are.same({ "Host" }, exports)
    assert.is_nil(getmetatable(app))
    assert.is_nil(getmetatable(app.Host))
    local methods = {}
    for key, value in pairs(app.Host) do
      if key == "LEADERBOARD" then
        assert.is_table(value)
      else
        assert.is_function(value)
      end
      methods[#methods + 1] = key
    end
    table.sort(methods)
    assert.are.same({
      "LEADERBOARD", "broadcast", "dispose", "get_account_errors", "get_account_status", "load_account",
      "mount", "refresh_leaderboard", "retry_pending_leaderboards", "retry_pending_purchase", "send_to",
    }, methods)
  end)

  it("客户端与布局公开模块不暴露已拆除的手工步进和分配包装", function()
    local client_app = require("client.gate.api")
    local ui_kit = require("client.arena_panels.api")
    assert.is_nil(client_app.Bootstrap.advance)
    assert.is_nil(ui_kit.Layout.compute)
    assert.is_function(client_app.Bootstrap.view)
    assert.is_function(client_app.Bootstrap.input)
    assert.is_function(ui_kit.Layout.compute_into)
    assert.is_function(ui_kit.Layout.new_frame)
    assert.is_table(client_app.Input)

    local client_exports = {}
    for key in pairs(client_app) do
      client_exports[#client_exports + 1] = key
    end
    table.sort(client_exports)
    assert.are.same({ "Bootstrap", "Input" }, client_exports)

    assert.is_nil(client_app.Bootstrap.StaticScope)

    local ui_exports = {}
    for key in pairs(ui_kit) do
      ui_exports[#ui_exports + 1] = key
    end
    table.sort(ui_exports)
    assert.are.same({
      "ColorPanel", "GmPanel", "HudPanel", "Layout",
      "LayoutUtil", "LeaderboardPanel", "RevivePanel", "Tokens", "skill_name",
    }, ui_exports)
    assert.is_nil(ui_kit.HudModel)
    assert.is_nil(ui_kit.ReviveModel)
    assert.is_nil(ui_kit.RevivePanel._update_model)
    assert.is_nil(ui_kit.RevivePanel._apply_receipt_model)
    assert.is_nil(ui_kit.GmConfig)
    assert.is_nil(ui_kit.GmPanel.collapse)
    assert.is_nil(ui_kit.GmPanel.set_entry_visible)
    assert.is_nil(ui_kit.GmPanel._apply_state)
    assert.is_nil(ui_kit.LeaderboardModel)
    assert.is_nil(ui_kit.GmModel)

    local layout_util_exports = {}
    for key in pairs(ui_kit.LayoutUtil) do
      layout_util_exports[#layout_util_exports + 1] = key
    end
    table.sort(layout_util_exports)
    assert.are.same({ "round4", "scaled_font", "valid_resolution" }, layout_util_exports)
    assert.is_nil(ui_kit.LayoutUtil.round)
    assert.is_nil(ui_kit.LayoutUtil.floor4)

    local forbidden_input_options = {
      gate = true, client_id = true, tick_rate = true, deadzone = true, request_prefix = true,
    }
    local input_options = setmetatable({ send = function() return true end }, {
      __index = function(_, key)
        assert.is_nil(forbidden_input_options[key], "Input.new 不应再读取构造覆盖选项: " .. tostring(key))
        return nil
      end,
    })
    local input = client_app.Input.new(input_options)
    assert.is_nil(input.tick)
    assert.is_nil(input.pending_direction)
  end)

  it("服务端 gate 内部模块不回流已拆除的测试导出与构造参数", function()
    local harness = require("tests.support.server_gate_harness")
    assert.is_nil(harness.Transactions)
    assert.is_nil(harness.Purchase)
    local persistence_module = require("server.gate.persistence")
    assert.is_nil(persistence_module.new_default_record)
    assert.is_nil(persistence_module.to_account_context)
    assert.is_nil(persistence_module.get_account)
    assert.is_nil(persistence_module.record_currency_spend)

    local persistence_options = setmetatable({}, {
      __index = function(_, key)
        assert.are_not.equal("backoff", key, "Persistence.new 不应再读取 backoff 选项")
        return nil
      end,
    })
    local persistence = persistence_module.new(persistence_options)
    assert.is_nil(rawget(persistence, "_backoff"))
    persistence:dispose()

    local purchase_module = require("server.gate.purchase")
    assert.is_nil(purchase_module.PHASE)
    assert.is_nil(purchase_module.get_pending)
    local noop = function() end
    local disposed_purchase = purchase_module.new({
      persistence = {},
      commerce = {},
      arena = {
        validate_purchase = noop,
        apply_purchase = noop,
        sync_account_context = noop,
      },
    })
    local pre_created_binding = disposed_purchase:player_epoch("disposed-account")
    disposed_purchase:dispose()
    local mount_ok, mount_err = pcall(disposed_purchase.mount, disposed_purchase, {})
    assert.is_false(mount_ok)
    assert.is_truthy(tostring(mount_err):find("已释放", 1, true))
    local epoch_ok, epoch_err = pcall(disposed_purchase.player_epoch, disposed_purchase, "disposed-account")
    assert.is_false(epoch_ok)
    assert.is_truthy(tostring(epoch_err):find("已释放", 1, true))
    local spoke = require("common.packages.spoke.api")
    local tree, fault = spoke.SpokeTree.spawn_manual(pre_created_binding, nil, { rollback_on_error = true })
    if tree ~= nil then
      tree:dispose()
    end
    assert.is_truthy(fault)
    assert.is_truthy(tostring(fault):find("已释放", 1, true))
    assert.is_nil(require("server.gate.runtime").encode_message)
  end)

  it("单元测试门面准入契约：默认仅允许公开门面，精确白名单只保留实现不变量", function()
    local violations = collect_unit_facade_violations()
    assert.are.same({}, violations, table.concat(violations, "\n"))
    assert.are.same({}, validate_unit_facade_whitelist(UNIT_FACADE_WHITELIST))
  end)

  it("单元测试门面准入正负例自测：放行门面与支撑层，拦截深引及白名单越权", function()
    local facade = 'local Core = require("server.arena.api")\n'
      .. 'local Layout = require("client.arena_panels.api")\n'
    assert.are.same({}, find_unit_facade_violations("tests/unit/snake/probe_test.lua", facade))
    assert.are.same({}, find_unit_facade_violations(
      "tests/support/probe.lua",
      'local State = require("server.arena.state")'
    ))
    assert.are.same({}, find_unit_facade_violations(
      "tests/native/repo_contracts_test.lua",
      'local State = require("server.arena.state")'
    ))
    assert.are.same({}, find_unit_facade_violations(
      "tests/unit/snake/probe_test.lua",
      '-- require("server.arena.state")\nreturn require("server.main") and require("client.main")'
    ))
    assert.are.same({}, find_unit_facade_violations(
      "tests/unit/snake/probe_test.lua",
      'local note = [[require("server.arena.state")]]\n'
        .. 'local dynamic = require("server.arena." .. module_name)'
    ))

    local deep = find_unit_facade_violations("tests/unit/snake/probe_test.lua", table.concat({
      'local State = require("server.arena.state")',
      'local Layout = require("client.arena_panels.ui_layout")',
      'local LongState = require [[server.arena.state]]',
      'local SlashState = require("server/arena/state")',
    }, "\n"))
    assert.are.equal(4, #deep)
    assert.is_truthy(deep[1]:find("server.arena.state", 1, true))
    assert.is_truthy(deep[2]:find("client.arena_panels.ui_layout", 1, true))
    assert.is_truthy(deep[3]:find("server.arena.state", 1, true))
    assert.is_truthy(deep[4]:find("server.arena.state", 1, true))

    local syntax_hits = find_unit_facade_violations("tests/unit/snake/probe_test.lua", table.concat({
      [=[local A = require("server\x2earena.state")]=],
      "local B = require 'server.arena.state'.new",
      "local C = require -- 调用后注释\n (\n --[[ 实参前块注释 ]] 'server/arena/state'\n)",
      [=[local D = require("server\u{2e}arena\046state")]=],
    }, "\n"))
    assert.are.equal(4, #syntax_hits)
    for _, hit in ipairs(syntax_hits) do
      assert.is_truthy(hit:find("server.arena.state", 1, true), hit)
    end

    assert.are.same({}, find_unit_facade_violations("tests/unit/snake/probe_test.lua", table.concat({
      [=[local A = require( -- 注释
      "server\x2earena\x2eapi" )]=],
      "local B = require [[server.arena.api]]",
      [=[local C = [[require('server.arena.state')]]]=],
      [=[local D = "require('server.arena.state')"]=],
      "-- require('server.arena.state')",
      "local E = require('server.arena.' .. module_name)",
    }, "\n")))

    assert.are.same({}, find_unit_facade_violations(
      "tests/unit/snake/performance_test.lua",
      'local SpatialGrid = require("server.arena.spatial_grid")'
    ))
    local overreach = find_unit_facade_violations("tests/unit/snake/performance_test.lua", table.concat({
      'local SpatialGrid = require("server.arena.spatial_grid")',
      'local Revive = require("server.arena.revive")',
    }, "\n"))
    assert.are.equal(1, #overreach)
    assert.is_truthy(overreach[1]:find("server.arena.revive", 1, true))
    local wrongPath = find_unit_facade_violations(
      "tests/unit/snake/other_test.lua",
      'local SpatialGrid = require("server.arena.spatial_grid")'
    )
    assert.are.equal(1, #wrongPath)

    local violations = validate_unit_facade_whitelist({
      ["tests/unit/snake"] = {
        invariant = "目录路径不得作为豁免",
        modules = { ["server.arena.*"] = true },
      },
      ["tests/unit/snake/probe_test.lua"] = {
        modules = { ["server.arena.state"] = true },
      },
      ["tests/support/probe.lua"] = {
        invariant = "支撑层不需要白名单",
        modules = { ["server.arena.state"] = true },
      },
    })
    assert.are.equal(4, #violations)
  end)

  it("目录即深模块边界契约：三端源码与 tests/support 零环、无跨端 require、无 init.lua、跨模块必经 api.lua", function()
    local files = collect_runtime_lua_files()
    local moduleDirs, dirSeen = {}, {}
    for _, path in ipairs(files) do
      local dir = path:match("^(.*)/[^/]+$")
      if dir and dir ~= "common" and dir ~= "server" and dir ~= "client" and not dirSeen[dir] then
        dirSeen[dir] = true
        moduleDirs[#moduleDirs + 1] = dir
      end
    end
    table.sort(moduleDirs)
    assert.is_true(#moduleDirs >= 4, "深模块目录数异常偏少: " .. tostring(#moduleDirs))

    local moduleOf = {}
    local initViolations = {}
    for _, dir in ipairs(moduleDirs) do
      local modName = dir:gsub("/", ".")
      local hasApi = false
      for _, path in ipairs(files) do
        local d = path:match("^(.*)/[^/]+$")
        if d == dir then
          moduleOf[path:gsub("%.lua$", ""):gsub("/", ".")] = modName
          if path == dir .. "/api.lua" then hasApi = true end
        end
      end
      assert.is_true(hasApi, dir .. " 缺少模块门面 api.lua")
    end
    for _, path in ipairs(files) do
      if path:match("init%.lua$") then
        initViolations[#initViolations + 1] = path .. ": 业务模块禁止使用 init.lua，请使用 api.lua"
      end
    end
    assert.are.same({}, initViolations)

    for _, realm in ipairs({ "server", "client" }) do
      local mainPath = realm .. "/main.lua"
      if read_text(mainPath) then
        moduleOf[realm .. ".main"] = realm .. ".entry"
      end
    end

    local sources = {}
    for _, path in ipairs(files) do
      local src = path:gsub("%.lua$", ""):gsub("/", ".")
      assert.is_not_nil(moduleOf[src], "业务文件未归属任何模块: " .. path)
      sources[#sources + 1] = { path = path, src = read_text(path), src_module = moduleOf[src] }
    end
    local supportTargets = {}
    for _, path in ipairs(list_lua_files_recursive("tests/support")) do
      local src_key = path:gsub("%.lua$", ""):gsub("/", ".")
      supportTargets[src_key] = true
      sources[#sources + 1] = { path = path, src = read_text(path), src_module = src_key }
    end
    local modulePrefixes = {}
    for _, dir in ipairs(moduleDirs) do modulePrefixes[#modulePrefixes + 1] = dir:gsub("/", ".") end
    table.sort(modulePrefixes, function(a, b)
      if #a ~= #b then return #a > #b end
      return a < b
    end)
    local edges = collect_module_require_edges(
      sources, moduleOf, modulePrefixes, SUPPORT_DEEP_REQUIRE_ALLOWLIST, supportTargets)
    assert.is_true(#edges > 0, "未提取到任何 require 边")
    local violations = check_module_boundaries(edges, moduleOf)
    assert.are.same({}, violations, table.concat(violations, "\n"))
  end)

  it("深模块边界契约负例自测：精准拦截循环依赖、绕过门面穿透与违规跨端方向", function()
    local fakeModOf = {
      ["server.alpha.api"] = "server.alpha",
      ["server.alpha.inner"] = "server.alpha",
      ["server.beta.api"] = "server.beta",
      ["server.beta.inner"] = "server.beta",
      ["server.arena.api"] = "server.arena",
      ["server.arena.inner"] = "server.arena",
      ["server.gate.api"] = "server.gate",
      ["server.gate.inner"] = "server.gate",
      ["client.gamma.api"] = "client.gamma",
      ["client.gamma.inner"] = "client.gamma",
      ["client.gate.api"] = "client.gate",
      ["client.gate.inner"] = "client.gate",
      ["client.arena_view.api"] = "client.arena_view",
      ["client.arena_view.inner"] = "client.arena_view",
      ["client.arena_panels.api"] = "client.arena_panels",
      ["client.arena_panels.inner"] = "client.arena_panels",
      ["common.arena_rules.api"] = "common.arena_rules",
      ["common.arena_rules.inner"] = "common.arena_rules",
      ["common.arena_messages.api"] = "common.arena_messages",
      ["common.arena_messages.inner"] = "common.arena_messages",
    }

    local vBypass = check_module_boundaries({
      { src = "server.alpha.inner", dst = "server.beta.inner" },
    }, fakeModOf)
    assert.is_true(#vBypass == 1 and vBypass[1]:find("facade_bypass:", 1, true) ~= nil)

    local vClientBypass = check_module_boundaries({
      { src = "client.gate.inner", dst = "client.arena_view.inner" },
      { src = "client.arena_panels.inner", dst = "client.arena_view.inner" },
    }, fakeModOf)
    assert.are.equal(2, #vClientBypass)
    for _, msg in ipairs(vClientBypass) do
      assert.is_truthy(msg:find("facade_bypass:", 1, true), msg)
    end

    local vRealm = check_module_boundaries({
      { src = "server.alpha.inner", dst = "client.gamma.api" },
      { src = "client.gamma.inner", dst = "server.beta.api" },
      { src = "common.arena_rules.inner", dst = "server.alpha.api" },
    }, fakeModOf)
    assert.are.equal(3, #vRealm)
    for _, msg in ipairs(vRealm) do
      assert.is_truthy(msg:find("forbidden_realm:", 1, true), msg)
    end

    local vAllowedCommon = check_module_boundaries({
      { src = "common.arena_messages.inner", dst = "common.arena_rules.api" },
    }, fakeModOf)
    assert.are.same({}, vAllowedCommon)

    local vForbiddenCommon = check_module_boundaries({
      { src = "common.arena_rules.inner", dst = "common.arena_messages.api" },
    }, fakeModOf)
    assert.are.equal(1, #vForbiddenCommon)
    assert.is_truthy(vForbiddenCommon[1]:find("forbidden_direction:", 1, true), vForbiddenCommon[1])

    local vAllowedServer = check_module_boundaries({
      { src = "server.gate.inner", dst = "server.arena.api" },
    }, fakeModOf)
    assert.are.same({}, vAllowedServer)

    local vForbiddenServer = check_module_boundaries({
      { src = "server.arena.inner", dst = "server.gate.api" },
    }, fakeModOf)
    assert.are.equal(1, #vForbiddenServer)
    assert.is_truthy(vForbiddenServer[1]:find("forbidden_direction:", 1, true), vForbiddenServer[1])

    local vAllowedClient = check_module_boundaries({
      { src = "client.gate.inner", dst = "client.arena_view.api" },
      { src = "client.gate.inner", dst = "client.arena_panels.api" },
      { src = "client.arena_panels.inner", dst = "client.arena_view.api" },
    }, fakeModOf)
    assert.are.same({}, vAllowedClient)

    local vForbiddenClient = check_module_boundaries({
      { src = "client.arena_view.inner", dst = "client.gate.api" },
      { src = "client.arena_panels.inner", dst = "client.gate.api" },
      { src = "client.arena_view.inner", dst = "client.arena_panels.api" },
    }, fakeModOf)
    assert.are.equal(3, #vForbiddenClient)
    for _, msg in ipairs(vForbiddenClient) do
      assert.is_truthy(msg:find("forbidden_direction:", 1, true), msg)
    end

    local vCycle = check_module_boundaries({
      { src = "server.alpha.inner", dst = "server.beta.api" },
      { src = "server.beta.api", dst = "server.beta.inner" },
      { src = "server.beta.inner", dst = "server.alpha.api" },
      { src = "server.alpha.api", dst = "server.alpha.inner" },
    }, fakeModOf)
    local hasFileCycle, hasModCycle = false, false
    for _, msg in ipairs(vCycle) do
      if msg:find("file_cycle:", 1, true) then hasFileCycle = true end
      if msg:find("module_cycle:", 1, true) then hasModCycle = true end
    end
    assert.is_true(hasFileCycle, "应拦截文件级循环依赖")
    assert.is_true(hasModCycle, "应拦截模块级循环依赖")

    for path, entry in pairs(SUPPORT_DEEP_REQUIRE_ALLOWLIST) do
      assert.is_truthy(path:match("^tests/support/[^/]+%.lua$"), path)
      assert.is_string(entry.reason)
      assert.is_true(#entry.reason > 0)
      for module_name in pairs(entry.modules) do
        assert.is_nil(module_name:find("*", 1, true), module_name)
      end
    end

    local fakeAllowlist = {
      ["tests/support/legacy.lua"] = {
        reason = "仅放行一个历史模块",
        modules = { ["server.arena.state"] = true },
      },
    }
    local sources = {
      {
        path = "tests/support/clean.lua",
        src = table.concat({
          '-- require("server.arena.state")',
          'local text = "require(\'server.arena.spawn\')" -- 字符串中的假 require 不算',
          'local facade = require --[[ 注释 ]] ( "server/arena/api" )',
          'return facade, text',
        }, "\n"),
      },
      {
        path = "tests/support/new_probe.lua",
        src = table.concat({
          'local a = require("server/arena/state")',
          'local b = require [[server.arena.spawn]]',
          'local c = require("server.arena." .. suffix)',
        }, "\n"),
      },
      {
        path = "tests/support/legacy.lua",
        src = 'require("server.arena.state")\nrequire("server.arena.revive")',
      },
    }
    local fakeModuleOf = {
      ["server.arena.api"] = "server.arena",
      ["server.arena.state"] = "server.arena",
      ["server.arena.spawn"] = "server.arena",
      ["server.arena.revive"] = "server.arena",
    }
    local extracted = collect_module_require_edges(sources, fakeModuleOf, { "server.arena" }, fakeAllowlist)
    assert.are.equal(5, #extracted)
    local foundExemptEdge = false
    for _, edge in ipairs(extracted) do
      if edge.src == "tests.support.legacy" and edge.dst == "server.arena.state" then
        foundExemptEdge = true
        assert.is_true(edge.facade_exempt)
      end
    end
    assert.is_true(foundExemptEdge, "白名单豁免只抑制深引诊断，不得丢弃环检查边")
    local supportViolations = check_module_boundaries(extracted, {})
    assert.are.equal(3, #supportViolations, table.concat(supportViolations, "\n"))
    for _, message in ipairs(supportViolations) do
      assert.is_truthy(message:find("facade_bypass:", 1, true), message)
    end

    local extraArgEdges = collect_module_require_edges({
      {
        path = "client/gate/probe.lua",
        src_module = "client.gate",
        src = table.concat({
          'local A = require("server.arena.api", nil)',
          'local B = require("server/arena/inner", 1, true)',
          'local C = require("server.arena." .. suffix, nil)',
        }, "\n"),
      },
    }, fakeModOf, { "server.arena", "client.gate" })
    assert.are.equal(2, #extraArgEdges, "带额外实参的字面量 require 必须成边，动态拼接仍不成边")
    local extraArgViolations = check_module_boundaries(extraArgEdges, fakeModOf)
    local realmHits, bypassHits = 0, 0
    for _, message in ipairs(extraArgViolations) do
      if message:find("forbidden_realm:", 1, true) then realmHits = realmHits + 1 end
      if message:find("facade_bypass:", 1, true) then bypassHits = bypassHits + 1 end
    end
    assert.are.equal(2, realmHits, table.concat(extraArgViolations, "\n"))
    assert.are.equal(1, bypassHits, table.concat(extraArgViolations, "\n"))

    local supportCycleSources = {
      {
        path = "tests/support/alpha.lua",
        src_module = "tests.support.alpha",
        src = 'return require("tests.support.beta")',
      },
      {
        path = "tests/support/beta.lua",
        src_module = "tests.support.beta",
        src = 'return require("tests.support.alpha")',
      },
    }
    local supportCycleTargets = {
      ["tests.support.alpha"] = true,
      ["tests.support.beta"] = true,
    }
    local supportCycleEdges = collect_module_require_edges(
      supportCycleSources, {}, {}, nil, supportCycleTargets)
    assert.are.equal(2, #supportCycleEdges)
    local supportCycleViolations = check_module_boundaries(supportCycleEdges, {})
    local hasSupportFileCycle = false
    for _, message in ipairs(supportCycleViolations) do
      if message:find("file_cycle:", 1, true)
        and message:find("tests.support.alpha", 1, true)
        and message:find("tests.support.beta", 1, true)
      then
        hasSupportFileCycle = true
      end
      assert.is_nil(message:find("facade_bypass:", 1, true), message)
      assert.is_nil(message:find("module_cycle:", 1, true), message)
    end
    assert.is_true(hasSupportFileCycle, table.concat(supportCycleViolations, "\n"))
  end)

  it("SE 沙箱契约：三端运行时（排除 packages/ 与 _trigger/）禁止调用被裁剪的标准库", function()
    local violations = {}
    for _, path in ipairs(collect_runtime_lua_files()) do
      for _, message in ipairs(find_sandbox_library_violations(path, read_text(path))) do
        violations[#violations + 1] = message
      end
    end
    table.sort(violations)
    assert.are.same({}, violations)
  end)

  it("宿主适配类型契约：client/gate 与 server/gate 禁止 userdata 的 type() 白名单比较", function()
    local files = collect_host_adapter_lua_files()
    assert.is_true(#files > 0, "宿主适配目录下未找到任何 Lua 文件")
    local violations = {}
    for _, path in ipairs(files) do
      for _, message in ipairs(find_engine_type_userdata_violations(path, read_text(path))) do
        violations[#violations + 1] = message
      end
    end
    assert.are.same({}, violations, table.concat(violations, "\n"))
  end)

  it("宿主适配类型契约负例自测：拦截正向反向比较，豁免注释、普通文本与 Lua 参数校验", function()
    local badSamples = {
      { src = [[if type(vec) == "userdata" then return vec end]], count = 1 },
      { src = [[if type(vec)=="userdata" then return vec end]], count = 1 },
      { src = [[if type(remote)~='userdata' and type(f(x)) == "userdata" then return nil end]], count = 2 },
      { src = [[if "userdata" == type(vec) then return nil end]], count = 1 },
      { src = [[if "userdata"==type(vec) then return nil end]], count = 1 },
      { src = [[if 'userdata'~=type(remote) or type(remote) == 'userdata' then return nil end]], count = 2 },
    }
    for _, sample in ipairs(badSamples) do
      local hits = find_engine_type_userdata_violations("client/gate/fixture.lua", sample.src)
      assert.are.equal(sample.count, #hits, sample.src)
      for _, hit in ipairs(hits) do
        assert.is_truthy(hit:find("禁止以", 1, true), hit)
        assert.is_truthy(hit:find("userdata", 1, true), hit)
      end
    end

    local cleanLua = table.concat({
      [[-- type(x) == "userdata" 注释中的写法不应误报]],
      [[local note = "type(x) == 'userdata'"]],
      [[local tag = "userdata"]],
      [[if tag == "userdata" then return true end]],
      [[if type(options)~="table" or "number"==type(count) then return false end]],
      "local longText = [=[ type(x) == \"userdata\" ]=]",
      "return note, tag, longText",
    }, string.char(10))
    assert.are.same({}, find_engine_type_userdata_violations("client/gate/fixture.lua", cleanLua))
  end)

  it("子进程隐藏窗口契约：tools/ 与 tests/ 中 PowerShell Start-Process 必须显式隐藏窗口", function()
    local files, violations = collect_start_process_violations()
    assert.is_true(#files >= 20, "扫描范围内文件数异常偏少: " .. tostring(#files))
    assert.are.same({}, violations, table.concat(violations, "\n"))
  end)

  it("子进程隐藏窗口契约正负例自测：拦截裸 Start-Process，放行隐藏参数、豁免注释、注释与文本", function()
    local badSamples = {
      {
        path = "tools/fixture.ps1",
        src = "$p = Start-Process -FilePath $lua -ArgumentList $script -PassThru",
        count = 1,
      },
      {
        path = "tools/fixture.ps1",
        src = 'Start-Process -FilePath $lua -ArgumentList "-WindowStyle Hidden" -PassThru',
        count = 1,
      },
      {
        path = "tools/fixture.ps1",
        src = "$a = Start-Process a -PassThru; $b = Start-Process b -WindowStyle Hidden -PassThru",
        count = 1,
      },
      {
        path = "tools/fixture.ps1",
        src = table.concat({ "START-PROCESS -FilePath x `", "  -PassThru" }, "\n"),
        count = 1,
      },
      {
        path = "tests/native/fixture_test.lua",
        src = table.concat({
          "local ps = [=[",
          "$p = Start-Process -FilePath $lua -PassThru",
          "$p = Start-Process -FilePath $lua -WindowStyle Hidden -PassThru",
          "]=]",
          "return ps",
        }, "\n"),
        count = 1,
      },
    }
    for _, sample in ipairs(badSamples) do
      local hits = find_start_process_violations(sample.path, sample.src)
      assert.are.equal(sample.count, #hits, sample.src)
      for _, hit in ipairs(hits) do
        assert.is_truthy(hit:find("-WindowStyle Hidden", 1, true), hit)
      end
    end

    local cleanPs = table.concat({
      "$p = Start-Process -FilePath $lua -ArgumentList @($script) -WindowStyle Hidden -PassThru",
      "Start-Process pwsh -WindowStyle=Hidden",
      "Start-Process ping -NoNewWindow",
      "# Start-Process 注释中的裸调用应豁免",
      "<# Start-Process 多行注释块中的裸调用也应豁免 #>",
      'Write-Output "Start-Process 双引号字符串文本不应误报"',
      "Write-Output 'Start-Process 单引号字符串文本不应误报'",
      "Get-ChildItem -Start-ProcessFoo",
      "$p = Start-Process notepad -PassThru # allow-visible-start-process: 测试需要人工观察交互窗口",
    }, "\n")
    assert.are.same({}, find_start_process_violations("tools/clean.ps1", cleanPs))

    local cleanLua = table.concat({
      "-- local ps = 'Start-Process foo -PassThru'",
      'local plain = "普通文本"',
      'local hidden_ps = [[Start-Process -FilePath $lua -WindowStyle Hidden -PassThru]]',
      "return plain, hidden_ps",
    }, "\n")
    assert.are.same({}, find_start_process_violations("tests/native/clean_test.lua", cleanLua))
    assert.is_false(should_scan_start_process("tests/native/repo_contracts_test.lua"))
    assert.is_false(should_scan_start_process("server/gate/host.lua"))
    assert.is_true(should_scan_start_process("tools/seam.lua"))
    assert.is_true(should_scan_start_process("tools/screenshot_capture.ps1"))
  end)

  it("文本格式契约：一方 Lua、Markdown 与 JSON 使用 LF 且不含 UTF-8 BOM", function()
    local violations = {}
    for _, path in ipairs(collect_text_format_files()) do
      for _, message in ipairs(find_text_format_violations(path, read_text(path))) do
        violations[#violations + 1] = message
      end
    end
    assert.are.same({}, violations, table.concat(violations, "\n"))
  end)

  it("沙箱库与文本格式契约负例自测：屏蔽注释字符串并拦截注入违规", function()
    local sample = table.concat({
      "-- os.time()",
      "local note = 'debug.traceback()'",
      "local a = os.time()",
      "local b = io.open('x')",
      "local c = package.path",
      "local d = debug.traceback()",
      [[local e = require("os")]],
      "local f = require 'io'",
      "return note, a, b, c, d, e, f",
    }, string.char(10))
    local sandboxHits = find_sandbox_library_violations("fixture.lua", sample)
    assert.are.equal(6, #sandboxHits)
    local cleanSample = table.concat({
      "-- os.time()",
      "local note = 'debug.traceback()'",
      "return note",
    }, string.char(10))
    assert.are.same({}, find_sandbox_library_violations("fixture.lua", cleanSample))

    assert.are.same(
      { "fixture.lua: 不得包含 UTF-8 BOM", "fixture.lua: 必须使用 LF，不得包含 CR 或 CRLF" },
      find_text_format_violations("fixture.lua", UTF8_BOM .. "local value = 1" .. string.char(13, 10))
    )
    assert.are.same({}, find_text_format_violations("fixture.lua", "local value = 1" .. string.char(10)))
    assert.is_false(should_scan_text_format("server/_trigger/GlobalVars.lua"))
    assert.is_false(should_scan_text_format("common/packages/spoke/init.lua"))
    assert.is_false(should_scan_text_format("types/packages/spoke.lua"))
    assert.is_true(should_scan_text_format("data/OfficialAsset.lua"))
    assert.is_true(should_scan_text_format(".luacheckrc"))
  end)

  it("一方 Lua 注释语言契约：非指令类注释块须使用中文", function()
    local violations = {}
    for _, path in ipairs(collect_first_party_lua_files()) do
      for _, message in ipairs(find_comment_language_violations(path, read_text(path))) do
        violations[#violations + 1] = message
      end
    end
    assert.are.same({}, violations, table.concat(violations, "\n"))
  end)

  it("中文注释契约负例自测：指令注释豁免，纯英文行注释与块注释被拦截", function()
    local cleanLua = table.concat({
      "-- 中文注释与指令注释都应被豁免",
      "---@param x number",
      "-- luacheck: ignore",
      "local x = 1",
      "return x",
    }, "\n")
    assert.are.same({}, find_comment_language_violations("fixture.lua", cleanLua))

    local badEnglishCommentLua = table.concat({
      "-- initialize player state before tick",
      "local x = 1",
      "--[[ fallback branch when target is missing ]]",
      "return x",
    }, "\n")
    local langHits = find_comment_language_violations("fixture.lua", badEnglishCommentLua)
    assert.are.equal(2, #langHits)
  end)

  it("资源 ID 分层契约：common/arena_rules 与 common/arena_messages 不得出现引擎资源 URI", function()
    local violations = {}
    for _, root in ipairs({ "common/arena_rules", "common/arena_messages" }) do
      local files = list_lua_files_recursive(root)
      assert.is_true(#files > 0, root .. " 目录下未找到任何 Lua 文件")
      for _, path in ipairs(files) do
        local uri = read_text(path):match("[%a][%w%+%-%.]*://[%w_/%-%.]+")
        if uri ~= nil then
          violations[#violations + 1] = path .. ": 内核/协议禁止出现资源 URI " .. uri
        end
      end
    end
    assert.are.same({}, violations, table.concat(violations, "\n"))
  end)

  it("UI 原地重排契约：扫描列表内面板 Init 创建并缓存节点，Update/Relayout 零新建、零查找、零声明式适配与零临时表", function()
    assert.is_true(#UI_INPLACE_REFLOW_FILES >= 1, "UI 原地重排扫描列表不能为空")
    local violations = {}
    for _, path in ipairs(UI_INPLACE_REFLOW_FILES) do
      local src = read_text(path)
      for _, message in ipairs(find_ui_reflow_violations(path, src)) do
        violations[#violations + 1] = message
      end
    end
    assert.are.same({}, violations, table.concat(violations, "\n"))
  end)

  it("UI 原地重排契约负例自测：拦截运行期建节点、查找、声明式适配、临时表与字符串拼接", function()
    local badUi = table.concat({
      "local M = {}",
      "function M:Init(factory)",
      "  self.score = factory:create_label('score')",
      "end",
      "function M:Update(view)",
      "  local cache = {}",
      "  self.score:set_text('积分' .. tostring(view.score))",
      "  self.score:set_text(string.format('%d', view.score))",
      "  local child = self.score:FindFirstChild('x')",
      "  local node = World:CreateUnit('EUITextLabel', {})",
      "  return cache, child, node",
      "end",
      "function M:Relayout(sw, sh)",
      "  self.score.TopAdaptMode = 1",
      "  self.score:set_position(sw, sh)",
      "end",
      "return M",
    }, "\n")
    local hits = find_ui_reflow_violations("fixture.lua", badUi)
    local joined = table.concat(hits, "\n")
    assert.is_truthy(joined:find("CreateUnit", 1, true), joined)
    assert.is_truthy(joined:find("FindFirstChild", 1, true), joined)
    assert.is_truthy(joined:find("AdaptMode", 1, true), joined)
    assert.is_truthy(joined:find("临时表", 1, true), joined)
    assert.is_truthy(joined:find("字符串拼接", 1, true), joined)
    assert.is_truthy(joined:find("string.format", 1, true), joined)

    local missingUpdate = table.concat({
      "function M:Init(factory)",
      "  self.score = factory:create_label('score')",
      "end",
      "function M:Relayout(sw, sh)",
      "  self.score:set_position(sw, sh)",
      "end",
    }, "\n")
    local missingHits = find_ui_reflow_violations("fixture.lua", missingUpdate)
    assert.is_truthy(table.concat(missingHits, "\n"):find("Update", 1, true))

    local cleanUi = table.concat({
      "local M = {}",
      "function M:Init(factory)",
      "  self.score = factory:create_label('score')",
      "  self.score:set_text('')",
      "end",
      "function M:Update(view)",
      "  self.score:set_text(view.score_text)",
      "  self.score:set_visible(true)",
      "end",
      "function M:Relayout(sw, sh)",
      "  self.score:set_position(sw, sh)",
      "  self.score:set_size(sw, sh)",
      "  self.score:set_font_size(20)",
      "end",
      "return M",
    }, "\n")
    assert.are.same({}, find_ui_reflow_violations("fixture.lua", cleanUi))

    local loopHelperBadUi = table.concat({
      "local M = {}",
      "local function update_rows(panel)",
      "  for i = 1, #panel.rows do",
      "    panel.rows[i]:FindFirstChild('x')",
      "  end",
      "end",
      "local function resize_rows(panel)",
      "  local i = 0",
      "  while i < 2 do",
      "    i = i + 1",
      "    panel.score:set_text(string.format('%d', i))",
      "  end",
      "end",
      "function M:Init(factory)",
      "  self.score = factory:create_label('score')",
      "end",
      "function M:Update()",
      "  for i = 1, 2 do",
      "    self.score:set_position(i, i)",
      "  end",
      "  update_rows(self)",
      "  local after_loop = {}",
      "  return after_loop",
      "end",
      "function M:Relayout(sw, sh)",
      "  while sw > 0 do sw = sw - 1 end",
      "  self:relayout_rows(sh)",
      "end",
      "function M:relayout_rows(sh)",
      "  resize_rows(self, sh)",
      "  local node = self.score:CreateImage('bad')",
      "  return node",
      "end",
      "return M",
    }, "\n")
    local loopJoined = table.concat(find_ui_reflow_violations("fixture.lua", loopHelperBadUi), "\n")
    assert.is_truthy(loopJoined:find("FindFirstChild", 1, true), loopJoined)
    assert.is_truthy(loopJoined:find("string.format", 1, true), loopJoined)
    assert.is_truthy(loopJoined:find("CreateImage", 1, true), loopJoined)
    assert.is_truthy(loopJoined:find("临时表", 1, true), loopJoined)

    local cleanLoopUi = table.concat({
      "local M = {}",
      "local function update_rows(panel, values)",
      "  for i = 1, #values do panel.rows[i]:set_text(values[i]) end",
      "end",
      "local function resize_rows(panel, size)",
      "  local i = 0",
      "  while i < #panel.rows do",
      "    i = i + 1",
      "    panel.rows[i]:set_size(size, size)",
      "  end",
      "end",
      "function M:Init(factory) self.score = factory:create_label('score') end",
      "function M:Update(values) update_rows(self, values); return values end",
      "function M:Relayout(sw, sh) resize_rows(self, sw + sh) end",
      "return M",
    }, "\n")
    assert.are.same({}, find_ui_reflow_violations("fixture.lua", cleanLoopUi))

    for _, declaration in ipairs({
      "function M:Update(view)",
      "function M.Update(view)",
      "M.Update = function(view)",
    }) do
      local shadowedUi = table.concat({
        "local M = {}",
        "local function Update() return true end",
        "local function Relayout() return true end",
        "function M:Init(factory)",
        "  self.score = factory:create_label('score')",
        "end",
        declaration,
        "  local cache = {}",
        "  return cache, view",
        "end",
        "function M:Relayout(sw, sh)",
        "  self.score:set_position(sw, sh)",
        "end",
        "return M",
      }, "\n")
      local shadowJoined = table.concat(find_ui_reflow_violations("fixture.lua", shadowedUi), "\n")
      assert.is_truthy(shadowJoined:find("Update 禁止热路径临时表", 1, true), declaration .. "\n" .. shadowJoined)
      assert.is_nil(shadowJoined:find("缺少 Update", 1, true), shadowJoined)
      assert.is_nil(shadowJoined:find("缺少 Relayout", 1, true), shadowJoined)
    end
  end)
end)
