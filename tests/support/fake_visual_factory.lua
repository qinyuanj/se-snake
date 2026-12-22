-- 离线假渲染工厂：记录渲染描述的创建、更新与销毁，供视觉反馈生命周期测试观察外部行为。
local function copy_value(value)
  if type(value) ~= "table" then
    return value
  end
  local copy = {}
  for key, item in pairs(value) do
    copy[key] = copy_value(item)
  end
  return copy
end

local FakeHandle = {}
FakeHandle.__index = FakeHandle

function FakeHandle:update(descriptor)
  if self.owner.assert_read_only then
    local ok = pcall(function()
      descriptor.read_only_probe = true
    end)
    if not ok then
      self.record.read_only_update_count = self.record.read_only_update_count + 1
    end
    assert.is_false(ok, "注入工厂收到的渲染描述必须只读")
  end
  self.record.descriptor = copy_value(descriptor)
  self.record.update_count = self.record.update_count + 1
  self.owner.update_count = self.owner.update_count + 1
end

function FakeHandle:destroy()
  self.record.destroy_attempt_count = self.record.destroy_attempt_count + 1
  if self.record.destroy_error ~= nil then
    local destroy_error = self.record.destroy_error
    self.record.destroy_error = nil
    error(destroy_error)
  end
  if self.record.destroyed then
    return
  end
  self.record.destroyed = true
  self.record.active = false
  self.owner.destroy_count = self.owner.destroy_count + 1
  self.owner.active_count = self.owner.active_count - 1
end

local FakeVisualFactory = {}
FakeVisualFactory.__index = FakeVisualFactory

function FakeVisualFactory.new(options)
  options = options or {}
  return setmetatable({
    assert_read_only = options.assert_read_only == true,
    records = {},
    order = {},
    create_count = 0,
    update_count = 0,
    destroy_count = 0,
    active_count = 0,
  }, FakeVisualFactory)
end

function FakeVisualFactory:create(descriptor)
  if self.assert_read_only then
    local ok = pcall(function()
      descriptor.read_only_probe = true
    end)
    assert.is_false(ok, "注入工厂收到的渲染描述必须只读")
  end
  local record = {
    id = descriptor.id,
    descriptor = copy_value(descriptor),
    update_count = 0,
    read_only_update_count = 0,
    destroy_attempt_count = 0,
    destroyed = false,
    active = true,
  }
  self.records[descriptor.id] = record
  self.order[#self.order + 1] = record
  self.create_count = self.create_count + 1
  self.active_count = self.active_count + 1
  return setmetatable({ record = record, owner = self }, FakeHandle)
end

function FakeVisualFactory:active_records(kind)
  local result = {}
  for i = 1, #self.order do
    local record = self.order[i]
    if record.active and (kind == nil or record.descriptor.kind == kind) then
      result[#result + 1] = record
    end
  end
  return result
end

function FakeVisualFactory:find_active(kind)
  local records = self:active_records(kind)
  assert.are.equal(1, #records, "应恰有一个活跃渲染描述: " .. tostring(kind))
  return records[1]
end

return FakeVisualFactory
