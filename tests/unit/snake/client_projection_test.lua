local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local ClientApp = require("client.gate.api")

local TICK_S = 1 / Kernel.Config.TICK_RATE

local function make_snake(opts)
  opts = opts or {}
  return {
    entity_id = opts.entity_id or 7,
    kind = opts.kind or "player",
    account_id = opts.account_id or "acc-1",
    color_index = opts.color_index or 3,
    x_m = opts.x_m or 0,
    y_m = opts.y_m or 0,
    heading_rad = opts.heading_rad or 0,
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
    leaving = opts.leaving == true,
  }
end

local function make_pickup(opts)
  return {
    entity_id = opts.entity_id,
    pickup_kind = opts.pickup_kind or "Food1",
    x_m = opts.x_m or 0,
    y_m = opts.y_m or 0,
    pool = opts.pool or "natural",
  }
end

local function make_snapshot(seq, tick, snakes, pickups, extra)
  local fields = {
    tick = tick,
    snakes = snakes or {},
    pickups = pickups or {},
    placed = {},
    projectiles = {},
    effects = {},
    revive_waiting = {},
  }
  if extra ~= nil then
    for key, value in pairs(extra) do
      fields[key] = value
    end
  end
  return Protocol.new_message(Protocol.MESSAGE_TYPES.SNAPSHOT, seq, fields)
end

describe("client.gate Projection 快照消费", function()
  it("接收权威快照后给出只读的蛇头、蛇身节与拾取物，且不回写权威消息", function()
    assert.is_not_nil(ClientApp.Projection, "client.gate.api 应公开 Projection 门面")
    assert.is_not_nil(ClientApp.Interpolation, "client.gate.api 应公开 Interpolation 模块")
    local projection = ClientApp.Projection.new({ local_account_id = "acc-1" })
    local message = make_snapshot(1, 10, {
      make_snake({
        entity_id = 7,
        x_m = 12.5,
        y_m = -3,
        heading_rad = 0.5,
        score = 20,
        segments = {
          { x_m = 11.5, y_m = -3 },
          { x_m = 10.5, y_m = -3 },
        },
      }),
    }, {
      make_pickup({ entity_id = 101, pickup_kind = "Food1", x_m = 4, y_m = 5 }),
      make_pickup({ entity_id = 102, pickup_kind = "Food3", x_m = -6, y_m = 7 }),
    })

    assert.is_true(projection:receive_message(message))
    local view = projection:view()
    assert.are.equal(10, view.latest_tick)
    assert.are.equal(10, view.render_tick)
    assert.are.equal(7, view.local_entity_id)
    assert.are.equal(1, #view.snakes)
    assert.are.equal(12.5, view.snakes[1].x_m)
    assert.are.equal(-3, view.snakes[1].y_m)
    assert.are.equal(0.5, view.snakes[1].heading_rad)
    assert.are.equal(20, view.snakes[1].score)
    assert.are.equal(2, #view.snakes[1].segments)
    assert.are.equal(11.5, view.snakes[1].segments[1].x_m)
    assert.are.equal(10.5, view.snakes[1].segments[2].x_m)
    assert.are.equal(2, #view.pickups)
    assert.are.equal(101, view.pickups[1].entity_id)
    assert.are.equal("Food1", view.pickups[1].pickup_kind)
    assert.are.equal(4, view.pickups[1].x_m)
    assert.are.equal(102, view.pickups[2].entity_id)
    assert.are.equal(-6, view.pickups[2].x_m)

    message.snakes[1].x_m = 999
    message.snakes[1].segments[1].x_m = 999
    message.pickups[1].x_m = -999
    assert.are.equal(12.5, view.snakes[1].x_m)
    assert.are.equal(11.5, view.snakes[1].segments[1].x_m)
    assert.are.equal(4, view.pickups[1].x_m)

    assert.has_error(function()
      view.snakes[1].x_m = 1
    end)
    assert.has_error(function()
      view.snakes[1].segments[1].x_m = 1
    end)
    assert.has_error(function()
      view.pickups[1].x_m = 1
    end)
  end)

  it("非法、版本不匹配、通道错配与过期消息被安全忽略且不破坏当前投影", function()
    local projection = ClientApp.Projection.new()
    local first = make_snapshot(1, 10, {
      make_snake({ entity_id = 7, x_m = 12.5, y_m = -3 }),
    })
    assert.is_true(projection:receive_message(first))

    local ok, err = projection:receive_wire("not-json")
    assert.is_false(ok)
    assert.are.equal(Protocol.ERRORS.MALFORMED_WIRE, err)

    local valid_wire = assert(Protocol.encode(make_snapshot(2, 11, {
      make_snake({ entity_id = 7, x_m = 13.5, y_m = -3 }),
    })))
    ok, err = projection:receive_wire(valid_wire:gsub('"version":2', '"version":3', 1))
    assert.is_false(ok)
    assert.are.equal(Protocol.ERRORS.VERSION_MISMATCH, err)

    local wrong_version = make_snapshot(2, 11, {})
    wrong_version.version = Protocol.VERSION + 1
    ok, err = projection:receive_message(wrong_version)
    assert.is_false(ok)
    assert.are.equal(Protocol.ERRORS.VERSION_MISMATCH, err)

    local command = Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 2, {
      request_id = "req-1",
    })
    ok, err = projection:receive_message(command)
    assert.is_false(ok)
    assert.are.equal(Protocol.ERRORS.CHANNEL_MISMATCH, err)

    local wrong_type = make_snapshot(2, 11, {})
    wrong_type.type = Protocol.MESSAGE_TYPES.EVENT
    ok, err = projection:receive_message(wrong_type)
    assert.is_false(ok)
    assert.is_not_nil(err)

    ok, err = projection:receive_message(make_snapshot(2, 10, {
      make_snake({ entity_id = 7, x_m = 50, y_m = 50 }),
    }))
    assert.is_false(ok)
    assert.are.equal(ClientApp.Projection.ERRORS.STALE_SNAPSHOT, err)

    ok, err = projection:receive_message(make_snapshot(1, 11, {
      make_snake({ entity_id = 7, x_m = 50, y_m = 50 }),
    }))
    assert.is_false(ok)
    assert.are.equal(ClientApp.Projection.ERRORS.STALE_SNAPSHOT, err)

    ok, err = projection:receive_message(make_snapshot(2, 11, {
      make_snake({ entity_id = 7, x_m = 0 / 0, y_m = 0 }),
    }))
    assert.is_false(ok)
    assert.is_not_nil(err)
    assert.are.equal(10, projection:view().latest_tick)

    local malformed = make_snapshot(2, 11, {})
    malformed.snakes = "bad"
    ok, err = projection:receive_message(malformed)
    assert.is_false(ok)
    assert.is_not_nil(err)

    local bad_pickup = make_snapshot(2, 11, {
      make_snake({ entity_id = 7 }),
    }, {
      make_pickup({ entity_id = 101, pickup_kind = "NotAPickup" }),
    })
    ok, err = projection:receive_message(bad_pickup)
    assert.is_false(ok)
    assert.is_not_nil(err)

    local bad_kind = make_snapshot(2, 11, {
      make_snake({ entity_id = 7, kind = "dragon" }),
    })
    ok, err = projection:receive_message(bad_kind)
    assert.is_false(ok)
    assert.is_not_nil(err)

    local bad_player = make_snapshot(2, 11, {
      make_snake({ entity_id = 7 }),
    }, nil, {
      local_player = {
        entity_id = 7,
        account_id = "acc-1",
        gold_beans = { 100 },
        paradise_coins = 0,
        lifetime_revive_count = 0,
        session_revive_count = 0,
        upgrades = { SNAKE_BODY = 0, SPEED = 0, SIZE = 0, MAGNET = 0, REVIVE_TIME_CARD = 0 },
      },
    })
    ok, err = projection:receive_message(bad_player)
    assert.is_false(ok)
    assert.is_not_nil(err)

    local view = projection:view()
    assert.are.equal(10, view.latest_tick)
    assert.are.equal(12.5, view.snakes[1].x_m)

    assert.is_true(projection:receive_wire(valid_wire))
    assert.are.equal(11, projection:view().latest_tick)
  end)

  it("解码后的合法快照线格式可经 receive_wire 消费", function()
    local projection = ClientApp.Projection.new()
    local wire = assert(Protocol.encode(make_snapshot(5, 42, {
      make_snake({ entity_id = 9, account_id = "acc-2", x_m = 1.25, y_m = 2.5 }),
    }, {
      make_pickup({ entity_id = 201, pickup_kind = "Food5", x_m = -1, y_m = -2 }),
    })))
    assert.is_true(projection:receive_wire(wire))
    local view = projection:view()
    assert.are.equal(42, view.latest_tick)
    assert.are.equal(1.25, view.snakes[1].x_m)
    assert.are.equal(-1, view.pickups[1].x_m)
  end)

  it("相邻快照间按渲染 tick 线性插值蛇头、蛇身节与拾取物，且端点钳制", function()
    local projection = ClientApp.Projection.new({ local_account_id = "acc-1" })
    assert.is_true(projection:receive_message(make_snapshot(1, 10, {
      make_snake({
        entity_id = 7,
        x_m = 0,
        y_m = 0,
        heading_rad = 0,
        segments = {
          { x_m = -1, y_m = 0 },
          { x_m = -2, y_m = 0 },
        },
      }),
    }, {
      make_pickup({ entity_id = 100, pickup_kind = "Food1", x_m = 4, y_m = 0 }),
      make_pickup({ entity_id = 101, pickup_kind = "Food1", x_m = 9, y_m = 9 }),
    })))
    assert.is_true(projection:receive_message(make_snapshot(2, 12, {
      make_snake({
        entity_id = 7,
        x_m = 2,
        y_m = 4,
        heading_rad = math.pi / 2,
        segments = {
          { x_m = 0, y_m = 0 },
          { x_m = 1, y_m = 1 },
          { x_m = 2, y_m = 2 },
        },
      }),
    }, {
      make_pickup({ entity_id = 100, pickup_kind = "Food1", x_m = 8, y_m = 0 }),
      make_pickup({ entity_id = 102, pickup_kind = "Food5", x_m = -2, y_m = 6 }),
    })))

    local view = projection:view()
    assert.are.equal(10, view.render_tick)
    assert.are.equal(0, view.alpha)
    assert.are.equal(0, view.snakes[1].x_m)
    assert.are.equal(0, view.snakes[1].y_m)
    assert.are.equal(3, #view.snakes[1].segments)
    assert.are.equal(-1, view.snakes[1].segments[1].x_m)
    assert.are.equal(2, view.snakes[1].segments[3].x_m)
    assert.are.equal(2, #view.pickups)
    assert.are.equal(100, view.pickups[1].entity_id)
    assert.are.equal(4, view.pickups[1].x_m)
    assert.are.equal(102, view.pickups[2].entity_id)
    assert.are.equal(-2, view.pickups[2].x_m)

    projection:advance(TICK_S)
    view = projection:view()
    assert.are.equal(11, view.render_tick)
    assert.are.equal(0.5, view.alpha)
    assert.are.equal(1, view.snakes[1].x_m)
    assert.are.equal(2, view.snakes[1].y_m)
    assert.is_near(math.pi / 4, view.snakes[1].heading_rad, 1e-9)
    assert.are.equal(3, #view.snakes[1].segments)
    assert.are.equal(-0.5, view.snakes[1].segments[1].x_m)
    assert.are.equal(-0.5, view.snakes[1].segments[2].x_m)
    assert.are.equal(0.5, view.snakes[1].segments[2].y_m)
    assert.are.equal(2, view.snakes[1].segments[3].x_m)
    assert.are.equal(2, view.snakes[1].segments[3].y_m)
    assert.are.equal(6, view.pickups[1].x_m)
    assert.are.equal(-2, view.pickups[2].x_m)

    projection:advance(TICK_S)
    view = projection:view()
    assert.are.equal(12, view.render_tick)
    assert.are.equal(1, view.alpha)
    assert.are.equal(2, view.snakes[1].x_m)
    assert.are.equal(4, view.snakes[1].y_m)
    assert.is_near(math.pi / 2, view.snakes[1].heading_rad, 1e-9)
    assert.are.equal(8, view.pickups[1].x_m)

    projection:advance(10 * TICK_S)
    assert.are.equal(12, projection:view().render_tick)
    assert.are.equal(2, projection:view().snakes[1].x_m)
  end)

  it("朝向插值走最短角弧而非绕远路", function()
    local projection = ClientApp.Projection.new()
    local degree = math.pi / 180
    assert.is_true(projection:receive_message(make_snapshot(1, 1, {
      make_snake({ entity_id = 1, kind = "npc", account_id = "npc-1", heading_rad = 170 * degree }),
    })))
    assert.is_true(projection:receive_message(make_snapshot(2, 3, {
      make_snake({ entity_id = 1, kind = "npc", account_id = "npc-1", heading_rad = -170 * degree }),
    })))
    projection:advance(TICK_S)
    local heading = projection:view().snakes[1].heading_rad
    local diff = (heading - math.pi + math.pi) % (2 * math.pi) - math.pi
    assert.is_near(0, math.abs(diff), 1e-9)
  end)

  it("连续采样复用同一只读投影视图与实体缓冲", function()
    local projection = ClientApp.Projection.new({ local_account_id = "acc-1" })
    assert.is_true(projection:receive_message(make_snapshot(1, 1, {
      make_snake({ entity_id = 7, x_m = 0, y_m = 0, segments = { { x_m = -1, y_m = 0 } } }),
    }, {
      make_pickup({ entity_id = 100, x_m = 5, y_m = 0 }),
    })))
    assert.is_true(projection:receive_message(make_snapshot(2, 3, {
      make_snake({ entity_id = 7, x_m = 1, y_m = 0, segments = { { x_m = 0, y_m = 0 } } }),
    }, {
      make_pickup({ entity_id = 100, x_m = 6, y_m = 0 }),
    })))
    local view = projection:view()
    local snake = view.snakes[1]
    local segment = snake.segments[1]
    local pickup = view.pickups[1]

    projection:advance(TICK_S)
    local next_view = projection:view()
    assert.are.equal(view, next_view)
    assert.are.equal(snake, next_view.snakes[1])
    assert.are.equal(segment, next_view.snakes[1].segments[1])
    assert.are.equal(pickup, next_view.pickups[1])
    assert.are.equal(0.5, next_view.snakes[1].x_m)
  end)

  it("相机以约 55° 俯视跟随本地蛇头的插值位置", function()
    assert.is_not_nil(ClientApp.Camera, "client.gate.api 应公开 Camera 模块")
    local projection = ClientApp.Projection.new({ local_account_id = "acc-1" })
    assert.is_true(projection:receive_message(make_snapshot(1, 10, {
      make_snake({ entity_id = 8, account_id = "acc-2", x_m = 50, y_m = 50 }),
      make_snake({ entity_id = 7, account_id = "acc-1", x_m = 1, y_m = 2 }),
    })))
    assert.is_true(projection:receive_message(make_snapshot(2, 12, {
      make_snake({ entity_id = 8, account_id = "acc-2", x_m = 60, y_m = 60 }),
      make_snake({ entity_id = 7, account_id = "acc-1", x_m = 3, y_m = 6 }),
    })))

    local camera = projection:view().camera
    assert.are.equal(Kernel.Config.CAMERA.PITCH_DEG, camera.pitch_deg)
    assert.are.equal(55, camera.pitch_deg)
    assert.is_true(camera.has_target)
    assert.are.equal(7, camera.entity_id)
    assert.are.equal(1, camera.x_m)
    assert.are.equal(2, camera.y_m)

    projection:advance(TICK_S)
    camera = projection:view().camera
    assert.are.equal(2, camera.x_m)
    assert.are.equal(4, camera.y_m)

    assert.has_error(function()
      camera.pitch_deg = 10
    end)
  end)

  it("相机视距基准覆盖 20 m 投掷落点并随体型平滑拉远", function()
    local Camera = ClientApp.Camera
    local horizontal_reach_m = Camera.BASE_DISTANCE_M * math.cos(Camera.PITCH_DEG * math.pi / 180)
    assert.is_true(horizontal_reach_m >= Kernel.Config.SKILLS.InkBomb.CAST_DISTANCE_M)
    assert.is_true(Camera.target_distance_m(1.1) > Camera.target_distance_m(1.0))
    assert.is_true(Camera.target_distance_m(2.1) > Camera.target_distance_m(1.1))

    local projection = ClientApp.Projection.new({ local_account_id = "acc-1" })
    assert.is_true(projection:receive_message(make_snapshot(1, 10, {
      make_snake({ entity_id = 7, x_m = 0, y_m = 0 }),
    })))
    local initial = projection:view().camera
    local base_distance = Camera.target_distance_m(1.0)
    assert.is_near(base_distance, initial.distance_m, 1e-9)
    assert.is_near(base_distance, initial.target_distance_m, 1e-9)

    assert.is_true(projection:receive_message(make_snapshot(2, 12, {
      make_snake({
        entity_id = 7,
        x_m = 2,
        y_m = 0,
        attributes = { speed_tier = 0, size_tier = 1, magnet_tier = 0 },
      }),
    })))
    local grown = projection:view().camera
    local grown_target = Camera.target_distance_m(1.1)
    assert.is_near(grown_target, grown.target_distance_m, 1e-9)
    assert.is_near(base_distance, grown.distance_m, 1e-9)

    projection:advance(TICK_S)
    local smoothing = projection:view().camera
    assert.is_true(smoothing.distance_m > base_distance)
    assert.is_true(smoothing.distance_m < grown_target)

    projection:advance(2)
    local settled = projection:view().camera
    assert.is_true(math.abs(settled.distance_m - grown_target) < 1e-3)

    assert.is_true(projection:receive_message(make_snapshot(3, 14, {
      make_snake({
        entity_id = 7,
        x_m = 2,
        y_m = 0,
        attributes = { speed_tier = 0, size_tier = 1, magnet_tier = 0 },
        buffs = {
          speed_boots_ticks = 0,
          giantize_ticks = 90,
          vacuum_ticks = 0,
          golden_bell_ticks = 0,
          protection_ticks = 0,
          mud_slowed = false,
        },
      }),
    })))
    local giant = projection:view().camera
    assert.is_near(Camera.target_distance_m(2.1), giant.target_distance_m, 1e-9)
    assert.is_true(giant.target_distance_m > grown_target)
  end)

  it("本地蛇缺席时相机保留最后位置并标记无目标", function()
    local projection = ClientApp.Projection.new({ local_account_id = "acc-1" })
    assert.is_true(projection:receive_message(make_snapshot(1, 10, {
      make_snake({ entity_id = 7, account_id = "acc-1", x_m = 4, y_m = 5 }),
    })))
    assert.are.equal(4, projection:view().camera.x_m)
    assert.is_true(projection:receive_message(make_snapshot(2, 11, {
      make_snake({ entity_id = 8, account_id = "acc-2", x_m = 40, y_m = 40 }),
    })))
    local camera = projection:view().camera
    assert.is_false(camera.has_target)
    assert.is_nil(camera.entity_id)
    assert.are.equal(4, camera.x_m)
    assert.are.equal(5, camera.y_m)
    projection:advance(TICK_S)
    assert.are.equal(4, projection:view().camera.x_m)
  end)

  it("快照携带 local_player 时优先按其实体 ID 识别并跟随本地蛇", function()
    local projection = ClientApp.Projection.new()
    assert.is_true(projection:receive_message(make_snapshot(1, 5, {
      make_snake({ entity_id = 7, account_id = "acc-1", x_m = 1, y_m = 1 }),
      make_snake({ entity_id = 8, account_id = "acc-2", x_m = 10, y_m = 20 }),
    }, {}, {
      local_player = {
        entity_id = 8,
        account_id = "acc-2",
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
    })))
    assert.are.equal(8, projection:view().local_entity_id)
    assert.are.equal(8, projection:view().camera.entity_id)
    assert.are.equal(10, projection:view().camera.x_m)
    assert.are.equal(20, projection:view().camera.y_m)
  end)

  it("原样投影权威得分、复活与商城状态，不在本地结算结果", function()
    local projection = ClientApp.Projection.new({ local_account_id = "acc-1" })
    assert.is_true(projection:receive_message(make_snapshot(1, 10, {
      make_snake({
        entity_id = 7,
        account_id = "acc-1",
        score = 3,
        segments = {
          { x_m = -1, y_m = 0 },
          { x_m = -2, y_m = 0 },
          { x_m = -3, y_m = 0 },
          { x_m = -4, y_m = 0 },
        },
      }),
    }, {}, {
      local_player = {
        entity_id = 7,
        account_id = "acc-1",
        gold_beans = 100,
        paradise_coins = 50,
        lifetime_revive_count = 2,
        session_revive_count = 1,
        upgrades = {
          SNAKE_BODY = 1,
          SPEED = 2,
          SIZE = 3,
          MAGNET = 4,
          REVIVE_TIME_CARD = 5,
        },
        revive = {
          remaining_ticks = 120,
          total_ticks = 240,
          available_modes = { "free", "paradise_coin", "keep_revive" },
        },
      },
      revive_waiting = {
        {
          entity_id = 9,
          account_id = "acc-2",
          remaining_ticks = 90,
          total_ticks = 180,
          session_revive_count = 0,
          death_x_m = 1,
          death_y_m = 2,
        },
      },
    })))

    local view = projection:view()
    assert.are.equal(3, view.snakes[1].score)
    assert.are.equal(4, #view.snakes[1].segments)
    assert.are.equal(7, view.local_player.entity_id)
    assert.are.equal(100, view.local_player.gold_beans)
    assert.are.equal(50, view.local_player.paradise_coins)
    assert.are.equal(2, view.local_player.lifetime_revive_count)
    assert.are.equal(1, view.local_player.session_revive_count)
    assert.are.equal(1, view.local_player.upgrades.SNAKE_BODY)
    assert.are.equal(5, view.local_player.upgrades.REVIVE_TIME_CARD)
    assert.are.equal(120, view.local_player.revive.remaining_ticks)
    assert.are.equal(240, view.local_player.revive.total_ticks)
    assert.are.equal(3, #view.local_player.revive.available_modes)
    assert.are.equal("keep_revive", view.local_player.revive.available_modes[3])
    assert.are.equal(1, #view.revive_waiting)
    assert.are.equal(90, view.revive_waiting[1].remaining_ticks)

    projection:advance(1)
    view = projection:view()
    assert.are.equal(120, view.local_player.revive.remaining_ticks)
    assert.are.equal(3, view.snakes[1].score)
    assert.are.equal(4, #view.snakes[1].segments)
    assert.are.equal(7, view.local_entity_id)

    assert.has_error(function()
      view.local_player.gold_beans = 1
    end)
    assert.has_error(function()
      view.local_player.upgrades.SNAKE_BODY = 99
    end)
    assert.has_error(function()
      view.local_player.revive.remaining_ticks = 1
    end)
    assert.has_error(function()
      view.revive_waiting[1].remaining_ticks = 1
    end)

    assert.is_true(projection:receive_message(make_snapshot(2, 20, {
      make_snake({
        entity_id = 7,
        account_id = "acc-1",
        score = 10,
        segments = { { x_m = -1, y_m = 0 } },
      }),
    }, {}, {
      local_player = {
        entity_id = 7,
        account_id = "acc-1",
        gold_beans = 95,
        paradise_coins = 50,
        lifetime_revive_count = 2,
        session_revive_count = 2,
        upgrades = {
          SNAKE_BODY = 2,
          SPEED = 2,
          SIZE = 3,
          MAGNET = 4,
          REVIVE_TIME_CARD = 5,
        },
      },
    })))
    projection:advance(20 * TICK_S)
    view = projection:view()
    assert.are.equal(95, view.local_player.gold_beans)
    assert.are.equal(2, view.local_player.upgrades.SNAKE_BODY)
    assert.is_nil(view.local_player.revive)
    assert.are.equal(10, view.snakes[1].score)
    assert.are.equal(1, #view.snakes[1].segments)
  end)

  it("原样投影 local_player.shop 五种永久强化目录并拒绝非法 shop 字段", function()
    local projection = ClientApp.Projection.new({ local_account_id = "acc-1" })
    local shop = {
      SNAKE_BODY = { level = 2, max_level = 20, price_gold_beans = 5, at_max_level = false },
      SPEED = { level = 30, max_level = 30, price_gold_beans = 15, at_max_level = true },
      SIZE = { level = 1, max_level = 30, price_gold_beans = 10, at_max_level = false },
      MAGNET = { level = 0, max_level = 30, price_gold_beans = 20, at_max_level = false },
      REVIVE_TIME_CARD = { level = 12, max_level = 12, price_gold_beans = 5, at_max_level = true },
    }
    local message = make_snapshot(1, 10, {}, {}, {
      local_player = {
        entity_id = 7,
        account_id = "acc-1",
        gold_beans = 40,
        paradise_coins = 120,
        lifetime_revive_count = 3,
        session_revive_count = 1,
        upgrades = {
          SNAKE_BODY = 2,
          SPEED = 30,
          SIZE = 1,
          MAGNET = 0,
          REVIVE_TIME_CARD = 12,
        },
        shop = shop,
      },
    })

    assert.is_true(projection:receive_message(message))
    local view = projection:view()
    assert.is_not_nil(view.local_player.shop)
    assert.are.equal(2, view.local_player.shop.SNAKE_BODY.level)
    assert.are.equal(20, view.local_player.shop.SNAKE_BODY.max_level)
    assert.are.equal(5, view.local_player.shop.SNAKE_BODY.price_gold_beans)
    assert.is_false(view.local_player.shop.SNAKE_BODY.at_max_level)
    assert.is_true(view.local_player.shop.SPEED.at_max_level)
    assert.is_true(view.local_player.shop.REVIVE_TIME_CARD.at_max_level)

    shop.SNAKE_BODY.level = 19
    assert.are.equal(2, view.local_player.shop.SNAKE_BODY.level)
    assert.has_error(function()
      view.local_player.shop.SNAKE_BODY.level = 9
    end)

    local bad_shop = make_snapshot(2, 11, {}, {}, {
      local_player = {
        entity_id = 7,
        account_id = "acc-1",
        gold_beans = 40,
        paradise_coins = 120,
        lifetime_revive_count = 3,
        session_revive_count = 1,
        upgrades = {
          SNAKE_BODY = 2,
          SPEED = 30,
          SIZE = 1,
          MAGNET = 0,
          REVIVE_TIME_CARD = 12,
        },
        shop = {
          SNAKE_BODY = { level = 2, max_level = 0, price_gold_beans = 5, at_max_level = false },
        },
      },
    })
    local ok, err = projection:receive_message(bad_shop)
    assert.is_false(ok)
    assert.are.equal(Protocol.ERRORS.INVALID_FIELD, err)

    local no_shop = make_snapshot(2, 12, {}, {}, {
      local_player = {
        entity_id = 7,
        account_id = "acc-1",
        gold_beans = 35,
        paradise_coins = 120,
        lifetime_revive_count = 3,
        session_revive_count = 1,
        upgrades = {
          SNAKE_BODY = 3,
          SPEED = 30,
          SIZE = 1,
          MAGNET = 0,
          REVIVE_TIME_CARD = 12,
        },
      },
    })
    assert.is_true(projection:receive_message(no_shop))
    assert.is_nil(projection:view().local_player.shop)
  end)
end)
