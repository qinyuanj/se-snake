-- emmylua 子命令：EmmyLua 诊断门禁（ADR-0038），按「相对路径:诊断码:计数」基线做只减不增棘轮校验。
local seam = require("tools.seam")
local exit_code = seam.exit_code

local M = {
  VERSION = "0.25.1", CONFIG = ".emmyrc.json", BASELINE = "tools/emmylua_baseline.txt",
  IGNORE = "tests/**,common/packages/**,common/test/**,**/_trigger/**,"
    .. "data/**,tmp/**,target/**,.toolcache/**,docs/**,tools/**",
}
M.RELEASE_URL = "https://github.com/EmmyLuaLs/emmylua-analyzer-rust/releases/download/"
  .. M.VERSION .. "/emmylua_check-win32-x64.zip"

local SCOPE_ROOTS = { client = true, common = true, server = true }
local function norm(p) return (seam.normalize(p or ""):gsub("^%./", "")) end

local function fail(msg, code)
  io.stderr:write("emmylua: " .. msg .. "\n")
  return code or exit_code.FAILURE
end

local function sorted_keys(map, pos_only)
  local keys = {}
  for k, v in pairs(map) do
    if not pos_only or v > 0 then keys[#keys + 1] = k end
  end
  table.sort(keys)
  return keys
end

function M.usage() return "用法: lua tools/cli.lua emmylua [--update-baseline]\n" end

function M.parse(args)
  local opts = { mode = "check" }
  for _, a in ipairs(args or {}) do
    if a == "--help" or a == "-h" then opts.help = true
    elseif a == "--update-baseline" and opts.mode == "check" then opts.mode = "update"
    else return nil, a == "--update-baseline" and "重复指定 --update-baseline" or ("未知参数: " .. a) end
  end
  return opts
end

function M.in_scope(path)
  return SCOPE_ROOTS[path:match("^([^/]+)/") or ""] == true
    and not path:find("/packages/", 1, true) and not path:find("/_trigger/", 1, true)
    and not path:find("^common/test/") and not path:find("/tests/", 1, true)
end

-- 按「相对路径:诊断码」聚合计数（同行同码去重）并保留明细。
function M.parse_diagnostics(text, root)
  local pfx, counts, details, seen, total, last = norm(root):gsub("/$", "") .. "/", {}, {}, {}, 0, ""
  for line in tostring(text or ""):gmatch("[^\r\n]+") do
    last = (line:match("^%s*(%a[%a-]*:.+)") or last):match("^%s*(.-)%s*$")
    local path, ln = line:match("^%s*%-%->%s*(.-):(%d+):%d+%s*$")
    if path then
      path = norm(path)
      if path:find(pfx, 1, true) == 1 then path = path:sub(#pfx + 1) end
      local b = path .. ":" .. (last:match("%[(%w[%w_-]*)%]%s*$") or "-")
      if M.in_scope(path) and not seen[b .. ":" .. ln] then
        seen[b .. ":" .. ln], counts[b], total = true, (counts[b] or 0) + 1, total + 1
        details[b] = details[b] or {}
        table.insert(details[b], last .. " (" .. path .. ":" .. ln .. ")")
      end
    end
  end
  return counts, details, total
end

function M.read_baseline(root)
  local body = seam.read_file(norm(root) .. "/" .. M.BASELINE)
  if not body then return nil, "缺少基线文件 " .. M.BASELINE .. "，先跑 lua tools/cli.lua emmylua --update-baseline" end
  local counts, total = {}, 0
  for line in (body .. "\n"):gmatch("([^\r\n]*)\r?\n") do
    local e = line:match("^%s*(.-)%s*$")
    if e ~= "" and e:sub(1, 2) ~= "--" then
      local b, n = e:match("^(.+%.lua:[%w_-]+):(%d+)$")
      n = tonumber(n)
      if not b or not n or n <= 0 then return nil, "基线文件格式无效: " .. e end
      if counts[b] then return nil, "基线文件存在重复桶: " .. b end
      counts[b], total = n, total + n
    end
  end
  return counts, nil, total
end

function M.write_baseline(root, counts)
  local lines = {
    "-- EmmyLua 诊断基线（ADR-0038）：由 lua tools/cli.lua emmylua --update-baseline 写入。",
    "-- 逐行格式：相对路径:诊断码:计数；棘轮只许减少，超额诊断由门禁拦住。",
  }
  for _, b in ipairs(sorted_keys(counts, true)) do lines[#lines + 1] = b .. ":" .. counts[b] end
  return seam.write_file(norm(root) .. "/" .. M.BASELINE, table.concat(lines, "\n") .. "\n")
end

local function format_excess(counts, baseline, details)
  local out, total, shown = {}, 0, 0
  for _, b in ipairs(sorted_keys(counts)) do
    local cur, base = counts[b] or 0, (baseline and baseline[b]) or 0
    if cur > base then
      total = total + cur - base
      out[#out + 1] = string.format("  %s（当前 %d > 基线 %d，+%d）：", b, cur, base, cur - base)
      for _, l in ipairs(details[b] or {}) do
        shown = shown + 1
        if shown <= 30 then out[#out + 1] = "    " .. l end
      end
    end
  end
  if shown > 30 then out[#out + 1] = "  ... 其余 " .. (shown - 30) .. " 条明细省略" end
  return total, table.concat(out, "\n")
end

function M.main(args, env)
  local opts, err = M.parse(args or {})
  if not opts then return fail(err .. "\n\n" .. M.usage(), exit_code.USAGE) end
  if opts.help then
    io.write(M.usage())
    return exit_code.OK
  end
  return exit_code.protect(function()
    local exe = seam.which("emmylua_check")
    if not exe then exit_code.unavailable("emmylua: PATH 上找不到 emmylua_check " .. M.VERSION .. "；" .. M.RELEASE_URL) end
    local vc, vo = seam.capture({ argv = { exe, "--version" } })
    local ver = tostring(vo):match("^%s*(.-)%s*$")
    if vc ~= 0 or not ver:find(M.VERSION, 1, true) then
      exit_code.unavailable("emmylua: 需要 emmylua_check " .. M.VERSION .. "，当前: " .. ver)
    end
    local root = norm((env and env.repo_root) or seam.absolute("."))
    local code, out = seam.capture({ argv = { exe, ".", "-c", M.CONFIG, "-i", M.IGNORE, "-f", "text" }, cwd = root })
    local counts, details, total = M.parse_diagnostics(out, root)
    local bad = code ~= 0 or out:find("Failed to load workspace", 1, true) or out:find("Error:", 1, true)
    if not out:find("-->", 1, true) and bad then return fail("诊断器运行失败：" .. out) end
    local base, b_err, base_total = M.read_baseline(root)
    local upd = opts.mode == "update"
    if not upd and not base then return fail(b_err) end
    local excess, body = format_excess(counts, base, details)
    if not (upd and not base and b_err:find("缺少基线文件", 1, true)) and excess > 0 then
      return fail((upd and "拒绝更新基线：" or "发现 ") .. excess .. " 条基线外诊断：\n" .. body,
        upd and exit_code.USAGE or nil)
    end
    local ok, werr = true, nil
    if upd then ok, werr = M.write_baseline(root, counts) end
    if not ok then return fail("写入基线失败: " .. tostring(werr)) end
    local msg = upd
      and string.format("emmylua: 基线已写入 %s（%d 条，原 %s 条）", M.BASELINE, total, tostring(base_total or 0))
      or string.format("emmylua: 门禁通过，%d 条存量诊断均在基线内", total)
    print(msg)
    return exit_code.OK
  end)
end

return M
