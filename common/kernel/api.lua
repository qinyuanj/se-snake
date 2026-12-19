-- 双端共享的纯 Lua 配置，不依赖任何引擎全局。
local Config = {
  TICK_RATE = 30,
  EVENTS = {
    GM = "Snake_GM",
  },
}

return {
  Config = Config,
}
