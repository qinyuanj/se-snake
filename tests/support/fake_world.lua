-- 客户端离线引擎桩：提供 3D RenderUnit、EUI 与完整引擎三套入口（静态 _G.* 读写）。
local ArenaConfig = require("client.arena_view.api").Config
local Signal = require("tests.support.fake_services").Signal

local FakeWorld = {}
local WHITE_RGB, DEFAULT_TINT = { r = 255, g = 255, b = 255 }, { r = 247, g = 161, b = 161 }
local SECONDARY_COLORS = { ModelColor2 = true, ModelColor3 = true, ModelColor4 = true }

local function copy_rgb(c)
  c = type(c) == "table" and c or WHITE_RGB
  return { r = c.r, g = c.g, b = c.b }
end

local function copy_fields(values, extra)
  local out = extra or {}
  if type(values) == "table" then
    for k, v in pairs(values) do out[k] = v end
  end
  return out
end

local function ctor(keys, tbl, field, fake, tag)
  return function(...)
    if tbl ~= nil and field ~= nil then tbl[field] = (tbl[field] or 0) + 1 end
    local out = {}
    for i = 1, #keys do out[keys[i]] = select(i, ...) end
    if tag ~= nil and fake ~= nil and fake.tag_engine_type ~= nil then fake:tag_engine_type(out, tag) end
    return out
  end
end

local function make_math_ctors(tbl, fake, vec3_class)
  return {
    Vector2 = { New = ctor({ "x", "y" }, tbl, "vector2_calls") },
    Vector3 = { New = ctor({ "x", "y", "z" }, tbl, "vector3_calls", fake, vec3_class) },
    Vector4 = { New = ctor({ "x", "y", "z", "w" }) },
    Color = { New = ctor({ "r", "g", "b", "a" }) },
    Color3 = { FromRGB = ctor({ "r", "g", "b" }) },
    CFrame = { LookAlong = ctor({ "position", "direction", "up" }, tbl, "cframe_lookalong_calls") },
  }
end

local function default_ui_enums(fake)
  local cur = (fake ~= nil and fake.enums ~= nil and fake.enums.CurrencyType) or { GALLERY = 0, GOLD = 1 }
  return {
    SkinSlotIndex = { ALL = 0, SLOT_1 = 0 }, ModelColorIndex = { MODEL_COLOR_1 = 1 }, CurrencyType = cur,
    CameraMode = { NONE = 0, EGGY = 1, SCRIPTABLE = 2, FOLLOW = 3 },
    TextFontType = { YUANTI_REGULAR = "regular", YUANTI_BOLD = "bold" },
    EUITextHorizontalAlignment = { Left = 0, Center = 1, Right = 2 },
    EUITextVerticalAlignment = { Top = 0, Center = 1, Bottom = 2 },
  }
end

local function make_unit(unit_type, values, world, is_engine, on_mesh)
  local cc = {}
  local u = copy_fields(values, {
    unit_type = unit_type, values = values, mesh_attempts = {}, color_calls = cc, destroyed = false,
    destroy_calls = 0, ModelAlpha = values.ModelAlpha or 1, UseSkinList = false,
    ModelColor1 = copy_rgb(values.ModelColor1 or DEFAULT_TINT),
  })

  function u.SetSlotModelColor(_, s, i, c) cc[#cc + 1] = { slot = s, color_index = i, color = c } end

  function u.Destroy()
    u.destroy_calls = u.destroy_calls + 1
    if not u.destroyed then
      u.destroyed = true
      if world ~= nil then world.destroy_count = world.destroy_count + 1 end
    end
  end

  function u.SetRenderMeshWithDefaultSkin(_, mesh_id)
    u.mesh_attempts[#u.mesh_attempts + 1] = mesh_id
    if world ~= nil and world.fail_meshes[mesh_id] then error("missing mesh: " .. tostring(mesh_id)) end
    u.mesh_id, u.RenderMeshId = mesh_id, mesh_id
    if on_mesh ~= nil then return on_mesh(u, mesh_id) end
    if is_engine then
      local ok = mesh_id ~= "custom://missing"
      u.SkinId = ok and ("fake://skin/" .. tostring(mesh_id)) or "official://skin/0"
      return ok
    end
  end

  return u
end

local function install_render_unit(world, values)
  local store

  local function update_size()
    local spec = ArenaConfig.MESH_SPECS and ArenaConfig.MESH_SPECS[store.RenderMeshId]
    local base, scale = spec and spec.size or { x = 1, y = 1, z = 1 }, store.Scale or { x = 1, y = 1, z = 1 }
    store.Size = { x = base.x * (scale.x or 0), y = base.y * (scale.y or 0), z = base.z * (scale.z or 0) }
  end

  local function on_mesh(_, mesh_id)
    local missing = world.missing_skin_meshes and world.missing_skin_meshes[mesh_id]
    local spec = not missing and ArenaConfig.MESH_SPECS and ArenaConfig.MESH_SPECS[mesh_id]
    store.SkinId = missing and "official://skin/0" or ((spec and spec.skin) or ("fake://skin/" .. tostring(mesh_id)))
    local tint = spec and spec.tint1 or WHITE_RGB
    store.default_tint1, store.ModelColor1, store.rendered_color1 = copy_rgb(tint), copy_rgb(tint), copy_rgb(tint)
    if missing then
      store.Size = { x = 1, y = 1, z = 1 }
    else
      update_size()
    end
    return true
  end

  store = make_unit("RenderUnit", values, world, false, on_mesh)
  store.RenderMeshId, store.SkinId, store.Size = nil, "", { x = 1, y = 1, z = 1 }
  store.Scale, store.model_color1_writes, store.secondary_slot_writes = values.Scale or { x = 1, y = 1, z = 1 }, 0, 0
  for k in pairs(SECONDARY_COLORS) do store[k] = copy_rgb(WHITE_RGB) end
  store.default_tint1, store.rendered_color1, store.rendered_alpha =
    copy_rgb(DEFAULT_TINT), copy_rgb(store.ModelColor1), store.ModelAlpha
  update_size()

  local proxy = {}
  return setmetatable(proxy, {
    __index = function(_, key)
      if world.on_read ~= nil then world.on_read(proxy, key) end
      return store[key]
    end,

    __newindex = function(_, key, value)
      if world.on_write ~= nil then world.on_write(proxy, key, value) end
      store[key] = value
      if key == "ModelColor1" then
        store.model_color1_writes, store.rendered_color1 = store.model_color1_writes + 1, value
      elseif SECONDARY_COLORS[key] then
        -- 实机约束：写槽 2~4 触发原生皮肤重载，把槽 1 重置为默认色。
        store.rendered_color1 = copy_rgb(store.default_tint1)
        store.secondary_slot_writes = store.secondary_slot_writes + 1
      elseif key == "ModelAlpha" then
        store.rendered_alpha = value
      elseif key == "Scale" then
        update_size()
      end
    end,
  })
end

local function make_eui_node(state, unit_type, values, wrap_writes)
  local n = copy_fields(values, {
    unit_type = unit_type, OnClicked = Signal.new(), OnValueChanged = Signal.new(),
    OnTouchBegan = Signal.new(), OnTouchMoved = Signal.new(), OnTouchEnded = Signal.new(),
  })
  n.Position, n.Size = n.Position or { x = 0, y = 0 }, n.Size or { x = 0, y = 0 }

  function n.fire_click() n.OnClicked:Fire() end

  function n.Destroy() n.destroyed = true end

  function n.RemoveFromParent() n.removed_from_parent, n.Parent, state.removed = true, nil, state.removed + 1 end

  local exposed = wrap_writes and setmetatable({}, {
    __index = n,
    __newindex = function(_, k, v)
      if state.on_write ~= nil then state.on_write(n.Name, k, v, n) end
      n[k] = v
    end,
  }) or n
  state.created[#state.created + 1] = exposed
  local name = values ~= nil and values.Name or nil
  if name ~= nil then
    state.by_name[name] = exposed
    if name == "joystick_move" then state.joysticks[#state.joysticks + 1] = exposed end
    if unit_type == "EUITextLabel" and type(name) == "string" and name:sub(-5) == "_text" and values.Parent ~= nil then
      state.buttons[#state.buttons + 1] = values.Parent
    end
  end
  return exposed
end

local UiState = {}
UiState.__index = UiState

function UiState:find(name, live_only)
  for i = 1, #self.created do
    local n = self.created[i]
    if n.Name == name and (not live_only or (not n.removed_from_parent and not n.destroyed)) then return n end
  end
  return nil
end

function UiState:find_live(name) return self:find(name, true) end

function UiState:require_node(name) return assert(self:find(name), "缺少宿主节点: " .. tostring(name)) end

local function make_ui_state(fake, opts, default_acc)
  if type(opts) == "table" and opts.x ~= nil and opts.y ~= nil then opts = { resolution = opts } end
  opts = opts or {}
  local root, res = { kind = "EUIRootNode" }, opts.resolution or { x = 1280, y = 720 }
  local gui = {
    EuiManager = {
      GetRootNode = function() return root end,

      GetDeviceResolution = function() return res end,
    },
  }
  local acc = opts.account_id
  if acc == nil then acc = default_acc end
  if acc == nil and fake.local_player ~= nil then
    fake.local_player.PlayerGui = gui
    if fake.players_service ~= nil then fake.players_service.LocalPlayer = fake.local_player end
  else
    fake.services.Players = { LocalPlayer = { UserId = acc or "acc-1", PlayerGui = gui } }
  end
  local created = {}
  return setmetatable({
    root = root, created = created, nodes = created, by_name = {}, buttons = {}, joysticks = {},
    removed = 0, vector2_calls = 0, resolution = res, on_write = opts.on_write,
  }, UiState), opts
end

-- 静态点号安装与 LIFO 恢复：仅保存并仅恢复 patch 中非 nil 的全局字段，严禁动态索引全局表。
local function apply_globals(mask, w, v2, v3, v4, c, c3, cf, en)
  if mask.World ~= nil then _G.World = w end
  if mask.Vector2 ~= nil then _G.Vector2 = v2 end
  if mask.Vector3 ~= nil then _G.Vector3 = v3 end
  if mask.Vector4 ~= nil then _G.Vector4 = v4 end
  if mask.Color ~= nil then _G.Color = c end
  if mask.Color3 ~= nil then _G.Color3 = c3 end
  if mask.CFrame ~= nil then _G.CFrame = cf end
  if mask.Enums ~= nil then _G.Enums = en end
end

local function install_globals(p, on_restore)
  local pw, pv2, pv3, pv4 = _G.World, _G.Vector2, _G.Vector3, _G.Vector4
  local pc, pc3, pcf, pen = _G.Color, _G.Color3, _G.CFrame, _G.Enums
  apply_globals(p, p.World, p.Vector2, p.Vector3, p.Vector4, p.Color, p.Color3, p.CFrame, p.Enums)
  return function()
    apply_globals(p, pw, pv2, pv3, pv4, pc, pc3, pcf, pen)
    if on_restore ~= nil then on_restore() end
  end
end

-- options.vector3_class_name 可选：设置后经 FakeHost:tag_engine_type 标记向量类名。
function FakeWorld.install(fake, options)
  options = options or {}
  fake.enums.SkinSlotIndex, fake.enums.ModelColorIndex = { ALL = 0, SLOT_1 = 1 }, { MODEL_COLOR_1 = 1 }
  local world = {
    created = {}, destroy_count = 0, vector3_calls = 0, cframe_lookalong_calls = 0,
    fail_meshes = {}, missing_skin_meshes = {}, camera = { Pitch = 0, Distance = 0 },
  }
  local c = make_math_ctors(world, fake, options.vector3_class_name)
  return world, install_globals({
    Vector3 = c.Vector3, Color3 = c.Color3, CFrame = c.CFrame,
    World = {
      CurrentCamera = world.camera,
      CreateUnit = function(_, ut, v)
        v = v or {}
        local u = ut == "RenderUnit" and install_render_unit(world, v) or make_unit(ut, v, world, false)
        world.created[#world.created + 1] = u
        return u
      end,
    },
  })
end

-- 安装 EUI 宿主桩（供面板宿主单测共用）；全部 _G 字段显式静态点号保存与恢复。
function FakeWorld.install_ui(fake, opts)
  local ui, cfg = make_ui_state(fake, opts, "acc-1")
  local c = make_math_ctors(ui, fake, nil)
  local patch = {
    Vector2 = c.Vector2, Color = c.Color,
    World = { CreateUnit = function(_, ut, v) return make_eui_node(ui, ut, v or {}, cfg.track_writes ~= false) end },
  }
  if cfg.with_enums ~= false then patch.Enums = default_ui_enums(fake) end
  return ui, install_globals(patch)
end

-- 安装 3D RenderUnit + EUI 完整引擎桩（供 real_engine_adapter_test 共用）。
function FakeWorld.install_engine(fake, opts)
  local state, cam = make_ui_state(fake, opts, nil), { Pitch = 0, Yaw = 0, Distance = 0, FieldOfView = 60 }
  state.camera, state.render_units, fake.services.World = cam, {}, { CurrentCamera = cam }
  local ctors = make_math_ctors(state, fake, nil)
  ctors.Enums = default_ui_enums(fake)
  ctors.World = {
    CurrentCamera = cam,
    CreateUnit = function(_, ut, v)
      if ut == "RenderUnit" then
        local u = make_unit(ut, v or {}, nil, true)
        state.render_units[#state.render_units + 1] = u
        return u
      end
      if type(ut) ~= "string" or ut:sub(1, 3) ~= "EUI" then return nil end
      return make_eui_node(state, ut, v or {}, false)
    end,
  }
  return state, install_globals(ctors, function() fake.services.World = nil end)
end

return FakeWorld
