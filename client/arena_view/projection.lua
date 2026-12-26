-- 战场视图内部投影与相机目标：消费归一化快照，原地写入单份只读插值视图与 55° 俯视跟随相机。
-- 上游 validate_message / decode 已为每条快照递归新建行表，插值槽直接持有其行引用而不二次深拷贝。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol

local Formulas, Config, freeze = Kernel.Formulas, Kernel.Config, Kernel.freeze
local ERRORS, TWO_PI, TICK_RATE, EMPTY = Protocol.ERRORS, math.pi * 2, Config.TICK_RATE, {}
local RO_PREFIX, PITCH_DEG = "视觉反馈只读视图，禁止修改字段: ", Config.CAMERA.PITCH_DEG
-- 55° 俯视基准视距需覆盖 20 m 投掷落点，并为蛇体直径留出双倍余量。
local BASE_DISTANCE_M = (Config.SKILLS.InkBomb.CAST_DISTANCE_M + Config.SNAKE.BASE_DIAMETER_M * 2)
  / math.cos(PITCH_DEG * math.pi / 180)
local SIZE_DISTANCE_GAIN, DISTANCE_SMOOTHING_RATE_PER_S, SNAP_EPSILON_M = 0.25, 6, 1e-4

local UPGRADE_KEYS = {}
for _, key in pairs(Protocol.UPGRADES) do UPGRADE_KEYS[#UPGRADE_KEYS + 1] = key end
table.sort(UPGRADE_KEYS)

local LP_FIELDS = {
  "entity_id", "account_id", "gold_beans", "paradise_coins", "lifetime_revive_count", "session_revive_count",
}
local SHOP_ITEM_FIELDS = { "level", "max_level", "price_gold_beans", "at_max_level", "unavailable" }
local REVIVE_FIELDS = { "death_x_m", "death_y_m", "remaining_ticks", "total_ticks" }
local SNAKE_FIELDS = { "entity_id", "kind", "account_id", "color_index", "score", "held_skill", "leaving" }
local ATTR_FIELDS = { "speed_tier", "size_tier", "magnet_tier" }
local BUFF_FIELDS = {
  "speed_boots_ticks", "giantize_ticks", "vacuum_ticks", "golden_bell_ticks", "protection_ticks", "mud_slowed",
}
local PICKUP_FIELDS = { "entity_id", "pickup_kind", "pool", "expires_in_ticks", "cooldown_entity_id", "cooldown_ticks" }

local function ro(t)
  return freeze(t, RO_PREFIX, true)
end

local function clamp(value, lower, upper)
  if value < lower then return lower end
  if value > upper then return upper end
  return value
end

local function is_valid_dt(dt)
  return type(dt) == "number" and dt == dt and dt > 0 and dt ~= math.huge
end

local function copy_or_clear(dst, src, fields)
  if src ~= nil then
    for i = 1, #fields do dst[fields[i]] = src[fields[i]] end
  else
    for i = 1, #fields do dst[fields[i]] = nil end
  end
end

local function index_by_id(list, map)
  for id in pairs(map) do map[id] = nil end
  for i = 1, #list do map[list[i].entity_id] = list[i] end
end

local function sync_local_player(record, source)
  local backing = record.backing
  copy_or_clear(backing, source, LP_FIELDS)
  copy_or_clear(record.upgrades_backing, source ~= nil and source.upgrades or nil, UPGRADE_KEYS)
  local shop = source ~= nil and source.shop or nil
  for i = 1, #UPGRADE_KEYS do
    local key = UPGRADE_KEYS[i]
    local src, dst = shop ~= nil and shop[key] or nil, record.shop_item_backings[key]
    copy_or_clear(dst, src, SHOP_ITEM_FIELDS)
    if src ~= nil then dst.unavailable = src.unavailable == true end
  end
  backing.shop = shop ~= nil and record.shop or nil
  local revive = source ~= nil and source.revive or nil
  copy_or_clear(record.revive_backing, revive, REVIVE_FIELDS)
  local mode_count = 0
  if revive ~= nil then
    local modes = revive.available_modes
    mode_count = #modes
    for i = 1, mode_count do record.modes_backing[i] = modes[i] end
  end
  for i = mode_count + 1, record.mode_count do record.modes_backing[i] = nil end
  record.mode_count = mode_count
  record.revive_backing.available_modes = revive ~= nil and record.modes or nil
  backing.revive = revive ~= nil and record.revive or nil
end

local function sync_out_list(out_list, view_backing, items, prev_by_id, prev_count, alpha, is_snake)
  local count = #items
  for i = 1, count do
    local to, out = items[i], out_list[i]
    if out == nil then
      if is_snake then
        local attr_b, buff_b, seg_v = {}, {}, {}
        local b = { attributes = ro(attr_b), buffs = ro(buff_b), segments = ro(seg_v) }
        out = {
          backing = b, view = ro(b), attr_backing = attr_b, buff_backing = buff_b,
          seg_backings = {}, seg_view_cache = {}, seg_views = seg_v, segment_count = 0,
        }
      else
        local b = {}
        out = { backing = b, view = ro(b) }
      end
      out_list[i] = out
    end
    local target = out.backing
    local from = prev_by_id ~= nil and prev_by_id[to.entity_id] or nil
    local interp = from ~= nil and alpha < 1
    if interp then
      target.x_m, target.y_m = from.x_m + (to.x_m - from.x_m) * alpha, from.y_m + (to.y_m - from.y_m) * alpha
    else
      target.x_m, target.y_m = to.x_m, to.y_m
    end
    if is_snake then
      copy_or_clear(target, to, SNAKE_FIELDS)
      copy_or_clear(out.attr_backing, to.attributes, ATTR_FIELDS)
      copy_or_clear(out.buff_backing, to.buffs, BUFF_FIELDS)
      if interp then
        local d_rad = (to.heading_rad - from.heading_rad + math.pi) % TWO_PI - math.pi
        target.heading_rad = (from.heading_rad + d_rad * alpha + math.pi) % TWO_PI - math.pi
      else
        target.heading_rad = to.heading_rad
      end
      local from_segs = interp and from.segments or nil
      local segs, seg_b, seg_cache, seg_v = to.segments, out.seg_backings, out.seg_view_cache, out.seg_views
      local seg_count = #segs
      for j = 1, seg_count do
        local sb = seg_b[j]
        if sb == nil then
          sb = { x_m = 0, y_m = 0 }
          seg_b[j], seg_cache[j] = sb, ro(sb)
        end
        seg_v[j] = seg_cache[j]
        local seg = segs[j]
        ---@type any
        local pseg = from_segs ~= nil and from_segs[j] or nil
        if pseg ~= nil then
          sb.x_m, sb.y_m = pseg.x_m + (seg.x_m - pseg.x_m) * alpha, pseg.y_m + (seg.y_m - pseg.y_m) * alpha
        else
          sb.x_m, sb.y_m = seg.x_m, seg.y_m
        end
      end
      for j = seg_count + 1, out.segment_count do seg_v[j] = nil end
      out.segment_count = seg_count
    else
      copy_or_clear(target, to, PICKUP_FIELDS)
    end
    view_backing[i] = out.view
  end
  for i = count + 1, prev_count do view_backing[i] = nil end
  return count
end

local function update_local_entity_id(self)
  local current, local_entity_id = self._curr, nil
  if current ~= nil then
    if self._local_player_present then local_entity_id = self._local_player.backing.entity_id end
    if local_entity_id == nil and self._local_account_id ~= nil then
      local snakes = current.snakes
      for i = 1, #snakes do
        if snakes[i].account_id == self._local_account_id then
          local_entity_id = snakes[i].entity_id
          break
        end
      end
    end
  end
  self._local_entity_id = local_entity_id
end

---@alias P1 { _cam_backing: table, _ever_followed: boolean, _latest_seq: integer?, _latest_tick: integer? }
---@alias P2 { _local_account_id: string?, _local_entity_id: integer?, _local_player: table, _render_tick: number? }
---@alias P3 { _local_player_present: boolean, _prev: table?, _curr: table?, _slot_a: table, _slot_b: table }
---@alias P4 { _view_backing: table, _view: table, _snakes_backing: table, _pickups_backing: table }
---@alias P5 { _out_snakes: table[], _out_pickups: table[], _out_snake_count: integer, _out_pickup_count: integer }
---@class ClientArenaProjection: P1, P2, P3, P4, P5
local Projection = {}
Projection.__index = Projection
Projection.ERRORS = { STALE_SNAPSHOT = "stale_snapshot" }

function Projection:_sample(delta_seconds)
  local current, view, render_tick, alpha = self._curr, self._view_backing, self._render_tick, 1
  if current == nil then
    render_tick, view.latest_tick, view.local_entity_id, view.local_player = nil, nil, nil, nil
  else
    render_tick = render_tick or current.tick
    if is_valid_dt(delta_seconds) and render_tick < current.tick then
      render_tick = math.min(render_tick + delta_seconds * TICK_RATE, current.tick)
      self._render_tick = render_tick
    end
    local previous = self._prev
    if previous ~= nil and current.tick > previous.tick then
      alpha = clamp((render_tick - previous.tick) / (current.tick - previous.tick), 0, 1)
    end
    view.latest_tick, view.local_entity_id = current.tick, self._local_entity_id
    view.local_player = self._local_player_present and self._local_player.view or nil
  end
  view.render_tick, view.alpha = render_tick, alpha

  local previous = current ~= nil and self._prev or nil
  local snake_count = sync_out_list(
    self._out_snakes, self._snakes_backing, current ~= nil and current.snakes or EMPTY,
    previous ~= nil and previous.snake_by_id or nil, self._out_snake_count, alpha, true
  )
  self._out_snake_count = snake_count
  self._out_pickup_count = sync_out_list(
    self._out_pickups, self._pickups_backing, current ~= nil and current.pickups or EMPTY,
    previous ~= nil and previous.pickup_by_id or nil, self._out_pickup_count, alpha, false
  )
  ---@type any
  local local_snake, local_entity_id, cam = nil, view.local_entity_id, self._cam_backing
  if local_entity_id ~= nil then
    for i = 1, snake_count do
      if self._snakes_backing[i].entity_id == local_entity_id then
        local_snake = self._snakes_backing[i]
        break
      end
    end
  end
  if local_snake ~= nil then
    local size_scale = Formulas.effectiveSizePercent(
      local_snake.attributes.size_tier, 0, local_snake.buffs.giantize_ticks > 0
    ) / 100
    local clamped = (type(size_scale) ~= "number" or size_scale ~= size_scale
      or size_scale == math.huge or size_scale < 1) and 1 or size_scale
    local target_dist = BASE_DISTANCE_M * (1 + (clamped - 1) * SIZE_DISTANCE_GAIN)
    cam.entity_id, cam.x_m, cam.y_m, cam.size_scale, cam.has_target =
      local_entity_id, local_snake.x_m, local_snake.y_m, size_scale, true
    cam.target_distance_m = target_dist
    if not self._ever_followed then self._ever_followed, cam.distance_m = true, target_dist end
  else
    cam.has_target, cam.entity_id = false, nil
  end
  if is_valid_dt(delta_seconds) then
    local target, cur = cam.target_distance_m, cam.distance_m
    local next_d = cur + (target - cur) * (1 - math.exp(-DISTANCE_SMOOTHING_RATE_PER_S * delta_seconds))
    cam.distance_m = math.abs(target - next_d) < SNAP_EPSILON_M and target or next_d
  end
  return render_tick or 0
end

---@param options table?
---@return ClientArenaProjection
function Projection.new(options)
  options = options or {}
  local shop_b, shop_items = {}, {}
  for i = 1, #UPGRADE_KEYS do
    local key, item_b = UPGRADE_KEYS[i], {}
    shop_items[key], shop_b[key] = item_b, ro(item_b)
  end
  local lp_b, upg_b, modes_b, rev_b, snakes_b, pickups_b = {}, {}, {}, {}, {}, {}
  lp_b.upgrades = ro(upg_b)
  local cam_b = {
    pitch_deg = PITCH_DEG, x_m = 0, y_m = 0, distance_m = BASE_DISTANCE_M,
    target_distance_m = BASE_DISTANCE_M, size_scale = 1, has_target = false, entity_id = nil,
  }
  local view_b = { alpha = 1, snakes = ro(snakes_b), pickups = ro(pickups_b), camera = ro(cam_b) }
  local self = setmetatable({
    _cam_backing = cam_b, _ever_followed = false, _local_account_id = options.local_account_id,
    _local_player_present = false, _out_snakes = {}, _out_pickups = {}, _out_snake_count = 0, _out_pickup_count = 0,
    _local_player = {
      backing = lp_b, view = ro(lp_b), upgrades_backing = upg_b, shop_item_backings = shop_items,
      shop = ro(shop_b), revive_backing = rev_b, revive = ro(rev_b),
      modes_backing = modes_b, modes = ro(modes_b), mode_count = 0,
    },
    _slot_a = { tick = 0, seq = 0, snakes = EMPTY, pickups = EMPTY, snake_by_id = {}, pickup_by_id = {} },
    _slot_b = { tick = 0, seq = 0, snakes = EMPTY, pickups = EMPTY, snake_by_id = {}, pickup_by_id = {} },
    _view_backing = view_b, _view = ro(view_b), _snakes_backing = snakes_b, _pickups_backing = pickups_b,
  }, Projection)
  self:_sample(0)
  return self
end

---@param message table
---@return boolean, string?, table?
function Projection:receive_message(message)
  local normalized, error_code = Protocol.validate_message(message)
  if normalized == nil then return false, error_code end
  return self:receive_normalized_message(normalized)
end

---@param msg table
---@return boolean, string?, table?
function Projection:receive_normalized_message(msg)
  if type(msg) ~= "table" then return false, ERRORS.INVALID_PAYLOAD end
  if msg.channel ~= Protocol.CHANNELS.SNAPSHOT then return false, ERRORS.CHANNEL_MISMATCH end
  if msg.type ~= Protocol.MESSAGE_TYPES.SNAPSHOT then return false, ERRORS.INVALID_PAYLOAD end
  if (self._latest_seq ~= nil and msg.seq <= self._latest_seq)
    or (self._latest_tick ~= nil and msg.tick <= self._latest_tick)
  then
    return false, Projection.ERRORS.STALE_SNAPSHOT
  end
  local current = self._curr
  local target = current == self._slot_a and self._slot_b or self._slot_a
  target.tick, target.seq, target.snakes, target.pickups = msg.tick, msg.seq, msg.snakes, msg.pickups
  index_by_id(msg.snakes, target.snake_by_id)
  index_by_id(msg.pickups, target.pickup_by_id)
  if current == nil then
    self._curr, self._render_tick = target, msg.tick
  else
    self._prev, self._curr, self._render_tick = current, target, clamp(self._render_tick, current.tick, target.tick)
  end
  local has_local = msg.local_player ~= nil
  if has_local or self._local_player_present then sync_local_player(self._local_player, msg.local_player) end
  self._local_player_present, self._latest_seq, self._latest_tick = has_local, msg.seq, msg.tick
  update_local_entity_id(self)
  self:_sample(0)
  return true, nil, msg
end

---@param delta_seconds number
---@return number
function Projection:advance(delta_seconds)
  return self:_sample(delta_seconds)
end

---@return table
function Projection:view()
  return self._view
end

---@param account_id string?
function Projection:set_local_account_id(account_id)
  self._local_account_id = account_id
  update_local_entity_id(self)
  self:_sample(0)
end

return Projection
