---
status: accepted
---

# 0001：仓库基础架构与质量门禁分工

se-snake100 是蛋仔派对世界版百人贪吃蛇大战的地图 Lua 源码。仓库从空目录起步，本 ADR 一次定下四项难以回退的基础决定：三端分层与 `*/api.lua` 深模块边界、上游 `spoke` 纯核心包 a665942 的只读镜像、`.eggy-workspace` 与 dry-run 优先的 deploy/sync 安全契约，以及 Luacheck + 机械契约 + Judge 规约的质量门禁分工。

> 路径迁移说明：三端模块目录已按 [ADR-0003](0003-module-directory-layout.md) 完成迁移，正文所列均为现行实现路径；本 ADR 的四项基础决策全部保持有效。
>
> Spoke 演进说明：只读镜像已按 [ADR-0005](0005-spoke-dual-track-and-import-whitelist.md) 整体升级至上游 `0538aeb`（35 个文件，清单见 `docs/spoke_vendor_manifest.json`）；正文 `a665942` 与“仅宿主入口与 `tests/` 可导入 `spoke.api`”为历史基线，现行 Spoke 导入白名单、双轨架构与 `0538aeb` 契约以 ADR-0005 为准。三端分层、深模块门面、部署安全契约与质量门禁分工不变。

## 三端分层与 `*/api.lua` 深模块边界

- `common/` 是零引擎依赖的纯内核与协议，只放双端共享的纯 Lua 代码：`common/arena_rules/api.lua` 导出 `Config`（`TICK_RATE = 30`），`common/arena_messages/api.lua` 导出 `Protocol`（协议版本 `VERSION = 2`，由 [ADR-0002](0002-snapshot-cadence-and-clipping.md) 从 1 升级）。
- `server/` 承载权威逻辑与宿主适配，`client/` 承载视图与宿主适配；任何一端不得 require 另一端的模块，三端业务源码不得出现 require 环。
- 目录即深模块：每个目录只有一个对外门面 `api.lua`（纯转发，不承载实现）；禁止 `init.lua`；跨目录的 `require` 必须经过 `*/api.lua`，不得深层引用目录内部模块。
- 只有宿主适配入口（`server/gate/host.lua`、`client/gate/bootstrap.lua`）可以接触 SE 引擎全局与 `common.packages.spoke.api`；`common/` 与其余三端源文件零引擎依赖，且该授权不扩大到整个接入目录。
- `data/` 只读，`types/` 为类型存根，`tools/` 为仓库工具链。

**已否决的备选**：以 `init.lua` 作为目录入口（门面必须统一为 `api.lua`，才能用白名单机械扫描）；允许 `server/` 与 `client/` 互相 require（会让权威边界失效）；把实现写进 `*/api.lua` 的转发文件本身（门面只做转发，实现归同目录的拥有者模块）。

## `common/packages/spoke/` 的 a665942 只读镜像

- 只镜像上游 `spoke` 仓库的纯核心包到 `common/packages/spoke/`：上游提交 `a665942afaeba7ac1d798d5c250c548f67d9b5c9`（短写 `a665942`），共 35 个文件。逐文件字节数与 SHA-256 记在 `docs/spoke_vendor_manifest.json`，由 `tests/native/repo_contracts_test.lua` 校验零漂移、零幽灵文件。
- 镜像只读：不得修改 `common/packages/spoke/` 下任何文件；升级只能按新提交整体替换镜像并重算 manifest。
- 仅 `server/gate/host.lua`、`client/gate/bootstrap.lua` 与 `tests/` 可经 `common.packages.spoke.api` 导入，禁止深层引用其内部模块。
- 只取纯核心包，不引入宿主扩展包，也不复制上游的文档与示例树。

**已否决的备选**：git submodule 引入（离线 clone 与 CI 不可用，工具链更重）；复制后本地修补（与上游分叉，字节校验无法成立）；引入完整宿主扩展包（纯核心包已够用，宿主差异留在两个宿主适配入口内解决）。

## `.eggy-workspace` 与 dry-run 优先的 deploy/sync 安全契约

- 宿主 LuaSource 目录只从 `EGGY_WORKSPACE` 环境变量或仓库根 `.eggy-workspace` 解析，必须是绝对路径，没有隐式默认宿主。`.eggy-workspace` 是本机文件，已被 `.gitignore` 忽略、不入库。
- `lua tools/cli.lua deploy` 把仓库 `client/`、`common/`、`server/` 三端的 `.lua` 精确镜像到宿主；`lua tools/cli.lua sync` 把宿主根文件 `EggyAPI.lua`、`EggyEditorAPI.lua` 与 `data/` 回同步进仓库。
- 两条命令默认 dry-run：只读计划、零写入。落盘必须显式 `--apply`；计划包含删除时必须同时给 `--allow-delete`，否则预检失败且零写入。`deploy --apply` 写完逐字节复核宿主与仓库一致，再做编辑器收尾。
- 破坏性动作默认拒绝：宿主未显式配置、参数不足或预检失败时不得产生任何写入。

**已否决的备选**：把本机宿主绝对路径写死或入库（换机即坏且泄漏本机目录）；`deploy`/`sync` 缺省直接写宿主（误删无法回退）；删改与普通写入共用 `--apply` 授权（删除必须再由 `--allow-delete` 二次确认）。

## 质量门禁分工：Luacheck、机械契约与 Judge 规约

- 确定性约束全部交给机械门禁：`tests/native/lint_test.lua` 执行全仓 Lua 语法加载检查与 `luacheck` 零告警检查（含负例自测），`tests/native/repo_contracts_test.lua` 执行工程配置、`spoke` 供应链、目录深模块边界、SE 沙箱与文本格式、中文注释等仓库契约；CI 运行两者。
- 语义判断交给 [代码标准](../../CODING_STANDARD.md) 的 `JUD-*` 审查规约。机械可判定的规则写进 `tests/native/`，Judge 规约不重复机械门禁正文。
- 权威顺序固定为：`机械门禁（测试/lint） > docs/adr/（含 amended）与 GLOSSARY.md > CODING_STANDARD.md > .agents/skills/ 通用引擎指南 > /code-review 自带 Fowler 气味基线`。
- Judge 发现分两级：硬违规（阻断合并）与判断项（不自动阻断，须给出本仓依据）。

**已否决的备选**：只靠人工审查（重复且会漏）；把全部规则写成文字规约（确定性规则必须可机械执行、可证伪）；`luacheck` 接受历史告警基线入仓（新仓零债务，零告警是起点）。

## 后果

- 新增顶层目录须自带唯一 `api.lua` 门面并纳入 `tests/native/repo_contracts_test.lua` 的边界扫描。
- 修改 `common/packages/spoke/` 的提交只能走整体镜像替换并同步 `docs/spoke_vendor_manifest.json`。
- 一方文本文件统一 UTF-8、LF、无 BOM；中文注释与 `GLOSSARY.md` 术语一致。
- 安全默认值（dry-run、显式 `--apply`、删除再确认）不得在任何新工具中放宽。
