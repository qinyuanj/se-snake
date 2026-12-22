# se-snake

蛋仔派对世界版百人贪吃蛇大战地图 Lua 源码。

- 三端边界：`common/` 零引擎依赖的纯内核与协议；`server/` 权威逻辑与宿主适配；`client/` 视图与宿主适配；`data/` 只读；`common/packages/spoke/` 只读上游镜像；`tools/` 工具链。
- 验证命令：`lua tools/cli.lua --help`、`lua tools/cli.lua test fast`、`lua tools/cli.lua test full`、`lua tools/cli.lua sync`、`lua tools/cli.lua deploy`、`lua tools/cli.lua docs search`、`lua tools/cli.lua emmylua`、`lua tools/cli.lua smoke`（实机试玩冒烟）。
- 根目录 `eggy.json` 仅供判型；直接调用 `editor-cli code ...` 须加 `--workspace` 指向 `.eggy-workspace` 文件中的宿主路径（否则报 `CODE_BINDING_INVALID`）。
- 编码与 Standards 审查：读 [代码标准](CODING_STANDARD.md)；机械契约见 `tests/native/lint_test.lua` 与 `tests/native/repo_contracts_test.lua`。
- 语言：思考、回复、注释与文档使用中文；代码标识符、文件名与命令保留英文。

## Agent skills

### Issue tracker

GitHub Issues on `qinyuanj/se-snake` (via `gh` CLI). See `docs/agents/issue-tracker.md`.

### Triage labels

Default five canonical roles (`needs-triage`, `needs-info`, `ready-for-agent`, `ready-for-human`, `wontfix`). See `docs/agents/triage-labels.md`.

### Domain docs

Single-context (`GLOSSARY.md` at repo root + `docs/adr/`). See `docs/agents/domain.md`.
