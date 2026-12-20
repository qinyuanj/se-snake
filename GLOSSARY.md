# 百人贪吃蛇大战 术语表

《百人贪吃蛇大战》的统一语言：玩家在游戏里看到的、策划在文档里写的、开发在代码里用的，是同一套词。中文名用于界面文案与策划文档，英文名用于代码标识符。本表只定义词义；数值与规则以[玩法策划规格书](docs/design/gameplay-spec.md)为准。

## 蛇体与战场

**Arena / 战场**：
玩家与 **NPC** 同场乱斗的开放平地。
_Avoid_: 赛场、单局、对局房间

**SnakeHead / 蛇头**：
蛇体的最前端，也就是玩家操控的本体。
_Avoid_: 角色本体、头部本体

**SnakeSegment / 蛇身节**：
蛇头身后依次跟随的半透明圆球节段，节数由 **Score** 决定。
_Avoid_: 蛇身球、蛇球、尾巴球

**Score / 积分**：
玩家在一局内积累的成长值，决定 **SnakeSegment** 的节数。
_Avoid_: 分数、长度值、成长值

**SpawnProtection / 出生保护**：
出生或复活后由服务端授予的限时无敌保护状态，期间免死、免疫控制与技能伤害，且不会撞死其他玩家。
_Avoid_: BirthShield、出生无敌、复活无敌

## 拾取物

**Food / 食物**：
吃掉后增加 **Score** 的拾取物。
_Avoid_: 积分球、食物球

**StatPickup / 属性道具**：
拾取后立即提升本局移动速度、体型或吸收范围的成长道具。
_Avoid_: 属性食物、强化球

**SkillPickup / 技能道具**：
拾取后顶在头顶、需要主动释放的一次性技能道具。
_Avoid_: 主动道具、头顶道具

**NaturalSpawnPool / 自然刷新池**：
战场定时自动生成的拾取物。
_Avoid_: 地图刷新池、总道具池

**DropPool / 爆出物池**：
蛇体阵亡或技能效果产生的拾取物。
_Avoid_: 掉落池、死亡球池

## 技能道具

**InkBomb / 墨汁炸弹**：
向前方投出、在落点范围杀伤敌人的 **SkillPickup**。
_Avoid_: 炸弹、普通炸弹

**FireRing / 火环**：
以自身为中心爆发、杀伤周围敌人的 **SkillPickup**。
_Avoid_: 炸弹超人、火焰圈

**MudSwamp / 泥巴沼泽**：
在前方制造一片泥坑、让踩进去的敌人减速的 **SkillPickup**。

**AutoTurret / 自动炮台**：
放在脚边、自行攻击附近敌方蛇身的 **SkillPickup**。

**Scalpel / 手术刀**：
向前方直线斩出、可切断蛇身并斩杀蛇头的 **SkillPickup**。

**GoldenBell / 金钟罩**：
使用后让整条蛇进入无敌状态的 **SkillPickup**。

**Vacuum / 吸尘器**：
使用后扩大自动吸取范围的 **SkillPickup**。

**SpeedBoots / 飞毛腿**：
使用后大幅提高移动速度的 **SkillPickup**。

**Giantize / 巨大化**：
使用后让体型变大的 **SkillPickup**。

**DisguiseMine / 伪装地雷**：
放在身后、伪装成 **Food** 的地雷型 **SkillPickup**。

## 复活与成长

**ReviveShop / 复活商城**：
玩家阵亡等待复活时购买 **PermanentUpgrade** 的地方。
_Avoid_: 死亡商店、复活商店

**PermanentUpgrade / 永久强化**：
在 **ReviveShop** 用金豆购买、账号下永久生效的加成。
_Avoid_: 永久商品、商城属性

**KeepRevive / 保级复活**：
花金豆跳过复活等待、保留阵亡前全部局内成长的复活方式。
_Avoid_: 保留复活、保级重生

**SessionReviveCount / 会话复活次数**：
本次进房以来累计的复活次数，决定下一次复活等待多久。
_Avoid_: 复活次数、总复活数

**LifetimeReviveCount / 累计复活次数**：
玩家账号上历史累计的复活总数，用于 **复活榜** 排名。
_Avoid_: 复活次数、历史死亡数

## 对局与榜单

**NPC**：
真人玩家不足时进场陪玩的电脑蛇，不上排行榜。
_Avoid_: 机器人、人机、假人

**人屠榜**：
按玩家账号累计击杀数排名的榜单。

**复活榜**：
按玩家账号累计复活数排名的榜单。

**贡献榜**：
采用平台默认规则的榜单。

**投币榜**：
采用平台默认规则的榜单。

---

工程内部（分层架构、模块边界、工具链与质量门禁）的词汇见[工程术语表](docs/engineering-glossary.md)。
