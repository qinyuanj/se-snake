-- 榜单面板配置：文案与平台能力展示均从 Protocol 元数据派生，不自建平台榜单后端。
local Protocol = require("common.arena_messages.api").Protocol

local PLATFORM_BOARDS = Protocol.PLATFORM_LEADERBOARD_BOARDS
---@type string
local KILLS_BOARD_ID = Protocol.LEADERBOARD_BOARDS.KILLS
---@type string
local REVIVES_BOARD_ID = Protocol.LEADERBOARD_BOARDS.REVIVES

local function capability_text(meta)
  if meta.source == "platform_default" and meta.self_hosted == false then
    return "平台默认 · 地图不自建"
  end
  return "平台能力"
end

local LeaderboardConfig = {}

---@class ClientLeaderboardBoardDef
---@field id string
---@field title string
---@field value_caption string

---@class ClientLeaderboardPlatformMeta
---@field id string
---@field source string
---@field self_hosted boolean

---@class ClientLeaderboardPlatformDef
---@field meta ClientLeaderboardPlatformMeta
---@field title string
---@field capability_text string

LeaderboardConfig.MAX_VISIBLE_ENTRIES = 10
LeaderboardConfig.TITLE = "排行榜"
LeaderboardConfig.SUBTITLE = "人屠榜与复活榜仅展示真人玩家，数值以服务端为准"
LeaderboardConfig.PLATFORM_TITLE = "平台榜单"
LeaderboardConfig.RANK_CAPTION = "排名"
LeaderboardConfig.PLAYER_CAPTION = "玩家"
LeaderboardConfig.EMPTY_TEXT = "暂无上榜数据"
LeaderboardConfig.EMPTY_NODE_TEXT = ""

---@type ClientLeaderboardBoardDef[]
LeaderboardConfig.BOARDS = {
  {
    id = KILLS_BOARD_ID,
    title = "人屠榜",
    value_caption = "击杀",
  },
  {
    id = REVIVES_BOARD_ID,
    title = "复活榜",
    value_caption = "复活",
  },
}

---@type ClientLeaderboardPlatformDef[]
LeaderboardConfig.PLATFORM_BOARDS = {
  {
    meta = PLATFORM_BOARDS.CONTRIBUTION,
    title = "贡献榜",
    capability_text = capability_text(PLATFORM_BOARDS.CONTRIBUTION),
  },
  {
    meta = PLATFORM_BOARDS.COINS,
    title = "投币榜",
    capability_text = capability_text(PLATFORM_BOARDS.COINS),
  },
}

return LeaderboardConfig
