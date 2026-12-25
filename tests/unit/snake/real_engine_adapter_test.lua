-- 真实引擎宿主适配测试：入口启动、Players 生命周期、GM 自定义事件、Task 异步与 UI/摇杆挂载。
local FakeHost = require("tests.support.fake_host")
local FakeServices = require("tests.support.fake_services")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local ServerApp = require("server.gate.api")
local HostTestHelpers = require("tests.support.host_test_helpers")
local make_account_record = HostTestHelpers.make_account_record
local ClientApp = require("client.gate.api")
local Spoke = require("common.packages.spoke.api")
local UiKit = require("client.arena_panels.api")
local UiLayout = UiKit.Layout
local UiTokens = UiKit.Tokens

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
      return resolution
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
    Vector4 = _G.Vector4,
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
  _G.Vector4 = {
    New = function(x, y, z, w)
      return { x = x, y = y, z = z, w = w }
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
    TextFontType = { YUANTI_REGULAR = "regular", YUANTI_BOLD = "bold" },
    EUITextHorizontalAlignment = { Left = 0, Center = 1, Right = 2 },
    EUITextVerticalAlignment = { Top = 0, Center = 1, Bottom = 2 },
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
        unit.UseSkinList = false
        unit.ModelColor1 = { r = 247, g = 161, b = 161 }
        unit.SetRenderMeshWithDefaultSkin = function(self, mesh_id)
          self.mesh_id = mesh_id
          self.RenderMeshId = mesh_id
          self.SkinId = mesh_id ~= "custom://missing" and ("fake://skin/" .. tostring(mesh_id)) or "official://skin/0"
          self.mesh_attempts = self.mesh_attempts or {}
          self.mesh_attempts[#self.mesh_attempts + 1] = mesh_id
          return mesh_id ~= "custom://missing"
        end
        unit.SetSlotModelColor = function(self, slot, color_index, color3)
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
      node.OnTouchBegan = FakeServices.Signal.new()
      node.OnTouchMoved = FakeServices.Signal.new()
      node.OnTouchEnded = FakeServices.Signal.new()
      node.RemoveFromParent = function(self)
        self.removed_from_parent = true
      end
      node.Destroy = function(self)
        self.destroyed = true
      end
      state.nodes[#state.nodes + 1] = node
      if values and values.Name == "joystick_move" then
        state.joysticks[#state.joysticks + 1] = node
      end
      return node
    end,
  }

  local function restore()
    _G.World = prev.World
    _G.Vector2 = prev.Vector2
    _G.Vector3 = prev.Vector3
    _G.Vector4 = prev.Vector4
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

local function find_live_node(state, name)
  for _, node in ipairs(state.nodes) do
    if node.Name == name and not node.removed_from_parent and not node.destroyed then
      return node
    end
  end
end

---沿父链累加 Position 得到节点在引擎中的绝对矩形（左下原点）。
---@param node table
---@return table
local function absolute_engine_rect(node)
  local abs_x = 0
  local abs_y = 0
  local cursor = node
  local depth = 0
  while cursor ~= nil and depth < 32 do
    if cursor.Position ~= nil then
      abs_x = abs_x + (cursor.Position.x or 0)
      abs_y = abs_y + (cursor.Position.y or 0)
    end
    cursor = cursor.Parent
    depth = depth + 1
  end
  return {
    x = abs_x,
    y = abs_y,
    w = node.Size and node.Size.x or 0,
    h = node.Size and node.Size.y or 0,
  }
end

---把左上角逻辑矩形换算为引擎左下原点矩形。
---@param rect table
---@param screen_height number
---@return table
local function engine_rect_of(rect, screen_height)
  return {
    x = rect.x,
    y = screen_height - rect.y - rect.h,
    w = rect.w,
    h = rect.h,
  }
end

---断言节点的绝对引擎矩形，失败信息同时给出期望值与实测值。
---@param node table
---@param expected table
---@param label string
local function assert_engine_rect(node, expected, label)
  assert.is_not_nil(node, label .. " 节点应存在")
  local actual = absolute_engine_rect(node)
  local function check(field, want, got)
    assert.is_true(
      math.abs(want - got) <= 0.51,
      string.format(
        "%s 的 %s 期望 %s，实测 %s（绝对矩形 x=%s y=%s w=%s h=%s）",
        label,
        field,
        tostring(want),
        tostring(got),
        tostring(actual.x),
        tostring(actual.y),
        tostring(actual.w),
        tostring(actual.h)
      )
    )
  end
  check("x", expected.x, actual.x)
  check("y", expected.y, actual.y)
  check("w", expected.w, actual.w)
  check("h", expected.h, actual.h)
end

---断言节点绝对矩形落在父容器绝对矩形内。
---@param child table
---@param parent table
---@param label string
local function assert_inside(child, parent, label)
  local inner = absolute_engine_rect(child)
  local outer = absolute_engine_rect(parent)
  assert.is_true(inner.x >= outer.x - 0.51, label .. " 左侧越出父容器")
  assert.is_true(inner.y >= outer.y - 0.51, label .. " 底部越出父容器")
  assert.is_true(inner.x + inner.w <= outer.x + outer.w + 0.51, label .. " 右侧越出父容器")
  assert.is_true(inner.y + inner.h <= outer.y + outer.h + 0.51, label .. " 顶部越出父容器")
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
    if snap.local_player ~= nil and snap.local_player.revive ~= nil then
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
    assert.is_not_nil(ClientApp.Bootstrap.view())
    assert.is_not_nil(ClientApp.Bootstrap.input())
    assert.are.equal(1, fake.run_service.FrameUpdate:listener_count())

    assert.is_not_nil(find_node(engine, "color_title"))
    assert.is_not_nil(find_node(engine, "stat_score_caption"))
    assert.are.equal(1, #engine.joysticks)
    assert.are.equal("EUIImage", engine.joysticks[1].unit_type)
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

    local view = assert(ClientApp.Bootstrap.view())
    local before_tick = view.latest_tick
    local tampered = {
      version = Protocol.VERSION + 1,
      wire = envelope.wire,
    }
    fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(tampered)
    assert.are.equal(before_tick, view.latest_tick)
    assert.is_not_nil(engine.camera)
  end)

  it("client 启动时 ENTER_ROOM 早于 Host 挂载丢失后会自动重试并进入房间", function()
    assert.is_true(ClientApp.Bootstrap.init({ auto_mount = true }))
    fake:add_player(fake.local_player)
    assert.is_true(ServerApp.Host.mount())
    local view = assert(ClientApp.Bootstrap.view())
    assert.is_nil(view.local_player)

    local enter_count = 0
    fake:remote(Protocol.CHANNELS.COMMAND).OnServerEvent:Connect(function(_, envelope)
      local message = Protocol.decode(envelope)
      if message ~= nil and message.type == Protocol.MESSAGE_TYPES.ENTER_ROOM then
        enter_count = enter_count + 1
      end
    end)
    fake:advance_frame(0.5)
    assert.are.equal(0, enter_count)
    fake:advance_frame(0.2)
    assert.are.equal(1, enter_count)
    local input = assert(ClientApp.Bootstrap.input())
    local selected, select_err = input:select_color(4)
    assert.is_true(selected, select_err)
    fake:advance_time(FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)

    assert.is_not_nil(view.local_player)
    assert.are.equal("acc-1", view.local_player.account_id)
    assert.is_true(#view.snakes >= 1)
    fake:advance_frame(0.7)
    fake:advance_frame(0.7)
    assert.are.equal(1, enter_count, "收到本地玩家投影后应停止进房重试")
  end)

  it("Host.mount 补齐在线玩家并在 PlayerAdding/PlayerRemoving 中经函数形态幂等清理且不掉落", function()
    fake:add_player(fake.local_player)
    local account_store = fake:account_store()
    account_store.data["acc-1"] = make_account_record(20, 100, nil, 0, 0)

    assert.is_true(ServerApp.Host.mount())
    assert.are.equal("loaded", ServerApp.Host.get_account_status("acc-1"))

    local first = enter_and_select(fake, 2)
    assert.is_not_nil(first.local_player)
    assert.is_nil(first.local_player.revive)

    local out_before_leave = fake:outbound(Protocol.CHANNELS.SNAPSHOT)
    local count_before_leave = #out_before_leave
    local snap_before_leave = assert(Protocol.decode(out_before_leave[count_before_leave].payload))
    local found_before_leave = false
    for i = 1, #snap_before_leave.snakes do
      if snap_before_leave.snakes[i].account_id == "acc-1" then
        found_before_leave = true
      end
    end
    assert.is_true(found_before_leave, "离场前快照应包含该玩家的蛇以证明样本有效")

    fake.local_player.LoseClient:Fire()
    fake:remove_player(fake.local_player)

    fake:advance_time(FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)
    local after_leave_out = fake:outbound(Protocol.CHANNELS.SNAPSHOT)
    assert.is_true(#after_leave_out > count_before_leave, "空房保留会话后心跳仍应产出新快照")
    local after_leave_snap = assert(Protocol.decode(after_leave_out[#after_leave_out].payload))
    for i = 1, #after_leave_snap.snakes do
      assert.are_not.equal("acc-1", after_leave_snap.snakes[i].account_id, "离场后空房快照不应再含已离场蛇")
    end
    -- 空房策略：保留宿主会话与玩家接入监听，仅回收离场玩家的连接，后续玩家无需重挂即可入场。
    assert.are.equal(1, fake.heartbeat:listener_count())
    assert.are.equal(1, fake.players_service.PlayerAdded:listener_count())
    assert.are.equal(0, fake.local_player.LoseClient:listener_count())
    assert.are.equal(0, fake.local_player:GetCustomEventSignal(Config.EVENTS.GM):listener_count())

    local newcomer = fake:make_player("acc-new")
    fake:set_player(newcomer)
    fake:add_player(newcomer)
    local snap = enter_and_select(fake, 5)
    assert.is_not_nil(snap.local_player)
    assert.are.equal("acc-new", snap.local_player.account_id)

    assert.is_true(ServerApp.Host.mount())
    assert.are.equal(1, fake.heartbeat:listener_count())
    ServerApp.Host.dispose()
    assert.are.equal(0, fake.heartbeat:listener_count())
  end)

  it("首位玩家在入场前冷启动掉线后新玩家仍可正常入场", function()
    assert.is_true(ServerApp.Host.mount())
    fake:add_player(fake.local_player)
    -- 尚未发送任何入场/选色指令即掉线，房间变空但宿主不得销毁接入监听。
    fake.local_player.LoseClient:Fire()
    fake:remove_player(fake.local_player)
    assert.are.equal(1, fake.heartbeat:listener_count())
    assert.are.equal(1, fake.players_service.PlayerAdded:listener_count())
    assert.are.equal(0, fake.local_player.LoseClient:listener_count())

    local next_player = fake:make_player("cold-late-joiner")
    fake:set_player(next_player)
    fake:add_player(next_player)
    local snap = enter_and_select(fake, 8)
    assert.is_not_nil(snap.local_player)
    assert.are.equal("cold-late-joiner", snap.local_player.account_id)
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
    local view = assert(ClientApp.Bootstrap.view())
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
      "loaded",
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
    account_store.data["acc-1"] = make_account_record(
      0,
      Config.REVIVE.PARADISE_COIN_REVIVE_PRICE,
      nil,
      0,
      0
    )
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

  it("生产构建：GM 通道不注册、Snake_GM 自定义事件被忽略、RemoteEvent 伪造 gm_command 被拒且不破坏正常指令流", function()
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

    -- 生产构建下开发通道根本不存在：既不注册自定义事件桥接，也不接受任何 GM 载荷。
    assert.is_nil(fake.remote_events[Kernel.DevConfig.GM_CHANNEL])

    local gm_signal = player:GetCustomEventSignal(Config.EVENTS.GM)
    assert.is_not_nil(gm_signal)
    gm_signal:Fire({
      action = "score.set",
      target_id = entity_id,
      x_m = 12.5,
      y_m = -4.5,
      value = 999,
      text = "GM",
    })
    fake:advance_time(FIXED_STEP_S)
    assert.are.equal(0, #events)

    local snapshot_after_gm = assert(Protocol.decode(
      fake:outbound(Protocol.CHANNELS.SNAPSHOT)[#fake:outbound(Protocol.CHANNELS.SNAPSHOT)].payload
    ))
    assert.are.equal(score_before, snapshot_after_gm.snakes[1].score)

    -- 非法 payload 与普通 GM 载荷一律被静默拒绝。
    gm_signal:Fire("not-a-table")
    gm_signal:Fire({ action = "score.set", unknown = 1 })
    gm_signal:Fire({ action = "bad action!" })
    gm_signal:Fire({ action = "score.set", x_m = 101 })
    gm_signal:Fire({})
    fake:advance_time(FIXED_STEP_S)
    assert.are.equal(0, #events)

    -- 普通玩家 RemoteEvent 直接发送 gm_command 必须被拒绝，且不破坏后续正常指令。
    local forged = Protocol.new_message(Protocol.MESSAGE_TYPES.GM_COMMAND, 3, {
      request_id = "forged-gm",
      action = "score.set",
      target_id = entity_id,
      value = 999,
    })
    send_command(fake, forged)
    fake:advance_time(FIXED_STEP_S)
    assert.are.equal(0, #events)

    local snapshot_after_forge = assert(Protocol.decode(
      fake:outbound(Protocol.CHANNELS.SNAPSHOT)[#fake:outbound(Protocol.CHANNELS.SNAPSHOT)].payload
    ))
    local snake_after_forge = assert(HostTestHelpers.find_snake_by_account(snapshot_after_forge, "acc-1"))
    assert.are.equal(score_before, snake_after_forge.score)
    assert.are.equal(0, #events)

    -- 被拒绝的伪造 GM 不得占用 seq=3，同序号合法转向仍须改变蛇头朝向。
    local heading_before_turn = snake_after_forge.heading_rad
    local turn_target_x = -math.sin(heading_before_turn)
    local turn_target_y = math.cos(heading_before_turn)
    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.DIRECTION_INPUT, 3, {
      direction_x = turn_target_x,
      direction_y = turn_target_y,
    }))
    fake:advance_time(FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)
    local latest = assert(Protocol.decode(
      fake:outbound(Protocol.CHANNELS.SNAPSHOT)[#fake:outbound(Protocol.CHANNELS.SNAPSHOT)].payload
    ))
    assert.are.equal(Protocol.MESSAGE_TYPES.SNAPSHOT, latest.type)
    local snake_after_turn = assert(HostTestHelpers.find_snake_by_account(latest, "acc-1"))
    assert.are_not.equal(heading_before_turn, snake_after_turn.heading_rad)
  end)

  it("每玩家快照携带 local_player 并在复活成功后回传 REVIVE_RESULT 回执", function()
    local account_store = fake:account_store()
    account_store.data["acc-1"] = make_account_record(20, 100, nil, 0, 0)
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

    -- 等待倒计时归零：服务端自动免费复活并下发存活快照，无需手动指令。
    local max_ticks = Config.REVIVE.WAIT_MAX_S * Config.TICK_RATE
    local max_rounds = math.ceil(max_ticks / Protocol.SNAPSHOT.INTERVAL_TICKS)
    local alive_snap
    for _ = 1, max_rounds do
      fake:advance_time(FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)
      local out = fake:outbound(Protocol.CHANNELS.SNAPSHOT)
      local snap = assert(Protocol.decode(out[#out].payload))
      if snap.local_player ~= nil and snap.local_player.revive == nil then
        alive_snap = snap
        break
      end
    end
    assert.is_not_nil(alive_snap, "倒计时归零后应自动免费复活并下发存活快照")
    assert.are.equal(1, #revive_messages, "自动免费复活不产生手动指令 REVIVE_RESULT 回执")

    -- 复活完成后再次发送免费复活因已存活被拒绝。
    send_command(fake, Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 4, {
      request_id = "revive-after-auto",
      mode = Protocol.REVIVE_MODES.FREE,
    }))
    fake:advance_time(FIXED_STEP_S)
    local final_result = revive_messages[#revive_messages]
    assert.are.equal(Protocol.MESSAGE_TYPES.REVIVE_RESULT, final_result.type)
    assert.are.equal("revive-after-auto", final_result.request_id)
    assert.is_false(final_result.ok)
    assert.are.equal(Protocol.REJECTION_REASONS.INVALID_STATE, final_result.reason)
  end)

  local function known_snake_snapshot(x_m, y_m, omit_local_player, seq, state, held_skill, score)
    local snapshot = Protocol.new_message(Protocol.MESSAGE_TYPES.SNAPSHOT, seq or 1, {
      tick = (seq or 1) * Protocol.SNAPSHOT.INTERVAL_TICKS,
      snakes = {
        {
          entity_id = 7,
          kind = Protocol.ENTITY_KINDS.PLAYER,
          account_id = "acc-1",
          color_index = 3,
          x_m = x_m,
          y_m = y_m,
          heading_rad = 0,
          score = score or 5,
          held_skill = held_skill,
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
    if state == "revive" then
      snapshot.snakes = {}
      snapshot.local_player.revive = {
        remaining_ticks = 90,
        total_ticks = 180,
        death_x_m = x_m,
        death_y_m = y_m,
        available_modes = { "free" },
      }
    elseif state == "left" then
      snapshot.snakes = {}
      snapshot.local_player = nil
    elseif omit_local_player then
      snapshot.local_player = nil
    end
    return snapshot
  end

  local function push_known_snake_snapshot(fake_host, ...)
    local snapshot = known_snake_snapshot(...)
    fake_host:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(assert(Protocol.encode_envelope(snapshot)))
  end

  local function mount_joystick()
    local engine
    engine, restore_engine = install_fake_engine(fake)
    local directions = {}
    fake:remote(Protocol.CHANNELS.COMMAND).OnServerEvent:Connect(function(_, payload)
      local message = assert(Protocol.decode(payload))
      if message.type == Protocol.MESSAGE_TYPES.DIRECTION_INPUT then
        directions[#directions + 1] = { message.direction_x, message.direction_y }
      end
    end)
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1", auto_mount = true }))
    local joystick = assert(engine.joysticks[1])
    assert.is_false(joystick.Visible)
    return joystick, directions, assert(find_node(engine, "joystick_move_knob")), engine
  end

  local function drag_right(joystick, id)
    local radius = joystick.Size.x * 0.5
    joystick.OnTouchBegan:Fire({ TouchID = id, BeganPosition = { x = 100, y = 100 } })
    joystick.OnTouchMoved:Fire({ TouchID = id, MovedPosition = { x = 100 + radius, y = 100 } })
  end

  it("同帧先阵亡再复活仍释放捕获并归零摇杆", function()
    local joystick, directions, knob, engine = mount_joystick()
    push_known_snake_snapshot(fake, 0, 0)
    local center = knob.Position
    drag_right(joystick, 7)
    assert.are.same({ { -1, 0 } }, directions)
    local camera = engine.camera
    local visibility = {}
    ClientApp.Bootstrap.on_message(function()
      visibility[#visibility + 1] = joystick.Visible
    end)
    camera.Pitch = nil
    setmetatable(camera, {
      __newindex = function(node, key, value)
        rawset(node, key, value)
        if key == "Pitch" then
          push_known_snake_snapshot(fake, 0, 0, false, 2, "revive")
          push_known_snake_snapshot(fake, 0, 0, false, 3)
        end
      end,
    })

    fake:advance_frame(FIXED_STEP_S)
    assert.are.same({ true, true }, visibility)
    assert.are.same({ { -1, 0 }, { 0, 0 } }, directions)
    assert.are.same(center, knob.Position)
    joystick.OnTouchMoved:Fire({ TouchID = 7, MovedPosition = { x = 20, y = 100 } })
    joystick.OnTouchEnded:Fire({ TouchID = 7 })
    assert.are.equal(2, #directions)
    drag_right(joystick, 8)
    assert.are.same({ -1, 0 }, directions[3])
  end)

  it("摇杆阵亡后未补发 Ended，复活时 TouchID=8 立即从新落点转向", function()
    local joystick, directions = mount_joystick()
    push_known_snake_snapshot(fake, 0, 0)
    drag_right(joystick, 7)
    assert.are.same({ { -1, 0 } }, directions)
    push_known_snake_snapshot(fake, 0, 0, false, 2, "revive")
    assert.is_false(joystick.Visible)
    fake:advance_frame(FIXED_STEP_S * 2)
    push_known_snake_snapshot(fake, 0, 0, false, 3)
    assert.is_true(joystick.Visible)
    local before = #directions
    joystick.OnTouchBegan:Fire({ TouchID = 8, BeganPosition = { x = 120, y = 90 } })
    joystick.OnTouchMoved:Fire({ TouchID = 8, MovedPosition = { x = 120, y = 90 + joystick.Size.y } })
    assert.are.equal(1, #directions - before, "TouchID=8 sent_delta")
    assert.are.same({ { -1, 0 }, { 0, 0 }, { 0, -1 } }, directions)
    joystick.OnTouchMoved:Fire({ TouchID = 7, MovedPosition = { x = 20, y = 90 } })
    joystick.OnTouchEnded:Fire({ TouchID = 7 })
    assert.are.equal(3, #directions)
    joystick.OnTouchMoved:Fire({ TouchID = 8, MovedPosition = { x = 20, y = 90 } })
    assert.are.same({ 1, 0 }, directions[4])
  end)

  for _, state in ipairs({ "revive", "left" }) do
    it("摇杆隐藏只停止一次并回中，补发旧事件后仍可重入 " .. state, function()
      local joystick, directions, knob = mount_joystick()
      push_known_snake_snapshot(fake, 0, 0)
      local center = knob.Position
      drag_right(joystick, 7)
      assert.is_true(knob.Position.x > center.x)
      push_known_snake_snapshot(fake, 0, 0, false, 2, state)
      assert.is_false(joystick.Visible)
      assert.are.same({ { -1, 0 }, { 0, 0 } }, directions)
      assert.are.same(center, knob.Position)
      fake:advance_frame(FIXED_STEP_S * 2)
      joystick.OnTouchMoved:Fire({ TouchID = 7, MovedPosition = { x = 10, y = 100 } })
      joystick.OnTouchEnded:Fire({ TouchID = 7 })
      push_known_snake_snapshot(fake, 0, 0, false, 3, state)
      assert.are.equal(2, #directions)
      assert.are.same(center, knob.Position)
      push_known_snake_snapshot(fake, 0, 0, false, 4)
      assert.is_true(joystick.Visible)
      drag_right(joystick, 8)
      assert.are.same({ -1, 0 }, directions[3])
    end)
  end

  it("摇杆在选色时忽略触摸，会话销毁前停止并在重建后接受新手指", function()
    local joystick, directions, knob, engine = mount_joystick()
    drag_right(joystick, 7)
    assert.are.equal(0, #directions)
    push_known_snake_snapshot(fake, 0, 0)
    local center = knob.Position
    drag_right(joystick, 8)
    assert.are.same({ { -1, 0 } }, directions)
    assert.is_true(ClientApp.Bootstrap.dispose())
    assert.is_true(ClientApp.Bootstrap.dispose())
    assert.are.same({ { -1, 0 }, { 0, 0 } }, directions)
    assert.are.same(center, knob.Position)
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1", auto_mount = true }))
    push_known_snake_snapshot(fake, 0, 0)
    drag_right(engine.joysticks[2], 9)
    joystick.OnTouchEnded:Fire({ TouchID = 8 })
    assert.are.same({ { -1, 0 }, { 0, 0 }, { -1, 0 } }, directions)
  end)

  it("摇杆同拍限频时隐藏覆盖待发方向并只补发一次停止", function()
    local joystick, directions = mount_joystick()
    push_known_snake_snapshot(fake, 0, 0)
    drag_right(joystick, 7)
    joystick.OnTouchMoved:Fire({ TouchID = 7, MovedPosition = { x = 100, y = 200 } })
    joystick.OnTouchMoved:Fire({ TouchID = 7, MovedPosition = { x = 10, y = 100 } })
    push_known_snake_snapshot(fake, 0, 0, false, 2, "revive")
    assert.are.same({ { -1, 0 }, { 0, -1 } }, directions)
    fake:advance_frame(FIXED_STEP_S)
    assert.are.same({ 0, 0 }, directions[3])
    fake:advance_frame(FIXED_STEP_S)
    assert.are.equal(3, #directions)
  end)

  it("摇杆松手的停止已排队时，隐藏与补发 Ended 后下一拍只发一次停止", function()
    local joystick, directions = mount_joystick()
    push_known_snake_snapshot(fake, 0, 0)
    drag_right(joystick, 7)
    joystick.OnTouchMoved:Fire({ TouchID = 7, MovedPosition = { x = 100, y = 200 } })
    joystick.OnTouchEnded:Fire({ TouchID = 7 })
    push_known_snake_snapshot(fake, 0, 0, false, 2, "revive")
    joystick.OnTouchEnded:Fire({ TouchID = 7 })
    assert.are.equal(2, #directions)
    fake:advance_frame(FIXED_STEP_S)
    assert.are.same({ { -1, 0 }, { 0, -1 }, { 0, 0 } }, directions)
    fake:advance_frame(FIXED_STEP_S)
    assert.are.equal(3, #directions)
  end)

  it("摇杆无 TouchID 也能同拍推杆松手，重复 Ended 和隐藏只停止一次", function()
    local joystick, directions = mount_joystick()
    push_known_snake_snapshot(fake, 0, 0)
    drag_right(joystick, nil)
    joystick.OnTouchEnded:Fire(nil)
    joystick.OnTouchEnded:Fire({})
    push_known_snake_snapshot(fake, 0, 0, false, 2, "revive")
    fake:advance_frame(FIXED_STEP_S)
    assert.are.same({ { -1, 0 }, { 0, 0 } }, directions)
  end)

  it("client Bootstrap 挂载触摸摇杆并映射方向输入、技能按钮随快照启用并可释放", function()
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
    assert.are.equal("EUIImage", joystick.unit_type, "摇杆底圆必须用可绘制、可命中的 EUIImage")
    assert.is_false(joystick.TouchEnabled)
    assert.is_true(joystick.SwallowTouchEnabled)
    local knob = assert(find_node(engine, "joystick_move_knob"))
    assert.are.equal(joystick, knob.Parent)
    local enter_count = 0
    for i = 1, #sent do
      if sent[i].type == Protocol.MESSAGE_TYPES.ENTER_ROOM then
        enter_count = enter_count + 1
      end
    end
    assert.are.equal(1, enter_count)
    push_known_snake_snapshot(fake, 0, 0)
    assert.is_true(joystick.Visible)
    assert.is_true(joystick.TouchEnabled)

    local function last_direction()
      for i = #sent, 1, -1 do
        if sent[i].type == Protocol.MESSAGE_TYPES.DIRECTION_INPUT then
          return sent[i]
        end
      end
    end
    local cx = joystick.Position.x + joystick.Size.x * 0.5
    local cy = joystick.Position.y + joystick.Size.y * 0.5
    local radius = joystick.Size.x * 0.5
    local function fire_engine_touch(signal, fields)
      for _, key in ipairs({ "BeganPosition", "MovedPosition", "EndedPosition" }) do
        if fields[key] ~= nil then
          fake:tag_engine_type(fields[key], "FVector2")
        end
      end
      fake:tag_engine_type(fields, "EUITouchInfo")
      fake:with_engine_type(function()
        signal:Fire(fields)
      end)
    end
    fire_engine_touch(joystick.OnTouchBegan, { BeganPosition = { x = cx, y = cy }, TouchID = 7 })
    fire_engine_touch(joystick.OnTouchMoved, {
      BeganPosition = { x = cx, y = cy },
      MovedPosition = { x = cx + radius, y = cy },
      TouchID = 7,
    })
    local direction = last_direction()
    assert.is_not_nil(direction)
    assert.is_true(math.abs(direction.direction_x + 1) < 1e-6, "默认相机右拖必须映射到屏幕右侧对应的世界 -X")
    assert.is_true(math.abs(direction.direction_y) < 1e-6)

    fake:advance_frame(FIXED_STEP_S)
    fire_engine_touch(joystick.OnTouchMoved, {
      BeganPosition = { x = cx, y = cy },
      MovedPosition = { x = cx, y = cy + radius },
      TouchID = 7,
    })
    direction = last_direction()
    assert.is_not_nil(direction)
    assert.is_true(math.abs(direction.direction_x) < 1e-6)
    assert.is_true(math.abs(direction.direction_y + 1) < 1e-6, "向上拖动必须映射到世界 -z（逻辑 y_m 负向）")

    fake:advance_frame(FIXED_STEP_S)
    engine.camera.CFrame = {
      RightVector = { x = 0, y = 0, z = -1 },
      LookVector = { x = -0.8, y = -0.6, z = 0 },
    }
    fire_engine_touch(joystick.OnTouchMoved, {
      BeganPosition = { x = cx, y = cy },
      MovedPosition = { x = cx + radius, y = cy },
      TouchID = 7,
    })
    direction = last_direction()
    assert.is_not_nil(direction)
    assert.is_true(math.abs(direction.direction_x) < 1e-6)
    assert.is_true(math.abs(direction.direction_y + 1) < 1e-6, "旋转相机下右拖必须沿 RightVector 的世界 Z 分量")

    fake:advance_frame(FIXED_STEP_S)
    engine.camera.CFrame = {
      RightVector = { x = 0, y = 0, z = -1 },
      LookVector = { x = -0.8, y = -0.6, z = 0 },
    }
    fire_engine_touch(joystick.OnTouchMoved, {
      BeganPosition = { x = cx, y = cy },
      MovedPosition = { x = cx, y = cy + radius },
      TouchID = 7,
    })
    direction = last_direction()
    assert.is_not_nil(direction)
    assert.is_true(math.abs(direction.direction_x + 1) < 1e-6, "旋转相机下上拖必须沿水平 LookVector 的世界 X 分量")
    assert.is_true(math.abs(direction.direction_y) < 1e-6)

    fake:advance_frame(FIXED_STEP_S)
    for i = #sent, 1, -1 do
      sent[i] = nil
    end
    engine.camera.CFrame = {
      RightVector = { x = math.huge, y = 0, z = 0 },
      LookVector = { x = 0, y = -0.8, z = -0.6 },
    }
    fire_engine_touch(joystick.OnTouchMoved, {
      BeganPosition = { x = cx, y = cy },
      MovedPosition = { x = cx, y = cy + radius },
      TouchID = 7,
    })
    direction = last_direction()
    assert.is_not_nil(direction, "非有限相机基向量不得吞掉摇杆输入")
    assert.is_true(math.abs(direction.direction_x) < 1e-6, "非有限相机基向量应回退默认方向映射")
    assert.is_true(math.abs(direction.direction_y + 1) < 1e-6)

    fake:advance_frame(FIXED_STEP_S)
    fire_engine_touch(joystick.OnTouchEnded, {
      EndedPosition = { x = cx, y = cy + radius },
      TouchID = 7,
    })
    direction = last_direction()
    assert.is_not_nil(direction)
    assert.are.equal(0, direction.direction_x)
    assert.are.equal(0, direction.direction_y)

    local skill_button = find_node(engine, "btn_cast_skill")
    assert.is_not_nil(skill_button)
    assert.are.equal("EUIImage", skill_button.unit_type)
    assert.are.same({ x = 0, y = 0 }, skill_button.Anchor)
    assert.are.equal("official://image/10059", skill_button.Image)
    local skill_label = find_node(engine, "btn_cast_skill_text")
    assert.is_not_nil(skill_label)
    assert.are.equal("无技能", skill_label.Text)
    assert.are.equal(16, skill_label.FontSize)
    -- 1280×720 下右下技能键逻辑矩形为 (1168,624,80,80)，换算左下原点 y = 720 - 624 - 80 = 16。
    assert.are.same({ x = 1168, y = 16 }, skill_button.Position)
    assert.are.same({ x = 80, y = 80 }, skill_button.Size)
    assert.is_false(skill_button.TouchEnabled, "无技能时技能键必须禁用")

    local snapshot = Protocol.new_message(Protocol.MESSAGE_TYPES.SNAPSHOT, 2, {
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
    assert.is_true(skill_button.TouchEnabled, "持技能时技能键必须可用")
    assert.are.equal("释放\n墨汁炸弹", skill_label.Text)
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

  it("技能键按持有技能显示技能名并在无技能时禁用提示", function()
    local engine
    engine, restore_engine = install_fake_engine(fake)
    local text_write_counts = {}
    local raw_create_unit = _G.World.CreateUnit
    _G.World.CreateUnit = function(world, unit_type, values)
      local node = raw_create_unit(world, unit_type, values)
      if type(node) ~= "table" or type(values) ~= "table" or values.Name ~= "btn_cast_skill_text" then
        return node
      end
      local backing = {}
      for key, value in pairs(node) do
        backing[key] = value
      end
      local counts = {}
      text_write_counts.btn_cast_skill_text = counts
      local proxy = setmetatable({}, {
        __index = backing,
        __newindex = function(_, key, value)
          counts[key] = (counts[key] or 0) + 1
          backing[key] = value
        end,
      })
      for i = 1, #engine.nodes do
        if engine.nodes[i] == node then
          engine.nodes[i] = proxy
          break
        end
      end
      return proxy
    end
    local init_ok, init_result = pcall(function()
      return ClientApp.Bootstrap.init({ auto_mount = true })
    end)
    _G.World.CreateUnit = raw_create_unit
    assert.is_true(init_ok, tostring(init_result))
    assert.is_true(init_result)
    local skill_button = assert(find_node(engine, "btn_cast_skill"))
    local skill_label = assert(find_node(engine, "btn_cast_skill_text"))
    assert.is_false(skill_button.TouchEnabled)
    assert.are.equal("无技能", skill_label.Text)

    local function text_writes()
      return (text_write_counts.btn_cast_skill_text or {}).Text or 0
    end

    local seq = 10
    local function send_skill_snapshot(skill)
      seq = seq + 1
      local snapshot = Protocol.new_message(Protocol.MESSAGE_TYPES.SNAPSHOT, seq, {
        tick = seq * 3,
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
            held_skill = skill,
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
      fake:remote(Protocol.CHANNELS.SNAPSHOT):FireAllClients(assert(Protocol.encode_envelope(snapshot)))
      fake:advance_frame(FIXED_STEP_S)
    end

    local base_writes = text_writes()
    for _ = 1, 3 do
      send_skill_snapshot(nil)
      assert.is_false(skill_button.TouchEnabled)
      assert.are.equal("无技能", skill_label.Text)
      assert.are.equal(base_writes, text_writes())
    end

    local cases = {
      { skill = Protocol.SKILLS.INK_BOMB, name = "墨汁炸弹" },
      { skill = Protocol.SKILLS.FIRE_RING, name = "火环" },
      { skill = Protocol.SKILLS.MUD_SWAMP, name = "泥巴沼泽" },
      { skill = Protocol.SKILLS.AUTO_TURRET, name = "自动炮台" },
      { skill = Protocol.SKILLS.SCALPEL, name = "手术刀" },
      { skill = Protocol.SKILLS.GOLDEN_BELL, name = "金钟罩" },
      { skill = Protocol.SKILLS.VACUUM, name = "吸尘器" },
      { skill = Protocol.SKILLS.SPEED_BOOTS, name = "飞毛腿" },
      { skill = Protocol.SKILLS.GIANTIZE, name = "巨大化" },
      { skill = Protocol.SKILLS.DISGUISE_MINE, name = "伪装地雷" },
    }
    for _, case in ipairs(cases) do
      local before_writes = text_writes()
      send_skill_snapshot(case.skill)
      assert.is_true(skill_button.TouchEnabled, case.name)
      assert.are.equal("释放\n" .. case.name, skill_label.Text)
      assert.are.equal(before_writes + 1, text_writes(), case.name)
      for _ = 1, 2 do
        send_skill_snapshot(case.skill)
        assert.is_true(skill_button.TouchEnabled, case.name)
        assert.are.equal("释放\n" .. case.name, skill_label.Text)
        assert.are.equal(before_writes + 1, text_writes(), case.name)
      end
    end

    local clear_writes = text_writes()
    send_skill_snapshot(nil)
    assert.is_false(skill_button.TouchEnabled)
    assert.are.equal("无技能", skill_label.Text)
    assert.are.equal(clear_writes + 1, text_writes())
    for _ = 1, 2 do
      send_skill_snapshot(nil)
      assert.is_false(skill_button.TouchEnabled)
      assert.are.equal("无技能", skill_label.Text)
      assert.are.equal(clear_writes + 1, text_writes())
    end
  end)

  it("技能键在多画幅使用受控字阶且四字技能名宽不超过圆钮内弦", function()
    local engine
    engine, restore_engine = install_fake_engine(fake, { x = 1920, y = 1080 })
    assert.is_true(ClientApp.Bootstrap.init({ auto_mount = true }))
    local skill_button = assert(find_node(engine, "btn_cast_skill"))
    local skill_label = assert(find_node(engine, "btn_cast_skill_text"))
    local viewports = {
      { 1920, 1080 },
      { 1920, 1440 },
      { 1920, 1199 },
      { 2280, 1080 },
      { 2402, 1080 },
      { 720, 1280 },
      { 1280, 720 },
    }
    for _, viewport in ipairs(viewports) do
      engine.resolution.x = viewport[1]
      engine.resolution.y = viewport[2]
      for _ = 1, 30 do
        fake:advance_frame(FIXED_STEP_S)
      end
      local font_size = skill_label.FontSize
      local is_controlled = false
      for _, token_size in pairs(UiTokens.FONT_SIZE) do
        if font_size == token_size then
          is_controlled = true
          break
        end
      end
      assert.is_true(is_controlled, string.format("%dx%d 字号 %s 不在 FONT_SIZE 表内", viewport[1], viewport[2], tostring(font_size)))
      assert.is_true(font_size >= 16, "技能名字号不得低于 16px")
      local radius = math.min(skill_button.Size.x, skill_button.Size.y) * 0.5
      local inner_chord = 2 * math.sqrt(radius * radius - font_size * font_size)
      local skill_width = font_size * 4
      assert.is_true(
        skill_width <= inner_chord,
        string.format(
          "%dx%d 技能名宽 %.2f 超过圆钮内弦 %.2f",
          viewport[1], viewport[2], skill_width, inner_chord
        )
      )
    end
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
    -- HUD 冷暗玻璃底板必须与 ui_layout 单一真源给出的 hud_card 完全一致。
    local frame = UiLayout.new_frame()
    assert.is_true(UiLayout.compute_into(1280, 720, frame))
    assert.are.same({ x = 32, y = 136, w = 176, h = 132 }, {
      x = frame.hud_card.x, y = frame.hud_card.y, w = frame.hud_card.w, h = frame.hud_card.h,
    })
    assert.are.equal("EUIImage", first.unit_type)
    assert_engine_rect(first, engine_rect_of(frame.hud_card, 720), "HUD 冷暗底板")

    local color_panel = assert(ClientApp.Bootstrap.create_color_panel())
    assert.is_not_nil(color_panel)
    local swatch = find_node(engine, "color_1_swatch")
    assert.is_not_nil(swatch)
    assert.are.same({ r = 230, g = 57, b = 70, a = 255 }, swatch.Color)
    local button = find_node(engine, "color_1_button")
    assert.is_not_nil(button)
    assert.is_true(button.TouchEnabled)

    -- 所有 UI 工厂创建的节点必须统一 Anchor=(0,0)，避免引擎按中心锚点二次偏移。
    for i = 1, #engine.nodes do
      local node = engine.nodes[i]
      if node.Anchor ~= nil then
        assert.are.equal(0, node.Anchor.x, node.Name .. " 的 Anchor.x 应为 0")
        assert.are.equal(0, node.Anchor.y, node.Name .. " 的 Anchor.y 应为 0")
      end
      -- SE 的 StretchAreaPercentEnabled 默认 true；本仓 Token 是像素九宫格，必须显式关闭百分比解释。
      if node.StretchArea ~= nil then
        assert.is_false(
          node.StretchAreaPercentEnabled,
          node.Name .. " 的 StretchAreaPercentEnabled 应为 false（像素九宫格）"
        )
        assert.is_true(
          node.StretchArea.x + node.StretchArea.y <= math.floor(node.Size.y * 0.8),
          node.Name .. " 上下边距之和不得超过高度 80%"
        )
        assert.is_true(
          node.StretchArea.z + node.StretchArea.w <= math.floor(node.Size.x * 0.8),
          node.Name .. " 左右边距之和不得超过宽度 80%"
        )
      end
    end
    local hud_card = assert(find_node(engine, "hud_card_bg"))
    local hud_margin = math.min(UiTokens.STRETCH.HUD_CARD.top, math.floor(hud_card.Size.y * 0.4))
    assert.are.equal(hud_margin, hud_card.StretchArea.x, "hud_card_bg 上边距应按节点高度钳制")
    assert.are.equal(hud_margin, hud_card.StretchArea.y, "hud_card_bg 下边距应按节点高度钳制")
  end)

  it("视口变化后面板按各自缩放基准原地重排并同步左下原点坐标映射", function()
    local engine
    engine, restore_engine = install_fake_engine(fake, { x = 0, y = 0 })
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1", auto_mount = true }))

    -- 客户端帧回调每 30 帧轮询一次设备视口变化。
    local RESOLUTION_POLL_FRAMES = 30
    local initial_node_count = #engine.nodes
    ---按 ui_layout 单一真源校验一档视口下的全部几何与字号。
    ---@param sw number
    ---@param sh number
    ---@param portrait boolean
    local viewport_frame = UiLayout.new_frame()
    local function assert_viewport(sw, sh, portrait)
      assert.is_true(UiLayout.compute_into(sw, sh, viewport_frame))
      local frame = viewport_frame
      local scale = frame.scale
      assert.is_true(scale >= UiLayout.MIN_SCALE and scale <= UiLayout.MAX_SCALE)
      assert.are.equal(portrait, frame.is_portrait)
      local expected_caption_fonts = {
        ["1280x720"] = 12,
        ["1920x1080"] = 16,
        ["720x1280"] = 12,
        ["960x540"] = 12,
      }
      local caption_font = expected_caption_fonts[sw .. "x" .. sh]
      assert.is_not_nil(caption_font)

      -- 移动端控件与 HUD 外框必须逐像素等于布局真源。
      assert_engine_rect(find_node(engine, "joystick_move"), engine_rect_of(frame.joystick, sh), "摇杆")
      assert_engine_rect(find_node(engine, "btn_cast_skill"), engine_rect_of(frame.skill_button, sh), "技能键")
      assert_engine_rect(
        find_node(engine, "btn_toggle_leaderboard"),
        engine_rect_of(frame.leaderboard_toggle, sh),
        "榜单开关"
      )
      assert_engine_rect(find_node(engine, "hud_card_bg"), engine_rect_of(frame.hud_card, sh), "HUD 统计卡")
      assert_engine_rect(find_node(engine, "hud_status_bg"), engine_rect_of(frame.hud_status, sh), "HUD 状态卡")
      assert_engine_rect(find_node(engine, "hud_skill_bg"), engine_rect_of(frame.hud_skill, sh), "HUD 技能卡")

      -- HUD 首行标题贴在统计卡左上内边距处，字号随缩放但不低于 12。
      local hud_caption = assert(find_node(engine, "stat_score_caption"))
      assert.are.equal(caption_font, hud_caption.FontSize, "HUD 标题字号应来自 Token 缩放")
      assert.is_true(hud_caption.FontSize >= 12, "HUD 标题字号不得小于 12")
      local caption_rect = absolute_engine_rect(hud_caption)
      local card_rect = engine_rect_of(frame.hud_card, sh)
      assert.is_true(
        math.abs(caption_rect.x - (card_rect.x + frame.hud_pad)) <= 0.51,
        "HUD 标题左边距应等于 hud_pad"
      )
      assert_inside(hud_caption, find_node(engine, "hud_card_bg"), "HUD 积分标题")

      -- 复活倒计时标题必须落在复活底板内。
      local revive_caption = assert(find_node(engine, "revive_countdown_caption"))
      assert_inside(revive_caption, find_node(engine, "revive_modal_bg"), "复活倒计时标题")
      assert.is_true(revive_caption.FontSize >= 12, "复活倒计时字号不得小于 12")

      -- 选色：横屏同排、竖屏同列，且色块与按钮都不得越出选色底板。
      local color_1_button = assert(find_node(engine, "color_1_button"))
      local color_4_button = assert(find_node(engine, "color_4_button"))
      local color_bg = assert(find_node(engine, "color_modal_bg"))
      assert_inside(color_1_button, color_bg, "选色按钮 1")
      assert_inside(color_4_button, color_bg, "选色按钮 4")
      local color_1_rect = absolute_engine_rect(color_1_button)
      local color_4_rect = absolute_engine_rect(color_4_button)
      if portrait then
        assert.is_true(
          math.abs(color_1_rect.x - color_4_rect.x) <= 0.51,
          "竖屏选色应同列"
        )
        assert.is_true(color_4_rect.y < color_1_rect.y, "竖屏选色应向下排列")
      else
        assert.is_true(
          math.abs(color_1_rect.y - color_4_rect.y) <= 0.51,
          "横屏选色应同行"
        )
        assert.is_true(color_4_rect.x > color_1_rect.x, "横屏选色应向右排列")
      end

      -- 榜单：横屏双榜并排、竖屏双榜上下。
      local leaderboard_kills = assert(find_node(engine, "leaderboard_kills_title"))
      local leaderboard_revives = assert(find_node(engine, "leaderboard_revives_title"))
      local leaderboard_bg = assert(find_node(engine, "leaderboard_modal_bg"))
      assert_inside(leaderboard_kills, leaderboard_bg, "人屠榜标题")
      assert_inside(leaderboard_revives, leaderboard_bg, "复活榜标题")
      local kills_rect = absolute_engine_rect(leaderboard_kills)
      local revives_rect = absolute_engine_rect(leaderboard_revives)
      if portrait then
        assert.is_true(math.abs(kills_rect.x - revives_rect.x) <= 0.51, "竖屏双榜应同列")
        assert.is_true(revives_rect.y < kills_rect.y, "竖屏双榜应上下排列")
      else
        assert.is_true(math.abs(kills_rect.y - revives_rect.y) <= 0.51, "横屏双榜应同行")
        assert.is_true(revives_rect.x > kills_rect.x, "横屏双榜应并排排列")
      end
    end

    engine.resolution.x, engine.resolution.y = 1280, 720
    for _ = 1, RESOLUTION_POLL_FRAMES do
      fake:advance_frame(FIXED_STEP_S)
    end
    assert.are.equal(initial_node_count, #engine.nodes)
    assert_viewport(1280, 720, false)

    -- 视口放大至 1920x1080（1.0 基准缩放），面板与移动端控件同步原地更新。
    engine.resolution.x = 1920
    engine.resolution.y = 1080
    for _ = 1, RESOLUTION_POLL_FRAMES do
      fake:advance_frame(FIXED_STEP_S)
    end
    assert.are.equal(initial_node_count, #engine.nodes)
    assert_viewport(1920, 1080, false)

    -- 视口切换至 720x1280 竖屏。
    engine.resolution.x = 720
    engine.resolution.y = 1280
    for _ = 1, RESOLUTION_POLL_FRAMES do
      fake:advance_frame(FIXED_STEP_S)
    end
    assert.are.equal(initial_node_count, #engine.nodes)
    assert_viewport(720, 1280, true)

    -- 切回 960x540 横屏，验证坐标映射基准同步回切。
    engine.resolution.x = 960
    engine.resolution.y = 540
    for _ = 1, RESOLUTION_POLL_FRAMES do
      fake:advance_frame(FIXED_STEP_S)
    end
    assert.are.equal(initial_node_count, #engine.nodes)
    assert_viewport(960, 540, false)
  end)

  it("client Bootstrap 按钮驱动选色、复活、ReviveShop 购买与榜单刷新", function()
    local engine
    engine, restore_engine = install_fake_engine(fake)
    local account_store = fake:account_store()
    account_store.data["acc-1"] = make_account_record(50, 100, nil, 0, 0)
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
    assert.is_true(buy_button.TouchEnabled, "可购买的商城按钮必须保留触控")
    buy_button.OnClicked:Fire(fake.local_player)
    fake:advance_time(FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)
    assert.are.equal("1/99", find_node(engine, "revive_shop_SNAKE_BODY_level").Text)
    assert.is_nil(find_node(engine, "revive_gold_beans_value"))

    local revive_button = find_node(engine, "revive_mode_paradise_coin_button")
    assert.is_not_nil(revive_button)
    assert.is_true(revive_button.TouchEnabled, "可用的复活入口必须保留触控")
    revive_button.OnClicked:Fire(fake.local_player)
    fake:advance_time(FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)
    assert.is_false(find_node(engine, "revive_countdown_caption").Visible)

    assert.is_true(ServerApp.Host.refresh_leaderboard(Protocol.LEADERBOARD_BOARDS.REVIVES))
    assert(find_node(engine, "btn_toggle_leaderboard")).OnClicked:Fire(fake.local_player)
    assert(find_node(engine, "leaderboard_tab_revives")).OnClicked:Fire(fake.local_player)
    local row_value = find_node(engine, "leaderboard_revives_row_1_value")
    assert.is_not_nil(row_value)
    assert.are.equal("1", row_value.Text)
  end)

  it("进房等待态隐藏常驻 HUD、技能键与摇杆，选色确认后恢复", function()
    local engine
    engine, restore_engine = install_fake_engine(fake)
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1", auto_mount = true }))
    fake:add_player(fake.local_player)
    assert.is_true(ServerApp.Host.mount())
    fake:advance_frame(0.7)
    local hud_card = assert(find_node(engine, "hud_card_bg"))
    local skill_button = assert(find_node(engine, "btn_cast_skill"))
    local joystick = assert(find_node(engine, "joystick_move"))
    assert.is_false(hud_card.Visible, "选色等待态不应显示常驻 HUD")
    assert.is_false(skill_button.Visible, "选色等待态不应显示技能键")
    assert.is_false(joystick.Visible, "选色等待态不应显示摇杆")

    local color_button = assert(find_node(engine, "color_3_button"))
    color_button.OnClicked:Fire(fake.local_player)
    fake:advance_time(FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)
    assert.is_true(hud_card.Visible, "入场后应显示常驻 HUD")
    assert.is_true(skill_button.Visible, "入场后应显示技能键")
    assert.is_true(joystick.Visible, "入场后应显示摇杆")
  end)

  it("五态互斥并禁用模态期间的战斗触控", function()
    local engine
    engine, restore_engine = install_fake_engine(fake)
    local original_flag = Kernel.DevConfig.GM_ENABLED
    Kernel.DevConfig.GM_ENABLED = true
    local ok, err = ClientApp.Bootstrap.init({ local_account_id = "acc-1", auto_mount = true })
    Kernel.DevConfig.GM_ENABLED = original_flag
    assert.is_true(ok, err)
    local joystick = assert(find_node(engine, "joystick_move"))
    local skill = assert(find_node(engine, "btn_cast_skill"))
    local leaderboard = assert(find_node(engine, "btn_toggle_leaderboard"))
    local gm = assert(find_node(engine, "gm_toggle"))
    local modal_names = { "color_modal_mask", "revive_modal_mask", "hud_card_bg", "leaderboard_modal_mask", "gm_drawer" }
    local sent = {}
    fake:remote(Protocol.CHANNELS.COMMAND).OnServerEvent:Connect(function(_, payload)
      sent[#sent + 1] = assert(Protocol.decode(payload)).type
    end)
    local nodes = #engine.nodes
    local function assert_mode(expected)
      for index, name in ipairs(modal_names) do
        assert.are.equal(index == expected, assert(find_node(engine, name)).Visible, name)
      end
      assert.are.equal(expected == 3, joystick.Visible)
      assert.are.equal(expected == 3, joystick.TouchEnabled)
      assert.are.equal(expected == 3, skill.Visible)
      assert.are.equal(expected == 3, skill.TouchEnabled)
      if expected ~= 3 then
        local commands_before = #sent
        joystick.OnTouchBegan:Fire({ TouchID = 42, BeganPosition = { x = 0, y = 0 } })
        joystick.OnTouchMoved:Fire({ TouchID = 42, MovedPosition = { x = 200, y = 0 } })
        skill.OnClicked:Fire(fake.local_player)
        assert.are.equal(commands_before, #sent)
      end
    end

    assert_mode(1)
    push_known_snake_snapshot(fake, 0, 0, false, 1, nil, Protocol.SKILLS.INK_BOMB)
    assert_mode(3)
    gm.OnClicked:Fire(fake.local_player)
    assert_mode(5)
    leaderboard.OnClicked:Fire(fake.local_player)
    assert_mode(4)
    gm.OnClicked:Fire(fake.local_player)
    assert_mode(4)
    push_known_snake_snapshot(fake, 0, 0, false, 2, "revive")
    assert_mode(2)
    leaderboard.OnClicked:Fire(fake.local_player)
    assert_mode(2)
    push_known_snake_snapshot(fake, 0, 0, false, 3, nil, Protocol.SKILLS.INK_BOMB)
    assert_mode(3)
    assert.are.equal(nodes, #engine.nodes)
  end)

  it("榜单与 DevGM 隐藏写失败时阻止目标开启，重试后五态互斥", function()
    local engine
    engine, restore_engine = install_fake_engine(fake)
    local original_flag = Kernel.DevConfig.GM_ENABLED
    Kernel.DevConfig.GM_ENABLED = true
    local ok, err = ClientApp.Bootstrap.init({ local_account_id = "acc-1", auto_mount = true })
    Kernel.DevConfig.GM_ENABLED = original_flag
    assert.is_true(ok, err)
    push_known_snake_snapshot(fake, 0, 0)
    local toggle = assert(find_node(engine, "btn_toggle_leaderboard"))
    local mask = assert(find_node(engine, "leaderboard_modal_mask"))
    local drawer = assert(find_node(engine, "gm_drawer"))
    local revive = assert(find_node(engine, "revive_modal_mask"))
    local function fail_hide(node)
      local visible, refuse = node.Visible, true
      node.Visible = nil
      setmetatable(node, {
        __index = function(_, key) if key == "Visible" then return visible end end,
        __newindex = function(self, key, value)
          if key ~= "Visible" then rawset(self, key, value); return end
          if refuse and value == false then error("拒绝隐藏") end
          visible = value
        end,
      })
      return function() refuse = false end
    end
    assert(find_node(engine, "gm_toggle")).OnClicked:Fire(fake.local_player)
    assert.is_true(drawer.Visible)
    local allow_drawer = fail_hide(drawer)
    toggle.OnClicked:Fire(fake.local_player)
    assert.is_true(drawer.Visible)
    assert.is_false(mask.Visible)
    allow_drawer()
    fake:advance_frame(1 / 60)
    assert.is_false(drawer.Visible)
    assert.is_true(mask.Visible)
    local allow_mask = fail_hide(mask)
    push_known_snake_snapshot(fake, 0, 0, false, 2, "revive")
    assert.is_true(mask.Visible)
    assert.is_false(revive.Visible)
    allow_mask()
    fake:advance_frame(1 / 60)
    assert.is_false(mask.Visible)
    assert.is_true(revive.Visible)
  end)

  it("手动榜单接收榜单脉冲但显隐独立于自动槽位与会话快照", function()
    local engine
    engine, restore_engine = install_fake_engine(fake)
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1", auto_mount = true }))
    local auto_mask = assert(find_node(engine, "leaderboard_modal_mask"))
    local count = #engine.nodes
    local manual = assert(ClientApp.Bootstrap.create_leaderboard_panel(engine.root))
    local manual_mask = engine.nodes[count + 1]
    assert.are.equal("leaderboard_modal_mask", manual_mask.Name)
    assert.is_false(manual_mask.Visible)
    push_known_snake_snapshot(fake, 0, 0)
    local toggle = assert(find_node(engine, "btn_toggle_leaderboard"))
    toggle.OnClicked:Fire(fake.local_player)
    assert.is_true(auto_mask.Visible)
    local wire = assert(Protocol.encode(Protocol.new_message(Protocol.MESSAGE_TYPES.LEADERBOARD, 1, {
      board = "kills", data_version = 2, entries = { { rank = 1, account_id = "acc-1", value = 17 } },
    })))
    fake:remote(Protocol.CHANNELS.LEADERBOARD).OnClientEvent:Fire(wire)
    assert.are.equal("17", assert(find_node(engine, "leaderboard_kills_row_1_value")).Text)
    assert.are.equal(17, manual:view().boards_by_id.kills.entries[1].value)
    assert.is_false(manual_mask.Visible)
    toggle.OnClicked:Fire(fake.local_player)
    manual:set_visible(true)
    assert.is_false(auto_mask.Visible)
    assert.is_true(manual_mask.Visible)
    push_known_snake_snapshot(fake, 0, 0, false, 2)
    assert.is_true(manual_mask.Visible)
    assert.is_false(auto_mask.Visible)
    assert.is_true(ClientApp.Bootstrap.dispose())
    for _, node in ipairs(engine.nodes) do assert.is_true(node.removed_from_parent) end
    manual:set_visible(false)
    assert.is_true(manual:view().visible)
  end)

  it("五面板自动挂载后 600 个 60 Hz 零脏帧累计堆增长不超过半 KB", function()
    local engine
    engine, restore_engine = install_fake_engine(fake)
    local original_flag = Kernel.DevConfig.GM_ENABLED
    Kernel.DevConfig.GM_ENABLED = true
    local ok, err = ClientApp.Bootstrap.init({ local_account_id = "acc-1", auto_mount = true })
    Kernel.DevConfig.GM_ENABLED = original_flag
    assert.is_true(ok, err)
    local function node(name) return assert(find_node(engine, name)) end
    local count = #engine.nodes
    assert.is_true(node("color_modal_mask").Visible)
    local accepted = 0
    assert(ClientApp.Bootstrap.on_message(function(message)
      if message.type == Protocol.MESSAGE_TYPES.SNAPSHOT then accepted = accepted + 1 end
    end))
    for index = 1, 30 do
      push_known_snake_snapshot(fake, 7, 9, false, index, nil, nil, index)
      for _ = 1, 6 do fake:advance_frame(1 / 60) end
    end
    assert.are.equal(30, accepted)
    assert.are.equal("30", node("stat_score_value").Text)
    node("gm_toggle").OnClicked:Fire(fake.local_player)
    node("gm_tab_body").OnClicked:Fire(fake.local_player)
    assert.is_true(node("gm_page_body").Visible)
    assert.are.equal("30", node("gm_body_score_value").Text)
    node("btn_toggle_leaderboard").OnClicked:Fire(fake.local_player)
    local board_wire = assert(Protocol.encode(Protocol.new_message(Protocol.MESSAGE_TYPES.LEADERBOARD, 1, {
      board = "kills", data_version = 1, entries = { { rank = 1, account_id = "acc-1", value = 11 } },
    })))
    fake:remote(Protocol.CHANNELS.LEADERBOARD).OnClientEvent:Fire(board_wire)
    assert.is_true(node("leaderboard_kills_row_1_value").Visible)
    assert.are.equal("11", node("leaderboard_kills_row_1_value").Text)
    push_known_snake_snapshot(fake, 7, 9, false, 31, "revive")
    assert.is_true(node("revive_modal_mask").Visible)
    push_known_snake_snapshot(fake, 7, 9, false, 32, nil, nil, 42)
    assert.is_true(node("stat_score_value").Visible)
    assert.are.equal("42", node("stat_score_value").Text)
    assert.are.equal(32, accepted)
    assert.are.equal(count, #engine.nodes)
    local camera_writes = 0
    engine.camera.Pitch = nil
    setmetatable(engine.camera, { __newindex = function(self, key, value)
      if key == "Pitch" then camera_writes = camera_writes + 1 else rawset(self, key, value) end
    end })
    local function frames()
      for _ = 1, 600 do fake:advance_frame(1 / 60) end
    end
    frames()
    local before_frames = camera_writes
    collectgarbage("collect")
    collectgarbage("collect")
    collectgarbage("stop")
    local before_kb = collectgarbage("count")
    local ran, failure = pcall(frames)
    local growth_kb = collectgarbage("count") - before_kb
    collectgarbage("restart")
    assert.is_true(ran, tostring(failure))
    assert.are.equal(before_frames + 600, camera_writes)
    assert.are.equal(32, accepted)
    assert.are.equal(count, #engine.nodes)
    assert.are.equal("42", node("stat_score_value").Text)
    assert.is_true(#engine.render_units > 0)
    assert.is_true(growth_kb <= 0.5, string.format("600 个零脏帧累计新增堆 %.3f KB", growth_kb))
  end)

  it("公开创建的 HUD 与选色立即投影并随会话释放", function()
    local engine
    engine, restore_engine = install_fake_engine(fake)
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1" }))
    local hud = assert(ClientApp.Bootstrap.create_hud())
    local color = assert(ClientApp.Bootstrap.create_color_panel())
    local score = assert(find_node(engine, "stat_score_value"))
    local color_mask = assert(find_node(engine, "color_modal_mask"))
    local function source(value)
      return { local_entity_id = 7, snakes = { { entity_id = 7, score = value } } }
    end
    local listener_score
    assert(ClientApp.Bootstrap.on_message(function()
      hud:Update(source(41))
      listener_score = score.Text
    end))
    push_known_snake_snapshot(fake, 10, 20)
    assert.are.equal("41", listener_score)
    assert.are.equal("41", score.Text)

    local setter_score, setter_color
    engine.camera.Pitch = nil
    setmetatable(engine.camera, {
      __newindex = function(camera, key, value)
        rawset(camera, key, value)
        if key == "Pitch" then
          hud:Update(source(42))
          color:set_visible(false)
          setter_score, setter_color = score.Text, color_mask.Visible
        end
      end,
    })
    fake:advance_frame(1 / 60)
    assert.are.equal("42", setter_score)
    assert.is_false(setter_color)
    assert.are.equal("42", score.Text)
    assert.is_false(color_mask.Visible)

    assert.is_true(ClientApp.Bootstrap.dispose())
    local writes = 0
    for _, node in ipairs(engine.nodes) do
      assert.is_true(node.removed_from_parent)
      local props = {}
      for field, value in pairs(node) do props[field] = value end
      for field in pairs(props) do node[field] = nil end
      setmetatable(node, { __index = props, __newindex = function() writes = writes + 1 end })
    end
    hud:Update(source(99))
    color:Update(source(99))
    hud:set_visible(false)
    color:set_visible(true)
    assert.is_true(hud:Relayout(720, 1280))
    assert.is_true(color:Relayout(720, 1280))
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1" }))
    fake:advance_frame(1 / 60)
    assert.are.equal(0, writes)
  end)

  it("公开构造在下行回调重入释放时返回 panel_disposed", function()
    local engine
    engine, restore_engine = install_fake_engine(fake)
    local bootstrap = ClientApp.Bootstrap
    assert.is_true(bootstrap.init({ local_account_id = "acc-1" }))
    local received, disposed = {}, false
    assert(bootstrap.on_message(function(message)
      received[#received + 1] = message.seq
      if message.seq == 1 then
        push_known_snake_snapshot(fake, 10, 20, false, 2)
      else
        disposed = bootstrap.dispose()
      end
    end))
    push_known_snake_snapshot(fake, 10, 20, false, 1)
    assert.are.same({ 1 }, received)

    local panel, err = bootstrap.create_hud()
    assert.are.same({ 1, 2 }, received)
    assert.is_true(disposed)
    assert.is_true(assert(find_node(engine, "hud_card_bg")).removed_from_parent)
    assert.is_nil(panel)
    assert.are.equal("panel_disposed", err)
  end)

  it("手动 HUD 隐藏持续失败也不阻挡自动选色退出", function()
    local engine
    engine, restore_engine = install_fake_engine(fake)
    local bootstrap = ClientApp.Bootstrap
    assert.is_true(bootstrap.init({ local_account_id = "acc-1", auto_mount = true }))
    local automatic = assert(find_node(engine, "hud_card_bg"))
    local color = assert(find_node(engine, "color_modal_mask"))
    local joystick = assert(find_node(engine, "joystick_move"))
    assert.is_true(color.Visible)
    assert.is_false(automatic.Visible)
    assert.is_false(joystick.Visible)

    local parent = {}
    local hud = assert(bootstrap.create_hud(parent))
    local manual
    for _, node in ipairs(engine.nodes) do
      if node.Name == "hud_card_bg" and node.Parent == parent then
        manual = node
        break
      end
    end
    assert(manual)
    hud:set_visible(true)
    fake:advance_frame(1 / 60)
    assert.is_true(manual.Visible)
    manual.Visible = nil
    local hide_attempts, fail_hide = 0, true
    setmetatable(manual, {
      __index = { Visible = true },
      __newindex = function(node, key, value)
        if key == "Visible" and value == false then
          hide_attempts = hide_attempts + 1
          if fail_hide then error("引擎拒绝隐藏独立 HUD") end
        end
        rawset(node, key, value)
      end,
    })
    hud:set_visible(false)
    fake:advance_frame(1 / 60)
    assert.is_true(hide_attempts > 0)
    assert.is_true(manual.Visible)

    push_known_snake_snapshot(fake, 10, 20)
    assert.is_false(color.Visible)
    assert.is_true(automatic.Visible)
    assert.is_true(joystick.Visible)
    fake:advance_frame(1 / 60)
    assert.is_true(manual.Visible)
    assert.is_true(automatic.Visible)
    assert.is_true(joystick.TouchEnabled)

    fail_hide = false
    hud:set_visible(false)
    assert.is_false(manual.Visible)
  end)

  it("下行 drain 固定批次尾界并在监听器 dispose 后停止", function()
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1" }))
    local received = {}
    assert(ClientApp.Bootstrap.on_message(function(message)
      local seq = message.seq
      received[#received + 1] = seq
      if seq == 1 then
        push_known_snake_snapshot(fake, 10, 20, false, 1)
        push_known_snake_snapshot(fake, 10, 20, false, 2)
        push_known_snake_snapshot(fake, 10, 20, false, 3)
      elseif seq == 2 then
        push_known_snake_snapshot(fake, 10, 20, false, 4)
        push_known_snake_snapshot(fake, 10, 20, false, 5)
      elseif seq == 4 then
        ClientApp.Bootstrap.dispose()
      end
    end))
    push_known_snake_snapshot(fake, 10, 20, false, 1)
    assert.are.same({ 1 }, received)
    fake:advance_frame(1 / 60)
    assert.are.same({ 1, 2, 3 }, received)
    fake:advance_frame(1 / 60)
    assert.are.same({ 1, 2, 3, 4 }, received)
    assert.is_nil(ClientApp.Bootstrap.view())
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1" }))
    assert(ClientApp.Bootstrap.on_message(function(message)
      received[#received + 1] = message.seq
    end))
    fake:advance_frame(1 / 60)
    assert.are.same({ 1, 2, 3, 4 }, received)
  end)

  it("技能键迟挂时即使 HUD 仍缺失也投影中文技能名和禁用态", function()
    local engine
    engine, restore_engine = install_fake_engine(fake)
    local create = _G.World.CreateUnit
    local allow_skill = false
    _G.World.CreateUnit = function(world, kind, values)
      if values.Name == "hud_card_bg" or (values.Name == "btn_cast_skill" and not allow_skill) then
        return nil
      end
      return create(world, kind, values)
    end
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1", auto_mount = true }))
    assert.is_nil(find_node(engine, "btn_cast_skill"))
    push_known_snake_snapshot(fake, 10, 20, false, 1, nil, Protocol.SKILLS.INK_BOMB)
    local toggle = assert(find_node(engine, "btn_toggle_leaderboard"))
    toggle.OnClicked:Fire(fake.local_player)
    allow_skill = true
    fake:advance_frame(1.01)
    assert.is_nil(find_node(engine, "hud_card_bg"))
    local skill = assert(find_node(engine, "btn_cast_skill"))
    local label = assert(find_node(engine, "btn_cast_skill_text"))
    assert.are.equal("释放\n墨汁炸弹", label.Text)
    assert.is_false(skill.Visible)
    assert.is_false(skill.TouchEnabled)
    toggle.OnClicked:Fire(fake.local_player)
    assert.is_true(skill.Visible)
    assert.is_true(skill.TouchEnabled)
    assert.are.equal("释放\n墨汁炸弹", label.Text)
  end)

  it("摇杆隐藏写失败时先阻止模态打开并在下一宿主出口恢复", function()
    local engine
    engine, restore_engine = install_fake_engine(fake)
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1", auto_mount = true }))
    push_known_snake_snapshot(fake, 10, 20)
    local joystick = assert(find_node(engine, "joystick_move"))
    local hud = assert(find_node(engine, "hud_card_bg"))
    local revive = assert(find_node(engine, "revive_modal_mask"))
    assert.is_true(joystick.Visible)
    assert.is_true(hud.Visible)
    joystick.Visible = nil
    local attempts = 0
    setmetatable(joystick, {
      __index = { Visible = true },
      __newindex = function(node, key, value)
        if key == "Visible" and value == false then
          attempts = attempts + 1
          if attempts == 1 then error("引擎拒绝隐藏摇杆") end
        end
        rawset(node, key, value)
      end,
    })
    push_known_snake_snapshot(fake, 10, 20, false, 2, "revive")
    assert.are.equal(1, attempts)
    assert.is_true(joystick.Visible)
    assert.is_false(joystick.TouchEnabled)
    assert.is_false(hud.Visible)
    assert.is_false(revive.Visible)
    fake:advance_frame(1 / 60)
    assert.are.equal(2, attempts)
    assert.is_false(joystick.Visible)
    assert.is_false(joystick.TouchEnabled)
    assert.is_false(hud.Visible)
    assert.is_true(revive.Visible)
  end)

  it("返回战斗态时取消过期摇杆隐藏意图并恢复 HUD", function()
    local engine
    engine, restore_engine = install_fake_engine(fake)
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1", auto_mount = true }))
    push_known_snake_snapshot(fake, 10, 20, false, 1)
    local joystick = assert(find_node(engine, "joystick_move"))
    local hud = assert(find_node(engine, "hud_card_bg"))
    local revive = assert(find_node(engine, "revive_modal_mask"))
    local skill = assert(find_node(engine, "btn_cast_skill"))
    assert.is_true(joystick.Visible)
    assert.is_true(hud.Visible)
    joystick.Visible = nil
    local attempts = 0
    setmetatable(joystick, {
      __index = { Visible = true },
      __newindex = function(node, key, value)
        if key == "Visible" and value == false then
          attempts = attempts + 1
          error("引擎持续拒绝隐藏摇杆")
        end
        rawset(node, key, value)
      end,
    })
    push_known_snake_snapshot(fake, 10, 20, false, 2, "revive")
    assert.are.equal(1, attempts)
    assert.is_false(joystick.TouchEnabled)
    assert.is_false(hud.Visible)
    assert.is_false(revive.Visible)
    push_known_snake_snapshot(fake, 10, 20, false, 3)
    assert.is_true(hud.Visible)
    assert.is_true(skill.Visible)
    assert.is_false(revive.Visible)
    assert.is_true(joystick.Visible)
    assert.is_true(joystick.TouchEnabled)
    local before = attempts
    fake:advance_frame(1 / 60)
    assert.are.equal(before, attempts)
  end)

  local function observe_manual_flushes(on_check)
    local spawn = Spoke.SpokeTree.spawn_manual
    local flushes, depth = 0, 0
    Spoke.SpokeTree.spawn_manual = function(...)
      local tree, fault = spawn(...)
      if on_check ~= nil then
        local has_pending = tree.has_pending
        tree.has_pending = function(self)
          on_check()
          return has_pending(self)
        end
      end
      local flush = tree.flush
      tree.flush = function(self)
        flushes = flushes + 1
        depth = depth + 1
        local ok, err = pcall(flush, self)
        depth = depth - 1
        if not ok then error(err, 0) end
      end
      return tree, fault
    end
    return function() return flushes, depth end, function() Spoke.SpokeTree.spawn_manual = spawn end
  end

  it("真实 10 Hz 快照在帧出口被接受并按需冲刷且面板零冗余写入", function()
    local accepted, checked_accepted, checked_exits = 0, 0, 0
    local read_flush, stop_observing_spawn = observe_manual_flushes(function()
      if accepted > checked_accepted then
        checked_accepted = accepted
        checked_exits = checked_exits + 1
      end
    end)
    local engine
    engine, restore_engine = install_fake_engine(fake)
    local original_flag = Kernel.DevConfig.GM_ENABLED
    Kernel.DevConfig.GM_ENABLED = true
    local ok, err = ClientApp.Bootstrap.init({ local_account_id = "acc-1", auto_mount = true })
    Kernel.DevConfig.GM_ENABLED = original_flag
    stop_observing_spawn()
    assert.is_true(ok, err)
    local frame, wire_index, accepting_in_frame = 0, 0, 0
    local in_camera_read = false
    assert(ClientApp.Bootstrap.on_message(function(message)
      if message.type == Protocol.MESSAGE_TYPES.SNAPSHOT then
        accepted = accepted + 1
        if in_camera_read then accepting_in_frame = accepting_in_frame + 1 end
      end
    end))

    local snapshot_count, warmup_count = 100, 10
    local remote = fake:remote(Protocol.CHANNELS.SNAPSHOT).OnClientEvent
    local wires = {}
    local ui_writes, color_calls = 0, 0
    _G.World.CurrentCamera = nil
    local get_service = _G.game.GetService
    -- 在 FrameUpdate 的相机服务读取内重入公开下行端口，模拟同帧到达的快照。
    _G.game.GetService = function(self, name)
      if name == "World" and #wires > 0 then
        frame = frame + 1
        if frame % 6 == 0 then
          wire_index = wire_index + 1
          in_camera_read = true
          remote:Fire(wires[wire_index])
          in_camera_read = false
        end
      end
      return get_service(self, name)
    end
    local function frames(count)
      for _ = 1, count do fake:advance_frame(1 / 60) end
    end
    local new_color = _G.Color.New
    _G.Color.New = function(...)
      color_calls = color_calls + 1
      return new_color(...)
    end
    for _, ui_node in ipairs(engine.nodes) do
      local fields = {}
      for key, value in pairs(ui_node) do fields[key] = value end
      for key in pairs(fields) do ui_node[key] = nil end
      setmetatable(ui_node, {
        __index = fields,
        __newindex = function(_, key, value)
          ui_writes = ui_writes + 1
          fields[key] = value
        end,
      })
    end

    local decode = Protocol.decode
    local function measure(revive, seq_start)
      frame, wire_index = 0, 0
      for index = 1, snapshot_count + warmup_count do
        local snapshot = known_snake_snapshot(7, 9, false, seq_start + index, revive and "revive" or nil, nil, 42)
        if revive then snapshot.local_player.revive.remaining_ticks = 89 - index % 2 end
        wires[index] = assert(Protocol.encode_envelope(snapshot))
      end
      frames(warmup_count * 6)
      local before_accepted, before_exits, before_flush = accepted, checked_exits, read_flush()
      local before_ui, before_colors, before_nodes = ui_writes, color_calls, #engine.nodes
      local before_render_nodes = #engine.render_units
      local decoded_kb = 0
      Protocol.decode = function(wire)
        local before = collectgarbage("count")
        local message, decode_err = decode(wire)
        decoded_kb = decoded_kb + (collectgarbage("count") - before)
        return message, decode_err
      end
      collectgarbage("collect")
      collectgarbage("collect")
      collectgarbage("stop")
      local before_kb = collectgarbage("count")
      local ran, failure = pcall(frames, snapshot_count * 6)
      local total_kb = collectgarbage("count") - before_kb
      collectgarbage("restart")
      Protocol.decode = decode
      assert.is_true(ran, tostring(failure))
      assert.are.equal(snapshot_count, accepted - before_accepted)
      assert.are.equal(snapshot_count, checked_exits - before_exits)
      assert.are.equal(revive and snapshot_count or 0, read_flush() - before_flush)
      local last_tick = (seq_start + snapshot_count + warmup_count) * Protocol.SNAPSHOT.INTERVAL_TICKS
      assert.are.equal(last_tick, assert(ClientApp.Bootstrap.view()).latest_tick)
      assert.are.equal(0, accepting_in_frame)
      assert.are.equal(before_ui, ui_writes)
      assert.are.equal(before_colors, color_calls)
      assert.are.equal(before_nodes, #engine.nodes)
      assert.are.equal(before_render_nodes, #engine.render_units)
      local residual_kb = total_kb - decoded_kb
      assert.is_true(residual_kb <= 0.5, string.format("%s：总堆 %.3f KB，解码 %.3f KB，剩余 %.3f KB",
        revive and "倒计时同文案冲刷" or "标量不变", total_kb, decoded_kb, residual_kb))
      return string.format("%.3f / %.3f / %.3f", total_kb, decoded_kb, residual_kb)
    end

    remote:Fire(assert(Protocol.encode_envelope(known_snake_snapshot(7, 9, false, 1, nil, nil, 42))))
    local stable = measure(false, 1)
    assert.are.equal("42", assert(find_node(engine, "stat_score_value")).Text)
    assert.are.equal("42", assert(find_node(engine, "gm_body_score_value")).Text)

    local revive_start = 2 + snapshot_count + warmup_count
    remote:Fire(assert(Protocol.encode_envelope(known_snake_snapshot(7, 9, false, revive_start, "revive"))))
    local flushed = measure(true, revive_start)
    local countdown = assert(find_node(engine, "revive_countdown_value"))
    assert.is_true(countdown.Visible)
    assert.are.equal("3.0s", countdown.Text)
    _G.game.GetService = get_service

    local summary_path = os.getenv("GITHUB_STEP_SUMMARY")
    if summary_path ~= nil then
      local summary = assert(io.open(summary_path, "a"))
      summary:write("\n10 Hz 堆增长 KB（总量 / 协议解码 / 其余）\n\n- 标量不变：", stable,
        "\n- 同文案冲刷：", flushed, "\n")
      summary:close()
    end
  end)

  it("同批阵亡与复活只在树内投影摇杆状态并停止旧方向", function()
    local read_flush, stop_observing_spawn = observe_manual_flushes()
    local ok, joystick, directions, knob, engine = pcall(mount_joystick)
    stop_observing_spawn()
    assert.is_true(ok, tostring(joystick))
    local revive_mask = assert(find_node(engine, "revive_modal_mask"))
    push_known_snake_snapshot(fake, 0, 0, false, 1)
    local center = knob.Position
    drag_right(joystick, 7)
    assert.are.same({ { -1, 0 } }, directions)
    local fields = { Visible = joystick.Visible, TouchEnabled = joystick.TouchEnabled }
    local writes = {}
    joystick.Visible, joystick.TouchEnabled = nil, nil
    setmetatable(joystick, {
      __index = fields,
      __newindex = function(node, key, value)
        if fields[key] ~= nil then
          local _, depth = read_flush()
          writes[#writes + 1] = { key, value, depth }
          fields[key] = value
        else
          rawset(node, key, value)
        end
      end,
    })
    ClientApp.Bootstrap.on_message(function(message)
      if message.seq == 2 then
        push_known_snake_snapshot(fake, 0, 0, false, 3, "revive")
        push_known_snake_snapshot(fake, 0, 0, false, 4)
      end
    end)
    push_known_snake_snapshot(fake, 0, 0, false, 2)
    local before = read_flush()
    fake:advance_frame(FIXED_STEP_S)
    assert.are.equal(before + 1, read_flush())
    assert.are.same({}, writes)
    assert.is_false(revive_mask.Visible)
    assert.is_true(joystick.Visible)
    assert.is_true(joystick.TouchEnabled)
    assert.are.same(center, knob.Position)
    assert.are.same({ { -1, 0 }, { 0, 0 } }, directions)
    joystick.OnTouchMoved:Fire({ TouchID = 7, MovedPosition = { x = 20, y = 100 } })
    assert.are.equal(2, #directions)
    drag_right(joystick, 8)
    push_known_snake_snapshot(fake, 0, 0, false, 5, "revive")
    assert.are.equal(before + 2, read_flush())
    assert.are.same({ { "Visible", false, 1 }, { "TouchEnabled", false, 1 } }, writes)
    assert.is_true(revive_mask.Visible)
    assert.is_false(joystick.Visible)
    assert.is_false(joystick.TouchEnabled)
  end)

  it("宿主快照在单次树冲刷内写 HUD 积分与复活遮罩", function()
    local engine
    engine, restore_engine = install_fake_engine(fake)
    local read_flush, stop_observing_spawn = observe_manual_flushes()
    local ok, ready, err = pcall(ClientApp.Bootstrap.init, { local_account_id = "acc-1", auto_mount = true })
    stop_observing_spawn()
    assert.is_true(ok, tostring(ready))
    assert.is_true(ready, err)

    local function observe(name, field, target)
      local node = assert(find_node(engine, name))
      local value, observed = node[field], {}
      node[field] = nil
      setmetatable(node, {
        __index = { [field] = value },
        __newindex = function(self, key, next_value)
          local _, depth = read_flush()
          if key == field and next_value == target then observed[#observed + 1] = depth end
          rawset(self, key, next_value)
        end,
      })
      return observed
    end
    local score = observe("stat_score_value", "Text", "5")
    local revive = observe("revive_modal_mask", "Visible", true)
    local before = read_flush()
    push_known_snake_snapshot(fake, 10, 20, false, 1)
    assert.are.equal(before + 1, read_flush())
    assert.are.same({ 1 }, score)
    push_known_snake_snapshot(fake, 10, 20, false, 2)
    assert.are.equal(before + 1, read_flush())
    assert.are.same({ 1 }, score)
    push_known_snake_snapshot(fake, 10, 20, false, 3, "revive")
    assert.are.equal(before + 2, read_flush())
    assert.are.same({ 1 }, revive)
  end)

  it("摇杆显隐与 HUD 文案写入失败后，同值快照仍重试并分发", function()
    local engine
    engine, restore_engine = install_fake_engine(fake)
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1", auto_mount = true }))
    local joystick = assert(find_node(engine, "joystick_move"))
    local score = assert(find_node(engine, "stat_score_value"))
    local old_score = score.Text
    score.Text = nil
    local score_writes = 0
    setmetatable(score, {
      __index = { Text = old_score },
      __newindex = function(node, key, value)
        if key == "Text" then
          score_writes = score_writes + 1
          if score_writes == 1 then
            error("引擎拒绝文案写入")
          end
        end
        rawset(node, key, value)
      end,
    })
    assert.is_false(joystick.Visible)
    joystick.Visible = nil
    local writes = 0
    setmetatable(joystick, {
      __newindex = function(node, key, value)
        if key == "Visible" then
          writes = writes + 1
          if writes == 1 then
            error("引擎拒绝显隐写入")
          end
        end
        rawset(node, key, value)
      end,
    })
    local received = {}
    ClientApp.Bootstrap.on_message(function(message)
      received[#received + 1] = message.seq
    end)

    push_known_snake_snapshot(fake, 10, 20, false, 1)
    assert.are.equal(1, writes)
    assert.are.equal(1, score_writes)
    assert.are.equal(old_score, score.Text)
    assert.are.same({ 1 }, received)
    push_known_snake_snapshot(fake, 11, 20, false, 2)
    assert.are.equal(2, writes)
    assert.are.equal(2, score_writes)
    assert.are.equal("5", score.Text)
    assert.are.same({ 1, 2 }, received)
    assert.is_true(joystick.Visible)
  end)

  it("#101 出生首条入场快照即同刻显示状态卡底板与出生保护行", function()
    local engine
    engine, restore_engine = install_fake_engine(fake)
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1", auto_mount = true }))
    fake:add_player(fake.local_player)
    assert.is_true(ServerApp.Host.mount())
    fake:advance_frame(0.7)
    local status_bg = assert(find_node(engine, "hud_status_bg"))
    local protection_name = assert(find_node(engine, "status_protection_name"))
    local protection_time = assert(find_node(engine, "status_protection_time"))
    assert.is_false(status_bg.Visible, "选色等待态不应显示状态卡")
    local node_count = #engine.nodes

    assert(find_node(engine, "color_3_button")).OnClicked:Fire(fake.local_player)
    fake:advance_time(FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)
    assert.is_true(status_bg.Visible, "出生保护期间应显示状态卡底板")
    assert.is_true(protection_name.Visible, "出生保护名称应与底板同刻可见")
    assert.is_true(protection_time.Visible, "出生保护时间应与底板同刻可见")
    assert.are.equal(node_count, #engine.nodes, "入场投影不应新建节点")
  end)

  it("生产构建客户端零 GM 节点，开发构建才创建 GM 入口与抽屉", function()
    local engine
    local original_flag = Kernel.DevConfig.GM_ENABLED
    engine, restore_engine = install_fake_engine(fake)

    -- 先跑生产构建：假引擎不会回收上一轮节点，生产态必须一个 GM 节点都不建。
    Kernel.DevConfig.GM_ENABLED = false
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1", auto_mount = true }))
    assert.is_nil(find_node(engine, "gm_toggle"), "生产构建不得创建 GM 入口")
    assert.is_nil(find_node(engine, "gm_drawer"), "生产构建不得创建 GM 抽屉")
    assert.is_nil(fake.remote_events[Kernel.DevConfig.GM_CHANNEL])
    local sent, err = ClientApp.Bootstrap.send_gm({ action = "quick.max" })
    assert.is_false(sent)
    assert.are.equal("gm_disabled", err)
    for i = 1, #engine.nodes do
      local name = engine.nodes[i].Name
      assert.is_nil(
        string.match(name, "^gm_"),
        "生产构建出现了 GM 节点: " .. tostring(name)
      )
    end
    ClientApp.Bootstrap.dispose()

    -- 再跑开发构建：同一套工厂必须真的建出 GM 节点，否则上面的断言是空过。
    Kernel.DevConfig.GM_ENABLED = true
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1", auto_mount = true }))
    assert.is_not_nil(find_node(engine, "gm_toggle"), "开发构建应创建 GM 入口")
    assert.is_not_nil(find_node(engine, "gm_drawer"), "开发构建应创建 GM 抽屉")
    assert.is_not_nil(fake.remote_events[Kernel.DevConfig.GM_CHANNEL])
    Kernel.DevConfig.GM_ENABLED = original_flag
  end)

  it("适配层幂等缓存跳过未变化属性的引擎写入与 Color.New，值变化仍写入", function()
    local engine
    local original_flag = Kernel.DevConfig.GM_ENABLED
    engine, restore_engine = install_fake_engine(fake)
    Kernel.DevConfig.GM_ENABLED = true

    local tracked_names = {
      stat_score_value = true,
      color_1_card = true,
      gm_tab_attr = true,
      gm_tab_attr_text = true,
      gm_body_score_value = true,
      gm_status = true,
      leaderboard_tab_kills = true,
      leaderboard_kills_row_1_value = true,
    }
    local tracked_order = { "stat_score_value", "color_1_card", "gm_tab_attr", "gm_tab_attr_text",
      "gm_body_score_value", "gm_status", "leaderboard_tab_kills", "leaderboard_kills_row_1_value" }
    local write_counts = {}
    local raw_create_unit = _G.World.CreateUnit
    _G.World.CreateUnit = function(world, unit_type, values)
      local node = raw_create_unit(world, unit_type, values)
      local name = type(values) == "table" and values.Name
      if type(node) ~= "table" or not tracked_names[name] then
        return node
      end
      local backing = {}
      for key, value in pairs(node) do
        backing[key] = value
      end
      local counts = {}
      write_counts[name] = counts
      local proxy = {}
      setmetatable(proxy, {
        __index = backing,
        __newindex = function(_, key, value)
          counts[key] = (counts[key] or 0) + 1
          backing[key] = value
        end,
      })
      for i = 1, #engine.nodes do
        if engine.nodes[i] == node then
          engine.nodes[i] = proxy
          break
        end
      end
      return proxy
    end

    local color_new_calls = 0
    local raw_color_new = _G.Color.New
    _G.Color.New = function(r, g, b, a)
      color_new_calls = color_new_calls + 1
      return raw_color_new(r, g, b, a)
    end

    local totals = {}
    local run_ok, run_err = pcall(function()
      assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1", auto_mount = true }))
      local function send_score_snapshot(seq, tick, score)
        local snapshot = Protocol.new_message(Protocol.MESSAGE_TYPES.SNAPSHOT, seq, {
          tick = tick,
          snakes = {
            {
              entity_id = 7,
              kind = Protocol.ENTITY_KINDS.PLAYER,
              account_id = "acc-1",
              color_index = 3,
              x_m = 0,
              y_m = 0,
              heading_rad = 0,
              score = score,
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
          pickups = {},
          placed = {},
          projectiles = {},
          effects = {},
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
      end
      local function sum_tracked_writes()
        local sums = {}
        for _, name in ipairs(tracked_order) do
          local sum = 0
          for _, count in pairs(write_counts[name] or {}) do
            sum = sum + count
          end
          sums[name] = sum
        end
        return sums
      end

      send_score_snapshot(1, 10, 10)
      send_score_snapshot(2, 20, 10)
      local toggle = assert(find_node(engine, "btn_toggle_leaderboard"))
      toggle.OnClicked:Fire(fake.local_player)
      local board_wire = assert(Protocol.encode(Protocol.new_message(Protocol.MESSAGE_TYPES.LEADERBOARD, 1, {
        board = "kills", data_version = 1, entries = { { rank = 1, account_id = "acc-1", value = 8 } },
      })))
      local board_remote = fake:remote(Protocol.CHANNELS.LEADERBOARD).OnClientEvent
      board_remote:Fire(board_wire)
      assert.are.equal("8", assert(find_node(engine, "leaderboard_kills_row_1_value")).Text)
      local tab = assert(find_node(engine, "leaderboard_tab_kills"))
      totals.before_same = sum_tracked_writes()
      totals.color_new_before_same = color_new_calls

      send_score_snapshot(3, 30, 10)
      send_score_snapshot(4, 40, 10)
      board_remote:Fire(board_wire)
      tab.OnClicked:Fire(fake.local_player)
      tab.OnTouchEnded:Fire()
      totals.after_same = sum_tracked_writes()
      totals.color_new_after_same = color_new_calls

      toggle.OnClicked:Fire(fake.local_player)
      totals.score_text_before_change = write_counts.stat_score_value.Text or 0
      send_score_snapshot(5, 50, 42)
      totals.score_text_after_change = write_counts.stat_score_value.Text or 0
      totals.score_value_text = assert(find_node(engine, "stat_score_value")).Text
      assert.are.equal("42", assert(find_node(engine, "gm_body_score_value")).Text)
    end)

    Kernel.DevConfig.GM_ENABLED = original_flag
    _G.World.CreateUnit = raw_create_unit
    _G.Color.New = raw_color_new

    assert.is_true(run_ok, tostring(run_err))
    for i = 1, #tracked_order do
      local name = tracked_order[i]
      assert.are.equal(totals.before_same[name], totals.after_same[name], name .. " 相同属性值不得重复写引擎节点")
    end
    assert.are.equal(totals.color_new_before_same, totals.color_new_after_same, "相同颜色值不得重复构造 Color.New")
    assert.are.equal(totals.score_text_before_change + 1, totals.score_text_after_change, "积分变化必须写入一次 Text")
    assert.are.equal("42", totals.score_value_text)
  end)

  it("受管按钮同色触摸零 Color 写入与构造，拒写后同值触摸补写", function()
    local engine
    engine, restore_engine = install_fake_engine(fake)
    local color_new_calls = 0
    local new_color = _G.Color.New
    _G.Color.New = function(red, green, blue, alpha)
      color_new_calls = color_new_calls + 1
      return new_color(red, green, blue, alpha)
    end
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1", auto_mount = true }))

    local function observe_color(node, refuse_once)
      local color = node.Color
      local writes = 0
      node.Color = nil
      setmetatable(node, {
        __index = function(_, field)
          if field == "Color" then return color end
        end,
        __newindex = function(self, field, value)
          if field ~= "Color" then
            rawset(self, field, value)
            return
          end
          writes = writes + 1
          if refuse_once and writes == 1 then error("引擎拒绝染色") end
          color = value
        end,
      })
      return function() return writes end
    end

    local palette = UiTokens.COLOR
    local function assert_color(rgba, node)
      assert.are.same({ r = rgba[1], g = rgba[2], b = rgba[3], a = rgba[4] }, node.Color)
    end

    local select_button = assert(find_node(engine, "color_1_button"))
    assert.is_true(select_button.TouchEnabled)
    assert_color(palette.BTN_BLUE, select_button)
    local select_writes = observe_color(select_button, true)
    local before = color_new_calls
    select_button.OnTouchBegan:Fire()
    assert.are.equal(1, select_writes())
    assert_color(palette.BTN_BLUE, select_button)
    select_button.OnTouchBegan:Fire()
    assert.are.equal(2, select_writes())
    assert.are.equal(before + 2, color_new_calls)
    assert_color(palette.BTN_BLUE_PRESS, select_button)

    push_known_snake_snapshot(fake, 0, 0, false, 1, "revive")
    assert.is_false(select_button.TouchEnabled)
    assert_color(palette.BTN_DISABLED, select_button)
    assert.are.equal(3, select_writes())
    before = color_new_calls
    select_button.OnTouchEnded:Fire()
    assert.are.equal(3, select_writes(), "抬起复用禁用染色已成功写入的颜色")
    assert.are.equal(before, color_new_calls)

    local revive_button = assert(find_node(engine, "revive_mode_keep_revive_button"))
    local shop_button = assert(find_node(engine, "revive_shop_" .. Protocol.UPGRADES.SNAKE_BODY .. "_button"))
    assert.is_false(revive_button.TouchEnabled)
    assert.is_true(shop_button.TouchEnabled)
    assert_color(palette.BTN_DISABLED, revive_button)
    assert_color(palette.BTN_BLUE, shop_button)
    local shop_writes = observe_color(shop_button, false)
    shop_button.OnTouchBegan:Fire()
    shop_button.OnTouchEnded:Fire()
    shop_button.OnTouchEnded:Fire()
    assert.are.equal(0, shop_writes())
    assert.are.equal(before, color_new_calls)
    assert_color(palette.BTN_BLUE, shop_button)
  end)

  it("复活静态标题只提交一次文案且拒写后补写", function()
    local engine
    engine, restore_engine = install_fake_engine(fake)
    local create = _G.World.CreateUnit
    local writes = { revive_countdown_caption = 0, revive_shop_title = 0 }
    _G.World.CreateUnit = function(world, unit_type, values)
      local node = create(world, unit_type, values)
      local name = values.Name
      if writes[name] == nil then return node end
      local text = node.Text
      if text ~= nil and text ~= "" then writes[name] = writes[name] + 1 end
      node.Text = nil
      return setmetatable(node, {
        __index = function(_, field)
          if field == "Text" then return text end
        end,
        __newindex = function(self, field, value)
          if field ~= "Text" then
            rawset(self, field, value)
            return
          end
          writes[name] = writes[name] + 1
          if name == "revive_shop_title" and writes[name] == 1 then error("引擎拒绝文案") end
          text = value
        end,
      })
    end
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1", auto_mount = true }))
    assert.are.equal("复活倒计时", assert(find_node(engine, "revive_countdown_caption")).Text)
    local shop_title = assert(find_node(engine, "revive_shop_title"))
    assert.are.equal("", shop_title.Text)
    assert.are.same({ revive_countdown_caption = 1, revive_shop_title = 1 }, writes)

    fake:advance_frame(1 / 60)
    assert.are.equal("复活商城", shop_title.Text)
    assert.are.same({ revive_countdown_caption = 1, revive_shop_title = 2 }, writes)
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
    account_store.data["acc-1"] = make_account_record(50, 100, {
      SNAKE_BODY = Config.PERMANENT_UPGRADES.SNAKE_BODY.MAX_LEVELS,
      SPEED = 0,
      SIZE = 0,
      MAGNET = 0,
      REVIVE_TIME_CARD = 0,
    }, 0, 0)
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
    assert.is_false(buy_button.TouchEnabled, "满级商品按钮必须禁用")
    assert.are.equal("99/99", find_node(engine, "revive_shop_SNAKE_BODY_level").Text)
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
    assert.is_nil(ClientApp.Bootstrap.view())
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
    assert.is_not_nil(ClientApp.Bootstrap.view())
  end)

  it("Players:GetPlayers 返回字典表时全部在线玩家正常接入", function()
    local p1 = fake:make_player("dict-1")
    local p2 = fake:make_player("dict-2")
    fake.players_service:add_online(p1)
    fake.players_service:add_online(p2)
    fake.players_service.GetPlayers = function()
      return { second_key = p2, first_key = p1 }
    end

    assert.is_true(ServerApp.Host.mount())
    assert.are.equal("loaded", ServerApp.Host.get_account_status(p1.UserId))
    assert.are.equal("loaded", ServerApp.Host.get_account_status(p2.UserId))
    for _, player in ipairs({ p1, p2 }) do
      local envelope = assert(Protocol.encode_envelope(Protocol.new_message(
        Protocol.MESSAGE_TYPES.ENTER_ROOM,
        1,
        { request_id = "enter-" .. player.UserId }
      )))
      local select_env = assert(Protocol.encode_envelope(Protocol.new_message(
        Protocol.MESSAGE_TYPES.SELECT_COLOR,
        2,
        { request_id = "color-" .. player.UserId, color_index = 4 }
      )))
      fake:remote(Protocol.CHANNELS.COMMAND).OnServerEvent:Fire(player, envelope)
      fake:remote(Protocol.CHANNELS.COMMAND).OnServerEvent:Fire(player, select_env)
    end
    fake:advance_time(FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)
    for _, player in ipairs({ p1, p2 }) do
      local personal_snap = nil
      local sent = fake:outbound(Protocol.CHANNELS.SNAPSHOT)
      for i = 1, #sent do
        if sent[i].player == player then
          personal_snap = assert(Protocol.decode(sent[i].payload))
        end
      end
      assert.is_not_nil(personal_snap, "字典中的在线玩家必须收到个人裁剪快照")
      assert.is_not_nil(personal_snap.local_player, "字典中的在线玩家必须完成入场")
      assert.are.equal(player.UserId, personal_snap.local_player.account_id)
    end
  end)

  it("GetPlayers 数组超过 10 人时仍按数组原顺序接入", function()
    local array_players = {}
    for i = 1, 12 do
      array_players[i] = fake:make_player("arr-user-" .. i)
      fake.players_service:add_online(array_players[i])
    end
    local expected_order = {}
    for i = 1, 12 do
      expected_order[i] = array_players[i].UserId
    end
    fake.players_service.GetPlayers = function()
      return array_players
    end

    assert.is_true(ServerApp.Host.mount())
    local loaded_keys = {}
    for i = 1, #fake:account_store().calls do
      local call = fake:account_store().calls[i]
      if call.op == "GetAsync" then
        loaded_keys[#loaded_keys + 1] = call.key
      end
    end
    assert.are.same(expected_order, loaded_keys)
  end)

  it("Host.mount 故障矩阵：各故障点干净回滚全部订阅且恢复后可重试成功", function()
    local function assert_clean_rollback(case_name)
      assert.are.equal(0, fake.heartbeat:listener_count(), case_name)
      assert.are.equal(0, fake.players_service.PlayerAdded:listener_count(), case_name)
      assert.are.equal(0, fake.players_service.PlayerRemoving:listener_count(), case_name)
      assert.are.equal(
        0,
        fake:remote(Protocol.CHANNELS.COMMAND).OnServerEvent:listener_count(),
        case_name
      )
      assert.are.equal(
        0,
        fake.commodity_service.GoodsPurchaseCompleted:listener_count(),
        case_name
      )
      assert.are.equal(0, fake.local_player.LoseClient:listener_count(), case_name)
    end

    local cases = {
      {
        name = "GetPlayers 属性读取抛错",
        code = "players_unavailable",
        arrange = function()
          local original = fake.services.Players
          fake.services.Players = setmetatable({}, { __index = function(_, key)
            if key == "GetPlayers" then error("players property fault") end
            return original[key]
          end })
          return function() fake.services.Players = original end
        end,
      },
      {
        name = "Task.Spawn 属性读取抛错",
        code = "task_service_unavailable",
        arrange = function()
          local original = fake.services.Task
          fake.services.Task = setmetatable({}, { __index = function(_, key)
            if key == "Spawn" then error("task property fault") end
            return original[key]
          end })
          return function() fake.services.Task = original end
        end,
      },
      {
        name = "初始在线玩家读档 Task:Spawn 抛错",
        code = "initial_player_join_failed",
        arrange = function()
          fake.players_service:add_online(fake.local_player)
          local original_spawn = fake.task_service.Spawn
          fake.task_service.Spawn = function()
            error("simulated_task_spawn_failure")
          end
          return function()
            fake.task_service.Spawn = original_spawn
          end
        end,
        after_retry = function()
          assert.are.equal("loaded", ServerApp.Host.get_account_status("acc-1"))
        end,
      },
      {
        name = "初始在线玩家 LoseClient:Connect 抛错",
        code = "initial_player_join_failed",
        arrange = function()
          fake.players_service:add_online(fake.local_player)
          local lose_signal = fake.local_player.LoseClient
          local original_connect = lose_signal.Connect
          lose_signal.Connect = function()
            error("simulated_lose_client_connect_failure")
          end
          return function()
            lose_signal.Connect = original_connect
          end
        end,
        after_retry = function()
          assert.are.equal(1, fake.local_player.LoseClient:listener_count())
        end,
      },
      {
        name = "GetPlayers 抛错",
        code = "get_players_failed",
        arrange = function()
          local original_get_players = fake.players_service.GetPlayers
          fake.players_service.GetPlayers = function()
            error("simulated_offline_players")
          end
          return function()
            fake.players_service.GetPlayers = original_get_players
          end
        end,
      },
      {
        name = "RemoteEvent.New 第 4 次抛错",
        code = "remote_event_unavailable",
        arrange = function()
          local original_new = fake.RemoteEvent.New
          local calls = 0
          fake.RemoteEvent.New = function(name)
            calls = calls + 1
            if calls == 4 then
              error("simulated_remote_new_failure")
            end
            return original_new(name)
          end
          return function()
            fake.RemoteEvent.New = original_new
          end
        end,
      },
      {
        name = "RemoteEvent.New 返回缺失 OnServerEvent 的实例",
        code = "remote_event_unavailable",
        arrange = function()
          local original_new = fake.RemoteEvent.New
          fake.RemoteEvent.New = function(name)
            if name == Protocol.CHANNELS.COMMAND then
              return { FireAllClients = function() end }
            end
            return original_new(name)
          end
          return function()
            fake.RemoteEvent.New = original_new
          end
        end,
      },
      {
        name = "GetDataStore 抛错",
        code = "data_store_unavailable",
        arrange = function()
          local ds_service = fake.data_store_service
          local original_get_store = ds_service.GetDataStore
          ds_service.GetDataStore = function()
            error("simulated_data_store_unready")
          end
          return function()
            ds_service.GetDataStore = original_get_store
          end
        end,
      },
      {
        name = "GoodsPurchaseCompleted Connect 抛错",
        code = "host_connect_failed",
        arrange = function()
          local board_signal = fake.commodity_service.GoodsPurchaseCompleted
          local original_connect = board_signal.Connect
          board_signal.Connect = function()
            error("simulated_connect_failure")
          end
          return function()
            board_signal.Connect = original_connect
          end
        end,
        after_retry = function()
          fake:add_player(fake.local_player)
          assert.is_not_nil(enter_and_select(fake, 3).local_player)
        end,
      },
    }

    for _, method in ipairs({ "FireClient", "FireAllClients" }) do
      cases[#cases + 1] = {
        name = method .. " 属性读取抛错",
        code = "remote_event_unavailable",
        arrange = function()
          local remote = fake:remote(Protocol.CHANNELS.SNAPSHOT)
          local original = remote[method]
          remote[method] = nil
          setmetatable(remote, { __index = function(_, key)
            if key == method then error("remote property fault") end
          end })
          return function()
            setmetatable(remote, nil)
            remote[method] = original
          end
        end,
      }
    end

    for index = 1, #cases do
      local case = cases[index]
      assert.is_true(ServerApp.Host.dispose())
      fake:remove_player(fake.local_player)
      local restore = case.arrange()
      local ok, err = ServerApp.Host.mount()
      assert.is_false(ok, case.name)
      assert.are.equal(case.code, err, case.name)
      assert_clean_rollback(case.name)

      restore()
      assert.is_true(ServerApp.Host.mount(), case.name)
      assert.are.equal(1, fake.heartbeat:listener_count(), case.name)
      assert.are.equal(1, fake.players_service.PlayerAdded:listener_count(), case.name)
      assert.are.equal(1, fake.players_service.PlayerRemoving:listener_count(), case.name)
      assert.are.equal(
        1,
        fake:remote(Protocol.CHANNELS.COMMAND).OnServerEvent:listener_count(),
        case.name
      )
      assert.are.equal(
        1,
        fake.commodity_service.GoodsPurchaseCompleted:listener_count(),
        case.name
      )
      if case.after_retry ~= nil then
        case.after_retry()
      end
      assert.is_true(ServerApp.Host.dispose(), case.name)
      fake:remove_player(fake.local_player)
    end
  end)

  it("双端宿主接受 SE 引擎 type 返回 RemoteEvent 的实例", function()
    local engine_remotes = setmetatable({}, { __mode = "k" })
    local original_new = fake.RemoteEvent.New
    local original_type = _G.type
    fake.RemoteEvent.New = function(name)
      local remote = original_new(name)
      engine_remotes[remote] = true
      return remote
    end
    _G.type = function(value)
      if original_type(value) == "table" and engine_remotes[value] then
        return "RemoteEvent"
      end
      return original_type(value)
    end

    local server_ok, server_err = ServerApp.Host.mount()
    local client_ok, client_err = ClientApp.Bootstrap.init({ local_account_id = "acc-1" })

    _G.type = original_type
    fake.RemoteEvent.New = original_new
    ClientApp.Bootstrap.dispose()
    ServerApp.Host.dispose()

    assert.is_true(server_ok, tostring(server_err))
    assert.is_true(client_ok, tostring(client_err))
  end)


  it("只读 Vector3（__newindex 抛错）下渲染与相机同步不崩溃且写入正确坐标", function()
    local engine
    engine, restore_engine = install_fake_engine(fake)
    local function new_readonly_vector(x, y, z)
      return setmetatable({}, {
        __index = { x = x, y = y, z = z },
        __newindex = function()
          error("Vector3 component is read-only")
        end,
      })
    end
    _G.Vector3 = { New = new_readonly_vector }

    assert.is_true(ServerApp.Host.mount())
    fake:add_player(fake.local_player)
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1", auto_mount = true }))
    push_known_snake_snapshot(fake, 12, -8)

    local ok, err = pcall(function()
      for _ = 1, 60 do
        fake:advance_frame(1 / 60)
      end
      fake.run_service.FrameUpdate:Fire(1 / 60)
    end)
    assert.is_true(ok, tostring(err))

    local found_position = false
    for i = 1, #engine.render_units do
      local pos = engine.render_units[i].Position
      if pos ~= nil and math.abs(pos.x - 12) < 1 and math.abs(pos.z + 8) < 1 then
        found_position = true
      end
    end
    assert.is_true(found_position, "只读 Vector3 回退构造后蛇渲染位置仍应来自快照坐标")
    assert.is_not_nil(engine.camera.Focus)
    assert.is_true(math.abs(engine.camera.Focus.x - 12) < 5, "相机 Focus.x 应由回退构造的新向量写入")
    assert.is_true(math.abs(engine.camera.Focus.z + 8) < 5, "相机 Focus.z 应由回退构造的新向量写入")
  end)

  it("FrameUpdate 中单个同步步骤抛错不扩散且不影响后续相机同步", function()
    local engine
    engine, restore_engine = install_fake_engine(fake)
    local raw_create = _G.World.CreateUnit
    local destroyed_units = 0
    _G.World.CreateUnit = function(world, unit_type, values)
      local unit = raw_create(world, unit_type, values)
      if unit_type == "RenderUnit" then
        local backing = {}
        for k, v in pairs(unit) do
          backing[k] = v
        end
        backing.Destroy = function()
          destroyed_units = destroyed_units + 1
          unit.Destroy(unit)
        end
        return setmetatable({}, {
          __index = backing,
          __newindex = function(_, key, value)
            if key == "Position" then
              error("render position rejected")
            end
            backing[key] = value
          end,
        })
      end
      return unit
    end

    assert.is_true(ServerApp.Host.mount())
    fake:add_player(fake.local_player)
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1", auto_mount = true }))
    push_known_snake_snapshot(fake, 12, -8)

    local ok, err = pcall(function()
      for _ = 1, 10 do
        fake:advance_frame(1 / 60)
      end
    end)
    assert.is_true(ok, tostring(err))
    assert.is_not_nil(engine.camera.Focus)
    assert.is_true(math.abs(engine.camera.Focus.x - 12) < 5)
    assert.is_true(#engine.render_units > 0)
    assert.are.equal(#engine.render_units, destroyed_units, "首次更新失败句柄的全部 RenderUnit 必须销毁而非泄漏")
  end)

  it("渲染写入 Position 临时失败恢复后同坐标仍会重试写入", function()
    restore_engine = select(2, install_fake_engine(fake))
    local raw_create = _G.World.CreateUnit
    local fail_position_writes = false
    local unit_proxies = {}
    local recovered_position_writes = 0
    local in_recovery = false
    _G.World.CreateUnit = function(world, unit_type, values)
      local unit = raw_create(world, unit_type, values)
      if unit_type == "RenderUnit" then
        local backing = {}
        for k, v in pairs(unit) do
          backing[k] = v
        end
        local proxy = setmetatable({}, {
          __index = backing,
          __newindex = function(_, key, value)
            if key == "Position" and fail_position_writes then
              error("transient position failure")
            end
            if key == "Position" and in_recovery then
              recovered_position_writes = recovered_position_writes + 1
            end
            backing[key] = value
          end,
        })
        unit_proxies[#unit_proxies + 1] = proxy
        return proxy
      end
      return unit
    end

    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1", auto_mount = true }))
    push_known_snake_snapshot(fake, 3, 4)
    for _ = 1, 30 do
      fake:advance_frame(1 / 30)
    end

    push_known_snake_snapshot(fake, 20, -5, false, 2)
    fake.run_service.FrameUpdate:Fire(0)
    fail_position_writes = true
    fake.run_service.FrameUpdate:Fire(1)
    fail_position_writes = false
    in_recovery = true
    for _ = 1, 5 do
      fake.run_service.FrameUpdate:Fire(0)
    end
    in_recovery = false
    assert.is_true(recovered_position_writes > 0, "临时 Position 写入失败恢复后必须重新触发 Position 宿主写入")

    local found_recovered = false
    for i = 1, #unit_proxies do
      local pos = unit_proxies[i].Position
      if pos ~= nil and math.abs(pos.x - 20) < 1 and math.abs(pos.z + 5) < 1 then
        found_recovered = true
      end
    end
    assert.is_true(found_recovered, "临时 Position 写入失败不得提前推进缓存导致后续同坐标跳过重试")
  end)

  local function assert_no_client_subscriptions(fake_host)
    assert.are.equal(0, fake_host.run_service.FrameUpdate:listener_count())
    for channel_name, remote in pairs(fake_host.remote_events) do
      if channel_name ~= Protocol.CHANNELS.COMMAND then
        assert.are.equal(0, remote.OnClientEvent:listener_count(), channel_name)
      end
    end
  end

  it("Bootstrap.init 在 RemoteEvent.New 或 OnClientEvent 订阅抛错时干净回滚且重试可成功", function()
    local original_new = fake.RemoteEvent.New
    local calls = 0
    fake.RemoteEvent.New = function(name)
      calls = calls + 1
      if calls == 3 then
        error("simulated_client_remote_new_failure")
      end
      return original_new(name)
    end
    local ok, err = ClientApp.Bootstrap.init({ local_account_id = "acc-1" })
    assert.is_false(ok)
    assert.is_string(err)
    assert.is_nil(ClientApp.Bootstrap.view())
    assert_no_client_subscriptions(fake)

    fake.RemoteEvent.New = original_new
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1" }))
    assert.is_not_nil(ClientApp.Bootstrap.view())
    ClientApp.Bootstrap.dispose()

    local event_remote = fake:remote(Protocol.CHANNELS.EVENT)
    local signal = event_remote.OnClientEvent
    local original_connect = signal.Connect
    signal.Connect = function()
      error("simulated_on_client_connect_failure")
    end
    local ok2, err2 = ClientApp.Bootstrap.init({ local_account_id = "acc-1" })
    assert.is_false(ok2)
    assert.is_string(err2)
    assert.is_nil(ClientApp.Bootstrap.view())
    assert_no_client_subscriptions(fake)

    fake.RemoteEvent.New = function(name)
      if name == Protocol.CHANNELS.EVENT then
        return { OnClientEvent = {} }
      end
      return original_new(name)
    end
    local ok3 = ClientApp.Bootstrap.init({ local_account_id = "acc-1" })
    assert.is_false(ok3)
    assert_no_client_subscriptions(fake)

    fake.RemoteEvent.New = original_new
    signal.Connect = original_connect
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1" }))
    assert.is_not_nil(ClientApp.Bootstrap.view())
  end)

  it("Bootstrap.init 在 auto_mount 子步骤抛错时隔离失败且不留下僵尸会话", function()
    local engine
    local resolution = { x = 1280, y = 720 }
    engine, restore_engine = install_fake_engine(fake, resolution)
    local raw_create = _G.World.CreateUnit
    local joystick_calls = 0
    _G.World.CreateUnit = function(world, unit_type, values)
      local node = raw_create(world, unit_type, values)
      if values and values.Name == "joystick_move" then
        joystick_calls = joystick_calls + 1
        if joystick_calls == 1 then
          node.OnTouchBegan = {
            Connect = function()
              error("simulated_joystick_connect_failure")
            end,
          }
        end
      end
      return node
    end

    local direction_messages = {}
    fake:remote(Protocol.CHANNELS.COMMAND).OnServerEvent:Connect(function(_, envelope)
      local message = Protocol.decode(envelope)
      if message ~= nil and message.type == Protocol.MESSAGE_TYPES.DIRECTION_INPUT then
        direction_messages[#direction_messages + 1] = message
      end
    end)

    local ok, mounted, mount_err = pcall(ClientApp.Bootstrap.init, { auto_mount = true })
    assert.is_true(ok, tostring(mounted))
    assert.is_true(mounted, tostring(mount_err))
    assert.is_not_nil(ClientApp.Bootstrap.view())
    local color_title = assert(find_node(engine, "color_title"))
    local skill_button = assert(find_node(engine, "btn_cast_skill"))
    local leaderboard_toggle = assert(find_node(engine, "btn_toggle_leaderboard"))
    local failed_joystick = assert(engine.joysticks[1])
    assert.is_true(failed_joystick.removed_from_parent or failed_joystick.destroyed)

    resolution.x, resolution.y = 720, 1280
    _G.World.CreateUnit = raw_create
    fake:advance_frame(0.5)
    assert.are.equal(1, #engine.joysticks, "1 秒冷却窗口内不应补挂")
    fake:advance_frame(0.6)
    assert.are.equal(2, #engine.joysticks)
    assert.are.equal(color_title, find_node(engine, "color_title"))
    assert.are.equal(skill_button, find_node(engine, "btn_cast_skill"))
    assert.are.equal(leaderboard_toggle, find_node(engine, "btn_toggle_leaderboard"))
    local active_joysticks = {}
    for i = 1, #engine.joysticks do
      if not engine.joysticks[i].removed_from_parent and not engine.joysticks[i].destroyed then
        active_joysticks[#active_joysticks + 1] = engine.joysticks[i]
      end
    end
    assert.are.equal(1, #active_joysticks, "失效摇杆清理后原会话应补挂且仅保留一个可用摇杆")
    local joystick = active_joysticks[1]
    local layout = UiLayout.new_frame()
    assert.is_true(UiLayout.compute_into(720, 1280, layout))
    assert_engine_rect(joystick, engine_rect_of(layout.joystick, 1280), "迟挂摇杆的竖屏几何")
    assert_engine_rect(skill_button, engine_rect_of(layout.skill_button, 1280), "既有技能键的竖屏几何")
    push_known_snake_snapshot(fake, 0, 0)
    assert.is_true(joystick.Visible)
    local cx = joystick.Position.x + joystick.Size.x * 0.5
    local cy = joystick.Position.y + joystick.Size.y * 0.5
    joystick.OnTouchBegan:Fire({ BeganPosition = { x = cx, y = cy }, TouchID = 3 })
    joystick.OnTouchMoved:Fire({
      BeganPosition = { x = cx, y = cy },
      MovedPosition = { x = cx + joystick.Size.x * 0.5, y = cy },
      TouchID = 3,
    })
    fake:advance_frame(FIXED_STEP_S)
    assert.is_true(#direction_messages > 0, "补挂后的摇杆方向事件必须能驱动输入通道发出方向指令")
  end)

  it("UI 补挂持续失败时按间隔限频重试而不逐帧创建销毁节点", function()
    restore_engine = select(2, install_fake_engine(fake))
    local raw_create = _G.World.CreateUnit
    local create_calls = 0
    _G.World.CreateUnit = function(world, unit_type, values)
      local node = raw_create(world, unit_type, values)
      if unit_type ~= "RenderUnit" then
        create_calls = create_calls + 1
      end
      if type(node) == "table" and type(values) == "table"
        and values.Name ~= nil and tostring(values.Name):match("^hud_") ~= nil
      then
        local backing = {}
        for k, v in pairs(node) do
          backing[k] = v
        end
        return setmetatable({}, {
          __index = backing,
          __newindex = function(_, key, value)
            if key == "Size" then
              error("persistent hud size rejection")
            end
            backing[key] = value
          end,
        })
      end
      return node
    end

    assert.is_true(ClientApp.Bootstrap.init({ auto_mount = true }))
    fake:advance_frame(1 / 30)
    local calls_after_first_attempt = create_calls
    local HALF_COOLDOWN_S = 0.5 -- 秒：处于 1s 补挂冷却窗口内
    fake:advance_frame(HALF_COOLDOWN_S)
    assert.are.equal(calls_after_first_attempt, create_calls, "首次补挂失败后冷却期内不得每帧重建节点")
  end)

  it("缺少 FrameUpdate 订阅或 RemoteEvent 回滚时销毁已创建实例", function()
    local run_service = fake.run_service
    local original_frame_update = run_service.FrameUpdate
    run_service.FrameUpdate = { Connect = nil }
    local ok_frame, frame_err = ClientApp.Bootstrap.init({ auto_mount = true })
    assert.is_false(ok_frame)
    assert.is_string(frame_err)
    assert.is_nil(ClientApp.Bootstrap.view())
    run_service.FrameUpdate = original_frame_update
    assert_no_client_subscriptions(fake)

    local original_new = fake.RemoteEvent.New
    local created_remotes = {}
    fake.RemoteEvent.New = function(name)
      local remote = original_new(name)
      remote.Destroy = function(self)
        self.remote_destroyed = true
      end
      created_remotes[#created_remotes + 1] = remote
      return remote
    end
    local event_signal = fake:remote(Protocol.CHANNELS.EVENT).OnClientEvent
    event_signal.Connect = function()
      error("fail_after_remotes_created")
    end
    local ok_init = ClientApp.Bootstrap.init({ auto_mount = true })
    assert.is_false(ok_init)
    assert.is_true(#created_remotes > 0)
    for i = 1, #created_remotes do
      assert.is_true(created_remotes[i].remote_destroyed == true, "回滚必须销毁已创建的 RemoteEvent 实例")
    end
    assert_no_client_subscriptions(fake)
  end)

  it("Bootstrap.init 首发 enter_room 或 FrameUpdate:Connect 失败回滚且重试成功", function()
    local engine
    engine, restore_engine = install_fake_engine(fake)
    local command_remote = fake:remote(Protocol.CHANNELS.COMMAND)
    local original_fire = command_remote.FireServer
    command_remote.FireServer = function()
      error("simulated_initial_enter_fire_failure")
    end
    local ok_enter, err_enter = ClientApp.Bootstrap.init({ auto_mount = true })
    assert.is_false(ok_enter)
    assert.is_string(err_enter)
    assert.is_nil(ClientApp.Bootstrap.view())
    assert_no_client_subscriptions(fake)
    assert.is_true(#engine.nodes > 0)
    for _, node in ipairs(engine.nodes) do
      assert.is_true(node.removed_from_parent, node.Name)
      assert.are.equal(0, node.OnClicked:listener_count(), node.Name)
      assert.are.equal(0, node.OnTouchBegan:listener_count(), node.Name)
      assert.are.equal(0, node.OnTouchMoved:listener_count(), node.Name)
      assert.are.equal(0, node.OnTouchEnded:listener_count(), node.Name)
    end
    command_remote.FireServer = original_fire

    local frame_signal = fake.run_service.FrameUpdate
    local original_connect = frame_signal.Connect
    frame_signal.Connect = function()
      error("simulated_frame_connect_failure")
    end
    local ok_frame, err_frame = ClientApp.Bootstrap.init({ auto_mount = true })
    assert.is_false(ok_frame)
    assert.is_string(err_frame)
    assert_no_client_subscriptions(fake)
    frame_signal.Connect = original_connect

    assert.is_true(ClientApp.Bootstrap.init({ auto_mount = true }))
    assert.is_not_nil(ClientApp.Bootstrap.view())
  end)

  it("下行 RemoteEvent 缺 OnClientEvent 时回滚销毁该实例且重试成功", function()
    local original_new = fake.RemoteEvent.New
    local orphan_remote = { FireAllClients = function() end }
    local destroyed = false
    orphan_remote.Destroy = function()
      destroyed = true
    end
    local used_orphan = false
    fake.RemoteEvent.New = function(name)
      if name == Protocol.CHANNELS.EVENT and not used_orphan then
        used_orphan = true
        return orphan_remote
      end
      return original_new(name)
    end
    local ok, err = ClientApp.Bootstrap.init({ auto_mount = true })
    assert.is_false(ok)
    assert.is_string(err)
    assert.is_true(destroyed, "未通过信号校验的 RemoteEvent 实例同样必须回滚销毁")
    fake.RemoteEvent.New = original_new
    assert.is_true(ClientApp.Bootstrap.init({ auto_mount = true }))
  end)

  it("榜单按钮 OnClicked 缺失时不误判完成并在恢复后补挂可用按钮", function()
    local engine
    engine, restore_engine = install_fake_engine(fake)
    local raw_create = _G.World.CreateUnit
    local inject_missing_click = true
    _G.World.CreateUnit = function(world, unit_type, values)
      local node = raw_create(world, unit_type, values)
      if type(node) == "table" and values and values.Name == "btn_toggle_leaderboard" and inject_missing_click then
        node.OnClicked = nil
      end
      return node
    end

    assert.is_true(ClientApp.Bootstrap.init({ auto_mount = true }))
    assert.is_true(ServerApp.Host.mount())
    fake:add_player(fake.local_player)
    enter_and_select(fake, 3)
    local leader_titles = {}
    for i = 1, #engine.nodes do
      if engine.nodes[i].Name == "btn_toggle_leaderboard" then
        leader_titles[#leader_titles + 1] = engine.nodes[i]
      end
    end
    assert.is_true(#leader_titles >= 1)
    assert.is_true(leader_titles[1].removed_from_parent or leader_titles[1].destroyed, "on_click 失败的半成品按钮节点应被回收")

    inject_missing_click = false
    fake:advance_frame(1.2)
    local active_toggles = {}
    for i = 1, #engine.nodes do
      local node = engine.nodes[i]
      if node.Name == "btn_toggle_leaderboard" and not node.removed_from_parent and not node.destroyed then
        active_toggles[#active_toggles + 1] = node
      end
    end
    assert.are.equal(1, #active_toggles)
    active_toggles[1].OnClicked:Fire(fake.local_player)
    local active_label = nil
    for i = 1, #engine.nodes do
      local node = engine.nodes[i]
      if node.Name == "btn_toggle_leaderboard_text" and not node.removed_from_parent and not node.destroyed then
        active_label = node
      end
    end
    assert.are.equal("关闭榜单", assert(active_label).Text)
  end)

  it("复活榜签连接失败回滚自动榜槽并在补挂后恢复四榜切换", function()
    local engine
    engine, restore_engine = install_fake_engine(fake)
    local raw_create = _G.World.CreateUnit
    local refuse = true
    _G.World.CreateUnit = function(world, unit_type, values)
      local node = raw_create(world, unit_type, values)
      if node ~= nil and values.Name == "leaderboard_tab_revives" and refuse then
        node.OnClicked.Connect = function() error("拒绝连接复活榜签") end
      end
      return node
    end

    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1", auto_mount = true }))
    local failed_mask = assert(find_node(engine, "leaderboard_modal_mask"))
    local failed_tab = assert(find_node(engine, "leaderboard_tab_kills"))
    assert.is_true(failed_mask.removed_from_parent)
    assert.is_true(failed_tab.removed_from_parent)
    assert.are.equal(0, failed_tab.OnClicked:listener_count())
    assert.is_nil(find_live_node(engine, "leaderboard_modal_mask"))

    refuse = false
    fake:advance_frame(1.2)
    local mask = assert(find_live_node(engine, "leaderboard_modal_mask"))
    assert.is_false(mask.Visible)
    push_known_snake_snapshot(fake, 0, 0)
    local toggle = assert(find_live_node(engine, "btn_toggle_leaderboard"))
    toggle.OnClicked:Fire(fake.local_player)
    assert.is_true(mask.Visible)
    local boards = {
      { id = "kills", content = "leaderboard_kills_row_1_value", value = 17 },
      { id = "revives", content = "leaderboard_revives_row_1_value", value = 23 },
      { id = "contribution", content = "leaderboard_platform_contribution_source", text = "平台默认" },
      { id = "coins", content = "leaderboard_platform_coins_source", text = "不自建" },
    }
    local remote = fake:remote(Protocol.CHANNELS.LEADERBOARD).OnClientEvent
    for seq, board in ipairs(boards) do
      if board.value ~= nil then
        remote:Fire(assert(Protocol.encode(Protocol.new_message(Protocol.MESSAGE_TYPES.LEADERBOARD, seq, {
          board = board.id, data_version = 1, entries = { { rank = 1, account_id = "acc-1", value = board.value } },
        }))))
      end
    end
    -- 人屠榜先作为默认态，最后再从投币榜点击返回。
    for index = 1, #boards do
      local selected = boards[index % #boards + 1]
      assert(find_live_node(engine, "leaderboard_tab_" .. selected.id)).OnClicked:Fire(fake.local_player)
      for _, board in ipairs(boards) do
        local active = board.id == selected.id
        local tab = assert(find_live_node(engine, "leaderboard_tab_" .. board.id))
        local content = assert(find_live_node(engine, board.content))
        local tint = active and UiTokens.COLOR.CARD_SELECTED or UiTokens.COLOR.CARD_WHITE
        assert.are.same({ r = tint[1], g = tint[2], b = tint[3], a = tint[4] or 255 }, tab.Color)
        assert.are.equal(active, content.Visible, board.id)
        if active and board.value ~= nil then
          assert.are.equal(tostring(board.value), content.Text)
        elseif active then
          assert.is_not_nil(content.Text:find(board.text, 1, true))
        end
      end
    end
  end)

  it("自动榜槽冷启动失败时手动榜单默认隐藏且补挂后仍由调用方控制", function()
    local engine
    engine, restore_engine = install_fake_engine(fake)
    local raw_create = _G.World.CreateUnit
    local failed_masks = 0
    _G.World.CreateUnit = function(world, unit_type, values)
      if values.Name == "leaderboard_modal_mask" and failed_masks == 0 then
        failed_masks = failed_masks + 1
        error("拒绝首次自动榜单遮罩")
      end
      return raw_create(world, unit_type, values)
    end

    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1", auto_mount = true }))
    assert.are.equal(1, failed_masks)
    assert.is_nil(find_live_node(engine, "leaderboard_modal_mask"))
    local color_mask = assert(find_live_node(engine, "color_modal_mask"))
    assert.is_true(color_mask.Visible)
    local manual = assert(ClientApp.Bootstrap.create_leaderboard_panel())
    local manual_mask = assert(find_live_node(engine, "leaderboard_modal_mask"))
    assert.is_false(manual_mask.Visible)
    assert.is_true(color_mask.Visible)

    local node_count = #engine.nodes
    fake:advance_frame(1.2)
    local auto_mask
    for index = node_count + 1, #engine.nodes do
      local node = engine.nodes[index]
      if node.Name == "leaderboard_modal_mask" then auto_mask = node end
    end
    auto_mask = assert(auto_mask)
    assert.is_true(color_mask.Visible)
    assert.is_false(auto_mask.Visible)
    assert.is_false(manual_mask.Visible)
    push_known_snake_snapshot(fake, 0, 0)
    local toggle = assert(find_live_node(engine, "btn_toggle_leaderboard"))
    toggle.OnClicked:Fire(fake.local_player)
    assert.is_true(auto_mask.Visible)
    assert.is_false(color_mask.Visible)
    assert.is_false(manual_mask.Visible)
    toggle.OnClicked:Fire(fake.local_player)
    manual:set_visible(true)
    assert.is_true(manual_mask.Visible)
    push_known_snake_snapshot(fake, 0, 0, false, 2)
    assert.is_true(manual_mask.Visible)
    manual:set_visible(false)
    assert.is_false(manual_mask.Visible)
    assert.is_false(auto_mask.Visible)
  end)

  it("FrameUpdate 收到 nil/NaN/inf delta_seconds 不抛错且不破坏入场重试计时", function()
    assert.is_true(ClientApp.Bootstrap.init({ auto_mount = true }))
    local command_remote = fake:remote(Protocol.CHANNELS.COMMAND)
    local sent_count = 0
    local original_fire = command_remote.FireServer
    command_remote.FireServer = function(remote, payload)
      sent_count = sent_count + 1
      return original_fire(remote, payload)
    end
    local baseline = sent_count

    fake:advance_frame(nil)
    fake:advance_frame(0 / 0)
    fake:advance_frame(math.huge)
    fake:advance_frame(-math.huge)
    assert.are.equal(baseline, sent_count, "非法 delta_seconds 不得推进入场重试计时")

    local RETRY_INTERVAL_CROSS_S = 0.7 -- 秒：略大于客户端 0.6s 入场重试间隔
    fake:advance_frame(RETRY_INTERVAL_CROSS_S)
    assert.is_true(sent_count > baseline, "异常帧之后正常帧仍应继续触发入场重试")
  end)

  it("FireServer 抛错时 Bootstrap.send 与 enter_room 返回失败而不向上抛错", function()
    assert.is_true(ClientApp.Bootstrap.init({ local_account_id = "acc-1" }))
    local command_remote = fake:remote(Protocol.CHANNELS.COMMAND)
    command_remote.FireServer = function()
      error("simulated_network_down")
    end
    local input = assert(ClientApp.Bootstrap.input())
    local ok, err = input:enter_room()
    assert.is_false(ok)
    assert.is_string(err)
    local send_ok = ClientApp.Bootstrap.send(Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 9, {
      request_id = "send-after-net-down",
    }))
    assert.is_false(send_ok)
  end)

  it("冷启动 LocalPlayer/PlayerGui/EuiManager 延迟就绪后自动补解析账号并补挂全部 UI 与摇杆", function()
    local engine
    engine, restore_engine = install_fake_engine(fake)
    local local_player = fake.local_player
    local player_gui = local_player.PlayerGui
    local eui_manager = player_gui.EuiManager
    fake.players_service.LocalPlayer = nil
    local_player.PlayerGui = nil

    assert.is_true(ServerApp.Host.mount())
    assert.is_true(ClientApp.Bootstrap.init({ auto_mount = true }))
    assert.is_not_nil(ClientApp.Bootstrap.view())
    assert.is_nil(find_node(engine, "color_title"))
    assert.are.equal(0, #engine.joysticks)

    fake:advance_frame(1 / 60)
    push_known_snake_snapshot(fake, 12, -8, true)
    fake:advance_frame(1 / 60)
    local view = assert(ClientApp.Bootstrap.view())
    assert.is_nil(view.local_entity_id, "LocalPlayer 未就绪时本地账号未知")

    -- 第一阶段：仅 LocalPlayer 就绪，PlayerGui 未就绪，既有快照样本也应立即重新归属且不应提前建面板。
    fake.players_service.LocalPlayer = local_player
    fake:advance_frame(1 / 60)
    assert.is_nil(find_node(engine, "color_title"))
    assert.are.equal(7, view.local_entity_id, "LocalPlayer 就绪后既有快照样本应立即补算 local_entity_id")
    push_known_snake_snapshot(fake, 12, -8, true, 2)
    fake:advance_frame(1 / 60)
    assert.are.equal(7, view.local_entity_id, "后续快照同样应沿用补解析的 local_account_id")

    -- 第二阶段：PlayerGui 就绪但 EuiManager 尚未挂载，继续等待。
    local_player.PlayerGui = { EuiManager = nil }
    fake:advance_frame(1 / 60)
    assert.is_nil(find_node(engine, "color_title"))

    -- 第三阶段：EuiManager 就绪后一帧内幂等补挂全部 UI 与摇杆。
    local_player.PlayerGui.EuiManager = eui_manager
    fake:advance_frame(1 / 60)
    assert.is_not_nil(find_node(engine, "color_title"))
    assert.is_not_nil(find_node(engine, "stat_score_caption"))
    assert.is_not_nil(find_node(engine, "revive_countdown_caption"))
    assert.is_not_nil(find_node(engine, "leaderboard_title"))
    assert.is_not_nil(find_node(engine, "btn_cast_skill"))
    assert.is_not_nil(find_node(engine, "btn_toggle_leaderboard"))
    assert.are.equal(1, #engine.joysticks)
    assert.is_true(engine.joysticks[1].Size.x > 0)

    local node_count_after_mount = #engine.nodes
    for _ = 1, 60 do
      fake:advance_frame(1 / 60)
    end
    assert.are.equal(node_count_after_mount, #engine.nodes, "补挂完成后持续帧推进不得重复创建 UI 节点")
    assert.are.equal(1, #engine.joysticks)
    assert.is_not_nil(player_gui)
  end)

end)
