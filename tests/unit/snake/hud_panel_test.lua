local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local UiKit = require("client.arena_panels.api")
local ArenaViewApi = require("client.arena_view.api")
local Layout = UiKit.Layout
local Tokens = UiKit.Tokens
local FakeUiFactory = require("tests.support.fake_ui_factory")
local Spoke = require("common.packages.spoke.api")

local MIN_FONT_SIZE = 12
local TICK_S = 1 / Kernel.Config.TICK_RATE

local function make_snake(opts)
  opts = opts or {}
  return {
    entity_id = opts.entity_id or 7,
    kind = "player",
    account_id = "acc-1",
    color_index = 3,
    x_m = 0,
    y_m = 0,
    heading_rad = 0,
    score = opts.score or 10,
    segments = opts.segments or {},
    attributes = opts.attributes or { speed_tier = 0, size_tier = 0, magnet_tier = 0 },
    buffs = opts.buffs or {
      speed_boots_ticks = 0,
      giantize_ticks = 0,
      vacuum_ticks = 0,
      golden_bell_ticks = 0,
      protection_ticks = 0,
      mud_slowed = false,
    },
    held_skill = opts.held_skill,
    leaving = false,
  }
end

local function make_view(snake)
  return {
    local_entity_id = snake and snake.entity_id or 7,
    snakes = snake and { snake } or {},
  }
end

local function snapshot_message(seq, tick, snake)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.SNAPSHOT, seq, {
    tick = tick,
    snakes = { snake },
    pickups = {},
    placed = {},
    projectiles = {},
    effects = {},
    revive_waiting = {},
    local_player = {
      entity_id = 7,
      account_id = "acc-1",
      gold_beans = 0,
      paradise_coins = 0,
      lifetime_revive_count = 0,
      session_revive_count = 0,
      upgrades = {
        SNAKE_BODY = 0,
        SPEED = 0,
        SIZE = 0,
        MAGNET = 0,
        REVIVE_TIME_CARD = 0,
      },
    },
  })
end

local function node(factory, name)
  local found = factory.nodes[name]
  assert.is_not_nil(found, "缺少节点: " .. name)
  return found
end

local function assert_hidden(factory, names)
  for i = 1, #names do
    local name = names[i]
    assert.is_false(node(factory, name):is_effectively_visible(), name .. " 应不可见")
  end
end

local function assert_visible(factory, name)
  assert.is_true(node(factory, name):is_effectively_visible(), name .. " 应可见")
end

local function assert_visible_in_viewport(factory, sw, sh)
  local visible_count = 0
  for _, item in ipairs(factory.order) do
    if item:is_effectively_visible() then
      visible_count = visible_count + 1
      local rect = item:world_rect()
      assert.is_true(rect.w > 0 and rect.h > 0, item.name .. " 可见尺寸应为正")
      assert.is_true(rect.x >= 0, item.name .. " 左边界越出视口")
      assert.is_true(rect.y >= 0, item.name .. " 上边界越出视口")
      assert.is_true(rect.x + rect.w <= sw, item.name .. " 右边界越出视口")
      assert.is_true(rect.y + rect.h <= sh, item.name .. " 下边界越出视口")
      if item.parent ~= nil then
        local parent_rect = item.parent:world_rect()
        assert.is_true(rect.x >= parent_rect.x, item.name .. " 左边界越出父容器")
        assert.is_true(rect.y >= parent_rect.y, item.name .. " 上边界越出父容器")
        assert.is_true(
          rect.x + rect.w <= parent_rect.x + parent_rect.w,
          item.name .. " 右边界越出父容器"
        )
        assert.is_true(
          rect.y + rect.h <= parent_rect.y + parent_rect.h,
          item.name .. " 下边界越出父容器"
        )
      end
    end
  end
  assert.is_true(visible_count > 0, "视口内应存在可见节点")
end

local function assert_fonts_controlled(factory, sw, sh)
  local frame = Layout.new_frame()
  assert.is_true(Layout.compute_into(sw, sh, frame))
  local expected_scales = {
    ["1920x1080"] = 1,
    ["1920x886"] = 886 / 1080,
    ["1280x720"] = 2 / 3,
    ["720x1280"] = 0.55,
  }
  assert.are.equal(expected_scales[sw .. "x" .. sh], frame.scale, "布局缩放系数偏离固定规格")
  local expected_fonts = ({
    ["1920x1080"] = { caption = 16, value = 20 },
    ["1920x886"] = { caption = 13, value = 16 },
    ["1280x720"] = { caption = 12, value = 13 },
    ["720x1280"] = { caption = 12, value = 12 },
  })[sw .. "x" .. sh]
  assert.is_not_nil(expected_fonts)
  local expected_caption = expected_fonts.caption
  local expected_value = expected_fonts.value
  for _, item in ipairs(factory.order) do
    if item:is_effectively_visible() and item.kind == "EUITextLabel" then
      local expected = item.name:match("_value$") and expected_value or expected_caption
      assert.are.equal(expected, item.FontSize, item.name .. " 字号应受控")
      assert.is_true(item.FontSize >= MIN_FONT_SIZE, item.name .. " 字号不得低于最小值")
      assert.is_true(item.FontSize <= Tokens.FONT_SIZE.BODY, item.name .. " 字号不得超出受控字阶")
    end
  end
end

local function assert_same_row_no_overlap(factory)
  local stat_ids = { "score", "segments", "speed", "size", "magnet" }
  for i = 1, #stat_ids do
    local id = stat_ids[i]
    local caption = node(factory, "stat_" .. id .. "_caption"):world_rect()
    local value = node(factory, "stat_" .. id .. "_value"):world_rect()
    assert.are.equal(caption.y, value.y, "stat " .. id .. " 同行应对齐")
    assert.is_true(
      caption.x + caption.w <= value.x,
      "stat " .. id .. " caption 与 value 不得重叠"
    )
  end
  local status_ids = {
    "speed_boots",
    "giantize",
    "vacuum",
    "golden_bell",
    "mud_swamp",
    "protection",
  }
  for i = 1, #status_ids do
    local id = status_ids[i]
    local icon = node(factory, "status_" .. id .. "_icon"):world_rect()
    local name = node(factory, "status_" .. id .. "_name"):world_rect()
    local time = node(factory, "status_" .. id .. "_time"):world_rect()
    assert.is_true(icon.x + icon.w <= name.x, "status " .. id .. " 图标与名称不得重叠")
    assert.is_true(name.x + name.w <= time.x, "status " .. id .. " 名称与时间不得重叠")
  end
  local skill_caption = node(factory, "skill_caption"):world_rect()
  local skill_slot = node(factory, "skill_slot_bg"):world_rect()
  local skill_icon = node(factory, "skill_icon"):world_rect()
  local skill_name = node(factory, "skill_name"):world_rect()
  assert.is_true(
    skill_caption.y + skill_caption.h <= skill_slot.y,
    "skill_caption 不得与技能底槽重叠"
  )
  assert.is_true(
    skill_slot.y + skill_slot.h <= skill_name.y,
    "技能底槽不得与 skill_name 重叠"
  )
  assert.is_true(skill_icon.x >= skill_slot.x and skill_icon.y >= skill_slot.y, "skill_icon 应位于底槽内")
  assert.is_true(
    skill_icon.x + skill_icon.w <= skill_slot.x + skill_slot.w
      and skill_icon.y + skill_icon.h <= skill_slot.y + skill_slot.h,
    "skill_icon 应位于底槽内"
  )
end

local function assert_rows_stacked(factory, container_name, row_names)
  local container = node(factory, container_name):world_rect()
  local prev_bottom = container.y
  for i = 1, #row_names do
    local rect = node(factory, row_names[i]):world_rect()
    assert.is_true(rect.y >= prev_bottom, row_names[i] .. " 行间不得重叠")
    assert.is_true(rect.y + rect.h <= container.y + container.h, row_names[i] .. " 应在容器内")
    prev_bottom = rect.y + rect.h
  end
end

local function mount_panel(panel)
  return Spoke.SpokeTree.spawn_manual(Spoke.LambdaEpoch.new(function(builder)
    panel:attach_spoke(builder)
  end))
end

describe("client.arena_panels HUD 面板", function()
  it("HUD 重入同一隐藏版本的 ABA 必须立即写回底板和积分", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.HudPanel.new(factory):Init()
    panel:Update(make_view(make_snake({ score = 1 })))
    local card, score = node(factory, "hud_card_bg"), node(factory, "stat_score_value")
    local setter = card.set_visible
    local shown, hidden
    function card:set_visible(visible)
      if not visible and shown == nil then
        panel:set_visible(true)
        shown = { card.Visible, score.Visible }
        panel:set_visible(false)
        hidden = { card.Visible, score.Visible }
      end
      return setter(self, visible)
    end
    panel:set_visible(false)
    assert.are.same({ true, true }, shown)
    assert.are.same({ false, false }, hidden)
    assert.is_false(card.Visible)
    assert.is_false(score.Visible)
    panel:dispose()
  end)

  it("HUD setter 提交旧值后重入同值缓存仍须真实写回", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.HudPanel.new(factory):Init()
    local source = make_view(make_snake({ score = 1 }))
    panel:Update(source)
    local score = node(factory, "stat_score_value")
    local setter = score.set_text
    local nested
    function score:set_text(text)
      setter(self, text)
      if text == "2" then
        source.snakes[1].score = 1
        panel:Update(source)
        nested = score.Text
      end
    end
    source.snakes[1].score = 2
    panel:Update(source)
    assert.are.equal("1", nested)
    assert.are.equal("1", score.Text)
    panel:dispose()
  end)

  for _, case in ipairs({
    { "HUD", UiKit.HudPanel, "hud_card_bg", 144, 112 },
    { "选色", UiKit.ColorPanel, "color_modal_mask", 720, 1280 },
  }) do
    it(case[1] .. " 布局端口抛错后仍能同步补写首次拒绝的尺寸", function()
      local function exercise(throw_once)
        local factory = FakeUiFactory.new()
        local panel = case[2].new(factory):Init()
        assert.is_true(panel:Relayout(1280, 720))
        if throw_once then
          local setter = factory.set_layout_size
          function factory:set_layout_size()
            self.set_layout_size = setter
            error("layout_fail")
          end
          local ok, result = pcall(panel.Relayout, panel, 1920, 1080)
          if ok then assert.is_false(result) end
        end
        local root = node(factory, case[3])
        local attempts, setter = 0, root.set_size
        function root:set_size(width, height)
          attempts = attempts + 1
          if attempts == 1 then return false end
          return setter(self, width, height)
        end
        assert.is_true(panel:Relayout(720, 1280))
        assert.are.equal(2, attempts)
        assert.are.same({ width = case[4], height = case[5] }, root.Size)
        panel:dispose()
      end
      exercise(false)
      exercise(true)
    end)
  end

  it("HUD 底板 setter 重入同面板显隐后立即收敛", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.HudPanel.new(factory):Init()
    local tree = mount_panel(panel)
    panel:Update(make_view(make_snake({ score = 1 })))
    tree:flush()
    local card = node(factory, "hud_card_bg")
    local score = node(factory, "stat_score_value")
    local setter = card.set_visible
    local calls = 0
    function card:set_visible(visible)
      if not visible and calls == 0 then
        calls = calls + 1
        panel:set_visible(true)
      end
      setter(self, visible)
    end
    panel:set_visible(false)
    tree:flush()
    assert.are.equal(1, calls)
    assert.is_true(card.Visible)
    assert.is_true(score.Visible)
    panel:set_visible(false)
    tree:flush()
    assert.is_false(card.Visible)
    assert.is_false(score.Visible)
    panel:dispose()
    tree:dispose()
  end)

  it("原生 HUD 构造链同步写入几何与积分，释放后停止投影", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.HudPanel.new(factory):Init()
    local card = node(factory, "hud_card_bg")
    local score = node(factory, "stat_score_value")
    assert.is_true(panel:Relayout(1280, 720))
    assert.are.equal(176, card.Size.width)
    panel:Update(make_view(make_snake({ score = 73 })))
    assert.are.equal("73", score.Text)
    assert.is_true(card.Visible)
    panel:dispose()
    panel:dispose()
    local layout_writes, text_writes, visibility_writes = card.set_size_calls, score.set_text_calls, card.set_visible_calls
    panel:Relayout(720, 1280)
    panel:Update(make_view(make_snake({ score = 74 })))
    panel:set_visible(false)
    assert.are.equal(layout_writes, card.set_size_calls)
    assert.are.equal(text_writes, score.set_text_calls)
    assert.are.equal(visibility_writes, card.set_visible_calls)
  end)

  it("Init 经注入工厂创建并缓存全部节点句柄，重复 Init 不重复创建", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.HudPanel.new(factory)
    panel:Init()
    local first_count = factory.create_count
    assert.are.equal(35, first_count, "HUD 应创建 3 张底板、5 行主卡、技能卡与 6 行状态卡节点")
    for _, item in ipairs(factory.order) do
      assert.are.equal(false, item.Visible, item.name .. " 初始应隐藏")
    end
    local expected_names = {
      "hud_card_bg",
      "hud_status_bg",
      "hud_skill_bg",
      "stat_score_caption",
      "stat_score_value",
      "stat_segments_caption",
      "stat_segments_value",
      "stat_speed_caption",
      "stat_speed_value",
      "stat_size_caption",
      "stat_size_value",
      "stat_magnet_caption",
      "stat_magnet_value",
      "skill_caption",
      "skill_slot_bg",
      "skill_icon",
      "skill_name",
    }
    for i = 1, #expected_names do
      assert.is_not_nil(factory.nodes[expected_names[i]], "应创建节点: " .. expected_names[i])
    end
    assert.is_nil(factory.nodes.stat_attr_caption, "旧合并行 stat_attr_caption 应已删除")
    assert.is_nil(factory.nodes.stat_attr_value, "旧合并行 stat_attr_value 应已删除")

    panel:Init()
    assert.are.equal(first_count, factory.create_count)
    assert.are.equal(first_count, #factory.order)
    assert.has_error(function()
      UiKit.HudPanel.new(nil)
    end)
  end)

  it("Update 逐行写入 5 行主卡、三项档位文本、技能卡与状态卡可见性", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.HudPanel.new(factory)
    panel:Init()
    local tree = mount_panel(panel)
    local initial_count = factory.create_count
    local score_value = factory.nodes.stat_score_value
    local skill_icon = factory.nodes.skill_icon
    local speed_boots_time = factory.nodes.status_speed_boots_time

    panel:Update(make_view(make_snake({
      score = 37,
      segments = {
        { x_m = -1, y_m = 0 },
        { x_m = -2, y_m = 0 },
        { x_m = -3, y_m = 0 },
      },
      attributes = { speed_tier = 7, size_tier = 12, magnet_tier = 3 },
      held_skill = "GoldenBell",
      buffs = {
        speed_boots_ticks = 299,
        giantize_ticks = 150,
        vacuum_ticks = 60,
        golden_bell_ticks = 30,
        protection_ticks = 90,
        mud_slowed = true,
      },
    })))
    tree:flush()

    assert_visible(factory, "hud_card_bg")
    local stat_expectations = {
      { id = "score", caption = "积分", value = "37" },
      { id = "segments", caption = "蛇身节", value = "3" },
      { id = "speed", caption = "速度", value = "7" },
      { id = "size", caption = "体型", value = "12" },
      { id = "magnet", caption = "吸收", value = "3" },
    }
    for i = 1, #stat_expectations do
      local row = stat_expectations[i]
      local caption = node(factory, "stat_" .. row.id .. "_caption")
      local value = node(factory, "stat_" .. row.id .. "_value")
      assert.are.equal(row.caption, caption.Text, "主卡第 " .. i .. " 行 caption 文案")
      assert.are.equal(row.value, value.Text, "主卡第 " .. i .. " 行 value 文本")
      assert_visible(factory, "stat_" .. row.id .. "_caption")
      assert_visible(factory, "stat_" .. row.id .. "_value")
    end

    assert_visible(factory, "hud_skill_bg")
    assert_visible(factory, "skill_caption")
    assert.are.equal("头顶技能", factory.nodes.skill_caption.Text)
    assert_visible(factory, "skill_slot_bg")
    assert.are.equal(Tokens.ASSET.SKILL_SLOT, factory.nodes.skill_slot_bg.Image)
    assert_visible(factory, "skill_icon")
    assert.are.equal("official://image/14095", skill_icon.Image)
    assert_visible(factory, "skill_name")
    assert.are.equal("金钟罩", factory.nodes.skill_name.Text)

    assert_visible(factory, "hud_status_bg")
    assert_visible(factory, "status_speed_boots_icon")
    assert.are.equal("official://image/14050", factory.nodes.status_speed_boots_icon.Image)
    assert_visible(factory, "status_speed_boots_name")
    assert.are.equal("飞毛腿", factory.nodes.status_speed_boots_name.Text)
    assert_visible(factory, "status_speed_boots_time")
    assert.are.equal("10.0s", speed_boots_time.Text)

    assert_visible(factory, "status_giantize_icon")
    assert_visible(factory, "status_giantize_name")
    assert_visible(factory, "status_giantize_time")
    assert.are.equal("5.0s", factory.nodes.status_giantize_time.Text)

    assert_visible(factory, "status_vacuum_time")
    assert.are.equal("2.0s", factory.nodes.status_vacuum_time.Text)
    assert_visible(factory, "status_golden_bell_time")
    assert.are.equal("1.0s", factory.nodes.status_golden_bell_time.Text)

    assert_visible(factory, "status_mud_swamp_icon")
    assert.are.equal("official://image/21675", factory.nodes.status_mud_swamp_icon.Image)
    assert_visible(factory, "status_mud_swamp_name")
    assert.are.equal("泥巴沼泽", factory.nodes.status_mud_swamp_name.Text)
    assert_visible(factory, "status_mud_swamp_time")
    assert.are.equal("生效中", factory.nodes.status_mud_swamp_time.Text)

    assert_hidden(factory, { "status_protection_icon" })
    assert_visible(factory, "status_protection_name")
    assert.are.equal("出生保护", factory.nodes.status_protection_name.Text)
    assert_visible(factory, "status_protection_time")
    assert.are.equal("3.0s", factory.nodes.status_protection_time.Text)

    local view = panel:view()
    assert.are.equal(299, view.buffs.speed_boots.remaining_ticks)
    assert.are.equal(150, view.buffs.giantize.remaining_ticks)
    assert.are.equal(60, view.buffs.vacuum.remaining_ticks)
    assert.are.equal(30, view.buffs.golden_bell.remaining_ticks)
    assert.are.equal(90, view.protection.remaining_ticks)
    assert.are.equal(7, view.attributes.speed_tier)
    assert.are.equal(12, view.attributes.size_tier)
    assert.are.equal(3, view.attributes.magnet_tier)
    assert.are.equal("GoldenBell", view.held_skill)
    assert.is_true(view.buffs.speed_boots.active)
    assert.is_near(299 / Kernel.Config.TICK_RATE, view.buffs.speed_boots.remaining_s, 1e-9)
    assert.is_true(view.debuffs.mud_swamp.active)
    assert.is_nil(view.debuffs.mud_swamp.remaining_ticks)
    assert.is_nil(view.debuffs.mud_swamp.remaining_s)
    assert.has_error(function()
      view.score = 1
    end)
    assert.has_error(function()
      view.buffs.speed_boots.remaining_ticks = 1
    end)
    assert.has_error(function()
      view.protection.active = false
    end)
    assert.has_error(function()
      view.attributes.speed_tier = 1
    end)
    assert.has_error(function()
      view.debuffs.mud_swamp.active = false
    end)

    panel:Update(make_view(make_snake({
      score = 10,
      segments = { { x_m = -1, y_m = 0 } },
      held_skill = "AutoTurret",
    })))
    tree:flush()
    assert_visible(factory, "hud_skill_bg")
    assert_visible(factory, "skill_caption")
    assert_visible(factory, "skill_slot_bg")
    assert_visible(factory, "skill_name")
    assert.are.equal("自动炮台", factory.nodes.skill_name.Text)
    assert_visible(factory, "skill_icon")
    assert.are.equal("official://image/15178", factory.nodes.skill_icon.Image)
    assert.are.equal("1", factory.nodes.stat_segments_value.Text)
    assert.are.equal("0", factory.nodes.stat_speed_value.Text)
    assert.are.equal("0", factory.nodes.stat_size_value.Text)
    assert.are.equal("0", factory.nodes.stat_magnet_value.Text)
    assert_hidden(factory, {
      "hud_status_bg",
      "status_speed_boots_icon",
      "status_speed_boots_name",
      "status_speed_boots_time",
      "status_giantize_icon",
      "status_giantize_name",
      "status_giantize_time",
      "status_vacuum_icon",
      "status_vacuum_name",
      "status_vacuum_time",
      "status_golden_bell_icon",
      "status_golden_bell_name",
      "status_golden_bell_time",
      "status_mud_swamp_icon",
      "status_mud_swamp_name",
      "status_mud_swamp_time",
      "status_protection_icon",
      "status_protection_name",
      "status_protection_time",
    })
    assert_visible(factory, "hud_card_bg")
    assert.are.equal(initial_count, factory.create_count)
    assert.are.equal(score_value, factory.nodes.stat_score_value)

    panel:Update(make_view(nil))
    tree:flush()
    assert.are.equal("0", factory.nodes.stat_score_value.Text)
    assert.are.equal("0", factory.nodes.stat_segments_value.Text)
    assert.are.equal("0", factory.nodes.stat_speed_value.Text)
    assert.are.equal("0", factory.nodes.stat_size_value.Text)
    assert.are.equal("0", factory.nodes.stat_magnet_value.Text)
    assert_visible(factory, "hud_card_bg")
    assert_hidden(factory, {
      "hud_skill_bg",
      "skill_caption",
      "skill_slot_bg",
      "skill_icon",
      "skill_name",
      "hud_status_bg",
      "status_speed_boots_name",
      "status_speed_boots_time",
      "status_protection_name",
      "status_protection_time",
    })
    assert.is_false(panel:view().has_snake)
    assert.is_nil(panel:view().held_skill)
    assert.is_nil(panel:view().held_skill_name)
    assert.is_nil(panel:view().held_skill_icon)
    assert.is_false(panel:view().buffs.speed_boots.active)
    assert.are.equal(0, panel:view().buffs.speed_boots.remaining_ticks)
    assert.are.equal(0, panel:view().buffs.speed_boots.remaining_s)
    assert.is_false(panel:view().debuffs.mud_swamp.active)
    assert.are.equal(initial_count, factory.create_count)

    panel:Update(make_view(make_snake({ score = 8 })))
    tree:flush()
    assert.is_true(panel:view().has_snake)
    assert.is_nil(panel:view().held_skill)
    assert.is_nil(panel:view().held_skill_name)
    assert.is_nil(panel:view().held_skill_icon)
    assert.are.equal(initial_count, factory.create_count)

    -- 权威积分/档位不由节数或插值帧推导，剩余倒计时也不随客户端插值 advance 本地递减。
    local arena_view = ArenaViewApi.ArenaView.new({ local_account_id = "acc-1" })
    assert.is_true(arena_view:receive_message(snapshot_message(1, 10, make_snake({
      score = 3,
      segments = {
        { x_m = -1, y_m = 0 },
        { x_m = -2, y_m = 0 },
        { x_m = -3, y_m = 0 },
        { x_m = -4, y_m = 0 },
      },
      attributes = { speed_tier = 9, size_tier = 4, magnet_tier = 21 },
      buffs = {
        speed_boots_ticks = 1,
        giantize_ticks = 0,
        vacuum_ticks = 0,
        golden_bell_ticks = 0,
        protection_ticks = 0,
        mud_slowed = false,
      },
    }))))
    panel:Update(arena_view:view())
    tree:flush()
    assert.are.equal("3", score_value.Text)
    assert.are.equal("4", factory.nodes.stat_segments_value.Text)
    assert.are.equal("9", factory.nodes.stat_speed_value.Text)
    assert.are.equal("4", factory.nodes.stat_size_value.Text)
    assert.are.equal("21", factory.nodes.stat_magnet_value.Text)
    assert.are.equal("0.1s", speed_boots_time.Text)

    arena_view:advance(10 * TICK_S)
    panel:Update(arena_view:view())
    tree:flush()
    assert.are.equal("3", score_value.Text)
    assert.are.equal("21", factory.nodes.stat_magnet_value.Text)
    assert.are.equal("4", factory.nodes.stat_segments_value.Text)
    assert.are.equal("9", factory.nodes.stat_speed_value.Text)
    assert.are.equal("4", factory.nodes.stat_size_value.Text)
    assert.are.equal("0.1s", speed_boots_time.Text)
    assert.are.equal(1, panel:view().buffs.speed_boots.remaining_ticks)

    assert.is_true(arena_view:receive_message(snapshot_message(2, 12, make_snake())))
    panel:Update(arena_view:view())
    tree:flush()
    assert.is_false(panel:view().buffs.speed_boots.active)
    assert_hidden(factory, { "status_speed_boots_time" })
    assert.are.equal(initial_count, factory.create_count)
    tree:dispose()
  end)

  it("仅按 local_player.entity_id 选取本地蛇而不受首项高分远端蛇干扰", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.HudPanel.new(factory)
    panel:Init()
    local tree = mount_panel(panel)
    local remote_snake = make_snake({
      entity_id = 8,
      account_id = "acc-2",
      score = 999,
      attributes = { speed_tier = 1, size_tier = 2, magnet_tier = 3 },
    })
    local local_snake = make_snake({
      entity_id = 7,
      account_id = "acc-1",
      score = 37,
      segments = { { x_m = -1, y_m = 0 }, { x_m = -2, y_m = 0 } },
      attributes = { speed_tier = 7, size_tier = 12, magnet_tier = 4 },
    })
    panel:Update({
      local_player = { entity_id = 7 },
      snakes = { remote_snake, local_snake },
    })
    tree:flush()
    assert.are.equal("37", factory.nodes.stat_score_value.Text)
    assert.are.equal("2", factory.nodes.stat_segments_value.Text)
    assert.are.equal("7", factory.nodes.stat_speed_value.Text)
    assert.are.equal("12", factory.nodes.stat_size_value.Text)
    assert.are.equal("4", factory.nodes.stat_magnet_value.Text)
    assert.are.equal(37, panel:view().score)

    panel:Update({
      local_player = { entity_id = 7 },
      snakes = { remote_snake },
    })
    tree:flush()
    assert.is_false(panel:view().has_snake)
    assert.are.equal("0", factory.nodes.stat_score_value.Text)
    tree:dispose()
  end)

  it("Relayout 在 1920x1080 与 1920x886 以世界矩形校验视口、字号、同行不重叠且零新建节点", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.HudPanel.new(factory)
    assert.has_error(function()
      panel:Relayout(1920, 1080)
    end)
    panel:Init()
    local tree = mount_panel(panel)
    local initial_count = factory.create_count
    local first_node = factory.order[1]
    panel:Update(make_view(make_snake({
      score = 37,
      segments = {
        { x_m = -1, y_m = 0 },
        { x_m = -2, y_m = 0 },
        { x_m = -3, y_m = 0 },
      },
      attributes = { speed_tier = 7, size_tier = 12, magnet_tier = 3 },
      held_skill = "GoldenBell",
      buffs = {
        speed_boots_ticks = 299,
        giantize_ticks = 150,
        vacuum_ticks = 60,
        golden_bell_ticks = 30,
        protection_ticks = 90,
        mud_slowed = true,
      },
    })))
    tree:flush()

    assert.is_true(panel:Relayout(1920, 1080))
    tree:flush()
    assert.are.same({ x = 48, y = 204 }, factory.nodes.hud_card_bg.Position)
    assert.are.same({ width = 264, height = 196 }, factory.nodes.hud_card_bg.Size)
    assert.are.same({ x = 48, y = 412 }, factory.nodes.hud_status_bg.Position)
    assert.are.same({ width = 264, height = 212 }, factory.nodes.hud_status_bg.Size)
    assert.are.same({ x = 1704, y = 216 }, factory.nodes.hud_skill_bg.Position)
    assert.are.same({ width = 168, height = 152 }, factory.nodes.hud_skill_bg.Size)

    local stat_rows_1080 = {
      { id = "score", y = 12, world_y = 216 },
      { id = "segments", y = 48, world_y = 252 },
      { id = "speed", y = 84, world_y = 288 },
      { id = "size", y = 120, world_y = 324 },
      { id = "magnet", y = 156, world_y = 360 },
    }
    for i = 1, #stat_rows_1080 do
      local row = stat_rows_1080[i]
      local caption = node(factory, "stat_" .. row.id .. "_caption")
      local value = node(factory, "stat_" .. row.id .. "_value")
      assert.are.same({ x = 12, y = row.y }, caption.Position)
      assert.are.same({ width = 72, height = 28 }, caption.Size)
      assert.are.equal(16, caption.FontSize)
      assert.are.same({ x = 92, y = row.y }, value.Position)
      assert.are.same({ width = 160, height = 28 }, value.Size)
      assert.are.equal(20, value.FontSize)
      assert.are.same({ x = 60, y = row.world_y, w = 72, h = 28 }, caption:world_rect())
      assert.are.same({ x = 140, y = row.world_y, w = 160, h = 28 }, value:world_rect())
    end

    assert.are.same({ x = 12, y = 12 }, factory.nodes.skill_caption.Position)
    assert.are.same({ width = 144, height = 24 }, factory.nodes.skill_caption.Size)
    assert.are.equal(16, factory.nodes.skill_caption.FontSize)
    assert.are.same({ x = 52, y = 44 }, factory.nodes.skill_slot_bg.Position)
    assert.are.same({ width = 64, height = 64 }, factory.nodes.skill_slot_bg.Size)
    assert.are.same({ x = 56, y = 48 }, factory.nodes.skill_icon.Position)
    assert.are.same({ width = 56, height = 56 }, factory.nodes.skill_icon.Size)
    assert.are.same({ x = 12, y = 116 }, factory.nodes.skill_name.Position)
    assert.are.same({ width = 144, height = 24 }, factory.nodes.skill_name.Size)
    assert.are.same({ x = 1716, y = 228, w = 144, h = 24 }, factory.nodes.skill_caption:world_rect())
    assert.are.same({ x = 1756, y = 260, w = 64, h = 64 }, factory.nodes.skill_slot_bg:world_rect())
    assert.are.same({ x = 1760, y = 264, w = 56, h = 56 }, factory.nodes.skill_icon:world_rect())
    assert.are.same({ x = 1716, y = 332, w = 144, h = 24 }, factory.nodes.skill_name:world_rect())

    local status_rows_1080 = {
      { id = "speed_boots", y = 12, world_y = 424, icon_y = 14, icon_world_y = 426 },
      { id = "giantize", y = 44, world_y = 456, icon_y = 46, icon_world_y = 458 },
      { id = "vacuum", y = 76, world_y = 488, icon_y = 78, icon_world_y = 490 },
      { id = "golden_bell", y = 108, world_y = 520, icon_y = 110, icon_world_y = 522 },
      { id = "mud_swamp", y = 140, world_y = 552, icon_y = 142, icon_world_y = 554 },
      { id = "protection", y = 172, world_y = 584, icon_y = 174, icon_world_y = 586 },
    }
    for i = 1, #status_rows_1080 do
      local row = status_rows_1080[i]
      local icon = node(factory, "status_" .. row.id .. "_icon")
      local name = node(factory, "status_" .. row.id .. "_name")
      local time = node(factory, "status_" .. row.id .. "_time")
      assert.are.same({ x = 12, y = row.icon_y }, icon.Position)
      assert.are.same({ width = 24, height = 24 }, icon.Size)
      assert.are.same({ x = 44, y = row.y }, name.Position)
      assert.are.same({ width = 88, height = 28 }, name.Size)
      assert.are.equal(16, name.FontSize)
      assert.are.same({ x = 140, y = row.y }, time.Position)
      assert.are.same({ width = 112, height = 28 }, time.Size)
      assert.are.equal(16, time.FontSize)
      assert.are.same({ x = 60, y = row.icon_world_y, w = 24, h = 24 }, icon:world_rect())
      assert.are.same({ x = 92, y = row.world_y, w = 88, h = 28 }, name:world_rect())
      assert.are.same({ x = 188, y = row.world_y, w = 112, h = 28 }, time:world_rect())
    end

    assert_visible_in_viewport(factory, 1920, 1080)
    assert_fonts_controlled(factory, 1920, 1080)
    assert_same_row_no_overlap(factory)
    assert_rows_stacked(factory, "hud_card_bg", {
      "stat_score_caption",
      "stat_segments_caption",
      "stat_speed_caption",
      "stat_size_caption",
      "stat_magnet_caption",
    })
    assert_rows_stacked(factory, "hud_status_bg", {
      "status_speed_boots_name",
      "status_giantize_name",
      "status_vacuum_name",
      "status_golden_bell_name",
      "status_mud_swamp_name",
      "status_protection_name",
    })
    assert.are.equal(initial_count, factory.create_count)

    assert.is_true(panel:Relayout(1920, 886))
    tree:flush()
    assert.are.same({ x = 88, y = 168 }, factory.nodes.hud_card_bg.Position)
    assert.are.same({ width = 216, height = 168 }, factory.nodes.hud_card_bg.Size)
    assert.are.same({ x = 88, y = 344 }, factory.nodes.hud_status_bg.Position)
    assert.are.same({ width = 216, height = 180 }, factory.nodes.hud_status_bg.Size)
    assert.are.same({ x = 1696, y = 176 }, factory.nodes.hud_skill_bg.Position)
    assert.are.same({ width = 136, height = 124 }, factory.nodes.hud_skill_bg.Size)
    assert.are.same({ x = 8, y = 8 }, factory.nodes.stat_score_caption.Position)
    assert.are.same({ width = 60, height = 24 }, factory.nodes.stat_score_caption.Size)
    assert.are.equal(13, factory.nodes.stat_score_caption.FontSize)
    assert.are.same({ x = 76, y = 8 }, factory.nodes.stat_score_value.Position)
    assert.are.same({ width = 132, height = 24 }, factory.nodes.stat_score_value.Size)
    assert.are.equal(16, factory.nodes.stat_score_value.FontSize)
    assert.are.same({ x = 96, y = 176, w = 60, h = 24 }, factory.nodes.stat_score_caption:world_rect())
    assert.are.same({ x = 164, y = 176, w = 132, h = 24 }, factory.nodes.stat_score_value:world_rect())
    assert.are.same({ x = 8, y = 136 }, factory.nodes.stat_magnet_caption.Position)
    assert.are.same({ x = 96, y = 304, w = 60, h = 24 }, factory.nodes.stat_magnet_caption:world_rect())
    assert.are.same({ x = 164, y = 304, w = 132, h = 24 }, factory.nodes.stat_magnet_value:world_rect())

    assert.are.same({ x = 8, y = 8 }, factory.nodes.skill_caption.Position)
    assert.are.same({ width = 120, height = 20 }, factory.nodes.skill_caption.Size)
    assert.are.equal(13, factory.nodes.skill_caption.FontSize)
    assert.are.same({ x = 42, y = 36 }, factory.nodes.skill_slot_bg.Position)
    assert.are.same({ width = 52, height = 52 }, factory.nodes.skill_slot_bg.Size)
    assert.are.same({ x = 46, y = 40 }, factory.nodes.skill_icon.Position)
    assert.are.same({ width = 44, height = 44 }, factory.nodes.skill_icon.Size)
    assert.are.same({ x = 8, y = 96 }, factory.nodes.skill_name.Position)
    assert.are.same({ width = 120, height = 20 }, factory.nodes.skill_name.Size)
    assert.are.same({ x = 1704, y = 184, w = 120, h = 20 }, factory.nodes.skill_caption:world_rect())
    assert.are.same({ x = 1738, y = 212, w = 52, h = 52 }, factory.nodes.skill_slot_bg:world_rect())
    assert.are.same({ x = 1742, y = 216, w = 44, h = 44 }, factory.nodes.skill_icon:world_rect())
    assert.are.same({ x = 1704, y = 272, w = 120, h = 20 }, factory.nodes.skill_name:world_rect())

    assert.are.same({ x = 8, y = 10 }, factory.nodes.status_speed_boots_icon.Position)
    assert.are.same({ width = 20, height = 20 }, factory.nodes.status_speed_boots_icon.Size)
    assert.are.same({ x = 36, y = 8 }, factory.nodes.status_speed_boots_name.Position)
    assert.are.same({ width = 72, height = 24 }, factory.nodes.status_speed_boots_name.Size)
    assert.are.equal(13, factory.nodes.status_speed_boots_name.FontSize)
    assert.are.same({ x = 116, y = 8 }, factory.nodes.status_speed_boots_time.Position)
    assert.are.same({ width = 92, height = 24 }, factory.nodes.status_speed_boots_time.Size)
    assert.are.same({ x = 96, y = 354, w = 20, h = 20 }, factory.nodes.status_speed_boots_icon:world_rect())
    assert.are.same({ x = 124, y = 352, w = 72, h = 24 }, factory.nodes.status_speed_boots_name:world_rect())
    assert.are.same({ x = 204, y = 352, w = 92, h = 24 }, factory.nodes.status_speed_boots_time:world_rect())
    assert.are.same({ x = 116, y = 148 }, factory.nodes.status_protection_time.Position)
    assert.are.same({ x = 204, y = 492, w = 92, h = 24 }, factory.nodes.status_protection_time:world_rect())

    assert_visible_in_viewport(factory, 1920, 886)
    assert_fonts_controlled(factory, 1920, 886)
    assert_same_row_no_overlap(factory)
    assert_rows_stacked(factory, "hud_card_bg", {
      "stat_score_caption",
      "stat_segments_caption",
      "stat_speed_caption",
      "stat_size_caption",
      "stat_magnet_caption",
    })
    assert_rows_stacked(factory, "hud_status_bg", {
      "status_speed_boots_name",
      "status_giantize_name",
      "status_vacuum_name",
      "status_golden_bell_name",
      "status_mud_swamp_name",
      "status_protection_name",
    })
    assert.is_true(
      factory.nodes.skill_caption:world_rect().x > factory.nodes.stat_score_caption:world_rect().x,
      "技能卡应位于主卡右侧"
    )
    assert.are.equal(initial_count, factory.create_count)
    assert.are.equal(first_node, factory.order[1])

    assert.is_true(panel:Relayout(1280, 720))
    tree:flush()
    assert_visible_in_viewport(factory, 1280, 720)
    assert_fonts_controlled(factory, 1280, 720)
    assert_same_row_no_overlap(factory)
    assert.are.same({ x = 32, y = 136 }, factory.nodes.hud_card_bg.Position)
    assert.are.same({ x = 40, y = 144, w = 48, h = 20 }, factory.nodes.stat_score_caption:world_rect())
    assert.are.equal(12, factory.nodes.stat_score_caption.FontSize)
    assert.are.equal(13, factory.nodes.stat_score_value.FontSize)

    assert.is_true(panel:Relayout(720, 1280))
    tree:flush()
    assert_visible_in_viewport(factory, 720, 1280)
    assert_fonts_controlled(factory, 720, 1280)
    assert_same_row_no_overlap(factory)
    assert.are.same({ x = 20, y = 236 }, factory.nodes.hud_card_bg.Position)
    assert.are.equal(12, factory.nodes.stat_score_caption.FontSize)
    assert.are.equal(12, factory.nodes.stat_score_value.FontSize)
    assert.are.equal(initial_count, factory.create_count)
    assert.are.equal(first_node, factory.order[1])

    assert.is_true(panel:Relayout(1920, 886))
    tree:flush()
    assert.is_false(panel:Relayout(0, 0))
    assert.is_false(panel:Relayout(-100, 720))
    assert.are.same({ x = 88, y = 168 }, factory.nodes.hud_card_bg.Position)
    assert.are.same({ x = 96, y = 176, w = 60, h = 24 }, factory.nodes.stat_score_caption:world_rect())
    assert.are.equal(initial_count, factory.create_count)
    tree:dispose()
  end)
end)

describe("R4 HUD 状态条紧凑排布与超 30s 时长文本", function()
  it("外部手动树冲刷才投影 HUD，Memo 等价文案与几何零写", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.HudPanel.new(factory):Init()
    local tree = mount_panel(panel)
    local score = node(factory, "stat_score_value")
    local status = node(factory, "status_speed_boots_time")
    local card = node(factory, "hud_status_bg")
    local source = make_view(make_snake({ score = 19, buffs = { speed_boots_ticks = 30 } }))
    local initial_writes = score.set_text_calls
    panel:Update(source)
    panel:Relayout(1920, 1080)
    assert.are.equal(initial_writes, score.set_text_calls)
    tree:flush()
    assert.are.equal("19", score.Text)
    assert.are.equal("1.0s", status.Text)
    local score_writes, status_writes, layout_writes = score.set_text_calls, status.set_text_calls, card.set_size_calls
    panel:Update(make_view(make_snake({ score = 19, buffs = { speed_boots_ticks = 30 } })))
    source.snakes[1].buffs.speed_boots_ticks = 29
    panel:Update(source)
    panel:Relayout(1920, 1080)
    tree:flush()
    assert.are.equal(29, panel:view().buffs.speed_boots.remaining_ticks)
    assert.are.equal(score_writes, score.set_text_calls)
    assert.are.equal(status_writes, status.set_text_calls)
    assert.are.equal(layout_writes, card.set_size_calls)
    source.snakes[1].score = 20
    source.snakes[1].buffs.speed_boots_ticks = 27
    panel:Update(source)
    tree:flush()
    assert.are.equal("20", score.Text)
    assert.are.equal("0.9s", status.Text)
    assert.are.equal(score_writes + 1, score.set_text_calls)
    assert.are.equal(status_writes + 1, status.set_text_calls)
    assert.are.equal(layout_writes, card.set_size_calls)
    assert.is_nil(tree.fault)
    panel:dispose()
    source.snakes[1].score = 21
    panel:Update(source)
    tree:flush()
    assert.are.equal("20", score.Text)
    assert.is_false(tree.is_detached)
    tree:dispose()
  end)

  it("#101 隐藏期 Update 后重新显示：底板与活跃状态行同刻可见，非活跃行隐藏且紧凑排布不回归", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.HudPanel.new(factory)
    panel:Init()
    local tree = mount_panel(panel)
    assert.is_true(panel:Relayout(1920, 1080))
    tree:flush()
    local initial_count = factory.create_count
    local all_status_nodes = {
      "hud_status_bg",
      "status_speed_boots_icon",
      "status_speed_boots_name",
      "status_speed_boots_time",
      "status_giantize_icon",
      "status_giantize_name",
      "status_giantize_time",
      "status_vacuum_icon",
      "status_vacuum_name",
      "status_vacuum_time",
      "status_golden_bell_icon",
      "status_golden_bell_name",
      "status_golden_bell_time",
      "status_mud_swamp_icon",
      "status_mud_swamp_name",
      "status_mud_swamp_time",
      "status_protection_icon",
      "status_protection_name",
      "status_protection_time",
    }

    panel:set_visible(false)
    tree:flush()
    panel:Update(make_view(make_snake({
      buffs = { golden_bell_ticks = 150, protection_ticks = 90 },
    })))
    tree:flush()
    assert_hidden(factory, all_status_nodes)

    panel:set_visible(true)
    tree:flush()
    for _, name in ipairs({
      "hud_status_bg",
      "status_golden_bell_icon",
      "status_golden_bell_name",
      "status_golden_bell_time",
      "status_protection_name",
      "status_protection_time",
    }) do
      assert_visible(factory, name)
    end
    assert.are.equal("5.0s", factory.nodes.status_golden_bell_time.Text)
    assert.are.equal("3.0s", factory.nodes.status_protection_time.Text)
    assert_hidden(factory, {
      "status_protection_icon",
      "status_speed_boots_name",
      "status_giantize_name",
      "status_vacuum_name",
      "status_mud_swamp_name",
    })
    assert.are.equal(84, factory.nodes.hud_status_bg.Size.height)
    assert.are.equal(12, factory.nodes.status_golden_bell_name.Position.y)
    assert.are.equal(44, factory.nodes.status_protection_name.Position.y)

    panel:Update(make_view(make_snake({ buffs = {} })))
    tree:flush()
    assert_hidden(factory, all_status_nodes)

    panel:set_visible(false)
    tree:flush()
    panel:Update(make_view(make_snake({ buffs = { vacuum_ticks = 60 } })))
    tree:flush()
    assert_hidden(factory, all_status_nodes)
    assert_hidden(factory, { "hud_card_bg", "stat_score_value" })

    panel:set_visible(true)
    tree:flush()
    assert_visible(factory, "hud_status_bg")
    assert_visible(factory, "status_vacuum_icon")
    assert_visible(factory, "status_vacuum_name")
    assert_visible(factory, "status_vacuum_time")
    assert_hidden(factory, {
      "status_golden_bell_icon",
      "status_golden_bell_name",
      "status_golden_bell_time",
      "status_protection_name",
      "status_protection_time",
    })
    assert.are.equal(52, factory.nodes.hud_status_bg.Size.height)
    assert.are.same({ x = 44, y = 12 }, factory.nodes.status_vacuum_name.Position)

    panel:set_visible(false)
    tree:flush()
    assert_hidden(factory, all_status_nodes)
    assert.are.equal(initial_count, factory.create_count)
    tree:dispose()
  end)

  it("R4 HUD 紧凑：单 Buff 与非连续双 Buff 收缩底板并紧贴首行，仅 Update 不调 Relayout 也即时重排", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.HudPanel.new(factory)
    panel:Init()
    local tree = mount_panel(panel)
    assert.is_true(panel:Relayout(1920, 1080))
    tree:flush()

    panel:Update(make_view(make_snake({
      buffs = { vacuum_ticks = 300 },
    })))
    tree:flush()
    assert_visible(factory, "hud_status_bg")
    assert_hidden(factory, { "status_speed_boots_name", "status_giantize_name" })
    assert_visible(factory, "status_vacuum_name")
    assert.are.equal(52, factory.nodes.hud_status_bg.Size.height, "单 Buff 行底板高应为 2*12+28=52 而非 212")
    assert.are.same({ x = 44, y = 12 }, factory.nodes.status_vacuum_name.Position, "单真空 Buff 应紧贴状态卡首行")
    assert.are.same({ x = 140, y = 12 }, factory.nodes.status_vacuum_time.Position)
    assert.is_true(
      factory.nodes.status_vacuum_time:world_rect().y + factory.nodes.status_vacuum_time:world_rect().h
        <= factory.nodes.hud_status_bg:world_rect().y + factory.nodes.hud_status_bg:world_rect().h,
      "可见行必须位于收缩后的底板内"
    )

    panel:Update(make_view(make_snake({
      buffs = { golden_bell_ticks = 150, mud_slowed = true },
    })))
    tree:flush()
    assert.are.equal(84, factory.nodes.hud_status_bg.Size.height, "两行底板高应为 24+2*28+4=84")
    assert.are.equal(12, factory.nodes.status_golden_bell_name.Position.y, "金钟罩作为首个激活行排在第 1 行")
    assert.are.equal(12, factory.nodes.status_golden_bell_time.Position.y)
    assert.are.equal(44, factory.nodes.status_mud_swamp_name.Position.y, "泥巴沼泽作为第二个激活行排在第 2 行")
    assert_hidden(factory, { "status_vacuum_name" })

    assert.is_true(panel:Relayout(1920, 886))
    tree:flush()
    assert_visible_in_viewport(factory, 1920, 886)
    assert_same_row_no_overlap(factory)
    local bg_rect = factory.nodes.hud_status_bg:world_rect()
    local mud_rect = factory.nodes.status_mud_swamp_name:world_rect()
    assert.is_true(mud_rect.y + mud_rect.h <= bg_rect.y + bg_rect.h)

    panel:Update(make_view(make_snake({ buffs = {} })))
    tree:flush()
    assert_hidden(factory, { "hud_status_bg" })
    tree:dispose()
  end)

  it("R4 HUD 时长：GM 300s 与超过 30s 的毫秒进位不截断为 30.0s，常规 30s 与 10s 精确不变", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.HudPanel.new(factory)
    panel:Init()
    local tree = mount_panel(panel)
    assert.is_true(panel:Relayout(1920, 1080))
    tree:flush()

    panel:Update(make_view(make_snake({
      buffs = { golden_bell_ticks = 9000, speed_boots_ticks = 900 },
    })))
    tree:flush()
    assert.are.equal("300.0s", panel:view().buffs.golden_bell.text)
    assert.are.equal("300.0s", factory.nodes.status_golden_bell_time.Text)
    assert.are.equal("30.0s", factory.nodes.status_speed_boots_time.Text)

    panel:Update(make_view(make_snake({
      buffs = { golden_bell_ticks = 901 },
    })))
    tree:flush()
    assert.are.equal("30.1s", factory.nodes.status_golden_bell_time.Text)
    tree:dispose()
  end)
end)

