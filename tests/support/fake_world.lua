local ArenaConfig = require("client.arena_view.api").Config

local FakeWorld = {}

local function copy_rgb(color)
  if type(color) ~= "table" then
    return { r = 255, g = 255, b = 255 }
  end
  return { r = color.r, g = color.g, b = color.b }
end

local function install_render_unit(world, values)
  local store = {
    unit_type = "RenderUnit",
    values = values,
    mesh_attempts = {},
    mesh_id = nil,
    RenderMeshId = nil,
    SkinId = "",
    Size = { x = 1, y = 1, z = 1 },
    color_calls = {},
    destroyed = false,
    destroy_calls = 0,
    Position = values.Position,
    Scale = values.Scale or { x = 1, y = 1, z = 1 },
    ModelVisible = values.ModelVisible,
    ModelAlpha = values.ModelAlpha or 1,
    UseSkinList = false,
    ModelColor1 = copy_rgb(values.ModelColor1 or { r = 247, g = 161, b = 161 }),
    model_color1_writes = 0,
    ModelColor2 = { r = 255, g = 255, b = 255 },
    ModelColor3 = { r = 255, g = 255, b = 255 },
    ModelColor4 = { r = 255, g = 255, b = 255 },
    rendered_color1 = copy_rgb(values.ModelColor1 or { r = 247, g = 161, b = 161 }),
    rendered_alpha = values.ModelAlpha or 1,
    default_tint1 = { r = 247, g = 161, b = 161 },
    secondary_slot_writes = 0,
  }

  local function update_size()
    local spec = ArenaConfig.MESH_SPECS and ArenaConfig.MESH_SPECS[store.RenderMeshId] or nil
    local base = spec and spec.size or { x = 1, y = 1, z = 1 }
    local scale = store.Scale or { x = 1, y = 1, z = 1 }
    store.Size = {
      x = base.x * (scale.x or 0),
      y = base.y * (scale.y or 0),
      z = base.z * (scale.z or 0),
    }
  end

  function store.SetRenderMeshWithDefaultSkin(_, mesh_id)
    store.mesh_attempts[#store.mesh_attempts + 1] = mesh_id
    if world.fail_meshes[mesh_id] then
      error("missing mesh: " .. tostring(mesh_id))
    end
    store.mesh_id = mesh_id
    store.RenderMeshId = mesh_id
    if world.missing_skin_meshes and world.missing_skin_meshes[mesh_id] then
      store.SkinId = "official://skin/0"
      store.default_tint1 = { r = 255, g = 255, b = 255 }
      store.ModelColor1 = copy_rgb(store.default_tint1)
      store.rendered_color1 = copy_rgb(store.default_tint1)
      store.Size = { x = 1, y = 1, z = 1 }
      return true
    end
    local spec = ArenaConfig.MESH_SPECS and ArenaConfig.MESH_SPECS[mesh_id] or nil
    store.SkinId = (spec and spec.skin) or ("fake://skin/" .. tostring(mesh_id))
    store.default_tint1 = copy_rgb(spec and spec.tint1 or { r = 255, g = 255, b = 255 })
    store.ModelColor1 = copy_rgb(store.default_tint1)
    store.rendered_color1 = copy_rgb(store.default_tint1)
    update_size()
    return true
  end

  function store.SetSlotModelColor(_, slot, color_index, color)
    store.color_calls[#store.color_calls + 1] = {
      slot = slot,
      color_index = color_index,
      color = color,
    }
  end

  function store.Destroy()
    store.destroy_calls = store.destroy_calls + 1
    if not store.destroyed then
      store.destroyed = true
      world.destroy_count = world.destroy_count + 1
    end
  end

  update_size()
  local proxy = {}
  return setmetatable(proxy, {
    __index = function(_, key)
      if world.on_read ~= nil then
        world.on_read(proxy, key)
      end
      return store[key]
    end,
    __newindex = function(_, key, value)
      if world.on_write ~= nil then
        world.on_write(proxy, key, value)
      end
      store[key] = value
      if key == "ModelColor1" then
        store.model_color1_writes = store.model_color1_writes + 1
        store.rendered_color1 = value
      elseif key == "ModelColor2" or key == "ModelColor3" or key == "ModelColor4" then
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

-- options.vector3_class_name 可选：设置后通过 FakeHost:tag_engine_type 标记生成的向量类名，
-- 向量本身仍是可写 .x/.y/.z 的普通 table。
function FakeWorld.install(fake, options)
  options = options or {}
  local vector3_class_name = options.vector3_class_name
  fake.enums.SkinSlotIndex = { ALL = 0, SLOT_1 = 1 }
  fake.enums.ModelColorIndex = { MODEL_COLOR_1 = 1 }
  local world = {
    created = {},
    destroy_count = 0,
    vector3_calls = 0,
    color3_calls = 0,
    cframe_lookalong_calls = 0,
    fail_meshes = {},
    missing_skin_meshes = {},
    camera = {
      Mode = nil,
      Pitch = 0,
      Distance = 0,
      Focus = nil,
      Position = nil,
      CFrame = nil,
    },
  }
  local previous_world = _G.World
  local previous_vector3 = _G.Vector3
  local previous_color3 = _G.Color3
  local previous_cframe = _G.CFrame
  _G.Vector3 = {
    New = function(x, y, z)
      world.vector3_calls = world.vector3_calls + 1
      local vec = { x = x, y = y, z = z }
      if vector3_class_name ~= nil and fake ~= nil and fake.tag_engine_type ~= nil then
        fake:tag_engine_type(vec, vector3_class_name)
      end
      return vec
    end,
  }
  _G.Color3 = {
    FromRGB = function(r, g, b)
      world.color3_calls = world.color3_calls + 1
      return { r = r, g = g, b = b }
    end,
  }
  _G.CFrame = {
    LookAlong = function(position, direction, up)
      world.cframe_lookalong_calls = world.cframe_lookalong_calls + 1
      return { position = position, direction = direction, up = up }
    end,
  }
  _G.World = {
    CurrentCamera = world.camera,
    CreateUnit = function(_, unit_type, values)
      values = values or {}
      if unit_type == "RenderUnit" then
        local unit = install_render_unit(world, values)
        world.created[#world.created + 1] = unit
        return unit
      end
      local unit = {
        unit_type = unit_type,
        values = values,
        mesh_attempts = {},
        mesh_id = nil,
        color_calls = {},
        destroyed = false,
        destroy_calls = 0,
        Position = values.Position,
        Scale = values.Scale,
        ModelVisible = values.ModelVisible,
        ModelAlpha = 1,
        UseSkinList = false,
        ModelColor1 = { r = 247, g = 161, b = 161 },
      }
      function unit:SetRenderMeshWithDefaultSkin(mesh_id)
        self.mesh_attempts[#self.mesh_attempts + 1] = mesh_id
        if world.fail_meshes[mesh_id] then
          error("missing mesh: " .. tostring(mesh_id))
        end
        self.mesh_id = mesh_id
      end
      function unit:SetSlotModelColor(slot, color_index, color)
        self.color_calls[#self.color_calls + 1] = {
          slot = slot,
          color_index = color_index,
          color = color,
        }
      end
      function unit:Destroy()
        self.destroy_calls = self.destroy_calls + 1
        if not self.destroyed then
          self.destroyed = true
          world.destroy_count = world.destroy_count + 1
        end
      end
      world.created[#world.created + 1] = unit
      return unit
    end,
  }
  local function restore()
    _G.World = previous_world
    _G.Vector3 = previous_vector3
    _G.Color3 = previous_color3
    _G.CFrame = previous_cframe
  end
  return world, restore
end

return FakeWorld
