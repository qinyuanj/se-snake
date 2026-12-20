-- 满员性能、快照定标与热路径零新增分配契约。
local Kernel = require("common.kernel.api")
local Protocol = require("common.protocol.api").Protocol
local ClientApp = require("client.app.api")
local FakeHost = require("tests.support.fake_host")
local FullRoom = require("tests.support.full_room")
local ServerApp = require("server.app.api")

local Config = Kernel.Config
local FIXED_STEP_S = 1 / Config.TICK_RATE
local KB = 1024

local function heap_kb()
  return collectgarbage("count")
end

local function select_color_message(seq, request_id, color_index)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, seq, {
    request_id = request_id,
    color_index = color_index,
  })
end

local function enter_room_message(seq, request_id)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, seq, {
    request_id = request_id,
  })
end

describe("满员性能与热路径契约", function()
  it("协议公开可调的快照节拍、裁剪半径与坐标精度定标配置，协议版本为 2", function()
    assert.are.equal(2, Protocol.VERSION)
    assert.are.equal(10, Protocol.SNAPSHOT.BROADCAST_HZ)
    assert.are.equal(3, Protocol.SNAPSHOT.INTERVAL_TICKS)
    assert.is_true(Protocol.SNAPSHOT.CLIP_ENABLED)
    assert.are.equal(50, Protocol.SNAPSHOT.CLIP_RADIUS_M)
    assert.are.equal(3, Protocol.SNAPSHOT.POSITION_DECIMALS)
  end)

  it("30 Hz 主循环在 100 蛇 + 400 拾取物 + 60 放置物下稳态零新增堆分配", function()
    local room = FullRoom.new()
    for _ = 1, 30 do
      room:step()
    end
    collectgarbage("collect")
    collectgarbage("collect")
    collectgarbage("stop")
    local before_kb = heap_kb()
    local steps = 60
    for _ = 1, steps do
      room:step()
    end
    local delta_kb = heap_kb() - before_kb
    collectgarbage("restart")
    assert.is_true(
      delta_kb <= 0.5,
      "主循环稳态堆增长应接近 0 KB，实际 " .. tostring(delta_kb) .. " KB"
    )
  end)

  it("NPC 决策热路径在满员拾取物与放置物场景稳态零新增堆分配", function()
    local room = FullRoom.new({ npc_count = 20 })
    for _ = 1, 30 do
      room:step_npc_ai()
    end
    collectgarbage("collect")
    collectgarbage("collect")
    collectgarbage("stop")
    local before_kb = heap_kb()
    for _ = 1, 60 do
      room:step_npc_ai()
    end
    local delta_kb = heap_kb() - before_kb
    collectgarbage("restart")
    assert.is_true(
      delta_kb <= 0.5,
      "NPC 决策稳态堆增长应接近 0 KB，实际 " .. tostring(delta_kb) .. " KB"
    )
  end)

  it("流式快照编码复用缓冲，稳态堆分配不超过最终线格式字符串体积", function()
    local room = FullRoom.new()
    local encoder = Protocol.SnapshotEncoder.new()
    local local_account_id = room.account_ids[1]
    assert.is_string(room:write_snapshot(1, local_account_id, encoder))
    collectgarbage("collect")
    collectgarbage("collect")
    collectgarbage("stop")
    local before_kb = heap_kb()
    local total_bytes = 0
    local iterations = 20
    for i = 1, iterations do
      local wire = room:write_snapshot(10 + i, local_account_id, encoder)
      assert.is_string(wire)
      total_bytes = total_bytes + #wire
    end
    local growth_kb = heap_kb() - before_kb
    collectgarbage("restart")
    local wire_kb = total_bytes / KB
    local budget_kb = wire_kb * 1.25 + 8
    assert.is_true(
      growth_kb <= budget_kb,
      "快照编码堆增长应主要来自最终字符串，实际 " .. tostring(growth_kb)
        .. " KB，预算 " .. tostring(budget_kb) .. " KB"
    )
  end)

  it("客户端帧路径插值与实体描述同步稳态零新增堆分配", function()
    local room = FullRoom.new()
    local encoder = Protocol.SnapshotEncoder.new()
    local local_account_id = room.account_ids[1]
    local wire = room:write_snapshot(1, local_account_id, encoder)
    local message = assert(Protocol.decode(wire))
    local projection = ClientApp.Projection.new({ local_account_id = local_account_id })
    assert.is_true(projection:receive_message(message))
    local entity_model = ClientApp.VisualFeedback.EntityModel.new()
    for _ = 1, 8 do
      projection:advance(1 / 60)
      entity_model:sync(projection:view())
    end
    collectgarbage("collect")
    collectgarbage("collect")
    collectgarbage("stop")
    local before_kb = heap_kb()
    for _ = 1, 120 do
      projection:advance(1 / 60)
      entity_model:sync(projection:view())
    end
    local delta_kb = heap_kb() - before_kb
    collectgarbage("restart")
    assert.is_true(
      delta_kb <= 0.5,
      "客户端帧路径稳态堆增长应接近 0 KB，实际 " .. tostring(delta_kb) .. " KB"
    )
  end)
end)

describe("宿主快照广播定标行为", function()
  local fake

  before_each(function()
    fake = FakeHost.new()
    fake:install()
  end)

  after_each(function()
    ServerApp.Host.dispose()
    ClientApp.Bootstrap.dispose()
    fake:uninstall()
  end)

  it("宿主按协议配置的 10 Hz 节拍广播快照，而不是每 tick 发送", function()
    local snapshots = {}
    fake:remote(Protocol.CHANNELS.SNAPSHOT).OnClientEvent:Connect(function(wire)
      snapshots[#snapshots + 1] = assert(Protocol.decode(wire))
    end)
    assert.is_true(ServerApp.Host.mount())
    fake:advance_time(FIXED_STEP_S)
    assert.are.equal(0, #snapshots)
    fake:advance_time(FIXED_STEP_S)
    assert.are.equal(0, #snapshots)
    fake:advance_time(FIXED_STEP_S)
    assert.are.equal(1, #snapshots)
    assert.are.equal(Protocol.SNAPSHOT.INTERVAL_TICKS, snapshots[1].tick)
    fake:advance_time(FIXED_STEP_S * Protocol.SNAPSHOT.INTERVAL_TICKS)
    assert.are.equal(2, #snapshots)
    assert.are.equal(Protocol.SNAPSHOT.INTERVAL_TICKS * 2, snapshots[2].tick)
  end)

  it("客户端快照按本地蛇头裁剪实体并保留本地玩家", function()
    local snapshots = {}
    fake:remote(Protocol.CHANNELS.SNAPSHOT).OnClientEvent:Connect(function(wire)
      snapshots[#snapshots + 1] = assert(Protocol.decode(wire))
    end)
    assert.is_true(ServerApp.Host.mount())
    fake:remote(Protocol.CHANNELS.COMMAND):FireServer(assert(Protocol.encode(
      enter_room_message(1, "clip-enter")
    )))
    fake:remote(Protocol.CHANNELS.COMMAND):FireServer(assert(Protocol.encode(
      select_color_message(2, "clip-color", 3)
    )))
    for _ = 1, Protocol.SNAPSHOT.INTERVAL_TICKS * 4 do
      fake:advance_time(FIXED_STEP_S)
    end
    local snapshot = snapshots[#snapshots]
    assert.is_not_nil(snapshot)
    local local_snake = nil
    for i = 1, #snapshot.snakes do
      if snapshot.snakes[i].account_id == "acc-1" then
        local_snake = snapshot.snakes[i]
        break
      end
    end
    assert.is_not_nil(local_snake)
    local radius_m = Protocol.SNAPSHOT.CLIP_RADIUS_M + 0.01
    local radius_sq = radius_m * radius_m
    for i = 1, #snapshot.snakes do
      local snake = snapshot.snakes[i]
      if snake.account_id ~= "acc-1" then
        local dx_m = snake.x_m - local_snake.x_m
        local dy_m = snake.y_m - local_snake.y_m
        local in_range = dx_m * dx_m + dy_m * dy_m <= radius_sq
        for j = 1, #snake.segments do
          local sx_m = snake.segments[j].x_m - local_snake.x_m
          local sy_m = snake.segments[j].y_m - local_snake.y_m
          if sx_m * sx_m + sy_m * sy_m <= radius_sq then
            in_range = true
            break
          end
        end
        assert.is_true(in_range, "裁剪后的非本地蛇必须位于裁剪半径内")
      end
    end
    for i = 1, #snapshot.pickups do
      local pickup = snapshot.pickups[i]
      local dx_m = pickup.x_m - local_snake.x_m
      local dy_m = pickup.y_m - local_snake.y_m
      assert.is_true(dx_m * dx_m + dy_m * dy_m <= radius_sq, "裁剪后的拾取物必须位于裁剪半径内")
    end
  end)
end)
