local FakeHost = require("tests.support.fake_host")
local Protocol = require("common.arena_messages.api").Protocol
local ClientApp = require("client.gate.api")
local UiKit = require("client.arena_panels.api")
local Spoke = require("common.packages.spoke.api")

local Tokens = UiKit.Tokens

local function install_fake_ui(fake, resolution)
  local root = { kind = "EUIRootNode" }
  local eui_manager = {
    GetRootNode = function()
      return root
    end,
    GetDeviceResolution = function()
      return resolution
    end,
  }
  fake.services.Players = {
    LocalPlayer = {
      UserId = "acc-1",
      PlayerGui = {
        EuiManager = eui_manager,
      },
    },
  }

  local ui = {
    root = root,
    created = {},
    removed = 0,
    vector2_calls = 0,
  }
  local prev = {
    World = _G.World,
    Vector2 = _G.Vector2,
    Color = _G.Color,
    Enums = _G.Enums,
  }
  _G.World = {
    CreateUnit = function(_, unit_type, values)
      local node = { unit_type = unit_type }
      if type(values) == "table" then
        for key, value in pairs(values) do
          node[key] = value
        end
      end
      -- 与 SE 真实 EUI 单元一致：默认自带点击与摇杆值变化信号。
      local function signal_stub()
        return {
          Connect = function()
            return { Disconnect = function() end }
          end,
        }
      end
      node.OnClicked = node.OnClicked or signal_stub()
      node.OnValueChanged = node.OnValueChanged or signal_stub()
      node.OnTouchBegan = node.OnTouchBegan or signal_stub()
      node.OnTouchMoved = node.OnTouchMoved or signal_stub()
      node.OnTouchEnded = node.OnTouchEnded or signal_stub()
      node.Position = node.Position or { x = 0, y = 0 }
      node.Size = node.Size or { x = 0, y = 0 }
      node.RemoveFromParent = function()
        node.Parent = nil
        ui.removed = ui.removed + 1
      end
      local adapter = setmetatable({}, {
        __index = node,
        __newindex = function(_, key, value)
          if ui.on_write ~= nil then
            ui.on_write(node.Name, key, value, node)
          end
          node[key] = value
        end,
      })
      ui.created[#ui.created + 1] = adapter
      return adapter
    end,
  }
  _G.Vector2 = {
    New = function(x, y)
      ui.vector2_calls = ui.vector2_calls + 1
      return { x = x, y = y }
    end,
  }
  _G.Color = {
    New = function(r, g, b, a)
      return { r = r, g = g, b = b, a = a }
    end,
  }
  _G.Enums = {
    TextFontType = { YUANTI_REGULAR = "regular", YUANTI_BOLD = "bold" },
    EUITextHorizontalAlignment = { Left = 0, Center = 1, Right = 2 },
    EUITextVerticalAlignment = { Top = 0, Center = 1, Bottom = 2 },
  }
  return ui, function()
    _G.World = prev.World
    _G.Vector2 = prev.Vector2
    _G.Color = prev.Color
    _G.Enums = prev.Enums
  end
end

local function find_created(ui, name)
  for i = 1, #ui.created do
    if ui.created[i].Name == name then
      return ui.created[i]
    end
  end
  return nil
end

local function require_created(ui, name)
  local found = find_created(ui, name)
  assert.is_not_nil(found, "缺少宿主节点: " .. name)
  return found
end

describe("client.gate Bootstrap HUD 宿主适配入口", function()
  local fake
  local restore

  before_each(function()
    ClientApp.Bootstrap.dispose()
    fake = FakeHost.new()
    fake:install()
  end)

  after_each(function()
    ClientApp.Bootstrap.dispose()
    if restore ~= nil then
      restore()
      restore = nil
    end
    fake:uninstall()
  end)

  it("create_ui_factory 创建 EUI 控件并写入锚点、颜色、按钮三态与左下原点坐标", function()
    local ui
    ui, restore = install_fake_ui(fake, { x = 1280, y = 720 })
    assert.is_not_nil(ClientApp.Bootstrap.create_ui_factory)
    local factory = assert(ClientApp.Bootstrap.create_ui_factory())
    local label = assert(factory:create_label("score", { color = Tokens.COLOR.HUD_LABEL }))
    local image = assert(factory:create_image("icon", {
      image = Tokens.ASSET.ROUND_RECT,
      color = Tokens.COLOR.HUD_SURFACE,
    }))

    assert.are.equal(2, #ui.created)
    assert.are.equal("EUITextLabel", ui.created[1].unit_type)
    assert.are.equal("EUIImage", ui.created[2].unit_type)
    assert.are.equal(ui.root, ui.created[1].Parent)
    assert.are.equal(ui.root, ui.created[2].Parent)
    assert.are.equal(false, ui.created[1].Visible)
    assert.are.equal(false, ui.created[2].Visible)
    assert.are.same({ x = 0, y = 0 }, ui.created[1].Anchor)
    assert.are.same({ x = 0, y = 0 }, ui.created[2].Anchor)
    assert.are.same({ r = 168, g = 184, b = 212, a = 255 }, ui.created[1].TextColor)
    assert.are.same({ r = 20, g = 30, b = 48, a = 255 }, ui.created[2].Color)
    assert.are.equal(Tokens.ASSET.ROUND_RECT, ui.created[2].Image)
    assert.is_false(ui.created[1].TouchEnabled)
    assert.is_false(ui.created[2].TouchEnabled)

    label:set_text("积分")
    label:set_visible(true)
    label:set_position(120, 240)
    label:set_size(96, 32)
    label:set_font_size(24)
    image:set_image("official://image/14095")
    image:set_visible(true)

    assert.are.equal("积分", ui.created[1].Text)
    assert.are.equal(true, ui.created[1].Visible)
    assert.are.same({ x = 120, y = 448 }, ui.created[1].Position)
    assert.are.same({ x = 96, y = 32 }, ui.created[1].Size)
    assert.are.equal(24, ui.created[1].FontSize)
    assert.are.equal("official://image/14095", ui.created[2].Image)
    assert.are.equal(true, ui.created[2].Visible)

    local button = assert(factory:create_button("btn_cast_skill", {
      image = Tokens.ASSET.SKILL_BTN,
      press_image = Tokens.ASSET.SKILL_BTN_PRESS,
      disable_image = Tokens.ASSET.SKILL_BTN,
      color = Tokens.COLOR.TINT_WHITE,
      press_color = Tokens.COLOR.SKILL_BTN_PRESS,
      disable_color = Tokens.COLOR.SKILL_BTN_DISABLED,
      text = "释放技能",
      text_color = Tokens.COLOR.BTN_GOLD_TEXT,
      disabled = true,
    }))
    local button_node = ui.created[3]
    assert.are.equal("EUIImage", button_node.unit_type)
    assert.are.same({ x = 0, y = 0 }, button_node.Anchor)
    assert.are.equal(Tokens.ASSET.SKILL_BTN, button_node.Image)
    assert.are.same({ r = 150, g = 150, b = 150, a = 255 }, button_node.Color)
    local label_node = require_created(ui, "btn_cast_skill_text")
    assert.are.equal("EUITextLabel", label_node.unit_type)
    assert.are.equal(button_node, label_node.Parent)
    assert.are.same({ r = 58, g = 42, b = 0, a = 255 }, label_node.TextColor)
    assert.are.equal("释放技能", label_node.Text)
    assert.are.equal(20, label_node.FontSize)
    assert.is_false(button_node.TouchEnabled)

    button:set_disabled(false)
    assert.is_true(button_node.TouchEnabled)
    assert.are.same({ r = 255, g = 255, b = 255, a = 255 }, button_node.Color)
    button:set_disabled(true)
    assert.is_false(button_node.TouchEnabled)
    assert.are.same({ r = 150, g = 150, b = 150, a = 255 }, button_node.Color)

    button:set_size(108, 108)
    button:set_position(100, 200)
    assert.are.same({ x = 100, y = 412 }, button_node.Position)
    assert.are.same({ x = 108, y = 108 }, button_node.Size)

    local enabled = assert(factory:create_button("btn_enabled"))
    local enabled_node = require_created(ui, "btn_enabled")
    assert.is_true(enabled_node.TouchEnabled)
    assert.are.equal(Tokens.ASSET.ROUND_RECT, enabled_node.Image)
    enabled:set_disabled(true)
    assert.is_false(enabled_node.TouchEnabled)
  end)

  it("create_hud 组装 5 行 HUD 并按引擎左下原点换算顶层与子节点坐标", function()
    local ui
    ui, restore = install_fake_ui(fake, { x = 1280, y = 720 })
    assert.is_not_nil(ClientApp.Bootstrap.create_hud)
    local panel = assert(ClientApp.Bootstrap.create_hud())
    assert.is_not_nil(panel)
    assert.is_nil(ClientApp.Bootstrap.view())
    assert.are.equal(35, #ui.created, "HUD 应经宿主适配入口创建 35 个 EUI 节点")
    for i = 1, #ui.created do
      assert.are.same({ x = 0, y = 0 }, ui.created[i].Anchor, ui.created[i].Name .. " 锚点应为 (0,0)")
    end

    local card_bg = ui.created[1]
    assert.are.equal("hud_card_bg", card_bg.Name)
    assert.are.equal("EUIImage", card_bg.unit_type)
    -- 1280x720：主卡逻辑矩形 (32,136,176,132)，顶层 y_eui = 720 - 136 - 132 = 452。
    assert.are.same({ x = 32, y = 452 }, card_bg.Position)
    assert.are.same({ x = 176, y = 132 }, card_bg.Size)
    assert.are.equal(Tokens.ASSET.ROUND_RECT, card_bg.Image)
    assert.are.same({ r = 20, g = 30, b = 48, a = 255 }, card_bg.Color)

    local status_bg = require_created(ui, "hud_status_bg")
    -- 状态卡逻辑矩形 (32,276,176,156)：y_eui = 720 - 276 - 156 = 288。
    assert.are.same({ x = 32, y = 288 }, status_bg.Position)
    assert.are.same({ x = 176, y = 156 }, status_bg.Size)
    assert.are.same({ r = 20, g = 30, b = 48, a = 255 }, status_bg.Color)

    local skill_bg = require_created(ui, "hud_skill_bg")
    -- 技能卡逻辑矩形 (1136,148,112,108)：y_eui = 720 - 148 - 108 = 464。
    assert.are.same({ x = 1136, y = 464 }, skill_bg.Position)
    assert.are.same({ x = 112, y = 108 }, skill_bg.Size)
    assert.are.same({ r = 20, g = 30, b = 48, a = 255 }, skill_bg.Color)

    local score_caption = require_created(ui, "stat_score_caption")
    -- 主卡内局部逻辑 (8,8,48,20)：子节点 y_eui = 父高 132 - 8 - 20 = 104。
    assert.are.same({ x = 8, y = 104 }, score_caption.Position)
    assert.are.same({ x = 48, y = 20 }, score_caption.Size)
    assert.are.equal("积分", score_caption.Text)
    assert.are.equal(12, score_caption.FontSize)
    assert.are.same({ r = 168, g = 184, b = 212, a = 255 }, score_caption.TextColor)

    local score_value = require_created(ui, "stat_score_value")
    assert.are.same({ x = 60, y = 104 }, score_value.Position)
    assert.are.same({ x = 108, y = 20 }, score_value.Size)
    assert.are.equal(13, score_value.FontSize)
    assert.are.same({ r = 240, g = 245, b = 255, a = 255 }, score_value.TextColor)

    local accent = { r = 255, g = 214, b = 86, a = 255 }
    local normal_text = { r = 240, g = 245, b = 255, a = 255 }
    assert.are.same(normal_text, require_created(ui, "stat_segments_value").TextColor)
    assert.are.same(accent, require_created(ui, "stat_speed_value").TextColor)
    assert.are.same(accent, require_created(ui, "stat_size_value").TextColor)
    assert.are.same(accent, require_created(ui, "stat_magnet_value").TextColor)
    assert.are.same({ x = 8, y = 8 }, require_created(ui, "stat_magnet_caption").Position)
    assert.are.same({ x = 60, y = 8 }, require_created(ui, "stat_magnet_value").Position)

    local skill_caption = require_created(ui, "skill_caption")
    -- 技能卡内局部逻辑 (8,8,96,16)：子节点 y_eui = 父高 108 - 8 - 16 = 84。
    assert.are.same({ x = 8, y = 84 }, skill_caption.Position)
    assert.are.same({ x = 96, y = 16 }, skill_caption.Size)
    assert.are.equal("头顶技能", skill_caption.Text)
    assert.are.same(accent, skill_caption.TextColor)

    local skill_slot = require_created(ui, "skill_slot_bg")
    assert.are.same({ x = 34, y = 36 }, skill_slot.Position)
    assert.are.same({ x = 44, y = 44 }, skill_slot.Size)
    assert.are.equal(Tokens.ASSET.SKILL_SLOT, skill_slot.Image)
    assert.are.same({ r = 34, g = 48, b = 72, a = 255 }, skill_slot.Color)

    local skill_icon = require_created(ui, "skill_icon")
    assert.are.same({ x = 38, y = 40 }, skill_icon.Position)
    assert.are.same({ x = 36, y = 36 }, skill_icon.Size)

    local skill_name = require_created(ui, "skill_name")
    assert.are.same({ x = 8, y = 16 }, skill_name.Position)
    assert.are.same({ x = 96, y = 16 }, skill_name.Size)
    assert.are.same(normal_text, skill_name.TextColor)

    local status_icon = require_created(ui, "status_speed_boots_icon")
    -- 状态卡内局部逻辑 (8,10,16,16)：子节点 y_eui = 父高 156 - 10 - 16 = 130。
    assert.are.same({ x = 8, y = 130 }, status_icon.Position)
    assert.are.same({ x = 16, y = 16 }, status_icon.Size)
    assert.are.equal("official://image/14050", status_icon.Image)

    local status_name = require_created(ui, "status_speed_boots_name")
    assert.are.same({ x = 28, y = 128 }, status_name.Position)
    assert.are.same({ x = 60, y = 20 }, status_name.Size)
    assert.are.equal("飞毛腿", status_name.Text)
    assert.are.same({ r = 168, g = 184, b = 212, a = 255 }, status_name.TextColor)

    local status_time = require_created(ui, "status_speed_boots_time")
    assert.are.same({ x = 92, y = 128 }, status_time.Position)
    assert.are.same({ x = 76, y = 20 }, status_time.Size)
    assert.are.same(normal_text, status_time.TextColor)

    local protection_time = require_created(ui, "status_protection_time")
    assert.are.same({ x = 92, y = 8 }, protection_time.Position)
    assert.are.same({ x = 76, y = 20 }, protection_time.Size)

    local before_count = #ui.created
    assert.is_true(panel:Relayout(1920, 1080))
    assert.are.equal(before_count, #ui.created)
    -- 1920x1080：主卡逻辑 (48,204,264,196)：y_eui = 1080 - 204 - 196 = 680。
    assert.are.same({ x = 48, y = 680 }, card_bg.Position)
    assert.is_false(card_bg.Visible)
    panel:Update({ local_entity_id = 7, snakes = { { entity_id = 7, score = 37 } } })
    assert.is_true(card_bg.Visible)
    assert.are.equal("37", require_created(ui, "stat_score_value").Text)
    assert.are.same({ x = 264, y = 196 }, card_bg.Size)
    -- 状态卡逻辑 (48,412,264,212)：y_eui = 1080 - 412 - 212 = 456。
    assert.are.same({ x = 48, y = 456 }, status_bg.Position)
    assert.are.same({ x = 264, y = 212 }, status_bg.Size)
    -- 技能卡逻辑 (1704,216,168,152)：y_eui = 1080 - 216 - 152 = 712。
    assert.are.same({ x = 1704, y = 712 }, skill_bg.Position)
    assert.are.same({ x = 168, y = 152 }, skill_bg.Size)
    -- 主卡子节点按父高 196 换算：score_caption y = 196 - 12 - 28 = 156。
    assert.are.same({ x = 12, y = 156 }, score_caption.Position)
    assert.are.same({ x = 72, y = 28 }, score_caption.Size)
    assert.are.equal(16, score_caption.FontSize)
    assert.are.same({ x = 92, y = 156 }, score_value.Position)
    assert.are.same({ x = 160, y = 28 }, score_value.Size)
    assert.are.equal(20, score_value.FontSize)
    -- 技能卡子节点按父高 152 换算：caption y = 152 - 12 - 24 = 116，name y = 152 - 116 - 24 = 12。
    assert.are.same({ x = 12, y = 116 }, skill_caption.Position)
    assert.are.same({ x = 144, y = 24 }, skill_caption.Size)
    assert.are.same({ x = 52, y = 44 }, skill_slot.Position)
    assert.are.same({ x = 64, y = 64 }, skill_slot.Size)
    assert.are.same({ x = 56, y = 48 }, skill_icon.Position)
    assert.are.same({ x = 56, y = 56 }, skill_icon.Size)
    assert.are.same({ x = 12, y = 12 }, skill_name.Position)
    assert.are.same({ x = 144, y = 24 }, skill_name.Size)
    -- 状态卡子节点按父高 212 换算：icon y = 212 - 14 - 24 = 174，name/time y = 212 - 12 - 28 = 172。
    assert.are.same({ x = 12, y = 174 }, status_icon.Position)
    assert.are.same({ x = 24, y = 24 }, status_icon.Size)
    assert.are.same({ x = 44, y = 172 }, status_name.Position)
    assert.are.same({ x = 88, y = 28 }, status_name.Size)
    assert.are.same({ x = 140, y = 172 }, status_time.Position)
    assert.are.same({ x = 112, y = 28 }, status_time.Size)
    assert.are.same({ x = 140, y = 12 }, protection_time.Position)
  end)

  it("工厂释放后拒绝创建节点和订阅，重复释放仍成功", function()
    local ui
    ui, restore = install_fake_ui(fake, { x = 1280, y = 720 })
    local factory = assert(ClientApp.Bootstrap.create_ui_factory())
    local image = assert(factory:create_image("first"))
    assert.are.equal(ui.root, ui.created[1].Parent)
    assert.is_true(factory:dispose())
    assert.is_nil(ui.created[1].Parent)
    assert.error_matches(function() factory:create_image("second") end, "ui_factory_disposed$", 1, false)
    assert.error_matches(function() image:on_click(function() end) end, "ui_factory_disposed$", 1, false)
    assert.are.equal(1, #ui.created)
    assert.is_true(factory:dispose())
    assert.are.equal(1, ui.removed)
  end)

  it("初始 HUD 几何持续拒写时回滚全部节点", function()
    local ui
    ui, restore = install_fake_ui(fake, { x = 1280, y = 720 })
    local attempts = 0
    ui.on_write = function(name, key)
      if name == "hud_card_bg" and key == "Size" then
        attempts = attempts + 1
        error("宿主拒绝 Size")
      end
    end
    local panel, err = ClientApp.Bootstrap.create_hud()
    assert.is_true(attempts > 0)
    assert.is_nil(panel)
    assert.is_string(err)
    assert.are.equal(35, #ui.created)
    assert.are.equal(#ui.created, ui.removed)
    for _, node in ipairs(ui.created) do
      assert.is_nil(node.Parent)
    end
  end)

  it("初始 HUD 几何瞬态拒写在构造返回前重试成功", function()
    local ui
    ui, restore = install_fake_ui(fake, { x = 1280, y = 720 })
    local attempts = 0
    ui.on_write = function(name, key)
      if name == "hud_card_bg" and key == "Size" then
        attempts = attempts + 1
        if attempts == 1 then
          error("宿主暂时拒绝 Size")
        end
      end
    end
    local panel, err = ClientApp.Bootstrap.create_hud()
    assert.is_not_nil(panel)
    assert.is_nil(err)
    assert.are.equal(2, attempts)
    assert.are.equal(176, require_created(ui, "hud_card_bg").Size.x)
    panel:dispose()
  end)

  local function reject_initial_text(ui, persistent)
    local attempts = { stat_score_caption = 0, color_title = 0 }
    ui.on_write = function(name, key)
      if key == "Text" and attempts[name] ~= nil then
        attempts[name] = attempts[name] + 1
        if persistent or attempts[name] == 1 then error("宿主拒绝初始文案") end
      end
    end
    return attempts
  end

  local function assert_initial_text(ui, attempts)
    assert.are.equal("积分", require_created(ui, "stat_score_caption").Text)
    assert.are.equal("选择蛇体配色", require_created(ui, "color_title").Text)
    assert.are.same({ stat_score_caption = 2, color_title = 2 }, attempts)
  end

  it("静态文案拒写后在公开构造返回前恢复", function()
    local ui
    ui, restore = install_fake_ui(fake, { x = 1920, y = 1080 })
    local attempts = reject_initial_text(ui)
    local hud = assert(ClientApp.Bootstrap.create_hud())
    local color = assert(ClientApp.Bootstrap.create_color_panel())
    assert_initial_text(ui, attempts)
    hud:dispose()
    color:dispose()
  end)

  it("静态文案持续拒写时公开构造回滚节点", function()
    local ui
    ui, restore = install_fake_ui(fake, { x = 1920, y = 1080 })
    local attempts = reject_initial_text(ui, true)
    local hud, hud_err = ClientApp.Bootstrap.create_hud()
    local color, color_err = ClientApp.Bootstrap.create_color_panel()
    assert.is_true(hud == nil)
    assert.is_true(color == nil)
    assert.is_string(hud_err)
    assert.is_string(color_err)
    assert.are.same({ stat_score_caption = 2, color_title = 2 }, attempts)
    assert.is_true(#ui.created > 0)
    assert.are.equal(#ui.created, ui.removed)
  end)

  it("静态文案拒写后由宿主空闲帧补写", function()
    local ui
    ui, restore = install_fake_ui(fake, { x = 1920, y = 1080 })
    local attempts = reject_initial_text(ui)
    assert(ClientApp.Bootstrap.init({ auto_mount = true }))
    fake:advance_frame(1 / 60)
    assert_initial_text(ui, attempts)
  end)

  for _, method in ipairs({ "Update", "Relayout" }) do
    it("静态文案拒写后由自持树 " .. method .. " 补写", function()
      local ui
      ui, restore = install_fake_ui(fake, { x = 1920, y = 1080 })
      local attempts = reject_initial_text(ui)
      local factory = assert(ClientApp.Bootstrap.create_ui_factory())
      local hud = UiKit.HudPanel.new(factory):Init()
      local color = UiKit.ColorPanel.new(factory):Init()
      assert.are.same({ stat_score_caption = 1, color_title = 1 }, attempts)
      if method == "Update" then
        hud:Update({})
        color:Update({})
      else
        assert.is_true(hud:Relayout(1920, 1080))
        assert.is_true(color:Relayout(1920, 1080))
      end
      assert_initial_text(ui, attempts)
      hud:dispose()
      color:dispose()
      factory:dispose()
    end)
  end

  it("静态文案拒写后由外部 Manual 树冲刷补写", function()
    local ui
    ui, restore = install_fake_ui(fake, { x = 1920, y = 1080 })
    local attempts = reject_initial_text(ui)
    local factory = assert(ClientApp.Bootstrap.create_ui_factory())
    local hud = UiKit.HudPanel.new(factory):Init()
    local color = UiKit.ColorPanel.new(factory):Init()
    assert.are.same({ stat_score_caption = 1, color_title = 1 }, attempts)
    local tree = Spoke.SpokeTree.spawn_manual(Spoke.LambdaEpoch.new(function(builder)
      hud:attach_spoke(builder)
      color:attach_spoke(builder)
    end))
    hud:Update({})
    color:Relayout(1920, 1080)
    assert.are.same({ stat_score_caption = 1, color_title = 1 }, attempts)
    assert.is_true(tree:has_pending())
    tree:flush()
    assert_initial_text(ui, attempts)
    assert.is_false(tree:has_pending())
    assert.is_nil(tree.fault)
    hud:dispose()
    color:dispose()
    tree:dispose()
    factory:dispose()
  end)

  for _, case in ipairs({
    { "HUD", ClientApp.Bootstrap.create_hud, "hud_card_bg", { x = 48, y = 680 }, {
      hud_card_bg = { { x = 48, y = 681 } },
      hud_status_bg = { { x = 48, y = 457 } },
      hud_skill_bg = { { x = 1704, y = 713 } },
    } },
    { "选色", ClientApp.Bootstrap.create_color_panel, "color_modal_mask", { x = 0, y = 0 }, {
      color_modal_bg = { { x = 420, y = 237 } },
    } },
  }) do
    it(case[1] .. " 画幅增高一像素时只写变化的引擎坐标", function()
      local ui
      ui, restore = install_fake_ui(fake, { x = 1920, y = 1080 })
      local panel = assert(case[2]())
      panel:Update({ local_entity_id = 7, snakes = { { entity_id = 7, score = 1 } } })
      assert.is_true(panel:Relayout(1920, 1080))
      assert.are.same(case[4], require_created(ui, case[3]).Position)
      local previous, writes = {}, {}
      for _, node in ipairs(ui.created) do previous[node.Name] = node.Position end
      for name, positions in pairs(case[5]) do
        assert.are.same({ x = positions[1].x, y = positions[1].y - 1 }, previous[name], name)
      end
      ui.on_write = function(name, key, value)
        if key == "Position" then
          writes[name] = writes[name] or {}
          table.insert(writes[name], value)
        end
      end
      assert.is_true(panel:Relayout(1920, 1081))
      local expected = case[5]
      assert.are.same(expected, writes)
      for _, node in ipairs(ui.created) do
        assert.are.same(expected[node.Name] and expected[node.Name][1] or previous[node.Name], node.Position, node.Name)
      end
      panel:dispose()
    end)
  end

  it("HUD 积分 setter 重入显隐时当场隐藏所有节点", function()
    local ui
    ui, restore = install_fake_ui(fake, { x = 1280, y = 720 })
    local hud = assert(ClientApp.Bootstrap.create_hud())
    local snake = {
      entity_id = 7, score = 10, held_skill = Protocol.SKILLS.INK_BOMB, buffs = { speed_boots_ticks = 30 },
    }
    local source = { local_entity_id = 7, snakes = { snake } }
    hud:Update(source)
    local names = {
      "hud_card_bg", "stat_score_caption", "stat_score_value", "hud_skill_bg", "skill_caption", "skill_slot_bg",
      "skill_name", "skill_icon", "hud_status_bg", "status_speed_boots_name", "status_speed_boots_time",
      "status_speed_boots_icon",
    }
    for _, name in ipairs(names) do
      assert.is_true(require_created(ui, name).Visible, name)
    end
    local observed = {}
    ui.on_write = function(name, key, value)
      if name == "stat_score_value" and key == "Text" and value == "99" then
        hud:set_visible(false)
        for index, target in ipairs(names) do
          observed[index] = require_created(ui, target).Visible
        end
      end
    end
    snake.score = 99
    hud:Update(source)
    for index, name in ipairs(names) do
      assert.is_false(observed[index], name)
      assert.is_false(require_created(ui, name).Visible, name)
    end
    assert.are.equal("99", require_created(ui, "stat_score_value").Text)
    hud:dispose()
  end)

  it("缺少 World 或 EuiManager 时安全返回 UI 不可用", function()
    local prev_world = _G.World
    _G.World = nil
    local factory, err = ClientApp.Bootstrap.create_ui_factory()
    _G.World = prev_world
    assert.is_nil(factory)
    assert.are.equal("ui_unavailable", err)

    local missing_factory, missing_err = ClientApp.Bootstrap.create_ui_factory()
    assert.is_nil(missing_factory)
    assert.is_not_nil(missing_err)
  end)

  for _, constructor in ipairs({ "UiKit", "Bootstrap" }) do
    it("选色文案重入同步隐藏遮罩和按钮 " .. constructor, function()
      local ui
      ui, restore = install_fake_ui(fake, { x = 1280, y = 720 })
      local color = constructor == "UiKit"
        and UiKit.ColorPanel.new(assert(ClientApp.Bootstrap.create_ui_factory())):Init()
        or assert(ClientApp.Bootstrap.create_color_panel({}))
      local mask = require_created(ui, "color_modal_mask")
      local button = require_created(ui, "color_4_button")
      color:Update({ snakes = {} })
      assert.is_true(mask.Visible)
      assert.is_true(button.Visible)
      local observed
      ui.on_write = function(name, key, value)
        if name == "color_status" and key == "Text" and value == "已提交配色，等待服务端确认" then
          color:set_visible(false)
          observed = { mask.Visible, button.Visible }
        end
      end
      assert.is_true(color:begin_select(4, "reentrant-color"))
      assert.are.same({ false, false }, observed)
      assert.is_false(mask.Visible)
      assert.is_false(button.Visible)
      color:dispose()
    end)
  end

  for _, transient in ipairs({ false, true }) do
    it("HUD 积分重入同步重排，首次拒写=" .. tostring(transient), function()
      local ui
      ui, restore = install_fake_ui(fake, { x = 1280, y = 720 })
      local hud = assert(ClientApp.Bootstrap.create_hud())
      local card = require_created(ui, "hud_card_bg")
      local snake = { entity_id = 7, score = 1 }
      local source = { local_entity_id = 7, snakes = { snake } }
      hud:Update(source)
      assert.are.equal(176, card.Size.x)
      local observed, attempts
      attempts = 0
      ui.on_write = function(name, key, value)
        if name == "stat_score_value" and key == "Text" and value == "2" then
          attempts = attempts + 1
          if transient and attempts == 1 then
            error("宿主暂时拒绝积分")
          end
          local ok = hud:Relayout(1920, 1080)
          observed = { ok, card.Size.x }
        end
      end
      snake.score = 2
      hud:Update(source)
      if transient and attempts == 1 then
        hud:Update(source)
      end
      assert.are.equal(transient and 2 or 1, attempts)
      assert.are.same({ true, 264 }, observed)
      assert.are.equal(264, card.Size.x)
      assert.are.equal("2", require_created(ui, "stat_score_value").Text)
      hud:dispose()
    end)
  end

  it("共享工厂的选色重排成功且不重试失败或已释放的 HUD", function()
    local ui
    ui, restore = install_fake_ui(fake, { x = 1280, y = 720 })
    local factory = assert(ClientApp.Bootstrap.create_ui_factory())
    local hud = UiKit.HudPanel.new(factory):Init()
    local color = UiKit.ColorPanel.new(factory):Init()
    local snake = { entity_id = 7, score = 1 }
    local source = { local_entity_id = 7, snakes = { snake } }
    hud:Update(source)
    local attempts, reject = 0, true
    ui.on_write = function(name, key, value)
      if name == "stat_score_value" and key == "Text" and value == "2" then
        attempts = attempts + 1
        if reject then error("宿主拒绝积分") end
      end
    end
    snake.score = 2
    hud:Update(source)
    assert.is_true(attempts > 0)
    local before = attempts
    local while_live = color:Relayout(1920, 1080)
    hud:dispose()
    local after_dispose = color:Relayout(1280, 720)
    reject = false
    color:Update({ snakes = {} })
    assert.is_true(after_dispose)
    assert.is_true(while_live)
    assert.are.equal(before, attempts)
    assert.are.equal("1", require_created(ui, "stat_score_value").Text)
    assert.are.equal(1280, require_created(ui, "color_modal_mask").Size.x)
    color:dispose()
    factory:dispose()
  end)

  it("外部 Manual 树的 HUD 再次 Update 后冲刷恢复瞬态拒写", function()
    local ui
    ui, restore = install_fake_ui(fake, { x = 1280, y = 720 })
    local factory = assert(ClientApp.Bootstrap.create_ui_factory())
    local hud = UiKit.HudPanel.new(factory):Init()
    local tree = Spoke.SpokeTree.spawn_manual(Spoke.LambdaEpoch.new(function(builder)
      hud:attach_spoke(builder)
    end))
    local snake = { entity_id = 7, score = 1 }
    local source = { local_entity_id = 7, snakes = { snake } }
    hud:Update(source)
    tree:flush()
    local score = require_created(ui, "stat_score_value")
    assert.are.equal("1", score.Text)
    local attempts, reject = 0, true
    ui.on_write = function(name, key, value)
      if name == "stat_score_value" and key == "Text" and value == "2" then
        attempts = attempts + 1
        if reject then error("宿主暂时拒绝积分") end
      end
    end
    snake.score = 2
    assert.are.equal(2, hud:Update(source).score)
    assert.are.equal("1", score.Text)
    assert.are.equal(0, attempts)
    tree:flush()
    assert.are.equal(1, attempts)
    assert.are.equal("1", score.Text)
    reject = false
    hud:Update(source)
    tree:flush()
    assert.is_nil(tree.fault)
    assert.are.equal(2, hud:view().score)
    assert.are.equal("2", score.Text)
    assert.are.equal(2, attempts)
    snake.score = 3
    hud:Update(source)
    tree:flush()
    assert.are.equal("3", score.Text)
    hud:dispose()
    assert.is_false(tree.is_detached)
    tree:dispose()
    factory:dispose()
  end)

  it("HUD 拒写的旧积分不得覆盖重入的新积分", function()
    local ui
    ui, restore = install_fake_ui(fake, { x = 1280, y = 720 })
    local hud = assert(ClientApp.Bootstrap.create_hud())
    local score = require_created(ui, "stat_score_value")
    local source = { local_entity_id = 7, snakes = { { entity_id = 7, score = 1 } } }
    hud:Update(source)
    local attempts, inner = 0, nil
    ui.on_write = function(name, field, value)
      if name == "stat_score_value" and field == "Text" and value == "2" then
        attempts = attempts + 1
        if attempts == 1 then
          source.snakes[1].score = 3
          hud:Update(source)
          inner = score.Text
          error("宿主拒绝旧积分")
        end
      end
    end
    source.snakes[1].score = 2
    hud:Update(source)
    assert.are.equal("3", inner)
    assert.are.equal("3", score.Text)
    hud:Update(source)
    assert.are.equal("3", score.Text)
    assert.are.equal(3, hud:view().score)
    assert.are.equal(1, attempts)
    hud:dispose()
  end)

  it("HUD 积分 ABA 外层写后抛错，返回与后续同值更新均保留最新积分", function()
    local ui
    ui, restore = install_fake_ui(fake, { x = 1280, y = 720 })
    assert.is_true(ClientApp.Bootstrap.init({ auto_mount = false }))
    local hud = assert(ClientApp.Bootstrap.create_hud())
    local function update(score)
      hud:Update({ local_entity_id = 7, snakes = { { entity_id = 7, score = score } } })
    end
    update(1)
    local score = require_created(ui, "stat_score_value")
    local nested, writes = nil, 0
    ui.on_write = function(name, field, value, backing)
      if name ~= "stat_score_value" or field ~= "Text" then return end
      writes = writes + 1
      if value == "2" then
        update(1)
        nested = score.Text
        backing.Text = value
        error("宿主写入旧积分后抛错")
      end
    end
    update(2)
    assert.are.equal("1", nested)
    assert.are.equal("1", score.Text)
    assert.are.equal(1, hud:view().score)
    local converged = writes
    update(1)
    fake:advance_frame(1 / 60)
    assert.are.equal("1", score.Text)
    assert.are.equal(converged, writes)
  end)

  for _, case in ipairs({
    { "HUD", ClientApp.Bootstrap.create_hud, "hud_card_bg", "stat_score_value" },
    { "选色", ClientApp.Bootstrap.create_color_panel, "color_modal_mask", "color_4_button_text" },
  }) do
    it(case[1] .. " 显隐 ABA 外层拒写后不重放旧隐藏", function()
      local ui
      ui, restore = install_fake_ui(fake, { x = 1280, y = 720 })
      local panel = assert(case[2]())
      panel:Update({ snakes = {} })
      local root, child = require_created(ui, case[3]), require_created(ui, case[4])
      assert.is_true(root.Visible)
      assert.is_true(child.Visible)
      local rejects, nested = 0, nil
      ui.on_write = function(name, field, value)
        if name == case[3] and field == "Visible" and not value then
          rejects = rejects + 1
          panel:set_visible(true)
          nested = { root.Visible, child.Visible }
          error("宿主拒绝旧隐藏")
        end
      end
      panel:set_visible(false)
      assert.are.same({ true, true }, nested)
      assert.is_true(root.Visible)
      assert.is_true(child.Visible)
      panel:set_visible(true)
      assert.are.equal(1, rejects)
      assert.is_true(root.Visible)
      assert.is_true(child.Visible)
    end)
  end

  it("HUD 成功的旧积分 setter 返回后恢复重入的新积分", function()
    local ui
    ui, restore = install_fake_ui(fake, { x = 1280, y = 720 })
    local hud = assert(ClientApp.Bootstrap.create_hud())
    local score = require_created(ui, "stat_score_value")
    local source = { local_entity_id = 7, snakes = { { entity_id = 7, score = 1 } } }
    hud:Update(source)
    local inner
    ui.on_write = function(name, field, value)
      if name == "stat_score_value" and field == "Text" and value == "2" then
        source.snakes[1].score = 3
        hud:Update(source)
        inner = score.Text
      end
    end
    source.snakes[1].score = 2
    hud:Update(source)
    assert.are.equal("3", inner)
    assert.are.equal("3", score.Text)
    assert.are.equal(3, hud:view().score)
    hud:dispose()
  end)

  it("HUD 尺寸 setter 重入重排后保留最新几何", function()
    local ui
    ui, restore = install_fake_ui(fake, { x = 1280, y = 720 })
    local hud = assert(ClientApp.Bootstrap.create_hud())
    local card = require_created(ui, "hud_card_bg")
    local observed
    ui.on_write = function(name, field, value)
      if name == "hud_card_bg" and field == "Size" and value.x == 264 then
        observed = { hud:Relayout(720, 1280), card.Size.x }
      end
    end
    assert.is_true(hud:Relayout(1920, 1080))
    assert.are.same({ true, 144 }, observed)
    assert.are.equal(144, card.Size.x)
    assert.is_true(hud:Relayout(720, 1280))
    assert.are.equal(144, card.Size.x)
    hud:dispose()
  end)

  it("HUD 和选色跨面板重入显隐时收敛到最新期望", function()
    local ui
    ui, restore = install_fake_ui(fake, { x = 1280, y = 720 })
    local hud = assert(ClientApp.Bootstrap.create_hud())
    local color = assert(ClientApp.Bootstrap.create_color_panel())
    hud:Update({ snakes = {} })
    color:Update({ snakes = {} })
    local card = require_created(ui, "hud_card_bg")
    local score = require_created(ui, "stat_score_value")
    local mask = require_created(ui, "color_modal_mask")
    local calls = 0
    ui.on_write = function(name, field, value)
      if field == "Visible" and value == false then
        if name == "hud_card_bg" then
          calls = calls + 1
          color:set_visible(false)
        elseif name == "color_modal_mask" then
          calls = calls + 1
          hud:set_visible(true)
        end
      end
    end
    hud:set_visible(false)
    assert.are.equal(2, calls)
    assert.is_true(card.Visible)
    assert.is_true(score.Visible)
    assert.is_false(mask.Visible)
    hud:set_visible(true)
    assert.is_true(card.Visible)
    assert.is_true(score.Visible)
    ui.on_write = nil
    hud:set_visible(false)
    assert.is_false(card.Visible)
    assert.is_false(score.Visible)
    hud:dispose()
    color:dispose()
  end)
end)

