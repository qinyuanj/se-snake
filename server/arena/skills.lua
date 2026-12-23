-- 技能持有与释放规则：技能标识、时长与数值统一来自 Config/Protocol。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Events = require("server.arena.events")
local MudSwamp = require("server.arena.mud_swamp")
local AreaSkills = require("server.arena.area_skills")
local Placed = require("server.arena.placed")
local AutoTurret = require("server.arena.auto_turret")
local Scalpel = require("server.arena.scalpel")
local DisguiseMine = require("server.arena.disguise_mine")

local Config = Kernel.Config
local BUFF_FIELDS = {
  [Protocol.SKILLS.GOLDEN_BELL] = "golden_bell_ticks",
  [Protocol.SKILLS.SPEED_BOOTS] = "speed_boots_ticks",
  [Protocol.SKILLS.GIANTIZE] = "giantize_ticks",
  [Protocol.SKILLS.VACUUM] = "vacuum_ticks",
}
local BUFF_TICK_FIELDS = {
  "golden_bell_ticks",
  "speed_boots_ticks",
  "giantize_ticks",
  "vacuum_ticks",
}
local BUFF_START_FIELDS = {
  [BUFF_FIELDS[Protocol.SKILLS.GOLDEN_BELL]] = "golden_bell_start_tick",
  [BUFF_FIELDS[Protocol.SKILLS.SPEED_BOOTS]] = "speed_boots_start_tick",
  [BUFF_FIELDS[Protocol.SKILLS.GIANTIZE]] = "giantize_start_tick",
  [BUFF_FIELDS[Protocol.SKILLS.VACUUM]] = "vacuum_start_tick",
}
local BUFF_EXPIRES_FIELDS = {
  [BUFF_FIELDS[Protocol.SKILLS.GOLDEN_BELL]] = "golden_bell_expires_tick",
  [BUFF_FIELDS[Protocol.SKILLS.SPEED_BOOTS]] = "speed_boots_expires_tick",
  [BUFF_FIELDS[Protocol.SKILLS.GIANTIZE]] = "giantize_expires_tick",
  [BUFF_FIELDS[Protocol.SKILLS.VACUUM]] = "vacuum_expires_tick",
}
local AREA_SKILLS = {
  [Protocol.SKILLS.INK_BOMB] = true,
  [Protocol.SKILLS.FIRE_RING] = true,
}

local Skills = {}

---@param skill any
---@return boolean
function Skills.is_skill(skill)
  return type(skill) == "string" and Config.SKILLS[skill] ~= nil
end

---@param snake table
---@param skill string
---@return boolean
function Skills.pickup(snake, skill)
  if snake == nil or not Skills.is_skill(skill) then
    return false
  end
  snake.held_skill = skill
  return true
end

---@param skill string
---@return integer?
function Skills.duration_ticks(skill)
  local skill_config = Config.SKILLS[skill]
  if skill_config == nil or skill_config.DURATION_S == nil then
    return nil
  end
  local ticks = math.tointeger(skill_config.DURATION_S * Config.TICK_RATE)
  if ticks == nil or ticks < 1 then
    return nil
  end
  return ticks
end

---@param snake table?
---@param skill string
---@return boolean
function Skills.can_cast(snake, skill)
  if snake == nil
    or snake.in_use == false
    or snake.leaving
    or snake.pending_death_cause ~= nil
  then
    return false
  end
  if snake.held_skill == nil or snake.held_skill ~= skill then
    return false
  end
  return BUFF_FIELDS[skill] ~= nil
    or skill == Protocol.SKILLS.MUD_SWAMP
    or skill == Protocol.SKILLS.AUTO_TURRET
    or skill == Protocol.SKILLS.SCALPEL
    or skill == Protocol.SKILLS.DISGUISE_MINE
    or AREA_SKILLS[skill] == true
end

---@param state SimulationState
---@param snake table
---@param skill string
---@param events SnakeEventQueue?
---@param first_active_tick integer? 首个能观测到技能/放置物效果的玩法拍；缺省为当前拍
---@return boolean
function Skills.cast(state, snake, skill, events, first_active_tick)
  if not Skills.can_cast(snake, skill) then
    return false
  end
  local active_from_tick = first_active_tick or state.tick
  if skill == Protocol.SKILLS.MUD_SWAMP then
    return MudSwamp.cast(state, snake, events)
  end
  if skill == Protocol.SKILLS.AUTO_TURRET then
    return AutoTurret.cast(state, snake, events, active_from_tick)
  end
  if skill == Protocol.SKILLS.INK_BOMB then
    return AreaSkills.cast_ink_bomb(state, snake, events)
  end
  if skill == Protocol.SKILLS.FIRE_RING then
    return AreaSkills.cast_fire_ring(state, snake, events)
  end
  if skill == Protocol.SKILLS.SCALPEL then
    return Scalpel.cast(state, snake, events)
  end
  if skill == Protocol.SKILLS.DISGUISE_MINE then
    return DisguiseMine.cast(state, snake, events, active_from_tick)
  end
  local ticks = Skills.duration_ticks(skill)
  if ticks == nil then
    return false
  end
  snake.held_skill = nil
  snake[BUFF_FIELDS[skill]] = ticks
  snake[BUFF_START_FIELDS[BUFF_FIELDS[skill]]] = active_from_tick
  local expires_field = BUFF_EXPIRES_FIELDS[BUFF_FIELDS[skill]]
  if expires_field ~= nil then
    snake[expires_field] = active_from_tick + ticks
  end
  if events ~= nil then
    local event = Events.push(events, Protocol.EVENT_TYPES.SKILL_CAST, state.tick)
    if event ~= nil then
      event.entity_id = snake.entity_id
      event.skill = skill
      event.x_m = snake.x_m
      event.y_m = snake.y_m
      event.heading_rad = snake.heading_rad
      event.duration_ticks = ticks
    end
  end
  return true
end

---@param state SimulationState
---@param tick integer?
function Skills.advance_buffs(state, tick)
  local snakes = state.snakes
  for i = 1, state.snake_capacity do
    local snake = snakes[i]
    if snake ~= nil and snake.in_use then
      for field_index = 1, #BUFF_TICK_FIELDS do
        local field = BUFF_TICK_FIELDS[field_index]
        local ticks = snake[field]
        local start_field = BUFF_START_FIELDS[field]
        if ticks ~= nil
          and ticks > 0
          and (tick == nil or tick > (snake[start_field] or 0))
        then
          if ticks > 1 then
            snake[field] = ticks - 1
          else
            snake[field] = 0
            snake[start_field] = 0
            local expires_field = BUFF_EXPIRES_FIELDS[field]
            if expires_field ~= nil then
              snake[expires_field] = 0
            end
          end
        end
      end
    end
  end
end

-- 离房清理：按所有者实体与账号匹配移除放置物，保留其他实体。
---@param state SimulationState
---@param owner_id integer?
---@param owner_account_id string?
---@return integer
function Skills.clear_placed_on_leave(state, owner_id, owner_account_id)
  return Placed.clear_by_owner(state, owner_id, owner_account_id)
end

return Skills
