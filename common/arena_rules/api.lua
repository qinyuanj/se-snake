-- 双端共享的纯 Lua 配置与公式，不依赖任何引擎全局。
local Config = require("common.arena_rules.config")
local Formulas = require("common.arena_rules.formulas")
local AccountToken = require("common.arena_rules.account_token")
local DevConfig = require("common.arena_rules.dev_config")

return {
  Config = Config,
  Formulas = Formulas,
  AccountToken = AccountToken,
  DevConfig = DevConfig,
}
