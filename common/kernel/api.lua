-- 双端共享的纯 Lua 配置与公式，不依赖任何引擎全局。
local Config = require("common.kernel.config")
local Formulas = require("common.kernel.formulas")
local AccountToken = require("common.kernel.account_token")

return {
  Config = Config,
  Formulas = Formulas,
  AccountToken = AccountToken,
}
