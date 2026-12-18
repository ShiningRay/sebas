require "json"
require "../../log"
require "./connector"
require "./sync_engine"

# 只读镜像同步驱动：把已装配的连接器按固定间隔（或手动唤醒）喂给 SyncEngine。
#
# 职责边界：
# - 每轮对每个连接器做「列集合 → 按白名单筛选 → sync_account」；连接器之间互不阻断，
#   单个连接器抛错只落该连接器的状态，绝不停摆整条循环；
# - 同步结束后把连接器声明的隐私档回写到集合行（引擎登记新集合时固定写
#   busy_only，契约 §7 的默认值；`details` 只能来自配置的显式声明）；
# - 不发通知、不碰 Commitment / Reminder：那是重估链路（M6.3）的事，本驱动只落镜像。
# - 整轮互斥：周期到点与手动唤醒不并发跑两轮；唤醒在途时合并成「本轮结束后再跑一轮」。
module Sebas
  module Orchestration
    module Calendar
      class SyncRunner
        Log = ::Sebas::Log.for("orchestration.calendar.runner")

        FIBER_NAME       = "sebas-calendar-sync"
        DEFAULT_INTERVAL = 15.minutes
        NOT_ASSEMBLED    = "not_assembled"

        getter store : ::Sebas::Platform::Store::Store
        getter connectors : Array(MirrorConnector)
        getter issues : Array(ConnectorIssue)
        getter interval : Time::Span
        getter engine : SyncEngine

        # 单连接器一轮的结果摘要（管理面展示用；errors 只含错误码与消息，不含原文）
        record RunStatus,
          provider : String,
          account : String,
          status : String,
          started_at : String?,
          finished_at : String?,
          collections : Int32,
          upserted : Int32,
          deleted : Int32,
          errors : Array(String)

        @statuses = {} of Tuple(String, String) => RunStatus
        @mutex = Mutex.new
        @wake = Channel(Nil).new(1)
        @started = Atomic(Bool).new(false)
        @stopping = Atomic(Bool).new(false)
        @in_progress = Atomic(Bool).new(false)
        @generation = Atomic(Int32).new(0)

        def initialize(@store : ::Sebas::Platform::Store::Store,
                       @connectors : Array(MirrorConnector) = [] of MirrorConnector,
                       @issues : Array(ConnectorIssue) = [] of ConnectorIssue,
                       @interval : Time::Span = DEFAULT_INTERVAL)
          @engine = SyncEngine.new(@store)
        end

        def running? : Bool
          @started.get && !@stopping.get
        end

        def in_progress? : Bool
          @in_progress.get
        end

        def empty? : Bool
          @connectors.empty? && @issues.empty?
        end

        # 同步跑一整轮（启动、周期到点与 spec 直调共用）；无连接器时零副作用
        def run_once(now : Time = Time.utc) : Array(RunStatus)
          return [] of RunStatus if @connectors.empty?
          @mutex.synchronize do
            @in_progress.set(true)
            begin
              results = @connectors.map { |connector| run_connector(connector, now) }
              results.each { |status| @statuses[{status.provider, status.account}] = status }
              summary = results.map { |status| "#{status.account}=#{status.status}" }.join(" ")
              Log.info { "calendar mirror sync round done: #{summary}" }
              results
            ensure
              @in_progress.set(false)
            end
          end
        end

        # 启动常驻循环：立刻跑第一轮，此后按间隔轮询；没有连接器时不起协程。
        # 每次启动换一代号：快速停再起时，上一代协程跑完在途那轮即退，不会两代并存。
        def start : Nil
          return if @connectors.empty?
          return if @started.swap(true)
          @stopping.set(false)
          generation = @generation.add(1) + 1 # Atomic#add 返回旧值，+1 才是本代代号
          spawn(name: FIBER_NAME) do
            while @generation.get == generation && !@stopping.get
              begin
                run_once
              rescue ex
                # 落库等非适配器异常同样不停摆：下一轮重试，状态里能看到失败
                Log.error(exception: ex) { "calendar mirror sync round crashed, next round continues" }
              end
              select
              when @wake.receive
              when timeout(interval)
              end
            end
          end
        end

        # 停循环（网关停机 / 配置热换重建）；在途的一轮跑完即退
        def stop : Nil
          return unless @started.swap(false)
          @stopping.set(true)
          select
          when @wake.send(nil)
          else
          end
        end

        # 手动唤醒：返回 false = 未运行、正在停机或已有一条待处理的唤醒
        def wake : Bool
          return false unless running?
          select
          when @wake.send(nil)
            true
          else
            false
          end
        end

        # 管理面快照：配置里的每条连接器一项（含未能装配的），不含游标值与凭据
        def status : Array(RunStatus)
          @mutex.synchronize do
            built = connectors.map do |connector|
              @statuses[{connector.provider, connector.account}]? ||
                RunStatus.new(connector.provider, connector.account, "pending", nil, nil, 0, 0, 0, [] of String)
            end
            flagged = issues.map do |issue|
              RunStatus.new(issue.provider, issue.account, NOT_ASSEMBLED, nil, nil, 0, 0, 0,
                ["#{issue.code}: #{issue.message}"])
            end
            (built + flagged).sort_by! { |entry| {entry.provider, entry.account} }
          end
        end

        def status_json : Array(JSON::Any)
          status.map do |entry|
            JSON.parse({
              provider: entry.provider, account: entry.account, status: entry.status,
              started_at: entry.started_at, finished_at: entry.finished_at,
              collections: entry.collections, upserted: entry.upserted, deleted: entry.deleted,
              errors: entry.errors,
            }.to_json)
          end
        end

        # started_at 作参数而非体内局部变量：方法级 rescue 里，体内赋值的变量会被
        # 保守视作未赋值（String | Nil），进 finish 会撞类型
        private def run_connector(connector : MirrorConnector, now : Time,
                                  started_at : String = now.to_rfc3339) : RunStatus
          adapter = connector.adapter
          discovered = adapter.list_collections(connector.account)
          selected = discovered.select { |collection| connector.allowlisted?(collection.collection_id) }
          if selected.empty?
            return finish(connector, now, started_at, "no_collections", 0, 0, 0,
              ["账户下没有可同步的集合#{allowlist_hint(connector, discovered)}"])
          end
          report = engine.sync_account(adapter, connector.account, selected, now) do |collection|
            connector.scope_policy.scope_for(collection)
          end
          apply_privacy_profile(connector, report)
          upserted = report.collections.sum(&.upserted_resources)
          deleted = report.collections.sum(&.deleted_resources)
          errors = report.collections.flat_map(&.errors.map { |error| "#{error.code}: #{error.message}" })
          finish(connector, now, started_at, report.overall_status, report.collections.size,
            upserted, deleted, errors)
        rescue ex : SyncError
          finish(connector, now, started_at, failure_status(ex), 0, 0, 0, ["#{ex.code}: #{ex.message}"])
        rescue ex
          finish(connector, now, started_at, "unknown", 0, 0, 0, ["unexpected: #{ex.class.name}: #{ex.message}"])
        end

        private def finish(connector : MirrorConnector, now : Time, started_at : String, status : String,
                           collections : Int32, upserted : Int32, deleted : Int32,
                           errors : Array(String)) : RunStatus
          errors.each { |error| Log.warn { "calendar connector #{connector.provider}/#{connector.account}: #{error}" } }
          RunStatus.new(connector.provider, connector.account, status, started_at, now.to_rfc3339,
            collections, upserted, deleted, errors)
        end

        private def allowlist_hint(connector : MirrorConnector, discovered : Array(CollectionDescriptor)) : String
          return "" if connector.collections.empty?
          "（白名单 #{connector.collections.join(", ")} 未匹配；可用：" +
            discovered.map(&.collection_id).join(", ") + "）"
        end

        # 契约 §6 四失败态对齐：凭据撤销 → revoked；版本冲突 → conflicted；其余归 unknown
        private def failure_status(ex : SyncError) : String
          case ex
          when AuthRevokedError then "revoked"
          when ConflictError    then "conflicted"
          else                       "unknown"
          end
        end

        # 引擎登记新集合时固定写 busy_only；连接器显式声明 details（或反向收回）在此回写。
        # 幂等 upsert 只更新集合描述与隐私档，游标、订阅、停用态与对账结果保留原值。
        private def apply_privacy_profile(connector : MirrorConnector, report : AccountSyncReport) : Nil
          report.collections.each do |collection_report|
            row = store.external_collection?(
              collection_report.provider, collection_report.account_id, collection_report.collection_id
            )
            next if row.nil? || row.privacy_profile == connector.privacy_profile
            store.upsert_external_collection(row.copy_with(privacy_profile: connector.privacy_profile))
          end
        end
      end
    end
  end
end
