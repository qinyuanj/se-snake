-- screenshot 子命令：经 PrintWindow（后台）、CopyFromScreen（--screen）或 editor-cli 抓画面存 PNG。
local seam, sha256, dkjson = require("tools.seam"), require("tools.sha256"), require("dkjson")
local ec, fmt, ton = seam.exit_code, string.format, tonumber

local M = {
  SCRIPT = "tools/screenshot_capture.ps1", VERIFY_FRESH_DELAY_MS = 300,
  BACKENDS = { auto = true, printwindow = true, ["editor-cli"] = true }, DEFAULT_WINDOW = nil,
}

local HINT = "请改用无画面替代遥测"
local WIN_PAT = "\nWIN[ \t]+(%d+)[ \t]+(%d+)[ \t]+(%-?%d+),(%-?%d+),(%d+),(%d+)[ \t]+(%S+)[ \t]?([^\n]*)"
local OPTS = { help = 0, info = 0, screen = 0, list = 0, all = 0, verify_fresh = 0,
  window = 1, rect = 1, out = 1, hwnd = 1, backend = 1, editor_instance = 1 }
local CONFLICTS = {
  { "list", true, "info rect hwnd all screen out verify_fresh", "--list 仅配 --window" },
  { "hwnd", true, "rect all window info", "--hwnd 冲突" },
  { "all", true, "rect info verify_fresh", "--all 冲突" },
  { "verify_fresh", true, "info list all", "--verify-fresh 冲突" },
  { "backend", "editor-cli", "info list rect hwnd all screen window", "--backend editor-cli 冲突" },
}

local function push(t, ...)
  for i = 1, select("#", ...) do
    if select(i, ...) ~= nil then t[#t + 1] = select(i, ...) end
  end
  return t
end
local function fail(m, c)
  io.stderr:write("screenshot: " .. tostring(m) .. "\n")
  return c
end
local function norm(b) return "\n" .. tostring(b or ""):gsub("\r", "") .. "\n" end
local function has_info(b, p) return norm(b):find("\nINFO[ \t]+" .. p) ~= nil end
local function win_args(o) return o.window and "-Window" or "-Auto", o.window end
local function to_int(v, b) return math.tointeger(ton(v, b)) end
local function root_of(e) return (e and seam.is_absolute(e.repo_root)) and e.repo_root or assert(seam.absolute(".")) end

function M.usage()
  return "用法: lua tools/cli.lua screenshot [--window <串>] [--screen] [--rect X,Y,W,H] [--out <png>]\n"
    .. "      [--backend <auto|printwindow|editor-cli>] [--editor-instance <id>] [--verify-fresh]\n"
    .. "      [--info|--list|--hwnd <n>|--all]（退出码 0/1/2/3）\n"
end

-- 参数、取景、输出解析与窗口诊断纯函数（全部公开导出）。
function M.parse_hwnd(v)
  local s = tostring(v)
  local n = s:match("^%d+$") and to_int(s) or (s:match("^0[xX]%x+$") and to_int(s:sub(3), 16))
  return (n and n > 0) and n or nil, (not n or n <= 0) and ("--hwnd 非法: " .. s) or nil
end

function M.parse(args)
  local o, i = {}, 1
  while i <= #args do
    local a = args[i]
    local k = a == "-h" and "help" or (a:sub(1, 2) == "--" and a:sub(3):gsub("%-", "_"))
    if OPTS[k] == 0 then o[k], i = true, i + 1
    elseif OPTS[k] == 1 then
      local v = args[i + 1]
      if not v or v:byte() == 45 then return nil, a .. " 缺值" end
      o[k], i = v, i + 2
    else return nil, "未知参数: " .. tostring(a) end
  end
  if o.help then return o end
  if o.backend and not M.BACKENDS[o.backend] then return nil, "--backend 非法" end
  if o.hwnd then
    local err
    o.hwnd, err = M.parse_hwnd(o.hwnd)
    if not o.hwnd then return nil, err end
  end
  for _, r in ipairs(CONFLICTS) do
    if o[r[1]] and (r[2] == true or o[r[1]] == r[2]) then
      for k in r[3]:gmatch("%S+") do
        if o[k] then return nil, r[4] end
      end
    end
  end
  return o
end

function M.parse_rect(v)
  local x, y, w, h = tostring(v):match("^(%-?%d+),(%-?%d+),(%-?%d+),(%-?%d+)$")
  x, y, w, h = ton(x), ton(y), ton(w), ton(h)
  if x and w > 0 and h > 0 then return { x = x, y = y, w = w, h = h } end
  return nil, "矩形非法: " .. tostring(v)
end

function M.indexed_out(p, n)
  local s, e = p:match("^(.*[^/])(%.[^./]+)$")
  return s and (s .. "-" .. n .. e) or (p .. "-" .. n)
end

function M.framing(o)
  if not o.rect then return { flag = "-Window", value = o.window } end
  local r, err = M.parse_rect(o.rect)
  return r and { flag = "-Rect", value = o.rect, rect = r } or nil, err
end

function M.parse_info(b)
  local out = {}
  for m in norm(b):gmatch("\nINFO[ \t]+([^\n]*)") do out[#out + 1] = m end
  return out, tostring(b):match("RESULT=([^\r\n]*)")
end

function M.parse_windows(b)
  local out = {}
  for hw, pid, x, y, w, h, pr, t in norm(b):gmatch(WIN_PAT) do
    out[#out + 1] = { hwnd = to_int(hw), pid = to_int(pid), x = ton(x), y = ton(y),
      w = ton(w), h = ton(h), proc = pr == "?" and "" or pr, title = t }
  end
  return out
end
function M.format_window(i, w)
  return fmt("%d hwnd=0x%X pid=%d rect=%d,%d,%d,%d proc=%s title=%s",
    i, w.hwnd, w.pid, w.x, w.y, w.w, w.h, w.proc, w.title)
end
function M.is_pci_host(b)
  return not has_info(b, "判定[ \t]+虚拟屏")
    and (has_info(b, "判定[ \t]+非虚拟屏") or has_info(b, "显卡[ \t]+PCI[ \t\n]"))
end
function M.is_virtual_display_info(b) return has_info(b, "判定[ \t]+虚拟屏") or has_info(b, "显卡[ \t]+非PCI") end
function M.parse_json(b)
  local ok, v = pcall(dkjson.decode, type(b) == "string" and b:match("%b{}") or "")
  return (ok and type(v) == "table") and v or nil
end

function M.parse_editor_cli_result(code, body)
  local d, s = M.parse_json(body), tostring(body or "")
  if code ~= 0 or not d or d.success == false or d.error ~= nil then
    local e = d and type(d.error) == "table" and d.error
    if e then
      local tag = e.code or (code ~= 0 and "EDITOR_CLI_FAILED" or "SCREENSHOT_FAILED")
      return nil, tostring(tag) .. " " .. tostring(e.message or "")
    end
    local t = s:match("^%s*(.-)%s*$")
    if code ~= 0 then return nil, t ~= "" and t or ("editor-cli 退出码 " .. code) end
    return nil, "editor-cli 非法 JSON: " .. s:sub(1, 200)
  end
  local a = type(d.data) == "table" and d.data or d
  local v = a.validation or d.validation or a.frame_status or d.frame_status or a.status or d.status
  return { width = a.width or d.width, height = a.height or d.height, validation = v or "FRAME_VALID" }
end
function M.file_digest(p)
  local b, e = seam.read_file(p)
  return b and #b or nil, b and sha256.hex(b) or nil, not b and tostring(e) or nil
end

function M.is_cross_desktop_unreachable(r)
  local s = tostring(r or "")
  local t = s:find("WINDOW_NOT_FOUND", 1, true) and s:match("当前可见窗口:%s*(.*)$") or nil
  return t ~= nil and t:match("^%s*$") ~= nil
end

function M.classify_not_found(r, info)
  local s = tostring(r or "")
  if not s:find("WINDOW_NOT_FOUND", 1, true) then return nil end
  local cross, virt = M.is_cross_desktop_unreachable(s), info ~= nil and M.is_virtual_display_info(info) or false
  if virt and (cross or not s:find("当前无运行中的", 1, true)) then
    return { diag = "VIRTUAL_DISPLAY_NO_SURFACE", message = "虚拟屏无表面；" .. HINT }
  end
  if cross then return { diag = "CROSS_DESKTOP_UNREACHABLE", message = "跨隔离桌面不可达；" .. HINT } end
  return { diag = "NO_CLIENT_WINDOW", message = virt and ("虚拟屏无窗口；" .. HINT) or "无客户端窗口；请查 --list" }
end

-- 抓屏前置与协议交互（与 tools/screenshot_capture.ps1 对应）。
local function prepare(env)
  local pwsh, root = seam.which("pwsh"), root_of(env)
  if not pwsh then ec.unavailable("screenshot: 找不到 pwsh") end
  local script = root .. "/" .. M.SCRIPT
  if not seam.exists(script) then ec.unavailable("screenshot: 脚本缺失: " .. script) end
  return { pwsh, "-NoProfile", "-File", script }, root
end

local function pw_run(pw, root, want, silent, ...)
  local code, body = seam.capture({ argv = push({ table.unpack(pw) }, ...), tmp_dir = root .. "/tmp" })
  local line = tostring(body):match("RESULT=([^\r\n]*)")
  if code ~= 0 or not line or not line:match(want) then
    local r = line and line:gsub("^FAIL%s*", "") or tostring(body)
    if not silent then fail(r) end
    return nil, body, r
  end
  return line, body
end

local function report_shot(line, tag)
  local rest = line:match("^OK%s+%S+%s+(.*)$")
  if not rest then return end
  local lb, ch = rest:match("^(.-)%s+(%S+)%s+%S+$")
  fail(fmt("取景%s %s %s 通道=%s", tag, line:match("^OK%s+(%S+)") or "?",
    lb or rest, ch == "bg" and "后台" or "桌面合成"))
end

local function query(o, env, flag, want, is_list)
  return ec.protect(function()
    local pw, root = prepare(env)
    local res, b = pw_run(pw, root, want, false, flag, win_args(o))
    if not res then return ec.FAILURE end
    if is_list then
      local ws = M.parse_windows(b)
      if #ws == 0 then fail("没有匹配的可见窗口") end
      for i, w in ipairs(ws) do io.stdout:write(M.format_window(i, w) .. "\n") end
    else
      for _, l in ipairs((M.parse_info(b))) do io.stdout:write("screenshot: " .. l .. "\n") end
    end
    return ec.OK
  end)
end
function M.info(o, env)
  if o.rect then return fail("--info 不能用 --rect", ec.USAGE) end
  return query(o, env, "-Info", "^OK%s+INFO%s+.+$", false)
end
function M.list(o, env) return query(o, env, "-List", "^OK%s+LIST%s+%d+", true) end

local function cap_cli(o, root, out)
  local cli, err = seam.editor_cli()
  if not cli then ec.unavailable("screenshot: " .. tostring(err)) end
  local inst = o.editor_instance ~= "" and o.editor_instance or nil
  local argv = push({ cli }, inst and "--editor-instance" or nil, inst, "screenshot", "game", "--output", out, "--json")
  local m, perr = M.parse_editor_cli_result(seam.capture({ argv = argv, tmp_dir = root .. "/tmp" }))
  if not m then return fail("editor-cli 失败: " .. tostring(perr), false) end
  local dim = (m.width and m.height) and (m.width .. "x" .. m.height) or "game"
  fail(fmt("取景 %s validation=%s 通道=editor-cli", dim, tostring(m.validation)))
  return true
end

function M.main(args, env)
  local o, err = M.parse(args or {})
  if not o then return fail(err .. "\n\n" .. M.usage(), ec.USAGE) end
  if o.help then
    io.stdout:write(M.usage())
    return ec.OK
  end
  if o.info or o.list then return M[o.info and "info" or "list"](o, env) end
  local frame, ferr = M.framing(o)
  if not frame then return fail(ferr, ec.USAGE) end
  return ec.protect(function()
    local bk, pw, root = o.backend or "printwindow", nil, root_of(env)
    if bk ~= "editor-cli" then pw, root = prepare(env) end
    local n, scr = o.out and seam.normalize(o.out), o.screen and "-Screen" or nil
    local out = n and (seam.is_absolute(n) and n or (root .. "/" .. n:gsub("^%./", "")))
      or (root .. "/tmp/screenshot-" .. os.time() .. ".png")
    seam.ensure_dir(out:match("^(.*)/[^/]*$") or root)
    local paths = { out }
    if o.all then
      local line, b = pw_run(pw, root, "^OK%s+ALL%s+%d+", false,
        "-All", "-Out", M.indexed_out(out, "{n}"), scr, win_args(o))
      if not line then return ec.FAILURE end
      paths = {}
      for shot in tostring(b):gmatch("SHOT=([^\r\n]*)") do
        paths[#paths + 1] = M.indexed_out(out, #paths + 1)
        report_shot(shot, "[" .. #paths .. "]")
      end
      if to_int(line:match("^OK%s+ALL%s+(%d+)")) ~= #paths or #paths == 0 then return fail("回执张数不符", ec.FAILURE) end
    else
      local digs = {}
      for i = 1, o.verify_fresh and 2 or 1 do
        if i == 2 then seam.sleep(M.VERIFY_FRESH_DELAY_MS) end
        local ok_s
        if bk == "editor-cli" then ok_s = cap_cli(o, root, out)
        else
          local ex = frame.rect and { "-Rect", frame.value, "-Screen" }
            or (o.hwnd and push({ "-Hwnd", fmt("%d", o.hwnd) }, scr)) or push({}, scr, win_args(o))
          local auto = bk == "auto" and not (frame.rect or o.hwnd or o.screen or o.window)
          local line, _, r = pw_run(pw, root, "^OK", auto, "-Out", out, table.unpack(ex))
          if line then
            report_shot(line, "")
            bk, ok_s = "printwindow", true
          else
            local rs = tostring(r or "")
            if rs:find("WINDOW_NOT_FOUND", 1, true) then
              local ok, ib
              if auto then ok, ib = pw_run(pw, root, "^OK%s+INFO%s+.+$", true, "-Info", win_args(o)) end
              if ok and M.is_pci_host(ib) then
                bk, ok_s = "editor-cli", cap_cli(o, root, out)
              else
                local d = M.classify_not_found(r, ok and ib or nil)
                fail((auto and (rs .. " ") or "") .. "diag=" .. d.diag .. "（" .. d.message .. "）")
              end
            elseif auto then fail(rs) end
          end
        end
        if not ok_s then return ec.FAILURE end
        if o.verify_fresh then
          local sz, sha, derr = M.file_digest(out)
          if not sz then return fail("verify-fresh 失败: " .. tostring(derr), ec.FAILURE) end
          digs[i] = { sz, sha }
        end
      end
      if o.verify_fresh then
        local chg = digs[1][1] ~= digs[2][1] or digs[1][2] ~= digs[2][2]
        fail(fmt("verify-fresh fresh=%s diag=%s size1=%d size2=%d sha1=%s sha2=%s",
          chg and "changed" or "identical", chg and "FRESH_FRAME" or "STALE_FRAME",
          digs[1][1], digs[2][1], digs[1][2]:sub(1, 12), digs[2][2]:sub(1, 12)))
      end
    end
    for _, p in ipairs(paths) do
      if not seam.exists(p) then return fail("文件不存在: " .. p, ec.FAILURE) end
    end
    io.stdout:write(table.concat(paths, "\n") .. "\n")
    return ec.OK
  end)
end

return M
