require "spec"
require "file_utils"
require "../../../src/orchestration/calendar/ics_parser"
require "../../../src/orchestration/calendar/sync_runner"

# 只读镜像同步驱动（契约 §9.13）：列集合 → 白名单筛选 → sync_account → 隐私档回写，
# 连接器之间互不阻断；循环的启动、唤醒与停止。
#
# 适配器是进程内假件：集合与资源都在内存里，可随时增减集合、置位 list_collections 抛错；
# 全程不触网。
alias CalRunner = ::Sebas::Orchestration::Calendar

class RunnerFakeAdapter < CalRunner::ReadOnlyCalendarAdapter
  getter provider : String
  getter collections : Array(CalRunner::CollectionDescriptor)
  getter resources = {} of String => Array(CalRunner::MirrorResourceDraft)
  getter list_calls = 0
  property list_failure : Exception? = nil

  def initialize(@provider : String, @collections : Array(CalRunner::CollectionDescriptor))
  end

  def list_collections(account_id : String) : Array(CalRunner::CollectionDescriptor)
    @list_calls += 1
    if failure = list_failure
      raise failure
    end
    collections
  end

  # 无游标提供方：每次都是全量页（引擎按 window_full_scan 口径对账）
  def fetch_page(collection : CalRunner::CollectionDescriptor, scope : CalRunner::SyncScope,
                 page_token : String? = nil) : CalRunner::PageResult
    CalRunner::PageResult.new(items: resources[collection.collection_id]? || [] of CalRunner::MirrorResourceDraft)
  end

  def fetch_delta(collection : CalRunner::CollectionDescriptor, cursor : CalRunner::SyncCursor,
                  page_token : String? = nil) : CalRunner::DeltaResult
    raise CalRunner::UnknownSyncError.new("假适配器不提供增量", "no_delta")
  end

  def probe_capabilities(collection : CalRunner::CollectionDescriptor) : CalRunner::CapabilityMatrix
    CalRunner::CapabilityMatrix.new
  end

  def add_collection(id : String, drafts : Array(CalRunner::MirrorResourceDraft)) : Nil
    account = collections.first?.try(&.account_id) || "acct"
    collections << CalRunner::CollectionDescriptor.new(provider: provider, account_id: account, collection_id: id)
    resources[id] = drafts
  end
end

def runner_draft(uid : String, summary : String) : CalRunner::MirrorResourceDraft
  ics = [
    "BEGIN:VCALENDAR", "VERSION:2.0", "BEGIN:VEVENT", "UID:#{uid}",
    "DTSTART:20261220T020000Z", "DTEND:20261220T030000Z", "SUMMARY:#{summary}",
    "END:VEVENT", "END:VCALENDAR", "",
  ].join("\r\n")
  CalRunner::MirrorResourceDraft.new(
    resource_id: uid,
    raw: CalRunner::RawSnapshot.build("text/calendar", ics),
    instances: CalRunner::IcsParser.expand_instances(ics, uid)
  )
end

def runner_adapter(account : String, calendars : Hash(String, Array(CalRunner::MirrorResourceDraft)))
  collections = calendars.keys.map do |id|
    CalRunner::CollectionDescriptor.new(provider: "caldav", account_id: account, collection_id: id, name: id)
  end
  adapter = RunnerFakeAdapter.new("caldav", collections)
  calendars.each { |id, drafts| adapter.resources[id] = drafts }
  adapter
end

def runner_connector(adapter : RunnerFakeAdapter, account : String,
                     allowlist : Array(String) = [] of String, privacy : String = "busy_only") : CalRunner::MirrorConnector
  CalRunner::MirrorConnector.new(
    provider: adapter.provider, account: account, adapter: adapter,
    scope_policy: CalRunner::OpaqueScopePolicy.new(adapter.provider),
    collections: allowlist, privacy_profile: privacy
  )
end

def runner_store(name : String) : ::Sebas::Platform::Store::Store
  dir = Path[Dir.tempdir, "sebas-sync-runner-spec", "#{name}-#{Random::Secure.hex(4)}"]
  FileUtils.rm_rf(dir)
  Dir.mkdir_p(dir)
  ::Sebas::Platform::Store::Store.new(dir / "sebas.db")
end

def runner_wait_for(seconds : Time::Span = 5.seconds, &condition : -> Bool) : Bool
  deadline = Time.instant + seconds
  until Time.instant > deadline
    return true if condition.call
    sleep 10.milliseconds
  end
  condition.call
end

describe "只读镜像同步驱动 SyncRunner" do
  it "一整轮：每个连接器的集合都登记并落镜像，状态 synced 带计数；重跑幂等" do
    store = runner_store("round")
    work = runner_adapter("alice", {"/cal/work/" => [runner_draft("e1@x.test", "周会"), runner_draft("e2@x.test", "评审")]})
    home = runner_adapter("bob", {"/cal/home/" => [runner_draft("h1@x.test", "晚饭")]})
    runner = CalRunner::SyncRunner.new(store, [runner_connector(work, "alice"), runner_connector(home, "bob")], interval: 1.minute)

    statuses = runner.run_once(Time.utc(2026, 12, 18))
    statuses.map(&.account).sort!.should eq(["alice", "bob"])
    statuses.map(&.status).should eq(["synced", "synced"])
    statuses.first.collections.should eq(1)
    statuses.first.upserted.should eq(2)
    statuses.first.started_at.should eq("2026-12-18T00:00:00Z")
    store.external_collections.map(&.collection_id).sort!.should eq(["/cal/home/", "/cal/work/"])
    store.live_instances("caldav", "alice", "/cal/work/").size.should eq(2)
    store.live_instances("caldav", "bob", "/cal/home/").size.should eq(1)

    # 第二轮：同样的资源重拉不产生第二行
    runner.run_once(Time.utc(2026, 12, 18, 0, 15))
    store.live_instances("caldav", "alice", "/cal/work/").size.should eq(2)
    runner.status.map(&.status).should eq(["synced", "synced"])
    store.close
  end

  it "白名单只同步匹配的集合；全不匹配时报 no_collections 且不登记任何集合" do
    store = runner_store("allowlist")
    adapter = runner_adapter("alice", {"/cal/work/" => [runner_draft("e1@x.test", "周会")], "/cal/home/" => [runner_draft("h1@x.test", "晚饭")]})

    picked = CalRunner::SyncRunner.new(store, [runner_connector(adapter, "alice", allowlist: ["/cal/work/"])]).run_once
    picked.first.status.should eq("synced")
    picked.first.collections.should eq(1)
    store.external_collections.map(&.collection_id).should eq(["/cal/work/"])

    other = runner_adapter("carol", {"/cal/x/" => [] of CalRunner::MirrorResourceDraft})
    missed = CalRunner::SyncRunner.new(store, [runner_connector(other, "carol", allowlist: ["/cal/none/"])]).run_once
    missed.first.status.should eq("no_collections")
    missed.first.errors.first.should contain("未匹配")
    missed.first.errors.first.should contain("/cal/x/")
    store.external_collection?("caldav", "carol", "/cal/x/").should be_nil
    store.close
  end

  it "隐私档回写：details 落到集合行，换回 busy_only 再跑一轮即收回；游标不被触碰" do
    store = runner_store("privacy")
    adapter = runner_adapter("alice", {"/cal/work/" => [runner_draft("e1@x.test", "周会")]})

    CalRunner::SyncRunner.new(store, [runner_connector(adapter, "alice", privacy: "details")]).run_once
    store.external_collection("caldav", "alice", "/cal/work/").privacy_profile.should eq("details")

    CalRunner::SyncRunner.new(store, [runner_connector(adapter, "alice", privacy: "busy_only")]).run_once
    store.external_collection("caldav", "alice", "/cal/work/").privacy_profile.should eq("busy_only")
    # 默认连接器不声明 details：新集合沿用引擎登记的 busy_only
    CalRunner::SyncRunner.new(store, [runner_connector(adapter, "alice")]).run_once
    store.external_collection("caldav", "alice", "/cal/work/").privacy_profile.should eq("busy_only")
    store.close
  end

  it "单连接器失败不阻断其余：列集合被拒 → revoked，另一连接器照常 synced" do
    store = runner_store("isolation")
    broken = runner_adapter("alice", {"/cal/work/" => [] of CalRunner::MirrorResourceDraft})
    broken.list_failure = CalRunner::AuthRevokedError.new("401 from provider", "auth_revoked")
    fine = runner_adapter("bob", {"/cal/home/" => [runner_draft("h1@x.test", "晚饭")]})

    runner = CalRunner::SyncRunner.new(store, [runner_connector(broken, "alice"), runner_connector(fine, "bob")])
    statuses = runner.run_once
    failed = statuses.find!(&.account.==("alice"))
    failed.status.should eq("revoked")
    failed.errors.first.should eq("auth_revoked: 401 from provider")
    statuses.find!(&.account.==("bob")).status.should eq("synced")
    store.live_instances("caldav", "bob", "/cal/home/").size.should eq(1)
    runner_status = runner.status.find!(&.account.==("alice"))
    runner_status.status.should eq("revoked")
    store.close
  end

  it "非 SyncError 的意外异常同样收进状态（unknown），不停摆" do
    store = runner_store("unexpected")
    adapter = runner_adapter("alice", {"/cal/work/" => [] of CalRunner::MirrorResourceDraft})
    adapter.list_failure = IO::Error.new("socket closed")

    status = CalRunner::SyncRunner.new(store, [runner_connector(adapter, "alice")]).run_once.first
    status.status.should eq("unknown")
    status.errors.first.should contain("socket closed")
    store.close
  end

  it "循环：start 立即跑一轮，wake 让新出现的集合马上被同步，stop 后 wake 失效" do
    store = runner_store("loop")
    adapter = runner_adapter("alice", {"/cal/work/" => [runner_draft("e1@x.test", "周会")]})
    runner = CalRunner::SyncRunner.new(store, [runner_connector(adapter, "alice")], interval: 5.minutes)
    runner.running?.should be_false
    runner.wake.should be_false

    runner.start
    runner_wait_for { adapter.list_calls >= 1 }.should be_true
    runner.running?.should be_true
    store.external_collection?("caldav", "alice", "/cal/work/").should_not be_nil

    adapter.add_collection("/cal/later/", [runner_draft("l1@x.test", "后加的日历")])
    runner.wake.should be_true
    runner_wait_for { !store.external_collection?("caldav", "alice", "/cal/later/").nil? }.should be_true

    runner.stop
    runner.running?.should be_false
    calls_at_stop = adapter.list_calls
    runner.wake.should be_false
    sleep 50.milliseconds
    adapter.list_calls.should eq(calls_at_stop)
    store.close
  end

  it "快速停再起：上一代协程退出，不会两代并存重复跑" do
    store = runner_store("generation")
    adapter = runner_adapter("alice", {"/cal/work/" => [runner_draft("e1@x.test", "周会")]})
    runner = CalRunner::SyncRunner.new(store, [runner_connector(adapter, "alice")], interval: 5.minutes)

    runner.start
    runner_wait_for { adapter.list_calls >= 1 }.should be_true
    runner.stop
    runner.start
    runner_wait_for { adapter.list_calls >= 2 }.should be_true
    runner.stop
    settled = adapter.list_calls
    sleep 100.milliseconds
    adapter.list_calls.should eq(settled)
    runner.in_progress?.should be_false
    store.close
  end

  it "无连接器：run_once 返回空、start 不起协程；未能装配的连接器以 not_assembled 出现在状态里" do
    store = runner_store("empty")
    runner = CalRunner::SyncRunner.new(store, issues: [
      CalRunner::ConnectorIssue.new("google", "gmail", "missing_credential", "缺少 vault 凭据 calendar/gmail/refresh_token"),
    ])
    runner.run_once.should be_empty
    runner.start
    runner.running?.should be_false
    entry = runner.status_json.first
    entry["account"].as_s.should eq("gmail")
    entry["status"].as_s.should eq(CalRunner::SyncRunner::NOT_ASSEMBLED)
    entry["errors"].as_a.first.as_s.should contain("missing_credential")
    entry.as_h.has_key?("cursor_value").should be_false
    store.close
  end
end
