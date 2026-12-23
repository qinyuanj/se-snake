local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local ClientApp = require("client.gate.api")

local TICK_S = 1 / Kernel.Config.TICK_RATE

local function new_capturing_input()
  local sent = {}
  local current_tick = 0
  local input = assert(ClientApp.Input, "client.gate.api 应公开 Input 模块").new({
    send = function(message)
      sent[#sent + 1] = { message = message, tick = current_tick }
      return true
    end,
  })
  local function advance(delta_seconds)
    local first_appended = #sent + 1
    current_tick = input:advance(delta_seconds)
    for i = first_appended, #sent do
      sent[i].tick = current_tick
    end
  end
  return input, sent, advance
end

local function assert_legal_commands(sent)
  local gate = Protocol.CommandGate.new()
  local last_seq = 0
  for i = 1, #sent do
    local entry = sent[i]
    local message = entry.message
    assert.is_true(message.seq > last_seq, "指令序号必须单调递增")
    last_seq = message.seq
    local wire, encode_error = Protocol.encode(message)
    assert.is_nil(encode_error, tostring(encode_error))
    local decoded = assert(Protocol.decode(wire))
    assert.are.equal(message.type, decoded.type)
    assert.are.equal(message.seq, decoded.seq)
    assert.are.equal(Protocol.VERDICTS.ACCEPT, gate:check("local_client", message, entry.tick))
  end
end

describe("client.gate Input 输入采集与节流", function()
  it("采集摇杆方向并归一化到单位圆，死区归零，非法值不上报", function()
    local input, sent, advance = new_capturing_input()

    assert.is_true(input:set_direction(1, 1))
    assert.are.equal(1, #sent)
    local first = sent[1].message
    assert.are.equal(Protocol.MESSAGE_TYPES.DIRECTION_INPUT, first.type)
    assert.are.equal(Protocol.VERSION, first.version)
    assert.are.equal(Protocol.CHANNELS.COMMAND, first.channel)
    assert.is_near(math.sqrt(0.5), first.direction_x, 1e-9)
    assert.is_near(math.sqrt(0.5), first.direction_y, 1e-9)

    assert.is_true(input:set_direction(2, 0))
    assert.are.equal(1, sent[2].message.direction_x)
    assert.are.equal(0, sent[2].message.direction_y)

    advance(TICK_S)
    assert.is_true(input:set_direction(0.5, 0))
    assert.are.equal(0.5, sent[3].message.direction_x)
    assert.are.equal(0, sent[3].message.direction_y)

    advance(TICK_S)
    assert.is_true(input:set_direction(0.01, 0.02))
    assert.are.equal(0, sent[4].message.direction_x)
    assert.are.equal(0, sent[4].message.direction_y)

    advance(TICK_S)
    local ok, err = input:set_direction(0 / 0, 0)
    assert.is_false(ok)
    assert.are.equal(Protocol.ERRORS.INVALID_FIELD, err)

    ok, err = input:set_direction(math.huge, 0)
    assert.is_false(ok)
    assert.are.equal(Protocol.ERRORS.INVALID_FIELD, err)
    assert.are.equal(4, #sent)

    assert_legal_commands(sent)
  end)

  it("方向变化按协议限频节流并合并到最新意图，无变化不重复上报", function()
    local input, sent, advance = new_capturing_input()
    assert.is_true(input:set_direction(1, 0))
    assert.is_true(input:set_direction(0, 1))
    assert.are.equal(2, #sent)

    local ok, err = input:set_direction(-1, 0)
    assert.is_false(ok)
    assert.are.equal(Protocol.VERDICTS.RATE_LIMITED, err)
    assert.are.equal(2, #sent)
    assert.are.equal(1, sent[2].message.direction_y)

    ok, err = input:set_direction(0, -1)
    assert.is_false(ok)
    assert.are.equal(Protocol.VERDICTS.RATE_LIMITED, err)
    assert.are.equal(2, #sent)

    advance(TICK_S)
    assert.are.equal(3, #sent)
    assert.are.equal(0, sent[3].message.direction_x)
    assert.are.equal(-1, sent[3].message.direction_y)

    advance(TICK_S)
    assert.are.equal(3, #sent)

    ok, err = input:set_direction(0, -1)
    assert.is_false(ok)
    assert.are.equal(ClientApp.Input.REASONS.UNCHANGED, err)
    assert.are.equal(3, #sent)

    advance(TICK_S)
    assert.is_true(input:set_direction(1, 0))
    assert.are.equal(4, #sent)

    assert_legal_commands(sent)
  end)

  it("技能与非方向指令按字段约束和独立限频桶生成合法协议消息", function()
    local input, sent, advance = new_capturing_input()
    local ok, err, message = input:cast_skill("InkBomb")
    assert.is_true(ok)
    assert.is_nil(err)
    assert.are.equal(Protocol.MESSAGE_TYPES.CAST_SKILL, message.type)
    assert.are.equal("InkBomb", message.skill)
    assert.is_string(message.request_id)
    assert.is_truthy(message.request_id:match("^[A-Za-z0-9_%.:@%-]+$"))
    assert.are.equal(1, #sent)

    ok, err = input:cast_skill("NotASkill")
    assert.is_false(ok)
    assert.are.equal(Protocol.ERRORS.INVALID_FIELD, err)
    assert.are.equal(1, #sent)

    assert.is_true(input:cast_skill("FireRing"))
    assert.is_true(input:cast_skill("Scalpel"))
    assert.are.equal(3, #sent)

    ok, err = input:cast_skill("GoldenBell")
    assert.is_false(ok)
    assert.are.equal(Protocol.VERDICTS.RATE_LIMITED, err)
    assert.are.equal(3, #sent)

    -- 技能默认桶容量 3、每 6 tick 补充 1 次：耗尽后累计 5 tick 仍拒绝，第 6 tick 第一条才放行。
    assert.are.equal(6, Protocol.RATE_LIMITS[Protocol.MESSAGE_TYPES.CAST_SKILL].refill_ticks)
    advance(5 * TICK_S)
    ok, err = input:cast_skill("GoldenBell")
    assert.is_false(ok)
    assert.are.equal(Protocol.VERDICTS.RATE_LIMITED, err)

    advance(TICK_S)
    ok, err, message = input:cast_skill("GoldenBell")
    assert.is_true(ok)
    assert.is_nil(err)
    assert.are.equal("GoldenBell", message.skill)
    assert.are.equal(4, #sent)

    local request_ids = {}
    for i = 1, #sent do
      local request_id = sent[i].message.request_id
      assert.is_nil(request_ids[request_id], "技能请求 ID 必须唯一")
      request_ids[request_id] = true
    end
    assert_legal_commands(sent)

    local other_input, other_sent = new_capturing_input()

    local other_ok, other_err, other_message = other_input:enter_room()
    assert.is_true(other_ok)
    assert.is_nil(other_err)
    assert.are.equal(Protocol.MESSAGE_TYPES.ENTER_ROOM, other_message.type)
    assert.is_string(other_message.request_id)

    other_ok, other_err, other_message = other_input:select_color(12)
    assert.is_true(other_ok)
    assert.is_nil(other_err)
    assert.are.equal(Protocol.MESSAGE_TYPES.SELECT_COLOR, other_message.type)
    assert.are.equal(12, other_message.color_index)

    other_ok, other_err = other_input:select_color(13)
    assert.is_false(other_ok)
    assert.are.equal(Protocol.ERRORS.INVALID_FIELD, other_err)

    other_ok, other_err, other_message = other_input:choose_revive("keep_revive")
    assert.is_true(other_ok)
    assert.is_nil(other_err)
    assert.are.equal(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, other_message.type)
    assert.are.equal("keep_revive", other_message.mode)

    other_ok, other_err = other_input:choose_revive("bad_mode")
    assert.is_false(other_ok)
    assert.are.equal(Protocol.ERRORS.INVALID_FIELD, other_err)

    other_ok, other_err, other_message = other_input:purchase_request("SNAKE_BODY")
    assert.is_true(other_ok)
    assert.is_nil(other_err)
    assert.are.equal(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, other_message.type)
    assert.are.equal("SNAKE_BODY", other_message.product)

    other_ok, other_err = other_input:purchase_request("BAD_PRODUCT")
    assert.is_false(other_ok)
    assert.are.equal(Protocol.ERRORS.INVALID_FIELD, other_err)

    assert.are.equal(4, #other_sent)
    assert_legal_commands(other_sent)
  end)

  it("跨会话 Input 实例默认 request_id 不重复且显式幂等键保持原语义", function()
    local first_input, first_sent = new_capturing_input()
    local second_input, second_sent = new_capturing_input()

    assert.is_true(first_input:enter_room())
    assert.is_true(second_input:enter_room())
    assert.is_true(first_input:select_color(1))
    assert.is_true(second_input:select_color(2))
    assert.is_true(first_input:purchase_request("SNAKE_BODY"))
    assert.is_true(second_input:purchase_request("SPEED"))

    assert.are.equal(3, #first_sent)
    assert.are.equal(3, #second_sent)
    local seen = {}
    for i = 1, 3 do
      local a = first_sent[i].message.request_id
      local b = second_sent[i].message.request_id
      assert.are_not.equal(a, b, "两个新会话的默认 request_id 必须不同")
      assert.is_true(seen[a] == nil, "同一实例默认 request_id 不得重复")
      assert.is_true(seen[b] == nil, "跨实例默认 request_id 不得重复（会话持久化按 request_id 去重会吞单）")
      seen[a] = true
      seen[b] = true
      for _, id in ipairs({ a, b }) do
        assert.is_true(#id <= Protocol.LIMITS.MAX_REQUEST_ID_BYTES)
        assert.is_truthy(id:match("^[A-Za-z0-9_%.:@%-]+$"))
      end
    end
    assert_legal_commands(first_sent)
    assert_legal_commands(second_sent)

    local explicit_ok, explicit_err, explicit_msg = first_input:purchase_request("SNAKE_BODY", "fixed-req-9")
    assert.is_true(explicit_ok)
    assert.is_nil(explicit_err)
    assert.are.equal("fixed-req-9", explicit_msg.request_id)
    local dup_ok, dup_err = first_input:purchase_request("SNAKE_BODY", "fixed-req-9")
    assert.is_false(dup_ok)
    assert.are.equal(Protocol.VERDICTS.DUPLICATE, dup_err)
  end)
end)
