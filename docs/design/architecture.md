# 百人贪吃蛇大战的模块架构

状态：首批路径迁移已按 [ADR-0003](../adr/0003-module-directory-layout.md) 完成（迁移基线为 [PR #33](https://github.com/qinyuanj/se-snake100/pull/33) 合并提交 `d0a1074`）；客户端视图已在 #57、#58 完成深视图演进与公开接口收口；Spoke 只读镜像已按 [ADR-0005](../adr/0005-spoke-dual-track-and-import-whitelist.md) 升级至上游 `0538aeb`。

目录先告诉读者去哪找战场判定、复活商城和榜单，再说明代码怎么运行。借鉴 Skynet 的[薄启动脚本](https://github.com/cloudwu/skynet/blob/master/examples/login/main.lua)和[按职责命名的接入模块](https://github.com/cloudwu/skynet/blob/master/service/gate.lua)。不引入 Actor、邮箱、消息总线或 Skynet 运行环境。`gate` 指本端的 SE 接入和接线，不代表战场规则或玩家数据归接入层所有。

## 首批目录

保留 SE 的 `common/`、`server/`、`client/`。首批迁移只迁路径，不拆接口或改标识符；下表记录迁移前模块与现行模块的对应关系。

| 迁移前模块 | 现行模块 | 读者在这里找什么 |
| --- | --- | --- |
| `common/kernel` | `common/arena_rules` | 双端规则、数值表和公式；`AccountToken` 随原模块迁移，不趁机重划归属 |
| `common/protocol` | `common/arena_messages` | 指令、快照、事件、回执和榜单消息；编码与指令闸口是模块实现，不用 `netpack` 概括整个模块 |
| `server/core` | `server/arena` | 战场权威状态、十阶段推进和按账号裁剪的快照 |
| `server/app` | `server/gate` | 玩家接入、拍驱动和消息分流。首批原样迁移内部的 `host.lua`、`runtime.lua`、`purchase.lua` 和 `persistence.lua` |
| `client/app` | `client/gate` | 会话装配、远程事件、帧回调、输入和 SE 句柄；投影、插值与相机已收入视图深模块 |
| `client/feedback` | `client/arena_view` | 会话型 `ArenaView`：快照校验、插值、相机、共享视觉配置，以及实体与技能两条渲染描述流 |
| `client/ui_kit` | `client/arena_panels` | 选色、HUD、复活商城和榜单。各自的模型与面板保留明确文件名，共用现有布局工具 |

依赖方向沿用现状。两个 `main.lua` 只调用本端挂载接口，不读取引擎全局。`server/gate` 依赖 `server/arena`；`client/gate` 依赖 `client/arena_view` 和 `client/arena_panels`。面板只为选色单向读取视觉配色。两端可依赖共享模块，`common/arena_messages` 可依赖 `common/arena_rules`，反向不允许。跨目录只经唯一的转发门面 `api.lua`，禁止跨端 `require` 和依赖环。`common/packages/spoke/` 保持只读。

## Spoke 双轨架构与导入白名单（ADR-0005）

高频数据面（服务端 30 Hz 权威模拟、NPC、空间网格与 10 Hz 流式快照编码；客户端 60 Hz 插值、实体渲染同步与相机更新）保持预分配缓冲与标量直通，禁止导入 Spoke 或逐实体建 `State`。低频控制面（宿主会话生命周期、`Dock` 托管、面板派生与低频购买/档案/榜单事务）采用手动 `SpokeTree.spawn_manual`，只在回调出口 `tree:has_pending()` 为真时经宿主重入守卫冲刷一次。对外 `*/api.lua` 门面不暴露 Spoke 类型或原语。

Spoke 原语只能经唯一公开门面 `common.packages.spoke.api` 导入。白名单精确到文件与直接子级面板模块：服务端 `server/gate/host.lua`、`runtime.lua`、`purchase.lua`、`persistence.lua`、`transactions.lua`；客户端 `client/gate/bootstrap.lua`（`client/gate/channel.lua` 已退出 Spoke 轨道，改为在 `bootstrap.lua` 经 `Spoke.batch` 直接批处理分发）；`client/arena_panels/` 直接子级单个 `.lua` 文件（不含 `init.lua` 与子目录）；以及 `tests/`。`common/arena_rules/`、`common/arena_messages/`、`server/arena/`、`client/arena_view/`、`client/gate/channel.lua`、`client/gate/input.lua`、两个 `gate/api.lua` 与所有白名单外文件继续禁止导入，任何模块都不得深层引用 `common.packages.spoke.*` 内部模块。SE 引擎全局白名单严格保持仅 `server/gate/host.lua` 与 `client/gate/bootstrap.lua` 两个宿主适配入口，不因面板或事务协作者获准导入 Spoke 而扩大。面板使用 Spoke 时仍须遵守 ADR-0004 的 `UiFactory` 注入、原地重排与隐藏不销毁契约。上游 `0538aeb` 的 builder 非嵌套 Tick 复用与封存、单 `Dock` 256 槽位溢出告警、`SpokeTree` 的 `rollback_on_error` 事务回滚及 `Reaction` 静态触发器契约见 ADR-0005。

`server/gate/api.lua` 只公开 `Host`。损坏档案与存储冲突的底层异常测试经 `tests/support/server_gate_harness.lua` 注入存储替身，购买编排与补偿经公开 `Host` 门面与宿主端口验证，覆盖不减少，且测试专用构造器不进入生产门面。

`Host` 的以下公开方法属于正式运维 API（与 open issue #61 User Story 9 对齐），不是纯测试观察接口：

- `Host.load_account(player)`：校验并解析玩家账号、重挂该玩家连接并经宿主任务服务重载档案；未挂载或非法玩家同步返回 `false, "not_mounted"` / `false, "invalid_player"`。重载任务同步完成时返回底层 `reload` 的 `(ok, err)`；经 `TaskService:Spawn` 延后执行时立即返回 `true, nil`，仅表示任务已受理/排队而非重载已成功完成。稍后任务失败不会再传给本次调用的调用方；持久化加载失败记录可经 `Host.get_account_errors()` 查询，档案加载结果可结合 `Host.get_account_status()` 观察。
- `Host.retry_pending_purchase(account_id)` 与 `Host.retry_pending_leaderboards()`：按既有幂等规则补完单账号待决购买（不重启支付）和待写榜单增量；未挂载同步返回 `false, "not_mounted"`。任务同步完成时返回补写的 `(ok, err)`；经 `Spawn` 延后执行时同样立即返回 `true, nil` 表示已受理而非补写已完成，后续异步失败不回到原调用返回值，持久化/购买路径写入的错误记录可经 `Host.get_account_errors()` 查询。
- `Host.refresh_leaderboard(board, limit)` 强制读取存储并广播。未挂载时返回 `false, nil, "not_mounted"`。同步完成时返回 `(ok, message, err)`。同榜已有读取在途时，强制请求在该读取结束后执行。排队或经 `Spawn` 延后执行时立即返回 `true, nil, nil` 表示已受理。
- `Host.LEADERBOARD` 配置出生读榜缓存和自动广播间隔。默认 `CACHE_TTL_S` 为 2 秒，`REFRESH_COOLDOWN_S` 为 0.5 秒。缓存和冷却按 `Heartbeat` 累计时间计算。每榜首次变更立即推送，窗口内的写入在窗口结束后合并推送。玩家出生时可先收到缓存版本，随后收到最新广播。
- `Host.get_account_status(account_id)` 与 `Host.get_account_errors()`：排障查询入口，分别返回账号档案状态字符串（`unloaded`/`loading`/`loaded`/`load_failed`，未挂载时返回 `unloaded`）以及错误记录深拷贝分组表 `{ persistence = table[], purchase = table[] }`（未挂载时返回 `{ persistence = {}, purchase = {} }`，挂载但购买模块为空时 `purchase` 也是空列表），不交出内部可变状态。

测试同样可以通过这些公开运维边界验证运维契约，但不得另加只为测试观察内部状态的方法或读取内部可变表。

不为消除一条单向引用把 RGB、布局工具或只读代理搬到双端规则模块。配色表现留在客户端；色号范围、校验与线格式在首批不变。面板工厂保留实际尺寸和坐标转换，各面板继续决定自己的缩放基准。不为归档和榜单造一个叫 `datacenter` 的模块，也不把时钟与帧回调统一叫 `watchdog`。

## 迁移必须保留的行为

### 战场接入与逐拍交付

- 服务端接入从宿主玩家确定账号，解码并校验通道，拒绝远程 GM，在普通指令入队前分流购买。`Arena` 继续持有指令的目标拍、限频与序列规则。普通指令和宿主 GM 使用各自的闸口，离场清理不变。不要为了集中接入而让购买占用普通指令的序列。现行入口见 [`Runtime:receive_wire`](../../server/gate/runtime.lua#L231)。
- 一次宿主回调可以补多拍。每拍推进后仍取走事件、定向交付指令回执，并在到期时发送快照，不能补完多拍才排空事件。事件仅在有内容时发送，不承诺固定 30 Hz 报文。出站序号的分配和路由留在接入一侧。见 [`Runtime:_step_once`](../../server/gate/runtime.lua#L203)。
- 保持 [ADR-0002](../adr/0002-snapshot-cadence-and-clipping.md) 的 30 Hz 模拟、10 Hz 快照、50 m 裁剪、三位小数及现行协议 v3（首批迁移基线曾为 v2，演进记录见 ADR-0002）。有真人时仍按账号生成并单播快照，不能把含 `local_player` 的包发给其他账号。复活等待期间按死亡坐标裁剪；尚未出生且没有死亡坐标时才退化为全量。保持流式编码和预分配缓冲，不为迁移增加逐实体临时表。

### 复活商城与玩家档案

- 购买流程拥有单账号单笔待处理状态。平台完成通知不带订单号，必须保留回调匹配与付后复核。已扣费但存档失败时，用原 `request_id` 补完，不重启支付。落盘后先应用战场内状态，再同步存档中的账号上下文；颠倒顺序会让余额刚好够的玩家在应用时被拒绝。成功回执只在战场应用与上下文同步都成功后发送；同步失败保留人工复核，补偿路径同样传播同步错误。应用失败保留现行账务补偿、人工复核和运维入口；本地补偿不等于平台退款。见[现有购买实现](../../server/gate/purchase.lua#L408)。
- 账号档案是累计击杀和累计复活次数的真源。档案原子更新按原增量 ID 去重，随后以累计值更新 `OrderedDataStore` 并更新榜单版本；后续步骤失败用原 ID 补写，不再次计数。同账号、同榜、同拍的两条有效事件须分别计数。迁移保留异步任务实际执行时的会话有效性和玩家在线检查；加载失败仍阻断写回，离场后的延迟普通指令不得恢复在线资格。只有人屠榜和复活榜从这个流程取数，贡献榜与投币榜目前只展示平台来源。见[增量写入](../../server/gate/persistence.lua#L801)、[宿主事件接线](../../server/gate/host.lua#L916)和[榜单事务](../../server/gate/transactions.lua#L70)。
- 榜单按数值降序读取，到分数低于目标名次时停页。同分按账号 ID 升序排列。单次读榜的翻页预算为 64 页，预算用尽时返回 `ordered_page_limit_exceeded`，客户端保留已有榜单。

### 战场视图与面板

- `client.arena_view.api` 只公开 `ArenaView` 与共享 `Config`。`ArenaView` 统一接收下行消息：快照通过协议校验和单调序号/拍号门禁后才同时驱动实体与技能表现，事件不被快照门禁拦截；无渲染工厂时可纯数据运行。投影、插值、相机、外观、描述模型与渲染同步器均为模块内部实现，不再经 `client.gate.api` 或视图门面导出。
- 保留两条独立渲染流。实体与相机消费接受后的快照和每帧时间差，技能表现消费快照与事件。两条流各自分配描述符 ID、持有 `Renderer` 和句柄表，仅共用由宿主注入的单一工厂与同一份已解析外观；描述符 ID 相同也不互相回收。渲染异常在视图内部隔离，会话销毁逐句柄释放两边句柄，失败句柄保留供幂等重试。见[深视图](../../client/arena_view/arena_view.lua)和[渲染器](../../client/arena_view/renderer.lua)。
- `client.gate.api` 只保留 `Bootstrap` 与 `Input`。`Input` 是纯输入模块的公开门面（构造器、`REASONS` 与输入节流/意图接口），测试与外部调用方经它使用纯输入能力，不得绕过门面深引 `client.gate.input`。
- 宿主通过 `Bootstrap.attach_visual_factory` 幂等挂接单一工厂，该动作只返回成功布尔值，不交出活动会话；通过 `Bootstrap.view()` 返回的复用只读快照观察实体、面板输入和相机目标。`Bootstrap.view()` 与 `Bootstrap.input()` 同时是实机冒烟工具的公开观察/挂载检查扩展点：`tools/smoke.lua` 的 `MOUNT_CODE` 与 `TICK_CODE` 字符串探针在编辑器内通过二者确认挂载并读取 `latest_tick`。因此即使仓库静态 Lua 直调看似只在测试中出现，也不得把它们当 test-only 导出删除。
- `Bootstrap.init(options)` 的 `options` 是公开的宿主初始化配置边界，不是私有字段后门：`auto_mount` 决定是否立即挂载 UI 并发起入场；`local_account_id` 是可选显式本地账号种子，传入时经 `AccountToken.encode` 编码后用于 `ArenaView` 本地账号归属，缺省时走 `resolve_local_account_id()` 从宿主 `Players.LocalPlayer` 解析，并在后续 `FrameUpdate` 中补解析延迟就绪的账号，保留它可让宿主集成与隔离多账号宿主夹具在不改引擎玩家身份的前提下指定明确账号；`visual_config` 是可选外观/资源配置覆盖，原样传给 `ArenaView.new({ config = visual_config })`，用于自定义模型/资产映射与资源缺失回退验证，缺省使用视图共享默认配置。
- 客户端帧推进唯一生产路径是 `RunService.FrameUpdate` 回调（含时间差合法性检查、视图与输入推进、相机同步、入场重试、冷启动补挂与视口轮询）。测试通过假宿主 `run_service.FrameUpdate` 信号驱动同一路径；不在 `Bootstrap` 门面暴露手工步进方法。`Bootstrap.advance` 已移除。World 就绪可独立于 UI 触发冷启动补挂。不再暴露 `projection()`、`visual_model()` 或手工拼装渲染流的入口。米到引擎单位、左下角坐标和相机副作用仍留在宿主适配层。
- 布局计算的唯一公开入口是 `client.arena_panels.api` 的 `Layout.new_frame()` 预分配缓冲与 `Layout.compute_into(sw, sh, frame)` 原地写入（返回是否成功）。返回新表的 `Layout.compute` 包装已移除，面板、宿主适配与测试统一复用调用方提供的 frame，布局关键几何仍以 `ui_layout.lua` 为单一真源。
- 所有已挂载且消费快照的面板都接收接受后的快照，包括隐藏的复活面板。面板模型根据最新快照决定显隐，接入只协调遮挡。榜单消息和购买、复活回执仍走各自入口。面板发出意图，不本地结算；保留 `Init` 创建节点与 `Update`、`Relayout` 原地更新。选色失败后如何退出等待态是单独的行为变更，不并入目录迁移。见[当前面板更新](../../client/gate/bootstrap.lua#L1521)。

## 落地顺序与验收

1. 写 ADR 记录新目录，并标明 [ADR-0001](../adr/0001-repository-foundation.md) 和 ADR-0002 中哪些实现路径随迁移更新，哪些决策仍有效。旧路径在对应文件迁移前继续生效。先用现有测试固定行为；缺少的场景先在旧路径上补断言，用宿主或工厂替身观察结果，不读写私有状态。
2. 分共享端、服务端、客户端迁路径。同一步更新被迁模块的所有 `require`、调用方测试、路径引用与门禁；不留别名。引擎全局授权跟着 `host.lua`、`bootstrap.lua` 两个文件原样移动，不扩展到整个 `gate` 目录；Spoke 导入白名单后续由 ADR-0005 修订为低频控制面、事务协作者与客户端面板深模块，引擎全局白名单不变。资源 URI 扫描根、面板扫描名单与 Luacheck 负例分别跟文件一起迁，不提前换路径。每一步运行 `lua tools/cli.lua test fast --no-cache` 和 `lua tools/cli.lua emmylua`。
3. 客户端视图接口收口已由 #57、#58 完成：投影、插值和相机目标放入 `arena_view`，SE 接入只注入工厂并读取只读快照，调用方无需了解两条渲染流。原浅层投影、插值、相机和手工双流测试已由 `ArenaView` 公开行为测试替换，旧 `client/gate` 实现与导出一并删除。购买或档案后续只有在能封装各自状态、让调用方少知道事务细节时才另开目录；同样先迁消费者并补等价行为测试，再删除旧导出。仅因名字不喜欢，不合并纯 Lua 拍驱动与 SE 宿主适配。

以下是迁移验收用例，不表示当前测试已覆盖每种组合。用现有测试补齐缺项后再迁移。

| 行为 | 必须观察到的结果 | 测试入口 |
| --- | --- | --- |
| 购买超时后重试，战场应用失败 | 重试不重复扣费、发货或发送成功回执；应用失败走补偿和复核 | [`purchase_test.lua`](../../tests/unit/snake/purchase_test.lua)、[`host_persistence_test.lua`](../../tests/unit/snake/host_persistence_test.lua) |
| 榜单部分写入后重试 | 同一 ID 只计一次；同拍不同 ID 均计入；按当前规则跳过不符合资格的玩家 | [`persistence_test.lua`](../../tests/unit/snake/persistence_test.lua)、[`host_persistence_test.lua`](../../tests/unit/snake/host_persistence_test.lua) |
| 一次补多拍、两个玩家同时收包 | 事件与回执不延迟到整批拍结束；每个玩家只收到自己的裁剪快照和账号视图；协议字节不变 | [`host_adapter_test.lua`](../../tests/unit/snake/host_adapter_test.lua)、[`protocol_test.lua`](../../tests/unit/snake/protocol_test.lua) |
| 阵亡、视口变化、两条渲染流的 ID 相同 | 隐藏面板能随阵亡快照显示；布局基准不变；实体和特效可同时显示并独立回收 | [`revive_host_test.lua`](../../tests/unit/snake/revive_host_test.lua)、[`real_engine_adapter_test.lua`](../../tests/unit/snake/real_engine_adapter_test.lua)、[`arena_view_session_test.lua`](../../tests/unit/snake/arena_view_session_test.lua)、[`visual_feedback_test.lua`](../../tests/unit/snake/visual_feedback_test.lua) |

合并前跑完整离线车道 `lua tools/cli.lua test full --no-cache`，复核现有[满员性能契约](../../tests/unit/snake/performance_test.lua)。若后续要部署到 SE，先用 `lua tools/cli.lua deploy` 预演并复核旧路径删除清单。含删除的写入仍按 ADR-0001 单独授权，离线通过不代表编辑器内已验证。
