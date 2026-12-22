local luassert = require("luassert")

describe("测试执行器与 luassert 语义契约", function()
  it("测试文件全局 assert 与 require 模块全局 _G.assert 都是同一 luassert 实例", function()
    assert.is_table(luassert)
    assert.are.equal(luassert, assert)
    assert.are.equal(luassert, _G.assert)
    -- 与 require 加载的 support 模块一样，以 _G 作为 _ENV 查找 assert。
    local module_env_assert = assert(load("return assert", "module_env_probe", "t", _G))()
    assert.are.equal(luassert, module_env_assert)
  end)

  it("原生风格 assert 成功时返回首参数，失败时抛 failure 对象", function()
    assert.are.equal(42, assert(42, "应透传"))
    local ok, err = pcall(function() assert(false, "原生断言哨兵") end)
    assert.is_false(ok)
    assert.is_table(err)
    local mt = getmetatable(err)
    assert.is_table(mt)
    assert.are.equal("failure", mt.__type)
    assert.is_truthy(tostring(err):find("原生断言哨兵", 1, true))
  end)

  it("深比较与引用相等区分：同构独立表 only same 可通过", function()
    local first = { b = 3, a = { 1, 2 } }
    local second = { a = { 1, 2 }, b = 3 }
    assert.are.same(first, second)
    assert.are_not.same({ 1, 2 }, { 2, 1 })
    local equal_ok, err = pcall(function() assert.are.equal(first, second) end)
    assert.is_false(equal_ok)
    assert.is_table(err)
  end)

  it("环引用与 __eq 元表不会掩盖 same 比较中的结构差异", function()
    local cycle_a = { v = 1 }
    cycle_a.self = cycle_a
    local cycle_b = { v = 1 }
    cycle_b.self = cycle_b
    assert.are.same(cycle_a, cycle_b)

    local cycle_other = { v = 2 }
    cycle_other.self = cycle_other
    assert.are_not.same(cycle_a, cycle_other)
    assert.is_false(pcall(function() assert.are.same(cycle_a, cycle_other) end))

    local eq_mt = { __eq = function() return true end }
    local meta_a = setmetatable({ v = 1 }, eq_mt)
    local meta_b = setmetatable({ v = 2 }, eq_mt)
    assert.is_true(meta_a == meta_b, "控制条件：__eq 必须让 == 成立")
    assert.are.equal(meta_a, meta_b)
    assert.is_false(pcall(function() assert.are.same(meta_a, meta_b) end))
  end)

  it("失败断言确实抛错，且 has_error 按 luassert 精确匹配而非子串匹配", function()
    local ok, err = pcall(function() assert.are.equal("左值", "右值") end)
    assert.is_false(ok)
    assert.is_table(err)
    local mt = getmetatable(err)
    assert.is_table(mt)
    assert.are.equal("failure", mt.__type)

    assert.has_error(function() error("expected", 0) end, "expected")
    local substring_ok = pcall(function()
      assert.has_error(function() error("expected_suffix", 0) end, "expected")
    end)
    assert.is_false(substring_ok, "错误消息仅子串包含时不应通过 has_error 精确匹配")
  end)

  it("只读快照代理（__metatable=false 且无原始键）的 same 比较不被当成空表", function()
    local function make_proxy(backing)
      return setmetatable({}, {
        __index = backing,
        __len = function() return #backing end,
        __pairs = function() return next, backing, nil end,
        __metatable = false,
      })
    end
    local one_item = make_proxy({ { id = 1, kind = "Food10" } })
    local two_items = make_proxy({ { id = 1, kind = "Food10" }, { id = 2, kind = "Food3" } })
    local one_copy = make_proxy({ { id = 1, kind = "Food10" } })

    assert.is_false(pcall(function() assert.are.same({}, one_item) end))
    assert.is_false(pcall(function() assert.are.same(one_item, two_items) end))
    assert.are.same(one_item, one_copy)
    assert.are.same({}, make_proxy({}))
  end)
end)
