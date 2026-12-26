-- 宿主引擎 type() 语义回归：SE 全局 type 对引擎对象返回类名时，RemoteEvent 与 Vector3 适配仍正确工作。
local Protocol = require("common.arena_messages.api").Protocol
local ServerApp = require("server.gate.api")
local ClientApp = require("client.gate.api")
local H = require("tests.support.arena_test_helpers")
local FakeHost = require("tests.support.fake_host")
local FakeWorld = require("tests.support.fake_world")

local eq, same, ok_t = assert.are.equal, assert.are.same, assert.is_true
local SH, CB = ServerApp.Host, ClientApp.Bootstrap

describe("宿主引擎 type() 语义回归", function()
  local fake, restore_world, orig_type, orig_cframe

  before_each(function()
    SH.dispose()
    CB.dispose()
    fake = FakeHost.new()
    fake:install()
    orig_type, orig_cframe = _G.type, _G.CFrame
  end)

  after_each(function()
    _G.type, _G.CFrame = orig_type, orig_cframe
    if restore_world ~= nil then restore_world() end
    restore_world = nil
    SH.dispose()
    CB.dispose()
    fake:uninstall()
  end)

  local function run_lifecycle(body)
    local ok, err = pcall(function()
      return fake:with_engine_type(function()
        local s_ok, s_err = SH.mount()
        local c_ok, c_err = CB.init({ local_account_id = "acc-1" })
        ok_t(s_ok, tostring(s_err))
        ok_t(c_ok, tostring(c_err))
        if body ~= nil then body() end
        local cd, sd = CB.dispose(), SH.dispose()
        same({ true, true }, { cd, sd })
      end)
    end)
    _G.type = orig_type
    ok_t(ok, tostring(err))
    eq(orig_type, _G.type)
  end

  it("RemoteEvent 类名对象正常挂载释放，非法表或标记空表失败回滚且可重试", function()
    local orig_new = fake.RemoteEvent.New
    fake.RemoteEvent.New = function(name)
      return fake:tag_engine_type(orig_new(name), "RemoteEvent")
    end
    run_lifecycle()
    for _, tagged in ipairs({ false, true }) do
      fake.RemoteEvent.New = function(name)
        if tagged then return fake:tag_engine_type({}, "RemoteEvent") end
        if name == Protocol.CHANNELS.COMMAND then return { FireAllClients = tostring } end
        return {}
      end
      local s_ok, c_ok
      if tagged then
        s_ok, c_ok = fake:with_engine_type(function()
          return SH.mount(), CB.init({ local_account_id = "acc-1" })
        end)
      else
        s_ok, c_ok = SH.mount(), CB.init({ local_account_id = "acc-1" })
      end
      assert.is_nil(CB.view())
      same({ false, false, orig_type, 0, 0 }, {
        s_ok, c_ok, _G.type, fake.heartbeat:listener_count(), fake.run_service.FrameUpdate:listener_count(),
      })
    end
    fake.RemoteEvent.New = orig_new
    local s3, c3 = SH.mount(), CB.init({ local_account_id = "acc-1" })
    local cd, sd = CB.dispose(), SH.dispose()
    same({ true, true, true, true }, { s3, c3, cd, sd })
  end)

  it("Vector3 被 type 报为 FVector3 且分量可写时相机同步原地复用向量", function()
    local world
    world, restore_world = FakeWorld.install(fake, { vector3_class_name = "FVector3" })
    _G.CFrame = {
      LookAlong = function(pos, dir)
        return { position = pos, direction = dir }
      end,
    }
    run_lifecycle(function()
      ok_t(CB.attach_visual_factory())
      local remote, f0, c0, x0 = fake:remote(Protocol.CHANNELS.SNAPSHOT), nil, nil, nil
      local lp = {
        entity_id = 7, account_id = "acc-1", gold_beans = 0, paradise_coins = 0, lifetime_revive_count = 0,
        session_revive_count = 0, upgrades = { SNAKE_BODY = 0, SPEED = 0, SIZE = 0, MAGNET = 0, REVIVE_TIME_CARD = 0 },
      }
      for seq = 1, 10 do
        local s = H.make_snake({ entity_id = 7, color_index = 3, x_m = 10 + seq * 2, y_m = -9 + seq, score = 5 })
        local snap = H.make_snapshot({ seq = seq, tick = seq * 3, snakes = { s }, local_player = lp })
        remote:FireAllClients(Protocol.encode_envelope(snap))
        fake.run_service.FrameUpdate:Fire(1 / 60)
        if seq == 1 then
          ok_t(CB.view().camera.has_target)
          f0, c0 = assert(world.camera.Focus), world.vector3_calls
          x0 = f0.x
        end
      end
      same({ "FVector3", true, c0 }, { type(world.camera.Focus), world.camera.Focus == f0, world.vector3_calls })
      ok_t(world.camera.Focus.x ~= x0, "快照移动后相机 Focus 坐标应更新")
    end)
  end)
end)
