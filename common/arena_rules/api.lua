-- 双端共享的纯 Lua 配置、公式与只读冻结工具，不依赖任何引擎全局。
local ConfigMod = require("common.arena_rules.config")
local Formulas = require("common.arena_rules.formulas")
local DevConfig = require("common.arena_rules.dev_config")

return {
  Config = ConfigMod.Config,
  Formulas = Formulas,
  AccountToken = ConfigMod.AccountToken,
  DevConfig = DevConfig,
  freeze = ConfigMod.freeze,
}
