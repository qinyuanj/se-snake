local Protocol = require("common.arena_messages.api").Protocol

local function encode_ok(message)
  local wire, err = Protocol.encode(message)
  assert.is_nil(err, tostring(err))
  assert.is_string(wire)
  return wire
end

local function decode_ok(wire)
  local message, err = Protocol.decode(wire)
  assert.is_nil(err, tostring(err))
  assert.is_table(message)
  return message
end

local SKILL_NAMES = {
  "InkBomb", "FireRing", "MudSwamp", "AutoTurret", "Scalpel",
  "GoldenBell", "Vacuum", "SpeedBoots", "Giantize", "DisguiseMine",
}
local REVIVE_MODES = { "free", "paradise_coin", "keep_revive" }
local UPGRADE_PRODUCTS = { "SNAKE_BODY", "SPEED", "SIZE", "MAGNET", "REVIVE_TIME_CARD" }

local function round_trip(message)
  return decode_ok(encode_ok(message))
end

describe("双端协议与安全编解码", function()
  it("协议版本与通道契约向双端公开", function()
    assert.are.equal(2, Protocol.VERSION)
    assert.are.equal("snake:command", Protocol.CHANNELS.COMMAND)
    assert.are.equal("snake:snapshot", Protocol.CHANNELS.SNAPSHOT)
    assert.are.equal("snake:event", Protocol.CHANNELS.EVENT)
    assert.are.equal("snake:revive", Protocol.CHANNELS.REVIVE)
    assert.are.equal("snake:shop", Protocol.CHANNELS.SHOP)
    assert.are.equal("snake:leaderboard", Protocol.CHANNELS.LEADERBOARD)
  end)

  it("贡献榜与投币榜仅暴露平台默认能力元数据", function()
    assert.are.same({
      id = "contribution",
      source = "platform_default",
      self_hosted = false,
    }, Protocol.PLATFORM_LEADERBOARD_BOARDS.CONTRIBUTION)
    assert.are.same({
      id = "coins",
      source = "platform_default",
      self_hosted = false,
    }, Protocol.PLATFORM_LEADERBOARD_BOARDS.COINS)
  end)

  it("十三种消息类型线名与公开常量、编码字节及原始报文解码一致", function()
    local cases = {
      {
        key = "ENTER_ROOM", wire_type = "enter_room", seq = 1,
        fields = { request_id = "lit-enter" },
        expected = '{"version":2,"channel":"snake:command","type":"enter_room","seq":1,"request_id":"lit-enter"}',
      },
      {
        key = "SELECT_COLOR", wire_type = "select_color", seq = 2,
        fields = { request_id = "lit-color", color_index = 3 },
        expected = '{"version":2,"channel":"snake:command","type":"select_color","seq":2,"request_id":"lit-color","color_index":3}',
      },
      {
        key = "DIRECTION_INPUT", wire_type = "direction_input", seq = 3,
        fields = { direction_x = 0.25, direction_y = -0.75 },
        expected = '{"version":2,"channel":"snake:command","type":"direction_input","seq":3,"direction_x":0.25,"direction_y":-0.75}',
      },
      {
        key = "CAST_SKILL", wire_type = "cast_skill", seq = 4,
        fields = { request_id = "lit-cast", skill = "InkBomb" },
        expected = '{"version":2,"channel":"snake:command","type":"cast_skill","seq":4,"request_id":"lit-cast","skill":"InkBomb"}',
      },
      {
        key = "CHOOSE_REVIVE", wire_type = "choose_revive", seq = 5,
        fields = { request_id = "lit-revive", mode = "free" },
        expected = '{"version":2,"channel":"snake:command","type":"choose_revive","seq":5,"request_id":"lit-revive","mode":"free"}',
      },
      {
        key = "PURCHASE_REQUEST", wire_type = "purchase_request", seq = 6,
        fields = { request_id = "lit-buy", product = "SNAKE_BODY" },
        expected = '{"version":2,"channel":"snake:command","type":"purchase_request","seq":6,"request_id":"lit-buy","product":"SNAKE_BODY"}',
      },
      {
        key = "GM_COMMAND", wire_type = "gm_command", seq = 7,
        fields = { request_id = "lit-gm", action = "notify" },
        expected = '{"version":2,"channel":"snake:command","type":"gm_command","seq":7,"request_id":"lit-gm","action":"notify"}',
      },
      {
        key = "SNAPSHOT", wire_type = "snapshot", seq = 8,
        fields = {
          tick = 7, snakes = {}, pickups = {}, placed = {},
          projectiles = {}, effects = {}, revive_waiting = {},
        },
        expected = '{"version":2,"channel":"snake:snapshot","type":"snapshot","seq":8,"tick":7,"snakes":[],"pickups":[],"placed":[],"projectiles":[],"effects":[],"revive_waiting":[]}',
      },
      {
        key = "EVENT", wire_type = "event", seq = 9,
        fields = {
          events = {
            { event_type = "kill", tick = 9, killer_id = 1, victim_id = 2, cause = "wall" },
          },
        },
        expected = '{"version":2,"channel":"snake:event","type":"event","seq":9,"events":[{"event_type":"kill","tick":9,"killer_id":1,"victim_id":2,"cause":"wall"}]}',
      },
      {
        key = "REVIVE_COUNTDOWN", wire_type = "revive_countdown", seq = 10,
        fields = {
          entity_id = 5, remaining_ticks = 10, total_ticks = 30, session_revive_count = 1,
          available_modes = { "free" }, death_x_m = 0, death_y_m = 0,
        },
        expected = '{"version":2,"channel":"snake:revive","type":"revive_countdown","seq":10,"entity_id":5,"remaining_ticks":10,"total_ticks":30,"session_revive_count":1,"available_modes":["free"],"death_x_m":0,"death_y_m":0}',
      },
      {
        key = "REVIVE_RESULT", wire_type = "revive_result", seq = 11,
        fields = { request_id = "lit-rev-res", entity_id = 5, mode = "free", ok = true },
        expected = '{"version":2,"channel":"snake:revive","type":"revive_result","seq":11,"request_id":"lit-rev-res","entity_id":5,"mode":"free","ok":true}',
      },
      {
        key = "PURCHASE_RESULT", wire_type = "purchase_result", seq = 12,
        fields = {
          request_id = "lit-buy-res", entity_id = 5, product = "SPEED", ok = true,
          level = 1, max_level = 10, cost = 20, currency = "gold_beans", balance = 80,
        },
        expected = '{"version":2,"channel":"snake:shop","type":"purchase_result","seq":12,"request_id":"lit-buy-res","entity_id":5,"product":"SPEED","ok":true,"level":1,"max_level":10,"cost":20,"currency":"gold_beans","balance":80}',
      },
      {
        key = "LEADERBOARD", wire_type = "leaderboard", seq = 13,
        fields = {
          board = "revives", data_version = 3,
          entries = {
            { rank = 1, account_id = "acc-1", value = 9 },
            { rank = 2, account_id = "acc-2", value = 4 },
          },
        },
        expected = '{"version":2,"channel":"snake:leaderboard","type":"leaderboard","seq":13,"board":"revives","data_version":3,"entries":[{"rank":1,"account_id":"acc-1","value":9},{"rank":2,"account_id":"acc-2","value":4}]}',
      },
    }
    for _, entry in ipairs(cases) do
      local message_type = Protocol.MESSAGE_TYPES[entry.key]
      assert.are.equal(entry.wire_type, message_type, entry.key)
      local message = Protocol.new_message(message_type, entry.seq, entry.fields)
      assert.is_table(message, entry.key)
      assert.are.equal(entry.expected, encode_ok(message), entry.key)
      local decoded = decode_ok(entry.expected)
      assert.are.equal(entry.wire_type, decoded.type, entry.key)
      assert.are.same(message, decoded, entry.key)
      assert.are.equal(entry.expected, encode_ok(decoded), entry.key)
    end
  end)

  it("进房指令可编解码往返并保留版本、通道、序号与请求 ID", function()
    local message = Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 7, {
      request_id = "acc-1:req-7",
    })
    local decoded = decode_ok(encode_ok(message))
    assert.are.same(message, decoded)
  end)

  it("选色指令覆盖 1 到 12 号配色并拒绝越界配色", function()
    for _, color_index in ipairs({ 1, 6, 12 }) do
      local message = Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, color_index, {
        request_id = "sel-" .. tostring(color_index),
        color_index = color_index,
      })
      assert.are.same(message, round_trip(message))
    end
    for _, color_index in ipairs({ 0, 13, -1, 1.5 }) do
      local message = Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 1, {
        request_id = "sel-bad",
        color_index = color_index,
      })
      local encoded, err = Protocol.encode(message)
      assert.is_nil(encoded)
      assert.are.equal(Protocol.ERRORS.INVALID_FIELD, err)
    end
  end)

  it("方向输入保留合法向量并将分量钳制到单位范围", function()
    local message = Protocol.new_message(Protocol.MESSAGE_TYPES.DIRECTION_INPUT, 3, {
      direction_x = 1,
      direction_y = -0.5,
    })
    assert.are.same(message, round_trip(message))

    local clamped = Protocol.new_message(Protocol.MESSAGE_TYPES.DIRECTION_INPUT, 4, {
      direction_x = 9.5,
      direction_y = -7,
    })
    local decoded = round_trip(clamped)
    assert.are.equal(9.5, clamped.direction_x)
    assert.are.equal(1, decoded.direction_x)
    assert.are.equal(-1, decoded.direction_y)

    local released = Protocol.new_message(Protocol.MESSAGE_TYPES.DIRECTION_INPUT, 5, {
      direction_x = 0,
      direction_y = 0,
    })
    assert.are.same(released, round_trip(released))
  end)

  it("释放技能指令覆盖全部十种技能并拒绝未知技能", function()
    for i, skill in ipairs(SKILL_NAMES) do
      local message = Protocol.new_message(Protocol.MESSAGE_TYPES.CAST_SKILL, i, {
        request_id = "cast-" .. tostring(i),
        skill = skill,
      })
      assert.are.same(message, round_trip(message))
    end
    local bad = Protocol.new_message(Protocol.MESSAGE_TYPES.CAST_SKILL, 20, {
      request_id = "cast-bad",
      skill = "UnknownSkill",
    })
    local encoded, err = Protocol.encode(bad)
    assert.is_nil(encoded)
    assert.are.equal(Protocol.ERRORS.INVALID_FIELD, err)
  end)

  it("复活方式选择覆盖免费、乐园币与保级复活并拒绝未知方式", function()
    for i, mode in ipairs(REVIVE_MODES) do
      local message = Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, i, {
        request_id = "revive-" .. tostring(i),
        mode = mode,
      })
      assert.are.same(message, round_trip(message))
    end
    local bad = Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 9, {
      request_id = "revive-bad",
      mode = "resurrect",
    })
    local encoded, err = Protocol.encode(bad)
    assert.is_nil(encoded)
    assert.are.equal(Protocol.ERRORS.INVALID_FIELD, err)
  end)

  it("商城购买请求覆盖五种永久强化并拒绝未知商品", function()
    for i, product in ipairs(UPGRADE_PRODUCTS) do
      local message = Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, i, {
        request_id = "buy-" .. tostring(i),
        product = product,
      })
      assert.are.same(message, round_trip(message))
    end
    local bad = Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 9, {
      request_id = "buy-bad",
      product = "skin",
    })
    local encoded, err = Protocol.encode(bad)
    assert.is_nil(encoded)
    assert.are.equal(Protocol.ERRORS.INVALID_FIELD, err)
  end)

  it("GM 指令可编解码并校验实体 ID、坐标、技能与文本边界", function()
    local message = Protocol.new_message(Protocol.MESSAGE_TYPES.GM_COMMAND, 2, {
      request_id = "gm-2",
      action = "spawn_pickup",
      target_id = Protocol.LIMITS.MAX_ENTITY_ID,
      x_m = 125,
      y_m = -125,
      pickup_kind = "Food5",
      skill = "FireRing",
      value = 3.25,
      text = "调试\n中文",
    })
    local decoded = round_trip(message)
    assert.are.equal(Protocol.LIMITS.MAX_ENTITY_ID, decoded.target_id)
    assert.are.equal(Protocol.LIMITS.ARENA_MAX_M, decoded.x_m)
    assert.are.equal(Protocol.LIMITS.ARENA_MIN_M, decoded.y_m)
    assert.are.equal("调试\n中文", decoded.text)

    local bad_entity = Protocol.new_message(Protocol.MESSAGE_TYPES.GM_COMMAND, 3, {
      request_id = "gm-3",
      action = "kill",
      target_id = 0,
    })
    local encoded, err = Protocol.encode(bad_entity)
    assert.is_nil(encoded)
    assert.are.equal(Protocol.ERRORS.INVALID_FIELD, err)
  end)

  it("请求 ID 与序号覆盖合法边界并拒绝空值、超长、非法字符与越界序号", function()
    local min_request = string.rep("a", 1)
    local max_request = string.rep("a", Protocol.LIMITS.MAX_REQUEST_ID_BYTES)
    for i, request_id in ipairs({ min_request, max_request, "Acc_1.req:7@x" }) do
      local message = Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, i - 1, {
        request_id = request_id,
      })
      assert.are.same(message, round_trip(message))
    end
    local too_long = string.rep("a", Protocol.LIMITS.MAX_REQUEST_ID_BYTES + 1)
    for _, request_id in ipairs({ "", too_long, "bad id", "bad/id", "bad\nid" }) do
      local message = Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 0, {
        request_id = request_id,
      })
      local encoded, err = Protocol.encode(message)
      assert.is_nil(encoded)
      assert.are.equal(Protocol.ERRORS.INVALID_FIELD, err)
    end
    local max_seq_message = Protocol.new_message(
      Protocol.MESSAGE_TYPES.ENTER_ROOM, Protocol.LIMITS.MAX_SEQ, { request_id = "seq-max" }
    )
    assert.are.same(max_seq_message, round_trip(max_seq_message))
    for _, seq in ipairs({ -1, Protocol.LIMITS.MAX_SEQ + 1, 1.5 }) do
      local message = Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, seq, {
        request_id = "seq-bad",
      })
      local encoded, err = Protocol.encode(message)
      assert.is_nil(encoded)
      assert.are.equal(Protocol.ERRORS.INVALID_FIELD, err)
    end
  end)

  it("只读状态快照可编解码往返并保留蛇、拾取物、放置物、投射物、特效与本地玩家状态", function()
    local message = Protocol.new_message(Protocol.MESSAGE_TYPES.SNAPSHOT, 10, {
      tick = 120,
      snakes = {
        {
          entity_id = 1,
          kind = "player",
          account_id = "acc-1",
          color_index = 3,
          x_m = -50.5,
          y_m = 25.25,
          heading_rad = 1.5,
          score = 40,
          segments = {
            { x_m = -51, y_m = 24 },
            { x_m = -51.5, y_m = 23 },
          },
          attributes = { speed_tier = 2, size_tier = 1, magnet_tier = 3 },
          buffs = {
            speed_boots_ticks = 900,
            giantize_ticks = 0,
            vacuum_ticks = 0,
            golden_bell_ticks = 30,
            protection_ticks = 90,
            mud_slowed = true,
          },
          held_skill = "InkBomb",
          leaving = false,
        },
        {
          entity_id = 2,
          kind = "npc",
          color_index = 12,
          x_m = 99,
          y_m = -99,
          heading_rad = -3.0,
          score = 10,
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
          leaving = true,
        },
      },
      pickups = {
        { entity_id = 10, pickup_kind = "Food5", x_m = 12.5, y_m = -3.5, pool = "natural" },
        {
          entity_id = 11,
          pickup_kind = "Food10",
          x_m = 13,
          y_m = -4,
          pool = "drop",
          expires_in_ticks = 1800,
          cooldown_entity_id = 1,
          cooldown_ticks = 30,
        },
      },
      placed = {
        {
          entity_id = 20,
          kind = "MudSwamp",
          owner_id = 1,
          color_index = 3,
          x_m = 10,
          y_m = 10,
          radius_m = 10,
          remaining_ticks = 900,
          activation_ticks = 12,
        },
        {
          entity_id = 21,
          kind = "AutoTurret",
          owner_id = 1,
          color_index = 3,
          x_m = 11,
          y_m = 10,
          radius_m = 10,
          remaining_ticks = 800,
          activation_ticks = 0,
          cooldown_ticks = 4,
        },
        {
          entity_id = 22,
          kind = "DisguiseMine",
          owner_id = 2,
          color_index = 12,
          x_m = 11,
          y_m = 9,
          radius_m = 0,
          remaining_ticks = 1700,
          activation_ticks = 0,
          disguise_as = "Food5",
        },
      },
      projectiles = {
        {
          entity_id = 30,
          kind = "InkBomb",
          owner_id = 1,
          x_m = 15,
          y_m = 10,
          target_x_m = 20,
          target_y_m = 10,
          radius_m = 5,
          remaining_ticks = 10,
        },
      },
      effects = {
        {
          entity_id = 40,
          kind = "FireRing",
          owner_id = 1,
          x_m = -50.5,
          y_m = 25.25,
          radius_m = 5,
          remaining_ticks = 9,
        },
        {
          entity_id = 41,
          kind = "ScalpelSlash",
          owner_id = 2,
          x_m = 99,
          y_m = -99,
          heading_rad = 1.0,
          length_m = 10,
          width_m = 2,
          remaining_ticks = 1,
        },
      },
      revive_waiting = {
        {
          entity_id = 50,
          account_id = "acc-50",
          remaining_ticks = 240,
          total_ticks = 300,
          session_revive_count = 2,
          death_x_m = 1,
          death_y_m = 2,
        },
      },
      local_player = {
        entity_id = 50,
        account_id = "acc-50",
        gold_beans = 120,
        paradise_coins = 300,
        lifetime_revive_count = 7,
        session_revive_count = 2,
        upgrades = { SNAKE_BODY = 2, SPEED = 5, SIZE = 3, MAGNET = 4, REVIVE_TIME_CARD = 1 },
        revive = {
          remaining_ticks = 240,
          total_ticks = 300,
          available_modes = { "free", "paradise_coin", "keep_revive" },
        },
      },
    })
    assert.are.same(message, round_trip(message))
  end)

  it("属性拾取计数快照与拾取事件字段严格编解码往返并拒绝越界计数", function()
    local snapshot = Protocol.new_message(Protocol.MESSAGE_TYPES.SNAPSHOT, 12, {
      tick = 120,
      snakes = {
        {
          entity_id = 1,
          kind = "player",
          color_index = 3,
          x_m = 0,
          y_m = 0,
          heading_rad = 0,
          score = 10,
          segments = {},
          attributes = { speed_tier = 3, size_tier = 2, magnet_tier = 1 },
          stat_pickup_counts = { speed = 3, size = 2, magnet = 1 },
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
    })
    assert.are.same(snapshot, round_trip(snapshot))

    local event_message = Protocol.new_message(Protocol.MESSAGE_TYPES.EVENT, 13, {
      events = {
        {
          event_type = "pickup",
          tick = 121,
          entity_id = 1,
          pickup_id = 10,
          pickup_kind = "SpeedPickup",
          x_m = 0,
          y_m = 0,
          score_delta = 0,
          stat_pickup_count = 7,
        },
      },
    })
    assert.are.same(event_message, round_trip(event_message))

    snapshot.snakes[1].stat_pickup_counts = { speed = -1, size = 0, magnet = 0 }
    local encoded, err = Protocol.encode(snapshot)
    assert.is_nil(encoded)
    assert.are.equal(Protocol.ERRORS.INVALID_FIELD, err)

    event_message.events[1].stat_pickup_count = -1
    encoded, err = Protocol.encode(event_message)
    assert.is_nil(encoded)
    assert.are.equal(Protocol.ERRORS.INVALID_FIELD, err)
  end)

  it("领域事件消息覆盖出生、拾取、技能、阵亡、击杀、掉落、复活、购买、榜单增量与 GM 注入", function()
    local message = Protocol.new_message(Protocol.MESSAGE_TYPES.EVENT, 11, {
      events = {
        {
          event_type = "spawn",
          tick = 100,
          entity_id = 1,
          kind = "player",
          account_id = "acc-1",
          color_index = 3,
          x_m = -50,
          y_m = 25,
          heading_rad = 0.5,
          protection_ticks = 90,
        },
        {
          event_type = "pickup",
          tick = 101,
          entity_id = 1,
          pickup_id = 10,
          pickup_kind = "Food5",
          x_m = 12.5,
          y_m = -3.5,
          score_delta = 5,
        },
        {
          event_type = "skill_cast",
          tick = 102,
          entity_id = 1,
          skill = "InkBomb",
          x_m = -50,
          y_m = 25,
          heading_rad = 0.5,
          target_x_m = 20,
          target_y_m = 10,
          radius_m = 5,
          duration_ticks = 18,
          length_m = 10,
          width_m = 2,
        },
        {
          event_type = "skill_hit",
          tick = 103,
          entity_id = 1,
          victim_id = 2,
          skill = "Scalpel",
          x_m = 10,
          y_m = 20,
          score_delta = -10,
        },
        {
          event_type = "skill_expire",
          tick = 104,
          entity_id = 1,
          skill = "GoldenBell",
          x_m = 0,
          y_m = 0,
        },
        {
          event_type = "death",
          tick = 105,
          entity_id = 2,
          cause = "snake_body",
          killer_id = 1,
          x_m = 1,
          y_m = 1,
        },
        {
          event_type = "kill",
          tick = 105,
          killer_id = 1,
          victim_id = 2,
          cause = "snake_body",
        },
        {
          event_type = "drop",
          tick = 106,
          pickup_id = 60,
          pickup_kind = "Food10",
          x_m = 2,
          y_m = 3,
          source_entity_id = 2,
        },
        {
          event_type = "revive",
          tick = 107,
          entity_id = 50,
          account_id = "acc-50",
          mode = "keep_revive",
          x_m = 0,
          y_m = 0,
          heading_rad = 1.0,
          protection_ticks = 90,
          score = 40,
          session_revive_count = 3,
          lifetime_revive_count = 8,
        },
        {
          event_type = "purchase_result",
          tick = 108,
          entity_id = 50,
          account_id = "acc-50",
          request_id = "buy-1",
          product = "REVIVE_TIME_CARD",
          ok = true,
          level = 2,
          max_level = 12,
        },
        {
          event_type = "leaderboard_delta",
          tick = 109,
          board = "revives",
          account_id = "acc-50",
          delta = 1,
        },
        {
          event_type = "gm_inject",
          tick = 110,
          action = "set_score",
          entity_id = 1,
          x_m = 0,
          y_m = 0,
          value = 100,
          text = "GM",
        },
      },
    })
    assert.are.same(message, round_trip(message))
  end)

  it("事件消息拒绝未知事件类型、空事件列表与缺失字段", function()
    local unknown = Protocol.new_message(Protocol.MESSAGE_TYPES.EVENT, 1, {
      events = { { event_type = "explode_everything", tick = 1 } },
    })
    local encoded, err = Protocol.encode(unknown)
    assert.is_nil(encoded)
    assert.are.equal(Protocol.ERRORS.INVALID_FIELD, err)

    local missing = Protocol.new_message(Protocol.MESSAGE_TYPES.EVENT, 2, {
      events = { { event_type = "kill", tick = 1, killer_id = 1 } },
    })
    encoded, err = Protocol.encode(missing)
    assert.is_nil(encoded)
    assert.are.equal(Protocol.ERRORS.MISSING_FIELD, err)

    local empty = Protocol.new_message(Protocol.MESSAGE_TYPES.EVENT, 3, { events = {} })
    encoded, err = Protocol.encode(empty)
    assert.is_nil(encoded)
    assert.are.equal(Protocol.ERRORS.INVALID_FIELD, err)
  end)

  it("复活倒计时与复活结果消息可编解码往返", function()
    local countdown = Protocol.new_message(Protocol.MESSAGE_TYPES.REVIVE_COUNTDOWN, 20, {
      entity_id = 50,
      account_id = "acc-50",
      remaining_ticks = 240,
      total_ticks = 300,
      session_revive_count = 2,
      available_modes = { "free", "keep_revive" },
      death_x_m = 1,
      death_y_m = 2,
    })
    assert.are.same(countdown, round_trip(countdown))

    local failed = Protocol.new_message(Protocol.MESSAGE_TYPES.REVIVE_RESULT, 21, {
      request_id = "rev-1",
      entity_id = 50,
      account_id = "acc-50",
      mode = "paradise_coin",
      ok = false,
      reason = "insufficient_funds",
    })
    assert.are.same(failed, round_trip(failed))

    local succeeded = Protocol.new_message(Protocol.MESSAGE_TYPES.REVIVE_RESULT, 22, {
      request_id = "rev-2",
      entity_id = 50,
      mode = "free",
      ok = true,
    })
    assert.are.same(succeeded, round_trip(succeeded))
  end)

  it("商城购买结果回执保留扣费、等级、限购与减时卡倒计时刷新字段", function()
    local success = Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_RESULT, 22, {
      request_id = "buy-1",
      entity_id = 50,
      account_id = "acc-50",
      product = "REVIVE_TIME_CARD",
      ok = true,
      level = 2,
      max_level = 12,
      cost = 5,
      currency = "gold_beans",
      balance = 115,
      revive_remaining_ticks = 120,
    })
    assert.are.same(success, round_trip(success))

    local failure = Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_RESULT, 23, {
      request_id = "buy-2",
      entity_id = 50,
      product = "SNAKE_BODY",
      ok = false,
      reason = "max_level",
      level = 20,
      max_level = 20,
      cost = 0,
      currency = "gold_beans",
      balance = 115,
    })
    assert.are.same(failure, round_trip(failure))
  end)

  it("榜单数据消息覆盖人屠榜与复活榜并保留数据版本、名次与数值", function()
    local message = Protocol.new_message(Protocol.MESSAGE_TYPES.LEADERBOARD, 23, {
      board = "kills",
      data_version = 42,
      entries = {
        { rank = 1, account_id = "acc-1", value = 12 },
        { rank = 2, account_id = "acc-2", value = 7 },
      },
    })
    assert.are.same(message, round_trip(message))

    local revives = Protocol.new_message(Protocol.MESSAGE_TYPES.LEADERBOARD, 24, {
      board = "revives",
      data_version = 43,
      entries = {},
    })
    assert.are.same(revives, round_trip(revives))

    local bad = Protocol.new_message(Protocol.MESSAGE_TYPES.LEADERBOARD, 25, {
      board = "contribution",
      data_version = 1,
      entries = {},
    })
    local encoded, err = Protocol.encode(bad)
    assert.is_nil(encoded)
    assert.are.equal(Protocol.ERRORS.INVALID_FIELD, err)
  end)

  it("解码拒绝版本不匹配、未知通道、未知类型与通道错配", function()
    local enter_wire = encode_ok(Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "r1",
    }))
    local wrong_version = enter_wire:gsub('"version":2', '"version":3', 1)
    local decoded, err = Protocol.decode(wrong_version)
    assert.is_nil(decoded)
    assert.are.equal(Protocol.ERRORS.VERSION_MISMATCH, err)

    local cases = {
      {
        '{"version":2,"channel":"snake:unknown","type":"enter_room","seq":1,"request_id":"r"}',
        Protocol.ERRORS.UNKNOWN_CHANNEL,
      },
      {
        '{"version":2,"channel":"snake:command","type":"not_a_message","seq":1}',
        Protocol.ERRORS.UNKNOWN_TYPE,
      },
      {
        '{"version":2,"channel":"snake:snapshot","type":"enter_room","seq":1,"request_id":"r"}',
        Protocol.ERRORS.CHANNEL_MISMATCH,
      },
      {
        '{"version":2,"channel":"snake:command","seq":1,"request_id":"r"}',
        Protocol.ERRORS.MISSING_FIELD,
      },
      {
        '{"version":2,"type":"enter_room","seq":1,"request_id":"r"}',
        Protocol.ERRORS.MISSING_FIELD,
      },
      {
        '{"version":2,"channel":"snake:command","type":"enter_room","request_id":"r"}',
        Protocol.ERRORS.MISSING_FIELD,
      },
      {
        '{"version":"2","channel":"snake:command","type":"enter_room","seq":1,"request_id":"r"}',
        Protocol.ERRORS.INVALID_FIELD,
      },
      {
        '{"channel":"snake:command","type":"enter_room","seq":1,"request_id":"r"}',
        Protocol.ERRORS.MISSING_FIELD,
      },
    }
    for _, case in ipairs(cases) do
      decoded, err = Protocol.decode(case[1])
      assert.is_nil(decoded)
      assert.are.equal(case[2], err, case[1])
    end
  end)

  it("解码拒绝缺字段、未知字段、错误类型与显式 null", function()
    local cases = {
      {
        '{"version":2,"channel":"snake:command","type":"select_color","seq":1,"request_id":"r"}',
        Protocol.ERRORS.MISSING_FIELD,
      },
      {
        '{"version":2,"channel":"snake:command","type":"enter_room","seq":1,"request_id":"r","extra":1}',
        Protocol.ERRORS.UNKNOWN_FIELD,
      },
      {
        '{"version":2,"channel":"snake:command","type":"enter_room","seq":1,"request_id":123}',
        Protocol.ERRORS.INVALID_FIELD,
      },
      {
        '{"version":2,"channel":"snake:command","type":"enter_room","seq":1,"request_id":null}',
        Protocol.ERRORS.INVALID_FIELD,
      },
      {
        '{"version":2,"channel":"snake:command","type":"select_color","seq":1,"request_id":"r","color_index":"3"}',
        Protocol.ERRORS.INVALID_FIELD,
      },
      {
        '{"version":2,"channel":"snake:command","type":"direction_input","seq":1,"direction_x":1}',
        Protocol.ERRORS.MISSING_FIELD,
      },
    }
    for _, case in ipairs(cases) do
      local decoded, err = Protocol.decode(case[1])
      assert.is_nil(decoded)
      assert.are.equal(case[2], err, case[1])
    end
  end)

  it("解码在原始线格式上钳制坐标、归一化角度并拒绝非有限数值", function()
    local raw = '{"version":2,"channel":"snake:command","type":"gm_command","seq":1,'
      .. '"request_id":"gm","action":"spawn","x_m":250.5,"y_m":-250.5}'
    local decoded, err = Protocol.decode(raw)
    assert.is_nil(err, tostring(err))
    assert.are.equal(Protocol.LIMITS.ARENA_MAX_M, decoded.x_m)
    assert.are.equal(Protocol.LIMITS.ARENA_MIN_M, decoded.y_m)

    local event = Protocol.new_message(Protocol.MESSAGE_TYPES.EVENT, 1, {
      events = {
        {
          event_type = "skill_cast",
          tick = 1,
          entity_id = 1,
          skill = "Scalpel",
          x_m = 0,
          y_m = 0,
          heading_rad = 3 * math.pi + 0.5,
        },
      },
    })
    local normalized = round_trip(event)
    assert.is_number(normalized.events[1].heading_rad)
    assert.is_near(-math.pi + 0.5, normalized.events[1].heading_rad, 1e-12)
    assert.are.equal(
      '{"version":2,"channel":"snake:event","type":"event","seq":1,"events":[{"event_type":"skill_cast","tick":1,"entity_id":1,"skill":"Scalpel","x_m":0,"y_m":0,"heading_rad":-2.641592653589793}]}',
      encode_ok(event)
    )

    local raw_skill_cast = '{"version":2,"channel":"snake:event","type":"event","seq":2,'
      .. '"events":[{"event_type":"skill_cast","tick":3,"entity_id":1,"skill":"Scalpel",'
      .. '"x_m":0,"y_m":0,"heading_rad":4}]}'
    local raw_decoded = decode_ok(raw_skill_cast)
    local raw_heading = raw_decoded.events[1].heading_rad
    assert.is_number(raw_heading)
    assert.is_near(4 - 2 * math.pi, raw_heading, 1e-12)

    local nan = Protocol.new_message(Protocol.MESSAGE_TYPES.DIRECTION_INPUT, 1, {
      direction_x = 0 / 0,
      direction_y = 0,
    })
    local encoded, encode_err = Protocol.encode(nan)
    assert.is_nil(encoded)
    assert.are.equal(Protocol.ERRORS.INVALID_FIELD, encode_err)

    local infinity = Protocol.new_message(Protocol.MESSAGE_TYPES.DIRECTION_INPUT, 2, {
      direction_x = math.huge,
      direction_y = 0,
    })
    encoded, encode_err = Protocol.encode(infinity)
    assert.is_nil(encoded)
    assert.are.equal(Protocol.ERRORS.INVALID_FIELD, encode_err)
  end)

  it("解码对畸形 JSON、超长负载、过深嵌套与任意非字符串输入安全拒绝不抛错", function()
    local malformed = {
      "",
      "not json",
      "{",
      '{"version":2,"channel":"snake:command","type":"enter_room","seq":1,"request_id":"r"}x',
      '{"version":2,"version":2,"channel":"snake:command","type":"enter_room","seq":1,"request_id":"r"}',
      '{"version":2,"channel":"snake:command","type":"enter_room","seq":1,"request_id":"bad\nraw"}',
      '{"version":2,"channel":"snake:command","type":"enter_room","seq":1,"request_id":"\\u12"}',
      '{"version":NaN}',
      "[",
    }
    for _, payload in ipairs(malformed) do
      local ok, decoded, err = pcall(Protocol.decode, payload)
      assert.is_true(ok)
      assert.is_nil(decoded)
      assert.are.equal(Protocol.ERRORS.MALFORMED_WIRE, err, payload)
    end

    for _, value in ipairs({ 123, true, {}, "[]", "true" }) do
      local ok, decoded, err = pcall(Protocol.decode, value)
      assert.is_true(ok)
      assert.is_nil(decoded)
      assert.is_not_nil(err)
    end

    local oversized = string.rep(" ", Protocol.LIMITS.MAX_WIRE_BYTES + 1)
    local decoded, err = Protocol.decode(oversized)
    assert.is_nil(decoded)
    assert.are.equal(Protocol.ERRORS.MESSAGE_TOO_LARGE, err)

    decoded, err = Protocol.decode('{"version":2e999}')
    assert.is_nil(decoded)
    assert.are.equal(Protocol.ERRORS.MALFORMED_WIRE, err)

    local function depth_envelope(nesting)
      return '{"version":2,"channel":"snake:command","type":"enter_room","seq":1,'
        .. '"request_id":"depth-ctrl","extra":'
        .. string.rep("[", nesting) .. string.rep("]", nesting) .. "}"
    end
    local shallow, shallow_err = Protocol.decode(depth_envelope(Protocol.LIMITS.MAX_JSON_DEPTH))
    assert.is_nil(shallow)
    assert.are.equal(Protocol.ERRORS.UNKNOWN_FIELD, shallow_err)

    local ok, deep, deep_err = pcall(
      Protocol.decode, depth_envelope(Protocol.LIMITS.MAX_JSON_DEPTH + 1)
    )
    assert.is_true(ok)
    assert.is_nil(deep)
    assert.are.equal(Protocol.ERRORS.MALFORMED_WIRE, deep_err)
  end)

  it("GM 文本长度边界覆盖省略、1/128 字节正例与 0/129 字节负例", function()
    local function gm_with_text(text, has_text)
      local fields = {
        request_id = "gm-text-limit",
        action = "notify",
        target_id = 2,
      }
      if has_text then
        fields.text = text
      end
      return Protocol.new_message(Protocol.MESSAGE_TYPES.GM_COMMAND, 1, fields)
    end

    local omitted = round_trip(gm_with_text(nil, false))
    assert.is_nil(omitted.text)
    for _, text in ipairs({ string.rep("a", 1), string.rep("a", 128), string.rep("中", 42) .. "ab" }) do
      local decoded = round_trip(gm_with_text(text, true))
      assert.are.equal(text, decoded.text)
    end

    for _, length in ipairs({ 0, 129 }) do
      local message = gm_with_text(string.rep("a", length), true)
      local encoded, encode_err = Protocol.encode(message)
      assert.is_nil(encoded)
      assert.are.equal(Protocol.ERRORS.INVALID_FIELD, encode_err)

      local raw = '{"version":2,"channel":"snake:command","type":"gm_command","seq":1,'
        .. '"request_id":"gm-text-limit","action":"notify","text":"'
        .. string.rep("a", length) .. '"}'
      local decoded, decode_err = Protocol.decode(raw)
      assert.is_nil(decoded)
      assert.are.equal(Protocol.ERRORS.INVALID_FIELD, decode_err)
    end
  end)

  it("字符串字段的转义、中文与 Unicode 码点可安全往返", function()
    local text = '引号" 反斜杠\\ 换行\n 制表\t 中文'
    local message = Protocol.new_message(Protocol.MESSAGE_TYPES.GM_COMMAND, 1, {
      request_id = "gm-text",
      action = "notify",
      text = text,
    })
    assert.are.same(message, round_trip(message))

    local raw = '{"version":2,"channel":"snake:command","type":"gm_command","seq":1,'
      .. '"request_id":"gm-unicode","action":"notify","text":"\\u4e2d\\u6587\\ud83d\\ude00"}'
    local decoded, err = Protocol.decode(raw)
    assert.is_nil(err, tostring(err))
    assert.are.equal("中文😀", decoded.text)
  end)

  it("消息构造器拒绝未知类型、保留字段覆盖与非表字段集合", function()
    local message, err = Protocol.new_message("unknown_type", 1, {})
    assert.is_nil(message)
    assert.are.equal(Protocol.ERRORS.UNKNOWN_TYPE, err)

    message, err = Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      version = 99,
      request_id = "r",
    })
    assert.is_nil(message)
    assert.are.equal(Protocol.ERRORS.INVALID_FIELD, err)

    message, err = Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, "bad")
    assert.is_nil(message)
    assert.are.equal(Protocol.ERRORS.INVALID_PAYLOAD, err)
  end)

  it("指令网关按类型限频并按 tick 确定性恢复额度", function()
    local gate = Protocol.CommandGate.new()
    local function direction(seq)
      return Protocol.new_message(Protocol.MESSAGE_TYPES.DIRECTION_INPUT, seq, {
        direction_x = 1,
        direction_y = 0,
      })
    end

    assert.are.equal(Protocol.VERDICTS.ACCEPT, gate:check("acc-1", direction(1), 0))
    assert.are.equal(Protocol.VERDICTS.ACCEPT, gate:check("acc-1", direction(2), 0))
    local verdict, wait_ticks = gate:check("acc-1", direction(3), 0)
    assert.are.equal(Protocol.VERDICTS.RATE_LIMITED, verdict)
    assert.are.equal(1, wait_ticks)

    assert.are.equal(Protocol.VERDICTS.ACCEPT, gate:check("acc-1", direction(3), 1))
    verdict, wait_ticks = gate:check("acc-1", direction(4), 1)
    assert.are.equal(Protocol.VERDICTS.RATE_LIMITED, verdict)
    assert.are.equal(1, wait_ticks)
    assert.are.equal(Protocol.VERDICTS.ACCEPT, gate:check("acc-1", direction(4), 2))

    local custom = Protocol.CommandGate.new({
      limits = {
        [Protocol.MESSAGE_TYPES.DIRECTION_INPUT] = { capacity = 1, refill_ticks = 5 },
      },
    })
    assert.are.equal(Protocol.VERDICTS.ACCEPT, custom:check("acc-2", direction(1), 10))
    verdict, wait_ticks = custom:check("acc-2", direction(2), 14)
    assert.are.equal(Protocol.VERDICTS.RATE_LIMITED, verdict)
    assert.are.equal(1, wait_ticks)
    assert.are.equal(Protocol.VERDICTS.ACCEPT, custom:check("acc-2", direction(2), 15))
  end)

  it("重复请求 ID 返回幂等重复且不占限频额度，异类复用判冲突", function()
    local gate = Protocol.CommandGate.new()
    local function purchase(seq, request_id, product)
      return Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, seq, {
        request_id = request_id,
        product = product,
      })
    end

    local first = purchase(1, "buy-1", "SNAKE_BODY")
    assert.are.equal(Protocol.VERDICTS.ACCEPT, gate:check("acc-1", first, 0))
    assert.are.equal(Protocol.VERDICTS.DUPLICATE, gate:check("acc-1", first, 0))
    assert.are.equal(
      Protocol.VERDICTS.DUPLICATE,
      gate:check("acc-1", purchase(2, "buy-1", "SNAKE_BODY"), 0)
    )

    local conflict = Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 3, {
      request_id = "buy-1",
      mode = "free",
    })
    assert.are.equal(Protocol.VERDICTS.REQUEST_ID_CONFLICT, gate:check("acc-1", conflict, 0))

    assert.are.equal(Protocol.VERDICTS.ACCEPT, gate:check("acc-1", purchase(4, "buy-2", "SPEED"), 0))
    local verdict = gate:check("acc-1", purchase(5, "buy-3", "SIZE"), 0)
    assert.are.equal(Protocol.VERDICTS.RATE_LIMITED, verdict)
    assert.are.equal(Protocol.VERDICTS.DUPLICATE, gate:check("acc-1", first, 0))
  end)

  it("指令网关要求序号单调递增并把重复或倒退序号判为过期", function()
    local gate = Protocol.CommandGate.new()
    local function enter(seq, request_id)
      return Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, seq, {
        request_id = request_id,
      })
    end

    assert.are.equal(Protocol.VERDICTS.ACCEPT, gate:check("acc-1", enter(5, "enter-1"), 0))
    assert.are.equal(Protocol.VERDICTS.STALE_SEQUENCE, gate:check("acc-1", enter(5, "enter-2"), 0))
    assert.are.equal(Protocol.VERDICTS.STALE_SEQUENCE, gate:check("acc-1", enter(4, "enter-3"), 0))
    assert.are.equal(Protocol.VERDICTS.ACCEPT, gate:check("acc-1", enter(6, "enter-4"), 0))
    assert.are.equal(Protocol.VERDICTS.DUPLICATE, gate:check("acc-1", enter(1, "enter-1"), 0))

    local input = Protocol.new_message(Protocol.MESSAGE_TYPES.DIRECTION_INPUT, 7, {
      direction_x = 0,
      direction_y = 1,
    })
    assert.are.equal(Protocol.VERDICTS.ACCEPT, gate:check("acc-1", input, 0))
    assert.are.equal(Protocol.VERDICTS.STALE_SEQUENCE, gate:check("acc-1", input, 0))
  end)

  it("指令网关拒绝非法输入并按客户端隔离与遗忘幂等状态", function()
    local gate = Protocol.CommandGate.new()
    local enter = Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
      request_id = "same-request",
    })
    local snapshot = Protocol.new_message(Protocol.MESSAGE_TYPES.SNAPSHOT, 1, {
      tick = 0,
      snakes = {},
      pickups = {},
      placed = {},
      projectiles = {},
      effects = {},
      revive_waiting = {},
    })
    local missing_request = Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 1, {
      product = "SIZE",
    })

    assert.are.equal(Protocol.VERDICTS.INVALID_MESSAGE, gate:check(nil, enter, 0))
    assert.are.equal(Protocol.VERDICTS.INVALID_MESSAGE, gate:check("acc-1", snapshot, 0))
    assert.are.equal(Protocol.VERDICTS.INVALID_MESSAGE, gate:check("acc-1", missing_request, 0))
    assert.are.equal(Protocol.VERDICTS.INVALID_MESSAGE, gate:check("acc-1", enter, -1))
    assert.are.equal(Protocol.VERDICTS.INVALID_MESSAGE, gate:check({}, enter, 0))

    assert.are.equal(Protocol.VERDICTS.ACCEPT, gate:check("acc-1", enter, 0))
    assert.are.equal(Protocol.VERDICTS.ACCEPT, gate:check("acc-2", enter, 0))
    gate:forget("acc-1")
    assert.are.equal(Protocol.VERDICTS.ACCEPT, gate:check("acc-1", enter, 0))
  end)

  it("实体 ID 上界与集合容量越界被拒绝，快照拒绝内部结构字段", function()
    local bad_id = Protocol.new_message(Protocol.MESSAGE_TYPES.GM_COMMAND, 1, {
      request_id = "gm-overflow",
      action = "kill",
      target_id = Protocol.LIMITS.MAX_ENTITY_ID + 1,
    })
    local encoded, err = Protocol.encode(bad_id)
    assert.is_nil(encoded)
    assert.are.equal(Protocol.ERRORS.INVALID_FIELD, err)

    local entries = {}
    for i = 1, Protocol.LIMITS.MAX_LEADERBOARD_ENTRIES + 1 do
      entries[i] = { rank = i, account_id = "acc-" .. tostring(i), value = i }
    end
    local too_many = Protocol.new_message(Protocol.MESSAGE_TYPES.LEADERBOARD, 1, {
      board = "kills",
      data_version = 1,
      entries = entries,
    })
    encoded, err = Protocol.encode(too_many)
    assert.is_nil(encoded)
    assert.are.equal(Protocol.ERRORS.INVALID_FIELD, err)

    local segments = {}
    for i = 1, Protocol.LIMITS.MAX_SEGMENTS + 1 do
      segments[i] = { x_m = 0, y_m = 0 }
    end
    local too_many_segments = Protocol.new_message(Protocol.MESSAGE_TYPES.SNAPSHOT, 1, {
      tick = 0,
      snakes = {
        {
          entity_id = 1,
          kind = "npc",
          color_index = 1,
          x_m = 0,
          y_m = 0,
          heading_rad = 0,
          score = 10,
          segments = segments,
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
    })
    encoded, err = Protocol.encode(too_many_segments)
    assert.is_nil(encoded)
    assert.are.equal(Protocol.ERRORS.INVALID_FIELD, err)

    local leaked = Protocol.new_message(Protocol.MESSAGE_TYPES.SNAPSHOT, 1, {
      tick = 0,
      snakes = {},
      pickups = {},
      placed = {},
      projectiles = {},
      effects = {},
      revive_waiting = {},
      internal_entity_pool = {},
    })
    encoded, err = Protocol.encode(leaked)
    assert.is_nil(encoded)
    assert.are.equal(Protocol.ERRORS.UNKNOWN_FIELD, err)
  end)

  it("公开协议常量表为隔离副本，外部修改不污染内部编解码与限频", function()
    local original_channel = Protocol.CHANNELS.COMMAND
    local original_max_entity = Protocol.LIMITS.MAX_ENTITY_ID
    local original_max_seq = Protocol.LIMITS.MAX_SEQ
    local rate_key = Protocol.MESSAGE_TYPES.DIRECTION_INPUT
    local original_capacity = Protocol.RATE_LIMITS[rate_key].capacity
    local ok, failure = pcall(function()
      Protocol.CHANNELS.COMMAND = "hacked"
      Protocol.LIMITS.MAX_ENTITY_ID = 1
      Protocol.LIMITS.MAX_SEQ = 1
      Protocol.RATE_LIMITS[rate_key].capacity = 99

      local enter = round_trip(Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
        request_id = "isolated-1",
      }))
      assert.are.equal(original_channel, enter.channel)

      local gm = round_trip(Protocol.new_message(Protocol.MESSAGE_TYPES.GM_COMMAND, 2, {
        request_id = "isolated-2",
        action = "kill",
        target_id = 2,
      }))
      assert.are.equal(2, gm.target_id)

      local seq_two = round_trip(Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 2, {
        request_id = "isolated-seq-2",
      }))
      assert.are.equal(2, seq_two.seq)

      local gate = Protocol.CommandGate.new()
      assert.are.equal(Protocol.VERDICTS.ACCEPT, gate:check("acc-1", Protocol.new_message(
        rate_key, 1, { direction_x = 0, direction_y = 1 }
      ), 0))
      assert.are.equal(Protocol.VERDICTS.ACCEPT, gate:check("acc-1", Protocol.new_message(
        rate_key, 2, { direction_x = 0, direction_y = 1 }
      ), 0))
      assert.are.equal(Protocol.VERDICTS.RATE_LIMITED, gate:check("acc-1", Protocol.new_message(
        rate_key, 3, { direction_x = 0, direction_y = 1 }
      ), 0))
    end)
    Protocol.CHANNELS.COMMAND = original_channel
    Protocol.LIMITS.MAX_ENTITY_ID = original_max_entity
    Protocol.LIMITS.MAX_SEQ = original_max_seq
    Protocol.RATE_LIMITS[rate_key].capacity = original_capacity
    assert.is_true(ok, tostring(failure))
  end)

  it("协议边界与枚举同内核配置真源保持一致", function()
    local Kernel = require("common.arena_rules.api")
    assert.are.equal(Kernel.Config.ARENA.WIDTH_M, Protocol.LIMITS.ARENA_HALF_EXTENT_M * 2)
    assert.are.equal(Kernel.Config.ARENA.HEIGHT_M, Protocol.LIMITS.ARENA_HALF_EXTENT_M * 2)
    assert.are.equal(Kernel.Config.PALETTE.COLOR_COUNT, Protocol.LIMITS.MAX_COLOR_INDEX)
    assert.are.equal(Kernel.Config.ATTRIBUTES.SPEED.MAX_BASE_TIERS, Protocol.LIMITS.MAX_TIER)
  end)

  it("协议 v2 编码字节基线与传输信封版本校验保持不变", function()
    assert.are.equal(2, Protocol.VERSION)
    assert.are.equal(10, Protocol.SNAPSHOT.BROADCAST_HZ)
    assert.are.equal(3, Protocol.SNAPSHOT.INTERVAL_TICKS)
    assert.is_true(Protocol.SNAPSHOT.CLIP_ENABLED)
    assert.are.equal(50, Protocol.SNAPSHOT.CLIP_RADIUS_M)
    assert.are.equal(3, Protocol.SNAPSHOT.POSITION_DECIMALS)

    local cases = {
      {
        message = Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
          request_id = "golden-enter-1",
        }),
        expected = '{"version":2,"channel":"snake:command","type":"enter_room","seq":1,"request_id":"golden-enter-1"}',
      },
      {
        message = Protocol.new_message(Protocol.MESSAGE_TYPES.DIRECTION_INPUT, 8, {
          direction_x = 0.25,
          direction_y = -0.75,
        }),
        expected = '{"version":2,"channel":"snake:command","type":"direction_input","seq":8,"direction_x":0.25,"direction_y":-0.75}',
      },
      {
        message = Protocol.new_message(Protocol.MESSAGE_TYPES.LEADERBOARD, 9, {
          board = "revives",
          data_version = 3,
          entries = {
            { rank = 1, account_id = "acc-1", value = 9 },
            { rank = 2, account_id = "acc-2", value = 4 },
          },
        }),
        expected = '{"version":2,"channel":"snake:leaderboard","type":"leaderboard","seq":9,"board":"revives","data_version":3,"entries":[{"rank":1,"account_id":"acc-1","value":9},{"rank":2,"account_id":"acc-2","value":4}]}',
      },
      {
        message = Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, 2, {
          request_id = "golden-buy-1",
          product = Protocol.UPGRADES.SNAKE_BODY,
        }),
        expected = '{"version":2,"channel":"snake:command","type":"purchase_request","seq":2,"request_id":"golden-buy-1","product":"SNAKE_BODY"}',
      },
      {
        message = Protocol.new_message(Protocol.MESSAGE_TYPES.REVIVE_RESULT, 3, {
          request_id = "golden-revive-1",
          entity_id = 7,
          account_id = "acc-1",
          mode = Protocol.REVIVE_MODES.FREE,
          ok = false,
          reason = Protocol.REJECTION_REASONS.INVALID_STATE,
        }),
        expected = '{"version":2,"channel":"snake:revive","type":"revive_result","seq":3,"request_id":"golden-revive-1","entity_id":7,"account_id":"acc-1","mode":"free","ok":false,"reason":"invalid_state"}',
      },
      {
        message = Protocol.new_message(Protocol.MESSAGE_TYPES.EVENT, 4, {
          events = {
            {
              event_type = Protocol.EVENT_TYPES.GM_INJECT,
              tick = 12,
              action = "ping",
              text = "ok",
            },
          },
        }),
        expected = '{"version":2,"channel":"snake:event","type":"event","seq":4,"events":[{"event_type":"gm_inject","tick":12,"action":"ping","text":"ok"}]}',
      },
    }

    for _, entry in ipairs(cases) do
      local wire = encode_ok(entry.message)
      assert.are.equal(entry.expected, wire)
      assert.are.equal(wire, encode_ok(entry.message))
      local envelope, wrap_err = Protocol.wrap_wire(wire)
      assert.is_nil(wrap_err)
      assert.are.same({ version = 2, wire = wire }, envelope)
      local direct_envelope, env_err = Protocol.encode_envelope(entry.message)
      assert.is_nil(env_err)
      assert.are.same(envelope, direct_envelope)
      local unwrapped, unwrap_err = Protocol.unwrap_payload(envelope)
      assert.is_nil(unwrap_err)
      assert.are.equal(wire, unwrapped)
      local decoded = decode_ok(envelope)
      assert.are.equal(wire, encode_ok(decoded))
    end

    local sample_wire = cases[1].expected
    local bad_version, version_err = Protocol.decode_payload({
      version = Protocol.VERSION + 1,
      wire = sample_wire,
    })
    assert.is_nil(bad_version)
    assert.are.equal(Protocol.ERRORS.VERSION_MISMATCH, version_err)

    local missing_version, missing_err = Protocol.unwrap_payload({ wire = sample_wire })
    assert.is_nil(missing_version)
    assert.are.equal(Protocol.ERRORS.MISSING_FIELD, missing_err)

    local unknown_field, unknown_err = Protocol.unwrap_payload({
      version = Protocol.VERSION,
      wire = sample_wire,
      extra = true,
    })
    assert.is_nil(unknown_field)
    assert.are.equal(Protocol.ERRORS.UNKNOWN_FIELD, unknown_err)

    local non_string_wire, wire_err = Protocol.unwrap_payload({
      version = Protocol.VERSION,
      wire = 42,
    })
    assert.is_nil(non_string_wire)
    assert.are.equal(Protocol.ERRORS.INVALID_FIELD, wire_err)
  end)

  it("流式快照编码器保持三位小数定标、标准编码字节一致与递增序号复用隔离", function()
    local encoder = Protocol.SnapshotEncoder.new()

    encoder:begin(11, 6)
    local snake_row = encoder.snake_row
    snake_row.entity_id = 1
    snake_row.kind = Protocol.ENTITY_KINDS.PLAYER
    snake_row.account_id = "acc-1"
    snake_row.color_index = 4
    snake_row.x_m = 12.3456
    snake_row.y_m = -7.8904
    snake_row.heading_rad = 1.23456
    snake_row.score = 20
    snake_row.segments[1] = { x_m = 11.3456, y_m = -7.8904 }
    snake_row.segments[2] = { x_m = 10.3456, y_m = -7.8904 }
    snake_row.attributes.speed_tier = 1
    snake_row.attributes.size_tier = 0
    snake_row.attributes.magnet_tier = 2
    snake_row.stat_pickup_counts.speed = 1
    snake_row.stat_pickup_counts.size = 0
    snake_row.stat_pickup_counts.magnet = 2
    snake_row.buffs.speed_boots_ticks = 0
    snake_row.buffs.giantize_ticks = 0
    snake_row.buffs.vacuum_ticks = 0
    snake_row.buffs.golden_bell_ticks = 0
    snake_row.buffs.protection_ticks = 84
    snake_row.buffs.mud_slowed = false
    snake_row.held_skill = Protocol.SKILLS.INK_BOMB
    snake_row.leaving = false
    encoder:add_snake()
    encoder:end_snakes()
    encoder:end_pickups()
    encoder:end_placed()
    encoder:end_projectiles()
    encoder:end_effects()
    encoder:end_revive_waiting()

    local local_row = encoder.local_player_row
    local_row.entity_id = 1
    local_row.account_id = "acc-1"
    local_row.gold_beans = 80
    local_row.paradise_coins = 250
    local_row.lifetime_revive_count = 2
    local_row.session_revive_count = 0
    for _, upgrade_key in ipairs(UPGRADE_PRODUCTS) do
      local_row.upgrades[upgrade_key] = 0
      local_row.shop[upgrade_key].level = 0
      local_row.shop[upgrade_key].max_level = 20
      local_row.shop[upgrade_key].price_gold_beans = 5
      local_row.shop[upgrade_key].at_max_level = false
    end
    local_row.revive = nil
    encoder:add_local_player()
    local first_wire = encoder:finish()

    local first_decoded = decode_ok(first_wire)
    assert.are.equal(2, first_decoded.version)
    assert.are.equal(11, first_decoded.seq)
    assert.are.equal(6, first_decoded.tick)
    assert.are.equal(12.346, first_decoded.snakes[1].x_m)
    assert.are.equal(-7.89, first_decoded.snakes[1].y_m)
    assert.are.equal(1.235, first_decoded.snakes[1].heading_rad)
    assert.are.equal("acc-1", first_decoded.local_player.account_id)
    assert.are.equal(first_wire, encode_ok(first_decoded))

    encoder:begin(12, 9)
    encoder:end_snakes()
    encoder:end_pickups()
    encoder:end_placed()
    encoder:end_projectiles()
    encoder:end_effects()
    encoder:end_revive_waiting()
    local second_wire = encoder:finish()

    assert.are.equal(
      '{"version":2,"channel":"snake:snapshot","type":"snapshot","seq":12,"tick":9,"snakes":[],"pickups":[],"placed":[],"projectiles":[],"effects":[],"revive_waiting":[]}',
      second_wire
    )
    local second_decoded = decode_ok(second_wire)
    assert.are.equal(12, second_decoded.seq)
    assert.are.equal(9, second_decoded.tick)
    assert.are.equal(0, #second_decoded.snakes)
    assert.is_nil(second_decoded.local_player)
    assert.are.equal(second_wire, encode_ok(second_decoded))
  end)
end)
