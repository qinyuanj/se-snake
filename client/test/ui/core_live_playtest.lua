-- 核心跨端与 3D 渲染宿主链路单轮 Studio 深检：选色染色、DevGM 联动、10 技能释放与阵亡裁剪稳态。
---@type any
local RunService = game:GetService("RunService")
if RunService == nil or not RunService:IsStudio() then
  print("[TEST:BEGIN] core_live_playtest")
  print("[TEST:FAIL] studio_guard | 仅允许在 Studio 试玩环境运行")
  print("[TEST:END] core_live_playtest | passed=0 failed=1")
  return
end

local TF = require("client.test.ui.api").framework()
local PH = require("client.test.ui.playtest_helpers")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local UiKit = require("client.arena_panels.api")
local VisualConfig = require("client.arena_view.api").Config
local Bootstrap = require("client.gate.api").Bootstrap

local TICK_RATE, S_CFG = Kernel.Config.TICK_RATE, Kernel.Config.SKILLS
---@type any
local world_service = game:GetService("World")
local COLOR_INDEX, HEAD_MESH_ID = 3, VisualConfig.MODELS.SnakeHead
local PLACEHOLDER_SKIN, MINE_MESH = "official://skin/0", VisualConfig.MODELS[S_CFG.DisguiseMine.DISGUISE_AS]

-- 固定 10 技能验收顺序：保证跨运行日志与截图可比对。
local SKILL_ORDER = {
  "InkBomb", "FireRing", "MudSwamp", "AutoTurret", "Scalpel",
  "GoldenBell", "Vacuum", "SpeedBoots", "Giantize", "DisguiseMine",
}
local BUFF_KEYS = { GoldenBell = "golden_bell", Vacuum = "vacuum", SpeedBoots = "speed_boots", Giantize = "giantize" }
local WORLD_SKILLS = {
  InkBomb = { "projectiles", Protocol.PROJECTILE_KINDS.INK_BOMB, S_CFG.InkBomb.FLIGHT_S, cast = true,
    rad = S_CFG.InkBomb.RADIUS_M, render = "ink_ring", any = { "ink_body", "ink_explosion" } },
  FireRing = { "effects", Protocol.EFFECT_KINDS.FIRE_RING, S_CFG.FireRing.EXPAND_EFFECT_DURATION_S, cast = true,
    rad = S_CFG.FireRing.RADIUS_M, render = "fire_ring" },
  MudSwamp = { "placed", Protocol.PLACED_KINDS.MUD_SWAMP, S_CFG.MudSwamp.DURATION_S,
    rad = S_CFG.MudSwamp.RADIUS_M, render = "mud_pool" },
  AutoTurret = { "placed", Protocol.PLACED_KINDS.AUTO_TURRET, S_CFG.AutoTurret.DURATION_S, owner = true,
    rad = S_CFG.AutoTurret.ATTACK_RADIUS_M, unit = { "turret", VisualConfig.MODELS.AutoTurret, true } },
  Scalpel = { "effects", Protocol.EFFECT_KINDS.SCALPEL_SLASH, S_CFG.Scalpel.SLASH_EFFECT_DURATION_S,
    dims = { S_CFG.Scalpel.LENGTH_M, S_CFG.Scalpel.WIDTH_M }, min = { "scalpel_trail", 5 } },
  DisguiseMine = { "placed", Protocol.PLACED_KINDS.DISGUISE_MINE, S_CFG.DisguiseMine.DURATION_S,
    unit = { "mine", MINE_MESH }, disguise = S_CFG.DisguiseMine.DISGUISE_AS },
}

local runner = TF.createRunner("core_live_playtest")
---@type any
local ctx = runner.shared
ctx.color_index, ctx.samples, ctx.head_info = COLOR_INDEX, {}, nil

local prop, node_visible, text_has, node_int, color_near =
  PH.prop, PH.node_visible, PH.text_has, PH.node_int, PH.color_near

local function dist2(x1, z1, x2, z2) return (x1 - x2) * (x1 - x2) + (z1 - z2) * (z1 - z2) end

local function near_val(a, b) return a ~= nil and math.abs(a - b) <= 0.5 end

local function revive_of(v) return type(v) == "table" and v.local_player and v.local_player.revive or nil end

local function cam_dist(v) return prop(v and v.camera, "target_distance_m") or prop(v and v.camera, "distance_m") end

local function cast_btn_has(txt) return text_has("btn_cast_skill_text", txt) or text_has("btn_cast_skill", txt) end

local function hud_ok()
  local gm = TF.findNode("gm_drawer")
  return node_visible("hud_card_bg") and node_visible("btn_cast_skill") and (gm == nil or gm.Visible ~= true)
end

-- 遍历世界渲染单位并安全提取字段，避免单属性异常导致整单位丢失。
local function scan_units(before_ids, fn)
  local children, count, skin_zero = prop(world_service, "GetChildren") and world_service:GetChildren() or nil, 0, 0
  for _, u in ipairs(type(children) == "table" and children or {}) do
    local mesh = prop(u, "RenderMeshId")
    if type(mesh) == "string" and mesh ~= "" then
      local skin = prop(u, "SkinId")
      count = count + 1
      if skin == PLACEHOLDER_SKIN then skin_zero = skin_zero + 1 end
      if fn ~= nil then
        local p, s, c, uid = prop(u, "Position"), prop(u, "Scale"), prop(u, "ModelColor1"), prop(u, "UnitId")
        local key = uid ~= nil and tostring(uid) or tostring(u)
        fn({ key = key, mesh = mesh, skin = skin, alpha = prop(u, "ModelAlpha"),
          r = prop(c, "r"), g = prop(c, "g"), b = prop(c, "b"), x = prop(p, "x") or 0, z = prop(p, "z") or 0,
          sx = prop(s, "x") or 0, is_new = before_ids == nil or not before_ids[key] })
      end
    end
  end
  return count, skin_zero
end

---@return any
local function find_unit_near(x_m, y_m, max_d2, mesh_id, req_skin)
  local best, best_d = nil, max_d2
  if mesh_id == nil then return nil end
  scan_units(nil, function(i)
    if i.mesh == mesh_id and (req_skin and i.skin ~= PLACEHOLDER_SKIN
      or not req_skin and (i.alpha == nil or i.alpha >= 0.95)) then
      local d = dist2(i.x, i.z, x_m, y_m)
      if d < best_d then best, best_d = i, d end
    end
  end)
  return best
end

---@type any
local watch = { active = false, skill = nil, before_ids = {} }

local function mc(i, id, rgb, tol) return i.mesh == "official://mesh/" .. id and color_near(i, rgb, tol or 12) end

-- 只认本次释放后新建且几何吻合的单位，防止旧特效跨单位污染。
local function match_world(skill, i, dx, dz, ch, sh)
  local d2, u = dx * dx + dz * dz, WORLD_SKILLS[skill] and WORLD_SKILLS[skill].unit or nil
  if u ~= nil then return i.mesh == u[2] and i.skin ~= PLACEHOLDER_SKIN and d2 <= 900 and u[1] or nil end
  if skill == "InkBomb" then
    if mc(i, 59269, { 255, 72, 72 }) and d2 <= 400 then return "ink_ring" end
    if mc(i, 54402, { 35, 35, 48 }) and d2 <= 900 then return "ink_body" end
    if mc(i, 90003, { 255, 96, 32 }, 14) and d2 <= 900 then return "ink_explosion" end
  elseif skill == "FireRing" and mc(i, 59269, { 255, 92, 24 }) and (i.alpha == nil or i.alpha >= 0.5) and d2 <= 900 then
    return "fire_ring"
  elseif skill == "MudSwamp" then
    local c = S_CFG.MudSwamp
    if (mc(i, 90003, { 92, 64, 42 }) or mc(i, 59269, { 139, 94, 52 }))
      and dist2(dx, dz, ch * c.CAST_DISTANCE_M, sh * c.CAST_DISTANCE_M) <= (c.RADIUS_M + 2) ^ 2 then
      return "mud_pool"
    end
  elseif skill == "Scalpel" and mc(i, 54402, { 220, 244, 255 }) and (i.alpha == nil or i.alpha >= 0.65) then
    local c, fwd, lat = S_CFG.Scalpel, dx * ch + dz * sh, math.abs(-dx * sh + dz * ch)
    if fwd >= -2 and fwd <= c.LENGTH_M + 2 and lat <= c.HALF_WIDTH_M + 2 then return "scalpel_trail" end
  end
  return nil
end

local function scan_watch_world()
  if not watch.active or watch.skill == nil then return end
  local counts, ch, sh = {}, math.cos(watch.heading_rad), math.sin(watch.heading_rad)
  local _, sz = scan_units(watch.before_ids, function(i)
    local tag = i.is_new and match_world(watch.skill, i, i.x - watch.origin_x, i.z - watch.origin_y, ch, sh) or nil
    if tag ~= nil then counts[tag], watch.obs[tag .. "_sample"] = (counts[tag] or 0) + 1, i end
  end)
  for tag, n in pairs(counts) do watch.obs[tag .. "_max"] = math.max(watch.obs[tag .. "_max"] or 0, n) end
  watch.obs.scan_count, watch.obs.max_skin_zero = watch.obs.scan_count + 1, math.max(watch.obs.max_skin_zero, sz)
end

local function take(dst, src, keys, keep)
  for _, f in ipairs(keys) do
    if type(src[f]) == "number" and (not keep or dst[f] == nil) then dst[f] = src[f] end
  end
end

local listener = Bootstrap.on_message(function(msg)
  local ok, err = pcall(function()
    if type(msg) ~= "table" or not watch.active or watch.skill == nil then return end
    local sn, sp = watch.snap, WORLD_SKILLS[watch.skill]
    if msg.type == Protocol.MESSAGE_TYPES.EVENT and type(msg.events) == "table" then
      for _, ev in ipairs(msg.events) do
        if ev.event_type == Protocol.EVENT_TYPES.SKILL_CAST and ev.entity_id == watch.local_entity_id
          and ev.skill == watch.skill then
          watch.cast_seen = true
          take(sn, ev, { "radius_m", "length_m", "width_m" }, true)
        end
      end
    elseif msg.type == Protocol.MESSAGE_TYPES.SNAPSHOT or msg.channel == Protocol.CHANNELS.SNAPSHOT then
      for _, it in ipairs(sp and type(msg[sp[1]]) == "table" and msg[sp[1]] or {}) do
        if it.kind == sp[2] and it.owner_id == watch.local_entity_id then
          sn.owner_ok = true
          take(sn, it, { "radius_m", "length_m", "width_m", "x_m", "y_m" }, false)
          if type(it.disguise_as) == "string" then sn.disguise_as = it.disguise_as end
          if type(it.remaining_ticks) == "number" then sn.rem = math.max(sn.rem or 0, it.remaining_ticks) end
          if type(it.duration_ticks) == "number" then sn.dur = math.max(sn.dur or 0, it.duration_ticks) end
        end
      end
    else
      return
    end
    scan_watch_world()
  end)
  if not ok then watch.listener_error = tostring(err) end
end)

-- 按 ADR-0002/0004 核对阵亡后本地蛇离队且其余快照蛇收敛在死亡坐标裁剪半径内。
local function check_death_clipping(view, c)
  if type(view) ~= "table" then return false, 0.0 end
  local lp, rev = type(view.local_player) == "table" and view.local_player or {}, revive_of(view) or {}
  local eid, aid = view.local_entity_id or c.eid or lp.entity_id, view.local_account_id or c.aid or lp.account_id
  local dx, dy = tonumber(rev.death_x_m), tonumber(rev.death_y_m)
  if dx == nil or dy == nil then return false, 0.0 end
  local limit_sq, max_d = (Protocol.SNAPSHOT.CLIP_RADIUS_M + 5) ^ 2, 0.0
  for _, s in ipairs(type(view.snakes) == "table" and view.snakes or {}) do
    if (eid ~= nil and s.entity_id == eid) or (aid ~= nil and s.account_id == aid) then return false, max_d end
    local bd = type(s.x_m) == "number" and type(s.y_m) == "number" and dist2(s.x_m, s.y_m, dx, dy) or nil
    for _, seg in ipairs(type(s.segments) == "table" and s.segments or {}) do
      if type(seg) == "table" and type(seg.x_m) == "number" and type(seg.y_m) == "number" then
        bd = math.min(bd or math.huge, dist2(seg.x_m, seg.y_m, dx, dy))
      end
    end
    if bd ~= nil then
      max_d = math.max(max_d, math.sqrt(bd))
      if bd > limit_sq then return false, max_d end
    end
  end
  return true, max_d
end

---@type any[]
local steps = {}

local function add_run(n, fn, d, needs)
  steps[#steps + 1] = { kind = "run", name = n, fn = fn, delay = d or 0.05, needs = needs }
end

local function add_wait(n, fn, t, iv, sn, nd)
  local pred = not sn and fn or function()
    local s = PH.find_local_snake()
    return s ~= nil and fn(s)
  end
  steps[#steps + 1] = { kind = "wait", name = n, pred = pred, timeout_s = t or 5, interval_s = iv or 0.2, needs = nd }
end

add_run("scene_color_entry", function(r)
  print("[TEST:SCENE] === 选色入场与3D蛇头槽1染色 ===")
  r:assert("core_requires_dev_gm_enabled", Kernel.DevConfig.GM_ENABLED == true)
  local s = PH.find_local_snake()
  if s == nil and node_visible("color_" .. COLOR_INDEX .. "_button") then
    TF.safeClick(r, "color_" .. COLOR_INDEX .. "_button")
  else
    r:assert("color_ready_or_entered", s ~= nil or TF.findNode("color_3_button") ~= nil)
  end
end, 0.8, false)
add_wait("enter_arena_hud_mode", hud_ok, 15, 0.25, true)
add_wait("snake_head_slot1_color_settles", function(s)
  ctx.head_info = find_unit_near(s.x_m, s.y_m, 25, HEAD_MESH_ID, false)
  local pal = VisualConfig.PALETTE[s.color_index or COLOR_INDEX].rgb
  return ctx.head_info ~= nil and ctx.head_info.skin ~= PLACEHOLDER_SKIN and color_near(ctx.head_info, pal, 6)
end, 8, 0.25, true)
add_run("verify_snake_head_3d", function(r)
  ---@type any
  local head, _, sz = ctx.head_info, scan_units(nil, nil)
  r:assert("head_3d_ok", PH.find_local_snake() ~= nil and hud_ok() and head ~= nil and sz == 0
    and head.mesh == "official://mesh/59274" and head.mesh == HEAD_MESH_ID
    and head.skin ~= PLACEHOLDER_SKIN and color_near(head, VisualConfig.PALETTE[COLOR_INDEX].rgb, 6))
  print(string.format("[TEST:GEOM] snake_head color=%d mesh=%s skin=%s",
    COLOR_INDEX, tostring(head and head.mesh), tostring(head and head.skin)))
end)

add_run("scene_dev_gm_linkage", function(r)
  print("[TEST:SCENE] === DevGM 权威联动 ===")
  TF.safeClick(r, "gm_toggle")
end, 0.05, "enter_arena_hud_mode")
add_wait("gm_drawer_opened", function() return node_visible("gm_drawer") end, 4)
add_run("gm_immortal", function(r) PH.click_all(r, { "gm_tab_immortal", "gm_immortal_on" }) end, 0.25)
add_wait("gm_immortal_10s", function(s)
  local t = s.buffs and s.buffs.golden_bell_ticks or 0
  return text_has("gm_status", "无敌锁开启 10 秒") and t >= 210 and t <= 300
    and node_visible("status_golden_bell_name") and node_visible("status_golden_bell_time")
end, nil, nil, true)
add_run("gm_extend_speed_score", function(r, c)
  local s = PH.find_local_snake()
  c.sp0, c.sc0 = s and s.attributes and s.attributes.speed_tier or 0, s and s.score or 0
  r:assert("immortal_120_sent", PH.ensure_dev_immortal(120) == true)
  PH.click_all(r, { "gm_tab_attr", "gm_attr_speed_plus", "gm_tab_body", "gm_body_score_plus" })
end, 0.25)
add_wait("gm_linkage_three_way", function(s)
  local exp, segs = math.min((ctx.sp0 or 0) + 1, Kernel.Config.ATTRIBUTES.SPEED.MAX_BASE_TIERS), #(s.segments or {})
  return (s.buffs and s.buffs.golden_bell_ticks or 0) > 90 * TICK_RATE and s.attributes
    and s.attributes.speed_tier == exp and node_int("gm_attr_speed_value") == exp
    and node_int("stat_speed_value") == exp and s.score >= (ctx.sc0 or 0) + 100
    and node_int("gm_body_score_value") == s.score and node_int("stat_score_value") == s.score
    and node_int("gm_body_segment_value") == segs and node_int("stat_segments_value") == segs
end, nil, nil, true)
add_run("collapse_gm", function(r) TF.safeClick(r, "gm_collapse") end, 0.3)
add_wait("gm_collapsed", function() return not node_visible("gm_drawer") and hud_ok() end, 4)

add_run("scene_ten_skills", function() print("[TEST:SCENE] === 10 种 SkillPickup 逐一发放与真实释放 ===") end)
for _, skill in ipairs(SKILL_ORDER) do
  local k = skill == "DisguiseMine" and S_CFG.DisguiseMine.DISGUISE_AS or skill
  local sh = VisualConfig.APPEARANCE[k] and VisualConfig.SHAPES[VisualConfig.APPEARANCE[k].shape]
  local exp_m = VisualConfig.MODELS[k] or (sh and sh.mesh)
  add_run("grant_" .. skill, function(r)
    r:assert(skill .. "_grant_sent", Bootstrap.send_gm({ action = "skill.grant", skill = skill }) == true)
  end, 0.2)
  add_wait("grant_ready_" .. skill, function(s)
    local ov = find_unit_near(s.x_m, s.y_m, 9, exp_m, true)
    ctx["ov_" .. skill] = ov
    return s.held_skill == skill and prop(TF.findNode("btn_cast_skill"), "TouchEnabled") == true and ov ~= nil
      and hud_ok() and cast_btn_has(UiKit.skill_name(skill))
  end, 4.5, nil, true)
  add_run("cast_" .. skill, function(r, c)
    local s, ov = PH.find_local_snake(), c["ov_" .. skill]
    if exp_m ~= nil then r:assert(skill .. "_ov", ov ~= nil and ov.mesh == exp_m and ov.skin ~= PLACEHOLDER_SKIN) end
    watch = { active = true, skill = skill, local_entity_id = s and s.entity_id or nil,
      origin_x = s and s.x_m or 0, origin_y = s and s.y_m or 0, heading_rad = tonumber(s and s.heading_rad) or 0,
      before_ids = {}, cast_seen = false, snap = { owner_ok = false }, obs = { scan_count = 0, max_skin_zero = 0 } }
    scan_units(nil, function(i) watch.before_ids[i.key] = true end)
    if skill == "Giantize" and s ~= nil then
      local hb = find_unit_near(s.x_m, s.y_m, 25, HEAD_MESH_ID, false)
      c.g_sx, c.g_cam = hb and hb.sx, cam_dist(Bootstrap.view())
    end
    local view = Bootstrap.view()
    c["tick_" .. skill] = view and view.latest_tick or 0
    TF.safeClick(r, "btn_cast_skill")
  end, 0.2)
  add_wait("cleared_" .. skill, function(s) return s.held_skill == nil and cast_btn_has("无技能") end, 3, 0.15, true)
  add_run("verify_" .. skill, function(r, c)
    local view, key = Bootstrap.view(), BUFF_KEYS[skill]
    local now = view and view.latest_tick or 0
    r:assert(skill .. "_cleared_window", math.max(0, now - (c["tick_" .. skill] or now)) <= 135)
    if key ~= nil then
      local s = PH.find_local_snake()
      local ticks = s and s.buffs and s.buffs[key .. "_ticks"] or 0
      r:assert(skill .. "_buff_ok", ticks > 0
        and node_visible("status_" .. key .. "_name") and node_visible("status_" .. key .. "_time"))
      if skill == "Giantize" and s ~= nil then
        local ha = find_unit_near(s.x_m, s.y_m, 25, HEAD_MESH_ID, false)
        r:assert("Giantize_scale_or_cam", (c.g_sx and c.g_sx > 0 and (ha and ha.sx or 0) > c.g_sx * 1.03)
          or (c.g_cam and (cam_dist(Bootstrap.view()) or 0) > c.g_cam + 0.1))
      elseif skill == "GoldenBell" then
        r:assert("golden_bell_renewed_120s", PH.ensure_dev_immortal(120) == true)
      end
    else
      scan_watch_world()
      local sp, obs, snap = WORLD_SKILLS[skill], watch.obs, watch.snap
      local u, mt = sp.unit and obs[sp.unit[1] .. "_sample"], math.floor(sp[3] * TICK_RATE + 0.5) + 3
      r:assert(skill .. "_world_ok", watch.listener_error == nil and obs.scan_count > 0 and obs.max_skin_zero == 0
        and (not sp.cast or watch.cast_seen)
        and (not sp.rad or ((not sp.owner or snap.owner_ok) and near_val(snap.radius_m, sp.rad)))
        and (not sp.render or (obs[sp.render .. "_max"] or 0) >= 1)
        and (not sp.any or (obs[sp.any[1] .. "_max"] or 0) + (obs[sp.any[2] .. "_max"] or 0) >= 1)
        and (not sp.min or (obs[sp.min[1] .. "_max"] or 0) >= sp.min[2])
        and (not sp.dims or (near_val(snap.length_m, sp.dims[1]) and near_val(snap.width_m, sp.dims[2])))
        and (not sp.disguise or snap.disguise_as == sp.disguise)
        and (not sp.unit or (u ~= nil and u.is_new and u.mesh == sp.unit[2] and u.skin ~= PLACEHOLDER_SKIN
          and snap.x_m ~= nil and dist2(u.x, u.z, snap.x_m, snap.y_m) <= 25
          and (not sp.unit[3] or color_near(u, VisualConfig.PALETTE[ctx.color_index].rgb, 8))))
        and type(snap.rem) == "number" and snap.rem > 0 and snap.rem <= mt
        and (snap.dur == nil or (snap.dur > 0 and snap.dur <= mt)))
      print(string.format("[TEST:GEOM] skill_cast skill=%s radius=%s trail=%s",
        skill, tostring(snap.radius_m), tostring(obs.scalpel_trail_max)))
    end
    watch.active, watch.skill = false, nil
  end, 0.3)
end

add_run("scene_death_revive_steady", function(r, c)
  print("[TEST:SCENE] === 真实阵亡进入 ReviveWaiting 与死亡裁剪稳态 ===")
  watch.active, watch.skill = false, nil
  local s, view = PH.find_local_snake()
  c.eid, c.aid = (view and view.local_entity_id) or (s and s.entity_id),
    (view and view.local_account_id) or (s and s.account_id)
  PH.ensure_dev_immortal(120)
  Bootstrap.send_gm({ action = "skill.clear" })
  r:assert("gm_quick_kill_sent", Bootstrap.send_gm({ action = "quick.kill" }) == true)
end, 0.3)
local function revive_ui_ready(rev)
  if not rev or (rev.remaining_ticks or 0) <= 0 or TF.findNode("revive_mode_free_button") ~= nil
    or not node_visible("revive_root") or not node_visible("revive_countdown_value") then return false end
  local seconds = PH.parse_seconds(prop(TF.findNode("revive_countdown_value"), "Text"))
  if not seconds or seconds <= 0 or type(rev.available_modes) ~= "table" then return false end
  local colors = UiKit.Tokens.COLOR
  for _, mode in ipairs({ Protocol.REVIVE_MODES.PARADISE_COIN, Protocol.REVIVE_MODES.KEEP_REVIVE }) do
    local name = "revive_mode_" .. mode .. "_button"
    local button = TF.findNode(name)
    local enabled = false
    for _, available in ipairs(rev.available_modes) do
      if available == mode then enabled = true end
    end
    if not node_visible(name) or prop(button, "TouchEnabled") ~= enabled
      or not color_near(prop(button, "Color"), enabled and colors.BTN_GOLD or colors.BTN_DISABLED) then
      return false
    end
  end
  return true
end

add_wait("enter_revive_waiting_state", function()
  return revive_ui_ready(revive_of(Bootstrap.view()))
end, 8)

for idx = 1, 4 do
  add_run("death_steady_sample_" .. idx, function(_r, c)
    local view = Bootstrap.view()
    local rev, clip_ok, max_d = revive_of(view), check_death_clipping(view, c)
    c.samples[#c.samples + 1] = {
      rem = rev and rev.remaining_ticks or nil, max_d = max_d, ru = scan_units(nil, nil),
      sn = type(view) == "table" and type(view.snakes) == "table" and #view.snakes or -1,
      ok = clip_ok and revive_ui_ready(rev),
    }
  end, idx == 1 and 0.1 or 0.5)
end

add_run("verify_revive_and_clipping_steady", function(r, c)
  local samples, ok_all, max_d, ru_max, sn_max = c.samples, #c.samples == 4 and c.samples[4].rem ~= nil, 0, 0, 0
  for i, s in ipairs(samples) do
    local dec = i == 1 or (s.rem ~= nil and samples[i - 1].rem ~= nil and s.rem < samples[i - 1].rem)
    ok_all, max_d = ok_all and dec and s.ok, math.max(max_d, s.max_d or 0)
    ru_max, sn_max = math.max(ru_max, s.ru), math.max(sn_max, s.sn)
  end
  local f, l = samples[1] or {}, samples[#samples] or {}
  local ru_f, sn_f, ru_l, sn_l = f.ru or 0, f.sn or 0, l.ru or 0, l.sn or 0
  r:assert("revive_steady_ok", ok_all, string.format("max_d=%.2f", max_d))
  r:assert("clipping_counts_bounded", ru_f > 0 and ru_max <= ru_f + 25 and (ru_l - ru_f) <= 12
    and sn_f >= 0 and sn_max <= sn_f + 8 and (sn_l - sn_f) <= 4)
  print(string.format("[TEST:GEOM] revive_steady rem=%s->%s ru=%d/%d/%d sn=%d/%d/%d",
    tostring(f.rem), tostring(l.rem), ru_f, ru_max, ru_l, sn_f, sn_max, sn_l))
end)

TF.runAsync(runner, steps, {
  auto_chain = true, safety_timeout_s = 100, call_finish = false,
  on_finish = function(r)
    if listener ~= nil then pcall(function() listener:dispose() end) end
    listener, watch.active, watch.skill = nil, false, nil
    print(string.format("[TEST:GEOM] core_suite steps=%d pass=%d fail=%d", #steps, r.passed, r.failed))
    pcall(function() TF.screenshot("core_live_final") end)
    r:finish()
  end,
})
