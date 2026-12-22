local ServerApp = require("server.gate.api")
local ClientApp = require("client.gate.api")
local ArenaViewApi = require("client.arena_view.api")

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
end)
