local Protocol = require("common.arena_messages.api").Protocol
local UiKit = require("client.arena_panels.api")
local Spoke = require("common.packages.spoke.api")
local FakeUiFactory = require("tests.support.fake_ui_factory")
local H = require("tests.support.arena_test_helpers")

local MAX_ROWS, BOARDS = 10, Protocol.LEADERBOARD_BOARDS
local TEXT_KINDS = { EUITextLabel = true, EUIButton = true }

local function lb_msg(seq, board, ver, entries)
  return Protocol.new_message(Protocol.MESSAGE_TYPES.LEADERBOARD, seq, {
    board = board, data_version = ver, entries = entries,
  })
end

local function apply_ok(p, seq, board, ver, entries)
  assert.is_true(p:apply_message(lb_msg(seq, board, ver, entries)))
end

local function new_lb()
  local f = FakeUiFactory.new()
  local p, n = UiKit.LeaderboardPanel.new(f):Init(), f.nodes
  return f, p, function(k) return n["leaderboard_" .. k] end
end

local function count_tree(nd)
  local s = 1
  for _, ch in ipairs(nd.children) do s = s + count_tree(ch) end
  return s
end

local function overlaps(a, b)
  return a.x < b.x + b.w and b.x < a.x + a.w and a.y < b.y + b.h and b.y < a.y + a.h
end

local function assert_in(a, b, label)
  assert.is_true(a.w > 0 and a.h > 0 and a.x >= b.x - 1 and a.y >= b.y - 1
    and a.x + a.w <= b.x + b.w + 1 and a.y + a.h <= b.y + b.h + 1, label)
end

local function assert_vis_geom(f, sw, sh)
  local vp = { x = 0, y = 0, w = sw, h = sh }
  for _, nd in ipairs(f.order) do
    if nd:is_effectively_visible() then
      local r = nd:world_rect()
      assert_in(r, vp, nd.name)
      if TEXT_KINDS[nd.kind] then assert.is_true(nd.FontSize >= 12 and r.h >= nd.FontSize, nd.name) end
    end
  end
end

local function gsnap(f)
  local out = {}
  for i, nd in ipairs(f.order) do
    local r = nd:world_rect()
    out[i] = { nd.name, r.x, r.y, r.w, r.h, nd.FontSize, nd:is_effectively_visible() }
  end
  return out
end

local function assert_row(g, b, row, rk, pl, val)
  local p = b .. "_row_" .. row
  assert.is_true(g(p .. "_rank").Text == rk and g(p .. "_player").Text == pl and g(p .. "_value").Text == val, p)
end

describe("client.arena_panels LeaderboardPanel 榜单面板", function()
  it("Init 建齐两榜与平台区且幂等，Update/apply_message 原样投影、过滤 NPC 并支持 R4 昵称", function()
    local f, p, g = new_lb()
    local init_cnt, bg = f.create_count, g("modal_bg")
    assert.is_true(g("modal_mask") ~= nil and bg ~= nil and g("modal_mask").parent == nil
      and bg.parent == nil and #f.order == 1 + count_tree(bg) and #bg.children == 11)
    for _, nd in ipairs(f.order) do assert.is_false(nd.Visible, nd.name) end
    for _, bid in ipairs({ "kills", "revives" }) do
      local card = assert(g(bid .. "_card"))
      assert.is_true(card.parent == bg and #card.children == 5 + MAX_ROWS * 3 and g(bid .. "_row_11_rank") == nil)
      for _, sfx in ipairs({ "_title", "_rank_caption", "_player_caption", "_value_caption", "_empty" }) do
        assert.are.equal(card, g(bid .. sfx).parent, bid .. sfx)
      end
      for row = 1, MAX_ROWS do
        for _, col in ipairs({ "_rank", "_player", "_value" }) do
          assert.are.equal(card, g(bid .. "_row_" .. row .. col).parent)
        end
      end
    end
    for _, pid in ipairs({ { "contribution", "贡献榜" }, { "coins", "投币榜" } }) do
      local k, card = "platform_" .. pid[1], assert(g("platform_" .. pid[1] .. "_card"))
      assert.is_true(card.parent == bg and #card.children == 2 and g(k .. "_title").parent == card
        and g(k .. "_source").parent == card and g(k .. "_title").Text == pid[2])
    end
    p:Init()
    assert.is_true(f.create_count == init_cnt and #f.order == init_cnt)
    assert.has_error(function() UiKit.LeaderboardPanel.new(nil) end)

    p:Update(nil)
    assert.is_true(g("kills_title").Visible and g("kills_empty").Visible
      and not g("platform_contribution_title").Visible and not g("platform_coins_title").Visible
      and g("kills_title").Text == "人屠榜" and g("revives_title").Text == "复活榜"
      and g("kills_empty").Text == "暂无上榜数据"
      and g("platform_contribution_source").Text:find("平台默认", 1, true) ~= nil
      and g("platform_coins_source").Text:find("不自建", 1, true) ~= nil)
    local plat, pb = p:view().platform_boards, Protocol.PLATFORM_LEADERBOARD_BOARDS
    assert.are.equal(2, #plat)
    for i, sp in ipairs({ { pb.CONTRIBUTION.id, "贡献榜" }, { pb.COINS.id, "投币榜" } }) do
      H.assert_fields(plat[i], { id = sp[1], source = "platform_default", self_hosted = false, title = sp[2] })
    end

    p:Update(lb_msg(20, BOARDS.KILLS, 3, {
      { rank = 2, account_id = "acc-2", value = 9 }, { rank = 5, account_id = "acc-1", value = 4 },
    }))
    local kv = p:view().boards_by_id.kills
    assert.is_true(kv.has_data and kv.data_version == 3 and #kv.entries == 2 and g("kills_rank_caption").Text == "排名"
      and g("kills_player_caption").Text == "玩家" and g("kills_value_caption").Text == "击杀"
      and not g("kills_empty").Visible and g("kills_row_1_rank").Visible and not g("kills_row_3_rank").Visible)
    H.assert_fields(kv.entries[1], { rank = 2, account_id = "acc-2", value = 9 })
    H.assert_fields(kv.entries[2], { rank = 5, account_id = "acc-1", value = 4 })
    assert_row(g, "kills", 1, "2", "acc-2", "9")
    assert_row(g, "kills", 2, "5", "acc-1", "4")

    apply_ok(p, 21, BOARDS.REVIVES, 2, { { rank = 1, account_id = "acc-9", value = 12 } })
    assert.is_true(g("tab_revives"):simulate_click())
    assert.is_true(not g("kills_card").Visible and g("revives_card").Visible
      and #p:view().boards_by_id.kills.entries == 2 and g("revives_value_caption").Text == "复活"
      and g("kills_row_1_player").Text == "acc-2")
    assert_row(g, "revives", 1, "1", "acc-9", "12")

    assert.is_true(g("tab_kills"):simulate_click())
    apply_ok(p, 22, BOARDS.KILLS, 4, {
      { rank = 1, account_id = "acc-real", value = 8 },
      { rank = 2, account_id = "npc-1", value = 99, kind = Protocol.ENTITY_KINDS.NPC },
      { rank = 3, account_id = "acc-real-2", value = 2 },
    })
    local rv = p:view().boards_by_id.kills
    assert.is_true(#rv.entries == 2 and rv.entries[1].rank == 1 and rv.entries[1].account_id == "acc-real"
      and rv.entries[2].rank == 3 and rv.entries[2].account_id == "acc-real-2" and not g("kills_row_3_rank").Visible)
    assert_row(g, "kills", 1, "1", "acc-real", "8")
    assert_row(g, "kills", 2, "3", "acc-real-2", "2")
    assert.is_false(p:apply_message(lb_msg(23, BOARDS.KILLS, 3, { { rank = 1, account_id = "stale", value = 1 } })))
    assert.is_false(p:apply_message(lb_msg(24, "contribution", 1, {})))
    assert.is_true(g("kills_row_1_player").Text == "acc-real" and f.create_count == init_cnt)

    local _, p2, g2 = new_lb()
    local first = lb_msg(1, BOARDS.KILLS, 1, {
      { rank = 1, account_id = "_b64_abc", value = 12, display_name = "一只小飘飘," },
      { rank = 2, account_id = "_b64_def", value = 5 },
    })
    assert.is_true(p2:apply_message(first))
    assert.is_not_nil(p2:Update(assert(Protocol.decode(assert(Protocol.encode(first))))))
    local e1 = p2:view().boards_by_id.kills.entries[1]
    assert.is_true(g2("kills_row_1_player").Text == "一只小飘飘," and g2("kills_row_2_player").Text == "_b64_def"
      and e1.display_text == "一只小飘飘," and e1.account_id == "_b64_abc")
    apply_ok(p2, 2, BOARDS.KILLS, 2, { { rank = 1, account_id = "_b64_abc", value = 13 } })
    assert.is_true(g2("kills_row_1_player").Text == "_b64_abc"
      and not g2("kills_row_2_rank").Visible and g2("kills_row_2_player").Text == "")
    p2:set_visible(false)
    apply_ok(p2, 3, "kills", 2, { { rank = 1, account_id = "_b64_abc", value = 14 } })
    assert.is_false(g2("kills_row_1_rank").Visible)
    p2:set_visible(true)
    assert.are.equal("14", g2("kills_row_1_value").Text)
    for _, v in ipairs({ "", string.rep("a", 65), 123, false }) do
      local ok, err = p2:apply_message({
        type = Protocol.MESSAGE_TYPES.LEADERBOARD, channel = Protocol.CHANNELS.LEADERBOARD,
        board = BOARDS.KILLS, data_version = 3,
        entries = { { rank = 1, account_id = "acc-x", value = 1, display_name = v } },
      })
      assert.is_true(ok == false and err ~= nil)
    end
    assert.are.equal("_b64_abc", g2("kills_row_1_player").Text)
  end)

  it("外部 Manual 树在冲刷前零写，同版回放立即拷贝且等值不穿透", function()
    local f, p, g = new_lb()
    local tree = Spoke.SpokeTree.spawn_manual(Spoke.LambdaEpoch.new(function(b) p:attach_spoke(b) end))
    local row = g("kills_row_1_value")
    local writes, msg = row.set_text_calls, lb_msg(1, "kills", 1, { { rank = 1, account_id = "acc-1", value = 5 } })
    p:Relayout(1920, 1080)
    assert.is_true(p:apply_message(msg))
    msg.entries[1].value = 8
    assert.are.equal(writes, row.set_text_calls)
    tree:flush()
    assert.is_true(row.Text == "5" and row.Visible)
    assert.is_true(p:apply_message(msg))
    assert.are.equal("5", row.Text)
    tree:flush()
    assert.are.equal("8", row.Text)
    writes = row.set_text_calls
    assert.is_true(p:apply_message(msg))
    tree:flush()
    assert.is_true(row.set_text_calls == writes and tree.fault == nil)
    p:dispose()
    tree:dispose()
    f:dispose()
  end)

  it("Relayout 在横屏与竖屏下原地重排两块榜单和平台展示区，零新建零查找", function()
    assert.has_error(function() UiKit.LeaderboardPanel.new(FakeUiFactory.new()):Relayout(1920, 1080) end)
    local f, p, g = new_lb()
    p:Update(nil)
    for idx, b in ipairs({ { BOARDS.KILLS, "kills" }, { BOARDS.REVIVES, "revives" } }) do
      local entries = {}
      for i = 1, MAX_ROWS do entries[i] = { rank = i, account_id = b[2] .. "-" .. i, value = 100 - i } end
      apply_ok(p, 29 + idx, b[1], 1, entries)
    end
    local init_cnt, fonts = f.create_count, {}

    local function wr(k) return g(k):world_rect() end

    for _, res in ipairs({
      { 1920, 1080, false }, { 1280, 720, false }, { 2560, 1440, false },
      { 720, 1280, true }, { 1024, 600, false }, { 844, 390, false },
    }) do
      local sw, sh, portrait = res[1], res[2], res[3]
      assert.is_true(p:Relayout(sw, sh))
      assert_vis_geom(f, sw, sh)
      local bg_r, st = wr("modal_bg"), assert(g("modal_bg").StretchArea)
      local safe = {
        x = bg_r.x + st.left, y = bg_r.y + st.top, w = bg_r.w - st.left - st.right, h = bg_r.h - st.top - st.bottom,
      }
      local kr, rr, ktr, rtr = wr("kills_card"), wr("revives_card"), wr("kills_title"), wr("revives_title")
      assert.is_true(g("title"):is_effectively_visible())
      assert.is_true(g("tab_kills"):simulate_click())
      assert.is_false(g("platform_title"):is_effectively_visible())
      for _, k in ipairs({ "kills_card", "revives_card", "title", "subtitle", "platform_title" }) do
        assert_in(wr(k), safe, k)
      end
      assert.is_false(overlaps(kr, rr))
      if portrait then
        assert.is_true(kr.x == rr.x and kr.y + kr.h <= rr.y + 1 and ktr.x == rtr.x and ktr.y < rtr.y)
      else
        assert.is_true(kr.y == rr.y and kr.x + kr.w <= rr.x + 1 and ktr.y == rtr.y and ktr.x < rtr.x)
      end
      for _, bid in ipairs({ "kills", "revives" }) do
        assert.is_true(g("tab_" .. bid):simulate_click())
        local cr, vis_rows, prev_r = wr(bid .. "_card"), sh == 390 and 1 or MAX_ROWS, nil
        for _, sfx in ipairs({ "_title", "_rank_caption", "_player_caption", "_value_caption" }) do
          assert.is_true(g(bid .. sfx):is_effectively_visible(), bid .. sfx)
          assert_in(wr(bid .. sfx), cr, bid .. sfx)
        end
        for row = 1, MAX_ROWS do
          local rp, show = bid .. "_row_" .. row, row <= vis_rows
          for _, col in ipairs({ "_rank", "_player", "_value" }) do
            assert.are.equal(show, g(rp .. col):is_effectively_visible(), rp .. col)
            assert_in(wr(rp .. col), cr, rp .. col)
          end
          if show then
            local r1, r2, r3 = wr(rp .. "_rank"), wr(rp .. "_player"), wr(rp .. "_value")
            assert.is_true(r1.y == r2.y and r2.y == r3.y and r1.x + r1.w <= r2.x + 1 and r2.x + r2.w <= r3.x + 1)
            local rr_row = { x = r1.x, y = r1.y, w = r3.x + r3.w - r1.x, h = r1.h }
            if prev_r ~= nil then
              assert.is_true(prev_r.y + prev_r.h <= rr_row.y + 1 and not overlaps(prev_r, rr_row))
            end
            prev_r = rr_row
          end
        end
      end
      local pcards = {}
      for _, pid in ipairs({ { "contribution", "coins" }, { "coins", "contribution" } }) do
        assert.is_true(g("tab_" .. pid[1]):simulate_click())
        assert_vis_geom(f, sw, sh)
        local k = "platform_" .. pid[1]
        local cr, tr, sr = wr(k .. "_card"), wr(k .. "_title"), wr(k .. "_source")
        assert.is_true(g("platform_title"):is_effectively_visible() and g(k .. "_card"):is_effectively_visible()
          and not g("kills_card").Visible and not g("revives_card").Visible
          and p:view().selected_board == pid[1] and not g("platform_" .. pid[2] .. "_card").Visible)
        H.assert_fields(g("tab_" .. pid[1]).Color, { r = 255, g = 224, b = 130, a = 255 })
        for _, pair in ipairs({ { cr, safe }, { tr, cr }, { sr, cr } }) do assert_in(pair[1], pair[2], k) end
        assert.is_false(overlaps(tr, sr))
        pcards[#pcards + 1] = cr
      end
      assert.is_false(overlaps(pcards[1], pcards[2]))
      assert.are.equal(init_cnt, f.create_count)
      fonts[sw] = g("title").FontSize
    end
    assert.is_true(fonts[1280] < fonts[1920] and fonts[1920] < fonts[2560])

    assert.is_true(g("tab_kills"):simulate_click())
    assert.is_true(p:Relayout(1920, 1080))
    assert.is_true(g("kills_row_10_rank").Visible)
    local snap, lw, lh = gsnap(f), f.layout_width, f.layout_height
    for _, bad in ipairs({
      { 0, 1080 }, { 1920, 0 }, { -1, 1080 }, { 0 / 0, 1080 },
      { 1920, 0 / 0 }, { math.huge, 1080 }, { nil, 1080 }, { 1920, nil },
    }) do assert.is_false(p:Relayout(bad[1], bad[2])) end
    assert.are.same(snap, gsnap(f))
    assert.is_true(f.layout_width == lw and f.layout_height == lh and f.create_count == init_cnt)
  end)
end)
