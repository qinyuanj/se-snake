-- 服务端纯核心门面，后续玩法规则不得在此引入引擎依赖。
local Simulation = require("server.arena.simulation")
local Events = require("server.arena.events")
local Phases = require("server.arena.phases")
local Spawn = require("server.arena.spawn")
local Absorption = require("server.arena.absorption")
local Attributes = require("server.arena.attributes")
local Collision = require("server.arena.collision")
local Skills = require("server.arena.skills")
local Npc = require("server.arena.npc")
local NpcAi = require("server.arena.npc_ai")
local DropPool = require("server.arena.drop_pool")

return {
  Simulation = Simulation,
  Events = {
    build = Events.build,
  },
  PHASES = Phases,
  Spawn = {
    choose_safe_point = Spawn.choose_safe_point,
    is_invulnerable = Spawn.is_invulnerable,
  },
  Absorption = {
    advance_absorbed_pickup = Absorption.advance_absorbed_pickup,
    attraction_speed_mps = Absorption.attraction_speed_mps,
    can_absorb = Absorption.can_absorb,
    effective_radius_m = Absorption.effective_radius_m,
    is_in_forward_semicircle = Absorption.is_in_forward_semicircle,
  },
  Attributes = {
    speed_tier = Attributes.speed_tier,
    size_tier = Attributes.size_tier,
    magnet_tier = Attributes.magnet_tier,
    speed_mps = Attributes.speed_mps,
    diameter_m = Attributes.diameter_m,
    head_collision_radius_m = Attributes.head_collision_radius_m,
    segment_collision_radius_m = Attributes.segment_collision_radius_m,
    follow_spacing_m = Attributes.follow_spacing_m,
    magnet_radius_m = Attributes.magnet_radius_m,
  },
  Collision = {
    effective_radius_m = Collision.effective_radius_m,
    head_on_body_contact = Collision.head_on_body_contact,
    head_on_head_contact = Collision.head_on_head_contact,
    is_invulnerable = Collision.is_invulnerable,
    is_wall_contact = Collision.is_wall_contact,
    is_wall_lethal = Collision.is_wall_lethal,
  },
  Skills = {
    can_cast = Skills.can_cast,
    clear_placed_on_leave = Skills.clear_placed_on_leave,
    duration_ticks = Skills.duration_ticks,
    is_skill = Skills.is_skill,
  },
  NPC = {
    target_count = Npc.target_count,
    AI = {
      decision_interval_ticks = NpcAi.decision_interval_ticks,
      is_near_boundary = NpcAi.is_near_boundary,
      visible_pickup_kind = NpcAi.visible_pickup_kind,
      is_in_ink_bomb_range = NpcAi.is_in_ink_bomb_range,
      is_in_mud_swamp_range = NpcAi.is_in_mud_swamp_range,
      is_in_fire_ring_range = NpcAi.is_in_fire_ring_range,
      is_in_scalpel_slash = NpcAi.is_in_scalpel_slash,
      resolve_skill_detector = NpcAi.resolve_skill_detector,
      should_cast = NpcAi.should_cast,
    },
  },
  DropPool = {
    food10_drop_count = DropPool.food10_drop_count,
    is_in_cooldown = DropPool.is_in_cooldown,
    lifetime_ticks = DropPool.lifetime_ticks,
    stat_pickup_drop_count = DropPool.stat_pickup_drop_count,
  },
}
