-- 离线假渲染工厂：记录渲染描述的创建、更新与销毁，供视觉生命周期测试观察。
local function copy_value(value)
  if type(value) ~= "table" then return value end
  local copy = {}
  for key, item in pairs(value) do copy[key] = copy_value(item) end
  return copy
end

local function assert_readonly_descriptor(descriptor)
  local ok = pcall(function() descriptor.read_only_probe = true end)
  assert.is_false(ok, "注入工厂收到的渲染描述必须只读")
  return not ok
end

local FakeHandle = {}
FakeHandle.__index = FakeHandle

function FakeHandle:update(descriptor)
  local rec, owner = self.record, self.owner
  if owner.assert_read_only and assert_readonly_descriptor(descriptor) then
    rec.read_only_update_count = rec.read_only_update_count + 1
  end
  rec.descriptor = copy_value(descriptor)
  rec.update_count, owner.update_count = rec.update_count + 1, owner.update_count + 1
end

function FakeHandle:destroy()
  local rec, owner = self.record, self.owner
  rec.destroy_attempt_count = rec.destroy_attempt_count + 1
  if rec.destroy_error ~= nil then
    local err = rec.destroy_error
    rec.destroy_error = nil
    error(err)
  end
  if rec.destroyed then return end
  rec.destroyed, rec.active = true, false
  owner.destroy_count, owner.active_count = owner.destroy_count + 1, owner.active_count - 1
end

local Factory = {}
Factory.__index = Factory

function Factory.new(opts)
  return setmetatable({
    assert_read_only = opts ~= nil and opts.assert_read_only == true, records = {}, order = {},
    create_count = 0, update_count = 0, destroy_count = 0, active_count = 0,
  }, Factory)
end

function Factory:create(descriptor)
  if self.assert_read_only then assert_readonly_descriptor(descriptor) end
  local rec = {
    id = descriptor.id, descriptor = copy_value(descriptor), update_count = 0, read_only_update_count = 0,
    destroy_attempt_count = 0, destroyed = false, active = true,
  }
  self.records[descriptor.id], self.order[#self.order + 1] = rec, rec
  self.create_count, self.active_count = self.create_count + 1, self.active_count + 1
  return setmetatable({ record = rec, owner = self }, FakeHandle)
end

function Factory:active_records(kind)
  local result = {}
  for i = 1, #self.order do
    local r = self.order[i]
    if r.active and (kind == nil or r.descriptor.kind == kind) then result[#result + 1] = r end
  end
  return result
end

function Factory:find_active(kind)
  local records = self:active_records(kind)
  assert.are.equal(1, #records, "应恰有一个活跃渲染描述: " .. tostring(kind))
  return records[1]
end

return Factory
