-- 客户端视觉反馈门面：仅导出纯 Lua 配置、外观与渲染描述能力，不直接访问引擎。
local Appearance = require("client.arena_view.appearance")
local ArenaView = require("client.arena_view.arena_view")
local EntityModel = require("client.arena_view.entity_model")
local Model = require("client.arena_view.model")
local Renderer = require("client.arena_view.renderer")
local VisualConfig = require("client.arena_view.visual_config")

return {
  Appearance = Appearance,
  ArenaView = ArenaView,
  Config = VisualConfig,
  EntityModel = EntityModel,
  Model = Model,
  Renderer = Renderer,
}
