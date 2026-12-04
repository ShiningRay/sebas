require "spec"
require "json"
require "../../../src/platform/store/store"
require "../../../src/orchestration/calendar/sync_engine"
require "../../../src/orchestration/calendar/google_calendar_adapter"
require "../../../src/orchestration/calendar/microsoft_graph_adapter"
require "../../support/recorded_google_transport"
require "../../support/recorded_graph_transport"
require "../../support/fixture_shapes"
require "../../support/fixture_hits"

# 本文件用到的两个响应构造器（google/graph spec 里的同名 helper 不在本文件作用域）。
def google_spec_json_ok(body : String) : ::Sebas::Orchestration::Calendar::HttpResponse
  ::Sebas::Orchestration::Calendar::HttpResponse.new(200, {} of String => String, body)
end

def graph_spec_json_ok(body : String) : ::Sebas::Orchestration::Calendar::HttpResponse
  ::Sebas::Orchestration::Calendar::HttpResponse.new(200, {} of String => String, body)
end

# 清单 + 磁盘双向比对 + 逐个真读。删除 fixture 时它会出现在清单里却不在磁盘上，
# 新增 fixture 时反之——两个方向都当场红，不依赖「有人记得改测试」。
def check_fixture_dir(dir : ::Path, &read : String -> String) : Nil
  on_disk = ::Dir.glob("#{dir.to_s.gsub('\\', '/')}/*.json")
    .map { |path| ::File.basename(path) }
    .reject(&.starts_with?("_"))
    .sort!
  manifest_path = dir / "_manifest.json"
  ::File.exists?(manifest_path).should be_true

  listed = ::JSON.parse(::File.read(manifest_path, encoding: "UTF-8"))["fixtures"].as_a.map(&.as_s).sort!
  on_disk.size.should be > 0
  listed.size.should be > 0
  (listed - on_disk).should eq([] of String)
  (on_disk - listed).should eq([] of String)

  listed.each { |file| read.call(::File.basename(file, ".json")).should_not be_empty }
end

# 整套 spec 收尾时对账「清单里的载荷是否真的被回放过」（跨文件统计，见 support/fixture_hits.cr）。
FixtureHits.register({"google" => GOOGLE_FIXTURE_DIR, "microsoft" => GRAPH_FIXTURE_DIR}, FIXTURE_HITS)

# M6.8-WP3（#530）：请求形状基线。
#
# fixture 外置之后，桩只负责回放响应；这里的断言负责「客户端发出去的请求长什么样」——
# 方法、路径、关键查询参数、关键请求头。两者缺一，回放就会变成自证。
describe "录制 fixture 的请求形状基线（M6.8-WP3 #530）" do
  it "Google 的 calendarList 分页请求保留 Bearer 与 pageToken 形状" do
    base = "https://calendar.example.test/calendar/v3"
    transport = RecordedGoogleTransport.new do |call|
      if call.url.includes?("/users/me/calendarList?")
        google_spec_json_ok(google_fixture("exposes_complete_11_cell.01"))
      elsif call.url.ends_with?("/users/me/calendarList")
        google_spec_json_ok(google_fixture("exposes_complete_11_cell.02"))
      else
        ::Sebas::Orchestration::Calendar::HttpResponse.new(404, {} of String => String, "{}")
      end
    end

    adapter = ::Sebas::Orchestration::Calendar::GoogleCalendarAdapter.new(base_url: base, bearer_token: "ya29.test-readonly-token", transport: transport)
    adapter.list_collections("g-acc-1").size.should be >= 1

    baseline = load_shape_baseline("google").select { |entry| entry.case_name == "google_list_collections" }
    baseline.size.should eq(2)

    baseline.each_with_index do |expectation, index|
      call = transport.calls[index]
      shape_problems(expectation, call.method, call.url, call.headers).should be_empty
    end
  end

  it "Graph 的 calendarView/delta 请求保留时间窗查询参数与 Prefer 头" do
    base = "https://graph.example.test/v1.0"
    transport = RecordedGraphTransport.new do |call|
      if call.url.includes?("/calendarView/delta")
        graph_spec_json_ok(graph_fixture("expresses_calendarview_page_size.01", {"base" => base}))
      elsif call.url.ends_with?("/calendars/cal-work-imm")
        graph_spec_json_ok(graph_fixture("handles_camelcase.etag_e9"))
      else
        ::Sebas::Orchestration::Calendar::HttpResponse.new(404, {} of String => String, "{}")
      end
    end

    adapter = ::Sebas::Orchestration::Calendar::MicrosoftGraphAdapter.new(
      base_url: base,
      mailbox: "me",
      bearer_token: "eyJ.ms-readonly-token",
      transport: transport
    )
    collection = ::Sebas::Orchestration::Calendar::CollectionDescriptor.new(
      provider: "microsoft",
      account_id: "ms-acc-1",
      collection_id: "cal-work-imm",
      name: "Work Calendar",
      collection_type: "calendar",
      access: "read_only",
      default_tz: "Eastern Standard Time",
      declared_components: ["VEVENT"]
    )
    scope = adapter.calendar_view_scope("cal-work-imm", "2026-01-01T00:00:00Z", "2027-01-01T00:00:00Z")
    adapter.fetch_page(collection, scope, nil)

    baseline = load_shape_baseline("microsoft").select { |entry| entry.case_name == "graph_calendar_view_delta" }
    baseline.size.should eq(1)

    call = transport.calls.first
    shape_problems(baseline.first, call.method, call.url, call.headers).should be_empty
    # Prefer 头是不允许回退的关键契约（真机上 $top 会 400）
    call.headers["Prefer"].should contain("odata.maxpagesize=")
  end

  it "形状基线本身能报错：改错一个头/一个查询参数必须红" do
    expectation = ShapeExpectation.new(
      case_name: "self_check",
      method: "GET",
      path: "/calendar/v3/users/me/calendarList",
      query: {"maxResults" => "250"},
      headers: {"Authorization" => "Bearer expected-token"},
    )
    url = "https://calendar.example.test/calendar/v3/users/me/calendarList?maxResults=250"

    shape_problems(expectation, "GET", url, {"Authorization" => "Bearer expected-token"}).should be_empty

    wrong_header = shape_problems(expectation, "GET", url, {"Authorization" => "Bearer other-token"})
    wrong_header.size.should eq(1)
    wrong_header.first.should contain("Authorization")

    wrong_query = shape_problems(expectation, "GET",
      "https://calendar.example.test/calendar/v3/users/me/calendarList?maxResults=25",
      {"Authorization" => "Bearer expected-token"})
    wrong_query.size.should eq(1)
    wrong_query.first.should contain("maxResults")

    wrong_method = shape_problems(expectation, "POST", url, {"Authorization" => "Bearer expected-token"})
    wrong_method.first.should contain("方法")

    # 禁止项：「不发某参数」也能被钉住（Google 绝不传 singleEvents=true）
    forbidding = ShapeExpectation.new(
      case_name: "self_check_forbidden",
      method: "GET",
      path: "/calendar/v3/calendars/primary/events",
      query: {"syncToken" => "tok-1"},
      headers: {} of String => String,
      forbidden_query: ["singleEvents"],
    )
    clean = shape_problems(forbidding, "GET",
      "https://calendar.example.test/calendar/v3/calendars/primary/events?syncToken=tok-1",
      {} of String => String)
    clean.should be_empty
    leaked = shape_problems(forbidding, "GET",
      "https://calendar.example.test/calendar/v3/calendars/primary/events?syncToken=tok-1&singleEvents=true",
      {} of String => String)
    leaked.size.should eq(1)
    leaked.first.should contain("singleEvents")
  end

  it "Google 的增量请求保留 syncToken 形状（分页参数不得替换掉它）" do
    base = "https://calendar.example.test/calendar/v3"
    transport = RecordedGoogleTransport.new do |_call|
      google_spec_json_ok(google_fixture("shape_selftest.delta_empty"))
    end
    adapter = ::Sebas::Orchestration::Calendar::GoogleCalendarAdapter.new(
      base_url: base,
      bearer_token: "ya29.test-readonly-token",
      transport: transport
    )
    collection = ::Sebas::Orchestration::Calendar::CollectionDescriptor.new(
      provider: "google",
      account_id: "g-acc-1",
      collection_id: "primary",
      name: "Primary",
      collection_type: "calendar",
      access: "read_only",
      default_tz: "UTC",
      declared_components: ["VEVENT"]
    )
    cursor = ::Sebas::Orchestration::Calendar::SyncCursor.new("google_sync_token", "tok-shape-0", "google:primary")
    adapter.fetch_delta(collection, cursor)

    baseline = load_shape_baseline("google").select { |entry| entry.case_name == "google_events_delta" }
    baseline.size.should eq(1)

    call = transport.calls.first
    shape_problems(baseline.first, call.method, call.url, call.headers).should be_empty
    # syncToken 是增量语义的唯一凭据：换成 pageToken 就等于每轮重新全量
    call.url.should contain("syncToken=tok-shape-0")
  end

  it "每个 fixture 文件都在清单里、都能被读取并解析（删文件/坏 JSON 当场失败）" do
    # 光靠 Dir.glob 枚举只能发现「多出来的」，发现不了「被删掉的」——被删的文件
    # 根本不会出现在枚举里。所以每个目录另有一份 _manifest.json：清单与磁盘必须
    # 双向相等，再逐个真读一遍（读取器内部做 JSON 解析校验）。
    check_fixture_dir(GOOGLE_FIXTURE_DIR) { |name| google_fixture(name, record_hit: false) }
    check_fixture_dir(GRAPH_FIXTURE_DIR) { |name| graph_fixture(name, {"base" => "https://graph.example.test"}, record_hit: false) }
  end

  it "每个 fixture 文件都被某处引用（迁移遗漏会让回放空转）" do
    {
      "google"    => [GOOGLE_FIXTURE_DIR, "google_fixture(\""],
      "microsoft" => [GRAPH_FIXTURE_DIR, "graph_fixture(\""],
    }.each do |_provider, (dir, marker)|
      sources = Dir.glob("spec/**/*.cr").map { |path| File.read(path, encoding: "UTF-8") }.join("\n")
      fixture_names = Dir.glob("#{dir.to_s.gsub('\\', '/')}/*.json").map { |path| File.basename(path, ".json") }
      fixture_names.reject!(&.starts_with?("_"))
      fixture_names.size.should be > 0

      # 引用检查是文本级的：它只保证「有人写下了这个名字」，不保证那条路径真被执行。
      # 上面的「每个 fixture 都能读取并解析」补上了文件级的一半，剩下的一半由
      # google/graph 两份适配器 spec 的 42 个用例实际驱动（坏了会红）。
      unused = fixture_names.reject { |name| sources.includes?("#{marker}#{name}\"") }
      unused.should eq([] of String)
    end
  end
end
