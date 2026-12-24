-- 实机试玩冒烟薄入口：参数解析、编排与外部 exec 均委托 tools.playtest_runner。
local runner = require("tools.playtest_runner")

local M = {}

M.POLL_INTERVAL_MS = runner.POLL_INTERVAL_MS
M.MOUNT_POLL_INTERVAL_MS = runner.MOUNT_POLL_INTERVAL_MS
M.TICK_INTERVAL_MS = runner.TICK_INTERVAL_MS
M.PLAY_COMMAND_TIMEOUT_MIN_S = runner.PLAY_COMMAND_TIMEOUT_MIN_S
M.usage = runner.usage
M.parse_args = runner.parse_args

function M.run(deps, opts, env)
  return runner.run(deps, opts, env)
end

function M.main(args, env)
  return runner.main(args, env)
end

return M
