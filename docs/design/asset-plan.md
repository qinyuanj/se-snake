# 百人贪吃蛇大战 正式素材规划方案

## 1. 适用范围与决策边界

本方案只规划素材供应与运行时资产契约，不改动正式白模场景，不执行云端上传、重命名或删除。玩法数值以[玩法策划规格书](gameplay-spec.md)为准；术语以`GLOSSARY.md`为准；资产 URI 只采用本次从`EggyAPI.lua`、`data/OfficialAsset.lua`、`data/CustomAsset.lua`、`data/Prefab.lua`、`data/UINodes.lua`、编辑器只读清单与官方资产文档检索中可回读到的标识。缺口明确写为“待制作”，不拼接假 URI。

“完全授权”只用于拍板技术路线与可由本项目自主决定的产品偏好；不扩大为修改正式场景、改动只读真源或执行云端变更。

## 2. 盘点基线与只读证据

### 2.1 编辑器状态

- `editor-instances list`：`百人贪吃蛇大战`在端口`19861`运行，`map_id = 6b25ec3e50507692e8741006`。
- `--editor-instance 19861 --json status`：`edit_mode = true`、`in_game_runtime = false`、`editor_state = idle`、`is_se_mode = true`，处于空闲编辑态。
- 试玩会话`555faba`已停止；盘点与 Asset Gym 实验均在空闲编辑态下完成，白模场景未被修改。

### 2.2 现有场景挂载

遍历`Arena_Physics`、`Arena_Visual`、`出生点`得到`428`个单位，其中`209`个带渲染网格，仅`4`组挂载：

| 数量 | `RenderMeshId` | `SkinId` | 说明 |
|---:| --- | --- | --- |
| `5` | `official://mesh/50242` | `official://skin/50242_1` | 既有场地物件 |
| `202` | `official://mesh/20201038` | `official://skin/20201038_0` | 白模地面网格 |
| `1` | `official://mesh/59269` | `official://skin/59269_0` | 圆环物件 |
| `1` | `official://mesh/90007` | 无 | 出生点模型 |

- `ListReferencedAssets()` = `0`；`GetPreloadAssetList()` = `0`。
- `PrefabService:GetAllPrefabIds()` = `9238`：`official://preset/` 9167、`map://preset/` 69、`official://skin/` 2（`389`、`390`）、`map://skin/` 0。
- 账号下自定义资产仅`1`项：`custom://0gwihxl0GX7x1kS6c`。

### 2.3 已有自定义资产核查

`food_lime_01_4k`只读元数据：

- URI：`custom://0gwihxl0GX7x1kS6c`；`type = Mesh`；`asset_type = ugc_model`。
- `permission = 0`、`review_status = 0`、`map_ids = []`：未授权给当前地图。
- 贴图约`1.26 MB`、三角面`8100`、物理凸包`12`、`draw_type = 2`。
- 原始包围盒约`(6.007, 7.544, 6.1338) m`，中心 Y 偏移约`3.785 m`，不是接地轴心。
- `extra_info.dependencies`未列出依赖；`file_url`与缩略图 URL 仅作资产记录，不构成批准上传或跨图授权。
- 供应结论：**只做已有资产记录，不进入任何高频池**。

### 2.4 官方候选池

官方开放目录：`Mesh 3133`、`Image 3709`、`Effect 906`、`Audio 980`。本次实际用于候选池的官方 URI 均可由`data/OfficialAsset.lua`回读，或由`$CLI docs search --docset asset --json`与`ListOfficialAssets(...)`核对。

对于自定义资产，发布授权依赖必须记录为`extra_info.dependencies`；官方资产无此项。当前唯一自定义资产未被当前地图授权，因此本方案不依赖它。官方资产依赖的是地图内组件、皮肤与材质槽位，而非账号自定义资产依赖链。

## 3. 渲染预算与几何契约

- 战场`200 m × 200 m`，摄像机俯角`55°`；目标同屏`90~100`条蛇，自然刷新池上限`100`，爆出物池软上限`300`。
- 蛇体基准直径`1.0 m`，最高基础直径`5.0 m`；临时`Giantize`可达`5.0 m`上限下的额外一档表现，碰撞半径始终按`直径 / 2`推导。
- `official://mesh/59274`原型实测直径`3.0 m`。蛇头与`SnakeSegment`统一使用：
  - `Scale = 目标直径 / 3.0`
  - `Position.Y = 目标直径 / 2`
  - 接地判定：模型最低点贴合地面；碰撞半径 = `0.5 m ~ 2.5 m`，与渲染直径一致。
- 地表层、蛇体层、属性光效层、技能预警圈层必须能在`55°`俯视下分离：
  - 地表：`Y ≈ 0.02 ~ 0.08 m`，不投阴影；
  - 蛇体：`Y = 直径 / 2`；
  - 头顶技能与状态：`Y ≥ 直径 + 0.6 m`；
  - 预警圈：`Y ≈ 0.06 m`，半透明，不遮挡蛇体轮廓。
- 所有可创建客户端表现实体使用`RenderUnit`与对象池；`WorldUnit(PhysicsActive=false)`创建开销过高，禁用。`RenderUnit`直接写`RenderMeshId + SkinId`会渲染成白色，必须调用`RenderUnit:SetRenderMeshWithDefaultSkin(meshId)`恢复官方默认颜色与多槽位皮肤。

## 4. 已定稿的产品与技术选择

用户已授权由本项目拍板，最终采用：

1. **美术基调**：蛋仔潮玩糖果派对风，官方资产复用最大化；v1 不做外部定制。
2. **12 色 SnakeSegment**：高饱和糖果双层果冻，默认双层、低端档单层，统一由`CustomAppearanceService`预注册`12`份外观。
3. **Food 体系**：发光果、甜甜圈、布丁和奶油蛋糕均与默认蛇身节等大，靠造型和配色区分。`DisguiseMine` 与 `Food5` 共用外观。
4. **外部定制预算**：v1 为零外包、零上传；严格碗装`Food5`、手术刀写实道具、吸尘器与泥巴沼泽的精确造型、AutoTurret 精确图标列入 Tier 1 backlog，不执行。
5. **音效风格**：官方轻快卡通派对风，0 定制。

## 5. Asset Gym 隔离实验结论

> **2026-12-22 实机迭代修正（优先级高于本节旧实验推断）**：正式渲染宿主采用 `SetRenderMeshWithDefaultSkin` 装载默认皮肤；原生换色只原地写 `ModelColor1`（写 `ModelColor2~4` 会触发皮肤默认色重载并把槽 1 重置回粉色），食物与官方技能模型保留默认四槽配色，不依赖 12 份运行时 `CustomAppearance`。蛇体为单层 `59274` 球（`Scale=直径/3`，蛇头 `ModelAlpha=1`、蛇身 `0.42`），护盾改用 `59274` 半透明球壳（`ModelAlpha=0.2`；`54076`/`54077` 默认皮肤在该透明度下近乎不可见）。三种 `StatPickup` 按规格“蛇球等大 + 蓝/绿光效”统一用 `59274` 染蓝/绿/紫；`54722` 实测为 `40×40×0.01 m` 扁平网格。所有模型尺寸均按 `VisualConfig.MESH_SPECS` 归一化，详见 [ADR-0004](../adr/0004-ui-mixed-theme-and-dev-gm-boundary.md)。

实验脚本与截图留在`tmp/`，未入版本库；正式场景未写入。运行截图：

- `tmp/exp1_snake_12colors.png`
- `tmp/exp2_food_lime_400.png`
- `tmp/exp2_food_official_400.png`
- `tmp/exp3_scale_1m_5m.png`
- `tmp/exp3_visual_layers.png`
- `tmp/exp3_colored_verified.png`

### 5.1 12 色半透明 SnakeSegment

900 节同屏压测：

| 路线 | 创建耗时 | FPS | P95 | 结论 |
| --- | ---: | ---: | ---: | --- |
| `CustomAppearance` 双层果冻 | `1265 ms` | `59.8` | `16.82 ms` | 推荐 |
| `CustomAppearance` 单层 | `1202 ms` | `59.7` | `16.79 ms` | 低端档 |
| `RenderUnit + ModelAlpha` | `1489 ms` | `59.6` | — | 可用但通透层次弱 |
| `RenderUnit + SkinUnit MaterialParam.MaterialAlpha` | — | — | — | 视觉仍不透明，淘汰 |
| `WorldUnit(PhysicsActive=false)` | `2000 ms` | — | — | 淘汰 |

API 支持度：`EggyAPI.lua`与云端`game-api`文档确认`CustomAppearance`支持`ModelAlpha`、`ModelColor1~4`、`MaterialParam`、子模型`Scale/Offset`；运行时创建的外观只增不改不删，颜色变更需新建外观并替换`CustomAppearanceId`。

**推荐**：客户端预注册`12`份`runtime://appearance/*`；每份主模型`official://mesh/59274` + `official://skin/59274_0`，主层`ModelAlpha = 0.42`，子层同网格`Scale = 0.52`、`ModelAlpha = 0.92`、`CastShadow = false`。

### 5.2 高频 Food / Pickup

400 实例对比：

| 模型 | 创建耗时 | FPS | 截图观察 | 结论 |
| --- | ---: | ---: | --- | --- |
| `custom://0gwihxl0GX7x1kS6c` | `1567 ms` | `59.5`，截图瞬跌`57.7` | 拉远后暗沉噪点 | 禁用 |
| `official://mesh/55702` 单一 | `967 ms` | `59.1` | 清晰 | 可用 |
| 官方四档分级组合 | `912 ms` | `59.2~59.6` | 剪影差异明确 | 推荐 |

**推荐**：Food1/3/5/10 使用官方四档轻量模型；技能与属性道具同样复用轻量官方 Mesh，禁止把`food_lime_01_4k`作为高频池模型。

### 5.3 缩放、碰撞与视觉分层

- `official://mesh/6000021`草帽在`1.0 m`档超出碰撞圆，淘汰为标准蛇头。
- `official://effect/2422`毒圈触发全屏紫雾，禁止用于`MudSwamp`。
- `official://effect/7188`默认半径过大；对齐`InkBomb R=5 m`需 XZ 缩放约`0.55`。
- `official://effect/5219`在`Scale=3.0`时清爽对齐`AutoTurret R=10 m`。
- `official://effect/3290`在`5.0 m`档过淡；出生保护（SpawnProtection） / GoldenBell 建议半透明球壳 + 轻粒子。

## 6. 槽位—契约规划矩阵

说明：

- “供应优先级”按`官方直用 > 已有自定义复用 > 官方基底改地图皮肤或材质 > 必须外部定制`排序。
- “授权依赖”列中，官方资产为`官方目录直用，extra_info.dependencies = 无`；没有真实 URI 的槽位写`待制作`。
- 所有槽位若使用`RenderUnit`承载 Mesh，必须调用`SetRenderMeshWithDefaultSkin`；若使用 EffectUnit / EffectId，则按官方默认皮肤播放。

### 6.1 场地与边界

| 槽位 | 候选 URI 与 type | 供应优先级 | 几何对齐 | 授权依赖 | 硬性规则 |
| --- | --- | --- | --- | --- | --- |
| 主地面 | `official://mesh/20201038`，`Mesh`；皮肤`official://skin/20201038_0` | 官方直用；白模已用 | 轴心在方块中心；铺满`200×200 m`，顶面接地；不改原单位 | 官方目录直用 | 不新增碰撞；保留`Arena_Physics`权威边界 |
| 边界围栏 | `official://mesh/250038`、`official://mesh/250061`、`official://mesh/40028`，`Mesh` | 官方直用 | 沿边界外侧摆放；视觉内沿与碰撞边界一致；高度不遮挡`55°`视野 | 官方目录直用 | 只做视觉提示，不替代服务端越界判定 |
| 出生点标记 | `official://mesh/90007`，`Mesh` | 官方直用；白模已用 | 轴心落地，`Y=0`；与出生点`10 m`边距一致 | 官方目录直用 | 只标记位置，不参与碰撞 |
| 量尺 / 通用圆环 | `official://mesh/59269`，`Mesh`；皮肤`official://skin/59269_0` | 官方直用；白模已用 | 原始直径`3.0 m`；`Scale = 直径 / 3.0`，`Y=0.05` | 官方目录直用 | 仅用于自检与预警辅助，不单独定义玩法半径 |

### 6.2 蛇头、SnakeSegment、保护状态

| 槽位 | 候选 URI 与 type | 供应优先级 | 几何对齐 | 授权依赖 | 硬性规则 |
| --- | --- | --- | --- | --- | --- |
| SnakeHead 基底 | `official://mesh/59274` + `official://skin/59274_0`，`Mesh/Skin` | 官方直用；改为 12 色染色 | 轴心在球心；`Scale = 直径/3.0`，`Y=直径/2` | 官方目录直用 | 与 SnakeSegment 同色；直径与碰撞半径同源 |
| SnakeSegment 12 色 | 12 份`runtime://appearance/*`，基底`official://mesh/59274` + `official://skin/59274_0` | 官方基底改地图皮肤或材质；运行时预注册 | 双层果冻：主层`Alpha=0.42`，子层`Scale=0.52`、`Alpha=0.92`；`Y=直径/2` | 官方目录直用；外观 ID 运行时生成，不上传 | 12 色必须预注册；颜色索引与玩家调色板一致；低端档单层 |
| 出生保护 | `official://effect/3290`，`Effect`；`official://mesh/54076`，`Mesh` | 官方直用 | 球壳中心对齐蛇头；半径略大于当前直径；`5.0 m`档需轻粒子辅助 | 官方目录直用 | 持续`3 s`；免死、免技能、免减速、撞墙滑行 |
| GoldenBell 护盾 | `official://effect/713`，`Effect`；`official://mesh/54077`，`Mesh`；`official://image/14095`，`Image` | 官方直用 | 球壳包住整条蛇视觉段；头顶图标`Y≥直径+0.6` | 官方目录直用 | 整条蛇无敌；与出生保护同优先级，不叠加时长 |
| 护盾生成提示 | `official://effect/2126`，`Effect`；`official://audio/10741`，`Audio` | 官方直用 | 生成瞬间播放，不常驻 | 官方目录直用 | 与 GoldenBell / SpawnProtection 状态同步 |

### 6.3 Food 与 StatPickup

四种 Food 的目标直径固定为默认蛇身节的 `1.0 m`，逻辑中心高度为 `0.5 m`，不随蛇体成长或巨大化缩放。宿主按实测完整包围盒的最大边等比缩放，底部轴心贴地（`Y = 0`）。保留官方默认多槽皮肤，装载后不写 `ModelColor1`。

| 槽位 | 候选 URI 与 type | 供应优先级 | 几何对齐 | 授权依赖 | 硬性规则 |
| --- | --- | --- | --- | --- | --- |
| Food1 | `official://mesh/55702`，`Mesh`；预设`official://preset/100077` | 官方直用 | 发光果，目标直径 `1.0 m`，`Scale = 1` | 官方目录直用 | 自然刷新权重`350` |
| Food3 | `official://mesh/58178`，`Mesh`；预设`official://preset/103996` | 官方直用 | 甜甜圈，目标直径 `1.0 m`，`Scale = 1 / 10` | 官方目录直用 | 自然刷新权重`200` |
| Food5 | `official://mesh/58149`，`Mesh`；文档名`s24赛季_布丁` | 官方直用 | 布丁，目标直径 `1.0 m`，`Scale = 1 / 6.5`，顶部不超过 `55°` 可读性阈值 | 官方目录直用 | 自然刷新权重`100`；DisguiseMine 必须复用同一 Mesh + Skin + Scale + 材质 |
| Food10 | `official://mesh/58068`，`Mesh`；预设`official://preset/103804` | 官方直用 | 奶油蛋糕，目标直径 `1.0 m`，`Scale = 1 / 1.54` | 官方目录直用 | 仅由阵亡/技能爆出；不进自然池 |
| Food10 爆出提示 | `official://effect/3414`，`Effect`；`official://audio/5061`，`Audio` | 官方直用 | 爆出点`Y=0.05`短促播放，不遮挡拾取物 | 官方目录直用 | 与 DropPool 生成事件同步 |
| SpeedPickup | `official://mesh/55989`，`Mesh`；`official://effect/2423`，`Effect`；`official://image/20306`，`Image` | 官方直用 | 与蛇球等大；蓝色光效只做外圈，不盖住拾取物轮廓 | 官方目录直用 | 速度`+10%`，基础上限`400%` |
| SizePickup | `official://mesh/54527`、`official://mesh/400895`，`Mesh`；`official://effect/4134`，`Effect`；`official://image/14202`，`Image` | 官方直用 | 与蛇球等大；绿色成长光效贴地外圈 | 官方目录直用 | 体型与间距`+10%`，基础上限`400%` |
| MagnetPickup | `official://mesh/54722`，`Mesh`；`official://effect/5349`，`Effect`；`official://image/14122`，`Image` | 官方直用 | 与蛇球等大；独立前方扇形提示只在生效后显示 | 官方目录直用 | 吸收半径`+0.5 m`；前方`180°`半圆 |

### 6.4 SkillPickup 通用规则与 10 种槽位

通用持有：拾取后模型/图标显示在蛇头正上方，`Y ≥ 直径 + 0.6 m`；每人同时只持有`1`件；贴脸替换时旧件直接消失；释放后从头顶消失。头顶模型必须使用轻量官方 Mesh 且共用对象池。

| 技能 | 地表 / 放置体候选 | 头顶候选 | 施放体 / 特效候选 | 供应优先级 | 几何对齐 | 授权依赖 | 硬性规则 |
| --- | --- | --- | --- | --- | --- | --- | --- |
| InkBomb | `official://effect/7188`，`Effect` | `official://mesh/400808`，`Mesh`；`official://image/16577`，`Image` | `official://effect/1530`、`official://effect/325`，`Effect`；`official://audio/10745`，`Audio` | 官方直用 | 预警圈`Y=0.06`，对齐`R=5 m`时 XZ 缩放约`0.55`；抛投`20 m`/`0.6 s` | 官方目录直用 | 仅敌方 SnakeHead 命中；不对自身生效 |
| FireRing | `official://effect/94`，`Effect` | `official://image/14008`，`Image` | `official://effect/1290`，`Effect`；`official://audio/4881`，`Audio` | 官方直用 | 以蛇头为中心`R=5 m`，`0.3 s`扩散；地表层不遮挡蛇体 | 官方目录直用 | 瞬发；只判敌方 SnakeHead |
| MudSwamp | `official://effect/4150`、`official://effect/2257`，`Effect`；`official://mesh/55120`，`Mesh` | `official://image/21675`，`Image` | `official://effect/325`，`Effect` | 官方直用；精确泥坑造型待制作 | 落点前方`10 m`，`0.4 s`落地，`R=10 m`，地表`Y=0.03` | 官方目录直用；精确泥坑造型`待制作` | 禁用`official://effect/2422`；敌方锁速`5 m/s`，GoldenBell 免疫 |
| AutoTurret | `official://mesh/57287`（加农炮），`Mesh`；`official://effect/5219`，`Effect` | `official://mesh/57287` 缩小版，精确图标 URI `待制作` | `official://audio/5128`，`Audio` | 官方直用 | 底部轴心贴地，模型最长边 `1.2 m`，槽 1 使用施放者配色。范围圈特效以 `Scale=3.0` 对齐 `R=10 m` | 精确图标`待制作` | 单人上限`3`座；优先锁敌方 SnakeSegment |
| Scalpel | 斩击带`official://effect/2276`，`Effect` | `official://mesh/58038`，`Mesh`（削笔刀替代，非写实手术刀） | `official://effect/2484`，`Effect`；`official://audio/10740`，`Audio` | 官方基底改地图皮肤或材质；写实手术刀`待制作` | 地面斩击带`10 m × 2 m`，中心在蛇头前方`5 m`，半宽`1 m` | 官方目录直用；写实手术刀`待制作` | v1 用削笔刀作为辨识替代；金钟罩/出生保护整蛇免疫 |
| GoldenBell | `official://effect/713`，`Effect` | `official://mesh/50299`，`Mesh`；`official://image/14095`，`Image` | `official://audio/10741`，`Audio` | 官方直用 | 头顶铃铛`Y≥直径+0.6`；护盾包住整条蛇 | 官方目录直用 | 持续`10 s`；重复释放只刷新时长 |
| Vacuum | `official://effect/6079`，`Effect`；`official://effect/5349`，`Effect` | `official://mesh/7000250`，`Mesh`；`official://image/14122`，`Image` | `official://audio/5095`，`Audio` | 官方基底改地图皮肤或材质；严格吸尘器造型`待制作` | 前方`180°`扇形`R=25 m`上限；地表`Y=0.06`，不吸附 DisguiseMine | 官方目录直用；严格吸尘器造型`待制作` | 持续`30 s`；半径额外`+10 m` |
| SpeedBoots | `official://effect/1648`，`Effect` | `official://mesh/400807`，`Mesh`；`official://image/14050`，`Image` | `official://effect/2423`，`Effect`；`official://audio/5067`，`Audio` | 官方直用 | 头顶鞋模`Y≥直径+0.6`；加速箭头贴地不盖蛇体 | 官方目录直用 | 持续`30 s`；`+100%`速度；MudSwamp 仍锁速`5 m/s` |
| Giantize | `official://effect/4134`、`official://effect/4345`，`Effect` | `official://mesh/400895`，`Mesh`；`official://image/14202`，`Image` | `official://audio/10763`，`Audio` | 官方直用 | 体型变化后蛇头与所有节段同步`Scale`，碰撞半径同步更新 | 官方目录直用 | 持续`30 s`；`+100%`体型；与基础上限共用 |
| DisguiseMine | 未拾取和放置时复用 `Food5` 的 `official://mesh/58149` | 持有时复用 `Food5`，底面距蛇头顶部 `0.6 m`，放置后从蛇头移除 | `official://effect/326`，`Effect`；`official://audio/10739`，`Audio` | 官方直用 | 放置在蛇头身后 `2 m`，底部贴地。三种状态均与 Food5 共用 Mesh、Skin、Scale 和材质，目标直径 `1.0 m` | 官方目录直用 | 持续`60 s`；单人上限`5`；只敌方 SnakeHead 触碰引爆；不受吸附 |

AutoTurret 实机测量：`Scale=(1,1,1)` 时，`Size=(2.5,4,4) m`（XYZ 完整包围盒）。轴心在底部，默认皮肤 `official://skin/57287_0` 可正常加载，`ModelColor1` 默认 RGB 为 `(210,170,123)`。

### 6.5 4 种 Buff / Debuff 状态

| 状态 | 候选 URI 与 type | 供应优先级 | 几何对齐 | 授权依赖 | 硬性规则 |
| --- | --- | --- | --- | --- | --- |
| GoldenBell 无敌 | `official://effect/713`，`Effect`；`official://mesh/54077`，`Mesh` | 官方直用 | 整条蛇共用同一状态视觉；头顶图标随蛇头移动 | 官方目录直用 | `10 s`；重复只刷新时长 |
| Vacuum 吸收增强 | `official://effect/6079`、`official://effect/5349`，`Effect` | 官方直用 | 前方`180°`半圆跟随蛇头朝向；`Y=0.06` | 官方目录直用 | `30 s`；DisguiseMine 豁免 |
| SpeedBoots 加速 | `official://effect/1648`，`Effect`；`official://image/20306`，`Image` | 官方直用 | 贴地箭头短拖尾，不遮挡蛇体；头顶鞋模 | 官方目录直用 | `30 s`；可被 MudSwamp 覆写 |
| Giantize 巨大化 | `official://effect/4134`、`official://effect/4345`，`Effect` | 官方直用 | 外圈生长光效包住蛇头与节段；碰撞半径同步 | 官方目录直用 | `30 s`；体型与间距同步放大 |
| MudSwamp 减速 | `official://effect/4150`，`Effect`；`official://effect/2257`，`Effect` | 官方直用 | 敌方泥坑内显示；`R=10 m`，`Y=0.03` | 官方目录直用；精确泥坑造型`待制作` | 敌方锁速`5 m/s`；GoldenBell 免疫；自身与己方泥坑不触发 |

### 6.6 UI 图标

| 槽位 | 候选 URI 与 type | 供应优先级 | 几何对齐 | 授权依赖 | 硬性规则 |
| --- | --- | --- | --- | --- | --- |
| 技能格底 | `official://image/11084`，`Image`；`official://image/16425`，`Image` | 官方直用 | 圆形底板 / 圆形透明罩；`Init`创建，`Relayout`原地更新 | 官方目录直用 | `data/UINodes.lua`当前仅`画布0`；新增面板须遵守原地重排契约 |
| InkBomb 图标 | `official://image/16577`，`Image` | 官方直用 | 64×64 或等比例圆形裁切 | 官方目录直用 | 与头顶模型一致 |
| FireRing 图标 | `official://image/14008`，`Image` | 官方直用 | 同上 | 官方目录直用 | 与爆炸范围特效同色系 |
| MudSwamp 图标 | `official://image/21675`，`Image` | 官方直用 | 同上；泥渍底纹不做整屏遮罩 | 官方目录直用 | 精确泥坑图标`待制作` |
| AutoTurret 图标 | `official://image/15178`（`激光炮塔`），`Image` | 官方目录缩略图占位（精确图标仍`待制作`） | 1:1 方形图标槽内等比显示，实机已核验为炮台圆形白底图标 | 官方目录直用占位；精确图标`待制作` | 制作前不得留空图标槽或拼接不存在的 URI |
| Scalpel 图标 | `official://image/15803`，`Image` | 官方直用 | 同上；尖刃朝上 | 官方目录直用 | 与削笔刀替代物语义一致 |
| GoldenBell 图标 | `official://image/14095`，`Image` | 官方直用 | 同上 | 官方目录直用 | 与护盾状态图标区分 |
| Vacuum 图标 | `official://image/14122`，`Image` | 官方直用 | 同上 | 官方目录直用 | 严格吸尘器图标`待制作` |
| SpeedBoots 图标 | `official://image/14050`，`Image` | 官方直用 | 同上 | 官方目录直用 | 与加速属性图标`official://image/20306`区分 |
| Giantize 图标 | `official://image/14202`，`Image` | 官方直用 | 同上 | 官方目录直用 | 与`official://image/14011`重复项不混用 |
| DisguiseMine 图标 | `official://image/14107`，`Image` | 官方直用 | 同上 | 官方目录直用 | 图标必须提示“伪装”，但地表外观与 Food5 一致 |

### 6.7 核心音效

| 槽位 | 候选 URI 与 type | 供应优先级 | 几何对齐 | 授权依赖 | 硬性规则 |
| --- | --- | --- | --- | --- | --- |
| 拾取 Food | `official://audio/5132`，`Audio` | 官方直用 | 2D 短音，按拾取节流播放 | 官方目录直用 | 高频拾取必须做最小间隔与并发上限 |
| 拾取 StatPickup | `official://audio/5095`，`Audio` | 官方直用 | 2D 短音 | 官方目录直用 | 与属性类型共用，不叠播 |
| 拾取 SkillPickup | `official://audio/14838`，`Audio` | 官方直用 | 2D 短音 | 官方目录直用 | 替换头顶技能时只播一次 |
| 淘汰他人 / 被淘汰 | `official://audio/5111`、`official://audio/5112`，`Audio` | 官方直用 | 2D 提示音 | 官方目录直用 | 与玩家状态事件同步 |
| InkBomb 爆炸 | `official://audio/10745`，`Audio` | 官方直用 | 3D 落点 | 官方目录直用 | 与`R=5 m`爆炸同步 |
| FireRing 爆发 | `official://audio/4881`，`Audio` | 官方直用 | 3D 蛇头位置 | 官方目录直用 | `0.3 s`扩散窗口内播放 |
| MudSwamp 落地 | `official://audio/10739`，`Audio` | 官方直用 | 3D 落点 | 官方目录直用 | 持续期不循环播放 |
| AutoTurret 攻击 | `official://audio/5128`，`Audio` | 官方直用 | 3D 炮台位置；`0.25 s`间隔需限流 | 官方目录直用 | 单人上限`3`座 |
| Scalpel 斩击 | `official://audio/10740`，`Audio` | 官方直用 | 3D 蛇头前方 | 官方目录直用 | 与`10 m × 2 m`判定同步 |
| GoldenBell 生成 | `official://audio/10741`，`Audio` | 官方直用 | 2D/3D 均可 | 官方目录直用 | 重复刷新时只播短提示 |
| Vacuum 生效 | `official://audio/5095`，`Audio` | 官方直用 | 2D 状态音 | 官方目录直用 | 与 MagnetPickup 区分音高或时间窗 |
| SpeedBoots 生效 | `official://audio/5067`，`Audio` | 官方直用 | 2D 状态音 | 官方目录直用 | 不与加速道具拾取音叠播 |
| Giantize 生效 | `official://audio/10763`，`Audio` | 官方直用 | 2D 状态音 | 官方目录直用 | 与体型变化动画同步 |
| DisguiseMine 放置 / 引爆 | `official://audio/5078`、`official://audio/10739`，`Audio` | 官方直用 | 3D 地雷位置 | 官方目录直用 | 放置音轻，引爆音与 Food5 外观形成辨识差 |

## 7. 硬性规则校验清单

1. `DisguiseMine.DISGUISE_AS = "Food5"`：地表 Mesh、Skin、Scale、材质、接地偏移必须完全同源；地表不放额外地雷模型。
2. `Food10`不参与自然刷新；只能来自阵亡、AutoTurret 命中与 Scalpel 斩断。
3. 高频池（自然`100` + 爆出`300`）禁用`custom://0gwihxl0GX7x1kS6c`。
4. 所有 `RenderUnit` Mesh 必须经`SetRenderMeshWithDefaultSkin`设置官方默认皮肤；禁止直接写`SkinId`导致白色渲染。
5. `official://effect/2422`禁用；`official://effect/7188`用于`R=5 m`必须缩放；`official://effect/5219`用于`R=10 m`需校准。
6. `Giantize`与体型道具改变渲染尺寸时，碰撞半径同步按`直径 / 2`更新。
7. `MudSwamp`锁速高于`SpeedBoots`，但`GoldenBell`免疫；视觉必须能表达这三层优先级。
8. 头顶技能仅`1`件，替换旧件直接消失；吸附不自动替换技能。
9. DisguiseMine 固定在地面，不受吸收与 Vacuum 牵引。
10. 自定义资产若未来启用，必须先通过授权与`extra_info.dependencies`核查；本方案 v1 不启用。

## 8. 落地顺序

1. 先实现不依赖引擎的资产目录契约表：12 色索引、Food/StatPickup/SkillPickup/Buff/UI/Audio 的只读 URI 与几何参数。
2. 再实现客户端表现层：12 份 `CustomAppearance` 预注册、`RenderUnit`对象池、`SetRenderMeshWithDefaultSkin`统一入口。
3. 实现拾取物与技能的视觉分层：地表、蛇体、属性光效、预警圈四层独立管理。
4. 接入 UI 图标和音效，按事件做节流与并发上限。
5. 验证：先用单元测试锁定目录与硬规则，再用隔离试玩复测帧率与可读性；最后才考虑正式场景替换。

## 9. 未执行项

- 未修改`docs/design/gameplay-spec.md`、`EggyAPI.lua`或`data/`下真源。
- 未修改正式白模场景的单位、外观或预制体。
- 未执行云端上传、重命名、删除、授权或发布。
- 未将实验脚本与截图加入版本库；它们保留在`tmp/`作为本地证据。
