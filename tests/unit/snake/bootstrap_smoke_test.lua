local SA = require("server.gate.api")
local CA = require("client.gate.api")
local AV = require("client.arena_view.api")
local Spoke = require("common.packages.spoke.api")

local MODULE_CHECKS = {
  { true, function() return require("common.arena_rules.api") end },
  { true, function() return require("common.arena_messages.api") end },
  { true, function() return require("server.gate.api") end },
  { true, function() return require("server.arena.api") end },
  { true, function() return require("client.gate.api") end },
  { true, function() return require("client.arena_view.api") end },
  { true, function() return require("client.arena_panels.api") end },
  { true, function() return require("common.packages.spoke.api") end },
  { false, function() return require("server.main") end },
  { false, function() return require("client.main") end },
}

local EXPORT_CHECKS = {
  { SA, { "Host" }, nil, { "Purchase", "Persistence" } },
  { SA.Host, nil, { "mount", "dispose" }, { "StaticScope" } },
  { CA, { "Bootstrap", "Input" }, nil, { "Projection", "Interpolation", "Camera" } },
  { CA.Bootstrap, nil, { "init", "dispose", "view", "attach_visual_factory" },
    { "StaticScope", "projection", "visual_model", "create_visual_renderer" } },
  { AV, { "ArenaView", "Config" }, nil, { "Appearance", "EntityModel", "Model", "Renderer" } },
  { AV.ArenaView, nil, { "new" }, nil },
}

local function spawn_root(name, init_fn, opts)
  return Spoke.SpokeTree.spawn_manual(Spoke.Epoch.extend(name, { init = init_fn }).new(), nil, opts)
end

describe("bootstrap smoke", function()
  it("八个公开门面加载、无宿主入口报错与导出白名单守卫", function()
    for i, item in ipairs(MODULE_CHECKS) do
      local ok, res = pcall(item[2])
      assert.are.equal(item[1], ok, "mod#" .. i .. ": " .. tostring(res))
      if item[1] then assert.is_table(res, "mod#" .. i) end
      if not item[1] then assert.matches("host_unavailable", tostring(res), 1, true) end
    end
    for _, s in ipairs(EXPORT_CHECKS) do
      for _, k in ipairs(s[2] or {}) do assert.is_table(s[1][k], k) end
      for _, k in ipairs(s[3] or {}) do assert.is_function(s[1][k], k) end
      for _, k in ipairs(s[4] or {}) do assert.is_nil(s[1][k], k) end
    end
  end)

  it("Spoke 公开原语：启动回滚、options 校验、Tick 封存与零脏冲刷堆预算", function()
    local events, captured, noop = {}, nil, function() end

    local function on_tick(ts) captured = ts end

    local tree, err = spawn_root("RollbackSmokeRoot", function(_, s)
      s:use({ dispose = function() events[#events + 1] = "res1" end })
      s:on_cleanup(function() events[#events + 1] = "cleanup" end)
      s:use({ dispose = function() events[#events + 1] = "res2" end })
      error("smoke-root-boot-boom")
    end, { rollback_on_error = true })
    assert.is_true(type(tree) == "table" and type(err) == "table" and err == tree.fault
      and tree.is_detached and tree.main.is_detached and tostring(err):find("smoke-root-boot-boom", 1, true) ~= nil)
    for _ = 1, 2 do
      assert.are.same({ "res2", "cleanup", "res1" }, events)
      tree:dispose()
    end
    assert.are.same({ "res2", "cleanup", "res1" }, events)

    local ok_opt, err_opt = pcall(spawn_root, "OptionsSmokeRoot", noop, "invalid-options")
    assert.is_true(ok_opt == false and tostring(err_opt):find("options must be a table or nil", 1, true) ~= nil)

    local sealed = spawn_root("SealedTickBuilderRoot", function() return on_tick end)
    sealed:flush()
    assert.is_table(captured)
    for _, m in ipairs({ "on_cleanup", "use" }) do
      local ok, m_err = pcall(function() captured[m](captured, noop) end)
      assert.is_true(ok == false and tostring(m_err):find("sealed for further changes", 1, true) ~= nil, m)
    end
    sealed:dispose()

    local trigger, runs, samples = Spoke.Trigger.new(), 0, 5000
    local ztree = spawn_root("ZeroDirtyManualFlushRoot", function(_, s)
      s:call(Spoke.Reaction.new(function() runs = runs + 1 end, trigger))
    end)

    local function step(n)
      for _ = 1, n do
        trigger:invoke()
        ztree:flush()
      end
    end

    ztree:flush()
    assert.is_true(runs == 0 and not ztree:has_pending())
    step(500)
    collectgarbage("collect")
    collectgarbage("collect")
    step(100)
    collectgarbage("stop")
    local before_kb = collectgarbage("count")
    step(samples)
    local kb_per_op = (collectgarbage("count") - before_kb) / samples
    collectgarbage("restart")
    assert.is_true(runs == 600 + samples and not ztree:has_pending() and ztree.fault == nil)
    assert.is_true(kb_per_op <= 0.01, string.format("零脏手动冲刷新增堆 %.6f KB/op 超出 0.01 KB/op", kb_per_op))
    ztree:dispose()
  end)
end)
