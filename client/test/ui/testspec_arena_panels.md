# Testspec：client/arena_panels 界面组

## 1. 模块信息

- 模块名：`client.arena_panels`（选色 / 战斗 HUD / 榜单 / 复活与复活商城 / 开发期 GM 抽屉）
- 所在端：客户端（`client/`）
- 运行时入口：地图 `client/main.lua` 启动时经 `client/gate/bootstrap.lua` 装配并创建面板节点
- 面板模型：`client/arena_panels/{color,hud,leaderboard,revive,gm}_model.lua`
- 面板视图：`client/arena_panels/{color,hud,leaderboard,revive,gm}_panel.lua`
- 视觉真源：`client/arena_panels/ui_tokens.lua`（资源 URI、字号、Z 层、圆角九宫格、配色）
- 几何真源：`client/arena_panels/ui_layout.lua`（多画幅双轴缩放、安全区、HUD/控件矩形）

## 2. 节点清单

### 进房选色

| 节点 | 类型 | 父节点 | 说明 |
| --- | --- | --- | --- |
| `color_modal_mask` | EUIImage | 无 | 全屏遮罩 |
| `color_modal_bg` | EUIImage | 无 | 弹窗底板 |
| `color_title` | EUITextLabel | `color_modal_bg` | 标题「选择蛇体配色」 |
| `color_hint` | EUITextLabel | `color_modal_bg` | 副标题说明 |
| `color_status` | EUITextLabel | `color_modal_bg` | 选色确认状态 |
| `color_N_card` | EUIImage | `color_modal_bg` | 第 N 个配色子卡，N 为 1..12 |
| `color_N_swatch` | EUIImage | `color_N_card` | 圆形色块，可点击 |
| `color_N_button` | EUIImage + 子 EUITextLabel | `color_N_card` | 配色按钮，可点击；文案在子标签 `color_N_button_text` |

### 战斗 HUD

| 节点 | 类型 | 父节点 | 说明 |
| --- | --- | --- | --- |
| `hud_card_bg` | EUIImage | 无 | 左侧统计卡底板 |
| `hud_status_bg` | EUIImage | 无 | 左侧状态卡底板 |
| `hud_skill_bg` | EUIImage | 无 | 右上头顶技能卡底板 |
| `stat_score_caption` / `stat_score_value` | EUITextLabel | `hud_card_bg` | 积分行 |
| `stat_segments_caption` / `stat_segments_value` | EUITextLabel | `hud_card_bg` | 蛇身节行 |
| `stat_speed_caption` / `stat_speed_value` | EUITextLabel | `hud_card_bg` | 速度行 |
| `stat_size_caption` / `stat_size_value` | EUITextLabel | `hud_card_bg` | 体型行 |
| `stat_magnet_caption` / `stat_magnet_value` | EUITextLabel | `hud_card_bg` | 吸收行 |
| `skill_caption` / `skill_name` / `skill_icon` / `skill_slot_bg` | EUITextLabel / EUIImage | `hud_skill_bg` | 头顶技能卡 |
| `status_<id>_icon` / `status_<id>_name` / `status_<id>_time` | EUIImage / EUITextLabel | `hud_status_bg` | 六行增益减益 |
| `joystick_move` | EUIJoystick | 无 | 左下摇杆 |
| `btn_cast_skill` | EUIImage + 子 EUITextLabel | 无 | 右下技能键 |
| `btn_toggle_leaderboard` | EUIImage + 子 EUITextLabel | 无 | 右上榜单开关 |

### 榜单

| 节点 | 类型 | 父节点 | 说明 |
| --- | --- | --- | --- |
| `leaderboard_modal_mask` | EUIImage | 无 | 全屏遮罩 |
| `leaderboard_modal_bg` | EUIImage | 无 | 弹窗底板 |
| `leaderboard_title` / `leaderboard_subtitle` | EUITextLabel | `leaderboard_modal_bg` | 标题与副标题 |
| `leaderboard_tab_<id>` | EUIImage + 子 EUITextLabel | `leaderboard_modal_bg` | 4 个互斥榜签：`kills` / `revives` / `contribution` / `coins` |
| `leaderboard_kills_card` / `leaderboard_revives_card` | EUIImage | `leaderboard_modal_bg` | 人屠榜 / 复活榜子卡；仅当前选中榜签对应的子卡可见 |
| `leaderboard_<board>_row_<n>_rank/_player/_value` | EUITextLabel | `leaderboard_<board>_card` | 榜单行，最多 10 行 |
| `leaderboard_platform_contribution_card` / `leaderboard_platform_coins_card` | EUIImage | `leaderboard_modal_bg` | 贡献榜 / 投币榜展示卡；仅对应平台榜签选中时可见 |

### 复活与复活商城

| 节点 | 类型 | 父节点 | 说明 |
| --- | --- | --- | --- |
| `revive_root` | EUILayout | 无 | 复活界面根容器 |
| `revive_modal_mask` / `revive_modal_bg` | EUIImage | `revive_root` | 全屏遮罩与全屏底板 |
| `revive_countdown_card` | EUIImage | `revive_modal_bg` | 倒计时自动复活子卡（位于内容区顶部） |
| `revive_countdown_caption` / `revive_countdown_value` / `revive_countdown_effect` | EUITextLabel | `revive_countdown_card` | 倒计时标题、剩余秒数与自动免费复活效果说明（无免费复活按钮） |
| `revive_shop_title` / `revive_shop_card` | EUITextLabel / EUIImage | `revive_modal_bg` | 复活商城标题与卡片（位于倒计时下方；商品顺序 `SNAKE_BODY` / `SIZE` / `SPEED` / `MAGNET` / `REVIVE_TIME_CARD`，其中 `SNAKE_BODY` 上限 `99`） |
| `revive_shop_<KEY>_price_icon` | EUIImage | `revive_shop_card` | 金豆原色方图 `official://image/15055`，右侧 `_price` 依次为 5、10、15、20、5，快照提供报价时以 `price_gold_beans` 为准 |
| `revive_shop_<KEY>_name` / `_price` / `_status` | EUITextLabel | `revive_shop_card` | 商品名、金豆价格与静态效果说明文案（`_status` 展示 `effect_text`） |
| `revive_shop_<KEY>_level` | EUITextLabel | `revive_shop_card` | 永久强化当前等级 |
| `revive_shop_<KEY>_button` | EUIImage + 子 EUITextLabel（`revive_shop_<KEY>_button_text`） | `revive_shop_card` | 购买按钮；动态状态文案在 `revive_shop_<KEY>_button_text`（「购买 / 已满级 / 待确认 / 不可用」），禁用态 `TouchEnabled=false` 且染色 `BTN_DISABLED` |
| `revive_mode_<mode>_card` | EUIImage | `revive_modal_bg` | 两张付费复活方式子卡（仅 `paradise_coin` / `keep_revive`，同排位于商城下方） |
| `revive_mode_<mode>_price_icon` | EUIImage | `revive_mode_<mode>_card` | 乐园币 `official://image/15056` 配 `100`，保级复活用金豆 `official://image/15055` 配 `5` |
| `revive_mode_<mode>_label` / `_price` / `_effect` / `_status` / `_button` / `_button_text` | EUITextLabel / EUIImage | `revive_mode_<mode>_card` | 方式卡内标题、价格、静态效果说明（`_effect`）、状态（`_status`）、按钮与按钮文案；禁用态 `TouchEnabled=false` 且染色 `BTN_DISABLED` |
| `revive_feedback_text` | EUITextLabel | `revive_modal_bg` | 购买反馈 |

### 开发期 GM 抽屉（仅开发构建存在）

| 节点 | 类型 | 父节点 | 说明 |
| --- | --- | --- | --- |
| `gm_toggle` | EUIImage + 子 EUITextLabel | 无 | HUD 卡片右侧的 GM 入口 |
| `gm_drawer` | EUILayout | 无 | 抽屉容器 |
| `gm_drawer_bg` / `gm_title` / `gm_collapse` / `gm_status` | EUIImage / EUITextLabel / EUIImage + 子 EUITextLabel / EUITextLabel | `gm_drawer` | 抽屉头部 |
| `gm_tab_attr` / `gm_tab_body` / `gm_tab_skill` / `gm_tab_immortal` / `gm_tab_quick` | EUIImage + 子 EUITextLabel | `gm_drawer` | 五个 Tab |
| `gm_page_attr` / `gm_page_body` / `gm_page_skill` / `gm_page_immortal` / `gm_page_quick` | EUILayout | `gm_drawer` | 五个 Tab 页容器 |
| `gm_attr_<key>_label` / `_value` / `_minus` / `_plus` | EUITextLabel / EUIImage + 子 EUITextLabel | `gm_page_attr` | 速度 / 体型 / 吸收档位行 |
| `gm_attr_max` | EUIImage + 子 EUITextLabel | `gm_page_attr` | 三项属性拉满 |
| `gm_body_score_label` / `gm_body_score_value` | EUITextLabel | `gm_page_body` | 积分只读展示 |
| `gm_body_score_minus` / `gm_body_score_plus` / `gm_body_score_set` | EUIImage + 子 EUITextLabel | `gm_page_body` | 积分增减与直设 |
| `gm_skill_<SkillId>` | EUIImage + 子 EUITextLabel | `gm_page_skill` | 10 个头顶技能 |
| `gm_skill_clear` | EUIImage + 子 EUITextLabel | `gm_page_skill` | 清除技能 |
| `gm_immortal_label` / `gm_immortal_on` / `gm_immortal_off` | EUITextLabel / EUIImage + 子 EUITextLabel | `gm_page_immortal` | 金钟罩无敌开关 |
| `gm_quick_max` / `gm_quick_reset_score` / `gm_quick_kill` / `gm_quick_clear` | EUIImage + 子 EUITextLabel | `gm_page_quick` | 快捷指令 |

## 3. 交互逻辑

- **选色**：单击 `color_N_swatch` 或 `color_N_button` 即刻发送选色指令，无二次确认；服务端确认后面板隐藏，战斗 HUD 出现。
- **HUD**：数值与状态行随快照刷新；持有头顶技能时右上技能卡显示技能名与图标，无技能时整卡隐藏、右下技能键置灰。
- **榜单**：`btn_toggle_leaderboard` 点击切换榜单模态；榜单展开时收起 GM 抽屉并隐藏 GM 入口。4 个榜签互斥切换：同一时刻只显示一个人屠/复活子卡或一张平台展示卡；满 10 条数据时按模态安全高度计算可见行数（横屏目标画幅 10 行全显），所有行与子卡不得越出底板安全区。
- **榜单满数据自测**：`leaderboard_playtest` 在真实 4 Tab 联动断言后关闭自动榜单，用公开 `Bootstrap.create_leaderboard_panel` 创建手动实例并注入两榜各 10 条合法榜单消息；脚本通过按节点稳定 `UnitId` 对 `GetRootNode():GetDescendants()` 做的创建前后差集收集本实例节点，避免与自动实例同名节点混淆，脚本结束后随下一轮试玩重启回收。
- **复活**：玩家阵亡后 `revive_root` 全屏展示倒计时自动复活区（顶部）、复活商城、乐园币与保级两张付费复活卡及底部反馈，不展示免费复活卡与合并惩罚卡。倒计时归零后服务端自动触发免费复活并关闭面板；商城按钮动态文案在子标签 `revive_shop_<KEY>_button_text`（「购买 / 已满级 / 待确认 / 不可用」），`_status` 为静态效果说明；方式卡效果说明在 `_effect`，可用时 `_status.Text=""`，提交后显示「待确认」，服务端禁止时显示「不可用」。七处价格图标原图均为 156×156，白色原色渲染，按 1:1 缩放，与右侧纯数字金额垂直居中，检查横竖屏下完整可读、无重叠、无越界。自测脚本先经真实 GM 击杀验证服务端正倒计时严格递减、两张付费卡实时状态与全屏底板和内部卡片安全区，再用公开 `Bootstrap.create_revive_panel` 手动实例先验默认 Z 层顺序，再临时 `+1000` 局部 Z 避免与底层自动复活面板叠绘，验证保级复活待确认时两张卡都禁用、失败后恢复，再覆盖商城「已满级 / 不可用 / 待确认 / 购买」组合态并截图；可用/禁用态同时核对 `TouchEnabled` 与按钮颜色（`BTN_GOLD`/`BTN_BLUE` vs `BTN_DISABLED`）。
- **GM 抽屉**：`gm_toggle` 点击展开/收起；Tab 按钮切换页容器，同一时刻只有一个页可见；控件点击通过开发通道发送指令，客户端状态行先显示「已发送：<动作>」，随后被服务端 `GM_INJECT` 回执覆盖为实际结果（如「速度档位 → 1」「无敌锁开启 10 秒」）。
- **GM 联动**：属性加档、改分、发技能、开无敌后，服务端权威状态回灌快照，HUD 的速度档位、积分、头顶技能卡与增益行（金钟罩倒计时）必须同步变化。
- **按钮结构**：`EUIImage` 色块承载点击与染色（`TouchEnabled` + `OnClicked`），文案一律挂在子 `EUITextLabel`（`<name>_text`），因此按钮自身的 `FontSize` 为空，字号断言必须读子标签。

## 4. 关键常量

- 选色配色数量：12
- 榜单最大显示行数：10（行高有可读下限，矮屏按可用高度裁剪可见行数）
- HUD 统计行数：5（积分、蛇身节、速度、体型、吸收）
- HUD 状态行数：6
- GM Tab 数：5
- GM 属性档位项数：3
- GM 头顶技能项数：10
- GM 快捷指令数：4

## 5. 设计意图

选色与战斗 HUD 用冷暗半透材质压住战场背景，弹窗类界面用明亮浅白底板把信息拉离战场；所有几何来自 `ui_layout.lua` 的多画幅双轴缩放，父容器是真容器，子节点坐标相对父容器左下角原点换算；GM 抽屉只读局内状态并只改局内属性，不提供永久强化测试入口，因此不存在污染账号数据的面。

## 多画幅实机采集约定

- 覆盖 ≥2 档不同长宽比（如编辑态 `GameViewService` 切 `Ratio4X3` 1166×874 与 `Free` 1280×720），每场景独立重启试玩轮，逐轮记录 `play_session`、`[TEST:GEOM]` 实际节点矩形/字号、截图尺寸与 `log trace`（要求 `errors=0, warnings=0`）。
- 统一自动入口：`lua tools/cli.lua smoke --tier matrix --viewports 4x3,1280x720`；可选 `--scenes color,hud,gm,leaderboard,revive` 子集与 `--timeout` / `--allow-warnings` / `--expect-mode`（`matrix` 与 `--no-restart` 互斥）。证据包保存在 `evidence/playtest-<时间戳>/report.json` 与 PNG，不自动删除；确认审查后可执行 `lua tools/cli.lua smoke --clean-evidence <YYYYMMDD-HHMMSS>` 显式清理单个证据目录。
- 手动实例夹具职责：5 组脚本保留各自视觉与多画幅安全带断言；`leaderboard_playtest` 的手动满 10 行榜单实例与 `revive_playtest` 的 `ReviveShop` 组合态仅用于满数据排版与终态截图验收，编排器只消费 `[TEST:*]` 标记与终态截图，不在离线或矩阵工具里复刻这些逻辑分支断言。
- 真实桌面指针抽检（独立于矩阵框架点击路径）：`lua tools/cli.lua smoke --tier pointer`（需开发构建与可见桌面游戏窗口）。工具经外部 Win32 `SendInput` 完成选色点击与左下摇杆两正交方向拖拽、松手归零、阵亡隐藏后等待倒计时自动免费复活回 HUD，再在另一落点重拖；无可见窗口时报告 `status="skipped"` 与原因（退出码 0），绝不降级为 `OnClicked` 或 `Bootstrap.input():set_direction`。
