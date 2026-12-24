-- 核心跨端与 3D 渲染宿主链路单轮 Studio 深检：选色染色、DevGM 联动、10 技能释放与阵亡裁剪稳态。
---@type any
local RunService = game:GetService("RunService")
if RunService == nil or not RunService:IsStudio() then return end

---@type any
local TestApi = require("client.test.ui.api")
---@type any
local TF = TestApi.framework()
---@type any
local PH = require("client.test.ui.playtest_helpers")
---@type any
local Kernel = require("common.arena_rules.api")
---@type any
local Protocol = require("common.arena_messages.api").Protocol
---@type any
local UiKit = require("client.arena_panels.api")
---@type any
local ArenaViewApi = require("client.arena_view.api")
---@type any
local Bootstrap = require("client.gate.api").Bootstrap

local VisualConfig = ArenaViewApi.Config
local Config = Kernel.Config
local TICK_RATE = Config.TICK_RATE
---@type any
local timer_service = game:GetService("TimerService")
---@type any
local world_service = game:GetService("World")

local COLOR_INDEX = 3
local HEAD_MESH_ID = VisualConfig.MODELS.SnakeHead
local PLACEHOLDER_SKIN = "official://skin/0"
-- 安全兜底定时器须小于编排器默认 120 秒超时，确保异常卡步时仍能先打结束标记。
local SAFETY_TIMEOUT_S = 100
local SKILL_CLEAR_WINDOW_TICKS = 90

-- 固定技能验收顺序：不得改为无序遍历，保证跨运行日志与截图可比对。
local SKILL_ORDER = {
  "InkBomb", "FireRing", "MudSwamp", "AutoTurret", "Scalpel",
  "GoldenBell", "Vacuum", "SpeedBoots", "Giantize", "DisguiseMine",
}

local BUFF_FIELD_BY_SKILL = {
  GoldenBell = "golden_bell_ticks",
  Vacuum = "vacuum_ticks",
  SpeedBoots = "speed_boots_ticks",
  Giantize = "giantize_ticks",
}

local STATUS_NODE_BY_SKILL = {
  GoldenBell = "status_golden_bell_name",
  Vacuum = "status_vacuum_name",
  SpeedBoots = "status_speed_boots_name",
  Giantize = "status_giantize_name",
}

local runner = TF.createRunner("core_live_playtest")

local function safe_field(fn)
  local ok, value = pcall(fn)
  if ok then return value end
  return nil
end

local function list_render_units()
  local units = {}
  local children = safe_field(function() return world_service:GetChildren() end)
  if type(children) ~= "table" then return units end
  for _, child in ipairs(children) do
    local mesh = safe_field(function() return child.RenderMeshId end)
    if type(mesh) == "string" and mesh ~= "" then
      units[#units + 1] = child
    end
  end
  return units
end

local function unit_info(unit, before_ids)
  local ok, info = pcall(function()
    local pos = unit.Position
    local scale = unit.Scale
    local color = unit.ModelColor1
    local unit_id = unit.UnitId
    local key = unit_id ~= nil and tostring(unit_id) or tostring(unit)
    return {
      key = key,
      mesh = unit.RenderMeshId,
      skin = unit.SkinId,
      alpha = unit.ModelAlpha,
      r = color and color.r or nil,
      g = color and color.g or nil,
      b = color and color.b or nil,
      x = pos and pos.x or 0,
      py = pos and pos.y or 0,
      z = pos and pos.z or 0,
      sx = scale and scale.x or 0,
      is_new = before_ids == nil or not before_ids[key],
    }
  end)
  if ok then return info end
  return nil
end

local function snapshot_unit_ids()
  local ids = {}
  for _, unit in ipairs(list_render_units()) do
    local info = unit_info(unit, nil)
    if info ~= nil then ids[info.key] = true end
  end
  return ids
end

local function dist2(x1, z1, x2, z2)
  local dx = x1 - x2
  local dz = z1 - z2
  return dx * dx + dz * dz
end

local function color_near(info, expected, tolerance)
  if info == nil or expected == nil then return false end
  if type(info.r) ~= "number" or type(info.g) ~= "number" or type(info.b) ~= "number" then return false end
  local tol = tolerance or 8
  return math.abs(info.r - expected.r) <= tol
    and math.abs(info.g - expected.g) <= tol
    and math.abs(info.b - expected.b) <= tol
end

local function parse_int(text)
  if type(text) ~= "string" then return nil end
  return tonumber(text:match("^%s*(%d+)%s*$"))
end

local function node_visible(name)
  local node = TF.findNode(name)
  return node ~= nil and node.Visible == true
end

local function hud_mode_visible()
  local gm_drawer = TF.findNode("gm_drawer")
  local gm_closed = gm_drawer == nil or gm_drawer.Visible ~= true
  return node_visible("hud_card_bg") and node_visible("btn_cast_skill") and gm_closed
end

local function skill_button_label()
  local label = TF.findNode("btn_cast_skill_text")
  if label ~= nil and type(label.Text) == "string" then return label.Text end
  local button = TF.findNode("btn_cast_skill")
  if button ~= nil and type(button.Text) == "string" then return button.Text end
  return nil
end

local function free_revive_button_state()
  local button = TF.findNode("revive_mode_" .. tostring(Protocol.REVIVE_MODES.FREE) .. "_button")
  if button == nil then return nil, nil end
  local color = safe_field(function() return button.Color end)
  return button.TouchEnabled == true, color
end

local function expected_overhead_mesh(skill)
  local key = skill
  if skill == "DisguiseMine" then
    key = Config.SKILLS.DisguiseMine.DISGUISE_AS
  end
  local models = VisualConfig.MODELS
  if models[key] ~= nil then return models[key] end
  local app = VisualConfig.APPEARANCE[key]
  if app ~= nil and VisualConfig.SHAPES[app.shape] ~= nil then
    return VisualConfig.SHAPES[app.shape].mesh
  end
  return nil
end

local function find_overhead_near(x_m, y_m, expected_mesh)
  if expected_mesh == nil then return nil end
  local best, best_d = nil, 9
  for _, unit in ipairs(list_render_units()) do
    local info = unit_info(unit, nil)
    if info ~= nil and info.mesh == expected_mesh and info.skin ~= PLACEHOLDER_SKIN then
      local d = dist2(info.x, info.z, x_m, y_m)
      if d < best_d then best, best_d = info, d end
    end
  end
  return best
end

---@type any
local ctx = {
  color_index = COLOR_INDEX,
  samples = {},
  head_info = nil,
}

-- 短瞬态技能回调观测状态：监听器在 SKILL_CAST 事件或 SNAPSHOT 到达当帧立即扫描世界渲染单位。
---@type any
local watch = { active = false, skill = nil, before_ids = {} }

local function reset_watch(skill, local_entity_id, x_m, y_m)
  watch.active = false
  watch.skill = skill
  watch.local_entity_id = local_entity_id
  watch.before_ids = snapshot_unit_ids()
  watch.origin_x = x_m
  watch.origin_y = y_m
  watch.cast_seen = false
  watch.cast_event = nil
  watch.snap = { count_max = 0, owner_ok = false }
  watch.obs = { ids = {}, trail_count = 0, min_skin_zero = nil }
  watch.active = true
end

local function stop_watch()
  watch.active = false
  watch.skill = nil
end

local function matches_skill_world_info(skill, info)
  local origin_dist = dist2(info.x, info.z, watch.origin_x or 0, watch.origin_y or 0)
  if skill == "InkBomb" then
    if info.mesh == "official://mesh/59269" and color_near(info, { r = 255, g = 72, b = 72 }, 12)
      and origin_dist <= 400 then
      return "ink_ring"
    end
    if info.mesh == "official://mesh/54402" and color_near(info, { r = 35, g = 35, b = 48 }, 12)
      and origin_dist <= 900 then
      return "ink_body"
    end
    if info.mesh == "official://mesh/90003" and color_near(info, { r = 255, g = 96, b = 32 }, 14)
      and origin_dist <= 900 then
      return "ink_explosion"
    end
  elseif skill == "FireRing" then
    if info.mesh == "official://mesh/59269" and color_near(info, { r = 255, g = 92, b = 24 }, 12)
      and (info.alpha == nil or info.alpha >= 0.5) and origin_dist <= 900 then
      return "fire_ring"
    end
  elseif skill == "MudSwamp" then
    if (info.mesh == "official://mesh/90003" and color_near(info, { r = 92, g = 64, b = 42 }, 12))
      or (info.mesh == "official://mesh/59269" and color_near(info, { r = 139, g = 94, b = 52 }, 12)) then
      if origin_dist <= 1600 then return "mud_pool" end
    end
  elseif skill == "AutoTurret" then
    if info.mesh == VisualConfig.MODELS.AutoTurret and info.skin ~= PLACEHOLDER_SKIN and origin_dist <= 900 then
      return "turret_unit"
    end
  elseif skill == "Scalpel" then
    if info.mesh == "official://mesh/54402" and color_near(info, { r = 220, g = 244, b = 255 }, 12)
      and (info.alpha == nil or info.alpha >= 0.65) and origin_dist <= 400 then
      return "scalpel_trail"
    end
  elseif skill == "DisguiseMine" then
    local mine_mesh = VisualConfig.MODELS[Config.SKILLS.DisguiseMine.DISGUISE_AS]
    if info.mesh == mine_mesh and info.skin ~= PLACEHOLDER_SKIN and info.is_new and origin_dist <= 900 then
      return "mine_unit"
    end
  end
  return nil
end

local function scan_watch_world()
  if not watch.active or watch.skill == nil then return end
  local counts = {}
  local skin_zero_now = 0
  for _, unit in ipairs(list_render_units()) do
    local info = unit_info(unit, watch.before_ids)
    if info ~= nil then
      if info.skin == PLACEHOLDER_SKIN then skin_zero_now = skin_zero_now + 1 end
      local tag = matches_skill_world_info(watch.skill, info)
      if tag ~= nil then
        counts[tag] = (counts[tag] or 0) + 1
        watch.obs.ids[tag .. ":" .. info.key] = info
        if tag == "turret_unit" then watch.obs.turret_sample = info end
        if tag == "mine_unit" then watch.obs.mine_sample = info end
        if tag == "fire_ring" then watch.obs.fire_sample = info end
        if tag == "ink_ring" then watch.obs.ink_ring_sample = info end
      end
    end
  end
  local trail_count = 0
  for _, unit in ipairs(list_render_units()) do
    local info = unit_info(unit, watch.before_ids)
    if info ~= nil and matches_skill_world_info(watch.skill, info) == "scalpel_trail" then
      trail_count = trail_count + 1
    end
  end
  if trail_count > watch.obs.trail_count then watch.obs.trail_count = trail_count end
  local obs_keys = { "ink_ring", "ink_body", "ink_explosion", "fire_ring", "mud_pool" }
  for _, tag in ipairs(obs_keys) do
    local n = counts[tag] or 0
    watch.obs[tag .. "_max"] = math.max(watch.obs[tag .. "_max"] or 0, n)
  end
  if watch.obs.min_skin_zero == nil or skin_zero_now < watch.obs.min_skin_zero then
    watch.obs.min_skin_zero = skin_zero_now
  end
end

local function absorb_snapshot_lists(list, kind_key, expected_kind, watch_state)
  if type(list) ~= "table" then return end
  local n = 0
  for _, item in ipairs(list) do
    if item[kind_key] == expected_kind
      and (item.owner_id == nil or item.owner_id == watch_state.local_entity_id) then
      n = n + 1
      watch_state.snap.owner_ok = true
      if type(item.radius_m) == "number" then watch_state.snap.radius_m = item.radius_m end
      if type(item.length_m) == "number" then watch_state.snap.length_m = item.length_m end
      if type(item.width_m) == "number" then watch_state.snap.width_m = item.width_m end
      if type(item.disguise_as) == "string" then watch_state.snap.disguise_as = item.disguise_as end
    end
  end
  if n > watch_state.snap.count_max then watch_state.snap.count_max = n end
end

local function on_playtest_message(message)
  if type(message) ~= "table" then return end
  if not watch.active or watch.skill == nil then return end
  local mtype = message.type
  if mtype == Protocol.MESSAGE_TYPES.EVENT and type(message.events) == "table" then
    for _, event in ipairs(message.events) do
      if event.event_type == Protocol.EVENT_TYPES.SKILL_CAST
        and (watch.local_entity_id == nil or event.entity_id == watch.local_entity_id) then
        if event.skill == watch.skill then
          watch.cast_seen = true
          watch.cast_event = event
          if type(event.radius_m) == "number" and watch.snap.radius_m == nil then
            watch.snap.radius_m = event.radius_m
          end
          if type(event.length_m) == "number" and watch.snap.length_m == nil then
            watch.snap.length_m = event.length_m
          end
          if type(event.width_m) == "number" and watch.snap.width_m == nil then
            watch.snap.width_m = event.width_m
          end
        end
      end
    end
    scan_watch_world()
  elseif mtype == Protocol.MESSAGE_TYPES.SNAPSHOT or message.channel == Protocol.CHANNELS.SNAPSHOT then
    local skill = watch.skill
    if skill == "InkBomb" then
      absorb_snapshot_lists(message.projectiles, "kind", Protocol.PROJECTILE_KINDS.INK_BOMB, watch)
    elseif skill == "MudSwamp" then
      absorb_snapshot_lists(message.placed, "kind", Protocol.PLACED_KINDS.MUD_SWAMP, watch)
    elseif skill == "AutoTurret" then
      absorb_snapshot_lists(message.placed, "kind", Protocol.PLACED_KINDS.AUTO_TURRET, watch)
    elseif skill == "DisguiseMine" then
      absorb_snapshot_lists(message.placed, "kind", Protocol.PLACED_KINDS.DISGUISE_MINE, watch)
    elseif skill == "FireRing" then
      absorb_snapshot_lists(message.effects, "kind", Protocol.EFFECT_KINDS.FIRE_RING, watch)
    elseif skill == "Scalpel" then
      absorb_snapshot_lists(message.effects, "kind", Protocol.EFFECT_KINDS.SCALPEL_SLASH, watch)
    end
    scan_watch_world()
  end
end

local listener = Bootstrap.on_message(on_playtest_message)

local function assert_skill_world_effect(r, skill)
  scan_watch_world()
  local obs = watch.obs
  local snap = watch.snap
  local skills_cfg = Config.SKILLS
  local r_assert = function(name, cond, detail) r:assert(skill .. "_" .. name, cond, detail) end
  r_assert("no_placeholder_skin_in_observed_scan", (obs.min_skin_zero or 0) == 0,
    "skin/0 count=" .. tostring(obs.min_skin_zero))
  if skill == "InkBomb" then
    r_assert("cast_event_observed", watch.cast_seen == true)
    local expected_radius = skills_cfg.InkBomb.RADIUS_M
    r_assert("radius_matches_config", snap.radius_m ~= nil and math.abs(snap.radius_m - expected_radius) <= 0.5,
      "radius=" .. tostring(snap.radius_m) .. " expected=" .. tostring(expected_radius))
    r_assert("warning_ring_rendered", (obs.ink_ring_max or 0) >= 1 and obs.ink_ring_sample ~= nil,
      "rings=" .. tostring(obs.ink_ring_max))
    r_assert("projectile_or_explosion_rendered", (obs["ink_body_max"] or 0) + (obs["ink_explosion_max"] or 0) >= 1)
  elseif skill == "FireRing" then
    r_assert("cast_event_observed", watch.cast_seen == true)
    local expected_radius = skills_cfg.FireRing.RADIUS_M
    r_assert("radius_matches_config", snap.radius_m ~= nil and math.abs(snap.radius_m - expected_radius) <= 0.5,
      "radius=" .. tostring(snap.radius_m))
    r_assert("expanding_ring_rendered", (obs.fire_ring_max or 0) >= 1, "rings=" .. tostring(obs.fire_ring_max))
  elseif skill == "MudSwamp" then
    local expected_radius = skills_cfg.MudSwamp.RADIUS_M
    r_assert("placed_radius_matches_config", snap.radius_m ~= nil and math.abs(snap.radius_m - expected_radius) <= 0.5,
      "radius=" .. tostring(snap.radius_m))
    r_assert("swamp_world_rendered", (obs.mud_pool_max or 0) >= 1, "pools=" .. tostring(obs.mud_pool_max))
  elseif skill == "AutoTurret" then
    local turret = obs.turret_sample
    local palette_color = VisualConfig.PALETTE[ctx.color_index].rgb
    r_assert("turret_mesh_exact", turret ~= nil and turret.mesh == VisualConfig.MODELS.AutoTurret,
      "mesh=" .. tostring(turret and turret.mesh))
    r_assert("turret_skin_not_placeholder", turret ~= nil and turret.skin ~= PLACEHOLDER_SKIN)
    r_assert("turret_palette_slot1_color", color_near(turret, palette_color, 8))
    local expected_radius = skills_cfg.AutoTurret.ATTACK_RADIUS_M
    r_assert("turret_radius_or_placed_seen", (snap.radius_m == nil or math.abs(snap.radius_m - expected_radius) <= 0.5)
      and (snap.owner_ok == true or turret ~= nil), "radius=" .. tostring(snap.radius_m))
  elseif skill == "Scalpel" then
    local expected_len = skills_cfg.Scalpel.LENGTH_M
    local expected_width = skills_cfg.Scalpel.WIDTH_M
    r_assert("scalpel_dimensions_match_config",
      (snap.length_m == nil or math.abs(snap.length_m - expected_len) <= 0.5)
        and (snap.width_m == nil or math.abs(snap.width_m - expected_width) <= 0.5)
        and (snap.length_m ~= nil or watch.cast_seen),
      "len=" .. tostring(snap.length_m) .. " width=" .. tostring(snap.width_m))
    r_assert("five_trail_units_rendered", obs.trail_count >= 5, "trail_count=" .. tostring(obs.trail_count))
  elseif skill == "DisguiseMine" then
    local mine = obs.mine_sample
    local expected_mesh = VisualConfig.MODELS[skills_cfg.DisguiseMine.DISGUISE_AS]
    r_assert("mine_mesh_exact", mine ~= nil and mine.mesh == expected_mesh,
      "mesh=" .. tostring(mine and mine.mesh))
    r_assert("mine_skin_not_placeholder", mine ~= nil and mine.skin ~= PLACEHOLDER_SKIN)
    r_assert("mine_disguise_kind_config", snap.disguise_as == nil or snap.disguise_as == skills_cfg.DisguiseMine.DISGUISE_AS,
      "disguise_as=" .. tostring(snap.disguise_as))
  end
end

local function assert_buff_effect(r, skill)
  local field = BUFF_FIELD_BY_SKILL[skill]
  local node_name = STATUS_NODE_BY_SKILL[skill]
  local snake = PH.find_local_snake()
  local ticks = snake ~= nil and snake.buffs ~= nil and snake.buffs[field] or nil
  r:assert(skill .. "_buff_ticks_positive", type(ticks) == "number" and ticks > 0,
    field .. "=" .. tostring(ticks))
  r:assertVisible(skill .. "_hud_status_row_visible", TF.findNode(node_name))
  r:assertVisible(skill .. "_hud_status_time_visible", TF.findNode(node_name:gsub("_name$", "_time")))
end

---@type any[]
---@type any
local steps = {}

local function add_run(name, fn, delay_s)
  steps[#steps + 1] = { kind = "run", name = name, fn = fn, delay = delay_s or 0.05 }
end

local function add_wait(name, pred, timeout_s, interval_s, needs)
  steps[#steps + 1] = {
    kind = "wait", name = name, pred = pred,
    timeout_s = timeout_s or 5, interval_s = interval_s or 0.2, needs = needs,
  }
end

add_run("scene_color_entry", function(r)
  print("[TEST:SCENE] === 选色入场与3D蛇头槽1染色 ===")
  r:assert("core_requires_dev_gm_enabled", Kernel.DevConfig.GM_ENABLED == true)
  local existing = PH.find_local_snake()
  if existing == nil and node_visible("color_" .. COLOR_INDEX .. "_button") then
    TF.safeClick(r, "color_" .. COLOR_INDEX .. "_button")
  else
    r:assert("color_button_ready_or_already_entered", existing ~= nil or TF.findNode("color_3_button") ~= nil)
  end
end, 0.8)

add_wait("enter_arena_hud_mode", function()
  local snake = PH.find_local_snake()
  return snake ~= nil and hud_mode_visible()
end, 15, 0.25)

add_wait("snake_head_slot1_color_settles", function()
  local snake = PH.find_local_snake()
  if snake == nil then return false end
  ---@type any
  local best = nil
  local best_d = 25
  for _, unit in ipairs(list_render_units()) do
    local info = unit_info(unit, nil)
    if info ~= nil and info.mesh == HEAD_MESH_ID and (info.alpha == nil or info.alpha >= 0.95) then
      local d = dist2(info.x, info.z, snake.x_m, snake.y_m)
      if d < best_d then best, best_d = info, d end
    end
  end
  ctx.head_info = best
  local palette = VisualConfig.PALETTE[snake.color_index or COLOR_INDEX].rgb
  return best ~= nil and best.skin ~= PLACEHOLDER_SKIN and color_near(best, palette, 6)
end, 8, 0.25, "enter_arena_hud_mode")

add_run("verify_snake_head_3d", function(r)
  local snake = PH.find_local_snake()
  local head = ctx.head_info
  local palette = VisualConfig.PALETTE[COLOR_INDEX].rgb
  r:assertNotNil("local_snake_in_bootstrap_view", snake)
  r:assert("hud_mode_entered_after_color", hud_mode_visible())
  r:assert("head_mesh_is_59274_not_silent_fallback", head ~= nil and head.mesh == "official://mesh/59274"
    and head.mesh == VisualConfig.MODELS.SnakeHead, "mesh=" .. tostring(head and head.mesh))
  r:assert("head_skin_not_placeholder", head ~= nil and head.skin ~= PLACEHOLDER_SKIN,
    "skin=" .. tostring(head and head.skin))
  r:assert("head_modelcolor1_matches_palette", head ~= nil and color_near(head, palette, 6),
    head and ("rgb=" .. tostring(head.r) .. "," .. tostring(head.g) .. "," .. tostring(head.b)) or "no head")
  local skin_zero_total = 0
  for _, unit in ipairs(list_render_units()) do
    local info = unit_info(unit, nil)
    if info ~= nil and info.skin == PLACEHOLDER_SKIN then skin_zero_total = skin_zero_total + 1 end
  end
  r:assert("scene_zero_placeholder_skin", skin_zero_total == 0, "count=" .. tostring(skin_zero_total))
  print("[TEST:GEOM] snake_head color_index=" .. COLOR_INDEX
    .. " mesh=" .. tostring(head and head.mesh) .. " skin=" .. tostring(head and head.skin)
    .. " rgb=" .. tostring(head and head.r) .. "," .. tostring(head and head.g) .. "," .. tostring(head and head.b)
    .. " alpha=" .. tostring(head and head.alpha))
end)

add_run("scene_dev_gm_linkage", function(r)
  print("[TEST:SCENE] === DevGM 权威联动 ===")
  TF.safeClick(r, "gm_toggle")
end)

add_wait("gm_drawer_opened", function() return node_visible("gm_drawer") end, 4, 0.2, "scene_dev_gm_linkage")
add_run("gm_switch_immortal_tab", function(r) TF.safeClick(r, "gm_tab_immortal") end, 0.2)
add_run("gm_click_ten_second_immortal", function(r) TF.safeClick(r, "gm_immortal_on") end, 0.25)

add_wait("gm_immortal_button_ten_second_chain", function()
  local status = TF.findNode("gm_status")
  local snake = PH.find_local_snake()
  local ack_ok = status ~= nil and type(status.Text) == "string" and status.Text:find("无敌锁开启 10 秒", 1, true) ~= nil
  local ticks = snake ~= nil and snake.buffs ~= nil and snake.buffs.golden_bell_ticks or nil
  local hud_ok = node_visible("status_golden_bell_name") and node_visible("status_golden_bell_time")
  return ack_ok and ticks ~= nil and ticks > 0 and ticks <= 10 * TICK_RATE and hud_ok
end, 5, 0.2, "gm_click_ten_second_immortal")

add_run("gm_extend_immortal_120s", function(r)
  local sent = PH.ensure_dev_immortal(120)
  r:assert("immortal_120_extend_sent", sent == true)
end, 0.25)

add_wait("gm_immortal_120s_reflected", function()
  local snake = PH.find_local_snake()
  local ticks = snake ~= nil and snake.buffs ~= nil and snake.buffs.golden_bell_ticks or 0
  local status = TF.findNode("gm_status")
  local ack = status ~= nil and type(status.Text) == "string" and status.Text:find("120", 1, true) ~= nil
  return ticks > 90 * TICK_RATE and ack
end, 5, 0.2, "gm_extend_immortal_120s")

add_run("gm_open_attr_tab", function(r) TF.safeClick(r, "gm_tab_attr") end, 0.2)
add_run("gm_read_speed_before", function(_r, context)
  local snake = PH.find_local_snake()
  local tier = snake and snake.attributes and snake.attributes.speed_tier or 0
  context.speed_before = tier
end, 0.25)
add_run("gm_click_speed_plus", function(r) TF.safeClick(r, "gm_attr_speed_plus") end, 0.25)
add_wait("gm_speed_three_way_consistent", function()
  local snake = PH.find_local_snake()
  local actual = snake and snake.attributes and snake.attributes.speed_tier or nil
  local max_tier = Config.ATTRIBUTES.SPEED.MAX_BASE_TIERS
  local expected = math.min((ctx.speed_before or 0) + 1, max_tier)
  local gm_label = TF.findNode("gm_attr_speed_value")
  local hud_label = TF.findNode("stat_speed_value")
  local status = TF.findNode("gm_status")
  return actual == expected
    and gm_label ~= nil and parse_int(gm_label.Text) == expected
    and hud_label ~= nil and parse_int(hud_label.Text) == expected
    and status ~= nil and type(status.Text) == "string" and status.Text:find("速度档位", 1, true) ~= nil
end, 5, 0.2, "gm_click_speed_plus")

add_run("gm_open_skill_tab", function(r) TF.safeClick(r, "gm_tab_skill") end, 0.2)
add_run("gm_grant_skill_via_panel", function(r) TF.safeClick(r, "gm_skill_GoldenBell") end, 0.25)
add_wait("gm_held_skill_panel_hud_snapshot_agree", function()
  local snake = PH.find_local_snake()
  local label = TF.findNode("skill_name")
  local status = TF.findNode("gm_status")
  local expected_name = UiKit.skill_name("GoldenBell")
  return snake ~= nil and snake.held_skill == "GoldenBell"
    and label ~= nil and type(label.Text) == "string" and label.Text:find(expected_name, 1, true) ~= nil
    and status ~= nil and type(status.Text) == "string" and status.Text:find("GoldenBell", 1, true) ~= nil
end, 5, 0.2, "gm_grant_skill_via_panel")

add_run("gm_open_body_tab", function(r) TF.safeClick(r, "gm_tab_body") end, 0.2)
add_run("gm_read_score_before", function(_r, context)
  local snake = PH.find_local_snake()
  context.score_before = snake and snake.score or 0
end, 0.2)
add_run("gm_click_score_plus", function(r) TF.safeClick(r, "gm_body_score_plus") end, 0.25)
add_wait("gm_score_growth_three_way_consistent", function()
  local snake = PH.find_local_snake()
  if snake == nil then return false end
  local gm_label = TF.findNode("gm_body_score_value")
  local hud_label = TF.findNode("stat_score_value")
  local seg_label = TF.findNode("gm_body_segment_value")
  local hud_seg = TF.findNode("stat_segments_value")
  local seg_count = type(snake.segments) == "table" and #snake.segments or 0
  return snake.score >= (ctx.score_before or 0) + 100
    and gm_label ~= nil and parse_int(gm_label.Text) == snake.score
    and hud_label ~= nil and parse_int(hud_label.Text) == snake.score
    and seg_label ~= nil and parse_int(seg_label.Text) == seg_count
    and hud_seg ~= nil and parse_int(hud_seg.Text) == seg_count
end, 5, 0.2, "gm_click_score_plus")

add_run("collapse_gm_back_to_hud", function(r, _context)
  local snake = PH.find_local_snake()
  TF.safeClick(r, "gm_collapse")
  if snake ~= nil then
    print("[TEST:GEOM] dev_gm_linkage score=" .. tostring(snake.score)
      .. " speed=" .. tostring(snake.attributes and snake.attributes.speed_tier))
  end
end, 0.3)

add_wait("gm_collapsed_to_hud_mode", function()
  local drawer = TF.findNode("gm_drawer")
  return drawer ~= nil and drawer.Visible == false and hud_mode_visible()
end, 4, 0.2, "collapse_gm_back_to_hud")

add_run("scene_ten_skills", function(_r)
  print("[TEST:SCENE] === 10 种 SkillPickup 逐一发放与真实释放 ===")
end)

for _, skill in ipairs(SKILL_ORDER) do
  local grant_step = "grant_" .. skill
  local cast_step = "cast_click_" .. skill
  local clear_step = "cast_cleared_" .. skill
  add_run(grant_step, function(r)
    local ok = Bootstrap.send_gm({ action = "skill.grant", skill = skill })
    r:assert(skill .. "_gm_grant_sent", ok == true)
  end, 0.2)
  add_wait("grant_ready_" .. skill, function()
    local snake = PH.find_local_snake()
    local label_text = skill_button_label()
    local label_ok = label_text ~= nil and label_text:find(UiKit.skill_name(skill), 1, true) ~= nil
    local x_m, y_m = snake and snake.x_m or 0, snake and snake.y_m or 0
    local overhead = find_overhead_near(x_m, y_m, expected_overhead_mesh(skill))
    ctx["overhead_" .. skill] = overhead
    return snake ~= nil and snake.held_skill == skill and label_ok and overhead ~= nil
      and hud_mode_visible()
  end, 4.5, 0.2, grant_step)
  add_run(cast_step, function(r, context)
    local snake = PH.find_local_snake()
    local expected_mesh = VisualConfig.MODELS[skill]
      or VisualConfig.MODELS[skill == "DisguiseMine" and Config.SKILLS.DisguiseMine.DISGUISE_AS or skill]
    local overhead = context["overhead_" .. skill]
    if expected_mesh ~= nil then
      r:assert(skill .. "_overhead_model_exact", overhead ~= nil and overhead.mesh == expected_mesh,
        "expected=" .. tostring(expected_mesh) .. " actual=" .. tostring(overhead and overhead.mesh))
      r:assert(skill .. "_overhead_skin_valid", overhead ~= nil and overhead.skin ~= PLACEHOLDER_SKIN)
    end
    if snake ~= nil then
      reset_watch(skill, snake.entity_id, snake.x_m, snake.y_m)
    else
      reset_watch(skill, nil, 0, 0)
    end
    context["cast_tick_" .. skill] = Bootstrap.view() and Bootstrap.view().latest_tick or 0
    TF.safeClick(r, "btn_cast_skill")
  end, 0.2)
  add_wait(clear_step, function()
    local snake = PH.find_local_snake()
    return snake ~= nil and snake.held_skill == nil
  end, 3, 0.15, cast_step)
  add_run("verify_effect_" .. skill, function(r, context)
    local view = Bootstrap.view()
    local now_tick = view and view.latest_tick or 0
    local start_tick = context["cast_tick_" .. skill] or now_tick
    local elapsed = math.floor(math.max(0, now_tick - start_tick))
    r:assert(skill .. "_cleared_within_expected_tick_window",
      elapsed <= SKILL_CLEAR_WINDOW_TICKS + 45 and watch.snap ~= nil,
      "elapsed_ticks=" .. tostring(elapsed))
    local buff_field = BUFF_FIELD_BY_SKILL[skill]
    if buff_field ~= nil then
      assert_buff_effect(r, skill)
      if skill == "GoldenBell" then
        r:assert("golden_bell_overwrite_120s_observed_then_renewed", PH.ensure_dev_immortal(120) == true)
      end
    else
      assert_skill_world_effect(r, skill)
      print("[TEST:GEOM] skill_cast skill=" .. skill
        .. " radius=" .. tostring(watch.snap and watch.snap.radius_m)
        .. " trail_count=" .. tostring(watch.obs and watch.obs.trail_count))
    end
    stop_watch()
  end, 0.3)
end

add_run("scene_death_revive_steady", function(_r)
  print("[TEST:SCENE] === 真实阵亡进入 ReviveWaiting 与死亡裁剪稳态 ===")
  stop_watch()
  PH.ensure_dev_immortal(120)
  Bootstrap.send_gm({ action = "skill.clear" })
end)

add_run("send_quick_kill_action", function(r)
  local sent = Bootstrap.send_gm({ action = "quick.kill" })
  r:assert("gm_quick_kill_sent", sent == true)
end, 0.3)

add_wait("enter_revive_waiting_state", function()
  local view = Bootstrap.view()
  if type(view) ~= "table" or type(view.local_player) ~= "table" or view.local_player.revive == nil then
    return false
  end
  local remaining = view.local_player.revive.remaining_ticks
  local touch = free_revive_button_state()
  return type(remaining) == "number" and remaining > 0 and touch == false
end, 8, 0.2, "send_quick_kill_action")

for sample_index = 1, 4 do
  add_run("death_steady_sample_" .. sample_index, function(_r, context)
    local view = Bootstrap.view()
    local remaining = view and view.local_player and view.local_player.revive
      and view.local_player.revive.remaining_ticks or nil
    local touch, color = free_revive_button_state()
    local has_death_pos = false
    if type(view) == "table" and type(view.revive_waiting) == "table" then
      for _, entry in ipairs(view.revive_waiting) do
        if type(entry.death_x_m) == "number" and type(entry.death_y_m) == "number" then has_death_pos = true end
      end
    end
    local ru_count = #list_render_units()
    local snake_count = type(view) == "table" and type(view.snakes) == "table" and #view.snakes or -1
    context.samples[#context.samples + 1] = {
      remaining = remaining, touch = touch, color = color, has_death_pos = has_death_pos,
      ru_count = ru_count, snake_count = snake_count,
    }
  end, sample_index == 1 and 0.1 or 0.5)
end

add_run("verify_revive_and_clipping_steady", function(r, context)
  local samples = context.samples
  r:assert("death_samples_collected", #samples == 4, "samples=" .. tostring(#samples))
  local countdown_strict = #samples == 4 and samples[4].remaining ~= nil
  local disabled_all = #samples == 4
  local pos_all = #samples == 4
  local ru_first, ru_max = samples[1] and samples[1].ru_count or 0, 0
  local sn_first, sn_max = samples[1] and samples[1].snake_count or 0, 0
  local disabled_rgb = UiKit.Tokens.COLOR.BTN_DISABLED
  for i, sample in ipairs(samples) do
    if i > 1 and not (sample.remaining ~= nil and samples[i - 1].remaining ~= nil
      and sample.remaining < samples[i - 1].remaining) then
      countdown_strict = false
    end
    local color_ok = sample.color ~= nil and disabled_rgb ~= nil
      and math.abs(sample.color.r - disabled_rgb[1]) <= 2
      and math.abs(sample.color.g - disabled_rgb[2]) <= 2
      and math.abs(sample.color.b - disabled_rgb[3]) <= 2
    if sample.touch ~= false or not color_ok then disabled_all = false end
    if not sample.has_death_pos then pos_all = false end
    ru_max = math.max(ru_max, sample.ru_count)
    sn_max = math.max(sn_max, sample.snake_count)
  end
  r:assert("revive_remaining_ticks_strictly_decreasing", countdown_strict,
    "remaining_seq=" .. tostring(samples[1] and samples[1].remaining)
    .. "->" .. tostring(samples[#samples] and samples[#samples].remaining))
  r:assert("free_revive_touch_disabled_and_color", disabled_all)
  r:assert("death_coordinate_clipping_anchor_present", pos_all)
  local ru_last = samples[#samples] and samples[#samples].ru_count or 0
  local sn_last = samples[#samples] and samples[#samples].snake_count or 0
  r:assert("render_unit_count_clipping_bounded", ru_first > 0 and ru_max <= ru_first + 25 and (ru_last - ru_first) <= 12,
    "ru_first=" .. tostring(ru_first) .. " max=" .. tostring(ru_max) .. " last=" .. tostring(ru_last))
  r:assert("snapshot_entity_count_clipping_bounded", sn_first >= 0 and sn_max <= sn_first + 8 and (sn_last - sn_first) <= 4,
    "sn_first=" .. tostring(sn_first) .. " max=" .. tostring(sn_max) .. " last=" .. tostring(sn_last))
  print("[TEST:GEOM] revive_steady remaining=" .. tostring(samples[1] and samples[1].remaining)
    .. "->" .. tostring(samples[#samples] and samples[#samples].remaining)
    .. " render_units=" .. tostring(ru_first) .. "/" .. tostring(ru_max) .. "/" .. tostring(ru_last)
    .. " snakes=" .. tostring(sn_first) .. "/" .. tostring(sn_max) .. "/" .. tostring(sn_last))
end)

local finished = false
local step_results = {}
---@type any
local safety_timer = nil

local function finish_once()
  if finished then return end
  finished = true
  if safety_timer ~= nil then
    pcall(function() safety_timer:Cancel() end)
    safety_timer = nil
  end
  if listener ~= nil then
    pcall(function() listener:dispose() end)
    listener = nil
  end
  stop_watch()
  print("[TEST:GEOM] core_suite_steps steps=" .. tostring(#steps) .. " passed=" .. tostring(runner.passed)
    .. " failed=" .. tostring(runner.failed))
  TF.screenshot("core_live_final")
  runner:finish()
end

local function run_next()
  if finished then return end
  local index_holder = ctx._next_index or 1
  ctx._next_index = index_holder + 1
  ---@type any
  local step = steps[index_holder]
  if step == nil then
    finish_once()
    return
  end
  if step.needs ~= nil and step_results[step.needs] == false then
    step_results[step.name] = false
    runner:assert(step.name, false, "前置步骤失败: " .. step.needs)
    timer_service:CreateTimer(1, 0.05, false, run_next)
    return
  end
  if step.kind == "run" then
    timer_service:CreateTimer(1, step.delay or 0.05, false, function()
      print("[TEST:STEP] " .. tostring(step.name))
      local ok, err = pcall(step.fn, runner, ctx)
      step_results[step.name] = ok
      if not ok then runner:assert(step.name, false, tostring(err)) end
      run_next()
    end)
    return
  end
  local max_polls = math.max(1, math.ceil(step.timeout_s / step.interval_s))
  local polls = 0
  local poll_fn
  poll_fn = function()
    if finished then return end
    if polls == 0 then print("[TEST:STEP] " .. tostring(step.name)) end
    polls = polls + 1
    local ok_call, result, detail = pcall(step.pred, ctx, polls)
    if ok_call and result == true then
      step_results[step.name] = true
      runner:assert(step.name, true)
      run_next()
    elseif polls >= max_polls then
      step_results[step.name] = false
      runner:assert(step.name, false, ok_call and tostring(detail or "等待超时") or tostring(result))
      run_next()
    else
      timer_service:CreateTimer(1, step.interval_s, false, poll_fn)
    end
  end
  poll_fn()
end

local ok_start, start_err = pcall(function()
  safety_timer = timer_service:CreateTimer(1, SAFETY_TIMEOUT_S, false, function()
    if not finished then
      runner:assert("core_suite_safety_timeout", false, "超过安全兜底时长仍未完成全部阶段")
      finish_once()
    end
  end)
  run_next()
end)

if not ok_start and not finished then
  runner:assert("core_suite_bootstrap", false, tostring(start_err))
  finish_once()
end
