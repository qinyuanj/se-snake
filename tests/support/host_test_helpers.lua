-- 宿主集成测试共享辅助函数：复用指令发送、账号存档构造与快照查询。
local Protocol = require("common.arena_messages.api").Protocol
local ServerApp = require("tests.support.server_gate_harness")

local HostTestHelpers = {}

function HostTestHelpers.send_command_as(fake_host, player, message, opts)
  local wire = assert(Protocol.encode(message))
  if opts ~= nil and opts.via_fire_server == true then
    local previous_player = fake_host.local_player
    fake_host:set_player(player)
    fake_host:remote(Protocol.CHANNELS.COMMAND):FireServer(wire)
    fake_host:set_player(previous_player)
    return
  end
  fake_host:remote(Protocol.CHANNELS.COMMAND).OnServerEvent:Fire(player, wire)
end

function HostTestHelpers.make_account_record(gold_beans, paradise_coins, levels, revives, kills)
  return {
    schema_version = ServerApp.Persistence.SCHEMA_VERSION,
    gold_beans = gold_beans or 0,
    paradise_coins = paradise_coins or 0,
    lifetime_kill_count = kills or 0,
    lifetime_revive_count = revives or 0,
    permanent_levels = levels or {
      SNAKE_BODY = 0,
      SPEED = 0,
      SIZE = 0,
      MAGNET = 0,
      REVIVE_TIME_CARD = 0,
    },
  }
end

function HostTestHelpers.find_snake_by_account(snapshot, account_id)
  if snapshot == nil or type(snapshot.snakes) ~= "table" then
    return nil
  end
  for index = 1, #snapshot.snakes do
    local snake = snapshot.snakes[index]
    if snake.account_id == account_id then
      return snake
    end
  end
  return nil
end

function HostTestHelpers.latest_snapshot_for(fake_host, player, opts)
  local include_broadcast = opts ~= nil and opts.include_broadcast == true
  local outbound = fake_host:outbound(Protocol.CHANNELS.SNAPSHOT)
  for index = #outbound, 1, -1 do
    local entry = outbound[index]
    if entry.player == player or (include_broadcast and entry.broadcast == true) then
      return assert(Protocol.decode(entry.payload)), entry
    end
  end
  return nil, nil
end

return HostTestHelpers
