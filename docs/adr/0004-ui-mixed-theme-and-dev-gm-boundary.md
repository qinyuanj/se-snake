---
status: accepted
---

# 0004：客户端界面主调、多画幅布局真源与开发期 GM 边界

本 ADR 在完整保留 [ADR-0001](0001-repository-foundation.md) 的三端边界、`*/api.lua` 单一门面与部署安全契约、[ADR-0002](0002-snapshot-cadence-and-clipping.md) 的模拟节拍与热路径零新增分配基线，以及 [ADR-0003](0003-module-directory-layout.md) 的模块归属与授权边界的前提下，确立《百人贪吃蛇大战》客户端四个核心界面（常驻 HUD、进房选色、榜单、复活与复活商城）、开发期 GM 面板与多画幅适配的视觉主调、几何真源、引擎坐标换算约定与开发调试通道的权威边界。

## 视觉主调：战斗冷暗、弹窗明亮

- **战斗区采用冷暗半透玻璃**：HUD 底板、状态卡与头顶技能卡统一使用 `11081` 圆角矩形染色，靠半透材质与深色底图形成对比，不在战斗区引入浅色板。
- **弹窗区采用明亮浅白**：选色、榜单、复活与复活商城的模态底板统一使用 `31003`，其内部子卡统一使用 `11081`，弹窗按钮一律使用 `11081` 染色；不再混用 `10049`/`10047` 作为弹窗按钮，避免同一界面出现两套主调。
- **色块与头像使用纯色块**：12 色选色盘使用 `11018` 圆形块配 `11017` 色底，不使用带文字的九宫格底板。
- **遮罩统一使用 `14588`**，所有模态面板共用同一遮罩资产与同一档遮罩透明度。
- **字号只取受控字阶**：`ui_tokens.lua` 的 `FONT_SIZE` 是唯一真源（标题 32、副标题 24、按钮/正文 20、说明 16），并以 4px 为最小栅格单位；面板内所有字号与间距必须由 `FONT_SIZE` 与 `GRID` 推导，禁止手写魔术值。
- **资源 URI 必须在 `ASSET_META` 登记**：仅允许登记已在官方预设或 `docs/design/asset-plan.md` 核验过的 URI，`tests/unit/snake/ui_contract_guard_test.lua` 对全量面板节点做 URI 登记扫描。

## 多画幅布局：单一真源与双轴缩放

- **`client/arena_panels/ui_layout.lua` 是全部客户端几何的唯一真源**（Batch 3 已将原 `layout_util.lua` 并入 `ui_layout.lua` 经 `Layout.Util` / `api.LayoutUtil` 导出）：任何面板都不得自行推导游标、卡高或按钮间距。
- **双轴缩放**：缩放系数取 `min(屏高/1080, 屏宽/1728)` 并钳制在 `[0.55, 1.35]`；战斗区控件（摇杆、技能键、榜单开关）额外按 `min(屏高/1080, 屏宽/1920, 1)` 缩放，保证在 21:9 与超宽屏上不被横向拉伸。
- **安全区**：界面必须避让屏幕顶部左右两处 CoreGui 原生控件包络与底部边距；模态区统一使用 `modal_top` 与 `modal_avail_height` 作为可用安全带。
- **GM 抽屉锚点**：锚在左侧 HUD 统计卡右侧、与 HUD 同顶对齐；竖屏下钳制宽度并避让右侧榜单/技能卡与左下摇杆独占热区。
- **榜单行数按可用高度反算**：行高有可读下限，满数据时装不下的低位名次不显示（面板只渲染可见的前 N 行），底板与平台卡不得越出模态安全区；可见行数随画幅变化，重排后必须重新投影一次可见性。

## 引擎坐标换算约定

- **引擎原点为屏幕左下**，逻辑坐标一律使用左上角原点（x 向右、y 向下），换算只发生在宿主适配层 `client/gate/bootstrap.lua`：
  - 顶层节点：`Position.y = 屏高 - 逻辑 y - 节点高`；
  - 容器子节点：`Position.y = 父容器高 - 局部逻辑 y - 节点高`；
  - 节点在引擎中的绝对坐标 = 沿父链逐级累加 `Position`。
- **统一 `Anchor = (0, 0)`**：所有 UI 节点显式锚定左下角，避免引擎按默认中心锚点二次偏移。
- **父子容器是真容器**：面板的底板、卡片是真实的 `EUIImage` 父节点，子节点的坐标相对该父容器左下角原点换算；节点句柄在 `Init` 阶段一次性创建并缓存，运行期只做原地重排。
- **原地重排生命周期**：宿主读取 `EuiManager:GetDeviceResolution()`，面板在 `Relayout(sw, sh)` 中原地更新 `Position`/`Size`/`FontSize`，重排路径零 `CreateUnit`、零 `FindFirstChild` 查找、零声明式适配字段。
- **隐藏不等于销毁**：无头顶技能时右上技能卡整卡隐藏、右下技能键置灰禁用，节点本身仍保留在树上，不在运行期增删节点。右下技能键文案对齐 `ui-design-mock.html`：持有时显示两行“释放 / 技能名”，HUD、GM 与技能键共用 `panel_base.lua` 的技能单一真源（原 `HudConfig.SKILL_NAMES` 已收敛至 `panel_base.lua` 并经 `client/arena_panels/api.lua` 的 `skill_name` 导出）。未持有时显示“无技能”。技能键首次挂载或持有技能变化时投影标签。

- **公开面板构造**：`Bootstrap.create_hud(parent)` 和 `Bootstrap.create_color_panel(parent)` 无需先调用 `Bootstrap.init()`。省略 `parent` 时使用本地 EUI 根。构造返回时初始几何已写入节点，显式 `Update`、`set_visible` 和 `Relayout` 在调用内完成投影。会话内创建的实例随会话释放，旧句柄不再写入节点。如果构造期间会话被释放，返回 `nil, "panel_disposed"`。
- **独立面板生命周期**：`UiKit` 的 HUD 和选色面板在 `new`、`Init` 后可直接同步重排和更新。独立面板自行驱动 Manual 树。`dispose()` 停止投影并释放自持树，外部挂接的树仍由调用方管理。`Bootstrap` 构造时重试一次失败的初始写入。如果重试仍失败，释放已创建的节点并返回 `nil, err`。

## 宿主 UI 原语实测约束（2026-12 SE 试玩取证）

以下结论来自 SE 编辑器实机（设备分辨率 1923×1080，截图缩放 0.6063），不是推测：

- **`EUIButton` 的内建文字在 `11081` 圆角矩形上不渲染**：`ButtonText`、`ButtonTextFont`、`ButtonTextFontSize` 全部写齐后仍得到空白按钮；换用 `10059`/`10049`/`10047`/`10060` 时 `ButtonText` 才正常居中显示，可见问题与按钮贴图自身相关。`EUIButton` 同时不渲染子节点。
- **因此按钮统一走「`EUIImage` 色块 + 子 `EUITextLabel`」**：色块用 `official://image/11017`（纯白块）染色承载 `TouchEnabled` + `OnClicked`（官方 `eui-fact-check.md` fact-2/fact-3 的推荐模式），文案挂在底板下的子 `EUITextLabel`（`<name>_text`，`Anchor=(0,0)`、`Size` 铺满底板、水平垂直居中、`TouchEnabled=false`），实测文字稳定落在按钮内且随重排跟随。
- **按钮禁用态表现为 `TouchEnabled=false` + 染色**：色块按钮没有 `EUIButton.Disabled` 字段，任何断言都必须读 `TouchEnabled` 与颜色，不得依赖 `Disabled`。
- **按下反馈用 `OnTouchBegan` / `OnTouchEnded` 切染色**：`EUIImage` 没有 `OnPressed`/`OnReleased`，只有 `EUISlider` 才有。
- **`EUIJoystick` 当前版本不可用于本玩法**：2026-12-22 复核发现，即使 `Enabled`、`TouchEnabled`、`Visible` 同时成立并提高 `LocalZOrder`，`EUIJoystick` 仍不显示、不接收触摸；此前“补齐 `TouchEnabled` 后可用”的结论仅适用于早期试玩版本，已被当前版本推翻。
- **摇杆改为 `EUIImage` 触摸盘 + `OnTouchBegan/Moved/Ended`**：底圆必须是 `EUIImage` 且 `TouchEnabled`、`SwallowTouchEnabled` 同时成立；子圆点用 `EUIImage` 承载视觉反馈。底盘层级高于画布/HUD、低于模态遮罩。`EUITouchInfo` 使用根节点左下原点：`BeganPosition` 在 began 事件可靠，`MovedPosition` 在 began 瞬间可能是旧值；方向计算必须以 began 记录的锚点为基准，并按当前相机 `CFrame.RightVector` 与 `CFrame.LookVector` 的水平投影换算世界方向（屏幕右 = `RightVector` 水平投影，屏幕上 = `LookVector` 水平投影；触摸 `+y` 为物理向上）。2026-12-22 实机测得默认相机 `RightVector=(-1,0,0)`、`LookVector=(0,-0.819,-0.574)`，且 `WorldToViewportPoint` 证实 `+X` 落在屏幕左、`-Z` 落在屏幕上，因此默认/无相机回退为右拖映射世界 `-X`、上拖映射世界 `-Z`，不能硬编码右拖世界 `+X`。松手发送 `(0,0)`；服务端对同一 tick 内先非零后零的方向指令，须保留本拍一次转向并在移动后清除方向输入，防止 33 ms 内快拨被同拍归零抵消（转向仍受 `360°/s` 上限约束）。
- **RenderUnit 皮肤与四槽 `ModelColor` 实测约束（2026-12-22 对照实验修订）**：`ModelColor1~4` 是 4 个独立材质槽的颜色（`FColor3`），不是同一颜色的四个分量。`SetRenderMeshWithDefaultSkin(mesh)` 会同时设置 `SkinId` 与四槽默认颜色：例如 `59274_0` 默认槽 1 为 `(247,161,161)`（粉球来源），而食物模型四槽各不相同（`Food10` 奶油蛋糕靠四槽配色呈现草莓与奶油）。创建后**只写 `ModelColor1`** 会立即更新原生渲染，`ModelAlpha` 原地写入同样立即生效；但写入 `ModelColor2~4` 会触发原生皮肤默认色重载，把槽 1 重置回默认色，导致“读 `ModelColor1` 已是目标色、画面仍是粉球”。因此：
  - 统一通过 `SetRenderMeshWithDefaultSkin` 装载 mesh（`UseSkinList=false`），不走 `SetSlotModelColor`；需要自定义单色的对象（蛇头/蛇身、属性球、预警圈/泥坑/斩击/火环几何、护盾、被同色染色的炮台）只原地写 `ModelColor1`。
  - 需要保留官方自然多槽配色的食物与技能模型（`Food1/3/5/10`、墨汁炸弹、削笔刀、金钟、扫把、加速鞋、沙漏等）在装载默认皮肤后不改 `ModelColor1`；只有从自定义槽 1 染色切回自然外观时才把槽 1 恢复为 `MESH_SPECS[mesh].tint1`。
  - 换色与透明度变化原地更新，不销毁重建 `RenderUnit`，稳态帧零 `CreateUnit`、零 `Destroy`。
- **`RenderUnit` 尺寸归一与轴心对齐**：`Scale=(1,1,1)` 时 `RenderUnit.Size` 已是完整包围盒尺寸（例如 `59274` 为 `3×3×3 m`，`58178` 甜甜圈为 `10×3.5×10 m`），旧实现把逻辑目标直径直接当 `Scale` 导致蛇球放大 3 倍、甜甜圈放大 8 倍以上。宿主必须按 `MESH_SPECS[mesh].size` 归一：
  - 中心轴心模型（球、圆环、圆柱、立方体）`Position.Y = height_m`，`Scale` 按各轴目标尺寸除以基础尺寸。
  - 底部轴心模型（食物与道具模型）保持自然长宽比做最大边等比缩放，底部对齐逻辑底面 `height_m - diameter/2`（地面拾取物贴地、头顶技能悬于蛇头上方），不拉成球体高度也不浮空。
  - `SHAPES.disc` 使用平放圆柱 `90003`（原 `54670` 是 `10×10×0.01 m` 竖直平面），圆环 `59269` 位于水平 XZ 面；`54722` 实测尺寸为 `40×40×0.01 m` 异常扁平，不作属性道具模型。三种 `StatPickup` 按规格“蛇球等大 + 蓝/绿/独立光效”统一用 `59274` 球体染成蓝/绿/紫。
  - 缺失 mesh 时 `SetRenderMeshWithDefaultSkin` 在实机可能不抛错而写占位皮肤 `official://skin/0`；宿主须把抛错、返回失败与该占位皮肤一并视为装载失败并回退到 `fallback_mesh_id`，回退到基础几何时写入描述符颜色避免白模。
- **护盾球壳模型选择**：`54076`/`54077` 默认皮肤在 `ModelAlpha=0.2` 下实机几乎不可见；出生保护与金钟罩护盾统一使用 `59274` 球体、`ModelColor1` 染成蓝/金、`ModelAlpha=0.2`，球心对齐蛇头球心（`Position.Y = snake_diameter/2`），尺寸按护盾直径归一，实测可透出内部蛇头。
- **遮罩 `14588` 是半透渐变背景图**（不是纯色暗幕）：`Opacity=0.56` 时战场仍清晰可见，弹窗底板与战场之间靠 `31003` 明亮底板本身拉开层级，不额外叠暗色块。

## 开发期 GM 边界

- **生产构建恒为关闭**：`common/arena_rules/dev_config.lua` 的 `GM_ENABLED` 在工作树与生产构建中恒为 `false`；只有 `lua tools/cli.lua deploy --dev` 才在宿主副本中注入 `true`。该文件必须显式标注 `---@type boolean`，否则 emmylua 会因字面量类型折叠而丢弃 `dev_gm_enabled()` 分支后的类型收窄。
- **`--dev` 的 dry-run 与 `--apply` 必须完全一致**：部署工具的开发态处理逻辑只有一份，`--apply` 不额外做只在落盘时才发生的行为差异。
- **开发通道不进协议通道表**：GM 使用独立通道名 `snake_gm_dev`，生产构建既不注册该 `RemoteEvent`，也不处理任何 GM 载荷；普通玩家伪造 `gm_command` 消息必须被拒绝且不破坏后续正常指令流。
- **服务端不因开发通道放宽生产限频**：`Protocol.RATE_LIMITS[GM_COMMAND]` 的生产档位保持不变；开发专用闸口是独立实例、独立容量与独立补充速率，不修改共享常量。
- **GM 只改局内状态**：只写拾取计数、局内积分、头顶技能与金钟罩无敌，**绝不写入账号永久强化等级**；`clear_buffs` 不清除 **SpawnProtection**，**GoldenBell** 无敌与出生保护是两个彼此独立的状态。
- **GM 面板只有 5 个局内 Tab**（属性、蛇体、技能、无敌、快捷），不提供永久强化测试入口；面板仅在开发构建中创建，生产构建客户端零 GM 节点。

## 关闭与门控

- **服务端不注册开发桥接**：生产构建下 GM 自定义事件信号被忽略，既不产生 GM 事件，也不改变权威快照。
- **服务端与客户端共用同一份开关**：`DevConfig` 位于 `common/`，任何一端的 GM 行为都来自同一份构建产物，不允许出现"客户端有按钮、服务端无处理"或反之的半开状态。
- **验收门禁**：`lua tools/cli.lua emmylua` 零基线外诊断；`lua tools/cli.lua test full --no-cache` 全绿；`tests/unit/snake/ui_contract_guard_test.lua` 覆盖 6 档横屏 + 1 档竖屏、5 个满数据界面态、越界/重叠/URI 登记/九宫格折叠/字阶/触控属性/CoreGui 禁区与 dispose 零残留。

## 已否决的备选

- **全界面统一冷暗或全界面统一明亮**：战斗区需要与高饱和战场背景对抗，弹窗需要与战场背景拉开层级；单一主调要么让弹窗在明亮场景中糊掉，要么让 HUD 在深色场景中失去对比。
- **弹窗按钮混用 `10049`/`10047`**：两套按钮资产在同一界面并存会造成主调漂移，且两者的圆角与九宫格边距不一致，无法通过统一 Token 收敛。
- **把牌榜满数据硬塞进矮屏**：行高有可读下限，强行压缩会让字号低于 12px；宁可裁掉低位名次，也不做不可读排版。
- **用声明式适配字段替代 `Relayout`**：面板节点的父链与尺寸在运行期会变，声明式适配无法保证多画幅下的绝对坐标与九宫格折叠正确。
- **在 `Relayout`/`Update` 热路径中创建、查找或销毁节点**：会破坏 UI 原地重排契约，导致节点泄漏与坐标漂移。
- **在 `RenderUnit` 上依次写 `ModelColor1~4` 四个槽位**：写槽 2~4 会触发原生默认皮肤重载并把槽 1 重置回默认粉色/白色；只写 `ModelColor1` 才会稳定染色。
- **用 ctor `SkinId` 而不走 `SetRenderMeshWithDefaultSkin` 或依赖 `54076`/`54077` 低透明皮肤**：前者会丢失多槽默认配色并把食物染成单色团块，后者在 `ModelAlpha=0.2` 下近乎不可见；统一走 `SetRenderMeshWithDefaultSkin` 加槽 1 染色与 `59274` 半透明球壳。
- **用 `EUIFrame` 作为面板容器**：`EUIFrame` 不提供背景，不能承载底板与遮罩的层级关系。
- **为 GM 通道放宽生产限频或复用生产限频常量**：前者会让开发开关泄漏到生产防护，后者在开发期会被正常玩家流量误伤；两者都改为独立配置。
- **把 GM 面板做成生产可见的调试入口**：生产构建必须零 GM 节点、零开发通道、伪造 `gm_command` 无效。

## 后果

- 新增动态 UI 面板时，同步加入 `tests/native/repo_contracts_test.lua` 的 UI 原地重排扫描名单，并确认新文件的资源 URI 纳入扫描。
- 视觉方向在改动前须先出单文件 HTML 预览（`client/arena_panels/ui-design-mock.html`），`:root` 为唯一真源，并排候选且对近似渲染明确标注 ⚠️。
- 部署流程新增开发态分支，验收链必须包含生产态 dry-run → 复核 → `--apply` → 复核宿主 `GM_ENABLED = false`、客户端零 GM 节点、服务端无开发通道。

## 编辑器卡死根因结论与剩余实机取证边界

- **早期怀疑已被证伪**：2026-12-21 曾根据「开 GM 抽屉截屏卡死、只开复活面板截屏未卡死」怀疑 GM 抽屉节点组合导致截屏重排不收敛。issue #44 后续取证否定了该归因：未开 GM、未截屏的纯选色入场路径同样复现 `ModMgr_ApplyCallback` 耗时雪崩，仅加适配层幂等缓存（pid `4092`）也未能阻止卡死。
- **已证实根因与修复**：玩家阵亡进入复活等待后本地蛇被移除，旧快照逻辑随之关闭 50 m 裁剪并下发全量快照，客户端 RenderUnit 持续增长直至编辑器主线程雪崩（详见 [ADR-0002](0002-snapshot-cadence-and-clipping.md) 与 PR #46）。修复改为复活等待期间按死亡坐标继续裁剪，实机连续运行 180 秒 `ModMgr` 最高 203 ms，`log trace` 为 `errors=0, warnings=0`，issue #44 已关闭。
- **适配层幂等缓存保留**：缓存虽然不是 #44 卡死的根因修复，但作为降低引擎属性穿透与 `Color.New` 调用的措施保留在 `client/gate/bootstrap.lua`（Batch 3 收敛至统一 `UiNode` 适配器的位置与 4 标量按钮色缓存）；属性值未变化时不得重复写引擎 setter 或构造 `Color`，值变化时必须写入，由 `tests/unit/snake/real_engine_adapter_test.lua` 的可证伪回归覆盖。
- **剩余实机取证边界**：#44 关闭不等于 #45 的实机验收全部完成。GM 抽屉展开态截图与点击联动、排行榜独立轮、复活等待与复活商城独立轮、多画幅实机几何取证仍由 issue #45 跟踪，未完成前不得宣称验收通过。
