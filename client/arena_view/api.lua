-- 客户端战场视图门面：仅导出会话型深视图与共享视觉配置，不直接访问引擎。
local ArenaView = require("client.arena_view.arena_view")
local VisualConfig = require("client.arena_view.visual_config")

return {
  ArenaView = ArenaView,
  Config = VisualConfig,
}
