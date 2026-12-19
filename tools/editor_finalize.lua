local dkjson = require("dkjson")
local default_cli = require("tools.editor_cli")

local M = {}

M.DEFAULT_REALMS = { "client", "common", "server" }

-- 这两个错误码表示编辑器没开该地图：preflight / 初检按跳过处理，其余错误一律 fail-closed。
local MAP_NOT_OPEN_CODES = { MAP_NOT_FOUND = true, EDITOR_NOT_FOUND = true }

local function normalize(path)
  return (tostring(path):gsub("\\", "/"))
end

local function is_empty(value)
  if value == nil then return true end
  return type(value) == "table" and next(value) == nil
end

local function encode(value)
  return dkjson.encode(value) or tostring(value)
end

local function clip(text, limit)
  limit = limit or 2000
  if #text <= limit then return text end
  return text:sub(1, limit) .. "…（已截断）"
end

local function error_code(res)
  return type(res.error) == "table" and res.error.code or nil
end

local function describe(res)
  local parts = { "退出码 " .. tostring(res.exit) }
  local code = error_code(res)
  if code then parts[#parts + 1] = "错误码 " .. tostring(code) end
  if type(res.error) == "table" and res.error.message then
    parts[#parts + 1] = tostring(res.error.message)
  end
  if res.json_err then parts[#parts + 1] = res.json_err end
  local stderr = (res.stderr or ""):match("^%s*(.-)%s*$")
  if stderr ~= "" then parts[#parts + 1] = "stderr: " .. clip(stderr) end
  return table.concat(parts, "；")
end

local function skipped(reason, line)
  return { status = "skipped", reason = reason, lines = { line } }
end

local function failed(reason, message, res)
  return {
    status = "failed",
    reason = reason,
    message = message,
    exit = res and res.exit or nil,
    error_code = res and error_code(res) or nil,
  }
end

local function entry_path(entry)
  if type(entry) == "string" then return normalize(entry) end
  if type(entry) == "table" and type(entry.path) == "string" then return normalize(entry.path) end
  return nil
end

local function path_list(entries)
  local out = {}
  for _, entry in ipairs(entries) do
    out[#out + 1] = entry_path(entry) or encode(entry)
  end
  return out
end

local function count_of(value)
  if value == nil then return 0 end
  if type(value) == "number" then return value end
  if type(value) == "table" then return #value end
  return nil
end

local function field(cl, dashed, snake)
  local value = cl[dashed]
  if value == nil and snake then value = cl[snake] end
  return value
end

local function split_map_only(paths, realms)
  local owned, foreign = {}, {}
  for _, path in ipairs(paths) do
    local realm = path:gsub("^%./", ""):match("^([^/]+)/")
    local mine = false
    for _, r in ipairs(realms) do
      if realm == r then mine = true break end
    end
    if mine then owned[#owned + 1] = path else foreign[#foreign + 1] = path end
  end
  return owned, foreign
end

local function parse_changelist(cl, realms)
  local only_local_raw = field(cl, "only-local", "only_local")
  local differs_raw = field(cl, "differs")
  local only_local, differs = count_of(only_local_raw), count_of(differs_raw)
  local unchanged = count_of(field(cl, "unchanged"))
  if not only_local or not differs or not unchanged then
    return nil, "changelist 计数字段类型不对: " .. encode(cl)
  end

  local map_only_raw = field(cl, "only-on-map", "only_on_map")
  local map_only = {}
  if type(map_only_raw) == "table" then
    for _, entry in ipairs(map_only_raw) do
      local path = entry_path(entry)
      if not path then return nil, "only-on-map 条目缺路径: " .. encode(entry) end
      map_only[#map_only + 1] = path
    end
  elseif map_only_raw ~= nil and map_only_raw ~= 0 then
    return nil, "only-on-map 没有逐条路径，分不清删除候选: " .. encode(map_only_raw)
  end

  local owned, foreign = split_map_only(map_only, realms)
  return {
    upsert = only_local + differs,
    unchanged = unchanged,
    owned = owned,
    foreign = foreign,
    pending = {
      only_local = type(only_local_raw) == "table" and path_list(only_local_raw) or {},
      differs = type(differs_raw) == "table" and path_list(differs_raw) or {},
    },
  }
end

local function read_diff(res, realms, phase)
  local post = phase == "post-push"
  if res.exit == 0 and res.ok == true and type(res.data) == "table" then
    if res.data.channel == "offline" then
      if post then
        return nil, failed("post-push-offline",
          "code push 后 code diff 走离线地图目录，无法确认编辑器内代码", res)
      end
      return nil, skipped("map-offline",
        "编辑器没开该地图（diff 走的是离线地图目录），未校验编辑器内代码（磁盘已是最新）")
    end
    local cl = res.data.changelist
    local diff, why
    if type(cl) == "table" then
      diff, why = parse_changelist(cl, realms)
    else
      why = "code diff 结果缺 changelist"
    end
    if diff then return diff end
    return nil, failed(post and "post-push-diff-failed" or "diff-failed",
      (post and "code push 后 code diff 复核失败：" or "code diff 结果无法解析，未推送：") .. why, res)
  end

  local code = error_code(res)
  if not post and code and MAP_NOT_OPEN_CODES[code] then
    return nil, skipped("map-not-open",
      "编辑器未打开该地图（code diff 报 " .. tostring(code) .. "），未校验编辑器内代码（磁盘已是最新）")
  end
  return nil, failed(post and "post-push-diff-failed" or "diff-failed",
    (post and "code push 后 code diff 复核失败（" or "code diff 失败，未推送（") .. describe(res) .. "）", res)
end

local function deletion_verdict(diff, allow_delete)
  if #diff.owned > 0 and #diff.foreign > 0 then
    return failed("mixed-map-only", "地图独有文件里三端内 " .. #diff.owned .. " 个、三端外 "
      .. #diff.foreign .. " 个，code push --delete 会把三端外的一并删掉，未推送。三端外: "
      .. table.concat(diff.foreign, ", "))
  end
  if #diff.owned > 0 and not allow_delete then
    return {
      status = "refused",
      reason = "needs-allow-delete",
      owned = diff.owned,
      message = "编辑器地图有 " .. #diff.owned .. " 个本地已删除的三端文件；需要 --allow-delete，未推送: "
        .. table.concat(diff.owned, ", "),
    }
  end
  return nil
end

local function check_validate(res)
  local why = {}
  if res.exit ~= 0 then why[#why + 1] = "退出码非 0" end
  if res.json_err then why[#why + 1] = res.json_err end
  if not res.json_err and res.ok ~= true then why[#why + 1] = "ok 不是 true" end
  local data = res.data
  if type(data) ~= "table" then
    if not res.json_err then why[#why + 1] = "缺 data 对象" end
  else
    if data.valid ~= true then why[#why + 1] = "data.valid 不是 true" end
    if not is_empty(data.issues) then why[#why + 1] = "data.issues 非空: " .. encode(data.issues) end
    if not is_empty(data.warnings) then why[#why + 1] = "data.warnings 非空: " .. encode(data.warnings) end
  end
  local meta_warnings = type(res.meta) == "table" and res.meta.warnings or nil
  if not is_empty(meta_warnings) then why[#why + 1] = "meta.warnings 非空: " .. encode(meta_warnings) end
  if #why == 0 then return nil end
  return failed("validate-failed", "code validate --strict 未通过（" .. describe(res) .. "）："
    .. table.concat(why, "；"), res)
end

local function probe(ws, cli)
  local exe, why = cli.locate()
  if not exe then
    return nil, skipped("missing-editor-cli", "编辑器收尾跳过: 找不到 editor-cli.exe（" .. tostring(why) .. "）")
  end
  if not cli.has_project(ws) then
    return nil, skipped("missing-eggy-json",
      "编辑器收尾跳过: 宿主目录没有 eggy.json（" .. ws .. " 不是编辑器绑定的 Lua 工程）")
  end
  return exe
end

local function prepare(ws, opts, cli)
  opts = opts or {}
  return normalize(ws), opts, cli or default_cli, opts.realms or M.DEFAULT_REALMS
end

function M.preflight(ws, opts, cli)
  local realms
  ws, opts, cli, realms = prepare(ws, opts, cli)
  local exe, stop = probe(ws, cli)
  if not exe then return stop end

  local diff, result = read_diff(cli.diff(exe, ws), realms, "initial")
  if not diff then return result end
  return deletion_verdict(diff, opts.allow_delete == true) or { status = "ok" }
end

local function unexpected_skips(res, foreign)
  local list = type(res.data) == "table" and res.data.deletions_skipped or nil
  if is_empty(list) then return nil end
  if type(list) ~= "table" then return { encode(list) } end
  local expected = {}
  for _, path in ipairs(foreign) do expected[path] = true end
  local bad = {}
  for _, entry in ipairs(list) do
    local path = entry_path(entry)
    if not path or not expected[path] then bad[#bad + 1] = path or encode(entry) end
  end
  return #bad > 0 and bad or nil
end

local function behind_count(diff)
  return diff.upsert + #diff.owned
end

local function behind_files(diff)
  local files = {}
  for _, p in ipairs(diff.pending.only_local) do files[#files + 1] = p end
  for _, p in ipairs(diff.pending.differs) do files[#files + 1] = p end
  for _, p in ipairs(diff.owned) do files[#files + 1] = p end
  return files
end

function M.run(ws, opts, cli)
  local realms
  ws, opts, cli, realms = prepare(ws, opts, cli)
  local exe, stop = probe(ws, cli)
  if not exe then return stop end

  local bad = check_validate(cli.validate(exe, ws))
  if bad then return bad end
  local lines = { "validate: OK" }

  local diff, result = read_diff(cli.diff(exe, ws), realms, "initial")
  if not diff then return result end
  local refusal = deletion_verdict(diff, opts.allow_delete == true)
  if refusal then return refusal end

  local pushed = { upsert = 0, delete = 0 }
  if behind_count(diff) > 0 then
    local res = cli.push(exe, ws, { delete = #diff.owned > 0 })
    if res.exit ~= 0 or res.ok ~= true or res.json_err then
      return failed("push-failed", "code push 失败（" .. describe(res) .. "）", res)
    end
    local skips = unexpected_skips(res, diff.foreign)
    if skips then
      return failed("deletions-skipped", "code push 跳过了 " .. #skips .. " 个删除项，地图未完整同步: "
        .. table.concat(skips, ", "), res)
    end
    pushed = { upsert = diff.upsert, delete = #diff.owned }
    lines[#lines + 1] = "push: 已推送 " .. pushed.upsert .. " 个本地新增或不同文件，删除地图上 "
      .. pushed.delete .. " 个本地已删的三端文件"

    local after, after_result = read_diff(cli.diff(exe, ws), realms, "post-push")
    if not after then return after_result end
    local left = behind_count(after)
    if left > 0 then
      local files = behind_files(after)
      return failed("post-push-unsynced", "code push 后编辑器内仍有 " .. left .. " 个未同步文件"
        .. (#files > 0 and (": " .. table.concat(files, ", ")) or ""))
    end
    diff = after
  end

  lines[#lines + 1] = "编辑器: 已同步（unchanged=" .. diff.unchanged .. "）"
  if #diff.foreign > 0 then
    lines[#lines + 1] = "注意: 地图侧多出 " .. #diff.foreign .. " 个三端外的文件（编辑器生成物等），deploy 保留。"
  end
  return {
    status = "verified",
    lines = lines,
    pushed = pushed,
    unchanged = diff.unchanged,
    foreign = diff.foreign,
  }
end

return M
