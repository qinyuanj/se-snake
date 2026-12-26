local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local ClientApp = require("client.gate.api")
local ArenaHelpers = require("tests.support.arena_test_helpers")

local TICK_S = 1 / Kernel.Config.TICK_RATE
local MT, ERR, VERDICT = Protocol.MESSAGE_TYPES, Protocol.ERRORS, Protocol.VERDICTS
local REQ_PATTERN, fields, near = "^[A-Za-z0-9_%.:@%-]+$", ArenaHelpers.assert_fields, ArenaHelpers.near

local function new_input()
  local sent, tick = {}, 0
  local input = assert(ClientApp.Input, "client.gate.api 应公开 Input 模块").new({
    send = function(msg)
      sent[#sent + 1] = { message = msg, tick = tick }
      return true
    end,
  })
  return input, sent, function(dt)
    local start = #sent + 1
    tick = input:advance(dt)
    for i = start, #sent do sent[i].tick = tick end
  end
end

local function assert_legal(sent)
  local gate, last_seq = Protocol.CommandGate.new(), 0
  for _, entry in ipairs(sent) do
    local msg = entry.message
    assert.is_true(msg.seq > last_seq, "指令序号必须单调递增")
    last_seq = msg.seq
    local wire, err = Protocol.encode(msg)
    assert.is_nil(err, tostring(err))
    fields(assert(Protocol.decode(wire)), { type = msg.type, seq = msg.seq })
    assert.are.equal(VERDICT.ACCEPT, gate:check("local_client", msg, entry.tick))
  end
end

local function check_cmd(ok, err, msg, exp_ok, exp_info, seen)
  assert.are.equal(exp_ok, ok)
  if not exp_ok then
    assert.are.equal(exp_info, err)
    return
  end
  local id = msg.request_id
  assert.is_true(err == nil and type(id) == "string" and #id <= Protocol.LIMITS.MAX_REQUEST_ID_BYTES
    and id:match(REQ_PATTERN) ~= nil and seen[id] == nil)
  seen[id] = true
  if exp_info ~= nil then fields(msg, exp_info) end
end

local function run_dir(steps)
  local input, sent, advance = new_input()
  for _, s in ipairs(steps) do
    if s[1] > 0 then advance(s[1] * TICK_S) end
    if s[2] ~= nil then
      local ok, err = input:set_direction(s[2], s[3])
      assert.is_true(ok == s[4] and (s[4] and err == nil or not s[4] and err == s[5]))
    end
    assert.are.equal(s[6], #sent)
    if type(s[5]) == "table" then fields(sent[s[6]].message, s[5]) end
  end
  assert_legal(sent)
end

describe("client.gate Input 输入采集与节流", function()
  it("方向归一化、死区归零、非法值拦截与限频节流合并", function()
    local d = math.sqrt(0.5)
    run_dir({
      { 0, 1, 1, true, { direction_x = near(d), direction_y = near(d), type = MT.DIRECTION_INPUT,
        version = Protocol.VERSION, channel = Protocol.CHANNELS.COMMAND }, 1 },
      { 0, 2, 0, true, { direction_x = near(1), direction_y = near(0) }, 2 },
      { 1, 0.5, 0, true, { direction_x = near(0.5), direction_y = near(0) }, 3 },
      { 1, 0.01, 0.02, true, { direction_x = near(0), direction_y = near(0) }, 4 },
      { 1, 0 / 0, 0, false, ERR.INVALID_FIELD, 4 }, { 0, math.huge, 0, false, ERR.INVALID_FIELD, 4 },
    })

    run_dir({
      { 0, 1, 0, true, nil, 1 }, { 0, 0, 1, true, { direction_y = 1 }, 2 },
      { 0, -1, 0, false, VERDICT.RATE_LIMITED, 2 }, { 0, 0, -1, false, VERDICT.RATE_LIMITED, 2 },
      { 1, nil, nil, nil, { direction_x = 0, direction_y = -1 }, 3 },
      { 1, 0, -1, false, ClientApp.Input.REASONS.UNCHANGED, 3 }, { 1, 1, 0, true, nil, 4 },
    })
  end)

  it("技能独立限频桶、非方向指令字段约束与跨会话 request_id 唯一性", function()
    -- 技能默认桶容量 3、每 6 tick 补充 1 次：耗尽后累计 5 tick 仍拒绝，第 6 tick 第一条才放行。
    assert.are.equal(6, Protocol.RATE_LIMITS[MT.CAST_SKILL].refill_ticks)
    local input, sent, advance = new_input()
    local seen = {}
    for _, c in ipairs({
      { 0, "InkBomb", true, { type = MT.CAST_SKILL, skill = "InkBomb" }, 1 },
      { 0, "NotASkill", false, ERR.INVALID_FIELD, 1 },
      { 0, "FireRing", true, { type = MT.CAST_SKILL, skill = "FireRing" }, 2 },
      { 0, "Scalpel", true, { type = MT.CAST_SKILL, skill = "Scalpel" }, 3 },
      { 0, "GoldenBell", false, VERDICT.RATE_LIMITED, 3 }, { 5, "GoldenBell", false, VERDICT.RATE_LIMITED, 3 },
      { 1, "GoldenBell", true, { type = MT.CAST_SKILL, skill = "GoldenBell" }, 4 },
    }) do
      if c[1] > 0 then advance(c[1] * TICK_S) end
      local ok, err, msg = input:cast_skill(c[2])
      check_cmd(ok, err, msg, c[3], c[4], seen)
      assert.are.equal(c[5], #sent)
    end
    assert_legal(sent)

    local a, a_sent = new_input()
    local b, b_sent = new_input()
    for _, c in ipairs({
      { a, "enter_room", nil, nil, true, { type = MT.ENTER_ROOM } }, { b, "enter_room", nil, nil, true },
      { a, "select_color", 12, nil, true, { type = MT.SELECT_COLOR, color_index = 12 } },
      { b, "select_color", 2, nil, true }, { a, "select_color", 13, nil, false, ERR.INVALID_FIELD },
      { a, "choose_revive", "keep_revive", nil, true, { type = MT.CHOOSE_REVIVE, mode = "keep_revive" } },
      { a, "choose_revive", "bad_mode", nil, false, ERR.INVALID_FIELD }, { b, "purchase_request", "SPEED", nil, true },
      { a, "purchase_request", "SNAKE_BODY", nil, true, { type = MT.PURCHASE_REQUEST, product = "SNAKE_BODY" } },
      { a, "purchase_request", "BAD_PRODUCT", nil, false, ERR.INVALID_FIELD },
      { a, "purchase_request", "SNAKE_BODY", "fixed-req-9", true, { request_id = "fixed-req-9" } },
      { a, "purchase_request", "SNAKE_BODY", "fixed-req-9", false, VERDICT.DUPLICATE },
    }) do
      local ok, err, msg = c[1][c[2]](c[1], c[3], c[4])
      check_cmd(ok, err, msg, c[5], c[6], seen)
    end
    assert.is_true(#a_sent == 5 and #b_sent == 3)
    for i = 1, 3 do assert.are_not.equal(a_sent[i].message.request_id, b_sent[i].message.request_id) end
    assert_legal(a_sent)
    assert_legal(b_sent)
  end)
end)
