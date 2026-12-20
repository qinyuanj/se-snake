-- 账号 token 编码测试：真实引擎 UserId 特殊字符必须映射到协议安全字符集。
local Kernel = require("common.arena_rules.api")
local Protocol = require("common.arena_messages.api").Protocol

describe("账号标识协议安全编码", function()
  local AccountToken = Kernel.AccountToken

  it("安全账号保持不变，真实 UserId 特殊字符编码为带前缀的 base64url", function()
    assert.are.equal("acc-1", AccountToken.encode("acc-1"))
    assert.are.equal("_b64_YVY0aFJQRThnK1RCT09UWA", AccountToken.encode("aV4hRPE8g+TBOOTX"))
    assert.are.equal("_b64_YS9iPWM", AccountToken.encode("a/b=c"))
  end)

  it("保留前缀避免与原始安全账号冲突，输出均为合法 token", function()
    assert.are.equal("_b64_JTJC", AccountToken.encode("%2B"))
    assert.is_true(AccountToken.encode("_b64_abc"):sub(1, 5) == "_b64_")
    assert.are_not.equal("_b64_abc", AccountToken.encode("_b64_abc"))
    local samples = { "acc-1", "aV4hRPE8g+TBOOTX", "a/b=c", "%2B", "_b64_abc" }
    for i = 1, #samples do
      local encoded = AccountToken.encode(samples[i])
      assert.is_not_nil(encoded)
      assert.is_true(#encoded <= Protocol.LIMITS.MAX_ACCOUNT_ID_BYTES)
      assert.is_truthy(encoded:match("^[A-Za-z0-9_%.:@%-]+$"))
    end
  end)

  it("空账号返回 nil", function()
    assert.is_nil(AccountToken.encode(nil))
    assert.is_nil(AccountToken.encode(""))
  end)
end)
