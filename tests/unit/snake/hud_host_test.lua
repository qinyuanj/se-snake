local FakeHost = require("tests.support.fake_host")
local ClientApp = require("client.gate.api")

local function install_fake_ui(fake, resolution)
  local root = { kind = "EUIRootNode" }
  local eui_manager = {
    GetRootNode = function(_, self)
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
    vector2_calls = 0,
  }
  local prev_world = _G.World
  local prev_vector2 = _G.Vector2
  _G.World = {
    CreateUnit = function(_, unit_type, values)
      local node = {
        unit_type = unit_type,
        Parent = values.Parent,
        Text = values.Text,
        Image = values.Image,
        Visible = values.Visible,
        FontSize = values.FontSize,
        Position = values.Position,
        Size = values.Size,
      }
      ui.created[#ui.created + 1] = node
      return node
    end,
  }
  _G.Vector2 = {
    New = function(x, y)
      ui.vector2_calls = ui.vector2_calls + 1
      return { x = x, y = y }
    end,
  }
  return ui, function()
    _G.World = prev_world
    _G.Vector2 = prev_vector2
  end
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

  it("create_ui_factory 在宿主适配层经 World:CreateUnit 创建 EggyUI 普通控件并返回节点适配器", function()
    local ui
    ui, restore = install_fake_ui(fake, { x = 1280, y = 720 })
    assert.is_not_nil(ClientApp.Bootstrap.create_ui_factory)
    local factory = assert(ClientApp.Bootstrap.create_ui_factory())
    local label = assert(factory:create_label("score"))
    local image = assert(factory:create_image("icon"))

    assert.are.equal(2, #ui.created)
    assert.are.equal("EUITextLabel", ui.created[1].unit_type)
    assert.are.equal("EUIImage", ui.created[2].unit_type)
    assert.are.equal(ui.root, ui.created[1].Parent)
    assert.are.equal(ui.root, ui.created[2].Parent)
    assert.are.equal(false, ui.created[1].Visible)
    assert.are.equal(false, ui.created[2].Visible)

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
  end)

  it("create_hud 组装面板并在 GetDeviceResolution 上完成首次原地重排", function()
    local ui
    ui, restore = install_fake_ui(fake, { x = 1280, y = 720 })
    assert.is_not_nil(ClientApp.Bootstrap.create_hud)
    local panel = assert(ClientApp.Bootstrap.create_hud())
    assert.is_not_nil(panel)
    assert.is_true(#ui.created >= 31, "HUD 应经宿主适配入口创建全部 EUI 节点")
    local first = ui.created[1]
    assert.are.equal("EUITextLabel", first.unit_type)
    assert.are.same({ x = 16, y = 576 }, first.Position)
    assert.are.same({ x = 64, y = 21 }, first.Size)
    assert.are.equal(16, first.FontSize)

    local before_count = #ui.created
    assert.is_true(panel:Relayout(1920, 1080))
    assert.are.equal(before_count, #ui.created)
    assert.are.same({ x = 24, y = 864 }, first.Position)
    assert.are.same({ x = 96, y = 32 }, first.Size)
    assert.are.equal(24, first.FontSize)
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
end)
