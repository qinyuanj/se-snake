local NoAllocHandle = {}
NoAllocHandle.__index = NoAllocHandle

function NoAllocHandle:update()
  self.update_count = self.update_count + 1
  self.owner.update_count = self.owner.update_count + 1
end

function NoAllocHandle:destroy()
  if self.destroyed then
    return
  end
  self.destroyed = true
  self.owner.active_count = self.owner.active_count - 1
  self.owner.destroy_count = self.owner.destroy_count + 1
end

local NoAllocVisualFactory = {}
NoAllocVisualFactory.__index = NoAllocVisualFactory

function NoAllocVisualFactory.new()
  return setmetatable({
    create_count = 0,
    update_count = 0,
    destroy_count = 0,
    active_count = 0,
  }, NoAllocVisualFactory)
end

function NoAllocVisualFactory:create()
  self.create_count = self.create_count + 1
  self.active_count = self.active_count + 1
  return setmetatable({
    owner = self,
    update_count = 0,
    destroyed = false,
  }, NoAllocHandle)
end

return NoAllocVisualFactory
