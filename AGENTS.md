# se-snake100

蛋仔派对世界版百人贪吃蛇大战地图 Lua 源码。

- 三端边界。`common/` 放零引擎依赖的内核与协议。`server/` 放权威逻辑与宿主适配。`client/` 放视图与宿主适配。`data/` 和上游镜像 `common/packages/spoke/` 只读。
- 编码或 Standards 审查时读 [代码标准](CODING_STANDARD.md)。机械契约见 `tests/native/lint_test.lua` 与 `tests/native/repo_contracts_test.lua`。
- Lua 兼容性。引擎与 `editor-cli code validate` 均不支持 `goto` 和 `::label::`，`common/`、`server/`、`client/` 的一方 Lua 禁用这两种语法。
- 编辑器工具。根目录 `eggy.json` 仅供判型。直接调用 `editor-cli code ...` 时，用 `--workspace` 指向 `.eggy-workspace` 文件中的宿主路径（否则报 `CODE_BINDING_INVALID`）。仓库 CLI 子命令见 `lua tools/cli.lua --help`。
- 思考、回复、注释与文档使用中文。代码标识符、文件名与命令保留英文。

## 验证

- **日常验证**按改动范围选用 `lua tools/cli.lua test fast` 等相关检查。实机试玩冒烟用 `lua tools/cli.lua smoke`。
- **全量验证**分别运行 `lua tools/cli.lua test full --no-cache --compact` 和 `busted --run=full`。两边的 failure、error、pending 必须为零，successes 总数必须一致。两个运行器共用 `tests/native/helper.lua` 加载的同一个 `luassert` 实例。
- **变异测试**通常在集成阶段按需运行。决定是否运行前，先明确要检验的用例和它应捕获的回归，权衡收益与成本。执行时选用最小的非等价变异，确认目标用例在原版通过，并在变异后因预期断言失败。

## 测试设计与审计

- **公开接缝**。行为测试通过 `*/api.lua` 的公开接口（状态用只读快照或副本）或宿主端口（如 `FrameUpdate`、`Heartbeat`、`RemoteEvent`、DataStore、UI/渲染工厂、引擎节点）观察结果。禁止新增仅供测试的生产导出、内部状态 getter、手工步进包装或 `options` 注入点。拆除接缝前用 `rg` 全仓查找调用和字符串探针，迁移全部测试调用方，并在 `tests/native/repo_contracts_test.lua` 添加导出或门面守卫，防止旧接缝重新引入。
- **支撑层依赖**。`tests/support/` 默认只 `require` `*/api.lua` 和工具公开模块。`tests/native/repo_contracts_test.lua` 的 `SUPPORT_DEEP_REQUIRE_ALLOWLIST` 与 `UNIT_FACADE_WHITELIST` 只允许精确文件和模块，既有豁免只可收窄。依赖收敛后同步删除对应条目。
- **只读代理断言**。按 `tests/native/helper.lua` 的物化语义比较代理与明确期望。原始键为空且 `__metatable=false` 时，`next` 和未包装的深比较会把代理当作空表。避免 `nil == nil` 让断言空转。`__pairs` 不得通过 `next, backing, nil` 泄漏底表。探测 `pairs` 返回的 table 类型 `state` 时，只用普通赋值配合 `pcall`，确认写入报错或未生效，并断言枚举与代理均无残留污染。
- **公开运维 API**。按运维职责和文档契约判断接口去留。保留 `server/gate/api.lua` 中 `Host` 的档案重载 `load_account`、待决补写 `retry_pending_purchase` 和 `retry_pending_leaderboards`、榜单广播刷新 `refresh_leaderboard`，以及排障查询 `get_account_status` 和 `get_account_errors`。这些接口对应 [Issue #61](https://github.com/qinyuanj/se-snake100/issues/61) 的 User Story 9。

## Agent skills

### Issue tracker

读取或维护 `qinyuanj/se-snake100` 的 GitHub Issues 时，用 `gh` 并参阅 [Issue 操作约定](docs/agents/issue-tracker.md)。

### Triage labels

处理 Issue 分诊时查阅 [标签映射](docs/agents/triage-labels.md)。

### Domain docs

核对领域术语或架构决策时，按 [领域文档约定](docs/agents/domain.md) 查阅 [术语表](GLOSSARY.md) 和相关 [ADR](docs/adr/)。
