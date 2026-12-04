require "spec"
require "json"
require "../../../src/platform/store/store"
require "../../../src/orchestration/calendar/sync_engine"
require "../../../src/orchestration/calendar/google_calendar_adapter"
require "../../../src/orchestration/calendar/microsoft_graph_adapter"
require "../../support/recorded_google_transport"
require "../../support/recorded_graph_transport"
require "../../support/fixture_shapes"

# 本文件用到的两个响应构造器（google/graph spec 里的同名 helper 不在本文件作用域）。
def google_spec_json_ok(body : String) : ::Sebas::Orchestration::Calendar::HttpResponse
  ::Sebas::Orchestration::Calendar::HttpResponse.new(200, {} of String => String, body)
end

def graph_spec_json_ok(body : String) : ::Sebas::Orchestration::Calendar::HttpResponse
  ::Sebas::Orchestration::Calendar::HttpResponse.new(200, {} of String => String, body)
end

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
      elsif call.url.includes?("/users/me/calendarList/")
        google_spec_json_ok(%({"id": "primary@group.calendar.google.com", "accessRole": "owner"}))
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

      unused = fixture_names.reject { |name| sources.includes?("#{marker}#{name}\"") }
      unused.should eq([] of String)
    end
  end
end
