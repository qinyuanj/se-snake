-- 客户端视觉反馈门面：仅导出纯 Lua 配置、外观与渲染描述能力，不直接访问引擎。
local Appearance = require("client.feedback.appearance")
local EntityModel = require("client.feedback.entity_model")
local Model = require("client.feedback.model")
local Renderer = require("client.feedback.renderer")
local VisualConfig = require("client.feedback.visual_config")

return {
  Appearance = Appearance,
  Config = VisualConfig,
  EntityModel = EntityModel,
  Model = Model,
  Renderer = Renderer,
}
