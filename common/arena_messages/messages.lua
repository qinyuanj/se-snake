-- 消息类型、取值枚举与字段模式定义。
local constants = require("common.arena_messages.constants")
local schema = require("common.arena_messages.schema")

local LIMITS = constants.LIMITS

local function field(name, spec, optional)
  return { name = name, spec = spec, optional = optional == true }
end

local function request_id_spec()
  return schema.string(1, LIMITS.MAX_REQUEST_ID_BYTES, "^[A-Za-z0-9_%.:@%-]+$")
end

local function entity_id_spec()
  return schema.int(LIMITS.MIN_ENTITY_ID, LIMITS.MAX_ENTITY_ID)
end

local function coordinate_spec()
  return schema.number(LIMITS.ARENA_MIN_M, LIMITS.ARENA_MAX_M, { clamp = true })
end

local function ticks_spec()
  return schema.int(0, LIMITS.MAX_TICK)
end

local function token_spec(min_len, max_len)
  return schema.string(min_len, max_len, "^[A-Za-z0-9_%.:@%-]+$")
end

local SKILLS = {
  INK_BOMB = "InkBomb",
  FIRE_RING = "FireRing",
  MUD_SWAMP = "MudSwamp",
  AUTO_TURRET = "AutoTurret",
  SCALPEL = "Scalpel",
  GOLDEN_BELL = "GoldenBell",
  VACUUM = "Vacuum",
  SPEED_BOOTS = "SpeedBoots",
  GIANTIZE = "Giantize",
  DISGUISE_MINE = "DisguiseMine",
}

local PICKUP_KINDS = {
  FOOD1 = "Food1",
  FOOD3 = "Food3",
  FOOD5 = "Food5",
  FOOD10 = "Food10",
  SPEED_PICKUP = "SpeedPickup",
  SIZE_PICKUP = "SizePickup",
  MAGNET_PICKUP = "MagnetPickup",
  INK_BOMB = "InkBomb",
  FIRE_RING = "FireRing",
  MUD_SWAMP = "MudSwamp",
  AUTO_TURRET = "AutoTurret",
  SCALPEL = "Scalpel",
  GOLDEN_BELL = "GoldenBell",
  VACUUM = "Vacuum",
  SPEED_BOOTS = "SpeedBoots",
  GIANTIZE = "Giantize",
  DISGUISE_MINE = "DisguiseMine",
}

local PICKUP_POOLS = {
  NATURAL = "natural",
  DROP = "drop",
}

local REVIVE_MODES = {
  FREE = "free",
  PARADISE_COIN = "paradise_coin",
  KEEP_REVIVE = "keep_revive",
}

local UPGRADES = {
  SNAKE_BODY = "SNAKE_BODY",
  SPEED = "SPEED",
  SIZE = "SIZE",
  MAGNET = "MAGNET",
  REVIVE_TIME_CARD = "REVIVE_TIME_CARD",
}

local CURRENCIES = {
  GOLD_BEANS = "gold_beans",
  PARADISE_COINS = "paradise_coins",
}

local LEADERBOARD_BOARDS = {
  KILLS = "kills",
  REVIVES = "revives",
}

local PLATFORM_LEADERBOARD_BOARDS = {
  CONTRIBUTION = {
    id = "contribution",
    source = "platform_default",
    self_hosted = false,
  },
  COINS = {
    id = "coins",
    source = "platform_default",
    self_hosted = false,
  },
}

local ENTITY_KINDS = {
  PLAYER = "player",
  NPC = "npc",
}

local DEATH_CAUSES = {
  WALL = "wall",
  SNAKE_BODY = "snake_body",
  HEAD_ON_HEAD = "head_on_head",
  SCORE_DEPLETED = "score_depleted",
  INK_BOMB = "InkBomb",
  FIRE_RING = "FireRing",
  AUTO_TURRET = "AutoTurret",
  SCALPEL = "Scalpel",
  DISGUISE_MINE = "DisguiseMine",
}

local REJECTION_REASONS = {
  INVALID_STATE = "invalid_state",
  INSUFFICIENT_FUNDS = "insufficient_funds",
  MAX_LEVEL = "max_level",
  NOT_FOUND = "not_found",
  NOT_FOR_SALE = "not_for_sale",
  DUPLICATE = "duplicate",
  RATE_LIMITED = "rate_limited",
  CONFLICT = "conflict",
  INVALID_PAYLOAD = "invalid_payload",
  STALE_SEQUENCE = "stale_sequence",
  EXPIRED = "expired",
  PURCHASE_TIMEOUT = "purchase_timeout",
}

local EVENT_TYPES = {
  SPAWN = "spawn",
  PICKUP = "pickup",
  SKILL_CAST = "skill_cast",
  SKILL_HIT = "skill_hit",
  SKILL_EXPIRE = "skill_expire",
  DEATH = "death",
  KILL = "kill",
  DROP = "drop",
  REVIVE = "revive",
  PURCHASE_RESULT = "purchase_result",
  LEADERBOARD_DELTA = "leaderboard_delta",
  GM_INJECT = "gm_inject",
}

local PLACED_KINDS = {
  MUD_SWAMP = "MudSwamp",
  AUTO_TURRET = "AutoTurret",
  DISGUISE_MINE = "DisguiseMine",
}

local PROJECTILE_KINDS = {
  INK_BOMB = "InkBomb",
}

local EFFECT_KINDS = {
  FIRE_RING = "FireRing",
  SCALPEL_SLASH = "ScalpelSlash",
}

local DISGUISE_VALUES = {
  FOOD5 = "Food5",
}

local SKILL_ENUM = schema.enum_map(SKILLS)
local PICKUP_ENUM = schema.enum_map(PICKUP_KINDS)
local PICKUP_POOL_ENUM = schema.enum_map(PICKUP_POOLS)
local REVIVE_MODE_ENUM = schema.enum_map(REVIVE_MODES)
local UPGRADE_ENUM = schema.enum_map(UPGRADES)
local CURRENCY_ENUM = schema.enum_map(CURRENCIES)
local LEADERBOARD_BOARD_ENUM = schema.enum_map(LEADERBOARD_BOARDS)
local ENTITY_KIND_ENUM = schema.enum_map(ENTITY_KINDS)
local DEATH_CAUSE_ENUM = schema.enum_map(DEATH_CAUSES)
local REJECTION_REASON_ENUM = schema.enum_map(REJECTION_REASONS)
local EVENT_TYPE_ENUM = schema.enum_map(EVENT_TYPES)
local PLACED_KIND_ENUM = schema.enum_map(PLACED_KINDS)
local PROJECTILE_KIND_ENUM = schema.enum_map(PROJECTILE_KINDS)
local EFFECT_KIND_ENUM = schema.enum_map(EFFECT_KINDS)
local DISGUISE_ENUM = schema.enum_map(DISGUISE_VALUES)

local function account_id_spec()
  return token_spec(1, LIMITS.MAX_ACCOUNT_ID_BYTES)
end

local function count_spec()
  return schema.int(0, LIMITS.MAX_SCORE)
end

local function level_spec()
  return schema.int(0, LIMITS.MAX_UPGRADE_LEVEL)
end

local function max_level_spec()
  return schema.int(1, LIMITS.MAX_UPGRADE_LEVEL)
end

local function distance_spec()
  return schema.number(0, LIMITS.MAX_DISTANCE_M)
end

local MESSAGE_TYPES = {
  ENTER_ROOM = "enter_room",
  SELECT_COLOR = "select_color",
  DIRECTION_INPUT = "direction_input",
  CAST_SKILL = "cast_skill",
  CHOOSE_REVIVE = "choose_revive",
  PURCHASE_REQUEST = "purchase_request",
  GM_COMMAND = "gm_command",
  SNAPSHOT = "snapshot",
  EVENT = "event",
  REVIVE_COUNTDOWN = "revive_countdown",
  REVIVE_RESULT = "revive_result",
  PURCHASE_RESULT = "purchase_result",
  LEADERBOARD = "leaderboard",
}

local ENTER_ROOM_SCHEMA = schema.object({
  field("request_id", request_id_spec()),
})

local SELECT_COLOR_SCHEMA = schema.object({
  field("request_id", request_id_spec()),
  field("color_index", schema.int(LIMITS.MIN_COLOR_INDEX, LIMITS.MAX_COLOR_INDEX)),
})

local DIRECTION_INPUT_SCHEMA = schema.object({
  field("direction_x", schema.number(-1, 1, { clamp = true })),
  field("direction_y", schema.number(-1, 1, { clamp = true })),
})

local CAST_SKILL_SCHEMA = schema.object({
  field("request_id", request_id_spec()),
  field("skill", SKILL_ENUM),
})

local CHOOSE_REVIVE_SCHEMA = schema.object({
  field("request_id", request_id_spec()),
  field("mode", REVIVE_MODE_ENUM),
})

local PURCHASE_REQUEST_SCHEMA = schema.object({
  field("request_id", request_id_spec()),
  field("product", UPGRADE_ENUM),
})

local GM_COMMAND_SCHEMA = schema.object({
  field("request_id", request_id_spec()),
  field("action", schema.string(1, LIMITS.MAX_GM_ACTION_BYTES, "^[A-Za-z0-9_%.-]+$")),
  field("target_id", entity_id_spec(), true),
  field("x_m", coordinate_spec(), true),
  field("y_m", coordinate_spec(), true),
  field("pickup_kind", PICKUP_ENUM, true),
  field("skill", SKILL_ENUM, true),
  field("value", schema.number(-LIMITS.MAX_GM_VALUE_ABS, LIMITS.MAX_GM_VALUE_ABS), true),
  field("text", schema.string(1, LIMITS.MAX_STRING_BYTES), true),
})

local POINT_SCHEMA = schema.object({
  field("x_m", coordinate_spec()),
  field("y_m", coordinate_spec()),
})

local SNAKE_ATTRIBUTES_SCHEMA = schema.object({
  field("speed_tier", schema.int(0, LIMITS.MAX_TIER)),
  field("size_tier", schema.int(0, LIMITS.MAX_TIER)),
  field("magnet_tier", schema.int(0, LIMITS.MAX_TIER)),
})

local STAT_PICKUP_COUNTS_SCHEMA = schema.object({
  field("speed", count_spec()),
  field("size", count_spec()),
  field("magnet", count_spec()),
})

local SNAKE_BUFFS_SCHEMA = schema.object({
  field("speed_boots_ticks", ticks_spec()),
  field("giantize_ticks", ticks_spec()),
  field("vacuum_ticks", ticks_spec()),
  field("golden_bell_ticks", ticks_spec()),
  field("protection_ticks", ticks_spec()),
  field("mud_slowed", schema.bool()),
})

-- 快照坐标以战场中心为原点、单位为米；segments 仅含蛇身节，不含蛇头。
local SNAKE_SCHEMA = schema.object({
  field("entity_id", entity_id_spec()),
  field("kind", ENTITY_KIND_ENUM),
  field("account_id", account_id_spec(), true),
  field("color_index", schema.int(LIMITS.MIN_COLOR_INDEX, LIMITS.MAX_COLOR_INDEX)),
  field("x_m", coordinate_spec()),
  field("y_m", coordinate_spec()),
  field("heading_rad", schema.angle()),
  field("score", count_spec()),
  field("segments", schema.array(POINT_SCHEMA, { max_items = LIMITS.MAX_SEGMENTS })),
  field("attributes", SNAKE_ATTRIBUTES_SCHEMA),
  field("stat_pickup_counts", STAT_PICKUP_COUNTS_SCHEMA, true),
  field("buffs", SNAKE_BUFFS_SCHEMA),
  field("held_skill", SKILL_ENUM, true),
  field("leaving", schema.bool()),
})

local PICKUP_SCHEMA = schema.object({
  field("entity_id", entity_id_spec()),
  field("pickup_kind", PICKUP_ENUM),
  field("x_m", coordinate_spec()),
  field("y_m", coordinate_spec()),
  field("pool", PICKUP_POOL_ENUM),
  field("expires_in_ticks", ticks_spec(), true),
  field("cooldown_entity_id", entity_id_spec(), true),
  field("cooldown_ticks", ticks_spec(), true),
})

local function placed_fields(extra)
  local fields = {
    field("entity_id", entity_id_spec()),
    field("kind", PLACED_KIND_ENUM),
    field("owner_id", entity_id_spec()),
    field("color_index", schema.int(LIMITS.MIN_COLOR_INDEX, LIMITS.MAX_COLOR_INDEX)),
    field("x_m", coordinate_spec()),
    field("y_m", coordinate_spec()),
    field("radius_m", distance_spec()),
    field("remaining_ticks", ticks_spec()),
    field("activation_ticks", ticks_spec()),
  }
  for i = 1, #extra do
    fields[#fields + 1] = extra[i]
  end
  return fields
end

local PLACED_SCHEMA = schema.variant("kind", {
  MudSwamp = schema.object(placed_fields({})),
  AutoTurret = schema.object(placed_fields({
    field("cooldown_ticks", ticks_spec()),
  })),
  DisguiseMine = schema.object(placed_fields({
    field("disguise_as", DISGUISE_ENUM),
  })),
})

local PROJECTILE_SCHEMA = schema.object({
  field("entity_id", entity_id_spec()),
  field("kind", PROJECTILE_KIND_ENUM),
  field("owner_id", entity_id_spec()),
  field("x_m", coordinate_spec()),
  field("y_m", coordinate_spec()),
  field("target_x_m", coordinate_spec()),
  field("target_y_m", coordinate_spec()),
  field("radius_m", distance_spec()),
  field("remaining_ticks", ticks_spec()),
})

local EFFECT_SCHEMA = schema.variant("kind", {
  FireRing = schema.object({
    field("entity_id", entity_id_spec()),
    field("kind", EFFECT_KIND_ENUM),
    field("owner_id", entity_id_spec()),
    field("x_m", coordinate_spec()),
    field("y_m", coordinate_spec()),
    field("radius_m", distance_spec()),
    field("remaining_ticks", ticks_spec()),
  }),
  ScalpelSlash = schema.object({
    field("entity_id", entity_id_spec()),
    field("kind", EFFECT_KIND_ENUM),
    field("owner_id", entity_id_spec()),
    field("x_m", coordinate_spec()),
    field("y_m", coordinate_spec()),
    field("heading_rad", schema.angle()),
    field("length_m", distance_spec()),
    field("width_m", distance_spec()),
    field("remaining_ticks", ticks_spec()),
  }),
})

local REVIVE_WAITING_SCHEMA = schema.object({
  field("entity_id", entity_id_spec()),
  field("account_id", account_id_spec(), true),
  field("remaining_ticks", ticks_spec()),
  field("total_ticks", ticks_spec()),
  field("session_revive_count", count_spec()),
  field("death_x_m", coordinate_spec()),
  field("death_y_m", coordinate_spec()),
})

local UPGRADES_STATE_SCHEMA = schema.object({
  field("SNAKE_BODY", level_spec()),
  field("SPEED", level_spec()),
  field("SIZE", level_spec()),
  field("MAGNET", level_spec()),
  field("REVIVE_TIME_CARD", level_spec()),
})

local UPGRADE_SHOP_ITEM_SCHEMA = schema.object({
  field("level", level_spec()),
  field("max_level", max_level_spec()),
  field("price_gold_beans", count_spec()),
  field("at_max_level", schema.bool()),
  field("unavailable", schema.bool(), true),
})

local UPGRADE_SHOP_SCHEMA = schema.object({
  field("SNAKE_BODY", UPGRADE_SHOP_ITEM_SCHEMA),
  field("SPEED", UPGRADE_SHOP_ITEM_SCHEMA),
  field("SIZE", UPGRADE_SHOP_ITEM_SCHEMA),
  field("MAGNET", UPGRADE_SHOP_ITEM_SCHEMA),
  field("REVIVE_TIME_CARD", UPGRADE_SHOP_ITEM_SCHEMA),
})

local LOCAL_REVIVE_SCHEMA = schema.object({
  field("remaining_ticks", ticks_spec()),
  field("total_ticks", ticks_spec()),
  field("available_modes", schema.array(REVIVE_MODE_ENUM, { max_items = 3 })),
})

local LOCAL_PLAYER_SCHEMA = schema.object({
  field("entity_id", entity_id_spec()),
  field("account_id", account_id_spec()),
  field("gold_beans", count_spec()),
  field("paradise_coins", count_spec()),
  field("lifetime_revive_count", count_spec()),
  field("session_revive_count", count_spec()),
  field("upgrades", UPGRADES_STATE_SCHEMA),
  field("shop", UPGRADE_SHOP_SCHEMA, true),
  field("revive", LOCAL_REVIVE_SCHEMA, true),
})

local SNAPSHOT_SCHEMA = schema.object({
  field("tick", ticks_spec()),
  field("snakes", schema.array(SNAKE_SCHEMA, { max_items = LIMITS.MAX_SNAKES })),
  field("pickups", schema.array(PICKUP_SCHEMA, { max_items = LIMITS.MAX_PICKUPS })),
  field("placed", schema.array(PLACED_SCHEMA, { max_items = LIMITS.MAX_PLACED })),
  field("projectiles", schema.array(PROJECTILE_SCHEMA, { max_items = LIMITS.MAX_PROJECTILES })),
  field("effects", schema.array(EFFECT_SCHEMA, { max_items = LIMITS.MAX_EFFECTS })),
  field("revive_waiting", schema.array(REVIVE_WAITING_SCHEMA, { max_items = LIMITS.MAX_REVIVE_WAITING })),
  field("local_player", LOCAL_PLAYER_SCHEMA, true),
})

local function event_fields(extra)
  local fields = {
    field("event_type", EVENT_TYPE_ENUM),
    field("tick", ticks_spec()),
  }
  for i = 1, #extra do
    fields[#fields + 1] = extra[i]
  end
  return fields
end

local EVENT_SCHEMA = schema.variant("event_type", {
  spawn = schema.object(event_fields({
    field("entity_id", entity_id_spec()),
    field("kind", ENTITY_KIND_ENUM),
    field("account_id", account_id_spec(), true),
    field("color_index", schema.int(LIMITS.MIN_COLOR_INDEX, LIMITS.MAX_COLOR_INDEX)),
    field("x_m", coordinate_spec()),
    field("y_m", coordinate_spec()),
    field("heading_rad", schema.angle()),
    field("protection_ticks", ticks_spec()),
  })),
  pickup = schema.object(event_fields({
    field("entity_id", entity_id_spec()),
    field("pickup_id", entity_id_spec()),
    field("pickup_kind", PICKUP_ENUM),
    field("x_m", coordinate_spec()),
    field("y_m", coordinate_spec()),
    field("score_delta", count_spec()),
    field("stat_pickup_count", count_spec(), true),
  })),
  skill_cast = schema.object(event_fields({
    field("entity_id", entity_id_spec()),
    field("skill", SKILL_ENUM),
    field("x_m", coordinate_spec()),
    field("y_m", coordinate_spec()),
    field("heading_rad", schema.angle()),
    field("target_x_m", coordinate_spec(), true),
    field("target_y_m", coordinate_spec(), true),
    field("radius_m", distance_spec(), true),
    field("duration_ticks", ticks_spec(), true),
    field("length_m", distance_spec(), true),
    field("width_m", distance_spec(), true),
  })),
  skill_hit = schema.object(event_fields({
    field("entity_id", entity_id_spec()),
    field("victim_id", entity_id_spec()),
    field("skill", SKILL_ENUM),
    field("x_m", coordinate_spec()),
    field("y_m", coordinate_spec()),
    field("score_delta", schema.int(-LIMITS.MAX_SCORE, LIMITS.MAX_SCORE)),
  })),
  skill_expire = schema.object(event_fields({
    field("entity_id", entity_id_spec()),
    field("skill", SKILL_ENUM),
    field("x_m", coordinate_spec()),
    field("y_m", coordinate_spec()),
  })),
  death = schema.object(event_fields({
    field("entity_id", entity_id_spec()),
    field("cause", DEATH_CAUSE_ENUM),
    field("killer_id", entity_id_spec(), true),
    field("x_m", coordinate_spec()),
    field("y_m", coordinate_spec()),
  })),
  kill = schema.object(event_fields({
    field("killer_id", entity_id_spec()),
    field("victim_id", entity_id_spec()),
    field("cause", DEATH_CAUSE_ENUM),
  })),
  drop = schema.object(event_fields({
    field("pickup_id", entity_id_spec()),
    field("pickup_kind", PICKUP_ENUM),
    field("x_m", coordinate_spec()),
    field("y_m", coordinate_spec()),
    field("source_entity_id", entity_id_spec(), true),
  })),
  revive = schema.object(event_fields({
    field("entity_id", entity_id_spec()),
    field("account_id", account_id_spec()),
    field("mode", REVIVE_MODE_ENUM),
    field("x_m", coordinate_spec()),
    field("y_m", coordinate_spec()),
    field("heading_rad", schema.angle()),
    field("protection_ticks", ticks_spec()),
    field("score", count_spec()),
    field("session_revive_count", count_spec()),
    field("lifetime_revive_count", count_spec()),
  })),
  purchase_result = schema.object(event_fields({
    field("entity_id", entity_id_spec()),
    field("account_id", account_id_spec()),
    field("request_id", request_id_spec()),
    field("product", UPGRADE_ENUM),
    field("ok", schema.bool()),
    field("reason", REJECTION_REASON_ENUM, true),
    field("level", level_spec()),
    field("max_level", max_level_spec()),
  })),
  leaderboard_delta = schema.object(event_fields({
    field("board", LEADERBOARD_BOARD_ENUM),
    field("account_id", account_id_spec()),
    field("delta", schema.int(1, LIMITS.MAX_SCORE)),
  })),
  gm_inject = schema.object(event_fields({
    field("action", schema.string(1, LIMITS.MAX_GM_ACTION_BYTES, "^[A-Za-z0-9_%.-]+$")),
    field("entity_id", entity_id_spec(), true),
    field("x_m", coordinate_spec(), true),
    field("y_m", coordinate_spec(), true),
    field("value", schema.number(-LIMITS.MAX_GM_VALUE_ABS, LIMITS.MAX_GM_VALUE_ABS), true),
    field("text", schema.string(1, LIMITS.MAX_STRING_BYTES), true),
  })),
})

local EVENT_MESSAGE_SCHEMA = schema.object({
  field("events", schema.array(EVENT_SCHEMA, {
    min_items = 1,
    max_items = LIMITS.MAX_EVENTS,
  })),
})

local REVIVE_COUNTDOWN_SCHEMA = schema.object({
  field("entity_id", entity_id_spec()),
  field("account_id", account_id_spec(), true),
  field("remaining_ticks", ticks_spec()),
  field("total_ticks", ticks_spec()),
  field("session_revive_count", count_spec()),
  field("available_modes", schema.array(REVIVE_MODE_ENUM, { max_items = 3 })),
  field("death_x_m", coordinate_spec()),
  field("death_y_m", coordinate_spec()),
})

local REVIVE_RESULT_SCHEMA = schema.object({
  field("request_id", request_id_spec()),
  field("entity_id", entity_id_spec()),
  field("account_id", account_id_spec(), true),
  field("mode", REVIVE_MODE_ENUM),
  field("ok", schema.bool()),
  field("reason", REJECTION_REASON_ENUM, true),
})

local PURCHASE_RESULT_SCHEMA = schema.object({
  field("request_id", request_id_spec()),
  field("entity_id", entity_id_spec()),
  field("account_id", account_id_spec(), true),
  field("product", UPGRADE_ENUM),
  field("ok", schema.bool()),
  field("reason", REJECTION_REASON_ENUM, true),
  field("level", level_spec()),
  field("max_level", max_level_spec()),
  field("cost", count_spec()),
  field("currency", CURRENCY_ENUM),
  field("balance", count_spec()),
  field("revive_remaining_ticks", ticks_spec(), true),
})

local LEADERBOARD_ENTRY_SCHEMA = schema.object({
  field("rank", schema.int(1, LIMITS.MAX_RANK)),
  field("account_id", account_id_spec()),
  field("value", count_spec()),
  field("display_name", schema.string(1, LIMITS.MAX_DISPLAY_NAME_BYTES), true),
})

local LEADERBOARD_SCHEMA = schema.object({
  field("board", LEADERBOARD_BOARD_ENUM),
  field("data_version", count_spec()),
  field("entries", schema.array(LEADERBOARD_ENTRY_SCHEMA, {
    max_items = LIMITS.MAX_LEADERBOARD_ENTRIES,
  })),
})

local MESSAGE_DEFINITIONS = {
  [MESSAGE_TYPES.ENTER_ROOM] = {
    channel = constants.CHANNELS.COMMAND,
    schema = ENTER_ROOM_SCHEMA,
    requires_request_id = true,
  },
  [MESSAGE_TYPES.SELECT_COLOR] = {
    channel = constants.CHANNELS.COMMAND,
    schema = SELECT_COLOR_SCHEMA,
    requires_request_id = true,
  },
  [MESSAGE_TYPES.DIRECTION_INPUT] = {
    channel = constants.CHANNELS.COMMAND,
    schema = DIRECTION_INPUT_SCHEMA,
    requires_request_id = false,
  },
  [MESSAGE_TYPES.CAST_SKILL] = {
    channel = constants.CHANNELS.COMMAND,
    schema = CAST_SKILL_SCHEMA,
    requires_request_id = true,
  },
  [MESSAGE_TYPES.CHOOSE_REVIVE] = {
    channel = constants.CHANNELS.COMMAND,
    schema = CHOOSE_REVIVE_SCHEMA,
    requires_request_id = true,
  },
  [MESSAGE_TYPES.PURCHASE_REQUEST] = {
    channel = constants.CHANNELS.COMMAND,
    schema = PURCHASE_REQUEST_SCHEMA,
    requires_request_id = true,
  },
  [MESSAGE_TYPES.GM_COMMAND] = {
    channel = constants.CHANNELS.COMMAND,
    schema = GM_COMMAND_SCHEMA,
    requires_request_id = true,
  },
  [MESSAGE_TYPES.SNAPSHOT] = {
    channel = constants.CHANNELS.SNAPSHOT,
    schema = SNAPSHOT_SCHEMA,
    requires_request_id = false,
  },
  [MESSAGE_TYPES.EVENT] = {
    channel = constants.CHANNELS.EVENT,
    schema = EVENT_MESSAGE_SCHEMA,
    requires_request_id = false,
  },
  [MESSAGE_TYPES.REVIVE_COUNTDOWN] = {
    channel = constants.CHANNELS.REVIVE,
    schema = REVIVE_COUNTDOWN_SCHEMA,
    requires_request_id = false,
  },
  [MESSAGE_TYPES.REVIVE_RESULT] = {
    channel = constants.CHANNELS.REVIVE,
    schema = REVIVE_RESULT_SCHEMA,
    requires_request_id = false,
  },
  [MESSAGE_TYPES.PURCHASE_RESULT] = {
    channel = constants.CHANNELS.SHOP,
    schema = PURCHASE_RESULT_SCHEMA,
    requires_request_id = false,
  },
  [MESSAGE_TYPES.LEADERBOARD] = {
    channel = constants.CHANNELS.LEADERBOARD,
    schema = LEADERBOARD_SCHEMA,
    requires_request_id = false,
  },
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
  MESSAGE_TYPES = MESSAGE_TYPES,
  MESSAGE_DEFINITIONS = MESSAGE_DEFINITIONS,
  SKILLS = SKILLS,
  PICKUP_KINDS = PICKUP_KINDS,
  PICKUP_POOLS = PICKUP_POOLS,
  REVIVE_MODES = REVIVE_MODES,
  UPGRADES = UPGRADES,
  CURRENCIES = CURRENCIES,
  LEADERBOARD_BOARDS = LEADERBOARD_BOARDS,
  PLATFORM_LEADERBOARD_BOARDS = PLATFORM_LEADERBOARD_BOARDS,
  ENTITY_KINDS = ENTITY_KINDS,
  DEATH_CAUSES = DEATH_CAUSES,
  REJECTION_REASONS = REJECTION_REASONS,
  EVENT_TYPES = EVENT_TYPES,
  PLACED_KINDS = PLACED_KINDS,
  PROJECTILE_KINDS = PROJECTILE_KINDS,
  EFFECT_KINDS = EFFECT_KINDS,
  RATE_LIMITS = RATE_LIMITS,
}
