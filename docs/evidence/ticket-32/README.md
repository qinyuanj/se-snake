# #32 满员性能与热路径验收说明

## 环境与夹具

- 仓库/分支：`D:\dev\github\se-snake100-wt\ticket-32`，`ticket/32`，起点 `4ef9b3a62682fad538a0698d629e29e3e9646ab9`（与 `feat/spec-1-snake-v1` 基点一致）。
- 定标配置（`common/protocol/constants.lua`）：协议版本 `VERSION = 2`；`SNAPSHOT.BROADCAST_HZ = 10`、`INTERVAL_TICKS = 3`、`CLIP_ENABLED = true`、`CLIP_RADIUS_M = 50`、`POSITION_DECIMALS = 3`。
- 离线满员夹具：`tests/support/full_room.lua` 构造 100 条蛇（默认 10/30/50/80 积分档位）、100 个自然拾取物 + 300 个爆出物 = 最多 400 个拾取物、60 个放置物（AutoTurret / MudSwamp / DisguiseMine 各 20 个），并支持 `npc_count` 追加 NPC 与 `step_npc_ai()` 直接压测 NPC 决策。
- 压测方法：使用 Lua `os.clock()` 与 `collectgarbage("count")`，先预热 30 拍、完整 GC 两次后停止 GC，再统计稳态 60–300 次迭代的耗时与堆增长；快照线格式数据以 `Snapshot.write_wire` 输出后经 `Protocol.decode` 校验实体数量。数值来自本地临时探针 `lua tmp/probe.lua`（`tmp/` 不入库），同一夹具与断言已固化在 `tests/unit/snake/performance_test.lua`。

## JUD-2 热路径审查覆盖

| 审查范围 | 关键文件与实现 | 结论 |
| :--- | :--- | :--- |
| 主循环与 tick 调度 | `server/core/tick.lua`、`server/core/simulation.lua`、`server/core/spawn.lua`、`server/core/movement.lua`、`server/core/events.lua`、`server/core/revive.lua`、`server/core/session.lua` | 十阶段调度改为单一 `Tick.step`；蛇身节数组按 `MAX_SEGMENTS` 一次预分配，移动路径初始容量 128 并扩容预填，事件槽字段预填，复活等待缓冲复用；满员稳态 `0.0031 KB/tick`。 |
| 碰撞/范围查询 | `server/core/spatial_grid.lua`、`server/core/collision.lua`、`server/core/auto_turret.lua`、`server/core/disguise_mine.lua`、`server/core/scalpel.lua`、`server/core/area_skills.lua`、`server/core/mud_swamp.lua` | 10 m 均匀空间网格，单元格头、实体链表、候选标记与候选槽全部预分配；范围查询只读写数组与标量，无逐候选临时表。 |
| 吸附 | `server/core/absorption.lua` | 直接接触与磁吸均走网格单元范围扫描，复用拾取物槽位与蛇头链表；吸附推进只更新标量坐标，拾取事件写入预分配事件槽。 |
| NPC 决策 | `server/core/npc_ai.lua` | 目标搜索使用预分配 `perimeter_cells` 与网格链表，技能几何检测走网格，转向/目标/随机种子全部复用蛇体标量字段；20 NPC `0.4167 ms/step`、`0.0042 KB/step`。 |
| 快照序列化 | `common/protocol/snapshot_encoder.lua`、`server/core/snapshot.lua`、`server/app/runtime.lua`、`server/app/host.lua` | `Protocol.SnapshotEncoder` 复用 token 输出数组、各类行记录与蛇身节数组，按 schema 字段序直接写出 JSON；`Snapshot.write_wire` 按本地蛇头 50 m 裁剪并在无本地蛇时退化全量；宿主逐玩家 `FireClient`。 |
| 客户端帧路径 | `client/app/interpolation.lua`、`client/app/projection.lua`、`client/feedback/entity_model.lua`、`client/feedback/renderer.lua`、`client/app/bootstrap.lua` | 插值槽位、只读视图包装、蛇/拾取物记录按需扩容后复用；实体模型复用 `backing` 与 `_descriptors` 数组，帧间只更新字段；`0.1200 ms/frame`、`0.0000 KB/frame`（16 蛇/83 拾取）。 |

## 满员压测数据

### 1. 帧耗时与分配

| 场景 | 帧耗时 | 堆增长/拍 | 备注 |
| :--- | ---: | ---: | :--- |
| 30 Hz 主循环（100 蛇 + 400 拾取物 + 60 放置物） | `4.0333 ms/tick` | `0.0031 KB/tick` | 预热 30 拍，统计 120 拍，存活 100 条蛇 |
| 20 个 NPC 决策 | `0.4167 ms/step` | `0.0042 KB/step` | 预热 30 步，统计 60 步 |
| 流式快照编码（50 m 裁剪态） | `0.8500 ms/snapshot` | `20.26 KB/snapshot` | 线格式 `17.85 KB/snapshot`，其中临时量约 `2.41 KB/snapshot` |
| 客户端帧路径（插值 + 实体描述同步） | `0.1200 ms/frame` | `0.0000 KB/frame` | 16 蛇/83 拾取，预热 8 帧，统计 300 帧 |

### 2. 快照体积与带宽定标

| 场景 | 快照体积 | 实体数量（蛇/拾取/放置） | 30 Hz 全量带宽 | 10 Hz 全量带宽 | 10 Hz 裁剪带宽 |
| :--- | ---: | :--- | ---: | ---: | ---: |
| 默认满员（全量） | `101,659 B` | 100 / 400 / 60 | `2,978.29 KB/s` | `992.76 KB/s` | — |
| 默认满员（50 m 裁剪） | `18,279 B` | 16 / 83 / 9 | — | — | `178.51 KB/s` |
| 20 节蛇满员（全量） | `146,697 B` | 100 / 400 / 60 | `4,297.76 KB/s` | — | — |
| 20 节蛇满员（50 m 裁剪） | `26,240 B` | 16 / 83 / 12 | — | — | `256.25 KB/s` |

## 性能定标结论

1. **模拟保持 30 Hz**：主循环单拍 `4.0333 ms` 远低于 `33.3 ms` 帧预算，无需牺牲权威判定频率。
2. **快照广播定为 10 Hz**：每 3 tick 发送一次，配置写入 `Protocol.SNAPSHOT.BROADCAST_HZ = 10`；`INTERVAL_TICKS = TICK_RATE / BROADCAST_HZ` 由协议层计算并在加载期断言为整数。
3. **默认启用 50 m 裁剪**：以本地玩家蛇头为圆心，保留本地蛇及半径内蛇头/蛇身节、拾取物、放置物、飞行物与特效；无本地蛇时退化为全量。`CLIP_ENABLED`、`CLIP_RADIUS_M` 均可调。
4. **位置保留 3 位小数**：`POSITION_DECIMALS = 3`，由流式编码器按定点数写出，兼顾插值精度与线格式体积。
5. **协议版本升级为 2**：相关协议、宿主、客户端投影与适配测试均已同步到 v2 与 10 Hz 节拍；旧版本报文继续被 `VERSION_MISMATCH` 拒绝。
6. **首版不引入增量/基线确认协议**：10 Hz + 50 m 裁剪已将单客户端带宽从 `2.98–4.30 MB/s` 降至 `0.18–0.26 MB/s`，相对 30 Hz 全量约降 `16.7–16.8` 倍；增量方案留待真实网络数据触发后再立项。

## 自动化覆盖

- `tests/unit/snake/performance_test.lua`（7 项）：协议定标配置与版本 2、主循环稳态堆增长、20 NPC 决策堆增长、流式快照复用预算、客户端帧路径堆增长、宿主 10 Hz 广播节拍、50 m 裁剪范围与本地玩家保留。
- 同步更新的协议与宿主测试：`protocol_test.lua`、`bootstrap_smoke_test.lua`、`client_adapter_test.lua`、`client_bootstrap_projection_test.lua`、`client_projection_test.lua`、`host_adapter_test.lua`、`host_persistence_test.lua`、`movement_test.lua`、`real_engine_adapter_test.lua`。
- 机械契约与静态检查：`tests/native/lint_test.lua`、`tests/native/repo_contracts_test.lua` 由 `test fast` / `test full` 覆盖，另执行 `lua tools/cli.lua emmylua`。

## 门禁结果

以下结果在合并最新 `feat/spec-1-snake-v1`（`4ef9b3a62682fad538a0698d629e29e3e9646ab9`，合并时 `Already up to date`）后、按顺序执行并全部退出码 0：

| 门禁 | 结果 |
| :--- | :--- |
| `lua tools/cli.lua test fast` | `468 successes / 0 failures / 0 errors / 0 pending`（46 files ran，6 cached） |
| `lua tools/cli.lua test full` | `491 successes / 0 failures / 0 errors / 0 pending`（5 files ran，49 cached） |
| `lua tools/cli.lua emmylua` | `emmylua: 门禁通过，0 条存量诊断均在基线内` |

机械契约由 `tests/native/lint_test.lua` 与 `tests/native/repo_contracts_test.lua` 随 `test fast` / `test full` 覆盖并通过。

## 未覆盖与阻塞

1. **未做真实编辑器百人真人试玩**：本轮按用户允许采用离线满员压测与真实数据夹具取证，未启动 editor-cli 试玩会话（若执行必须使用 `--editor-instance 41060`、地图 `百人贪吃蛇大战` / `map_id 6b25ec3e50507692e8741006`，且不提交 `.eggy-workspace`）。因此真实引擎宿主逐帧构造 `Vector3`/`CFrame`/RenderUnit 的引擎对象分配、百人真实网络抖动与平台序列化开销尚未实测；离线测试覆盖投影插值与实体描述同步，不覆盖引擎对象分配。
2. **调用方消息构造与入站解码不在零分配断言内**：`Commands:submit` 会为每条待结算指令复制消息表，`Runtime:receive_wire` 会解码网络报文；若 100 名真人每 tick 连续发送方向输入，入站消息表分配属于调用方/协议边界成本，本轮压测只覆盖稳态 `Tick.step` 与快照广播，未把该入口计入 `ms/tick` 与 `alloc_KB/tick`。
3. **快照编码保留最终字符串分配**：流式编码器消除逐实体临时表，但必须返回最终线格式字符串，稳态堆增长中约 `17.85 KB/snapshot` 为最终字符串、约 `2.41 KB` 为有界临时量；这是 Lua 字符串不可变约束下的预期成本，不是零分配。
4. **无本地蛇场景仍为全量快照**：等待态、观战或无真人玩家时按 ADR-0002 退化全量，未实现观察者裁剪中心；若未来出现大量无蛇观察者需另立 ADR。
5. **未实现增量快照**：当前裁剪快照仍为逐客户端全量状态，不含基线确认、丢包恢复与差分合并；已按 ADR-0002 记录为后续可选演进。
