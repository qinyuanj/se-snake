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
  return type(res) == "table" and type(res.error) == "table" and res.error.code or nil
end

local function describe(res)
  if type(res) ~= "table" then return "无有效返回" end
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
  local allow_delete = opts.allow_delete == true
  if not allow_delete and type(opts.expected_owned) == "table" and #opts.expected_owned > 0 then
    local merged, seen = {}, {}
    for _, list in ipairs({ diff.owned, opts.expected_owned }) do
      for _, entry in ipairs(list) do
        local path = entry_path(entry)
        if path then
          path = normalize(path)
          local realm = path:match("^([^/]+)/")
          local mine = false
          for _, r in ipairs(realms) do if realm == r then mine = true break end end
          if mine and not seen[path] then
            seen[path] = true
            merged[#merged + 1] = path
          end
        end
      end
    end
    table.sort(merged)
    local combined = {}
    for k, v in pairs(diff) do combined[k] = v end
    combined.owned = merged
    return deletion_verdict(combined, false) or { status = "ok" }
  end
  return deletion_verdict(diff, allow_delete) or { status = "ok" }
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

local function unexpected_deletes(res, owned)
  local list = type(res.data) == "table" and res.data.deleted or nil
  if list == nil then return nil end
  if type(list) ~= "table" then return { encode(list) } end
  local expected = {}
  for _, path in ipairs(owned) do expected[path] = true end
  local bad = {}
  for _, entry in ipairs(list) do
    local path = entry_path(entry)
    if not path or not expected[path] then bad[#bad + 1] = path or encode(entry) end
  end
  return #bad > 0 and bad or nil
end

local function same_path_set(actual, expected)
  local a, b, na, nb = {}, {}, 0, 0
  for _, path in ipairs(actual or {}) do
    local p = entry_path(path)
    if p and not a[p] then a[p] = true; na = na + 1 end
  end
  for _, path in ipairs(expected or {}) do
    local p = entry_path(path)
    if p and not b[p] then b[p] = true; nb = nb + 1 end
  end
  if na ~= nb then return false end
  for path in pairs(a) do if not b[path] then return false end end
  return true
end

local function strip_dir_pattern(pattern)
  local p = normalize(pattern):gsub("^%./", "")
  p = p:gsub("/%*%*$", ""):gsub("/%*$", ""):gsub("/+$", "")
  return p
end

-- 只移除语义明确的目录/文件规则，不用宽泛猜测误放通配规则。
local function pattern_covers_known(pattern, foreign)
  if type(pattern) ~= "string" then return false end
  local raw = normalize(pattern)
  if raw:find("[%*%?%[]") then
    if not raw:match("%*%*$") and not raw:match("%*$") then return false end
  end
  local base = strip_dir_pattern(raw)
  if base == "" then return false end
  for _, path in ipairs(foreign) do
    if path == base or path:sub(1, #base + 1) == base .. "/" then return true end
  end
  return false
end

local function pattern_may_cover(pattern, foreign)
  if type(pattern) ~= "string" then return true end
  local p = normalize(pattern):gsub("^%./", "")
  if not p:find("[%*%?%[]") then
    local base = p:gsub("/+$", "")
    for _, path in ipairs(foreign) do
      if path == base or path:sub(1, #base + 1) == base .. "/" then return true end
    end
    return false
  end
  local prefix = p:match("^([^%*%?%[]+)") or ""
  if prefix == "" then return true end
  for _, path in ipairs(foreign) do
    if path:sub(1, #prefix) == prefix then return true end
  end
  return false
end

local function temp_eggy_table(tbl, foreign)
  local patterns = tbl.excludePatterns
  if type(patterns) ~= "table" then
    return nil, "eggy.json 缺 excludePatterns 数组，无法放开三端外文件的排除规则"
  end
  local kept = setmetatable({}, { __jsontype = "array" })
  for _, pattern in ipairs(patterns) do
    if not pattern_covers_known(pattern, foreign) then kept[#kept + 1] = pattern end
  end
  for _, pattern in ipairs(kept) do
    if pattern_may_cover(pattern, foreign) then
      return nil, "excludePatterns 中仍有无法安全识别的规则可能覆盖三端外文件: " .. encode(pattern)
    end
  end
  local out = {}
  for k, v in pairs(tbl) do out[k] = v end
  out.excludePatterns = kept
  return out
end

local function check_push_result(res, allowed_skips, owned_to_delete)
  if not res or res.exit ~= 0 or res.ok ~= true or res.json_err then
    return failed("push-failed", "code push 失败（" .. describe(res) .. "）", res)
  end
  local skips = unexpected_skips(res, allowed_skips or {})
  if skips then
    return failed("deletions-skipped", "code push 跳过了 " .. #skips .. " 个删除项，地图未完整同步: "
      .. table.concat(skips, ", "), res)
  end
  local bad_deleted = owned_to_delete and unexpected_deletes(res, owned_to_delete) or nil
  if bad_deleted then
    return failed("unexpected-deletion", "code push 返回了不属于本轮待删集合的删除文件: "
      .. table.concat(bad_deleted, ", "), res)
  end
  return nil
end

-- owned 与 foreign 混合时，--delete 前必须临时放开 excludePatterns 并 pull 对齐；
-- 全程保证返回前把宿主 eggy.json 恢复为原始字节。
local function run_mixed_delete(ws, exe, diff, cli, realms)
  local tbl, raw = cli.read_eggy_json(ws)
  if type(tbl) ~= "table" or type(raw) ~= "string" then
    return failed("eggy-json-read-failed", "读取宿主 eggy.json 失败，未执行 --delete: " .. tostring(raw))
  end
  local temp_tbl, temp_err = temp_eggy_table(tbl, diff.foreign)
  if not temp_tbl then
    return failed("eggy-exclude-unsupported", "无法安全放开 excludePatterns，未执行 --delete: " .. tostring(temp_err))
  end

  local restored = false
  local function restore_original()
    if restored then return true end
    local ok, err = cli.write_eggy_json(ws, raw)
    if ok ~= true then return nil, tostring(err or "恢复写入失败") end
    restored = true
    return true
  end

  local ok, res = pcall(function()
    local wok, werr = cli.write_eggy_json(ws, temp_tbl)
    if wok ~= true then
      return failed("eggy-json-write-failed", "写入临时 eggy.json 失败，未执行 --delete: " .. tostring(werr))
    end
    local _, temp_body = cli.read_eggy_json(ws)
    if type(temp_body) ~= "string" then
      return failed("eggy-json-write-failed", "临时 eggy.json 写入后读回失败，未执行 --delete")
    end

    local pull_res = cli.pull(exe, ws)
    if not pull_res or pull_res.exit ~= 0 or pull_res.ok ~= true or pull_res.json_err then
      return failed("pull-failed", "code pull 拉齐三端外文件失败（" .. describe(pull_res) .. "），未执行 --delete", pull_res)
    end
    local after_pull_tbl, after_pull_raw = cli.read_eggy_json(ws)
    if type(after_pull_tbl) ~= "table" or after_pull_raw ~= temp_body then
      restore_original()
      return failed("pull-modified-eggy-json", "code pull 改动了宿主 eggy.json，已用原字节恢复，未执行 --delete")
    end

    -- code pull 会把本地已删的 owned 也拉回宿主；先清掉这些本地副本，only-on-map 才会精确剩 owned。
    local clean_ok, clean_err = cli.remove_local_files(ws, diff.owned)
    if clean_ok ~= true then
      return failed("local-cleanup-failed", "pull 后清理拉回本地的三端残留文件失败，未执行 --delete: "
        .. tostring(clean_err))
    end

    local aligned, aligned_err = read_diff(cli.diff(exe, ws), realms, "initial")
    if not aligned then return aligned_err end
    local map_only = {}
    for _, p in ipairs(aligned.owned) do map_only[#map_only + 1] = p end
    for _, p in ipairs(aligned.foreign) do map_only[#map_only + 1] = p end
    if not same_path_set(map_only, diff.owned) then
      return failed("map-only-mismatch", "临时放开 excludePatterns 并 pull 后，only-on-map（"
        .. table.concat(map_only, ", ") .. "）与待删三端文件（" .. table.concat(diff.owned, ", ")
        .. "）不一致，未执行 --delete")
    end

    local push_res = cli.push(exe, ws, { delete = true })
    local push_bad = check_push_result(push_res, {}, diff.owned)
    if push_bad then return push_bad end

    local rok, rerr = restore_original()
    if not rok then
      return failed("restore-eggy-json-failed", "code push 后恢复 eggy.json 原始字节失败: " .. tostring(rerr))
    end

    local after, after_result = read_diff(cli.diff(exe, ws), realms, "post-push")
    if not after then return after_result end
    if behind_count(after) > 0 then
      local files = behind_files(after)
      return failed("post-push-unsynced", "code push 后编辑器内仍有 " .. behind_count(after) .. " 个未同步文件"
        .. (#files > 0 and (": " .. table.concat(files, ", ")) or ""))
    end
    if not same_path_set(after.foreign, diff.foreign) then
      return failed("post-push-foreign-mismatch", "恢复 eggy.json 后三端外地图独有文件集合发生变化（当前: "
        .. table.concat(after.foreign, ", ") .. "），请检查地图文件")
    end

    local pushed = { upsert = aligned.upsert, delete = #diff.owned }
    local lines = {
      "validate: OK",
      "pull: 临时放开 excludePatterns 拉齐地图文件，并清理拉回本地的 " .. #diff.owned
        .. " 个三端残留（未使用 --yes）",
      "push: --delete 精确删除 " .. pushed.delete .. " 个本地已删三端文件，推送 " .. pushed.upsert
        .. " 个本地新增或不同文件",
      "eggy.json: 已恢复原始字节，三端外地图文件全部保留（" .. #after.foreign .. " 个）",
      "编辑器: 已同步（unchanged=" .. after.unchanged .. "）",
    }
    return {
      status = "verified",
      lines = lines,
      pushed = pushed,
      unchanged = after.unchanged,
      foreign = after.foreign,
    }
  end)

  if not restored then
    local rok, rerr = restore_original()
    if not rok then
      return failed("restore-eggy-json-failed", "恢复宿主 eggy.json 原始字节失败: " .. tostring(rerr))
    end
  end
  if not ok then
    return failed("mixed-delete-error", "混合删除流程异常（eggy.json 已恢复）：" .. tostring(res))
  end
  return res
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
  if #diff.owned > 0 and #diff.foreign > 0 then
    return run_mixed_delete(ws, exe, diff, cli, realms)
  end

  local pushed = { upsert = 0, delete = 0 }
  if behind_count(diff) > 0 then
    local owned_only = #diff.owned > 0
    local res = cli.push(exe, ws, { delete = owned_only })
    local push_bad = check_push_result(res, diff.foreign, owned_only and diff.owned or nil)
    if push_bad then return push_bad end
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
