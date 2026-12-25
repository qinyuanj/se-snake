local dkjson = require('dkjson')
local smoke = require('tools.smoke')
local Protocol = require('common.arena_messages.api').Protocol
local fake = require('tests.native.playtest_fake')

local function all_logs(calls)
  return table.concat(calls.logs, '\n')
end

local function goods_exec_entries(calls)
  local list = {}
  for _, entry in ipairs(calls.exec) do
    if entry.platform == 'server' and type(entry.code) == 'string' and entry.code:find('GetGoodsInfo', 1, true) then
      list[#list + 1] = entry
    end
  end
  return list
end

local function report_of(calls)
  local body = calls.files['D:/fake/repo/evidence/playtest-20261224-160000/report.json']
  assert.is_string(body)
  return dkjson.decode(body)
end

describe('smoke 发布复核：商品只读可达性与生产 GM 边界', function()
  it('--release-check 在开发构建逐项查询 7 项正式商品且全部可售时通过，绝不支付或调 GetGoods', function()
    local deps, calls = fake.make({ server_gm = true, client_gm = true, ui_nodes = { { Name = 'gm_toggle', Visible = true } } })
    assert.are.equal(0, smoke.run(deps, smoke.parse_args({ '--release-check' })))
    assert.are.equal(7, #calls.goods_queries)
    local seen = {}
    for _, raw_id in ipairs(calls.goods_queries) do seen[raw_id] = (seen[raw_id] or 0) + 1 end
    for _, entry in ipairs(fake.GOODS_FIXTURE) do
      assert.are.equal(1, seen[entry.raw_id], '商品 RawId 应恰好查询一次: ' .. entry.product)
    end
    assert.are.equal(0, calls.prompt_calls)
    assert.are.equal(0, calls.get_goods_calls)
    local entries = goods_exec_entries(calls)
    assert.are.equal(1, #entries)
    assert.is_nil(entries[1].code:find('ShowGoodsPurchasePanel', 1, true))
    assert.is_nil(entries[1].code:find('GetGoods()', 1, true))
    assert.is_truthy(entries[1].code:find('goods_catalog', 1, true))
    local report = report_of(calls)
    assert.is_true(report.goods.ok)
    assert.are.equal(7, report.goods.total)
    assert.is_nil(report.prod_boundary)
  end)

  it('商品缺失、IsForSale=false、查询抛错或 RawId 错配均失败并打印具体商品键与原因，仍查满 7 项', function()
    local missing_goods = {}
    for _, e in ipairs(fake.GOODS_FIXTURE) do missing_goods[e.raw_id] = { RawId = e.raw_id, IsForSale = true } end
    missing_goods['ayx0SVBQdmOAyYV9'] = nil
    local deps_missing, calls_missing = fake.make({ server_gm = true, goods = missing_goods })
    assert.are.equal(1, smoke.run(deps_missing, { release_check = true }))
    assert.is_truthy(all_logs(calls_missing):find('SPEED', 1, true), all_logs(calls_missing))
    assert.are.equal(7, #calls_missing.goods_queries)

    local off_goods = {}
    for _, e in ipairs(fake.GOODS_FIXTURE) do off_goods[e.raw_id] = { RawId = e.raw_id, IsForSale = true } end
    off_goods['ayx0SFBQdmOAyYV8'].IsForSale = false
    local deps_off, calls_off = fake.make({ server_gm = true, goods = off_goods })
    assert.are.equal(1, smoke.run(deps_off, { release_check = true }))
    assert.is_truthy(all_logs(calls_off):find('SNAKE_BODY', 1, true))

    local deps_err, calls_err = fake.make({
      server_gm = true,
      goods_query_error = { ['ayx0W1BQdmOAyYWH'] = '平台商品服务超时' },
    })
    assert.are.equal(1, smoke.run(deps_err, { release_check = true }))
    assert.is_truthy(all_logs(calls_err):find('paradise_coin', 1, true))
    assert.is_truthy(all_logs(calls_err):find('平台商品服务超时', 1, true))
    assert.are.equal(7, #calls_err.goods_queries)

    local bad_raw_goods = {}
    for _, e in ipairs(fake.GOODS_FIXTURE) do bad_raw_goods[e.raw_id] = { RawId = e.raw_id, IsForSale = true } end
    bad_raw_goods['ayx0S1BQdmOAyYV/'].RawId = 'wrong-raw-id'
    local deps_raw, calls_raw = fake.make({ server_gm = true, goods = bad_raw_goods })
    assert.are.equal(1, smoke.run(deps_raw, { release_check = true }))
    assert.is_truthy(all_logs(calls_raw):find('MAGNET', 1, true))
  end)

  it('商品探针 exec 失败或返回条目数不为 7 时失败关闭返回 1', function()
    local deps = fake.make({ server_gm = true })
    local base = deps.capture_split
    deps.capture_split = function(spec)
      local has_goods = false
      for _, v in ipairs(spec.argv) do
        if type(v) == 'string' and v:find('GetGoodsInfo', 1, true) then has_goods = true end
      end
      if has_goods then return 0, dkjson.encode({ success = true, execution_mode = 'sync_eval', result = { ok = true, items = {} } }), '' end
      return base(spec)
    end
    assert.are.equal(1, smoke.run(deps, { release_check = true }))
  end)

  it('实测生产构建自动复核：零 gm_ 节点、send_gm 拒绝、双路伪造被拒、正常转向生效并恢复朝向', function()
    local deps, calls, prod = fake.make({ server_gm = false, client_gm = false, initial_score = 200, initial_heading = 0.4 })
    assert.are.equal(0, smoke.run(deps, { timeout = 5 }))
    assert.are.equal(2, #calls.remote_fires)
    local names = {}
    for _, fire in ipairs(calls.remote_fires) do names[fire.name] = (names[fire.name] or 0) + 1 end
    assert.are.equal(1, names[Protocol.CHANNELS.COMMAND])
    assert.are.equal(1, names['snake_gm_dev'])
    assert.are.equal(0, calls.forged_applied)
    assert.are.equal(200, prod.score)
    assert.is_true(math.abs(prod.heading - 0.4) < 0.05, '恢复朝向应回到原朝向，实际 ' .. tostring(prod.heading))
    assert.is_true(#calls.directions >= 2)
    for _, remote in ipairs(calls.created_remotes) do
      assert.is_true(remote.destroyed, '临时 RemoteEvent 句柄必须 Destroy 清理')
    end
    for _, entry in ipairs(calls.exec) do
      if entry.platform == 'server' and entry.code then
        assert.is_nil(entry.code:find('RemoteEvent.New', 1, true), '服务端探针禁止新建 RemoteEvent')
      end
    end
    local report = report_of(calls)
    assert.is_true(report.prod_boundary.ok)

    local deps_broken = fake.make({ server_gm = false, client_gm = false, remote_new_fail_main = true })
    assert.are.equal(1, smoke.run(deps_broken, { timeout = 5 }), '主通道伪造包根本未发出时不得把 score 未变故判为拦截通过')
  end)

  it('--expect-mode prod 在双端生产开关一致且边界通过时退出 0', function()
    local deps, calls = fake.make({ server_gm = false, client_gm = false })
    assert.are.equal(0, smoke.run(deps, smoke.parse_args({ '--expect-mode', 'prod' })))
    assert.is_true(report_of(calls).prod_boundary.ok)
  end)

  it('生产构建存在可见或隐藏 gm_ 节点、send_gm 未拒绝时失败返回 1', function()
    local deps_nodes, calls_nodes = fake.make({
      server_gm = false, client_gm = false,
      ui_nodes = { { Name = 'gm_toggle', Visible = false } },
    })
    assert.are.equal(1, smoke.run(deps_nodes, { timeout = 5 }))
    assert.is_truthy(all_logs(calls_nodes):find('gm_', 1, true), all_logs(calls_nodes))

    local deps_send, calls_send = fake.make({ server_gm = false, client_gm = false, send_gm_ok = true })
    assert.are.equal(1, smoke.run(deps_send, { timeout = 5 }))
    assert.is_truthy(all_logs(calls_send):find('send_gm', 1, true))
  end)

  it('普通通道或开发通道伪造 gm_command 改写 score 均失败并指出伪造违规', function()
    for _, route in ipairs({ 'main', 'dev' }) do
      local deps, calls = fake.make({ server_gm = false, client_gm = false, accept_forged_on = route })
      assert.are.equal(1, smoke.run(deps, { timeout = 5 }))
      local logs = all_logs(calls)
      assert.is_truthy(logs:find('score', 1, true) or logs:find('伪造', 1, true), route .. ': ' .. logs)
    end
  end)

  it('伪造后正常转向发送失败或朝向未变化（正常 seq/指令流被破坏）均失败返回 1', function()
    local deps_send = fake.make({ server_gm = false, client_gm = false, normal_turn_works = false })
    assert.are.equal(1, smoke.run(deps_send, { timeout = 5 }))
    local deps_noop, calls_noop = fake.make({ server_gm = false, client_gm = false, direction_noop = true })
    assert.are.equal(1, smoke.run(deps_noop, { timeout = 5 }))
    assert.is_truthy(all_logs(calls_noop):find('朝向', 1, true))
  end)

  it('商品 GetGoodsInfo 的 RawId 为 nil 也判失败（不再允许 nil 跳过核对）', function()
    local missing_raw = {}
    for _, e in ipairs(fake.GOODS_FIXTURE) do missing_raw[e.raw_id] = { RawId = e.raw_id, IsForSale = true } end
    missing_raw['ayx0SFBQdmOAyYV8'] = { IsForSale = true }
    local deps, calls = fake.make({ server_gm = true, goods = missing_raw })
    assert.are.equal(1, smoke.run(deps, { release_check = true }))
    assert.is_truthy(all_logs(calls):find('SNAKE_BODY', 1, true))
    assert.is_truthy(all_logs(calls):find('RawId', 1, true))
  end)

  it('H1/C6：服务端运行容器存在同名 GM 开发通道节点时直接判失败', function()
    local deps, calls = fake.make({ server_gm = false, client_gm = false, dev_channel_node_exists = true })
    assert.are.equal(1, smoke.run(deps, { timeout = 5 }))
    assert.is_truthy(all_logs(calls):find('snake_gm_dev', 1, true) or all_logs(calls):find('开发通道', 1, true))
    local pr = report_of(calls).prod_boundary
    assert.is_true(pr == nil or pr.ok ~= true)
  end)

  it('H1/C6：双路伪造使用合法 GM_COMMAND score.add 信封，监听器清理且区分开发通道异常类型', function()
    local deps, calls = fake.make({ server_gm = false, client_gm = false })
    assert.are.equal(0, smoke.run(deps, { timeout = 5 }))
    for _, fire in ipairs(calls.remote_fires) do
      local msg = Protocol.decode_payload(fire.payload)
      assert.is_table(msg)
      assert.are.equal('gm_command', msg.type)
      assert.are.equal('score.add', msg.action)
      assert.are.equal(5000, msg.value)
      assert.are.equal(Protocol.CHANNELS.COMMAND, msg.channel)
      assert.is_string(msg.request_id)
    end
    assert.is_true(#calls.message_listeners >= 1)
    for _, entry in ipairs(calls.message_listeners) do
      assert.is_true(entry.disposed, '临时 on_message 监听器验证结束后必须 dispose')
    end

    local generic_err = fake.make({ server_gm = false, client_gm = false, dev_fire_generic_error = true })
    assert.are.equal(1, smoke.run(generic_err, { timeout = 5 }))

    local unreg_err = fake.make({ server_gm = false, client_gm = false, dev_fire_unregistered_error = true })
    assert.are.equal(0, smoke.run(unreg_err, { timeout = 5 }))
  end)

  it('H1/C6：生产误注册开发监听执行 score.add +5000、或仅收到 GM_INJECT 均判失败', function()
    local misreg, mcalls = fake.make({ server_gm = false, client_gm = false, dev_channel_registered = true })
    assert.are.equal(1, smoke.run(misreg, { timeout = 5 }))
    assert.is_true(mcalls.forged_applied >= 1)
    assert.is_truthy(all_logs(mcalls):find('伪造', 1, true) or all_logs(mcalls):find('score', 1, true))

    local inject_only = fake.make({ server_gm = false, client_gm = false, force_gm_inject_on_forge = true })
    assert.are.equal(1, smoke.run(inject_only, { timeout = 5 }))
  end)

  it('C5：朝向须朝目标显著收敛而非噪声抖动，限频桶 rate_limited 可重试恢复', function()
    local noise, ncalls = fake.make({ server_gm = false, client_gm = false, turn_converge_fraction = 0.02 })
    assert.are.equal(1, smoke.run(noise, { timeout = 5 }))
    assert.is_truthy(all_logs(ncalls):find('朝向', 1, true))

    local retry_ok = fake.make({ server_gm = false, client_gm = false, rate_limit_once = true })
    assert.are.equal(0, smoke.run(retry_ok, { timeout = 5 }))
  end)
end)
