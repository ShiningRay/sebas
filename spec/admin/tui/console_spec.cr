require "spec"
require "../../../src/admin/tui/console_state"
require "../../../src/admin/tui/render"
require "../../../src/admin/tui/backdrop/key"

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
    lines.each { |line| Sebas::Admin::TUI::Render.display_width(line).should be <= 80 }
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
    decoder = Sebas::Admin::TUI::Backdrop::KeyDecoder.new
    events = decoder.feed("\e[A\e[B\e[5~\e[6~\e[H\e[F\e[3~")
    events.map { |event| event.as(Sebas::Admin::TUI::Backdrop::KeyEvent).key }.should eq([
      Sebas::Admin::TUI::Backdrop::Key::Up,
      Sebas::Admin::TUI::Backdrop::Key::Down,
      Sebas::Admin::TUI::Backdrop::Key::PageUp,
      Sebas::Admin::TUI::Backdrop::Key::PageDown,
      Sebas::Admin::TUI::Backdrop::Key::Home,
      Sebas::Admin::TUI::Backdrop::Key::End,
      Sebas::Admin::TUI::Backdrop::Key::Delete,
    ])
  end

  it "控制键与回车退格成组解码，可打印字符按 UTF-8 还原" do
    decoder = Sebas::Admin::TUI::Backdrop::KeyDecoder.new
    events = decoder.feed("你好\r\t\x7F\x03\x05")
    events.map { |event| event.as(Sebas::Admin::TUI::Backdrop::KeyEvent).key }.should eq([
      Sebas::Admin::TUI::Backdrop::Key::Char,
      Sebas::Admin::TUI::Backdrop::Key::Char,
      Sebas::Admin::TUI::Backdrop::Key::Enter,
      Sebas::Admin::TUI::Backdrop::Key::Tab,
      Sebas::Admin::TUI::Backdrop::Key::Backspace,
      Sebas::Admin::TUI::Backdrop::Key::CtrlC,
      Sebas::Admin::TUI::Backdrop::Key::CtrlE,
    ])
    events[0].as(Sebas::Admin::TUI::Backdrop::KeyEvent).char.should eq('你')
    events[1].as(Sebas::Admin::TUI::Backdrop::KeyEvent).char.should eq('好')
  end

  it "半个转义序列与半个 UTF-8 字符跨 read 边界时等待后续字节" do
    decoder = Sebas::Admin::TUI::Backdrop::KeyDecoder.new
    decoder.feed("\e[").should be_empty
    decoder.feed("A").map { |event| event.as(Sebas::Admin::TUI::Backdrop::KeyEvent).key }.should eq([Sebas::Admin::TUI::Backdrop::Key::Up])
    decoder = Sebas::Admin::TUI::Backdrop::KeyDecoder.new
    decoder.feed("\e").map { |event| event.as(::Sebas::Admin::TUI::Backdrop::KeyEvent).key }.should eq([Sebas::Admin::TUI::Backdrop::Key::Escape])
    decoder = Sebas::Admin::TUI::Backdrop::KeyDecoder.new
    first = "你".to_slice
    decoder.feed(first[0, 1]).should be_empty
    decoder.feed(first[1, first.size - 1]).map { |event| event.as(Sebas::Admin::TUI::Backdrop::KeyEvent).char }.should eq(['你'])
  end
end

# M6.5-WP6 #269：审批卡片（模态、pending 对账、推迟）
private def tui_card(id : String, tool : String = "memory.save",
                     deadline : String = "2026-12-04T00:10:00Z",
                     approve_allowed : Bool = true) : ::Sebas::Admin::TUI::ApprovalCard
  ::Sebas::Admin::TUI::ApprovalCard.new(id, tool, %({"key": "k"}), "run-1", deadline,
    approve_allowed: approve_allowed)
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
    rows.each { |row| ::Sebas::Admin::TUI::Render.display_width(row).should be <= 80 }
    text = rows.join('\n'.to_s)
    text.should contain("审批请求 1/1")
    text.should contain("工具：memory.save")
    text.should contain("y 批准 · n 拒绝 · Esc 稍后 · ↑↓ 切换")
  end
end

# M6.7-WP4 #413：左栏三分区、归档/分身只读、Ctrl-A/Ctrl-P 与横幅
private def tui_section_entry(key : String, section : ::Sebas::Admin::TUI::SessionSection,
                              status : String = "active",
                              active : String = "2026-12-04T00:00:00Z") : ::Sebas::Admin::TUI::SessionEntry
  fork = ::Sebas::Admin::TUI::ConsoleState.fork_parts(key)
  ::Sebas::Admin::TUI::SessionEntry.new(key, ::Sebas::Admin::TUI::ConsoleState.label_for(key),
    section.fork? ? "fork_child" : "user", status, active, section, fork.try(&.[0]), fork.try(&.[1]))
end

private def tui_sections_state : ::Sebas::Admin::TUI::ConsoleState
  state = ::Sebas::Admin::TUI::ConsoleState.new
  state.sessions = [
    tui_section_entry("agent:main:local:tui:archive", ::Sebas::Admin::TUI::SessionSection::Archived, "archived"),
    tui_section_entry("agent:main:local:tui:operator", ::Sebas::Admin::TUI::SessionSection::Active),
    tui_section_entry("agent:main:internal:fork:fork:ab12cd34:1", ::Sebas::Admin::TUI::SessionSection::Fork),
  ]
  state
end

describe "TUI 三分区（M6.7-WP4 #413）" do
  it "按 Active → Fork → Archived 排序，分区内按最近活跃倒序" do
    state = ::Sebas::Admin::TUI::ConsoleState.new
    state.sessions = [
      tui_section_entry("agent:main:local:tui:old", ::Sebas::Admin::TUI::SessionSection::Active,
        active: "2026-12-04T01:00:00Z"),
      tui_section_entry("agent:main:internal:fork:fork:beef0001:2", ::Sebas::Admin::TUI::SessionSection::Fork),
      tui_section_entry("agent:main:local:tui:new", ::Sebas::Admin::TUI::SessionSection::Active,
        active: "2026-12-04T05:00:00Z"),
      tui_section_entry("agent:main:local:tui:gone", ::Sebas::Admin::TUI::SessionSection::Archived, "archived"),
    ]
    state.sessions.map(&.section).should eq([
      ::Sebas::Admin::TUI::SessionSection::Active,
      ::Sebas::Admin::TUI::SessionSection::Active,
      ::Sebas::Admin::TUI::SessionSection::Fork,
      ::Sebas::Admin::TUI::SessionSection::Archived,
    ])
    state.sessions.first.session_key.should eq("agent:main:local:tui:new")
    state.section_count(::Sebas::Admin::TUI::SessionSection::Active).should eq(2)
    state.section_count(::Sebas::Admin::TUI::SessionSection::Fork).should eq(1)
    state.section_count(::Sebas::Admin::TUI::SessionSection::Archived).should eq(1)
  end

  it "Archived 默认折叠：不计入可见列表，展开后才可选中" do
    state = tui_sections_state
    state.visible_sessions.map(&.session_key).should_not contain("agent:main:local:tui:archive")
    state.archived_collapsed?.should be_true
    state.toggle_archived
    state.archived_collapsed?.should be_false
    state.visible_sessions.map(&.session_key).should contain("agent:main:local:tui:archive")
  end

  it "折叠后选中项落在不可见条目上时，自动改选第一个可见会话" do
    state = tui_sections_state
    state.toggle_archived
    state.select("agent:main:local:tui:archive").should be_true
    state.archived?.should be_true
    state.toggle_archived
    state.ensure_visible_selection
    state.archived?.should be_false
    state.selected_key.should eq("agent:main:local:tui:operator")
  end

  it "归档与运行中分身只读，dormant 的 TUI 会话仍可写" do
    state = tui_sections_state
    state.select("agent:main:local:tui:archive")
    state.readonly?.should be_true
    archived_reason = state.readonly_reason.should_not be_nil
    archived_reason.should contain("归档会话")
    state.select("agent:main:internal:fork:fork:ab12cd34:1")
    state.readonly?.should be_true
    fork_reason = state.readonly_reason.should_not be_nil
    fork_reason.should contain("分身")
    state.select("agent:main:local:tui:operator")
    state.readonly?.should be_false
    state.readonly_reason.should be_nil
  end

  it "dormant 不算只读，但仍有横幅标识" do
    state = ::Sebas::Admin::TUI::ConsoleState.new
    state.sessions = [tui_section_entry("agent:main:local:tui:operator",
      ::Sebas::Admin::TUI::SessionSection::Active, "dormant")]
    state.dormant?.should be_true
    state.readonly?.should be_false
    text = ::Sebas::Admin::TUI::Render.lines(state, 100, 24).join('\n'.to_s)
    text.should contain("[DORMANT]")
  end

  it "mark_archived 把条目挪进 Archived 并记下观察时刻与来源" do
    state = tui_sections_state
    state.select("agent:main:local:tui:operator")
    state.mark_archived("agent:main:local:tui:operator", "join", "/tmp/archive/operator.json")
    state.selected.try(&.section).should eq(::Sebas::Admin::TUI::SessionSection::Archived)
    state.readonly?.should be_true
    state.archived_observed("agent:main:local:tui:operator").should contain("T")
    state.archived_source("agent:main:local:tui:operator").should contain("/tmp/archive/operator.json")
  end

  it "分身成员键按 executor 的键形解析出 fork_id 与 member" do
    ::Sebas::Admin::TUI::ConsoleState.fork_parts("agent:main:internal:fork:fork:ab12cd34:1")
      .should eq({"fork:ab12cd34", "1"})
    ::Sebas::Admin::TUI::ConsoleState.fork_parts("agent:main:local:tui:operator").should be_nil
  end

  it "渲染三个分区标题，Archived 折叠时只显示计数" do
    state = tui_sections_state
    text = ::Sebas::Admin::TUI::Render.lines(state, 120, 30).join('\n'.to_s)
    text.should contain("Active (1)")
    text.should contain("Fork (running) (1)")
    text.should contain("Archived (1 · Ctrl-A)")
    text.should_not contain("local/archive")
    state.toggle_archived
    text = ::Sebas::Admin::TUI::Render.lines(state, 120, 30).join('\n'.to_s)
    text.should contain("Archived (1)")
    text.should contain("local/archive")
  end

  it "归档与分身横幅写明只读原因，且不编造服务端没有的字段" do
    state = tui_sections_state
    state.select("agent:main:local:tui:archive")
    text = ::Sebas::Admin::TUI::Render.lines(state, 120, 30).join('\n'.to_s)
    text.should contain("[ARCHIVED]")
    text.should contain("会话：agent:main:local:tui:archive")
    text.should contain("归档时刻：未知（服务端未提供 archived_at）")
    state.select("agent:main:internal:fork:fork:ab12cd34:1")
    text = ::Sebas::Admin::TUI::Render.lines(state, 120, 30).join('\n'.to_s)
    text.should contain("[FORK]")
    text.should contain("fork_id：fork:ab12cd34 · member：1")
    text.should contain("父会话：服务端未向客户端暴露")
  end

  it "Ctrl-A 与 Ctrl-P 参与键位解码" do
    decoder = ::Sebas::Admin::TUI::Backdrop::KeyDecoder.new
    events = decoder.feed("\u0001\u0010")
    events.map { |event| event.as(Sebas::Admin::TUI::Backdrop::KeyEvent).key }.should eq([::Sebas::Admin::TUI::Backdrop::Key::CtrlA,
                                                                                          ::Sebas::Admin::TUI::Backdrop::Key::CtrlP])
  end

  it "当前会话被归档后自动展开 Archived 分区，左栏仍能标记选中项" do
    state = tui_sections_state
    state.select("agent:main:local:tui:operator").should be_true
    state.archived_collapsed?.should be_true
    state.mark_archived("agent:main:local:tui:operator", "join", "/tmp/archive/operator.json")
    # 归档把选中项挪进折叠区，若不展开则左栏没有 ▸、↑↓ 也挪不动（#413 核验应修 ②）
    state.archived_collapsed?.should be_false
    entry = state.selected.should_not be_nil
    state.visible?(entry).should be_true
    text = ::Sebas::Admin::TUI::Render.lines(state, 120, 30).join('\n'.to_s)
    text.should contain("Archived (2)")
  end

  it "用户 Ctrl-A 折叠后，后续刷新不会把分区又展开" do
    state = tui_sections_state
    state.select("agent:main:local:tui:operator").should be_true
    state.mark_archived("agent:main:local:tui:operator", "join", nil)
    state.archived_collapsed?.should be_false
    # 用户手动折叠：app 的 Ctrl-A 路径会切一次再收敛选区
    state.toggle_archived
    state.ensure_visible_selection
    state.archived_collapsed?.should be_true
    # 下一次 tick 的列表刷新不能把它又展开（否则折叠永远不生效）
    state.sessions = state.sessions
    state.archived_collapsed?.should be_true
  end

  it "全归档下折叠后刷新仍折叠，不会把用户的选择撤销" do
    state = ::Sebas::Admin::TUI::ConsoleState.new
    state.sessions = [
      tui_section_entry("agent:main:local:tui:a", ::Sebas::Admin::TUI::SessionSection::Archived, "archived"),
    ]
    state.archived_collapsed?.should be_false # 启动自动展开
    state.toggle_archived
    state.archived_collapsed?.should be_true
    state.sessions = state.sessions
    state.archived_collapsed?.should be_true
  end

  it "选中的分身经刷新被归档时自动展开（join 归档只走 tick 刷新）" do
    state = ::Sebas::Admin::TUI::ConsoleState.new
    state.sessions = [
      tui_section_entry("agent:main:local:tui:operator", ::Sebas::Admin::TUI::SessionSection::Active),
      tui_section_entry("agent:main:internal:fork:fork:ab12cd34:1", ::Sebas::Admin::TUI::SessionSection::Fork),
    ]
    state.select("agent:main:internal:fork:fork:ab12cd34:1").should be_true
    state.archived_collapsed?.should be_true
    # 下一轮 tick：同一个键被 sessions.list 报成 archived（生产上 on_archive 未接线，
    # 分身 join 完成后只能靠这条路径进 Archived）
    state.sessions = [
      tui_section_entry("agent:main:local:tui:operator", ::Sebas::Admin::TUI::SessionSection::Active),
      tui_section_entry("agent:main:internal:fork:fork:ab12cd34:1",
        ::Sebas::Admin::TUI::SessionSection::Archived, "archived"),
    ]
    state.archived_collapsed?.should be_false
    entry = state.selected.should_not be_nil
    state.visible?(entry).should be_true
    lines = ::Sebas::Admin::TUI::Render.lines(state, 120, 30)
    # 展开后左栏必须真的把这条归档条目画出来并带上选中标记，否则「自动展开」等于没做。
    # 左栏只有 23 列，长会话键会被截断，所以断言前缀而不是整条键。
    lines.any?(&.includes?("▸agent:main:internal:")).should be_true
    lines.join('\n'.to_s).should contain("Archived (1)")
  end

  it "Ctrl-P 的退路随 ↑↓ 更新，不是很久以前那条" do
    state = ::Sebas::Admin::TUI::ConsoleState.new
    state.sessions = [
      tui_section_entry("agent:main:local:tui:a", ::Sebas::Admin::TUI::SessionSection::Active),
      tui_section_entry("agent:main:local:tui:b", ::Sebas::Admin::TUI::SessionSection::Active),
      tui_section_entry("agent:main:internal:fork:fork:ab12cd34:1", ::Sebas::Admin::TUI::SessionSection::Fork),
    ]
    state.select("agent:main:local:tui:a").should be_true
    state.upstream_key.should eq("agent:main:local:tui:a")
    state.move_selection(1)
    state.selected_key.should eq("agent:main:local:tui:b")
    state.upstream_key.should eq("agent:main:local:tui:b")
    state.move_selection(1)
    state.selected_key.should eq("agent:main:internal:fork:fork:ab12cd34:1")
    # 走到分身之后，Ctrl-P 应退回刚路过的 b（分身本身不更新退路）
    state.upstream_key.should eq("agent:main:local:tui:b")
  end

  it "启动即全部归档时，选中第一条并自动展开分区" do
    state = ::Sebas::Admin::TUI::ConsoleState.new
    state.sessions = [
      tui_section_entry("agent:main:local:tui:a", ::Sebas::Admin::TUI::SessionSection::Archived, "archived"),
      tui_section_entry("agent:main:local:tui:b", ::Sebas::Admin::TUI::SessionSection::Archived, "archived"),
    ]
    state.archived_collapsed?.should be_false
    entry = state.selected.should_not be_nil
    state.visible?(entry).should be_true
    state.move_selection(1)
    state.selected_key.should eq("agent:main:local:tui:b")
  end
end
