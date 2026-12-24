local dkjson = require('dkjson')
local lfs = require('lfs')
local smoke = require('tools.smoke')
local runner = require('tools.playtest_runner')
local fake = require('tests.native.playtest_fake')

local has_arg = fake.has_arg
local arg_value = fake.arg_value

local function all_logs(calls)
  return table.concat(calls.logs, '\n')
end

local function report_of(calls)
  local body = calls.files['D:/fake/repo/evidence/playtest-20261224-160000/report.json']
  assert.is_string(body)
  return dkjson.decode(body)
end

local function index_of_argv(calls, predicate)
  for index, argv in ipairs(calls.argv) do
    if predicate(argv) then return index end
  end
  return nil
end

describe('smoke --tier core 深检编排与日志游标', function()
  it('导出已转义的 .NET 标记正则常量', function()
    assert.are.equal('\\[TEST:', runner.MARKER_PATTERN)
    assert.are.equal('\\[TEST:END\\]', runner.END_PATTERN)
  end)

  it('注入 core_live_playtest.lua --file，首轮按会话 grep、游标续读不带 --play-session 并采截图与汇总报告', function()
    local deps, calls = fake.make({
      grep_pages = {
        {
          matches = {
            '[TEST:BEGIN] core_live_playtest',
            '[TEST:SCENE] === 选色与3D ===',
            '[TEST:PASS] local_snake_present',
            '[TEST:GEOM] head_color r=252 g=191 b=73',
            '[TEST:SCREENSHOT_REQUEST] core_final',
          },
          cursor = { fileIdentity = 'win:logA', offset = 500 },
        },
        {
          matches = {
            '[TEST:PASS] skill_cast_ok',
            '[TEST:END] core_live_playtest | passed=42 failed=0',
          },
          cursor = { fileIdentity = 'win:logA', offset = 900 },
        },
      },
    })
    assert.are.equal(0, smoke.run(deps, smoke.parse_args({ '--tier', 'core', '--timeout', '5' })))
    local file_execs = 0
    for _, entry in ipairs(calls.exec) do
      if entry.file then
        file_execs = file_execs + 1
        assert.are.equal('client', entry.platform)
        assert.is_truthy(entry.file:find('client/test/ui/core_live_playtest.lua', 1, true), entry.file)
      end
    end
    assert.are.equal(1, file_execs)
    assert.are.equal(2, #calls.greps)
    local first, second = calls.greps[1], calls.greps[2]
    assert.is_true(has_arg(first, 'grep'))
    assert.are.equal('ps-1', arg_value(first, '--play-session'))
    local first_pattern = nil
    for i, v in ipairs(first) do if v == 'grep' then first_pattern = first[i + 1] end end
    assert.are.equal('\\[TEST:', first_pattern)
    assert.are.equal('0', arg_value(first, '--context'))
    assert.is_false(has_arg(second, 'grep'))
    assert.are.equal('win:logA@500', arg_value(second, '--cursor'))
    assert.are.equal('\\[TEST:', arg_value(second, '--pattern'))
    assert.is_false(has_arg(second, '--play-session'), '游标续读严禁再带 --play-session')
    assert.are.equal('0', arg_value(second, '--context'))

    assert.is_true(#calls.screenshots >= 1)
    local shot_index = index_of_argv(calls, function(a) return has_arg(a, 'screenshot') end)
    local stop_index = index_of_argv(calls, function(a) return has_arg(a, 'play') and has_arg(a, 'stop') end)
    assert.is_true(shot_index ~= nil and stop_index ~= nil and shot_index < stop_index, '截图必须在停止试玩前完成')

    local report = report_of(calls)
    assert.are.equal('core', report.tier)
    assert.are.equal('ps-1', report.play_session)
    assert.is_true(report.ok)
    assert.are.equal(42, report.passed)
    assert.are.equal(0, report.failed)
    assert.is_true(#report.geom >= 1)
    assert.is_true(#report.screenshots >= 1)
    assert.are.equal(0, report.summary.errorCount)
    assert.are.equal(0, report.summary.warningCount)
    assert.are.equal(1, calls.stops)
  end)

  it('[TEST:FAIL] 标记或 END failed>0 时深检失败返回 1（即使 END 虚报 failed=0 也不放过）', function()
    local deps1 = fake.make({
      grep_pages = {
        { matches = { '[TEST:BEGIN] core_live_playtest', '[TEST:FAIL] skill_world_missing | x' }, cursor = { fileIdentity = 'f', offset = 10 } },
        { matches = { '[TEST:END] core_live_playtest | passed=5 failed=1' }, cursor = { fileIdentity = 'f', offset = 20 } },
      },
    })
    assert.are.equal(1, smoke.run(deps1, { tier = 'core', timeout = 5 }))

    local deps2, calls2 = fake.make({
      grep_pages = {
        { matches = { '[TEST:BEGIN] core_live_playtest', '[TEST:FAIL] buff_missing' }, cursor = { fileIdentity = 'f', offset = 10 } },
        { matches = { '[TEST:END] core_live_playtest | passed=5 failed=0' }, cursor = { fileIdentity = 'f', offset = 20 } },
      },
    })
    assert.are.equal(1, smoke.run(deps2, { tier = 'core', timeout = 5 }))
    assert.are.equal(1, report_of(calls2).failed)
  end)

  it('会话隔离：忽略 BEGIN 前旧 END 与其他套件 END，仅按新 play_session 拉取结束标记', function()
    local deps, calls = fake.make({
      initial_status = { in_game_runtime = true, editor_state = 'playing', play_session = 'old-session' },
      ready_status = { in_game_runtime = true, editor_state = 'playing', play_session = 'new-session' },
      grep_pages = {
        {
          matches = { '[TEST:END] core_live_playtest | passed=999 failed=0', '[TEST:BEGIN] core_live_playtest' },
          cursor = { fileIdentity = 'win:b', offset = 200 },
        },
        {
          matches = { '[TEST:END] other_suite | passed=888 failed=0' },
          cursor = { fileIdentity = 'win:b', offset = 300 },
        },
        {
          matches = { '[TEST:END] core_live_playtest | passed=7 failed=0' },
          cursor = { fileIdentity = 'win:b', offset = 400 },
        },
      },
    })
    assert.are.equal(0, smoke.run(deps, { tier = 'core', timeout = 5 }))
    assert.are.equal(3, #calls.greps)
    assert.are.equal('new-session', arg_value(calls.greps[1], '--play-session'))
    assert.are.equal('win:b@200', arg_value(calls.greps[2], '--cursor'))
    assert.are.equal('win:b@300', arg_value(calls.greps[3], '--cursor'))
    assert.is_false(has_arg(calls.greps[2], '--play-session'))
    assert.is_false(has_arg(calls.greps[3], '--play-session'))
    assert.are.equal(7, report_of(calls).passed)
  end)

  it('log grep 或游标续读非 0 退出码立即报错失败，绝不当作 0 匹配吞掉', function()
    local deps_exit, calls_exit = fake.make({ log_exit = 3, timeout = 5 })
    assert.are.equal(1, smoke.run(deps_exit, { tier = 'core', timeout = 5 }))
    assert.are.equal(1, #calls_exit.greps, '非零退出码应立即失败而非轮询至超时')
    assert.is_truthy(all_logs(calls_exit):find('退出码 3', 1, true), all_logs(calls_exit))

    local deps_cont = fake.make({
      log_pages_by_call = {
        [1] = { matches = {}, cursor = { fileIdentity = 'win:c', offset = 77 } },
        [2] = { exit = 2, raw = { success = false, error = 'cursor 参数错误' } },
      },
    })
    assert.are.equal(1, smoke.run(deps_cont, { tier = 'core', timeout = 5 }))

    local deps_missing_cursor = fake.make({})
    local base = deps_missing_cursor.capture_split
    deps_missing_cursor.capture_split = function(spec)
      local code, out, err = base(spec)
      if has_arg(spec.argv, 'grep') then
        return 0, dkjson.encode({ success = true, summary = { matchCount = 0 }, matches = {} }), ''
      end
      return code, out, err
    end
    assert.are.equal(1, smoke.run(deps_missing_cursor, { tier = 'core', timeout = 2 }))
  end)

  it('运行期 log trace 出现错误时早退失败而非等满深检超时', function()
    local deps, calls = fake.make({
      trace_sequence = {
        { error_count = 0, warning_count = 0 },
        { error_count = 3, warning_count = 0 },
      },
      grep_pages = { { matches = { '[TEST:BEGIN] core_live_playtest' }, cursor = { fileIdentity = 'f', offset = 10 } } },
    })
    assert.are.equal(1, smoke.run(deps, { tier = 'core', timeout = 10 }))
    assert.is_true(#calls.greps < 5, '错误早退不应轮询满 10 秒，实际 grep 次数 ' .. #calls.greps)
  end)

  it('深检超时未见 END 返回 1 并停止本轮试玩、写失败报告', function()
    local deps, calls = fake.make({
      grep_pages = { { matches = { '[TEST:BEGIN] core_live_playtest' }, cursor = { fileIdentity = 'f', offset = 10 } } },
    })
    assert.are.equal(1, smoke.run(deps, { tier = 'core', timeout = 2 }))
    assert.are.equal(2, #calls.greps)
    assert.are.equal(1, calls.stops)
    local report = report_of(calls)
    assert.is_false(report.ok)
    assert.is_true(report.failed >= 1)
  end)

  it('深检截图请求抓图失败或 END 兜底截图未落盘时失败返回 1', function()
    local deps_req = fake.make({
      shot_fail_times = 5,
      grep_pages = { {
        matches = { '[TEST:BEGIN] core_live_playtest', '[TEST:SCREENSHOT_REQUEST] core_final' },
        cursor = { fileIdentity = 'f', offset = 10 },
      } },
    })
    assert.are.equal(1, smoke.run(deps_req, { tier = 'core', timeout = 5 }))

    local deps_end = fake.make({
      shot_no_file = true,
      grep_pages = { {
        matches = { '[TEST:BEGIN] core_live_playtest', '[TEST:END] core_live_playtest | passed=3 failed=0' },
        cursor = { fileIdentity = 'f', offset = 10 },
      } },
    })
    assert.are.equal(1, smoke.run(deps_end, { tier = 'core', timeout = 5 }))
  end)
end)

describe('core_live_playtest.lua Studio 资产静态契约', function()
  it('带 Studio 守卫、经公开模块与框架接口、固定 10 技能顺序、订阅清理且无禁写多槽染色', function()
    local path = lfs.currentdir() .. '/client/test/ui/core_live_playtest.lua'
    local file = io.open(path, 'rb')
    assert.is_not_nil(file, '缺少 client/test/ui/core_live_playtest.lua')
    local source = file and file:read('a') or ''
    if file then file:close() end
    assert.is_truthy(source:find('IsStudio()', 1, true))
    assert.is_truthy(source:find('require("client.test.ui.api")', 1, true))
    assert.is_truthy(source:find('playtest_helpers', 1, true))
    assert.is_truthy(source:find('on_message', 1, true))
    assert.is_truthy(source:find('dispose', 1, true))
    assert.is_truthy(source:find('safeClick', 1, true))
    assert.is_truthy(source:find('finish(', 1, true))
    local order = { 'InkBomb', 'FireRing', 'MudSwamp', 'AutoTurret', 'Scalpel', 'GoldenBell', 'Vacuum', 'SpeedBoots', 'Giantize', 'DisguiseMine' }
    local last_pos = 0
    local block_start = assert(source:find('SKILL_ORDER', 1, true))
    for _, skill in ipairs(order) do
      local pos = source:find('"' .. skill .. '"', block_start, true)
      assert.is_not_nil(pos, 'SKILL_ORDER 缺少技能 ' .. skill)
      assert.is_true(pos > last_pos, '技能顺序不符合约定: ' .. skill)
      last_pos = pos
    end
    assert.is_nil(source:find('ModelColor2', 1, true))
    assert.is_nil(source:find('ModelColor3', 1, true))
    assert.is_nil(source:find('ModelColor4', 1, true))
    assert.is_truthy(source:find('quick.kill', 1, true), '阵亡阶段必须发送 GM quick.kill')
  end)
end)
