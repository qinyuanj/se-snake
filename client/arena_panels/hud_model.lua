-- HUD 视图模型：只读消费服务端快照或客户端投影，不本地推导得分、节数、属性或倒计时。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local ReadOnly = require("client.arena_panels.read_only")
local HudConfig = require("client.arena_panels.hud_config")

local LIMITS = Protocol.LIMITS
local MAX_TIER = LIMITS.MAX_TIER
local MAX_SEGMENTS = LIMITS.MAX_SEGMENTS
local SCORE_TEXT_PRECOMPUTE_MAX = 1024
local Config = Kernel.Config
local TICK_RATE = Config.TICK_RATE
local MAX_STATUS_DURATION_S = math.max(
  Config.SKILLS.SpeedBoots.DURATION_S,
  Config.SKILLS.Giantize.DURATION_S,
  Config.SKILLS.Vacuum.DURATION_S,
  Config.SKILLS.GoldenBell.DURATION_S,
  Config.SPAWN.PROTECTION_S
)
local MAX_TIME_TENTHS = math.tointeger(MAX_STATUS_DURATION_S * 10) or 0
local MUD_SLOWED_TEXT = "生效中"
local MUD_CLEAR_TEXT = ""

local function build_number_text(max_value)
  local texts = {}
  for value = 0, max_value do
    texts[value] = tostring(value)
  end
  return texts
end

local TIER_TEXT = build_number_text(MAX_TIER)
local SEGMENT_TEXT = build_number_text(MAX_SEGMENTS)
local SCORE_TEXT = build_number_text(SCORE_TEXT_PRECOMPUTE_MAX)
local SCORE_TEXT_CACHE = {}
local TIME_TEXT = {}

for tenth = 0, MAX_TIME_TENTHS do
  TIME_TEXT[tenth] = tostring(math.floor(tenth / 10)) .. "." .. tostring(tenth % 10) .. "s"
end

local EMPTY_ATTRIBUTES = {
  speed_tier = 0,
  size_tier = 0,
  magnet_tier = 0,
}

local EMPTY_BUFFS = {
  speed_boots_ticks = 0,
  giantize_ticks = 0,
  vacuum_ticks = 0,
  golden_bell_ticks = 0,
  protection_ticks = 0,
  mud_slowed = false,
}

---@class ClientHudModel
---@field _backing table
---@field _attribute_backing table
---@field _buff_backings table
---@field _debuff_backings table
---@field _protection_backing table
---@field _view table
---@field _local_account_id string?
local HudModel = {}
HudModel.__index = HudModel

local function score_text(value)
  local text = SCORE_TEXT[value]
  if text ~= nil then
    return text
  end
  text = SCORE_TEXT_CACHE[value]
  if text == nil then
    text = tostring(value)
    SCORE_TEXT_CACHE[value] = text
  end
  return text
end

local function find_local_snake(source, local_account_id)
  if type(source) ~= "table" then
    return nil
  end
  local snakes = source.snakes
  if type(snakes) ~= "table" then
    return nil
  end
  local local_entity_id = source.local_entity_id
  if local_entity_id == nil then
    local local_player = source.local_player
    if type(local_player) == "table" then
      local_entity_id = local_player.entity_id
      if local_account_id == nil then
        local_account_id = local_player.account_id
      end
    end
  end
  if local_entity_id ~= nil then
    for i = 1, #snakes do
      local snake = snakes[i]
      if snake ~= nil and snake.entity_id == local_entity_id then
        return snake
      end
    end
    return nil
  end
  if local_account_id == nil then
    return nil
  end
  for i = 1, #snakes do
    local snake = snakes[i]
    if snake ~= nil and snake.account_id == local_account_id then
      return snake
    end
  end
  return nil
end

local function reset_attributes(backing)
  backing.speed_tier = 0
  backing.size_tier = 0
  backing.magnet_tier = 0
  backing.speed_tier_text = TIER_TEXT[0]
  backing.size_tier_text = TIER_TEXT[0]
  backing.magnet_tier_text = TIER_TEXT[0]
end

local function write_duration_status(backing, ticks)
  local remaining_ticks = ticks or 0
  if remaining_ticks < 0 then
    remaining_ticks = 0
  end
  local tenths = math.ceil(remaining_ticks * 10 / TICK_RATE)
  if tenths < 0 then
    tenths = 0
  elseif tenths > MAX_TIME_TENTHS then
    tenths = MAX_TIME_TENTHS
  end
  backing.active = remaining_ticks > 0
  backing.remaining_ticks = remaining_ticks
  backing.remaining_s = remaining_ticks / TICK_RATE
  backing.text = TIME_TEXT[tenths]
end

local function write_mud_status(backing, active)
  local slowed = active == true
  backing.active = slowed
  backing.remaining_ticks = nil
  backing.remaining_s = nil
  backing.text = slowed and MUD_SLOWED_TEXT or MUD_CLEAR_TEXT
end

---@param options table?
---@return ClientHudModel
function HudModel.new(options)
  local local_account_id = nil
  if type(options) == "table" then
    local_account_id = options.local_account_id
  end
  local attribute_backing = {}
  local buff_backings = {
    speed_boots = {},
    giantize = {},
    vacuum = {},
    golden_bell = {},
  }
  local buff_views = {
    speed_boots = ReadOnly.wrap(buff_backings.speed_boots),
    giantize = ReadOnly.wrap(buff_backings.giantize),
    vacuum = ReadOnly.wrap(buff_backings.vacuum),
    golden_bell = ReadOnly.wrap(buff_backings.golden_bell),
  }
  local debuff_backings = {
    mud_swamp = {},
  }
  local debuff_views = {
    mud_swamp = ReadOnly.wrap(debuff_backings.mud_swamp),
  }
  local protection_backing = {}
  local backing = {
    has_snake = false,
    score = 0,
    score_text = SCORE_TEXT[0],
    segment_count = 0,
    segment_count_text = SEGMENT_TEXT[0],
    held_skill = nil,
    held_skill_name = nil,
    held_skill_icon = nil,
    buffs = ReadOnly.wrap(buff_views),
    debuffs = ReadOnly.wrap(debuff_views),
    protection = ReadOnly.wrap(protection_backing),
  }
  backing.attributes = ReadOnly.wrap(attribute_backing)
  reset_attributes(attribute_backing)
  write_duration_status(buff_backings.speed_boots, 0)
  write_duration_status(buff_backings.giantize, 0)
  write_duration_status(buff_backings.vacuum, 0)
  write_duration_status(buff_backings.golden_bell, 0)
  write_duration_status(protection_backing, 0)
  write_mud_status(debuff_backings.mud_swamp, false)
  return setmetatable({
    _backing = backing,
    _attribute_backing = attribute_backing,
    _buff_backings = buff_backings,
    _debuff_backings = debuff_backings,
    _protection_backing = protection_backing,
    _view = ReadOnly.wrap(backing),
    _local_account_id = local_account_id,
  }, HudModel)
end

---@param source table?
---@return table
function HudModel:update(source)
  local backing = self._backing
  local attribute_backing = self._attribute_backing
  local buff_backings = self._buff_backings
  local debuff_backings = self._debuff_backings
  local protection_backing = self._protection_backing
  local snake = find_local_snake(source, self._local_account_id)
  if snake == nil then
    backing.has_snake = false
    backing.score = 0
    backing.score_text = SCORE_TEXT[0]
    backing.segment_count = 0
    backing.segment_count_text = SEGMENT_TEXT[0]
    backing.held_skill = nil
    backing.held_skill_name = nil
    backing.held_skill_icon = nil
    reset_attributes(attribute_backing)
    write_duration_status(buff_backings.speed_boots, 0)
    write_duration_status(buff_backings.giantize, 0)
    write_duration_status(buff_backings.vacuum, 0)
    write_duration_status(buff_backings.golden_bell, 0)
    write_duration_status(protection_backing, 0)
    write_mud_status(debuff_backings.mud_swamp, false)
    return self._view
  end

  local score = snake.score or 0
  local segments = snake.segments
  local segment_count = type(segments) == "table" and #segments or 0
  backing.has_snake = true
  backing.score = score
  backing.score_text = score_text(score)
  backing.segment_count = segment_count
  backing.segment_count_text = SEGMENT_TEXT[segment_count] or tostring(segment_count)

  local attributes = snake.attributes or EMPTY_ATTRIBUTES
  attribute_backing.speed_tier = attributes.speed_tier or 0
  attribute_backing.size_tier = attributes.size_tier or 0
  attribute_backing.magnet_tier = attributes.magnet_tier or 0
  attribute_backing.speed_tier_text = TIER_TEXT[attribute_backing.speed_tier] or tostring(attribute_backing.speed_tier)
  attribute_backing.size_tier_text = TIER_TEXT[attribute_backing.size_tier] or tostring(attribute_backing.size_tier)
  attribute_backing.magnet_tier_text = TIER_TEXT[attribute_backing.magnet_tier] or tostring(attribute_backing.magnet_tier)

  local held_skill = snake.held_skill
  backing.held_skill = held_skill
  if held_skill ~= nil then
    backing.held_skill_name = HudConfig.SKILL_NAMES[held_skill] or held_skill
    backing.held_skill_icon = HudConfig.SKILL_ICONS[held_skill]
  else
    backing.held_skill_name = nil
    backing.held_skill_icon = nil
  end
  local buffs = snake.buffs or EMPTY_BUFFS
  write_duration_status(buff_backings.speed_boots, buffs.speed_boots_ticks)
  write_duration_status(buff_backings.giantize, buffs.giantize_ticks)
  write_duration_status(buff_backings.vacuum, buffs.vacuum_ticks)
  write_duration_status(buff_backings.golden_bell, buffs.golden_bell_ticks)
  write_duration_status(protection_backing, buffs.protection_ticks)
  write_mud_status(debuff_backings.mud_swamp, buffs.mud_slowed)
  return self._view
end

---@return table
function HudModel:view()
  return self._view
end

return HudModel
