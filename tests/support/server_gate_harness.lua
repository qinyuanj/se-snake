-- 受支持的 owner 层端口契约测试端口：仅供直接验证 Persistence/Purchase/Transactions 的端口契约测试使用，
-- 不是生产门面（生产门面为 server.gate.api，仅导出 Host）；单测绕过 api 深引由本支撑层集中承载。
local Persistence = require("server.gate.persistence")
local Purchase = require("server.gate.purchase")
local Transactions = require("server.gate.transactions")

return {
  Persistence = Persistence,
  Purchase = Purchase,
  Transactions = Transactions,
}
