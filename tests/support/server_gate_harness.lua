-- 受支持的 owner 层测试支撑端口：向持久化端口契约测试转发 Persistence，
-- 并向离线宿主与单测转发正式商品目录真源（不是生产门面，生产门面为 server.gate.api）。
local Persistence = require("server.gate.persistence")
local GoodsCatalog = require("server.gate.goods_catalog")

return {
  Persistence = Persistence,
  GoodsCatalog = GoodsCatalog,
}
