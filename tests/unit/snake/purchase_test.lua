local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Core = require("server.arena.api")
local ServerApp = require("tests.support.server_gate_harness")
local FakeRng = require("tests.support.fake_rng")
local FakeServices = require("tests.support.fake_services")

local Config = Kernel.Config
local SPAWN_TICK = 1
local SPAWN_PROTECTION_TICKS = Config.SPAWN.PROTECTION_S * Config.TICK_RATE

local function wall_spawn_rng()
  return FakeRng.new({
    unit_values = { 0.5, 1.0, 0.5 },
    unit_default = 0.0,
    int_default = 1,
  })
end

local function enter_and_die(sim, account_id)
  assert.is_true(sim:submit(account_id, Protocol.new_message(Protocol.MESSAGE_TYPES.ENTER_ROOM, 1, {
    request_id = account_id .. ":enter",
  }), SPAWN_TICK))
  assert.is_true(sim:submit(account_id, Protocol.new_message(Protocol.MESSAGE_TYPES.SELECT_COLOR, 2, {
    request_id = account_id .. ":color",
    color_index = 4,
  }), SPAWN_TICK))
  assert.are.equal(SPAWN_TICK, sim:step())
  local death_tick = SPAWN_TICK + SPAWN_PROTECTION_TICKS
  while sim:snapshot().tick < death_tick do
    sim:step()
  end
  sim:drain_events()
  return sim:snapshot(account_id).local_player.entity_id
end

local function purchase_message(seq, request_id, product)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.PURCHASE_REQUEST, seq, {
    request_id = request_id,
    product = product,
  })
end

local function collapse_goods_queries(trace)
  local ordered = {}
  for _, event in ipairs(trace) do
    if event ~= "get_goods_info" or ordered[#ordered] ~= event then
      ordered[#ordered + 1] = event
    end
  end
  return ordered
end

local function prepare_pending_body_purchase(h, request_id, balance)
  h.account_store.data["acc-1"] = {
    schema_version = ServerApp.Persistence.SCHEMA_VERSION,
    gold_beans = balance,
    paradise_coins = 0,
    lifetime_kill_count = 0,
    lifetime_revive_count = 0,
    permanent_levels = { SNAKE_BODY = 0, SPEED = 0, SIZE = 0, MAGNET = 0, REVIVE_TIME_CARD = 0 },
  }
  assert.is_true(h.persistence:load_account("acc-1"))
  assert.is_true(h.sim:set_account_context("acc-1", h.persistence:get_account_context("acc-1")))
  enter_and_die(h.sim, "acc-1")
  local player = { UserId = "acc-1" }
  assert.is_true(h.purchase:request_purchase(
    player,
    "acc-1",
    purchase_message(3, request_id, Protocol.UPGRADES.SNAKE_BODY)
  ))
  return player
end

local function new_harness(opts)
  opts = opts or {}
  local trace = {}
  local receipts = {}
  local ds = FakeServices.DataStoreService.new()
  local account_store = ds:GetDataStore("snake_accounts", "global")
  local commodity = FakeServices.CommodityService.new()
  local enums = FakeServices.new_enums()
  local goods_map = {
    SNAKE_BODY = "goods_snake_body",
    SPEED = "goods_speed",
    SIZE = "goods_size",
    MAGNET = "goods_magnet",
    REVIVE_TIME_CARD = "goods_time_card",
  }
  for product, raw_id in pairs(goods_map) do
    local spec = Config.PERMANENT_UPGRADES[product]
    commodity:register_goods(raw_id, {
      RawId = raw_id,
      IsForSale = true,
      Price = { [enums.CurrencyType.GOLD] = spec.PRICE_GOLD_BEANS },
    })
  end

  local sim = Core.Simulation.new({ rng = wall_spawn_rng() })
  local persistence = ServerApp.Persistence.new({
    account_store = {
      get_async = function(key)
        trace[#trace + 1] = "get_async:" .. key
        local ok, value = pcall(account_store.GetAsync, account_store, key)
        if not ok then
          return false, nil, tostring(value)
        end
        return true, value, nil
      end,
      update_async = function(key, transform_fn)
        trace[#trace + 1] = "persist"
        local ok, value = pcall(account_store.UpdateAsync, account_store, key, transform_fn)
        if not ok then
          return false, nil, tostring(value)
        end
        return true, value, nil
      end,
    },
    max_retries = opts.max_retries or 2,
  })

  local commerce = {
    get_goods_id = function(product)
      return goods_map[product]
    end,
    get_goods_info = function(raw_id)
      trace[#trace + 1] = "get_goods_info"
      local ok, info = pcall(commodity.GetGoodsInfo, commodity, raw_id)
      if not ok or info == nil then
        return nil, ok and "not_found" or tostring(info)
      end
      local price = info.Price and info.Price[enums.CurrencyType.GOLD] or nil
      return {
        raw_id = info.RawId or raw_id,
        is_for_sale = info.IsForSale == true,
        currency = price ~= nil and Protocol.CURRENCIES.GOLD_BEANS or nil,
        price = price,
      }, nil
    end,
    prompt_purchase = function(player, raw_id, show_time_s)
      trace[#trace + 1] = "charge"
      local ok, err = pcall(commodity.ShowGoodsPurchasePanel, commodity, player, raw_id, show_time_s)
      if not ok then
        return false, tostring(err)
      end
      return true, nil
    end,
  }

  local purchase = ServerApp.Purchase.new({
    persistence = persistence,
    commerce = commerce,
    arena = {
      validate_purchase = function(_, account_id, product)
        return sim:validate_purchase(account_id, product)
      end,
      apply_purchase = opts.apply_purchase or function(_, account_id, product, request_id)
        trace[#trace + 1] = "apply"
        return sim:apply_purchase(account_id, product, request_id)
      end,
      sync_account_context = function(_, account_id, context)
      trace[#trace + 1] = "sync_context"
        if opts.sync_account_context ~= nil then
          return opts.sync_account_context(account_id, context)
        end
        return sim:set_account_context(account_id, context)
      end,
    },
    send_receipt = function(fields)
      trace[#trace + 1] = "receipt:" .. tostring(fields.ok)
      receipts[#receipts + 1] = { fields = fields }
      return true
    end,
  })

  return {
    sim = sim,
    account_store = account_store,
    commodity = commodity,
    enums = enums,
    persistence = persistence,
    purchase = purchase,
    trace = trace,
    receipts = receipts,
    goods_map = goods_map,
  }
end

describe("server.gate Purchase 购买编排与幂等", function()
  it("严格按 校验→扣费→持久化成功→应用核心→回执 顺序执行", function()
    local h = new_harness()
    local body_price = Config.PERMANENT_UPGRADES.SNAKE_BODY.PRICE_GOLD_BEANS
    h.account_store.data["acc-1"] = {
      schema_version = ServerApp.Persistence.SCHEMA_VERSION,
      gold_beans = body_price * 2,
      paradise_coins = 0,
      lifetime_kill_count = 0,
      lifetime_revive_count = 0,
      permanent_levels = {
        SNAKE_BODY = 0,
        SPEED = 0,
        SIZE = 0,
        MAGNET = 0,
        REVIVE_TIME_CARD = 0,
      },
    }
    assert.is_true(h.persistence:load_account("acc-1"))
    assert.is_true(h.sim:set_account_context("acc-1", h.persistence:get_account_context("acc-1")))
    local entity_id = enter_and_die(h.sim, "acc-1")

    for i = #h.trace, 1, -1 do
      h.trace[i] = nil
    end
    local player = { UserId = "acc-1" }
    local ok, status = h.purchase:request_purchase(
      player,
      "acc-1",
      purchase_message(3, "req-order-1", Protocol.UPGRADES.SNAKE_BODY)
    )
    assert.is_true(ok)
    assert.are.equal("pending", status)
    assert.are.same({ "get_goods_info", "charge" }, collapse_goods_queries(h.trace))
    assert.are.equal(0, #h.receipts)
    assert.are.equal(0, h.sim:snapshot("acc-1").local_player.upgrades.SNAKE_BODY)

    local done_ok, done_status = h.purchase:on_purchase_completed("acc-1", h.goods_map.SNAKE_BODY, 1, player)
    assert.is_true(done_ok)
    assert.are.equal("completed", done_status)
    assert.are.same(
      { "get_goods_info", "charge", "get_goods_info", "persist", "apply", "sync_context", "receipt:true" },
      collapse_goods_queries(h.trace)
    )
    assert.are.equal(1, #h.receipts)
    assert.are.equal("acc-1", h.receipts[1].fields.account_id)
    assert.are.equal(entity_id, h.receipts[1].fields.entity_id)
    assert.is_true(h.receipts[1].fields.ok)
    assert.are.equal(1, h.receipts[1].fields.level)
    assert.are.equal(0, h.receipts[1].fields.balance)
    assert.are.equal(1, h.account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    assert.are.equal(body_price * 2, h.account_store.data["acc-1"].gold_beans)
    assert.are.equal(1, h.sim:snapshot("acc-1").local_player.upgrades.SNAKE_BODY)
  end)

  it("校验失败不调用扣费、不发货、不持久化", function()
    local h = new_harness()
    local body_price = Config.PERMANENT_UPGRADES.SNAKE_BODY.PRICE_GOLD_BEANS
    local player = { UserId = "acc-1" }

    local unloaded_ok, unloaded_err = h.purchase:request_purchase(
      player,
      "acc-1",
      purchase_message(1, "req-unloaded", Protocol.UPGRADES.SNAKE_BODY)
    )
    assert.is_false(unloaded_ok)
    assert.are.equal("account_not_loaded", unloaded_err)
    assert.are.equal(0, #h.commodity.prompt_calls)
    assert.are.equal(0, #h.account_store.calls)

    h.account_store.data["acc-1"] = {
      schema_version = ServerApp.Persistence.SCHEMA_VERSION,
      gold_beans = body_price - 1,
      paradise_coins = 0,
      lifetime_kill_count = 0,
      lifetime_revive_count = 0,
      permanent_levels = { SNAKE_BODY = 0, SPEED = 0, SIZE = 0, MAGNET = 0, REVIVE_TIME_CARD = 0 },
    }
    assert.is_true(h.persistence:load_account("acc-1"))
    assert.is_true(h.sim:set_account_context("acc-1", h.persistence:get_account_context("acc-1")))
    enter_and_die(h.sim, "acc-1")

    for i = #h.trace, 1, -1 do
      h.trace[i] = nil
    end
    h.commodity.goods[h.goods_map.SNAKE_BODY] = nil
    local poor_ok, poor_reason = h.purchase:request_purchase(
      player,
      "acc-1",
      purchase_message(3, "req-poor", Protocol.UPGRADES.SNAKE_BODY)
    )
    assert.is_false(poor_ok)
    assert.are.equal(Protocol.REJECTION_REASONS.NOT_FOUND, poor_reason)
    assert.are.same({ "get_goods_info", "receipt:false" }, h.trace)
    assert.are.equal(0, #h.commodity.prompt_calls)
    assert.are.equal(1, #h.receipts)
    assert.is_false(h.receipts[1].fields.ok)
    assert.are.equal(Protocol.REJECTION_REASONS.NOT_FOUND, h.receipts[1].fields.reason)

    h.account_store.data["acc-1"].gold_beans = body_price * 5
    assert.is_true(h.persistence:load_account("acc-1"))
    assert.is_true(h.sim:set_account_context("acc-1", h.persistence:get_account_context("acc-1")))
    h.commodity:register_goods(h.goods_map.SNAKE_BODY, {
      RawId = h.goods_map.SNAKE_BODY,
      IsForSale = true,
      Price = { [h.enums.CurrencyType.GOLD] = body_price + 99 },
    })
    for i = #h.trace, 1, -1 do
      h.trace[i] = nil
    end
    local price_ok, price_reason = h.purchase:request_purchase(
      player,
      "acc-1",
      purchase_message(4, "req-price-mismatch", Protocol.UPGRADES.SNAKE_BODY)
    )
    assert.is_false(price_ok)
    assert.are.equal(Protocol.REJECTION_REASONS.CONFLICT, price_reason)
    assert.are.same({ "get_goods_info", "receipt:false" }, h.trace)
    assert.are.equal(0, #h.commodity.prompt_calls)
    assert.are.equal(2, #h.receipts)
    assert.is_false(h.receipts[2].fields.ok)
    assert.are.equal(Protocol.REJECTION_REASONS.CONFLICT, h.receipts[2].fields.reason)

    -- 外部可观察证明校验失败未残留 pending：恢复报价后新请求可正常唤起面板。
    h.commodity:register_goods(h.goods_map.SNAKE_BODY, {
      RawId = h.goods_map.SNAKE_BODY,
      IsForSale = true,
      Price = { [h.enums.CurrencyType.GOLD] = body_price },
    })
    local after_fail_ok, after_fail_status = h.purchase:request_purchase(
      player,
      "acc-1",
      purchase_message(5, "req-after-validation-fail", Protocol.UPGRADES.SNAKE_BODY)
    )
    assert.is_true(after_fail_ok)
    assert.are.equal("pending", after_fail_status)
    assert.are.equal(1, #h.commodity.prompt_calls)
    assert.are.equal(0, h.account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
  end)

  it("扣费失败不发货、不持久化、不返回成功回执，并清理 pending", function()
    local h = new_harness()
    local body_price = Config.PERMANENT_UPGRADES.SNAKE_BODY.PRICE_GOLD_BEANS
    h.account_store.data["acc-1"] = {
      schema_version = ServerApp.Persistence.SCHEMA_VERSION,
      gold_beans = body_price * 2,
      paradise_coins = 0,
      lifetime_kill_count = 0,
      lifetime_revive_count = 0,
      permanent_levels = { SNAKE_BODY = 0, SPEED = 0, SIZE = 0, MAGNET = 0, REVIVE_TIME_CARD = 0 },
    }
    assert.is_true(h.persistence:load_account("acc-1"))
    assert.is_true(h.sim:set_account_context("acc-1", h.persistence:get_account_context("acc-1")))
    enter_and_die(h.sim, "acc-1")

    h.commodity.prompt_error = "panel_unavailable"
    for i = #h.trace, 1, -1 do
      h.trace[i] = nil
    end
    local ok, err = h.purchase:request_purchase(
      { UserId = "acc-1" },
      "acc-1",
      purchase_message(3, "req-charge-fail", Protocol.UPGRADES.SNAKE_BODY)
    )
    assert.is_false(ok)
    assert.matches("panel_unavailable", err)
    assert.are.same({ "get_goods_info", "charge", "receipt:false" }, h.trace)
    assert.are.equal(1, #h.receipts)
    assert.is_false(h.receipts[1].fields.ok)
    assert.are.equal(Protocol.REJECTION_REASONS.INVALID_STATE, h.receipts[1].fields.reason)
    assert.are.equal(0, h.sim:snapshot("acc-1").local_player.upgrades.SNAKE_BODY)
    assert.are.equal(body_price * 2, h.account_store.data["acc-1"].gold_beans)

    -- 扣费面板抛错后 pending 已清理：新 request_id 可再次进入待支付而非 CONFLICT。
    h.commodity.prompt_error = nil
    local next_ok, next_status = h.purchase:request_purchase(
      { UserId = "acc-1" },
      "acc-1",
      purchase_message(4, "req-after-charge-fail", Protocol.UPGRADES.SNAKE_BODY)
    )
    assert.is_true(next_ok)
    assert.are.equal("pending", next_status)
    assert.are.equal(2, #h.commodity.prompt_calls)
  end)



  it("异常商品数量完成通知不持久化不发货，合法数量仍可完成原购买", function()
    local h = new_harness()
    local body_price = Config.PERMANENT_UPGRADES.SNAKE_BODY.PRICE_GOLD_BEANS
    local player = prepare_pending_body_purchase(h, "req-goods-num", body_price)

    local invalid_goods_nums = { 0, 2, 1.5 }
    for i = 1, #invalid_goods_nums do
      local ok, err = h.purchase:on_purchase_completed(
        "acc-1",
        h.goods_map.SNAKE_BODY,
        invalid_goods_nums[i],
        player
      )
      assert.is_false(ok)
      assert.are.equal("invalid_goods_num", err)
    end
    assert.are.equal(0, #h.receipts)
    assert.are.equal(body_price, h.account_store.data["acc-1"].gold_beans)
    assert.are.equal(0, h.account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    assert.are.equal(0, h.sim:snapshot("acc-1").local_player.upgrades.SNAKE_BODY)

    assert.is_true(h.purchase:on_purchase_completed("acc-1", h.goods_map.SNAKE_BODY, 1, player))
    assert.are.equal(1, #h.receipts)
    assert.is_true(h.receipts[1].fields.ok)
    assert.are.equal(1, h.sim:snapshot("acc-1").local_player.upgrades.SNAKE_BODY)
  end)

  it("永久强化付后复核允许已复活账号同步等级", function()
    local h = new_harness()
    local body_price = Config.PERMANENT_UPGRADES.SNAKE_BODY.PRICE_GOLD_BEANS
    local player = prepare_pending_body_purchase(h, "req-body-after-revive", body_price)

    local waiting_snap = h.sim:snapshot("acc-1")
    for _ = 1, waiting_snap.local_player.revive.remaining_ticks do
      h.sim:step()
    end
    assert.is_true(h.sim:submit("acc-1", Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 4, {
      request_id = "revive-before-charge-completion",
      mode = Protocol.REVIVE_MODES.FREE,
    })))
    h.sim:step()

    local ok, err = h.purchase:on_purchase_completed("acc-1", h.goods_map.SNAKE_BODY, 1, player)
    assert.is_true(ok)
    assert.are.equal("completed", err)
    assert.are.equal(1, #h.receipts)
    assert.is_true(h.receipts[1].fields.ok)
    assert.are.equal(body_price, h.account_store.data["acc-1"].gold_beans)
    assert.are.equal(1, h.account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    assert.are.equal(1, h.sim:snapshot("acc-1").local_player.upgrades.SNAKE_BODY)
    local retry_ok, retry_err = h.purchase:retry_pending("acc-1")
    assert.is_false(retry_ok)
    assert.are.equal("no_pending_purchase", retry_err)
  end)

  it("落盘并应用后上下文同步失败时不发成功回执且保留人工复核", function()
    local h = new_harness({
      sync_account_context = function()
        return false, "not_mounted"
      end,
    })
    local body_price = Config.PERMANENT_UPGRADES.SNAKE_BODY.PRICE_GOLD_BEANS
    local player = prepare_pending_body_purchase(h, "req-sync-context-failed", body_price)

    local ok, err = h.purchase:on_purchase_completed("acc-1", h.goods_map.SNAKE_BODY, 1, player)
    assert.is_false(ok)
    assert.are.equal("not_mounted", err)
    assert.are.equal(1, #h.receipts)
    assert.is_false(h.receipts[1].fields.ok)
    assert.are.equal(Protocol.REJECTION_REASONS.INVALID_STATE, h.receipts[1].fields.reason)
    local retry_ok, retry_err = h.purchase:retry_pending("acc-1")
    assert.is_false(retry_ok)
    assert.are.equal("no_pending_purchase", retry_err)
    local saw_sync_error = false
    for _, entry in ipairs(h.purchase:get_errors()) do
      if entry.stage == "sync_context" and entry.error == "not_mounted" then
        saw_sync_error = true
      end
    end
    assert.is_true(saw_sync_error)
  end)



  it("新账号历史余额为零时，落盘后先应用战场再同步账号上下文仍可成功发货", function()
    local h = new_harness()
    h.account_store.data["acc-exact"] = {
      schema_version = ServerApp.Persistence.SCHEMA_VERSION,
      gold_beans = 0,
      paradise_coins = 0,
      lifetime_kill_count = 0,
      lifetime_revive_count = 0,
      permanent_levels = {
        SNAKE_BODY = 0,
        SPEED = 0,
        SIZE = 0,
        MAGNET = 0,
        REVIVE_TIME_CARD = 0,
      },
    }
    assert.is_true(h.persistence:load_account("acc-exact"))
    assert.is_true(h.sim:set_account_context(
      "acc-exact",
      h.persistence:get_account_context("acc-exact")
    ))
    enter_and_die(h.sim, "acc-exact")

    local player = { UserId = "acc-exact" }
    for i = #h.trace, 1, -1 do
      h.trace[i] = nil
    end
    assert.is_true(h.purchase:request_purchase(
      player,
      "acc-exact",
      purchase_message(3, "req-exact-balance", Protocol.UPGRADES.SNAKE_BODY)
    ))
    local done_ok, done_status = h.purchase:on_purchase_completed(
      "acc-exact",
      h.goods_map.SNAKE_BODY,
      1,
      player
    )
    assert.is_true(done_ok)
    assert.are.equal("completed", done_status)
    local pending_cleared, pending_err = h.purchase:retry_pending("acc-exact")
    assert.is_false(pending_cleared)
    assert.are.equal("no_pending_purchase", pending_err)
    assert.are.equal(1, #h.receipts)
    assert.is_true(h.receipts[1].fields.ok)
    assert.are.equal(0, h.receipts[1].fields.balance)
    assert.are.equal(1, h.receipts[1].fields.level)
    assert.are.equal(0, h.account_store.data["acc-exact"].gold_beans)
    assert.are.equal(1, h.account_store.data["acc-exact"].permanent_levels.SNAKE_BODY)
    assert.are.equal(0, h.sim:snapshot("acc-exact").local_player.gold_beans)
    assert.are.equal(1, h.sim:snapshot("acc-exact").local_player.upgrades.SNAKE_BODY)
    assert.are.same(
      { "get_goods_info", "charge", "get_goods_info", "persist", "apply", "sync_context", "receipt:true" },
      collapse_goods_queries(h.trace)
    )
  end)
end)
