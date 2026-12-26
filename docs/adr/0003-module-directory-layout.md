---
status: accepted
---

# 0003：按战场职责迁移三端模块目录

现有 `common/kernel`、`common/protocol`、`server/core`、`server/app`、`client/app`、`client/feedback`、`client/ui_kit` 侧重技术分层，未能直接指明战场规则、消息契约、复活商城、榜单与视觉反馈的归属位置。本 ADR 在完整保留 [ADR-0001](0001-repository-foundation.md) 的三端边界、质量门禁、Spoke 镜像与部署安全契约，以及 [ADR-0002](0002-snapshot-cadence-and-clipping.md) 的模拟节拍、裁剪快照与性能基线的前提下，确立首批按战场职责命名的三端目标目录、依赖方向、宿主授权边界与旧路径过渡规则。

## 目标模块与职责

保留 SE 的 `common/`、`server/`、`client/` 三个顶层端。首批迁移严格遵循“只迁路径、不改行为”：不改动玩法规则、协议版本与字节格式、公开接口形状或代码标识符，也不趁机重划内部文件归属。

| 职责定位 | 当前模块（旧路径） | 目标模块（新路径） | 模块职责与首批迁移边界 |
| :--- | :--- | :--- | :--- |
| 共享规则 | `common/kernel` | `common/arena_rules` | 双端共享、零引擎依赖的规则、数值表与公式；`AccountToken` 随原模块迁移，不趁机重划归属。 |
| 共享消息 | `common/protocol` | `common/arena_messages` | 双端共享的指令、快照、事件、回执与榜单消息定义；编解码器与指令闸口保留为模块内部实现，不用 `netpack` 概括整个模块。 |
| 服务端战场 | `server/core` | `server/arena` | 战场权威状态、固定十阶段模拟推进与按账号裁剪的快照生成。 |
| 服务端接入 | `server/app` | `server/gate` | 玩家接入、拍驱动、消息分流、购买编排与玩家档案持久化接线；首批原样迁移内部 `host.lua`、`runtime.lua`、`purchase.lua` 与 `persistence.lua`。 |
| 客户端接入 | `client/app` | `client/gate` | 会话装配、远程事件收发、帧回调与 SE 句柄接线；现有投影、插值、相机目标与输入文件首批只迁路径。 |
| 客户端视图 | `client/feedback` | `client/arena_view` | 蛇体、拾取物与技能表现的只读渲染描述、视觉资产映射与差分同步。 |
| 客户端面板 | `client/ui_kit` | `client/arena_panels` | 选色、HUD、复活商城与榜单；各自模型与面板保留明确文件名，继续共用现有布局工具。 |

- 两端薄入口 `server/main.lua`、`client/main.lua` 原地保留，仅调用本端挂载接口，不读取 SE 引擎全局。
- `server/_trigger/`、`data/`、`types/`、`tools/` 原地保留；`common/packages/spoke/` 原地保留且保持只读。

## 依赖方向与模块边界

全部依赖方向沿用现状并继续由机械门禁守卫：

- **服务端依赖方向**：`server/gate` 依赖 `server/arena`，反向禁止。
- **客户端依赖方向**：`client/gate` 依赖 `client/arena_view` 与 `client/arena_panels`；`client/arena_panels` 仅在选色配置中单向读取 `client/arena_view/api.lua` 暴露的共享配色，反向禁止。
- **共享端依赖方向**：`common/arena_messages` 可依赖 `common/arena_rules`，反向禁止（`common/arena_rules` 不得依赖 `common/arena_messages`）。
- **跨端与无环约束**：`server/` 与 `client/` 均可依赖 `common/` 下的共享模块；严禁 `server/` 与 `client/` 互相 `require`，严禁三端任意依赖环。
- **唯一公开门面**：目录即深模块，跨目录 `require` 必须且只能经过唯一公开门面 `*/api.lua`（纯转发，不承载实现），继续禁止 `init.lua` 与深层穿透目录内部模块。
- **Spoke 只读镜像**：`common/packages/spoke/` 保持上游 `a665942` 只读镜像与 `docs/spoke_vendor_manifest.json` 逐字节校验不变，禁止修改其中任何文件或深层引用其内部模块。

> Spoke 演进说明（[ADR-0005](0005-spoke-dual-track-and-import-whitelist.md)）：只读镜像已整体升级至上游 `0538aeb` 并重算清单；下方“宿主授权边界”中 `require("common.packages.spoke.api")` 的 `is_spoke_importer` 白名单已修订为低频控制面、事务协作者与客户端面板深模块白名单，深层穿透仍禁止。SE 引擎全局白名单继续仅限 `server/gate/host.lua` 与 `client/gate/bootstrap.lua` 两个文件，模块目录归属、依赖方向与旧路径过渡结论均保持不变。

## 宿主授权边界

- **授权只随入口文件移动，不扩大范围**：SE 引擎全局（`.luacheckrc` 按文件白名单）与 `require("common.packages.spoke.api")` 授权（`tests/native/repo_contracts_test.lua` 的 `is_spoke_importer`）仅属于两个宿主适配入口文件：
  - `server/app/host.lua` → `server/gate/host.lua`
  - `client/app/bootstrap.lua` → `client/gate/bootstrap.lua`
- **禁止扩大到整个接入模块**：`server/gate/` 与 `client/gate/` 内的其余文件（如 `runtime.lua`、`purchase.lua`、`persistence.lua`、`projection.lua`、`interpolation.lua`、`camera.lua`、`input.lua` 等）继续保持零引擎全局依赖，且禁止导入 `common.packages.spoke.api`。
- **客户端配色与布局留在本端**：不为消除 `client/arena_panels` 对 `client/arena_view` 的单向配色引用，把 RGB 配色表、布局工具或只读代理搬入 `common/arena_rules`。

## 旧路径过渡规则与既有 ADR 关系

- **分阶段迁移，不留兼容别名**：按“共享端 → 服务端 → 客户端”三个阶段顺序迁移。每个阶段在同一变更内同步更新被迁模块的全部 `require`、调用方测试、路径引用与机械门禁，不保留旧路径转发文件或兼容别名。
- **旧路径按文件生效边界**：在对应端的文件实际迁移落地之前，旧路径（`common/kernel`、`common/protocol`、`server/core`、`server/app`、`client/app`、`client/feedback`、`client/ui_kit`）继续有效；机械门禁中的资源 URI 扫描根、宿主授权文件、UI 原地重排扫描名单与负例路径随对应文件同步切换，不提前替换。
- **既有 ADR 决策不变**：
  - [ADR-0001](0001-repository-foundation.md) 的三端分层与 `*/api.lua` 深模块边界、Spoke `a665942` 只读镜像、`.eggy-workspace` 与 dry-run 优先安全契约、以及质量门禁分工全部保持有效，仅同步标注受迁移影响的实现路径。
  - [ADR-0002](0002-snapshot-cadence-and-clipping.md) 的 30 Hz 权威模拟、10 Hz 快照广播、50 m 本地蛇头裁剪、3 位小数坐标、现行协议 v3（首批迁移基线曾为 v2，演进记录见 ADR-0002）、按账号单播（无本地蛇时全量退化）与热路径零新增临时分配基线全部保持有效，仅同步标注受迁移影响的实现路径。

## 已否决的备选

- **保留旧路径兼容别名或双入口转发**：会在过渡期制造双真源与引用漂移，削弱深模块边界检查并增加后续清理负担。
- **把 SE 引擎全局与 Spoke 授权放宽到整个 `server/gate/` 与 `client/gate/`**：会让纯 Lua 的拍驱动、购买编排、持久化、投影与输入模块失去零引擎依赖的机械守卫。
- **在目录迁移中同步缩小接口、拆分业务目录或引入 `netpack` / `datacenter` / `watchdog` / Actor 框架**：把纯路径迁移与行为改动混在一起，显著扩大回归面，且违背当前无运行框架的轻量架构。
- **把客户端配色、布局工具或只读代理上移到 `common/arena_rules`**：会污染双端共享规则模块的职责边界，并让客户端表现细节泄漏到共享层。

## 后果

- 共享端迁移须同步更新 `tests/native/repo_contracts_test.lua` 中的资源 ID 分层扫描根与负例路径，以及 `tests/native/lint_test.lua` 中的对应负例路径。
- 服务端与客户端迁移须分别同步更新 `.luacheckrc`、`tests/native/lint_test.lua`、`tests/native/repo_contracts_test.lua`（含 `is_spoke_importer`、`UI_INPLACE_REFLOW_FILES` 与负例）及 `tests/unit/snake/layout_util_test.lua` 的源码扫描名单。
- 每次分阶段迁移均须通过 `lua tools/cli.lua test fast --no-cache` 与 `lua tools/cli.lua emmylua`；全部迁移合入前须通过 `lua tools/cli.lua test full --no-cache` 并复核满员性能契约。
- 目录更名在宿主部署时会产生旧路径删除计划；向宿主应用前仍须按 [ADR-0001](0001-repository-foundation.md) 先执行 `lua tools/cli.lua deploy` 预演复核删除清单，再经显式 `--apply --allow-delete` 授权。
- 后续若需进一步缩小接口（如将投影、插值与相机目标收入 `client/arena_view`，或为购买/档案独立设目录），须另立独立变更，在证明调用方负担确实降低后先迁消费者并补齐等价行为测试，再删除旧导出。

## 后续说明：客户端视图接口收口（#57、#58）

- 首批迁移时的 `client/gate/projection.lua`、`interpolation.lua`、`camera.lua` 与 `read_only.lua` 已完成职责迁移并删除；现行实现位于 `client/arena_view/`。这些视图内部文件继续遵守零引擎全局、零 Spoke 依赖，两个宿主入口的授权边界不变。
- `client/arena_view/api.lua` 已收敛为会话型 `ArenaView` 与共享视觉 `Config`；外观、实体描述模型、技能表现模型和渲染同步器不再是公开零件。`client/gate/api.lua` 仅保留 `Bootstrap` 与 `Input`，宿主只读快照替代内部投影和视图模型探针。
- 快照校验、单调门禁、插值、相机和两条独立渲染流由 `ArenaView` 统一编排。两条流仅共用宿主注入的渲染工厂，描述符 ID 空间与句柄生命周期保持独立；无工厂纯数据运行、延迟挂接、异常隔离与幂等释放均由公开行为测试固定。
- 原投影、插值、相机与手工双流浅层测试已按“替换而非叠加”删除或改写为公开门面行为测试，宿主集成统一观察只读快照。Luacheck 与 Spoke 负例已改用 `client/arena_view/projection.lua`，守卫强度不变。
- #51 双轴审查修复进一步固定：纯数据 `ArenaView:receive_message` 默认先经共享协议校验再原子提交两流，不消费被拒绝快照序号；`client.gate` 的 `Channel:receive_wire` 已完成协议解码归一化，宿主监听器通过内部约定 `ArenaView:receive_channel_message` 复用已验证消息，不重复执行 schema 归一化分配；只读迭代不暴露底表；单会话单工厂与单份外观初始化；销毁逐句柄隔离且失败可重试，宿主与默认 World 句柄保留失败释放状态供重试；技能瞬态推进与快照 reconcile 的视觉时钟按已推进水位单调不减；`server/gate/api.lua` 仅保留 `Host`，存储与购买异常覆盖移至测试支撑层。
- 本说明只记录 ADR-0003 预留演进路径的落地结果，不改写首批“只迁路径、不改行为”的历史，也不改变 ADR-0001、ADR-0002 的部署安全、协议与性能决策。购买与档案接口是否继续深化仍由后续独立变更决定。

## 后续说明：只读代理基础设施收敛（Batch 1）

- 客户端 RGB 配色表与布局工具继续严格留在本端（`client/arena_view/` 与 `client/arena_panels/`），不向 `common/arena_rules/` 泄漏表现细节。
- 原先在三端 6 处重复实现的通用纯 Lua 只读代理元表（空原始键、`__metatable = false`、`__pairs` 闭包返回 `state = nil`）已收敛为 `common/arena_rules/config.lua` 的共享函数，并经 `common/arena_rules/api.lua` 导出 `freeze(value, err_prefix, shallow)` 供三端复用。

## 后续说明：服务端内部模块收敛（Batch 2）

- 7 个一方职责目录、单向依赖拓扑（`server/gate -> server/arena`）、唯一公开门面 `*/api.lua` 形状及 SE 引擎全局白名单（仍仅限 `server/gate/host.lua` 与 `client/gate/bootstrap.lua`）全部保持不变。
- `server/arena/` 内部由 32 文件收敛为 13 文件严格无环 DAG（`spatial_grid` → `state` → `pickups`/`snapshot` → `collision` → `movement`/`combat_skills` → `placed_skills` → `skills` → `commands` → `npc` → `simulation` → `api`），`server/arena/api.lua` 继续仅导出 `{ Simulation, PHASES }`。
- `server/gate/` 内部由 7 文件收敛为 5 文件严格无环 DAG（`goods_catalog` → `persistence` → `purchase` → `host` → `api`）：`runtime.lua` 并入 `host.lua`、`transactions.lua` 并入 `persistence.lua`，`server/gate/api.lua` 继续仅导出无元表的 `Host`（精确 11 键，含 6 个公开运维 API）。

## 后续说明：客户端内部模块收敛（Batch 3）

- 7 个一方职责目录、单向依赖拓扑（`client/gate -> client/arena_view`、`client/gate -> client/arena_panels`、`client/arena_panels -> client/arena_view` 单向配色读取）、唯一公开门面 `*/api.lua` 形状及 SE 引擎全局白名单（仍仅限 `server/gate/host.lua` 与 `client/gate/bootstrap.lua`）全部保持不变；`client/main.lua` 与 `client/gate/api.lua` 零改动。
- `client/arena_view/` 内部由 11 文件收敛为 5 文件（`visual_config` → `projection` → `effects_model` → `arena_view` → `api`），`client/arena_view/api.lua` 继续仅导出 `{ ArenaView, Config }`。
- `client/arena_panels/` 内部由 21 文件收敛为 9 文件（`ui_tokens`、`ui_layout` 吸收 `layout_util`、新建共享底座 `panel_base` 吸收 `panel_runtime`/`read_only`/技能真源、以及 5 个面板单文件合并 + `api`），`client/arena_panels/api.lua` 继续保持精确 9 键公开门面。
- `client/gate/` 维持 4 文件结构（`channel`、`input`、`bootstrap`、`api`），内部合并统一 `UiNode` 适配器、4 标量按钮色缓存、共用 `Vector3` 写入与极简 Manual `SpokeTree` 壳，对外精确 14 个 `Bootstrap` 函数与 `Input` 接口全部保持不变。


