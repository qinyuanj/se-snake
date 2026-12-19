local spoke = require("common.packages.spoke.api")

-- 静态作用域只执行一次初始化块，随后立即释放闭包引用。
local StaticScope = spoke.Epoch.extend("StaticScope", {
  auto_arm_tick_after_init = false,
  constructor = function(self, block)
    if block ~= nil and type(block) ~= "function" then
      error("StaticScope.new expects a block function", 2)
    end
    self._block = block
  end,
  init = function(self, s)
    local block = self._block
    self._block = nil
    if block ~= nil then
      block(s)
    end
    return nil
  end,
})

local Host = {
  StaticScope = StaticScope,
}

-- 宿主编排挂载入口，骨架阶段不访问引擎全局。
function Host.mount()
end

-- 宿主编排释放入口，骨架阶段不持有运行期资源。
function Host.dispose()
end

return Host
