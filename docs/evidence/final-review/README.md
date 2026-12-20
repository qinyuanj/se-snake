# 最终 Code Review 修复证据与边界说明

本文件记录本次 `implement-spec` 最终 review 中无法由单一代码断言完整覆盖的口径、阻塞与验收边界。所有结论均以仓库内真源文档、引擎 API 声明与自动化测试为依据。

## 1. 出生保护 / 金钟罩双蛇头对撞规格收敛

- 冲突来源：`docs/design/gameplay-spec.md` 第 2.1 节明确出生保护期间“不会撞死其他玩家（碰撞判定按穿过处理）”，而原第 2.5 节表格写成“仅一方无敌：仅无保护方死亡”；issue #1 的实现决策又要求金钟罩与出生保护适用统一无敌矩阵、双头对撞安全穿过。
- 收敛口径：以 2.1 与统一无敌矩阵为准，双方均无无敌时同归于尽；任一方处于金钟罩或出生保护时双头按穿过处理，双方均不死亡且不产生击杀归属。
- 已同步更新 `docs/design/gameplay-spec.md` 第 2.5 节对撞表与第 4.3 节金钟罩说明，并在 issue #1 留下中文收敛评论；实现与测试同步更新，未静默选择。

## 2. `GM_INJECT` 事件入口验收口径

- issue #1 仅要求保留 `Snake_GM` 自定义事件用于调试 / 运维注入，并列入领域事件；玩法规格书未定义任何会改变积分、存活、掉落或经济的具体 GM 动作语义。
- 因此当前验收口径为：严格校验 payload 后经特权闸门产生 `GM_INJECT` 领域事件，不改变正常玩家权威状态；非法 payload 静默拒绝，普通玩家经 RemoteEvent 伪造 `gm_command` 被拒绝。
- 证据测试：`tests/unit/snake/server_core_test.lua` 与 `tests/unit/snake/real_engine_adapter_test.lua` 均断言 GM 指令只产生事件且不改写蛇体状态。

## 3. Bootstrap 相机 `CFrame.LookAlong` 分配阻塞

- `client/app/bootstrap.lua` 已复用预分配的 `Vector3`：渲染单位位置 / 缩放向量在创建时分配并在 `_set_transform` 原地写分量；相机 focus / position / direction / up 向量在会话中首次使用时分配并逐帧复用。
- 阻塞：`EggyAPI.lua` 声明 `CFrame.LookAlong(at, dir, up)` 每次返回新的 `CFrame`，`CFrame` 未提供逐分量就地写入或原地重置旋转的 API。若要保持当前关注点与方向解算行为，只能在需要更新相机朝向时接受一次引擎 `CFrame` 构造。
- 处理：保留现有 `CFrame.LookAlong` 行为，不再额外构造其输入向量；宿主测试夹具进一步断言稳态帧 `Vector3.New` 零新增、`CFrame.LookAlong` 仅随相机朝向刷新调用，并校验本阻塞说明。

## 4. 视觉时序与权威时序边界

- 权威时序唯一来源是 `common/kernel/config.lua` 与服务端事件携带的 `duration_ticks`；`client/feedback/model.lua` 的飞行、落地、持续、护盾与斩击时长均从 `Config` 或事件字段派生。
- `client/feedback/visual_config.lua` 的 `TIMING` 仅保留两个纯表现层瞬态脉冲：墨汁炸弹爆炸淡出与自动炮台命中连线留存。墨汁炸弹在服务端为瞬发判定，没有同名权威特效时长可引用；自动炮台权威攻击间隔为 `0.25 s`，30 Hz 下由服务端以 7/8 tick 交替调度，并非 6 tick 常量。
- 因此这两个字段已在源码中文注释中明确标注“仅表现层、不参与权威判定”，避免被误当作玩法时序真源；相关结论由视觉反馈测试与静态审查共同约束。
