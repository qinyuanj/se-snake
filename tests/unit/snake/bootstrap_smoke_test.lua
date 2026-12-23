local ServerApp = require("server.gate.api")
local ClientApp = require("client.gate.api")
local ArenaViewApi = require("client.arena_view.api")
local Spoke = require("common.packages.spoke.api")

local FACADE_MODULES = {
  "common.arena_rules.api",
  "common.arena_messages.api",
  "server.gate.api",
  "server.arena.api",
  "client.gate.api",
  "client.arena_view.api",
  "client.arena_panels.api",
  "common.packages.spoke.api",
}

describe("bootstrap smoke", function()
  it("八个公开 api.lua 门面可加载，两端入口在无宿主环境下显式报错", function()
    for _, name in ipairs(FACADE_MODULES) do
      local ok, mod = pcall(require, name)
      assert.is_true(ok, name .. ": " .. tostring(mod))
      assert.is_table(mod, name)
    end
    local okServer, serverMain = pcall(require, "server.main")
    assert.is_false(okServer)
    assert.matches("host_unavailable", tostring(serverMain), 1, true)
    local okClient, clientMain = pcall(require, "client.main")
    assert.is_false(okClient)
    assert.matches("host_unavailable", tostring(clientMain), 1, true)
  end)

  it("客户端门面仅暴露深视图、视觉配置与宿主接入能力", function()
    assert.is_table(ServerApp.Host)
    assert.is_function(ServerApp.Host.mount)
    assert.is_function(ServerApp.Host.dispose)
    assert.is_nil(ServerApp.Host.StaticScope)
    assert.is_nil(ServerApp.Purchase)
    assert.is_nil(ServerApp.Persistence)
    assert.is_table(ClientApp.Bootstrap)
    assert.is_function(ClientApp.Bootstrap.init)
    assert.is_function(ClientApp.Bootstrap.dispose)
    assert.is_function(ClientApp.Bootstrap.view)
    assert.is_function(ClientApp.Bootstrap.attach_visual_factory)
    assert.is_nil(ClientApp.Bootstrap.StaticScope)
    assert.is_table(ClientApp.Input)
    assert.is_nil(ClientApp.Projection)
    assert.is_nil(ClientApp.Interpolation)
    assert.is_nil(ClientApp.Camera)
    assert.is_nil(ClientApp.Bootstrap.projection)
    assert.is_nil(ClientApp.Bootstrap.visual_model)
    assert.is_nil(ClientApp.Bootstrap.create_visual_renderer)

    assert.is_table(ArenaViewApi.ArenaView)
    assert.is_function(ArenaViewApi.ArenaView.new)
    assert.is_table(ArenaViewApi.Config)
    assert.is_nil(ArenaViewApi.Appearance)
    assert.is_nil(ArenaViewApi.EntityModel)
    assert.is_nil(ArenaViewApi.Model)
    assert.is_nil(ArenaViewApi.Renderer)
  end)

  it("Spoke 公开原语：rollback_on_error 在 Init 失败时按 LIFO 回收已挂载资源且 dispose 幂等", function()
    local events = {}
    local function tracked_resource(name)
      return {
        dispose = function()
          events[#events + 1] = name
        end,
      }
    end
    local FailingRoot = Spoke.Epoch.extend("RollbackSmokeRoot", {
      init = function(_, s)
        s:use(tracked_resource("res1"))
        s:on_cleanup(function()
          events[#events + 1] = "cleanup"
        end)
        s:use(tracked_resource("res2"))
        error("smoke-root-boot-boom")
      end,
    })

    local tree, err = Spoke.SpokeTree.spawn_manual(FailingRoot.new(), nil, { rollback_on_error = true })

    assert.is_table(tree)
    assert.is_table(err)
    assert.is_true(err == tree.fault)
    assert.is_truthy(tostring(err):find("smoke-root-boot-boom", 1, true), tostring(err))
    assert.is_true(tree.is_detached)
    assert.is_true(tree.main.is_detached)
    assert.are.same({ "res2", "cleanup", "res1" }, events)

    tree:dispose()
    tree:dispose()
    assert.are.same({ "res2", "cleanup", "res1" }, events)
  end)

  it("Spoke 公开原语：非 table 的 options 在 bootstrap 前报参数类型错误", function()
    local Root = Spoke.Epoch.extend("OptionsSmokeRoot", {
      init = function() end,
    })
    local ok, err = pcall(function()
      return Spoke.SpokeTree.spawn_manual(Root.new(), nil, "invalid-options")
    end)
    assert.is_false(ok)
    assert.is_truthy(tostring(err):find("options must be a table or nil", 1, true), tostring(err))
  end)

  it("Spoke 公开原语：零脏手动冲刷稳态零新增堆分配且 Reaction 仅由静态触发器首跑", function()
    local trigger = Spoke.Trigger.new()
    local runs = 0
    local Root = Spoke.Epoch.extend("ZeroDirtyManualFlushRoot", {
      init = function(_, s)
        s:call(Spoke.Reaction.new(function()
          runs = runs + 1
        end, trigger))
      end,
    })
    local tree = Spoke.SpokeTree.spawn_manual(Root.new())
    tree:flush()
    assert.are.equal(0, runs)
    assert.is_false(tree:has_pending())

    local function step()
      trigger:invoke()
      tree:flush()
    end

    -- 与上游 zero_dirty_flush 基准同档：GC 停止后每拍平均新增不超过 0.01 KB。
    local ZERO_DIRTY_FLUSH_KB_PER_OP_LIMIT = 0.01
    local warmup, samples = 500, 5000
    for _ = 1, warmup do
      step()
    end
    collectgarbage("collect")
    collectgarbage("collect")
    for _ = 1, 100 do
      step()
    end
    collectgarbage("stop")
    local before_kb = collectgarbage("count")
    for _ = 1, samples do
      step()
    end
    local after_kb = collectgarbage("count")
    collectgarbage("restart")
    local kb_per_op = (after_kb - before_kb) / samples

    assert.are.equal(warmup + 100 + samples, runs)
    assert.is_false(tree:has_pending())
    assert.is_nil(tree.fault)
    assert.is_true(
      kb_per_op <= ZERO_DIRTY_FLUSH_KB_PER_OP_LIMIT,
      string.format("零脏手动冲刷新增堆 %.6f KB/op 超出 %.2f KB/op", kb_per_op, ZERO_DIRTY_FLUSH_KB_PER_OP_LIMIT)
    )
    tree:dispose()
  end)

  it("Spoke 公开原语：Tick builder 引用在 Tick 结束后被封存，不可跨非嵌套 Tick 复用", function()
    local captured
    local Root = Spoke.Epoch.extend("SealedTickBuilderRoot", {
      init = function()
        return function(tick_s)
          captured = tick_s
        end
      end,
    })
    local tree = Spoke.SpokeTree.spawn_manual(Root.new())
    tree:flush()
    assert.is_table(captured)

    local ok_cleanup, cleanup_err = pcall(function()
      captured:on_cleanup(function() end)
    end)
    local ok_use, use_err = pcall(function()
      captured:use(function() end)
    end)

    assert.is_false(ok_cleanup)
    assert.is_truthy(tostring(cleanup_err):find("sealed for further changes", 1, true), tostring(cleanup_err))
    assert.is_false(ok_use)
    assert.is_truthy(tostring(use_err):find("sealed for further changes", 1, true), tostring(use_err))
    tree:dispose()
  end)
end)
