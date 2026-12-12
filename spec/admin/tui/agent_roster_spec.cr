require "spec"
require "../../../src/admin/tui/console_state"
require "../../../src/admin/tui/widget/agent_list"

# spec 用的短名收拢构造器：Crystal 的 `describe` 块看不到外层 `private def`，
# 而且**局部变量不能做常量前缀**（`state::Empty` 直接语法错），所以
# status/tab 一律走这里的模块常量。
module TUI
  extend self

  ACTIVE      = ::Sebas::Admin::TUI::AgentStatus::Active
  IDLE        = ::Sebas::Admin::TUI::AgentStatus::Idle
  DORMANT     = ::Sebas::Admin::TUI::AgentStatus::Dormant
  EMPTY       = ::Sebas::Admin::TUI::AgentStatus::Empty
  AGENT       = ::Sebas::Admin::TUI::ConsoleTab::Agent
  TODAY       = ::Sebas::Admin::TUI::ConsoleTab::Today
  COMMITMENTS = ::Sebas::Admin::TUI::ConsoleTab::Commitments

  def roster : ::Sebas::Admin::TUI::AgentRoster.class
    ::Sebas::Admin::TUI::AgentRoster
  end

  def now : ::Time
    ::Time.parse_rfc3339("2026-12-07T08:00:00Z")
  end

  def agent_json(id : String, tags : Array(String) = [] of String) : ::JSON::Any
    ::JSON.parse({"id" => id, "display_name" => id.upcase, "category" => "core",
                  "tags" => tags}.to_json)
  end

  def row(id : String, status : String, at : String) : ::Sebas::Admin::TUI::AgentSessionRow
    ::Sebas::Admin::TUI::AgentSessionRow.new(id, status, at)
  end

  # 可写的 ConsoleState：insert_text 受 readonly? 约束，没有可写会话时输入会被挡
  def writable_state : ::Sebas::Admin::TUI::ConsoleState
    state = ::Sebas::Admin::TUI::ConsoleState.new
    state.sessions = [::Sebas::Admin::TUI::SessionEntry.new(
      "agent:main:local:tui:operator", "main/local/operator", "user", "active",
      "2026-12-07T07:59:00Z", ::Sebas::Admin::TUI::SessionSection::Active, nil, nil)]
    state.select("agent:main:local:tui:operator")
    state
  end

  def entry(id : String, status : ::Sebas::Admin::TUI::AgentStatus = EMPTY,
            tags : Array(String) = [] of String) : ::Sebas::Admin::TUI::AgentEntry
    ::Sebas::Admin::TUI::AgentEntry.new(id, id, "core", tags, status, "")
  end
end

describe "TUI Agent 左栏（M7.3-WP2 #430）" do
  describe "状态聚合" do
    it "无会话记录 → empty" do
      TUI.roster.status_for(nil, TUI.now).should eq(TUI::EMPTY)
      TUI.roster.status_for([] of ::Sebas::Admin::TUI::AgentSessionRow, TUI.now).should eq(TUI::EMPTY)
    end

    it "active 且 5 分钟内 → active；超过 5 分钟 → idle" do
      TUI.roster.status_for([TUI.row("main", "active", "2026-12-07T07:58:00Z")], TUI.now)
        .should eq(TUI::ACTIVE)
      TUI.roster.status_for([TUI.row("main", "active", "2026-12-07T07:50:00Z")], TUI.now)
        .should eq(TUI::IDLE)
    end

    it "5 分钟边界按闭区间处理，差一秒即降档" do
      TUI.roster.status_for([TUI.row("main", "active", "2026-12-07T07:55:00Z")], TUI.now)
        .should eq(TUI::ACTIVE)
      TUI.roster.status_for([TUI.row("main", "active", "2026-12-07T07:54:59Z")], TUI.now)
        .should eq(TUI::IDLE)
    end

    it "无 active 但有 dormant/archived → dormant" do
      rows = [TUI.row("main", "dormant", "2026-12-07T07:00:00Z"),
              TUI.row("main", "archived", "2026-12-01T00:00:00Z")]
      TUI.roster.status_for(rows, TUI.now).should eq(TUI::DORMANT)
    end

    it "时间戳解析不出来按不活跃处理，不猜成 active" do
      TUI.roster.status_for([TUI.row("main", "active", "not-a-time")], TUI.now).should eq(TUI::IDLE)
      TUI.roster.within_window?("not-a-time", TUI.now).should be_false
    end
  end

  describe "排序" do
    it "状态优先级 → 最近活跃倒序 → agent_id 字典序" do
      agents = [TUI.agent_json("zoe"), TUI.agent_json("main"), TUI.agent_json("ops"),
                TUI.agent_json("idle_a"), TUI.agent_json("idle_b"), TUI.agent_json("dorm"),
      ] of ::JSON::Any
      rows = [
        TUI.row("zoe", "active", "2026-12-07T07:59:00Z"),
        TUI.row("main", "active", "2026-12-07T07:58:00Z"),
        TUI.row("ops", "active", "2026-12-07T07:57:00Z"),
        TUI.row("idle_a", "active", "2026-12-07T07:00:00Z"),
        TUI.row("idle_b", "active", "2026-12-07T07:10:00Z"),
        TUI.row("dorm", "dormant", "2026-12-01T00:00:00Z"),
      ] of ::Sebas::Admin::TUI::AgentSessionRow
      TUI.roster.entries(agents, rows, TUI.now).map(&.agent_id)
        .should eq(%w[zoe main ops idle_b idle_a dorm])
    end

    it "没有会话的 agent 排在最后，内部按 id 字典序" do
      TUI.roster.entries([TUI.agent_json("b_empty"), TUI.agent_json("a_empty")],
        [] of ::Sebas::Admin::TUI::AgentSessionRow, TUI.now).map(&.agent_id)
        .should eq(%w[a_empty b_empty])
    end

    it "只保留 agents.list 里的 agent，会话里的陌生 agent 不进左栏" do
      rows = [TUI.row("main", "active", "2026-12-07T07:59:00Z"),
              TUI.row("ghost", "active", "2026-12-07T07:59:00Z")] of ::Sebas::Admin::TUI::AgentSessionRow
      TUI.roster.entries([TUI.agent_json("main")] of ::JSON::Any, rows, TUI.now).map(&.agent_id)
        .should eq(%w[main])
    end
  end

  describe "ConsoleState 的 Agent 选中" do
    it "agents= 落选中：旧选中不在新列表时落第一条" do
      state = ::Sebas::Admin::TUI::ConsoleState.new
      state.agents = [TUI.entry("main"), TUI.entry("ops")]
      state.selected_agent_id.should eq("main")
      state.select_agent("ops").should be_true
      state.selected_agent.try(&.agent_id).should eq("ops")
      state.agents = [TUI.entry("main")]
      state.selected_agent_id.should eq("main")
    end

    it "move_agent 夹取在列表内，不越界" do
      state = ::Sebas::Admin::TUI::ConsoleState.new
      state.move_agent(-1)
      state.selected_agent_id.should be_nil
      state.agents = [TUI.entry("main"), TUI.entry("ops")]
      state.move_agent(1)
      state.selected_agent_id.should eq("ops")
      state.move_agent(1)
      state.selected_agent_id.should eq("ops")
      state.move_agent(-5)
      state.selected_agent_id.should eq("main")
    end
  end

  describe "三 Tab 顶层状态机" do
    it "Ctrl-T 循环 Agent → Today → Commitments → Agent，切走不丢草稿" do
      state = TUI.writable_state
      state.tab.should eq(TUI::AGENT)
      state.insert_text("草稿")
      state.cycle_tab
      state.tab.should eq(TUI::TODAY)
      state.cycle_tab
      state.tab.should eq(TUI::COMMITMENTS)
      state.cycle_tab
      state.tab.should eq(TUI::AGENT)
      state.input.should eq("草稿")
    end

    it "select_tab 只切顶层 Tab，不动输入" do
      state = TUI.writable_state
      state.insert_text("x")
      state.select_tab(TUI::COMMITMENTS)
      state.tab.should eq(TUI::COMMITMENTS)
      state.input.should eq("x")
      state.select_tab(TUI::AGENT)
      state.tab.should eq(TUI::AGENT)
    end
  end
end

describe "AgentList widget（M7.3-WP2 #430）" do
  it "标题、状态徽标、选中标记与底部 Ctrl-N 入口" do
    state = ::Sebas::Admin::TUI::ConsoleState.new
    state.agents = [TUI.entry("main", TUI::ACTIVE, ["工程"]), TUI.entry("ops", TUI::IDLE)]
    slots = ::Sebas::Admin::TUI::Widget::AgentList.slots(state, 24, 8)
    slots.first.line.text.strip.should eq("Agents")
    slots[1].line.text.should contain("▸main (active) · 工程")
    slots[2].line.text.should contain("ops (idle)")
    # 入口固定在列表末行（height - 1），中间留白由合成器补齐
    slots.last.row.should eq(7)
    slots.last.line.text.should contain("+ New Agent (Ctrl-N)")
  end

  it "空列表写 (no agents)，仍保留 Ctrl-N 入口" do
    state = ::Sebas::Admin::TUI::ConsoleState.new
    slots = ::Sebas::Admin::TUI::Widget::AgentList.slots(state, 24, 6)
    slots[1].line.text.should contain("(no agents)")
    slots.last.row.should eq(5)
    slots.last.line.text.should contain("+ New Agent")
  end

  it "slots 与 render 行号一致，命中行带 agent" do
    state = ::Sebas::Admin::TUI::ConsoleState.new
    state.agents = [TUI.entry("main", TUI::ACTIVE)]
    slots = ::Sebas::Admin::TUI::Widget::AgentList.slots(state, 24, 6)
    slots.map(&.row).should eq([0, 1, 5])
    slots[1].agent.try(&.agent_id).should eq("main")
    slots[2].agent.should be_nil
  end
end

module Sebas
  describe "agent roster ignores avatar (M9.1-WP3 #679)" do
    # TUI 不消费 avatar：带与不带该字段，左栏条目逐字相同。
    # 这条断言是「TUI 渲染快照不变」的可执行版本——roster 是左栏与其他 Agent Tab
    # 的唯一数据入口，它不读这两个键，渲染路径就不会因新增字段而变。
    it "avatar / avatar_kind 存在与否不改变 AgentEntry" do
      now = ::Time.parse_rfc3339("2026-12-07T08:00:00Z")
      plain = JSON.parse(%([{"id":"main","display_name":"Main","category":"core","tags":["a"]}]))
      with_avatar = JSON.parse(
        %([{"id":"main","display_name":"Main","category":"core","tags":["a"],"avatar":"🦊","avatar_kind":"emoji"}]))

      sessions = [::Sebas::Admin::TUI::AgentSessionRow.new("main", "active", "2026-12-07T07:59:00Z")]
      before = ::Sebas::Admin::TUI::AgentRoster.entries(plain.as_a, sessions, now)
      after = ::Sebas::Admin::TUI::AgentRoster.entries(with_avatar.as_a, sessions, now)

      after.size.should eq before.size
      before.zip(after).each do |pair|
        pair[0].agent_id.should eq pair[1].agent_id
        pair[0].display_name.should eq pair[1].display_name
        pair[0].category.should eq pair[1].category
        pair[0].tags.should eq pair[1].tags
        pair[0].status.should eq pair[1].status
        pair[0].last_active_at.should eq pair[1].last_active_at
        pair[0].model.should eq pair[1].model
      end
    end
  end
end
