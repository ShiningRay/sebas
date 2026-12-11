require "digest/sha1"
require "json"
require "../../log"

# 审批节点（M2-WP4，design.md §7.5）：
# pending → approved / denied / timeout；超时即拒（fail-closed，默认 300s，注入时钟可测）；
# 无人值守（cron/webhook/事件触发）默认 deny；hardline blocklist 在一切模式之上不可 override；
# 审批模式 manual/smart/off；决策 memo first-write-wins（§7.3 决策级）。
module Sebas
  module Orchestration
    module Approvals
      # 注入时钟（§14 M2 验收第 2 条：注入时钟快进实测超时 deny）
      @@clock : -> Time = -> { Time.utc }

      def self.clock=(proc : -> Time) : Nil
        @@clock = proc
      end

      def self.now : Time
        @@clock.call
      end

      # 审批卡展示上限与截断标记（契约 command-execution.md §6.1）：
      # 摘要超长时管理面不完整展示，此时**只允许拒绝**——批准入口必须收起，
      # 否则操作员是在看不到完整命令行的情况下放行。
      DISPLAY_LIMIT     = 512
      TRUNCATION_MARKER = "（展示不全，仅可拒绝）"

      # 渲染带截断标记的单行展示串（纯函数，供工具与序列化层共用）。
      def self.preview(text : String, limit : Int32 = DISPLAY_LIMIT) : String
        text.size > limit ? "#{text[0, limit]}#{TRUNCATION_MARKER}" : text
      end

      # 摘要是否因截断而不完整（是则只允许 Deny）。
      def self.deny_only?(args_summary : String) : Bool
        args_summary.includes?(TRUNCATION_MARKER)
      end

      # 待决请求里可被批准的子集 id（展示不全者不进批准入口）。
      def self.approvable_ids(requests : Enumerable(Request)) : Set(String)
        requests.reject(&.deny_only).map(&.id).to_set
      end

      record Request, id : String, tool : String, args_summary : String,
        run_id : String, unattended : Bool, mode : String, deadline : Time, created_at : Time,
        # 摘要展示不全时只允许拒绝（§6.1）：管理面收起批准入口，中心侧同样拒批。
        deny_only : Bool = false
      record Decision, approved : Bool, reason : String

      class Center
        Log = Sebas::Log.for("approvals")

        DEFAULT_TIMEOUT = 300

        # hardline blocklist（§7.5 不可 override 的地板；Hermes 层 2 口径）
        HARDLINE_PATTERNS = [
          "rm -rf /", "rm -fr /", "rm -rf /*", "rm -rf ~", "rm -rf .",
          "mkfs", "format c:", "format-volume", "format-volume -driveletter c",
          "rd /s /q c:\\", "del /f /s /q c:\\", "shutdown", "restart-computer",
          "stop-computer", "fork bomb", ":(){ :|:& };:",
        ]

        @pending = Hash(String, Request).new
        @mutex = Mutex.new
        @store : ::Sebas::Platform::Store::Store?
        @channel : Channel(String)?

        # #265：同一请求的 approval.decided 只广播一次。人工 decide 先发，
        # request 侧等待返回时不再重复；超时/过期路径没有人工 decide，由
        # request 侧补发。集合只在锁外读写（自身用独立锁）。
        @decided_emitted = Set(String).new
        @decided_mutex = Mutex.new

        # 审批事件出口（M6.5-WP2 #265）：approval.requested / approval.decided。
        # 载荷编码留给组合根（Admin::IPC.event_line）；nil = 未装配。
        # 契约：**不得在 @mutex 临界区内调用 sink**——Crystal 1.22 的 Mutex 是
        # checked Sync::Mutex，同一 fiber 重入抛 `Sync::Error::Deadlock`
        # （stdlib sync/mutex.cr），sink 里若再查 pending_requests 即失败退出。
        property on_event : Proc(String, Hash(String, JSON::Any), Nil)? = nil

        def initialize(@store : ::Sebas::Platform::Store::Store? = nil)
        end

        # 请求审批：返回 Decision。规则顺序（fail-closed）：
        # hardline deny > mode off（放行）> 无人值守 deny > 已有 memo 决策 > 超时 deny > 等待人工
        def request(tool : String, args_summary : String, run_id : String,
                    unattended : Bool, mode : String,
                    timeout_seconds : Int32 = DEFAULT_TIMEOUT,
                    reuse_memo : Bool = true) : Decision
          # ① hardline：不可 override（在一切模式之上仍拒绝）
          if hardline?(tool, args_summary)
            return Decision.new(false, "hardline blocklist: command is forbidden regardless of approval mode")
          end

          # ② off 模式放行（hardline 之上仍拒绝）
          return Decision.new(true, "mode=off") if mode == "off"

          # ③ 无人值守默认 deny（Hermes 三键口径；smart 辅助评风险在本平台=v1 按保守 deny）
          if unattended
            return Decision.new(false, "unattended run: dangerous action denied by default")
          end

          # 摘要长度保险（§6.1）：超长即截断并打标，后续 deny_only 由此派生。
          # 放在 hardline 判定之后——截断不得让关键词漏过硬线匹配。
          args_summary = Approvals.preview(args_summary) if args_summary.size > DISPLAY_LIMIT

          request_id = "approval:#{run_id}:#{tool}:#{::Digest::SHA1.hexdigest(args_summary)}"
          # reuse_memo=false（命令类 L3，契约 §6.1「不为命令开持久免询问」）：
          # memo 既是决策存储也是等待侧的唤醒通道，不能整体停用；改为给每次
          # 调用换一个唯一的 request_id——历史决策落在旧 key 上，本次等待只会
          # 看到本次的裁决，同一命令重复调用仍需人工批准。
          request_id = "#{request_id}:#{Random::Secure.hex(6)}" unless reuse_memo
          # 决策级 memo first-write-wins：重放读已存答案不重复决策（§7.3）。
          memo = @store.try(&.memo_get(memo_key(request_id)))
          if memo
            return Decision.new(memo.starts_with?("approved"), "memo: #{memo}")
          end

          deadline = Approvals.now + timeout_seconds.seconds
          request = Request.new(request_id, tool, args_summary, run_id, unattended, mode, deadline,
            Approvals.now, deny_only: Approvals.deny_only?(args_summary))
          @mutex.synchronize { @pending[request_id] = request }
          Log.info { "approval requested: #{tool} (run=#{run_id} deadline=#{deadline})" }
          # 锁外发布：注册已完成，订阅方拿到事件即能对上 approvals.pending
          emit_requested(request)

          # 等待人工决定直到 deadline；超时 deny（fail-closed）
          wait_decision = wait_for_decision(request_id, deadline)
          # deadline 竞态收敛：#515 review 指出，操作员可能在 deadline 前一刻
          # approve —— decide 已接受（写 memo + 广播 approved=true），但等待侧
          # 醒来时已过 deadline 返回 nil，于是 request 返回 deny，与 memo/事件
          # 相反。此处再读一次 memo：此时存在的决策一定是在 deadline 之前被
          # decide 接受的（decide 对过期决策不写 memo），故不破坏 fail-closed。
          wait_decision ||= memo_decision(request_id)
          decision = wait_decision || begin
            Log.warn { "approval timeout -> deny (fail-closed): #{request_id}" }
            Decision.new(false, "timeout deny (fail-closed)")
          end
          @mutex.synchronize { @pending.delete(request_id) }
          record_decision(memo_key(request_id), decision) if reuse_memo
          emit_decided_once(request, decision)
          decision
        end

        # 人工双入口 API（TUI/HTTP 共用语义，§9.2 approvals.approve/deny）：
        # 写决策 memo + 移除 pending；等待中的 request 轮询到 memo 即返回
        def approve(id : String, by : String = "operator") : Bool
          decide(id, Decision.new(true, "approved by #{by}"))
        end

        def deny(id : String, by : String = "operator") : Bool
          decide(id, Decision.new(false, "denied by #{by}"))
        end

        def pending_requests : Array(Request)
          @mutex.synchronize { @pending.values }
        end

        private def hardline?(tool : String, args_summary : String) : Bool
          haystack = (tool + " " + args_summary).downcase
          HARDLINE_PATTERNS.any? { |pattern| haystack.includes?(pattern) }
        end

        private def memo_key(request_id : String) : String
          "decision:#{request_id}"
        end

        private def record_decision(key : String, decision : Decision) : Nil
          @store.try(&.memo_put(key, decision.reason)) # reason 即审计痕迹（approved by …/denied by …）
        end

        private def decide(id : String, decision : Decision) : Bool
          request = @mutex.synchronize { @pending.delete(id) }
          return false if request.nil?
          req = request
          # 展示不全即只放行拒绝（§6.1）：批准一律驳回，pending 保留供操作员拒绝。
          if req.deny_only && decision.approved
            Log.warn { "approval refused: args summary truncated (deny-only): #{id}" }
            @mutex.synchronize { @pending[id] = req }
            return false
          end
          # 超时后的批准不得生效（CodeRabbit）：wait 侧超时 deny 与人工
          # approve 存在竞态窗口——deadline 已过即拒绝该决策（pending 已移除，
          # 操作员从 false 返回值感知「已过期」），不写 memo 防过期决策固化。
          if Approvals.now >= req.deadline
            Log.warn { "approval decided after deadline, rejected: #{id}" }
            # pending 已移除、决策未落库：仍需告知订阅方该 pending 终结（否则
            # TUI 只能等下一次 approvals.pending 轮询才发现它消失）。
            emit_decided_once(req, Decision.new(false, "expired before decision"))
            return false
          end
          record_decision(memo_key(id), decision)
          Log.info { "approval decided: #{id} -> #{decision.reason}" }
          emit_decided_once(req, decision)
          true
        end

        # 同一请求的终态只广播一次：人工 decide 已经发过，request 侧等待返回
        # 时不得重复；超时/过期路径没有人工 decide，由 request 侧补发。
        def emit_decided_once(request : Request, decision : Decision) : Nil
          first = @decided_mutex.synchronize { @decided_emitted.add?(request.id) }
          return unless first
          emit_decided(request, decision)
        end

        # ---- 事件发布（#265）：只在 @mutex 之外调用 ----

        private def emit_requested(request : Request) : Nil
          sink = @on_event
          return unless sink
          payload = {
            "id"        => JSON::Any.new(request.id),
            "tool"      => JSON::Any.new(request.tool),
            "args"      => JSON::Any.new(request.args_summary),
            "run_id"    => JSON::Any.new(request.run_id),
            "deadline"  => JSON::Any.new(request.deadline.to_rfc3339),
            "deny_only" => JSON::Any.new(request.deny_only),
          }
          emit("approval.requested", payload)
        end

        private def emit_decided(request : Request, decision : Decision) : Nil
          return unless @on_event
          payload = {
            "id"       => JSON::Any.new(request.id),
            "tool"     => JSON::Any.new(request.tool),
            "run_id"   => JSON::Any.new(request.run_id),
            "approved" => JSON::Any.new(decision.approved),
            "reason"   => JSON::Any.new(decision.reason),
          }
          emit("approval.decided", payload)
        end

        private def emit(kind : String, payload : Hash(String, JSON::Any)) : Nil
          sink = @on_event
          return unless sink
          begin
            sink.call(kind, payload)
          rescue ex
            Log.warn(exception: ex) { "#{kind} event skipped" }
          end
        end

        # 等待人工决定：轮询决策 memo；deadline 后返回 nil（调用方 deny fail-closed）
        private def wait_for_decision(request_id : String, deadline : Time) : Decision?
          while Approvals.now < deadline
            decision = memo_decision(request_id)
            if decision
              @mutex.synchronize { @pending.delete(request_id) }
              return decision
            end
            sleep 50.milliseconds
          end
          nil
        end

        # 读决策 memo（first-write-wins）：存在即已有终态，直接映射成 Decision
        private def memo_decision(request_id : String) : Decision?
          memo = @store.try(&.memo_get(memo_key(request_id)))
          return unless memo
          Decision.new(memo.starts_with?("approved"), memo)
        end
      end
    end
  end
end
