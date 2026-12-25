local RulesConfig = require("common.arena_rules.api").Config

-- 协议层共享常量：版本、通道、边界与错误码单一真源。
local M = {}

M.VERSION = 3

-- 满员性能定标协议配置（ADR-0002）：模拟保持 30 Hz，快照按 10 Hz 广播并按本地蛇头裁剪。
M.SNAPSHOT = {
  BROADCAST_HZ = 10,
  CLIP_ENABLED = true,
  CLIP_RADIUS_M = 50,
  POSITION_DECIMALS = 3,
}

M.CHANNELS = {
  COMMAND = "snake:command",
  SNAPSHOT = "snake:snapshot",
  EVENT = "snake:event",
  REVIVE = "snake:revive",
  SHOP = "snake:shop",
  LEADERBOARD = "snake:leaderboard",
}

M.ERRORS = {
  MALFORMED_WIRE = "malformed_wire",
  MESSAGE_TOO_LARGE = "message_too_large",
  VERSION_MISMATCH = "version_mismatch",
  UNKNOWN_CHANNEL = "unknown_channel",
  CHANNEL_MISMATCH = "channel_mismatch",
  UNKNOWN_TYPE = "unknown_type",
  MISSING_FIELD = "missing_field",
  UNKNOWN_FIELD = "unknown_field",
  INVALID_FIELD = "invalid_field",
  INVALID_PAYLOAD = "invalid_payload",
}

M.VERDICTS = {
  ACCEPT = "accept",
  DUPLICATE = "duplicate",
  REQUEST_ID_CONFLICT = "request_id_conflict",
  STALE_SEQUENCE = "stale_sequence",
  RATE_LIMITED = "rate_limited",
  INVALID_MESSAGE = "invalid_message",
}

-- 战场坐标以 200 m × 200 m 战场中心为原点，单位为米；协议负责安全钳制。
local ARENA_HALF_EXTENT_M = 100

M.LIMITS = {
  MAX_WIRE_BYTES = 512 * 1024,
  MAX_JSON_DEPTH = 32,
  MAX_JSON_ITEMS = 4096,
  MAX_STRING_BYTES = 128,
  MAX_ACCOUNT_ID_BYTES = 64,
  MAX_DISPLAY_NAME_BYTES = 64,
  MAX_REQUEST_ID_BYTES = 64,
  MAX_GM_ACTION_BYTES = 32,
  MIN_ENTITY_ID = 1,
  MAX_ENTITY_ID = 2147483647,
  MAX_SEQ = 2147483647,
  MAX_TICK = 2147483647,
  MAX_SCORE = 1000000000,
  MAX_DISTANCE_M = 1000,
  ARENA_HALF_EXTENT_M = ARENA_HALF_EXTENT_M,
  ARENA_MIN_M = -ARENA_HALF_EXTENT_M,
  ARENA_MAX_M = ARENA_HALF_EXTENT_M,
  MAX_TIER = 30,
  MIN_COLOR_INDEX = 1,
  MAX_COLOR_INDEX = 12,
  MAX_UPGRADE_LEVEL = 1000,
  MAX_SEGMENTS = RulesConfig.SCORE.MAX_SEGMENTS,
  MAX_SNAKES = 256,
  MAX_PICKUPS = 512,
  MAX_PLACED = 1024,
  MAX_PROJECTILES = 256,
  MAX_EFFECTS = 256,
  MAX_EVENTS = 128,
  MAX_LEADERBOARD_ENTRIES = 200,
  MAX_TRACKED_REQUESTS = 4096,
  MAX_GM_VALUE_ABS = 1000000000,
  MAX_RANK = 1000000,
}

return M
