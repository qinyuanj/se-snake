# se-snake100 工程术语表

蛋仔派对世界版百人贪吃蛇大战地图 Lua 源码的工程内部术语表，供开发查阅；玩法用语见[百人贪吃蛇大战 术语表](../GLOSSARY.md)。

## 分层架构

领域目录提案、迁移顺序与行为验收见[百人贪吃蛇大战的模块架构](design/architecture.md)。

**Realm / 端**：
按代码归属与运行边界划分的三个顶层目录：common、server 与 client。
_Avoid_: 层域、分区、zone

**Kernel / 内核**：
双端共享、零引擎依赖的纯 Lua 规则与配置主体。
_Avoid_: 核心层

**Protocol / 协议**：
双端共享的协议版本、通道、消息定义与安全编解码。
_Avoid_: 通道表、通道名

**Command gate / 指令网关**：
协议层按客户端校验指令限频、单调序号与请求 ID 幂等的纯 Lua 元数据闸口。
_Avoid_: 限流中间件、风控层

**Server / 服务端**：
拥有权威状态并执行权威逻辑的端。
_Avoid_: 后端

**Client / 客户端**：
运行视图与输入、只读投影状态的端。
_Avoid_: 前端、frontend

**Authority / 权威**：
对状态结果拥有最终决定权的唯一一方，本仓归服务端。
_Avoid_: 权限、所有权

**View / 视图**：
客户端由状态投影出的可渲染表现。
_Avoid_: 界面层、UI 层

**Projection / 投影**：
客户端由权威快照投影出的只读视图与公开门面，自身不拥有权威状态，也不本地结算得分、击杀、复活或购买结果。
_Avoid_: 客户端状态源、视图副本

**Interpolation buffer / 插值缓冲**：
客户端保存相邻两份权威快照样本并按渲染 tick 线性插值的缓冲，使蛇头、蛇身节与拾取物在快照间平滑移动。
_Avoid_: 平滑缓存、补帧表

**Camera target / 相机目标**：
客户端渲染相机的只读目标参数，包含俯视角度、跟随本地蛇头的位置与随体型倍率平滑变化的视距。
_Avoid_: 镜头配置、相机状态

**Input throttling / 输入节流**：
客户端在生成上报指令前复用协议 CommandGate 校验限频、单调序号与请求 ID 幂等，只上报合法指令。
_Avoid_: 客户端限流、输入队列

**Visual feedback / 视觉反馈**：
客户端根据权威快照与领域事件生成的只读渲染描述，只表达状态与技能表现，不结算命中、伤害或击杀。
_Avoid_: 客户端判定、特效逻辑

**Render descriptor / 渲染描述**：
视觉反馈模型输出的纯 Lua 几何、配色与资源契约，由宿主适配工厂映射为 RenderUnit 基础几何占位。
_Avoid_: 场景节点、特效对象

**Visual asset mapping / 视觉资产映射**：
客户端视觉配置入口维护的 12 色与模型、特效、音效、图标资源 ID；资源缺失时回退到基础几何占位。
_Avoid_: 内核资源表、协议资源 ID

## 模块边界

**Deep module / 深模块**：
以整个目录为边界、只经唯一门面与外界交互的模块。
_Avoid_: 组件、component、分模块

**Public facade / 公开门面**：
目录下唯一对外入口 api.lua，跨目录调用只准经过它。
_Avoid_: 入口文件、barrel

**Spoke**：
本仓以只读镜像引入的上游纯核心响应式原语库，提供 Epoch、SpokeTree、Dock、State、Memo、Effect、Reaction、Phase 与 Trigger 等编排原语。
_Avoid_: 框架、SDK

**Spoke mirror / Spoke 镜像**：
common/packages/spoke/ 下与上游提交 0538aeb 逐字节一致的只读副本。
_Avoid_: 拷贝仓、fork

**Vendor manifest / 镜像清单**：
docs/spoke_vendor_manifest.json，记录镜像每个文件的字节数与 SHA-256。
_Avoid_: 校验表、checksum 清单

**Dual-track runtime / 双轨架构**：
高频数据面保持预分配缓冲直通、低频控制面经手动 SpokeTree 响应式编排的运行时分轨方式；见 ADR-0005。
_Avoid_: 全栈响应式、混合调度

**Hot data plane / 高频数据面**：
服务端 30 Hz 权威模拟、网格与快照编码，以及客户端 60 Hz 插值、实体渲染同步与相机更新；禁止导入 Spoke 或逐实体建 State。
_Avoid_: 热路径控制面、渲染状态层

**Low-frequency control plane / 低频控制面**：
宿主会话生命周期、玩家与 UI 槽位托管、面板派生及购买/档案/榜单等低频事务状态机；经手动 SpokeTree 编排且仅在存在待决更新时冲刷。
_Avoid_: 业务数据面、逐拍逻辑

**Spoke import whitelist / Spoke 导入白名单**：
ADR-0005 授权的允许经 common.packages.spoke.api 公开门面导入的精确文件与目录范围；白名单外文件与任何深层内部模块引用都被机械门禁拦截。
_Avoid_: 全局开放、目录通配豁免

**SpokeTree / Spoke 树**：
Spoke 的根 Ticker 与树入口；Manual 树由宿主显式调用 tick/flush 驱动，Auto 树由 SpokeRuntime 同步驱动。
_Avoid_: 响应式框架、调度器实例

**Manual tree / 手动树**：
经 SpokeTree.spawn_manual 创建的 SpokeTree，只能在宿主回调出口按需 flush，禁止在数据面热路径无条件冲刷。
_Avoid_: 自动树、后台树

**Tick builder reuse / Tick builder 复用**：
上游 0538aeb 按 Epoch 所有者在非嵌套 Tick 复用 builder 实例的契约；builder 在回调结束后封存，不得跨 Tick 持有引用，稍后请求 Tick 只捕获 ports。
_Avoid_: builder 缓存、跨拍复用 builder

**Reaction / 反应**：
首轮不自动 arm 的 Effect，只在静态 Trigger 触发后首跑并建立动态依赖；纯动态 s:d 监听须改用 Effect 或显式绑定静态 boot Trigger。
_Avoid_: 首跑副作用、动态监听 Effect

**Trigger / 触发器**：
Spoke 的静态订阅脉冲对象，用于显式唤醒 Reaction 或驱动依赖脉冲重跑，不承载值。
_Avoid_: 状态源、信号值

**Effect / 副作用**：
挂载即首跑并在动态依赖变化时重跑的响应式计算单元，用于低频控制面的原地属性更新。
_Avoid_: 回调表、监听器

**Dock / 槽位容器**：
按稳定键托管子 Epoch 的容器，每层打包坐标上限 256 个直接槽位；第 257 个起回退父链顺序并触发一次性告警，超 255 扇出须固定分片。
_Avoid_: 无限容器、动态数组

**rollback_on_error / 引导回滚选项**：
SpokeTree 构造函数尾部 options 中的事务回滚开关；仅 true 时在 Init 失败后按 LIFO 回收 s:use 与 on_cleanup 并返回 tree, err。
_Avoid_: 自动重试、静默回滚

**StaticScope / 静态作用域**：
已拆除的历史作用域对象，曾是只执行一次初始化块、随后释放闭包引用的公开导出。
_Avoid_: 单例、全局作用域

**Epoch / 纪元**：
Spoke 的调度期对象，一次运行期演进为一个纪元。
_Avoid_: 轮回、周期

**State / 状态**：
Spoke 的响应式状态单元。
_Avoid_: store、数据源

**Memo / 派生值**：
Spoke 由依赖计算的缓存派生值。
_Avoid_: 缓存值、派生缓存

## 宿主与工具链

**Host / 宿主**：
承载本仓 Lua 代码的蛋仔派对世界版（SE）编辑器工程与运行环境。
_Avoid_: 服务器、后端环境

**Host workspace / 宿主工程**：
本机 SE 编辑器的地图 LuaSource 目录，含 EggyAPI.lua 与 data/。
_Avoid_: 宿主文件夹、工作区

**Host adapter / 宿主适配**：
把本仓纯逻辑接到 SE 引擎的编排层，入口为 server/gate/host.lua 与 client/gate/bootstrap.lua。
_Avoid_: 驱动层、driver

**Toolchain / 工具链**：
tools/ 下的仓库命令行与开发工具。
_Avoid_: 脚本集、工具集

**Deploy / 部署**：
把仓库三端的 .lua 文件镜像到宿主目录的流程。
_Avoid_: 发布、publish

**Sync / 回同步**：
把宿主根文件与 data/ 回写进仓库的流程。
_Avoid_: 拉取、pull

**Dry-run / 预演**：
只显示计划、不写磁盘的缺省模式；写入需显式 --apply。
_Avoid_: 空跑、试运行

**Workspace config / 工作区配置**：
仓库根 .eggy-workspace，记录本机宿主 LuaSource 的绝对路径，不入库。
_Avoid_: 环境文件、路径配置

## 质量门禁

**Mechanical contract / 机械契约**：
tests/native/ 中以断言强制、可确定性判定的仓库约束。
_Avoid_: 自动断言、单元测试

**Mechanical gate / 机械门禁**：
由 tests/native/lint_test.lua、tests/native/repo_contracts_test.lua 与 CI 组成的确定性检查。
_Avoid_: 自动门禁、检查队列

**Judge rule / 判规**：
CODING_STANDARD.md 中供 LLM-as-Judge 语义审查使用的 JUD-* 判断规则。
_Avoid_: 评分规则、标准答案

**Hard violation / 硬违规**：
阻断合并的 JUD-* 发现。
_Avoid_: 严重错误、blocker

**Judgement item / 判断项**：
不自动阻断、须给出依据的 JUD-* 发现。
_Avoid_: 警告、警报

**Single source of truth / 单一真源**：
同一语义只有一个有资格定义的归属位置。
_Avoid_: 权威源、唯一来源

**Hot path / 热路径**：
每个 tick 或每帧都会执行的高频代码路径。
_Avoid_: 热点、频繁路径

**Tick / 拍**：
服务端固定 30Hz 的一次模拟推进。
_Avoid_: 拍子、时钟节拍

**Tick rate / 拍频**：
每秒推进的 tick 数，真源为 Config.TICK_RATE（30）。
_Avoid_: 帧率、fps
