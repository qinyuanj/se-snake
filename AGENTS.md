# se-snake

蛋仔派对世界版百人贪吃蛇大战地图 Lua 源码。

- 三端边界：`common/` 零引擎依赖的纯内核与协议；`server/` 权威逻辑与宿主适配；`client/` 视图与宿主适配；`data/` 只读；`common/packages/spoke/` 只读上游镜像；`tools/` 工具链。
- 验证命令：`lua tools/cli.lua --help`、`lua tools/cli.lua test fast`、`lua tools/cli.lua test full`、`lua tools/cli.lua sync`、`lua tools/cli.lua deploy`、`lua tools/cli.lua docs search`、`lua tools/cli.lua emmylua`、`lua tools/cli.lua smoke`（实机试玩冒烟）。
- 根目录 `eggy.json` 仅供判型；直接调用 `editor-cli code ...` 须加 `--workspace` 指向 `.eggy-workspace` 文件中的宿主路径（否则报 `CODE_BINDING_INVALID`）。
- 编码与 Standards 审查：读 [代码标准](CODING_STANDARD.md)；机械契约见 `tests/native/lint_test.lua` 与 `tests/native/repo_contracts_test.lua`。
- 语言：思考、回复、注释与文档使用中文；代码标识符、文件名与命令保留英文。

## 测试归属与审计约定

- **公开接缝优先**：行为测试只经公开门面 `*/api.lua` 与宿主端口（`FrameUpdate`/`Heartbeat` 等信号、`RemoteEvent`、DataStore、UI/渲染工厂、引擎节点）观察结果。禁止新增 test-only 生产导出、内部状态 getter、手工步进包装或 `options` 注入后门；拆除旧接缝必须迁移全部测试调用方，并在 `tests/native/repo_contracts_test.lua` 加导出/门面防回流守卫。`Layout.compute` 与 `Bootstrap.advance` 的实证表明，调用方会散落在其他面板、视觉反馈、`host_type_semantics` 与生命周期测试中，删除前必须全仓 `rg`（含字符串探针）而非只查工单点名的文件。
- **支撑层不绕过门面**：`tests/support/` 默认只 `require` 各目录 `api.lua` 和工具公开模块。`tests/native/repo_contracts_test.lua` 中的 `SUPPORT_DEEP_REQUIRE_ALLOWLIST` 与 `UNIT_FACADE_WHITELIST` 只允许精确文件与精确模块，不得扩目录通配；既有白名单只能保持或单向收窄（内部依赖收敛后同步删除白名单项），不得借迁移扩大豁免。
- **双引擎同一语义与同一计数**：`fast_runner` 与 `busted` 共用真实 `luassert`（`tests/native/helper.lua` 固定同一断言实例）。交付前全量分别运行 `lua tools/cli.lua test full --no-cache --compact` 与 `busted --run=full`，两边必须零 failure/error/pending 且 successes 总数完全一致。
- **只读代理与 `luassert`**：原始键为空、`__metatable=false` 的只读代理不能直接靠 `next` 或未包装的深比较判等，否则 `are.same({}, proxy)` 会空转；比较前使用 `tests/native/helper.lua` 的物化语义，禁止 `nil == nil` 自证。`__pairs` 不得返回 `next, backing, nil` 泄漏底表；需要检查 `pairs` 返回的 `state` 为 table 时，只能用普通赋值配 `pcall` 探测写入是否报错或未生效，禁止用 `rawset` 绕过 `__newindex`，并断言枚举与代理无残留污染。
- **公开运维 API 不是测试观察后门**：`server/gate/api.lua` 的 `Host` 中，`load_account`、`retry_pending_purchase`、`retry_pending_leaderboards`、`refresh_leaderboard` 与 `get_account_status`、`get_account_errors` 是面向运维的公开 API（对应 open issue #61 User Story 9），承载档案重载、待决购买/榜单幂等补写、榜单广播刷新与排障状态/错误副本查询，予以保留。判断接缝去留看其公开运维/宿主职责与文档契约，不能只看当前非测试 Lua 直调数；纯测试观察仍只能走公开只读快照或宿主端口，不得借机暴露内部可变表。
- **变异与控制证明**：新增或恢复关键契约、修复空转断言以及拆除测试接缝后，必须对生产属主做一次非等价变异，确认目标 keeper 真实变红，再逐字节恢复并用 SHA-256 校验一致。变异测试不能自动跑，执行前必须先向用户申请授权，获准后再跑。选择变异时注意量化语义（例如布局 `round4` 实际按 4 像素栅格取整，`+1` 可能被量化回原值）；修产品缺陷还须保留修复/回退对照证明同一用例先红后绿。

## Agent skills

### Issue tracker

GitHub Issues on `qinyuanj/se-snake` (via `gh` CLI). See `docs/agents/issue-tracker.md`.

### Triage labels

Default five canonical roles (`needs-triage`, `needs-info`, `ready-for-agent`, `ready-for-human`, `wontfix`). See `docs/agents/triage-labels.md`.

### Domain docs

Single-context (`GLOSSARY.md` at repo root + `docs/adr/`). See `docs/agents/domain.md`.
