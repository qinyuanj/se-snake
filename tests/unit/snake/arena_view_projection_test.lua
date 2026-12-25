local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local ArenaViewApi = require("client.arena_view.api")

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
  }
  if extra ~= nil then
    for key, value in pairs(extra) do
      fields[key] = value
    end
  end
  return Protocol.new_message(Protocol.MESSAGE_TYPES.SNAPSHOT, seq, fields)
end

local function make_shop()
  return {
    SNAKE_BODY = { level = 2, max_level = 20, price_gold_beans = 5, at_max_level = false },
    SPEED = { level = 30, max_level = 30, price_gold_beans = 15, at_max_level = true },
    SIZE = { level = 1, max_level = 30, price_gold_beans = 10, at_max_level = false },
    MAGNET = { level = 0, max_level = 30, price_gold_beans = 20, at_max_level = false },
    REVIVE_TIME_CARD = { level = 12, max_level = 12, price_gold_beans = 5, at_max_level = true },
  }
end

describe("client ArenaView 快照投影与相机行为", function()
  it("接收权威快照后给出只读的蛇头、蛇身节与拾取物，且不回写权威消息", function()
    local arena_view = ArenaViewApi.ArenaView.new({ local_account_id = "acc-1" })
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

    assert.is_true(arena_view:receive_message(message))
    local view = arena_view:view()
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
    local arena_view = ArenaViewApi.ArenaView.new()
    local first = make_snapshot(1, 10, {
      make_snake({ entity_id = 7, x_m = 12.5, y_m = -3 }),
    })
    assert.is_true(arena_view:receive_message(first))

    local wrong_version = make_snapshot(2, 11, {})
    wrong_version.version = Protocol.VERSION + 1
    local ok, err = arena_view:receive_message(wrong_version)
    assert.is_false(ok)
    assert.are.equal(Protocol.ERRORS.VERSION_MISMATCH, err)

    local command = Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 2, {
      request_id = "req-1",
    })
    ok, err = arena_view:receive_message(command)
    assert.is_false(ok)
    assert.are.equal(Protocol.ERRORS.CHANNEL_MISMATCH, err)

    ok, err = arena_view:receive_message(make_snapshot(2, 10, {
      make_snake({ entity_id = 7, x_m = 50, y_m = 50 }),
    }))
    assert.is_false(ok)
    assert.are.equal("stale_snapshot", err)

    ok, err = arena_view:receive_message(make_snapshot(1, 11, {
      make_snake({ entity_id = 7, x_m = 50, y_m = 50 }),
    }))
    assert.is_false(ok)
    assert.are.equal("stale_snapshot", err)

    ok, err = arena_view:receive_message(make_snapshot(2, 11, {
      make_snake({ entity_id = 7, x_m = 0 / 0, y_m = 0 }),
    }))
    assert.is_false(ok)
    assert.is_not_nil(err)
    assert.are.equal(10, arena_view:view().latest_tick)

    local malformed = make_snapshot(2, 11, {})
    malformed.snakes = "bad"
    ok, err = arena_view:receive_message(malformed)
    assert.is_false(ok)
    assert.are.equal(Protocol.ERRORS.INVALID_FIELD, err)

    local bad_pickup = make_snapshot(2, 11, {
      make_snake({ entity_id = 7 }),
    }, {
      make_pickup({ entity_id = 101, pickup_kind = "NotAPickup" }),
    })
    ok, err = arena_view:receive_message(bad_pickup)
    assert.is_false(ok)
    assert.are.equal(Protocol.ERRORS.INVALID_FIELD, err)

    local bad_kind = make_snapshot(2, 11, {
      make_snake({ entity_id = 7, kind = "dragon" }),
    })
    ok, err = arena_view:receive_message(bad_kind)
    assert.is_false(ok)
    assert.are.equal(Protocol.ERRORS.INVALID_FIELD, err)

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
    ok, err = arena_view:receive_message(bad_player)
    assert.is_false(ok)
    assert.are.equal(Protocol.ERRORS.INVALID_FIELD, err)

    local view = arena_view:view()
    assert.are.equal(10, view.latest_tick)
    assert.are.equal(12.5, view.snakes[1].x_m)

    assert.is_true(arena_view:receive_message(make_snapshot(2, 11, {
      make_snake({ entity_id = 7, x_m = 13.5, y_m = -3 }),
    })))
    assert.are.equal(11, arena_view:view().latest_tick)
  end)

  it("相邻快照间线性插值蛇体、拾取物与相机，朝向走最短弧且端点钳制", function()
    local arena_view = ArenaViewApi.ArenaView.new({ local_account_id = "acc-1" })
    assert.is_true(arena_view:receive_message(make_snapshot(1, 10, {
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
      make_snake({ entity_id = 8, account_id = "acc-2", x_m = 50, y_m = 50 }),
    }, {
      make_pickup({ entity_id = 100, pickup_kind = "Food1", x_m = 4, y_m = 0 }),
      make_pickup({ entity_id = 101, pickup_kind = "Food1", x_m = 9, y_m = 9 }),
    })))
    assert.is_true(arena_view:receive_message(make_snapshot(2, 12, {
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
      make_snake({ entity_id = 8, account_id = "acc-2", x_m = 60, y_m = 60 }),
    }, {
      make_pickup({ entity_id = 100, pickup_kind = "Food1", x_m = 8, y_m = 0 }),
      make_pickup({ entity_id = 102, pickup_kind = "Food5", x_m = -2, y_m = 6 }),
    })))

    local view = arena_view:view()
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
    assert.are.equal(55, view.camera.pitch_deg)
    assert.is_true(view.camera.has_target)
    assert.are.equal(7, view.camera.entity_id)
    assert.are.equal(0, view.camera.x_m)
    assert.are.equal(0, view.camera.y_m)

    arena_view:advance(TICK_S)
    view = arena_view:view()
    assert.are.equal(11, view.render_tick)
    assert.are.equal(0.5, view.alpha)
    assert.are.equal(1, view.snakes[1].x_m)
    assert.are.equal(2, view.snakes[1].y_m)
    assert.are.equal(1, view.camera.x_m)
    assert.are.equal(2, view.camera.y_m)
    assert.are.equal(Kernel.Config.CAMERA.PITCH_DEG, view.camera.pitch_deg)
    assert.has_error(function()
      view.camera.pitch_deg = 10
    end)
    assert.is_near(math.pi / 4, view.snakes[1].heading_rad, 1e-9)
    assert.are.equal(3, #view.snakes[1].segments)
    assert.are.equal(-0.5, view.snakes[1].segments[1].x_m)
    assert.are.equal(-0.5, view.snakes[1].segments[2].x_m)
    assert.are.equal(0.5, view.snakes[1].segments[2].y_m)
    assert.are.equal(2, view.snakes[1].segments[3].x_m)
    assert.are.equal(2, view.snakes[1].segments[3].y_m)
    assert.are.equal(6, view.pickups[1].x_m)
    assert.are.equal(-2, view.pickups[2].x_m)

    arena_view:advance(TICK_S)
    view = arena_view:view()
    assert.are.equal(12, view.render_tick)
    assert.are.equal(1, view.alpha)
    assert.are.equal(2, view.snakes[1].x_m)
    assert.are.equal(4, view.snakes[1].y_m)
    assert.is_near(math.pi / 2, view.snakes[1].heading_rad, 1e-9)
    assert.are.equal(8, view.pickups[1].x_m)
    assert.are.equal(2, view.camera.x_m)
    assert.are.equal(4, view.camera.y_m)

    arena_view:advance(10 * TICK_S)
    assert.are.equal(12, arena_view:view().render_tick)
    assert.are.equal(2, arena_view:view().snakes[1].x_m)

    local angle_view = ArenaViewApi.ArenaView.new()
    local degree = math.pi / 180
    assert.is_true(angle_view:receive_message(make_snapshot(1, 1, {
      make_snake({ entity_id = 1, kind = "npc", account_id = "npc-1", heading_rad = 170 * degree }),
    })))
    assert.is_true(angle_view:receive_message(make_snapshot(2, 3, {
      make_snake({ entity_id = 1, kind = "npc", account_id = "npc-1", heading_rad = -170 * degree }),
    })))
    angle_view:advance(TICK_S)
    local heading = angle_view:view().snakes[1].heading_rad
    local diff = (heading - math.pi + math.pi) % (2 * math.pi) - math.pi
    assert.is_near(0, math.abs(diff), 1e-9)
  end)

  it("补设本地账号立即刷新相机，连续采样复用同一只读视图与实体缓冲", function()
    local arena_view = ArenaViewApi.ArenaView.new()
    local initial_view = arena_view:view()
    assert.is_true(arena_view:receive_message(make_snapshot(1, 1, {
      make_snake({ entity_id = 7, x_m = 12, y_m = -8, segments = { { x_m = 11, y_m = -8 } } }),
    }, {
      make_pickup({ entity_id = 100, x_m = 5, y_m = 0 }),
    })))
    assert.is_nil(arena_view:view().local_entity_id)
    arena_view:set_local_account_id("acc-1")
    local resolved_view = arena_view:view()
    assert.are.equal(7, resolved_view.local_entity_id)
    assert.is_true(resolved_view.camera.has_target)
    assert.are.equal(12, resolved_view.camera.x_m)
    assert.are.equal(-8, resolved_view.camera.y_m)
    assert.are.equal(initial_view, resolved_view)
    assert.has_error(function()
      resolved_view.latest_tick = 99
    end)
    -- 只读迭代状态不得泄漏可写 backing；无论 state 形状如何，枚举后字段均不受污染。
    local camera_iterator, camera_state = pairs(resolved_view.camera)
    assert.is_function(camera_iterator)
    if type(camera_state) == "table" then
      local write_ok = pcall(function()
        camera_state.__pairs_probe = true
      end)
      assert.is_true(not write_ok or camera_state.__pairs_probe == nil, "table state 写入须报错或未生效")
    end
    assert.is_nil(resolved_view.camera.__pairs_probe)
    assert.are.equal(12, resolved_view.camera.x_m)
    local found_camera_x = false
    for key, value in pairs(resolved_view.camera) do
      assert.are_not.equal("__pairs_probe", key)
      if key == "x_m" then
        found_camera_x = true
        assert.are.equal(12, value)
      end
    end
    assert.is_true(found_camera_x)

    assert.is_true(arena_view:receive_message(make_snapshot(2, 3, {
      make_snake({ entity_id = 7, x_m = 13, y_m = -4, segments = { { x_m = 12, y_m = -4 } } }),
    }, {
      make_pickup({ entity_id = 100, x_m = 6, y_m = 0 }),
    })))
    local view = arena_view:view()
    local snake = view.snakes[1]
    local segment = snake.segments[1]
    local pickup = view.pickups[1]

    arena_view:advance(TICK_S)
    local next_view = arena_view:view()
    assert.are.equal(view, next_view)
    assert.are.equal(snake, next_view.snakes[1])
    assert.are.equal(segment, next_view.snakes[1].segments[1])
    assert.are.equal(pickup, next_view.pickups[1])
    assert.are.equal(12.5, next_view.snakes[1].x_m)
    assert.are.equal(12.5, next_view.camera.x_m)
    assert.are.equal(-6, next_view.camera.y_m)
    assert.are.equal(initial_view, arena_view:advance(TICK_S))
  end)

  it("已有快照下切换本地账号立即更新 local_entity_id 且不改变视图身份", function()
    local arena_view = ArenaViewApi.ArenaView.new({ local_account_id = "acc-1" })
    assert.is_true(arena_view:receive_message(make_snapshot(1, 10, {
      make_snake({ entity_id = 7, account_id = "acc-1", x_m = 3, y_m = 4 }),
      make_snake({ entity_id = 8, account_id = "acc-2", x_m = 30, y_m = 40 }),
    })))
    local view = arena_view:view()
    assert.are.equal(7, view.local_entity_id)

    arena_view:set_local_account_id("acc-2")
    assert.are.equal(view, arena_view:view())
    assert.are.equal(8, view.local_entity_id)
    assert.is_true(view.camera.has_target)
    assert.are.equal(8, view.camera.entity_id)
    assert.are.equal(30, view.camera.x_m)
    assert.are.equal(40, view.camera.y_m)

    arena_view:set_local_account_id("acc-missing")
    assert.is_nil(view.local_entity_id)
    assert.is_false(view.camera.has_target)
  end)

  it("空帧快照清空蛇与拾取物只读列表且复用同一视图", function()
    local arena_view = ArenaViewApi.ArenaView.new({ local_account_id = "acc-1" })
    assert.is_true(arena_view:receive_message(make_snapshot(1, 10, {
      make_snake({ entity_id = 7, account_id = "acc-1", x_m = 5, y_m = 6 }),
    }, {
      make_pickup({ entity_id = 100, x_m = 1, y_m = 2 }),
    })))
    local view = arena_view:view()
    assert.are.equal(1, #view.snakes)
    assert.are.equal(1, #view.pickups)

    assert.is_true(arena_view:receive_message(make_snapshot(2, 12, {}, {})))
    assert.are.equal(view, arena_view:view())
    assert.are.equal(12, view.latest_tick)
    assert.are.equal(0, #view.snakes)
    assert.are.equal(0, #view.pickups)
    assert.is_false(view.camera.has_target)
    assert.is_nil(view.local_entity_id)
  end)

  it("相机视距基准覆盖 20 m 投掷落点并随体型平滑拉远", function()
    local arena_view = ArenaViewApi.ArenaView.new({ local_account_id = "acc-1" })
    assert.is_true(arena_view:receive_message(make_snapshot(1, 10, {
      make_snake({ entity_id = 7, x_m = 0, y_m = 0 }),
    })))
    local initial = arena_view:view().camera
    local base_distance = initial.distance_m
    local horizontal_reach_m = base_distance * math.cos(initial.pitch_deg * math.pi / 180)
    assert.is_true(horizontal_reach_m >= Kernel.Config.SKILLS.InkBomb.CAST_DISTANCE_M)
    assert.are.equal(base_distance, initial.target_distance_m)

    assert.is_true(arena_view:receive_message(make_snapshot(2, 12, {
      make_snake({
        entity_id = 7,
        x_m = 2,
        y_m = 0,
        attributes = { speed_tier = 0, size_tier = 1, magnet_tier = 0 },
      }),
    })))
    local grown = arena_view:view().camera
    local grown_target = grown.target_distance_m
    assert.is_true(grown_target > base_distance)
    assert.is_near(base_distance, grown.distance_m, 1e-9)

    arena_view:advance(TICK_S)
    local smoothing = arena_view:view().camera
    assert.is_true(smoothing.distance_m > base_distance)
    assert.is_true(smoothing.distance_m < grown_target)

    arena_view:advance(2)
    local settled = arena_view:view().camera
    assert.is_true(math.abs(settled.distance_m - grown_target) < 1e-3)

    assert.is_true(arena_view:receive_message(make_snapshot(3, 14, {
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
    local giant = arena_view:view().camera
    assert.is_true(giant.target_distance_m > grown_target)
  end)

  it("本地蛇缺席时相机保留最后位置并标记无目标", function()
    local arena_view = ArenaViewApi.ArenaView.new({ local_account_id = "acc-1" })
    assert.is_true(arena_view:receive_message(make_snapshot(1, 10, {
      make_snake({ entity_id = 7, account_id = "acc-1", x_m = 4, y_m = 5 }),
    })))
    assert.are.equal(4, arena_view:view().camera.x_m)
    assert.is_true(arena_view:receive_message(make_snapshot(2, 11, {
      make_snake({ entity_id = 8, account_id = "acc-2", x_m = 40, y_m = 40 }),
    })))
    local camera = arena_view:view().camera
    assert.is_false(camera.has_target)
    assert.is_nil(camera.entity_id)
    assert.are.equal(4, camera.x_m)
    assert.are.equal(5, camera.y_m)
    arena_view:advance(TICK_S)
    assert.are.equal(4, arena_view:view().camera.x_m)
  end)

  it("快照携带 local_player 时优先按其实体 ID 识别并跟随本地蛇", function()
    local arena_view = ArenaViewApi.ArenaView.new()
    assert.is_true(arena_view:receive_message(make_snapshot(1, 5, {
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
    assert.are.equal(8, arena_view:view().local_entity_id)
    assert.are.equal(8, arena_view:view().camera.entity_id)
    assert.are.equal(10, arena_view:view().camera.x_m)
    assert.are.equal(20, arena_view:view().camera.y_m)
  end)

  it("原样投影权威得分、复活与商城状态，不在本地结算结果", function()
    local arena_view = ArenaViewApi.ArenaView.new({ local_account_id = "acc-1" })
    local shop = make_shop()
    local available_modes = { "free", "paradise_coin", "keep_revive" }
    local local_player = {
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
      shop = shop,
      revive = {
        death_x_m = 1.25,
        death_y_m = -2.5,
        remaining_ticks = 120,
        total_ticks = 240,
        available_modes = available_modes,
      },
    }
    assert.is_true(arena_view:receive_message(make_snapshot(1, 10, {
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
      local_player = local_player,
    })))

    local view = arena_view:view()
    local first_local_player_view = view.local_player
    assert.is_nil(view.revive_waiting)
    for key in pairs(view) do
      assert.are_not.equal("revive_waiting", key)
    end
    assert.are.equal(3, view.snakes[1].score)
    assert.are.equal(4, #view.snakes[1].segments)
    assert.are.equal(7, view.local_player.entity_id)
    assert.are.equal(100, view.local_player.gold_beans)
    assert.are.equal(50, view.local_player.paradise_coins)
    assert.are.equal(2, view.local_player.lifetime_revive_count)
    assert.are.equal(1, view.local_player.session_revive_count)
    assert.are.equal(1, view.local_player.upgrades.SNAKE_BODY)
    assert.are.equal(5, view.local_player.upgrades.REVIVE_TIME_CARD)
    assert.are.equal(1.25, view.local_player.revive.death_x_m)
    assert.are.equal(-2.5, view.local_player.revive.death_y_m)
    assert.are.equal(120, view.local_player.revive.remaining_ticks)
    assert.are.equal(240, view.local_player.revive.total_ticks)
    assert.are.equal(3, #view.local_player.revive.available_modes)
    assert.are.equal("keep_revive", view.local_player.revive.available_modes[3])
    assert.are.equal(2, view.local_player.shop.SNAKE_BODY.level)
    assert.are.equal(20, view.local_player.shop.SNAKE_BODY.max_level)
    assert.are.equal(5, view.local_player.shop.SNAKE_BODY.price_gold_beans)
    assert.is_false(view.local_player.shop.SNAKE_BODY.at_max_level)
    assert.is_false(view.local_player.shop.SNAKE_BODY.unavailable)
    assert.is_true(view.local_player.shop.SPEED.at_max_level)
    assert.is_true(view.local_player.shop.REVIVE_TIME_CARD.at_max_level)

    shop.SNAKE_BODY.level = 19
    local_player.revive.death_x_m = 99
    local_player.revive.death_y_m = -99
    available_modes[1] = "keep_revive"
    assert.are.equal(2, view.local_player.shop.SNAKE_BODY.level)
    assert.are.equal(1.25, view.local_player.revive.death_x_m)
    assert.are.equal(-2.5, view.local_player.revive.death_y_m)
    assert.are.equal("free", view.local_player.revive.available_modes[1])

    arena_view:advance(1)
    view = arena_view:view()
    assert.are.equal(first_local_player_view, view.local_player)
    assert.is_nil(view.revive_waiting)
    assert.are.equal(1.25, view.local_player.revive.death_x_m)
    assert.are.equal(-2.5, view.local_player.revive.death_y_m)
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
      view.local_player.revive.death_x_m = 9
    end)
    assert.has_error(function()
      view.local_player.revive.death_y_m = -9
    end)
    assert.has_error(function()
      view.local_player.revive.available_modes[1] = "keep_revive"
    end)
    assert.has_error(function()
      view.local_player.shop.SNAKE_BODY.level = 9
    end)
    assert.has_error(function()
      view.local_player.shop.SNAKE_BODY.unavailable = true
    end)

    local bad_shop_data = make_shop()
    bad_shop_data.SNAKE_BODY.max_level = 0
    local bad_local_player = {}
    for key, value in pairs(local_player) do
      bad_local_player[key] = value
    end
    bad_local_player.shop = bad_shop_data
    local ok, err = arena_view:receive_message(make_snapshot(2, 11, {}, {}, {
      local_player = bad_local_player,
    }))
    assert.is_false(ok)
    assert.are.equal(Protocol.ERRORS.INVALID_FIELD, err)
    assert.are.equal(10, arena_view:view().latest_tick)

    assert.is_true(arena_view:receive_message(make_snapshot(2, 20, {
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
    arena_view:advance(20 * TICK_S)
    view = arena_view:view()
    assert.are.equal(95, view.local_player.gold_beans)
    assert.are.equal(2, view.local_player.upgrades.SNAKE_BODY)
    assert.is_nil(view.local_player.revive)
    assert.is_nil(view.local_player.shop)
    assert.are.equal(10, view.snakes[1].score)
    assert.are.equal(1, #view.snakes[1].segments)
  end)

  it("商城 unavailable 在快照写入与帧推进中保持精确布尔值且与输入表隔离", function()
    local arena_view = ArenaViewApi.ArenaView.new({ local_account_id = "acc-1" })
    local first_shop = make_shop()
    first_shop.SPEED.at_max_level = false
    first_shop.SPEED.level = 2
    first_shop.SPEED.unavailable = true
    local first_snapshot = make_snapshot(1, 10, {}, {}, {
      local_player = {
        entity_id = 7,
        account_id = "acc-1",
        gold_beans = 50,
        paradise_coins = 20,
        lifetime_revive_count = 0,
        session_revive_count = 0,
        upgrades = {
          SNAKE_BODY = 2,
          SPEED = 2,
          SIZE = 1,
          MAGNET = 0,
          REVIVE_TIME_CARD = 12,
        },
        shop = first_shop,
        revive = {
          death_x_m = -6.5,
          death_y_m = 8.25,
          remaining_ticks = 150,
          total_ticks = 180,
          available_modes = { "free" },
        },
      },
    })

    assert.is_true(arena_view:receive_message(first_snapshot))
    local view = arena_view:view()
    assert.is_true(view.local_player.shop.SPEED.unavailable)
    assert.is_false(view.local_player.shop.SNAKE_BODY.unavailable)
    assert.are.equal(-6.5, view.local_player.revive.death_x_m)
    assert.are.equal(8.25, view.local_player.revive.death_y_m)

    first_shop.SPEED.unavailable = false
    first_snapshot.local_player.shop.SPEED.unavailable = false
    assert.is_true(view.local_player.shop.SPEED.unavailable)

    arena_view:advance(TICK_S)
    assert.is_true(arena_view:view().local_player.shop.SPEED.unavailable)

    local second_shop = make_shop()
    second_shop.SPEED.at_max_level = false
    second_shop.SPEED.level = 2
    second_shop.SPEED.unavailable = false
    assert.is_true(arena_view:receive_message(make_snapshot(2, 13, {}, {}, {
      local_player = {
        entity_id = 7,
        account_id = "acc-1",
        gold_beans = 50,
        paradise_coins = 20,
        lifetime_revive_count = 0,
        session_revive_count = 0,
        upgrades = {
          SNAKE_BODY = 2,
          SPEED = 2,
          SIZE = 1,
          MAGNET = 0,
          REVIVE_TIME_CARD = 12,
        },
        shop = second_shop,
        revive = {
          death_x_m = -6.5,
          death_y_m = 8.25,
          remaining_ticks = 147,
          total_ticks = 180,
          available_modes = { "free" },
        },
      },
    })))
    assert.is_false(arena_view:view().local_player.shop.SPEED.unavailable)
    arena_view:advance(TICK_S)
    assert.is_false(arena_view:view().local_player.shop.SPEED.unavailable)
  end)
end)
