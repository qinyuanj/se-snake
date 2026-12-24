-- 开发期 GM 抽屉面板单测：父子容器与局部坐标、Init 幂等、五 Tab 唯一可见、意图派发、七档画幅几何与 dispose 零残留。
local UiKit = require("client.arena_panels.api")
local FakeUiFactory = require("tests.support.fake_ui_factory")
local Spoke = require("common.packages.spoke.api")

local Tokens = UiKit.Tokens

-- 独立字面量规格：GM 五个 Tab、三属性、十技能与四快捷意图来自 ADR-0004，避免拿 GmConfig 自证。
local TAB_SPECS = {
  { id = "attr", label = "属性" },
  { id = "body", label = "蛇体" },
  { id = "skill", label = "技能" },
  { id = "immortal", label = "无敌" },
  { id = "quick", label = "快捷" },
}
local ATTRIBUTE_SPECS = {
  { id = "speed", action = "attr.speed.delta", max_action = "attr.speed.max" },
  { id = "size", action = "attr.size.delta", max_action = "attr.size.max" },
  { id = "magnet", action = "attr.magnet.delta", max_action = "attr.magnet.max" },
}
local SKILL_IDS = {
  "InkBomb", "FireRing", "MudSwamp", "AutoTurret", "Scalpel",
  "GoldenBell", "Vacuum", "SpeedBoots", "Giantize", "DisguiseMine",
}
local QUICK_SPECS = {
  { id = "max", action = "quick.max" },
  { id = "reset_score", action = "quick.reset_score" },
  { id = "kill", action = "quick.kill" },
  { id = "clear", action = "quick.clear" },
}

local VIEWPORTS = {
  { 1920, 1440 },
  { 1920, 1199 },
  { 1920, 1080 },
  { 2280, 1080 },
  { 2402, 1080 },
  { 1920, 886 },
  { 720, 1280 },
}

local function make_panel()
  local factory = FakeUiFactory.new()
  local commands = {}
  local panel = UiKit.GmPanel.new(factory, {
    on_command = function(fields)
      commands[#commands + 1] = fields
    end,
  })
  return factory, panel, commands
end

local function node(factory, name)
  local found = factory.nodes[name]
  assert.is_not_nil(found, "缺少节点: " .. name)
  return found
end

local function descendants(root)
  local out = {}
  local function walk(current)
    for _, child in ipairs(current.children) do
      out[#out + 1] = child
      walk(child)
    end
  end
  walk(root)
  return out
end

local function rect_overlap(left, right)
  return left.x < right.x + right.w
    and right.x < left.x + left.w
    and left.y < right.y + right.h
    and right.y < left.y + left.h
end

local function assert_rect_equal(actual, expected, label)
  assert.are.equal(expected.x, actual.x, label .. " x")
  assert.are.equal(expected.y, actual.y, label .. " y")
  assert.are.equal(expected.w, actual.w, label .. " w")
  assert.are.equal(expected.h, actual.h, label .. " h")
end

describe("client.arena_panels GM 抽屉面板", function()
  it("Init 一次性建齐父子容器与五 Tab，重复 Init 幂等且工厂契约严格", function()
    local factory, panel = make_panel()
    panel:Init()
    local created = factory.create_count
    assert.is_true(created >= 50, "五个 Tab 的节点应一次性建齐，实际: " .. tostring(created))
    assert.are.equal(#factory.order, created)

    local seen = {}
    for _, item in ipairs(factory.order) do
      assert.is_nil(seen[item.name], "节点重名: " .. tostring(item.name))
      seen[item.name] = true
    end

    local tab_count = 0
    for _, item in ipairs(factory.order) do
      if item.name:match("^gm_tab_") and not item.name:match("_text$") then
        tab_count = tab_count + 1
      end
      assert.is_nil(item.name:match("permanent"), "不应存在永久强化入口: " .. item.name)
      assert.is_nil(item.name:match("upgrade"), "不应存在永久升级入口: " .. item.name)
    end
    assert.are.equal(5, tab_count)

    for _, tab in ipairs(TAB_SPECS) do
      local tab_node = node(factory, "gm_tab_" .. tab.id)
      assert.are.equal(tab.label, node(factory, "gm_tab_" .. tab.id .. "_text").Text)
      assert.are.equal(tab_node, node(factory, "gm_tab_" .. tab.id .. "_text").parent)
      local page = node(factory, "gm_page_" .. tab.id)
      assert.are.equal("EUILayout", page.kind)
      assert.are.equal(node(factory, "gm_drawer"), page.parent)
    end

    local drawer = node(factory, "gm_drawer")
    assert.are.equal("EUILayout", drawer.kind)
    assert.is_nil(drawer.parent)
    local bg = node(factory, "gm_drawer_bg")
    assert.are.equal(drawer, bg.parent)
    assert.are.equal(Tokens.ASSET.BLOCK, bg.Image)
    assert.are.equal(node(factory, "gm_page_attr"), node(factory, "gm_attr_speed_label").parent)
    assert.are.equal(node(factory, "gm_page_skill"), node(factory, "gm_skill_InkBomb").parent)
    assert.are.equal(node(factory, "gm_page_quick"), node(factory, "gm_quick_max").parent)

    panel:Init()
    assert.are.equal(created, factory.create_count)

    assert.has_error(function()
      UiKit.GmPanel.new(nil)
    end)
    assert.has_error(function()
      UiKit.GmPanel.new({
        create_label = function()
          return nil
        end,
      })
    end)
  end)

  it("折叠态只显示入口，展开后同一时刻只有一个 Tab 内容有效可见，模态互斥语义不变", function()
    local factory, panel = make_panel()
    panel:Init()
    panel:Update()
    local toggle = node(factory, "gm_toggle")
    local drawer = node(factory, "gm_drawer")

    assert.is_true(toggle:is_effectively_visible())
    assert.is_false(drawer:is_effectively_visible())
    for _, item in ipairs(descendants(drawer)) do
      assert.is_false(item:is_effectively_visible(), "折叠态抽屉子节点不应可见: " .. item.name)
    end

    assert.is_true(toggle:simulate_click())
    assert.is_false(toggle:is_effectively_visible())
    assert.is_false(toggle.Visible)
    assert.is_true(drawer:is_effectively_visible())

    local function visible_pages()
      local list = {}
      for _, tab in ipairs(TAB_SPECS) do
        if node(factory, "gm_page_" .. tab.id):is_effectively_visible() then
          list[#list + 1] = tab.id
        end
      end
      return list
    end

    for _, tab in ipairs(TAB_SPECS) do
      assert.is_true(node(factory, "gm_tab_" .. tab.id):simulate_click())
      assert.are.same({ tab.id }, visible_pages(), "同一时刻只能有一个 Tab 页可见")
      for _, other in ipairs(TAB_SPECS) do
        local page = node(factory, "gm_page_" .. other.id)
        local should_show = other.id == tab.id
        assert.are.equal(should_show, page:is_effectively_visible(), "Tab 页可见性错误: " .. other.id)
        for _, child in ipairs(descendants(page)) do
          assert.are.equal(should_show, child:is_effectively_visible(), "页内节点可见性不一致: " .. child.name)
        end
      end
    end

    local collapse = node(factory, "gm_collapse")
    assert.is_true(collapse:simulate_click())
    assert.is_true(toggle:is_effectively_visible())
    assert.is_false(drawer:is_effectively_visible())
    for _, item in ipairs(descendants(drawer)) do
      assert.is_false(item:is_effectively_visible(), "收起后抽屉子节点应全部隐藏: " .. item.name)
    end

    assert.is_true(toggle:simulate_click())
    panel:set_mode(true, false)
    assert.is_false(drawer:is_effectively_visible())
    assert.is_true(toggle:is_effectively_visible())
    panel:set_mode(false, false)
    assert.is_false(toggle:is_effectively_visible())
    assert.is_false(drawer:is_effectively_visible())
    panel:set_mode(true, false)
    assert.is_true(toggle:is_effectively_visible())
    assert.is_false(drawer:is_effectively_visible())

    assert.is_true(toggle:simulate_click())
    panel:set_mode(true, true)
    assert.is_false(toggle:is_effectively_visible(), "展开态入口必须隐藏")
    assert.is_true(drawer:is_effectively_visible())
  end)

  it("全部 GM 按钮派发配置内意图，隐藏页不可点，回显来自权威快照与事件", function()
    local factory, panel, commands = make_panel()
    panel:Init()
    panel:Update()
    local created = factory.create_count
    assert.is_true(node(factory, "gm_toggle"):simulate_click())

    local attr_cfg = ATTRIBUTE_SPECS
    for _, def in ipairs(attr_cfg) do
      assert.is_true(node(factory, "gm_attr_" .. def.id .. "_minus"):simulate_click())
      assert.are.same({ action = def.action, value = -1 }, commands[#commands])
      assert.is_true(node(factory, "gm_attr_" .. def.id .. "_plus"):simulate_click())
      assert.are.same({ action = def.action, value = 1 }, commands[#commands])
    end
    local before_max = #commands
    assert.is_true(node(factory, "gm_attr_max"):simulate_click())
    assert.are.equal(before_max + #attr_cfg, #commands)
    for i, def in ipairs(attr_cfg) do
      assert.are.same({ action = def.max_action }, commands[before_max + i])
    end

    local before_hidden = #commands
    assert.is_false(node(factory, "gm_skill_InkBomb"):simulate_click(), "隐藏 Tab 按钮不可点击")
    assert.are.equal(before_hidden, #commands)

    assert.is_true(node(factory, "gm_tab_body"):simulate_click())
    assert.is_false(node(factory, "gm_attr_speed_plus"):simulate_click(), "切页后旧页按钮不可点击")
    assert.is_true(node(factory, "gm_body_score_minus"):simulate_click())
    assert.are.same({ action = "score.delta", value = -100 }, commands[#commands])
    assert.is_true(node(factory, "gm_body_score_plus"):simulate_click())
    assert.are.same({ action = "score.delta", value = 100 }, commands[#commands])
    assert.is_true(node(factory, "gm_body_score_set"):simulate_click())
    assert.are.same({ action = "score.set", value = 9999 }, commands[#commands])

    assert.is_true(node(factory, "gm_tab_skill"):simulate_click())
    for _, skill_id in ipairs(SKILL_IDS) do
      assert.is_true(node(factory, "gm_skill_" .. skill_id):simulate_click())
      assert.are.same({ action = "skill.grant", skill = skill_id }, commands[#commands])
    end
    assert.is_true(node(factory, "gm_skill_clear"):simulate_click())
    assert.are.same({ action = "skill.clear" }, commands[#commands])

    assert.is_true(node(factory, "gm_tab_immortal"):simulate_click())
    assert.is_true(node(factory, "gm_immortal_on"):simulate_click())
    assert.are.same({ action = "immortal.on", value = 10 }, commands[#commands])
    assert.is_true(node(factory, "gm_immortal_off"):simulate_click())
    assert.are.same({ action = "immortal.off" }, commands[#commands])

    assert.is_true(node(factory, "gm_tab_quick"):simulate_click())
    for _, def in ipairs(QUICK_SPECS) do
      assert.is_true(node(factory, "gm_quick_" .. def.id):simulate_click())
      assert.are.same({ action = def.action }, commands[#commands])
    end

    local allowed = {}
    for _, def in ipairs(attr_cfg) do
      allowed[def.action] = true
      allowed[def.max_action] = true
    end
    allowed["score.delta"] = true
    allowed["score.set"] = true
    allowed["skill.grant"] = true
    allowed["skill.clear"] = true
    allowed["immortal.on"] = true
    allowed["immortal.off"] = true
    for _, def in ipairs(QUICK_SPECS) do
      allowed[def.action] = true
    end
    assert.is_true(#commands > 20)
    for _, command in ipairs(commands) do
      assert.is_true(allowed[command.action] == true, "未知 GM 意图: " .. tostring(command.action))
      assert.is_nil(tostring(command.action):match("permanent"))
      assert.is_nil(tostring(command.action):match("upgrade"))
    end

    panel:set_status("已发送：attr.speed.delta")
    panel:Update({
      local_entity_id = 7,
      snakes = {
        {
          entity_id = 7,
          score = 123,
          segments = { 1, 2, 3, 4, 5 },
          attributes = { speed_tier = 2, size_tier = 3, magnet_tier = 4 },
        },
      },
    })
    assert.are.equal("2", node(factory, "gm_attr_speed_value").Text)
    assert.are.equal("3", node(factory, "gm_attr_size_value").Text)
    assert.are.equal("4", node(factory, "gm_attr_magnet_value").Text)
    assert.are.equal("123", node(factory, "gm_body_score_value").Text)
    assert.are.equal("5", node(factory, "gm_body_segment_value").Text)
    assert.are.equal("已发送：attr.speed.delta", node(factory, "gm_status").Text)
    assert.are.equal(created, factory.create_count, "Update 不得新建节点")
  end)

  it("外部 Manual 树冲刷才更新 GM，状态文本即时派生且同 Tab 零无关写", function()
    local factory, panel = make_panel()
    panel:Init()
    local tree = Spoke.SpokeTree.spawn_manual(Spoke.LambdaEpoch.new(function(builder) panel:attach_spoke(builder) end))
    local status = node(factory, "gm_status")
    local score = node(factory, "gm_body_score_value")
    local tab = node(factory, "gm_tab_attr")
    panel:Relayout(1920, 1080)
    panel:set_mode(false, true)
    panel:set_status("已发送")
    panel:Update({ local_entity_id = 7, snakes = { { entity_id = 7, score = 22 } } })
    assert.are.equal("0", score.Text)
    assert.is_false(node(factory, "gm_drawer").Visible)
    tree:flush()
    assert.are.equal("22", score.Text)
    assert.are.equal("已发送", status.Text)
    local writes, colors = status.set_text_calls, tab.set_color_calls
    assert.is_true(tab:simulate_click())
    panel:set_status("已发送")
    tree:flush()
    assert.are.equal(writes, status.set_text_calls)
    assert.are.equal(colors, tab.set_color_calls)
    assert.is_true(node(factory, "gm_tab_body"):simulate_click())
    assert.is_true(node(factory, "gm_page_attr").Visible)
    tree:flush()
    assert.is_true(node(factory, "gm_page_body").Visible)
    assert.is_false(node(factory, "gm_page_attr").Visible)
    assert.are.equal(writes, status.set_text_calls)
    assert.is_nil(tree.fault)
    panel:dispose()
    tree:dispose()
    factory:dispose()
  end)

  it("切页后旧 GM 按钮在投影前和隐藏后均拒绝迟到点击", function()
    local factory, panel, commands = make_panel()
    panel:Init()
    local tree = assert(Spoke.SpokeTree.spawn_manual(Spoke.LambdaEpoch.new(function(builder)
      panel:attach_spoke(builder)
    end)))
    panel:set_mode(false, true)
    tree:flush()
    local attr = node(factory, "gm_attr_speed_plus")
    assert.is_true(attr:simulate_click())
    assert.are.same({ { action = "attr.speed.delta", value = 1 } }, commands)

    assert.is_true(node(factory, "gm_tab_body"):simulate_click())
    assert.is_true(attr.Visible)
    assert.is_true(attr.TouchEnabled)
    attr.OnClicked:Fire()
    assert.are.equal(1, #commands)
    tree:flush()
    assert.is_false(attr.Visible)
    assert.is_false(attr.TouchEnabled)
    assert.is_true(node(factory, "gm_body_score_plus").TouchEnabled)
    attr.OnClicked:Fire()
    assert.are.equal(1, #commands)

    assert.is_true(node(factory, "gm_tab_quick"):simulate_click())
    tree:flush()
    assert.is_true(node(factory, "gm_quick_kill"):simulate_click())
    assert.are.same({ { action = "attr.speed.delta", value = 1 }, { action = "quick.kill" } }, commands)
    assert.is_nil(tree.fault)
    panel:dispose()
    tree:dispose()
    factory:dispose()
  end)

  it("保存的 GM 只读视图随展开切页回显和收起实时更新", function()
    local factory, panel = make_panel()
    panel:Init()
    panel:Update()
    local view = panel:view()
    assert.is_false(view.open)
    assert.are.equal("attr", view.tab)
    assert.are.equal("就绪：等待指令", view.status)
    panel:set_mode(false, true)
    assert.is_true(view.open)
    assert.is_true(node(factory, "gm_tab_body"):simulate_click())
    assert.are.equal("body", view.tab)
    panel:set_status("已发送")
    assert.are.equal("已发送", view.status)
    assert.is_true(node(factory, "gm_collapse"):simulate_click())
    assert.is_false(view.open)
    pcall(function() view.open = true end)
    pcall(function() view.unexpected = true end)
    assert.is_false(view.open)
    assert.is_nil(view.unexpected)
    local snapshot = {}
    for key, value in pairs(view) do snapshot[key] = value end
    assert.are.same({ open = false, tab = "body", status = "已发送" }, snapshot)
    assert.is_true(rawequal(view, panel:view()))
    panel:dispose()
    factory:dispose()
  end)

  it("七档画幅下抽屉与 HUD/摇杆/技能卡/榜单热区零越界零重叠，子控件使用局部坐标", function()
    local factory, panel = make_panel()
    panel:Init()
    local created = factory.create_count
    local drawer = node(factory, "gm_drawer")
    local toggle = node(factory, "gm_toggle")
    local hotzones = {
      "hud_card",
      "hud_status",
      "leaderboard_toggle",
      "hud_skill",
      "joystick",
      "skill_button",
    }

    local reusable_frame = UiKit.Layout.new_frame()
    for _, viewport in ipairs(VIEWPORTS) do
      local sw, sh = viewport[1], viewport[2]
      local label = tostring(sw) .. "x" .. tostring(sh)
      assert.is_true(panel:Relayout(sw, sh), label .. " 重排失败")
      assert.are.equal(created, factory.create_count, label .. " Relayout 新建了节点")

      assert.is_true(UiKit.Layout.compute_into(sw, sh, reusable_frame), label .. " 布局计算失败")
      local frame = reusable_frame
      local drawer_rect = drawer:world_rect()
      local toggle_rect = toggle:world_rect()
      assert_rect_equal(drawer_rect, frame.gm_drawer, label .. " drawer")
      assert_rect_equal(toggle_rect, frame.gm_toggle, label .. " toggle")
      assert.are.equal(frame.hud_card.y, toggle_rect.y, label .. " 入口应与 HUD 卡片同顶对齐")
      assert.is_true(toggle_rect.x >= frame.hud_card.x + frame.hud_card.w, label .. " 入口应位于 HUD 卡片右侧")

      for _, rect in ipairs({ drawer_rect, toggle_rect }) do
        assert.is_true(rect.x >= 0 and rect.y >= 0, label .. " 热区左上越界")
        assert.is_true(rect.x + rect.w <= sw and rect.y + rect.h <= sh, label .. " 热区右下越界")
        assert.is_true(rect.w > 0 and rect.h > 0, label .. " 热区非正尺寸")
      end

      for _, key in ipairs(hotzones) do
        local zone = frame[key]
        local zone_rect = { x = zone.x, y = zone.y, w = zone.w, h = zone.h }
        assert.is_false(rect_overlap(drawer_rect, zone_rect), label .. " 抽屉与热区重叠: " .. key)
        assert.is_false(rect_overlap(toggle_rect, zone_rect), label .. " 入口与热区重叠: " .. key)
      end

      for _, item in ipairs(factory.order) do
        local world = item:world_rect()
        local engine = item:engine_rect(sh)
        assert.are.equal(world.x, engine.x, label .. " 引擎 x 换算错误: " .. item.name)
        assert.are.equal(sh - world.y - world.h, engine.y, label .. " 引擎 y 换算错误: " .. item.name)
      end

      if not drawer:is_effectively_visible() then
        assert.is_true(toggle:simulate_click(), label .. " 入口不可点击")
      end
      assert.is_true(drawer:is_effectively_visible(), label .. " 抽屉未展开")

      for _, tab in ipairs(TAB_SPECS) do
        assert.is_true(node(factory, "gm_tab_" .. tab.id):simulate_click(), label .. " Tab 不可点击: " .. tab.id)
        local leaves = {}
        for _, item in ipairs(factory.order) do
          if item:is_effectively_visible() then
            local world = item:world_rect()
            assert.is_true(world.w > 0 and world.h > 0, label .. " 零尺寸: " .. item.name)
            assert.is_true(
              world.x >= drawer_rect.x - 0.01
                and world.y >= drawer_rect.y - 0.01
                and world.x + world.w <= drawer_rect.x + drawer_rect.w + 0.01
                and world.y + world.h <= drawer_rect.y + drawer_rect.h + 0.01,
              label .. " 抽屉内控件越界: " .. item.name
            )
            local parent = item.parent
            if parent ~= nil then
              assert.is_true(
                item.Position.x >= 0 and item.Position.y >= 0,
                label .. " 子节点局部坐标未归零: " .. item.name
              )
              assert.is_true(
                item.Position.x + item.Size.width <= parent.Size.width + 0.01
                  and item.Position.y + item.Size.height <= parent.Size.height + 0.01,
                label .. " 子节点超出父容器: " .. item.name .. " @ " .. tab.id
              )
            end
            if item.kind == "EUITextLabel" then
              leaves[#leaves + 1] = item
              assert.is_true(item.FontSize >= 12, label .. " 字号过小: " .. item.name)
            end
          end
        end
        assert.is_true(#leaves > 0, label .. " 当前 Tab 无可见控件: " .. tab.id)
        for i = 1, #leaves do
          local left = leaves[i]:world_rect()
          for j = i + 1, #leaves do
            local right = leaves[j]:world_rect()
            assert.is_false(
              rect_overlap(left, right),
              label .. " 控件重叠: " .. leaves[i].name .. " / " .. leaves[j].name
            )
          end
        end
      end
    end

    local before_invalid = drawer:world_rect()
    assert.is_false(panel:Relayout(0, 0))
    assert.is_false(panel:Relayout(-100, 500))
    assert.is_false(panel:Relayout(1280, 0))
    assert_rect_equal(drawer:world_rect(), before_invalid, "非法重排不应改写几何")
    assert.are.equal(created, factory.create_count)
  end)

  it("按钮触控属性正确、标签与图片不拦截触摸，dispose 零残留", function()
    local factory, panel = make_panel()
    panel:Init()
    panel:Update()
    panel:Relayout(1920, 1080)

    local buttons = {}
    for _, item in ipairs(factory.order) do
      if item.is_button == true then
        buttons[#buttons + 1] = item
        local page_action = item.parent ~= nil and item.parent.name:match("^gm_page_") ~= nil
        assert.are.equal(not page_action, item.TouchEnabled, item.name)
        assert.is_true(item.SwallowTouchEnabled, "按钮应吞掉触摸: " .. item.name)
        assert.are.equal(page_action, item.Disabled, item.name)
      elseif item.kind == "EUITextLabel" then
        assert.is_false(item.TouchEnabled, "标签不应拦截触摸: " .. item.name)
        assert.is_false(item.SwallowTouchEnabled)
      elseif item.kind == "EUIImage" and item.is_button ~= true then
        assert.is_false(item.TouchEnabled, "背景图不应拦截触摸: " .. item.name)
      end
    end
    local expected_buttons = 2
      + #TAB_SPECS
      + #ATTRIBUTE_SPECS * 2
      + 1
      + 3
      + #SKILL_IDS
      + 1
      + 2
      + #QUICK_SPECS
    assert.are.equal(expected_buttons, #buttons)

    local skill_button = node(factory, "gm_skill_InkBomb")
    assert.is_false(skill_button:simulate_click(), "隐藏 Tab 按钮不应可点击")
    assert.is_true(node(factory, "gm_toggle"):simulate_click())
    assert.is_true(node(factory, "gm_attr_speed_plus").TouchEnabled)
    assert.is_false(skill_button.TouchEnabled)
    assert.is_true(node(factory, "gm_tab_skill"):simulate_click())
    assert.is_false(node(factory, "gm_attr_speed_plus").TouchEnabled)
    assert.is_true(skill_button:simulate_click())

    local collected = {}
    for i, item in ipairs(factory.order) do
      collected[i] = item
    end
    assert.is_true(factory:dispose())
    assert.is_true(factory:dispose())
    assert.are.equal(0, #factory.order)
    assert.are.equal(0, #factory.text_nodes)
    assert.is_nil(next(factory.nodes))
    for _, item in ipairs(collected) do
      assert.is_true(item.disposed, "节点未释放: " .. item.name)
      assert.is_false(item.Visible, "节点仍可见: " .. item.name)
      assert.is_false(item:is_effectively_visible(), "节点仍有效可见: " .. item.name)
    end
  end)
end)

