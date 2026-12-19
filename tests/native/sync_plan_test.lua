local plan = require("tools.sync_plan")

describe("sync_plan", function()
  it("文本行尾统一为 LF", function()
    assert.are.equal("a\nb\nc", plan.normalize_eol("a\r\nb\rc"))
  end)

  it("二进制内容不改写", function()
    assert.are.equal("PNG\r\n\0\r\n", plan.normalize_eol("PNG\r\n\0\r\n"))
  end)

  it("必选回灌运行时 API 存根与 data 且编辑时存根可选", function()
    assert.same({ "EggyAPI.lua" }, plan.ROOT_FILES)
    assert.same({ "EggyEditorAPI.lua" }, plan.OPTIONAL_ROOT_FILES)
    assert.are.equal("data", plan.DATA_DIR)
  end)

  it("stale 只包含仓库有而宿主没有的文件", function()
    assert.same({ "a.lua", "z.lua" }, plan.stale_files({ "keep.lua" }, { "z.lua", "keep.lua", "a.lua" }))
  end)

  it("gitkeep 永不进入删除计划", function()
    assert.same({}, plan.stale_files({}, { ".gitkeep" }))
    assert.is_true(plan.is_repo_metadata(".gitkeep"))
    assert.is_false(plan.is_repo_metadata("sub/.gitkeep"))
  end)
end)
