require "json"
require "./agent_roster"
require "./agent_editor"
require "./agent_wizard"
require "./today_data"
require "./dayend_form"
require "./commitments_data"
require "./metrics_state"
require "./process_data"

# TUI 对话界面的状态模型（M6.5-WP5 #268）：
# 与终端解耦的纯逻辑——会话列表/选中项、对话流缓冲与游标对账、输入行编辑。
# 渲染（render.cr）与终端（terminal.cr）只读取这里的状态，spec 可直接断言。
module Sebas
  module Admin
    module TUI
      # 左栏三分区（M6.7-WP4 #413）：Active（含 dormant）/ Fork（运行中的分身）/ Archived。
      # 分区由 `sessions.list` 的 status+kind 过滤决定，不由客户端推断，避免与库口径漂移。
      enum SessionSection
        Active
        Fork
        Archived

        # 侧栏分组标题（渲染用；Archived 折叠时标题带计数）
        def title : String
          case self
          in .active?   then "Active"
          in .fork?     then "Fork (running)"
          in .archived? then "Archived"
          end
        end
      end

      # 会话列表条目：`session_key` 是五段键（agent:account:channel:peer）。
      record SessionEntry, session_key : String, label : String, kind : String, status : String,
        last_active_at : String, section : SessionSection = SessionSection::Active,
        fork_id : String? = nil, member : String? = nil

      # 对话流条目：`cursor` 即 `transcripts.id`（#265 起由 sessions.read 返回）。
      record TranscriptEntry, cursor : Int64, role : String, content : String

      # 追加结果：用于区分「正常追加」「游标断档（需对账）」「忽略（重复/非当前会话）」。
      # 审批卡片（M6.5-WP6 #269）：与 `approvals.pending` 单项字段同形
      # （`args` 即 Request#args_summary，见 09-admin-protocol 事件载荷小节）。
      # `approve_allowed` 由管理面据 `deny_only` 计算（见 09-admin-protocol 事件载荷），
      # 为 false 时卡片收起批准入口——摘要展示不全的请求只能拒绝（§6.1）。
      record ApprovalCard, id : String, tool : String, args : String, run_id : String,
        deadline : String, approve_allowed : Bool = true

      enum AppendResult
        Applied
        Gap
        Ignored
      end

      # 顶层三 Tab（M7.3-WP2 #430）：Ctrl-T 循环。各 Tab 内部状态独立，
      # 切走再切回不重建——状态都挂在同一个 ConsoleState 上。
      enum ConsoleTab
        Agent
        Today
        Commitments

        def title : String
          case self
          in .agent?       then "Agent"
          in .today?       then "Today"
          in .commitments? then "Commitments"
          end
        end

        def next_tab : ConsoleTab
          case self
          in .agent?       then ConsoleTab::Today
          in .today?       then ConsoleTab::Commitments
          in .commitments? then ConsoleTab::Agent
          end
        end
      end

      class ConsoleState
        MAX_ENTRIES = 2000

        getter sessions = [] of SessionEntry
        getter selected_key : String?
        # 实时 LLM 指标（M7.5-WP4 #454）：按会话隔离，UI 只读当前选中会话
        getter metrics = MetricsBook.new
        # 已对账的会话（指标快照）：切换会话才重新拉，避免每次按键都发请求
        property metrics_session : String? = nil

        # 投影写路径的验证标注（#637）：批次只在假 provider 回放过时必须可见。
        # nil 表示本条会话还没有拿到过批次信息（未取到 ≠ 已验证）。
        property projection_annotation : String? = nil
        getter entries = [] of TranscriptEntry
        getter cursor : Int64 = 0_i64
        getter input = ""
        getter caret = 0
        getter status_message = ""
        getter events = [] of String
        getter? show_events = false
        # 视口向上滚动的行数（0 = 贴底跟随最新消息）
        getter scroll = 0
        # 左栏是否隐藏（Tab 切换）
        getter? list_hidden = false
        # 左栏 Agent 主数据（M7.3-WP2 #430）：由 `agents.list` + `sessions.list`
        # 聚合而来，已按契约 §3.2 排好序
        getter agents = [] of AgentEntry
        getter selected_agent_id : String?
        # 顶层当前 Tab（Ctrl-T 循环）
        getter tab = ConsoleTab::Agent
        # 待决策审批卡片（按 deadline 升序）与当前焦点
        getter approvals = [] of ApprovalCard
        getter approval_index = 0
        # 被 Esc 推迟的卡片：`approvals.pending` 周期刷新时不要立刻把它又弹回来
        @approval_dismissed = Set(String).new

        # Archived 分区默认折叠（#413）：折叠时左栏只显示计数，展开后逐条列出。
        getter? archived_collapsed = true
        # 用户是否手动切过折叠（Ctrl-A）。没有手动切过时，选中项落到 Archived 就自动展开
        # （分身 join 归档、启动即全归档都靠这条）；手动折叠后刷新不再擅自展开，
        # 否则折叠永远不生效。
        getter? archived_choice = false
        # 本次运行里观察到的归档时刻（`event.session.archived` 收到的本地时间）。
        # 服务端 sessions 表没有 archived_at 列，事件里也没有时间戳——要么记观察时刻，
        # 要么如实显示「未知」，不拿别的字段冒充归档时间。
        getter archived_observed_at = {} of String => String
        # 归档来源说明（归档文件路径或事件理由），用于横幅第二行
        getter archived_sources = {} of String => String

        def toggle_archived : Nil
          @archived_collapsed = !@archived_collapsed
          @archived_choice = true
        end

        # 渲染/导航可见的条目：Archived 折叠时整个分区不进列表（只剩计数）。
        def visible?(entry : SessionEntry) : Bool
          entry.section.archived? ? !@archived_collapsed : true
        end

        def visible_sessions : Array(SessionEntry)
          @sessions.select { |entry| visible?(entry) }
        end

        # 折叠切换后把选中项拉回可见区间：否则选区停在不可见条目上，
        # 用户按 ↑↓ 也没反应（#413 的 Ctrl-A 折叠路径）。
        def ensure_visible_selection : Nil
          entry = selected
          return if entry.nil?
          return if visible?(entry)
          @selected_key = visible_sessions.first?.try(&.session_key)
          remember_upstream
        end

        # 选中项落在 Archived 分区就自动展开（除非用户手动折叠过）：否则左栏没有 ▸、
        # ↑↓ 也挪不动。三条真实路径都要靠它——`mark_archived`（当前会话被归档）、
        # 周期刷新（分身 join 后由 tick 的 `sessions.list` 挪进 Archived）、启动即全归档。
        def expand_for_selection : Nil
          return if @archived_choice
          entry = selected
          return if entry.nil?
          @archived_collapsed = false if entry.section.archived?
        end

        def section_count(section : SessionSection) : Int32
          @sessions.count { |entry| entry.section == section }
        end

        # 当前选中项所在分区
        def selected_section : SessionSection?
          selected.try(&.section)
        end

        def archived? : Bool
          selected_section.try(&.archived?) || false
        end

        def fork_running? : Bool
          selected_section.try(&.fork?) || false
        end

        def dormant? : Bool
          entry = selected
          return false if entry.nil?
          entry.status == "dormant"
        end

        # 归档事件：把条目挪进 Archived 分区，并记下观察时刻与来源。
        # 选中态不变——主区立刻转只读（`readonly?` 读分区，已生效）。
        def mark_archived(session_key : String, reason : String, archived_path : String?) : Nil
          index = @sessions.index { |entry| entry.session_key == session_key }
          return if index.nil?
          @archived_observed_at[session_key] = ::Time.utc.to_rfc3339
          @archived_sources[session_key] = archived_source_text(reason, archived_path)
          entry = @sessions[index]
          @sessions[index] = SessionEntry.new(entry.session_key, entry.label, entry.kind, "archived",
            entry.last_active_at, SessionSection::Archived, entry.fork_id, entry.member)
          # 归档的正是当前选中会话：用户还得看着它，清掉手动折叠标记再展开。
          if @selected_key == session_key
            @archived_choice = false
            expand_for_selection
          end
        end

        # 归档来源：有导出路径显示路径；只有事件（归档时刻 path 为 null）就照实说
        # 「服务端没给路径」——`sessions.read` 对 path 为空的行仍走 SQLite 消息表，
        # 界面不能声称这时在读归档文件。
        def archived_source_text(reason : String, archived_path : String?) : String
          if path = archived_path
            "归档文件 #{path}（#{reason}）"
          else
            "sessions 表的消息记录（#{reason}；归档事件未带导出路径）"
          end
        end

        def archived_source(session_key : String) : String
          @archived_sources.fetch(session_key) { "sessions 表（status=archived）" }
        end

        def archived_observed(session_key : String) : String
          @archived_observed_at.fetch(session_key) { "未知（服务端未提供 archived_at）" }
        end

        def toggle_list : Nil
          @list_hidden = !@list_hidden
        end

        # ---- Agent 左栏与三 Tab（M7.3-WP2 #430） ----

        # 左栏刷新：保持选中 agent 不跳，选中项消失时落到第一条。
        def agents=(list : Array(AgentEntry)) : Nil
          @agents = list
          return if @selected_agent_id.try { |id| @agents.any? { |entry| entry.agent_id == id } }
          @selected_agent_id = @agents.first?.try(&.agent_id)
        end

        def selected_agent : AgentEntry?
          id = @selected_agent_id
          return if id.nil?
          @agents.find { |entry| entry.agent_id == id }
        end

        def selected_agent_index : Int32?
          id = @selected_agent_id
          return if id.nil?
          @agents.index { |entry| entry.agent_id == id }
        end

        def select_agent(agent_id : String) : Bool
          return false unless @agents.any? { |entry| entry.agent_id == agent_id }
          @selected_agent_id = agent_id
          true
        end

        def move_agent(delta : Int32) : Nil
          return if @agents.empty?
          index = selected_agent_index || 0
          target = (index + delta).clamp(0, @agents.size - 1)
          @selected_agent_id = @agents[target].agent_id
        end

        # Ctrl-T：Agent → Today → Commitments → Agent
        def cycle_tab : Nil
          @tab = @tab.next_tab
        end

        # ---- Agent Tab 元数据与 Session 列表（M7.3-WP3 #431） ----

        # 正在进行的元数据编辑（nil = 只读）。草稿与 patch 逻辑在 AgentEditor。
        getter agent_editor : AgentEditor?

        # 选中 Agent 自己的会话（按五段键的第二段过滤）。分区/折叠语义沿用
        # #413 的 SessionEntry，本方法只挑出归属，不重排也不改状态词。
        def selected_agent_sessions : Array(SessionEntry)
          agent_id = @selected_agent_id
          return Array(SessionEntry).new if agent_id.nil?
          @sessions.select { |entry| self.class.agent_of(entry.session_key) == agent_id }
        end

        # 五段键 `agent:<agent_id>:<account>:<channel>:<peer>` 的第二段
        def self.agent_of(session_key : String) : String?
          parts = session_key.split(':')
          parts.size >= 2 ? parts[1] : nil
        end

        # Ctrl-E：以当前选中 Agent 为初值开一次编辑会话。没有 Agent 时不动。
        def begin_agent_edit : Bool
          return false if wizard_open?
          agent = selected_agent
          return false if agent.nil?
          @agent_editor = AgentEditor.for(agent)
          true
        end

        def cancel_agent_edit : Nil
          @agent_editor = nil
        end

        def agent_editing? : Bool
          !@agent_editor.nil?
        end

        # 保存成功：退出编辑并按新值更新左栏条目（避免等下一次 tick 才变）
        def finish_agent_edit(changed : Array(String)) : Nil
          editor = @agent_editor
          @agent_editor = nil
          return if editor.nil? || changed.empty?
          draft = editor.draft
          @agents = @agents.map do |entry|
            next entry unless entry.agent_id == editor.agent_id
            AgentEntry.new(entry.agent_id, draft[AgentField::DisplayName], entry.category,
              draft[AgentField::Tags].split(',').map(&.strip).reject(&.empty?),
              entry.status, entry.last_active_at, model: draft[AgentField::Model])
          end
        end

        def select_tab(tab : ConsoleTab) : Nil
          @tab = tab
        end

        # --- New Agent 向导（M7.3-WP6 #434）：Ctrl-N 的两步流程 ----------------

        getter wizard : AgentWizard?

        # 模板由 app 层取 `templates.list` 后传进来：状态层不碰传输。
        def open_wizard(templates : Array(String)) : Nil
          @wizard = AgentWizard.open(templates)
        end

        def wizard_open? : Bool
          !@wizard.nil?
        end

        # 取消整轮向导（第一步的 Esc）；第二步的 Esc 是回上一步，不销毁会话。
        def cancel_wizard : Nil
          @wizard = nil
        end

        # 创建成功：关向导、选中新 Agent、切到 Agent Tab（契约 §3.7 第 6 条）。
        # 失败时向导保持打开，错误留在向导里，草稿不丢。
        def finish_wizard(agent_id : String) : Nil
          @wizard = nil
          select_agent(agent_id)
          @tab = ConsoleTab::Agent
        end

        # --- Today Tab（#432）：六段视图与日终四操作 ---------------------------

        getter today = TodayData.new
        getter today_cursor : Int32 = 0
        getter dayend : DayEndForm?

        def today=(data : TodayData) : Nil
          @today = data
          @today_cursor = @today_cursor.clamp(0, {@today.selectable.size - 1, 0}.max)
        end

        def selected_today_item : TodayItem?
          items = @today.selectable
          return if items.empty?
          items[@today_cursor]
        end

        def selected_today_id : String?
          selected_today_item.try(&.id)
        end

        def move_today(delta : Int32) : Nil
          size = @today.selectable.size
          return if size.zero?
          @today_cursor = (@today_cursor + delta).clamp(0, size - 1)
        end

        # 打开日终模态；审批卡优先（审批未决时不让开，免得两层模态叠加）。
        def begin_dayend : Bool
          return false if modal? || agent_editing? || wizard_open?
          item = selected_today_item
          return false if item.nil?
          @dayend = DayEndForm.for(item)
          true
        end

        def dayend_open? : Bool
          !@dayend.nil?
        end

        def cancel_dayend : Nil
          @dayend = nil
        end

        def finish_dayend : Nil
          @dayend = nil
        end

        # --- Commitments Tab（#433）：只读列表、过滤与详情 -------------------

        getter commitments = CommitmentsData.new
        getter commitments_cursor : Int32 = 0
        getter commitment_filter : String = "all"
        getter filter_preview : String = "all"
        getter? filter_editing : Bool = false
        getter commitment_detail : CommitmentDetail?

        def commitments=(data : CommitmentsData) : Nil
          @commitments = data
          @commitments_cursor = @commitments_cursor.clamp(0, {visible_commitments.size - 1, 0}.max)
        end

        # 过滤后的可见列表：渲染、选区与详情入口共用同一份，避免「看到第 3 条、
        # Enter 打开第 5 条」这类错位。
        def visible_commitments : Array(CommitmentItem)
          @commitments.filtered(@commitment_filter)
        end

        def selected_commitment : CommitmentItem?
          items = visible_commitments
          return if items.empty?
          items[@commitments_cursor.clamp(0, items.size - 1)]
        end

        def move_commitment(delta : Int32) : Nil
          size = visible_commitments.size
          return if size.zero?
          @commitments_cursor = (@commitments_cursor + delta).clamp(0, size - 1)
        end

        # `/`：进入过滤栏（先选预览项，Enter 才真正应用——Esc 原样退回）
        def open_filter : Nil
          @filter_editing = true
          @filter_preview = @commitment_filter
        end

        def move_filter(delta : Int32) : Nil
          index = CommitmentsData.filter_index(@filter_preview) + delta
          @filter_preview = CommitmentsData.filter_at(index)
          @commitments_cursor = 0
        end

        def apply_filter : Nil
          @commitment_filter = @filter_preview
          @commitments_cursor = 0
          @filter_editing = false
          @status = "过滤：#{CommitmentsData.filter_label(@commitment_filter)}"
        end

        def cancel_filter : Nil
          @filter_editing = false
          @filter_preview = @commitment_filter
        end

        def open_commitment(detail : CommitmentDetail) : Nil
          @commitment_detail = detail
        end

        def commitment_detail_open? : Bool
          !@commitment_detail.nil?
        end

        def close_commitment : Nil
          @commitment_detail = nil
        end

        # --- 进程分区（M8.5-WP5 #591）------------------------------------------
        #
        # 左栏顶层与 Agents 同级、跨 agent 全局。默认折叠只显示计数；展开后
        # ↑↓ 选择、主区显示详情、`t` 走确认后发 `processes.terminate`（审批链
        # 在服务端，TUI 不直连 OS）。数据是登记表快照 + 事件增量，靠周期对账兜底。

        getter processes = [] of ProcessData::Entry
        getter finished_processes = [] of ProcessData::Finished
        getter? processes_expanded = false
        getter? process_focus = false
        getter selected_process_id : String?
        getter process_confirm_id : String?
        # 详情里「最近 N 条终态记录」的上限（非目标：不落库）
        MAX_FINISHED_PROCESSES = 5

        # `processes.list` 全量快照：结构不符返回 false，调用方保留旧数据
        def apply_process_list(payload : JSON::Any?) : Bool
          parsed = ProcessData.parse_list(payload)
          return false unless parsed
          @processes = parsed[0].sort_by(&.started_at)
          @finished_processes = parsed[1].last(MAX_FINISHED_PROCESSES)
          normalize_process_selection
          true
        end

        # `event.process.started`：增量插入（同 id 覆盖，不重复计）
        def process_started(payload : JSON::Any?) : Bool
          entry = ProcessData.parse_entry(payload.try(&.as_h?))
          return false unless entry
          @processes = (@processes.reject { |each| each.id == entry.id } << entry).sort_by(&.started_at)
          normalize_process_selection
          true
        end

        # `event.process.exited`：移除活跃项并把终态记进详情用的环形缓冲。
        # 事件载荷没有 finished_at（登记表事件只带退出码/耗时/原因），收到即视为
        # 观察时刻——不拿 started_at 冒充退出时间。
        def process_exited(payload : JSON::Any?) : Bool
          hash = payload.try(&.as_h?)
          return false unless hash
          id = hash["id"]?.try(&.as_s?)
          return false unless id
          @processes = @processes.reject { |each| each.id == id }
          record = ProcessData.parse_finished(hash, Time.utc)
          @finished_processes = (@finished_processes + [record]).last(MAX_FINISHED_PROCESSES) if record
          @process_confirm_id = nil if @process_confirm_id == id
          normalize_process_selection
          true
        end

        def process_count : Int32
          @processes.size
        end

        def selected_process : ProcessData::Entry?
          id = @selected_process_id
          return if id.nil?
          @processes.find { |entry| entry.id == id }
        end

        # Ctrl-P：折叠 ↔ 展开；展开即把焦点交给进程分区（选中项决定主区详情）
        def toggle_processes : Nil
          @processes_expanded = !@processes_expanded
          @process_focus = @processes_expanded
          @process_confirm_id = nil
          normalize_process_selection
          @status = @processes_expanded ? "进程分区已展开（↑↓ 选择，t 终止，Esc 退出焦点）" : "进程分区已收起"
        end

        def release_process_focus : Nil
          @process_focus = false
          @process_confirm_id = nil
        end

        def move_process(delta : Int32) : Nil
          return if @processes.empty?
          index = @processes.index { |entry| entry.id == @selected_process_id } || -1
          target = (index + delta).clamp(0, @processes.size - 1)
          @selected_process_id = @processes[target].id
          @process_confirm_id = nil
        end

        def begin_process_terminate : Bool
          entry = selected_process
          return false unless entry
          @process_confirm_id = entry.id
          true
        end

        def process_confirm? : Bool
          !@process_confirm_id.nil?
        end

        def cancel_process_terminate : Nil
          @process_confirm_id = nil
        end

        # 取走待确认的进程 id（确认后调用方发 IPC；重复按键不会重复发）
        def take_process_terminate : String?
          id = @process_confirm_id
          @process_confirm_id = nil
          id
        end

        private def normalize_process_selection : Nil
          if @processes.empty?
            @selected_process_id = nil
            @process_confirm_id = nil
            return
          end
          return if @selected_process_id && @processes.any? { |entry| entry.id == @selected_process_id }
          @selected_process_id = @processes.first.id
        end

        # 选中项索引（渲染高亮用）；未选中返回 nil
        def selected_index : Int32?
          key = @selected_key
          return if key.nil?
          index = @sessions.index { |entry| entry.session_key == key }
          index
        end

        def selected : SessionEntry?
          key = @selected_key
          return if key.nil?
          @sessions.find { |entry| entry.session_key == key }
        end

        # 分区顺序固定 Active → Fork → Archived（#413），分区内按 `last_active_at` 倒序；
        # 时间戳相同时按 session_key 升序兜底，保证渲染顺序稳定。
        # 注意：`sessions.list` 目前只回会话键、不返回时间戳，app 侧传空串，
        # 所以线上实际是「分区内按会话键升序」；时间倒序待 #525 暴露 `last_active_at`。
        # 选中项按 session_key 保持，避免刷新时跳走。
        def sessions=(list : Array(SessionEntry)) : Nil
          sorted = list.sort do |left, right|
            by_section = section_rank(left.section) <=> section_rank(right.section)
            if by_section.zero?
              by_time = right.last_active_at <=> left.last_active_at
              by_time.zero? ? left.session_key <=> right.session_key : by_time
            else
              by_section
            end
          end
          @sessions = sorted
          if @selected_key.nil? || !@sessions.any? { |entry| entry.session_key == @selected_key }
            @selected_key = sorted.first?.try(&.session_key)
            remember_upstream
          end
          # 刷新后选中项可能换了分区（分身 join 完成被归档），必须重新评估可见性；
          # 用户手动折叠过的情形由 `expand_for_selection` 内的 choice 判定挡住。
          expand_for_selection
        end

        private def section_rank(section : SessionSection) : Int32
          case section
          in .active?   then 0
          in .fork?     then 1
          in .archived? then 2
          end
        end

        def select(key : String) : Bool
          return false unless @sessions.any? { |entry| entry.session_key == key }
          @selected_key = key
          remember_upstream
          expand_for_selection
          true
        end

        # 当前选中会话的指标状态；未选中会话时返回 nil（指标栏不占行）
        def current_metrics : LlmMetrics?
          key = @selected_key
          return if key.nil?
          @metrics.for(key)
        end

        def select_index(index : Int32) : Bool
          return false if index < 0 || index >= @sessions.size
          @selected_key = @sessions[index].session_key
          remember_upstream
          expand_for_selection
          true
        end

        # 最近一次选中的非 fork 会话（Ctrl-P 的退路：服务端没有把父会话键暴露给客户端）
        getter upstream_key : String?

        private def remember_upstream : Nil
          entry = selected
          return if entry.nil?
          @upstream_key = entry.session_key unless entry.section.fork?
        end

        # 导航只在可见条目间移动：Archived 折叠时整体跳过（#413）
        def move_selection(delta : Int32) : Nil
          list = visible_sessions
          return if list.empty?
          current = selected
          index = current.try { |entry| list.index { |each| each.session_key == entry.session_key } } || 0
          target = (index + delta).clamp(0, list.size - 1)
          @selected_key = list[target].session_key
          # ↑↓ 也是「选中了一个会话」：Ctrl-P 的退路必须跟着走，
          # 否则从分身退回的是很久以前那条而不是刚路过的非分身会话。
          remember_upstream
          expand_for_selection
        end

        # 只读判定（#413 起按分区）：归档会话与运行中分身一律只读；
        # 非 TUI 渠道会话仍按 M6.5-WP5 口径只读；dormant 的 TUI 会话可写（发送会 touch）。
        def readonly? : Bool
          entry = selected
          return true if entry.nil?
          return true if entry.section.archived? || entry.section.fork?
          !tui_session?(entry)
        end

        # 只读原因（横幅与状态行用；可写时返回 nil）
        def readonly_reason : String?
          entry = selected
          return "只读：尚未选中会话" if entry.nil?
          return "只读：归档会话不接受新的输入（归档后 transcript 只做回放）" if entry.section.archived?
          return "只读：运行中的分身会话由 fork 引擎写入，TUI 不能插话" if entry.section.fork?
          return if tui_session?(entry)
          "只读：不能从 TUI 向其他渠道会话发言"
        end

        def tui_session?(entry : SessionEntry) : Bool
          parts = entry.session_key.split(":")
          parts.size == 5 && parts[2] == "local" && parts[3] == "tui"
        end

        # 选中会话的 peer 段（tui.input 的 peer 参数）
        def selected_peer : String?
          entry = selected
          return if entry.nil?
          entry.session_key.split(":").last? if tui_session?(entry)
        end

        # 载入历史（sessions.read 全量）：替换缓冲，游标取最大 id。
        def load_history(list : Array(TranscriptEntry)) : Nil
          @entries = list.sort_by(&.cursor).last(MAX_ENTRIES)
          @cursor = @entries.last?.try(&.cursor) || 0_i64
        end

        def clear_history : Nil
          @entries = [] of TranscriptEntry
          @cursor = 0_i64
        end

        # transcript.appended 增量：只接受当前会话；`transcripts.id` 是**全局**自增，
        # 因此同一会话相邻两条记录的 id 通常不连续——不能用 `id == cursor + 1` 判「连续」。
        # 规则：id <= cursor 视为重复（Ignored）；id 更大则追加，并顺带报告 Gap
        # （说明中间夹着别的会话的记录，可能有本会话的事件被丢弃，交由 after_cursor 对账兜底）。
        def apply_appended(session_key : String, payload : Hash(String, JSON::Any)) : AppendResult
          return AppendResult::Ignored if @selected_key.nil? || session_key != @selected_key
          id = payload["cursor"]?.try(&.as_i64?) || 0_i64
          return AppendResult::Ignored if id <= @cursor
          entry = TranscriptEntry.new(id, payload["role"]?.try(&.as_s?) || "agent",
            payload["content"]?.try(&.as_s?) || "")
          previous = @cursor
          @entries << entry
          @entries.shift if @entries.size > MAX_ENTRIES
          @cursor = id
          id == previous + 1 ? AppendResult::Applied : AppendResult::Gap
        end

        # 对账结果合并：按 cursor 去重后升序拼接（重拉到的历史可能包含已渲染部分）。
        def apply_reconcile(list : Array(TranscriptEntry)) : Int32
          known = @entries.map(&.cursor).to_set
          fresh = list.reject { |entry| known.includes?(entry.cursor) }
          return 0 if fresh.empty?
          @entries = (@entries + fresh).sort_by(&.cursor).last(MAX_ENTRIES)
          @cursor = @entries.last?.try(&.cursor) || @cursor
          fresh.size
        end

        # ---- 审批卡片（M6.5-WP6 #269）----

        # 用 `approvals.pending` 快照替换本地卡片集：被推迟的卡片在离开 pending 后
        # 解除推迟（下次真出现时照常弹出），已不在 pending 的卡片直接移除。
        def approvals=(list : Array(ApprovalCard)) : Nil
          sorted = list.sort_by { |card| {card.deadline, card.id} }
          @approval_dismissed &= sorted.map(&.id).to_set
          visible = sorted.reject { |card| @approval_dismissed.includes?(card.id) }
          @approvals = visible
          @approval_index = @approval_index.clamp(0, {visible.size - 1, 0}.max)
        end

        # `approval.requested` 事件：新增或按 id 覆盖（同一请求重复推送按幂等处理）。
        def approval_requested(payload : Hash(String, JSON::Any)) : Nil
          id = payload["id"]?.try(&.as_s?)
          return if id.nil?
          @approval_dismissed.delete(id)
          card = ApprovalCard.new(id, payload["tool"]?.try(&.as_s?) || "?",
            payload["args"]?.try(&.as_s?) || "",
            payload["run_id"]?.try(&.as_s?) || "",
            payload["deadline"]?.try(&.as_s?) || "",
            approve_allowed: !truthy?(payload["deny_only"]?))
          replacements = @approvals.reject { |existing| existing.id == id }
          @approvals = (replacements + [card]).sort_by { |each| {each.deadline, each.id} }
          @approval_index = @approval_index.clamp(0, {@approvals.size - 1, 0}.max)
        end

        # 载荷里的 deny_only 可能是 JSON bool 也可能缺省；缺省视为可批准。
        private def truthy?(value : JSON::Any?) : Bool
          value.nil? ? false : value.raw != false
        end

        # `approval.decided` 事件：无论通过还是拒绝，卡片都不该再等待决策。
        def approval_decided(id : String) : Nil
          @approvals = @approvals.reject { |card| card.id == id }
          @approval_index = @approval_index.clamp(0, {@approvals.size - 1, 0}.max)
        end

        # 模态卡片：审批未决定前输入框不可用（焦点竞争，提案 §6.1）
        def pending_approval : ApprovalCard?
          @approvals[@approval_index]?
        end

        def modal? : Bool
          !pending_approval.nil?
        end

        def select_approval(delta : Int32) : Nil
          return if @approvals.empty?
          @approval_index = (@approval_index + delta).clamp(0, @approvals.size - 1)
        end

        # Esc：推迟当前卡片（稍后决策），焦点顺延到下一张
        def dismiss_approval : Nil
          card = pending_approval
          return if card.nil?
          @approval_dismissed << card.id
          @approvals = @approvals.reject { |each| each.id == card.id }
          @approval_index = @approval_index.clamp(0, {@approvals.size - 1, 0}.max)
        end

        # ---- 输入行编辑 ----

        def insert_text(text : String) : Nil
          return unless input_editable?
          @input = @input[0, @caret] + text + @input[@caret, @input.size - @caret]
          @caret += text.size
        end

        def backspace : Nil
          return if @caret.zero?
          @input = @input[0, @caret - 1] + @input[@caret, @input.size - @caret]
          @caret -= 1
        end

        def delete_forward : Nil
          return if @caret >= @input.size
          @input = @input[0, @caret] + @input[@caret + 1, @input.size - @caret - 1]
        end

        def move_caret(delta : Int32) : Nil
          @caret = (@caret + delta).clamp(0, @input.size)
        end

        def caret_home : Nil
          @caret = 0
        end

        def caret_end : Nil
          @caret = @input.size
        end

        def clear_input : Nil
          @input = ""
          @caret = 0
        end

        # 提交当前行（Enter）：只读会话或有空行时不产生内容。
        def submit : String?
          return if @input.strip.empty?
          line = @input
          clear_input
          line
        end

        def input_editable? : Bool
          !readonly? && !modal?
        end

        def status=(message : String) : Nil
          @status_message = message
        end

        def push_event(line : String) : Nil
          @events << line
          @events.shift if @events.size > 200
        end

        def toggle_events : Nil
          @show_events = !@show_events
        end

        # 视口滚动：向上为增大偏移；越界由渲染层按可用行数收敛。
        def scroll_by(delta : Int32) : Nil
          @scroll = (@scroll + delta).clamp(0, 100_000)
        end

        def scroll_reset : Nil
          @scroll = 0
        end

        # 会话键 → 侧栏标签：`agent:<agent>:<account>:<channel>:<peer>` 显示为 `agent/渠道/peer`，
        # 渠道 tui 用本地账号名表示（提案 §6 的 `main/local/operator` 口径）。
        def self.label_for(session_key : String) : String
          parts = session_key.split(":")
          return session_key unless parts.size == 5
          channel = parts[3] == "tui" ? "local" : parts[3]
          "#{parts[1]}/#{channel}/#{parts[4]}"
        end

        # 分身成员键：`agent:<agent_id>:internal:fork:<fork_id>:<member>`
        # （`Agents.session_key(agent_id, "internal", "fork", "#{fork_id}:#{member_index}")`）。
        # `fork_id` 自身形如 `fork:<hex>`，所以 peer 段含冒号、整键 7 段。
        def self.fork_parts(session_key : String) : Tuple(String, String)?
          parts = session_key.split(":")
          return if parts.size < 6
          return unless parts[0] == "agent" && parts[2] == "internal" && parts[3] == "fork"
          member = parts.last
          {parts[4...-1].join(":"), member}
        end
      end
    end
  end
end
