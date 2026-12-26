-- SE 官方手册本地只读缓存与 EggyAPI.lua 存根离线查询（#290）。
local seam = require("tools.seam")
local sha256 = require("tools.sha256")
local exit_code, fmt, concat = seam.exit_code, string.format, table.concat

local M = {}

local ORIGIN, CACHE_REL, STUB_FILE = "https://u5-creator.s3.game.163.com", ".toolcache/se-manual", "EggyAPI.lua"
local SITE, NO_CACHE = ORIGIN .. "/manual/se/", "本地缓存为空；请先运行 lua tools/cli.lua docs sync"
local ENT = { lt = "<", gt = ">", quot = '"', apos = "'", nbsp = " ", amp = "&" }
local NL_TAGS = { p = 1, div = 1, li = 1, tr = 1, table = 1, ul = 1, ol = 1 }
local HTML_SUBS = {
  { "<script[^>]*>.-</script>", "" }, { "<style[^>]*>.-</style>", "" }, { "</?pre[^>]*>", "\n```\n" },
  { '<span[^>]*class=["\']line["\'][^>]*>', "\n" }, { "<li[^>]*>", "\n- " },
  { "<br%s*/?>", "\n" }, { "</t[dh]>", " | " },
  { "<h([1-6])[^>]*>(.-)</h%1>", function(lv, b) return "\n" .. string.rep("#", tonumber(lv)) .. " " .. b .. "\n" end },
  { "</(%a+)>", function(t) return NL_TAGS[t] and "\n" or "" end }, { "<[^>]*>", "" },
}

local function esc_pat(s) return (s:gsub("([%^%$%(%)%%%.%[%]%*%+%-%?])", "%%%1")) end
local SITE_PAT, CACHE_PAT = esc_pat(SITE), esc_pat(CACHE_REL)
local function trim(s) return (s:gsub("^%s+", ""):gsub("%s+$", "")) end
local function href_of(a) return a:match('href%s*=%s*"([^"]+)"') or a:match("href%s*=%s*'([^']+)'") end

local function fail(msg, code)
  io.stderr:write(msg .. "\n")
  return code or exit_code.FAILURE
end

local function decode_entities(text)
  return (text:gsub("&(#?%w+);", function(e)
    if ENT[e] then return ENT[e] end
    local n = e:match("^#x(%x+)$") and tonumber(e:sub(3), 16) or e:match("^#(%d+)$") and tonumber(e:sub(2), 10)
    if not n then return "&" .. e .. ";" end
    local ok, ch = pcall(utf8.char, n)
    return ok and ch or ""
  end))
end

local function resolve_url(href, base)
  href = decode_entities(href)
  if href:match("^https?://") then return href end
  return (href:sub(1, 1) == "/" and ORIGIN or ((base:match("^(.*)/[^/]*$") or SITE) .. "/")) .. href
end

local function html_to_text(html, url)
  local m = type(html) == "string" and html:match("<main[^>]*>(.-)</main>")
  if not m or not m:find("vp%-doc") then return nil, "缺少 VitePress 正文" end
  local h1 = m:match("<h1[^>]*>(.-)</h1>")
  local title = h1 and trim(decode_entities((h1:gsub("<[^>]*>", "")))) or ""
  if title == "" then return nil, "找不到有效 h1 标题" end
  m = m:gsub("<a%s+([^>]*)>(.-)</a>", function(a, l)
    if a:find("header%-anchor") then return "" end
    local h, txt = href_of(a), decode_entities((l:gsub("<[^>]*>", "")))
    return (not h or h:sub(1, 1) == "#") and txt or ("[" .. txt .. "](" .. resolve_url(h, url) .. ")")
  end)
  for _, p in ipairs(HTML_SUBS) do m = m:gsub(p[1], p[2]) end
  m = decode_entities(m):gsub("\r", ""):gsub("[ \t]*\n[ \t]*", "\n"):gsub("\n\n\n+", "\n\n")
  return trim(m) .. "\n", nil, title
end

local function rel_path(url)
  local p = url:match("^" .. SITE_PAT .. "([^?#]+)%.html$")
  return (p and not p:find("\\", 1, true) and not ("/" .. p .. "/"):find("/%.%.?/")) and (p .. ".txt") or nil
end

local function make_fetcher(root)
  local curl = seam.which("curl")
  if not curl then exit_code.unavailable("docs sync: 找不到 curl") end
  return function(url)
    local argv = { curl, "--fail", "--location", "--silent", "--show-error", "--max-time", "30", url }
    local code, out = seam.capture({ argv = argv, cwd = root, tmp_dir = root .. "/tmp" })
    if code ~= 0 then return nil, "下载失败（exit " .. tostring(code) .. "）：" .. trim(out) end
    return out
  end
end

local function rollback(applied)
  for i = #applied, 1, -1 do
    local a, rok, e = applied[i], true, nil
    if a.prev == nil then os.remove(a.path)
    else rok, e = seam.write_file(a.path, a.prev) end
    if not rok then return "；回滚失败 " .. a.path .. "：" .. tostring(e) end
  end
  return "；已回滚本批已替换文件"
end

-- 先全部下载并解析至内存，再逐个写入缓存；中途失败时逆序回滚本批已写文件。
local function sync_documents(root, fetch, items)
  local docs, cache, applied, ts = {}, root .. "/" .. CACHE_REL, {}, os.date("!%Y-%m-%dT%H:%M:%SZ")
  for _, it in ipairs(items) do
    local html, err = it.html, nil
    if not html then html, err = fetch(it.url) end
    if not html then return nil, it.url .. "\n" .. tostring(err) end
    local text, perr, title = html_to_text(html, it.url)
    local rel = text and rel_path(it.url)
    if not text then return nil, it.url .. "\n解析失败：" .. perr end
    if not rel then return nil, "拒绝非官方路径：" .. it.url end
    local h, ver = sha256.hex(text), it.ver and ("\nchangelog_version: " .. it.ver) or ""
    docs[#docs + 1] = { rel = rel, hash = h, body = fmt(
      "---\ntitle: %s\nsource: %s\nfetched_at: %s\nsha256: %s%s\n---\n\n%s", title, it.url, ts, h, ver, text) }
  end
  for _, d in ipairs(docs) do
    local path = cache .. "/" .. d.rel
    local prev = seam.read_file(path)
    local ok, err = seam.write_file(path, d.body)
    if not ok then return nil, "写入失败 " .. path .. "：" .. tostring(err) .. rollback(applied) end
    applied[#applied + 1] = { path = path, prev = prev }
    local tag = (not prev or prev:match("sha256: (%x+)") ~= d.hash) and "已更新" or "内容未变化（已刷新）"
    io.stdout:write(tag .. " " .. CACHE_REL .. "/" .. d.rel .. "\n")
  end
  return true
end

local function sync_core(fetch)
  local items, tuts, latest_u, latest_v = {}, {}, nil, nil
  for _, idx in ipairs({ { SITE .. "lua/README.html", true }, { SITE .. "game_api/README.html", false } }) do
    local body, err = fetch(idx[1])
    if not body then return nil, idx[1] .. "\n" .. err end
    items[#items + 1] = { url = idx[1], html = body }
    for a in body:gmatch("<a%s+([^>]*)>") do
      local h = href_of(a)
      local u = h and resolve_url(h, idx[1]):gsub("#.*$", "") or ""
      local n = idx[2] and u:match(SITE_PAT .. "lua/(%d%d)%-[^?#]+%.html$")
      if n and not tuts[n] then tuts[n] = u end
      local v = not idx[2] and u:match("game_api/changelog/changelog_(%d+)%.html$")
      if v and (not latest_v or v > latest_v) then latest_u, latest_v = u, v end
    end
  end
  for num = 0, 22 do
    local k = fmt("%02d", num)
    if not tuts[k] then return nil, "教程索引缺 " .. k .. " 章" end
    items[#items + 1] = { url = tuts[k] }
  end
  if not latest_u then return nil, "API 索引缺 changelog" end
  items[#items + 1] = { url = latest_u, ver = latest_v }
  return items
end

local function sync_api(root, query)
  if query:match("^https?://") then
    if query:match("^" .. SITE_PAT .. "game_api/[^?#]+%.html$") and rel_path(query) then return { { url = query } } end
    return nil, "需官方 manual/se/game_api/ 下的合法 .html URL"
  end
  local idx = seam.read_file(root .. "/" .. CACHE_REL .. "/game_api/README.txt")
  if not idx then return nil, "无本地 API 索引；请先运行 docs sync" end
  local ms, seen, wanted = {}, {}, query:lower():gsub("%.html$", "")
  for u in idx:gmatch(SITE_PAT .. "game_api/[^%s%)]+") do
    u = u:gsub("[.,;，。；]$", "")
    local p = not seen[u] and u:match("/game_api/(.+)%.html$")
    if p and (p:match("([^/]+)$"):lower() == wanted or p:lower() == wanted) then seen[u], ms[#ms + 1] = true, u end
  end
  if #ms == 1 then return { { url = ms[1] } } end
  return nil, #ms == 0 and ("索引中找不到 " .. query) or ("名称有歧义：\n" .. concat(ms, "\n"))
end

-- 前缀优先（rank 1），子串次之（rank 2），按长度差与字典序稳定排序。
local function suggest(query, candidates, limit)
  local q, sc, seen, out = query:lower(), {}, {}, {}
  for _, n in ipairs(candidates) do
    local lo = not seen[n] and n:lower()
    local r = lo and (lo:sub(1, #q) == q and 1 or (lo:find(q, 1, true) and 2 or nil))
    if r then seen[n], sc[#sc + 1] = true, { n = n, r = r, d = #lo - #q } end
  end
  table.sort(sc, function(a, b) return a.r ~= b.r and a.r < b.r or (a.d ~= b.d and a.d < b.d or a.n < b.n) end)
  for i = 1, math.min(#sc, limit or 8) do out[i] = sc[i].n end
  return out
end

local function cached_txt(cache, strip)
  local list = {}
  for _, rel in ipairs(seam.list_files(cache) or {}) do
    if rel:match("%.txt$") then list[#list + 1] = strip and rel:gsub("%.txt$", "") or rel end
  end
  return list
end

local function search(root, query)
  local cache, hits, total, needle = root .. "/" .. CACHE_REL, {}, 0, query:lower()
  local files = cached_txt(cache, false)
  if #files == 0 then return fail("docs search: " .. NO_CACHE) end
  for _, rel in ipairs(files) do
    local body, ln = seam.read_file(cache .. "/" .. rel) or "", 0
    local src, key = body:match("source: ([^\r\n]+)") or "未知来源", rel:gsub("%.txt$", "")
    for line in (body .. "\n"):gmatch("([^\n]*)\n") do
      ln = ln + 1
      if line:lower():find(needle, 1, true) and not line:match("^source:") then
        total = total + 1
        hits[total] = total <= 20 and fmt("%s/%s:%d\n查看: lua tools/cli.lua docs get %s\n来源: %s\n%s\n",
          CACHE_REL, rel, ln, key, src, trim(line)) or nil
      end
    end
  end
  io.stdout:write(fmt("查询 %q：%d 条命中%s\n%s",
    query, total, total > 20 and "（仅显示前 20 条）" or "", concat(hits)))
  return exit_code.OK
end

local function get_doc(root, raw_key)
  local key = type(raw_key) == "string"
    and trim(raw_key):gsub("\\", "/"):gsub("^%./", ""):gsub("^" .. CACHE_PAT .. "/", ""):gsub("%.txt$", "") or ""
  if key == "" or key:sub(1, 1) == "/" or key:match("^%a:/") or ("/" .. key .. "/"):find("/%.%.?/") then
    return fail("docs get: 非法文档键 " .. tostring(raw_key), exit_code.USAGE)
  end
  local cache = root .. "/" .. CACHE_REL
  local body = seam.read_file(cache .. "/" .. key .. ".txt")
  if body then
    io.stdout:write(body .. (body:sub(-1) == "\n" and "" or "\n"))
    return exit_code.OK
  end
  local keys = cached_txt(cache, true)
  if #keys == 0 then return fail("docs get: " .. NO_CACHE) end
  local h = suggest(key, keys, 5)
  return fail("docs get: 找不到文档 " .. key .. (#h > 0 and ("\n相似文档键:\n  " .. concat(h, "\n  ")) or ""))
end

-- 解析 EggyAPI.lua 类型存根：单遍扫描提取 ---@class（含字段）、---@enum 与类方法定义。
function M.parse_stub(text)
  local idx, i, doc, ds, sum, oc, oe = { classes = {}, enums = {} }, 0, {}, nil, nil, nil, nil
  local function cls_of(n)
    idx.classes[n] = idx.classes[n] or { name = n, decl = "---@class " .. n, doc = "", fields = {}, methods = {} }
    return idx.classes[n]
  end
  local function take()
    local s, d, m = ds or i, #doc > 0 and (concat(doc, "\n") .. "\n") or "", sum
    doc, ds, sum = {}, nil, nil
    return s, d, m
  end
  for line in ((text or ""):gsub("\r\n?", "\n"):gsub("\n$", "") .. "\n"):gmatch("([^\n]*)\n") do
    i = i + 1
    local fn = oc and line:match("^%-%-%-@field%s+([%w_]+)")
    if oe then
      oe.body[#oe.body + 1], oe.end_line = line, i
      if line:match("^%}") then oe.body, oe = concat(oe.body, "\n"), nil end
    elseif fn then
      oc.fields[#oc.fields + 1], oc.end_line = { name = fn, line = i, text = line }, i
    elseif oc and line:gsub("^local%s+", ""):match("^" .. oc.name .. "%s*=") then
      oc.end_line, oc = i, nil
    else
      oc = nil
      local cn, en = line:match("^%-%-%-@class%s+([%w_]+)"), line:match("^%-%-%-@enum%s+([%w_%.]+)")
      local ow, sep, mn = line:match("^function%s+([%w_]+)([:%.])([%w_]+)%s*%(")
      if cn then
        local c, s, d = cls_of(cn), take()
        c.decl, c.doc, c.start_line, c.end_line, oc = line, d, s, i, c
      elseif en then
        local s, d = take()
        oe = { start_line = s, end_line = i, doc = d, body = { line } }
        idx.enums[en] = oe
      elseif ow then
        local c, s, d, m = cls_of(ow), take()
        c.methods[#c.methods + 1] = { name = mn, sep = sep, line = i, start_line = s, signature = line, doc = d,
          summary = m }
        c.start_line, c.end_line = c.start_line or s, math.max(c.end_line or i, i)
      elseif line:sub(1, 3) == "---" then
        ds, doc[#doc + 1] = ds or i, line
        local b = (not sum and line:sub(1, 4) ~= "---@") and trim(line:sub(4)) or ""
        if b ~= "" and not b:match("^%*%*") and not b:match("^```") then sum = b end
      else doc, ds, sum = {}, nil, nil end
    end
  end
  if oe then oe.body = concat(oe.body, "\n") end
  return idx
end

local function find_ci(map, key, short_fb)
  if map[key] ~= nil then return map[key] end
  local target, best = key:lower(), nil
  for k, v in pairs(map) do
    if k:lower() == target then return v end
    if short_fb and (k:match("([^%.]+)$") or ""):lower() == target and (not best or k < best) then best = k end
  end
  return best and map[best] or nil
end

local function find_entries(list, name)
  local ex, ci, t = {}, {}, name:lower()
  for _, it in ipairs(list) do
    if it.name == name then ex[#ex + 1] = it
    elseif it.name:lower() == t then ci[#ci + 1] = it end
  end
  return #ex > 0 and ex or ci
end

local function miss_msg(pfx, name, pools, label, sfx)
  local all = {}
  for _, pool in ipairs(pools) do
    for k, v in pairs(pool) do all[#all + 1] = type(k) == "string" and k or v.name end
  end
  local h = suggest(name, all)
  return false, pfx .. (#h > 0 and ("\n" .. label .. ": " .. concat(h, ", ")) or "") .. (sfx or "")
end

local function stub_hdr(s, e, decl)
  return fmt("-- %s:%s%s\n", STUB_FILE, e and (s .. "-" .. e) or s, decl and ("（" .. decl .. "）") or "")
end

-- 查询存根索引；命中返回 (true, text)，未命中返回 (false, err_msg)。
function M.query_stub(index, raw_query)
  local q = trim(tostring(raw_query or ""))
  if q == "" then return false, "docs stub: 缺少类型或成员查询" end
  local cls_q, sep_q, mem_q = q:match("^([%w_]+)([%.%:])([%w_]+)$")
  local target = mem_q and cls_q or q
  local cls = find_ci(index.classes, target)
  local en = find_ci(index.enums, q, not mem_q and not cls)
  if en then return true, stub_hdr(en.start_line, en.end_line) .. en.doc .. en.body .. "\n" end
  if not cls then
    return miss_msg(fmt("docs stub: %s 中未找到类型 %q", STUB_FILE, target),
      target, { index.classes, index.enums }, "相似类型")
  end
  if mem_q then
    local ms = find_entries(cls.methods, mem_q)
    if #ms > 0 then
      local flt, blocks = {}, {}
      for _, m in ipairs(ms) do
        if #ms == 1 or m.sep == sep_q then flt[#flt + 1] = m end
      end
      for _, m in ipairs(#flt > 0 and flt or ms) do
        blocks[#blocks + 1] = stub_hdr(m.start_line, m.line, cls.decl) .. m.doc .. m.signature
      end
      return true, concat(blocks, "\n\n") .. "\n"
    end
    local f = find_entries(cls.fields, mem_q)[1]
    if f then return true, stub_hdr(f.line, nil, cls.decl) .. f.text .. "\n" end
    return miss_msg(fmt("docs stub: 类型 %s 中未找到成员 %q", cls.name, mem_q),
      mem_q, { cls.fields, cls.methods }, "相似成员", "\n查看全量成员: lua tools/cli.lua docs stub " .. cls.name)
  end
  local out = { stub_hdr(cls.start_line or 1, cls.end_line or 1) .. cls.doc .. cls.decl }
  for _, f in ipairs(cls.fields) do out[#out + 1] = f.text end
  out[#out + 1] = fmt("-- 字段: %d | 方法: %d（详情: lua tools/cli.lua docs stub %s.<成员>）",
    #cls.fields, #cls.methods, cls.name)
  for _, m in ipairs(cls.methods) do
    local note, cut = m.summary, m.summary and utf8.offset(m.summary, 65)
    if cut and cut <= #note then note = note:sub(1, cut - 1) .. "..." end
    out[#out + 1] = fmt("%s  -- L%d%s", m.signature, m.line, note and (" " .. note) or "")
  end
  return true, concat(out, "\n") .. "\n"
end

function M.usage()
  return "用法: lua tools/cli.lua docs <sync [api <类型|URL>]|search <查询>|get <文档键>|stub <类型[.成员]>>\n"
end

function M.main(args, env)
  local root, act, first = env and env.repo_root or assert(seam.absolute(".")), args[1], args[2]
  local function bad(msg) return fail(msg .. "\n\n" .. M.usage(), exit_code.USAGE) end
  if act == "--help" or act == "-h" then
    io.stdout:write(M.usage())
    return exit_code.OK
  elseif act == "search" then
    if not first then return bad("docs search: 缺少查询文本") end
    return search(root, concat(args, " ", 2))
  elseif act == "get" then
    if not first or #args ~= 2 then return bad("docs get: 文档键参数错误") end
    return get_doc(root, first)
  elseif act == "stub" then
    if not first or #args ~= 2 then return bad("docs stub: 需单个类型或成员") end
    local body = seam.read_file(root .. "/" .. STUB_FILE)
    if not body then return fail("docs stub: 找不到 " .. STUB_FILE .. "；请先运行 sync") end
    local ok, out = M.query_stub(M.parse_stub(body), first)
    if not ok then return fail(out) end
    io.stdout:write(out)
    return exit_code.OK
  elseif act ~= "sync" then return bad("docs: 未知操作 " .. tostring(act)) end
  return exit_code.protect(function()
    local items, err, fetch
    if first == nil then
      fetch = make_fetcher(root)
      items, err = sync_core(fetch)
    elseif first == "api" and args[3] and #args == 3 then items, err = sync_api(root, args[3])
    else return bad("docs sync: 参数错误") end
    local ok = false
    if items then ok, err = sync_documents(root, fetch or make_fetcher(root), items) end
    if not ok then return fail("docs sync: " .. tostring(err) .. "\n旧缓存未被覆盖。") end
    return exit_code.OK
  end)
end

return M
