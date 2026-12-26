# 实机性能验证

## 目标与边界

`perf` 把实机性能验证拆成两层：`sample` 负责保存一轮可追溯证据，`compare` 负责多轮对照裁决。它测量服务端 `Heartbeat` 与客户端 `FrameUpdate` 的**回调间隔**，同时保存真人数量、NPC 配置目标、客户端可见 NPC 峰值、本地实体观察、tick 推进、日志和最终截图。

这不是内部 CPU  profiler，也不是网络、包体或发布门禁。`callback_interval_ms` 包含调度等待，不能解释为 Lua 或渲染代码自身的 CPU 成本；`33.333ms` 只是 30 Hz 回调间隔的长帧观察阈值。单次样本、一次 `play start` 成功或一张截图都不能单独证明性能达标。

工具默认不部署代码、不重启编辑器进程、不自动切换地图配置，也不自动执行 A/B。采样前必须按现有流程确认目标地图中的代码版本，并保证编辑器已登录、目标地图已打开且 RPC 可用。其他编辑器实例不应被停止或复用。

多实例并存时先确认目标实例，再用 `--editor-instance` 定向；不带实例时 `editor status` 会如实报 `INSTANCE_AMBIGUOUS`，`editor open` 也不会再启动重复实例。采样前用 `deploy --apply --allow-delete` 把仓库代码同步进宿主并推送进已打开的地图，直到输出 `editor_verified=true`：地图里残留旧代码时，探针仍在跑，但测到的行为和界面都不是当前提交（本轮曾因宿主代码停在 12 月 23 日，旧复活界面倒计时停在 `0.0s` 且不会自动复活）。

## 单轮采样

先启动目标地图并确认其就绪：

```powershell
lua tools/cli.lua deploy --apply --allow-delete
lua tools/cli.lua editor status --editor-instance <实例>
lua tools/cli.lua editor open --editor-instance <实例> --map <map-id> --wait 120
lua tools/cli.lua perf sample --editor-instance <实例> --window 60 --tier 1 --roster npc --viewport 1280x720 --seed-color 3 --tag baseline
```

默认证据写入 `evidence/perf-<UTC时间戳>/report.json`，并保留 `final.png`。常用选项：

- `--timeout <秒>`：进入试玩、挂载和停止等单阶段超时，默认 120。
- `--window <秒>`：双端采样窗口，默认 60；正式对照建议至少 30。
- `--tier <1..49>`：预期真人数量。工具只核对实际人数，不会自动凑局。
- `--roster npc|human|balanced`：负载口径。`human` 要求 50 真人；`balanced` 目前只记录混合场景，不自动平衡人数。
- `--mode default|blitz`：报告标签，不会修改地图或对局配置。
- `--viewport WxH|4x3`：进入试玩前设置编辑器画幅。
- `--editor-instance <id>`：目标编辑器实例（地图名、pid 或 HTTP 端口）；多实例并存时必填。
- `--tag baseline|candidate`：对照组标签。
- `--keep-open`：显式保留试玩。报告会写 `stop_ok="skipped"` 和 `idle_confirmed=false`，不会谎称已清理到编辑态。
- `--no-final-screenshot`：仅排障时跳过最终视觉证据。
- `--output <目录>`：指定证据目录。

每轮默认先停止既有试玩、设置画幅，再启动新的 `play_session`。挂载后确认 `latest_tick` 增长，通过公开输入接口选色，读取服务端实际真人数和 `Config.NPC.TIERS` 推导的 NPC 目标，再启动双端探针。窗口结束后依次停止并清理探针，读取当前会话日志，保存最终截图，最后执行 `play stop` 并确认 `edit_mode=true`、`in_game_runtime=false`、`editor_state=idle`。

NPC 目标以源码配置为准：

| 实际真人数量 | NPC 目标 |
| --- | ---: |
| 1–49 | 50 |
| 50–59 | 40 |
| 60–69 | 30 |
| 70–79 | 20 |
| 80–89 | 10 |
| 90 及以上 | 0 |

客户端 `visible_max` 只是 50 m 裁剪和快照下行后的可见峰值，不等于全图 NPC 总数。默认单人编辑器样本只能满足 `1 真人 + 50 NPC 配置目标` 的口径；50 真人等多端场景必须由外部真实客户端先凑局，否则样本失败，不能改写报告伪装达标。

## A/A 噪声标定

同一代码、同一地图、同一画幅和同一负载下，先采集两组独立会话。每侧至少五份，不能只把同一份报告复制多次；`play_session` 重复会被拒绝。

```powershell
lua tools/cli.lua perf sample --window 60 --tag baseline --output evidence/perf-aa-b1
lua tools/cli.lua perf sample --window 60 --tag baseline --output evidence/perf-aa-b2
# 继续采集 baseline 与 candidate 两组独立会话，每组至少五轮。

lua tools/cli.lua perf compare `
  --baseline evidence/perf-aa-b1/report.json,evidence/perf-aa-b2/report.json,evidence/perf-aa-b3/report.json,evidence/perf-aa-b4/report.json,evidence/perf-aa-b5/report.json `
  --candidate evidence/perf-aa-c1/report.json,evidence/perf-aa-c2/report.json,evidence/perf-aa-c3/report.json,evidence/perf-aa-c4/report.json,evidence/perf-aa-c5/report.json
```

A/A 的理想结果是 `no_measurable_difference`。如果同代码对照已经出现超过噪声底线的稳定差值，应先检查后台负载、编辑器状态、人数、画幅和采样窗口，不要继续解释 A/B。

首轮 A/A 标定在同一代码、`1280x720`、`window=30`、`1 真人 + 50 NPC` 下完成 5 对独立会话（`evidence/perf-aa-r2-b1..b5` 与 `c1..c5`，对照报告 `evidence/perf-aa-r2-compare/report.json`），裁决为 `no_measurable_difference`：

| 指标 | baseline 中位数 | candidate 中位数 | 差值 | 噪声底线 |
| --- | ---: | ---: | ---: | ---: |
| 服务端 `p95_ms` | 33.333 | 33.333 | 0.000 | 0.500 |
| 服务端 `p99_ms` | 33.333 | 33.333 | 0.000 | 0.500 |
| 服务端 `long_ratio` | 0.000 | 0.000 | 0.000 | 0.010 |
| 客户端 `p95_ms` | 19.313 | 17.795 | -1.518 | 6.328 |
| 客户端 `p99_ms` | 41.104 | 39.653 | -1.450 | 29.404 |
| 客户端 `long_ratio` | 0.015 | 0.014 | -0.001 | 0.015 |

服务端 `Heartbeat` 回调间隔稳定在 30 Hz 的 33.333 ms，没有超过 33.333 ms 的长帧，因此服务端指标在单真人负载下分辨不出差异；客户端回调间隔的轮间波动大于差值，属于当前编辑器环境的噪声。

## A/B 对照

先为 baseline 代码采集至少五轮，再按人工确认的部署流程切换 candidate 代码，保持 env、scenario、plan 和稳定运行配置一致，采集另外至少五轮。`perf` 不会自动部署或交替切换代码。

```powershell
lua tools/cli.lua perf compare `
  --baseline evidence/perf-base-1/report.json,evidence/perf-base-2/report.json,evidence/perf-base-3/report.json,evidence/perf-base-4/report.json,evidence/perf-base-5/report.json `
  --candidate evidence/perf-cand-1/report.json,evidence/perf-cand-2/report.json,evidence/perf-cand-3/report.json,evidence/perf-cand-4/report.json,evidence/perf-cand-5/report.json `
  --output evidence/perf-compare-ab
```

比较按输入顺序配对，使用双端 `p95_ms`、`p99_ms` 和 `long_ratio` 的跨轮中位数差值，并以两侧观测波动和最小噪声底线约束结论：

- `faster`：显著差值全部指向 candidate 回调间隔或长帧占比下降。
- `slower`：显著差值全部指向 candidate 回调间隔或长帧占比上升。
- `no_measurable_difference`：所有差值都落在噪声范围内。
- `inconclusive`：样本不足、会话重复、配置不兼容、探针污染、方向冲突或报告结构无效。

`compare` 成功生成报告即返回 0，包括 `slower` 和 `inconclusive`；性能结论只看报告中的 `verdict`。文件读取、JSON 解析或报告写入失败才返回 1。不要把进程退出码当成性能通过门禁。

## 失败与证据审查

以下情况使 `sample` 返回 1 且报告为 `status="invalid"`：未进入新会话、客户端未挂载、tick 不推进、实际负载不符、探针 token 不匹配、无效样本、容量溢出、探针异常、客户端全程未观察到本地实体、日志错误或告警、截图失败、清理失败，以及停玩后未确认编辑态空闲。工具仍会尽力保存已观测状态并完成后续清理。

客户端探针通过公开输入接口让本地蛇沿固定轨道绕行以降低阵亡概率，但自然阵亡与自动复活属于正常玩法。窗口内出现 `local_missing_count > 0` 只记入证据，不再判无效；有效性要求窗口内至少一次观察到本地实体（`local_seen_count > 0`），并能看到 tick 与渲染推进。

审查报告时至少同时查看：

- `build/env/scenario/plan/runtime`：代码、环境、负载与窗口是否可比。
- `server/client.interval`：样本数、均值、分位数、最大值和长帧占比。
- `server/client.work`：是否真正观察到预期负载和持续推进，而不是只采集到空场景。
- `trace`：当前 `play_session` 的错误、告警及明细。
- `stop_ok/idle_confirmed`：本轮是否真正清理完成。
- `final.png`：最终画面是否符合场景；截图只是视觉证据，不用 OCR 数字替代结构化报告。

只有满足上述证据边界的有效报告才进入 `compare`。实机未登录、RPC 未就绪或采样未执行时，应明确报告“实机验证未执行”，不能用离线测试结果替代。
