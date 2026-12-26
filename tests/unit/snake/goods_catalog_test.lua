local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol
local Host = require("server.gate.api").Host
local H = require("tests.support.arena_test_helpers")
local FakeHost = require("tests.support.fake_host")
local HH = require("tests.support.host_test_helpers")
local GoodsCatalog = require("tests.support.server_gate_harness").GoodsCatalog

local UP, MD, MT = Protocol.UPGRADES, Protocol.REVIVE_MODES, Protocol.MESSAGE_TYPES
local same, fields, ok_t = assert.are.same, H.assert_fields, assert.is_true
local PRODUCTS = {
  UP.SNAKE_BODY, UP.SPEED, UP.SIZE, UP.MAGNET, UP.REVIVE_TIME_CARD, MD.KEEP_REVIVE, MD.PARADISE_COIN,
}
-- 独立的 7 项正式 RawId 精确字面量真源：防止真源内部拼写或互换错误与真源自证同时全绿。
local RAW_IDS = {
  [UP.SNAKE_BODY] = "ayx0SFBQdmOAyYV8", [UP.SPEED] = "ayx0SVBQdmOAyYV9",
  [UP.SIZE] = "ayx0SlBQdmOAyYV+", [UP.MAGNET] = "ayx0S1BQdmOAyYV/",
  [UP.REVIVE_TIME_CARD] = "ayx0TFBQdmOAyYWA", [MD.KEEP_REVIVE] = "ayx0WlBQdmOAyYWG",
  [MD.PARADISE_COIN] = "ayx0W1BQdmOAyYWH",
}

describe("正式商品 RawId 单一真源契约", function()
  it("完整覆盖 7 项字面量 RawId、排序去重，只读代理与 list 副本防篡改", function()
    local allowed, seen, distinct, count = {}, {}, {}, 0
    for _, p in ipairs(PRODUCTS) do
      local exp = RAW_IDS[p]
      allowed[p] = true
      same({ "string", exp, exp }, { type(exp), GoodsCatalog.get_raw_id(p), GoodsCatalog.raw_ids[p] })
    end
    for p, rid in pairs(GoodsCatalog.raw_ids) do
      ok_t(allowed[p] == true and type(rid) == "string" and #rid > 0 and seen[p] == nil)
      seen[p], count = true, count + 1
    end

    local list = GoodsCatalog.list()
    same({ 7, #PRODUCTS, #PRODUCTS }, { #PRODUCTS, count, #list })
    for i, e in ipairs(list) do
      local exp = RAW_IDS[e.product]
      ok_t(allowed[e.product] == true and type(e.raw_id) == "string" and #e.raw_id > 0)
      same({ exp, exp, exp }, { e.raw_id, GoodsCatalog.get_raw_id(e.product), GoodsCatalog.raw_ids[e.product] })
      assert.is_nil(distinct[e.raw_id], "商品 RawId 不得重复: " .. e.raw_id)
      distinct[e.raw_id] = true
      if i > 1 then ok_t(list[i - 1].product < e.product, "list 应按商品键排序保证确定性") end
    end

    local mat, proxy_n = H.assert_read_only_pairs(GoodsCatalog.raw_ids)
    same({ RAW_IDS, #PRODUCTS }, { mat, proxy_n })

    local s, orig = PRODUCTS[1], GoodsCatalog.get_raw_id(PRODUCTS[1])
    for _, kv in ipairs({ { s, "tampered" }, { "UNKNOWN_PRODUCT", "x" } }) do
      local ok = pcall(function()
        GoodsCatalog.raw_ids[kv[1]] = kv[2]
      end)
      assert.is_false(ok)
    end
    local p1, r1 = list[1].product, list[1].raw_id
    list[1].raw_id, list[#list + 1] = "tampered-copy", { product = "EXTRA", raw_id = "tampered-extra" }
    assert.is_nil(GoodsCatalog.get_raw_id("UNKNOWN_PRODUCT"))
    same({ r1, #PRODUCTS, orig }, { GoodsCatalog.get_raw_id(p1), #GoodsCatalog.list(), GoodsCatalog.get_raw_id(s) })
  end)

  it("FakeHost 预注册及经 Host 发起 7 项购买均与真源 RawId 完全一致", function()
    local fake = FakeHost.new()
    assert.is_nil(fake.goods_raw_id, "FakeHost 不再暴露 goods_raw_id 自证方法")
    for _, p in ipairs(PRODUCTS) do
      local info = assert(fake.commodity_service:GetGoodsInfo(RAW_IDS[p]), "FakeHost 未预注册商品: " .. p)
      fields(info, { RawId = RAW_IDS[p], IsForSale = true }, p)
      local cur = fake.enums.CurrencyType.GOLD
      if p == MD.PARADISE_COIN then cur = fake.enums.CurrencyType.GALLERY end
      ok_t(type(info.Price[cur]) == "number" and info.Price[cur] > 0)
    end

    fake:install()
    local ok, err = pcall(function()
      local store, com = fake:account_store(), fake.commodity_service
      HH.mount_with_gm()
      for i, p in ipairs(PRODUCTS) do
        local acc, before, is_up = "goods-cat-" .. i, #com.prompt_calls, Kernel.Config.PERMANENT_UPGRADES[p] ~= nil
        local gold = 0
        if is_up then gold = 100000 end
        store.data[acc] = HH.make_account_record(gold, 0)
        local player = fake:make_player(acc)
        HH.spawn_board_player(fake, player)
        HH.wait_until_revive_waiting(fake, player)
        if is_up then
          local msg = assert(Protocol.new_message(MT.PURCHASE_REQUEST, i, { request_id = acc .. "-buy", product = p }))
          HH.send_command_as(fake, player, msg)
        else
          HH.choose_revive(fake, player, p, i, acc .. "-revive")
        end
        same({ before + 1, RAW_IDS[p] }, { #com.prompt_calls, com.prompt_calls[#com.prompt_calls].raw_goods_id })
      end
    end)
    Host.dispose()
    fake:uninstall()
    ok_t(ok, tostring(err))
  end)
end)
