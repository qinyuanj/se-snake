-- 开发期构建开关：生产构建恒为关闭，`lua tools/cli.lua deploy --dev` 只在宿主副本注入开启。
--
-- 门控语义（构建配置开关彻底关闭）：
--   1. GM_ENABLED 为 false 时，客户端不创建任何 GM 节点，服务端不注册 GM 桥接通道也不处理 GM 指令。
--   2. 生产环境不存在 GM 传输通道，普通玩家无法伪造 gm_command。
--   3. 本文件被双端共享，任何一端的开关值都来自同一份构建产物。
local DevConfig = {}

-- 生产构建保持 false；部署工具只在宿主副本把该行改写为 true。
---@type boolean
DevConfig.GM_ENABLED = false

-- 开发期 GM 专用传输通道名；不进入协议通道表，生产环境不会创建该 RemoteEvent。
DevConfig.GM_CHANNEL = "snake_gm_dev"

return DevConfig
