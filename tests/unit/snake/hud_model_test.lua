local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local VisualFeedback = require("client.arena_view.api")
local UiKit = require("client.arena_panels.api")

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

local function make_snapshot(seq, tick, snakes, extra)
  local fields = {
    tick = tick,
    snakes = snakes or {},
    pickups = {},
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

local function freeze_copy(value)
  if type(value) ~= "table" then
    return value
  end
  local backing = {}
  for key, item in pairs(value) do
    backing[key] = freeze_copy(item)
  end
  return setmetatable({}, {
    __index = backing,
    __newindex = function(_, key)
      error("只读快照，禁止修改字段: " .. tostring(key), 2)
    end,
    __len = function()
      return #backing
    end,
    __pairs = function()
      return next, backing, nil
    end,
    __metatable = false,
  })
end

describe("client.arena_panels HUD 视图模型", function()
  it("从只读快照原样读取积分、蛇身节数、三项属性档位与头顶技能", function()
    assert.is_not_nil(UiKit.HudModel, "client.arena_panels.api 应公开 HudModel")
    local snapshot = freeze_copy({
      tick = 42,
      local_player = { entity_id = 7 },
      snakes = {
        make_snake({
          entity_id = 8,
          account_id = "acc-2",
          score = 999,
          segments = { { x_m = 0, y_m = 0 } },
        }),
        make_snake({
          entity_id = 7,
          account_id = "acc-1",
          score = 37,
          segments = {
            { x_m = -1, y_m = 0 },
            { x_m = -2, y_m = 0 },
            { x_m = -3, y_m = 0 },
          },
          attributes = { speed_tier = 7, size_tier = 12, magnet_tier = 3 },
          held_skill = "GoldenBell",
        }),
      },
    })
    local model = UiKit.HudModel.new()
    local view = model:update(snapshot)

    assert.is_true(view.has_snake)
    assert.are.equal(37, view.score)
    assert.are.equal("37", view.score_text)
    assert.are.equal(3, view.segment_count)
    assert.are.equal("3", view.segment_count_text)
    assert.are.equal(7, view.attributes.speed_tier)
    assert.are.equal(12, view.attributes.size_tier)
    assert.are.equal(3, view.attributes.magnet_tier)
    assert.are.equal("7", view.attributes.speed_tier_text)
    assert.are.equal("12", view.attributes.size_tier_text)
    assert.are.equal("3", view.attributes.magnet_tier_text)
    assert.are.equal("GoldenBell", view.held_skill)
    assert.are.equal("金钟罩", view.held_skill_name)
    assert.are.equal("official://image/14095", view.held_skill_icon)

    assert.are.equal(view, model:view())
    assert.has_error(function()
      view.score = 1
    end)
    assert.has_error(function()
      view.attributes.speed_tier = 1
    end)
  end)

  it("不本地推导积分、节数或属性档位，只复制服务端快照事实", function()
    local arena_view = VisualFeedback.ArenaView.new({ local_account_id = "acc-1" })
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
        attributes = { speed_tier = 9, size_tier = 4, magnet_tier = 21 },
      }),
    }, {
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
    })))

    local model = UiKit.HudModel.new()
    local view = model:update(arena_view:view())
    assert.are.equal(3, view.score)
    assert.are.equal(4, view.segment_count)
    assert.are.equal(9, view.attributes.speed_tier)
    assert.are.equal(4, view.attributes.size_tier)
    assert.are.equal(21, view.attributes.magnet_tier)
    assert.are.equal("9", view.attributes.speed_tier_text)
    assert.are.equal("4", view.attributes.size_tier_text)
    assert.are.equal("21", view.attributes.magnet_tier_text)

    arena_view:advance(TICK_S)
    view = model:update(arena_view:view())
    assert.are.equal(3, view.score)
    assert.are.equal(4, view.segment_count)
    assert.are.equal("9", view.attributes.speed_tier_text)
    assert.are.equal("4", view.attributes.size_tier_text)
    assert.are.equal("21", view.attributes.magnet_tier_text)
  end)

  it("本地蛇缺席时返回空 HUD 状态且不保留上一条蛇的显示", function()
    local model = UiKit.HudModel.new()
    local view = model:update(freeze_copy({
      local_player = { entity_id = 7 },
      snakes = {
        make_snake({
          entity_id = 7,
          score = 20,
          segments = { { x_m = -1, y_m = 0 } },
          held_skill = "InkBomb",
        }),
      },
    }))
    assert.is_true(view.has_snake)
    assert.are.equal(20, view.score)
    assert.are.equal("InkBomb", view.held_skill)

    view = model:update(freeze_copy({
      local_player = { entity_id = 7 },
      snakes = {},
    }))
    assert.is_false(view.has_snake)
    assert.are.equal(0, view.score)
    assert.are.equal(0, view.segment_count)
    assert.are.equal(0, view.attributes.speed_tier)
    assert.are.equal(0, view.attributes.size_tier)
    assert.are.equal(0, view.attributes.magnet_tier)
    assert.are.equal("0", view.attributes.speed_tier_text)
    assert.are.equal("0", view.attributes.size_tier_text)
    assert.are.equal("0", view.attributes.magnet_tier_text)
    assert.is_nil(view.held_skill)
    assert.is_nil(view.held_skill_name)
  end)

  it("展示 SpeedBoots/Giantize/Vacuum/GoldenBell、MudSwamp 与出生保护状态及剩余时间", function()
    local model = UiKit.HudModel.new()
    local view = model:update(freeze_copy({
      local_player = { entity_id = 7 },
      snakes = {
        make_snake({
          entity_id = 7,
          buffs = {
            speed_boots_ticks = 299,
            giantize_ticks = 150,
            vacuum_ticks = 60,
            golden_bell_ticks = 30,
            protection_ticks = 90,
            mud_slowed = true,
          },
        }),
      },
    }))

    assert.is_true(view.buffs.speed_boots.active)
    assert.are.equal(299, view.buffs.speed_boots.remaining_ticks)
    assert.is_near(299 / Kernel.Config.TICK_RATE, view.buffs.speed_boots.remaining_s, 1e-9)
    assert.are.equal("10.0s", view.buffs.speed_boots.text)

    assert.is_true(view.buffs.giantize.active)
    assert.are.equal(150, view.buffs.giantize.remaining_ticks)
    assert.are.equal("5.0s", view.buffs.giantize.text)

    assert.is_true(view.buffs.vacuum.active)
    assert.are.equal(60, view.buffs.vacuum.remaining_ticks)
    assert.are.equal("2.0s", view.buffs.vacuum.text)

    assert.is_true(view.buffs.golden_bell.active)
    assert.are.equal(30, view.buffs.golden_bell.remaining_ticks)
    assert.are.equal("1.0s", view.buffs.golden_bell.text)

    assert.is_true(view.protection.active)
    assert.are.equal(90, view.protection.remaining_ticks)
    assert.are.equal("3.0s", view.protection.text)

    assert.is_true(view.debuffs.mud_swamp.active)
    assert.is_nil(view.debuffs.mud_swamp.remaining_ticks)
    assert.is_nil(view.debuffs.mud_swamp.remaining_s)
    assert.are.equal("生效中", view.debuffs.mud_swamp.text)

    assert.has_error(function()
      view.buffs.speed_boots.remaining_ticks = 1
    end)
    assert.has_error(function()
      view.protection.active = false
    end)
    assert.has_error(function()
      view.debuffs.mud_swamp.active = false
    end)
  end)

  it("剩余时间只读快照 tick，不随客户端插值帧本地递减", function()
    local arena_view = VisualFeedback.ArenaView.new({ local_account_id = "acc-1" })
    assert.is_true(arena_view:receive_message(make_snapshot(1, 10, {
      make_snake({
        entity_id = 7,
        buffs = {
          speed_boots_ticks = 1,
          giantize_ticks = 0,
          vacuum_ticks = 0,
          golden_bell_ticks = 0,
          protection_ticks = 0,
          mud_slowed = false,
        },
      }),
    })))
    local model = UiKit.HudModel.new()
    local view = model:update(arena_view:view())
    assert.is_true(view.buffs.speed_boots.active)
    assert.are.equal(1, view.buffs.speed_boots.remaining_ticks)
    assert.are.equal("0.1s", view.buffs.speed_boots.text)
    assert.is_false(view.buffs.giantize.active)
    assert.are.equal(0, view.buffs.giantize.remaining_ticks)
    assert.are.equal("0.0s", view.buffs.giantize.text)
    assert.is_false(view.protection.active)
    assert.is_false(view.debuffs.mud_swamp.active)
    assert.are.equal("", view.debuffs.mud_swamp.text)

    arena_view:advance(10 * TICK_S)
    view = model:update(arena_view:view())
    assert.are.equal(1, view.buffs.speed_boots.remaining_ticks)
    assert.is_true(view.buffs.speed_boots.active)

    assert.is_true(arena_view:receive_message(make_snapshot(2, 12, {
      make_snake({
        entity_id = 7,
        buffs = {
          speed_boots_ticks = 0,
          giantize_ticks = 0,
          vacuum_ticks = 0,
          golden_bell_ticks = 0,
          protection_ticks = 0,
          mud_slowed = false,
        },
      }),
    })))
    view = model:update(arena_view:view())
    assert.is_false(view.buffs.speed_boots.active)
    assert.are.equal(0, view.buffs.speed_boots.remaining_ticks)
    assert.are.equal("0.0s", view.buffs.speed_boots.text)
  end)

  it("可用 local_account_id 直接消费不含投影标识的只读快照", function()
    local snapshot = freeze_copy({
      snakes = {
        make_snake({
          entity_id = 7,
          account_id = "acc-1",
          score = 20,
          segments = { { x_m = -1, y_m = 0 } },
        }),
      },
    })
    local model = UiKit.HudModel.new({ local_account_id = "acc-1" })
    local view = model:update(snapshot)
    assert.is_true(view.has_snake)
    assert.are.equal(20, view.score)
    assert.are.equal(1, view.segment_count)

    local unbound = UiKit.HudModel.new()
    assert.is_false(unbound:update(snapshot).has_snake)
  end)
end)
