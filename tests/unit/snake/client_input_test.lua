local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local ClientApp = require("client.gate.api")

local TICK_S = 1 / Kernel.Config.TICK_RATE

local function new_capturing_input()
  local sent = {}
  local input
  input = assert(ClientApp.Input, "client.gate.api 应公开 Input 模块").new({
    send = function(message)
      sent[#sent + 1] = { message = message, tick = input:tick() }
      return true
    end,
  })
  return input, sent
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
    assert.are.equal(Protocol.VERDICTS.ACCEPT, gate:check("acc-1", message, entry.tick))
  end
end

describe("client.gate Input 输入采集与节流", function()
  it("采集摇杆方向并归一化到单位圆，死区归零，非法值不上报", function()
    local input, sent = new_capturing_input()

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

    input:advance(TICK_S)
    assert.is_true(input:set_direction(0.5, 0))
    assert.are.equal(0.5, sent[3].message.direction_x)
    assert.are.equal(0, sent[3].message.direction_y)

    input:advance(TICK_S)
    assert.is_true(input:set_direction(0.01, 0.02))
    assert.are.equal(0, sent[4].message.direction_x)
    assert.are.equal(0, sent[4].message.direction_y)

    input:advance(TICK_S)
    local ok, err = input:set_direction(0 / 0, 0)
    assert.is_false(ok)
    assert.are.equal(Protocol.ERRORS.INVALID_FIELD, err)
    assert.are.equal(4, #sent)

    assert_legal_commands(sent)
  end)

  it("方向变化按协议限频节流并合并到最新意图，无变化不重复上报", function()
    local input, sent = new_capturing_input()
    assert.is_true(input:set_direction(1, 0))
    assert.is_true(input:set_direction(0, 1))
    assert.are.equal(2, #sent)

    local ok, err = input:set_direction(-1, 0)
    assert.is_false(ok)
    assert.are.equal(Protocol.VERDICTS.RATE_LIMITED, err)
    assert.is_true(input:pending_direction())

    ok, err = input:set_direction(0, -1)
    assert.is_false(ok)
    assert.are.equal(Protocol.VERDICTS.RATE_LIMITED, err)
    assert.are.equal(2, #sent)

    input:advance(TICK_S)
    assert.are.equal(3, #sent)
    assert.are.equal(0, sent[3].message.direction_x)
    assert.are.equal(-1, sent[3].message.direction_y)
    assert.is_false(input:pending_direction())

    input:advance(TICK_S)
    assert.are.equal(3, #sent)

    ok, err = input:set_direction(0, -1)
    assert.is_false(ok)
    assert.are.equal(ClientApp.Input.REASONS.UNCHANGED, err)
    assert.are.equal(3, #sent)

    input:advance(TICK_S)
    assert.is_true(input:set_direction(1, 0))
    assert.are.equal(4, #sent)

    assert_legal_commands(sent)
  end)

  it("技能输入按协议限频生成带幂等请求 ID 的合法指令", function()
    local input, sent = new_capturing_input()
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

    input:advance(5 * TICK_S)
    ok, err = input:cast_skill("GoldenBell")
    assert.is_false(ok)
    assert.are.equal(Protocol.VERDICTS.RATE_LIMITED, err)

    input:advance(TICK_S)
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
  end)

  it("进房、选色、复活与购买输入只生成合法协议指令", function()
    local input, sent = new_capturing_input()

    local ok, err, message = input:enter_room()
    assert.is_true(ok)
    assert.is_nil(err)
    assert.are.equal(Protocol.MESSAGE_TYPES.ENTER_ROOM, message.type)
    assert.is_string(message.request_id)

    ok, err, message = input:select_color(12)
    assert.is_true(ok)
    assert.is_nil(err)
    assert.are.equal(Protocol.MESSAGE_TYPES.SELECT_COLOR, message.type)
    assert.are.equal(12, message.color_index)

    ok, err = input:select_color(13)
    assert.is_false(ok)
    assert.are.equal(Protocol.ERRORS.INVALID_FIELD, err)

    ok, err, message = input:choose_revive("keep_revive")
    assert.is_true(ok)
    assert.is_nil(err)
    assert.are.equal(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, message.type)
    assert.are.equal("keep_revive", message.mode)

    ok, err = input:choose_revive("bad_mode")
    assert.is_false(ok)
    assert.are.equal(Protocol.ERRORS.INVALID_FIELD, err)

    ok, err, message = input:purchase_request("SNAKE_BODY")
    assert.is_true(ok)
    assert.is_nil(err)
    assert.are.equal(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, message.type)
    assert.are.equal("SNAKE_BODY", message.product)

    ok, err = input:purchase_request("BAD_PRODUCT")
    assert.is_false(ok)
    assert.are.equal(Protocol.ERRORS.INVALID_FIELD, err)

    assert.are.equal(4, #sent)
    assert_legal_commands(sent)
  end)
end)
