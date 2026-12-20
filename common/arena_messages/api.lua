-- 双端共享的协议版本、通道与安全编解码，不依赖任何引擎全局。
local Protocol = require("common.arena_messages.protocol")

return {
  Protocol = Protocol,
}
