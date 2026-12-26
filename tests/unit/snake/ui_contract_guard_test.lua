-- 全态 UI 几何与 Token 守卫：多画幅、满业务数据界面态、父子容器世界坐标、引擎左下原点换算与 dispose 零残留。
--
-- 可证伪原则：
--   1. 每档画幅都必须产出真实可见且注满业务数据的界面态，可见节点数必须 > 0。
--   2. 几何断言一律使用世界矩形（world_rect），不使用容器内局部坐标，避免父子嵌套下坐标被重复累加。
--   3. 断言语义结果（可见性、边界、重叠、触控、字阶、资源登记），不锁死具体节点名清单与创建顺序。
local UiKit = require("client.arena_panels.api")
local Protocol = require("common.arena_messages.api").Protocol
local Spoke = require("common.packages.spoke.api")
local FakeUiFactory = require("tests.support.fake_ui_factory")
local LuaLiteral = require("tools.lua_literal")

local VIEWPORTS = {
  { 1920, 1440 },
  { 1920, 1199 },
  { 1920, 1080 },
  { 1280, 720 },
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

-- 独立字面量清单：GM 五个 Tab 的 ID 契约来自 ADR-0004，不从被测面板读取 GmConfig 自证。
local GM_TAB_IDS = { "attr", "body", "skill", "immortal", "quick" }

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

-- 源码里的非法短字符串转义不吞成原文，交由后续 token 断言显式失败。
local decode_short_string = LuaLiteral.decode_short_string

---轻量 Lua 词法 token 化：剔除注释，字符串字面量解码后与代码 token 分离，避免裸文本 grep 误报/漏报。
---@param src string
---@return table[]
local function lex_lua_tokens(src)
  local tokens = {}
  local i = 1
  local n = #src
  while i <= n do
    local ch = src:sub(i, i)
    if ch:match("%s") then
      i = i + 1
    elseif ch == "-" and src:sub(i + 1, i + 1) == "-" then
      local eq = src:sub(i):match("^%-%-%[(=*)%[")
      if eq ~= nil then
        local close = "]" .. eq .. "]"
        local _, e = src:find(close, i + 4 + #eq, true)
        i = e and (e + 1) or (n + 1)
      else
        local nl = src:find("\n", i, true)
        i = nl or (n + 1)
      end
    elseif ch == '"' or ch == "'" then
      local j = i + 1
      while j <= n do
        local current = src:sub(j, j)
        if current == "\\" then
          j = j + 2
        elseif current == ch then
          break
        else
          j = j + 1
        end
      end
      local raw = src:sub(i + 1, j - 1)
      tokens[#tokens + 1] = { kind = "string", value = decode_short_string(raw) }
      i = j + 1
    elseif ch == "[" then
      local eq = src:sub(i):match("^%[(=*)%[")
      if eq ~= nil then
        local close = "]" .. eq .. "]"
        local s, e = src:find(close, i + 2 + #eq, true)
        local body = s and src:sub(i + 2 + #eq, s - 1) or src:sub(i + 2 + #eq)
        if body:sub(1, 1) == "\n" then
          body = body:sub(2)
        end
        tokens[#tokens + 1] = { kind = "string", value = body }
        i = e and (e + 1) or (n + 1)
      else
        tokens[#tokens + 1] = { kind = "symbol", value = "[" }
        i = i + 1
      end
    elseif ch:match("[%a_]") then
      local word = src:sub(i):match("^[%a_][%w_]*")
      tokens[#tokens + 1] = { kind = "name", value = word }
      i = i + #word
    else
      local pair = src:sub(i, i + 1)
      if pair == ".." then
        if src:sub(i, i + 2) == "..." then
          tokens[#tokens + 1] = { kind = "symbol", value = "..." }
          i = i + 3
        else
          tokens[#tokens + 1] = { kind = "symbol", value = ".." }
          i = i + 2
        end
      else
        tokens[#tokens + 1] = { kind = "symbol", value = ch }
        i = i + 1
      end
    end
  end
  return tokens
end

---读取连续的静态字符串拼接（如 "official" .. "://..."），返回拼接结果与下一个 token 下标。
---@param tokens table[]
---@param start_index integer
---@return string
---@return integer
local function read_static_string_chain(tokens, start_index)
  local parts = { tokens[start_index].value }
  local next_index = start_index + 1
  while tokens[next_index] ~= nil
    and tokens[next_index].kind == "symbol"
    and tokens[next_index].value == ".."
    and tokens[next_index + 1] ~= nil
    and tokens[next_index + 1].kind == "string" do
    parts[#parts + 1] = tokens[next_index + 1].value
    next_index = next_index + 2
  end
  return table.concat(parts), next_index
end

local function is_symbol(token, value)
  return token ~= nil and token.kind == "symbol" and token.value == value
end

local function is_name(token, value)
  return token ~= nil and token.kind == "name" and token.value == value
end

---面板静态主题/类名守卫：按 token 结构识别 Color.New 调用、EUIFrame 类与未登记 URI，忽略注释与普通文案。
---@param path string
---@param src string
---@param asset_meta table
---@return string[]
local function find_panel_theme_violations(path, src, asset_meta)
  local tokens = lex_lua_tokens(src)
  local violations = {}
  local i = 1
  while i <= #tokens do
    local token = tokens[i]
    if token.kind == "string" then
      local value, next_index = read_static_string_chain(tokens, i)
      if value == "EUIFrame" then
        violations[#violations + 1] = path .. ": 非法类名 EUIFrame"
      end
      for uri in value:gmatch("official://[%w/%.]+") do
        uri = uri:gsub("%.+$", "")
        if asset_meta[uri] == nil then
          violations[#violations + 1] = path .. ": 未核验资产 " .. uri
        end
      end
      i = next_index
    else
      if is_name(token, "Color") then
        local dot_new = is_symbol(tokens[i + 1], ".") and is_name(tokens[i + 2], "New")
        local index_new = is_symbol(tokens[i + 1], "[")
          and tokens[i + 2] ~= nil
          and tokens[i + 2].kind == "string"
          and tokens[i + 2].value == "New"
          and is_symbol(tokens[i + 3], "]")
        if dot_new or index_new then
          violations[#violations + 1] = path .. ": 裸 Color.New"
        end
      elseif is_name(token, "EUIFrame") then
        violations[#violations + 1] = path .. ": 非法类名 EUIFrame"
      end
      i = i + 1
    end
  end
  return violations
end

local SPOKE_PUBLIC_FACADE = "common.packages.spoke.api"

---@param path string
---@param src string
---@return string[]
local function find_spoke_reference_violations(path, src)
  local tokens = lex_lua_tokens(src)
  local violations = {}
  for i, token in ipairs(tokens) do
    if is_name(token, "require") then
      local prev = tokens[i - 1]
      local is_field = is_symbol(prev, ".") or is_symbol(prev, ":")
      if not is_field then
        local arg_index = i + 1
        if is_symbol(tokens[arg_index], "(") then
          arg_index = arg_index + 1
        end
        local arg = tokens[arg_index]
        if arg ~= nil and arg.kind == "string" then
          local module_name = read_static_string_chain(tokens, arg_index)
          if module_name:find("spoke", 1, true) and module_name ~= SPOKE_PUBLIC_FACADE then
            violations[#violations + 1] = path .. ": 仅允许经 " .. SPOKE_PUBLIC_FACADE .. " 导入 spoke，禁止引用 " .. module_name
          end
        end
      end
    end
  end
  return violations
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

---可见文本、按钮与价格图标之间不得互相遮挡；底板与遮罩允许与内容重叠。
---@param visible_nodes table[]
---@return string[]
local function inspect_overlaps(visible_nodes)
  local violations = {}
  local interactive = {}
  for _, entry in ipairs(visible_nodes) do
    local kind = entry.node.kind
    if kind == "EUITextLabel" or kind == "EUIButton" or entry.node.name:match("_price_icon$") then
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
          max_level = 99,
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
      panel:set_mode(true, false)
    end,
  }

  return states
end

local function project_full_state(state, sw, sh)
  local panel = state.panel
  panel:Init()
  local tree
  if panel.attach_spoke ~= nil then
    tree = Spoke.SpokeTree.spawn_manual(Spoke.LambdaEpoch.new(function(builder)
      panel:attach_spoke(builder)
    end))
  end
  panel:Relayout(sw, sh)
  state.fill(panel)
  if tree ~= nil then
    tree:flush()
    assert.is_nil(tree.fault)
    tree:dispose()
  end
end

describe("全态 UI 几何与 Token 守卫", function()
  it("HUD、选色、榜单和 DevGM 使用 Memo 投影，宿主冲刷只有统一出口", function()
    for _, path in ipairs({ PANEL_FILES[1], PANEL_FILES[2], PANEL_FILES[3], PANEL_FILES[5] }) do
      local source = read_text(path)
      assert.is_truthy(source:find("Spoke.Memo.new", 1, true), path)
      assert.is_truthy(source:find("PanelRuntime.effect", 1, true), path)
    end
    local source = read_text("client/gate/bootstrap.lua")
    assert.is_falsy(source:find("reconcile_current_mode", 1, true))
    local _, flushes = source:gsub("tree:flush%(%s*%)", "")
    local _, exits = source:gsub("flush_ui%(session%)", "")
    assert.are.equal(1, flushes)
    assert.are.equal(2, exits)
  end)

  it("面板层零裸 Color.New、零未核验资源 URI、零 EUIFrame", function()
    local violations = {}
    for _, path in ipairs(PANEL_FILES) do
      local src = read_text(path)
      for _, message in ipairs(find_panel_theme_violations(path, src, UiKit.Tokens.ASSET_META)) do
        violations[#violations + 1] = message
      end
    end
    assert.are.same({}, violations, table.concat(violations, "\n"))
  end)

  it("UI 静态契约负例自测：拦截变形调用、拼接/转义资源与隐藏引用且不误报注释字符串", function()
    local asset_meta = UiKit.Tokens.ASSET_META
    local color_bad = table.concat({
      "local a = Color . New(1, 2, 3, 4)",
      'local b = Color["New"](1, 2, 3, 4)',
      "local c = _G.Color.New(1, 2, 3, 4)",
    }, "\n")
    local color_hits = 0
    for _, message in ipairs(find_panel_theme_violations("fixture_color.lua", color_bad, asset_meta)) do
      if message:find("Color.New", 1, true) then
        color_hits = color_hits + 1
      end
    end
    assert.are.equal(3, color_hits, "三种 Color.New 调用结构均应被拦截")

    local frame_bad = [=[
local a = World:CreateUnit("EUI" .. "Frame", {})
local b = "\x45UIFrame"
]=]
    local frame_hits = 0
    for _, message in ipairs(find_panel_theme_violations("fixture_frame.lua", frame_bad, asset_meta)) do
      if message:find("EUIFrame", 1, true) then
        frame_hits = frame_hits + 1
      end
    end
    assert.are.equal(2, frame_hits, "拼接与转义构造的 EUIFrame 均应被拦截")

    local uri_bad = [=[
local a = node:set_image("official\x3a//image/99999")
local b = "official" .. "://image/99998"
]=]
    local uri_violations = find_panel_theme_violations("fixture_uri.lua", uri_bad, asset_meta)
    local uri_text = table.concat(uri_violations, "\n")
    assert.is_truthy(uri_text:find("99999", 1, true), uri_text)
    assert.is_truthy(uri_text:find("99998", 1, true), uri_text)

    local spoke_facade = [=[
local S = require("common.packages.spoke.api")
local Escaped = require("common.packages.s\x70oke.api")
local Concatenated = require("common.packages." .. "spoke.api")
]=]
    assert.are.same({}, find_spoke_reference_violations("fixture_spoke_facade.lua", spoke_facade))
    for _, deep in ipairs({
      'local S = require("common.packages.spoke.runtime.epoch")',
      [=[local S = require("common.packages.s\x70oke.reactive.state")]=],
      [=[local S = require("common.packages." .. "spoke.reactive.memo")]=],
      'local S = require("common.packages.spoke_eggy.api")',
    }) do
      local violations = find_spoke_reference_violations("fixture_spoke_deep.lua", deep)
      assert.are.equal(1, #violations, deep)
      assert.is_truthy(violations[1]:find("禁止引用", 1, true), violations[1])
    end

    local clean = table.concat({
      "-- Color . New() EUIFrame require('common.packages.spoke.api') official://image/99999",
      "--[[ 注释里的 Color.New、EUIFrame 与 spoke 字样都不是调用 ]]",
      'local note = "Color.New 与 EUIFrame 字样与 spoke 文本"',
      'local page_note = "EUIFrame 只是说明文案"',
      "local texture_token = Tokens.ASSET.ROUND_RECT",
      "node:set_image(texture_token)",
      'local label_handle = factory:create_label("score_value", { text = note })',
      "return page_note, label_handle",
    }, "\n")
    assert.are.same({}, find_panel_theme_violations("clean.lua", clean, asset_meta))
    assert.are.same({}, find_spoke_reference_violations("clean.lua", clean))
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
    local control_source = read_text("client/gate/bootstrap.lua")
    assert.is_nil(control_source:find("set_font_size(20)", 1, true), "技能键不得硬编码 20px 字号")
  end)

  it("八档画幅下每个满数据界面态都产出可见节点且零越界零重叠", function()
    for _, viewport in ipairs(VIEWPORTS) do
      local sw, sh = viewport[1], viewport[2]
      for _, state in ipairs(build_full_states()) do
        project_full_state(state, sw, sh)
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

  it("复活内容在实测 1280×720 和 4:3 相机画面内避开原生购物车", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.RevivePanel.new(factory)
    panel:Init()
    panel:Update(full_revive_snapshot())
    for _, shot in ipairs({
      { w = 1280, h = 720, root_h = 1080, cart = { x = 32, y = 214, w = 58, h = 60 } },
      { w = 1345, h = 1009, root_h = 1441, cart = { x = 32, y = 224, w = 64, h = 64 } },
    }) do
      local root_w = 1920
      assert.is_true(panel:Relayout(root_w, shot.root_h))
      local violations, nodes = inspect_visible(factory.order, root_w, shot.root_h)
      assert_no_violations(violations, "复活等待")
      assert_no_violations(inspect_overlaps(nodes), "复活等待")
      local bg = factory.nodes.revive_modal_bg
      local content_count = 0
      for _, entry in ipairs(nodes) do
        if entry.node.parent == bg then content_count = content_count + 1 end
        if entry.node ~= bg and entry.node ~= factory.nodes.revive_modal_mask and entry.node ~= factory.nodes.revive_root then
          local rect = entry.rect
          local pixels = {
            x = rect.x * shot.w / root_w, y = rect.y * shot.h / shot.root_h,
            w = rect.w * shot.w / root_w, h = rect.h * shot.h / shot.root_h,
          }
          assert.is_false(overlaps(pixels, shot.cart), entry.node.name .. " 被购物车遮挡")
        end
      end
      assert.are.equal(6, content_count, "倒计时、商城标题和商品卡、两张复活卡、反馈")
    end
    panel:dispose()
  end)

  it("复活等待跨八档画幅原地重排，七组图标与完整金额均在安全区内", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.RevivePanel.new(factory)
    panel:Init()
    local created = factory.create_count
    local source = full_revive_snapshot()
    source.local_player.shop.SNAKE_BODY.price_gold_beans = 1000000000 -- 协议允许的最大报价
    panel:Update(source)
    for _, viewport in ipairs(VIEWPORTS) do
      local sw, sh = viewport[1], viewport[2]
      local frame = UiKit.Layout.new_frame()
      assert.is_true(UiKit.Layout.compute_into(sw, sh, frame))
      panel:Relayout(sw, sh)
      assert.are.equal(created, factory.create_count)
      local nodes = factory.nodes
      local countdown = nodes.revive_countdown_card:world_rect()
      local title = nodes.revive_shop_title:world_rect()
      assert.is_true(countdown.y >= frame.modal_top and countdown.y + countdown.h < title.y)
      assert.are.equal("1000000000", nodes.revive_shop_SNAKE_BODY_price.Text)
      local count = 0
      for _, icon in ipairs(factory.order) do
        local name = icon.name:match("^(revive_.*_price)_icon$")
        if name then
          count = count + 1
          local price = assert(nodes[name])
          local tag = name .. " " .. sw .. "x" .. sh
          assert.is_true(icon:is_effectively_visible() and price:is_effectively_visible(), tag)
          local image, amount = icon:world_rect(), price:world_rect()
          assert.are.equal(image.w, image.h, tag)
          assert.are.equal(0, image.w % UiKit.Tokens.GRID, tag)
          assert.is_true(image.w >= price.FontSize, tag)
          assert.are.equal(image.y + image.h / 2, amount.y + amount.h / 2, tag)
          assert.is_true(image.x + image.w < amount.x, tag)
          assert.matches("^%d+$", price.Text, tag)
          assert.is_true(amount.w >= #price.Text * price.FontSize and amount.h >= price.FontSize, tag .. " 金额可能截断")
          local card = icon.parent:world_rect()
          for _, rect in ipairs({ image, amount }) do
            assert.is_true(rect.x >= card.x and rect.x + rect.w <= card.x + card.w
              and rect.y >= card.y and rect.y + rect.h <= card.y + card.h, tag)
            assert.is_true(rect.x >= frame.margin and rect.x + rect.w <= sw - frame.margin
              and rect.y >= frame.modal_top and rect.y + rect.h <= sh - frame.bottom_margin, tag)
          end
        end
      end
      assert.are.equal(7, count)
    end
  end)

  it("八档画幅下四榜选择零越界零重叠且保持节点句柄", function()
    for _, viewport in ipairs(VIEWPORTS) do
      local sw, sh = viewport[1], viewport[2]
      local factory = FakeUiFactory.new()
      local panel = UiKit.LeaderboardPanel.new(factory):Init()
      panel:Relayout(sw, sh)
      panel:apply_message(full_leaderboard_message(Protocol.LEADERBOARD_BOARDS.KILLS, 1))
      panel:apply_message(full_leaderboard_message(Protocol.LEADERBOARD_BOARDS.REVIVES, 1))
      local count = factory.create_count
      local handles = {}
      for index, node in ipairs(factory.order) do handles[index] = node end
      for _, board in ipairs({ "kills", "revives", "contribution", "coins" }) do
        assert.is_true(factory.nodes["leaderboard_tab_" .. board]:simulate_click())
        local violations, visible = inspect_visible(factory.order, sw, sh)
        assert.is_true(#visible > 0)
        assert_no_violations(violations, board)
        assert_no_violations(inspect_overlaps(visible), board)
        assert.are.equal(board == "kills", factory.nodes.leaderboard_kills_row_1_value.Visible)
        assert.are.equal(board == "revives", factory.nodes.leaderboard_revives_row_1_value.Visible)
        assert.are.equal(board == "contribution", factory.nodes.leaderboard_platform_contribution_card.Visible)
        assert.are.equal(board == "coins", factory.nodes.leaderboard_platform_coins_card.Visible)
        assert.are.equal(count, factory.create_count)
        for index, node in ipairs(handles) do assert.are.equal(node, factory.order[index]) end
      end
      panel:dispose()
      factory:dispose()
      for _, node in ipairs(handles) do assert.is_true(node.disposed) end
      assert.are.equal(0, #factory.order)
    end
  end)

  it("八档画幅下 GM 五个 Tab 展开态零重叠零越界且同一时刻只有一个 Tab 可见", function()
    for _, viewport in ipairs(VIEWPORTS) do
      local sw, sh = viewport[1], viewport[2]
      local factory = FakeUiFactory.new()
      local gm = UiKit.GmPanel.new(factory)
      gm:Init()
      gm:Relayout(sw, sh)
      gm:Update(full_hud_snapshot())
      gm:set_mode(true, false)
      factory.nodes.gm_toggle:simulate_click()
      for _, tab_id in ipairs(GM_TAB_IDS) do
        factory.nodes["gm_tab_" .. tab_id]:simulate_click()
        local violations, visible_nodes = inspect_visible(factory.order, sw, sh)
        assert.is_true(
          #visible_nodes > 0,
          "GM " .. tab_id .. " " .. sw .. "x" .. sh .. " 没有任何可见节点"
        )
        assert_no_violations(violations, "GM " .. tab_id .. " " .. sw .. "x" .. sh)
        assert_no_violations(
          inspect_overlaps(visible_nodes),
          "GM " .. tab_id .. " 重叠 " .. sw .. "x" .. sh
        )
        local active_pages = 0
        for _, other_id in ipairs(GM_TAB_IDS) do
          local page = factory.nodes["gm_page_" .. other_id]
          if page ~= nil and page:is_effectively_visible() then
            active_pages = active_pages + 1
          end
        end
        assert.are.equal(
          1,
          active_pages,
          "GM " .. tab_id .. " " .. sw .. "x" .. sh .. " 同时可见多个 Tab 页"
        )
      end
    end
  end)

  it("布局计算覆盖七档视口，各热区零越界且互不重叠", function()
    local frame = UiKit.Layout.new_frame()
    local expected_key_geometry = {
      ["1920x1080"] = {
        scale = 1,
        modal_top = 204,
        hud_card = { x = 48, y = 204, w = 264, h = 196 },
        joystick = { x = 48, y = 896, w = 160, h = 160 },
      },
      ["2402x1080"] = {
        scale = 1,
        modal_top = 204,
        hud_card = { x = 108, y = 204, w = 264, h = 196 },
        joystick = { x = 108, y = 884, w = 160, h = 160 },
      },
      ["720x1280"] = {
        scale = 0.55,
        modal_top = 236,
        hud_card = { x = 20, y = 236, w = 144, h = 112 },
        joystick = { x = 20, y = 1148, w = 120, h = 120 },
      },
    }
    for _, viewport in ipairs(VIEWPORTS) do
      assert.is_true(UiKit.Layout.compute_into(viewport[1], viewport[2], frame))
      local expected = expected_key_geometry[viewport[1] .. "x" .. viewport[2]]
      if expected ~= nil then
        assert.are.equal(expected.scale, frame.scale)
        assert.are.equal(expected.modal_top, frame.modal_top)
        assert.are.same(expected.hud_card, {
          x = frame.hud_card.x, y = frame.hud_card.y, w = frame.hud_card.w, h = frame.hud_card.h,
        })
        assert.are.same(expected.joystick, {
          x = frame.joystick.x, y = frame.joystick.y, w = frame.joystick.w, h = frame.joystick.h,
        })
      end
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
      project_full_state(state, sw, sh)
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

  it("所有面板节点均由 UiFactory 注入，client.arena_panels 仅可经 Spoke 公开门面导入", function()
    local dir = io.popen('dir /b "client\\arena_panels\\*.lua"')
    assert.is_not_nil(dir)
    for filename in dir:lines() do
      local path = "client/arena_panels/" .. filename
      local violations = find_spoke_reference_violations(path, read_text(path))
      if #violations > 0 then
        error(table.concat(violations, "\n"))
      end
    end
    dir:close()
    assert.is_true(file_exists("client/arena_panels/api.lua"))
  end)
end)
