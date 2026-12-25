local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Host = require("server.gate.api").Host
local FakeHost = require("tests.support.fake_host")
local Helpers = require("tests.support.host_test_helpers")
local GoodsCatalog = require("tests.support.server_gate_harness").GoodsCatalog

local Config = Kernel.Config
local Upgrade, Mode = Protocol.UPGRADES, Protocol.REVIVE_MODES
local Message = Protocol.MESSAGE_TYPES
local SNAPSHOT_STEP_S = (1 / Config.TICK_RATE) * Protocol.SNAPSHOT.INTERVAL_TICKS

-- 预期商品键集合来自协议常量而非商品目录自身，避免真源自证。
local EXPECTED_PRODUCTS = {
  Upgrade.SNAKE_BODY,
  Upgrade.SPEED,
  Upgrade.SIZE,
  Upgrade.MAGNET,
  Upgrade.REVIVE_TIME_CARD,
  Mode.KEEP_REVIVE,
  Mode.PARADISE_COIN,
}

-- 独立的 7 项正式 RawId 精确字面量真源：防止真源内部拼写或互换错误与真源自证同时全绿。
local EXPECTED_RAW_IDS = {
  [Upgrade.SNAKE_BODY] = "ayx0SFBQdmOAyYV8",
  [Upgrade.SPEED] = "ayx0SVBQdmOAyYV9",
  [Upgrade.SIZE] = "ayx0SlBQdmOAyYV+",
  [Upgrade.MAGNET] = "ayx0S1BQdmOAyYV/",
  [Upgrade.REVIVE_TIME_CARD] = "ayx0TFBQdmOAyYWA",
  [Mode.KEEP_REVIVE] = "ayx0WlBQdmOAyYWG",
  [Mode.PARADISE_COIN] = "ayx0W1BQdmOAyYWH",
}

local function is_upgrade(product)
  return Config.PERMANENT_UPGRADES[product] ~= nil
end

describe("正式商品 RawId 单一真源契约", function()
  it("完整覆盖 7 项协议商品键，映射非空且互不重复", function()
    local expected_keys = {}
    for _, product in ipairs(EXPECTED_PRODUCTS) do
      expected_keys[product] = true
    end

    local enumerated = {}
    local count = 0
    for product, raw_id in pairs(GoodsCatalog.raw_ids) do
      assert.is_true(expected_keys[product] == true, "目录出现非预期商品键: " .. tostring(product))
      assert.is_string(raw_id)
      assert.is_true(#raw_id > 0, "商品 RawId 不得为空字符串")
      assert.is_nil(enumerated[product])
      enumerated[product] = true
      count = count + 1
    end
    assert.are.equal(#EXPECTED_PRODUCTS, count)

    local distinct_raw_ids = {}
    local list = GoodsCatalog.list()
    assert.are.equal(#EXPECTED_PRODUCTS, #list)
    for index, entry in ipairs(list) do
      assert.is_true(expected_keys[entry.product] == true, "list 出现非预期商品键")
      assert.are.equal(GoodsCatalog.get_raw_id(entry.product), entry.raw_id)
      assert.are.equal(GoodsCatalog.raw_ids[entry.product], entry.raw_id)
      assert.is_true(entry.raw_id ~= nil and #entry.raw_id > 0)
      assert.is_nil(distinct_raw_ids[entry.raw_id], "商品 RawId 不得重复: " .. entry.raw_id)
      distinct_raw_ids[entry.raw_id] = true
      if index > 1 then
        assert.is_true(list[index - 1].product < entry.product, "list 应按商品键排序保证确定性")
      end
    end
  end)

  it("7 项正式 RawId 逐项等于独立字面量期望，真源拼写或键值互换立即失败", function()
    for _, product in ipairs(EXPECTED_PRODUCTS) do
      local expected = EXPECTED_RAW_IDS[product]
      assert.is_string(expected)
      assert.are.equal(expected, GoodsCatalog.get_raw_id(product), product)
      assert.are.equal(expected, GoodsCatalog.raw_ids[product], product)
    end
    for _, entry in ipairs(GoodsCatalog.list()) do
      assert.are.equal(EXPECTED_RAW_IDS[entry.product], entry.raw_id)
    end
  end)

  it("只读代理 pairs state 不泄漏底表、next 不枚举原始键、物化表可与字面量真源比较", function()
    local iter_fn, state = pairs(GoodsCatalog.raw_ids)
    assert.is_function(iter_fn)
    local materialized = {}
    for k, v in iter_fn, state do
      materialized[k] = v
    end
    assert.are.same(EXPECTED_RAW_IDS, materialized)

    if state == nil then
      assert.is_nil(state, "当前只读代理 __pairs 的 state 应为 nil")
    elseif type(state) == "table" then
      local before_keys = {}
      for k in pairs(state) do before_keys[k] = true end
      local ok_write = pcall(function() state.__probe_write_test = "x" end)
      if ok_write then
        assert.is_nil(state.__probe_write_test, "对 pairs state 普通赋值不得留下残留键")
      end
      for _, present in pairs(before_keys) do
        assert.is_true(present)
      end
      assert.is_nil(materialized.__probe_write_test)
      for k in pairs(state) do
        assert.is_true(before_keys[k] == true, "pairs state 不得新增枚举键: " .. tostring(k))
      end
    end
    assert.is_nil(next(GoodsCatalog.raw_ids))
  end)

  it("只读映射拒绝外部篡改，list 返回独立副本", function()
    local sample_product = EXPECTED_PRODUCTS[1]
    local original_raw_id = GoodsCatalog.get_raw_id(sample_product)

    local ok_overwrite = pcall(function()
      GoodsCatalog.raw_ids[sample_product] = "tampered-raw-id"
    end)
    assert.is_false(ok_overwrite)
    assert.are.equal(original_raw_id, GoodsCatalog.get_raw_id(sample_product))

    local ok_insert = pcall(function()
      GoodsCatalog.raw_ids.UNKNOWN_PRODUCT = "tampered-new-id"
    end)
    assert.is_false(ok_insert)
    assert.is_nil(GoodsCatalog.get_raw_id("UNKNOWN_PRODUCT"))

    local copy = GoodsCatalog.list()
    local first_product = copy[1].product
    local first_raw_id = copy[1].raw_id
    copy[1].raw_id = "tampered-copy"
    copy[#copy + 1] = { product = "EXTRA", raw_id = "tampered-extra" }
    assert.are.equal(first_raw_id, GoodsCatalog.get_raw_id(first_product))
    assert.are.equal(#EXPECTED_PRODUCTS, #GoodsCatalog.list())
    assert.are.equal(original_raw_id, GoodsCatalog.get_raw_id(sample_product))
  end)

  it("FakeHost 预注册全部 7 项商品且 RawId 与真源一致", function()
    local fake = FakeHost.new()
    assert.is_nil(fake.goods_raw_id, "FakeHost 不再暴露 goods_raw_id 自证方法")
    for _, product in ipairs(EXPECTED_PRODUCTS) do
      local raw_id = EXPECTED_RAW_IDS[product]
      local info = fake.commodity_service:GetGoodsInfo(raw_id)
      assert.is_not_nil(info, "FakeHost 未预注册商品: " .. product)
      assert.are.equal(raw_id, info.RawId)
      assert.is_true(info.IsForSale)
      local currency = is_upgrade(product) and fake.enums.CurrencyType.GOLD
        or (product == Mode.KEEP_REVIVE and fake.enums.CurrencyType.GOLD or fake.enums.CurrencyType.GALLERY)
      assert.is_number(info.Price[currency])
      assert.is_true(info.Price[currency] > 0)
    end
  end)

  describe("Host 购买链路的平台商品标识", function()
    local fake, store, commodity, seq

    before_each(function()
      math.randomseed(133, 88)
      fake = FakeHost.new()
      fake:install()
      store, commodity, seq = fake:account_store(), fake.commodity_service, 0
      assert.is_true(Host.mount())
    end)

    after_each(function()
      Host.dispose()
      fake:uninstall()
    end)

    local function send(player, kind, id, fields)
      seq = seq + 1
      fields.request_id = id
      Helpers.send_command_as(fake, player, assert(Protocol.new_message(kind, seq, fields)))
    end

    local function join_waiting(account_id, gold_beans)
      store.data[account_id] = Helpers.make_account_record(gold_beans, 0, nil, 0, 0)
      local player = fake:make_player(account_id)
      fake:add_player(player)
      send(player, Message.ENTER_ROOM, account_id .. "-enter", {})
      send(player, Message.SELECT_COLOR, account_id .. "-color", { color_index = 1 })
      for _ = 1, 500 do
        fake:advance_time(SNAPSHOT_STEP_S)
        local snap = Helpers.latest_snapshot_for(fake, player, { include_broadcast = true })
        if snap and snap.local_player and snap.local_player.revive then
          return player
        end
      end
      error("未等到复活等待快照: " .. account_id)
    end

    it("经 Host 发起 7 项购买时 CommodityService 收到的 raw_goods_id 与真源完全一致", function()
      local seen = 0
      for _, product in ipairs(EXPECTED_PRODUCTS) do
        local account_id = "goods-cat-" .. tostring(seen + 1)
        local before_prompts = #commodity.prompt_calls
        local player
        if is_upgrade(product) then
          player = join_waiting(account_id, 100000)
          send(player, Message.PURCHASE_REQUEST, account_id .. "-buy", { product = product })
        else
          player = join_waiting(account_id, 0)
          send(player, Message.CHOOSE_REVIVE, account_id .. "-revive", { mode = product })
        end
        assert.are.equal(before_prompts + 1, #commodity.prompt_calls, "商品未唤起支付面板: " .. product)
        local expected_raw_id = EXPECTED_RAW_IDS[product]
        assert.are.equal(expected_raw_id, commodity.prompt_calls[#commodity.prompt_calls].raw_goods_id)
        seen = seen + 1
      end
      assert.are.equal(7, seen)
    end)
  end)
end)
