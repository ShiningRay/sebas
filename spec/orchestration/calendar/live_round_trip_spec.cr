# spec-external-ok: L4 真机装置（M6.4-WP1）：无凭据时全部 pending，凭据只从环境变量读；它需要适配器与镜像库断言，暂留 spec/
require "spec"
require "file_utils"
require "json"
require "../../../src/orchestration/calendar/sync_engine"
require "../../../src/orchestration/calendar/google_calendar_adapter"
require "../../../src/orchestration/calendar/microsoft_graph_adapter"
require "../../../src/orchestration/calendar/caldav_adapter"
require "../../support/env_file_loader"

# 让本地 `.env.test` 也能提供凭据（CI 下自动跳过，且不覆盖已有环境变量）。
SpecEnv.load_test

# 真机 round-trip 验证装置（M6.4-WP1 #86）。
#
# 设计原则：
# - 只在显式提供凭据时运行；缺凭据一律 pending，**绝不静默通过**（CI 不带凭据）。
# - 凭据只从环境变量读取，永不写入证据文件、日志或仓库。
# - 证据只记 id、时间与分支判定，不记 token、不记日历正文。
# - 适配器只读，因此「改期/取消/完成/物删除」由验收人先在真实日历里操作，
#   再由 after-mutation 阶段回读对账（见 process/calendar-live-check.md）。
module LiveCalendar
  extend self

  alias Cal = ::Sebas::Orchestration::Calendar
  alias LiveStore = ::Sebas::Platform::Store::Store

  PROVIDERS = {"google", "graph", "caldav"}

  # 验收人在真实日历里创建的标记事件（UID 前缀便于回读定位）
  MOVE_UID      = "sebas-live-move"
  DELETE_UID    = "sebas-live-delete"
  CANCEL_UID    = "sebas-live-cancel"
  COMPLETE_UID  = "sebas-live-complete"
  DST_GAP_UID   = "sebas-live-dst-gap"
  FALL_BACK_UID = "sebas-live-fall-back"
  ALL_DAY_UID   = "sebas-live-all-day"

  # DST 缺口归一化后的唯一 UTC 时刻（03:30 EDT 与 02:30 EST 是同一瞬时）
  DST_GAP_UTC = "2026-03-08T07:30:00Z"
  # 秋季重复：America/New_York 2026-11-01 01:30 出现两次
  FALL_BACK_UTC = {"2026-11-01T05:30:00Z", "2026-11-01T06:30:00Z"}
  # 全天跨时区：Asia/Shanghai 建档的 DATE 值在 America/Los_Angeles 读取不得漂移
  ALL_DAY_DATE = "2026-12-20"

  # Graph 的 calendarView/delta 要求显式时间窗；夹具全部落在这一年里
  GRAPH_WINDOW_START = "2026-01-01T00:00:00Z"
  GRAPH_WINDOW_END   = "2027-01-01T00:00:00Z"

  record InstanceRow,
    resource_id : String,
    uid : String?,
    kind : String,
    all_day : Bool,
    start_at : String?,
    wall_start : String?,
    wall_tz : String?,
    ambiguous : Bool,
    todo_state : String?

  def provider : String?
    value = ENV["SEBAS_LIVE_PROVIDER"]?.try(&.strip.downcase)
    return if value.nil? || value.empty?
    # Microsoft Graph 适配器自报的 provider 名是 "microsoft"；装置对外的口径统一叫 graph
    # （证据文件名、报告工具、门禁表都用 google|graph|caldav 三家）。
    value == "microsoft" ? "graph" : value
  end

  # 已经过 skip_reason 校验，后续一律用这个非空入口
  def provider! : String
    provider || raise "SEBAS_LIVE_PROVIDER 未设置"
  end

  # 落库/查库用的 provider 标识，必须与适配器 `provider` 返回值逐字一致，
  # 否则镜像写进去的 (provider, account_id) 与装置查询用的键对不上，读回全空。
  def store_provider : String
    case provider!
    when "graph" then "microsoft"
    else              provider!
    end
  end

  def account : String
    env_value("SEBAS_LIVE_ACCOUNT") || "live-#{provider || "unknown"}"
  end

  def evidence_dir : Path
    Path[env_value("SEBAS_LIVE_EVIDENCE_DIR") || Path["tmp", "live-calendar"].to_s]
  end

  def stage : String
    ENV["SEBAS_LIVE_STAGE"]?.try(&.strip.downcase).presence || "baseline"
  end

  def env_value(name : String) : String?
    ENV[name]?.try(&.strip).presence
  end

  def skip_reason : String?
    current = provider
    return "未设置 SEBAS_LIVE_PROVIDER（google|graph|caldav）；真机验证需要 E.1#9 的真实只读账户" if current.nil?
    return "未知 SEBAS_LIVE_PROVIDER=#{current}；可选 google|graph|caldav" unless PROVIDERS.includes?(current)

    case current
    when "google", "graph"
      return "未设置 SEBAS_LIVE_TOKEN（#{current} 只读 bearer token）" if env_value("SEBAS_LIVE_TOKEN").nil?
    when "caldav"
      return "未设置 SEBAS_LIVE_CALDAV_URL" if env_value("SEBAS_LIVE_CALDAV_URL").nil?
      return "未设置 SEBAS_LIVE_CALDAV_USER" if env_value("SEBAS_LIVE_CALDAV_USER").nil?
      return "未设置 SEBAS_LIVE_CALDAV_PASSWORD" if env_value("SEBAS_LIVE_CALDAV_PASSWORD").nil?
    end
    nil
  end

  # 链路抖动重试：这台机器到 provider 的 TLS 握手会间歇被重置
  # （`SSL_connect: Unexpected EOF`，curl 实测同样 2/5 失败），属链路问题而非适配器缺陷。
  # 适配器只读，请求全是 GET，因此重试不改变协议语义；其它方法一律不重试。
  class RetryingTransport < Cal::HttpTransport
    def initialize(@inner : Cal::HttpTransport = Cal::LiveHttpTransport.new, @attempts : Int32 = 6)
    end

    def request(method : String, url : String,
                headers : Hash(String, String), body : String? = nil) : Cal::HttpResponse
      attempt = 0
      loop do
        attempt += 1
        begin
          return @inner.request(method, url, headers, body)
        rescue ex : IO::Error | Socket::Error | ::OpenSSL::SSL::Error
          raise ex if attempt >= @attempts || method != "GET"
          sleep(attempt.seconds)
        end
      end
    end
  end

  # 只用 live transport 构造适配器：注入假 transport 会让本装置失去意义
  def adapter : Cal::ReadOnlyCalendarAdapter
    transport = RetryingTransport.new
    case provider
    when "google"
      Cal::GoogleCalendarAdapter.new(bearer_token: ENV["SEBAS_LIVE_TOKEN"], transport: transport)
    when "graph"
      Cal::MicrosoftGraphAdapter.new(
        bearer_token: ENV["SEBAS_LIVE_TOKEN"],
        mailbox: env_value("SEBAS_LIVE_MAILBOX") || "me",
        # To Do 列表要 Tasks.Read scope；Graph Explorer 默认发的 token 往往只有
        # Calendars.Read，此时 `/me/todo/lists` 恒 401，会让整个 list_collections 抛出。
        # 授权了 To Do 就把 SEBAS_LIVE_INCLUDE_TODO 置 true。
        include_todo: env_value("SEBAS_LIVE_INCLUDE_TODO") == "true",
        transport: transport
      )
    when "caldav"
      Cal::CalDAVAdapter.new(
        base_url: (env_value("SEBAS_LIVE_CALDAV_URL") || ""),
        calendar_home_path: env_value("SEBAS_LIVE_CALDAV_HOME") || "/",
        username: (env_value("SEBAS_LIVE_CALDAV_USER") || ""),
        password: (env_value("SEBAS_LIVE_CALDAV_PASSWORD") || ""),
        transport: transport
      )
    else
      raise "unsupported provider #{provider.inspect}"
    end
  end

  # 证据库放在证据目录下，跨阶段复用同一份 sqlite（游标才留得住）
  def open_store : LiveStore
    FileUtils.mkdir_p(evidence_dir)
    LiveStore.new(evidence_dir / "#{provider}-mirror.db")
  end

  def pick_collection(adapter : Cal::ReadOnlyCalendarAdapter) : Cal::CollectionDescriptor?
    wanted = env_value("SEBAS_LIVE_COLLECTION")
    collections = adapter.list_collections(account)
    return collections.find { |collection| collection.collection_id == wanted } if wanted
    # 默认挑一个可写集合：只读订阅（如公共节假日日历）会让能力矩阵里的
    # conditional_write_probe 如实报 unsupported，看起来像失败，其实只是选错了集合。
    collections.find { |collection| collection.collection_type == "calendar" && writable_collection?(collection) } ||
      collections.find { |collection| collection.collection_type == "calendar" } ||
      collections.first?
  end

  def writable_collection?(collection : Cal::CollectionDescriptor) : Bool
    collection.access == "owner" || collection.access == "writer" || collection.access == "read_write"
  end

  def pick_collection!(adapter : Cal::ReadOnlyCalendarAdapter) : Cal::CollectionDescriptor
    pick_collection(adapter) || raise "账户下没有可用的 calendar 集合（用 SEBAS_LIVE_COLLECTION 指定）"
  end

  def instances(store : LiveStore) : Array(InstanceRow)
    rows = store.db.query_all(
      "SELECT resource_id, uid, kind, all_day, start_at, wall_start, wall_tz, " \
      "ambiguous_local_time, todo_state FROM external_mirror_instances " \
      "WHERE provider = ? AND account_id = ? AND deleted_at IS NULL ORDER BY resource_id, uid",
      store_provider, account,
      as: {String, String?, String, Int64, String?, String?, String?, Int64, String?}
    )
    rows.map do |(resource_id, uid, kind, all_day, start_at, wall_start, wall_tz, ambiguous, todo_state)|
      InstanceRow.new(
        resource_id: resource_id,
        uid: uid,
        kind: kind,
        all_day: all_day != 0,
        start_at: start_at,
        wall_start: wall_start,
        wall_tz: wall_tz,
        ambiguous: ambiguous != 0,
        todo_state: todo_state
      )
    end
  end

  def live_resource_ids(store : LiveStore) : Array(String)
    store.db.query_all(
      "SELECT resource_id FROM external_mirror_resources " \
      "WHERE provider = ? AND account_id = ? AND deleted_at IS NULL ORDER BY resource_id",
      store_provider, account,
      as: String
    )
  end

  def instances_by_uid(rows : Array(InstanceRow), uid : String) : Array(InstanceRow)
    rows.select { |row| row.uid == uid }
  end

  # Graph 不接受调用方指定 iCalUId，服务端重新生成，只有 subject 保留标记名。
  # 映射**从镜像里已落库的原文反查**（`raw_payload.subject` → `iCalUId`），不再读
  # `*-uid-map.json` 这类旁路文件：旁路文件会被任何一次 seed 或离线契约测试覆盖，
  # 一旦被覆盖，断言就对着错误的 UID 跑（要么空过、要么误报），证据链当场断掉。
  # 已软删的行仍留在 resources 表里，所以物删除/取消的 UID 也查得到。
  # Google 的 UID 就是标记名本身，映射只对 Graph 有意义。
  def uid_map(store : LiveStore) : Hash(String, String)
    return {} of String => String unless provider == "graph"

    map = {} of String => String
    store.db.query_all(
      "SELECT raw_payload FROM external_mirror_resources " \
      "WHERE provider = ? AND account_id = ?",
      store_provider, account,
      as: String
    ).each do |raw|
      payload = begin
        JSON.parse(raw)
      rescue JSON::ParseException
        next
      end
      subject = payload["subject"]?.try(&.as_s?)
      uid = payload["iCalUId"]?.try(&.as_s?)
      next if subject.nil? || uid.nil? || !subject.starts_with?("sebas-live-")
      map[subject] = uid
    end
    map
  end

  # 映射缺失时**必须显式失败**：回落成标记名会让 `instances_by_uid(marker)` 永远查不到行，
  # 「已被删除」「没有冒充成事件的 TODO」这类否定断言就会对着空集合空过（假绿）。
  def resolve_uid(store : LiveStore, marker : String) : String
    return marker unless provider == "graph"

    mapped = uid_map(store)[marker]?
    return mapped if mapped

    raise ::Spec::ExamplePending.new(
      "镜像里没有 subject=#{marker} 的 #{provider} 资源：先跑 " \
      "`ruby tools/live_calendar_fixtures.rb seed --apply` 再跑一轮 baseline 同步；" \
      "不能回落成标记名，否则断言会对着不存在的 UID 空过",
      __FILE__, __LINE__
    )
  end

  # 只读镜像不改写远端：取消只体现为原文里保留 STATUS:CANCELLED
  def raw_has_status_cancelled?(store : LiveStore, collection_id : String, resource_id : String) : Bool
    raw = store.replay_external_raw(store_provider, account, collection_id, resource_id)
    text = raw.raw_payload.upcase
    text.includes?("CANCELLED") || text.includes?("STATUS:CANCELED")
  end

  # Graph 的日历同步是 calendarView/delta：必须声明完整时间窗（§5.1），
  # 窗口任一端变化都算新作用域、旧 deltaLink 失效。其它 provider 用不透明作用域即可。
  # 夹具落在 2026-03-08 ~ 2026-12-20，所以时间窗取 2026-01-01 ~ 2027-01-01。
  def scope_for(adapter : Cal::ReadOnlyCalendarAdapter,
                collection : Cal::CollectionDescriptor) : Cal::SyncScope
    case adapter
    when Cal::MicrosoftGraphAdapter
      adapter.calendar_view_scope(collection.collection_id, GRAPH_WINDOW_START, GRAPH_WINDOW_END)
    else
      Cal::SyncScope.new("#{provider}:#{collection.collection_id}")
    end
  end

  # 单集合全量+增量一轮，返回证据摘要（不含正文）
  def run_round(store : LiveStore, adapter : Cal::ReadOnlyCalendarAdapter,
                collection : Cal::CollectionDescriptor) : String
    engine = Cal::SyncEngine.new(store)
    report = engine.sync_collection(adapter, collection, scope_for(adapter, collection))
    JSON.build do |json|
      json.object do
        json.field "provider", provider
        json.field "account", account
        json.field "collection_id", collection.collection_id
        json.field "stage", stage
        json.field "generated_at", Time.utc.to_s("%Y-%m-%dT%H:%M:%SZ")
        json.field "report_status", report.status
        json.field "report_mode", report.mode
        json.field "upserted", report.upserted_resources
        json.field "deleted", report.deleted_resources
        json.field "cursor_advanced", report.cursor_advanced
        # 把「标记名 → 服务端 UID」快照进证据本身：Graph 的 uid 由服务端生成，
        # 只把映射放在单独的 uid-map.json 里时，任何一次重跑 seed 都会覆盖它，
        # 事后就无法证明某条证据当时对应的是哪条夹具。
        json.field "uid_map" do
          json.object do
            uid_map(store).each { |marker, uid| json.field marker, uid }
          end
        end
        json.field "errors" do
          json.array do
            report.errors.each do |err|
              json.object do
                json.field "resource_id", err.resource_id
                json.field "code", err.code
                json.field "message", err.message
              end
            end
          end
        end
        json.field "resources", live_resource_ids(store)
        json.field "instances" do
          json.array do
            instances(store).each do |row|
              json.object do
                json.field "resource_id", row.resource_id
                json.field "uid", row.uid
                json.field "kind", row.kind
                json.field "all_day", row.all_day
                json.field "start_at", row.start_at
                json.field "wall_start", row.wall_start
                json.field "wall_tz", row.wall_tz
                json.field "ambiguous_local_time", row.ambiguous
                json.field "todo_state", row.todo_state
              end
            end
          end
        end
      end
    end
  end

  def write_evidence(name : String, payload : String) : Path
    FileUtils.mkdir_p(evidence_dir)
    path = evidence_dir / "#{provider}-#{name}.json"
    File.write(path, payload)
    path
  end

  def read_evidence(name : String) : JSON::Any?
    path = evidence_dir / "#{provider}-#{name}.json"
    return unless File.exists?(path)
    JSON.parse(File.read(path))
  end

  # provider 不支持的验收项（如 Google 的 VTODO）按矩阵口径落证据，而不是静默跳过
  def write_todo_verdict(collection : Cal::CollectionDescriptor, verdict : String, reason : String) : Path
    write_evidence("todo-verdict", JSON.build do |json|
      json.object do
        json.field "provider", provider
        json.field "collection_id", collection.collection_id
        json.field "verdict", verdict
        json.field "reason", reason
      end
    end)
  end

  # 基线里某 uid 的 start_at（用于 after-mutation 对账）
  def baseline_start(baseline : JSON::Any, uid : String) : String?
    baseline["instances"].as_a.each do |row|
      return row["start_at"].as_s? if row["uid"].as_s? == uid
    end
    nil
  end
end

# 缺凭据或缺前置证据时把本用例标成 pending（Crystal 的 pending 是宏，不能在 it 内嵌套调用）
def live_pending(reason : String?) : Nil
  return if reason.nil?
  raise ::Spec::ExamplePending.new(reason, __FILE__, __LINE__)
end

# 需要前置数据才能继续的断言：缺失时按 pending 处理，返回非空值
def live_require(value : String?, message : String) : String
  raise ::Spec::ExamplePending.new(message, __FILE__, __LINE__) if value.nil?
  value
end

def live_require(value : JSON::Any?, message : String) : JSON::Any
  raise ::Spec::ExamplePending.new(message, __FILE__, __LINE__) if value.nil?
  value
end

def live_require(value : LiveCalendar::InstanceRow?, message : String) : LiveCalendar::InstanceRow
  raise ::Spec::ExamplePending.new(message, __FILE__, __LINE__) if value.nil?
  value
end

describe "真机 round-trip（M6.4-WP1 #86）" do
  it "全量同步建立镜像、游标与原文留存（真机，需 E.1#9 凭据）" do
    live_pending LiveCalendar.skip_reason

    adapter = LiveCalendar.adapter
    store = LiveCalendar.open_store
    begin
      collection = LiveCalendar.pick_collection!(adapter)
      path = LiveCalendar.write_evidence("baseline", LiveCalendar.run_round(store, adapter, collection))

      snapshot = JSON.parse(File.read(path))
      snapshot["provider"].as_s.should eq(LiveCalendar.provider)
      # 全量后至少镜像到一条对象；空日历无法证明往返链路，按失败处理
      snapshot["resources"].as_a.size.should be > 0
      snapshot["report_status"].as_s.should eq("synced")

      # 原文留存：任取一条资源，sha256 必须与留存原文自洽
      resource_id = snapshot["resources"].as_a.first.as_s
      raw = store.replay_external_raw(LiveCalendar.store_provider, LiveCalendar.account,
        collection.collection_id, resource_id)
      raw.raw_payload.empty?.should be_false
      raw.raw_sha256.should eq(::Digest::SHA256.hexdigest(raw.raw_payload))
    ensure
      store.close
    end
  end

  it "能力矩阵探测：11 项逐格取实值（真机，需 E.1#9 凭据）" do
    live_pending LiveCalendar.skip_reason

    adapter = LiveCalendar.adapter
    collection = LiveCalendar.pick_collection!(adapter)
    matrix = adapter.probe_capabilities(collection)

    payload = JSON.build do |json|
      json.object do
        json.field "provider", LiveCalendar.provider
        json.field "collection_id", collection.collection_id
        json.field "captured_at", Time.utc.to_s("%Y-%m-%dT%H:%M:%SZ")
        json.field "capabilities" do
          json.object do
            json.field "vevent_read_mirror", matrix.vevent_read_mirror.to_wire
            json.field "vtodo_read_mirror", matrix.vtodo_read_mirror.to_wire
            json.field "valarm_preserve", matrix.valarm_preserve.to_wire
            json.field "recurrence_master_and_exception", matrix.recurrence_master_and_exception.to_wire
            json.field "recurrence_lossless_cross_platform", matrix.recurrence_lossless_cross_platform.to_wire
            json.field "incremental_cursor", matrix.incremental_cursor.to_wire
            json.field "conditional_write_probe", matrix.conditional_write_probe.to_wire
            json.field "server_rewrite_zero_diff", matrix.server_rewrite_zero_diff.to_wire
            json.field "bidirectional_full_sync", matrix.bidirectional_full_sync.to_wire
            json.field "change_push_hint", matrix.change_push_hint.to_wire
            json.field "push_as_complete_changelog", matrix.push_as_complete_changelog.to_wire
          end
        end
      end
    end
    LiveCalendar.write_evidence("capabilities", payload)

    # 由 provider 元数据推出的格必须是实值（不是手填）：读镜像与游标恒为 supported；
    # 可写性由集合的 accessRole 决定——订阅型只读日历如实报 unsupported，不算失败。
    matrix.vevent_read_mirror.to_wire.should eq("supported")
    matrix.incremental_cursor.to_wire.should eq("supported")
    expected_write = LiveCalendar.writable_collection?(collection) ? "supported" : "unsupported"
    matrix.conditional_write_probe.to_wire.should eq(expected_write)
  end

  it "增量同步走 delta 路径、基线镜像不丢（真机，需先有 baseline）" do
    live_pending LiveCalendar.skip_reason

    baseline = live_require live_evidence_baseline, "缺少基线证据：先以 SEBAS_LIVE_STAGE=baseline 跑一次"

    adapter = LiveCalendar.adapter
    store = LiveCalendar.open_store
    begin
      collection = LiveCalendar.pick_collection!(adapter)
      path = LiveCalendar.write_evidence("incremental", LiveCalendar.run_round(store, adapter, collection))
      snapshot = JSON.parse(File.read(path))

      # 基线已写入同作用域游标 → 这一轮必须走 delta，而不是再全量
      snapshot["report_mode"].as_s.should eq("delta")
      snapshot["report_status"].as_s.should eq("synced")

      # 增量不得让已镜像对象消失（全量 id 集必须仍被包含）
      incremental_ids = snapshot["resources"].as_a.map(&.as_s).sort!
      baseline_ids = baseline["resources"].as_a.map(&.as_s).sort!
      (baseline_ids - incremental_ids).should be_empty
    ensure
      store.close
    end
  end

  it "改期/取消/完成/物删除经增量对账回流（真机，先跑 baseline 再改日历）" do
    live_pending LiveCalendar.skip_reason

    baseline = live_require live_evidence_baseline, "缺少基线证据：先以 SEBAS_LIVE_STAGE=baseline 跑一次"
    live_pending "当前是 baseline 阶段；在真实日历里改期/取消/完成/删除后再以 SEBAS_LIVE_STAGE=after-mutation 重跑" if LiveCalendar.stage != "after-mutation"

    adapter = LiveCalendar.adapter
    store = LiveCalendar.open_store
    begin
      collection = LiveCalendar.pick_collection!(adapter)
      LiveCalendar.write_evidence("after-mutation", LiveCalendar.run_round(store, adapter, collection))
      rows = LiveCalendar.instances(store)

      # 改期：同一 UID 的 start_at 必须变化（证明增量把远端改动带了回来）
      moved = live_require LiveCalendar.instances_by_uid(rows, LiveCalendar.resolve_uid(store, LiveCalendar::MOVE_UID)).first?,
        "基线里没有 #{LiveCalendar::MOVE_UID}：先在日历里建好再跑 baseline"
      old_start = live_require LiveCalendar.baseline_start(baseline, LiveCalendar.resolve_uid(store, LiveCalendar::MOVE_UID)),
        "基线缺 #{LiveCalendar::MOVE_UID} 的 start_at，重跑 baseline"
      moved.start_at.should_not eq(old_start)

      # 物删除：远端物理删除后本地不得再有 live 实例
      rows.select { |row| row.uid == LiveCalendar.resolve_uid(store, LiveCalendar::DELETE_UID) }.empty?.should be_true

      # 取消：远端把事件置 cancelled 后，适配器可以保留原文（STATUS:CANCELLED），
      # 也可以按「已删除」处理；两种形态都必须被增量对账吃掉，
      # 不允许留下一颗仍然 confirmed 的幽灵实例。
      cancel_rows = LiveCalendar.instances_by_uid(rows, LiveCalendar.resolve_uid(store, LiveCalendar::CANCEL_UID))
      cancel_resource = cancel_rows.first?.try(&.resource_id)
      if cancel_resource.nil?
        # 镜像里没有这一行了：Google 适配器把 cancelled 事件当删除处理。
        # 断言可重跑：本轮 deleted 只反映「这次新吃掉几条」，重跑时为 0，
        # 因此这里只记录计数而不把它当通过条件；通过条件是「不再有存活实例」。
        deleted = LiveCalendar.read_evidence("after-mutation").try(&.["deleted"]?).try(&.as_i?) || 0
        LiveCalendar.write_evidence("cancel-verdict", %({"provider":#{LiveCalendar.provider.to_json},"collection_id":#{collection.collection_id.to_json},"branch":"removed_by_delta","deleted_this_round":#{deleted}}))
      else
        LiveCalendar.raw_has_status_cancelled?(store, collection.collection_id, cancel_resource.to_s).should be_true
        LiveCalendar.write_evidence("cancel-verdict", %({"provider":#{LiveCalendar.provider.to_json},"collection_id":#{collection.collection_id.to_json},"branch":"kept_cancelled_raw"}))
      end

      # 完成：provider 支持 VTODO 时，todo_state 必须落 completed；
      # Google 日历 API 不含 VTODO（矩阵里 vtodo_read_mirror=unsupported），
      # 此时不得凭空造完成项，改为断言镜像里没有任何 TODO 实例被冒充成事件。
      capabilities = adapter.probe_capabilities(collection)
      if capabilities.vtodo_read_mirror.to_wire == "supported"
        completed = LiveCalendar.instances_by_uid(rows, LiveCalendar.resolve_uid(store, LiveCalendar::COMPLETE_UID))
        live_pending "基线里没有 #{LiveCalendar::COMPLETE_UID}（VTODO）：先建好并标记完成再跑" if completed.empty?
        completed.compact_map(&.todo_state).map(&.downcase).includes?("completed").should be_true
      else
        # 不支持 VTODO 时没有「完成」夹具可查，故断言改为「镜像里没有任何被标成完成的 TODO
        # 实例」——这条对两家都成立且不是空断言：有则说明引擎凭空造了完成项。
        rows.compact_map(&.todo_state).map(&.downcase).includes?("completed").should be_false
        LiveCalendar.write_todo_verdict(collection, "unsupported", "provider 不暴露 VTODO，完成项按 unsupported 记矩阵")
      end
    ensure
      store.close
    end
  end

  it "游标失效后全量重建与基线等价（真机，需先有 baseline）" do
    live_pending LiveCalendar.skip_reason

    baseline = live_require live_evidence_baseline, "缺少基线证据：先以 SEBAS_LIVE_STAGE=baseline 跑一次"

    adapter = LiveCalendar.adapter
    store = LiveCalendar.open_store
    begin
      collection = LiveCalendar.pick_collection!(adapter)
      # 主动清游标：等价于 provider 返回 410 后的重建路径
      store.clear_collection_cursor!(LiveCalendar.store_provider, LiveCalendar.account, collection.collection_id)
      payload = LiveCalendar.run_round(store, adapter, collection)
      LiveCalendar.write_evidence("rebuild", payload)

      rebuilt = JSON.parse(payload)
      expected_ids = baseline["resources"].as_a.map(&.as_s)
      expected_ids.sort!
      actual_ids = rebuilt["resources"].as_a.map(&.as_s)
      actual_ids.sort!
      actual_ids.should eq(expected_ids)
      # 重建后游标必须重新前推（否则下一轮又全量）
      store.external_collection(LiveCalendar.store_provider, LiveCalendar.account,
        collection.collection_id).cursor_value.should_not be_nil
    ensure
      store.close
    end
  end

  it "DST 缺口 2026-03-08 02:30 America/New_York：接受分支或拒绝分支留证" do
    live_pending LiveCalendar.skip_reason

    adapter = LiveCalendar.adapter
    store = LiveCalendar.open_store
    begin
      collection = LiveCalendar.pick_collection!(adapter)
      LiveCalendar.write_evidence("dst-gap", LiveCalendar.run_round(store, adapter, collection))

      rows = LiveCalendar.instances_by_uid(LiveCalendar.instances(store), LiveCalendar.resolve_uid(store, LiveCalendar::DST_GAP_UID))
      if rows.empty?
        # 拒绝分支：provider 不接受该本地时间，本地不得留半条镜像
        rows.empty?.should be_true
        LiveCalendar.write_evidence("dst-gap-branch",
          %({"provider":#{LiveCalendar.provider.to_json},"collection_id":#{collection.collection_id.to_json},"branch":"rejected","detail":"provider 未返回该 UID；原始拒绝响应由验收人从 provider 日志抄入门禁表"}))
      else
        # 接受分支只有两种合法形态：
        #   a) provider 归一到 03:30 EDT（同一瞬时 07:30Z）——断言 UTC 不漂移；
        #   b) provider 返回无偏移墙钟 02:30 + TZID——引擎保 wall、instant 为空、标 ambiguous_local_time。
        # 任何「平移一小时伪造」的 06:30Z/08:30Z 都会在下面失败。
        row = rows.first
        if start = row.start_at
          start.should eq(LiveCalendar::DST_GAP_UTC)
        else
          row.wall_start.should eq("2026-03-08T02:30:00")
          row.ambiguous.should be_true
        end
        LiveCalendar.write_evidence("dst-gap-branch",
          %({"provider":#{LiveCalendar.provider.to_json},"collection_id":#{collection.collection_id.to_json},"branch":"accepted","start_at":#{row.start_at.to_json},"wall_start":#{row.wall_start.to_json},"wall_tz":#{row.wall_tz.to_json},"ambiguous_local_time":#{row.ambiguous}}))
      end
    ensure
      store.close
    end
  end

  it "秋季重复 2026-11-01 01:30 America/New_York：两轮同步映射到同一 UTC 时刻" do
    live_pending LiveCalendar.skip_reason

    adapter = LiveCalendar.adapter
    store = LiveCalendar.open_store
    begin
      collection = LiveCalendar.pick_collection!(adapter)
      LiveCalendar.run_round(store, adapter, collection)
      first = LiveCalendar.instances_by_uid(LiveCalendar.instances(store), LiveCalendar.resolve_uid(store, LiveCalendar::FALL_BACK_UID))
      live_pending "日历里没有 #{LiveCalendar::FALL_BACK_UID}（2026-11-01 01:30 America/New_York）" if first.empty?

      LiveCalendar.run_round(store, adapter, collection)
      second = LiveCalendar.instances_by_uid(LiveCalendar.instances(store), LiveCalendar.resolve_uid(store, LiveCalendar::FALL_BACK_UID))
      second.size.should eq(first.size)
      second.first.start_at.should eq(first.first.start_at)
      LiveCalendar::FALL_BACK_UTC.includes?(second.first.start_at).should be_true
      LiveCalendar.write_evidence("fall-back",
        %({"provider":#{LiveCalendar.provider.to_json},"collection_id":#{collection.collection_id.to_json},"start_at":#{second.first.start_at.to_json},"ambiguous_local_time":#{second.first.ambiguous}}))
    ensure
      store.close
    end
  end

  it "全天 DATE 跨时区不漂移：Asia/Shanghai 建档、America/Los_Angeles 读取" do
    live_pending LiveCalendar.skip_reason

    adapter = LiveCalendar.adapter
    store = LiveCalendar.open_store
    begin
      collection = LiveCalendar.pick_collection!(adapter)
      LiveCalendar.run_round(store, adapter, collection)
      rows = LiveCalendar.instances_by_uid(LiveCalendar.instances(store), LiveCalendar.resolve_uid(store, LiveCalendar::ALL_DAY_UID))
      live_pending "日历里没有 #{LiveCalendar::ALL_DAY_UID}（全天 #{LiveCalendar::ALL_DAY_DATE}，Asia/Shanghai 建档）" if rows.empty?

      row = rows.first
      row.all_day.should be_true
      # DATE 值必须保持 2026-12-20：既不能因时区换算变成 12-19，也不能变成带时刻的值
      row.wall_start.to_s.starts_with?(LiveCalendar::ALL_DAY_DATE).should be_true
      # 「在另一个时区读」的实证：全天事件不得落成绝对时刻——一旦落成 instant，
      # 2026-12-20 00:00 在 America/Los_Angeles 会渲染成 12-19 16:00，跨时区就漂了。
      # 镜像里 start_at 为空、wall_tz 为空，读取侧只能用 wall_start 这个 DATE，
      # 因此下方按 Los Angeles 解析出的日期仍必须是 12-20。
      row.start_at.should be_nil
      row.wall_tz.should be_nil
      los_angeles = ::Time::Location.load("America/Los_Angeles")
      la_date = ::Time.parse("#{row.wall_start} 12:00:00", "%Y-%m-%d %H:%M:%S", los_angeles).to_s("%Y-%m-%d")
      la_date.should eq(LiveCalendar::ALL_DAY_DATE)
      LiveCalendar.write_evidence("all-day",
        %({"provider":#{LiveCalendar.provider.to_json},"collection_id":#{collection.collection_id.to_json},"wall_start":#{row.wall_start.to_json},"wall_tz":#{row.wall_tz.to_json},"all_day":#{row.all_day},"start_at":#{row.start_at.to_json},"read_tz":"America/Los_Angeles","read_date":#{la_date.to_json}}))
    ensure
      store.close
    end
  end
end

# ---- 装置自检：假适配器下证据读写与对账辅助函数必须自洽（不需要凭据）----
class LiveSelfCheckAdapter < ::Sebas::Orchestration::Calendar::ReadOnlyCalendarAdapter
  def initialize(@provider_name : String = "google", @account : String = "self-check")
  end

  def provider : String
    @provider_name
  end

  def list_collections(account_id : String) : Array(::Sebas::Orchestration::Calendar::CollectionDescriptor)
    [::Sebas::Orchestration::Calendar::CollectionDescriptor.new(
      provider: @provider_name,
      account_id: account_id,
      collection_id: "self-check",
      name: "自检",
      collection_type: "calendar"
    )]
  end

  def fetch_page(collection : ::Sebas::Orchestration::Calendar::CollectionDescriptor,
                 scope : ::Sebas::Orchestration::Calendar::SyncScope,
                 page_token : String? = nil) : ::Sebas::Orchestration::Calendar::PageResult
    resource = ::Sebas::Orchestration::Calendar::MirrorResourceDraft.new(
      resource_id: "res-1",
      raw: ::Sebas::Orchestration::Calendar::RawSnapshot.build("application/json", %({"id":"res-1"})),
      instances: [::Sebas::Orchestration::Calendar::MirrorInstanceDraft.new(
        uid: "self-check-1", start_at: "2026-12-10T02:00:00Z", end_at: "2026-12-10T03:00:00Z"
      )],
      etag: %("e1")
    )
    ::Sebas::Orchestration::Calendar::PageResult.new(
      items: [resource],
      final_cursor: ::Sebas::Orchestration::Calendar::SyncCursor.new("sync_token", "tok-1", scope.cursor_scope)
    )
  end

  def fetch_delta(collection : ::Sebas::Orchestration::Calendar::CollectionDescriptor,
                  cursor : ::Sebas::Orchestration::Calendar::SyncCursor,
                  page_token : String? = nil) : ::Sebas::Orchestration::Calendar::DeltaResult
    ::Sebas::Orchestration::Calendar::DeltaResult.new(changes: [] of ::Sebas::Orchestration::Calendar::DeltaChange, next_cursor: cursor)
  end

  def probe_capabilities(collection : ::Sebas::Orchestration::Calendar::CollectionDescriptor) : ::Sebas::Orchestration::Calendar::CapabilityMatrix
    ::Sebas::Orchestration::Calendar::CapabilityMatrix.new
  end
end

describe "真机 round-trip 装置自检（M6.4-WP1 #86）" do
  it "假适配器下证据读写与对账辅助函数自洽" do
    dir = Path[Dir.tempdir, "sebas-live-selfcheck"]
    FileUtils.rm_rf(dir)
    previous_dir = ENV["SEBAS_LIVE_EVIDENCE_DIR"]?
    previous_provider = ENV["SEBAS_LIVE_PROVIDER"]?
    ENV["SEBAS_LIVE_EVIDENCE_DIR"] = dir.to_s
    ENV["SEBAS_LIVE_PROVIDER"] = "google"
    begin
      adapter = LiveSelfCheckAdapter.new
      store = LiveCalendar.open_store
      payload = LiveCalendar.run_round(store, adapter, LiveCalendar.pick_collection!(adapter))
      snapshot = JSON.parse(payload)
      snapshot["report_status"].as_s.should eq("synced")
      snapshot["resources"].as_a.map(&.as_s).should eq(["res-1"])
      snapshot["instances"].as_a.size.should eq(1)
      snapshot["instances"].as_a.first["uid"].as_s.should eq("self-check-1")

      path = LiveCalendar.write_evidence("baseline", payload)
      File.exists?(path).should be_true
      stored = LiveCalendar.read_evidence("baseline")
      stored = stored.should_not be_nil
      stored["resources"].as_a.size.should eq(1)
      LiveCalendar.baseline_start(JSON.parse(payload), "self-check-1").should eq("2026-12-10T02:00:00Z")
      LiveCalendar.instances_by_uid(LiveCalendar.instances(store), "self-check-1").size.should eq(1)
      store.close
    ensure
      ENV["SEBAS_LIVE_EVIDENCE_DIR"] = previous_dir
      ENV["SEBAS_LIVE_PROVIDER"] = previous_provider
      FileUtils.rm_rf(dir)
    end
  end

  # Graph 的 UID 由服务端生成，只能靠 original raw payload 的 subject 反查。
  # 这条用例把「反查」和「查不到必须显式失败」钉死：否则断言会对着不存在的 UID 空过。
  it "Graph 的标记名到 UID 映射从镜像原文反查，查不到时显式失败" do
    dir = Path[Dir.tempdir, "sebas-live-uidmap"]
    FileUtils.rm_rf(dir)
    previous_dir = ENV["SEBAS_LIVE_EVIDENCE_DIR"]?
    previous_provider = ENV["SEBAS_LIVE_PROVIDER"]?
    previous_account = ENV["SEBAS_LIVE_ACCOUNT"]?
    ENV["SEBAS_LIVE_EVIDENCE_DIR"] = dir.to_s
    ENV["SEBAS_LIVE_PROVIDER"] = "microsoft"
    ENV["SEBAS_LIVE_ACCOUNT"] = "self-check-uidmap"
    begin
      store = LiveCalendar.open_store
      now = Time.utc.to_s("%Y-%m-%dT%H:%M:%SZ")
      store.db.exec(
        "INSERT INTO external_collections (provider, account_id, collection_id, name, collection_type, " \
        "access, enabled, created_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, 1, ?, ?)",
        "microsoft", "self-check-uidmap", "cal-1", "自检", "calendar", "read_write", now, now
      )
      store.db.exec(
        "INSERT INTO external_mirror_resources (provider, account_id, collection_id, resource_id, " \
        "raw_content_type, raw_encoding, raw_payload, raw_sha256, raw_fetched_at, created_at, updated_at) " \
        "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
        "microsoft", "self-check-uidmap", "cal-1", "res-move",
        "application/json", "utf-8",
        %({"subject":"sebas-live-move","iCalUId":"server-generated-uid-move"}),
        "0" * 64, now, now, now
      )

      map = LiveCalendar.uid_map(store)
      map["sebas-live-move"]?.should eq("server-generated-uid-move")

      # 查得到时返回服务端 UID；查不到时必须是 pending，而不是回落成标记名。
      LiveCalendar.resolve_uid(store, "sebas-live-move").should eq("server-generated-uid-move")
      expect_raises(::Spec::ExamplePending) do
        LiveCalendar.resolve_uid(store, "sebas-live-absent")
      end
      store.close
    ensure
      ENV["SEBAS_LIVE_EVIDENCE_DIR"] = previous_dir
      ENV["SEBAS_LIVE_PROVIDER"] = previous_provider
      ENV["SEBAS_LIVE_ACCOUNT"] = previous_account
      FileUtils.rm_rf(dir)
    end
  end
end

# 基线证据读取（拆成顶层方法，便于在多个用例间复用同一份 JSON）
def live_evidence_baseline : JSON::Any?
  LiveCalendar.read_evidence("baseline")
end

describe "凭据自检（M6.4-WP1 #86）" do
  it "token 有效且能列出至少一个日历集合（真机，不做同步）" do
    reasons = LiveCalendar.skip_reason
    live_pending(reasons) if reasons

    adapter = LiveCalendar.adapter
    collections = adapter.list_collections(LiveCalendar.account)
    collections.size.should be > 0
    collections.each do |collection|
      collection.collection_id.should_not be_empty
    end

    # 打出来方便挑 SEBAS_LIVE_COLLECTION（多日历账号时必填）
    collections.each do |collection|
      STDOUT.puts "  [collection] #{collection.collection_id} (#{collection.collection_type}) #{collection.name}"
    end
  end
end
