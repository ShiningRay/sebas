require "../../../src/admin/tui/console_state"
require "../../../src/admin/tui/render"
require "../../../src/admin/tui/keys"

# M6.5-WP5 #268：TUI 状态模型、渲染与键位解码的单元测试（无终端、无 IPC）。
private def tui_entry(key : String, active : String = "2026-12-04T00:00:00Z",
                      status : String = "active") : ::Sebas::Admin::TUI::SessionEntry
  ::Sebas::Admin::TUI::SessionEntry.new(key, ::Sebas::Admin::TUI::ConsoleState.label_for(key),
    "user", status, active)
end

private def tui_transcript(cursor : Int64, role : String, content : String) : ::Sebas::Admin::TUI::TranscriptEntry
  ::Sebas::Admin::TUI::TranscriptEntry.new(cursor, role, content)
end

private def tui_payload(cursor : Int64, role : String = "agent",
                        content : String = "x") : Hash(String, JSON::Any)
  {
    "cursor"  => JSON::Any.new(cursor),
    "role"    => JSON::Any.new(role),
    "content" => JSON::Any.new(content),
  } of String => JSON::Any
end

describe "TUI 状态模型（M6.5-WP5 #268）" do
  it "会话列表按 last_active_at 倒序、默认选中最新、刷新时保持选中" do
    state = Sebas::Admin::TUI::ConsoleState.new
    state.sessions = [
      tui_entry("agent:main:local:tui:operator", "2026-12-04T01:00:00Z"),
      tui_entry("agent:main:acc1:email:p1", "2026-12-04T03:00:00Z"),
    ]
    state.sessions.map(&.session_key).should eq([
      "agent:main:acc1:email:p1",
      "agent:main:local:tui:operator",
    ])
    state.selected_key.should eq("agent:main:acc1:email:p1")

    state.select("agent:main:local:tui:operator").should be_true
    state.sessions = [
      tui_entry("agent:main:local:tui:operator", "2026-12-04T00:30:00Z"),
      tui_entry("agent:main:acc1:email:p1", "2026-12-04T03:00:00Z"),
      tui_entry("agent:main:local:tui:b", "2026-12-04T04:00:00Z"),
    ]
    state.selected_key.should eq("agent:main:local:tui:operator")
  end

  it "选中项越界收敛，move_selection 不越界" do
    state = Sebas::Admin::TUI::ConsoleState.new
    state.sessions = [
      tui_entry("agent:main:local:tui:a", "2026-12-04T01:00:00Z"),
      tui_entry("agent:main:local:tui:b", "2026-12-04T02:00:00Z"),
    ]
    state.selected_key.should eq("agent:main:local:tui:b")
    state.select_index(5).should be_false
    state.select_index(1).should be_true
    state.selected_key.should eq("agent:main:local:tui:a")
    state.move_selection(10)
    state.selected_key.should eq("agent:main:local:tui:a")
    state.move_selection(-10)
    state.selected_key.should eq("agent:main:local:tui:b")
  end

  it "只有 agent:<x>:local:tui:<peer> 可写，其它渠道会话只读且无 peer" do
    state = Sebas::Admin::TUI::ConsoleState.new
    state.sessions = [tui_entry("agent:main:acc1:email:p1")]
    state.readonly?.should be_true
    state.selected_peer.should be_nil
    state.input_editable?.should be_false

    state.sessions = [tui_entry("agent:main:local:tui:operator")]
    state.readonly?.should be_false
    state.selected_peer.should eq("operator")
  end

  it "transcript.appended：游标递增即追加、跳号报 Gap（全局自增，跨会话 id 不连续是常态）、重复与非当前会话忽略" do
    state = Sebas::Admin::TUI::ConsoleState.new
    state.sessions = [tui_entry("agent:main:local:tui:a"), tui_entry("agent:main:local:tui:b")]
    state.select("agent:main:local:tui:a")
    state.load_history([tui_transcript(1, "user", "hi")])

    state.apply_appended("agent:main:local:tui:b", tui_payload(2)).ignored?.should be_true
    state.apply_appended("agent:main:local:tui:a", tui_payload(2, "agent", "yo")).applied?.should be_true
    state.cursor.should eq(2_i64)
    state.apply_appended("agent:main:local:tui:a", tui_payload(2)).ignored?.should be_true
    # 5 与 2 之间夹着别的会话的记录：仍然追加，同时报告 Gap 让调用方对账兜底
    state.apply_appended("agent:main:local:tui:a", tui_payload(5)).gap?.should be_true
    state.cursor.should eq(5_i64)
    state.entries.map(&.cursor).should eq([1_i64, 2_i64, 5_i64])
  end

  it "对账按游标去重并推进游标（补齐断档、不重复渲染）" do
    state = Sebas::Admin::TUI::ConsoleState.new
    state.sessions = [tui_entry("agent:main:local:tui:a")]
    state.load_history([tui_transcript(1, "user", "hi")])
    added = state.apply_reconcile([
      tui_transcript(1, "user", "hi"),
      tui_transcript(2, "agent", "yo"),
      tui_transcript(3, "tool", "session.read"),
    ])
    added.should eq(2)
    state.entries.map(&.cursor).should eq([1_i64, 2_i64, 3_i64])
    state.cursor.should eq(3_i64)
    state.apply_reconcile([tui_transcript(3, "tool", "session.read")]).should eq(0)
  end

  it "输入行编辑：插入/退格/删除/移动/Home/End/清空/提交" do
    state = Sebas::Admin::TUI::ConsoleState.new
    state.sessions = [tui_entry("agent:main:local:tui:a")]
    state.insert_text("helo")
    state.move_caret(-1)
    state.insert_text("l")
    state.input.should eq("hello")
    state.caret.should eq(4)
    state.backspace
    state.input.should eq("helo")
    state.caret.should eq(3)
    state.caret_home
    state.delete_forward
    state.input.should eq("elo")
    state.caret_end
    state.insert_text("!")
    state.input.should eq("elo!")
    state.submit.should eq("elo!")
    state.input.should eq("")
    state.insert_text("draft")
    state.clear_input
    state.input.should eq("")
  end

  it "只读会话不接受输入，也不产生提交内容" do
    state = Sebas::Admin::TUI::ConsoleState.new
    state.sessions = [tui_entry("agent:main:acc1:email:p1")]
    state.insert_text("blocked")
    state.input.should eq("")
    state.submit.should be_nil
  end

  it "会话键标签把 tui 渠道显示为 local" do
    Sebas::Admin::TUI::ConsoleState.label_for("agent:main:local:tui:operator").should eq("main/local/operator")
    Sebas::Admin::TUI::ConsoleState.label_for("agent:main:acc1:email:p1").should eq("main/email/p1")
    Sebas::Admin::TUI::ConsoleState.label_for("broken").should eq("broken")
  end
end

describe "TUI 渲染（M6.5-WP5 #268）" do
  it "行数等于终端高度、每行按显示宽度补齐，含会话列表/对话流/输入框" do
    state = Sebas::Admin::TUI::ConsoleState.new
    state.sessions = [
      tui_entry("agent:main:local:tui:operator", "2026-12-04T02:00:00Z"),
      tui_entry("agent:main:acc1:email:p1", "2026-12-04T01:00:00Z"),
    ]
    state.load_history([
      tui_transcript(1, "user", "帮我看下昨天 cron 跑的结果"),
      tui_transcript(2, "agent", "昨天的 cron 全部成功"),
    ])
    lines = Sebas::Admin::TUI::Render.lines(state, 80, 12)
    lines.size.should eq(12)
    lines.each { |line| Sebas::Admin::TUI::Render.display_width(line).should eq(80) }
    text = lines.join("\n")
    text.should contain "Sessions"
    text.should contain "main/local/operator"
    text.should contain "main/email/p1"
    text.should contain "[user] 帮我看下昨天 cron 跑的结果"
    text.should contain "[agent] 昨天的 cron 全部成功"
    text.should contain "> "
    lines[0].should contain "Sebas TUI"
  end

  it "选中非 TUI 会话时显示只读提示，输入行不再给出发送提示" do
    state = Sebas::Admin::TUI::ConsoleState.new
    state.sessions = [tui_entry("agent:main:acc1:email:p1")]
    text = Sebas::Admin::TUI::Render.lines(state, 80, 12).join("\n")
    text.should contain "只读：不能从 TUI 向其他渠道会话发言"
    text.should_not contain "Enter 发送"
  end

  it "Tab 隐藏左栏后主区占满整行，Tab 可切回" do
    state = Sebas::Admin::TUI::ConsoleState.new
    state.sessions = [tui_entry("agent:main:local:tui:a")]
    state.toggle_list
    text = Sebas::Admin::TUI::Render.lines(state, 60, 10).join("\n")
    text.should contain "Tab 显示列表"
    text.should_not contain "Sessions"
    state.toggle_list
    Sebas::Admin::TUI::Render.lines(state, 60, 10).join("\n").should contain "Sessions"
  end

  it "视口向上滚动保留旧内容，靠底时展示最新行" do
    state = Sebas::Admin::TUI::ConsoleState.new
    state.sessions = [tui_entry("agent:main:local:tui:a")]
    history = (1_i64..30_i64).map { |index| tui_transcript(index, "agent", "line-#{index}") }
    state.load_history(history)
    bottom = Sebas::Admin::TUI::Render.lines(state, 60, 14).join("\n")
    bottom.should contain "line-30"
    state.scroll_by(20)
    scrolled = Sebas::Admin::TUI::Render.lines(state, 60, 14).join("\n")
    scrolled.should_not contain "line-30"
    scrolled.should contain "line-1"
  end

  it "CJK 折行按 2 列计算宽度，截断加省略号" do
    Sebas::Admin::TUI::Render.display_width("中文ab").should eq(6)
    Sebas::Admin::TUI::Render.wrap("中文中文中文", 4).size.should eq(3)
    truncated = Sebas::Admin::TUI::Render.truncate("中文中文中文", 6)
    Sebas::Admin::TUI::Render.display_width(truncated).should be <= 6
    truncated.ends_with?("…").should be_true
  end
end

describe "TUI 键位解码（M6.5-WP5 #268）" do
  it "方向键/翻页/Home/End/Delete 由 ANSI 序列解码" do
    decoder = Sebas::Admin::TUI::Keys::Decoder.new
    events = decoder.feed("\e[A\e[B\e[5~\e[6~\e[H\e[F\e[3~")
    events.map(&.kind).should eq([
      Sebas::Admin::TUI::Keys::Kind::Up,
      Sebas::Admin::TUI::Keys::Kind::Down,
      Sebas::Admin::TUI::Keys::Kind::PageUp,
      Sebas::Admin::TUI::Keys::Kind::PageDown,
      Sebas::Admin::TUI::Keys::Kind::Home,
      Sebas::Admin::TUI::Keys::Kind::End,
      Sebas::Admin::TUI::Keys::Kind::Delete,
    ])
  end

  it "控制键与回车退格成组解码，可打印字符按 UTF-8 还原" do
    decoder = Sebas::Admin::TUI::Keys::Decoder.new
    events = decoder.feed("你好\r\t\x7F\x03\x05")
    events.map(&.kind).should eq([
      Sebas::Admin::TUI::Keys::Kind::Char,
      Sebas::Admin::TUI::Keys::Kind::Char,
      Sebas::Admin::TUI::Keys::Kind::Enter,
      Sebas::Admin::TUI::Keys::Kind::Tab,
      Sebas::Admin::TUI::Keys::Kind::Backspace,
      Sebas::Admin::TUI::Keys::Kind::CtrlC,
      Sebas::Admin::TUI::Keys::Kind::CtrlE,
    ])
    events[0].char.should eq('你')
    events[1].char.should eq('好')
  end

  it "半个转义序列与半个 UTF-8 字符跨 read 边界时等待后续字节" do
    decoder = Sebas::Admin::TUI::Keys::Decoder.new
    decoder.feed("\e[").should be_empty
    decoder.feed("A").map(&.kind).should eq([Sebas::Admin::TUI::Keys::Kind::Up])
    decoder = Sebas::Admin::TUI::Keys::Decoder.new
    decoder.feed("\e").map(&.kind).should eq([Sebas::Admin::TUI::Keys::Kind::Escape])
    decoder = Sebas::Admin::TUI::Keys::Decoder.new
    first = "你".to_slice
    decoder.feed(first[0, 1]).should be_empty
    decoder.feed(first[1, first.size - 1]).map(&.char).should eq(['你'])
  end
end

# M6.5-WP6 #269：审批卡片（模态、pending 对账、推迟）
private def tui_card(id : String, tool : String = "memory.save",
                     deadline : String = "2026-12-04T00:10:00Z") : ::Sebas::Admin::TUI::ApprovalCard
  ::Sebas::Admin::TUI::ApprovalCard.new(id, tool, %({"key": "k"}), "run-1", deadline)
end

private def tui_tui_state : ::Sebas::Admin::TUI::ConsoleState
  state = ::Sebas::Admin::TUI::ConsoleState.new
  state.sessions = [tui_entry("agent:main:local:tui:operator")]
  state
end

describe "TUI 审批卡片（M6.5-WP6 #269）" do
  it "pending 快照替换卡片集，已决卡片移除，排序按 deadline" do
    state = tui_tui_state
    state.approvals = [tui_card("b", "memory.save", "2026-12-04T00:20:00Z"), tui_card("a")]
    state.approvals.map(&.id).should eq(["a", "b"])
    first = state.pending_approval.should_not be_nil
    first.id.should eq("a")
    state.approval_decided("a")
    state.approvals.map(&.id).should eq(["b"])
    second = state.pending_approval.should_not be_nil
    second.id.should eq("b")
  end

  it "approval.requested 事件补卡（同 id 幂等），approval.decided 移除" do
    state = tui_tui_state
    payload = {
      "id"       => JSON::Any.new("req-1"),
      "tool"     => JSON::Any.new("file_write"),
      "args"     => JSON::Any.new("path=a.txt"),
      "run_id"   => JSON::Any.new("run-9"),
      "deadline" => JSON::Any.new("2026-12-04T00:05:00Z"),
    } of String => JSON::Any
    2.times { state.approval_requested(payload) }
    state.approvals.size.should eq(1)
    card = state.pending_approval.should_not be_nil
    card.tool.should eq("file_write")
    card.args.should eq("path=a.txt")
    state.approval_decided("req-1")
    state.approvals.should be_empty
    state.modal?.should be_false
  end

  it "模态期间输入框禁用，Esc 推迟后卡片暂不回归，离开 pending 后恢复" do
    state = tui_tui_state
    state.selected.should_not be_nil
    state.input_editable?.should be_true
    state.approvals = [tui_card("a"), tui_card("b", "memory.save", "2026-12-04T00:30:00Z")]
    state.modal?.should be_true
    state.input_editable?.should be_false
    state.insert_text("x")
    state.input.should eq("")

    state.dismiss_approval
    state.approvals.map(&.id).should eq(["b"])
    state.status = "稍后"
    # 周期刷新仍带着 a：推迟期间不弹回
    state.approvals = [tui_card("a"), tui_card("b", "memory.save", "2026-12-04T00:30:00Z")]
    state.approvals.map(&.id).should eq(["b"])
    # a 离开 pending 一次后解除推迟
    state.approvals = [tui_card("b", "memory.save", "2026-12-04T00:30:00Z")]
    state.approvals = [tui_card("a"), tui_card("b", "memory.save", "2026-12-04T00:30:00Z")]
    state.approvals.map(&.id).should eq(["a", "b"])
  end

  it "模态卡片渲染在帧内，含工具、时限与决策提示" do
    state = tui_tui_state
    state.approvals = [tui_card("a")]
    rows = ::Sebas::Admin::TUI::Render.lines(state, 80, 24)
    rows.size.should eq(24)
    rows.each { |row| ::Sebas::Admin::TUI::Render.display_width(row).should eq(80) }
    text = rows.join('\n'.to_s)
    text.should contain("审批请求 1/1")
    text.should contain("工具：memory.save")
    text.should contain("y 批准 · n 拒绝 · Esc 稍后 · ↑↓ 切换")
  end
end
