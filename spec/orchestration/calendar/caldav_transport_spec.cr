# spec-external-ok: 只断言传输层拼出的 URL 与请求行，桩 HttpTransport 收走全部请求，不发外网
require "spec"
require "../../../src/orchestration/calendar/caldav_transport"

private def caldav_target
  ::Sebas::Orchestration::Calendar::ProjectionTarget.new("caldav", "cal-1", "/home/cal/")
end

private def caldav_member(operation : String = "create", payload : String = "BEGIN:VCALENDAR\nEND:VCALENDAR",
                          remote_ref : String? = nil, etag : String? = nil)
  ::Sebas::Orchestration::Calendar::WriteMember.new(operation, "event", "evt-42", payload, remote_ref, etag)
end

private def caldav_response(status : Int32, headers : Hash(String, String) = {} of String => String,
                            body : String = "")
  ::Sebas::Orchestration::Calendar::HttpResponse.new(status, headers, body)
end

class RecordingCalDAVHttp < ::Sebas::Orchestration::Calendar::HttpTransport
  record Call, method : String, url : String, headers : Hash(String, String), body : String?

  getter calls = [] of Call

  def initialize(@responses : Array(::Sebas::Orchestration::Calendar::HttpResponse))
  end

  def request(method : String, url : String, headers : Hash(String, String),
              body : String? = nil) : ::Sebas::Orchestration::Calendar::HttpResponse
    @calls << Call.new(method, url, headers, body)
    @responses.shift? || ::Sebas::Orchestration::Calendar::HttpResponse.new(500)
  end
end

describe "CalDAV 条件写传输（#643）" do
  it "新建走 PUT + If-None-Match 星号，回收 ETag 与远端引用" do
    transport = RecordingCalDAVHttp.new([caldav_response(201, {"ETag" => "\"v1\""})])
    writer = ::Sebas::Orchestration::Calendar::CalDAVProjectionTransport.new(
      "https://caldav.icloud.com", "/123/calendars/work/", "user@example.com", "app-pass",
      transport: transport)

    outcome = writer.write(caldav_target, caldav_member, "key-1")

    outcome.result.should eq("created")
    outcome.remote_etag.should eq("\"v1\"")
    if ref = outcome.remote_ref
      ref.ends_with?(".ics").should be_true
    else
      fail "create 未回填远端引用"
    end
    call = transport.calls.first
    call.method.should eq("PUT")
    call.headers["If-None-Match"].should eq("*")
    call.headers["Content-Type"].should contain("text/calendar")
    call.headers["Authorization"].should eq("Basic dXNlckBleGFtcGxlLmNvbTphcHAtcGFzcw==")
    call.url.should start_with("https://caldav.icloud.com/123/calendars/work/")
    call.body.should eq("BEGIN:VCALENDAR\nEND:VCALENDAR")
  end

  it "更新带 If-Match 与成员 ETag，204 折算 updated" do
    transport = RecordingCalDAVHttp.new([caldav_response(204, {"ETag" => "\"v2\""})])
    writer = ::Sebas::Orchestration::Calendar::CalDAVProjectionTransport.new(
      "https://caldav.example.test", "/cal/", "u", "p", transport: transport)

    outcome = writer.write(caldav_target,
      caldav_member("update", remote_ref: "/cal/evt-42.ics", etag: "\"v1\""), "key-2")

    outcome.result.should eq("updated")
    outcome.remote_etag.should eq("\"v2\"")
    transport.calls.first.headers["If-Match"].should eq("\"v1\"")
    transport.calls.first.url.should eq("https://caldav.example.test/cal/evt-42.ics")
  end

  it "412 折算 conflicted，不重发覆盖" do
    transport = RecordingCalDAVHttp.new([caldav_response(412, {"ETag" => "\"remote\""})])
    writer = ::Sebas::Orchestration::Calendar::CalDAVProjectionTransport.new(
      "https://caldav.example.test", "/cal/", transport: transport)

    outcome = writer.write(caldav_target, caldav_member, "key-3")

    outcome.result.should eq("conflicted")
    # #647：conflicted 必须带稳定短码，落库后才留得下 412 的证据
    outcome.error_code.should eq("conflicted")
    outcome.remote_etag.should eq("\"remote\"")
    transport.calls.size.should eq(1)
  end

  it "write 的 delete 操作走 DELETE，404 折算 absent" do
    transport = RecordingCalDAVHttp.new([caldav_response(404)])
    writer = ::Sebas::Orchestration::Calendar::CalDAVProjectionTransport.new(
      "https://caldav.example.test", "/cal/", transport: transport)

    outcome = writer.write(caldav_target,
      caldav_member("delete", remote_ref: "/cal/evt-42.ics", etag: "\"v1\""), "key-4")

    outcome.result.should eq("absent")
    outcome.error_code.should eq("absent")
    transport.calls.first.method.should eq("DELETE")
    transport.calls.first.body.should be_nil
  end

  it "撤销带 If-Match，204 折算 revoked" do
    transport = RecordingCalDAVHttp.new([caldav_response(204)])
    writer = ::Sebas::Orchestration::Calendar::CalDAVProjectionTransport.new(
      "https://caldav.example.test", "/cal/", transport: transport)

    outcome = writer.revoke(caldav_target, "/cal/evt-42.ics", "\"v1\"")

    outcome.result.should eq("revoked")
    transport.calls.first.method.should eq("DELETE")
    transport.calls.first.headers["If-Match"].should eq("\"v1\"")
  end

  it "撤销遇 410 折算 absent，遇 412 折算 conflicted 并交回远端版本" do
    transport = RecordingCalDAVHttp.new([
      caldav_response(410),
      caldav_response(412, {"ETag" => "\"remote\""}),
    ])
    writer = ::Sebas::Orchestration::Calendar::CalDAVProjectionTransport.new(
      "https://caldav.example.test", "/cal/", transport: transport)

    absent = writer.revoke(caldav_target, "/cal/a.ics", nil)
    absent.result.should eq("absent")
    absent.error_code.should eq("absent")
    conflicted = writer.revoke(caldav_target, "/cal/b.ics", "\"stale\"")
    conflicted.result.should eq("conflicted")
    conflicted.remote_etag.should eq("\"remote\"")
    conflicted.error_code.should eq("conflicted")
  end

  it "能力探测恒报 supported（条件写由 If-Match 语义保证）" do
    writer = ::Sebas::Orchestration::Calendar::CalDAVProjectionTransport.new(
      "https://caldav.example.test", "/cal/", transport: RecordingCalDAVHttp.new([] of ::Sebas::Orchestration::Calendar::HttpResponse))

    probe = writer.probe(caldav_target)
    if probed = probe
      probed.writable?.should be_true
    else
      fail "probe 不应为空"
    end
  end

  it "无 ETag 回包时用 GETETAG 兜底，仍缺失则留 nil（不编版本）" do
    body = "<d:multistatus><d:getetag>\"from-body\"</d:getetag></d:multistatus>"
    transport = RecordingCalDAVHttp.new([caldav_response(201, {} of String => String, body)])
    writer = ::Sebas::Orchestration::Calendar::CalDAVProjectionTransport.new(
      "https://caldav.example.test", "/cal/", transport: transport)

    writer.write(caldav_target, caldav_member, "key-5").remote_etag.should eq("\"from-body\"")

    empty = RecordingCalDAVHttp.new([caldav_response(201)])
    other = ::Sebas::Orchestration::Calendar::CalDAVProjectionTransport.new(
      "https://caldav.example.test", "/cal/", transport: empty)
    other.write(caldav_target, caldav_member, "key-6").remote_etag.should be_nil
  end
end

describe "CalDAV 成员路径拼接（#649）" do
  it "集合路径不带尾斜杠时仍拼出一层目录，且不含反斜杠" do
    transport = RecordingCalDAVHttp.new([caldav_response(201, {"ETag" => "\"v1\""})])
    writer = ::Sebas::Orchestration::Calendar::CalDAVProjectionTransport.new(
      "https://caldav.icloud.com", "/123/calendars/work", "user@example.com", "app-pass",
      transport: transport)

    writer.write(caldav_target, caldav_member, "key-9").result.should eq("created")

    url = transport.calls.first.url
    url.should_not contain("\\")
    url.should start_with("https://caldav.icloud.com/123/calendars/work/")
    url.should_not contain("/work-")
  end

  it "根集合与带尾斜杠集合都产出单斜杠路径" do
    transport = RecordingCalDAVHttp.new([caldav_response(201), caldav_response(201)])
    root = ::Sebas::Orchestration::Calendar::CalDAVProjectionTransport.new(
      "https://caldav.icloud.com", "/", "user@example.com", "app-pass", transport: transport)
    nested = ::Sebas::Orchestration::Calendar::CalDAVProjectionTransport.new(
      "https://caldav.icloud.com", "/123/calendars/work/", "user@example.com", "app-pass",
      transport: transport)

    root.write(caldav_target, caldav_member, "key-root").result.should eq("created")
    nested.write(caldav_target, caldav_member, "key-nested").result.should eq("created")

    root_url = transport.calls[0].url
    nested_url = transport.calls[1].url
    root_url.should contain("caldav.icloud.com/evt-")
    root_url.should_not contain("\\")
    nested_url.should contain("/123/calendars/work/evt-")
    nested_url.sub("https://caldav.icloud.com", "").should_not contain("//")
  end
end
