require "json"
require "./client"
require "./console_state"
require "./backdrop/screen_factory"
require "./render"
require "./metrics_state"
require "./app_input"
require "../ipc/protocol"

# TUI 对话界面（M6.5-WP5 #268）：会话列表 + 对话流 + 输入框。
# 自写实现（提案 §6.2：不引入外部依赖）。
#
# 数据流：
# - `sessions.list` 拉会话列表（按 last_active_at 倒序）；
# - 选中会话后 `sessions.read` 拉历史 transcript（每项带 `cursor`）；
# - `transcript.appended` 事件增量追加，游标断档时按 `after_cursor` 对账；
# - 输入框 Enter 经 `tui.input` 发送（仅 `agent:*:local:tui:*` 会话可写）；
# - 发送回执后、周期 tick 与重连时都会主动对账，补齐丢帧。
module Sebas
  module Admin
    module TUI
      module App
        extend self

        RECONCILE_INTERVAL = 5.seconds
        PAGE_LINES         =  10
        HISTORY_LIMIT      = 200
        QUERY_TIMEOUT      = 2.seconds
        # 滚轮一格滚动的行数
        WHEEL_LINES = 3
        # 只读会话上打字时的提示（具体原因由 `ConsoleState#readonly_reason` 给）
        READONLY_HINT = "只读：当前会话不接受输入"
        # Today Tab 轮询节流（#432，契约 §3.5：30 秒一次，Ctrl-R 立即刷新）
        TODAY_REFRESH_INTERVAL = 30.seconds

        # Commitments 列表与 Today 同节流：两条读路径各自过期、各自刷新，
        # 互不拖累（Today 跨多个 owner 计算，比列表贵）。
        COMMITMENTS_REFRESH_INTERVAL = 30.seconds

        alias Frame = Hash(String, JSON::Any)

        # 单读者分发器：一个光纤独占 socket 读取，响应帧按 `id` 路由给等待者，
        # 事件帧进 `events` 频道。两个读者同时读同一 socket 会互相吞帧。
        class Pump
          getter events = Channel(Frame).new(256)

          def initialize(@client : Client)
            @responses = Hash(String, Channel(Frame)).new
            @mutex = Mutex.new
            spawn { read_loop }
          end

          private def read_loop : Nil
            loop do
              line =
                begin
                  @client.read_line_raw
                rescue IO::TimeoutError
                  # 空闲超时不是断开：继续等下一帧（否则界面会在静默 10 秒后自退）
                  next
                end
              break if line.nil?
              data = JSON.parse(line).as_h?
              next if data.nil?
              id = data["id"]?.try(&.as_s?)
              channel = id ? @mutex.synchronize { @responses[id]? } : nil
              if channel
                begin
                  channel.send(data)
                rescue ::Exception
                  # 等待方已超时离场并关闭 channel：丢弃这一帧即可
                  nil
                end
              elsif data["type"]?.try(&.as_s?).try(&.starts_with?("event."))
                select
                when events.send(data)
                else
                  # 订阅端积压：丢弃本轮事件，靠 after_cursor 对账补齐
                end
              end
            end
          rescue ::Exception
            nil
          ensure
            pending = @mutex.synchronize do
              copy = @responses.each_value.to_a
              @responses.clear
              copy
            end
            pending.each do |channel|
              channel.close
            rescue ::Exception
              nil
            end
            events.close
          end

          # 载荷里的 `id` 与 IPC 帧 `id` 是同一个字段（`approvals.approve` 用 `data["id"]`
          # 取审批 id 并回同 id），故它同时承担关联键；其它命令用随机 id。
          def request(type : String, payload : Hash(String, JSON::Any) = {} of String => JSON::Any,
                      timeout : Time::Span = 10.seconds) : Frame?
            id = payload["id"]?.try(&.as_s?) || Random::Secure.hex(6)
            channel = Channel(Frame).new(1)
            @mutex.synchronize { @responses[id] = channel }
            body = {"type" => JSON::Any.new(type), "id" => JSON::Any.new(id)}
            payload.each { |key, value| body[key] = value unless key == "id" }
            @client.send_frame(body)
            select
            when frame = channel.receive
              frame
            when timeout timeout
              nil
            end
          ensure
            @mutex.synchronize { @responses.delete(id) } if id
            channel.try(&.close)
          end

          # 只发不等：响应帧会因没有等待者被丢弃。用于必须由审批链阻塞的服务端
          # 命令（`processes.terminate`）——主循环不能被审批等待卡住，审批卡经
          # `event.approval.requested` 到达，决策走 `approvals.approve`。
          def fire(type : String, payload : Hash(String, JSON::Any) = {} of String => JSON::Any) : Nil
            body = {"type" => JSON::Any.new(type), "id" => JSON::Any.new(Random::Secure.hex(6))}
            payload.each { |key, value| body[key] = value }
            @client.send_frame(body)
          end

          def closed? : Bool
            @events.closed?
          end
        end

        # 视口尺寸（终端可缩放：未显式指定宽高时每个 tick 重新探测）
        #
        # R3：termisu 在唤醒早期可能报 {0,0}，任何非正尺寸都不许进渲染，
        # 保持上一帧尺寸直到拿到有效值。
        class Viewport
          property columns : Int32
          property rows : Int32

          def initialize(@columns : Int32, @rows : Int32, @fixed : Bool)
          end

          def refresh(screen : Backdrop::Screen) : Nil
            return if @fixed
            columns, rows = screen.size
            return if columns <= 0 || rows <= 0
            @columns = columns
            @rows = rows
          end

          def resize(columns : Int32, rows : Int32) : Nil
            return if columns <= 0 || rows <= 0
            @columns = columns
            @rows = rows
          end
        end

        def run(discovery_path : String, stdin : IO = STDIN, stdout : IO = STDOUT,
                width : Int32? = nil, height : Int32? = nil,
                reconcile_interval : Time::Span = RECONCILE_INTERVAL,
                session_key : String? = nil,
                session_keys : Array(String) = [] of String,
                client_timeout : Time::Span = 10.seconds) : Int32
          client = Client.new(discovery_path, client_timeout)
          state = ConsoleState.new
          screen = Backdrop.open_screen(stdin, stdout, width: width, height: height)
          columns, rows = screen.size
          viewport = Viewport.new(width || columns, height || rows,
            !width.nil? && !height.nil?)
          begin
            ack = client.handshake
            if ack.nil?
              stdout.puts "handshake failed"
              return 1
            end
            pump = Pump.new(client)
            pump.request("events.subscribe", timeout: QUERY_TIMEOUT)

            # 预登记目标会话（CLI #270 会把 --session 传进来）：只 touch 会话行，不写 transcript。
            # #571：`sebas tui` 传全部 agent 的会话键，逐个 ensure 后左栏即有多条可对话会话。
            prepare_sessions(pump, state, session_key, session_keys)
            refresh_sessions(pump, state)
            state.select(session_key) if session_key
            load_history(pump, state)
            # 断线/重启后先把待决策审批补回来（提案 §6.1：启动与周期都走 approvals.pending）
            refresh_approvals(pump, state)
            refresh_processes(pump, state)
            refresh_today(pump, state)
            refresh_commitments(pump, state)
            refresh_metrics(pump, state)

            # 输入来源由后端决定：真实终端走 termisu 事件流，注入 IO 走
            # 自带字节解码器（termisu 的 Parser 绑真实 fd，管道上不可用）
            key_events = start_key_reader(screen)
            ticker = start_ticker(reconcile_interval)

            draw(screen, state, viewport.columns, viewport.rows)
            looping = true
            while looping
              looping = step(pump, state, key_events, ticker, screen, viewport)
            end
            0
          ensure
            # alt-screen 由后端还原：真实终端退到原屏且不动 scrollback，
            # 无头后端只 flush（绝不写清屏序列）。
            screen.close
            client.close
          end
        end

        # ---- 事件循环 ----

        # 后端事件流 → 通道；无头后端的 read_event 在 EOF 时返回 nil，真实终端
        # 后端的 read_event 只返回事件（EOF 由 termisu 关闭时抛错再落到 rescue）
        private def start_key_reader(screen : Backdrop::Screen) : Channel(Backdrop::ScreenEvent?)
          channel = Channel(Backdrop::ScreenEvent?).new(64)
          spawn do
            loop do
              event = screen.read_event
              if event.nil?
                channel.send(nil)
                break
              end
              channel.send(event)
            end
          rescue ::Exception
            channel.send(nil)
          end
          channel
        end

        private def start_ticker(interval : Time::Span) : Channel(Nil)
          ticker = Channel(Nil).new(1)
          spawn do
            loop do
              sleep interval
              select
              when ticker.send(nil)
              else
              end
            end
          end
          ticker
        end

        # 一轮 select：事件帧 / 键事件 / 周期 tick。返回 false 表示退出。
        private def step(pump : Pump, state : ConsoleState, keys : Channel(Backdrop::ScreenEvent?),
                         ticker : Channel(Nil), screen : Backdrop::Screen, viewport : Viewport) : Bool
          select
          when frame = pump.events.receive?
            return false if frame.nil?
            case handle_event(state, frame)
            when :gap
              # 游标断档说明事件可能丢过：指标与进程表都按快照对账一次
              reconcile(pump, state)
              refresh_metrics(pump, state, force: true)
              refresh_processes(pump, state)
            when :refresh
              refresh_sessions(pump, state)
              load_history(pump, state) if state.archived?
            end
            draw(screen, state, viewport.columns, viewport.rows)
            true
          when event = keys.receive?
            return false if event.nil?
            if resize = event.as?(Backdrop::ResizeEvent)
              # 缩放由后端报上来（termisu 的 SIGWINCH/TIOCGWINSZ，Windows 走
              # 控制台缓冲区查询），不再每 tick 去问终端要尺寸
              viewport.resize(resize.columns, resize.rows)
              draw(screen, state, viewport.columns, viewport.rows)
              return true
            end
            looping = apply_input(event, pump, state, screen, viewport)
            refresh_metrics(pump, state) if looping
            draw(screen, state, viewport.columns, viewport.rows) if looping
            looping
          when ticker.receive
            viewport.refresh(screen)
            refresh_sessions(pump, state)
            refresh_approvals(pump, state)
            refresh_today(pump, state)       # 30 秒节流，见 TODAY_REFRESH_INTERVAL
            refresh_commitments(pump, state) # 同一套节流，见 COMMITMENTS_REFRESH_INTERVAL
            refresh_processes(pump, state)   # 5 秒对账：事件丢帧后靠快照收敛
            reconcile(pump, state)
            draw(screen, state, viewport.columns, viewport.rows)
            true
          end
        end

        # ---- 数据加载 ----

        # 左栏三分区（M6.7-WP4 #413）：分区由 sessions.list 的 status/kind 过滤直接表达，
        # 与库口径（archived / fork_child / active+dormant）一致，不在客户端猜状态。
        private def refresh_sessions(pump : Pump, state : ConsoleState) : Nil
          entries = [] of SessionEntry
          entries.concat(list_sessions(pump, "active", "!fork_child", SessionSection::Active, "active"))
          entries.concat(list_sessions(pump, "dormant", "!fork_child", SessionSection::Active, "dormant"))
          entries.concat(list_sessions(pump, "active", "fork_child", SessionSection::Fork, "active"))
          entries.concat(list_sessions(pump, "archived", nil, SessionSection::Archived, "archived"))
          state.sessions = entries
          refresh_agents(pump, state)
        end

        # 指标快照对账（M7.5-WP4 #454）：切会话、丢帧与重连后各拉一次。
        # 同一会话不重复请求；快照落地时按 `last_request_id` 去重，不会回退新值。
        private def refresh_metrics(pump : Pump, state : ConsoleState, force : Bool = false) : Nil
          key = state.selected_key
          if key.nil?
            state.metrics_session = nil
            return
          end
          return if !force && state.metrics_session == key
          state.metrics_session = key
          payload = {"session_key" => JSON::Any.new(key)}
          response = pump.request("llm.metrics.snapshot", payload: payload, timeout: QUERY_TIMEOUT)
          return unless response.try(&.["ok"]?).try(&.as_bool?) == true
          snapshot = response.try(&.["payload"]?).try(&.as_h?)
          state.metrics.apply_snapshot(snapshot) if snapshot
        end

        # 左栏 Agent 主数据（M7.3-WP2 #430）：`agents.list` 给身份，`sessions.list`
        # 的 entries 只用来算聚合状态与最近活跃。两条查询互不阻塞失败：
        # 任一失败都保留上一次的列表，不让左栏凭空清空。
        private def refresh_agents(pump : Pump, state : ConsoleState) : Nil
          agents = list_agents(pump)
          return if agents.nil?
          rows = session_rows(pump)
          state.agents = AgentRoster.entries(agents, rows)
        end

        # 进程登记表快照（M8.5-WP5 #591）：启动与每 5 秒对账各拉一次。
        # 失败保留旧数据（与 today/commitments 同一口径）；`processes.list` 要 token，
        # 走的是已鉴权的 IPC 通道，不另开匿名路径。
        private def refresh_processes(pump : Pump, state : ConsoleState) : Nil
          response = pump.request("processes.list", timeout: QUERY_TIMEOUT)
          return unless response.try(&.["ok"]?).try(&.as_bool?) == true
          state.apply_process_list(response.try(&.["payload"]?))
        end

        # Today Tab 数据（#432）：`today.view` 一份回执就是整页。失败时保留上一次
        # 数据并把服务端原话写状态行——顶部「最后更新于 N 秒前」会自然变旧，
        # 不会让人把旧数据当新数据。
        private def refresh_today(pump : Pump, state : ConsoleState, force : Bool = false) : Nil
          return if !force && state.today.fresh?(Time.utc, TODAY_REFRESH_INTERVAL)
          response = pump.request("today.view", timeout: QUERY_TIMEOUT)
          if response.try(&.["ok"]?).try(&.as_bool?) == true
            state.today = TodayData.parse(response.try(&.["payload"]))
          else
            message = response.try(&.["error"]?).try(&.as_s?) || "today.view 无响应"
            state.status = "Today 刷新失败：#{message}"
          end
        end

        # Commitments 列表（#433）：与 Today 同一套节流口径，失败保留旧数据——
        # 列表突然清空比显示 30 秒前的数据更误导人。
        private def refresh_commitments(pump : Pump, state : ConsoleState, force : Bool = false) : Nil
          return if !force && state.commitments.fresh?(Time.utc, COMMITMENTS_REFRESH_INTERVAL)
          response = pump.request("commitments.list", timeout: QUERY_TIMEOUT)
          if response.try(&.["ok"]?).try(&.as_bool?) == true
            state.commitments = CommitmentsData.parse(response.try(&.["payload"]))
            refresh_projection_annotation(pump, state)
          else
            message = response.try(&.["error"]?).try(&.as_s?) || "commitments.list 无响应"
            state.status = "Commitments 刷新失败：#{message}"
          end
        end

        # 投影批次的验证标注（#637）：只取一条列表，把「实验/未验证」的文案放进状态行。
        # 读命令失败不改变已有标注——宁可保留旧可见性，也不静默抹掉警告。
        private def refresh_projection_annotation(pump : Pump, state : ConsoleState) : Nil
          response = pump.request("projections.list", {"limit" => ::JSON::Any.new(1_i64)}, timeout: QUERY_TIMEOUT)
          return unless response.try(&.["ok"]?).try(&.as_bool?) == true
          batches = response.try(&.["payload"]?).try(&.["batches"]?).try(&.as_a?)
          return if batches.nil?
          state.projection_annotation = batches.each do |batch|
            verification = batch["verification"]?
            next unless verification.try(&.["experimental"]?).try(&.as_bool?) == true
            return verification.try(&.["label"]?).try(&.as_s?)
          end
          state.projection_annotation = nil
        end

        # Enter → 一次抓齐详情四段：头部行、最近检查、最近投递、WorkSession 关联。
        # 任一段失败就整体不开详情（半截详情比「加载失败」更容易误导）。
        private def open_commitment(pump : Pump, state : ConsoleState) : Symbol
          item = state.selected_commitment
          return :none if item.nil?
          detail = fetch_commitment_detail(pump, state, item)
          return :none if detail.nil?
          state.open_commitment(detail)
          :none
        end

        private def fetch_commitment_detail(pump : Pump, state : ConsoleState,
                                            item : CommitmentItem) : CommitmentDetail?
          head = pump.request("commitments.get", {"id" => ::JSON::Any.new(item.id)}, timeout: QUERY_TIMEOUT)
          unless head.try(&.["ok"]?).try(&.as_bool?) == true
            state.status = "承诺详情加载失败：#{head.try(&.["error"]?).try(&.as_s?) || "commitments.get 无响应"}"
            return
          end
          row = head.try(&.["payload"]?).try(&.["commitment"]?)
          return if row.nil?
          checkpoints = fetch_checkpoints(pump, item.id)
          deliveries = fetch_deliveries(pump, item.id)
          # today.view 的 work_sessions 是 TodayProjection 形状，详情要的是
          # WorkSessionLink（字段名一致，语义也一致：计划窗口 + 实际窗口）。
          work_sessions = state.today.work_sessions
            .select { |session| session.commitment_id == item.id }
            .map { |session| WorkSessionLink.new(session.commitment_id, session.planned_window, session.actual) }
          CommitmentDetail.new(
            item: CommitmentsData.item_from(row),
            checkpoints: checkpoints,
            deliveries: deliveries,
            work_sessions: work_sessions,
          )
        end

        private def fetch_checkpoints(pump : Pump, id : String) : Array(CheckpointItem)
          response = pump.request("checkpoints.list", {"commitment_id" => ::JSON::Any.new(id)}, timeout: QUERY_TIMEOUT)
          return [] of CheckpointItem unless response.try(&.["ok"]?).try(&.as_bool?) == true
          rows = response.try(&.["payload"]?).try(&.["checkpoints"]?).try(&.as_a?) || [] of ::JSON::Any
          CommitmentsData.recent_checkpoints(rows)
        end

        private def fetch_deliveries(pump : Pump, id : String) : Array(DeliveryItem)
          response = pump.request("deliveries.list", {"commitment_id" => ::JSON::Any.new(id)}, timeout: QUERY_TIMEOUT)
          return [] of DeliveryItem unless response.try(&.["ok"]?).try(&.as_bool?) == true
          rows = response.try(&.["payload"]?).try(&.["deliveries"]?).try(&.as_a?) || [] of ::JSON::Any
          CommitmentsData.recent_deliveries(rows)
        end

        private def list_agents(pump : Pump) : Array(JSON::Any)?
          response = pump.request("agents.list", timeout: QUERY_TIMEOUT)
          response.try(&.["payload"]?).try(&.["agents"]?).try(&.as_a?)
        end

        # 全量会话行（含 archived）：聚合要用到 dormant/archived 才判得出 dormant 档
        private def session_rows(pump : Pump) : Array(AgentSessionRow)
          fields = {"status" => JSON::Any.new("*")} of String => JSON::Any
          response = pump.request("sessions.list", fields, timeout: QUERY_TIMEOUT)
          entries = response.try(&.["payload"]?).try(&.["entries"]?).try(&.as_a?)
          return [] of AgentSessionRow if entries.nil?
          entries.compact_map do |value|
            hash = value.as_h?
            next if hash.nil?
            agent_id = hash["agent_id"]?.try(&.as_s?)
            next if agent_id.nil?
            AgentSessionRow.new(agent_id, hash["status"]?.try(&.as_s?) || "",
              hash["last_active_at"]?.try(&.as_s?) || "")
          end
        end

        private def list_sessions(pump : Pump, status : String, kind : String?,
                                  section : SessionSection, entry_status : String) : Array(SessionEntry)
          fields = {"status" => JSON::Any.new(status)} of String => JSON::Any
          fields["kind"] = JSON::Any.new(kind) if kind
          response = pump.request("sessions.list", fields, timeout: QUERY_TIMEOUT)
          keys = response.try(&.["payload"]?).try(&.["sessions"]?).try(&.as_a?)
          return [] of SessionEntry if keys.nil?
          keys.compact_map do |value|
            key = value.as_s?
            next if key.nil?
            fork = ConsoleState.fork_parts(key)
            # `sessions.list` 只回会话键、没有 last_active_at，这里只能传空串：
            # 排序因此退化成「分区内按会话键升序」，时间倒序待 #525 暴露时间戳。
            SessionEntry.new(key, ConsoleState.label_for(key), kind_of(key), entry_status, "",
              section, fork.try(&.[0]), fork.try(&.[1]))
          end
        end

        # 预登记（#571 零配置默认化）：`agents.list` 是配置真相源，已消失/归档的
        # agent 只跳过该条并在状态行说明，不阻断界面；空列表退回单条 session_key。
        private def prepare_sessions(pump : Pump, state : ConsoleState, select_key : String?,
                                     session_keys : Array(String)) : Nil
          keys = session_keys
          if keys.empty?
            keys = select_key ? [select_key] : [] of String
          end
          return if keys.empty?
          live = live_agent_ids(pump)
          keys.each do |key|
            agent_id = key.split(":")[1]?
            if live && (agent_id.nil? || !live.includes?(agent_id))
              state.status = "会话未预登记：agent #{agent_id || "?"} 不在 agents.list 中"
              next
            end
            ensure_session(pump, state, key)
          end
        end

        # `agents.list` 的 id 集合；查询失败返回 nil（不阻断预登记，由 ensure 自身报错）。
        private def live_agent_ids(pump : Pump) : Array(String)?
          response = pump.request("agents.list", timeout: QUERY_TIMEOUT)
          entries = response.try(&.["payload"]?).try(&.["agents"]?).try(&.as_a?)
          return if entries.nil?
          entries.compact_map { |entry| entry.as_h?.try(&.["id"]?).try(&.as_s?) }
        end

        # `sessions.ensure`：预登记空历史 TUI 会话（只 touch 会话行，不写 transcript、不触发 turn）
        private def ensure_session(pump : Pump, state : ConsoleState, session_key : String) : Nil
          response = pump.request("sessions.ensure", {"session_key" => JSON::Any.new(session_key)},
            timeout: QUERY_TIMEOUT)
          return if response.try(&.["ok"]?).try(&.as_bool?) == true
          message = response.try(&.["error"]?).try(&.as_s?) || "会话预登记失败"
          state.status = message
        end

        private def kind_of(session_key : String) : String
          session_key.includes?(":fork:") ? "fork_child" : "user"
        end

        # 待决策审批全量快照（M6.5-WP6 #269）：移除已不在 pending 的卡片，
        # 把断线期间新增的补进来。
        private def refresh_approvals(pump : Pump, state : ConsoleState) : Nil
          response = pump.request("approvals.pending", timeout: QUERY_TIMEOUT)
          items = response.try(&.["payload"]?).try(&.["pending"]?).try(&.as_a?)
          return if items.nil?
          cards = items.compact_map do |value|
            parsed = value.as_h?
            next if parsed.nil?
            id = parsed["id"]?.try(&.as_s?)
            next if id.nil?
            ApprovalCard.new(id, parsed["tool"]?.try(&.as_s?) || "?",
              parsed["args"]?.try(&.as_s?) || "",
              parsed["run_id"]?.try(&.as_s?) || "",
              parsed["deadline"]?.try(&.as_s?) || "",
              approve_allowed: parsed["deny_only"]?.try(&.as_bool?) != true)
          end
          state.approvals = cards
        end

        # `y`/`n`：决策经 IPC 落到中心（memo + 广播），再从 pending 复核一次
        private def decide_approval(pump : Pump, state : ConsoleState, approved : Bool) : Nil
          card = state.pending_approval
          return if card.nil?
          # 摘要展示不全的请求只能拒绝（契约 §6.1）：批准在此统一挡下，
          # 键盘与鼠标两条入口之外也不会被别的调用方绕过。
          if approved && !card.approve_allowed
            state.status = "#{card.tool} 参数展示不全，仅可拒绝"
            return
          end
          command = approved ? "approvals.approve" : "approvals.deny"
          response = pump.request(command,
            {"id" => JSON::Any.new(card.id), "by" => JSON::Any.new("tui")} of String => JSON::Any,
            timeout: QUERY_TIMEOUT)
          if response.try(&.["ok"]?).try(&.as_bool?) == true
            state.status = approved ? "已批准 #{card.tool}" : "已拒绝 #{card.tool}"
            state.approval_decided(card.id)
          else
            state.status = response.try(&.["error"]?).try(&.as_s?) || "审批提交失败"
          end
          refresh_approvals(pump, state)
        end

        # 全量历史（不带 after_cursor）：首屏最近 HISTORY_LIMIT 条
        private def load_history(pump : Pump, state : ConsoleState) : Nil
          key = state.selected_key
          state.clear_history
          return if key.nil?
          entries = read_entries(pump, key, nil)
          state.load_history(entries.last(HISTORY_LIMIT))
          state.scroll_reset
        end

        # 对账：从当前游标增量拉取，与已有缓冲按 cursor 去重合并
        private def reconcile(pump : Pump, state : ConsoleState) : Nil
          key = state.selected_key
          return if key.nil?
          # 归档会话的 transcript 只做全量回放（服务端对 after_cursor 直接报错），
          # 所以归档后不再增量对账，只在缓冲为空时补一次全量。
          if state.archived?
            state.apply_reconcile(read_entries(pump, key, nil)) if state.entries.empty?
            return
          end
          entries = read_entries(pump, key, state.cursor.zero? ? nil : state.cursor)
          state.apply_reconcile(entries)
        end

        private def read_entries(pump : Pump, session_key : String,
                                 after_cursor : Int64?) : Array(TranscriptEntry)
          fields = {"session_key" => JSON::Any.new(session_key)} of String => JSON::Any
          fields["after_cursor"] = JSON::Any.new(after_cursor) if after_cursor
          response = pump.request("sessions.read", fields, timeout: QUERY_TIMEOUT)
          raw_entries = response.try(&.["payload"]?).try(&.["entries"]?).try(&.as_a?)
          return [] of TranscriptEntry if raw_entries.nil?
          raw_entries.compact_map do |value|
            text = value.as_s?
            next if text.nil?
            parsed = JSON.parse(text).as_h?
            next if parsed.nil?
            TranscriptEntry.new(parsed["cursor"]?.try(&.as_i64?) || 0_i64,
              parsed["role"]?.try(&.as_s?) || "agent",
              parsed["content"]?.try(&.as_s?) || "")
          end
        end

        # ---- 事件 ----

        private def handle_event(state : ConsoleState, frame : Frame) : Symbol
          type = payload_text(frame, "type") || ""
          payload = frame["payload"]?.try(&.as_h?) || {} of String => JSON::Any
          dispatch_event(state, type, payload, frame)
        rescue ::Exception
          :none
        end

        private def dispatch_event(state : ConsoleState, type : String,
                                   payload : Hash(String, JSON::Any), frame : Frame) : Symbol
          # 进程登记事件（M8.5-WP5 #591）：增量维护，不整表重拉
          return handle_process_event(state, type, frame) if type.starts_with?("event.process.")
          # 实时指标（M7.5-WP4 #454）：只折进状态，不改状态行也不进事件尾栏
          return handle_llm_event(state, type, payload) if type.starts_with?("event.llm.request.")
          case type
          when "event.transcript.appended"
            session_key = payload_text(payload, "session_key") || ""
            state.apply_appended(session_key, payload).gap? ? :gap : :none
          when "event.approval.requested"
            apply_approval_requested(state, payload)
          when "event.session.archived"
            apply_archive_event(state, payload)
          else
            if type == "event.approval.decided"
              id = payload_text(payload, "id")
              state.approval_decided(id) if id
            end
            apply_status_event(state, type, payload)
            :none
          end
        end

        private def handle_llm_event(state : ConsoleState, type : String,
                                     payload : Hash(String, JSON::Any)) : Symbol
          state.metrics.apply(type, payload)
          :none
        end

        private def handle_process_event(state : ConsoleState, type : String, frame : Frame) : Symbol
          payload = frame["payload"]?
          if type == "event.process.started"
            state.process_started(payload)
          else
            state.process_exited(payload)
          end
          :none
        end

        private def apply_approval_requested(state : ConsoleState, payload : Frame) : Symbol
          state.approval_requested(payload)
          state.status = "审批请求：#{payload_text(payload, "tool") || "?"}"
          :none
        end

        # 归档事件（M6.7-WP4 #413）：立刻重排分区，选中项转只读；
        # 已输入的内容保留在输入框里（不清空），但不可再发送。
        private def apply_archive_event(state : ConsoleState, payload : Frame) : Symbol
          session_key = payload_text(payload, "session_key")
          return :none unless session_key
          state.mark_archived(session_key, payload_text(payload, "reason") || "archived",
            payload_text(payload, "archived_path"))
          state.status = "会话已归档：#{session_key}"
          :refresh
        end

        # 非 transcript 事件只更新状态行（审批、入站终态），其余进事件尾栏
        private def apply_status_event(state : ConsoleState, type : String,
                                       payload : Hash(String, JSON::Any)) : Nil
          case type
          when "event.tui.admission"
            state.status = "提交终态：#{payload_text(payload, "status") || "?"}"
          when "event.tui.output"
            state.status = "已发送"
          when "event.approval.requested"
            state.status = "审批请求：#{payload_text(payload, "tool") || "?"}"
          when "event.approval.decided"
            approved = payload["approved"]?.try(&.as_bool?)
            state.status = "审批结果：#{approved ? "通过" : "拒绝"}"
          else
            state.push_event(type)
          end
        end

        private def payload_text(source : Hash(String, JSON::Any), key : String) : String?
          source[key]?.try(&.as_s?)
        end

        # ---- 键位 ----

        private def handle_key(event : Backdrop::KeyEvent, state : ConsoleState) : Symbol
          # 模态优先（提案 §6.1：审批卡片与输入框焦点竞争，模态时输入框禁用）
          return handle_modal_key(event, state) if state.modal?
          # 向导（#434）与日终表单同级：打开期间字符进向导草稿
          return handle_wizard_key(event, state) if state.wizard_open?
          # 日终表单次之（#432）：打开期间字符进表单草稿，不进对话输入框
          return handle_dayend_key(event, state) if state.dayend_open?
          # 元数据编辑（#431）独占按键：此时字符进草稿，不进对话输入框
          return handle_agent_edit_key(event, state) if state.agent_editing?
          # 进程分区（#591）：确认态优先于焦点导航；焦点态先处理自己的键，
          # 其余键落回既有的会话/Tab 处理，不改三 Tab 信息架构。
          return handle_process_confirm_key(event, state) if state.process_confirm?
          return handle_process_key(event, state) if state.process_focus?
          # Commitments Tab（#433）多一层「详情屏 / 过滤栏」，单独分派
          return handle_commitment_tab_key(event, state) if state.tab.commitments?
          handle_session_key(event, state)
        end

        # Commitments Tab 的按键：Enter 应用过滤或开详情、Esc 逐层退出、
        # ←→ 在过滤栏里换项，其余键与对话页一致。
        private def handle_commitment_tab_key(event : Backdrop::KeyEvent, state : ConsoleState) : Symbol
          case event.key
          when Backdrop::Key::Char
            handle_char_key(event, state)
          when Backdrop::Key::Enter
            handle_commitment_enter(state)
          when Backdrop::Key::Escape, Backdrop::Key::CtrlC
            leave_commitment_layer(state)
          when Backdrop::Key::Backspace, Backdrop::Key::Delete, Backdrop::Key::Left,
               Backdrop::Key::Right, Backdrop::Key::Home, Backdrop::Key::End
            handle_commitment_edit_key(event.key, state)
          else
            handle_view_key(event.key, state)
          end
        end

        # Enter：过滤栏里是「应用」，空输入且不在详情里是「开详情」，否则走提交。
        private def handle_commitment_enter(state : ConsoleState) : Symbol
          return :apply_filter if state.filter_editing?
          if state.input.strip.empty? && !state.commitment_detail_open?
            return :open_commitment
          end
          handle_enter(state)
        end

        # Esc：详情屏 → 过滤栏 → 清空输入，逐层退出。
        private def leave_commitment_layer(state : ConsoleState) : Symbol
          if state.commitment_detail_open?
            state.close_commitment
          elsif state.filter_editing?
            state.cancel_filter
          else
            state.clear_input
          end
          :none
        end

        # 过滤栏编辑态里 ←→ 换过滤项，其余编辑键仍归输入框。
        private def handle_commitment_edit_key(kind : Backdrop::Key, state : ConsoleState) : Symbol
          if state.filter_editing? && (kind.left? || kind.right?)
            state.move_filter(kind.left? ? -1 : 1)
            :none
          else
            handle_edit_key(kind, state)
          end
        end

        # 输入框提交路径（Enter 的共用尾部）：只读要说明原因、空内容不发请求。
        private def handle_enter(state : ConsoleState) : Symbol
          # 只读会话里按 Enter 必须给出原因（否则用户分不清「没反应」与「被拦住」）；
          # 输入内容不丢弃，切到可写会话后还能继续编辑。
          if state.readonly?
            state.status = state.readonly_reason || "只读：当前会话不接受输入"
            :none
          elsif state.input.strip.empty?
            :none
          else
            :submit
          end
        end

        # 对话页（Agent / Today）的按键：与 Commitments 共用的部分走同一批 helper。
        private def handle_session_key(event : Backdrop::KeyEvent, state : ConsoleState) : Symbol
          case event.key
          when Backdrop::Key::Char
            handle_char_key(event, state)
          when Backdrop::Key::Enter
            handle_enter(state)
          when Backdrop::Key::Escape, Backdrop::Key::CtrlC
            state.clear_input
            :none
          when Backdrop::Key::Backspace, Backdrop::Key::Delete, Backdrop::Key::Left,
               Backdrop::Key::Right, Backdrop::Key::Home, Backdrop::Key::End
            handle_edit_key(event.key, state)
          else
            handle_view_key(event.key, state)
          end
        end

        # 模态键位：y 批准 / n 拒绝 / Esc 或 Ctrl-C 稍后决策 / ↑↓ 换一张 / 其余忽略
        private def handle_modal_key(event : Backdrop::KeyEvent, state : ConsoleState) : Symbol
          case event.key
          when Backdrop::Key::Char
            handle_modal_char(event.char, state)
          when Backdrop::Key::Escape, Backdrop::Key::CtrlC
            state.dismiss_approval
            state.status = "审批稍后决策"
            :none
          when Backdrop::Key::Up
            state.select_approval(-1)
            :none
          when Backdrop::Key::Down
            state.select_approval(1)
            :none
          else
            :none
          end
        end

        private def handle_modal_char(char : Char?, state : ConsoleState) : Symbol
          case char
          when 'y', 'Y'
            # 摘要展示不全的请求只能拒绝：y 在卡片不可批准时按无效键处理。
            state.pending_approval.try(&.approve_allowed) ? :approve : :none
          when 'n', 'N' then :deny
          else
            :none
          end
        end

        private def handle_char_key(event : Backdrop::KeyEvent, state : ConsoleState) : Symbol
          char = event.char
          return :none if char.nil?
          # `/`（#433）：Commitments Tab 且输入框为空时打开过滤栏
          if char == '/' && state.tab.commitments? && !state.commitment_detail_open? && state.input.empty?
            state.open_filter
            return :none
          end
          # 输入框为空时单按 q 退出；只读会话也要能退出（否则 raw 模式下没有别的出口）。
          # 草稿非空时先 Ctrl-C 清空再按 q——只读会话不允许改输入框，清空是唯一保留的操作。
          return :quit if char == 'q' && state.input.empty?
          unless state.input_editable?
            state.status = state.readonly_reason || READONLY_HINT
            return :none
          end
          state.insert_text(char.to_s)
          :none
        end

        private def handle_edit_key(kind : Backdrop::Key, state : ConsoleState) : Symbol
          unless state.input_editable?
            state.status = state.readonly_reason || READONLY_HINT
            return :none
          end
          case kind
          when Backdrop::Key::Backspace then state.backspace
          when Backdrop::Key::Delete    then state.delete_forward
          when Backdrop::Key::Left      then state.move_caret(-1)
          when Backdrop::Key::Right     then state.move_caret(1)
          when Backdrop::Key::Home      then state.caret_home
          else                               state.caret_end
          end
          :none
        end

        # 三 Tab 循环（#430）：只动顶层 tab，各 Tab 内部状态与草稿都留在 state 里
        private def cycle_tab(state : ConsoleState) : Symbol
          state.cycle_tab
          state.status = "Tab：#{state.tab.title}（Ctrl-T 切换）"
          :none
        end

        # New Agent 向导（M7.3-WP6 #434）：Ctrl-N 的两步流程。Esc 逐层退出，
        # Enter 先推进/提交，Tab 在展开后换字段（收起时第一次 Tab 即展开）。
        private def handle_wizard_key(event : Backdrop::KeyEvent, state : ConsoleState) : Symbol
          wizard = state.wizard
          return :none if wizard.nil?
          case event.key
          when Backdrop::Key::Escape, Backdrop::Key::CtrlC
            wizard.identity_step? ? wizard.back_step : state.cancel_wizard
            :none
          when Backdrop::Key::Up, Backdrop::Key::Down
            wizard.move(event.key.up? ? -1 : 1)
            :none
          when Backdrop::Key::Tab
            wizard.move_focus(1)
            :none
          when Backdrop::Key::Backspace
            wizard.backspace
            :none
          when Backdrop::Key::Enter
            if wizard.identity_step?
              :submit_wizard
            else
              wizard.next_step
              :none
            end
          when Backdrop::Key::Char
            char = event.char
            wizard.insert(char) if char
            :none
          else
            :none
          end
        end

        private def handle_view_key(kind : Backdrop::Key, state : ConsoleState) : Symbol
          case kind
          when Backdrop::Key::Up, Backdrop::Key::Down
            move_cursor(state, kind.up? ? -1 : 1)
          when Backdrop::Key::PageUp, Backdrop::Key::PageDown
            state.scroll_by(kind.page_up? ? PAGE_LINES : -PAGE_LINES)
            :none
          when Backdrop::Key::Tab
            state.toggle_list
            :none
          when Backdrop::Key::CtrlE                       then ctrl_e(state)
          when Backdrop::Key::CtrlT                       then cycle_tab(state)
          when Backdrop::Key::CtrlA                       then toggle_archived(state)
          when Backdrop::Key::CtrlN                       then :open_wizard
          when Backdrop::Key::CtrlP, Backdrop::Key::CtrlU then ctrl_process_key(state, kind)
          when Backdrop::Key::CtrlD, Backdrop::Key::CtrlR, Backdrop::Key::CtrlL
            ctrl_day(state, kind)
          else :none
          end
        end

        # Ctrl-P 进程分区开关（#591）、Ctrl-U 分身回上游（#413 让位后迁移）
        private def ctrl_process_key(state : ConsoleState, kind : Backdrop::Key) : Symbol
          if kind.ctrl_p?
            state.toggle_processes
            :none
          else
            jump_upstream(state)
          end
        end

        # Ctrl-L（#454）：折叠/展开指标详情。没有选中会话时只提示，不臆造数据。
        private def toggle_metrics(state : ConsoleState) : Symbol
          metrics = state.current_metrics
          if metrics.nil?
            state.status = "指标详情需要先选中会话"
            return :none
          end
          metrics.toggle_expanded
          :none
        end

        # Today 的两个 Ctrl 键共用一个分支（CyclomaticComplexity 预算内）
        private def ctrl_day(state : ConsoleState, kind : Backdrop::Key) : Symbol
          return toggle_metrics(state) if kind.ctrl_l?
          if kind.ctrl_r?
            # Ctrl-R 刷新当前 Tab 的数据源（Today 与 Commitments 各一条读路径）
            return state.tab.commitments? ? :refresh_commitments : :refresh_today
          end
          ctrl_d(state)
        end

        # Ctrl-D（#432）：Today Tab 打开日终四操作；其余 Tab 只提示，不假装有操作。
        private def ctrl_d(state : ConsoleState) : Symbol
          unless state.tab.today?
            state.status = "日终操作只在 Today Tab（Ctrl-T 切换）"
            return :none
          end
          unless state.begin_dayend
            reason = state.pending_approval ? "先处理待决策审批" : "今天没有可操作的条目"
            state.status = reason
            return :none
          end
          state.status = "日终：c 完成 · r 改期 · n 缩范围 · t 退 Inbox · Enter 提交 · Esc 取消"
          :none
        end

        # Ctrl-R 走 `:refresh_today` 符号（在 apply_key 里立即刷新，绕过 30 秒节流）

        # Ctrl-E（#431）：Agent Tab 进元数据编辑，其余 Tab 仍是事件尾栏开关
        private def ctrl_e(state : ConsoleState) : Symbol
          if state.tab.agent? && !state.agents.empty?
            return begin_agent_edit(state)
          end
          state.toggle_events
          :none
        end

        private def begin_agent_edit(state : ConsoleState) : Symbol
          unless state.begin_agent_edit
            state.status = "没有可编辑的 Agent"
            return :none
          end
          state.status = "编辑元数据：↑↓ 换字段 · Enter 保存 · Esc 取消"
          :none
        end

        # 编辑模式的键位：字符/Backspace 改草稿，↑↓ 换字段，Enter 提交，Esc 取消。
        # 这里不碰会话选择——编辑期间 ↑↓ 属于表单，不属于左栏。
        private def handle_agent_edit_key(event : Backdrop::KeyEvent, state : ConsoleState) : Symbol
          editor = state.agent_editor
          return :none if editor.nil?
          case event.key
          when Backdrop::Key::Up
            editor.move_focus(-1)
            :none
          when Backdrop::Key::Down
            editor.move_focus(1)
            :none
          when Backdrop::Key::Enter
            :save_agent
          when Backdrop::Key::Escape, Backdrop::Key::CtrlC
            state.cancel_agent_edit
            state.status = "已取消编辑"
            :none
          when Backdrop::Key::Backspace
            editor.backspace
            :none
          when Backdrop::Key::Char
            char = event.char
            editor.insert(char.to_s) if char
            :none
          else
            :none
          end
        end

        # 日终表单键位（#432）：c/r/n/t 选操作，↑↓/Tab 换字段，Backspace 删字符，
        # Enter 提交，Esc 取消。校验失败与服务端拒绝都落到表单错误行，表单不关。
        private def handle_dayend_key(event : Backdrop::KeyEvent, state : ConsoleState) : Symbol
          form = state.dayend
          return :none if form.nil?
          case event.key
          when Backdrop::Key::Escape, Backdrop::Key::CtrlC
            state.cancel_dayend
            state.status = "已取消日终操作"
            :none
          when Backdrop::Key::Up
            form.move_focus(-1)
            :none
          when Backdrop::Key::Down, Backdrop::Key::Tab
            form.move_focus(1)
            :none
          when Backdrop::Key::Enter
            :submit_dayend
          when Backdrop::Key::Backspace, Backdrop::Key::Delete
            form.backspace
            :none
          when Backdrop::Key::Char
            char = event.char
            if char
              form.focus.op? ? form.press(char) : form.insert(char.to_s)
            end
            :none
          else
            :none
          end
        end

        # 提交日终操作：先客户端校验；服务端拒绝（409 overdue / due_wall 等）原话
        # 进表单错误行——不吞错，也不把「没成功」显示成成功。
        private def submit_dayend(pump : Pump, state : ConsoleState) : Nil
          form = state.dayend
          return if form.nil?
          if message = form.validate
            form.error = message
            state.status = "日终操作未提交：#{message}"
            return
          end
          response = pump.request("today.dayend", form.params, timeout: QUERY_TIMEOUT)
          if response.try(&.["ok"]?).try(&.as_bool?) == true
            label = form.op.label
            state.finish_dayend
            state.status = "日终操作已提交：#{label}"
            refresh_today(pump, state, force: true)
            refresh_sessions(pump, state)
          else
            message = response.try(&.["error"]?).try(&.as_s?) || "日终操作失败"
            form.error = message
            state.status = "日终操作失败：#{message}"
          end
        end

        # 保存：只提交改过的字段（`agents.update` 是部分更新）。失败留在编辑态，
        # 把服务端原话放进状态行并记到草稿上——用户不会以为已经写进配置。
        # New Agent 向导（#434）：模板目录来自 `templates.list`（读命令，匿名可用）。
        # 取不到就不开向导——空列表会让用户以为「系统没有模板」而不是「查询失败」。
        private def open_agent_wizard(pump : Pump, state : ConsoleState) : Nil
          response = pump.request("templates.list", timeout: QUERY_TIMEOUT)
          unless response.try(&.["ok"]?).try(&.as_bool?)
            message = response.try(&.["error"]?).try(&.as_s?) || "templates.list 无响应"
            state.status = "New Agent 向导不可用：#{message}"
            return
          end
          templates = response.try(&.["payload"]).try(&.["templates"]).try(&.as_a?)
            .try(&.compact_map(&.as_s?)) || [] of String
          state.open_wizard(templates)
          state.status = "New Agent 向导：选择模板（Enter 下一步 · Esc 取消）"
        end

        # 提交：本地校验（语法/长度/冲突）先过，再发 `agents.create`。
        # 服务端失败时错误留在向导里、草稿不丢；成功才关向导、刷新并选中新 Agent。
        private def submit_wizard(pump : Pump, state : ConsoleState) : Nil
          wizard = state.wizard
          return if wizard.nil?
          unless wizard.validate(state.agents)
            state.status = wizard.error || "校验未通过"
            return
          end
          template = wizard.template || ""
          agent_id = wizard.id_value
          response = pump.request("agents.create", wizard.params, timeout: QUERY_TIMEOUT)
          if response.try(&.["ok"]?).try(&.as_bool?) == true
            refresh_agents(pump, state)
            state.finish_wizard(agent_id)
            state.status = "已创建 Agent：#{agent_id}（模板 #{template}）"
            refresh_sessions(pump, state)
          else
            message = response.try(&.["error"]?).try(&.as_s?) || "创建失败"
            wizard.report_error(message)
            state.status = "创建失败：#{message}"
          end
        end

        private def save_agent(pump : Pump, state : ConsoleState) : Nil
          editor = state.agent_editor
          return if editor.nil?
          patch = editor.patch
          if patch.nil?
            state.cancel_agent_edit
            state.status = "没有改动，已退出编辑"
            return
          end
          fields = {
            "agent_id" => JSON::Any.new(editor.agent_id),
            "patch"    => JSON::Any.new(patch),
          } of String => JSON::Any
          response = pump.request("agents.update", fields, timeout: QUERY_TIMEOUT)
          if response.try(&.["ok"]?).try(&.as_bool?) == true
            changed = changed_fields(response)
            state.finish_agent_edit(changed)
            state.status = changed.empty? ? "已保存（无字段变化）" : "已保存 #{changed.join(", ")}"
            refresh_agents(pump, state)
          else
            message = response.try(&.["error"]?).try(&.as_s?) || "保存失败"
            editor.error = message
            state.status = "保存失败：#{message}"
          end
        end

        private def changed_fields(response : Frame?) : Array(String)
          list = response.try(&.["payload"]?).try(&.["changed"]?).try(&.as_a?)
          return [] of String if list.nil?
          list.compact_map(&.as_s?)
        end

        private def toggle_archived(state : ConsoleState) : Symbol
          state.toggle_archived
          state.ensure_visible_selection
          state.status = state.archived_collapsed? ? "归档分区已折叠" : "归档分区已展开"
          :none
        end

        # ↑↓ 在左栏移动：Agent Tab 走 Agent 列表（#430），换 Agent 时把选中会话
        # 切到它最近的一条（#431），否则主区对话流会停在上一个 Agent 上。
        private def move_cursor(state : ConsoleState, delta : Int32) : Symbol
          # Commitments Tab：↑↓ 走列表选区；详情屏里不动（Esc 返回列表）
          if state.tab.commitments?
            return :none if state.commitment_detail_open?
            state.move_commitment(delta)
            return :none
          end
          # Today Tab：↑↓ 走六段视图的选区（当前/下一固定/今日任务/Inbox）
          if state.tab.today?
            state.move_today(delta)
            item = state.selected_today_item
            state.status = item ? "日终对象：#{item.outcome}" : "Today 没有可操作条目"
            return :none
          end
          if state.tab.agent?
            state.move_agent(delta)
            agent = state.selected_agent
            return :none if agent.nil?
            state.status = "Agent：#{agent.agent_id}（#{agent.status.label}）"
            return adopt_agent_session(state) ? :switch_session : :none
          end
          state.move_selection(delta)
          :switch_session
        end

        # Ctrl-P（#413）：分身的父会话键没有暴露给客户端，
        # 退到「最近一次选中的非分身会话」；已在非分身会话上时无动作。
        private def jump_upstream(state : ConsoleState) : Symbol
          return :none unless state.fork_running?
          upstream = state.upstream_key
          if upstream && state.select(upstream)
            state.status = "已回到上游会话 #{upstream}"
            return :switch_session
          end
          state.status = "没有可回退的上游会话（服务端未向客户端暴露父会话键）"
          :none
        end

        # 终止确认（#591）：y/Enter 才发 `processes.terminate`；n/Esc 只取消。
        private def handle_process_confirm_key(event : Backdrop::KeyEvent, state : ConsoleState) : Symbol
          case event.key
          when Backdrop::Key::Char
            case event.char
            when 'y', 'Y' then :process_terminate
            when 'n', 'N'
              state.cancel_process_terminate
              :none
            else :none
            end
          when Backdrop::Key::Escape, Backdrop::Key::CtrlC
            state.cancel_process_terminate
            :none
          else :none
          end
        end

        # 进程分区焦点态（#591）：↑↓ 选择、t 进确认、Esc 退出焦点、Ctrl-P 收起；
        # 其余键落回会话处理，输入框仍可编辑。
        private def handle_process_key(event : Backdrop::KeyEvent, state : ConsoleState) : Symbol
          case event.key
          when Backdrop::Key::Up
            state.move_process(-1)
            :none
          when Backdrop::Key::Down
            state.move_process(1)
            :none
          when Backdrop::Key::Escape
            state.release_process_focus
            :none
          when Backdrop::Key::CtrlP
            state.toggle_processes
            :none
          when Backdrop::Key::Char
            if event.char.try(&.downcase) == 't'
              state.status = "没有选中进程" unless state.begin_process_terminate
              return :none
            end
            handle_session_key(event, state)
          else
            handle_session_key(event, state)
          end
        end

        # ---- 发送 ----

        private def submit(pump : Pump, state : ConsoleState) : Nil
          # 归档 / 运行中分身 / 非 TUI 渠道：客户端先拦，服务端另有只读校验（双防线）。
          # 拦下时不清空输入框，用户切到可写会话后还能继续编辑。
          if reason = state.readonly_reason
            state.status = reason
            return
          end
          content = state.submit
          return if content.nil?
          session_key = state.selected_key
          peer = state.selected_peer
          if session_key.nil? || peer.nil?
            state.status = "只读：不能从 TUI 向其他渠道会话发言"
            return
          end
          submission_id = "tui-#{Random::Secure.hex(4)}"
          fields = {
            "client_submission_id" => JSON::Any.new(submission_id),
            "session_key"          => JSON::Any.new(session_key),
            "peer"                 => JSON::Any.new(peer),
            "content"              => JSON::Any.new(content),
          } of String => JSON::Any
          response = pump.request("tui.input", fields, timeout: QUERY_TIMEOUT)
          if response.try(&.["ok"]?).try(&.as_bool?) == true
            state.status = "已发送 #{submission_id}"
          else
            message = response.try(&.["error"]?).try(&.as_s?) || "发送失败"
            state.status = message
          end
        end

        # ---- 渲染 ----

        private def draw(screen : Backdrop::Screen, state : ConsoleState,
                         width : Int32, height : Int32) : Nil
          rows = Render.rich(state, width, height)
          screen.draw(rows, Render.cursor_position(state, width, height))
        rescue ::Exception
          nil
        end
      end
    end
  end
end
