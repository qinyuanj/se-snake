local Core = require("server.core.api")
local Kernel = require("common.kernel.api")
local Protocol = require("common.protocol.api").Protocol

local Config = Kernel.Config
local FIXED_SEED = 20261220

local function enter_message(seq, request_id)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, seq, {
    request_id = request_id,
  })
end

local function select_color_message(seq, request_id, color_index)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, seq, {
    request_id = request_id,
    color_index = color_index,
  })
end

local function add_players(sim, account_ids, tick)
  for _, account_id in ipairs(account_ids) do
    assert.are.equal(true, sim:submit(
      account_id,
      enter_message(1, account_id .. ":enter"),
      tick
    ))
    assert.are.equal(true, sim:submit(
      account_id,
      select_color_message(2, account_id .. ":color", 1),
      tick
    ))
  end
end

local function account_ids(prefix, count)
  local result = {}
  for index = 1, count do
    result[index] = prefix .. index
  end
  return result
end

local function snakes_of_kind(snapshot, kind)
  local matched = {}
  for _, snake in ipairs(snapshot.snakes) do
    if snake.kind == kind then
      matched[#matched + 1] = snake
    end
  end
  return matched
end

local function npc_partition(snapshot)
  local alive = 0
  local leaving = 0
  local active = 0
  for _, snake in ipairs(snakes_of_kind(snapshot, Protocol.ENTITY_KINDS.NPC)) do
    alive = alive + 1
    if snake.leaving then
      leaving = leaving + 1
    else
      active = active + 1
    end
  end
  return alive, active, leaving
end

describe("server.core 公开门面：NPC 数量档位与生命周期", function()
  it("NPC 目标数量六档对照表覆盖全部人数边界", function()
    local cases = {
      { 0, 0 },
      { 1, 50 },
      { 49, 50 },
      { 50, 40 },
      { 59, 40 },
      { 60, 30 },
      { 69, 30 },
      { 70, 20 },
      { 79, 20 },
      { 80, 10 },
      { 89, 10 },
      { 90, 0 },
      { 100, 0 },
    }
    for _, case in ipairs(cases) do
      assert.are.equal(case[2], Core.NPC.target_count(case[1]), tostring(case[1]))
    end
  end)

  it("无人时不生成 NPC，有真人时按目标档位补足 NPC（含 1 人与 49 人边界）", function()
    local idle = Core.Simulation.new({ seed = FIXED_SEED })
    for _ = 1, 5 do
      idle:step()
    end
    assert.are.same({}, idle:snapshot().snakes)

    local single = Core.Simulation.new({ seed = FIXED_SEED })
    add_players(single, account_ids("solo-", 1), 1)
    assert.are.equal(1, single:step())
    local single_snapshot = single:snapshot()
    local single_npcs = snakes_of_kind(single_snapshot, Protocol.ENTITY_KINDS.NPC)
    assert.are.equal(50, #single_npcs)
    assert.are.equal(1, #snakes_of_kind(single_snapshot, Protocol.ENTITY_KINDS.PLAYER))
    for _, npc in ipairs(single_npcs) do
      assert.is_nil(npc.account_id)
      assert.is_false(npc.leaving)
      assert.are.equal(Config.SCORE.INITIAL, npc.score)
      assert.are.equal(Config.SPAWN.PROTECTION_S * Config.TICK_RATE, npc.buffs.protection_ticks)
      assert.are.equal(0, npc.attributes.speed_tier)
      assert.are.equal(0, npc.attributes.size_tier)
      assert.are.equal(0, npc.attributes.magnet_tier)
      assert.is_nil(npc.held_skill)
    end

    local boundary = Core.Simulation.new({ seed = FIXED_SEED })
    add_players(boundary, account_ids("edge-", 49), 1)
    assert.are.equal(1, boundary:step())
    local boundary_snapshot = boundary:snapshot()
    assert.are.equal(49, #snakes_of_kind(boundary_snapshot, Protocol.ENTITY_KINDS.PLAYER))
    assert.are.equal(50, #snakes_of_kind(boundary_snapshot, Protocol.ENTITY_KINDS.NPC))
  end)

  it("真人增加跨档时把多余 NPC 标记为待退场，覆盖 49/50 至 89/90 全部边界", function()
    local sim = Core.Simulation.new({ seed = FIXED_SEED })
    local added = 49
    add_players(sim, account_ids("edge-", 49), 1)
    assert.are.equal(1, sim:step())
    local alive, active, leaving = npc_partition(sim:snapshot())
    assert.are.equal(50, alive)
    assert.are.equal(50, active)
    assert.are.equal(0, leaving)

    local steps = {
      { add = 1, active = 40, leaving = 10 },
      { add = 10, active = 30, leaving = 20 },
      { add = 10, active = 20, leaving = 30 },
      { add = 10, active = 10, leaving = 40 },
      { add = 10, active = 0, leaving = 50 },
    }
    for _, step_case in ipairs(steps) do
      local ids = {}
      for i = 1, step_case.add do
        added = added + 1
        ids[i] = "edge-" .. added
      end
      local tick = sim:snapshot().tick + 1
      add_players(sim, ids, tick)
      assert.are.equal(tick, sim:step())
      local snapshot = sim:snapshot()
      alive, active, leaving = npc_partition(snapshot)
      assert.are.equal(50, alive)
      assert.are.equal(step_case.active, active)
      assert.are.equal(step_case.leaving, leaving)
    end
  end)
end)
