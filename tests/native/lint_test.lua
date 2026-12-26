local lfs = require("lfs")
local luacheck = require("luacheck")
local luacheck_config = require("luacheck.config")

local CACHE_PATH = ".toolcache/luacheck-lint-cache.lua"
local SYNTAX_ROOTS = { "client", "common", "server", "tools", "tests", "data", "types" }
local LINT_ROOTS = { "common", "server", "client", "tools", "tests", "types" }

local textCache = {}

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

local function fnv64(body)
  local h = 0xcbf29ce484222325
  local prime = 0x100000001b3
  for i = 1, #body do
    h = (h ~ body:byte(i)) * prime
  end
  return string.format("%016x", h)
end

local function walk_lua_files(root, out)
  out = out or {}
  local attr = lfs.attributes(root)
  if not attr then
    return out
  end
  if attr.mode == "file" then
    if root:match("%.lua$") then
      out[#out + 1] = root
    end
    return out
  end
  if attr.mode ~= "directory" then
    return out
  end
  for entry in lfs.dir(root) do
    if entry ~= "." and entry ~= ".." then
      walk_lua_files(root .. "/" .. entry, out)
    end
  end
  return out
end

local function should_lint_file(path)
  return not path:match("^types/")
    and not path:match("/packages/")
    and not path:match("^server/_trigger/")
end

local function load_luacheck_stack()
  read_text(".luacheckrc")
  local cfg, err = luacheck_config.load_config(".luacheckrc")
  assert(cfg, "加载 .luacheckrc 失败: " .. tostring(err))
  return luacheck_config.stack_configs({ cfg })
end

local function check_source_with_stack(stack, virtualPath, src)
  local opts = stack:get_options(virtualPath)
  local report = luacheck.check_strings({ src }, { opts })
  return report[1] or {}
end

local function format_issue(path, issue)
  local kind = tostring(issue.code or ""):sub(1, 1) == "0" and "E" or "W"
  return string.format(
    "%s:%d:%d: (%s%s) %s",
    path,
    issue.line or 0,
    issue.column or 0,
    kind,
    tostring(issue.code or "???"),
    luacheck.get_message(issue)
  )
end

local function load_lint_cache(metaKey)
  local f = io.open(CACHE_PATH, "rb")
  if not f then
    return {}
  end
  local raw = f:read("*a")
  f:close()
  local fn = load(raw, "@" .. CACHE_PATH, "t", {})
  if not fn then
    return {}
  end
  local ok, data = pcall(fn)
  if not ok or type(data) ~= "table" or data.meta ~= metaKey or type(data.clean) ~= "table" then
    return {}
  end
  return data.clean
end

local function save_lint_cache(metaKey, clean)
  lfs.mkdir(".toolcache")
  local keys = {}
  for k in pairs(clean) do
    keys[#keys + 1] = k
  end
  table.sort(keys)
  local lines = {
    "return {",
    string.format("  meta = %q,", metaKey),
    "  clean = {",
  }
  for _, k in ipairs(keys) do
    lines[#lines + 1] = string.format("    [%q] = %q,", k, clean[k])
  end
  lines[#lines + 1] = "  },"
  lines[#lines + 1] = "}"
  local body = table.concat(lines, "\n") .. "\n"
  local token = tostring(os.getenv("SE_TEST_PROCESS") or "local"):gsub("[^%w_%-]", "_")
  local tmpPath = string.format("%s.%s.%d.tmp", CACHE_PATH, token, math.floor(os.clock() * 1000000))
  local f = io.open(tmpPath, "wb")
  if not f then
    return
  end
  f:write(body)
  f:close()
  local renamed = os.rename(tmpPath, CACHE_PATH)
  if not renamed then
    os.remove(CACHE_PATH)
    renamed = os.rename(tmpPath, CACHE_PATH)
  end
  if not renamed then
    os.remove(tmpPath)
  end
end

describe("repo Lua syntax & Luacheck static lint", function()
  it("配置文件语法契约：.busted / .luacheckrc / .emmyrc.json 可解析", function()
    for _, path in ipairs({ ".busted", ".luacheckrc" }) do
      local src = read_text(path)
      local fn, err = load(src, "@" .. path, "t")
      assert.is_not_nil(fn, path .. " 语法错误: " .. tostring(err))
    end
    local emmy = require("dkjson").decode(read_text(".emmyrc.json"))
    assert.is_table(emmy)
    assert.are.equal("Lua5.4", emmy.runtime.version)
  end)

  it("Lua 语法契约：全仓 Lua 源码与配置文件均通过编译加载检查", function()
    local files = { ".busted", ".luacheckrc" }
    for _, root in ipairs(SYNTAX_ROOTS) do
      walk_lua_files(root, files)
    end
    table.sort(files)

    local syntaxErrors = {}
    for _, path in ipairs(files) do
      local src = read_text(path)
      local fn, err = load(src, "@" .. path, "t")
      if not fn then
        syntaxErrors[#syntaxErrors + 1] = tostring(err)
      end
    end
    assert.are.same({}, syntaxErrors, table.concat(syntaxErrors, "\n"))
  end)

  it("Luacheck 静态检查：全仓一方 Lua 文件零告警零错误（共享 .luacheckrc 单一真源）", function()
    local stack = load_luacheck_stack()
    local metaKey = luacheck._VERSION .. ":" .. fnv64(read_text(".luacheckrc"))
    local prevClean = load_lint_cache(metaKey)
    local nextClean = {}
    local cacheDirty = false

    local files = { ".busted" }
    for _, root in ipairs(LINT_ROOTS) do
      for _, path in ipairs(walk_lua_files(root)) do
        if should_lint_file(path) then
          files[#files + 1] = path
        end
      end
    end
    table.sort(files)
    assert.is_true(#files >= 10, "Luacheck 扫描文件数异常偏少: " .. tostring(#files))

    local violations = {}
    for _, path in ipairs(files) do
      local src = read_text(path)
      local digest = string.format("%d:%s", #src, fnv64(src))
      if prevClean[path] == digest then
        nextClean[path] = digest
      else
        cacheDirty = true
        local issues = check_source_with_stack(stack, path, src)
        if #issues == 0 then
          nextClean[path] = digest
        else
          for _, issue in ipairs(issues) do
            violations[#violations + 1] = format_issue(path, issue)
          end
        end
      end
    end

    if cacheDirty then
      save_lint_cache(metaKey, nextClean)
    end
    assert.are.same({}, violations, table.concat(violations, "\n"))
  end)

  it("一方 Lua 禁用 goto 与标签跳转以兼容引擎 Lua 解析器", function()
    local violations = {}
    for _, root in ipairs({ "common", "server", "client" }) do
      for _, path in ipairs(walk_lua_files(root)) do
        local stripped = read_text(path)
          :gsub("%-%-%[(=*)%[.-%]%1%]", "")
          :gsub("%-%-[^\n]*", "")
          :gsub('"(\\.|[^"\\])*"', '""')
          :gsub("'(\\.|[^'\\])*'", "''")
        if stripped:find("%f[%a]goto%f[%A]") or stripped:find("::[%w_]+%s*::") then
          violations[#violations + 1] = path
        end
      end
    end
    assert.are.same({}, violations, table.concat(violations, ", "))
  end)

  it("Luacheck 规则负例自测：精准拦截全局污染、未使用符号、只写不读状态与非宿主引擎全局", function()
    local stack = load_luacheck_stack()

    local badPureSample = table.concat({
      "local M = {}",
      "local unusedLocal = 42",
      "function M.run(usedArg, unusedArg, _ignoredArg)",
      "  local writeOnly",
      "  writeOnly = usedArg + 1",
      "  _ = usedArg",
      "  return Vector3.New(usedArg, 0, 0)",
      "end",
      "return M",
    }, "\n")
    local pureIssues = check_source_with_stack(stack, "common/arena_rules/probe.lua", badPureSample)
    local codes = {}
    for _, issue in ipairs(pureIssues) do
      codes[issue.code] = true
    end
    assert.is_true(codes["111"] == true, "应拦截漏写 local 导致的全局变量 _ 污染 (W111)")
    assert.is_true(codes["113"] == true, "应拦截纯模块越层读取引擎全局 Vector3 (W113)")
    assert.is_true(codes["211"] == true, "应拦截未使用局部变量 (W211)")
    assert.is_true(codes["212"] == true, "应拦截非下划线前缀的未使用函数参数 (W212)")
    assert.is_true(codes["231"] == true, "应拦截只写不读局部变量 (W231)")

    local validHostSample = "return function() return game, Vector3 end\n"
    assert.are.same({}, check_source_with_stack(stack, "server/gate/host.lua", validHostSample))

    local nonHostGateIssues = check_source_with_stack(stack, "server/gate/persistence.lua", validHostSample)
    local nonHostCodes = {}
    for _, issue in ipairs(nonHostGateIssues) do
      nonHostCodes[issue.code] = true
    end
    assert.is_true(nonHostCodes["113"] == true, "server/gate 非宿主入口文件应拦截引擎全局读取 (W113)")

    local mutateHostGlobalSample = "Vector3 = nil\nreturn game\n"
    local hostWriteIssues = check_source_with_stack(stack, "server/gate/host.lua", mutateHostGlobalSample)
    assert.are.equal(1, #hostWriteIssues)
    assert.are.equal("121", hostWriteIssues[1].code)

    local validClientHostSample = "return function() return game, Vector3, World end\n"
    assert.are.same({}, check_source_with_stack(stack, "client/gate/bootstrap.lua", validClientHostSample))

    for _, siblingPath in ipairs({ "client/gate/input.lua", "client/arena_view/projection.lua" }) do
      local siblingIssues = check_source_with_stack(stack, siblingPath, validClientHostSample)
      local siblingCodes = {}
      for _, issue in ipairs(siblingIssues) do
        siblingCodes[issue.code] = true
      end
      assert.is_true(siblingCodes["113"] == true, siblingPath .. " 应拦截引擎全局读取 (W113)")
    end

    local mutateClientGlobalSample = "World = nil\nreturn game\n"
    local clientWriteIssues = check_source_with_stack(stack, "client/gate/bootstrap.lua", mutateClientGlobalSample)
    assert.are.equal(1, #clientWriteIssues)
    assert.are.equal("121", clientWriteIssues[1].code)
  end)
end)
