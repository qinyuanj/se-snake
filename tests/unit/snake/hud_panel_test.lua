local UiKit = require("client.arena_panels.api")
local FakeUiFactory = require("tests.support.fake_ui_factory")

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

describe("client.arena_panels HUD 面板", function()
  it("Init 经注入工厂创建并缓存全部节点句柄，重复 Init 不重复创建", function()
    assert.is_not_nil(UiKit.HudPanel, "client.arena_panels.api 应公开 HudPanel")
    local factory = FakeUiFactory.new()
    local panel = UiKit.HudPanel.new(factory)
    panel:Init()
    local first_count = factory.create_count
    assert.is_true(first_count >= 24, "HUD 应创建统计、技能与状态节点，实际: " .. tostring(first_count))
    for _, node in ipairs(factory.order) do
      assert.are.equal(false, node.Visible, node.name .. " 初始应隐藏")
    end

    panel:Init()
    assert.are.equal(first_count, factory.create_count)
    assert.are.equal(first_count, #factory.order)
    assert.has_error(function()
      UiKit.HudPanel.new(nil)
    end)
  end)

  it("Update 将视图模型文本、图标与可见性原地写入缓存节点", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.HudPanel.new(factory)
    panel:Init()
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
        giantize_ticks = 0,
        vacuum_ticks = 60,
        golden_bell_ticks = 30,
        protection_ticks = 90,
        mud_slowed = true,
      },
    })))

    assert.are.equal("积分", factory.nodes.stat_score_caption.Text)
    assert.are.equal("蛇身节", factory.nodes.stat_segments_caption.Text)
    assert.are.equal("速度", factory.nodes.stat_speed_caption.Text)
    assert.are.equal("体型", factory.nodes.stat_size_caption.Text)
    assert.are.equal("吸收", factory.nodes.stat_magnet_caption.Text)
    assert.are.equal("37", score_value.Text)
    assert.are.equal("3", factory.nodes.stat_segments_value.Text)
    assert.are.equal("7", factory.nodes.stat_speed_value.Text)
    assert.are.equal("12", factory.nodes.stat_size_value.Text)
    assert.are.equal("3", factory.nodes.stat_magnet_value.Text)

    assert.are.equal("头顶技能", factory.nodes.skill_caption.Text)
    assert.is_true(factory.nodes.skill_icon.Visible)
    assert.are.equal("official://image/14095", skill_icon.Image)
    assert.is_true(factory.nodes.skill_name.Visible)
    assert.are.equal("金钟罩", factory.nodes.skill_name.Text)

    assert.is_true(factory.nodes.status_speed_boots_icon.Visible)
    assert.are.equal("official://image/14050", factory.nodes.status_speed_boots_icon.Image)
    assert.is_true(factory.nodes.status_speed_boots_name.Visible)
    assert.are.equal("飞毛腿", factory.nodes.status_speed_boots_name.Text)
    assert.is_true(speed_boots_time.Visible)
    assert.are.equal("10.0s", speed_boots_time.Text)

    assert.are.equal(false, factory.nodes.status_giantize_name.Visible)
    assert.are.equal(false, factory.nodes.status_giantize_time.Visible)
    assert.are.equal(false, factory.nodes.status_giantize_icon.Visible)

    assert.is_true(factory.nodes.status_vacuum_time.Visible)
    assert.are.equal("2.0s", factory.nodes.status_vacuum_time.Text)
    assert.is_true(factory.nodes.status_golden_bell_time.Visible)
    assert.are.equal("1.0s", factory.nodes.status_golden_bell_time.Text)

    assert.is_true(factory.nodes.status_mud_swamp_icon.Visible)
    assert.are.equal("official://image/21675", factory.nodes.status_mud_swamp_icon.Image)
    assert.is_true(factory.nodes.status_mud_swamp_name.Visible)
    assert.are.equal("泥巴沼泽", factory.nodes.status_mud_swamp_name.Text)
    assert.is_true(factory.nodes.status_mud_swamp_time.Visible)
    assert.are.equal("生效中", factory.nodes.status_mud_swamp_time.Text)

    assert.are.equal(false, factory.nodes.status_protection_icon.Visible)
    assert.is_true(factory.nodes.status_protection_name.Visible)
    assert.are.equal("出生保护", factory.nodes.status_protection_name.Text)
    assert.is_true(factory.nodes.status_protection_time.Visible)
    assert.are.equal("3.0s", factory.nodes.status_protection_time.Text)

    panel:Update(make_view(make_snake({
      score = 10,
      segments = { { x_m = -1, y_m = 0 } },
      held_skill = "AutoTurret",
    })))
    assert.is_true(factory.nodes.skill_name.Visible)
    assert.are.equal("自动炮台", factory.nodes.skill_name.Text)
    assert.are.equal(false, factory.nodes.skill_icon.Visible)
    assert.are.equal(false, factory.nodes.status_speed_boots_time.Visible)
    assert.are.equal(false, factory.nodes.status_protection_time.Visible)
    assert.are.equal(false, factory.nodes.status_mud_swamp_time.Visible)
    assert.are.equal(initial_count, factory.create_count)
    assert.are.equal(score_value, factory.nodes.stat_score_value)
    panel:Update(make_view(nil))
    assert.are.equal("0", factory.nodes.stat_score_value.Text)
    assert.are.equal(false, factory.nodes.skill_name.Visible)
    assert.are.equal(false, factory.nodes.skill_icon.Visible)
    assert.are.equal(initial_count, factory.create_count)
  end)

  it("Relayout 在 1920x1080 与 1280x720 原地更新位置、尺寸与字号且零新建节点", function()
    local factory = FakeUiFactory.new()
    local panel = UiKit.HudPanel.new(factory)
    assert.has_error(function()
      panel:Relayout(1920, 1080)
    end)
    panel:Init()
    local initial_count = factory.create_count
    local first_node = factory.order[1]

    assert.is_true(panel:Relayout(1920, 1080))
    assert.are.same({ x = 24, y = 184 }, factory.nodes.stat_score_caption.Position)
    assert.are.same({ width = 96, height = 32 }, factory.nodes.stat_score_caption.Size)
    assert.are.equal(24, factory.nodes.stat_score_caption.FontSize)
    assert.are.same({ x = 132, y = 184 }, factory.nodes.stat_score_value.Position)
    assert.are.same({ width = 128, height = 32 }, factory.nodes.stat_score_value.Size)
    assert.are.equal(24, factory.nodes.stat_score_value.FontSize)
    assert.are.same({ x = 24, y = 312 }, factory.nodes.stat_magnet_caption.Position)

    assert.are.same({ x = 1736, y = 184 }, factory.nodes.skill_caption.Position)
    assert.are.same({ width = 160, height = 32 }, factory.nodes.skill_caption.Size)
    assert.are.equal(20, factory.nodes.skill_caption.FontSize)
    assert.are.same({ x = 1832, y = 224 }, factory.nodes.skill_icon.Position)
    assert.are.same({ width = 64, height = 64 }, factory.nodes.skill_icon.Size)
    assert.are.same({ x = 1736, y = 296 }, factory.nodes.skill_name.Position)
    assert.are.same({ width = 160, height = 32 }, factory.nodes.skill_name.Size)
    assert.are.equal(20, factory.nodes.skill_name.FontSize)

    assert.are.same({ x = 24, y = 360 }, factory.nodes.status_speed_boots_icon.Position)
    assert.are.same({ width = 24, height = 24 }, factory.nodes.status_speed_boots_icon.Size)
    assert.are.same({ x = 60, y = 360 }, factory.nodes.status_speed_boots_name.Position)
    assert.are.same({ width = 96, height = 28 }, factory.nodes.status_speed_boots_name.Size)
    assert.are.same({ x = 168, y = 360 }, factory.nodes.status_speed_boots_time.Position)
    assert.are.same({ width = 96, height = 28 }, factory.nodes.status_speed_boots_time.Size)
    assert.are.equal(20, factory.nodes.status_speed_boots_time.FontSize)
    assert.are.same({ x = 168, y = 520 }, factory.nodes.status_protection_time.Position)
    assert.are.equal(initial_count, factory.create_count)

    assert.is_true(panel:Relayout(1280, 720))
    assert.are.same({ x = 16, y = 123 }, factory.nodes.stat_score_caption.Position)
    assert.are.same({ width = 64, height = 21 }, factory.nodes.stat_score_caption.Size)
    assert.are.equal(16, factory.nodes.stat_score_caption.FontSize)
    assert.are.same({ x = 88, y = 123 }, factory.nodes.stat_score_value.Position)
    assert.are.same({ width = 85, height = 21 }, factory.nodes.stat_score_value.Size)
    assert.are.same({ x = 16, y = 207 }, factory.nodes.stat_magnet_caption.Position)

    assert.are.same({ x = 1157, y = 123 }, factory.nodes.skill_caption.Position)
    assert.are.same({ width = 107, height = 21 }, factory.nodes.skill_caption.Size)
    assert.are.equal(13, factory.nodes.skill_caption.FontSize)
    assert.are.same({ x = 1221, y = 149 }, factory.nodes.skill_icon.Position)
    assert.are.same({ width = 43, height = 43 }, factory.nodes.skill_icon.Size)
    assert.are.same({ x = 1157, y = 197 }, factory.nodes.skill_name.Position)
    assert.are.same({ width = 107, height = 21 }, factory.nodes.skill_name.Size)
    assert.are.equal(13, factory.nodes.skill_name.FontSize)

    assert.are.same({ x = 16, y = 239 }, factory.nodes.status_speed_boots_icon.Position)
    assert.are.same({ width = 16, height = 16 }, factory.nodes.status_speed_boots_icon.Size)
    assert.are.same({ x = 40, y = 239 }, factory.nodes.status_speed_boots_name.Position)
    assert.are.same({ width = 64, height = 19 }, factory.nodes.status_speed_boots_name.Size)
    assert.are.same({ x = 112, y = 239 }, factory.nodes.status_speed_boots_time.Position)
    assert.are.same({ width = 64, height = 19 }, factory.nodes.status_speed_boots_time.Size)
    assert.are.equal(13, factory.nodes.status_speed_boots_time.FontSize)
    assert.are.same({ x = 112, y = 349 }, factory.nodes.status_protection_time.Position)
    assert.are.equal(initial_count, factory.create_count)
    assert.are.equal(first_node, factory.order[1])

    assert.is_true(panel:Relayout(2560, 1440))
    assert.are.same({ x = 32, y = 245 }, factory.nodes.stat_score_caption.Position)
    assert.are.same({ width = 128, height = 43 }, factory.nodes.stat_score_caption.Size)
    assert.are.equal(32, factory.nodes.stat_score_caption.FontSize)
    assert.are.same({ x = 176, y = 245 }, factory.nodes.stat_score_value.Position)
    assert.are.same({ width = 171, height = 43 }, factory.nodes.stat_score_value.Size)
    assert.are.same({ x = 32, y = 481 }, factory.nodes.status_speed_boots_icon.Position)
    assert.are.same({ x = 224, y = 481 }, factory.nodes.status_speed_boots_time.Position)
    assert.is_false(panel:Relayout(0, 0))
    assert.is_false(panel:Relayout(-100, 720))
    assert.are.same({ x = 32, y = 481 }, factory.nodes.status_speed_boots_icon.Position)
    assert.are.equal(initial_count, factory.create_count)
  end)
end)
