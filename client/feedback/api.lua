-- 客户端视觉反馈门面：仅导出纯 Lua 配置、外观与渲染描述能力，不直接访问引擎。
local Appearance = require("client.feedback.appearance")
local Model = require("client.feedback.model")
local Renderer = require("client.feedback.renderer")
local VisualConfig = require("client.feedback.visual_config")

return {
  Appearance = Appearance,
  Config = VisualConfig,
  Model = Model,
  Renderer = Renderer,
}
