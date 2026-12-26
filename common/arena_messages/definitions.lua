-- 协议层单一真源：版本、通道、边界、枚举与纯声明式消息模式定义（零反向依赖）。
local RulesConfig = require("common.arena_rules.api").Config

local VERSION = 3
-- 满员性能定标协议配置（ADR-0002）：模拟保持 30 Hz，快照按 10 Hz 广播并按本地蛇头裁剪。
local SNAPSHOT = { BROADCAST_HZ = 10, CLIP_ENABLED = true, CLIP_RADIUS_M = 50, POSITION_DECIMALS = 3 }
SNAPSHOT.INTERVAL_TICKS = assert(math.tointeger(RulesConfig.TICK_RATE / SNAPSHOT.BROADCAST_HZ))

local CHANNELS = {
  COMMAND = "snake:command", SNAPSHOT = "snake:snapshot", EVENT = "snake:event",
  REVIVE = "snake:revive", SHOP = "snake:shop", LEADERBOARD = "snake:leaderboard",
}
local ERRORS = {
  MALFORMED_WIRE = "malformed_wire", MESSAGE_TOO_LARGE = "message_too_large",
  VERSION_MISMATCH = "version_mismatch", UNKNOWN_CHANNEL = "unknown_channel",
  CHANNEL_MISMATCH = "channel_mismatch", UNKNOWN_TYPE = "unknown_type",
  MISSING_FIELD = "missing_field", UNKNOWN_FIELD = "unknown_field",
  INVALID_FIELD = "invalid_field", INVALID_PAYLOAD = "invalid_payload",
}
local VERDICTS = {
  ACCEPT = "accept", DUPLICATE = "duplicate", REQUEST_ID_CONFLICT = "request_id_conflict",
  STALE_SEQUENCE = "stale_sequence", RATE_LIMITED = "rate_limited", INVALID_MESSAGE = "invalid_message",
}

-- 战场坐标以 200 m × 200 m 战场中心为原点，单位为米；协议负责安全钳制。
local ARENA_HALF_EXTENT_M = 100
local LIMITS = {
  MAX_WIRE_BYTES = 512 * 1024, MAX_JSON_DEPTH = 32, MAX_JSON_ITEMS = 4096,
  MAX_STRING_BYTES = 128, MAX_ACCOUNT_ID_BYTES = 64, MAX_DISPLAY_NAME_BYTES = 64,
  MAX_REQUEST_ID_BYTES = 64, MAX_GM_ACTION_BYTES = 32,
  MIN_ENTITY_ID = 1, MAX_ENTITY_ID = 2147483647, MAX_SEQ = 2147483647, MAX_TICK = 2147483647,
  MAX_SCORE = 1000000000, MAX_DISTANCE_M = 1000,
  ARENA_HALF_EXTENT_M = ARENA_HALF_EXTENT_M,
  ARENA_MIN_M = -ARENA_HALF_EXTENT_M, ARENA_MAX_M = ARENA_HALF_EXTENT_M,
  MAX_TIER = 30, MIN_COLOR_INDEX = 1, MAX_COLOR_INDEX = 12,
  MAX_UPGRADE_LEVEL = 1000, MAX_SEGMENTS = RulesConfig.SCORE.MAX_SEGMENTS,
  MAX_SNAKES = 256, MAX_PICKUPS = 512, MAX_PLACED = 1024, MAX_PROJECTILES = 256,
  MAX_EFFECTS = 256, MAX_EVENTS = 128, MAX_LEADERBOARD_ENTRIES = 200,
  MAX_TRACKED_REQUESTS = 4096, MAX_GM_VALUE_ABS = 1000000000, MAX_RANK = 1000000,
}

local MESSAGE_TYPES = {
  ENTER_ROOM = "enter_room", SELECT_COLOR = "select_color", DIRECTION_INPUT = "direction_input",
  CAST_SKILL = "cast_skill", CHOOSE_REVIVE = "choose_revive", PURCHASE_REQUEST = "purchase_request",
  GM_COMMAND = "gm_command", SNAPSHOT = "snapshot", EVENT = "event",
  REVIVE_COUNTDOWN = "revive_countdown", REVIVE_RESULT = "revive_result",
  PURCHASE_RESULT = "purchase_result", LEADERBOARD = "leaderboard",
}
local SKILLS = {
  INK_BOMB = "InkBomb", FIRE_RING = "FireRing", MUD_SWAMP = "MudSwamp",
  AUTO_TURRET = "AutoTurret", SCALPEL = "Scalpel", GOLDEN_BELL = "GoldenBell",
  VACUUM = "Vacuum", SPEED_BOOTS = "SpeedBoots", GIANTIZE = "Giantize", DISGUISE_MINE = "DisguiseMine",
}
local PICKUP_KINDS = {
  FOOD1 = "Food1", FOOD3 = "Food3", FOOD5 = "Food5", FOOD10 = "Food10",
  SPEED_PICKUP = "SpeedPickup", SIZE_PICKUP = "SizePickup", MAGNET_PICKUP = "MagnetPickup",
  INK_BOMB = "InkBomb", FIRE_RING = "FireRing", MUD_SWAMP = "MudSwamp",
  AUTO_TURRET = "AutoTurret", SCALPEL = "Scalpel", GOLDEN_BELL = "GoldenBell",
  VACUUM = "Vacuum", SPEED_BOOTS = "SpeedBoots", GIANTIZE = "Giantize", DISGUISE_MINE = "DisguiseMine",
}
local PICKUP_POOLS = { NATURAL = "natural", DROP = "drop" }
local REVIVE_MODES = { FREE = "free", PARADISE_COIN = "paradise_coin", KEEP_REVIVE = "keep_revive" }
local UPGRADES = {
  SNAKE_BODY = "SNAKE_BODY", SPEED = "SPEED", SIZE = "SIZE",
  MAGNET = "MAGNET", REVIVE_TIME_CARD = "REVIVE_TIME_CARD",
}
local CURRENCIES = { GOLD_BEANS = "gold_beans", PARADISE_COINS = "paradise_coins" }
local LEADERBOARD_BOARDS = { KILLS = "kills", REVIVES = "revives" }
local PLATFORM_LEADERBOARD_BOARDS = {
  CONTRIBUTION = { id = "contribution", source = "platform_default", self_hosted = false },
  COINS = { id = "coins", source = "platform_default", self_hosted = false },
}
local ENTITY_KINDS = { PLAYER = "player", NPC = "npc" }
local DEATH_CAUSES = {
  WALL = "wall", SNAKE_BODY = "snake_body", HEAD_ON_HEAD = "head_on_head",
  SCORE_DEPLETED = "score_depleted", INK_BOMB = "InkBomb", FIRE_RING = "FireRing",
  AUTO_TURRET = "AutoTurret", SCALPEL = "Scalpel", DISGUISE_MINE = "DisguiseMine",
}
local REJECTION_REASONS = {
  INVALID_STATE = "invalid_state", INSUFFICIENT_FUNDS = "insufficient_funds",
  MAX_LEVEL = "max_level", NOT_FOUND = "not_found", NOT_FOR_SALE = "not_for_sale",
  DUPLICATE = "duplicate", RATE_LIMITED = "rate_limited", CONFLICT = "conflict",
  INVALID_PAYLOAD = "invalid_payload", STALE_SEQUENCE = "stale_sequence",
  EXPIRED = "expired", PURCHASE_TIMEOUT = "purchase_timeout",
}
local EVENT_TYPES = {
  SPAWN = "spawn", PICKUP = "pickup", SKILL_CAST = "skill_cast", SKILL_HIT = "skill_hit",
  SKILL_EXPIRE = "skill_expire", DEATH = "death", KILL = "kill", DROP = "drop",
  REVIVE = "revive", PURCHASE_RESULT = "purchase_result",
  LEADERBOARD_DELTA = "leaderboard_delta", GM_INJECT = "gm_inject",
}
local PLACED_KINDS = { MUD_SWAMP = "MudSwamp", AUTO_TURRET = "AutoTurret", DISGUISE_MINE = "DisguiseMine" }
local PROJECTILE_KINDS = { INK_BOMB = "InkBomb" }
local EFFECT_KINDS = { FIRE_RING = "FireRing", SCALPEL_SLASH = "ScalpelSlash" }
local DISGUISE_VALUES = { FOOD5 = "Food5" }

-- 纯静态声明式模式节点：基础类型直出，复合类型由 codec.lua 在加载期编译为查找表。
local function t_int(lo, hi, clamp) return { type = "int", min = lo, max = hi, clamp = clamp == true } end
local function t_num(lo, hi, clamp) return { type = "number", min = lo, max = hi, clamp = clamp == true } end
local function t_str(lo, hi, pat) return { type = "string", min_len = lo, max_len = hi, pattern = pat } end
local function t_enum(map) return { type = "enum", map = map } end
local function t_arr(item, max_n, min_n) return { type = "array", items = item, min_items = min_n or 0, max_items = max_n or 1024 } end
local function t_obj(fields) return { type = "object", fields = fields } end
local function t_var(disc, variants) return { type = "variant", discriminator = disc, variants = variants } end
local T_ANGLE, T_BOOL = { type = "angle" }, { type = "bool" }

local function extend(base, extra)
  local fields = {}
  for i = 1, #base do fields[i] = base[i] end
  for i = 1, #extra do fields[#fields + 1] = extra[i] end
  return fields
end

local function def_msg(channel, fields, requires_req)
  return { channel = channel, schema = t_obj(fields), requires_request_id = requires_req == true }
end

local TOKEN_PAT = "^[A-Za-z0-9_%.:@%-]+$"
local REQ_ID, ACC_ID = t_str(1, LIMITS.MAX_REQUEST_ID_BYTES, TOKEN_PAT), t_str(1, LIMITS.MAX_ACCOUNT_ID_BYTES, TOKEN_PAT)
local GM_ACTION, GM_VAL = t_str(1, LIMITS.MAX_GM_ACTION_BYTES, "^[A-Za-z0-9_%.-]+$"), t_num(-LIMITS.MAX_GM_VALUE_ABS, LIMITS.MAX_GM_VALUE_ABS)
local TEXT, DISPLAY_NAME = t_str(1, LIMITS.MAX_STRING_BYTES), t_str(1, LIMITS.MAX_DISPLAY_NAME_BYTES)
local EID, COORD = t_int(LIMITS.MIN_ENTITY_ID, LIMITS.MAX_ENTITY_ID), t_num(LIMITS.ARENA_MIN_M, LIMITS.ARENA_MAX_M, true)
local DIR, DIST = t_num(-1, 1, true), t_num(0, LIMITS.MAX_DISTANCE_M)
local TICKS, COUNT = t_int(0, LIMITS.MAX_TICK), t_int(0, LIMITS.MAX_SCORE)
local LEVEL, MAX_LEVEL = t_int(0, LIMITS.MAX_UPGRADE_LEVEL), t_int(1, LIMITS.MAX_UPGRADE_LEVEL)
local COLOR, TIER = t_int(LIMITS.MIN_COLOR_INDEX, LIMITS.MAX_COLOR_INDEX), t_int(0, LIMITS.MAX_TIER)

local SKILL_ENUM, PICKUP_ENUM, PICKUP_POOL_ENUM = t_enum(SKILLS), t_enum(PICKUP_KINDS), t_enum(PICKUP_POOLS)
local REVIVE_MODE_ENUM, UPGRADE_ENUM, CURRENCY_ENUM = t_enum(REVIVE_MODES), t_enum(UPGRADES), t_enum(CURRENCIES)
local BOARD_ENUM, ENTITY_KIND_ENUM, DEATH_CAUSE_ENUM = t_enum(LEADERBOARD_BOARDS), t_enum(ENTITY_KINDS), t_enum(DEATH_CAUSES)
local REJECT_ENUM, EVENT_TYPE_ENUM, PLACED_KIND_ENUM = t_enum(REJECTION_REASONS), t_enum(EVENT_TYPES), t_enum(PLACED_KINDS)
local PROJECTILE_KIND_ENUM, EFFECT_KIND_ENUM, DISGUISE_ENUM = t_enum(PROJECTILE_KINDS), t_enum(EFFECT_KINDS), t_enum(DISGUISE_VALUES)

local POINT_SCHEMA = t_obj({ { "x_m", COORD }, { "y_m", COORD } })

-- 快照坐标以战场中心为原点、单位为米；segments 仅含蛇身节，不含蛇头。
local SNAKE_SCHEMA = t_obj({
  { "entity_id", EID }, { "kind", ENTITY_KIND_ENUM }, { "account_id", ACC_ID, true },
  { "color_index", COLOR }, { "x_m", COORD }, { "y_m", COORD }, { "heading_rad", T_ANGLE },
  { "score", COUNT }, { "segments", t_arr(POINT_SCHEMA, LIMITS.MAX_SEGMENTS) },
  { "attributes", t_obj({ { "speed_tier", TIER }, { "size_tier", TIER }, { "magnet_tier", TIER } }) },
  { "stat_pickup_counts", t_obj({ { "speed", COUNT }, { "size", COUNT }, { "magnet", COUNT } }), true },
  { "buffs", t_obj({
    { "speed_boots_ticks", TICKS }, { "giantize_ticks", TICKS }, { "vacuum_ticks", TICKS },
    { "golden_bell_ticks", TICKS }, { "protection_ticks", TICKS }, { "mud_slowed", T_BOOL },
  }) },
  { "held_skill", SKILL_ENUM, true }, { "leaving", T_BOOL },
})

local PICKUP_SCHEMA = t_obj({
  { "entity_id", EID }, { "pickup_kind", PICKUP_ENUM }, { "x_m", COORD }, { "y_m", COORD },
  { "pool", PICKUP_POOL_ENUM }, { "expires_in_ticks", TICKS, true },
  { "cooldown_entity_id", EID, true }, { "cooldown_ticks", TICKS, true },
})

local PLACED_BASE = {
  { "entity_id", EID }, { "kind", PLACED_KIND_ENUM }, { "owner_id", EID },
  { "color_index", COLOR }, { "x_m", COORD }, { "y_m", COORD },
  { "radius_m", DIST }, { "remaining_ticks", TICKS }, { "activation_ticks", TICKS },
}
local PLACED_SCHEMA = t_var("kind", {
  MudSwamp = t_obj(PLACED_BASE),
  AutoTurret = t_obj(extend(PLACED_BASE, { { "cooldown_ticks", TICKS } })),
  DisguiseMine = t_obj(extend(PLACED_BASE, { { "disguise_as", DISGUISE_ENUM } })),
})

local PROJECTILE_SCHEMA = t_obj({
  { "entity_id", EID }, { "kind", PROJECTILE_KIND_ENUM }, { "owner_id", EID },
  { "x_m", COORD }, { "y_m", COORD }, { "target_x_m", COORD }, { "target_y_m", COORD },
  { "radius_m", DIST }, { "remaining_ticks", TICKS },
})

local EFFECT_BASE = {
  { "entity_id", EID }, { "kind", EFFECT_KIND_ENUM }, { "owner_id", EID }, { "x_m", COORD }, { "y_m", COORD },
}
local EFFECT_SCHEMA = t_var("kind", {
  FireRing = t_obj(extend(EFFECT_BASE, { { "radius_m", DIST }, { "remaining_ticks", TICKS } })),
  ScalpelSlash = t_obj(extend(EFFECT_BASE, {
    { "heading_rad", T_ANGLE }, { "length_m", DIST }, { "width_m", DIST }, { "remaining_ticks", TICKS },
  })),
})

local SHOP_ITEM_SCHEMA = t_obj({
  { "level", LEVEL }, { "max_level", MAX_LEVEL }, { "price_gold_beans", COUNT },
  { "at_max_level", T_BOOL }, { "unavailable", T_BOOL, true },
})
local LOCAL_PLAYER_SCHEMA = t_obj({
  { "entity_id", EID }, { "account_id", ACC_ID }, { "gold_beans", COUNT }, { "paradise_coins", COUNT },
  { "lifetime_revive_count", COUNT }, { "session_revive_count", COUNT },
  { "upgrades", t_obj({
    { "SNAKE_BODY", LEVEL }, { "SPEED", LEVEL }, { "SIZE", LEVEL }, { "MAGNET", LEVEL }, { "REVIVE_TIME_CARD", LEVEL },
  }) },
  { "shop", t_obj({
    { "SNAKE_BODY", SHOP_ITEM_SCHEMA }, { "SPEED", SHOP_ITEM_SCHEMA }, { "SIZE", SHOP_ITEM_SCHEMA },
    { "MAGNET", SHOP_ITEM_SCHEMA }, { "REVIVE_TIME_CARD", SHOP_ITEM_SCHEMA },
  }), true },
  { "revive", t_obj({
    { "remaining_ticks", TICKS }, { "total_ticks", TICKS },
    { "death_x_m", COORD }, { "death_y_m", COORD }, { "available_modes", t_arr(REVIVE_MODE_ENUM, 3) },
  }), true },
})

local EVENT_BASE = { { "event_type", EVENT_TYPE_ENUM }, { "tick", TICKS } }
local EVENT_SCHEMA = t_var("event_type", {
  spawn = t_obj(extend(EVENT_BASE, {
    { "entity_id", EID }, { "kind", ENTITY_KIND_ENUM }, { "account_id", ACC_ID, true }, { "color_index", COLOR },
    { "x_m", COORD }, { "y_m", COORD }, { "heading_rad", T_ANGLE }, { "protection_ticks", TICKS },
  })),
  pickup = t_obj(extend(EVENT_BASE, {
    { "entity_id", EID }, { "pickup_id", EID }, { "pickup_kind", PICKUP_ENUM },
    { "x_m", COORD }, { "y_m", COORD }, { "score_delta", COUNT }, { "stat_pickup_count", COUNT, true },
  })),
  skill_cast = t_obj(extend(EVENT_BASE, {
    { "entity_id", EID }, { "skill", SKILL_ENUM }, { "x_m", COORD }, { "y_m", COORD }, { "heading_rad", T_ANGLE },
    { "target_x_m", COORD, true }, { "target_y_m", COORD, true }, { "radius_m", DIST, true },
    { "duration_ticks", TICKS, true }, { "length_m", DIST, true }, { "width_m", DIST, true },
  })),
  skill_hit = t_obj(extend(EVENT_BASE, {
    { "entity_id", EID }, { "victim_id", EID }, { "skill", SKILL_ENUM },
    { "x_m", COORD }, { "y_m", COORD }, { "score_delta", t_int(-LIMITS.MAX_SCORE, LIMITS.MAX_SCORE) },
  })),
  skill_expire = t_obj(extend(EVENT_BASE, {
    { "entity_id", EID }, { "skill", SKILL_ENUM }, { "x_m", COORD }, { "y_m", COORD },
  })),
  death = t_obj(extend(EVENT_BASE, {
    { "entity_id", EID }, { "cause", DEATH_CAUSE_ENUM }, { "killer_id", EID, true }, { "x_m", COORD }, { "y_m", COORD },
  })),
  kill = t_obj(extend(EVENT_BASE, { { "killer_id", EID }, { "victim_id", EID }, { "cause", DEATH_CAUSE_ENUM } })),
  drop = t_obj(extend(EVENT_BASE, {
    { "pickup_id", EID }, { "pickup_kind", PICKUP_ENUM }, { "x_m", COORD }, { "y_m", COORD }, { "source_entity_id", EID, true },
  })),
  revive = t_obj(extend(EVENT_BASE, {
    { "entity_id", EID }, { "account_id", ACC_ID }, { "mode", REVIVE_MODE_ENUM },
    { "x_m", COORD }, { "y_m", COORD }, { "heading_rad", T_ANGLE }, { "protection_ticks", TICKS },
    { "score", COUNT }, { "session_revive_count", COUNT }, { "lifetime_revive_count", COUNT },
  })),
  purchase_result = t_obj(extend(EVENT_BASE, {
    { "entity_id", EID }, { "account_id", ACC_ID }, { "request_id", REQ_ID }, { "product", UPGRADE_ENUM },
    { "ok", T_BOOL }, { "reason", REJECT_ENUM, true }, { "level", LEVEL }, { "max_level", MAX_LEVEL },
  })),
  leaderboard_delta = t_obj(extend(EVENT_BASE, {
    { "board", BOARD_ENUM }, { "account_id", ACC_ID }, { "delta", t_int(1, LIMITS.MAX_SCORE) },
  })),
  gm_inject = t_obj(extend(EVENT_BASE, {
    { "action", GM_ACTION }, { "entity_id", EID, true }, { "x_m", COORD, true },
    { "y_m", COORD, true }, { "value", GM_VAL, true }, { "text", TEXT, true },
  })),
})

local MESSAGE_DEFINITIONS = {
  [MESSAGE_TYPES.ENTER_ROOM] = def_msg(CHANNELS.COMMAND, { { "request_id", REQ_ID } }, true),
  [MESSAGE_TYPES.SELECT_COLOR] = def_msg(CHANNELS.COMMAND, { { "request_id", REQ_ID }, { "color_index", COLOR } }, true),
  [MESSAGE_TYPES.DIRECTION_INPUT] = def_msg(CHANNELS.COMMAND, { { "direction_x", DIR }, { "direction_y", DIR } }),
  [MESSAGE_TYPES.CAST_SKILL] = def_msg(CHANNELS.COMMAND, { { "request_id", REQ_ID }, { "skill", SKILL_ENUM } }, true),
  [MESSAGE_TYPES.CHOOSE_REVIVE] = def_msg(CHANNELS.COMMAND, { { "request_id", REQ_ID }, { "mode", REVIVE_MODE_ENUM } }, true),
  [MESSAGE_TYPES.PURCHASE_REQUEST] = def_msg(CHANNELS.COMMAND, { { "request_id", REQ_ID }, { "product", UPGRADE_ENUM } }, true),
  [MESSAGE_TYPES.GM_COMMAND] = def_msg(CHANNELS.COMMAND, {
    { "request_id", REQ_ID }, { "action", GM_ACTION }, { "target_id", EID, true },
    { "x_m", COORD, true }, { "y_m", COORD, true }, { "pickup_kind", PICKUP_ENUM, true },
    { "skill", SKILL_ENUM, true }, { "value", GM_VAL, true }, { "text", TEXT, true },
  }, true),
  [MESSAGE_TYPES.SNAPSHOT] = def_msg(CHANNELS.SNAPSHOT, {
    { "tick", TICKS }, { "snakes", t_arr(SNAKE_SCHEMA, LIMITS.MAX_SNAKES) },
    { "pickups", t_arr(PICKUP_SCHEMA, LIMITS.MAX_PICKUPS) }, { "placed", t_arr(PLACED_SCHEMA, LIMITS.MAX_PLACED) },
    { "projectiles", t_arr(PROJECTILE_SCHEMA, LIMITS.MAX_PROJECTILES) },
    { "effects", t_arr(EFFECT_SCHEMA, LIMITS.MAX_EFFECTS) }, { "local_player", LOCAL_PLAYER_SCHEMA, true },
  }),
  [MESSAGE_TYPES.EVENT] = def_msg(CHANNELS.EVENT, { { "events", t_arr(EVENT_SCHEMA, LIMITS.MAX_EVENTS, 1) } }),
  [MESSAGE_TYPES.REVIVE_COUNTDOWN] = def_msg(CHANNELS.REVIVE, {
    { "entity_id", EID }, { "account_id", ACC_ID, true }, { "remaining_ticks", TICKS }, { "total_ticks", TICKS },
    { "session_revive_count", COUNT }, { "available_modes", t_arr(REVIVE_MODE_ENUM, 3) },
    { "death_x_m", COORD }, { "death_y_m", COORD },
  }),
  [MESSAGE_TYPES.REVIVE_RESULT] = def_msg(CHANNELS.REVIVE, {
    { "request_id", REQ_ID }, { "entity_id", EID }, { "account_id", ACC_ID, true },
    { "mode", REVIVE_MODE_ENUM }, { "ok", T_BOOL }, { "reason", REJECT_ENUM, true },
  }),
  [MESSAGE_TYPES.PURCHASE_RESULT] = def_msg(CHANNELS.SHOP, {
    { "request_id", REQ_ID }, { "entity_id", EID }, { "account_id", ACC_ID, true },
    { "product", UPGRADE_ENUM }, { "ok", T_BOOL }, { "reason", REJECT_ENUM, true },
    { "level", LEVEL }, { "max_level", MAX_LEVEL }, { "cost", COUNT },
    { "currency", CURRENCY_ENUM }, { "balance", COUNT }, { "revive_remaining_ticks", TICKS, true },
  }),
  [MESSAGE_TYPES.LEADERBOARD] = def_msg(CHANNELS.LEADERBOARD, {
    { "board", BOARD_ENUM }, { "data_version", COUNT },
    { "entries", t_arr(t_obj({
      { "rank", t_int(1, LIMITS.MAX_RANK) }, { "account_id", ACC_ID },
      { "value", COUNT }, { "display_name", DISPLAY_NAME, true },
    }), LIMITS.MAX_LEADERBOARD_ENTRIES) },
  }),
}

-- 30Hz 下的指令节流真源：capacity 为瞬时突发额度，refill_ticks 为每恢复 1 次指令所需的 tick 数。
local RATE_LIMITS = {
  [MESSAGE_TYPES.ENTER_ROOM] = { capacity = 2, refill_ticks = 15 },
  [MESSAGE_TYPES.SELECT_COLOR] = { capacity = 2, refill_ticks = 15 },
  [MESSAGE_TYPES.DIRECTION_INPUT] = { capacity = 2, refill_ticks = 1 },
  [MESSAGE_TYPES.CAST_SKILL] = { capacity = 3, refill_ticks = 6 },
  [MESSAGE_TYPES.CHOOSE_REVIVE] = { capacity = 2, refill_ticks = 15 },
  [MESSAGE_TYPES.PURCHASE_REQUEST] = { capacity = 2, refill_ticks = 15 },
  [MESSAGE_TYPES.GM_COMMAND] = { capacity = 2, refill_ticks = 30 },
}

return {
  VERSION = VERSION, SNAPSHOT = SNAPSHOT, CHANNELS = CHANNELS, ERRORS = ERRORS,
  VERDICTS = VERDICTS, LIMITS = LIMITS, MESSAGE_TYPES = MESSAGE_TYPES,
  MESSAGE_DEFINITIONS = MESSAGE_DEFINITIONS, SKILLS = SKILLS, PICKUP_KINDS = PICKUP_KINDS,
  PICKUP_POOLS = PICKUP_POOLS, REVIVE_MODES = REVIVE_MODES, UPGRADES = UPGRADES,
  CURRENCIES = CURRENCIES, LEADERBOARD_BOARDS = LEADERBOARD_BOARDS,
  PLATFORM_LEADERBOARD_BOARDS = PLATFORM_LEADERBOARD_BOARDS, ENTITY_KINDS = ENTITY_KINDS,
  DEATH_CAUSES = DEATH_CAUSES, REJECTION_REASONS = REJECTION_REASONS,
  EVENT_TYPES = EVENT_TYPES, PLACED_KINDS = PLACED_KINDS,
  PROJECTILE_KINDS = PROJECTILE_KINDS, EFFECT_KINDS = EFFECT_KINDS, RATE_LIMITS = RATE_LIMITS,
}
