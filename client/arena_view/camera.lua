-- 客户端相机目标：约 55° 俯视跟随本地蛇头，视距随体型倍率平滑拉远以覆盖投掷落点。
local Kernel = require("common.arena_rules.api")
local ReadOnly = require("client.arena_view.read_only")

local Config = Kernel.Config
local PITCH_DEG = Config.CAMERA.PITCH_DEG
local PITCH_RAD = PITCH_DEG * math.pi / 180
-- 55° 俯视基准视距需覆盖 20 m 投掷落点，并为蛇体直径留出双倍余量。
local BASE_VISIBLE_REACH_M = Config.SKILLS.InkBomb.CAST_DISTANCE_M + Config.SNAKE.BASE_DIAMETER_M * 2
local BASE_DISTANCE_M = BASE_VISIBLE_REACH_M / math.cos(PITCH_RAD)
local SIZE_DISTANCE_GAIN = 0.25
local DISTANCE_SMOOTHING_RATE_PER_S = 6
local SNAP_EPSILON_M = 1e-4

---@class ClientArenaCamera
---@field _backing table
---@field _view table
---@field _ever_followed boolean
local Camera = {}
Camera.__index = Camera

Camera.PITCH_DEG = PITCH_DEG
Camera.BASE_DISTANCE_M = BASE_DISTANCE_M
Camera.SIZE_DISTANCE_GAIN = SIZE_DISTANCE_GAIN
Camera.DISTANCE_SMOOTHING_RATE_PER_S = DISTANCE_SMOOTHING_RATE_PER_S
Camera.SNAP_EPSILON_M = SNAP_EPSILON_M

function Camera.target_distance_m(size_scale)
  local scale = size_scale
  if type(scale) ~= "number"
    or scale ~= scale
    or scale == math.huge
    or scale < 1
  then
    scale = 1
  end
  return BASE_DISTANCE_M * (1 + (scale - 1) * SIZE_DISTANCE_GAIN)
end

---@return ClientArenaCamera
function Camera.new()
  local backing = {
    pitch_deg = PITCH_DEG,
    x_m = 0,
    y_m = 0,
    distance_m = BASE_DISTANCE_M,
    target_distance_m = BASE_DISTANCE_M,
    size_scale = 1,
    has_target = false,
    entity_id = nil,
  }
  return setmetatable({
    _backing = backing,
    _view = ReadOnly.wrap(backing),
    _ever_followed = false,
  }, Camera)
end

function Camera:follow(entity_id, x_m, y_m, size_scale)
  local backing = self._backing
  backing.entity_id = entity_id
  backing.x_m = x_m
  backing.y_m = y_m
  backing.size_scale = size_scale
  backing.has_target = true
  local target_distance_m = Camera.target_distance_m(size_scale)
  backing.target_distance_m = target_distance_m
  if not self._ever_followed then
    self._ever_followed = true
    backing.distance_m = target_distance_m
  end
end

function Camera:lose_target()
  local backing = self._backing
  backing.has_target = false
  backing.entity_id = nil
end

function Camera:advance(delta_seconds)
  local backing = self._backing
  if type(delta_seconds) ~= "number"
    or delta_seconds ~= delta_seconds
    or delta_seconds <= 0
    or delta_seconds == math.huge
  then
    return backing.distance_m
  end
  local target = backing.target_distance_m
  local current = backing.distance_m
  local alpha = 1 - math.exp(-DISTANCE_SMOOTHING_RATE_PER_S * delta_seconds)
  local next_distance = current + (target - current) * alpha
  if math.abs(target - next_distance) < SNAP_EPSILON_M then
    next_distance = target
  end
  backing.distance_m = next_distance
  return next_distance
end

function Camera:view()
  return self._view
end

return Camera
