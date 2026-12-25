# #31 真实引擎接入与试玩验收说明

## 环境与执行记录

- 仓库/分支：`D:\dev\github\se-snake100-wt\ticket-31`，`ticket/31`，起点 `5198b9aec8fc45b63a4f49b2997e1b0c9fe685ec`。
- 编辑器实例：`--editor-instance 41060`（`百人贪吃蛇大战`，`map_id = 6b25ec3e50507692e8741006`）。
- 部署命令（显式传入宿主工作区，不提交本机路径）：
  - `lua tools/cli.lua deploy`：`0 新增, 4 修改, 0 删除, 110 未变`，无删除风险。
  - `lua tools/cli.lua deploy --apply`：写入 4 文件；首次因试玩中 `MAP_SAVE_REJECTED`，停止试玩后再次执行得到 `validate: OK`、推送 4 个差异文件、`editor_verified=true`。
- 官方 API 核实：使用 `editor-cli docs search` 核实了 `Player.GetCustomEventSignal(eventName) -> Signal`、`Signal.Fire(args?)`、`RemoteEvent.New/FireServer/FireClient/FireAllClients/OnServerEvent/OnClientEvent`、`EUIButton.ButtonTextColor/ButtonNormalColor/OnClicked(player)`、`EUIJoystick.OnValueChanged(angle, distance)`、`CommodityService.GetGoodsInfo/ShowGoodsPurchasePanel/GoodsPurchaseCompleted`、`DataStoreService.GetDataStore/GetOrderedDataStore` 与 `Task.Spawn` 的签名、realm 和协程限制。

## 已验证画面与数据

### 1. `01-hud.png`（试玩会话 `288242a`）

- 路径：`docs/evidence/ticket-31/01-hud.png`，1166×874，engine 真实抓帧，digest `d7e1fd75...`。
- 画面事实：真实 3D 场景、左上 HUD（积分/蛇身节/速度/体型/吸收）、复活倒计时/三种复活入口、复活商城、排行榜（人屠榜/复活榜/平台榜单）、左下摇杆、右下技能按钮均已渲染。
- 该帧暴露并已修复的问题：
  - 复活面板与居中排行榜重叠：已在 `Bootstrap` 中增加榜单默认隐藏、可选切换，并在选色/复活期间自动让位；离线 UI 测试覆盖。
  - HUD 首行被平台左上角原生按钮遮挡：`HudPanel` 增加顶部安全区（`TOP_SAFE_INSET = 160`），截图 `02-color-select.png` 已确认生效。
- 该帧为修复前留存，用于记录问题与修复依据，不冒充修复后截图。

### 2. `02-color-select.png`（试玩会话 `46834dd`）

- 路径：`docs/evidence/ticket-31/02-color-select.png`，1166×874，engine 真实抓帧，digest `0cf765ce1c6c7ee0d83ec2d0f0ccff892351cfe2`。
- 画面事实：选色面板（标题“选择蛇体配色”、12 个颜色按钮、提示文案）真实显示；榜单已隐藏；HUD 已下移到顶部平台控件下方；右上“头顶技能”标题可见；真实 3D 地图与食物/角色场景可见。
- 客户端探针数据：EUI 根节点下共 187 个后代节点；可见按钮包含 12 个 `color_*_button` 与 `btn_cast_skill`；`color_title.Visible = true`、`leaderboard_title.Visible = false`、`revive_countdown_caption.Visible = false`、`stat_score_caption.Visible = true`；逻辑分辨率 `1920×1440`。
- 该帧暴露的问题：EUIButton 默认白底白字导致按钮文字不可读。已在 `EuiUiFactory:create_button` 设置 `ButtonTextColor` 为深色（28,32,44），但收口阶段未再启动新一轮试玩重拍，故“按钮可读性修复后截图”记为未覆盖项。

### 3. 日志与部署验证

- 会话 `46834dd`：`editor-cli --editor-instance 41060 log trace --play-session 46834dd --text` 输出 `errors: 0, warnings: 0`。
- 会话 `288242a`：此前已验证选色出生、投影收到 50 条蛇、真实 UserId 经 `AccountToken` 规范化为 `_b64_YVY0aFJQRThnK1RCT09UWA`、HUD 更新、选色面板隐藏，`log trace --play-session 288242a --text` 为 `errors: 0`。

## 离线已覆盖的验收链路

- 真实引擎宿主适配测试 `tests/unit/snake/real_engine_adapter_test.lua` 使用 `FakeHost` + 假服务覆盖：
  - `server.main`/`client.main` 真正执行 `Host.mount()`/`Bootstrap.init()`，重复 mount/init 与 dispose 幂等。
  - RemoteEvent 单 table envelope 经 Protocol 编解码与版本拒绝；客户端先于 Host 发送 `ENTER_ROOM` 的 0.6s 自动重试。
  - 真实 `Player` 类型对象与含 `+` 的真实 UserId 规范化；`Players` 进出、`PlayerRemoving`、`LoseClient` 清理且不产生掉落。
  - `DataStore`/`OrderedDataStore` 调用全部在 `Task:Spawn` 协程中；`CommodityService` 购买回执、限购、满级禁用。
  - `Snake_GM` 自定义事件合法 payload 产生 `GM_INJECT` 事件、非法 payload 静默拒绝；普通玩家通过 RemoteEvent 伪造 `gm_command` 被拒绝且不影响后续正常指令。
  - 摇杆方向输入、技能按钮释放、选色/复活/商城按钮、榜单隐藏与切换、缺失 UI/World 服务安全降级。
- 既有核心与宿主测试覆盖：免费/乐园币/KeepRevive 复活、ReviveShop 购买与限购、榜单增量与只含真人、NPC 档位切换、双蛇头对撞、单方/双方无敌、掉线清理（`tests/unit/snake/revive_shop_test.lua`、`leaderboard_host_test.lua`、`auto_turret_test.lua` 等）。

## 真实试玩未覆盖项与阻塞

以下项目在本轮收口前未取得真实编辑器截图/多人实测，明确记录而未伪造：

1. **技能预警、修复后复活/商城、修复后榜单与移动端多分辨率截图**：收口要求优先完成门禁与提交，且 `02-color-select.png` 后发现按钮对比度缺陷并已改码但未重启试玩重拍；因此不提供伪造或复用旧状态的截图。已存在的真实截图仅为 `01-hud.png`（修复前同屏问题证据）与 `02-color-select.png`（选色与 HUD 安全区证据）。
2. **真实商品购买与限购实机链路**：运行时 `CommodityService:GetGoodsInfo` 对占位商品键 `snake_body/speed/size/magnet/revive_time_card` 均返回 `nil`，当前地图未配置可售商品，无法在真实编辑器打开购买面板并触发 `GoodsPurchaseCompleted`；离线 FakeHost 已覆盖购买回执与满级限购。
3. **NPC 档位切换、掉线清理、双蛇头对撞实机多人验证**：目标编辑器试玩仅提供单个 LocalPlayer，无法在同一会话制造双真人蛇头对撞/多玩家掉线；离线核心与 FakeHost 测试已覆盖对应规则，真实多人边界测试未完成。
4. **Snake_GM 真实编辑器手动注入证据**：官方签名与严格校验代码已核实，离线 FakeHost 通过；收口阶段未在真实服务端会话再执行一次 `player:GetCustomEventSignal("Snake_GM"):Fire(...)` 并留存日志。
5. **真实完整链路逐项截图**：进食成长、属性/技能拾取、攻击命中与阵亡、免费/乐园币/KeepRevive 复活、商城购买、榜单刷新等规则由离线测试覆盖，真实编辑器会话已跑到选色/出生/快照/HUD 与复活界面渲染阶段，但未在收口前逐项完成并截图。
