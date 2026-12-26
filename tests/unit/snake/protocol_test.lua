local Protocol = require("common.arena_messages.api").Protocol
local H = require("tests.support.arena_test_helpers")

local T, E, V, L = Protocol.MESSAGE_TYPES, Protocol.ERRORS, Protocol.VERDICTS, Protocol.LIMITS
local SKILL_NAMES = {
  "InkBomb", "FireRing", "MudSwamp", "AutoTurret", "Scalpel",
  "GoldenBell", "Vacuum", "SpeedBoots", "Giantize", "DisguiseMine",
}
local REVIVE_MODES = { "free", "paradise_coin", "keep_revive" }
local UPGRADE_PRODUCTS = { "SNAKE_BODY", "SPEED", "SIZE", "MAGNET", "REVIVE_TIME_CARD" }
local new_msg = Protocol.new_message

local function encode_ok(msg)
  local wire, err = Protocol.encode(msg)
  assert.is_nil(err, tostring(err))
  assert.is_string(wire)
  return wire
end

local function decode_ok(wire)
  local msg, err = Protocol.decode(wire)
  assert.is_nil(err, tostring(err))
  assert.is_table(msg)
  return msg
end

local function assert_rt(msg)
  local dec = decode_ok(encode_ok(msg))
  assert.are.same(msg, dec)
  return dec
end

local function expect_err(fn, input, expected_err, label)
  local res, err = fn(input)
  assert.is_nil(res, label)
  assert.are.equal(expected_err, err, label)
end

-- 独立金样本拼装：仅拼接字面量信封头，不读取 Protocol 常量或被测编码器。
local function wv3(ch, mtype, seq, body)
  return string.format('{"version":3,"channel":"%s","type":"%s","seq":%d,%s}', ch or "snake:command", mtype, seq, body)
end

local function wsnap(seq, tick)
  return wv3("snake:snapshot", "snapshot", seq,
    '"tick":' .. tostring(tick) .. ',"snakes":[],"pickups":[],"placed":[],"projectiles":[],"effects":[]')
end

local function lb_golden(seq)
  return {
    board = "revives", data_version = 3,
    entries = { { rank = 1, account_id = "acc-1", value = 9 }, { rank = 2, account_id = "acc-2", value = 4 } },
  }, wv3("snake:leaderboard", "leaderboard", seq,
    '"board":"revives","data_version":3,"entries":'
      .. '[{"rank":1,"account_id":"acc-1","value":9},{"rank":2,"account_id":"acc-2","value":4}]')
end

local function verify_golden(msg, expected_wire, check_env, label)
  local wire = encode_ok(msg)
  assert.are.equal(expected_wire, wire, label)
  local dec = decode_ok(expected_wire)
  assert.are.same(msg, dec, label)
  assert.are.equal(expected_wire, encode_ok(dec), label)
  if check_env then
    assert.are.equal(wire, encode_ok(msg), label)
    local env, werr = Protocol.wrap_wire(wire)
    local denv, eerr = Protocol.encode_envelope(msg)
    local unwrapped, uerr = Protocol.unwrap_payload(env)
    assert.is_true(werr == nil and eerr == nil and uerr == nil, label)
    assert.are.same({ version = 3, wire = wire }, env, label)
    assert.are.same(env, denv, label)
    assert.are.equal(wire, unwrapped, label)
    assert.are.equal(wire, encode_ok(decode_ok(env)), label)
  end
end

local function check_gate(gate, steps)
  for _, s in ipairs(steps) do
    local verdict, wait_ticks = gate:check(s[1], s[2], s[3])
    assert.are.equal(s[4], verdict)
    if s[5] ~= nil then
      assert.are.equal(s[5], wait_ticks)
    end
  end
end

local function copy_into(dst, src)
  for k, v in pairs(src) do
    dst[k] = v
  end
end

local function dir_msg(seq, dx, dy)
  return new_msg(T.DIRECTION_INPUT, seq, { direction_x = dx or 1, direction_y = dy or 0 })
end

local function enter_msg(seq, req_id)
  return new_msg(T.ENTER_ROOM, seq, { request_id = req_id })
end

local function buy_msg(seq, req_id, prod)
  return new_msg(T.PURCHASE_REQUEST, seq, { request_id = req_id, product = prod })
end

local function mk_ev(etype, tick, extra)
  local row = { event_type = etype, tick = tick }
  copy_into(row, extra)
  return row
end

describe("双端协议与安全编解码", function()
  it("协议版本与通道契约向双端公开", function()
    assert.are.equal(3, Protocol.VERSION)
    H.assert_fields(Protocol.CHANNELS, {
      COMMAND = "snake:command", SNAPSHOT = "snake:snapshot", EVENT = "snake:event",
      REVIVE = "snake:revive", SHOP = "snake:shop", LEADERBOARD = "snake:leaderboard",
    })
  end)

  it("贡献榜与投币榜仅暴露平台默认能力元数据", function()
    H.assert_fields(Protocol.PLATFORM_LEADERBOARD_BOARDS, {
      CONTRIBUTION = { id = "contribution", source = "platform_default", self_hosted = false },
      COINS = { id = "coins", source = "platform_default", self_hosted = false },
    })
  end)

  it("十三种消息类型线名与公开常量、编码字节及原始报文解码一致", function()
    local lb_f, lb_w = lb_golden(13)
    for _, c in ipairs({
      { "enter_room", 1, { request_id = "lit-enter" }, wv3(nil, "enter_room", 1, '"request_id":"lit-enter"') },
      { "select_color", 2, { request_id = "lit-color", color_index = 3 },
        wv3(nil, "select_color", 2, '"request_id":"lit-color","color_index":3') },
      { "direction_input", 3, { direction_x = 0.25, direction_y = -0.75 },
        wv3(nil, "direction_input", 3, '"direction_x":0.25,"direction_y":-0.75') },
      { "cast_skill", 4, { request_id = "lit-cast", skill = "InkBomb" },
        wv3(nil, "cast_skill", 4, '"request_id":"lit-cast","skill":"InkBomb"') },
      { "choose_revive", 5, { request_id = "lit-revive", mode = "free" },
        wv3(nil, "choose_revive", 5, '"request_id":"lit-revive","mode":"free"') },
      { "purchase_request", 6, { request_id = "lit-buy", product = "SNAKE_BODY" },
        wv3(nil, "purchase_request", 6, '"request_id":"lit-buy","product":"SNAKE_BODY"') },
      { "gm_command", 7, { request_id = "lit-gm", action = "notify" },
        wv3(nil, "gm_command", 7, '"request_id":"lit-gm","action":"notify"') },
      { "snapshot", 8, { tick = 7, snakes = {}, pickups = {}, placed = {}, projectiles = {}, effects = {} },
        wsnap(8, 7) },
      { "event", 9, { events = { mk_ev("kill", 9, { killer_id = 1, victim_id = 2, cause = "wall" }) } },
        wv3("snake:event", "event", 9,
          '"events":[{"event_type":"kill","tick":9,"killer_id":1,"victim_id":2,"cause":"wall"}]') },
      { "revive_countdown", 10, {
        entity_id = 5, remaining_ticks = 10, total_ticks = 30, session_revive_count = 1,
        available_modes = { "free" }, death_x_m = 0, death_y_m = 0,
      }, wv3("snake:revive", "revive_countdown", 10,
        '"entity_id":5,"remaining_ticks":10,"total_ticks":30,"session_revive_count":1,'
          .. '"available_modes":["free"],"death_x_m":0,"death_y_m":0') },
      { "revive_result", 11, { request_id = "lit-rev-res", entity_id = 5, mode = "free", ok = true },
        wv3("snake:revive", "revive_result", 11,
          '"request_id":"lit-rev-res","entity_id":5,"mode":"free","ok":true') },
      { "purchase_result", 12, {
        request_id = "lit-buy-res", entity_id = 5, product = "SPEED", ok = true,
        level = 1, max_level = 10, cost = 20, currency = "gold_beans", balance = 80,
      }, wv3("snake:shop", "purchase_result", 12,
        '"request_id":"lit-buy-res","entity_id":5,"product":"SPEED","ok":true,"level":1,'
          .. '"max_level":10,"cost":20,"currency":"gold_beans","balance":80') },
      { "leaderboard", 13, lb_f, lb_w },
    }) do
      local key = string.upper(c[1])
      assert.are.equal(c[1], T[key], key)
      verify_golden(assert(new_msg(T[key], c[2], c[3]), key), c[4], false, key)
    end
  end)

  for _, ec in ipairs({
    { "选色指令覆盖 1 到 12 号配色并拒绝越界配色", T.SELECT_COLOR, "color_index",
      { 1, 6, 12 }, { 0, 13, -1, 1.5 }, "sel" },
    { "释放技能指令覆盖全部十种技能并拒绝未知技能", T.CAST_SKILL, "skill",
      SKILL_NAMES, { "UnknownSkill" }, "cast" },
    { "复活方式选择覆盖免费、乐园币与保级复活并拒绝未知方式", T.CHOOSE_REVIVE, "mode",
      REVIVE_MODES, { "resurrect" }, "rev" },
    { "商城购买请求覆盖五种永久强化并拒绝未知商品", T.PURCHASE_REQUEST, "product",
      UPGRADE_PRODUCTS, { "skin" }, "buy" },
  }) do
    it(ec[1], function()
      for i, val in ipairs(ec[4]) do
        assert_rt(new_msg(ec[2], i, { request_id = ec[6] .. "-" .. tostring(i), [ec[3]] = val }))
      end
      for _, bad in ipairs(ec[5]) do
        expect_err(Protocol.encode, new_msg(ec[2], 1, { request_id = ec[6] .. "-bad", [ec[3]] = bad }),
          E.INVALID_FIELD, tostring(bad))
      end
    end)
  end

  it("方向输入保留合法向量并将分量钳制到单位范围", function()
    assert_rt(dir_msg(3, 1, -0.5))
    local clamped = dir_msg(4, 9.5, -7)
    H.assert_fields(decode_ok(encode_ok(clamped)), { direction_x = 1, direction_y = -1 })
    assert.are.equal(9.5, clamped.direction_x)
    assert_rt(dir_msg(5, 0, 0))
  end)

  it("GM 指令可编解码并校验实体 ID、坐标、技能与文本边界", function()
    local dec = decode_ok(encode_ok(new_msg(T.GM_COMMAND, 2, {
      request_id = "gm-2", action = "spawn_pickup", target_id = L.MAX_ENTITY_ID,
      x_m = 125, y_m = -125, pickup_kind = "Food5", skill = "FireRing", value = 3.25, text = "调试\n中文",
    })))
    H.assert_fields(dec, { target_id = L.MAX_ENTITY_ID, x_m = L.ARENA_MAX_M, y_m = L.ARENA_MIN_M, text = "调试\n中文" })
    expect_err(Protocol.encode, new_msg(T.GM_COMMAND, 3, {
      request_id = "gm-3", action = "kill", target_id = 0,
    }), E.INVALID_FIELD)
  end)

  it("请求 ID 与序号覆盖合法边界并拒绝空值、超长、非法字符与越界序号", function()
    for i, rid in ipairs({ "a", string.rep("a", L.MAX_REQUEST_ID_BYTES), "Acc_1.req:7@x" }) do
      assert_rt(enter_msg(i - 1, rid))
    end
    for _, rid in ipairs({ "", string.rep("a", L.MAX_REQUEST_ID_BYTES + 1), "bad id", "bad/id", "bad\nid" }) do
      expect_err(Protocol.encode, enter_msg(0, rid), E.INVALID_FIELD)
    end
    assert_rt(enter_msg(L.MAX_SEQ, "seq-max"))
    for _, seq in ipairs({ -1, L.MAX_SEQ + 1, 1.5 }) do
      expect_err(Protocol.encode, enter_msg(seq, "seq-bad"), E.INVALID_FIELD)
    end
  end)

  for _, rt in ipairs({
    { "进房指令可编解码往返并保留版本、通道、序号与请求 ID", { enter_msg(7, "acc-1:req-7") } },
    { "只读状态快照可编解码往返并保留蛇、拾取物、放置物、投射物、特效与本地玩家状态", { H.make_snapshot({
      seq = 10, tick = 120,
      snakes = {
        H.make_snake({
          entity_id = 1, kind = "player", account_id = "acc-1", color_index = 3, x_m = -50.5, y_m = 25.25,
          heading_rad = 1.5, score = 40, segments = { { x_m = -51, y_m = 24 }, { x_m = -51.5, y_m = 23 } },
          attributes = { speed_tier = 2, size_tier = 1, magnet_tier = 3 },
          buffs = { speed_boots_ticks = 900, golden_bell_ticks = 30, protection_ticks = 90, mud_slowed = true },
          held_skill = "InkBomb", leaving = false,
        }),
        H.make_snake({
          entity_id = 2, kind = "npc", account_id = H.NIL, color_index = 12,
          x_m = 99, y_m = -99, heading_rad = -3.0, score = 10, leaving = true,
        }),
      },
      pickups = {
        { entity_id = 10, pickup_kind = "Food5", x_m = 12.5, y_m = -3.5, pool = "natural" },
        { entity_id = 11, pickup_kind = "Food10", x_m = 13, y_m = -4, pool = "drop",
          expires_in_ticks = 1800, cooldown_entity_id = 1, cooldown_ticks = 30 },
      },
      placed = {
        { entity_id = 20, kind = "MudSwamp", owner_id = 1, color_index = 3, x_m = 10, y_m = 10,
          radius_m = 10, remaining_ticks = 900, activation_ticks = 12 },
        { entity_id = 21, kind = "AutoTurret", owner_id = 1, color_index = 3, x_m = 11, y_m = 10,
          radius_m = 10, remaining_ticks = 800, activation_ticks = 0, cooldown_ticks = 4 },
        { entity_id = 22, kind = "DisguiseMine", owner_id = 2, color_index = 12, x_m = 11, y_m = 9,
          radius_m = 0, remaining_ticks = 1700, activation_ticks = 0, disguise_as = "Food5" },
      },
      projectiles = {
        { entity_id = 30, kind = "InkBomb", owner_id = 1, x_m = 15, y_m = 10,
          target_x_m = 20, target_y_m = 10, radius_m = 5, remaining_ticks = 10 },
      },
      effects = {
        { entity_id = 40, kind = "FireRing", owner_id = 1, x_m = -50.5, y_m = 25.25,
          radius_m = 5, remaining_ticks = 9 },
        { entity_id = 41, kind = "ScalpelSlash", owner_id = 2, x_m = 99, y_m = -99,
          heading_rad = 1.0, length_m = 10, width_m = 2, remaining_ticks = 1 },
      },
      local_player = {
        entity_id = 50, account_id = "acc-50", gold_beans = 120, paradise_coins = 300,
        lifetime_revive_count = 7, session_revive_count = 2,
        upgrades = { SNAKE_BODY = 2, SPEED = 5, SIZE = 3, MAGNET = 4, REVIVE_TIME_CARD = 1 },
        revive = {
          remaining_ticks = 240, total_ticks = 300, death_x_m = 1, death_y_m = 2,
          available_modes = { "free", "paradise_coin", "keep_revive" },
        },
      },
    }) } },
    { "领域事件消息覆盖出生、拾取、技能、阵亡、击杀、掉落、复活、购买、榜单增量与 GM 注入", {
      new_msg(T.EVENT, 11, { events = {
        mk_ev("spawn", 100, { entity_id = 1, kind = "player", account_id = "acc-1", color_index = 3,
          x_m = -50, y_m = 25, heading_rad = 0.5, protection_ticks = 90 }),
        mk_ev("pickup", 101, { entity_id = 1, pickup_id = 10, pickup_kind = "Food5",
          x_m = 12.5, y_m = -3.5, score_delta = 5 }),
        mk_ev("skill_cast", 102, { entity_id = 1, skill = "InkBomb", x_m = -50, y_m = 25, heading_rad = 0.5,
          target_x_m = 20, target_y_m = 10, radius_m = 5, duration_ticks = 18, length_m = 10, width_m = 2 }),
        mk_ev("skill_hit", 103, { entity_id = 1, victim_id = 2, skill = "Scalpel", x_m = 10, y_m = 20,
          score_delta = -10 }),
        mk_ev("skill_expire", 104, { entity_id = 1, skill = "GoldenBell", x_m = 0, y_m = 0 }),
        mk_ev("death", 105, { entity_id = 2, cause = "snake_body", killer_id = 1, x_m = 1, y_m = 1 }),
        mk_ev("kill", 105, { killer_id = 1, victim_id = 2, cause = "snake_body" }),
        mk_ev("drop", 106, { pickup_id = 60, pickup_kind = "Food10", x_m = 2, y_m = 3, source_entity_id = 2 }),
        mk_ev("revive", 107, { entity_id = 50, account_id = "acc-50", mode = "keep_revive", x_m = 0, y_m = 0,
          heading_rad = 1.0, protection_ticks = 90, score = 40, session_revive_count = 3,
          lifetime_revive_count = 8 }),
        mk_ev("purchase_result", 108, { entity_id = 50, account_id = "acc-50", request_id = "buy-1",
          product = "REVIVE_TIME_CARD", ok = true, level = 2, max_level = 12 }),
        mk_ev("leaderboard_delta", 109, { board = "revives", account_id = "acc-50", delta = 1 }),
        mk_ev("gm_inject", 110, { action = "set_score", entity_id = 1, x_m = 0, y_m = 0, value = 100, text = "GM" }),
      } }),
    } },
    { "复活倒计时与复活结果消息可编解码往返", {
      new_msg(T.REVIVE_COUNTDOWN, 20, {
        entity_id = 50, account_id = "acc-50", remaining_ticks = 240, total_ticks = 300,
        session_revive_count = 2, available_modes = { "free", "keep_revive" }, death_x_m = 1, death_y_m = 2,
      }),
      new_msg(T.REVIVE_RESULT, 21, {
        request_id = "rev-1", entity_id = 50, account_id = "acc-50",
        mode = "paradise_coin", ok = false, reason = "insufficient_funds",
      }),
      new_msg(T.REVIVE_RESULT, 22, { request_id = "rev-2", entity_id = 50, mode = "free", ok = true }),
    } },
    { "商城购买结果回执保留扣费、等级、限购与减时卡倒计时刷新字段", {
      new_msg(T.PURCHASE_RESULT, 22, {
        request_id = "buy-1", entity_id = 50, account_id = "acc-50", product = "REVIVE_TIME_CARD", ok = true,
        level = 2, max_level = 12, cost = 5, currency = "gold_beans", balance = 115, revive_remaining_ticks = 120,
      }),
      new_msg(T.PURCHASE_RESULT, 23, {
        request_id = "buy-2", entity_id = 50, product = "SNAKE_BODY", ok = false, reason = "max_level",
        level = 20, max_level = 20, cost = 0, currency = "gold_beans", balance = 115,
      }),
    } },
  }) do
    it(rt[1], function()
      for _, msg in ipairs(rt[2]) do
        assert_rt(msg)
      end
    end)
  end

  it("属性拾取计数快照与拾取事件字段严格编解码往返并拒绝越界计数", function()
    local snap = H.make_snapshot({
      seq = 12, tick = 120,
      snakes = { H.make_snake({
        account_id = H.NIL, color_index = 3, attributes = { speed_tier = 3, size_tier = 2, magnet_tier = 1 },
        stat_pickup_counts = { speed = 3, size = 2, magnet = 1 },
      }) },
    })
    local ev = new_msg(T.EVENT, 13, { events = { mk_ev("pickup", 121, {
      entity_id = 1, pickup_id = 10, pickup_kind = "SpeedPickup", x_m = 0, y_m = 0,
      score_delta = 0, stat_pickup_count = 7,
    }) } })
    assert_rt(snap)
    assert_rt(ev)
    snap.snakes[1].stat_pickup_counts, ev.events[1].stat_pickup_count = { speed = -1, size = 0, magnet = 0 }, -1
    expect_err(Protocol.encode, snap, E.INVALID_FIELD)
    expect_err(Protocol.encode, ev, E.INVALID_FIELD)
  end)

  it("事件消息拒绝未知事件类型、空事件列表与缺失字段", function()
    for i, row in ipairs({
      { { events = { { event_type = "explode_everything", tick = 1 } } }, E.INVALID_FIELD },
      { { events = { { event_type = "kill", tick = 1, killer_id = 1 } } }, E.MISSING_FIELD },
      { { events = {} }, E.INVALID_FIELD },
    }) do
      expect_err(Protocol.encode, new_msg(T.EVENT, i, row[1]), row[2])
    end
  end)

  it("榜单数据消息覆盖人屠榜与复活榜并保留数据版本、名次与数值", function()
    assert_rt(new_msg(T.LEADERBOARD, 23, {
      board = "kills", data_version = 42,
      entries = { { rank = 1, account_id = "acc-1", value = 12 }, { rank = 2, account_id = "acc-2", value = 7 } },
    }))
    assert_rt(new_msg(T.LEADERBOARD, 24, { board = "revives", data_version = 43, entries = {} }))
    expect_err(Protocol.encode, new_msg(T.LEADERBOARD, 25, {
      board = "contribution", data_version = 1, entries = {},
    }), E.INVALID_FIELD)
  end)

  for _, dec_suite in ipairs({
    { "解码拒绝版本不匹配、未知通道、未知类型与通道错配", {
      { encode_ok(enter_msg(1, "r1")):gsub('"version":3', '"version":2', 1), E.VERSION_MISMATCH },
      { wv3("snake:unknown", "enter_room", 1, '"request_id":"r"'), E.UNKNOWN_CHANNEL },
      { '{"version":3,"channel":"snake:command","type":"not_a_message","seq":1}', E.UNKNOWN_TYPE },
      { wv3("snake:snapshot", "enter_room", 1, '"request_id":"r"'), E.CHANNEL_MISMATCH },
      { '{"version":3,"channel":"snake:command","seq":1,"request_id":"r"}', E.MISSING_FIELD },
      { '{"version":3,"type":"enter_room","seq":1,"request_id":"r"}', E.MISSING_FIELD },
      { '{"version":3,"channel":"snake:command","type":"enter_room","request_id":"r"}', E.MISSING_FIELD },
      { '{"version":"2","channel":"snake:command","type":"enter_room","seq":1,"request_id":"r"}', E.INVALID_FIELD },
      { '{"channel":"snake:command","type":"enter_room","seq":1,"request_id":"r"}', E.MISSING_FIELD },
    } },
    { "解码拒绝缺字段、未知字段、错误类型与显式 null", {
      { wv3(nil, "select_color", 1, '"request_id":"r"'), E.MISSING_FIELD },
      { wv3(nil, "enter_room", 1, '"request_id":"r","extra":1'), E.UNKNOWN_FIELD },
      { wv3(nil, "enter_room", 1, '"request_id":123'), E.INVALID_FIELD },
      { wv3(nil, "enter_room", 1, '"request_id":null'), E.INVALID_FIELD },
      { wv3(nil, "select_color", 1, '"request_id":"r","color_index":"3"'), E.INVALID_FIELD },
      { wv3(nil, "direction_input", 1, '"direction_x":1'), E.MISSING_FIELD },
    } },
  }) do
    it(dec_suite[1], function()
      for _, c in ipairs(dec_suite[2]) do
        expect_err(Protocol.decode, c[1], c[2], c[1])
      end
    end)
  end

  it("解码在原始线格式上钳制坐标、归一化角度并拒绝非有限数值", function()
    H.assert_fields(
      decode_ok(wv3(nil, "gm_command", 1, '"request_id":"gm","action":"spawn","x_m":250.5,"y_m":-250.5')),
      { x_m = L.ARENA_MAX_M, y_m = L.ARENA_MIN_M }
    )
    local ev = new_msg(T.EVENT, 1, { events = { mk_ev("skill_cast", 1, {
      entity_id = 1, skill = "Scalpel", x_m = 0, y_m = 0, heading_rad = 3 * math.pi + 0.5,
    }) } })
    assert.is_near(-math.pi + 0.5, decode_ok(encode_ok(ev)).events[1].heading_rad, 1e-12)
    assert.are.equal(wv3("snake:event", "event", 1,
      '"events":[{"event_type":"skill_cast","tick":1,"entity_id":1,"skill":"Scalpel",'
        .. '"x_m":0,"y_m":0,"heading_rad":-2.641592653589793}]'), encode_ok(ev))
    local raw_cast = wv3("snake:event", "event", 2,
      '"events":[{"event_type":"skill_cast","tick":3,"entity_id":1,"skill":"Scalpel",'
        .. '"x_m":0,"y_m":0,"heading_rad":4}]')
    assert.is_near(4 - 2 * math.pi, decode_ok(raw_cast).events[1].heading_rad, 1e-12)
    for i, bad_x in ipairs({ 0 / 0, math.huge }) do
      expect_err(Protocol.encode, dir_msg(i, bad_x, 0), E.INVALID_FIELD)
    end
  end)

  it("解码对畸形 JSON、超长负载、过深嵌套与任意非字符串输入安全拒绝不抛错", function()
    local depth = function(n)
      return wv3(nil, "enter_room", 1, '"request_id":"depth-ctrl","extra":' .. string.rep("[", n) .. string.rep("]", n))
    end
    for _, payload in ipairs({
      "", "not json", "{", '{"version":NaN}', "[", '{"version":3e999}',
      wv3(nil, "enter_room", 1, '"request_id":"r"') .. "x",
      '{"version":3,"version":3,"channel":"snake:command","type":"enter_room","seq":1,"request_id":"r"}',
      wv3(nil, "enter_room", 1, '"request_id":"bad\nraw"'),
      wv3(nil, "enter_room", 1, '"request_id":"\\u12"'), depth(L.MAX_JSON_DEPTH + 1),
    }) do
      local ok, decoded, err = pcall(Protocol.decode, payload)
      assert.is_true(ok and decoded == nil)
      assert.are.equal(E.MALFORMED_WIRE, err, payload)
    end
    for _, val in ipairs({ 123, true, {}, "[]", "true" }) do
      local ok, decoded, err = pcall(Protocol.decode, val)
      assert.is_true(ok and decoded == nil and err ~= nil)
    end
    expect_err(Protocol.decode, string.rep(" ", L.MAX_WIRE_BYTES + 1), E.MESSAGE_TOO_LARGE)
    expect_err(Protocol.decode, depth(L.MAX_JSON_DEPTH), E.UNKNOWN_FIELD)
  end)

  it("GM 文本长度边界覆盖省略、1/128 字节正例与 0/129 字节负例", function()
    local gm_text = function(text)
      return new_msg(T.GM_COMMAND, 1, { request_id = "gm-text-limit", action = "notify", target_id = 2, text = text })
    end
    assert.is_nil(decode_ok(encode_ok(gm_text(nil))).text)
    for _, text in ipairs({ "a", string.rep("a", 128), string.rep("中", 42) .. "ab" }) do
      assert.are.equal(text, decode_ok(encode_ok(gm_text(text))).text)
    end
    for _, len in ipairs({ 0, 129 }) do
      local text = string.rep("a", len)
      expect_err(Protocol.encode, gm_text(text), E.INVALID_FIELD)
      expect_err(Protocol.decode,
        wv3(nil, "gm_command", 1, '"request_id":"gm-text-limit","action":"notify","text":"' .. text .. '"'),
        E.INVALID_FIELD)
    end
  end)

  it("字符串字段的转义、中文与 Unicode 码点可安全往返", function()
    assert_rt(new_msg(T.GM_COMMAND, 1, {
      request_id = "gm-text", action = "notify", text = '引号" 反斜杠\\ 换行\n 制表\t 中文',
    }))
    local raw = wv3(nil, "gm_command", 1,
      '"request_id":"gm-unicode","action":"notify","text":"\\u4e2d\\u6587\\ud83d\\ude00"')
    assert.are.equal("中文😀", decode_ok(raw).text)
  end)

  it("消息构造器拒绝未知类型、保留字段覆盖与非表字段集合", function()
    for _, c in ipairs({
      { "unknown_type", {}, E.UNKNOWN_TYPE },
      { T.ENTER_ROOM, { version = 99, request_id = "r" }, E.INVALID_FIELD },
      { T.ENTER_ROOM, "bad", E.INVALID_PAYLOAD },
    }) do
      local msg, err = new_msg(c[1], 1, c[2])
      assert.is_nil(msg)
      assert.are.equal(c[3], err)
    end
  end)

  local b1, e1, d7 = buy_msg(1, "buy-1", "SNAKE_BODY"), enter_msg(1, "same-request"), dir_msg(7, 0, 1)
  for _, gs in ipairs({
    { "指令网关按类型限频并按 tick 确定性恢复额度", {
      { "acc-1", dir_msg(1), 0, V.ACCEPT }, { "acc-1", dir_msg(2), 0, V.ACCEPT },
      { "acc-1", dir_msg(3), 0, V.RATE_LIMITED, 1 }, { "acc-1", dir_msg(3), 1, V.ACCEPT },
      { "acc-1", dir_msg(4), 1, V.RATE_LIMITED, 1 }, { "acc-1", dir_msg(4), 2, V.ACCEPT },
    }, function()
      local custom = Protocol.CommandGate.new({ limits = { [T.DIRECTION_INPUT] = { capacity = 1, refill_ticks = 5 } } })
      check_gate(custom, {
        { "acc-2", dir_msg(1), 10, V.ACCEPT }, { "acc-2", dir_msg(2), 14, V.RATE_LIMITED, 1 },
        { "acc-2", dir_msg(2), 15, V.ACCEPT },
      })
    end },
    { "重复请求 ID 返回幂等重复且不占限频额度，异类复用判冲突", {
      { "acc-1", b1, 0, V.ACCEPT }, { "acc-1", b1, 0, V.DUPLICATE },
      { "acc-1", buy_msg(2, "buy-1", "SNAKE_BODY"), 0, V.DUPLICATE },
      { "acc-1", new_msg(T.CHOOSE_REVIVE, 3, { request_id = "buy-1", mode = "free" }), 0, V.REQUEST_ID_CONFLICT },
      { "acc-1", buy_msg(4, "buy-2", "SPEED"), 0, V.ACCEPT },
      { "acc-1", buy_msg(5, "buy-3", "SIZE"), 0, V.RATE_LIMITED }, { "acc-1", b1, 0, V.DUPLICATE },
    } },
    { "指令网关要求序号单调递增并把重复或倒退序号判为过期", {
      { "acc-1", enter_msg(5, "enter-1"), 0, V.ACCEPT }, { "acc-1", enter_msg(5, "enter-2"), 0, V.STALE_SEQUENCE },
      { "acc-1", enter_msg(4, "enter-3"), 0, V.STALE_SEQUENCE }, { "acc-1", enter_msg(6, "enter-4"), 0, V.ACCEPT },
      { "acc-1", enter_msg(1, "enter-1"), 0, V.DUPLICATE },
      { "acc-1", d7, 0, V.ACCEPT }, { "acc-1", d7, 0, V.STALE_SEQUENCE },
    } },
    { "指令网关拒绝非法输入并按客户端隔离与遗忘幂等状态", {
      { nil, e1, 0, V.INVALID_MESSAGE }, { "acc-1", H.make_snapshot({ tick = 0 }), 0, V.INVALID_MESSAGE },
      { "acc-1", new_msg(T.PURCHASE_REQUEST, 1, { product = "SIZE" }), 0, V.INVALID_MESSAGE },
      { "acc-1", e1, -1, V.INVALID_MESSAGE }, { {}, e1, 0, V.INVALID_MESSAGE },
      { "acc-1", e1, 0, V.ACCEPT }, { "acc-2", e1, 0, V.ACCEPT },
    }, function(gate)
      gate:forget("acc-1")
      assert.are.equal(V.ACCEPT, gate:check("acc-1", e1, 0))
    end },
  }) do
    it(gs[1], function()
      local gate = Protocol.CommandGate.new()
      check_gate(gate, gs[2])
      if gs[3] ~= nil then
        gs[3](gate)
      end
    end)
  end

  it("实体 ID 上界与集合容量越界被拒绝，快照拒绝内部结构字段", function()
    local entries, segs = {}, {}
    for i = 1, L.MAX_LEADERBOARD_ENTRIES + 1 do
      entries[i] = { rank = i, account_id = "acc-" .. tostring(i), value = i }
    end
    for i = 1, L.MAX_SEGMENTS + 1 do
      segs[i] = { x_m = 0, y_m = 0 }
    end
    local leaked = H.make_snapshot({ tick = 0 })
    leaked.internal_entity_pool = {}
    for _, row in ipairs({
      { new_msg(T.GM_COMMAND, 1, { request_id = "gm-ov", action = "kill", target_id = L.MAX_ENTITY_ID + 1 }),
        E.INVALID_FIELD },
      { new_msg(T.LEADERBOARD, 1, { board = "kills", data_version = 1, entries = entries }), E.INVALID_FIELD },
      { H.make_snapshot({ tick = 0, snakes = { H.make_snake({ kind = "npc", account_id = H.NIL, segments = segs }) } }),
        E.INVALID_FIELD },
      { leaked, E.UNKNOWN_FIELD },
    }) do
      expect_err(Protocol.encode, row[1], row[2])
    end
  end)

  it("公开协议常量表为隔离副本，外部修改不污染内部编解码与限频", function()
    local rk = T.DIRECTION_INPUT
    local orig = { Protocol.CHANNELS.COMMAND, L.MAX_ENTITY_ID, L.MAX_SEQ, Protocol.RATE_LIMITS[rk].capacity }
    local ok, failure = pcall(function()
      Protocol.CHANNELS.COMMAND, L.MAX_ENTITY_ID, L.MAX_SEQ, Protocol.RATE_LIMITS[rk].capacity = "hacked", 1, 1, 99
      assert.are.equal(orig[1], decode_ok(encode_ok(enter_msg(1, "isolated-1"))).channel)
      assert.are.equal(2, decode_ok(encode_ok(new_msg(T.GM_COMMAND, 2, {
        request_id = "isolated-2", action = "kill", target_id = 2,
      }))).target_id)
      assert.are.equal(2, decode_ok(encode_ok(enter_msg(2, "isolated-seq-2"))).seq)
      check_gate(Protocol.CommandGate.new(), {
        { "acc-1", dir_msg(1, 0, 1), 0, V.ACCEPT }, { "acc-1", dir_msg(2, 0, 1), 0, V.ACCEPT },
        { "acc-1", dir_msg(3, 0, 1), 0, V.RATE_LIMITED },
      })
    end)
    Protocol.CHANNELS.COMMAND, L.MAX_ENTITY_ID, L.MAX_SEQ, Protocol.RATE_LIMITS[rk].capacity = table.unpack(orig)
    assert.is_true(ok, tostring(failure))
  end)

  it("协议边界与枚举同内核配置真源保持一致", function()
    local C = require("common.arena_rules.api").Config
    assert.are.equal(C.ARENA.WIDTH_M, L.ARENA_HALF_EXTENT_M * 2)
    assert.are.equal(C.ARENA.HEIGHT_M, L.ARENA_HALF_EXTENT_M * 2)
    assert.are.equal(C.PALETTE.COLOR_COUNT, L.MAX_COLOR_INDEX)
    assert.are.equal(C.ATTRIBUTES.SPEED.MAX_BASE_TIERS, L.MAX_TIER)
  end)

  it("协议 v3 编码字节基线与传输信封版本校验保持不变", function()
    assert.are.equal(3, Protocol.VERSION)
    H.assert_fields(Protocol.SNAPSHOT, {
      BROADCAST_HZ = 10, INTERVAL_TICKS = 3, CLIP_ENABLED = true, CLIP_RADIUS_M = 50, POSITION_DECIMALS = 3,
    })
    local lb_f, lb_w = lb_golden(9)
    local sample = wv3(nil, "enter_room", 1, '"request_id":"golden-enter-1"')
    for _, entry in ipairs({
      { enter_msg(1, "golden-enter-1"), sample },
      { dir_msg(8, 0.25, -0.75), wv3(nil, "direction_input", 8, '"direction_x":0.25,"direction_y":-0.75') },
      { new_msg(T.LEADERBOARD, 9, lb_f), lb_w },
      { buy_msg(2, "golden-buy-1", Protocol.UPGRADES.SNAKE_BODY),
        wv3(nil, "purchase_request", 2, '"request_id":"golden-buy-1","product":"SNAKE_BODY"') },
      { new_msg(T.REVIVE_RESULT, 3, {
        request_id = "golden-revive-1", entity_id = 7, account_id = "acc-1",
        mode = Protocol.REVIVE_MODES.FREE, ok = false, reason = Protocol.REJECTION_REASONS.INVALID_STATE,
      }), wv3("snake:revive", "revive_result", 3,
        '"request_id":"golden-revive-1","entity_id":7,"account_id":"acc-1",'
          .. '"mode":"free","ok":false,"reason":"invalid_state"') },
      { new_msg(T.EVENT, 4, {
        events = { mk_ev(Protocol.EVENT_TYPES.GM_INJECT, 12, { action = "ping", text = "ok" }) },
      }), wv3("snake:event", "event", 4,
          '"events":[{"event_type":"gm_inject","tick":12,"action":"ping","text":"ok"}]') },
    }) do
      verify_golden(entry[1], entry[2], true)
    end
    expect_err(Protocol.decode_payload, { version = Protocol.VERSION + 1, wire = sample }, E.VERSION_MISMATCH)
    for _, row in ipairs({
      { { wire = sample }, E.MISSING_FIELD },
      { { version = Protocol.VERSION, wire = sample, extra = true }, E.UNKNOWN_FIELD },
      { { version = Protocol.VERSION, wire = 42 }, E.INVALID_FIELD },
    }) do
      expect_err(Protocol.unwrap_payload, row[1], row[2])
    end
  end)

  it("流式快照编码器保持三位小数定标、标准编码字节一致与递增序号复用隔离", function()
    local enc = Protocol.SnapshotEncoder.new()
    local end_all = function()
      enc:end_snakes()
      enc:end_pickups()
      enc:end_placed()
      enc:end_projectiles()
      enc:end_effects()
    end
    enc:begin(11, 6)
    local r, lp = enc.snake_row, enc.local_player_row
    copy_into(r, {
      entity_id = 1, kind = Protocol.ENTITY_KINDS.PLAYER, account_id = "acc-1", color_index = 4,
      x_m = 12.3456, y_m = -7.8904, heading_rad = 1.23456, score = 20,
      held_skill = Protocol.SKILLS.INK_BOMB, leaving = false,
    })
    r.segments[1], r.segments[2] = { x_m = 11.3456, y_m = -7.8904 }, { x_m = 10.3456, y_m = -7.8904 }
    copy_into(r.attributes, { speed_tier = 1, size_tier = 0, magnet_tier = 2 })
    copy_into(r.stat_pickup_counts, { speed = 1, size = 0, magnet = 2 })
    copy_into(r.buffs, {
      speed_boots_ticks = 0, giantize_ticks = 0, vacuum_ticks = 0,
      golden_bell_ticks = 0, protection_ticks = 84, mud_slowed = false,
    })
    enc:add_snake()
    end_all()
    copy_into(lp, {
      entity_id = 1, account_id = "acc-1", gold_beans = 80, paradise_coins = 250,
      lifetime_revive_count = 2, session_revive_count = 0,
    })
    lp.revive = nil
    for _, key in ipairs(UPGRADE_PRODUCTS) do
      lp.upgrades[key] = 0
      copy_into(lp.shop[key], { level = 0, max_level = 20, price_gold_beans = 5, at_max_level = false })
    end
    enc:add_local_player()
    local first_wire = enc:finish()
    local first = decode_ok(first_wire)
    H.assert_fields(first, { version = 3, seq = 11, tick = 6 })
    H.assert_fields(first.snakes[1], { x_m = 12.346, y_m = -7.89, heading_rad = 1.235 })
    assert.are.equal("acc-1", first.local_player.account_id)
    assert.are.equal(first_wire, encode_ok(first))

    enc:begin(12, 9)
    end_all()
    local second_wire = enc:finish()
    assert.are.equal(wsnap(12, 9), second_wire)
    local second = decode_ok(second_wire)
    H.assert_fields(second, { seq = 12, tick = 9, local_player = H.NIL })
    assert.are.equal(0, #second.snakes)
    assert.are.equal(second_wire, encode_ok(second))
  end)
end)
