-- 双端共享的协议版本与通道定义，不依赖任何引擎全局。
local Protocol = {
  VERSION = 1,
  CHANNELS = {},
}

return {
  Protocol = Protocol,
}
