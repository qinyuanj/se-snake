# se-snake 工程术语表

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
本仓以只读镜像引入的上游纯核心响应式原语库，提供 State、Memo 与 Epoch 等编排原语。
_Avoid_: 框架、SDK

**Spoke mirror / Spoke 镜像**：
common/packages/spoke/ 下与上游提交逐字节一致的只读副本。
_Avoid_: 拷贝仓、fork

**Vendor manifest / 镜像清单**：
docs/spoke_vendor_manifest.json，记录镜像每个文件的字节数与 SHA-256。
_Avoid_: 校验表、checksum 清单

**StaticScope / 静态作用域**：
只执行一次初始化块、随后释放闭包引用的作用域对象。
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
