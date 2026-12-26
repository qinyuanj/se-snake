-- editor 子命令、editor-cli 协议封装与 deploy 编辑器收尾（合并原 editor / editor_cli / editor_finalize）。
local dkjson = require("dkjson")
local seam = require("tools.seam")
local concat, norm = table.concat, seam.normalize

local M = {
  EDITOR_CLI_ENV = seam.EDITOR_CLI_ENV, EDITOR_CLI_REL = seam.EDITOR_CLI_REL,
  EDITOR_CLI_HINT = seam.EDITOR_CLI_HINT, DEFAULT_REALMS = { "client", "common", "server" },
}
local CMD_EXT = { validate = { "--strict" }, diff = {}, pull = {}, push = {} }

local function is_tbl(v) return type(v) == "table" end
local function is_str(v) return type(v) == "string" end
local function csv(t) return concat(t, ", ") end
local function ws_norm(ws) return (norm(ws):gsub("([^:])/+$", "%1")) end
local function eggy_path(ws) return ws_norm(ws) .. "/eggy.json" end
local function in_realms(p, rs) return rs[p:gsub("^%./", ""):match("^([^/]+)/") or ""] == true end
local function cli_ok(r) return is_tbl(r) and r.exit == 0 and r.ok == true and not r.json_err end
local function skip(r, l) return { status = "skipped", reason = r, lines = { l } } end
local function is_open(s) return is_tbl(s) and s.ready and s.role == "editor" and (s.map_name or "") ~= "" end
local function ep(e) return is_str(e) and norm(e) or (is_tbl(e) and is_str(e.path) and norm(e.path) or nil) end

local function path_set(list)
  local s = {}
  for _, e in ipairs(list or {}) do s[ep(e) or false] = true end
  s[false] = nil
  return s
end

local function cat(...)
  local out = {}
  for i = 1, select("#", ...) do
    for _, v in ipairs(select(i, ...) or {}) do out[#out + 1] = v end
  end
  return out
end

local function bad_paths(list, allowed)
  if list == nil then return nil end
  if not is_tbl(list) then return { tostring(list) } end
  local exp, bad = path_set(allowed), {}
  for _, e in ipairs(list) do
    local p = ep(e)
    if not p or not exp[p] then bad[#bad + 1] = p or tostring(e) end
  end
  return #bad > 0 and bad or nil
end

local function failed(reason, msg, res, tail)
  local t = is_tbl(res) and res or nil
  local e = t and is_tbl(t.error) and t.error or nil
  if tail then
    local ps = t and { "退出码 " .. tostring(t.exit) } or { "无返回" }
    if e and e.code then ps[#ps + 1] = "错误码 " .. tostring(e.code) end
    if e and e.message then ps[#ps + 1] = tostring(e.message) end
    if t and t.json_err then ps[#ps + 1] = t.json_err end
    local se = t and (t.stderr or ""):match("^%s*(.-)%s*$") or ""
    if se ~= "" then ps[#ps + 1] = "stderr: " .. (#se > 2000 and (se:sub(1, 2000) .. "…") or se) end
    msg = msg .. "（" .. concat(ps, "；") .. "）" .. (is_str(tail) and tail or "")
  end
  return { status = "failed", reason = reason, message = msg, exit = t and t.exit, error_code = e and e.code }
end

function M.locate(deps) return seam.editor_cli(deps) end
function M.has_project(ws) return seam.exists(eggy_path(ws)) and not seam.is_dir(eggy_path(ws)) end

function M.build_argv(cmd, exe, ws, opts)
  local ext = CMD_EXT[cmd]
  if not ext then error("editor_cli: 未知命令 " .. tostring(cmd), 2) end
  if cmd == "push" and opts and opts.delete then ext = { "--delete", "--yes" } end
  return cat({ exe, "code", cmd }, ext, { "--json", "--workspace", ws })
end

function M.parse_json_response(code, stdout, stderr)
  local body, p, jerr = seam.strip_utf8_bom(stdout or ""), nil, "stdout 为空"
  if body:find("%S") then
    local v, pos, err = dkjson.decode(body, 1, nil)
    local arr = is_tbl(v) and ((getmetatable(v) or {}).__jsontype == "array" or v[1] ~= nil)
    jerr = err and ("JSON 失败: " .. tostring(err)) or ((not is_tbl(v) or arr) and "顶层非对象")
      or (pos and body:find("%S", pos) and "有多余内容") or nil
    if not jerr then p = v end
  end
  return {
    exit = code, ok = p ~= nil and p.ok == true, data = p and p.data, meta = p and p.meta,
    error = p and p.error, json_err = jerr, stdout = stdout or "", stderr = stderr or "",
  }
end

-- pull 绝不传 --yes：拉回地图侧 only-on-map，不覆盖 differs。
for _, cmd in ipairs({ "validate", "diff", "pull", "push" }) do
  M[cmd] = function(exe, ws, opts)
    return M.parse_json_response(seam.capture_split({ argv = M.build_argv(cmd, exe, ws, opts) }))
  end
end

-- 先整体校验再删除，避免路径穿越或越出 ws；已不存在的文件幂等视为成功。
function M.remove_local_files(ws, paths)
  if not is_str(ws) or not seam.is_absolute(ws) or not is_tbl(paths) then return nil, "参数非法" end
  local base, targets = ws_norm(assert(seam.absolute(ws))), {}
  for i, rel in ipairs(paths) do
    local p = is_str(rel) and norm(rel) or ""
    if p == "" or p:sub(1, 1) == "/" or p:sub(-1) == "/" or seam.is_absolute(p)
      or p:find(":", 1, true) or p:find("//", 1, true) or ("/" .. p .. "/"):find("/%.%.?/") then
      return nil, "非法路径 #" .. i
    end
    local full = assert(seam.absolute(base .. "/" .. p))
    if full:sub(1, #base + 1) ~= base .. "/" or seam.is_dir(full) then return nil, "拒绝删除: " .. p end
    targets[#targets + 1] = full
  end
  for _, f in ipairs(targets) do
    if seam.exists(f) then
      local ok, err = seam.remove(f)
      if ok ~= true or seam.exists(f) then return nil, "删除失败: " .. f .. " " .. tostring(err) end
    end
  end
  return true, targets
end

function M.read_eggy_json(ws)
  local raw, err = seam.read_file(eggy_path(ws))
  if raw == nil then return nil, tostring(err) end
  local v, _, derr = dkjson.decode(seam.strip_utf8_bom(raw), 1, nil)
  if derr or not is_tbl(v) then return nil, "eggy.json 解析失败" end
  return v, raw
end

function M.write_eggy_json(ws, val)
  local body = val
  if not is_str(val) then
    local ok, enc = pcall(dkjson.encode, val)
    if not ok or not is_str(enc) then return nil, "编码失败: " .. tostring(enc) end
    body = enc:gsub("\r\n", "\n") .. "\n"
  end
  local ok, err = seam.write_file(eggy_path(ws), body)
  if ok ~= true then return nil, tostring(err or "写入失败") end
  return true, body
end

local function read_diff(res, realms, post)
  local er = post and "post-push-diff-failed" or "diff-failed"
  local function fail(m, t) return nil, failed(er, m, res, t) end
  local ec = is_tbl(res) and is_tbl(res.error) and res.error.code
  if not cli_ok(res) or not is_tbl(res.data) then
    if not post and (ec == "MAP_NOT_FOUND" or ec == "EDITOR_NOT_FOUND") then
      return nil, skip("map-not-open", "编辑器未打开该地图（" .. ec .. "）")
    end
    return fail("diff 失败", true)
  end
  if res.data.channel == "offline" then
    return nil, post and failed("post-push-offline", "push 后 diff 走离线目录", res)
      or skip("map-offline", "编辑器未开该地图（离线目录）")
  end
  local cl = res.data.changelist
  if not is_tbl(cl) then return fail("diff 缺 changelist") end
  local pending, cnt, mo = {}, {}, cl["only-on-map"] or cl.only_on_map
  for i, k in ipairs({ "only-local", "differs", "unchanged" }) do
    local v = cl[k] or cl[k:gsub("-", "_")]
    local n = v == nil and 0 or (type(v) == "number" and v or (is_tbl(v) and #v or nil))
    if not n then return fail("changelist 类型错") end
    cnt[i] = n
    if i <= 2 and is_tbl(v) then
      for _, e in ipairs(v) do pending[#pending + 1] = ep(e) or tostring(e) end
    end
  end
  local owned, foreign, rs = {}, {}, path_set(realms)
  if is_tbl(mo) then
    for _, e in ipairs(mo) do
      local p = ep(e)
      if not p then return fail("only-on-map 缺路径") end
      table.insert(in_realms(p, rs) and owned or foreign, p)
    end
  elseif mo ~= nil and mo ~= 0 then
    return fail("only-on-map 无路径列表")
  end
  return { upsert = cnt[1] + cnt[2], unchanged = cnt[3], owned = owned, foreign = foreign, pending = pending }
end

local function begin_finalize(ws, opts, cli, need_val)
  opts, ws, cli = opts or {}, norm(ws), cli or M
  local realms, exe, why = opts.realms or M.DEFAULT_REALMS, cli.locate()
  if not exe then return nil, skip("missing-editor-cli", "跳过: " .. tostring(why)) end
  if not cli.has_project(ws) then return nil, skip("missing-eggy-json", "跳过: 缺 eggy.json") end
  if need_val then
    local vr, bad = cli.validate(exe, ws), {}
    local d, m = is_tbl(vr.data) and vr.data or nil, is_tbl(vr.meta) and vr.meta or nil
    if vr.exit ~= 0 then bad[#bad + 1] = "退出码非 0" end
    if vr.json_err or vr.ok ~= true or not d or d.valid ~= true then bad[#bad + 1] = vr.json_err or "valid~=true" end
    for _, b in ipairs({
      { "data.issues", d and d.issues }, { "data.warnings", d and d.warnings }, { "meta.warnings", m and m.warnings },
    }) do
      if b[2] ~= nil and (not is_tbl(b[2]) or next(b[2]) ~= nil) then
        bad[#bad + 1] = b[1] .. ": " .. (dkjson.encode(b[2]) or "")
      end
    end
    if #bad > 0 then return nil, failed("validate-failed", "validate 失败", vr, "：" .. concat(bad, "；")) end
  end
  local diff, derr = read_diff(cli.diff(exe, ws), realms, false)
  if not diff then return nil, derr end
  if opts.allow_delete ~= true then
    local owned, exp = diff.owned, not need_val and opts.expected_owned or nil
    if is_tbl(exp) and #exp > 0 then
      local merged, seen, rs = {}, {}, path_set(realms)
      for _, e in ipairs(cat(owned, exp)) do
        local p = ep(e)
        if p and in_realms(p, rs) and not seen[p] then seen[p], merged[#merged + 1] = true, p end
      end
      table.sort(merged)
      owned = merged
    end
    if #owned > 0 then
      return nil, { status = "refused", reason = "needs-allow-delete", owned = owned,
        message = "需要 --allow-delete: " .. csv(owned) }
    end
  end
  return { exe = exe, ws = ws, opts = opts, cli = cli, realms = realms, diff = diff }
end

function M.preflight(ws, opts, cli)
  local ctx, stop_r = begin_finalize(ws, opts, cli, false)
  return ctx and { status = "ok" } or stop_r
end

local function temp_eggy_table(tbl, foreign)
  if not is_tbl(tbl.excludePatterns) then return nil, "缺 excludePatterns" end
  local kept, out = setmetatable({}, { __jsontype = "array" }), {}
  for _, pat in ipairs(tbl.excludePatterns) do
    local p = is_str(pat) and norm(pat):gsub("^%./", "") or ""
    local st = p:gsub("/%*%*?$", "")
    local simple, hit = p ~= "" and not st:find("[%*%?%[]"), false
    local base = simple and st:gsub("/+$", "") or (p:match("^([^%*%?%[]+)") or "")
    local sep = simple and "/" or ""
    for _, fp in ipairs(foreign) do
      if base ~= "" and (fp == base or fp:sub(1, #base + #sep) == base .. sep) then hit = true end
    end
    if not simple and (base == "" or hit) then return nil, "不支持通配: " .. tostring(pat) end
    if not (simple and hit) then kept[#kept + 1] = pat end
  end
  for k, v in pairs(tbl) do out[k] = v end
  out.excludePatterns = kept
  return out
end

local function push_and_verify(ctx, del, skips, owned_del, hook)
  local res = ctx.cli.push(ctx.exe, ctx.ws, { delete = del })
  if not cli_ok(res) then return nil, failed("push-failed", "push 失败", res, true) end
  local d = is_tbl(res.data) and res.data or {}
  local bad = bad_paths(d.deletions_skipped, skips)
  if bad then return nil, failed("deletions-skipped", "跳过删除: " .. csv(bad), res) end
  bad = owned_del and bad_paths(d.deleted, owned_del)
  if bad then return nil, failed("unexpected-deletion", "误删: " .. csv(bad), res) end
  local herr = hook and hook()
  if herr then return nil, herr end
  local after, aerr = read_diff(ctx.cli.diff(ctx.exe, ctx.ws), ctx.realms, true)
  if not after then return nil, aerr end
  if after.upsert + #after.owned > 0 then
    return nil, failed("post-push-unsynced", "未同步: " .. csv(cat(after.pending, after.owned)))
  end
  return after
end

-- owned 与 foreign 混合时临时放开 excludePatterns 并 pull 对齐；保证返回前恢复 eggy.json 原字节。
local function run_mixed_delete(ctx)
  local cli, ws, diff, restored = ctx.cli, ctx.ws, ctx.diff, false
  local tbl, raw = cli.read_eggy_json(ws)
  if not is_tbl(tbl) or not is_str(raw) then return failed("eggy-json-read-failed", "读失败: " .. tostring(raw)) end
  local temp_tbl, terr = temp_eggy_table(tbl, diff.foreign)
  if not temp_tbl then return failed("eggy-exclude-unsupported", tostring(terr)) end
  local function restore()
    if restored then return nil end
    local ok, err = cli.write_eggy_json(ws, raw)
    if ok ~= true then return failed("restore-eggy-json-failed", "恢复失败: " .. tostring(err)) end
    restored = true
  end
  local function must(cond, r, ...)
    if cond then return cond end
    error(is_tbl(r) and r or failed(r, ...), 0)
  end
  local function eq_set(a, b) return not bad_paths(a, b) and not bad_paths(b, a) end
  local ok, res = pcall(function()
    local wok, tb = cli.write_eggy_json(ws, temp_tbl)
    if wok == true and not is_str(tb) then tb = select(2, cli.read_eggy_json(ws)) end
    must(wok == true and is_str(tb), "eggy-json-write-failed", "写失败: " .. tostring(tb))
    local pres = cli.pull(ctx.exe, ws)
    must(cli_ok(pres), "pull-failed", "pull 失败", pres, true)
    local apt, apr = cli.read_eggy_json(ws)
    must(is_tbl(apt) and apr == tb, "pull-modified-eggy-json", "pull 改动了 eggy.json")
    local cok, cerr = cli.remove_local_files(ws, diff.owned)
    must(cok == true, "local-cleanup-failed", "清理失败: " .. tostring(cerr))
    local aligned = must(read_diff(cli.diff(ctx.exe, ws), ctx.realms, false))
    must(eq_set(cat(aligned.owned, aligned.foreign), diff.owned), "map-only-mismatch", "only-on-map 不一致")
    local after = must(push_and_verify(ctx, true, {}, diff.owned, restore))
    must(eq_set(after.foreign, diff.foreign), "post-push-foreign-mismatch", "三端外集合变化")
    local msg = "eggy.json 已恢复，三端外地图文件全部保留（" .. #after.foreign .. "）；unchanged=" .. after.unchanged
    return { status = "verified", pushed = { upsert = aligned.upsert, delete = #diff.owned },
      unchanged = after.unchanged, foreign = after.foreign, lines = { "validate: OK", msg } }
  end)
  local rerr = restore()
  if rerr then return rerr end
  if ok then return res end
  if is_tbl(res) and (res.status == "failed" or res.status == "skipped") then return res end
  return failed("mixed-delete-error", "混合删除异常: " .. tostring(res))
end

function M.run(ws, opts, cli)
  local ctx, stop_r = begin_finalize(ws, opts, cli, true)
  if not ctx then return stop_r end
  local diff = ctx.diff
  if #diff.owned > 0 and #diff.foreign > 0 then return run_mixed_delete(ctx) end
  local lines, pushed = { "validate: OK" }, { upsert = 0, delete = 0 }
  if diff.upsert + #diff.owned > 0 then
    local del = #diff.owned > 0
    local after, perr = push_and_verify(ctx, del, diff.foreign, del and diff.owned or nil)
    if not after then return perr end
    pushed, diff = { upsert = diff.upsert, delete = #diff.owned }, after
    lines[#lines + 1] = "push: 已推送 " .. pushed.upsert .. " 个，删除 " .. pushed.delete .. " 个"
  end
  lines[#lines + 1] = "已同步（unchanged=" .. diff.unchanged .. "）"
  if #diff.foreign > 0 then lines[#lines + 1] = "保留 " .. #diff.foreign .. " 个三端外文件" end
  return { status = "verified", lines = lines, pushed = pushed, unchanged = diff.unchanged, foreign = diff.foreign }
end

local function err_exit(msg, code)
  io.stderr:write("editor: " .. tostring(msg) .. "\n")
  return code or 1
end

function M.usage()
  return "用法: lua tools/cli.lua editor [open|status|stop|code-diff|code-push]\n"
    .. "  [--workspace <路径>] [--map <id|目录>] [--editor-instance <id>] [--wait <秒>]\n"
    .. "  --editor-instance  指定目标编辑器实例（地图名、pid 或 HTTP 端口）；多实例并存时必填\n"
end

function M.parse_json(out)
  local body = is_str(out) and out:match("%b{}") or nil
  if not body then return nil, is_str(out) and "无 JSON 对象" or "无输出" end
  local ok, v = pcall(dkjson.decode, body)
  if ok and is_tbl(v) then return v end
  return nil, "JSON 解析失败"
end

local function cli_json(exe, ...) return M.parse_json(select(2, seam.capture({ argv = { exe, "--json", ... } }))) end

function M.parse_map_ledger(text)
  local best, bt
  for id, it in pairs(M.parse_json(text) or {}) do
    if is_tbl(it) and it.is_se and type(it.updated_at) == "number" and (not bt or it.updated_at > bt) then
      best, bt = { id = id, dir = it.map_dir }, it.updated_at
    end
  end
  return best
end

function M.default_map()
  local h = seam.windows_env("USERPROFILE")
  return h and M.parse_map_ledger(seam.read_file(h .. "/.eggitor/cli/map_ledger.json")) or nil
end

local function describe_cli_error(parsed)
  local e = parsed.error
  if not is_tbl(e) then return "editor-cli 返回失败" end
  local parts = {}
  if e.code ~= nil then parts[#parts + 1] = tostring(e.code) end
  if e.message ~= nil then parts[#parts + 1] = tostring(e.message) end
  local text = #parts > 0 and concat(parts, "：") or "editor-cli 返回失败"
  if e.hint ~= nil and e.hint ~= "" then text = text .. "（" .. tostring(e.hint) .. "）" end
  return text
end

function M.status(instance)
  local exe, err = M.locate()
  if not exe then return nil, err end
  local argv = { exe, "--json" }
  if instance ~= nil and instance ~= "" then
    argv[#argv + 1] = "--editor-instance"
    argv[#argv + 1] = tostring(instance)
  end
  argv[#argv + 1] = "status"
  local _, out = seam.capture({ argv = argv })
  local parsed, json_err = M.parse_json(out)
  if not parsed then return nil, json_err end
  if parsed.ok == false and parsed.error ~= nil then
    return nil, describe_cli_error(parsed)
  end
  return parsed
end

function M.summary(s)
  if not is_tbl(s) or not s.running then return "没有运行中的编辑器实例" end
  if is_open(s) then
    return string.format("地图已打开：%s（%s，map_id=%s）", s.map_name, tostring(s.editor_mode), tostring(s.map_id))
  end
  return string.format("未进图：role=%s mode=%s ready=%s", tostring(s.role), tostring(s.editor_mode), tostring(s.ready))
end

function M.open(target, wait, instance)
  local exe, err = M.locate()
  if not exe then return err_exit(err) end
  local current, current_err = M.status(instance)
  if not current then
    return err_exit("无法确认编辑器状态：" .. tostring(current_err))
  end
  if is_open(current) then
    print("无需启动，" .. M.summary(current))
    return 0
  end
  local map = not target and M.default_map() or nil
  target = target or (map and (map.id or map.dir))
  if not target then return err_exit("无法确定地图，请用 --map <id|目录>") end
  local start_args = { "start", "--map", target,
    "--wait-timeout", tostring(wait or 120), "--keep-on-timeout" }
  if instance ~= nil and instance ~= "" then
    start_args = cat({ "--editor-instance", tostring(instance) }, start_args)
  end
  local res, jerr = cli_json(exe, table.unpack(start_args))
  if not res or res.error or res.ok == false then
    local e = res and res.error
    return err_exit("start 失败：" .. (e and (tostring(e.code) .. "：" .. tostring(e.message)) or tostring(jerr)))
  end
  local after, after_err = M.status(instance)
  if not after then
    return err_exit("启动后无法确认编辑器状态：" .. tostring(after_err))
  end
  print(M.summary(after))
  if is_open(after) then return 0 end
  return err_exit("start 已提交但地图未就绪")
end

function M.stop(target)
  local exe, err = M.locate()
  if not exe then return err_exit(err) end
  if not target then return err_exit("stop 需要 pid 或 port\n" .. M.usage(), 2) end
  local code, out = seam.spawn({ argv = { exe, "stop", target } })
  if code ~= 0 then return err_exit("stop 失败（" .. tostring(code) .. "）：" .. tostring(out)) end
  print("已停止：" .. target)
  return 0
end

local function run_code_cmd(sub, opts)
  opts = opts or {}
  local ws, err
  if opts.workspace ~= nil then
    ws = norm(tostring(opts.workspace):match("^%s*(.-)%s*$"))
    if ws == "" or not seam.is_absolute(ws) then
      return err_exit(ws == "" and "--workspace 为空" or ("--workspace 需绝对路径: " .. ws), 2)
    end
  else
    local cfg = ws_norm(opts.repo_root or seam.absolute(".") or ".") .. "/" .. seam.WORKSPACE_CONFIG
    ws, err = seam.resolve_workspace({ config_path = cfg })
  end
  ws = ws and ws_norm(ws)
  if not ws or not M.has_project(ws) then return err_exit(ws and ("缺 eggy.json: " .. ws) or err, 2) end
  local exe, lerr = M.locate()
  if not exe then return err_exit(lerr) end
  local code, out, eo = seam.capture_split({ argv = { exe, "--json", "code", sub, "--workspace", ws } })
  if out and out ~= "" then io.write(out .. (out:match("\n$") and "" or "\n")) end
  if eo and eo ~= "" then io.stderr:write(eo) end
  return tonumber(code) or 1
end

function M.code_diff(opts) return run_code_cmd("diff", opts) end
function M.code_push(opts) return run_code_cmd("push", opts) end

function M.main(args, env)
  local o, i = { act = "open", wait = 120 }, 1
  local acts = { open = 1, status = 1, stop = 1, ["code-diff"] = 1, ["code-push"] = 1 }
  local vops = { ["--workspace"] = "ws", ["--map"] = "target", ["--wait"] = "wait",
    ["--editor-instance"] = "instance" }
  while i <= #(args or {}) do
    local a = args[i]
    if a == "--help" or a == "-h" then
      io.write(M.usage())
      return 0
    elseif acts[a] then o.act = a
    elseif vops[a] then
      i = i + 1
      if i > #args or (a == "--editor-instance" and (args[i] == nil or args[i] == "")) then
        return err_exit(M.usage(), 2)
      end
      o[vops[a]] = args[i]
    elseif o.act == "stop" and not o.target then o.target = a
    else return err_exit("未知参数 " .. a .. "\n" .. M.usage(), 2) end
    i = i + 1
  end
  local w = tonumber(o.wait)
  if not w or w <= 0 then return err_exit("--wait 需正数", 2) end
  if o.act == "open" then return M.open(o.target, w, o.instance) end
  if o.act == "stop" then return M.stop(o.target) end
  if o.act == "status" then
    local s, err = M.status(o.instance)
    if not s then return err_exit(err) end
    print(M.summary(s))
    return is_open(s) and 0 or 1
  end
  return run_code_cmd(o.act:sub(6), { workspace = o.ws, repo_root = env and env.repo_root })
end

return M
