local FakeWorld = {}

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
