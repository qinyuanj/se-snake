-- 全态 UI 几何与 Token 守卫：多画幅、满业务数据界面态、父子容器世界坐标、引擎左下原点换算与 dispose 零残留。
--
-- 可证伪原则：
--   1. 每档画幅都必须产出真实可见且注满业务数据的界面态，可见节点数必须 > 0。
--   2. 几何断言一律使用世界矩形（world_rect），不使用容器内局部坐标，避免父子嵌套下坐标被重复累加。
--   3. 断言语义结果（可见性、边界、重叠、触控、字阶、资源登记），不锁死具体节点名清单与创建顺序。
local UiKit = require("client.arena_panels.api")
local Protocol = require("common.arena_messages.api").Protocol
local FakeUiFactory = require("tests.support.fake_ui_factory")

-- 七档画幅：六档横屏（含超宽与矮屏）+ 一档竖屏。
local VIEWPORTS = {
  { 1920, 1440 },
  { 1920, 1199 },
  { 1920, 1080 },
  { 2280, 1080 },
  { 2402, 1080 },
  { 1920, 886 },
  { 720, 1280 },
}

local PANEL_FILES = {
  "client/arena_panels/hud_panel.lua",
  "client/arena_panels/color_panel.lua",
  "client/arena_panels/leaderboard_panel.lua",
  "client/arena_panels/revive_panel.lua",
  "client/arena_panels/gm_panel.lua",
}

local function read_text(path)
  local file = assert(io.open(path, "rb"))
  local content = file:read("*a")
  file:close()
  return content
end

local function file_exists(path)
  local file = io.open(path, "rb")
  if file == nil then
    return false
  end
  file:close()
  return true
end

local function overlaps(left, right)
  return left.x < right.x + right.w
    and right.x < left.x + left.w
    and left.y < right.y + right.h
    and right.y < left.y + left.h
end

---收集当前有效可见节点（祖先链全部可见）的世界矩形与语义信息。
---@param nodes table
---@param sw number
---@param sh number
---@return string[]
---@return table[]
local function inspect_visible(nodes, sw, sh)
  local violations = {}
  local visible_nodes = {}
  for _, node in ipairs(nodes) do
    if node:is_effectively_visible() then
      local rect = node:world_rect()
      visible_nodes[#visible_nodes + 1] = { node = node, rect = rect }
      if rect.x < -0.5 or rect.y < -0.5
        or rect.x + rect.w > sw + 0.5 or rect.y + rect.h > sh + 0.5 then
        violations[#violations + 1] = "越界: " .. tostring(node.name)
      end
      if rect.w <= 0 or rect.h <= 0 then
        violations[#violations + 1] = "零尺寸: " .. tostring(node.name)
      end
      if node.kind == "EUITextLabel" and node.FontSize < 12 then
        violations[#violations + 1] = "字号过小: " .. tostring(node.name)
      end
      if node.kind == "EUIImage" then
        -- 按钮是「EUIImage 色块 + 文案子标签」：色块必须可点，标签必须铺满色块。
        local label = node.children ~= nil and node.children[1] or nil
        if node.is_button == true then
          if node.Disabled ~= true and node.TouchEnabled ~= true then
            violations[#violations + 1] = "可用按钮触控被关: " .. tostring(node.name)
          end
          if label == nil or label.kind ~= "EUITextLabel" then
            violations[#violations + 1] = "按钮缺文案子标签: " .. tostring(node.name)
          else
            local label_rect = label:world_rect()
            if math.abs(label_rect.x - rect.x) > 0.51
              or math.abs(label_rect.y - rect.y) > 0.51
              or math.abs(label_rect.w - rect.w) > 0.51
              or math.abs(label_rect.h - rect.h) > 0.51
            then
              violations[#violations + 1] = "按钮文案未铺满色块: " .. tostring(node.name)
            end
            if label.TouchEnabled == true then
              violations[#violations + 1] = "按钮文案标签拦截触控: " .. tostring(node.name)
            end
          end
        end
      end
      if node.kind == "EUIImage" and node.StretchArea ~= nil then
        local stretch = node.StretchArea
        if stretch.top + stretch.bottom >= rect.h or stretch.left + stretch.right >= rect.w then
          violations[#violations + 1] = "九宫格折叠: " .. tostring(node.name)
        end
      end
    end
  end
  return violations, visible_nodes
end

---可见文本/按钮之间不得互相压字；底板与遮罩允许与内容重叠。
---@param visible_nodes table[]
---@return string[]
local function inspect_overlaps(visible_nodes)
  local violations = {}
  local interactive = {}
  for _, entry in ipairs(visible_nodes) do
    local kind = entry.node.kind
    if kind == "EUITextLabel" or kind == "EUIButton" then
      interactive[#interactive + 1] = entry
    end
  end
  for i = 1, #interactive do
    for j = i + 1, #interactive do
      if overlaps(interactive[i].rect, interactive[j].rect) then
        violations[#violations + 1] = "文本重叠: "
          .. tostring(interactive[i].node.name) .. " / " .. tostring(interactive[j].node.name)
      end
    end
  end
  return violations
end

local function assert_no_violations(violations, label)
  local unique = {}
  for _, message in ipairs(violations) do
    unique[message] = true
  end
  local compact = {}
  for message in pairs(unique) do
    compact[#compact + 1] = message
  end
  table.sort(compact)
  assert.are.same({}, compact, label .. ":\n" .. table.concat(compact, "\n"))
end

---构造注满业务数据的 HUD 快照：5 行常驻数值、6 行状态全部激活、持有头顶技能。
---@return table
local function full_hud_snapshot()
  local segments = {}
  for i = 1, 12 do
    segments[i] = { x_m = -i, y_m = 0 }
  end
  return {
    tick = 120,
    local_player = { entity_id = 7 },
    snakes = {
      {
        entity_id = 7,
        kind = Protocol.ENTITY_KINDS.PLAYER,
        score = 1280,
        segments = segments,
        attributes = { speed_tier = 7, size_tier = 12, magnet_tier = 3 },
        held_skill = "GoldenBell",
        buffs = {
          speed_boots_ticks = 90,
          giantize_ticks = 60,
          vacuum_ticks = 30,
          golden_bell_ticks = 30,
          protection_ticks = 60,
          mud_slowed = true,
        },
      },
    },
  }
end

---构造注满业务数据的复活等待与商城快照。
---@return table
local function full_revive_snapshot()
  return {
    tick = 240,
    local_player = {
      entity_id = 7,
      gold_beans = 320,
      paradise_coins = 48,
      revive = {
        total_ticks = 300,
        remaining_ticks = 150,
        available_modes = {
          Protocol.REVIVE_MODES.FREE,
          Protocol.REVIVE_MODES.PARADISE_COIN,
          Protocol.REVIVE_MODES.KEEP_REVIVE,
        },
      },
      shop = {
        [Protocol.UPGRADES.SNAKE_BODY] = {
          level = 3,
          max_level = 20,
          price_gold_beans = 60,
          at_max_level = false,
        },
        [Protocol.UPGRADES.SPEED] = {
          level = 20,
          max_level = 20,
          price_gold_beans = 60,
          at_max_level = true,
        },
        [Protocol.UPGRADES.SIZE] = {
          level = 2,
          max_level = 20,
          price_gold_beans = 60,
          at_max_level = false,
        },
        [Protocol.UPGRADES.MAGNET] = {
          level = 1,
          max_level = 20,
          price_gold_beans = 60,
          at_max_level = false,
        },
        [Protocol.UPGRADES.REVIVE_TIME_CARD] = {
          level = 0,
          max_level = 20,
          price_gold_beans = 60,
          at_max_level = false,
        },
      },
    },
  }
end

---构造注满业务数据的榜单消息：单榜 10 条真人玩家记录。
---@param board_id string
---@param data_version integer
---@return table
local function full_leaderboard_message(board_id, data_version)
  local entries = {}
  for i = 1, 10 do
    entries[i] = {
      rank = i,
      account_id = "acc-" .. board_id .. "-" .. tostring(i),
      value = 1000 - i,
      kind = Protocol.ENTITY_KINDS.PLAYER,
    }
  end
  return {
    type = Protocol.MESSAGE_TYPES.LEADERBOARD,
    board = board_id,
    data_version = data_version,
    entries = entries,
  }
end

---构造五个注满业务数据的界面态；每个态返回 panel 与其 UI 工厂。
---@return table[]
local function build_full_states()
  local states = {}

  local hud_factory = FakeUiFactory.new()
  states[#states + 1] = {
    name = "战斗 HUD",
    factory = hud_factory,
    panel = UiKit.HudPanel.new(hud_factory),
    fill = function(panel)
      panel:Update(full_hud_snapshot())
    end,
  }

  local color_factory = FakeUiFactory.new()
  states[#states + 1] = {
    name = "进房选色",
    factory = color_factory,
    panel = UiKit.ColorPanel.new(color_factory),
    fill = function(panel)
      panel:Update(nil)
    end,
  }

  local board_factory = FakeUiFactory.new()
  local board_panel = UiKit.LeaderboardPanel.new(board_factory)
  states[#states + 1] = {
    name = "排行榜",
    factory = board_factory,
    panel = board_panel,
    fill = function(panel)
      panel:apply_message(full_leaderboard_message(Protocol.LEADERBOARD_BOARDS.KILLS, 1))
      panel:apply_message(full_leaderboard_message(Protocol.LEADERBOARD_BOARDS.REVIVES, 1))
      panel:set_visible(true)
    end,
  }

  local revive_factory = FakeUiFactory.new()
  states[#states + 1] = {
    name = "复活等待与复活商城",
    factory = revive_factory,
    panel = UiKit.RevivePanel.new(revive_factory),
    fill = function(panel)
      panel:Update(full_revive_snapshot())
    end,
  }

  local gm_factory = FakeUiFactory.new()
  local gm_panel = UiKit.GmPanel.new(gm_factory)
  states[#states + 1] = {
    name = "开发期 GM 面板",
    factory = gm_factory,
    panel = gm_panel,
    fill = function(panel)
      panel:Update(full_hud_snapshot())
      panel:collapse()
    end,
  }

  return states
end

describe("全态 UI 几何与 Token 守卫", function()
  it("面板层零裸 Color.New、零未核验资源 URI、零 EUIFrame", function()
    local violations = {}
    local tokens = UiKit.Tokens
    for _, path in ipairs(PANEL_FILES) do
      local src = read_text(path)
      if src:find("Color%.New", 1) then
        violations[#violations + 1] = path .. ": 裸 Color.New"
      end
      if src:find("EUIFrame", 1, true) then
        violations[#violations + 1] = path .. ": 非法类名 EUIFrame"
      end
      for uri in src:gmatch("official://[%w/%.]+") do
        if tokens.ASSET_META[uri] == nil then
          violations[#violations + 1] = path .. ": 未核验资产 " .. uri
        end
      end
    end
    assert.are.same({}, violations, table.concat(violations, "\n"))
  end)

  it("Token 表满足 4px 栅格、受控字阶、单调递增 Z 层与安全九宫格", function()
    local tokens = UiKit.Tokens
    for name, value in pairs(tokens.SPACE) do
      assert.are.equal(0, value % tokens.GRID, "SPACE." .. name .. " 非 4px 栅格")
    end
    for name, value in pairs(tokens.FONT_SIZE) do
      assert.are.equal(0, value % tokens.GRID, "FONT_SIZE." .. name .. " 非受控字阶")
    end
    local z_names = {
      "HUD_BG", "HUD_CONTENT", "HUD_ACCENT",
      "PANEL_BG", "PANEL_CONTENT", "PANEL_LABEL",
      "MODAL_MASK", "MODAL_PANEL", "MODAL_CARD", "MODAL_CONTENT", "MODAL_LABEL",
      "TOAST",
    }
    local last_z = -1
    for _, name in ipairs(z_names) do
      local value = tokens.Z[name]
      assert.is_not_nil(value, "缺少 Z." .. name)
      assert.is_true(value > last_z, "Z." .. name .. " 未单调递增")
      last_z = value
    end
    for uri, meta in pairs(tokens.ASSET_META) do
      if meta.stretch ~= nil then
        assert.is_true(meta.stretch[1] + meta.stretch[2] < meta.h, uri .. " 原图纵向九宫格折叠")
        assert.is_true(meta.stretch[3] + meta.stretch[4] < meta.w, uri .. " 原图横向九宫格折叠")
      end
    end
    for name, stretch in pairs(tokens.STRETCH) do
      assert.is_true(stretch.top == stretch.bottom, name .. " 上下九宫格边距应对称")
      assert.is_true(stretch.left == stretch.right, name .. " 左右九宫格边距应对称")
    end
  end)

  it("七档画幅下每个满数据界面态都产出可见节点且零越界零重叠", function()
    for _, viewport in ipairs(VIEWPORTS) do
      local sw, sh = viewport[1], viewport[2]
      for _, state in ipairs(build_full_states()) do
        local panel = state.panel
        panel:Init()
        panel:Relayout(sw, sh)
        state.fill(panel)
        local violations, visible_nodes = inspect_visible(state.factory.order, sw, sh)
        assert.is_true(
          #visible_nodes > 0,
          state.name .. " " .. sw .. "x" .. sh .. " 没有任何可见节点"
        )
        assert_no_violations(violations, state.name .. " " .. sw .. "x" .. sh)
        assert_no_violations(
          inspect_overlaps(visible_nodes),
          state.name .. " 重叠 " .. sw .. "x" .. sh
        )
      end
    end
  end)

  it("七档画幅下 GM 五个 Tab 展开态零重叠零越界且同一时刻只有一个 Tab 可见", function()
    for _, viewport in ipairs(VIEWPORTS) do
      local sw, sh = viewport[1], viewport[2]
      local factory = FakeUiFactory.new()
      local gm = UiKit.GmPanel.new(factory)
      gm:Init()
      gm:Relayout(sw, sh)
      gm:Update(full_hud_snapshot())
      gm:collapse()
      factory.nodes.gm_toggle:simulate_click()
      for _, tab in ipairs(UiKit.GmConfig.TABS) do
        factory.nodes["gm_tab_" .. tab.id]:simulate_click()
        local violations, visible_nodes = inspect_visible(factory.order, sw, sh)
        assert.is_true(
          #visible_nodes > 0,
          "GM " .. tab.id .. " " .. sw .. "x" .. sh .. " 没有任何可见节点"
        )
        assert_no_violations(violations, "GM " .. tab.id .. " " .. sw .. "x" .. sh)
        assert_no_violations(
          inspect_overlaps(visible_nodes),
          "GM " .. tab.id .. " 重叠 " .. sw .. "x" .. sh
        )
        local active_pages = 0
        for _, other in ipairs(UiKit.GmConfig.TABS) do
          local page = factory.nodes["gm_page_" .. other.id]
          if page ~= nil and page:is_effectively_visible() then
            active_pages = active_pages + 1
          end
        end
        assert.are.equal(
          1,
          active_pages,
          "GM " .. tab.id .. " " .. sw .. "x" .. sh .. " 同时可见多个 Tab 页"
        )
      end
    end
  end)

  it("布局计算覆盖七档视口，各热区零越界且互不重叠", function()
    for _, viewport in ipairs(VIEWPORTS) do
      local frame = UiKit.Layout.compute(viewport[1], viewport[2])
      assert.is_not_nil(frame)
      for _, key in ipairs({
        "hud_card", "hud_status", "hud_skill", "leaderboard_toggle",
        "joystick", "skill_button", "gm_drawer", "gm_toggle",
      }) do
        local rect = frame[key]
        assert.is_true(rect.w > 0 and rect.h > 0, key .. " 非正尺寸")
        assert.is_true(
          rect.x >= 0 and rect.y >= 0
            and rect.x + rect.w <= viewport[1]
            and rect.y + rect.h <= viewport[2],
          key .. " 越界"
        )
      end
      local gm = frame.gm_drawer
      local joy = frame.joystick
      assert.is_false(
        gm.x < joy.x + joy.w and joy.x < gm.x + gm.w
          and gm.y < joy.y + joy.h and joy.y < gm.y + gm.h,
        "GM 抽屉与摇杆热区重叠"
      )
      local hud = frame.hud_card
      assert.is_false(
        gm.x < hud.x + hud.w and hud.x < gm.x + gm.w
          and gm.y < hud.y + hud.h and hud.y < gm.y + gm.h,
        "GM 抽屉与 HUD 热区重叠"
      )
    end
  end)

  it("引擎左下原点换算与 bootstrap.lua 换算规则一致，且 dispose 后零残留", function()
    local sw, sh = 1920, 1080
    for _, state in ipairs(build_full_states()) do
      local panel = state.panel
      panel:Init()
      panel:Relayout(sw, sh)
      state.fill(panel)
      for _, node in ipairs(state.factory.order) do
        local world = node:world_rect()
        local engine = node:engine_rect(sh)
        assert.are.equal(world.x, engine.x, node.name .. " 引擎 X 应等于世界 X")
        assert.are.equal(
          sh - world.y - world.h,
          engine.y,
          node.name .. " 引擎 Y 应为左下原点换算值"
        )
        assert.is_true(
          engine.y >= -0.5 and engine.y + engine.h <= sh + 0.5,
          node.name .. " 引擎坐标应落在屏幕内"
        )
      end
      local nodes_before_dispose = {}
      for index, node in ipairs(state.factory.order) do
        nodes_before_dispose[index] = node
      end
      assert.is_true(#nodes_before_dispose > 0, state.name .. " 应创建了节点")
      assert.is_true(state.factory:dispose())
      for _, node in ipairs(nodes_before_dispose) do
        assert.is_true(node.disposed, node.name .. " dispose 后应释放")
        assert.is_false(node:is_effectively_visible(), node.name .. " dispose 后不应可见")
      end
    end
  end)

  it("所有面板节点均由 UiFactory 注入，client.arena_panels 不引用 spoke", function()
    local dir = io.popen('dir /b "client\\arena_panels\\*.lua"')
    assert.is_not_nil(dir)
    for filename in dir:lines() do
      local path = "client/arena_panels/" .. filename
      local src = read_text(path)
      if src:find("spoke", 1, true) then
        error(path .. ": 禁止引用 spoke")
      end
    end
    dir:close()
    assert.is_true(file_exists("client/arena_panels/api.lua"))
  end)
end)
