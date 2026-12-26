local runner = require("tools.perf_runner")
local matrix = require("tools.playtest_matrix")

local M = {}

function M.usage()
  return table.concat({
    "用法: lua tools/cli.lua perf sample [选项]",
    "      lua tools/cli.lua perf compare --baseline <报告[,报告...]> --candidate <报告[,报告...]> [--output <目录>]",
    "",
    "sample 选项：",
    "  --timeout <秒>          单阶段超时，默认 120",
    "  --window <秒>           双端采样窗口，默认 60；正式对照建议至少 30",
    "  --tier <1..49>          预期真人数量档位，默认 1；不会自动凑局",
    "  --roster <npc|human|balanced>  负载标签与目标口径，默认 npc",
    "  --mode <default|blitz>  对局模式标签，默认 default；不会切换地图配置",
    "  --viewport <WxH|4x3>    采样画幅，默认 1280x720",
    "  --seed-color <索引>     通过公开输入接口选色，默认 3",
    "  --editor-instance <id>  目标编辑器实例（地图名、pid 或 HTTP 端口）；多实例并存时必填",
    "  --tag <baseline|candidate>  报告标签，默认 baseline",
    "  --keep-open             显式保留试玩，不声称已停止或回到编辑态",
    "  --no-final-screenshot   跳过最终截图（仅排障使用）",
    "  --output <目录>         证据目录，默认 evidence/perf-<UTC时间戳>",
    "",
    "compare 每侧至少五份独立 play_session 的有效报告；--baseline/--candidate 可重复或逗号分隔。",
    "A/A 用于标定噪声，A/B 按输入顺序配对；配置不符、样本不足或方向冲突均为 inconclusive。",
    "性能变慢本身不返回 1；报告 verdict 才是性能结论。",
    "",
    "退出码：0 工具完成 / 1 采样或证据失败 / 2 用法错误 / 3 editor-cli 不可用",
  }, "\n") .. "\n"
end

local function finite_positive(value)
  local number = tonumber(value)
  if not number or number <= 0 or number ~= number or number == math.huge or number == -math.huge then
    return nil
  end
  return number
end

local function append_paths(target, value)
  if type(value) ~= "string" or value == "" then return false end
  for item in (value .. ","):gmatch("(.-),") do
    if item == "" then return false end
    target[#target + 1] = item
  end
  return true
end

local function parse_sample(args, opts)
  local index = 2
  while index <= #args do
    local arg = args[index]
    if arg == "--help" or arg == "-h" then
      opts.help = true
    elseif arg == "--keep-open" then
      opts.keep_open = true
    elseif arg == "--no-final-screenshot" then
      opts.no_final_screenshot = true
    elseif arg == "--timeout" or arg == "--window" then
      index = index + 1
      local value = finite_positive(args[index])
      if not value then return nil, arg .. " 必须是有限正数" end
      opts[arg == "--timeout" and "timeout" or "window"] = value
    elseif arg == "--tier" then
      index = index + 1
      local value = tonumber(args[index])
      if not value or value % 1 ~= 0 or value < 1 or value > 49 then
        return nil, "--tier 必须是 1..49 的整数"
      end
      opts.tier = value
    elseif arg == "--roster" then
      index = index + 1
      local value = args[index]
      if value ~= "npc" and value ~= "human" and value ~= "balanced" then
        return nil, "--roster 仅支持 npc、human 或 balanced"
      end
      opts.roster = value
    elseif arg == "--mode" then
      index = index + 1
      if args[index] ~= "default" and args[index] ~= "blitz" then
        return nil, "--mode 仅支持 default 或 blitz"
      end
      opts.mode = args[index]
    elseif arg == "--viewport" then
      index = index + 1
      local parsed, err = matrix.parse_viewports({ args[index] })
      if not parsed then return nil, err end
      opts.viewport = parsed[1].label
    elseif arg == "--seed-color" then
      index = index + 1
      local value = tonumber(args[index])
      if not value or value % 1 ~= 0 or value < 1 then
        return nil, "--seed-color 必须是正整数颜色索引"
      end
      opts.seed_color = value
    elseif arg == "--editor-instance" then
      index = index + 1
      if type(args[index]) ~= "string" or args[index] == "" then
        return nil, "--editor-instance 不能为空"
      end
      opts.editor_instance = args[index]
    elseif arg == "--tag" then
      index = index + 1
      if args[index] ~= "baseline" and args[index] ~= "candidate" then
        return nil, "--tag 仅支持 baseline 或 candidate"
      end
      opts.tag = args[index]
    elseif arg == "--output" then
      index = index + 1
      if type(args[index]) ~= "string" or args[index] == "" then return nil, "--output 不能为空" end
      opts.output = args[index]
    else
      return nil, "未知 sample 参数 " .. tostring(arg)
    end
    index = index + 1
  end
  return opts
end

local function parse_compare(args, opts)
  opts.baseline = {}
  opts.candidate = {}
  local index = 2
  while index <= #args do
    local arg = args[index]
    if arg == "--help" or arg == "-h" then
      opts.help = true
    elseif arg == "--baseline" or arg == "--candidate" then
      index = index + 1
      if not append_paths(opts[arg:sub(3)], args[index]) then
        return nil, arg .. " 需要非空报告路径或逗号列表"
      end
    elseif arg == "--output" then
      index = index + 1
      if type(args[index]) ~= "string" or args[index] == "" then return nil, "--output 不能为空" end
      opts.output = args[index]
    else
      return nil, "未知 compare 参数 " .. tostring(arg)
    end
    index = index + 1
  end
  if not opts.help and (#opts.baseline == 0 or #opts.candidate == 0) then
    return nil, "compare 必须同时提供 --baseline 与 --candidate"
  end
  return opts
end

function M.parse_args(args)
  args = args or {}
  if args[1] == "--help" or args[1] == "-h" then return { help = true } end
  local action = args[1]
  if action ~= "sample" and action ~= "compare" then
    return nil, "必须指定 sample 或 compare"
  end
  if action == "sample" then
    return parse_sample(args, {
      action = action,
      timeout = 120,
      window = 60,
      layout_s = 5,
      tier = 1,
      roster = "npc",
      mode = "default",
      viewport = "1280x720",
      seed_color = 3,
      tag = "baseline",
      keep_open = false,
      no_final_screenshot = false,
    })
  end
  return parse_compare(args, { action = action })
end

function M.main(args, env)
  local opts, err = M.parse_args(args)
  if not opts then
    io.stderr:write("perf: " .. tostring(err) .. "\n" .. M.usage())
    return 2
  end
  if opts.help then
    io.write(M.usage())
    return 0
  end
  return runner.run(nil, opts, env)
end

return M
