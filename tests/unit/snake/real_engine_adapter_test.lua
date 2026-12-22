-- 真实引擎宿主适配测试：入口启动、Players 生命周期、GM 自定义事件、Task 异步与 UI/摇杆挂载。
local FakeHost = require("tests.support.fake_host")
local FakeServices = require("tests.support.fake_services")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local ServerApp = require("server.gate.api")
local ClientApp = require("client.gate.api")

local Config = Kernel.Config
local FIXED_STEP_S = 1 / Config.TICK_RATE

local function install_fake_engine(fake, resolution)
  resolution = resolution or { x = 1280, y = 720 }
  local root = { kind = "EUIRootNode" }
  local eui_manager = {
    GetRootNode = function()
      return root
    end,
    GetDeviceResolution = function()
      return { x = resolution.x, y = resolution.y }
    end,
  }
  fake.local_player.PlayerGui = { EuiManager = eui_manager }
  fake.players_service.LocalPlayer = fake.local_player

  local camera = {
    Pitch = 0,
    Yaw = 0,
    Distance = 0,
    Focus = nil,
    Position = nil,
    CFrame = nil,
    FieldOfView = 60,
  }
  local world_service = {
    CurrentCamera = camera,
  }
  fake.services.World = world_service

  local state = {
    root = root,
    nodes = {},
    joysticks = {},
    render_units = {},
    camera = camera,
    resolution = resolution,
  }

  local prev = {
    World = _G.World,
    Vector2 = _G.Vector2,
    Vector3 = _G.Vector3,
    Color = _G.Color,
    Color3 = _G.Color3,
    Enums = _G.Enums,
  }

  _G.Vector2 = {
    New = function(x, y)
      return { x = x, y = y }
    end,
  }
  _G.Vector3 = {
    New = function(x, y, z)
      return { x = x, y = y, z = z }
    end,
  }
  _G.Color = {
    New = function(r, g, b, a)
      return { r = r, g = g, b = b, a = a }
    end,
  }
  _G.Color3 = {
    FromRGB = function(r, g, b)
      return { r = r, g = g, b = b }
    end,
  }
  _G.Enums = {
    SkinSlotIndex = { ALL = 0, SLOT_1 = 0 },
    ModelColorIndex = { MODEL_COLOR_1 = 1 },
    CurrencyType = { GOLD = 1, GALLERY = 0 },
    CameraMode = { NONE = 0, EGGY = 1, SCRIPTABLE = 2, FOLLOW = 3 },
  }

  local function copy_values(values)
    local node = {}
    if type(values) == "table" then
      for key, value in pairs(values) do
        node[key] = value
      end
    end
    return node
  end

  _G.World = {
    CurrentCamera = camera,
    CreateUnit = function(_, unit_type, values)
      if unit_type == "RenderUnit" then
        local unit = copy_values(values)
        unit.unit_type = unit_type
        unit.SetRenderMeshWithDefaultSkin = function(self, mesh_id)
          self.mesh_id = mesh_id
          self.mesh_attempts = self.mesh_attempts or {}
          self.mesh_attempts[#self.mesh_attempts + 1] = mesh_id
          return mesh_id ~= "custom://missing"
        end
        unit.SetSlotModelColor = function(self, slot, color_index, color3)
          self.color3 = color3
          self.color_calls = self.color_calls or {}
          self.color_calls[#self.color_calls + 1] = {
            slot = slot,
            color_index = color_index,
            color = color3,
          }
        end
        unit.Destroy = function(self)
          self.destroyed = true
        end
        state.render_units[#state.render_units + 1] = unit
        return unit
      end
      if type(unit_type) ~= "string" or unit_type:sub(1, 3) ~= "EUI" then
        return nil
      end
      local node = copy_values(values)
      node.unit_type = unit_type
      node.OnClicked = FakeServices.Signal.new()
      node.OnValueChanged = FakeServices.Signal.new()
      node.RemoveFromParent = function(self)
        self.removed_from_parent = true
      end
      node.Destroy = function(self)
        self.destroyed = true
      end
      state.nodes[#state.nodes + 1] = node
      if unit_type == "EUIJoystick" then
        state.joysticks[#state.joysticks + 1] = node
      end
      return node
    end,
  }

  local function restore()
    _G.World = prev.World
    _G.Vector2 = prev.Vector2
    _G.Vector3 = prev.Vector3
    _G.Color = prev.Color
    _G.Color3 = prev.Color3
    _G.Enums = prev.Enums
    fake.services.World = nil
  end

  return state, restore
end

local function find_node(state, name)
  for i = 1, #state.nodes do
    if state.nodes[i].Name == name then
      return state.nodes[i]
    end
  end
  return nil
end

local function send_command(fake, message)
  local payload = assert(Protocol.encode_envelope(message))
  fake:remote(Protocol.CHANNELS.COMMAND):FireServer(payload)
end

local function enter_and_select(fake, color_index)
  send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
    request_id = "enter-1",
  }))
  send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
    request_id = "color-1",
    color_index = color_index or 3,
  }))
  fake:advance_time(FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)
  local out = fake:outbound(Protocol.CHANNELS.SNAPSHOT)
  return assert(Protocol.decode(out[#out].payload))
end

local function drive_until_revive_waiting(fake)
  local max_ticks = math.ceil((Config.ARENA.WIDTH_M / Config.MOVEMENT.BASE_SPEED_MPS + 10) * Config.TICK_RATE)
  local max_rounds = math.ceil(max_ticks / Protocol.SNAPSHOT.INTERVAL_TICKS)
  for _ = 1, max_rounds do
    fake:advance_time(FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)
    local out = fake:outbound(Protocol.CHANNELS.SNAPSHOT)
    local snap = assert(Protocol.decode(out[#out].payload))
    if #snap.revive_waiting == 1 then
      return snap
    end
  end
  error("玩家未在预期时间内进入复活等待态")
end

describe("真实引擎宿主接入与入口启动", function()
  local fake
  local restore_engine

  before_each(function()
    ServerApp.Host.dispose()
    ClientApp.Bootstrap.dispose()
    fake = FakeHost.new()
    fake:install()
  end)

  after_each(function()
    if restore_engine ~= nil then
      restore_engine()
      restore_engine = nil
    end
    ServerApp.Host.dispose()
    ClientApp.Bootstrap.dispose()
    fake:uninstall()
  end)

  it("server.main 与 client.main 分别执行 Host.mount 与 Bootstrap.init 并自动挂载 UI", function()
    local engine
    engine, restore_engine = install_fake_engine(fake)
    package.loaded["server.main"] = nil
    package.loaded["client.main"] = nil

    assert.is_true(require("server.main"))
    assert.are.equal(1, fake.heartbeat:listener_count())
    assert.are.equal(0, fake.run_service.FrameUpdate:listener_count())
    assert.is_true(require("client.main"))
    assert.is_not_nil(ClientApp.Bootstrap.projection())
    assert.is_not_nil(ClientApp.Bootstrap.input())
    assert.are.equal(1, fake.run_service.FrameUpdate:listener_count())

    assert.is_not_nil(find_node(engine, "color_title"))
    assert.is_not_nil(find_node(engine, "stat_score_caption"))
    assert.are.equal(1, #engine.joysticks)
    assert.is_true(engine.joysticks[1].Enabled)
  end)

  it("双端 RemoteEvent 使用单 table envelope 经 Protocol 编解码并拒绝版本不匹配", function()
    local engine
    engine, restore_engine = install_fake_engine(fake)
    assert.is_true(ServerApp.Host.mount())
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1" }))

    fake:add_player(fake.local_player)
    enter_and_select(fake, 5)

    fake:advance_time(FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)
    local out = fake:outbound(Protocol.CHANNELS.SNAPSHOT)
    assert.is_true(#out > 0)
    local envelope = out[#out].payload
    assert.is_table(envelope)
    assert.are.equal(Protocol.VERSION, envelope.version)
    assert.is_string(envelope.wire)
    local decoded = assert(Protocol.decode(envelope))
    assert.are.equal(Protocol.MESSAGE_TYPES.SNAPSHOT, decoded.type)

    local projection = assert(ClientApp.Bootstrap.projection())
    local before_tick = projection:latest_tick()
    local tampered = {
      version = Protocol.VERSION + 1,
      wire = envelope.wire,
    }
    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(tampered)
    assert.are.equal(before_tick, projection:latest_tick())
    assert.is_not_nil(engine.camera)
  end)

  it("client 启动时 ENTER_ROOM 早于 Host 挂载丢失后会自动重试并进入房间", function()
    assert.is_true(ClientApp.Bootstrap.init({ auto_mount = true }))
    fake:add_player(fake.local_player)
    assert.is_true(ServerApp.Host.mount())
    local projection = assert(ClientApp.Bootstrap.projection())
    assert.is_nil(projection:view().local_player)

    fake:advance_frame(0.7)
    local input = assert(ClientApp.Bootstrap.input())
    local selected, select_err = input:select_color(4)
    assert.is_true(selected, select_err)
    fake:advance_time(FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)

    local view = projection:view()
    assert.is_not_nil(view.local_player)
    assert.are.equal("acc-1", view.local_player.account_id)
    assert.is_true(#view.snakes >= 1)
  end)

  it("Host.mount 补齐在线玩家并在 PlayerAdding/PlayerRemoving 中经函数形态幂等清理且不掉落", function()
    fake:add_player(fake.local_player)
    local account_store = fake:account_store()
    account_store.data["acc-1"] = {
      schema_version = ServerApp.Persistence.SCHEMA_VERSION,
      gold_beans = 20,
      paradise_coins = 100,
      lifetime_kill_count = 0,
      lifetime_revive_count = 0,
      permanent_levels = {
        SNAKE_BODY = 0,
        SPEED = 0,
        SIZE = 0,
        MAGNET = 0,
        REVIVE_TIME_CARD = 0,
      },
    }

    assert.is_true(ServerApp.Host.mount())
    assert.are.equal("loaded", ServerApp.Host.get_account_status("acc-1"))

    local first = enter_and_select(fake, 2)
    assert.are.equal(1, #first.revive_waiting + 1)

    fake.local_player.LoseClient:Fire()
    local snapshot_count_before_remove = #fake:outbound(Protocol.CHANNELS.SNAPSHOT)
    fake:remove_player(fake.local_player)

    fake:advance_time(FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)
    local out = fake:outbound(Protocol.CHANNELS.SNAPSHOT)
    assert.are.equal(snapshot_count_before_remove, #out)
    assert.are.equal(0, fake.heartbeat:listener_count())
    assert.are.equal(
      ServerApp.Persistence.STATUS.UNLOADED,
      ServerApp.Host.get_account_status("acc-1")
    )
    assert.are.equal(0, fake.local_player.LoseClient:listener_count())
    assert.are.equal(0, fake.local_player:GetCustomEventSignal(Config.EVENTS.GM):listener_count())
    assert.is_true(ServerApp.Host.mount())
    assert.are.equal(1, fake.heartbeat:listener_count())
    ServerApp.Host.dispose()
    assert.are.equal(0, fake.heartbeat:listener_count())
  end)

  it("Host 接受引擎特有 Player 类型对象并把真实 UserId 规范为协议安全 token", function()
    local fields = {
      UserId = "aV4hRPE8g+TBOOTX",
      LoseClient = FakeServices.Signal.new(),
      GetCustomEventSignal = function()
        return FakeServices.Signal.new()
      end,
    }
    local engine_player = coroutine.create(function() end)
    debug.setmetatable(engine_player, { __index = fields })
    assert.are.equal("thread", type(engine_player))
    assert.are.equal("aV4hRPE8g+TBOOTX", engine_player.UserId)

    fake:set_player(engine_player)
    assert.is_true(ServerApp.Host.mount())
    fake:add_player(engine_player)
    assert.is_true(ClientApp.Bootstrap.init())
    local snap = enter_and_select(fake, 4)
    assert.is_not_nil(snap.local_player)
    assert.are.equal("_b64_YVY0aFJQRThnK1RCT09UWA", snap.local_player.account_id)
    local found_local_snake = false
    for i = 1, #snap.snakes do
      local snake = snap.snakes[i]
      if snake.kind == Protocol.ENTITY_KINDS.PLAYER
        and snake.account_id == "_b64_YVY0aFJQRThnK1RCT09UWA"
      then
        found_local_snake = true
        assert.are.equal(snap.local_player.entity_id, snake.entity_id)
      end
    end
    assert.is_true(found_local_snake)
    local view = assert(ClientApp.Bootstrap.projection()):view()
    assert.is_true(#view.snakes >= 1)
    assert.is_not_nil(view.local_player)
  end)

  it("账号 LOADING 期间重入的玩家指令不进入权威模拟，加载完成后正常接收", function()
    local account_store = fake:account_store()
    local reentrant_sent = false
    account_store.on_call = function(op)
      if op ~= "GetAsync" or reentrant_sent then
        return
      end
      reentrant_sent = true
      send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
        request_id = "enter-during-loading",
      }))
      send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
        request_id = "color-during-loading",
        color_index = 3,
      }))
    end

    assert.is_true(ServerApp.Host.mount())
    fake:add_player(fake.local_player)
    assert.is_true(reentrant_sent, "账号加载 GetAsync 期间应已触发重入指令")
    assert.are.equal(
      ServerApp.Persistence.STATUS.LOADED,
      ServerApp.Host.get_account_status("acc-1")
    )
    account_store.on_call = nil

    fake:advance_time(FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)
    local during_out = fake:outbound(Protocol.CHANNELS.SNAPSHOT)
    local during_snapshot = assert(Protocol.decode(during_out[#during_out].payload))
    assert.is_nil(during_snapshot.local_player)
    assert.are.equal(0, #during_snapshot.snakes)

    local loaded_snapshot = enter_and_select(fake, 3)
    assert.is_not_nil(loaded_snapshot.local_player)
    assert.is_true(#loaded_snapshot.snakes >= 1)
  end)

  it("DataStore 与 OrderedDataStore 的真实调用全部发生在 Task:Spawn 协程内", function()
    local account_store = fake:account_store()
    local revives_store = fake:ordered_store("snake_revives")
    account_store.data["acc-1"] = {
      schema_version = ServerApp.Persistence.SCHEMA_VERSION,
      gold_beans = 0,
      paradise_coins = Config.REVIVE.PARADISE_COIN_REVIVE_PRICE,
      lifetime_kill_count = 0,
      lifetime_revive_count = 0,
      permanent_levels = {
        SNAKE_BODY = 0,
        SPEED = 0,
        SIZE = 0,
        MAGNET = 0,
        REVIVE_TIME_CARD = 0,
      },
    }
    local min_depth = math.huge
    local calls = 0
    local function observe()
      calls = calls + 1
      if fake.task_service.depth < min_depth then
        min_depth = fake.task_service.depth
      end
    end
    account_store.on_call = observe
    revives_store.on_call = observe

    assert.is_true(ServerApp.Host.mount())
    fake:add_player(fake.local_player)
    enter_and_select(fake, 4)
    drive_until_revive_waiting(fake)
    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 3, {
      request_id = "revive-1",
      mode = Protocol.REVIVE_MODES.PARADISE_COIN,
    }))
    fake:advance_time(FIXED_STEP_S)

    assert.is_true(calls > 0)
    assert.is_true(fake.task_service.spawn_calls > 0)
    assert.is_true(min_depth >= 1, "数据存储调用不得脱离 Task:Spawn 协程")
  end)

  it("Snake_GM 自定义事件严格校验 payload，并拒绝普通玩家经 RemoteEvent 注入 GM 指令", function()
    assert.is_true(ServerApp.Host.mount())
    local player = fake.local_player
    fake:add_player(player)
    local snap = enter_and_select(fake, 7)
    local entity_id = snap.snakes[1].entity_id
    local score_before = snap.snakes[1].score

    local events = {}
    fake:remote(Protocol.CHANNELS.EVENT).OnClientEvent:Connect(function(payload)
      local message = assert(Protocol.decode(payload))
      for i = 1, #message.events do
        events[#events + 1] = message.events[i]
      end
    end)

    local gm_signal = player:GetCustomEventSignal(Config.EVENTS.GM)
    assert.is_not_nil(gm_signal)
    gm_signal:Fire({
      action = "set_score",
      target_id = entity_id,
      x_m = 12.5,
      y_m = -4.5,
      value = 10,
      text = "GM",
    })
    fake:advance_time(FIXED_STEP_S)
    assert.are.equal(1, #events)
    assert.are.equal(Protocol.EVENT_TYPES.GM_INJECT, events[1].event_type)
    assert.are.equal("set_score", events[1].action)
    assert.are.equal(entity_id, events[1].entity_id)
    assert.are.equal(12.5, events[1].x_m)
    assert.are.equal(-4.5, events[1].y_m)

    local snapshot_after_gm = assert(Protocol.decode(
      fake:outbound(Protocol.CHANNELS.SNAPSHOT)[#fake:outbound(Protocol.CHANNELS.SNAPSHOT)].payload
    ))
    assert.are.equal(score_before, snapshot_after_gm.snakes[1].score)

    -- 非法 payload：非表、未知字段、非法动作、越界坐标、缺字段都必须被静默拒绝。
    gm_signal:Fire("not-a-table")
    gm_signal:Fire({ action = "set_score", unknown = 1 })
    gm_signal:Fire({ action = "bad action!" })
    gm_signal:Fire({ action = "set_score", x_m = 101 })
    gm_signal:Fire({})
    fake:advance_time(FIXED_STEP_S)
    assert.are.equal(1, #events)

    -- 普通玩家 RemoteEvent 直接发送 gm_command 必须被拒绝，且不破坏后续正常指令。
    local forged = Protocol.new_message(Protocol.MESSAGE_TYPES.GM_COMMAND, 3, {
      request_id = "forged-gm",
      action = "set_score",
      target_id = entity_id,
      value = 999,
    })
    send_command(fake, forged)
    fake:advance_time(FIXED_STEP_S)
    assert.are.equal(1, #events)

    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.DIRECTION_INPUT, 4, {
      direction_x = 1,
      direction_y = 0,
    }))
    fake:advance_time(FIXED_STEP_S)
    local latest = assert(Protocol.decode(
      fake:outbound(Protocol.CHANNELS.SNAPSHOT)[#fake:outbound(Protocol.CHANNELS.SNAPSHOT)].payload
    ))
    assert.are.equal(Protocol.MESSAGE_TYPES.SNAPSHOT, latest.type)
  end)

  it("每玩家快照携带 local_player 并在复活成功后回传 REVIVE_RESULT 回执", function()
    local account_store = fake:account_store()
    account_store.data["acc-1"] = {
      schema_version = ServerApp.Persistence.SCHEMA_VERSION,
      gold_beans = 20,
      paradise_coins = 100,
      lifetime_kill_count = 0,
      lifetime_revive_count = 0,
      permanent_levels = {
        SNAKE_BODY = 0,
        SPEED = 0,
        SIZE = 0,
        MAGNET = 0,
        REVIVE_TIME_CARD = 0,
      },
    }
    assert.is_true(ServerApp.Host.mount())
    fake:add_player(fake.local_player)
    enter_and_select(fake, 6)
    local dead = drive_until_revive_waiting(fake)
    assert.is_not_nil(dead.local_player)
    assert.are.equal("acc-1", dead.local_player.account_id)
    assert.is_not_nil(dead.local_player.revive)

    local revive_messages = {}
    fake:remote(Protocol.CHANNELS.REVIVE).OnClientEvent:Connect(function(payload)
      revive_messages[#revive_messages + 1] = assert(Protocol.decode(payload))
    end)
    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 3, {
      request_id = "revive-free-1",
      mode = Protocol.REVIVE_MODES.FREE,
    }))
    fake:advance_time(FIXED_STEP_S)

    assert.is_true(#revive_messages >= 1)
    local result = revive_messages[#revive_messages]
    assert.are.equal(Protocol.MESSAGE_TYPES.REVIVE_RESULT, result.type)
    assert.are.equal("revive-free-1", result.request_id)
    assert.are.equal(Protocol.REVIVE_MODES.FREE, result.mode)
    assert.is_false(result.ok)
    assert.are.equal(Protocol.REJECTION_REASONS.INVALID_STATE, result.reason)

    -- 等待倒计时归零后免费复活成功。
    local max_ticks = Config.REVIVE.WAIT_MAX_S * Config.TICK_RATE
    local max_rounds = math.ceil(max_ticks / Protocol.SNAPSHOT.INTERVAL_TICKS)
    for _ = 1, max_rounds do
      fake:advance_time(FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)
      local out = fake:outbound(Protocol.CHANNELS.SNAPSHOT)
      local snap = assert(Protocol.decode(out[#out].payload))
      if #snap.revive_waiting == 0 then
        break
      end
    end
    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 4, {
      request_id = "revive-free-2",
      mode = Protocol.REVIVE_MODES.FREE,
    }))
    fake:advance_time(FIXED_STEP_S)
    assert.are.equal(Protocol.MESSAGE_TYPES.REVIVE_RESULT, revive_messages[#revive_messages].type)
    local final_result = revive_messages[#revive_messages]
    assert.are.equal("revive-free-2", final_result.request_id)
    assert.is_true(final_result.ok)
  end)

  it("client Bootstrap 挂载摇杆并映射方向输入、技能按钮随快照启用并可释放", function()
    local engine
    engine, restore_engine = install_fake_engine(fake)
    assert.is_true(ServerApp.Host.mount())
    local sent = {}
    fake:remote(Protocol.CHANNELS.COMMAND).OnServerEvent:Connect(function(_, payload)
      sent[#sent + 1] = assert(Protocol.decode(payload))
    end)
    assert.is_true(ClientApp.Bootstrap.init({ auto_mount = true }))

    assert.are.equal(1, #engine.joysticks)
    local joystick = engine.joysticks[1]
    assert.is_true(joystick.Enabled)
    local enter_count = 0
    for i = 1, #sent do
      if sent[i].type == Protocol.MESSAGE_TYPES.ENTER_ROOM then
        enter_count = enter_count + 1
      end
    end
    assert.are.equal(1, enter_count)

    joystick.OnValueChanged:Fire(90, 1)
    local direction
    for i = #sent, 1, -1 do
      if sent[i].type == Protocol.MESSAGE_TYPES.DIRECTION_INPUT then
        direction = sent[i]
        break
      end
    end
    assert.is_not_nil(direction)
    assert.is_true(math.abs(direction.direction_x - 1) < 1e-6)
    assert.is_true(math.abs(direction.direction_y) < 1e-6)

    local skill_button = find_node(engine, "btn_cast_skill")
    assert.is_not_nil(skill_button)
    assert.is_true(skill_button.Disabled)

    local snapshot = Protocol.new_message(Protocol.MESSAGE_TYPES.SNAPSHOT, 1, {
      tick = 10,
      snakes = {
        {
          entity_id = 7,
          kind = Protocol.ENTITY_KINDS.PLAYER,
          account_id = "acc-1",
          color_index = 3,
          x_m = 0,
          y_m = 0,
          heading_rad = 0,
          score = 10,
          held_skill = Protocol.SKILLS.INK_BOMB,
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
      pickups = {
        {
          entity_id = 8,
          pickup_kind = Protocol.PICKUP_KINDS.FOOD1,
          x_m = 3,
          y_m = 4,
          pool = Protocol.PICKUP_POOLS.NATURAL,
        },
      },
      placed = {},
      projectiles = {},
      effects = {},
      revive_waiting = {},
      local_player = {
        entity_id = 7,
        account_id = "acc-1",
        gold_beans = 20,
        paradise_coins = 50,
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
    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(assert(Protocol.encode_envelope(snapshot)))
    fake:advance_frame(FIXED_STEP_S)
    assert.is_false(skill_button.Disabled)
    skill_button.OnClicked:Fire(fake.local_player)
    local cast
    for i = #sent, 1, -1 do
      if sent[i].type == Protocol.MESSAGE_TYPES.CAST_SKILL then
        cast = sent[i]
        break
      end
    end
    assert.is_not_nil(cast)
    assert.are.equal(Protocol.SKILLS.INK_BOMB, cast.skill)

    -- 占位渲染与相机跟随应真实落到 World 单位与 CurrentCamera 上。
    assert.is_true(#engine.render_units >= 2)
    assert.is_not_nil(engine.camera.CFrame)
  end)

  it("client UI 适配层按 EUI 左下原点映射面板坐标并设置锚点、文本色与图片颜色", function()
    local engine
    engine, restore_engine = install_fake_engine(fake)
    assert.is_true(ClientApp.Bootstrap.init())
    local hud = assert(ClientApp.Bootstrap.create_hud())
    assert.is_not_nil(hud)
    local first = engine.nodes[1]
    assert.is_not_nil(first.Anchor)
    assert.are.equal(0, first.Anchor.x)
    assert.are.equal(0, first.Anchor.y)
    -- HUD 首行让出顶部平台控件区后为 (16, 123)、尺寸 64×21，左下原点下 y=720-123-21=576。
    assert.are.same({ x = 16, y = 576 }, first.Position)
    assert.are.same({ x = 64, y = 21 }, first.Size)
    assert.is_not_nil(first.TextColor)

    local color_panel = assert(ClientApp.Bootstrap.create_color_panel())
    assert.is_not_nil(color_panel)
    local swatch = find_node(engine, "color_1_swatch")
    assert.is_not_nil(swatch)
    assert.are.same({ r = 230, g = 57, b = 70, a = 255 }, swatch.Color)
    assert.are.equal("EUIImage", swatch.unit_type)
    assert.is_false(
      swatch.StretchAreaPercentEnabled,
      "color_1_swatch 的 StretchAreaPercentEnabled 应为 false（像素九宫格）"
    )
    local button = find_node(engine, "color_1_button")
    assert.is_not_nil(button)
    assert.is_true(button.TouchEnabled)
  end)

  it("视口变化后面板按各自缩放基准原地重排并同步左下原点坐标映射", function()
    local engine
    engine, restore_engine = install_fake_engine(fake, { x = 1280, y = 720 })
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1", auto_mount = true }))

    -- 客户端帧回调每 30 帧轮询一次设备视口变化。
    local RESOLUTION_POLL_FRAMES = 30
    local initial_node_count = #engine.nodes
    local hud_caption = assert(find_node(engine, "stat_score_caption"))
    local revive_caption = assert(find_node(engine, "revive_countdown_caption"))
    local color_title = assert(find_node(engine, "color_title"))
    local color_1_button = assert(find_node(engine, "color_1_button"))
    local color_4_button = assert(find_node(engine, "color_4_button"))
    local leaderboard_title = assert(find_node(engine, "leaderboard_title"))
    local leaderboard_kills = assert(find_node(engine, "leaderboard_kills_title"))
    local leaderboard_revives = assert(find_node(engine, "leaderboard_revives_title"))
    local joystick = assert(find_node(engine, "joystick_move"))
    local skill_button = assert(find_node(engine, "btn_cast_skill"))
    local leaderboard_toggle = assert(find_node(engine, "btn_toggle_leaderboard"))

    -- 初始 1280x720 横屏基准与左下原点映射。
    assert.are.same({ x = 16, y = 576 }, hud_caption.Position)
    assert.are.same({ x = 64, y = 21 }, hud_caption.Size)
    assert.are.equal(16, hud_caption.FontSize)
    assert.are.same({ x = 373, y = 616 }, revive_caption.Position)
    assert.are.same({ x = 120, y = 24 }, revive_caption.Size)
    assert.are.equal(16, revive_caption.FontSize)
    assert.are.equal(color_1_button.Position.y, color_4_button.Position.y)
    assert.is_true(color_4_button.Position.x > color_1_button.Position.x)
    assert.are.equal(leaderboard_kills.Position.y, leaderboard_revives.Position.y)
    assert.is_true(leaderboard_revives.Position.x > leaderboard_kills.Position.x)

    -- 视口放大至 1920x1080（1.0 基准缩放），面板与移动端控件同步原地更新。
    engine.resolution.x = 1920
    engine.resolution.y = 1080
    for _ = 1, RESOLUTION_POLL_FRAMES do
      fake:advance_frame(FIXED_STEP_S)
    end
    assert.are.equal(initial_node_count, #engine.nodes)
    assert.are.same({ x = 24, y = 864 }, hud_caption.Position)
    assert.are.same({ x = 96, y = 32 }, hud_caption.Size)
    assert.are.equal(24, hud_caption.FontSize)
    assert.are.same({ x = 560, y = 924 }, revive_caption.Position)
    assert.are.same({ x = 180, y = 36 }, revive_caption.Size)
    assert.are.equal(24, revive_caption.FontSize)
    assert.are.same({ x = 24, y = 24 }, joystick.Position)
    assert.are.same({ x = 160, y = 160 }, joystick.Size)
    assert.are.same({ x = 1800, y = 24 }, skill_button.Position)
    assert.are.same({ x = 96, y = 96 }, skill_button.Size)
    assert.are.same({ x = 1768, y = 692 }, leaderboard_toggle.Position)
    assert.are.same({ x = 128, y = 48 }, leaderboard_toggle.Size)

    -- 视口切换至 720x1280 竖屏：HUD/复活保持 1920x1080 基准（0.375），选色/榜单切换 1080x1920 竖屏基准（2/3）。
    engine.resolution.x = 720
    engine.resolution.y = 1280
    for _ = 1, RESOLUTION_POLL_FRAMES do
      fake:advance_frame(FIXED_STEP_S)
    end
    assert.are.equal(initial_node_count, #engine.nodes)
    assert.are.same({ x = 9, y = 1199 }, hud_caption.Position)
    assert.are.same({ x = 36, y = 12 }, hud_caption.Size)
    assert.are.equal(10, hud_caption.FontSize)
    assert.are.same({ x = 210, y = 1221 }, revive_caption.Position)
    assert.are.same({ x = 68, y = 14 }, revive_caption.Size)
    assert.are.equal(10, revive_caption.FontSize)
    assert.are.same({ x = 37, y = 749 }, color_title.Position)
    assert.are.same({ x = 646, y = 29 }, color_title.Size)
    assert.are.equal(19, color_title.FontSize)
    assert.are.equal(color_1_button.Position.x, color_4_button.Position.x)
    assert.is_true(color_4_button.Position.y < color_1_button.Position.y)
    assert.are.equal(19, leaderboard_title.FontSize)
    assert.are.equal(leaderboard_kills.Position.x, leaderboard_revives.Position.x)
    assert.is_true(leaderboard_revives.Position.y < leaderboard_kills.Position.y)
    assert.are.same({ x = 636, y = 12 }, skill_button.Position)
    assert.are.same({ x = 72, y = 72 }, skill_button.Size)

    -- 切回 960x540 横屏（0.5 基准缩放），验证坐标映射基准同步回切。
    engine.resolution.x = 960
    engine.resolution.y = 540
    for _ = 1, RESOLUTION_POLL_FRAMES do
      fake:advance_frame(FIXED_STEP_S)
    end
    assert.are.equal(initial_node_count, #engine.nodes)
    assert.are.same({ x = 12, y = 432 }, hud_caption.Position)
    assert.are.same({ x = 48, y = 16 }, hud_caption.Size)
    assert.are.equal(12, hud_caption.FontSize)
    assert.are.equal(color_1_button.Position.y, color_4_button.Position.y)
    assert.is_true(color_4_button.Position.x > color_1_button.Position.x)
  end)

  it("client Bootstrap 按钮驱动选色、复活、ReviveShop 购买与榜单刷新", function()
    local engine
    engine, restore_engine = install_fake_engine(fake)
    local account_store = fake:account_store()
    account_store.data["acc-1"] = {
      schema_version = ServerApp.Persistence.SCHEMA_VERSION,
      gold_beans = 50,
      paradise_coins = 100,
      lifetime_kill_count = 0,
      lifetime_revive_count = 0,
      permanent_levels = {
        SNAKE_BODY = 0,
        SPEED = 0,
        SIZE = 0,
        MAGNET = 0,
        REVIVE_TIME_CARD = 0,
      },
    }
    fake.commodity_service.auto_complete = true
    assert.is_true(ServerApp.Host.mount())
    fake:add_player(fake.local_player)
    assert.is_true(ClientApp.Bootstrap.init({ auto_mount = true }))

    local color_button = find_node(engine, "color_3_button")
    assert.is_not_nil(color_button)
    color_button.OnClicked:Fire(fake.local_player)
    fake:advance_time(FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)
    assert.is_false(find_node(engine, "color_title").Visible)
    assert.is_true(find_node(engine, "stat_score_caption").Visible)

    drive_until_revive_waiting(fake)
    assert.is_true(find_node(engine, "revive_countdown_caption").Visible)

    local buy_button = find_node(engine, "revive_shop_SNAKE_BODY_button")
    assert.is_not_nil(buy_button)
    assert.is_false(buy_button.Disabled)
    buy_button.OnClicked:Fire(fake.local_player)
    fake:advance_time(FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)
    assert.are.equal("1/20", find_node(engine, "revive_shop_SNAKE_BODY_level").Text)
    assert.are.equal("45", find_node(engine, "revive_gold_beans_value").Text)

    local revive_button = find_node(engine, "revive_mode_paradise_coin_button")
    assert.is_not_nil(revive_button)
    assert.is_false(revive_button.Disabled)
    revive_button.OnClicked:Fire(fake.local_player)
    fake:advance_time(FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)
    assert.is_false(find_node(engine, "revive_countdown_caption").Visible)

    assert.is_true(ServerApp.Host.refresh_leaderboard(Protocol.LEADERBOARD_BOARDS.REVIVES))
    local row_value = find_node(engine, "leaderboard_revives_row_1_value")
    assert.is_not_nil(row_value)
    assert.are.equal("1", row_value.Text)
  end)

  it("client 榜单默认隐藏、可经 EUI 按钮切换并在选色与复活期间让位", function()
    local engine
    engine, restore_engine = install_fake_engine(fake)
    assert.is_true(ServerApp.Host.mount())
    fake:add_player(fake.local_player)
    assert.is_true(ClientApp.Bootstrap.init({ auto_mount = true }))

    local leaderboard_title = find_node(engine, "leaderboard_title")
    local toggle = find_node(engine, "btn_toggle_leaderboard")
    assert.is_not_nil(leaderboard_title)
    assert.is_not_nil(toggle)
    assert.is_false(leaderboard_title.Visible)

    enter_and_select(fake, 3)
    fake:advance_frame(FIXED_STEP_S)
    assert.is_false(leaderboard_title.Visible)
    assert.is_true(toggle.Visible)

    toggle.OnClicked:Fire(fake.local_player)
    fake:advance_frame(FIXED_STEP_S)
    assert.is_true(leaderboard_title.Visible)

    drive_until_revive_waiting(fake)
    fake:advance_frame(FIXED_STEP_S)
    assert.is_true(find_node(engine, "revive_countdown_caption").Visible)
    assert.is_false(leaderboard_title.Visible)
    assert.is_false(toggle.Visible)
  end)

  it("ReviveShop 满级条目在界面禁用且不会发送购买请求", function()
    local engine
    engine, restore_engine = install_fake_engine(fake)
    local account_store = fake:account_store()
    account_store.data["acc-1"] = {
      schema_version = ServerApp.Persistence.SCHEMA_VERSION,
      gold_beans = 50,
      paradise_coins = 100,
      lifetime_kill_count = 0,
      lifetime_revive_count = 0,
      permanent_levels = {
        SNAKE_BODY = 20,
        SPEED = 0,
        SIZE = 0,
        MAGNET = 0,
        REVIVE_TIME_CARD = 0,
      },
    }
    assert.is_true(ServerApp.Host.mount())
    fake:add_player(fake.local_player)
    assert.is_true(ClientApp.Bootstrap.init({ auto_mount = true }))

    local sent_purchase_requests = 0
    fake:remote(Protocol.CHANNELS.COMMAND).OnServerEvent:Connect(function(_, payload)
      local message = Protocol.decode(payload)
      if message.type == Protocol.MESSAGE_TYPES.PURCHASE_REQUEST then
        sent_purchase_requests = sent_purchase_requests + 1
      end
    end)
    enter_and_select(fake, 6)
    drive_until_revive_waiting(fake)
    local buy_button = find_node(engine, "revive_shop_SNAKE_BODY_button")
    assert.is_not_nil(buy_button)
    assert.is_true(buy_button.Disabled)
    assert.are.equal("20/20", find_node(engine, "revive_shop_SNAKE_BODY_level").Text)
    buy_button.OnClicked:Fire(fake.local_player)
    fake:advance_time(FIXED_STEP_S)
    assert.are.equal(0, sent_purchase_requests)
  end)

  it("client 缺失 UI 或 World 服务时安全降级且 dispose 幂等清理节点与订阅", function()
    local engine
    engine, restore_engine = install_fake_engine(fake)
    assert.is_true(ClientApp.Bootstrap.init({ auto_mount = true }))
    assert.is_true(ClientApp.Bootstrap.dispose())
    assert.is_true(ClientApp.Bootstrap.dispose())
    assert.is_nil(ClientApp.Bootstrap.projection())
    assert.are.equal(0, fake.run_service.FrameUpdate:listener_count())
    assert.are.equal(0, fake:remote(Protocol.CHANNELS.SNAPSHOT).OnClientEvent:listener_count())
    local removed = 0
    for i = 1, #engine.nodes do
      if engine.nodes[i].removed_from_parent or engine.nodes[i].destroyed then
        removed = removed + 1
      end
    end
    assert.is_true(removed > 0)

    restore_engine()
    restore_engine = nil
    fake.local_player.PlayerGui = nil
    assert.is_true(ClientApp.Bootstrap.init({ auto_mount = true }))
    assert.is_not_nil(ClientApp.Bootstrap.projection())
  end)
end)

