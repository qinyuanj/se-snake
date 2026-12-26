---
status: accepted
---

# 0005：Spoke 双轨运行时架构与响应式原语导入白名单

本 ADR 在保留 [ADR-0001](0001-repository-foundation.md) 的三端分层、`*/api.lua` 深模块边界、`.eggy-workspace` 与 dry-run 部署安全契约和机械门禁分工，保留 [ADR-0003](0003-module-directory-layout.md) 的模块目录归属、依赖方向与 SE 引擎全局授权边界，以及保留 [ADR-0004](0004-ui-mixed-theme-and-dev-gm-boundary.md) 的界面视觉主调、多画幅布局真源与原地重排契约的前提下，随上游 Spoke 提交 `0538aeb` 的只读镜像升级，正式修订“仅双宿主入口可导入 Spoke”的旧约束，确立高频数据面直通与低频控制面手动 `SpokeTree` 响应式的双轨架构，并精确收口 Spoke 公开门面的导入白名单。

## 双轨架构：高频数据面直通，低频控制面手动响应式

- **高频数据面保持零分配直通**：服务端 30 Hz 固定十阶段权威模拟、NPC 决策、空间网格与 10 Hz 流式裁剪快照编码，以及客户端 60 Hz 快照插值、逐实体渲染描述同步与相机目标更新，继续直接操作预分配缓冲与标量，不为逐实体建立 `State` / `Effect` / `Dock`，不在每拍或每帧无条件冲刷树。ADR-0002 的节拍、裁剪与热路径零新增分配基线不变。
- **低频控制面使用手动驱动的 `SpokeTree` 或显式串行队列**：宿主会话生命周期、按账号或 UI 槽位托管的 `Dock`、面板模型派生的互斥显隐与档案/榜单事务状态机，使用手动树（`SpokeTree.spawn_manual`）与响应式原语编排；宿主回调先完成数据面推进，仅在 `tree:has_pending()` 为真时于回调出口经宿主自有重入守卫收口一次冲刷，`fault` 由宿主显式观察并转为既有失败码或错误记录。低频购买事务（`server/gate/purchase.lua`）因同一账号严格串行且状态机由单账号聚合包显式承载，改用每账号显式 FIFO 工作队列与纯 Lua `bind_player(account_id, builder)`（挂载到宿主 `OnlinePlayer` `Epoch` 的 `on_cleanup`）完全退出 Spoke；若后续给 `purchase.lua` 引入新的响应式状态依赖，须重新评估恢复手动 `SpokeTree`。
- **对外深模块接口不泄漏 Spoke**：`server/gate/api.lua` 与 `client/gate/api.lua` 等公开门面继续不导出 `SpokeTree`、`Epoch`、`State`、`Signal`、`Trigger` 或插件钩子；调用方与公开行为测试仍零 Spoke 认知。两端既有 `StaticScope` 公开导出已拆除，不随本 ADR 恢复。

## Spoke 导入白名单

仅下列位置可经唯一公开门面 `require("common.packages.spoke.api")` 导入响应式原语，引擎全局访问白名单严格保持不变：

- **服务端低频控制面与事务协作者**：`server/gate/host.lua` 与 `server/gate/persistence.lua`（`runtime.lua` 已并入 `host.lua`，`transactions.lua` 已并入 `persistence.lua`）。它们承担心跳控制面、会话与玩家托管、档案加载门控与榜单增量事务，其中 `persistence.lua` 为零引擎全局纯 Lua 文件。
- **客户端引导层**：`client/gate/bootstrap.lua`（宿主适配入口；Batch 3 收敛为单 Manual `SpokeTree` + 单 `sync_rev` `State` + 单 `Effect` + 极简 `Dock("client_slots")` + `Spoke.batch` 下行批分发 + 纯 Lua LIFO `cleanups` 栈，`SPOKE_IMPORTER_FILES` 维持 3 项不变）。`client/gate/channel.lua` 已退出 Spoke 轨道并从导入白名单收紧移出。
- **客户端面板深模块**：`client/arena_panels/` 直接子级的单个 `.lua` 文件（不含 `init.lua`，不含子目录；Batch 3 已收敛为 9 个文件，共享运行时收敛至 `panel_base.lua`，5 个面板各自合并为单文件），面板模型与面板单测可直接感知并驱动 Spoke 原语。
- **测试**：`tests/` 下文件可经公开门面导入并以公开原语验证行为。

- **继续禁止的目录与文件**：`common/arena_rules/`、`common/arena_messages/` 等共享规则与共享消息模块；`server/arena/` 战场权威模拟核心；`server/gate/purchase.lua` 购买编排与 `server/gate/goods_catalog.lua` 商品目录；`client/arena_view/` 60 Hz 视图数据面；`client/gate/channel.lua` 下行通道分发与 `client/gate/input.lua` 输入节流数据面；`server/gate/api.lua` 与 `client/gate/api.lua` 纯转发门面。白名单纯粹是导入许可，不代表这些文件必须使用 Spoke。
- **严禁深层穿透**：任何模块（含白名单内文件与测试）都不得绕过 `api.lua` 直接 `require("common.packages.spoke.<内部模块>")`，也不得导入镜像外的 `spoke_eggy` 等宿主扩展包。
- **SE 引擎全局白名单不变**：`.luacheckrc` 中的引擎全局访问仍只属于 `server/gate/host.lua` 与 `client/gate/bootstrap.lua` 两个宿主适配入口，不因 Spoke 导入授权扩展到整个 `gate` 目录或任何面板文件。

## 与既有 ADR 的演进关系

- **对 ADR-0001 的修订**：其“`common/packages/spoke/` 的 a665942 只读镜像”中上游提交升级为 `0538aeb09c608bc9944808d8cfb98fcfc32ec4a1`（短写 `0538aeb`，仍为 35 个文件，只取纯核心包），`docs/spoke_vendor_manifest.json` 记录新提交的逐文件字节数与 SHA-256；“仅宿主入口与 `tests/` 可导入 `spoke.api`”修订为本 ADR 的导入白名单。三端分层、深模块门面、部署安全契约与质量门禁分工全部不变。
- **对 ADR-0003 的修订**：其“宿主授权边界”中 `is_spoke_importer` 白名单部分由本 ADR 取代；SE 引擎全局白名单仍仅限两个宿主适配入口文件，模块目录归属、依赖方向、无环约束与旧路径过渡结论不变。
- **对 ADR-0004 的承接**：界面视觉主调、`ui_layout.lua` 几何单一真源与原地重排/隐藏不销毁契约不变。面板经 Spoke 编排时，节点仍只在 `Init` 一次性创建并由 `UiFactory` 注入，`Update` / `Relayout` 路径仅原地更新位置、尺寸、字号、文案、显隐与触控状态，零 `CreateUnit`、零查找、零声明式适配字段、零热路径临时表。
- **范围边界**：ADR-0005 不授权 Tier 3 全栈实体响应式化，不改变玩法数值、现行协议 v3 线格式（初版定标曾为 v2，演进记录见 [ADR-0002](0002-snapshot-cadence-and-clipping.md)）、10 Hz 快照节拍、50 m 裁剪或 3 位小数坐标；后续若要给新的目录或文件开放 Spoke 导入，须修订本 ADR 并同步机械门禁与正负例。

## 上游 `0538aeb` 契约要点

- **Tick builder 引用约束（#53）**：每个 `Epoch` 在深度为 1 的非嵌套 Tick 复用同一份 `EpochBuilder`，`Effect` / `Reaction` / `Phase` 复用各自的包装 `EffectBuilder`；嵌套 Tick（depth > 1）使用独立的新 builder，退出时恢复外层的 `_frame_handle`。builder 只在回调执行窗口内有效：回调正常返回或抛错后即被封存，使用被捕获的旧 builder 进行 `on_cleanup` / `use` / `call` / `export` 等修改会报 `sealed for further changes`；后续非嵌套 Tick 可能复用同一张表，旧别名与当前 `s` 不可区分。因此任何调用方不得跨 Tick 缓存 builder 引用，需要稍后请求 Tick 时只能捕获 `s:ports()`。收益是稳态零脏手动冲刷不再分配 builder 小表（与上游 `zero_dirty_flush` 基准同档：GC 停止后每拍平均新增堆不超过 0.01 KB）。
- **Dock 槽位上限可观测性（#54）**：每层打包坐标可编码 256 个直接子槽位（零基索引 `0..255`），第 257 个槽位起使用 `INVALID` 并沿父链查找顺序回退；单个 `Dock` 首次超过容量时经最近作用域 `logger.log`（缺省走默认日志）一次性告警名称、槽位数与活子节点数，压缩或清空回落到不超过 256 槽位后下一次溢出会再次告警。超过 255 规模的动态实体集合（拾取物、蛇身节、百人以上扇出）不得装入单个 `Dock`，需要固定数量分片并留出墓碑余量。
- **`rollback_on_error` 事务回滚（#56）**：`SpokeTree.new`、`spawn`、`spawn_eager`、`spawn_manual` 在尾部新增可选 `options` 位置参数（在 `services` 之后；省略 `services` 时传 `nil` 占位），形状 `{ rollback_on_error: boolean? }`，不会从 `services` 键名推断，非 `nil` 非 table 在 bootstrap 前抛参数类型错误。仅 `rollback_on_error == true` 启用回滚：逃逸出 root `Init` 的错误（含未被用户 `pcall` 捕获的嵌套 `s:call` 子 `Epoch` Init 错误）在 `Bootstrap` 与 `Init` 虚拟帧弹出、帧栈深度恢复后记日志并写入 `tree.fault`，随后执行一次 `tree:dispose()` 且不重抛；构造函数返回 `tree, err`，`err == tree.fault`，此时 `tree.is_detached` 与 `tree.main.is_detached` 为真，已注册的 `s:use` 与 `on_cleanup` 按 LIFO 各执行一次，重复 `tree:dispose()` 幂等。bootstrap 成功只返回单个 `tree`（第二返回值为 `nil`）；被用户 `pcall` 吞掉的 Init 错误不回滚；Tick 故障（含 Auto 树首次同步 Tick）不触发 bootstrap 回滚，调用方使用新树前仍应检查 `tree.fault`。缺省或 `rollback_on_error` 非 `true` 时保持原行为：返回单个 `tree`、树仍挂载、部分挂载资源留待显式 `dispose`。
- **`Reaction` 静态触发器契约（#55）**：`Reaction` 是禁用首次自动 arm 的 `Effect`，挂载时只安装静态 trigger 订阅，block 在 trigger 触发前不执行，Manual 树的 `tree:flush()` 也不会强制未 armed 的 `Reaction` 首跑。纯动态 `s:d` 读取且未传静态 trigger 的 `Reaction` 永远不会执行，也不会注册动态订阅；纯动态副作用监听应改用 `Effect`。需要保留 `Reaction` 语义时，必须显式绑定静态 boot `Trigger`（`s:reaction(block, boot_trigger)` 或 `s:reaction(name, block, boot_trigger)`）并在挂载后调用 `boot_trigger:invoke()` 触发首跑：Auto 树在 `invoke` 内同步首跑并追踪 `s:d`；Manual 树先在 `spawn_manual` 后 `tree:flush()` 挂载父节点与 `Reaction`，再 `boot_trigger:invoke()`，下一次 `tree:flush()` 完成首跑，之后动态依赖正常追踪。

## 已否决的备选

- **全仓全面响应式化（Tier 3）**：把 30 Hz 权威模拟、空间网格、10 Hz 快照编码与 60 Hz 插值/实体同步改写为逐实体 `State` / `Memo` / `Dock` 会破坏 ADR-0002 热路径零新增分配基线并放大调度开销。
- **继续只允许双宿主入口导入 Spoke**：会让面板与低频事务只能绕回宿主入口，催生手工状态标志、长度快照回滚与不可测试的隐式耦合。
- **把 Spoke 导入或引擎全局授权放宽到整个 `gate` 目录、`arena_view` 或 `common`**：会让纯 Lua 数据面失去零依赖机械守卫，并把响应式调度混入热路径。
- **允许目录通配或深层引用 Spoke 内部文件**：上游内部模块不属于本仓公开契约，升级时会无声漂移；白名单必须精确到文件与直接子级面板模块。
- **本地修补镜像或引入宿主扩展包**：与上游分叉会使逐字节校验失效，纯核心包已覆盖当前双轨需求。
- **调用方缓存 Tick builder 或依赖未绑定静态触发器的 `Reaction`**：前者在 builder 复用/封存语义下产生跨 Tick 脏写或运行期报错，后者静默不执行动态监听。

## 后果

- `tests/native/repo_contracts_test.lua` 的 `is_spoke_importer` 与正负例按本 ADR 白名单精确实现；`tests/unit/snake/ui_contract_guard_test.lua` 的面板源码守卫允许经 `common.packages.spoke.api` 导入，同时继续拦截任何非公开门面引用并保留节点注入与原地重排契约。
- `tests/unit/snake/bootstrap_smoke_test.lua` 不再依赖已拆除的 `StaticScope`，直接经公开门面验证 `rollback_on_error` 事务回滚、零脏手动冲刷稳态分配与 builder 封存约束。
- 升级 `common/packages/spoke/` 只能按上游提交整体替换镜像、重算 `docs/spoke_vendor_manifest.json` 并通过逐字节与 SHA-256 校验，禁止手工修改镜像内部源码。
- 新增白名单目录或文件必须先修订本 ADR 并同步机械门禁、正负例与架构文档；`.luacheckrc` 的引擎全局文件白名单不随之扩大。
