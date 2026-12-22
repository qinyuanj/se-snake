-- 宿主引擎 type() 语义回归：SE 全局 type 对引擎对象返回类名时，RemoteEvent 与 Vector3 适配仍正确工作。
local FakeHost = require("tests.support.fake_host")
local FakeWorld = require("tests.support.fake_world")
local Protocol = require("common.arena_messages.api").Protocol
local ServerApp = require("server.gate.api")
local ClientApp = require("client.gate.api")

local function make_snapshot(seq, x_m, y_m)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.SNAPSHOT, seq, {
    tick = seq * Protocol.SNAPSHOT.INTERVAL_TICKS,
    snakes = {
      {
        entity_id = 7,
        kind = Protocol.ENTITY_KINDS.PLAYER,
        account_id = "acc-1",
        color_index = 3,
        x_m = x_m,
        y_m = y_m,
        heading_rad = 0,
        score = 5,
        held_skill = nil,
        segments = {},
        attributes = { speed_tier = 0, size_tier = 0, magnet_tier = 0 },
        buffs = {
          speed_boots_ticks = 0,
          giantize_ticks = 0,
          vacuum_ticks = 0,
          golden_bell_ticks = 0,
          protection_ticks = 0,
          mud_slowed = false,
        },
        leaving = false,
      },
    },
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

describe("宿主引擎 type() 语义回归", function()
  local fake
  local restore_world
  local original_type

  before_each(function()
    ServerApp.Host.dispose()
    ClientApp.Bootstrap.dispose()
    fake = FakeHost.new()
    fake:install()
    original_type = _G.type
  end)

  after_each(function()
    _G.type = original_type
    if restore_world ~= nil then
      restore_world()
      restore_world = nil
    end
    ServerApp.Host.dispose()
    ClientApp.Bootstrap.dispose()
    fake:uninstall()
  end)

  it("RemoteEvent 被 type 报为类名时双端挂载与释放成功", function()
    local original_new = fake.RemoteEvent.New
    fake.RemoteEvent.New = function(name)
      local remote = original_new(name)
      return fake:tag_engine_type(remote, "RemoteEvent")
    end

    local outcome = {}
    local ok, err = pcall(function()
      return fake:with_engine_type(function()
        outcome.server_ok, outcome.server_err = ServerApp.Host.mount()
        outcome.client_ok, outcome.client_err = ClientApp.Bootstrap.init({ local_account_id = "acc-1" })
        outcome.client_dispose_ok = ClientApp.Bootstrap.dispose()
        outcome.server_dispose_ok = ServerApp.Host.dispose()
      end)
    end)

    fake.RemoteEvent.New = original_new
    _G.type = original_type

    assert.is_true(ok, tostring(err))
    assert.is_true(outcome.server_ok, tostring(outcome.server_err))
    assert.is_true(outcome.client_ok, tostring(outcome.client_err))
    assert.is_true(outcome.client_dispose_ok)
    assert.is_true(outcome.server_dispose_ok)
    assert.are.equal(original_type, _G.type)
  end)

  it("返回缺少结构方法的普通表或被标记空表时初始化仍失败回滚且可重试", function()
    local original_new = fake.RemoteEvent.New
    fake.RemoteEvent.New = function(name)
      if name == Protocol.CHANNELS.COMMAND then
        return { FireAllClients = function() end }
      end
      return {}
    end
    assert.is_false(ServerApp.Host.mount())
    assert.is_false(ClientApp.Bootstrap.init({ local_account_id = "acc-1" }))
    assert.is_nil(ClientApp.Bootstrap.view())
    assert.are.equal(0, fake.heartbeat:listener_count())
    assert.are.equal(0, fake.run_service.FrameUpdate:listener_count())

    fake.RemoteEvent.New = function()
      return fake:tag_engine_type({}, "RemoteEvent")
    end
    local tagged_server_ok, tagged_client_ok = fake:with_engine_type(function()
      local server_ok = ServerApp.Host.mount()
      local client_ok = ClientApp.Bootstrap.init({ local_account_id = "acc-1" })
      return server_ok, client_ok
    end)
    assert.is_false(tagged_server_ok)
    assert.is_false(tagged_client_ok)
    assert.are.equal(original_type, _G.type)
    assert.are.equal(0, fake.heartbeat:listener_count())
    assert.are.equal(0, fake.run_service.FrameUpdate:listener_count())

    fake.RemoteEvent.New = original_new
    assert.is_true(ServerApp.Host.mount())
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1" }))
    assert.is_true(ClientApp.Bootstrap.dispose())
    assert.is_true(ServerApp.Host.dispose())
  end)

  it("Vector3 被 type 报为 FVector3 且分量可写时相机同步原地复用向量", function()
    local world
    world, restore_world = FakeWorld.install(fake, { vector3_class_name = "FVector3" })
    _G.CFrame = {
      LookAlong = function(position, direction)
        return { position = position, direction = direction }
      end,
    }

    local outcome = {}
    local ok, err = pcall(function()
      return fake:with_engine_type(function()
        outcome.server_ok, outcome.server_err = ServerApp.Host.mount()
        outcome.client_ok, outcome.client_err = ClientApp.Bootstrap.init({ local_account_id = "acc-1" })
        outcome.attach_ok = ClientApp.Bootstrap.attach_visual_factory()
        fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(
          Protocol.encode_envelope(make_snapshot(1, 12, -8))
        )
        fake.run_service.FrameUpdate:Fire(1 / 60)
        outcome.has_target = ClientApp.Bootstrap.view().camera.has_target
        outcome.first_focus = world.camera.Focus
        outcome.focus_x_before = world.camera.Focus and world.camera.Focus.x
        outcome.baseline_calls = world.vector3_calls

        for seq = 2, 10 do
          fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(
            Protocol.encode_envelope(make_snapshot(seq, 12 + seq * 2, -8 + seq))
          )
          fake.run_service.FrameUpdate:Fire(1 / 60)
        end

        outcome.after_calls = world.vector3_calls
        outcome.focus_x_after = world.camera.Focus and world.camera.Focus.x
        outcome.same_focus_ref = world.camera.Focus ~= nil and world.camera.Focus == outcome.first_focus
        outcome.focus_engine_type = world.camera.Focus and type(world.camera.Focus) or nil
        outcome.client_dispose_ok = ClientApp.Bootstrap.dispose()
        outcome.server_dispose_ok = ServerApp.Host.dispose()
      end)
    end)

    _G.type = original_type

    assert.is_true(ok, tostring(err))
    assert.is_true(outcome.server_ok, tostring(outcome.server_err))
    assert.is_true(outcome.client_ok, tostring(outcome.client_err))
    assert.is_true(outcome.attach_ok)
    assert.is_true(outcome.has_target)
    assert.is_not_nil(outcome.first_focus)
    assert.are.equal("FVector3", outcome.focus_engine_type)
    assert.is_true(outcome.focus_x_after ~= outcome.focus_x_before, "快照移动后相机 Focus 坐标应更新")
    assert.is_true(outcome.same_focus_ref, "分量可写时相机应原地复用预分配 Vector3 引用")
    assert.are.equal(outcome.baseline_calls, outcome.after_calls, "稳态相机与渲染同步不应再调用 Vector3.New 分配新向量")
    assert.is_true(outcome.client_dispose_ok)
    assert.is_true(outcome.server_dispose_ok)
    assert.are.equal(original_type, _G.type)
  end)
end)
