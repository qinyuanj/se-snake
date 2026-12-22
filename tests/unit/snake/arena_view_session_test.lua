local Protocol = require("common.arena_messages.api").Protocol
local Kernel = require("common.arena_rules.api")
local ArenaViewApi = require("client.arena_view.api")
local ClientApp = require("client.gate.api")
local FakeVisualFactory = require("tests.support.fake_visual_factory")
local FakeHost = require("tests.support.fake_host")

local function make_snake(account_id, golden_bell_ticks)
  return {
    entity_id = 7,
    kind = Protocol.ENTITY_KINDS.PLAYER,
    account_id = account_id,
    color_index = 3,
    x_m = 12,
    y_m = -8,
    heading_rad = 0,
    score = 10,
    segments = {},
    attributes = { speed_tier = 0, size_tier = 0, magnet_tier = 0 },
    buffs = {
      speed_boots_ticks = 0,
      giantize_ticks = 0,
      vacuum_ticks = 0,
      golden_bell_ticks = golden_bell_ticks or 0,
      protection_ticks = 0,
      mud_slowed = false,
    },
    leaving = false,
  }
end

local function make_snapshot(seq, tick, snakes)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.SNAPSHOT, seq, {
    tick = tick,
    snakes = snakes or {},
    pickups = {},
    placed = {},
    projectiles = {},
    effects = {},
    revive_waiting = {},
  })
end

local function make_event(seq, events)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.EVENT, seq, { events = events })
end

describe("client ArenaView 无头会话", function()
  it("复用只读视图并在补设本地账号后立即刷新相机目标", function()
    assert.is_not_nil(ArenaViewApi.ArenaView)
    local arena_view = ArenaViewApi.ArenaView.new()
    local initial_view = arena_view:view()
    assert.is_nil(initial_view.local_entity_id)
    assert.is_false(initial_view.camera.has_target)

    assert.is_true(arena_view:receive_message(make_snapshot(1, 10, {
      make_snake("acc-1"),
    })))
    assert.are.equal(10, arena_view:view().latest_tick)
    assert.are.equal(12, arena_view:view().snakes[1].x_m)
    assert.is_nil(arena_view:view().local_entity_id)

    arena_view:set_local_account_id("acc-1")
    local resolved_view = arena_view:view()
    assert.are.equal(7, resolved_view.local_entity_id)
    assert.is_true(resolved_view.camera.has_target)
    assert.are.equal(12, resolved_view.camera.x_m)
    assert.are.equal(-8, resolved_view.camera.y_m)
    assert.are.equal(initial_view, resolved_view)
    assert.are.equal(initial_view, arena_view:advance(1 / 60))
    assert.has_error(function()
      resolved_view.latest_tick = 99
    end)
  end)
end)

describe("client ArenaView 双流生命周期", function()
  it("延迟挂接同一工厂立即补建两条独立流并幂等释放", function()
    local arena_view = ArenaViewApi.ArenaView.new()
    assert.is_true(arena_view:receive_message(make_snapshot(1, 60, {
      make_snake("acc-1", 300),
    })))
    local factory = FakeVisualFactory.new()

    assert.is_true(arena_view:attach_factory(factory))
    assert.are.equal(2, factory.active_count)
    local head = factory:find_active("SnakeHead")
    local shield = factory:find_active("GoldenBellShield")
    assert.are.equal(1, head.id)
    assert.are.equal(1, shield.id)
    assert.are_not.equal(head, shield)

    assert.is_true(arena_view:attach_factory(factory))
    assert.are.equal(2, factory.create_count)
    assert.is_true(arena_view:dispose())
    assert.is_true(arena_view:dispose())
    assert.are.equal(0, factory.active_count)
    assert.are.equal(2, factory.destroy_count)
    assert.is_true(head.destroyed)
    assert.is_true(shield.destroyed)
  end)

  it("旧快照不穿透技能流而事件直通且不冗余同步实体流", function()
    local arena_view = ArenaViewApi.ArenaView.new()
    local factory = FakeVisualFactory.new()
    assert.is_true(arena_view:attach_factory(factory))
    assert.is_true(arena_view:receive_message(make_snapshot(2, 61, {
      make_snake("acc-1", 300),
    })))
    local head = factory:find_active("SnakeHead")
    local shield = factory:find_active("GoldenBellShield")
    local entity_update_count = head.update_count

    local accepted, error_code = arena_view:receive_message(make_snapshot(1, 62, {
      make_snake("acc-1", 0),
    }))
    assert.is_false(accepted)
    assert.are.equal("stale_snapshot", error_code)
    assert.is_true(shield.active)
    assert.are.equal(entity_update_count, head.update_count)

    accepted = arena_view:receive_message(make_event(3, {
      {
        event_type = Protocol.EVENT_TYPES.SKILL_CAST,
        tick = 62,
        entity_id = 7,
        skill = Protocol.SKILLS.INK_BOMB,
        x_m = 0,
        y_m = 0,
        heading_rad = 0,
        target_x_m = 20,
        target_y_m = 0,
        radius_m = 5,
        duration_ticks = 18,
      },
    }))
    assert.is_false(accepted)
    assert.is_not_nil(factory:find_active("InkBombWarning"))
    assert.are.equal(entity_update_count, head.update_count)
  end)

  it("两流渲染异常分别隔离且不阻断相机推进", function()
    local factory = FakeVisualFactory.new()
    local create = factory.create
    factory.fail_kind = nil
    function factory:create(descriptor)
      if descriptor.kind == self.fail_kind then
        error("simulated_render_failure")
      end
      return create(self, descriptor)
    end

    factory.fail_kind = "GoldenBellShield"
    local skill_failure_view = ArenaViewApi.ArenaView.new({
      local_account_id = "acc-1",
      factory = factory,
    })
    assert.is_true(skill_failure_view:receive_message(make_snapshot(1, 60, {
      make_snake("acc-1", 300),
    })))
    assert.is_not_nil(factory:find_active("SnakeHead"))
    assert.is_true(skill_failure_view:advance(1 / 60).camera.has_target)

    factory.fail_kind = "SnakeHead"
    local entity_failure_view = ArenaViewApi.ArenaView.new({
      local_account_id = "acc-1",
      factory = factory,
    })
    assert.is_true(entity_failure_view:receive_message(make_snapshot(1, 60, {
      make_snake("acc-1", 300),
    })))
    assert.is_true(entity_failure_view:advance(1 / 60).camera.has_target)
    assert.are.equal(12, entity_failure_view:view().camera.x_m)
  end)
end)

describe("client ArenaView 宿主集成", function()
  local fake
  local original_create_visual_factory

  before_each(function()
    ClientApp.Bootstrap.dispose()
    fake = FakeHost.new()
    fake:install()
  end)

  after_each(function()
    if original_create_visual_factory ~= nil then
      ClientApp.Bootstrap.create_visual_factory = original_create_visual_factory
      original_create_visual_factory = nil
    end
    ClientApp.Bootstrap.dispose()
    fake:uninstall()
  end)

  it("单次自动挂载只请求一份渲染工厂", function()
    local factory = FakeVisualFactory.new()
    local create_count = 0
    original_create_visual_factory = ClientApp.Bootstrap.create_visual_factory
    ClientApp.Bootstrap.create_visual_factory = function()
      create_count = create_count + 1
      return factory
    end

    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1", auto_mount = true }))
    assert.are.equal(1, create_count)
  end)

  it("手动挂接同一工厂同时驱动两流并公开宿主只读视图", function()
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1" }))
    local factory = FakeVisualFactory.new()
    assert.is_not_nil(ClientApp.Bootstrap.create_visual_renderer(factory))
    local snake = make_snake(Kernel.AccountToken.encode("acc-1"), 300)

    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(assert(Protocol.encode(
      make_snapshot(1, 60, { snake })
    )))
    assert.is_not_nil(factory:find_active("SnakeHead"))
    assert.is_not_nil(factory:find_active("GoldenBellShield"))
    local view = assert(ClientApp.Bootstrap.view())
    assert.are.equal(7, view.local_entity_id)
    assert.is_true(view.camera.has_target)
    assert.has_error(function()
      view.latest_tick = 99
    end)

    assert.is_true(ClientApp.Bootstrap.dispose())
    assert.is_nil(ClientApp.Bootstrap.view())
    assert.are.equal(0, factory.active_count)
  end)
end)
