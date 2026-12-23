local Core = require("server.arena.api")
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol

local Config = Kernel.Config
local DevConfig = Kernel.DevConfig
local Formulas = Kernel.Formulas
local FIXED_SEED = 20261220
local TICK_RATE = Config.TICK_RATE

local function to_unit(value, min_value, max_value)
  return (value - min_value) / (max_value - min_value)
end

local function new_clamped_rng()
  local floats, ints = {}, {}
  local rng = { int_default = 1, float_default = 0.5 }
  function rng:push_float(value) floats[#floats + 1] = value end
  function rng:push_int(value) ints[#ints + 1] = value end
  function rng:range_float(lo, hi)
    local u = #floats > 0 and table.remove(floats, 1) or self.float_default
    return lo + (hi - lo) * u
  end
  function rng:range_int(lo, hi)
    local v = #ints > 0 and table.remove(ints, 1) or self.int_default
    if v < lo then v = lo elseif v > hi then v = hi end
    return v
  end
  return rng
end

local function run_turret_compaction_case()
  local rng = new_clamped_rng()
  local half_w = Config.ARENA.WIDTH_M / 2
  local spawn_min = -half_w + Config.SPAWN.BOUNDARY_MARGIN_M
  local spawn_max = half_w - Config.SPAWN.BOUNDARY_MARGIN_M
  local nat_min = -half_w + Config.NATURAL_SPAWN_POOL.BOUNDARY_MARGIN_M
  local nat_max = half_w - Config.NATURAL_SPAWN_POOL.BOUNDARY_MARGIN_M
  local turret_kind = Protocol.PLACED_KINDS.AUTO_TURRET
  local sim = Core.Simulation.new({ seed = FIXED_SEED, rng = rng, npc_enabled = true })

  local seq_counter = 5000
  local function next_seq() seq_counter = seq_counter + 1 return seq_counter end
  local function submit_enter_color(acc, tick, color)
    local s1, s2 = next_seq(), next_seq()
    assert.is_true(sim:submit(acc, Protocol.new_message(
      Protocol.MESSAGE_TYPES.ENTER_ROOM, s1, { request_id = acc .. "-e-" .. s1 }
    ), tick))
    assert.is_true(sim:submit(acc, Protocol.new_message(
      Protocol.MESSAGE_TYPES.SELECT_COLOR, s2, { request_id = acc .. "-c-" .. s2, color_index = color or 1 }
    ), tick))
  end
  local function gm_grant(acc, skill, tick)
    local seq = next_seq()
    assert.is_true(sim:submit_gm(acc, Protocol.new_message(Protocol.MESSAGE_TYPES.GM_COMMAND, seq, {
      request_id = acc .. "-gm-" .. seq, action = "skill.grant", skill = skill,
    }), tick))
  end
  local function cast(acc, skill, tick)
    local seq = next_seq()
    assert.is_true(sim:submit(acc, Protocol.new_message(Protocol.MESSAGE_TYPES.CAST_SKILL, seq, {
      request_id = acc .. "-cast-" .. seq, skill = skill,
    }), tick))
  end
  local function blockers(snap, except_id)
    local b = {}
    for _, s in ipairs(snap.snakes) do
      if s.entity_id ~= except_id then
        b[#b + 1] = { x = s.x_m, y = s.y_m }
        for _, seg in ipairs(s.segments) do b[#b + 1] = { x = seg.x_m, y = seg.y_m } end
      end
    end
    return b
  end
  local function min_dist(b, x, y)
    local best = math.huge
    for _, p in ipairs(b) do
      local d = math.sqrt((p.x - x)^2 + (p.y - y)^2)
      if d < best then best = d end
    end
    return best
  end
  local function find_safe_near(b, cx, cy, radius_min, radius_max, extra_ok)
    for r = radius_min, radius_max, 0.25 do
      for deg = 0, 359, 5 do
        local rad = math.rad(deg)
        local x, y = cx + math.cos(rad) * r, cy + math.sin(rad) * r
        if math.abs(x) < 88 and math.abs(y) < 88 then
          local d = min_dist(b, x, y)
          if d >= 6.0 and (extra_ok == nil or extra_ok(x, y)) then return x, y end
        end
      end
    end
    return nil, nil
  end

  submit_enter_color("solo", 1, 1)
  rng:push_float(to_unit(0, -math.pi, math.pi))
  rng:push_float(to_unit(-80, spawn_min, spawn_max))
  rng:push_float(to_unit(-80, spawn_min, spawn_max))
  assert.are.equal(1, sim:step())
  sim:drain_events()

  local feed_ids = {}
  for _, s in ipairs(sim:snapshot().snakes) do
    if s.kind == Protocol.ENTITY_KINDS.NPC then feed_ids[#feed_ids + 1] = s.entity_id end
  end

  local tick = 1
  local cast_tick = nil
  local victim_id, pv_id, t2_id, t1_id = nil, nil, nil, nil
  local target_acc_a, target_acc_b = "turret-a", "turret-b"
  local violations = {}
  local ready_checks = 0
  local victim_died_tick, victim_died_by_turret = nil, false
  local pv_kept_on_death_tick = false
  local i_pv, i_t2 = nil, nil

  while tick < 220 do
    tick = tick + 1
    local before = sim:snapshot()
    if tick % 6 == 0 and tick <= 60 then
      local tid = feed_ids[tick // 6]
      for _, s in ipairs(before.snakes) do
        if s.entity_id == tid then
          rng:push_int(861)
          rng:push_float(to_unit(s.x_m, nat_min, nat_max))
          rng:push_float(to_unit(s.y_m, nat_min, nat_max))
          break
        end
      end
    end
    if tick == 61 then
      for i = 1, 49 do submit_enter_color("extra-" .. i, tick, (i % 12) + 1) end
    end
    if tick == 63 then
      local owned_count = {}
      for _, p in ipairs(before.placed) do
        if p.kind == turret_kind then owned_count[p.owner_id] = (owned_count[p.owner_id] or 0) + 1 end
      end
      local candidates = {}
      for _, s in ipairs(before.snakes) do
        if s.kind == Protocol.ENTITY_KINDS.NPC and s.leaving and owned_count[s.entity_id] then
          candidates[#candidates + 1] = s
        end
      end
      table.sort(candidates, function(a, b)
        if a.score ~= b.score then return a.score < b.score end
        return a.entity_id < b.entity_id
      end)
      local v = candidates[1]
      assert.is_not_nil(v, "夹具在 63 拍应存在持有炮台的待退场 NPC")
      victim_id = v.entity_id
      for _, p in ipairs(before.placed) do
        if p.kind == turret_kind and p.owner_id == victim_id then pv_id = p.entity_id break end
      end
      local b_all = blockers(before)
      local b_without_v = blockers(before, victim_id)
      local xa, ya = find_safe_near(b_all, v.x_m, v.y_m, 6, 7, function(x, y)
        return min_dist(b_without_v, x, y) >= 9.0
      end)
      assert.is_not_nil(xa)
      local xb, yb = find_safe_near(b_all, 70, 70, 0, 30)
      assert.is_not_nil(xb)
      rng:push_float(to_unit(0, -math.pi, math.pi))
      rng:push_float(to_unit(xa, spawn_min, spawn_max))
      rng:push_float(to_unit(ya, spawn_min, spawn_max))
      rng:push_float(to_unit(0, -math.pi, math.pi))
      rng:push_float(to_unit(xb, spawn_min, spawn_max))
      rng:push_float(to_unit(yb, spawn_min, spawn_max))
      submit_enter_color(target_acc_a, tick, 2)
      submit_enter_color(target_acc_b, tick, 3)
      cast_tick = tick
    elseif cast_tick ~= nil and tick == cast_tick + 1 then
      gm_grant(target_acc_a, Protocol.SKILLS.AUTO_TURRET, tick)
      gm_grant(target_acc_b, Protocol.SKILLS.AUTO_TURRET, tick)
      cast(target_acc_a, Protocol.SKILLS.AUTO_TURRET, tick)
      cast(target_acc_b, Protocol.SKILLS.AUTO_TURRET, tick)
    end

    assert.are.equal(tick, sim:step())
    local after = sim:snapshot()
    local events = sim:drain_events()

    if cast_tick ~= nil and tick == cast_tick + 1 then
      for _, p in ipairs(after.placed) do
        if p.kind == turret_kind then
          for _, s in ipairs(after.snakes) do
            if s.account_id == target_acc_a and s.entity_id == p.owner_id then t1_id = p.entity_id end
            if s.account_id == target_acc_b and s.entity_id == p.owner_id then t2_id = p.entity_id end
          end
        end
      end
      for i, p in ipairs(before.placed) do if p.entity_id == pv_id then i_pv = i end end
      for i, p in ipairs(after.placed) do if p.entity_id == t2_id then i_t2 = i end end
    end

    if cast_tick ~= nil and tick > cast_tick + 1 then
      local after_by_id = {}
      for _, p in ipairs(after.placed) do after_by_id[p.entity_id] = p end
      for _, p in ipairs(before.placed) do
        if p.kind == turret_kind and (p.cooldown_ticks or 0) <= 1 and p.remaining_ticks > 1 then
          local ap = after_by_id[p.entity_id]
          if ap ~= nil then
            ready_checks = ready_checks + 1
            if (ap.cooldown_ticks or 0) < 2 then
              violations[#violations + 1] = {
                tick = tick, turret_id = p.entity_id, after_cd = ap.cooldown_ticks,
              }
            end
          end
        end
      end
    end

    if victim_id ~= nil and victim_died_tick == nil then
      for _, e in ipairs(events) do
        if e.event_type == Protocol.EVENT_TYPES.DEATH and e.entity_id == victim_id then
          victim_died_tick = tick
          victim_died_by_turret = e.cause == Protocol.DEATH_CAUSES.AUTO_TURRET
          local after_ids = {}
          for _, p in ipairs(after.placed) do after_ids[p.entity_id] = true end
          pv_kept_on_death_tick = after_ids[pv_id] == true and after_ids[t2_id] == true
        end
      end
    end
    if victim_died_tick ~= nil and tick >= victim_died_tick + 2 then break end
  end

  return {
    t1_id = t1_id, t2_id = t2_id, i_pv = i_pv, i_t2 = i_t2,
    victim_died_tick = victim_died_tick, victim_died_by_turret = victim_died_by_turret,
    pv_kept_on_death_tick = pv_kept_on_death_tick,
    violations = violations, ready_checks = ready_checks,
  }
end

local MINE_TICK_TARGET = 116
local MINE_STEP_M = Formulas.effectiveSpeedMps(0, 0, false, false, false) / TICK_RATE
local MINE_BODY_LEVELS = 5
local MINE_M_X0, MINE_M_Y0 = -40, 0
local MINE_X = MINE_M_X0 + (MINE_TICK_TARGET - 1) * MINE_STEP_M + 0.25
local MINE_Q_X0 = MINE_X + Config.SKILLS.DisguiseMine.PLACE_BEHIND_M
local MINE_C_X0 = -38
local MINE_C_Y0 = -12
local HALF_W = Config.ARENA.WIDTH_M / 2
local SAFE_MIN = -HALF_W + Config.SPAWN.BOUNDARY_MARGIN_M
local SAFE_MAX = HALF_W - Config.SPAWN.BOUNDARY_MARGIN_M

-- 预先经公开门面搜索并固化的 C 航向序列（tick 2..116），使 C 在第 115 拍距 M 所有蛇体 >1m，
-- 第 116 拍移动后恰好贴身 M 的第 2 节蛇身且远离 M 蛇头与地雷。
local MINE_C_DIRS = {
  {30.833333333333336,10}, {30.507284133088731,9.9306961030607468}, {30.190321154050999,9.8275186780558617}, {29.873358175013266,9.7243412530509765}, {29.556395195975533,9.6211638280460914},
  {29.2394322169378,9.5179864030412062}, {28.922469237900067,9.4148089780363211}, {28.605506258862334,9.311631553031436}, {28.288543279824601,9.2084541280265508}, {27.971580300786869,9.1052767030216657},
  {27.654617321749136,9.0020992780167788}, {27.337654342711403,8.8989218530118919}, {27.02069136367367,8.795744428007005}, {26.703728384635937,8.692567003002118}, {26.386765405598204,8.5893895779972311},
  {26.069802426560472,8.4862121529923442}, {25.752839447522739,8.3830347279874573}, {25.435876468485006,8.2798573029825704}, {25.118913489447273,8.1766798779776835}, {24.801950510409544,8.0735024529727966},
  {24.484987531371814,7.9703250279679096}, {24.168024552334085,7.8671476029630245}, {23.851061573296356,7.7639701779581394}, {23.534098594258626,7.6607927529532525}, {23.217135615220897,7.5576153279483673},
  {22.900172636183168,7.4544379029434822}, {22.583209657145439,7.3512604779385953}, {22.266246678107709,7.2480830529337084}, {21.94928369906998,7.1449056279288232}, {21.632320720032251,7.0417282029239381},
  {21.315357740994521,6.9385507779190512}, {20.998394761956792,6.8353733529141643}, {20.681431782919063,6.7321959279092791}, {20.364468803881334,6.629018502904394}, {20.047505824843604,6.5258410778995071},
  {19.730542845805875,6.4226636528946219}, {19.413579866768146,6.3194862278897368}, {19.096616887730416,6.2163088028848499}, {18.779653908692687,6.113131377879963}, {18.462690929654958,6.0099539528750778},
  {18.145727950617228,5.9067765278701918}, {17.828764971579499,5.8035991028653058}, {17.51180199254177,5.7004216778604198}, {17.194839013504041,5.5972442528555337}, {16.877876034466311,5.4940668278506477},
  {16.560913055428582,5.3908894028457617}, {16.243950076390853,5.2877119778408757}, {15.926987097353123,5.1845345528359896}, {15.610024118315394,5.0813571278311036}, {15.293061139277665,4.9781797028262176},
  {14.976098160239935,4.8750022778213316}, {14.659135181202206,4.7718248528164455}, {14.342172202164477,4.6686474278115595}, {14.025209223126748,4.5654700028066735}, {13.708246244089018,4.4622925778017875},
  {13.391283265051289,4.3591151527969014}, {13.07432028601356,4.2559377277920154}, {12.75735730697583,4.1527603027871294}, {12.440394327938101,4.0495828777822434}, {12.123431348900372,3.9464054527773573},
  {11.806468369862642,3.8432280277724713}, {11.489505390824913,3.7400506027675853}, {11.172542411787184,3.6368731777626992}, {10.855579432749455,3.5336957527578132}, {10.538616453711725,3.4305183277529272},
  {10.221653474673996,3.3273409027480412}, {9.9046904956362667,3.2241634777431551}, {9.5877275165985374,3.1209860527382691}, {9.2707645375608081,3.0178086277333831}, {8.9538015585230788,2.9146312027284971},
  {8.6368385794853495,2.811453777723611}, {8.3198756004476202,2.708276352718725}, {8.0029126214098909,2.605098927713839}, {7.6859496423721616,2.501921502708953}, {7.3689866633344323,2.3987440777040669},
  {7.052023684296703,2.2955666526991809}, {6.7350607052589737,2.1923892276942949}, {6.4180977262212444,2.0892118026894089}, {6.1011347471835151,1.9860343776845228}, {5.7841717681457858,1.8828569526796368},
  {5.4672087891080565,1.7796795276747512}, {5.1502458100703272,1.6765021026698657}, {4.8332828310325979,1.5733246776649801}, {4.5163198519948686,1.4701472526600945}, {4.1993568729571393,1.3669698276552085},
  {3.88239389391941,1.2637924026503229}, {3.5654309148816807,1.1606149776454373}, {3.2484679358439514,1.0574375526405517}, {2.9315049568062221,0.95426012763566614}, {2.6145419777684928,0.85108270263078056},
  {0.87435688667779954,0.48528345811402401}, {0.75435398658659358,0.65646786891737008}, {0.60833146444809749,0.79368307866706667}, {0.53684254133810583,0.84368245555401011}, {0.70052268962922037,0.71363012920885216},
  {0.83358663490272278,0.55238874183997888}, {0.93021884423850987,0.36700531579742957}, {0.98471351790381589,0.17418176614528627}, {0.9994095904566529,-0.034357975831897689}, {0.97042666820724477,-0.24139610939736789},
  {0.89903144393338186,-0.43788407463512363}, {0.89903144393338186,-0.43788407463512363}, {0.78834423152812783,-0.6152344046104099}, {0.81443005031767579,-0.58026174536974962}, {0.91727600028043588,-0.39825210521669024},
  {0.98003258745234423,-0.1988369370400358}, {0.99999985320154006,0.00054184582524746195}, {0.99137399075889177,0.13106338331810602}, {0.99137399075889177,0.13106338331810602}, {0.94246048086074441,0.33431757658809136},
  {0.85235692552184017,0.52296048752745772}, {0.75435398658659358,0.65646786891737008}, {0.60833146444809749,0.79368307866706667}, {0.43002197154167437,0.90281842249225919}, {0.23291845500452174,0.97249626905109854},
}

local function run_mine_same_tick_case(with_mine)
  local spawns = {
    { MINE_M_X0, MINE_M_Y0 },
    { MINE_C_X0, MINE_C_Y0 },
    { MINE_Q_X0, 0 },
  }
  local floats = {}
  for _, sp in ipairs(spawns) do
    floats[#floats + 1] = to_unit(0, -math.pi, math.pi)
    floats[#floats + 1] = to_unit(sp[1], SAFE_MIN, SAFE_MAX)
    floats[#floats + 1] = to_unit(sp[2], SAFE_MIN, SAFE_MAX)
  end
  local rng = {
    range_int = function(_, lo) return lo end,
    range_float = function(_, lo, hi)
      local u = #floats > 0 and table.remove(floats, 1) or 0.5
      return lo + (hi - lo) * u
    end,
  }
  local sim = Core.Simulation.new({ seed = FIXED_SEED, rng = rng, npc_enabled = false })
  assert.is_true(sim:set_account_context("acc-m", {
    permanent_levels = { SNAKE_BODY = MINE_BODY_LEVELS },
  }))
  local seqs = {}
  local function send(acc, mtype, fields, tick, gm)
    seqs[acc] = (seqs[acc] or 0) + 1
    local seq = seqs[acc]
    if mtype ~= Protocol.MESSAGE_TYPES.DIRECTION_INPUT then
      fields.request_id = string.format("%s:req:%d", acc, seq)
    end
    local msg = Protocol.new_message(mtype, seq, fields)
    local ok, err
    if gm then ok, err = sim:submit_gm(acc, msg, tick) else ok, err = sim:submit(acc, msg, tick) end
    assert.is_true(ok, tostring(err))
  end
  for _, acc in ipairs({ "acc-m", "acc-c", "acc-q" }) do
    send(acc, Protocol.MESSAGE_TYPES.ENTER_ROOM, {}, 1)
    send(acc, Protocol.MESSAGE_TYPES.SELECT_COLOR, { color_index = 1 }, 1)
  end
  assert.are.equal(1, sim:step())
  sim:drain_events()
  local m_id, c_id, q_id = nil, nil, nil
  for _, s in ipairs(sim:snapshot().snakes) do
    if s.account_id == "acc-m" then m_id = s.entity_id end
    if s.account_id == "acc-c" then c_id = s.entity_id end
    if s.account_id == "acc-q" then q_id = s.entity_id end
  end
  send("acc-q", Protocol.MESSAGE_TYPES.GM_COMMAND, {
    action = "skill.grant", skill = Protocol.SKILLS.DISGUISE_MINE,
  }, 2, true)

  local result = {
    m_id = m_id, c_id = c_id, q_id = q_id,
    m_kill_deltas = 0, q_kill_deltas = 0,
    c_death = nil, m_death = nil,
  }
  for t = 2, MINE_TICK_TARGET do
    local before = sim:snapshot()
    local c_before = nil
    for _, s in ipairs(before.snakes) do
      if s.account_id == "acc-c" then c_before = s end
    end
    if t == 2 and with_mine then
      send("acc-q", Protocol.MESSAGE_TYPES.CAST_SKILL, {
        skill = Protocol.SKILLS.DISGUISE_MINE,
      }, t)
    end
    send("acc-m", Protocol.MESSAGE_TYPES.DIRECTION_INPUT, { direction_x = 1, direction_y = 0 }, t)
    send("acc-q", Protocol.MESSAGE_TYPES.DIRECTION_INPUT, { direction_x = 1, direction_y = 0 }, t)
    if c_before ~= nil then
      local dir = MINE_C_DIRS[t - 1]
      send("acc-c", Protocol.MESSAGE_TYPES.DIRECTION_INPUT, {
        direction_x = dir[1], direction_y = dir[2],
      }, t)
    end
    assert.are.equal(t, sim:step())
    local after = sim:snapshot()
    local events = sim:drain_events()
    for _, e in ipairs(events) do
      if e.event_type == Protocol.EVENT_TYPES.DEATH then
        if e.entity_id == c_id then
          result.c_death = { tick = e.tick, cause = e.cause, killer_id = e.killer_id }
        elseif e.entity_id == m_id then
          result.m_death = { tick = e.tick, cause = e.cause, killer_id = e.killer_id }
        end
      elseif e.event_type == Protocol.EVENT_TYPES.LEADERBOARD_DELTA
        and e.board == Protocol.LEADERBOARD_BOARDS.KILLS then
        if e.account_id == "acc-m" then result.m_kill_deltas = result.m_kill_deltas + e.delta end
        if e.account_id == "acc-q" then result.q_kill_deltas = result.q_kill_deltas + e.delta end
      end
    end
    if t == MINE_TICK_TARGET - 1 then
      local m, c, mine = nil, nil, nil
      for _, s in ipairs(after.snakes) do
        if s.account_id == "acc-m" then m = s elseif s.account_id == "acc-c" then c = s end
      end
      for _, p in ipairs(after.placed) do
        if p.kind == Protocol.PLACED_KINDS.DISGUISE_MINE then mine = p end
      end
      assert.is_not_nil(m)
      assert.is_not_nil(c)
      result.m_prev_x, result.m_prev_y = m.x_m, m.y_m
      result.c_prev_x, result.c_prev_y = c.x_m, c.y_m
      result.c_buffs_clean = c.buffs.speed_boots_ticks == 0
        and c.buffs.giantize_ticks == 0 and c.buffs.mud_slowed == false
        and c.buffs.protection_ticks == 0
      local best_d = math.sqrt((c.x_m - m.x_m)^2 + (c.y_m - m.y_m)^2)
      for _, seg in ipairs(m.segments) do
        local d = math.sqrt((c.x_m - seg.x_m)^2 + (c.y_m - seg.y_m)^2)
        if d < best_d then best_d = d end
      end
      result.c_min_body_dist = best_d
      if mine ~= nil then
        result.c_mine_dist = math.sqrt((c.x_m - mine.x_m)^2 + (c.y_m - mine.y_m)^2)
      end
    elseif t == MINE_TICK_TARGET then
      result.m_alive_end = false
      result.c_alive_end = false
      for _, s in ipairs(after.snakes) do
        if s.account_id == "acc-m" then result.m_alive_end = true end
        if s.account_id == "acc-c" then result.c_alive_end = true end
        if s.account_id == "acc-q" then result.q_alive_end = true end
      end
    end
  end
  return result
end

describe("R6阶段边界与生命周期行为", function()
  local original_flag

  before_each(function()
    original_flag = DevConfig.GM_ENABLED
    DevConfig.GM_ENABLED = true
  end)

  after_each(function()
    DevConfig.GM_ENABLED = original_flag
  end)

  it("AutoTurret 击杀待退场属主后其炮台留场且后续已就绪炮台不漏开火", function()
    local result = run_turret_compaction_case()
    assert.is_not_nil(result.t1_id)
    assert.is_not_nil(result.t2_id)
    assert.is_not_nil(result.i_pv)
    assert.is_not_nil(result.i_t2)
    assert.is_true(result.i_pv < result.i_t2, "受害属主的旧炮台必须位于 T2 之前才能在移除时左移 T2")
    assert.are.equal(94, result.victim_died_tick)
    assert.is_true(result.victim_died_by_turret, "受害 NPC 必须确实由 T1 炮台击杀")
    assert.is_true(result.pv_kept_on_death_tick, "受害属主阵亡后其炮台必须按规格 4.1 留场且 T2 仍在场")
    assert.is_true(result.ready_checks >= 20, "必须观测到多次就绪炮台开火不变量检查以防空转")
    assert.are.same({}, result.violations,
      "同拍所有已就绪炮台均须正常开火并进入 7/8 拍冷却，不得被跳过")
  end)

  it("伪装地雷阶段④炸死蛇后其蛇身立即失效，同拍不再撞死他人或记击杀", function()
    local control = run_mine_same_tick_case(false)
    assert.is_true(control.c_buffs_clean, "对照组 C 在第 115 拍不得带加速/变大/减速/保护状态")
    assert.is_true(control.c_min_body_dist > 1.0 and control.c_min_body_dist < 1.5,
      "第 115 拍 C 必须紧贴但未触碰 M 蛇身，实测最小距离 " .. tostring(control.c_min_body_dist))
    assert.is_true(control.m_alive_end, "无雷对照组 M 在第 116 拍必须存活，证明差异仅来自地雷")
    assert.is_false(control.c_alive_end)
    assert.is_not_nil(control.c_death)
    assert.are.equal(MINE_TICK_TARGET, control.c_death.tick)
    assert.are.equal(Protocol.DEATH_CAUSES.SNAKE_BODY, control.c_death.cause)
    assert.are.equal(control.m_id, control.c_death.killer_id)
    assert.are.equal(1, control.m_kill_deltas, "无雷对照组 C 撞 M 蛇身必须给 M 记 1 次人屠榜增量")

    local treated = run_mine_same_tick_case(true)
    assert.is_true(treated.c_buffs_clean)
    assert.is_near(control.m_prev_x, treated.m_prev_x, 1e-9)
    assert.is_near(control.m_prev_y, treated.m_prev_y, 1e-9)
    assert.is_near(control.c_prev_x, treated.c_prev_x, 1e-9)
    assert.is_near(control.c_prev_y, treated.c_prev_y, 1e-9)
    assert.is_near(control.c_min_body_dist, treated.c_min_body_dist, 1e-9)
    assert.is_true(treated.c_min_body_dist > 1.0)
    assert.is_not_nil(treated.c_mine_dist, "处理组第 115 拍地雷必须在场")
    assert.is_true(treated.c_mine_dist > Config.SNAKE.BASE_COLLISION_RADIUS_M + 0.5,
      "C 自身不得触碰地雷，实测 C 与地雷距离 " .. tostring(treated.c_mine_dist))

    assert.is_false(treated.m_alive_end, "M 必须在第 116 拍被地雷炸死")
    assert.is_not_nil(treated.m_death)
    assert.are.equal(MINE_TICK_TARGET, treated.m_death.tick)
    assert.are.equal(Protocol.DEATH_CAUSES.DISGUISE_MINE, treated.m_death.cause)
    assert.are.equal(treated.q_id, treated.m_death.killer_id)
    assert.is_true(treated.q_alive_end)
    assert.are.equal(1, treated.q_kill_deltas, "布雷者 Q 应获得炸死 M 的 1 次击杀增量")

    assert.is_nil(treated.c_death,
      "M 已在阶段④被地雷炸死并结算后，其蛇身不得在同拍阶段⑤撞死 C（实测 cause="
        .. tostring(treated.c_death and treated.c_death.cause) .. "）")
    assert.is_true(treated.c_alive_end, "C 在 M 被地雷炸死后应存活")
    assert.are.equal(0, treated.m_kill_deltas, "已死于地雷的 M 不得在同拍再拿蛇身击杀与人屠榜增量")
  end)
end)
