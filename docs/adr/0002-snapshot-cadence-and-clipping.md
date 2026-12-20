---
status: accepted
---

# 0002：满员快照广播节拍、裁剪与坐标精度定标

满员场景下，权威模拟必须维持 30 Hz 以保证移动、碰撞、吸附与技能判定手感；但若沿用每 tick 全量广播快照，100 条蛇 + 400 个拾取物 + 60 个放置物会同时放大服务端序列化开销与每个客户端的网络负载。本 ADR 依据离线满员压测数据，定标快照广播频率、按本地玩家裁剪策略与坐标精度，并将这些参数收敛为协议层可调配置。

> 路径过渡说明：本 ADR 的 30 Hz 模拟、10 Hz 快照、50 m 裁剪、3 位小数、协议 v2、单播策略与热路径性能基线全部保持有效。受 [ADR-0003](0003-module-directory-layout.md) 影响的实现路径随对应文件迁移切换；在对应文件实际迁移前，文中列出的旧路径继续有效。

## 决策

- **模拟节拍保持 30 Hz**：`common/kernel/`（迁移目标 `common/arena_rules/`）的 `Config.TICK_RATE = 30` 不变，`server/core/tick.lua`（迁移目标 `server/arena/tick.lua`）作为固定十阶段主循环的单一调度入口；不通过降低模拟频率换取带宽。
- **快照广播降至 10 Hz**：`common/protocol/constants.lua`（迁移目标 `common/arena_messages/constants.lua`）新增 `Protocol.SNAPSHOT` 配置，单一真源为该文件，由 `common/protocol/protocol.lua`（迁移目标 `common/arena_messages/protocol.lua`）暴露并计算 `INTERVAL_TICKS = TICK_RATE / BROADCAST_HZ = 3`；`server/app/runtime.lua`（迁移目标 `server/gate/runtime.lua`）按 `tick % INTERVAL_TICKS == 0` 触发快照，而不是每 tick 发送。
- **按本地蛇头 50 m 裁剪**：`CLIP_ENABLED = true`、`CLIP_RADIUS_M = 50`。广播路径 `server/core/snapshot.lua`（迁移目标 `server/arena/snapshot.lua`）的 `Snapshot.write_wire` 以本地玩家 **SnakeHead / 蛇头** 为圆心筛选实体；本地蛇始终保留，非本地蛇只要蛇头或任一 **SnakeSegment / 蛇身节** 落入半径内即保留，拾取物按中心点、放置物/飞行物/特效按中心点加自身半径判定。客户端尚未出生或无本地蛇时退化为全量快照。宿主 `server/app/host.lua`（迁移目标 `server/gate/host.lua`）在存在真人玩家时逐玩家生成裁剪快照并 `FireClient`，无真人玩家时才广播全量快照。
- **坐标统一保留 3 位小数**：`POSITION_DECIMALS = 3`，由 `common/protocol/snapshot_encoder.lua`（迁移目标 `common/arena_messages/snapshot_encoder.lua`）的流式线格式编码器按定点数写出，避免无意义的浮点尾数扩大网络负载。
- **协议版本升级为 2**：`Protocol.VERSION = 2`。快照节拍、裁剪语义与线格式精度属于双端协议行为变更，旧版本客户端必须经版本校验被拒绝；相关单元测试与宿主适配测试同步更新。
- **热路径零新增临时分配的实现基线**：`Protocol.SnapshotEncoder` 与 `Snapshot.write_wire` 复用输出 token 缓冲、行记录与蛇身节数组，不再为每个实体创建整棵快照树；`server/core/spatial_grid.lua`（迁移目标 `server/arena/spatial_grid.lua`）以 10 m 均匀网格和预分配链表/候选缓冲承接碰撞、吸附、技能范围查询与 NPC 决策，所有 `step_*` 热路径不随实体数量新建临时表、拼接字符串或调用 `string.format`。

## 离线满员压测依据

离线夹具 `tests/support/full_room.lua` 构造 100 条蛇、100 个自然拾取物 + 300 个爆出物（共 400 个拾取物）与 60 个放置物（自动炮台/泥巴沼泽/伪装地雷各 20 个），并可用 `npc_count` 施加 20 个 NPC 决策负载。最近一轮本地实测（`lua tmp/probe.lua`，数据由仓库内同一夹具复算）如下：

| 项目 | 结果 |
| :--- | :--- |
| 30 Hz 主循环（默认满员） | `4.0333 ms/tick`，`0.0031 KB/tick` 堆增长，存活 100 条蛇 |
| 20 个 NPC 决策 | `0.4167 ms/step`，`0.0042 KB/step` 堆增长 |
| 默认满员快照全量 / 50 m 裁剪 | `101,659 B` / `18,279 B`（100 蛇/400 拾取/60 放置 → 16 蛇/83 拾取/9 放置） |
| 20 节蛇满员快照全量 / 50 m 裁剪 | `146,697 B` / `26,240 B`（100 蛇/400 拾取/60 放置 → 16 蛇/83 拾取/12 放置） |
| 带宽：默认满员 30 Hz 全量 / 10 Hz 全量 / 10 Hz 裁剪 | `2,978.29 KB/s` / `992.76 KB/s` / `178.51 KB/s` |
| 带宽：20 节蛇 30 Hz 全量 / 10 Hz 裁剪 | `4,297.76 KB/s` / `256.25 KB/s` |
| 流式快照编码（裁剪态） | `0.8500 ms/snapshot`，线格式 `17.85 KB/snapshot`，堆增长 `20.26 KB/snapshot`（其中临时量约 `2.41 KB/snapshot`，主体为最终字符串） |
| 客户端帧路径（16 蛇/83 拾取） | `0.1200 ms/frame`，`0.0000 KB/frame` |

结论：10 Hz 广播叠加 50 m 裁剪后，单客户端带宽从 30 Hz 全量的 `2.98–4.30 MB/s` 降至 `0.18–0.26 MB/s`，相对同频全量再降约 `3.9–5.6` 倍；主循环与客户端帧路径稳态堆增长接近零。完整证据与覆盖/阻塞说明见 `docs/evidence/ticket-32/README.md`。

## 已否决的备选

- **保留每 tick 全量快照**：20 节蛇场景单客户端约 `4.30 MB/s`，百人房间会同时放大服务端编码与广播压力，且与 JUD-2 的流式复用目标冲突。
- **只降到 10 Hz、不裁剪**：默认满员仍约 `992.76 KB/s`/客户端，20 节蛇更高；未利用本地视野相关性，带宽收益不足。
- **只裁剪、不降频**：30 Hz 裁剪仍约 `535 KB/s`（默认）至 `769 KB/s`（20 节蛇），服务端每 tick 编码次数未减少。
- **首版实现逐客户端增量/基线确认协议**：需要维护逐客户端基线、确认回执与丢包恢复，状态复杂度与测试面显著扩大；当前 10 Hz + 50 m 裁剪已把负载压到目标区间，先保持无状态全量裁剪，若后续真实试玩网络数据证明仍偏高，再另立 ADR 引入增量。
- **把节拍硬编码在运行时**：调参必须改业务代码且无法被双端协议测试统一校验；配置集中在 `Protocol.SNAPSHOT` 才能由协议测试与宿主测试共同守卫。

## 后果

- 调整 `Protocol.SNAPSHOT.BROADCAST_HZ` 时必须保证 `TICK_RATE / BROADCAST_HZ` 为整数，否则 `common/protocol/protocol.lua`（迁移目标 `common/arena_messages/protocol.lua`）在加载期断言失败；`CLIP_RADIUS_M` 与 `POSITION_DECIMALS` 同样通过协议配置统一调整。
- 无本地蛇或房间无真人玩家时仍会生成全量快照，这是等待态/观战退化的已知上界；若未来出现大量无蛇观察者，需要另行增加裁剪中心或观察者策略。
- 快照编码仍必须返回最终线格式字符串，因此不能宣称零分配；JUD-2 要求的是临时表/字符串不随实体数增长，最终字符串与有界临时缓冲记入性能测试预算。
- 协议版本升级到 2 后，任何旧版客户端或测试夹具中的 `version = 1` 报文都必须被 `VERSION_MISMATCH` 拒绝。
