local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Core = require("server.arena.api")
local ServerApp = require("server.gate.api")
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
        trace[#trace + 1] = "validate"
        return sim:validate_purchase(account_id, product)
      end,
      apply_purchase = opts.apply_purchase or function(_, account_id, product, request_id)
        trace[#trace + 1] = "apply"
        return sim:apply_purchase(account_id, product, request_id)
      end,
      sync_account_context = function(_, account_id, context)
        sim:set_account_context(account_id, context)
      end,
    },
    send_receipt = function(player, fields)
      trace[#trace + 1] = "receipt:" .. tostring(fields.ok)
      receipts[#receipts + 1] = { player = player, fields = fields }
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
    assert.are.same({ "validate", "charge" }, h.trace)
    assert.are.equal(0, #h.receipts)
    assert.are.equal(0, h.sim:snapshot("acc-1").local_player.upgrades.SNAKE_BODY)

    local done_ok, done_status = h.purchase:on_purchase_completed("acc-1", h.goods_map.SNAKE_BODY, 1)
    assert.is_true(done_ok)
    assert.are.equal("completed", done_status)
    assert.are.same({ "validate", "charge", "validate", "persist", "apply", "receipt:true" }, h.trace)
    assert.are.equal(1, #h.receipts)
    assert.are.equal(player, h.receipts[1].player)
    assert.are.equal(entity_id, h.receipts[1].fields.entity_id)
    assert.is_true(h.receipts[1].fields.ok)
    assert.are.equal(1, h.receipts[1].fields.level)
    assert.are.equal(body_price, h.receipts[1].fields.balance)
    assert.are.equal(1, h.account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    assert.are.equal(body_price, h.account_store.data["acc-1"].gold_beans)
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
    local poor_ok, poor_reason = h.purchase:request_purchase(
      player,
      "acc-1",
      purchase_message(3, "req-poor", Protocol.UPGRADES.SNAKE_BODY)
    )
    assert.is_false(poor_ok)
    assert.are.equal(Protocol.REJECTION_REASONS.INSUFFICIENT_FUNDS, poor_reason)
    assert.are.same({ "validate", "receipt:false" }, h.trace)
    assert.are.equal(0, #h.commodity.prompt_calls)
    assert.is_nil(h.purchase:get_pending("acc-1"))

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
    assert.are.same({ "validate", "receipt:false" }, h.trace)
    assert.are.equal(0, #h.commodity.prompt_calls)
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
    assert.are.same({ "validate", "charge", "receipt:false" }, h.trace)
    assert.is_nil(h.purchase:get_pending("acc-1"))
    assert.are.equal(0, h.sim:snapshot("acc-1").local_player.upgrades.SNAKE_BODY)
    assert.are.equal(body_price * 2, h.account_store.data["acc-1"].gold_beans)
  end)

  it("持久化失败不返回成功回执且不改核心，retry_pending 可在写入后超时场景幂等恢复", function()
    local h = new_harness({ max_retries = 1 })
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

    local player = { UserId = "acc-1" }
    assert.is_true(h.purchase:request_purchase(
      player,
      "acc-1",
      purchase_message(3, "req-persist-timeout", Protocol.UPGRADES.SNAKE_BODY)
    ))
    h.account_store.update_failures_after_write = 1
    h.account_store.update_failures = 1

    local done_ok, done_err = h.purchase:on_purchase_completed("acc-1", h.goods_map.SNAKE_BODY, 1)
    assert.is_false(done_ok)
    assert.is_string(done_err)
    assert.are.equal(0, #h.receipts)
    assert.are.equal(0, h.sim:snapshot("acc-1").local_player.upgrades.SNAKE_BODY)
    assert.are.equal(body_price * 2, h.sim:snapshot("acc-1").local_player.gold_beans)
    assert.are.equal(ServerApp.Purchase.PHASE.PERSIST_FAILED, h.purchase:get_pending("acc-1").phase)

    local conflict_ok, conflict_reason = h.purchase:request_purchase(
      player,
      "acc-1",
      purchase_message(4, "req-other", Protocol.UPGRADES.SPEED)
    )
    assert.is_false(conflict_ok)
    assert.are.equal(Protocol.REJECTION_REASONS.CONFLICT, conflict_reason)
    assert.are.equal(1, #h.commodity.prompt_calls)

    local retry_ok, retry_status = h.purchase:retry_pending("acc-1")
    assert.is_true(retry_ok)
    assert.are.equal("completed", retry_status)
    assert.is_nil(h.purchase:get_pending("acc-1"))
    assert.are.equal(1, h.account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    assert.are.equal(body_price, h.account_store.data["acc-1"].gold_beans)
    assert.are.equal(1, h.sim:snapshot("acc-1").local_player.upgrades.SNAKE_BODY)
    assert.are.equal(body_price, h.sim:snapshot("acc-1").local_player.gold_beans)
    assert.are.equal(2, #h.receipts)
    assert.is_false(h.receipts[1].fields.ok)
    assert.is_true(h.receipts[2].fields.ok)
    assert.are.equal("req-persist-timeout", h.receipts[2].fields.request_id)
  end)

  it("相同 request_id 幂等不重复扣费发货回执，串行 pending 与异常完成事件均被拦截", function()
    local h = new_harness()
    local body_price = Config.PERMANENT_UPGRADES.SNAKE_BODY.PRICE_GOLD_BEANS
    h.account_store.data["acc-1"] = {
      schema_version = ServerApp.Persistence.SCHEMA_VERSION,
      gold_beans = body_price * 4,
      paradise_coins = 0,
      lifetime_kill_count = 0,
      lifetime_revive_count = 0,
      permanent_levels = { SNAKE_BODY = 0, SPEED = 0, SIZE = 0, MAGNET = 0, REVIVE_TIME_CARD = 0 },
    }
    assert.is_true(h.persistence:load_account("acc-1"))
    assert.is_true(h.sim:set_account_context("acc-1", h.persistence:get_account_context("acc-1")))
    enter_and_die(h.sim, "acc-1")

    local player = { UserId = "acc-1" }
    local first_ok, first_status = h.purchase:request_purchase(
      player,
      "acc-1",
      purchase_message(3, "req-idem", Protocol.UPGRADES.SNAKE_BODY)
    )
    assert.is_true(first_ok)
    assert.are.equal("pending", first_status)

    local dup_pending_ok, dup_pending_status = h.purchase:request_purchase(
      player,
      "acc-1",
      purchase_message(4, "req-idem", Protocol.UPGRADES.SNAKE_BODY)
    )
    assert.is_true(dup_pending_ok)
    assert.are.equal(Protocol.REJECTION_REASONS.DUPLICATE, dup_pending_status)
    assert.are.equal(1, #h.commodity.prompt_calls)

    local wrong_goods_ok, wrong_goods_err = h.purchase:on_purchase_completed(
      "acc-1",
      h.goods_map.SPEED,
      1
    )
    assert.is_false(wrong_goods_ok)
    assert.are.equal("goods_mismatch", wrong_goods_err)
    assert.are.equal(0, #h.receipts)

    assert.is_true(h.purchase:on_purchase_completed("acc-1", h.goods_map.SNAKE_BODY, 1))
    assert.are.equal(1, #h.receipts)
    assert.are.equal(1, h.sim:snapshot("acc-1").local_player.upgrades.SNAKE_BODY)
    assert.are.equal(body_price * 3, h.account_store.data["acc-1"].gold_beans)

    local stale_ok, stale_err = h.purchase:on_purchase_completed("acc-1", h.goods_map.SNAKE_BODY, 1)
    assert.is_false(stale_ok)
    assert.are.equal("no_pending_purchase", stale_err)

    local replay_ok, replay_status = h.purchase:request_purchase(
      player,
      "acc-1",
      purchase_message(5, "req-idem", Protocol.UPGRADES.SNAKE_BODY)
    )
    assert.is_true(replay_ok)
    assert.are.equal(Protocol.REJECTION_REASONS.DUPLICATE, replay_status)
    assert.are.equal(1, #h.commodity.prompt_calls)
    assert.are.equal(1, #h.receipts)
    assert.are.equal(1, h.sim:snapshot("acc-1").local_player.upgrades.SNAKE_BODY)
    assert.are.equal(body_price * 3, h.account_store.data["acc-1"].gold_beans)
  end)

  it("异常商品数量完成通知不持久化不发货，合法数量仍可完成原购买", function()
    local h = new_harness()
    local body_price = Config.PERMANENT_UPGRADES.SNAKE_BODY.PRICE_GOLD_BEANS
    h.account_store.data["acc-1"] = {
      schema_version = ServerApp.Persistence.SCHEMA_VERSION,
      gold_beans = body_price,
      paradise_coins = 0,
      lifetime_kill_count = 0,
      lifetime_revive_count = 0,
      permanent_levels = { SNAKE_BODY = 0, SPEED = 0, SIZE = 0, MAGNET = 0, REVIVE_TIME_CARD = 0 },
    }
    assert.is_true(h.persistence:load_account("acc-1"))
    assert.is_true(h.sim:set_account_context("acc-1", h.persistence:get_account_context("acc-1")))
    enter_and_die(h.sim, "acc-1")
    assert.is_true(h.purchase:request_purchase(
      { UserId = "acc-1" },
      "acc-1",
      purchase_message(3, "req-goods-num", Protocol.UPGRADES.SNAKE_BODY)
    ))

    local invalid_goods_nums = { 0, 2, 1.5 }
    for i = 1, #invalid_goods_nums do
      local ok, err = h.purchase:on_purchase_completed(
        "acc-1",
        h.goods_map.SNAKE_BODY,
        invalid_goods_nums[i]
      )
      assert.is_false(ok)
      assert.are.equal("invalid_goods_num", err)
      assert.are.equal(ServerApp.Purchase.PHASE.AWAITING_CHARGE, h.purchase:get_pending("acc-1").phase)
    end
    assert.are.equal(0, #h.receipts)
    assert.are.equal(body_price, h.account_store.data["acc-1"].gold_beans)
    assert.are.equal(0, h.account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    assert.are.equal(0, h.sim:snapshot("acc-1").local_player.upgrades.SNAKE_BODY)

    assert.is_true(h.purchase:on_purchase_completed("acc-1", h.goods_map.SNAKE_BODY, 1))
    assert.are.equal(1, #h.receipts)
    assert.is_true(h.receipts[1].fields.ok)
    assert.are.equal(1, h.sim:snapshot("acc-1").local_player.upgrades.SNAKE_BODY)
  end)

  it("付后复核失败不持久化不发货不发成功回执，并保留人工复核", function()
    local h = new_harness()
    local body_price = Config.PERMANENT_UPGRADES.SNAKE_BODY.PRICE_GOLD_BEANS
    h.account_store.data["acc-1"] = {
      schema_version = ServerApp.Persistence.SCHEMA_VERSION,
      gold_beans = body_price,
      paradise_coins = 0,
      lifetime_kill_count = 0,
      lifetime_revive_count = 0,
      permanent_levels = { SNAKE_BODY = 0, SPEED = 0, SIZE = 0, MAGNET = 0, REVIVE_TIME_CARD = 0 },
    }
    assert.is_true(h.persistence:load_account("acc-1"))
    assert.is_true(h.sim:set_account_context("acc-1", h.persistence:get_account_context("acc-1")))
    enter_and_die(h.sim, "acc-1")
    assert.is_true(h.purchase:request_purchase(
      { UserId = "acc-1" },
      "acc-1",
      purchase_message(3, "req-post-charge-invalid", Protocol.UPGRADES.SNAKE_BODY)
    ))

    local waiting_snap = h.sim:snapshot("acc-1")
    for _ = 1, waiting_snap.local_player.revive.remaining_ticks do
      h.sim:step()
    end
    assert.is_true(h.sim:submit("acc-1", Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 4, {
      request_id = "revive-before-charge-completion",
      mode = Protocol.REVIVE_MODES.FREE,
    })))
    h.sim:step()

    local ok, err = h.purchase:on_purchase_completed("acc-1", h.goods_map.SNAKE_BODY, 1)
    assert.is_false(ok)
    assert.are.equal(Protocol.REJECTION_REASONS.INVALID_STATE, err)
    assert.are.equal(0, #h.receipts)
    assert.are.equal(body_price, h.account_store.data["acc-1"].gold_beans)
    assert.are.equal(0, h.account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    assert.are.equal(0, h.sim:snapshot("acc-1").local_player.upgrades.SNAKE_BODY)
    local pending = h.purchase:get_pending("acc-1")
    assert.are.equal(ServerApp.Purchase.PHASE.MANUAL_REVIEW, pending.phase)
    assert.are.equal(Protocol.REJECTION_REASONS.INVALID_STATE, pending.last_error)
    local saw_post_charge_invalid = false
    for _, entry in ipairs(h.purchase:get_errors()) do
      if entry.stage == "post_charge_invalid" then
        saw_post_charge_invalid = true
      end
    end
    assert.is_true(saw_post_charge_invalid)
  end)

  it("核心应用失败时回滚本地扣费与等级，发送失败回执且保留人工复核 pending", function()
    local h = new_harness({
      apply_purchase = function()
        return {
          ok = false,
          reason = Protocol.REJECTION_REASONS.INVALID_STATE,
        }
      end,
    })
    local body_price = Config.PERMANENT_UPGRADES.SNAKE_BODY.PRICE_GOLD_BEANS
    local initial_balance = body_price * 2
    h.account_store.data["acc-1"] = {
      schema_version = ServerApp.Persistence.SCHEMA_VERSION,
      gold_beans = initial_balance,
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
    enter_and_die(h.sim, "acc-1")

    local player = { UserId = "acc-1" }
    local request_id = "req-apply-failed"
    assert.is_true(h.purchase:request_purchase(
      player,
      "acc-1",
      purchase_message(3, request_id, Protocol.UPGRADES.SNAKE_BODY)
    ))
    local done_ok, done_reason = h.purchase:on_purchase_completed(
      "acc-1",
      h.goods_map.SNAKE_BODY,
      1
    )
    assert.is_false(done_ok)
    assert.are.equal(Protocol.REJECTION_REASONS.INVALID_STATE, done_reason)
    assert.are.equal(1, #h.receipts)
    local failure = h.receipts[1]
    assert.are.equal(player, failure.player)
    assert.are.equal(request_id, failure.fields.request_id)
    assert.is_false(failure.fields.ok)
    assert.are.equal(Protocol.REJECTION_REASONS.INVALID_STATE, failure.fields.reason)
    assert.are.equal(0, failure.fields.cost)
    assert.are.equal(initial_balance, failure.fields.balance)
    assert.are.equal(0, failure.fields.level)
    local stored = h.account_store.data["acc-1"]
    assert.are.equal(initial_balance, stored.gold_beans)
    assert.are.equal(0, stored.permanent_levels.SNAKE_BODY)
    assert.is_nil(stored.processed_requests[request_id])
    for i = 1, #stored.processed_request_order do
      assert.is_true(stored.processed_request_order[i] ~= request_id)
    end
    local snapshot = h.sim:snapshot("acc-1")
    assert.are.equal(initial_balance, snapshot.local_player.gold_beans)
    assert.are.equal(0, snapshot.local_player.upgrades.SNAKE_BODY)
    local pending = h.purchase:get_pending("acc-1")
    assert.is_not_nil(pending)
    assert.are.equal(ServerApp.Purchase.PHASE.MANUAL_REVIEW, pending.phase)
  end)

  it("购买超时后重试随后战场应用失败时，不重复扣费发货或发成功回执，并完成本地补偿与保留人工复核", function()
    local h = new_harness({ max_retries = 1 })
    local body_price = Config.PERMANENT_UPGRADES.SNAKE_BODY.PRICE_GOLD_BEANS
    local initial_balance = body_price * 2
    h.account_store.data["acc-1"] = {
      schema_version = ServerApp.Persistence.SCHEMA_VERSION,
      gold_beans = initial_balance,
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
    enter_and_die(h.sim, "acc-1")

    local player = { UserId = "acc-1" }
    local request_id = "req-timeout-then-apply-fail"
    local req_ok, req_status = h.purchase:request_purchase(
      player,
      "acc-1",
      purchase_message(3, request_id, Protocol.UPGRADES.SNAKE_BODY)
    )
    assert.is_true(req_ok)
    assert.are.equal("pending", req_status)
    assert.are.equal(1, #h.commodity.prompt_calls)

    h.account_store.update_failures = 1
    h.account_store.update_failures_after_write = 1
    local done_ok, done_err = h.purchase:on_purchase_completed(
      "acc-1",
      h.goods_map.SNAKE_BODY,
      1
    )
    assert.is_false(done_ok)
    assert.is_string(done_err)
    assert.are.equal(0, #h.receipts)
    assert.are.equal(initial_balance - body_price, h.account_store.data["acc-1"].gold_beans)
    assert.are.equal(1, h.account_store.data["acc-1"].permanent_levels.SNAKE_BODY)
    assert.is_not_nil(h.account_store.data["acc-1"].processed_requests[request_id])
    assert.are.equal(0, h.sim:snapshot("acc-1").local_player.upgrades.SNAKE_BODY)
    assert.are.equal(ServerApp.Purchase.PHASE.PERSIST_FAILED, h.purchase:get_pending("acc-1").phase)

    local waiting_snap = h.sim:snapshot("acc-1")
    local wait_ticks = waiting_snap.local_player.revive.remaining_ticks
    assert.is_true(wait_ticks > 0)
    for _ = 1, wait_ticks do
      h.sim:step()
    end
    assert.is_true(h.sim:submit("acc-1", Protocol.new_message(Protocol.MESSAGE_TYPES.CHOOSE_REVIVE, 4, {
      request_id = "revive-before-retry",
      mode = Protocol.REVIVE_MODES.FREE,
    })))
    h.sim:step()
    local alive_snap = h.sim:snapshot("acc-1")
    assert.is_nil(alive_snap.local_player.revive)
    assert.are.equal(0, #alive_snap.revive_waiting)

    local retry_ok, retry_reason = h.purchase:retry_pending("acc-1")
    assert.is_false(retry_ok)
    assert.are.equal(Protocol.REJECTION_REASONS.INVALID_STATE, retry_reason)
    assert.are.equal(1, #h.commodity.prompt_calls)
    assert.are.equal(1, #h.receipts)
    local receipt = h.receipts[1]
    assert.are.equal(player, receipt.player)
    assert.are.equal(request_id, receipt.fields.request_id)
    assert.is_false(receipt.fields.ok)
    assert.are.equal(Protocol.REJECTION_REASONS.INVALID_STATE, receipt.fields.reason)
    assert.are.equal(0, receipt.fields.cost)
    assert.are.equal(initial_balance, receipt.fields.balance)
    assert.are.equal(0, receipt.fields.level)

    local stored = h.account_store.data["acc-1"]
    assert.are.equal(initial_balance, stored.gold_beans)
    assert.are.equal(0, stored.permanent_levels.SNAKE_BODY)
    assert.is_nil(stored.processed_requests[request_id])
    for i = 1, #stored.processed_request_order do
      assert.is_true(stored.processed_request_order[i] ~= request_id)
    end
    local snapshot = h.sim:snapshot("acc-1")
    assert.are.equal(initial_balance, snapshot.local_player.gold_beans)
    assert.are.equal(0, snapshot.local_player.upgrades.SNAKE_BODY)

    local pending = h.purchase:get_pending("acc-1")
    assert.is_not_nil(pending)
    assert.are.equal(ServerApp.Purchase.PHASE.MANUAL_REVIEW, pending.phase)
    assert.are.equal(request_id, pending.request_id)
    assert.are.equal(Protocol.REJECTION_REASONS.INVALID_STATE, pending.last_error)

    local errors = h.purchase:get_errors()
    local saw_persist = false
    local saw_apply_core = false
    for i = 1, #errors do
      if errors[i].stage == "persist" then
        saw_persist = true
      elseif errors[i].stage == "apply_core" then
        saw_apply_core = true
      end
    end
    assert.is_true(saw_persist)
    assert.is_true(saw_apply_core)

    local second_retry_ok, second_retry_err = h.purchase:retry_pending("acc-1")
    assert.is_false(second_retry_ok)
    assert.are.equal("pending_not_retryable", second_retry_err)

    local replay_ok, replay_status = h.purchase:request_purchase(
      player,
      "acc-1",
      purchase_message(5, request_id, Protocol.UPGRADES.SNAKE_BODY)
    )
    assert.is_true(replay_ok)
    assert.are.equal(Protocol.REJECTION_REASONS.DUPLICATE, replay_status)
    assert.are.equal(1, #h.receipts)

    local next_ok, next_reason = h.purchase:request_purchase(
      player,
      "acc-1",
      purchase_message(6, "req-blocked-by-manual-review", Protocol.UPGRADES.SPEED)
    )
    assert.is_false(next_ok)
    assert.are.equal(Protocol.REJECTION_REASONS.CONFLICT, next_reason)
    assert.are.equal(1, #h.commodity.prompt_calls)
    assert.are.equal(2, #h.receipts)
    assert.is_false(h.receipts[2].fields.ok)
    assert.are.equal("req-blocked-by-manual-review", h.receipts[2].fields.request_id)
    assert.are.equal(Protocol.REJECTION_REASONS.CONFLICT, h.receipts[2].fields.reason)
  end)

  it("余额刚好够购买时，落盘后先应用战场再同步账号上下文仍可成功发货", function()
    local h = new_harness()
    local body_price = Config.PERMANENT_UPGRADES.SNAKE_BODY.PRICE_GOLD_BEANS
    h.account_store.data["acc-exact"] = {
      schema_version = ServerApp.Persistence.SCHEMA_VERSION,
      gold_beans = body_price,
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
    assert.is_true(h.purchase:request_purchase(
      player,
      "acc-exact",
      purchase_message(3, "req-exact-balance", Protocol.UPGRADES.SNAKE_BODY)
    ))
    local done_ok, done_status = h.purchase:on_purchase_completed(
      "acc-exact",
      h.goods_map.SNAKE_BODY,
      1
    )
    assert.is_true(done_ok)
    assert.are.equal("completed", done_status)
    assert.is_nil(h.purchase:get_pending("acc-exact"))
    assert.are.equal(1, #h.receipts)
    assert.is_true(h.receipts[1].fields.ok)
    assert.are.equal(0, h.receipts[1].fields.balance)
    assert.are.equal(1, h.receipts[1].fields.level)
    assert.are.equal(0, h.account_store.data["acc-exact"].gold_beans)
    assert.are.equal(1, h.account_store.data["acc-exact"].permanent_levels.SNAKE_BODY)
    assert.are.equal(0, h.sim:snapshot("acc-exact").local_player.gold_beans)
    assert.are.equal(1, h.sim:snapshot("acc-exact").local_player.upgrades.SNAKE_BODY)
  end)
end)
