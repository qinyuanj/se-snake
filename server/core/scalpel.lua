-- 手术刀：瞬发前方矩形斩击，命中蛇头直接击杀，仅命中蛇身自最靠前节起斩断并爆出 Food10。
local Kernel = require("common.kernel.api")
local Protocol = require("common.protocol.api").Protocol
local Events = require("server.core.events")
local Collision = require("server.core.collision")
local DropPool = require("server.core.drop_pool")

local Config = Kernel.Config
local Formulas = Kernel.Formulas
local MAX_SEGMENTS = Protocol.LIMITS.MAX_SEGMENTS
local SKILL_CONFIG = Config.SKILLS.Scalpel
local LENGTH_M = SKILL_CONFIG.LENGTH_M
local WIDTH_M = SKILL_CONFIG.WIDTH_M
local HALF_WIDTH_M = SKILL_CONFIG.HALF_WIDTH_M
local SLASH_EFFECT_TICKS = assert(math.tointeger(
  SKILL_CONFIG.SLASH_EFFECT_DURATION_S * Config.TICK_RATE
))

local Scalpel = {}

local function is_point_in_slash(origin_x_m, origin_y_m, dir_x_m, dir_y_m, target_x_m, target_y_m)
  local dx_m = target_x_m - origin_x_m
  local dy_m = target_y_m - origin_y_m
  local forward_m = dx_m * dir_x_m + dy_m * dir_y_m
  if forward_m < 0 or forward_m > LENGTH_M then
    return false
  end
  local lateral_m = dy_m * dir_x_m - dx_m * dir_y_m
  return math.abs(lateral_m) <= HALF_WIDTH_M
end

local function find_first_cut_segment(victim, origin_x_m, origin_y_m, dir_x_m, dir_y_m)
  local segment_count = math.tointeger(victim.segment_count) or 0
  local segment_x_m = victim.segment_x_m
  local segment_y_m = victim.segment_y_m
  if segment_x_m == nil or segment_y_m == nil then
    return nil
  end
  for i = 1, segment_count do
    local x_m = segment_x_m[i]
    local y_m = segment_y_m[i]
    if x_m ~= nil
      and y_m ~= nil
      and is_point_in_slash(origin_x_m, origin_y_m, dir_x_m, dir_y_m, x_m, y_m)
    then
      return i, x_m, y_m
    end
  end
  return nil
end

local function cut_body(state, events, caster, victim, first_index, hit_x_m, hit_y_m)
  local total_segments = math.tointeger(victim.segment_count) or 0
  local cut_count = total_segments - first_index + 1
  local score_delta = -cut_count * Config.SCORE.PER_SEGMENT
  if events ~= nil then
    local hit = Events.push(events, Protocol.EVENT_TYPES.SKILL_HIT, state.tick)
    if hit ~= nil then
      hit.entity_id = caster.entity_id
      hit.victim_id = victim.entity_id
      hit.skill = Protocol.SKILLS.SCALPEL
      hit.x_m = hit_x_m
      hit.y_m = hit_y_m
      hit.score_delta = score_delta
    end
  end
  local segment_x_m = victim.segment_x_m
  local segment_y_m = victim.segment_y_m
  for i = first_index, total_segments do
    local x_m = victim.x_m
    local y_m = victim.y_m
    if segment_x_m ~= nil and segment_y_m ~= nil then
      x_m = segment_x_m[i] or x_m
      y_m = segment_y_m[i] or y_m
    end
    DropPool.spawn_food10(state, events, x_m, y_m, victim.entity_id, 0, 0)
  end
  victim.score = victim.score + score_delta
  local remaining_segments = math.tointeger(Formulas.segmentsFromScore(victim.score)) or 0
  if remaining_segments < 0 then
    remaining_segments = 0
  elseif remaining_segments > MAX_SEGMENTS then
    remaining_segments = MAX_SEGMENTS
  end
  victim.segment_count = remaining_segments
end

---@param state SimulationState
---@param snake table
---@param events SnakeEventQueue?
---@return boolean
function Scalpel.cast(state, snake, events)
  if state == nil or snake == nil or state.effects == nil then
    return false
  end
  local slot = state.effects:allocate(state)
  if slot == nil then
    return false
  end
  slot.kind = Protocol.EFFECT_KINDS.SCALPEL_SLASH
  slot.owner_id = snake.entity_id
  slot.x_m = snake.x_m
  slot.y_m = snake.y_m
  slot.heading_rad = snake.heading_rad
  slot.length_m = LENGTH_M
  slot.width_m = WIDTH_M
  slot.remaining_ticks = SLASH_EFFECT_TICKS
  snake.held_skill = nil
  if events ~= nil then
    local event = Events.push(events, Protocol.EVENT_TYPES.SKILL_CAST, state.tick)
    if event ~= nil then
      event.entity_id = snake.entity_id
      event.skill = Protocol.SKILLS.SCALPEL
      event.x_m = snake.x_m
      event.y_m = snake.y_m
      event.heading_rad = snake.heading_rad
      event.length_m = LENGTH_M
      event.width_m = WIDTH_M
      event.duration_ticks = SLASH_EFFECT_TICKS
    end
  end
  local origin_x_m = snake.x_m
  local origin_y_m = snake.y_m
  local dir_x_m = math.cos(snake.heading_rad)
  local dir_y_m = math.sin(snake.heading_rad)
  local has_death = false
  for i = 1, state.snake_capacity do
    local victim = state.snakes[i]
    if victim ~= nil
      and victim.in_use
      and not victim.leaving
      and victim.entity_id ~= snake.entity_id
      and victim.pending_death_cause == nil
      and not Collision.is_invulnerable(victim)
    then
      if is_point_in_slash(origin_x_m, origin_y_m, dir_x_m, dir_y_m, victim.x_m, victim.y_m) then
        Collision.mark_death_by(
          victim,
          Protocol.DEATH_CAUSES.SCALPEL,
          snake.entity_id,
          snake.kind,
          snake.account_id
        )
        has_death = true
      else
        local first_index, hit_x_m, hit_y_m = find_first_cut_segment(
          victim,
          origin_x_m,
          origin_y_m,
          dir_x_m,
          dir_y_m
        )
        if first_index ~= nil then
          cut_body(state, events, snake, victim, first_index, hit_x_m, hit_y_m)
          if not Formulas.isAliveAtScore(victim.score) then
            Collision.mark_death_by(
              victim,
              Protocol.DEATH_CAUSES.SCALPEL,
              snake.entity_id,
              snake.kind,
              snake.account_id
            )
            has_death = true
          end
        end
      end
    end
  end
  if has_death then
    Collision.settle_deaths(state, events)
  end
  return true
end

return Scalpel
